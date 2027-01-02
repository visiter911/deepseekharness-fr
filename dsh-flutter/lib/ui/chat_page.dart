import 'dart:async';
import 'package:flutter/scheduler.dart' show Ticker;
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../dsh/bridge_transport.dart';
import '../dsh/client.dart';
import '../dsh/composer_draft.dart' show ComposerDraft, ComposerDraftStore;
import '../dsh/composer_hint.dart'
    show ComposerClaim, composerPlaceholder, ghostHintFor;
import '../dsh/composer_quote.dart' show QuoteInsertion, quoteInsertText;
import '../dsh/inbox_queue.dart' show InboxActionKind, InboxItem, InboxPlacement;
import '../dsh/icons.dart';
import '../dsh/model_setup.dart';
import '../dsh/models.dart';
import '../dsh/reference_item.dart';
import '../dsh/session_info.dart';
import '../dsh/workspace_info.dart';
import '../dsh/slash_command.dart';
import '../dsh/paths.dart';
import '../dsh/attachment_picker.dart'
    show AttachmentPicker, PickOutcome;
import '../dsh/attachment_picker.dart' show GrantOutcome, GrantedFile, grantedErrorText;
import '../dsh/composer_attachments.dart'
    show ComposerAttachmentKind, ComposerAttachmentsRail;
import 'composer_attachment_draft.dart'
    show ComposerAttachmentDraft, PendingAttachment, intakePicked, uploadPending;
import '../dsh/chat_process_seat.dart'
    show
        PresentationPolicy,
        ProcessGroupsScan,
        TranscriptViewMode,
        TurnProcessSeat,
        scanProcessGroups,
        turnProcessSeat;
import '../dsh/process_groups.dart'
    show ProcessGroup, ProcessRoot, isProcessMember,
        processGroupSignatureAt, computeTurnProcessAnchors;
import '../dsh/turn_process.dart' show TurnProcessInfo;
import '../dsh/theme.dart';
import 'agent_preset.dart';
import 'agent_team_view.dart' show TeamStateDot, TeamStateDotState;
import 'approval_panel.dart';
import 'chat_metrics.dart';
import 'chat_row.dart';
import 'composer_controls.dart';
import 'edit_workspace_dialog.dart';
import 'context_meter.dart';
import 'queue_dock.dart';
import 'recovery_card_view.dart';
import 'turn_navigator.dart';
import 'stats_pills.dart';
import 'turn_failure.dart';
import '../main.dart';
import 'feedback_buttons.dart';
import 'onboarding_page.dart';
import 'goal_bar.dart';
import 'jobs_panel.dart';
import 'menu.dart';
import 'model_badge_row.dart' show ModelGroupFailure;
import 'motion.dart';
import 'plugin_slot_host.dart';
import 'process_group_view.dart';
import 'turn_process_view.dart';
import 'running_status.dart';
import 'step_process_row.dart';
import 'question_panel.dart';
import 'reference_menu.dart';
import 'right_panel.dart';
import 'schedule_catalog_action.dart';
import 'schedule_format.dart' show ScheduleRecordView;
import 'schedule_turn_card_model.dart'
    show ScheduleCardModel, scheduleCreateCardModel, scheduleResultText;
import 'task_detail_page.dart';
import 'session_drawer.dart';
import 'skill_slash_menu.dart';
import 'skill_view.dart' show decodeSkillsList;
import 'sliding_sidebar.dart';
import 'stats_view.dart';
import 'trajectory_view.dart';
import 'view_tabs.dart';

import '../dsh/stats_fold.dart' show StatsFolder;

/// 输入法组合态守卫：原版 dsh-client-ui-conversation/src/client/input/editor/keymap.ts:52-56
/// 的 isComposingEvent 在 Flutter 侧的等价物。
///
/// 原版判定（逐字，ui-chat/src/client/keymap.ts:52-56）：
///     function isComposingEvent(event, recentlyComposing) {
///       return event.isComposing || event.keyCode === 229 || recentlyComposing()
///     }
/// 其中 recentlyComposing 由 compositionstart/compositionend 监听维护，并在
/// compositionend 之后多守 10ms（ui-chat/src/client/keymap.ts:180-197）；键位处理里组合态的 Enter
/// 只被「消费」，既不提交也不换行、也不 preventDefault（ui-chat/src/client/keymap.ts:265-269，注释原文：
/// 「The IME consumes this Enter (candidate pick); neither submit nor break the line.」）。
///
/// Flutter 侧的等价物（均已核对真实 API，未自造）：
///   * event.isComposing → TextEditingValue.isComposingRangeValid
///     （flutter/lib/src/services/text_input.dart:1095；同文件 :1070-1072 写明
///     「composing 为 TextRange.empty 时表示当前不在组合中」）。
///   * event.keyCode === 229 → **未找到等价 API**：Flutter 的 KeyEvent
///     （flutter/lib/src/services/hardware_keyboard.dart:123-206）只暴露
///     physicalKey / logicalKey / character，不带 Android 原生 keyCode，229
///     不会进 Dart 层；软键盘确认键走 TextInputAction，不经过 229。
///   * recentlyComposing() → Flutter 没有 compositionstart/compositionend 事件，
///     只能看 controller 里 composing 区间的开合来复刻状态机，并沿用原版同一个
///     10ms 宽限窗口（ui-chat/src/client/keymap.ts:192）。
class ComposerImeGuard {
  /// compositionend 之后的守卫窗口，原版取 10ms（ui-chat/src/client/keymap.ts:192）：
  /// 「Safari delivers the closing keydown AFTER compositionend」。安卓上的同类
  /// 时序是 EditableText 先 clearComposing() 再回调 onSubmitted
  /// （flutter/lib/src/widgets/editable_text.dart:3979-4013），回调里已经看不到
  /// composing 区间，只能靠这个窗口兜住。
  static const Duration grace = Duration(milliseconds: 10);

  /// 时钟。默认真实时钟；测试注入可控时钟来复刻原版 10ms 窗口的边界。
  ComposerImeGuard({DateTime Function()? clock}) : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;

  bool _composing = false;
  DateTime? _composingEndedAt;

  /// 原版 isComposingEvent 的判定本体（不含 keyCode 229，理由见类注释）。
  ///
  /// [value] 输入框当前值，取 composing 区间。
  /// [now] 供测试注入的时钟。
  /// 返回 true 表示这一下回车属于输入法组合手势，不得提交。
  bool isComposing(TextEditingValue value, {DateTime? now}) {
    // event.isComposing
    if (value.isComposingRangeValid) return true;
    // recentlyComposing()：正在组合，或组合结束后 10ms 内。
    if (_composing) return true;
    final endedAt = _composingEndedAt;
    if (endedAt == null) return false;
    return (now ?? _clock()).difference(endedAt) < grace;
  }

  /// 复刻原版 compositionstart / compositionend 两个监听（ui-chat/src/client/keymap.ts:186-196）：
  /// 只在区间开合的那一次变化上推进状态。
  void onValueChanged(TextEditingValue value, {DateTime? now}) {
    final composing = value.isComposingRangeValid;
    if (composing == _composing) return;
    _composing = composing;
    _composingEndedAt = composing ? null : (now ?? _clock());
  }
}

/// 聊天页，布局对齐原版 Web UI 的窄屏形态。
///
/// 三块结构都与原版对应：
/// - 顶栏：44px，汉堡 + 标题 + 状态（原版 `ConversationHeader` 的窄屏压缩版）；
/// - 内容：空态是 `HeroShell`（鱼 + 标题 + Preview 胶囊 + 工作区胶囊 + 输入卡居中），
///   有内容时是消息列；
/// - 底部：输入卡，圆角 28（`--dsw-radius-panel`）、0.5px 描边、柔和阴影。
class ChatPage extends StatefulWidget {
  /// 吸附阈值：离底部多远算「已经离开」（原版 24px 滞回）。
  /// 公开给测试钉值；页面内部用 _ChatPageState 的同名私有常量。
  static const double kConversationDetachPx = 24.0;

  /// 距底不超过它就算「贴底」：切回对话时据此决定停在底部。
  static const double kConversationAttachPx = 8.0;

  /// 跟随底部的**基准**追赶速度（逻辑像素/秒）。
  ///
  /// 内容停止增长时的回落速度（自适应速度的下限），也是测试的钉值基准：
  /// 实测输出速度用它做参照，见 [kFollowSpeedScale] / [kFollowMaxPxPerSec]。
  static const double kSmoothFollowPxPerSec = 72;

  /// 自适应速度相对内容增长速度的倍率：追得比长稍快，差距才不会越拉越大。
  static const double kFollowSpeedScale = 1.2;

  /// 自适应速度上限（逻辑像素/秒）：内容暴涨时也不瞬跳。
  static const double kFollowMaxPxPerSec = 360;

  /// 自适应速度下限（逻辑像素/秒）：内容停住后仍收敛到底。
  static const double kFollowMinPxPerSec = 72;

  /// 内容增长速度的 EMA 平滑系数（每帧）：越大越跟手，越小越平滑。
  static const double kFollowSpeedEma = 0.18;

  /// 内容增长速度的**统计窗口**（秒）：取窗口内 `maxScrollExtent` 的净增长
  /// 除以窗口时长 —— 比「相邻帧差分」稳（Markdown 排版、思考块追高都是成批
  /// 长高的，逐帧差分噪声大）。
  static const double kFollowRateWindowSec = 0.25;

  const ChatPage({
    super.key,
    required this.baseUrl,
    required this.token,
    this.sessionId,
    this.bridgeTransport,
    this.testClient,
  });

  /// 内核地址，例如 http://127.0.0.1:18099
  final String baseUrl;

  /// 启动 token。
  final String token;

  /// 非空 = 远控电脑：DshClient 的 RPC 与流都走这套桥接传输，
  /// 不做 cookie 交换。为 null 时本地路径与以前逐字一致。
  final DshBridgeTransport? bridgeTransport;

  /// 可选的既有会话 id；为空则新建。
  final String? sessionId;

  /// 测试入口：注入一个已装配好的客户端（跳过 `connect`，不连内核）。
  ///
  /// 生产路径恒为 null。存在的理由：轮末 UI、行缓存命中等断言需要**真实
  /// ChatPage 的整页布局**，而 `initState` 会真连内核。
  final DshClient? testClient;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> with SingleTickerProviderStateMixin {
  late final DshClient _client;
  final _input = TextEditingController();

  /// 按会话的草稿存档（原版 `readConversationDraft` / `bindDraftPersistence`，
  /// `stores.ts:43-56`、`facade.ts:629-634`）。键是会话 id。
  final ComposerDraftStore _draftStore = ComposerDraftStore();

  /// 当前草稿属于哪个会话（null = 还没落定）。
  ///
  /// 回灌点在会话切换时：`apply.ts:370-384` 只在 `draft.text !== ''` 时搬草稿；
  /// 这里同样「有存档就回灌、没有就清空」，切走前先把当前文本落盘
  /// （原版输入框自己不落盘，由会话外壳在切走/提交时写，见 `apply.ts:428`）。
  String? _draftSessionId;

  /// 输入法组合态守卫（原版 ui-chat/src/client/keymap.ts:52-56 的 isComposingEvent）。
  /// 组合中的回车只能上屏候选词，不得提交草稿。
  final _ime = ComposerImeGuard();
  final _scroll = ScrollController();
  final _focus = FocusNode();
  final _scaffoldKey = GlobalKey<ScaffoldState>();

  /// 侧栏（SlidingSidebar）的状态句柄：顶部按钮与 rail 残留入口靠它开合。
  final GlobalKey<SlidingSidebarState> _sidebarKey =
      GlobalKey<SlidingSidebarState>();

  /// 宽屏（平板）时侧栏常驻：顶栏按钮与左缘横滑都不再适用。
  ///
  /// 由 [build] 里的 `LayoutBuilder` 每帧写入（不触发重建：它只影响下一帧的
  /// 按钮可见性，和当帧的布局决策用同一个值）。
  bool _wideLayout = false;

  /// 常驻时不放侧栏按钮（点了也没有可开合的抽屉）。
  Widget? _maybeSidebarButton(DshPalette pal) =>
      _wideLayout ? null : _sidebarButton(pal);

  /// 开合侧栏：按钮点一下就切换。
  void _toggleSidebar() => _sidebarKey.currentState?.toggle();

  /// 作业段的 key：需要外部触发刷新时用它。
  final _jobsKey = GlobalKey<JobsPanelState>();
  bool _sending = false;

  // ---- r3z：待发送附件（图片/文件）----

  /// 附件草稿（按会话隔离：切会话即重建，原版草稿同样按会话隔离）。
  ComposerAttachmentDraft? _attachments;

  /// 选择器（MethodChannel `dsh/files`）；测试可替换。
  final AttachmentPicker _picker = const AttachmentPicker();

  /// r8：权限 chip 的读写口只建一次。
  ///
  /// 流式输出时每 ~16ms 就重建一次控件行；每次 build 都 new 一个读写口，
  /// 一旦判等失效（例如走了 `_rpc` tear-off 那条分支——Dart 对同一实例的
  /// 方法 tear-off 不保证 identical）就会 `didUpdateWidget` 清空快照 ->
  /// chip 先消失再重建，用户看到的就是「权限按钮闪烁」。
  /// 缓存成字段后 widget 恒等，chip 的快照只在换会话/重连或轮询时才刷新。
  late final PermissionAccess _permissionAccess =
      DshClientPermissionAccess(_client);

  /// 当前会话的附件草稿（会话变了就新建一份空的）。
  ComposerAttachmentDraft get _attachmentDraft {
    final String sid = _client.sessionId ?? '';
    final ComposerAttachmentDraft? cur = _attachments;
    if (cur != null && cur.sessionId == sid) return cur;
    final ComposerAttachmentDraft fresh = ComposerAttachmentDraft(sessionId: sid);
    _attachments = fresh;
    return fresh;
  }

  /// 附件状态变化后刷新界面（与草稿一样，会话变了就走 getter 重建）。
  void _onAttachmentsChanged() {
    if (!mounted) return;
    setState(() {});
  }

  /// `+` 菜单里的「选择图片 / 选择文件 / 授权文件给 Agent」：开原生选择器。
  ///
  /// 前两条走「随消息上传」；第三条（r6 SAF）把选中的文档复制进工作区 `_grants/`，
  /// 只给 agent 留可读副本，不进待发附件。取消什么也不做；失败用 SnackBar 提示。
  Future<void> _pickAttachments(SkillSlashAttachment action) async {
    // 先收起菜单，避免选择器返回后又弹回来。
    setState(() {
      _slashQuery = null;
      _slashIndex = 0;
    });
    if (action == SkillSlashAttachment.grant) {
      await _grantFilesToAgent();
      return;
    }
    final PickOutcome outcome = action == SkillSlashAttachment.image
        ? await _picker.pickImages()
        : await _picker.pickFiles();
    if (!mounted) return;
    if (outcome.error != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(outcome.error!)),
      );
      return;
    }
    if (outcome.cancelled) return;
    final String sid = _client.sessionId ?? '';
    if (sid.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('会话未就绪，无法添加附件')),
      );
      return;
    }
    final ComposerAttachmentDraft draft = _attachmentDraft;
    await intakePicked(
      outcome.items,
      kind: action == SkillSlashAttachment.image
          ? ComposerAttachmentKind.image
          : ComposerAttachmentKind.file,
      draft: draft,
      client: _client,
      sessionId: sid,
      onChanged: _onAttachmentsChanged,
    );
    if (!mounted) return;
    if (draft.hasFailed) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('有附件上传失败，可点击重试或移除')),
      );
    }
  }


  /// r6 SAF：让用户选文档，App 复制进 `<workspace>/_grants/`，给 agent 留可读副本。
  ///
  /// 与「选择文件」不同：这条**不上传**、不进待发附件，只把副本交给 agent
  /// （read/glob/grep 用提示里的相对路径读）。取消静默；部分失败按条给回执。
  Future<void> _grantFilesToAgent() async {
    // iOS 远程模式**不能**走这条：
    //   * 工作区根是 host（电脑）上的路径，iOS 沙盒写不到；
    //   * `grantFiles` 的 Swift 侧按 SAF 语义复制到本地路径，iOS 上必然失败/误导；
    //   * Dart 侧也无法知道 host 文件系统的可写位置。
    // 所以在这里早退，给一句可执行的替代方案（随消息上传），不调 `_picker.grantFiles`。
    // 刻意不隐藏菜单项：隐藏会让用户以为功能「消失」，说明原因更有用。
    if (Platform.isIOS) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('iOS 远程模式暂不支持「授权文件给 Agent」，请用「选择文件」随消息上传'),
        ),
      );
      return;
    }
    final String root = _client.currentWorkspacePath ?? '';
    if (root.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('还没有工作目录，无法授权文件给 Agent')),
      );
      return;
    }
    final GrantOutcome outcome = await _picker.grantFiles(root);
    if (!mounted) return;
    if (outcome.error != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(outcome.error!)),
      );
      return;
    }
    if (outcome.cancelled) return;
    final List<GrantedFile> failed =
        outcome.items.where((GrantedFile f) => !f.ok).toList();
    final List<GrantedFile> ok =
        outcome.items.where((GrantedFile f) => f.ok).toList();
    final StringBuffer text = StringBuffer();
    if (ok.isNotEmpty) {
      text.write(ok.length == 1
          ? '已授权 1 个文件给 Agent：${ok.first.relativeTo(root)}'
          : '已授权 ${ok.length} 个文件给 Agent（在 ${ok.first.relativeTo(root).split('/').first}/ 下）');
    }
    if (failed.isNotEmpty) {
      if (text.isNotEmpty) text.write('；');
      text.write('${failed.length} 个失败：${grantedErrorText(failed.first.error)}');
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text.toString())));
  }

  /// 重传一条失败的附件。
  Future<void> _retryAttachment(String id) async {
    final PendingAttachment? item = _attachmentDraft.byId(id);
    final String sid = _client.sessionId ?? '';
    if (item == null || sid.isEmpty) return;
    await uploadPending(
      item,
      client: _client,
      sessionId: sid,
      onChanged: _onAttachmentsChanged,
    );
  }

  /// 移除一条附件（上传中/成功/失败都可）。
  void _removeAttachment(String id) {
    _attachmentDraft.remove(id);
    _onAttachmentsChanged();
  }

  /// 附件轨（原版 `ComposerAttachments`）：挂在输入卡内、编辑器上方。
  Widget _attachmentsRail() {
    final ComposerAttachmentDraft draft = _attachmentDraft;
    if (draft.isEmpty) return const SizedBox.shrink();
    return ComposerAttachmentsRail(
      attachments: draft.railAttachments,
      uploads: draft.uploads,
      remove: _removeAttachment,
      retry: _retryAttachment,
    );
  }

  /// 斜杠命令目录（来自内核 `commands/list`），进页面拉一次。
  List<SlashCommand> _commands = const [];

  /// 当前 `/` 之后已经输入的前缀；null 表示菜单不显示。
  String? _slashQuery;

  /// 用 ↑↓ 在菜单里移动时的当前项。
  int _slashIndex = 0;

  /// `@` 之后已经输入的前缀；null 表示引用菜单不显示。
  String? _refQuery;

  /// 引用菜单的当前项。
  int _refIndex = 0;

  /// 引用候选（文件 + 会话），首次打开时懒加载。
  List<ReferenceItem> _references = const [];

  /// 可选的 agent preset 列表。
  ///
  /// 原版由 `ui-agent-preset` 从 Host 拉取（`dsh-client-ui-agent-preset`），
  /// 内建四档 id 是 **standard / ptc / minimal / cordis**
  /// （`dsh-client-ui-agent-preset/src/client/analytics.ts:12-14` 的
  ///  presetName 映射：'ptc' / 'minimal' / 'standard'；'cordis' 是创造模式，
  ///  见 settings 页 presets_section.dart 的同一份清单）。
  ///
  /// 这里曾经写死成 `['default','快速','深度']` —— 那三个 id 在内核里
  /// **不存在**：内核只认 `agent-preset.default` 里存的 standard/ptc/
  /// minimal/cordis，写别的值等于没改。而且点击只改本地 state、不落库，
  /// 所以首页选的预设从来不会影响实际会话（实机点击验证：切到「快速」
  /// 后内核 `agent-preset.default` 仍是 standard）。
  ///
  /// 现在与设置页共用同一份清单与同一个写入点。
  static const _agentPresetIds = <String>[
    'standard',
    'ptc',
    'minimal',
    'cordis',
  ];

  static const _agentPresetLabels = <String, String>{
    'standard': '标准模式',
    'ptc': 'PTC 模式',
    'minimal': '极简模式',
    'cordis': '创造模式',
  };

  static const _agentPresetDescriptions = <String, String>{
    'standard': '适合写代码、处理文件和信息的日常工作。它包含搜索、编辑、终端命令等常用工具。',
    'ptc': '包含标准模式的全部能力，更适合批量调用工具后再筛选、整理、去重、计数或汇总的任务。',
    'minimal': '只使用终端工具。适合测试和对比基础性能。',
    'cordis': '通过对话定制 DSH。让 Agent 编写插件来增加功能或界面。',
  };

  /// 当前选中的 preset id。初值取内核 `agent-preset.default`（缺省 standard），
  /// 启动后由 [_loadAgentPreset] 从服务端拉一次覆盖。
  String _currentPreset = 'standard';

  /// 当前视图 tab：0 = 对话，1 = 轨迹，2 = 统计（rc2 `client-ui-stats` 的会话视图）。
  ///
  /// 原版 header 下方就是这条 tab 条（.viewTabs gap 32、25px 高）。
  int _viewTab = 0;

  /// 是否已选定工作区。
  ///
  /// 本版还没接工作区的 RPC（原版走 `workspace/*` 方法），所以恒为 false，
  /// hero 态的输入卡因此保持原版的「未选工作区」虚线占位形态。

  /// 合并重建用的定时器。
  ///
  /// 内核的 assistant-stream 是逐 token 推帧的，一个回答能来上百帧。
  /// 逐帧 setState 会重建整个列表，重建频率被上游钉死在「每 token 一次」。
  /// 这里合并到 ~20 fps。
  Timer? _coalesce;

  /// 流式期间的合帧间隔。
  ///
  /// 50ms（20fps）在**思考块折叠**时看不出问题，但展开看全文时 20fps 仍偏顿；
  /// 用户要求「尽量达到 8fps 刷新底部」，8fps 是下限，这里取 16ms(≈60fps)
  /// 让文本增长与滚动都跟手。合帧的意义是「一帧最多重画一次」，不是压低帧率。
  static const _coalesceStreamingMs = 16;

  /// 非流式（只是个别状态变化）时的合帧间隔，省电也省重建。
  static const _coalesceIdleMs = 50;

  /// 用户是否已经手动上滑离开底部（决定「回到底部」按钮是否浮现）。
  bool _awayFromBottom = false;

  // ------------------------------------- 会话头部自动化任务目录（B1 接线）

  /// 全量任务目录的本地快照（原版 useCatalog 读的那一份，ScheduleCatalogAction.tsx:48）。
  List<ScheduleRecordView> _scheduleRecords = const <ScheduleRecordView>[];

  /// 这份目录读的落定状态（原版 CatalogSnapshot.status，TSX:49 / :79 / :94）。
  ScheduleCatalogStatus _scheduleStatus = ScheduleCatalogStatus.loading;

  /// 正在删除的任务 id（原版 deleting，TSX:49 / :187）。
  final Set<String> _scheduleDeleting = <String>{};

  /// 目录清单展开着没有（原版 useState(open)，ScheduleCatalogAction.tsx:52）。
  bool _scheduleOpen = false;

  /// id -> 目录原样回包里的 updatedAt（ScheduleRecordView 不带这个字段，
  /// 删除时的 CAS 基线只能从原始回包取）。
  Map<String, String> _scheduleRawUpdatedAt = const <String, String>{};

  /// 上次拉目录时的会话 id：换会话就重拉一次。
  String? _scheduleSessionId;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onAnimTick);
    _client = widget.testClient ??
        DshClient(
          baseUrl: widget.baseUrl,
          bridgeTransport: widget.bridgeTransport,
        );
    _client.addListener(_onClientChanged);
    _scroll.addListener(_onScroll);
    _input.addListener(_onInputChanged);
    if (widget.testClient != null) {
      // 测试注入：不连内核（`_connect` 会真开 WebSocket / 做 cookie 交换）。
      // 还要把注入客户端已折叠的行画出来：
      //   * 同步草稿会话与目标（躲开「会话变了就重拉」那一支）；
      //   * 用一次客户端通知驱动首帧重建。
      _seenSessionId = _client.sessionId;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
      return;
    }
    // 把「连接源」交给 client：原版 `ConnectionController` 自己持有 source，
    // `reconnect()`（`dsh-client-connection/src/client/connection.ts:112-121`）
    // 是自我驱动的——置 connecting、丢在途 generation、重新开连接。
    // 这里 token 由 ChatPage 持有，所以把「怎么重连」以钩子形式注入，
    // 既复刻了那个所有权关系，又不动 token 归属。
    _client.reconnectHook = () async {
      final err = await _client.connect(widget.token);
      if (err != null) throw StateError(err);
    };
    _connect();
  }

  /// 字号轴（原版 body 上的 `--dsh-content-font-size` 一组）。
  ///
  /// 初值是原版出厂字号（14/11/13，`theme-settings.ts:67-69`），即 delta 0；
  /// 连上内核后由 [_applyStoredTheme] 用 `ui-theme` 里的用户值覆盖。
  FontScale _fonts = FontScale.defaults;

  /// 当前挂着的「覆盖路由」动画（推进设置页时 0→1，关掉时 1→0）。
  Animation<double>? _coveringAnimation;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 设置页是压在聊天页之上的路由：用户在设置里把字号改大后返回，
    // 聊天页这一帧不会自动重建，必须等覆盖路由的 secondaryAnimation
    // 回到 dismissed（= 上层路由已关闭）时重读一次设置。
    // 这是 Flutter 文档给的标准写法（src/widgets/routes.dart:2534-2539
    // 明确说明「想知道路由何时被遮挡，用 ModalRoute.secondaryAnimation」）。
    final Animation<double>? animation = ModalRoute.of(context)?.secondaryAnimation;
    if (identical(animation, _coveringAnimation)) return;
    _coveringAnimation?.removeStatusListener(_onCoveringChanged);
    _coveringAnimation = animation;
    _coveringAnimation?.addStatusListener(_onCoveringChanged);
  }

  /// 覆盖路由状态变化：关掉时重读设置（字号/外观改完立即生效，不用重启）。
  ///
  /// 还必须在同一次「回到聊天页」里刷新**模型目录**：设置页里新增/修改了
  /// provider 或 model 之后，内核的 `models/catalog`（或 `session/modelCatalog`）
  /// 才反映新条目，而本客户端的 `_modelOptions` 只在 connect 与 selectModel 时
  /// 加载（`client.dart:1248` 的 `_loadModels`）。早先这里只重读主题，于是新模型
  /// 要重启 App 才出现（真机 1.9.24 反馈）。
  void _onCoveringChanged(AnimationStatus status) {
    if (status != AnimationStatus.dismissed) return;
    unawaited(_applyStoredTheme());
    // 目录刷新与主题重读并行：都只是读内核状态，失败各自吞掉。
    unawaited(_refreshModelsAfterSettings());
  }

  /// 回到聊天页时刷新模型目录（真机 1.9.24：设置里加模型后菜单看不到）。
  ///
  /// 原版目录由宿主经 IPC 读取、`ModelSelect` 的 `reload()`（`ModelSelect.tsx:153-156`）
  /// 主动重拉；本内核不推设置变更事件，所以等价时机就是「覆盖路由关闭」。
  ///
  /// 只调 `reloadModels`，**不动** `selectModel`：当前会话已选的模型由内核的
  /// `session/selectModel` 热切换，目录的 `default` 是「当前选择」（内核
  /// `endpoints.cc:1219-1222` 的 `def.model = selected`），所以刷新目录不会把
  /// 用户的选择重置成别的模型。
  Future<void> _refreshModelsAfterSettings() async {
    if (_client.sessionId == null) return;
    await _client.reloadModels();
  }

  Future<void> _connect() async {
    final err = await _client.connect(widget.token);
    if (!mounted) return;
    if (err != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('连接失败: $err')),
      );
      return;
    }
    // 连上之后拉一次命令目录；失败不影响主流程（菜单为空即可）。
    final cmds = await _client.loadCommands();
    // 目标条要有数据才有意义，连上即拉一次。
    await _client.loadGoal();
    // 外观也要在启动时应用一次：内核存着上次的值（general.theme），
    // 不读的话重启后会退回 ThemeMode.system，表现成「设置没保存」。
    await _applyStoredTheme();
    // preset 也要读一次：首页胶囊显示内核当前的 agent-preset.default。
    await _loadAgentPreset();
    // 连上即有权限调 schedule/catalog：头部目录入口的数据一次拿齐。
    await _loadScheduleCatalog();
    if (!mounted) return;
    setState(() => _commands = cmds);
    // 出厂配置是空的：没有网关就没法对话。直接进引导页，
    // 而不是让用户在聊天框里撞一次「连接失败」才知道要配。
    if (await _needsModelSetup()) {
      if (mounted) _showOnboarding();
    }
  }

  /// 是否需要引导配置模型。
  ///
  /// 判定在 `dsh/model_setup.dart`（纯函数）：同时认旧版 `llm`/`models` 与当前
  /// host 的 `llm-pi-ai`/`llm-deepseek`/`agent-default-model`，避免已配好的远程
  /// 内核仍被弹引导页（引导页的 settings/update 会被 host 拒绝）。
  Future<bool> _needsModelSetup() async {
    try {
      final v = await _client.rpc('settings/describe', const {});
      final status = checkModelSetup(v);
      if (status.configured) {
        debugPrint('[model] 已配置（${status.source}），跳过引导页');
      }
      return !status.configured;
    } catch (_) {
      // 读不到设置时不要拦住用户——可能只是暂时失败。
      return false;
    }
  }

  /// 弹出引导页（全屏）。
  void _showOnboarding() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => OnboardingPage(
          client: _client,
          onDone: () {
            Navigator.of(context).pop();
            // 配置完立刻重连一次，让模型 chip 与设置都刷新。
            unawaited(_connect());
          },
        ),
      ),
    );
  }

  /// 读一次已存的设置并应用：外观（`general.theme`）与字号轴（`ui-theme`）。
  ///
  /// 只失败其中一项时不影响另一项：两次读同一个 describe 结果，各自 try 各自兜底。
  /// **每次重建现读**是这里的关键口径 —— 内核 `settings/update` 只落盘 + 回视图
  /// （`src/settings/endpoints.cc:200-218`），不向客户端推设置变更事件（全仓
  /// grep `PublishKernelDataChanged` 只有 session/title、turn/*、goal 三处），
  /// 所以「改完立即生效」只能由客户端在回到聊天页时重读实现。
  /// 统计展示档位（内核 `ui-chat.performance_usage`，两档见 [StatsMode]）。
  ///
  /// 由 [_applyStoredTheme] 与 describe 一起刷新，初始取内核默认 `detailed`
  /// （dsh-core-cpp/src/settings/endpoints.cc:362 的 defaults）。
  StatsMode _statsMode = StatsMode.detailed;

  /// 从 `settings/describe` 的返回体里读某个 namespace 的某个标量字段。
  ///
  /// 形状照内核 endpoints.cc 的 describe 返回：`{namespaces:[{ns,value,...}]}`。
  /// 找不到 namespace 或字段时返回 null，交给调用方兜底 —— 与
  /// FontScale.fromDescribe 的「找不到就出厂值」同一口径。
  static Object? _uiChatValue(Map<String, dynamic> describe, String field) {
    for (final item in (describe['namespaces'] as List? ?? const [])) {
      final ns = asMap(item);
      if (ns['ns'] != 'ui-chat') continue;
      return asMap(ns['value'])[field];
    }
    return null;
  }

  Future<void> _applyStoredTheme() async {
    Map<String, dynamic> describe;
    try {
      describe = await _client.rpc('settings/describe', const {});
    } catch (_) {
      // 读不到就保持现值（外观跟随系统、字号出厂档）。
      return;
    }
    if (!mounted) return;
    try {
      for (final item in (describe['namespaces'] as List? ?? const [])) {
        final ns = asMap(item);
        if (ns['ns'] != 'general') continue;
        final theme = asMap(ns['value'])['theme'];
        if (theme is String) dshThemeMode.value = themeModeOf(theme);
        break;
      }
    } catch (_) {
      // 外观读坏了不影响字号。
    }
    final FontScale fonts = FontScale.fromDescribe(describe);
    // 统计展示档位与字号同源：都从这一次 describe 结果里取。
    // 原版同样是「设置值 → 立即生效」（PerformanceUsagePolicy 订阅宿主设置，
    // 见 ui-chat/src/client/performance-usage.ts:11-30），
    // 本内核不推设置变更事件，所以每次重建现读。
    final mode = StatsMode.fromSetting(_uiChatValue(describe, 'performance_usage'));
    final fontsChanged = fonts != _fonts;
    final modeChanged = mode != _statsMode;
    if (fontsChanged || modeChanged) {
      setState(() {
        _fonts = fonts;
        _statsMode = mode;
      });
    }
  }

  /// 监听输入变化，维护斜杠命令菜单的可见性与过滤词。
  ///
  /// 触发条件（与原版 ui-input-trigger 一致）：
  ///   * 光标前的文本里最后一个 `/` 之后没有空白，且
  ///   * 该 `/` 位于行首或空白之后（避免把路径里的斜杠当命令）。
  void _onInputChanged() {
    // 推进组合态状态机（原版 ui-chat/src/client/keymap.ts:186-196 的两个 composition 监听）：
    // 输入法一上屏 composing 区间就闭合，这里记下闭合时刻，供紧随其后的
    // onSubmitted 判定「组合刚结束 10ms 内」的回车。
    _ime.onValueChanged(_input.value);
    final text = _input.text;
    final sel = _input.selection;
    final caret = sel.isValid ? sel.baseOffset : text.length;
    String? slashQuery;
    String? refQuery;
    if (caret >= 0 && caret <= text.length) {
      final before = text.substring(0, caret);
      // `/` 命令：斜杠后无空白，且斜杠在行首或空白后。
      final slash = before.lastIndexOf('/');
      if (slash >= 0) {
        final prefix = before.substring(slash + 1);
        final atBoundary = slash == 0 || RegExp(r'\s').hasMatch(before[slash - 1]);
        if (atBoundary && !RegExp(r'\s').hasMatch(prefix)) {
          slashQuery = prefix;
        }
      }
      // `@` 引用：规则同上（原版 `ui-input-trigger/detect.ts:20-30`）。
      final at = before.lastIndexOf('@');
      if (at >= 0) {
        final prefix = before.substring(at + 1);
        final atBoundary = at == 0 || RegExp(r'\s').hasMatch(before[at - 1]);
        if (atBoundary && !RegExp(r'\s').hasMatch(prefix)) {
          refQuery = prefix;
        }
      }
    }
    if (slashQuery == _slashQuery && refQuery == _refQuery) return;
    setState(() {
      _slashQuery = slashQuery;
      _slashIndex = 0;
      _refQuery = refQuery;
      _refIndex = 0;
    });
    // 引用菜单首次打开时拉候选（文件 + 会话）。
    if (refQuery != null && _references.isEmpty) _loadReferences();
  }

  /// 拉 `@` 引用候选：当前工作区目录 + 会话列表。
  ///
  /// 原版候选来自 `fileReferences` 与 `sessionReferenceResolver`
  /// （ui-reference/src/client/index.ts:109 与 :113），
  /// 内核没有这两个命名空间，改用 `directoryPicker/list` 列目录、本地会话表列会话。
  Future<void> _loadReferences() async {
    final items = <ReferenceItem>[];
    final root = _client.currentWorkspacePath;
    if (root != null && root.isNotEmpty) {
      final entries = await _client.listDirectory(root);
      for (final e in entries) {
        items.add(ReferenceItem(
          kind: e.isDirectory ? ReferenceKind.directory : ReferenceKind.file,
          id: e.path,
          label: e.name,
          description: root,
          isDirectory: e.isDirectory,
        ));
      }
    }
    for (final s in _client.sessions) {
      items.add(ReferenceItem(
        kind: ReferenceKind.session,
        id: s.id,
        label: s.label,
        description: s.cwd,
      ));
    }
    if (!mounted) return;
    setState(() => _references = items);
  }

  /// 正文选区里的「引用文本」：把选中片段作为引用块插进草稿
  /// （原版 `inputActions.insertQuote`，`facade.ts:244-250`；插入语义与
  /// 偏移校验见 `composer_quote.dart` 的 quoteInsertText / `draft.ts:48-51`）。
  void _insertQuoteFromSelection(String selected) {
    // 选区来自**会话正文**（气泡里选中的文字），与草稿不是同一个文档：
    // 原版的插入是把这段文本做成原子引用节点放到当前光标处（`facade.ts:244-250`
    // 的 insertQuote 只收 text，不收源文档区间）。所以这里在光标处插入一段
    // 临时草稿 —— 用 quoteInsertText 的同一套投影与偏移记录，不另造拼接规则。
    final int caret = _input.selection.isValid
        ? _input.selection.end
        : _input.text.length;
    final String head = _input.text.substring(0, caret);
    final String tail = _input.text.substring(caret);
    final QuoteInsertion? insertion = quoteInsertText(
      draft: ComposerDraft(text: '$head$selected$tail'),
      start: caret,
      end: caret + selected.length,
    );
    if (insertion == null) return;
    final QuoteInsertion result = insertion;
    _input.value = TextEditingValue(
      text: result.draft.text,
      selection: TextSelection.collapsed(offset: result.caret),
      composing: TextRange.empty,
    );
    _focus.requestFocus();
  }

  /// 选中一条命令：把输入框里的 `/前缀` 换成 `/名字 ` 并保持焦点。
  void _pickCommand(SlashCommand cmd) {
    final text = _input.text;
    final sel = _input.selection;
    final caret = sel.isValid ? sel.baseOffset : text.length;
    final before = text.substring(0, caret);
    final slash = before.lastIndexOf('/');
    if (slash < 0) return;
    final replaced = '${text.substring(0, slash)}/'
        '${cmd.name}${cmd.takesArgument ? ' ' : ''}'
        '${text.substring(caret)}';
    _input.value = TextEditingValue(
      text: replaced,
      selection: TextSelection.collapsed(
        offset: slash + 1 + cmd.name.length + (cmd.takesArgument ? 1 : 0),
      ),
      composing: TextRange.empty,
    );
    setState(() {
      _slashQuery = null;
      _slashIndex = 0;
    });
    _focus.requestFocus();
  }

  /// 选中一条技能：把输入框里的 `/前缀` 换成 `/名字 ` 并保持焦点。
  ///
  /// 落点逐字照原版 `onPick`（`dsh-client-ui-skill/src/client/index.ts:224-233`）：
  /// 「the pick lands plain text and the prompt ships the same literal」——
  /// 也就是只把 `'/name '` 这三个字符写进草稿，不做语义替换。
  void _pickSkill(String name) {
    final text = _input.text;
    final sel = _input.selection;
    final caret = sel.isValid ? sel.baseOffset : text.length;
    final before = text.substring(0, caret);
    final slash = before.lastIndexOf('/');
    if (slash < 0) return;
    final String insert = skillSlashPickText(name);
    final String replaced =
        '${text.substring(0, slash)}$insert${text.substring(caret)}';
    _input.value = TextEditingValue(
      text: replaced,
      selection: TextSelection.collapsed(offset: slash + insert.length),
      composing: TextRange.empty,
    );
    setState(() {
      _slashQuery = null;
      _slashIndex = 0;
    });
    _focus.requestFocus();
  }

  /// `+` 按钮：打开/关闭斜杠命令菜单（原版 `toggleCommandMenu`）。
  ///
  /// 原版菜单是「combobox over the editor」，打开时把光标位置作为锚点；
  /// 这里简化为「清空前缀后重新显示全部命令」，效果一致且不需要光标 API。
  void _toggleCommandMenu() {
    setState(() {
      if (_slashQuery != null) {
        _slashQuery = null;
      } else {
        _slashQuery = '';
        _slashIndex = 0;
        _refQuery = null;
      }
    });
  }

  /// 选中一条引用：把 `@前缀` 换成 `@路径 ` 并保持焦点。
  void _pickReference(ReferenceItem item) {
    final text = _input.text;
    final sel = _input.selection;
    final caret = sel.isValid ? sel.baseOffset : text.length;
    final before = text.substring(0, caret);
    final at = before.lastIndexOf('@');
    if (at < 0) return;
    final inserted = '@${item.id} ';
    final replaced =
        '${text.substring(0, at)}$inserted${text.substring(caret)}';
    _input.value = TextEditingValue(
      text: replaced,
      selection: TextSelection.collapsed(offset: at + inserted.length),
      composing: TextRange.empty,
    );
    setState(() {
      _refQuery = null;
      _refIndex = 0;
    });
    _focus.requestFocus();
  }

  /// 上一次见到的会话 id；用于在切会话后重新拉目标。
  String? _seenSessionId;

  /// 上一帧是否在流式输出；用于在轮次结束时重拉目标。
  bool _wasStreaming = false;

  /// 上一帧的轮次键；轮次变化即重拉目标。
  String _seenTurnKey = '';

  void _onClientChanged() {
    if (!mounted) return;
    // 会话变了就重拉目标：连上那一刻会话可能还没建好，
    // 只在 connect 后拉一次会漏掉所有后续（包括切会话）。
    final sid = _client.sessionId;
    if (sid != _seenSessionId) {
      _seenSessionId = sid;
      if (sid != null) unawaited(_client.loadGoal());
      unawaited(_switchDraftSession(sid));
    }
    // 一轮结束也重拉：目标可能在本轮里被创建、完成或清除
    // （模型跑 `/目标` 或外部客户端改过）。只在会话切换时拉是不够的。
    final streaming = _client.streaming;
    if (_wasStreaming && !streaming) unawaited(_client.loadGoal());
    _wasStreaming = streaming;
    // 轮次结束事件（turn/end）也会走这里；即使 streaming 标志没翻转，
    // 只要 turnKey 变了就说明进入新轮，顺手重拉一次目标。
    if (_client.turnKey != _seenTurnKey) {
      _seenTurnKey = _client.turnKey;
      unawaited(_client.loadGoal());
    }
    // 合帧：一帧最多重画一次。间隔按「是否在流式」分档：
    //   * 流式 16ms(≈60fps)：文本在逐字增长，压低帧率会看起来像一跳一跳；
    //   * 空闲 50ms：只是零散状态变化，没必要按帧率重画。
    if (_coalesce != null) return;
    final interval = _client.streaming
        ? _coalesceStreamingMs
        : _coalesceIdleMs;
    _coalesce = Timer(Duration(milliseconds: interval), () {
      _coalesce = null;
      if (!mounted) return;
      setState(() {});
      // 流式内容增长后：若处于跟随态，启动匀速追赶（不瞬跳）。
      _kickSmoothFollow();
      _followBottom();
    });
  }

  /// 切换草稿所属会话：先把当前文本写进**旧**会话的存档，再回灌**新**会话的。
  ///
  /// 原版 `apply.ts:370-384`：`from.draftSnapshot` 有内容才搬到 `next.setDraft`，
  /// 空草稿清空即可。写盘失败静默降级（`stores.ts:52-55` 的同一口径）。
  Future<void> _switchDraftSession(String? sid) async {
    final String? prev = _draftSessionId;
    if (prev != null && prev != sid) {
      final String text = _input.text;
      if (text.isNotEmpty) {
        await _draftStore.write(prev, ComposerDraft(text: text));
      }
    }
    if (!mounted || sid == null || sid == _draftSessionId) return;
    // 读盘前先记下「此刻输入框里是什么」：读的过程中用户可能已经在新会话里
    // 开始打字（或输入法正在组词），读完直接覆盖会把新输入整段冲掉。
    final String textBeforeRead = _input.text;
    final ComposerDraft saved = await _draftStore.read(sid);
    if (!mounted || _client.sessionId != sid) return;
    _draftSessionId = sid;
    // 只有「输入框仍与读盘前完全一致」时才回灌存档：
    //   * 用户已经动过 → 保留用户的新输入，不覆盖；
    //   * 原版同理（草稿回灌只在切换那一瞬间做，之后输入归用户）。
    if (_input.text != textBeforeRead) {
      _skillCatalog.warm(sid);
      return;
    }
    // 回灌期间不重算触发词：文本是整体替换，不是用户敲的。
    _input.removeListener(_onInputChanged);
    _input.value = TextEditingValue(
      text: saved.text,
      selection: TextSelection.collapsed(offset: saved.text.length),
    );
    _input.addListener(_onInputChanged);
    // 新会话的目录先预热一次（原版 `warm(session)`，
    // ui-skill/src/client/index.ts:185），
    // 不预热则首次按 `/` 时技能组是空的。
    _skillCatalog.warm(sid);
  }

  /// 吸附阈值：离底部多远算「已经离开」。
  ///
  /// 两个方向用**不同**阈值是有意的（滞回）：
  ///   * 离开：只要上翻超过 24px 就解除吸附。用户要求「上翻一点点就解除」，
  ///     而且 160px 的旧阈值意味着上翻半屏内都还在「贴底」，等于解不掉；
  ///   * 回来：要滑到 8px 以内才重新吸附，避免在边界上反复抖。
  /// 距底超过它就算「离开底部」（对应原版 24px 滞回）。
  static const double _detachPx = ChatPage.kConversationDetachPx;
  /// 距底不超过它就算「贴底」，切回对话时据此决定停在底部。
  static const double _attachPx = ChatPage.kConversationAttachPx;

  void _onScroll() {
    // 匀速追赶自己的位移不参与「用户是否上翻」的判定（见 `_followJumping`）。
    if (_followJumping) return;
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    if (!pos.hasContentDimensions) return;
    final gap = pos.maxScrollExtent - pos.pixels;
    // 用户自己把画面滑回底部（或程序性贴底）时，立刻恢复跟随态：
    // 早先只在滞回判定里按 `_attachPx` 翻回，而 `_awayFromBottom` 的翻回要等
    // 一次真正的滚动通知；用户在底部再拖一下反而可能被写成 true。
    if (!_userInteracting && gap <= _attachPx && _awayFromBottom) {
      setState(() => _awayFromBottom = false);
    }
    // **手指在屏上**时，」离底」不再等 24px 阈值：只要不在贴底位置就立刻脱离
    // 跟随（并停表）。用户一往下拖，下一帧追平位移就不会再来抢拖拽。
    if (_userInteracting) {
      final bool awayNow = gap > _attachPx;
      if (awayNow != _awayFromBottom) {
        setState(() => _awayFromBottom = awayNow);
      }
      if (awayNow) _stopFollowTicker();
      return;
    }
    // 滞回：已离开时用 attachPx 判回归，否则用 detachPx 判离开。
    final away = _awayFromBottom ? gap > _attachPx : gap > _detachPx;
    if (away != _awayFromBottom) {
      setState(() => _awayFromBottom = away);
    }
  }

  /// 问题 C：切视图时记住对话列表的滚动位置。
  ///
  /// 切到「轨迹/统计」后对话列表被卸载，`ListView` 的 `ScrollController` 失去
  /// client，切回来时 offset 归零 —— 用户看到「被拉到顶部」。这里在切走前记下
  /// pixels 与 maxScrollExtent：
  ///   * 原本贴底（距底 ≤ [kConversationDetachPx]）→ 记为「贴底」，切回后停在底部；
  ///   * 否则记住具体 offset，切回后先跳到那里（列表尚未构建时留待首帧后再跳）。
  /// 与原版的会话进入行为一致：进入会话默认在底部（`use-chat-scroll` 的
  /// stickToBottom），而用户自己上翻后的位置不丢。
  double? _restoredOffset;
  bool _restoreToBottom = false;
  bool _restoreScheduled = false;

  /// 测试入口：切视图 tab（0=对话 1=轨迹 2=统计）。
  ///
  /// 切视图会卸载/重建对话列表，用来验证「切回来滚动位置是否恢复」。
  @visibleForTesting
  void selectViewTabForTest(int i) => _selectViewTab(i);

  void _selectViewTab(int i) {
    if (i == _viewTab) return;
    if (_viewTab == 0) _rememberConversationScroll();
    setState(() => _viewTab = i);
    if (i == 0) _restoreConversationScroll();
  }

  void _rememberConversationScroll() {
    if (!_scroll.hasClients) return;
    final ScrollPosition pos = _scroll.position;
    if (!pos.hasContentDimensions) return;
    _restoreToBottom = pos.maxScrollExtent - pos.pixels <= _attachPx;
    _restoredOffset = pos.pixels;
  }

  /// 切回对话：等列表重新挂上 controller 后再恢复位置（首帧被调用时还没有 client）。
  void _restoreConversationScroll() {
    if (_restoreScheduled) return;
    _restoreScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _restoreScheduled = false;
      if (!mounted || !_scroll.hasClients) return;
      final ScrollPosition pos = _scroll.position;
      if (!pos.hasContentDimensions) return;
      if (_restoreToBottom) {
        _scroll.jumpTo(pos.maxScrollExtent);
        return;
      }
      final double offset = (_restoredOffset ?? 0).clamp(0, pos.maxScrollExtent);
      _scroll.jumpTo(offset);
    });
  }

  void _jumpToBottom() {
    if (!_scroll.hasClients) return;
    _scroll.animateTo(
      _scroll.position.maxScrollExtent,
      duration: reduceMotionOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 250),
      curve: Curves.easeOutCubic,
    );
  }

  /// 测试入口：关掉 post-frame 兜底补跳。
  ///
  /// 用来证明「同帧贴底」是滚动物理层独立做到的，而不是靠 post-frame 事后补位：
  /// 关掉之后贴底仍然成立，说明校正发生在布局阶段
  /// （[ScrollPhysics.adjustPositionForNewDimensions]），而不是下一帧的 jumpTo。
  @visibleForTesting
  void disableFollowBottomFallbackForTest() => _followBottomFallbackDisabled = true;

  /// post-frame 兜底是否被测试关掉（生产恒为 false）。
  bool _followBottomFallbackDisabled = false;

  /// 匀速追赶速度见 [ChatPage.kSmoothFollowPxPerSec]；这里只做类内别名。

  /// 匀速追赶用的 Ticker（每帧自己 `scheduleFrame`，见 [_followFrameActive]）。
  Ticker? _ticker;

  /// Ticker 回调：把 elapsed 交给 [_smoothFollowTick]。
  void _onAnimTick(Duration elapsed) => _smoothFollowTick(elapsed);

  Duration _followLastElapsed = Duration.zero;
  int _followTickGuardUs = 0;

  /// 是否正在做**程序性**贴底位移（匀速追赶自己调 `jumpTo`）。
  ///
  /// `jumpTo` 会同步触发 `_onScroll`，而 `_onScroll` 用「离底多远」判断用户是否上翻：
  /// 内容暴涨时追赶刚走一步，离底仍几百 px，就会被误判成「用户上翻」→ 置
  /// `_awayFromBottom` → Ticker 下一帧停表，追赶永远走不完（实测只走 1-2 步）。
  /// 所以程序性位移期间 `_onScroll` 直接返回，不碰「离底」状态机。
  bool _followJumping = false;

  /// 用户手指是否按在对话列表上 / 正在拖动。
  ///
  /// 1.9.45 实机：流式期间**根本拖不动**。根因在这一帧一帧的 `jumpTo`：
  /// `ScrollPosition.jumpTo` 先 `goIdle()` → `beginActivity(IdleScrollActivity)`
  /// → `_currentDrag?.dispose(); _currentDrag = null`，Scrollable 的 `_drag`
  /// 被置空后，该次拖拽后续的 `_handleDragUpdate` 全是 no-op。用户的拖拽在
  /// 累计越过 24px 脱离阈值之前就被下一帧追平位移掐死了。
  ///
  /// 所以：手指一按下去就**立刻**停跟随（不等 24px 阈值），拖拽期间一个
  /// `jumpTo` 都不发。
  bool _userTouching = false;

  /// 用户手指是否还在屏幕上（按压期间「内容增长也不跟随」）。
  bool get _userInteracting => _userTouching;


  /// 测试钩子：每帧追赶后的像素（只在本字段非空时回调；生产恒为 null）。
  void Function(double pixels)? _debugFollowTrace;

  /// 诊断钩子：每帧的 (elapsed, pixels, target)。
  void Function(Duration elapsed, double px, double max)? _debugFollowTickLog;

  /// 测试入口：挂上逐帧诊断回调。
  @visibleForTesting
  void traceFollowTickForTest(
      void Function(Duration elapsed, double px, double max) cb) {
    _debugFollowTickLog = cb;
  }

  /// 测试入口：挂上逐帧回调，用来证明「匀速步进 / 若干帧后收敛」。
  @visibleForTesting
  void traceFollowForTest(void Function(double pixels) cb) {
    _debugFollowTrace = cb;
  }

  /// 上一帧的进度（测试用：断言「每帧位移 ≤ 速度上限」）。
  int followTicks = 0;
  double lastFollowStepPx = 0;

  /// 当前用于追赶的**自适应**速度（px/秒）。由「内容增长速度」推出来：
  /// 输出快就追得快、慢就慢，停住时回落到 [ChatPage.kFollowMinPxPerSec]。
  double followSpeedForTest = ChatPage.kSmoothFollowPxPerSec;

  /// 内容增长速度的 EMA（px/秒），[ChatPage.kFollowSpeedEma] 平滑。
  double _contentRate = 0;
  final List<(int, double)> _rateWindow = <(int, double)>[];

  /// 每帧回调次数（含 dt<=0 的空转帧），诊断用。
  int followTicksSeen = 0;

  /// 「已贴底」空转帧数，诊断用。
  int followIdleFrames = 0;

  /// 确保匀速追赶在跑：没在跑就 `start()` 起来（Ticker 自己负责排帧）。
  void _ensureFollowTicker() {
    if (_followBottomFallbackDisabled) return;
    _ticker ??= createTicker(_onAnimTick);
    if (_followFrameActive && _ticker!.isActive) return;
    if (!_followFrameActive) {
      _followLastElapsed = Duration.zero;
      // Ticker 停过再 start，elapsed 从 0 重新计时；上一轮的速率窗口/EMA 用的是
      // 旧时间基，留着会让 nowUs - t0 为负 → rate 恒 0（重启后的首段输出不再
      // 加速）。所以重启时把速率状态一并清掉，重新从这次的时间基采样。
      _rateWindow.clear();
      _contentRate = 0;
    }
    _followFrameActive = true;
    _ticker!.start();
  }

  void _stopFollowTicker() {
    _followFrameActive = false;
    _followLastElapsed = Duration.zero;
    _ticker?.stop(canceled: true);
  }

  /// 贴底停表后的「帧后复查」是否已挂（去重，避免同帧重复注册）。
  bool _followRecheckScheduled = false;

  /// 贴底停表后的兜底：每个**实际产生的帧**结束后看一眼离底距离，>0.5 就把匀速
  /// 追赶重新拉起。它只用 addPostFrameCallback（不 scheduleFrame），所以内容
  /// 静止时不会有帧、也就不会回调 —— 不会回到「Ticker 每帧空转」的老问题；
  /// 而流式期间别的动画（思考块 shimmer 等）会产帧，复查照常生效。
  void _scheduleFollowRecheck() {
    if (_followRecheckScheduled) return;
    _followRecheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _followRecheckScheduled = false;
      if (!mounted || _awayFromBottom || _userInteracting) return;
      if (!_scroll.hasClients) return;
      if (_scroll.position.maxScrollExtent - _scroll.position.pixels <= 0.5) {
        // 仍贴底：继续挂着，等下一次（无客户端通知的）布局长高。
        _scheduleFollowRecheck();
        return;
      }
      _ensureFollowTicker();
    });
  }

  /// 匀速追赶的帧循环是否在跑。
  ///
  /// 用 [Ticker] 而不是 `addPersistentFrameCallback`：持久帧回调只在「帧被生产」
  /// 时触发，而内容静止的帧不会被生产 —— 正需要追的那几帧反而没有回调，
  /// 追赶会一步一停（实测 700 帧只走了两步）。Ticker 会自己 `scheduleFrame`，
  /// 保证「还有差距」时每帧都被调用。
  bool _followFrameActive = false;

  /// 测试用：当前的「上翻」状态（true = 已脱离跟随）。
  @visibleForTesting
  bool get awayFromBottomForTest => _awayFromBottom;

  /// 诊断用：匀速驱动是否在跑（测试读）。
  @visibleForTesting
  bool get followFrameActiveForTest => _followFrameActive;

  void _disposeFollowTicker() {
    _ticker?.dispose();
    _ticker = null;
    _followFrameActive = false;
    _followLastElapsed = Duration.zero;
  }

  /// 每帧匀速靠近 `maxScrollExtent`。
  ///
  /// 不变量：单帧位移 = `kSmoothFollowPxPerSec × dt`（有上限，绝不瞬跳）。
  /// 内容暴涨只是让「目标」更远，画面仍按同一速度追。
  void _smoothFollowTick(Duration elapsed) {
    followTicksSeen++;
    _debugFollowTickLog?.call(elapsed, followTicksSeen.toDouble(), 0);
    // **一帧只跑一次**：同一帧内可能有多个入口调用本方法，重复会让 dt 归零/为负，
    // 步长忽大忽小（实测：dt 出现 0 与 -0.224）。
    final int now = elapsed.inMicroseconds;
    if (now == _followTickGuardUs) return;
    _followTickGuardUs = now;
    if (!mounted) return;
    final double dt = (elapsed - _followLastElapsed).inMicroseconds / 1e6;
    _followLastElapsed = elapsed;

    if (!_scroll.hasClients) return;
    final ScrollPosition pos = _scroll.position;
    if (!pos.hasContentDimensions) return;
    final double target = pos.maxScrollExtent;
    final double gap = target - pos.pixels;
    if (_awayFromBottom) {
      // 用户上翻：立刻停止跟随（滞回口径不变）。
      _stopFollowTicker();
      return;
    }
    if (gap <= 0.5) {
      followIdleFrames++;
      // 已贴底：**停表**（1.9.46 回归修复）。
      //
      // 早先这里只 return 不 stop，Ticker 会一直 active：Ticker 自己每帧
      // scheduleFrame，于是发生过一次流式之后整个 app 永远 60fps 空转
      // （工具执行/空闲期 hasScheduledFrame 恒真、transientCallback 常驻），
      // 低端机耗电发热掉帧。贴底时没有要追的位移，没有理由继续排帧。
      if (gap > 0) _followJump(pos, target);
      // 不是 `_followJump` 起的程序性 jumpTo（回到底部按钮 / 切视图恢复 / 测试的
      // `ctrl.jumpTo`）也会在越界时留下回弹仿真；贴底停表后没有每帧 jumpTo 去
      // dispose 它，它下一帧的 setPixels 会在 `_onScroll` 里把「离底 34px」误判成
      // 用户上翻（实测拖拽回归用例「回到底部恢复跟随」因此失败）。收成 idle。
      if (!_userInteracting && pos is ScrollPositionWithSingleContext) pos.goIdle();
      _stopFollowTicker();
      // 内容也可能在**没有客户端通知**的帧里长高（Markdown 异步排版、字体加载）：
      // 留一个「帧后再看一眼」的钩子（它自己不排帧，静止时零开销），gap 再出现
      // 时把表重新拉起。不能用 _kickSmoothFollow 代替：那个会立刻重启 Ticker。
      _scheduleFollowRecheck();
      return;
    }
    // （Ticker 自己每帧 scheduleFrame；这里只保证 active 标记还在。）
    // 首帧 dt==0：**按一帧**走（否则「刚拉起表 → 上一帧就已贴底 → 又停表」的
    // 循环让追赶永远停在原地）。dt<0 视为整帧跳过。
    if (dt < 0) return;
    final double dtEff = dt > 0 ? dt : 1 / 60.0;
    // 自适应速度：按最近 `kFollowRateWindowSec` 内 maxScrollExtent 的净增长算
    // 「模型输出速度」，再用 EMA 平滑；夹在 [min, max] 之间。
    final double speed = _updateFollowSpeed(elapsed.inMicroseconds, target, dtEff);
    final double step = speed * dtEff;
    followTicks++;
    lastFollowStepPx = step;
    _followJump(pos, gap < step ? target : pos.pixels + step);
    _debugFollowTickLog?.call(elapsed, pos.pixels, target);
    _debugFollowTrace?.call(pos.pixels);
    // ignore: avoid_print
  }

  /// 根据「内容增长速度」更新自适应跟随速度，返回本次使用的速度（px/秒）。
  ///
  /// * 速率取窗口内 `maxScrollExtent` 的**净增长 / 时长**（抵消逐帧差分噪声），
  ///   再用 [ChatPage.kFollowSpeedEma] 做 EMA；
  /// * 目标速度 = 速率 × [ChatPage.kFollowSpeedScale]，夹在
  ///   [ChatPage.kFollowMinPxPerSec]（停住时仍收敛到底）与
  ///   [ChatPage.kFollowMaxPxPerSec]（暴涨也不瞬跳）之间。
  double _updateFollowSpeed(int nowUs, double maxExtent, double dtEff) {
    _rateWindow.add((nowUs, maxExtent));
    final int horizonUs =
        (ChatPage.kFollowRateWindowSec * 1000000).round();
    while (_rateWindow.length > 2 &&
        nowUs - _rateWindow.first.$1 > horizonUs) {
      _rateWindow.removeAt(0);
    }
    double rate = 0;
    if (_rateWindow.length >= 2) {
      final (int t0, double m0) = _rateWindow.first;
      final double secs = (nowUs - t0) / 1000000.0;
      if (secs > 0) rate = (maxExtent - m0) / secs;
    }
    if (rate < 0) rate = 0; // 内容变短（收起思考块等）不算「输出加速」
    _contentRate = _contentRate == 0
        ? rate
        : _contentRate + (rate - _contentRate) * ChatPage.kFollowSpeedEma;
    double speed = _contentRate * ChatPage.kFollowSpeedScale;
    if (speed < ChatPage.kFollowMinPxPerSec) speed = ChatPage.kFollowMinPxPerSec;
    if (speed > ChatPage.kFollowMaxPxPerSec) speed = ChatPage.kFollowMaxPxPerSec;
    followSpeedForTest = speed;
    return speed;
  }

  /// 抬手/取消：手势结束。是否恢复跟随由 `_onScroll` 按离底距离决定
  /// （仍在原位或向上滑都不跟；滑回底部附近才恢复）。
  void _releaseTouch() {
    if (!_userTouching) return;
    _userTouching = false;
    _onScroll();
    _kickSmoothFollow();
  }

  /// 程序性贴底位移：期间 `_onScroll` 不参与「用户是否上翻」的判定。
  void _followJump(ScrollPosition pos, double to) {
    // 用户手指在屏上（按下/拖动/惯性抬手前）一律不位移：`jumpTo` 会把
    // Scrollable 的当前 drag 对象 dispose 掉，之后整个拖拽手势作废。
    if (_userInteracting) return;
    _followJumping = true;
    try {
      pos.jumpTo(to);
      // `jumpTo` 结尾会 `goBallistic(0)`：若此刻越界（贴底时内容刚缩短/回弹 1-2px），
      // 会起一个回弹仿真。它下一帧 `setPixels` → `_onScroll` 时 `_followJumping` 已
      // 复位，会被当成「用户上翻」→ 停表、之后再也不跟。程序性贴底不需要惯性，
      // 显式收成 idle。
      if (pos is ScrollPositionWithSingleContext) pos.goIdle();
    } finally {
      _followJumping = false;
    }
  }

  /// 内容增长 / 客户端更新后：确保匀速追赶在跑（不直接跳）。
  void _kickSmoothFollow() {
    // 手指在屏上时不跟随（否则下一帧的 `jumpTo` 会把正在进行的拖拽掐死）。
    if (_userInteracting) return;
    if (_awayFromBottom || !_scroll.hasClients) return;
    _ensureFollowTicker();
    // 布局也可能在**没有**客户端更新的帧里发生（Markdown 异步排版、思考块动画
    // 追高、系统字体加载），所以跟随态下每帧结束后再看一眼，确保驱动在跑。
    // 驱动已在跑时这个 hook 是 O(1)，不会引起额外重建。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _userInteracting) return;
      if (_awayFromBottom || !_scroll.hasClients) return;
      if (_scroll.position.maxScrollExtent - _scroll.position.pixels <= 0.5) return;
      _ensureFollowTicker();
    });
  }

  /// 跟随到底部：用户没主动上滚时自动贴底。
  ///
  /// 用 jumpTo 而不是 animateTo：流式期间要频繁贴底，animateTo 会不断打断
  /// 上一段动画，反而制造抖动和额外帧。
  ///
  /// 流式期间的**同帧**贴底已由滚动物理层负责（见 [_BottomStickyPhysics]），
  /// 所以这里正常情况下是 no-op；保留它作为轮末 / 首帧建列表 / 切视图恢复时的兜底。
  void _followBottom() {
    if (_followBottomFallbackDisabled) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _userInteracting) return;
      if (!_scroll.hasClients) return;
      final pos = _scroll.position;
      if (!pos.hasContentDimensions) return;
      // 吸附条件是「用户没有主动上翻」。
      //
      // 旧实现是 (atBottom - 80px) || _sending —— 后者让 _sending 期间
      // **无条件**贴底，用户上翻立刻被拽回；前者 80px 容差又宽到上翻半屏
      // 都还在「底部」。两条叠加的净效果就是「上翻一点点解除不了吸附」。
      // 现在只认 _awayFromBottom（它由 _onScroll 用 24px 滞回维护）。
      // 1.9.44：不再直接 jumpTo 贴底，改为让匀速追赶在跑（观感匀速上滑）。
      _kickSmoothFollow();
    });
  }

  /// 对话列表的滚动物理层实例：内容变高时**当帧**贴底。
  ///
  /// 判定跟随与否由外部注入（读 `_awayFromBottom`），物理层自己不持有 UI 状态。
  /// 原因与约束见 [_BottomStickyPhysics]。
  ScrollPhysics _bottomStickyPhysics() =>
      _BottomStickyPhysics(follow: () => !_awayFromBottom);

  @override
  void dispose() {
    _coveringAnimation?.removeStatusListener(_onCoveringChanged);
    _coalesce?.cancel();
    _disposeFollowTicker();
    _scroll.removeListener(_onScroll);
    _input.removeListener(_onInputChanged);
    _client.removeListener(_onClientChanged);
    _client.reconnectHook = null;
    _client.dispose();
    _skillCatalog.dispose();
    _input.dispose();
    _scroll.dispose();
    _focus.dispose();
    super.dispose();
  }


  /// 目标条的错误槽位（原版 `actionError`，`GoalBar.tsx:47,70,100,140`）。
  ///
  /// 原版把写操作失败**内联在目标条里**（红色 12/20 单行省略），不弹浮层。
  /// 早先 Flutter 版没有槽位，只能退回 SnackBar（task-112 报告第 3 条遗留）；
  /// 这里补上槽位，形态对齐原版。
  String? _goalError;

  /// 目标写操作是否在途：原版 pending 期间所有按钮 disabled（`GoalBar.tsx:107,155,163`）。
  bool _goalBusy = false;

  /// 跑一次目标写操作：挡住连点、清旧错误、失败时提示。
  ///
  /// 原版 `runAction`（`GoalBar.tsx:62-72`）用 `pendingRef` 挡住「同一次渲染窗口
  /// 里的第二次点击」。Flutter 的 setState 也要下一帧才生效，所以这里用同步赋值
  /// 的 [_goalBusy] 做同一件事，而不是等状态刷新。
  Future<void> _runGoalAction(
    String prefix,
    Future<String?> Function() action,
  ) async {
    if (_goalBusy) return;
    _goalBusy = true;
    if (mounted) setState(() => _goalError = null);
    try {
      final err = await action();
      if (!mounted) return;
      if (err != null) _showGoalFailure(prefix, err);
    } finally {
      if (mounted) setState(() => _goalBusy = false);
    }
  }

  /// 编辑目标：弹一个输入框，提交走 `goals/edit`（没有目标时走 `goals/create`）。
  Future<void> _editGoal(DshPalette pal) async {
    final controller = TextEditingController(text: _client.goal?.objective ?? '');
    // 对话框关闭后必须释放（审计 #25：每次点「编辑目标」都新建一个 controller）。
    final String? text;
    try {
      text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('目标'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 3,
          minLines: 1,
          decoration: const InputDecoration(hintText: '这次会话要达成什么？'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
      );
    } finally {
      // 对话框已关闭：临时 controller 必须释放（审计 #25）。
      controller.dispose();
    }
    if (text == null || text.isEmpty) return;
    final op = _client.goal == null ? 'create' : 'edit';
    await _runGoalAction(
      '保存目标失败',
      () => _client.mutateGoal(op, {'objective': text}),
    );
  }

  /// 暂停 / 恢复目标。
  ///
  /// 用 [GoalInfo.isPaused] 判会漏掉 blocked：内核只允许 active -> paused
  /// （`agent_ops.cc:1309-1311`），blocked 阶段该做的是 resume
  /// （`agent_ops.cc:1351-1354` 的 resumable 集合是 paused+blocked）。
  /// 原版同理：resume = phase !== 'active' || disarmed（`GoalBar.tsx:132`）。
  Future<void> _toggleGoal() async {
    final goal = _client.goal;
    if (goal == null) return;
    final resumable = goal.isPaused || goal.isBlocked;
    await _runGoalAction(
      '切换目标状态失败',
      () => _client.mutateGoal(resumable ? 'resume' : 'pause', const {}),
    );
  }

  // 目标「完成」与「标记受阻」的入口已移除（2026-12-04）。
  //
  // 原因：原版 GoalBar 非编辑态只有三个按钮 —— action.edit / action.clear /
  // (pause|resume)（dsh-client-ui-goal/src/client/GoalBar.tsx:145-165），
  // 且该插件用到的 Remote 全集是 goals.get / edit / pause / resume / clear
  // （src/client/index.ts 的 ctx.remote.goals.*）——**没有 complete、没有 block**。
  // 也就是说桌面 UI 从不给用户这两个入口。
  //
  // 我们在窄屏上各加了一颗，实测把目标正文挤到只剩 43px（标签 79 + 正文 43 +
  // 5 个按钮各 24 = 242px / 屏宽 320），正文被截成 "finish..."。已按原版恢复成
  // 三个按钮。
  //
  // 两个 RPC（goals/complete、goals/block）在端点层仍然保留：内核的轮次耗尽
  // 自动 block（engine.cc 的 GoalRoundBudgetExhausted 分支）与模型侧调用都要用，
  // 只是人不再从目标条上点。
  /// 清除目标。
  Future<void> _clearGoal() async {
    await _runGoalAction(
      '清除目标失败',
      () => _client.mutateGoal('clear', const {}),
    );
  }

  /// 目标写操作失败时的提示。
  ///
  /// CAS 冲突（内核 `GOAL_STALE_REVISION`）要区别对待：[DshClient.mutateGoal]
  /// 已经重拉过 `goals/get` 并返回一句完整的用户可读说明（「目标已被别处
  /// 修改，已刷新为最新状态，请重试」），这里**不再**给它套
  /// 「保存目标失败:」前缀，否则读起来像是另一种错误；其余失败保持原样。
  ///
  /// 原版把失败内联在目标条里（`ui-goal/src/client/GoalBar.tsx:70,140` 的
  /// `actionError`）。这里**两条通道都走**：
  ///   1. 内联槽位 [_goalError] —— 对齐原版形态，目标条在屏幕上时用户就看得见；
  ///   2. SnackBar —— 目标条可能因为「完成后整条消失」而不在屏幕上
  ///      （`GoalBar.tsx:87`），那时内联槽位没人看得到，失败就会被吞掉。
  /// 两条都用同一段文案，不会出现两种说法。
  void _showGoalFailure(String prefix, String err) {
    final conflict = _client.takeGoalConflict();
    final text = conflict ? err : '$prefix: $err';
    setState(() => _goalError = text);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text)),
    );
  }

  /// 提交审批结果。
  Future<void> _answerApproval(bool allow) async {
    final err = await _client.answerApproval(allow);
    if (!mounted || err == null) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('提交审批失败: $err')),
    );
  }

  /// 提交问答答案。抽成方法是为了在 `mounted` 检查后仍能安全用 context。
  Future<void> _submitAnswers(Map<String, List<String>> selected) async {
    final err = await _client.answerQuestions(selected);
    if (!mounted || err == null) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('提交答案失败: $err')),
    );
  }

  /// 发送草稿。
  ///
  /// [fromEnter] 表示这次提交来自输入法的确认键/回车，而不是发送按钮：
  /// 只有键盘手势需要过 IME 守卫。原版就是这个分工 —— 回车在 keymap
  /// （ui-chat/src/client/keymap.ts:265-269）里判组合态，而发送按钮走 InputBar.tsx:406 的
  /// `keyboard.submit(primarySubmitMode, 'click')`，不判组合态。
  Future<void> _send({bool fromEnter = false}) async {
    // 输入法组合态守卫（原版 ui-chat/src/client/keymap.ts:52-56 / :265-269）：组合中的回车是
    // 「上屏候选词」，原版在这里既不提交也不换行，只消费掉这一下回车。
    // 判定顺序同原版：先看 isComposing，再看组合刚结束的 10ms 宽限窗口。
    if (fromEnter && _ime.isComposing(_input.value)) {
      // 原版这一下回车既不 preventDefault 也不动焦点（ui-chat/src/client/keymap.ts:265-269），
      // 用户选完候选词接着打字。Flutter 的 done/newline 动作会先
      // `focusNode.unfocus()`（editable_text.dart:3984-3997）再回调，
      // 这里按 EditableText 注释里承认的做法把焦点要回来
      // （editable_text.dart:4025-4033：「in case the developer cancelled the
      // focus change in the onSubmitted callback by focusing this input field
      // again, reset the soft keyboard」）。注意随之而来的
      // `_scheduleRestartConnection()`（:4035-4037）会重建输入连接，对安卓
      // 而言就是输入法重启一次——这是 Flutter 侧没有 preventDefault 抓手
      // 的代价，见报告「未确定项」。
      _focus.requestFocus();
      return;
    }
    final text = _input.text.trim();
    // r3z：附件草稿。发送前必须全部上传成功（内核不收半成品）；
    // 正文为空时只要有已上传附件就允许发（纯附件消息）。
    final ComposerAttachmentDraft draft = _attachmentDraft;
    final List<AttachmentBlock> blocks = draft.readyBlocks;
    if (text.isEmpty && blocks.isEmpty) return;
    if (draft.hasUploading) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('附件还在上传，请稍候')),
      );
      return;
    }
    if (_sending) return;
    // 草稿在**发送成功后**才清空。早期版本先 clear 再 await，
    // 网络失败时用户输入直接丢失（原版也是保留草稿可重提）。
    setState(() => _sending = true);
    final err = await _client.send(text, attachments: blocks);
    if (!mounted) return;
    setState(() => _sending = false);
    if (err != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('发送失败: $err')),
      );
    } else {
      _input.clear();
      // 附件草稿随正文一起清空（原版发送成功后 composer 的 attachments 归零）。
      draft.clear();
      // 提交即清空草稿：存档同步删档（原版提交后草稿为空，
      // `bindDraftPersistence` 写的也是空快照，`composer_draft.dart:78-85` 会删文件）。
      final String? sid = _draftSessionId;
      if (sid != null) unawaited(_draftStore.write(sid, ComposerDraft.empty));
      // 发完立刻重拉一次：目标可能刚被命令或模型建立。
      unawaited(_client.loadGoal());
    }
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    final rows = _client.rows;

    return Scaffold(
      key: _scaffoldKey,
      // 侧栏不再常驻：用顶部按钮或左缘横滑把它「虚化划出」。
      // 具体交互见 lib/ui/sliding_sidebar.dart。
      body: SafeArea(
        // 宽屏（平板）把会话列表做成常驻左列；窄屏仍是可划出的抽屉。
        // 用整屏宽判（常驻侧栏会让出 280px 的内容列，见 kTabletBreakpoint）。
        child: LayoutBuilder(
          builder: (BuildContext _, BoxConstraints page) {
            final bool wide = page.maxWidth >= ChatMetrics.kTabletBreakpoint;
            _wideLayout = wide;
            return SlidingSidebar(
              key: _sidebarKey,
              persistent: wide,
              persistentWidth: ChatMetrics.kPersistentSidebarWidth,
              panel: (_) => SessionDrawer(client: _client),
          // 宽度轴在内容列里算：原版这些变量由 .body 发布，
          // 只有内容列的宽度参与推导，侧栏的宽度不算进去。
          child: Stack(
            children: <Widget>[
              Positioned.fill(
                child: LayoutBuilder(
                builder: (context, c) {
                  // 字号轴随宽度一起进 metrics：两者在原版同属 body 的变量组。
                  final metrics =
                      ChatMetrics.forWidth(c.maxWidth, fonts: _fonts);
                  return ChatMetricsScope(
                    metrics: metrics,
                    child: Column(
                      // stretch：输入卡与消息列都要吃满内容列宽，
                      // 否则 Column 按子项固有宽度收缩，卡片会变窄并偏右。
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // hero 阶段没有顶栏（原版 headerBlank：min-height 0、无分隔线），
                        // 有内容后才出现标题行与视图 tab 行。
                        if (rows.isNotEmpty) ...[
                          // 标题行与 tab 行合成一整块，分隔线只在整块底部画一次。
                          Container(
                            decoration: BoxDecoration(
                              border: Border(
                                bottom: BorderSide(
                                  color: pal.borderL3,
                                  width: 0.5,
                                ),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _header(pal, metrics),
                                Padding(
                                  padding: const EdgeInsets.only(top: 10),
                                  child: ViewTabs(
                                    labels: const ['对话', '轨迹', '统计'],
                                    active: _viewTab,
                                    pal: pal,
                                    onSelect: _selectViewTab,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        Expanded(
                          child: Stack(
                            children: [
                              Positioned.fill(
                                child: rows.isEmpty
                                    ? _hero(pal, metrics)
                                    // 视图 tab：0 = 对话，1 = 轨迹，2 = 统计。
                                    // 原版是同一会话的多个视图，共用 header 与
                                    // composer，只换中间内容。
                                    : (_viewTab == 0
                                        ? _list(rows, pal, metrics,
                                            running: _client.streaming)
                                        : _viewTab == 1
                                            ? TrajectoryView(
                                                rows: _client.trajectoryRows,
                                                pal: pal,
                                                metrics: metrics,
                                              )
                                            : _statsView(pal)),
                              ),
                              _toBottom(pal),
                              // 轮次导航轨道 —— 原版 TurnNavigator 是 transcript 的
                              // **兄弟节点**（ChatView.tsx:231-241），叠在列表右侧。
                              // 原版要求 `items.length >= 2` 才画（:227）。
                              //
                              // 数据源照原版 `turn-rail-items.ts:63-89`：每一轮来自
                              // Host 的 `turnOutline` 投影（标题/预览 + turn/start 的 seq
                              // 锚点），已载入窗口的行再补充更丰富的预览与 loaded 锚点。
                              // 本内核不推 projection，所以客户端按原版同一套 apply 规则
                              // 折一份（lib/dsh/turn_outline.dart），两者在
                              // `DshClient.turnRailItems` 里合并 —— 不再是「按 turnId 反推
                              // 的占位刻度」。
                              if (_viewTab == 0 && rows.isNotEmpty)
                                TurnNavigator(
                                  items: _client.turnRailItems,
                                  activeTurn: _client.turnRailItems.isEmpty
                                      ? null
                                      : _client.turnRailItems.last.turn,
                                  // composerHeight 由当前输入区实际高度给：
                                  // 原版读 --dsh-composer-height（ConversationRoot 的
                                  // seat observer 发布），本客户端没有那条观察链，
                                  // 所以传实测值而不是照抄 152px 兜底。
                                  composerHeight: _lastComposerHeight,
                                  onNavigate: (item) => _jumpToTurn(item.turn),
                                ),
                            ],
                          ),
                        ),
                        // 作业段：原版挂在会话面板里，没有作业时整段不渲染。
                        // 内核的 job/list 当前恒空，接上 shell.cc 后自动出现。
                        JobsPanel(key: _jobsKey, pal: pal, client: _client),
                        // 任务清单 dock —— 原版 `conversation.input.dock` 里 **order 0**
                        // 的那一项（`TodoPanel.tsx:112-119` 的 register，id 'todo'、order 0）；
                        // 同槽里 QueueDock 是 order 20（QueueDock.tsx:397-401），
                        // 所以 todo 条永远排在队列条**上方**、也排在目标条（ui-goal
                        // order 10，`dsh-client-ui-goal/src/client/index.ts:102-106`）之上。
                        // 槽的渲染位置本身在输入卡之前（`ConversationContent.tsx:169`）。
                        //
                        // 数据：`_client.todos` 由 todo/write 事件按原版投影规则折叠
                        // （整份替换、turn/start 清空、turn/end 保留），清单为空/null 时
                        // 组件自己返回零高度（TodoPanel.tsx:67 的 `if (todos.length === 0) return null`）。
                        TodoPanel(
                          todos: _client.todos ?? const <TodoItem>[],
                          pal: pal,
                        ),
                        // 目标条：原版浮在输入卡上方（`conversation.input.dock` 槽）。
                        //
                        // complete 时整条不渲染（原版 `GoalBar.tsx:87`：complete 的
                        // 目标没有条），所以这里先按 [GoalInfo.isComplete] 过滤，
                        // 不让「已完成」以一条滞留的条留下来。
                        if (_client.goal != null && !_client.goal!.isComplete)
                          GoalBar(
                            pal: pal,
                            goal: _client.goal!,
                            busy: _goalBusy,
                            actionError: _goalError,
                            onEdit: () => _editGoal(pal),
                            onTogglePause: () => _toggleGoal(),
                            onClear: () => _clearGoal(),
                          ),
                        // 工具审批面板：沙箱拒绝时弹（与问答同为瀑布请求）。
                        if (_client.pendingApproval != null)
                          ApprovalPanel(
                            request: _client.pendingApproval!,
                            pal: pal,
                            onAnswer: _answerApproval,
                          ),
                        // 交互问答面板：浮在输入卡上方（原版也是 overlay 形态）。
                        if (_client.pendingQuestion != null)
                          QuestionPanel(
                            pending: _client.pendingQuestion!,
                            pal: pal,
                            remainingMs: _client.questionRemainingMs,
                            onSubmit: _submitAnswers,
                            onDismiss: _client.dismissQuestion,
                          ),
                        // 空态下输入卡在 hero 里（原版就是这个结构：
                        // 斜杠命令菜单：浮在输入卡上方，与问答面板同一层。
                        // `@` 引用菜单：与斜杠菜单互斥（同一时刻只会有一个触发符）。
                        if (_refQuery != null && _references.isNotEmpty)
                          ReferenceMenu(
                            pal: pal,
                            items: _references,
                            query: _refQuery!,
                            activeIndex: _refIndex,
                            onPick: _pickReference,
                          ),
                        // `/` 菜单：命令组 + 技能组（原版两源同一 listbox，
                        // 组标题取 `slash.menu` 字典：'command'→指令、'skill'→技能，
                        // `ui-input-trigger/src/client/locales.ts:9-10`）。
                        // 两边都为空时组件自己零高度（原版 README「静默丢弃该菜单组」）。
                        if (_slashQuery != null)
                          SkillSlashMenu(
                            pal: pal,
                            commands: _commands,
                            skillCandidates: _skillCandidates(),
                            query: _slashQuery!,
                            activeIndex: _slashIndex,
                            onPickCommand: _pickCommand,
                            onPickSkill: _pickSkill,
                            // r3z：`+` 菜单里的「选择图片 / 选择文件」。
                            // 只在真的能用（会话就绪）时列出，点了开原生选择器。
                            attachments: _client.sessionId == null
                                ? const <SkillSlashAttachment>[]
                                : const <SkillSlashAttachment>[
                                    SkillSlashAttachment.image,
                                    SkillSlashAttachment.file,
                                    // r6 SAF：把文件复制进工作区 `_grants/`，给 agent 读。
                                    SkillSlashAttachment.grant,
                                  ],
                            onPickAttachment: _pickAttachments,
                          ),
                        // hero 阶段 composer 居中，有内容后才 dock 到底部）。
                        if (rows.isNotEmpty) _composer(pal, metrics),
                      ],
                    ),
                  );
                },
                ),
              ),
              // 会话恢复卡（原版 `session-auto-resume` 的 `shell.overlay` 条目，
              // `RecoveryCard.module.css:1-33`：窗口右上、标题栏下 84px，
              // 窄屏 <480px 横跨窗口）。只覆盖右上角，不吃侧栏手势。
              //
              // 三条硬约束（1.9.16 真机回归逐条对出来的）：
              //   * 不给 width/bottom，也不给 double.infinity：满屏定位会给子级带来
              //     紧约束 infinity，内部 Transform 算出非法矩阵（logcat 刷
              //     "TransformLayer is constructed with an invalid matrix"，卡片画成碎块、
              //     顶栏被挤到屏外）；
              //   * 命中只发生在**面板本体**：卡片内部用 AcceptPointer 包住面板，
              //     面板外面那圈 84/12/16 留白由 Padding 的 IgnorePointer 忽略，
              //     空视图时整块收缩为 SizedBox.shrink；卡片之外照旧落到
              //     会话列表 / 抽屉。（注意不能再把 IgnorePointer 套在卡片外层：
              //     那样连面板自己也收不到点击，关闭按钮点了没反应。）
              Positioned(
                top: 0,
                right: 0,
                child: RecoveryCard(
                  view: _client.autoResumeView,
                  onDecide: _client.decideAutoResume,
                  onOpenSession: _openAutoResumeSession,
                ),
              ),
              // hero 态（没有会话内容）时，原版顶栏是 headerBlank：高度 0，
              // 但侧栏/右栏按钮仍然要能点到。所以这里单独铺一条 44 高的
              // 点击条，只有这两个按钮，不画标题也不画 tab。
              if (rows.isEmpty)
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  height: 44,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(4, 4, 8, 0),
                    child: Row(
                      children: <Widget>[
                        ?_maybeSidebarButton(pal),
                        const Spacer(),
                        _rightPanelButton(pal),
                      ],
                    ),
                  ),
                ),
            ],
          ),
            );
          },
        ),
      ),
    );
  }

  /// 恢复卡上点会话名：打开它（原版 `mount.ts:67` 的
  /// `ctx.uiWorkspace.openSession(sessionId)`）。
  ///
  /// 本端等价物是聊天页既有的「切到某个会话」路径（与侧栏点会话同一个入口）；
  /// 找不到该会话时什么都不做，不弹假错误。
  ///
  /// 与面包屑点会话同一入口（[DshClient.switchSession]），失败提示同款。
  Future<void> _openAutoResumeSession(String sessionId) async {
    if (sessionId == _client.sessionId) return;
    final err = await _client.switchSession(sessionId);
    if (!mounted || err == null) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('打开会话失败: $err')),
    );
  }

  /// 侧栏开关（原版窄屏的侧栏按钮在 rail 的 logo 上；rail 撤掉后放这里）。
  Widget _sidebarButton(DshPalette pal) {
    return Pressable(
      scale: 0.9,
      child: GestureDetector(
        key: const ValueKey('header-sidebar'),
        onTap: _toggleSidebar,
        behavior: HitTestBehavior.opaque,
        child: SizedBox(
          width: 32,
          height: 32,
          child: Icon(Icons.menu, size: 16, color: pal.labelSecondary),
        ),
      ),
    );
  }

  /// 右侧栏入口：原版窄屏 header 右上角 28×28 的 ExpandButton
  /// （ExpandButton.tsx:35-56，图标是镜像的 panel-left）。
  Widget _rightPanelButton(DshPalette pal) {
    return Pressable(
      scale: 0.9,
      child: GestureDetector(
        onTap: _openRightPanel,
        behavior: HitTestBehavior.opaque,
        child: SizedBox(
          width: 28,
          height: 28,
          child: Transform.scale(
            scaleX: -1,
            child: Icon(
              Icons.view_sidebar_outlined,
              size: 15,
              color: pal.labelSecondary,
            ),
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 顶栏

  /// 会话标题行（不含视图 tab）。
  ///
  /// 原版 `ConversationRoot .header` 是**一整块 76px**：10 上内边距 + 30 标题行
  /// + 10 外边距 + 25 视图行，分隔线画在整块底部，tab 的 2px 活动条用
  /// `bottom: -1` 压住它。早期实现把标题行和 tab 拆成两个带边框的块，
  /// 总高变 85px 且多出一条线 —— 这里是 40（10+30），边框交给外层统一画。
  Widget _header(DshPalette pal, ChatMetrics metrics) {
    return Container(
      height: 40,
      padding: EdgeInsets.fromLTRB(metrics.sideClearance + 4, 10, 28, 0),
      child: Row(
        children: [
          // 侧栏开关：原版窄屏的侧栏按钮在 rail 的 logo 上；rail 撤掉之后
          // 改放标题行左端（会话页唯一常驻的顶栏位置）。宽屏侧栏常驻时不需要。
          ?_maybeSidebarButton(pal),          const SizedBox(width: 2),
          Expanded(
            child: _crumbs(pal),
          ),
          // 会话头部「自动化任务目录」入口（原版 ScheduleCatalogAction.tsx:199-204
          // 挂在 conversation.session.header.utilities 座）。本端放在面包屑之后、
          // 右栏按钮之前：28×28 圆钮、16px 时钟图标、label-tertiary，左边距 4
          // （ScheduleCatalogAction.module.css:1-23）。
          ScheduleCatalogAction(
            pal: pal,
            // 门控（TSX:40-41 / :75 / :76-79）：有权限、会话 open、且
            // 「有可打开的任务，或读失败要重试」才挂（见 schedule_catalog_action.dart）。
            mode: scheduleCatalogMode(
              access: true,
              // 原版只在会话 openState 为 open 时挂（TSX:51 / :75）。
              visible: _client.sessionId != null,
              status: _scheduleStatus,
              known: scheduleCatalogKnown(_scheduleRecords, _client.sessionId, _scheduleStatus),
            ),
            records: _scheduleRecords,
            sessionId: _client.sessionId ?? '',
            settled: _scheduleStatus == ScheduleCatalogStatus.ready,
            deleting: _scheduleDeleting,
            onDelete: (String id) => unawaited(_deleteScheduleTask(id)),
            onOpenTask: _openScheduleTask,
            onRetry: () => unawaited(_loadScheduleCatalog()),
            open: _scheduleOpen,
            onOpenChanged: (bool open) => setState(() => _scheduleOpen = open),
          ),
          // 右侧栏入口：原版窄屏用 header 右上角 28×28 的 ExpandButton
          // （`ExpandButton.tsx:35-56`，图标是镜像的 panel-left）。
          // 之前移植版完全没有右栏，文件与计划无处可看。
          Pressable(
            scale: 0.9,
            child: GestureDetector(
              onTap: _openRightPanel,
              behavior: HitTestBehavior.opaque,
              child: SizedBox(
                width: 28,
                height: 28,
                child: Transform.scale(
                  scaleX: -1,
                  child: Icon(
                    Icons.view_sidebar_outlined,
                    size: 15,
                    color: pal.labelSecondary,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 顶栏的会话面包屑（原版 `ConversationSession.tsx:151-204` 的 `nav.crumbs`）。
  ///
  /// 原版形状逐条照抄：
  ///   * 容器 `nav` 的 `aria-label = t('session.hierarchy')`，中文 **「会话层级」**
  ///     （`conversation/src/client/locales.ts:84`）；
  ///   * 祖先链由 `deriveAncestry` 推出（:75-93），逐段 `displayTitle`；
  ///   * 段间分隔符是 **`/`**（`crumbSep`，14px、`label-caption` 灰，
  ///     `ConversationRoot.module.css:136-141`），只在 `index > 0` 时出现；
  ///   * **非末级可点跳转**：`last` 的那一段渲染成纯文本 `span`（`.crumbCurrent`，
  ///     w500 + `label-primary`），其余渲染成按钮，点击 `open(summary.id)`
  ///     切过去（:153-172）。原版注释解释了为什么末级不用 disabled 按钮：
  ///     桌面 header 是拖拽行，按钮会把自身从拖拽区里减掉；这里同样用纯文本，
  ///     语义一致且窄屏上不占额外的可点区域；
  ///   * `.crumb` 的几何：`padding: 4px 8px`、圆角 12、字号 14/20、
  ///     颜色 `label-tertiary`，`max-width: 220px` 后省略号（:143-157）。
  ///
  /// 与旧实现的差别只有一个方向：过去恒显示 `_currentTitle()` 单段，
  /// 现在显示整条链（顶层会话的链就只有一段，观感不变）。
  Widget _crumbs(DshPalette pal) {
    final sid = _client.sessionId;
    final chain = sid == null
        ? const <SessionCrumb>[]
        : deriveSessionAncestry(_client.sessions, sid);
    // 祖先链为空 = 列表里还没有这一行（原版 :203 的回退：直接显示 sessionId）。
    if (chain.isEmpty) {
      return Text(
        sid ?? _currentTitle(),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: DshText.body.copyWith(
          fontWeight: FontWeight.w500,
          height: 20 / 14,
          color: pal.labelPrimary,
        ),
      );
    }
    return Semantics(
      label: '会话层级',
      container: true,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        // 链很长时横向滚动而不是折行：原版 `.crumbs` 是 `white-space: nowrap`
        // + `overflow: hidden`（ConversationRoot.module.css:120-127）。
        child: Row(
          children: <Widget>[
            for (var i = 0; i < chain.length; i++) ...<Widget>[
              if (i > 0)
                Text(
                  '/',
                  style: TextStyle(
                    fontSize: 14,
                    height: 20 / 14,
                    color: pal.labelCaption,
                  ),
                ),
              _crumb(pal, chain[i], last: i == chain.length - 1),
            ],
          ],
        ),
      ),
    );
  }

  /// 面包屑的一段：末级是纯文本，其余可点切会话。
  Widget _crumb(DshPalette pal, SessionCrumb crumb, {required bool last}) {
    // 原版 `.crumb`：`max-width: 220px`（ConversationRoot.module.css:145）。
    final label = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 220),
      child: Text(
        crumb.displayTitle,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
        style: DshText.body.copyWith(
          height: 20 / 14,
          // 末级 `.crumbCurrent`：w500 + label-primary；其余 `.crumb`：
          // w400 + label-tertiary（css:143-169）。
          fontWeight: last ? FontWeight.w500 : FontWeight.w400,
          color: last ? pal.labelPrimary : pal.labelTertiary,
        ),
      ),
    );
    // 几何：`padding: 4px 8px`、圆角 12（`--dsw-radius-md`）。
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: label,
    );
    if (last) return content;
    return Pressable(
      scale: 0.97,
      child: GestureDetector(
        onTap: () => _openCrumbSession(crumb.id),
        behavior: HitTestBehavior.opaque,
        child: content,
      ),
    );
  }

  /// 点非末级面包屑：切到那个会话（原版 `onClick={() => { open(summary.id) }}`，
  /// `ConversationSession.tsx:168`；open 即宿主侧的「打开这个会话」，
  /// 客户端等价物是 [DshClient.switchSession]）。
  Future<void> _openCrumbSession(String id) async {
    if (id == _client.sessionId) return;
    final err = await _client.switchSession(id);
    if (!mounted || err == null) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('切换会话失败: $err')),
    );
  }

  // ------------------------------------------- 会话头部任务目录的数据面

  /// 拉一份任务目录，并按当前会话投影出 active 任务。
  ///
  /// 形状：schedule/catalog 的 value 里是 `items`（与 schedule_page.dart:98-108
  /// 同一口径）。条目自带 `involvedSessionIds` / `status`（内核 store.cc:447-448），
  /// 「属于哪个会话」「只算 active」交给 scheduleSessionFacts
  /// （原版 session-schedule-state.ts:46-55）。
  Future<void> _loadScheduleCatalog() async {
    final String? sid = _client.sessionId;
    if (!mounted) return;
    setState(() {
      if (_scheduleSessionId != sid) {
        // 换会话：上一份投影作废，重新从 loading 起。
        _scheduleRecords = const <ScheduleRecordView>[];
        _scheduleStatus = ScheduleCatalogStatus.loading;
      }
      _scheduleSessionId = sid;
    });
    try {
      final Map<String, dynamic> catalog =
          await _client.rpc('schedule/catalog', const <String, dynamic>{});
      if (!mounted) return;
      final Object? items = catalog['items'];
      final List<Map<String, dynamic>> raw = items is List
          ? items
              .map(asMap)
              .where((Map<String, dynamic> e) => e.isNotEmpty)
              .toList(growable: false)
          : const <Map<String, dynamic>>[];
      final Map<String, String> rawUpdatedAt = <String, String>{};
      for (final Map<String, dynamic> row in raw) {
        final Object? id = row['id'];
        final Object? u = row['updatedAt'];
        if (id is String && u is String) rawUpdatedAt[id] = u;
      }
      final List<ScheduleRecordView> records = raw
          .map(ScheduleRecordView.fromWire)
          .whereType<ScheduleRecordView>()
          .toList(growable: false);
      setState(() {
        if (_scheduleSessionId != sid) return; // 期间又换了会话：这次结果作废
        _scheduleRecords = records;
        _scheduleRawUpdatedAt = rawUpdatedAt;
        _scheduleStatus = ScheduleCatalogStatus.ready;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        if (_scheduleSessionId != sid) return;
        // 读失败：入口仍要挂着好让人「重试」（原版 TSX:76-79 只在
        // records 为空且 status 不是 error 时才不挂）。
        _scheduleStatus = ScheduleCatalogStatus.error;
      });
    }
  }

  /// 从本地目录摘掉一条（删除成功，或发现它已经不在了）。
  void _dropScheduleRecord(String id) {
    setState(() {
      _scheduleRecords = _scheduleRecords
          .where((ScheduleRecordView r) => r.id != id)
          .toList(growable: false);
      final Map<String, String> next =
          Map<String, String>.of(_scheduleRawUpdatedAt)..remove(id);
      _scheduleRawUpdatedAt = next;
    });
  }

  /// 头部目录里删一条任务（原版 TSX:182-188 的 onDelete）。
  ///
  /// 走 `schedule/edit` 的 delete 分支（内核 store.cc:961-975），CAS 基线用
  /// 目录回包里的 `updatedAt`。本端没有 `schedule/changed` 推送，成功后只摘
  /// 掉本地这一条（见报告「阻塞」）。
  Future<void> _deleteScheduleTask(String id) async {
    if (_scheduleDeleting.contains(id)) return;
    String title = id;
    for (final ScheduleRecordView r in _scheduleRecords) {
      if (r.id == id) title = r.title;
    }
    setState(() => _scheduleDeleting.add(id));
    try {
      await _client.rpc('schedule/edit', <String, dynamic>{
        'id': id,
        'action': 'delete',
        // CAS 基线：顶层 camelCase，内核按 ISO 字符串逐字比较（store.cc:953-959）。
        'expectedUpdatedAt': _scheduleRawUpdatedAt[id] ?? '',
      });
      if (!mounted) return;
      setState(() => _scheduleDeleting.remove(id));
      _dropScheduleRecord(id);
    } catch (e) {
      if (!mounted) return;
      setState(() => _scheduleDeleting.remove(id));
      if (e.toString().contains('schedule_not_found')) {
        // 已经不在了：把它从本地目录摘掉，与成功同形。
        _dropScheduleRecord(id);
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('删除自动化任务失败：$title')),
      );
    }
  }

  /// 打开任务详情（原版 openTaskDetail，
  /// ui-schedule/src/client/ScheduleCatalogAction.tsx:29 声明、:100-103 调用）。
  void _openScheduleTask(String id) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TaskDetailPage(client: _client, taskId: id),
      ),
    );
  }

  /// 打开右侧栏（窄屏是整屏覆盖）。
  void _openRightPanel() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RightPanel(pal: DshPalette.of(context), client: _client),
      ),
    );
  }

  /// 当前会话标题；列表还没拉到或没匹配上时退回状态文案。
  String _currentTitle() {
    final sid = _client.sessionId;
    if (sid != null) {
      // 先看 `session/title` 事件缓存：它比 session/list 快，
      // 原版标题也是靠这个事件即时更新的。
      final live = _client.titleOf(sid);
      if (live != null && live.isNotEmpty) return live;
      for (final s in _client.sessions) {
        if (s.id == sid) return s.label;
      }
    }
    return 'DSH';
  }
  ///
  /// 鱼 + 标题 + Preview 胶囊居中，行高 32、字号 26、wt500；
  /// 下方 12 是工作区胶囊，再下方是输入卡本身。
  /// 从内核读当前默认 preset（`agent-preset.default`，缺省 standard）。
  Future<void> _loadAgentPreset() async {
    try {
      final v = await _client.rpc('settings/describe', const <String, dynamic>{});
      for (final item in (v['namespaces'] as List? ?? const <Object?>[])) {
        final m = item as Map;
        if (m['ns'] != 'agent-preset') continue;
        final value = m['value'];
        if (value is Map) {
          final id = value['default'];
          if (id is String && id.isNotEmpty && _agentPresetIds.contains(id)) {
            if (mounted) setState(() => _currentPreset = id);
          }
        }
        return;
      }
    } catch (_) {
      // 读不到就保持 standard —— 与内核缺省一致（settings/endpoints.cc 的
      // agent-preset.default 默认值就是 standard）。
    }
  }

  /// 切换 preset：写内核 `agent-preset.default`（新会话生效）。
  ///
  /// 早先只改本地 state，内核完全不知道，等于没切（实机点「快速」后
  /// 内核仍是 standard）。这里与设置页 presets_section.dart 走同一条写入口。
  Future<void> _selectAgentPreset(String id) async {
    setState(() => _currentPreset = id);
    try {
      final v = await _client.rpc('settings/describe', const <String, dynamic>{});
      int rev = 0;
      for (final item in (v['namespaces'] as List? ?? const <Object?>[])) {
        final m = item as Map;
        if (m['ns'] != 'agent-preset') continue;
        rev = (m['revision'] as num?)?.toInt() ?? 0;
        break;
      }
      await _client.rpc('settings/update', <String, dynamic>{
        'ns': 'agent-preset',
        'patch': <String, Object?>{'default': id},
        'expectedRevision': rev,
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _currentPreset = 'standard');
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('切换预设失败：$e', maxLines: 3)),
      );
    }
  }

  Widget _hero(DshPalette pal, ChatMetrics metrics) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
        // 原版 `.stack` 的 max-width 就是输入卡上限（contentWidth + 32）。
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: metrics.cardMaxWidth),
          child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // headline：原版 `.headline` 是 flex-wrap，鱼与标题组是两个
            // 可换行的 wrap 单元。窄屏（如 320px）下它们必然折行：
            // 鱼独占一行、标题一行、Preview 胶囊再折到标题下面。
            // 这里用 LayoutBuilder 复刻同一语义：宽度不足以让标题组与鱼
            // 并排时改成纵向堆叠，而不是硬挤在一行。
            LayoutBuilder(
              builder: (context, c) {
                final titleWidth = _titleGroupWidth(context, pal);
                // 鱼 34 + 间距 10 + 标题组；超过可用宽度就堆叠。
                final inline = 34 + 10 + titleWidth <= c.maxWidth;
                final fish = IconFish(size: 34, color: pal.labelPrimary);
                final group = Wrap(
                  alignment: WrapAlignment.center,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 7,
                  runSpacing: 4,
                  children: [
                    Text(
                      '探索未至之境',
                      style: DshText.hero.copyWith(color: pal.labelPrimary),
                    ),
                    _previewBadge(pal),
                  ],
                );
                if (inline) {
                  return Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      fish,
                      const SizedBox(width: 10),
                      Flexible(child: group),
                    ],
                  );
                }
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    fish,
                    const SizedBox(height: 12),
                    group,
                  ],
                );
              },
            ),
            // 参考截图实测：Preview 底部到工作区胶囊顶部 32px，
            // 比我原来用的 12 大得多（原版 .stack gap 12 + 胶囊自己 20 的上边距）。
            const SizedBox(height: 20),
            // 工作区行（原版 `.heroWorkspaceRow`）：
            // 左侧工作区胶囊，右侧 `heroOptions`（margin-left:auto）里放
            // agent preset 胶囊。gap 2、padding `0 16px 0 20px`。
            Padding(
              padding: const EdgeInsets.only(left: 4, right: 0),
              child: Row(
                children: [
                  // 工作区名可能很长（目录名），必须可压缩，
                  // 否则会把右侧 preset 胶囊挤出屏幕。原版是 flex 收缩
                  // + label 省略号，这里同理。
                  Flexible(
                    flex: 5,
                    child: _workspaceChip(pal),
                  ),
                  const SizedBox(width: 2),
                  // preset 胶囊：未选时它自己返回 SizedBox.shrink，
                  // 所以这里不需要额外判空。
                  AgentPresetChip(
                    pal: pal,
                    presets: _agentPresetIds,
                    current: _currentPreset,
                    labels: _agentPresetLabels,
                    descriptions: _agentPresetDescriptions,
                    onSelect: _selectAgentPreset,
                    // 原版 AgentPresetSeat.tsx:106 的过滤判据：
                    // developerTools || !requiresCodingTools(option)。
                    // PTC / 极简需要 Coding Tools，偏好关闭时**隐藏**这两项。
                    developerTools: _client.developerToolsEnabled,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            // 空态下输入卡就在内容里，宽度与底部态一致。
            // hero 也照原版 `.root` 的 column 结构：card 之后才渲染 dock
            // （`InputBar.tsx:461-607`）。hero 的 dock 空时不占高
            // （`.hero .dock:empty { display: none }`，见 _composerDock）。
            SizedBox(
              width: double.infinity,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: <Widget>[
                  _inputCard(pal, hero: true, metrics: metrics),
                  _composerDock(pal, metrics, hero: true),
                ],
              ),
            ),
          ],
          ),
        ),
      ),
    );
  }

  /// 标题组（标题 + Preview 胶囊）的自然宽度，用于判断是否与鱼并排。
  ///
  /// 原版由 CSS flex-wrap 自动决定，Flutter 的 Wrap 也能自动折行，
  /// 但 Wrap 是按「子项能否放进当前行」判断，鱼和标题组会各自判断，
  /// 导致鱼留在上一行、标题组整行——不是原版那种「鱼单独一行并居中」。
  /// 所以这里显式量一次宽度，用同样的折行语义但保证居中。
  double _titleGroupWidth(BuildContext context, DshPalette pal) {
    final tp = TextPainter(
      text: TextSpan(
        text: '探索未至之境',
        style: DshText.hero.copyWith(color: pal.labelPrimary),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    // 标题 + 间距 7 + 胶囊（约 52 宽，实测）。
    return tp.width + 7 + 52;
  }

  /// `Preview` 胶囊：原版字号 12、行高 18、圆角 999、浅蓝底 + 细描边。
  Widget _previewBadge(DshPalette pal) {
    return Container(
      margin: const EdgeInsets.only(top: 2),
      padding: const EdgeInsets.fromLTRB(7, 1, 7, 0),
      decoration: BoxDecoration(
        color: pal.businessTertiary,
        borderRadius: BorderRadius.circular(DshRadius.pill),
        border: Border.all(color: pal.interactiveHover, width: 0.5),
      ),
      child: Text(
        '预览版',
        style: DshText.caption.copyWith(
          color: pal.dark ? DshColors.nb50 : DshColors.ds900,
          fontWeight: FontWeight.w500,
          height: 18 / 12,
        ),
      ),
    );
  }


  /// 工作区胶囊：文件夹图标 16 + 标签 + 下拉箭头 12。
  ///
  /// 未选时显示「选择工作区」并带虚线卡片态；已选时显示工作区名。
  /// 点击弹出真实的工作区清单（来自 `workspace/follow` 的 baseline）。
  Widget _workspaceChip(DshPalette pal) {
    final list = _client.workspaces;
    final selected = _client.selectedWorkspaceId;
    final current = list.where((w) => w.id == selected).firstOrNull;
    // 内核启动时会自动注册默认工作区，所以正常情况下这里已经有值；
    // 兜底文案只在清单真的为空（比如磁盘不可写）时出现。
    final label = current?.label ?? (list.isEmpty ? '默认工作区' : '选择工作区');
    return DshMenuAnchor(
      pal: pal,
      maxWidth: 300,
      items: [
        for (final w in list)
          DshMenuEntry(
            label: w.label,
            description: w.path,
            selected: w.id == selected,
            onTap: () => _client.selectWorkspace(w.id),
          ),
        // 已选工作区时给「编辑工作区…」（0.4：原版 `project.edit` 取代了
        // 旧的 `workspace.rename` 菜单项，`ui-workspace/locales.ts` 的
        // `project.edit` =「编辑工作区…」）。
        if (current != null)
          DshMenuEntry.action(
            label: '编辑工作区…',
            iconPath: DshIcons.folderOpen,
            iconViewBox: DshIcons.folderOpenVb,
            onTap: () => _editWorkspace(current),
          ),
        // 「删除工作区」（0.4：原版 `workspace.delete` 菜单项，id 是 `delete`、
        // `danger: true`、`separatorBefore: true`；文案 `delete.workspace`）。
        if (current != null)
          DshMenuEntry.action(
            label: DeleteWorkspaceLabels.title,
            iconPath: DshIcons.close,
            iconViewBox: DshIcons.closeVb,
            onTap: () => _deleteWorkspace(current),
          ),
        // 动作行：新建工作区 + 全访问。
        DshMenuEntry.action(
          label: '新建工作区…',
          iconPath: DshIcons.folderOpen,
          iconViewBox: DshIcons.folderOpenVb,
          onTap: _newWorkspace,
        ),
        DshMenuEntry.action(
          label: '全访问（不限工作区）',
          iconPath: DshIcons.folderOpen,
          iconViewBox: DshIcons.folderOpenVb,
          onTap: _useFullAccess,
        ),
      ],
      child: _workspaceChipBody(pal, label, null),
    );
  }

  /// 编辑工作区（0.4：原版 `project.edit` / `UiWorkspace.editProject`）——
  /// 改名 + 文件夹列表，走 `workspace/edit` 与 `workspace/updateEnvironment`。
  /// 编辑后主目录可能变，`@` 引用与工具执行都跟着 `currentWorkspacePath` 走。
  Future<void> _editWorkspace(WorkspaceInfo workspace) async {
    final EditWorkspaceResult? result = await showEditWorkspaceDialog(
      context,
      client: _client,
      workspace: workspace,
    );
    if (!mounted || result == null) return;
    if (!result.foldersChanged && !result.titleChanged) return;
    // 主目录变了：重新拉一次目录候选，避免 @ 菜单还挂着旧目录。
    setState(() => _references = const <ReferenceItem>[]);
  }

  /// 删除工作区（0.4：原版 `workspace.delete` -> 确认对话框 -> `workspace/delete`）。
  ///
  /// 只删注册与环境，目录与会话记录保留（原版 `delete.desc` 的原话）；删除成功后
  /// `client.deleteWorkspace` 已同步摘行并把选中回落到第一项，这里只给一句提示。
  Future<void> _deleteWorkspace(WorkspaceInfo workspace) async {
    final bool ok = await showDeleteWorkspaceDialog(
      context,
      client: _client,
      workspace: workspace,
    );
    if (!mounted || !ok) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已删除工作区：${workspace.label}')),
    );
  }

  /// 新建工作区：弹出输入框让用户给一个绝对路径。
  ///
  /// 为什么不用系统目录选择器：Android 的 SAF 返回的是 content:// URI，
  /// 内核需要的是文件系统路径，两者不能直接换算（原版也是同样限制）。
  Future<void> _newWorkspace() async {
    final pal = DshPalette.of(context);
    final controller = TextEditingController();
    final String? path;
    try {
      path = await showDialog<String>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: pal.bgBase,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(DshRadius.lg),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '新建工作区',
                style: TextStyle(
                  fontSize: 15,
                  height: 22 / 15,
                  fontWeight: FontWeight.w600,
                  color: pal.labelPrimary,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: controller,
                autofocus: true,
                style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  color: pal.labelPrimary,
                ),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '/sdcard/Download',
                  hintStyle: TextStyle(
                    fontSize: 13,
                    color: pal.labelCaption,
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 10,
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(DshRadius.sm),
                    borderSide: BorderSide(color: pal.borderL2, width: 0.5),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(DshRadius.sm),
                    borderSide: BorderSide(
                      color: pal.businessPrimary,
                      width: 1,
                    ),
                  ),
                ),
                onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
              ),
              const SizedBox(height: 6),
              Text(
                '目录不存在时会自动创建',
                style: TextStyle(
                  fontSize: 11,
                  height: 16 / 11,
                  color: pal.labelCaption,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    child: Text(
                      '取消',
                      style: TextStyle(color: pal.labelSecondary),
                    ),
                  ),
                  TextButton(
                    onPressed: () =>
                        Navigator.of(ctx).pop(controller.text.trim()),
                    child: Text(
                      '创建',
                      style: TextStyle(color: pal.businessPrimary),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      );
    } finally {
      // 对话框已关闭：临时 controller 必须释放（审计 #26）。
      controller.dispose();
    }
    if (path == null || path.isEmpty) return;
    final err = await _client.ensureWorkspace(path);
    if (!mounted) return;
    if (err != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('新建工作区失败: $err')),
      );
    }
  }

  /// 全访问模式：把工作区根切到共享存储根（/storage/emulated/0）。
  ///
  /// 为什么不是 `/`：Android 上 SELinux 会拦住 App 读 `/` 下绝大多数目录，
  /// 设成 `/` 只会在工具执行时到处报 Permission denied，
  /// 而 `/storage/emulated/0` 才是用户真正能理解并访问的「全访问」范围。
  ///
  /// API 30+ 需要 MANAGE_EXTERNAL_STORAGE 特殊权限；没授予时跳系统设置页。
  Future<void> _useFullAccess() async {
    final rooted = await DshPaths.hasAllFilesAccess();
    if (!rooted) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('全访问需要「所有文件访问」权限，请在系统设置里授予后重试'),
        ),
      );
      // 直接打开本 App 的权限页，省得用户自己找。
      // iOS 上没有对应的系统设置（Swift 侧没有 openAllFilesAccessSettings），
      // 调用会抛 MissingPluginException，所以先判平台再调。
      if (!Platform.isIOS) {
        try {
          await const MethodChannel('dsh/permissions')
              .invokeMethod<Object?>('openAllFilesAccessSettings');
        } catch (_) {
          // 打开失败不影响提示。
        }
      }
      return;
    }
    final shared = await DshPaths.sharedStorageRoot();
    // 不能硬编码 /storage/emulated/0：iOS 没有这个路径，且 sharedStorageRoot 返回 null；
    // 拿它去 ensureWorkspace 会变成一次必然失败的工作区切换。
    if (shared == null || shared.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('当前平台没有可用的共享存储根，无法切换到全访问工作区'),
        ),
      );
      return;
    }
    final err = await _client.ensureWorkspace(shared);
    if (!mounted) return;
    if (err != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('切换全访问失败: $err')),
      );
    }
  }


  Widget _workspaceChipBody(DshPalette pal, String label, VoidCallback? onTap) {
    return Pressable(
      scale: 0.97,
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(DshRadius.sm),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 原版 `IconFolderCloseRegular`（未选）/ `IconFolderOpenRegular`（已选）。
            Icon(
              label == '选择工作区' ? Icons.folder : Icons.folder_open,
              size: 16,
              color: pal.labelPrimary,
            ),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: DshText.secondary.copyWith(
                  color: pal.labelPrimary,
                  fontWeight: FontWeight.w500,
                  height: 20 / 13,
                ),
              ),
            ),
            const SizedBox(width: 4),
            DshIcon(
              path: DshIcons.chevronDown,
              viewBox: DshIcons.chevronDownVb,
              size: 12,
              color: pal.labelCaption,
            ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 消息列

  /// 输入框里的「已认领命令」（原版 `input.claim`，`InputBar.tsx:412-417`）。
  ///
  /// 认领态的判据逐字照原版：草稿**以该命令 token 开头**且还是单行 token
  /// （参数为空）。本内核的命令菜单「选中即改写纯文本」，没有 claim 阶段
  /// （原版 claim 由 input machine 产生，本端无该机器），所以这里只按
  /// 「草稿开头就是一条已知命令」推出等价态。
  ComposerClaim? _composerClaim() {
    final String text = _input.text;
    if (text.startsWith('/')) {
      final String name = text
          .substring(1)
          .split(RegExp(r'\s'))
          .first;
      if (name.isNotEmpty && _commands.any((SlashCommand c) => c.name == name)) {
        return ComposerClaim(token: '/$name ', name: name, hint: null);
      }
    }
    return null;
  }

  /// 认领态是否生效：草稿确实落在该命令的参数位上（`InputBar.tsx:412-413`
  /// 的 `draft.startsWith(input.claim.token)`）。
  bool _claimActive() {
    final ComposerClaim? claim = _composerClaim();
    if (claim == null) return false;
    final String text = _input.text;
    return text.startsWith(claim.token) || text.trimRight() == claim.token.trim();
  }

  /// 技能目录（原版 `dsh-client-ui-skill` 的每会话单飞目录缓存）。
  ///
  /// 取数走内核 `skills/list`（`DshClient.loadSkills`，形状 `{skills:[…]}`），
  /// 解码用 `ui/skill_view.dart` 的 decodeSkillsList（原版 fetchCatalog，
  /// `client/index.ts:115-149` 的失败即静默丢弃该组）。
  ///
  /// 回调里的 [sid] **必须**原样透传给取数入口：原版 fetchCatalog 的唯一键就是
  /// sessionId，`skills.list({ sessionId }, …)` 用的正是调用方给的那个
  /// （dsh-client-ui-skill/src/client/index.ts:115-133，实参在 :129）。
  /// 丢弃 sid、改去读「当前会话」会让切会话后菜单与技能 chip 显示上一个会话的
  /// 目录（本批 S1 的缺陷），所以这里不做任何隐式回退。
  late final SkillSlashCatalog _skillCatalog = SkillSlashCatalog(
    load: (String sid) async => decodeSkillsList(
      <String, dynamic>{'skills': await _client.loadSkills(sid)},
    ),
    // 原版监听者抛错只记录、不打断其它监听者（index.ts:102-113）。
    onListenerError: (String sid, Object error) {},
  );

  /// 当前会话已落定的技能名单（原版 `lexicon(session)`，index.ts:192-194）。
  /// 目录没拉过 / 在飞 / 失败时为空表 —— 气泡因此保持纯文本。
  List<String> _skillNames() {
    final String? sid = _client.sessionId;
    if (sid == null) return const <String>[];
    final List<String>? names = _skillCatalog.cache.lexicon(sid);
    return names ?? const <String>[];
  }

  /// `/` 菜单里的技能候选（原版 `candidates()` 的同步快照，index.ts:171-185）。
  List<SkillSlashCandidate> _skillCandidates() {
    final String? sid = _client.sessionId;
    if (sid == null) return const <SkillSlashCandidate>[];
    return _skillCatalog.candidates(
      sessionId: sid,
      query: _slashQuery ?? '',
    );
  }

  /// 本回合创建的任务卡片模型（原版 turn-tail 的 `schedule-created` 槽）。
  ///
  /// 判据逐条照 `dsh-client-ui-schedule/src/client/schedule-turn.ts:89-95`：
  /// 只认 `schedule_create` 这次工具调用的**落定结果**，本回合没有就返回 null
  /// （卡片整块不画）。模型走 `scheduleCreateCardModel`（`schedule-create-card.ts:143-156`）：
  /// 结果能被窄化成任务就出卡片，否则只出标题 + 原始结果。
  ///
  /// 数据缺口（不造）：`currentTask` 的 catalog 复核（`ScheduleTurnCard.tsx:78-90`
  /// 的「已删除」）需要读在卡片出现**之后**才落定的任务目录，本内核没有那份
  /// 每会话目录快照（见报告「后续接线需求」），所以不传 `currentTask`、
  /// 也不写「已删除」。
  /// 轮内创建任务的**工具行**（不是轮末动作行）。
  ///
  /// 原版的卡片挂在 turn-tail 的槽里，但它的输入是这一回合里 `schedule_create`
  /// 的落定结果（`schedule-turn.ts:89-95` 的 `selectScheduleTasks`）。手机端把
  /// 卡片画在**这一行的工具行下面**（行位置上就是那次调用的落点），
  /// 数据判据不变：只有已落定、非失败的 `schedule_create` 才出卡。
  ScheduleCardModel? _scheduleCardFor(ChatRow row) {
    if (row.kind != ChatRowKind.toolCall) return null;
    if (row.toolName != 'schedule_create') return null;
    final bool settled = !row.running;
    if (!settled || row.failed) return null;
    final List<Map<String, dynamic>> content = <Map<String, dynamic>>[
      for (final Object? block in row.toolContent ?? const <Object?>[])
        if (block is Map) Map<String, dynamic>.from(block),
    ];
    return scheduleCreateCardModel(
      settled: settled,
      argsRaw: row.toolArgs ?? '',
      toolName: row.toolName ?? '',
      resultText: scheduleResultText(content),
    );
  }

  /// 已完成行的 widget 缓存：id -> (行的数据对象, 上次构建的 widget, 是否轮末行)。
  ///
  /// Flutter 的 `Element.updateChild` 里有个短路：新 widget 与旧 widget 是
  /// **同一个实例**时直接 return，连 build 都不调用。对没变化（同一个 ChatRow
  /// 引用）的行返回上次那个 widget 实例，历史行就整行跳过重建，
  /// Markdown 也不会被重复解析。
  ///
  /// 第三位「是否轮末行」必须一起比对：同一条正文行在一轮中途还不是收尾行
  /// （后面还有 step），turn/end 之后才变成收尾行、要挂上动作行。
  /// 行缓存：id -> (行对象, widget, 是否轮末行, 组键签名)。
  /// 组键签名必须进缓存键：同一行可能从「非组锚点」变成「组锚点」，否则会复用
  /// 旧的非组头 widget，那一行不画组头、组体又走零高度分支，整段过程内容消失。
  final Map<String, (ChatRow, Widget, bool, String)> _rowCache = {};

  /// 缓存生效时的主题；主题一换整个缓存作废（ChatRowView 读 Theme.of）。
  bool? _cacheDark;

  /// 输入区实测高度（原版 --dsh-composer-height，由 ConversationRoot 的
  /// seat observer 发布；本客户端没有那条观察链，改为在 composer 外层量一次）。
  /// TurnNavigator 用它算轨道可用高度（原版 css:26-28 的 band 推导）。
  double _lastComposerHeight = 0;

  /// 跳到某一轮：滚到该轮第一条消息。
  ///
  /// 原版 TurnNavigator 的 onNavigate 调 scrollToIndex(if-needed)
  /// （TurnNavigator.tsx:182-198）。这里没有 virtualizer，改为按行 id 求偏移后
  /// 粗滚（ListView.builder 无法直接 scrollToIndex），用「该行在本轮列表中的
  /// 下标 → 估算像素」实现；估算失败就滚到顶（宁可错位也不静默不动）。
  void _jumpToTurn(int turn) {
    final rows = _client.rows;
    final targetId = 't$turn';
    final idx = rows.indexWhere((r) => r.turnId == targetId);
    if (idx < 0) return;
    // 没有固定行高，按平均行高估算；原版也用 virtualizer 的 measured 偏移。
    const estimatedRowHeight = 88.0;
    final offset = 16 + idx * estimatedRowHeight;
    if (!_scroll.hasClients) return;
    _scroll.animateTo(
      offset.clamp(0, _scroll.position.maxScrollExtent),
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  /// 「统计」会话视图（rc2 `client-ui-stats`）：在客户端从会话事件现折
  /// 「轮 → 步」计量后交 [StatsView] 渲染。原版同样在客户端折叠，没有服务端投影。
  Widget _statsView(DshPalette pal) {
    final StatsFolder folder = StatsFolder();
    for (final event in _client.sessionEvents) {
      folder.add(event);
    }
    return StatsView(turns: folder.turns(), pal: pal);
  }

  /// 逐轮扫描过程组（原版 `process-groups.ts:120-171` 的 rebuild 窗口按 turn 划分）。
  ///
  /// 原版每个 turn 有自己的 `ProcessState`，窗口只读该轮的行；本端早先把整段
  /// rows 当成一轮交给 `scanProcessGroups`，结果：
  ///   * `turnClosed` 只看「是不是当前轮」，当前轮的组**恒为未关闭**，
  ///     组头永远停在运行态；
  ///   * 组键与成员会把更早轮次的行一起算进来，组体里混进别的轮。
  ///
  /// 这里按 `turnId` 分组、逐轮调用同一个 `scanProcessGroups`，再把各轮的
  /// roots 按**行序首位**合并（保证渲染顺序与 flow 一致）。
  ProcessGroupsScan _scanGroupsByTurn(List<ChatRow> rows) {
    if (rows.isEmpty) {
      return const ProcessGroupsScan(
        roots: <ProcessRoot>[],
        groups: <String, ProcessGroup>{},
      );
    }
    final Map<String, List<ChatRow>> byTurn = <String, List<ChatRow>>{};
    final List<String> order = <String>[];
    for (final ChatRow row in rows) {
      final List<ChatRow> bucket = byTurn.putIfAbsent(row.turnId, () {
        order.add(row.turnId);
        return <ChatRow>[];
      });
      bucket.add(row);
    }
    final List<ProcessRoot> roots = <ProcessRoot>[];
    final Map<String, ProcessGroup> groups = <String, ProcessGroup>{};
    final String currentTurn = _client.turnKey;
    for (final String turn in order) {
      final ProcessGroupsScan scan = scanProcessGroups(
        byTurn[turn]!,
        // 当前轮看 client.turnOpen；更早的轮次一律已结束（原版 :104,138）。
        turnClosed: (String t) => t != currentTurn || !_client.turnOpen,
      );
      roots.addAll(scan.roots);
      groups.addAll(scan.groups);
    }
    return ProcessGroupsScan(roots: roots, groups: groups);
  }

  /// 一行正文的构造口（itemBuilder 与过程组成员共用）。
  ///
  /// 抽出来是因为过程组头必须**自己**构造成员行：`ListView.builder` 只在滚到
  /// 该行时才跑它的 itemBuilder，组头（组首成员）在前，后序成员永远取不到。
  Widget _rowBody(ChatRow row, {required bool tail}) {
    final DshPalette pal = DshPalette.of(context);
    return RepaintBoundary(
      child: RowEntrance(
        // 入场动画只在「新行」播一次：键是**值相等的稳定 key**（同一行 id → 同一个
        // ValueKey），流式期间重建 widget 时 Element 照样复用、不重播淡入/上移。
        // （不要用 ObjectKey 包一个每帧新建的字符串：ObjectKey 按 identical 比较，
        // 每次都算新 key，反而会重建 Element 并重播动画。）
        key: ValueKey<String>('entrance-${row.id}'),
        child: ChatRowView(
          key: ValueKey(row.id),
          row: row,
          changes:
              row.kind == ChatRowKind.changes ? _client.changesOf(row.turnId) : null,
          client: _client,
          // A34：Verbose 档（transcriptView === 'verbose'）的程序调用头行强制展开
          // 且不可折叠（原版 `ToolCallTree.tsx:190-210` 的 `programCallsOpen`）。
          programCallsForcedOpen: _transcriptView == TranscriptViewMode.verbose,
          // 动作行只在**本轮收尾的助手行**上挂，和原版 turn-tail 一致。
          isTurnTail: tail,
          // 反馈按钮同样只挂在轮末动作行里（原版
          // conversation.chat.assistant-actions 槽由 TurnTailNodeView.tsx:54-56 渲染）。
          feedback: tail && row.kind == ChatRowKind.assistant && row.text.isNotEmpty
              ? FeedbackButtons(
                  pal: pal,
                  client: _client,
                  sessionId: _client.sessionId ?? '',
                  messageId: row.id,
                )
              : null,
          // 「点工具摘要里的文件路径」的宿主回调：行渲染器不自带导航能力，
          // 落点由这一层定（原版 `ChatView.tsx:274-280`）。
          // 用 State 自己的 context：`_rowCache` 缓存的 widget 跨帧存活，
          // itemBuilder 的 context 滚出后会被回收。
          onOpenFile: (String path, {int? line}) =>
              openFilePreview(context, _client, path, line: line),
          // 轮末用量（原版 turn-tail 的 `tokenUsage`），null 就不画、不补 0。
          turnUsage:
              _statsMode == StatsMode.detailed ? _client.turnUsageOf(row.turnId) : null,
          // 轮末三档文案的判据与时刻（原版 `TurnProcessNodeView.tsx:20-30`）。
          turnEndReasonKind: _client.turnEndReasonKind,
          turnElapsedMs: _client.turnElapsedMs,
          // 本回合创建的任务卡（原版 turn-tail 的 schedule-created 槽）。
          turnScheduleCard: _scheduleCardFor(row),
          // 技能 chip 名单（原版 `source.lexicon(session)`），目录未落定时为空。
          skillNames: _skillNames(),
          // 正文选区的「引用文本」动作：交回输入卡落成草稿引用块。
          onQuoteSelection: _insertQuoteFromSelection,
        ),
      ),
    );
  }

  /// 行缓存命中/未命中的次数。
  ///
  /// 诊断用（闪屏排查）：每来一个流式 chunk 就该命中一次 —— 未命中意味着整块
  /// widget 被重造、Element 也可能被替换。只在 `_testStatsKey` 记录时生效的
  /// 写法会牵扯测试夹具，这里直接计数（两次自增的开销可忽略）。
  int rowCacheHits = 0;
  int rowCacheMisses = 0;

  /// 过程组展示状态签名是否**变化**的计数（诊断：轮末/流式一次的失效是否真的发生）。
  int rowCacheGroupSigChanges = 0;
  /// 上一次整表扫描的组状态签名（
  /// `K=closed|running|runningDetail|counts|turnInfo` 拼成的整表串）。
  String _lastGroupStateSig = '';

  /// 行**可变状态**签名（running/failed/文本长度）：流式/工具落定会**就地修改**
  /// ChatRow（identity 不变），只比 identity 同样会把旧 widget 留下。
  String _lastRowStateSig = '';

  int get debugRowCacheGroupSigChanges => rowCacheGroupSigChanges;

  /// 主 isolate 每接收一个持久事件/流式帧时自增（测试据此确认「处理了几个 chunk」）。
  int get debugRowCacheHits => rowCacheHits;
  /// 诊断：当前整轮开合选择。
  Map<String, bool> get debugTurnChoices => Map<String, bool>.from(_turnProcessChoices);
  int get debugRowCacheMisses => rowCacheMisses;

  Widget _list(List<ChatRow> rows, DshPalette pal, ChatMetrics metrics,
      {bool running = false}) {
    // 过程组的两路结果（原版 process-groups.ts:94-96 的 roots + snapshots）。
    // 「这一轮是否已结束」按原版 :104,138 判定：当前轮看 client.turnOpen，
    // 更早的轮次一律已结束。
    // 问题 B：过程组**按 turnId 逐轮**扫描（见 _scanGroupsByTurn 的注释），
    // 不再把整段 rows 当成一轮。
    final ProcessGroupsScan scanGroups = _scanGroupsByTurn(rows);
    // 整轮控件的过程事实（turn/start 与 turn/end 两端的**事件时刻**，
    // 不是本地墙钟；原版 TurnProcessNodeView.tsx:22-23）。
    final TurnProcessInfo turnInfo = TurnProcessInfo(
      startedAtMs: _client.turnStartedAtMs,
      endedAtMs: _client.turnEndedAt,
      endReasonKind: _client.turnEndReasonKind ?? '',
    );
    _listTurnInfo = turnInfo;
    // 展示策略：内核 ui-chat.transcriptView 决定分组/折行/详情（原版
    // presentation-policy.ts:25-54）。本内核只有这一项，collapseTiming /
    // foldedReplies 两个键未注册，按默认值（completion / all）。
    final PresentationPolicy policy =
        PresentationPolicy.forMode(_transcriptView);
    final Map<String, String> groupKeyAt = <String, String>{};
    if (_cacheDark != pal.dark) {
      _cacheDark = pal.dark;
      _rowCache.clear();
    }
    if (_rowCache.length > rows.length) {
      final alive = {for (final r in rows) r.id};
      _rowCache.removeWhere((id, _) => !alive.contains(id));
    }
    // 行对象的**可变态**变了（running 标志被就地改写、文本增长）也要重画：
    // 流式期间内核/客户端会 `copyWith` 或就地改同一行实例，identity 相等本身
    // 说明不了「内容没变」。签名只取轻量的可变字段。
    final String rowStateSig = <String>[
      for (final ChatRow r in rows)
        '${r.id}|${r.running}|${r.failed}|${r.text.length}|${r.reasoning.length}',
    ].join('\u0002');
    if (rowStateSig != _lastRowStateSig) {
      _lastRowStateSig = rowStateSig;
      _rowCache.clear();
    }
    // 组**展示状态**整表签名。
    //
    // 为什么在 _list 层判：过程组容器与组头都是由 itemBuilder 现造 widget，
    // 而行缓存只认「这一行的 row 对象/tail/组键」—— 组 closed/summary 变了、
    // 但首成员行没变，缓存仍会把「正在运行命令 · pwsh」的旧 widget 原样复用
    // （1.9.41 真机：轮结束之后该文案一直挂着）。组状态一变就整表作废，
    // 层数最少、也不会漏掉「组头 StableText 的内部状态」。
    final String groupStateSig = <String>[
      for (final ProcessGroup g in scanGroups.groups.values)
        '${g.key}:${g.closed}|${g.summary.running}|${g.summary.runningDetail}|'
            '${g.summary.counts.length}|${g.members.length}',
    ].join('\u0002');
    if (groupStateSig != _lastGroupStateSig) {
      _lastGroupStateSig = groupStateSig;
      rowCacheGroupSigChanges++;
      _rowCache.clear();
      // 行对象可能在流式期间被**就地修改**（running 标志），identity 相等也说明
      // 不了内容一样；组状态一变就整表重造，顺带把这类就地修改一并清掉。
    }
    // 组键表：每个组只登记首成员（顺序与组体一致，原版 `GroupSnapshot.members`）。
    for (final ProcessGroup group in scanGroups.groups.values) {
      if (group.members.isEmpty) continue;
      // 同一行可能既是上一段末行、又是这一组的首成员（「正文 → 工具 → 正文 →
      // 工具」把一轮切成多组），这时本行要渲染成「上一组 + 本组」两段。
      final String first = group.members.first;
      final String? prev = groupKeyAt[first];
      groupKeyAt[first] = prev == null ? group.key : '$prev\u0000${group.key}';
    }
    _groupKeyAt = groupKeyAt;
    // 整轮过程控件的锚点：每轮一个（见 `_computeTurnProcessAnchors`）。
    _turnProcessAnchorAt = _computeTurnProcessAnchors(rows);
    // 每轮的过程成员总数（整轮控件的 hasContent/foldable 判据用它，而不是单组的）。
    final Map<String, int> memberCountByTurn = <String, int>{};
    for (final ChatRow r in rows) {
      if (!isProcessMember(r.kind)) continue;
      memberCountByTurn[r.turnId] = (memberCountByTurn[r.turnId] ?? 0) + 1;
    }
    _processMemberCountOfTurn = memberCountByTurn;
    // 成员行按 id / 下标反查（组头构建时后序成员还没进 itemBuilder）。
    final Map<String, ChatRow> rowById = <String, ChatRow>{};
    final Map<String, int> rowIndexById = <String, int>{};
    for (int i = 0; i < rows.length; i++) {
      rowById[rows[i].id] = rows[i];
      rowIndexById[rows[i].id] = i;
    }
    return Listener(
      // 手指一按下就停跟随（见 `_userTouching`）：必须比拖拽阈值更早，
      // 否则下一帧的追平 `jumpTo` 会在 24px 之内把这次拖拽掐死。
      onPointerDown: (PointerDownEvent _) {
        _userTouching = true;
        _stopFollowTicker();
      },
      onPointerUp: (PointerUpEvent _) => _releaseTouch(),
      onPointerCancel: (PointerCancelEvent _) => _releaseTouch(),
      child: ListView.builder(
      controller: _scroll,
      // 内容增长时当帧贴底（详见 _BottomStickyPhysics 的说明）。
      physics: _bottomStickyPhysics(),
      // 原版 `.scroll` 是 `16px calc(sideClearance + 16px)`，即上下 16、左右 32。
      padding: EdgeInsets.fromLTRB(
        metrics.listHorizontalPadding,
        16,
        metrics.listHorizontalPadding,
        16,
      ),
      // 运行状态行（「深度求索中，用时 N 秒」+ 鲸鱼尾巴）作为列表的一项。
      //
      // **位置规则照原版（这是本文件早先最错的一处）**：
      //   * 过程组头（「正在分析请求 / 正在读取文件 …」）属于**该轮过程内容**，
      //     要贴在过程行**上方**，绝不能钉在整段对话末尾；
      //     原版 `turn-process.ts:334-340` 用 `controlAnchorSeq`
      //     + `CHAT_SYNTHETIC_SEQ_OFFSETS.processControl = -0.1` 把它锚在
      //     「该轮首个过程证据之前」；`ChatFlow.tsx:87-90` 那个空的控制行也是
      //     插在开启该轮的输入之后，不是尾部。
      //   * 而「深度求索中，用时 N 秒」是**真正的 tail slot**，原版就挂在末尾
      //     （`RunningStatus` 由 `ChatView` 的 tail 渲染），它可以留在最后一项。
      //
      // 所以拆成两段：过程组头插进本轮的正文之前，运行状态行仍在末尾。
      itemCount: rows.length + (running ? 1 : 0),
      itemBuilder: (context, i) {
        if (running && i == rows.length) {
          // 真正的 tail slot：只有「鲸鱼尾巴 + 深度求索中，用时 N 秒 ···」。
          // 步骤状态行**不在这里**——它属于该轮过程内容，插在本轮过程行上方
          // （见 `_processHeaderIndex` 与本文件顶部的说明）。
          // 重试过程行（原版 `RetryNodeView`，MessageItem.tsx:382-396）挂在过程组里、
          // 位置在本轮 step 之内、运行状态行之前；没有重试时不占高度。
          final retry = _client.retryChain.current;
          return Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (retry != null) ...[
                  // A5：rc2 把 inFlight / failed 两个投影喂给重试行
                  // （原版 `RetryChatData`，`chat-nodes.ts:65-70` + `retry.ts:40-50,95-107`）。
                  RetryTrace(
                    attempt: retry,
                    inFlight: _client.retryChain.inFlight,
                    failed: _client.retryChain.failed,
                  ),
                  const SizedBox(height: 2),
                ],
                RunningStatus(startTime: _client.turnStartedAt),
              ],
            ),
          );
        }
        final row = rows[i];
        final tail = _isTurnTail(rows, i);
        final cached = _rowCache[row.id];
        // 缓存键同时看「是否轮末」与「本次组键」：同一行可能先不是收尾行、先不是
        // 任何组的首成员，之后才变成其中之一。
        final String groupSig =
            '${processGroupSignatureAt(rows, row.id)}\u0001${_groupRenderSig(scanGroups, row.id)}';
        // 诊断计数（流式闪屏排查用）：命中 = 直接复用上一帧 widget；未命中 = 重造。
        if (cached != null && identical(cached.$1, row) && cached.$3 == tail
            && cached.$4 == groupSig) {
          rowCacheHits++;
          return cached.$2;
        }
        rowCacheMisses++;
        // RepaintBoundary：每行独立图层，滚动时复用已栅格化的位图。
        // RowEntrance：新行淡入 + 上移 8px，同一个 key 只播一次。
        final Widget body = _rowBody(row, tail: tail);
        final Widget inner;

        // 过程组成员挂在组体里、组外独立成行；其余行（回复/输入/提示）各自成行。
        final bool memberRow = isProcessMember(row.kind);
        if (memberRow) {
          // 组成员不单独成行：由组容器（首成员位置）一次性画出组头 + 组体。
          inner = body;
        } else {
          inner = Padding(
            // 原版 --dsh-chat-flow-gap：相邻行基础 4，助手回复行前后 12。
            padding: EdgeInsets.only(
              top: i == 0 ? 0 : _flowGap(rows[i - 1], row),
            ),
            child: body,
          );
        }
        Widget result;
        final List<String> groupKeys = _processGroupKeysAt(rows, i);
        // 整轮控件（「已完成，用时 N」）锚在**该轮第一行之前**（原版
        // `controlAnchorSeq + processControl(-0.1)`）。早先只在组成员行上画，
        // 于是「轮首是正文/user 行」时它就排到后面去了（用户实测）。
        // 这里不要求锚点行是组成员：凡是锚点行都先画一遍整轮控件。
        final Widget? turnProcessBlock = _turnProcessBlockFor(rows[i], policy);
        if (groupKeys.isNotEmpty) {
          // 过程组：组头把整轮控件（TurnProcessView）画在**组头位置**，组体是本组
          // 的成员行。原版 `ChatGroupSeat.tsx:133-208` 就是这个两段结构，
          // 组头组件是 `ProcessGroupHeader`（:93-130）。
          //
          // 为什么把整轮控件放在组头位：原版两者是**不同节点**
          // （`turn-process` 是 turn 层的控制节点，锚在
          // `controlAnchorSeq + CHAT_SYNTHETIC_SEQ_OFFSETS.processControl = -0.1`，
          // `turn-process.ts:334-340`；过程组是 `group` 层的容器），
          // 而手机端一次渲染只需「这一轮的过程入口 + 成员行」，
          // 把入口画在组头位与原版「入口紧贴本轮首个过程证据之前」的位置一致。
          //
          // 组体的可见性跟随**读者开合**（`stores.ts:36-59` 的 turnProcessOpen
          // + `TurnProcessNodeView.tsx:14` 的 `open = !foldable || foldOpen`）：
          // ProcessGroupView 自己不订阅整轮开合，所以这里先按 seat 算一次初值，
          // 之后读者点组头即翻转（`ChatGroupSeat.tsx:138` 的 useDisclosure）。
          // 整轮控件只在该轮**首个过程成员**所在行画一次（`_turnProcessAnchorAt`）：
          // 一轮只有一个整轮控件，而过程组一轮可以有多个，两者不同层级。
          final List<Widget> blocks = <Widget>[];
          for (final String groupKey in groupKeys) {
          final ProcessGroup group = scanGroups.groups[groupKey]!;
          // 整轮控件的事实是**该轮**的过程成员总数（不是本组的）：一轮可以有多个组，
          // 而整轮控件只有一个（见 `_turnProcessAnchorAt`）。
          final TurnProcessSeat seat = turnProcessSeat(
            memberCount: _processMemberCountOfTurn[group.turn] ?? group.members.length,
            info: turnInfo,
            policy: policy,
            storedOpen: _turnProcessChoices[group.turn],
          );
          // **在这里直接构造成员行**：`memberWidgets` 这种「边构建边填」的旁路
          // 在 ListView.builder 下填不满 —— 组头（组首成员）先构建时，后序成员
          // 的 itemBuilder 还没跑过，取到的永远是 null，组体因此恒空、箭头翻转也
          // 没内容（1.9.16 真机：工具跑了 10 步，点开只有一行折叠头）。
          // 行对象按 id 现取现建，与成员行是同一个 `_rowBody` 构造口。
          final List<Widget> members = <Widget>[];
          for (final String memberId in group.members) {
            final ChatRow? member = rowById[memberId];
            if (member == null) continue;
            final int memberIndex = rowIndexById[memberId] ?? i;
            members.add(_rowBody(member,
                tail: _isTurnTail(rows, memberIndex)));
          }
          blocks.add(Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // 整轮控件不在这里画：它锚在该轮**第一行之前**（见下方
              // `turnProcessBlock`），而不是组的首成员行 —— 组首成员可能在正文之后。
              ProcessGroupView(
                key: ValueKey<String>('g-${group.key}'),
                group: group,
                members: members,
                // 标准的组头（原版 `ChatGroupSeat.tsx:196-198` 的 ProcessGroupHeader）。
                // 不用 ProcessGroupView 的 `header` 参数：那个参数是「替换成别的组头」，
                // 而整轮控件是组头**之上**的一行（`TurnProcessNodeView.module.css:10`
                // 自己的底部分隔线正好收住它），两行顺序与原版节点顺序一致。
                header: ProcessGroupHeader(
                  // 组状态（closed / running / 标题）一变就换 state：ProcessGroupHeader
                  // 内部用 StableText 保留最短展示时间，而它的 wish 只在 state 存活
                  // 期间有效；Element 被复用就永远停在旧文案（「正在运行命令 · pwsh」）。
                  key: ValueKey<String>(
                      'gh-${group.key}-$turnInfo-${group.closed}-${group.summary.running}-'
                      '${group.summary.counts.length}-${seat.effectiveOpen}'),
                  group: group,
                  open: seat.effectiveOpen && seat.canCollapse,
                  onToggle: () => _toggleTurnProcess(group.turn),
                ),
                // 组体可见性的事实仍是 seat.effectiveOpen（live 轮的组默认展开 ——
                // live 时 foldable=false / canCollapse=false，header.open 恒 false，
                // 不能拿 header.open 当组体开合）。
                // 修复点：ProcessGroupView 现在会在这个值**变化**时同步 _open
                // （didUpdateWidget），于是「轮结束 → seat.effectiveOpen 变 false →
                // 组体收起」与「读者点开 → 宿主翻转 storedOpen → effectiveOpen 变 true
                // → 组体展开」走的是同一条事实，点击不再只改行距。
                initiallyOpen: seat.effectiveOpen,
                // 组状态（closed / running / 标题）变了就换一个组头 state：
                // 否则 StableText 的最小展示时间会一直停在旧文案（见 ProcessGroupView）。
                groupVersion: '$turnInfo|${group.closed}|${group.summary.running}|'
                    '${group.summary.runningDetail}|${group.summary.counts.length}',
                liveProcessDetail: policy.liveProcessDetail,
              ),
            ],
          ));
          }
          result = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: blocks,
          );
        } else if (memberRow) {
          // 组体还没填到这一行（越界保护）：组成员仍是零高度，不能画两遍。
          result = const SizedBox.shrink();
        } else {
          result = inner;
        }
        // 锚点行（该轮第一行）：整轮控件画在它**之前**（与原版节点顺序一致）。
        if (turnProcessBlock != null) {
          result = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[turnProcessBlock, result],
          );
        }
        // 缓存键带上组键签名：同一行可能从「非组锚点」变成「组锚点」（流式正文
        // 落定后又接了工具调用）。漏了它就会复用旧的非组头 widget，该行不画组头，
        // 而组体仍走零高度分支 —— 整段过程内容消失。
        _rowCache[row.id] = (
          row,
          result,
          tail,
          // 组容器缓存键必须带上「组的展示状态」：轮结束后 group.closed / summary
          // 会变（running 清空、标题换成完成摘要），而首成员 ChatRow 身份不变、
          // 组键签名也不变 —— 只比前两项就会把「正在运行命令 · pwsh」的旧组头
          // 一直留在界面上（真机 1.9.41 实测）。
          '${processGroupSignatureAt(rows, row.id)}\u0001${_groupRenderSig(scanGroups, row.id)}',
        );
        return result;
      },
      ),
    );
  }

  /// 一行所挂组的**展示状态**签名（缓存键的一部分）。
  ///
  /// 组容器在首成员那一行一次性画出组头 + 组体；轮结束后 `closed` 从 false 变 true、
  /// `summary.running/runningDetail` 被清空（标题从「正在运行命令 · pwsh」变
  /// 「已运行命令」）—— 这些都不改变组键，也不改变首成员 ChatRow 的身份/文本，
  /// 所以旧缓存键会让整页继续显示运行态。这里把「这一行挂的所有组」的
  /// closed + 标题 + 成员数编进签名；另外把同一轮的整轮 seat 也算进去
  /// （读者开合、canCollapse 会改变组体可见性）。
  String _groupRenderSig(ProcessGroupsScan scan, String rowId) {
    final parts = <String>[];
    for (final String key in _processGroupKeysAtByRow(scan, rowId)) {
      final ProcessGroup? g = scan.groups[key];
      if (g == null) continue;
      parts.add('$key|${g.closed}|${g.summary.running}|${g.summary.runningDetail}|'
          '${g.members.length}|${_turnProcessChoices[g.turn]}');
    }
    return parts.join('\u0002');
  }

  /// 组键表查询（不依赖 itemBuilder 里算的 `_groupKeyAt` 是否已就绪）。
  List<String> _processGroupKeysAtByRow(ProcessGroupsScan scan, String rowId) {
    final out = <String>[];
    for (final MapEntry<String, ProcessGroup> e in scan.groups.entries) {
      if (e.value.members.isNotEmpty && e.value.members.first == rowId) {
        out.add(e.key);
      }
    }
    return out;
  }

  /// 该行是否是**某轮第一行**；是则为该轮算出整轮控件（否则 null）。
  ///
  /// 原版 `TurnProcessNodeView` 是 turn 层节点，锚在 `controlAnchorSeq +
  /// processControl(-0.1)`（该轮首个证据之前），与「这一行是不是过程成员」无关：
  ///   * 纯正文轮次（没有过程成员）也要有「已完成，用时 N」；
  ///   * 最后一段过程行在正文之后的轮次，控件仍在**轮首**，不排到正文后面。
  Widget? _turnProcessBlockFor(ChatRow row, PresentationPolicy policy) {
    final String? anchor = _turnProcessAnchorAt[row.turnId];
    if (anchor != row.id) return null;
    // 过程事实沿用列表构建时那一个 `turnInfo`（只有当前轮有真实起止时刻；
    // 更早的轮次只判 closed/renderable，不依赖它）。
    final TurnProcessSeat seat = turnProcessSeat(
      memberCount: _processMemberCountOfTurn[row.turnId] ?? 0,
      info: _listTurnInfo,
      policy: policy,
      storedOpen: _turnProcessChoices[row.turnId],
    );
    if (!seat.renderable) return null;
    return TurnProcessView(
      seat: seat,
      info: _listTurnInfo,
      onToggle: () => _toggleTurnProcess(row.turnId),
    );
  }

  /// [_list] 本次构建使用的整轮过程事实（见 [_turnProcessBlockFor]）。
  TurnProcessInfo _listTurnInfo = const TurnProcessInfo(turnNumber: 0);

  /// 本次构建的组键表：成员行 id -> 组键（只给每组**首条**成员登记）。
  ///
  /// 组容器一次性画在首成员的位置（原版组节点在 flow 里也只有一个
  /// `data-step-process` 容器，`ChatGroupSeat.tsx:191-206`），
  /// 所以其余成员只进组体、不在列表里单独占一行。
  Map<String, String> _groupKeyAt = const <String, String>{};


  /// 本行要画出的组键（按组在轮内的顺序；空表 = 本行不是任何组的首成员）。
  List<String> _processGroupKeysAt(List<ChatRow> rows, int i) {
    final String? raw = _groupKeyAt[rows[i].id];
    if (raw == null || raw.isEmpty) return const <String>[];
    return raw.split('\u0000');
  }

  /// 本轮整轮过程控件的锚点行：`turnId -> 该轮首个过程成员的行 id`。
  ///
  /// 原版锚在 `controlAnchorSeq + processControl(-0.1)`（该轮首个过程证据之前），
  /// 一个轮次只有一个；而过程组按「非过程行」切分，一轮可以有多个组。
  /// 两者不是同一层级，所以整轮控件不能跟着「首个组」走。
  Map<String, String> _turnProcessAnchorAt = const <String, String>{};

  /// 每轮的过程成员总数（见 [_list] 里的 `memberCountByTurn`）。
  Map<String, int> _processMemberCountOfTurn = const <String, int>{};

  /// 整轮开合（原版 `turnProcessOpen` / `setTurnProcessOpen`，`stores.ts:36-59`）。
  ///
  /// 收 **一个**读者选择、按轮记（`turnId -> open`）：原版按
  /// `(turn, answerStep)` 分组存，而本端一轮只有一个过程入口，
  /// 读者点过哪一轮就看哪一轮（`TurnProcessView` 的 `onToggle` 落在轮上）。
  final Map<String, bool> _turnProcessChoices = <String, bool>{};

  /// 队列条上的操作（编辑 / 移除 / 引导）：转给它对应的 inbox 条目。
  Future<void> _updateQueueItem(String itemId, QueueAction action) async {
    final InboxItem? item = _client.inbox
        .where((InboxItem i) => i.id == itemId)
        .firstOrNull;
    if (item == null) return;
    final InboxActionKind kind;
    switch (action.kind) {
      case QueueActionKind.edit:
        kind = InboxActionKind.edit;
      case QueueActionKind.remove:
        kind = InboxActionKind.remove;
      case QueueActionKind.steer:
        kind = InboxActionKind.steer;
    }
    final String? err =
        await _client.updateQueue(item, kind: kind, text: action.text ?? '');
    // 失败必须让用户看见（原版 QueueDock.tsx:32 的 `notify` 只在失败时调用，
    // 成功不弹多余 toast）。早先这里把返回的错误串**直接丢掉**：真机上内核拒绝
    // （如 `session/steer-unavailable`）时界面毫无反应，用户以为点了没生效。
    //
    // 文案口径：优先按操作给原版文案（`QueueStrings.editFailed` 等），
    // 但内核回来的具体原因（错误码/说明）更有诊断价值，所以拼成「文案（原因）」。
    if (err != null) {
      final String base = switch (kind) {
        InboxActionKind.edit => QueueStrings.editFailed,
        InboxActionKind.remove => QueueStrings.removeFailed,
        InboxActionKind.steer => QueueStrings.steerFailed,
      };
      _notifyQueue(error: true, text: '$base（$err）');
    }
  }

  /// 队列操作失败的提示（原版 `notify`，`QueueDock.tsx:32`）。
  void _notifyQueue({required bool error, required String text}) {
    _client.noteNotice(text, error: error);
  }

  void _toggleTurnProcess(String turn) {
    setState(() {
      final bool current = _turnProcessChoices[turn] ?? false;
      _turnProcessChoices[turn] = !current;
    });
    // 缓存会让旧 widget 留在列表里（行对象没变时 `_rowCache` 直接复用），
    // 而组容器是构建期产物 —— 开合变了就整表作废，最省也最不会错。
    _rowCache.clear();
  }

  /// 工作步骤展示档位（原版 `ui-chat.transcriptView`，`chat-settings.ts:9`）。
  /// 未设置时原版默认 detailed（`chat-settings.ts:56`）。
  final TranscriptViewMode _transcriptView = TranscriptViewMode.detailed;

  /// 整轮过程控件的锚点表（实现与口径见 `process_groups.dart` 的
  /// [computeTurnProcessAnchors]）。
  ///
  /// 原版 `turn-process` 节点锚在 `controlAnchorSeq + processControl(-0.1)`，
  /// 即该轮**首个过程证据之前**，**整轮只有一个**；而过程组按「非过程行」
  /// 切分，一轮可以有多个组。两者不是同一层级 —— 早先把整轮控件画在「首个
  /// 组」的组头位，轮内出现「正文 → 工具 → 正文 → 工具」时，「…，正在思考
  /// 下一步」就被夹在了第一段正文与第二批工具之间。
  Map<String, String> _computeTurnProcessAnchors(List<ChatRow> rows) =>
      computeTurnProcessAnchors(rows);

  /// 这一行是否是本轮收尾的助手行（原版 turn-tail 的 closing 节点）。
  ///
  /// 原版取法（`conversation-nodes/turn-tail.ts:70-76`）：
  ///   `finalized.findLast(hasText)` —— 本轮**最后一条有正文**的 assistant
  ///   消息，且 turn 已关闭。轮末动作行只挂在这一条上
  ///   （`chat/TurnTailNodeView.tsx:64-78`），一轮里多个 step 各成一行时
  ///   前面的行没有动作行。
  ///
  /// 手机端近似：从本行往后找，本行之后（到本轮结束）没有别的助手正文行，
  /// 且本轮已经 turn/end（`client.turnOpen == false`）—— 原版在 turn/end 之前
  /// 根本不发布 turn-tail（`turn-tail.ts:121-124`），所以流式期间谁都不挂。
  bool _isTurnTail(List<ChatRow> rows, int index) {
    final row = rows[index];
    if (row.kind != ChatRowKind.assistant || row.text.isEmpty) return false;
    for (var j = index + 1; j < rows.length; j++) {
      final next = rows[j];
      if (next.turnId != row.turnId) {
        // 后面已经进入别的轮次：本行所在轮次必然已结束，且本行是本轮最后
        // 一条正文行 —— 它就是收尾行。
        return true;
      }
      if (next.kind == ChatRowKind.assistant && next.text.isNotEmpty) {
        // 本轮后面还有正文行，收尾行不是本行。
        return false;
      }
    }
    // 本行是本轮最后一条正文行，且后面没有任何行了：只有该轮已经
    // turn/end 才算收尾（原版流式期间不发布 turn-tail）。
    if (row.turnId == _client.turnKey) return !_client.turnOpen;
    return true;
  }

  /// 从已有行推导「当前步骤活动」。
  ///
  /// 手机内核没有桌面版的 `ProcessActivitySummary`（`step/start` 只带
  /// `{turn, step}`），所以这里按行自己推：
  ///   * 找**最后一条**工具行；它还在 running 就按它的工具名映射活动；
  ///   * 没有任何工具行（或最后一条已结束且之后没有新工具）-> thinking。
  ///
  /// 为什么取「最后一条」而不是「第一条 running」：工具是顺序执行的，
  /// 最后一条才是当前正在做的那件事。取第一条会在多工具轮次里一直显示旧活动。
  ///
  /// 现状：过程组的组头已改由 `ProcessGroupHeader` 按组摘要
  /// （`ProcessActivitySummary`）出文案（原版 `ChatGroupSeat.tsx:104-114`），
  /// 这个按行推导的旧口径**暂时没有调用方**。留着不删：它是原版
  /// `ProcessActivitySummary` 在手机上唯一的替代口径，独立步骤行
  /// （`StepProcessRow`，见 `step_process_row.dart`）仍会用它。
  // ignore: unused_element
  StepActivity _currentActivity(List<ChatRow> rows) {
    for (var i = rows.length - 1; i >= 0; i--) {
      final row = rows[i];
      if (row.kind == ChatRowKind.toolCall) {
        if (row.running) {
          return activityOfTool(row.toolName ?? '');
        }
        // 最后一条工具已结束、且它是列表里最后一条工具行：说明模型又在想了。
        return StepActivity.thinking;
      }
    }
    return StepActivity.thinking;
  }

  /// 相邻两行之间的间距，对应原版 --dsh-chat-flow-gap。
  ///
  /// 原版取值（ChatView.module.css）：基础 4；助手回复行前后 12；
  /// turn-process 头行前后 16（本轮暂未实现该行）。
  double _flowGap(ChatRow prev, ChatRow next) {
    const base = 4.0;
    const response = 12.0;
    if (next.kind == ChatRowKind.assistant) return response;
    if (prev.kind == ChatRowKind.assistant) return response;
    return base;
  }

  // ---------------------------------------------------------------- 回到底部

  Widget _toBottom(DshPalette pal) {
    return Positioned(
      right: 20,
      bottom: 16,
      child: AnimatedSlide(
        offset: _awayFromBottom ? Offset.zero : const Offset(0, 0.4),
        duration: reduceMotionOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 160),
        curve: Curves.easeOut,
        child: AnimatedOpacity(
          opacity: _awayFromBottom ? 1 : 0,
          duration: reduceMotionOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 160),
          child: IgnorePointer(
            ignoring: !_awayFromBottom,
            child: Pressable(
              scale: 0.9,
              child: GestureDetector(
                onTap: _jumpToBottom,
                child: Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: pal.buttonFloatingFill,
                    shape: BoxShape.circle,
                    border: Border.all(color: pal.borderL3, width: 0.5),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x0A000000),
                        blurRadius: 16,
                        offset: Offset(0, 4),
                      ),
                    ],
                  ),
                  child: Icon(Icons.arrow_downward, size: 17, color: pal.labelPrimary),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 工作区是否已就绪。
  ///
  /// 原版 `inert = sessionId === undefined || (hero && chipTitle === undefined)`；
  /// 这里等价为「已有选定工作区」。未选时输入卡显示虚线占位态。
  bool get _workspaceReady => _client.selectedWorkspaceId != null;

  // ---------------------------------------------------------------- 输入

  /// 输入卡容器：原版 `InputBar .root` 的侧余量 + 卡上限。
  Widget _composer(DshPalette pal, ChatMetrics metrics) {
    // 量输入区实测高度（原版 --dsh-composer-height）。用 LayoutBuilder 而不是
    // 自定义 RenderObject：只要拿到约束即可，不介入布局、不触发重建。
    // TurnNavigator 在下一帧读这个值时自然是最新的。
    return LayoutBuilder(
      builder: (context, constraints) {
        _lastComposerHeight = constraints.maxHeight;
        return Padding(
          // `.root`：`padding: 0 clearance 4px`。
          padding: EdgeInsets.fromLTRB(
            metrics.sideClearance,
            0,
            metrics.sideClearance,
            4,
          ),
          // 原版 `InputBar.tsx:440-607` 的 `.root` 是 column/align center：
          // card（:461-601）之后才是 dock（:602-607），两者是**兄弟**。
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              _inputCard(pal, hero: false, metrics: metrics),
              _composerDock(pal, metrics, hero: false),
            ],
          ),
        );
      },
    );
  }

  /// 输入卡下方的 dock（原版 `InputBar.tsx:602-607` 的 `${css.dock}`）。
  ///
  /// 结构照原版：`<div className={css.dock}>
  ///   {variant === 'composer' && ... ? renderSlot('conversation.composer.dock', {}) : null}
  ///   {activity ? null : ContextMeter}
  /// </div>` —— 依次是「统计条（原版 slot conversation.composer.dock，
  /// apply.ts:477 注册为 list/session）」与「上下文用量环」。
  ///
  /// 几何（`InputBar.module.css`）：
  ///   * `.dock { display:flex; align-items:center; justify-content:center;
  ///     gap:12px; padding-top:4px }`；
  ///   * 非 hero `min-height: calc(22px + secondary-delta)` —— 预留一行，
  ///     读数到达时输入卡高度不跳；
  ///   * `.hero .dock:empty { display: none }` —— hero 且 dock 空时不占高。
  ///
  /// 本内核没有投影推送通道（见 lib/dsh/session_stats.dart 顶部注释），
  /// 统计条的数据由客户端折叠，所以这里直接吃 `_client.windowStats` / `_client.tokenUsage`。
  Widget _composerDock(DshPalette pal, ChatMetrics metrics, {required bool hero}) {
    // 原版 dock 里的两项：统计条（slot）与上下文环（有「活动」时不画）。
    // 本移植版没有原版那个 `activity` 概念（turn 正在跑时的临时读数区），
    // 按等价语义用「正在流式」代替：流式期间隐藏环（「活动态优先于占用读数」）。
    final Widget? meter = _client.streaming
        ? null
        : ContextMeter(
            pressure: _client.contextPressure == null
                ? null
                : ContextPressure.fromWire(_client.contextPressure),
            breakdown: ContextBreakdown.nullableFromWire(
              _client.contextBreakdown,
            ),
          );
    final Widget pills = StatsPills(
      stats: _client.windowStats,
      usage: _client.tokenUsage,
      mode: _statsMode,
      metrics: metrics,
    );
    // 原版 `.hero .dock:empty { display: none }`：hero 且 Dock 里没有任何子项时
    // 整块不占高。`ActivityPill` / `UsagePill` 在读数缺席时各自不画
    // （`StatsPills` 在两颗都空时直接返回 `SizedBox.shrink()`，见 stats_pills.dart），
    // 这里用同一条判据：hero + 环不画 + 统计条整条空 → 不占高。
    if (hero && meter == null && pills is SizedBox) return const SizedBox.shrink();
    // 原版 dock 的 `gap: 12px` 只用于单行；窄屏改由 `StatsPills` 自己按可用宽
    // 决定分行（统计条与上下文环各占一行）。真机 1.9.25 截图「2 轮…」「10…」：
    // 单行两个 Flexible 把每颗 pill 压到一半宽以下（412 屏实测每颗只剩 50px）。
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: metrics.secondaryLine(22)),
        child: StatsDockView(
          dockGap: _client.streaming ? 0 : 12,
          pills: pills,
          meter: meter,
        ),
      ),
    );
  }

  /// 输入卡。原版 `InputBar.module.css` 的 `.card`：
  /// 圆角 28（`--dsw-radius-panel`）、底色 input-major、柔和投影、上内边距 8、gap 12。
  ///
  /// 未选工作区时（`inert`）进虚线态：抹掉 0.5px 描边，改画 1px 虚线框，
  /// 整张卡成为一个点击目标。这是原版 `.cardWorkspaceTrigger` 的行为，
  /// 也是之前完全没做的一处。
  Widget _inputCard(
    DshPalette pal, {
    required bool hero,
    required ChatMetrics metrics,
  }) {
    // workspaceReady 目前恒为 false：本版还没接工作区 RPC，
    // 所以 hero 态与原版一样显示「未选工作区」的虚线占位。
    final trigger = hero && !_workspaceReady;
    final card = Container(
      constraints: BoxConstraints(maxWidth: metrics.cardMaxWidth),
      decoration: BoxDecoration(
        color: pal.inputMajor,
        borderRadius: BorderRadius.circular(DshRadius.panel),
        // 虚线态下 CSS 把 elevation 描边颜色置 transparent，只剩投影。
        border: trigger ? null : Border.all(color: pal.borderL2, width: 0.5),
        boxShadow: [
          BoxShadow(
            color: pal.dark ? const Color(0x33FFFFFF) : const Color(0x08000000),
            blurRadius: 16,
            offset: const Offset(0, 4),
          ),
          BoxShadow(
            color: pal.dark ? const Color(0x14FFFFFF) : const Color(0x05000000),
            blurRadius: 24,
          ),
        ],
      ),
      // `.card` gap 12：文本区与按钮行之间。
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // r3z：待发送附件轨贴在编辑器**上方**（原版 `ComposerAttachments`
          // 在 `.card` 内的编辑器之前，`InputBar.tsx:474-486`）。
          // 没有附件时 `_attachmentsRail()` 返回零高度盒子。
          _attachmentsRail(),
          Padding(
            // `.input`：`padding: 4px 8px 0 14px`。
            padding: const EdgeInsets.fromLTRB(14, 4, 8, 0),
            child: ConstrainedBox(
              // hero 态输入区 min-height 52（两行），docked 态 36（一行）。
              constraints: BoxConstraints(minHeight: hero ? 52 : 36),
              child: TextField(
                controller: _input,
                focusNode: _focus,
                // 原版 `--dsh-composer-text-max-height: 336px` = 14 行 × 24。
                maxLines: 14,
                minLines: hero ? 2 : 1,
                textInputAction: TextInputAction.newline,
                keyboardType: TextInputType.multiline,
                cursorColor: pal.businessPrimary,
                // 原版 `InputBar.module.css:77-78`：
                // `font-size: var(--dsh-content-font-size, 14px)`、
                // `line-height: calc(24px + var(--dsh-content-font-delta, 0px))`。
                // 也就是「字号 = 用户设置值，行高 = 24 + 差量」，与正文同轴。
                style: DshText.body.copyWith(
                  color: pal.labelPrimary,
                  fontSize: metrics.size(14),
                  height: metrics.line(24) / metrics.size(14),
                ),
                decoration: InputDecoration(
                  // 幽灵提示优先于占位文案（原版 InputBar.tsx:409-426 的 claim hint
                  // 是「在正文末尾追加一段 caption 色的生成内容」，见
                  // InputBar.module.css:210-216；手机端 TextField 只能落在占位位，
                  // 语义仍按原版条件走：认领态 + 参数为空才出现）。
                  hintText: ghostHintFor(
                        draft: _input.text,
                        claim: _composerClaim(),
                        claimActive: _claimActive(),
                        hasGoal: _client.goal != null,
                      ) ??
                      composerPlaceholder(
                        // 原版 `disabled` 只有「会话不可用」一档（placeholder.unavailable），
                        // 本端的「未选工作区」是同一个不可用态。
                        disabled: trigger,
                        // 本内核没有 plan 投影（见 composer_hint.dart 的类注释），恒 false。
                        planActive: false,
                      ),
                  hintMaxLines: hero ? 2 : 1,
                  // 占位文案跟随输入区字号（原版 placeholder 继承 `.card` 的
                  // font-size / line-height，没有单独声明，见 InputBar.module.css:77-78）。
                  hintStyle: DshText.body.copyWith(
                    color: trigger ? pal.labelCaption : pal.labelCaption,
                    fontSize: metrics.size(14),
                    height: metrics.line(24) / metrics.size(14),
                  ),
                ),
                // 不用 setState：每敲一个字符就重建整页（含整个消息列表）
                // 是最直接的卡顿源。发送按钮自己监听 controller。
                // 软键盘的确认键最终走到这里；_send 内部的 IME 守卫负责
                // 拦掉「候选词上屏」那一下回车（原版 ui-chat/src/client/keymap.ts:265-269）。
                onSubmitted: (_) => _send(fromEnter: true),
              ),
            ),
          ),
          // 按钮行：+, 模型选择, 发送（原版 InputBar `.row`）。
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: _input,
            builder: (context, value, _) {
              // r3z：纯附件（正文为空但有附件）也允许发送 —— 与 DshClient.send
              // 的同一判据（内核本来就接受纯附件 prompt）。
              final ComposerAttachmentDraft draft = _attachmentDraft;
              final bool hasReadyAttachment = draft.items.any(
                  (PendingAttachment a) => a.ready);
              final bool hasBlockingAttachment = draft.hasUploading;
              final canSend = (value.text.trim().isNotEmpty ||
                      hasReadyAttachment) &&
                  !hasBlockingAttachment &&
                  !_sending;
              return ComposerControls(
                pal: pal,
                models: _client.modelOptions,
                selectedModel: _client.selectedModel,
                // 思考等级：内核会按当前模型的能力上限裁剪，这里只列可选项。
                reasoning: _client.reasoningEffort,
                reasoningChoices: _client.reasoningChoices,
                canSend: canSend,
                sending: _sending,
                // 原版是 JS 量宽判定（`observeControlRow` 量出子元素自然宽度和 >
                // 可用宽才加 `data-model-compact`）。这里同样不做外层猜测：
                // 判定已移进 ComposerControls 内部，用控件行的**真实可用宽度**
                // 逐档降级。早先这里传 `MediaQuery.sizeOf(context).width <= 420`，
                // 用的是整屏宽而非控件行宽，360 宽机型上判成「不用 compact」，
                // 右组自然宽 373.3 > 可用 344，直接 RenderFlex 溢出 29px。
                modelCompact: false,
                inert: trigger,
                // 权限 chip 的读写口（task-89 接线）。传 null 时 chip 整颗不渲染，
                // 界面宁可少一个控件也不画一个停在假值的「安全等级」；
                // 这里接上真正的 settings.permission.mode 读写，chip 才出现。
                // 按连接句柄判等（DshClientPermissionAccess.==），每次 build
                // 新建一个实例也不会触发重复读服务端。
                permission: _permissionAccess,
                // 运行中且草稿为空 -> 主按钮变「停止」。
                running: _client.streaming,
                // rc2 模型目录的逐 provider 失败文案（g3 报告：UI 侧已就绪，只差这一行）。
                // 文案由 `ModelGroupFailure.warningText()` 出
                // （`model_badge_row.dart:126`），这里只做数据源接线：
                // 内核目录的 `failures[]`（`DshClient.modelCatalogFailures`）
                // 逐条转成 `ModelGroupFailure` 后再取整句文案。
                groupFailures: _client.modelCatalogFailures
                    .map((f) => ModelGroupFailure(
                          id: f.id,
                          name: f.name,
                          message: f.message,
                        ).warningText())
                    .toList(),
                // 原版 `+` 是「添加文件或调用指令」入口，打开的是命令菜单
                // （`InputBar.tsx:506-518`，`aria-label = input.commands`）。
                // 早期实现让它开侧栏抽屉，语义完全错位：用户点加号没有「添加」路径。
                onAdd: _toggleCommandMenu,
                onSend: _send,
                onStop: () => _client.cancel(),
                onSelectModel: (m) =>
                    _client.selectModel(m.id, provider: m.provider),
                onSelectReasoning: (e) => _client.setReasoningEffort(e),
                // 模型目录失败态与重试（原版 ModelSelect.tsx:550-555 的 error + retry）。
                // 早先 client 静默吞异常，空目录整块消失、用户坏了也不知道。
                modelsFailure: _client.modelCatalogFailure,
                onReloadModels: () => _client.reloadModels(),
                badgeLocale: _client.uiLocale,
              );
            },
          ),
          // 队列 dock —— 原版 `QueueDock.tsx:397-401` 挂在 `conversation.input.dock`，
          // order 20，位置在输入卡**上方**（GoalBar / ApprovalPanel / QuestionPanel 之后）。
          //
          // 数据来自 inbox 投影（`client.inbox`，解析口径见 `dsh/inbox_queue.dart`）；
          // 内核不推该帧时列表为空，`QueueDock` 走 `QueueDock.tsx:136` 的
          // `rowCount === 0 → return null` 整块不画 —— 与原版「队列空」一致。
          if (!trigger)
            QueueDock(
              items: <QueueItem>[
                for (final InboxItem item in _client.inbox)
                  if (item.placement == InboxPlacement.queued)
                    QueueItem(
                      id: item.id,
                      textBlocks: <String>[item.text],
                      nonTextBlocks: item.nonTextBlocks,
                    ),
              ],
              // 原版 composer_enter === 'queue' 才谈得上排队；本内核该设置默认 queue
              // （settings/endpoints.cc:374）。
              running: _client.streaming,
              updateQueue: _updateQueueItem,
              notify: _notifyQueue,
            ),
          // 输入框底部 dock 已移到卡片**外**（见 _composerDock 与其上方注释）：
          // 原版 `InputBar.tsx:602-607` 的 `<div className={css.dock}>` 是 `.card` 关闭
          // 之后的**兄弟节点**，不是卡片子项（用户实机上看到的「用量画在输入框里」
          // 就是早先把它放在 Column 里的后果）。
          // 插件 slot：原版 `conversation.input.dock` 的渲染位置。
          // 只有插件确实往这个槽注册了组件时才占高度（没有注册项时
          // PluginSlotHost 直接返回 fallback = 0 高度），所以这里不会
          // 改动既有布局。
          if (!trigger)
            PluginSlotHost(
              slotName: 'conversation.input.dock',
              client: _client,
              context: <String, dynamic>{
                'sessionId': _client.sessionId ?? '',
              },
            ),
        ],
      ),
    );
    if (!trigger) return card;
    // 虚线框：CSS 用 ::after 叠在内容之上，且 pointer-events: none。
    // Flutter 没有 dashed BorderSide，只能自绘，所以用 foregroundPainter。
    return GestureDetector(
      onTap: _toggleSidebar,
      child: CustomPaint(
        foregroundPainter: _DashedRoundedBorder(
          color: pal.borderL4,
          radius: DshRadius.panel,
        ),
        child: card,
      ),
    );
  }

}

// =============================================================================
// 任务清单 dock（原版 `skeleton/TodoPanel.tsx` + `TodoPanel.module.css`）
// =============================================================================

/// 原版头部左侧的 checklist 图标（`IconChecklistOutlineRegular`）。
///
/// 几何逐条取自原版 artwork 的 `checklist-outline`（viewBox 0 0 16 16、
/// 四个 path、stroke-width 由组件给）：两个 3.5×3.5 的圆 + 两条横线。
/// `icons.dart` 里没有这个字形（那里只收了会话页用到的十来个），
/// 而本文件的写入范围不含 icons.dart，所以就地声明一份。
abstract final class _TodoGlyph {
  static final Path checklist = () {
    final Path p = Path();
    // 圆（三点五次贝塞尔的圆近似，原样搬 SVG 的 C 段）。
    void circle(double cx, double cy, double r) {
      // 4.7165 = cx + r * 0.5523，3.5335 = cy - r * 0.5523，余同。
      final double k = r * 0.55228;
      p.moveTo(cx, cy + r);
      p.cubicTo(cx + k, cy + r, cx + r, cy + k, cx + r, cy);
      p.cubicTo(cx + r, cy - k, cx + k, cy - r, cx, cy - r);
      p.cubicTo(cx - k, cy - r, cx - r, cy - k, cx - r, cy);
      p.cubicTo(cx - r, cy + k, cx - k, cy + r, cx, cy + r);
      p.close();
    }
    circle(3.75, 4.5, 1.75);
    circle(3.75, 11.5, 1.75);
    // 两条横线 M7.5 4.5H13.5 / M7.5 11.5H13.5（原版是同一条几何两处 y）。
    p.moveTo(7.5, 4.5);
    p.lineTo(13.5, 4.5);
    p.moveTo(7.5, 11.5);
    p.lineTo(13.5, 11.5);
    return p;
  }();

  static const List<double> checklistVb = <double>[0, 0, 16, 16];
}

/// 原版文案（`conversation/src/client/locales.ts:86-92`，逐字照抄）。
abstract final class TodoStrings {
  /// `todo.title`（locales.ts:86）。
  static const String title = '任务';

  /// `todo.status.completed`（locales.ts:90）。
  static const String statusCompleted = '已完成';

  /// `todo.status.inProgress`（locales.ts:91）。
  static const String statusInProgress = '进行中';

  /// `todo.status.pending`（locales.ts:92）。
  static const String statusPending = '待处理';

  /// `todo.progress.done`（locales.ts:87）：`{done} 已完成`。
  static String progressDone(int done) => '$done 已完成';

  /// `todo.progress.active`（locales.ts:88）：`{active} 进行中`。
  static String progressActive(int active) => '$active 进行中';

  /// `todo.progress.pending`（locales.ts:89）：`{pending} 待处理`。
  static String progressPending(int pending) => '$pending 待处理';

  /// 原版 `progressLabel` 的段间分隔符：**en space (U+2002) + `·` + en space**
  /// （TodoPanel.tsx:56-62；注释 :56-57 说明为什么必须是宽空格 —— HTML 会把
  /// 连续 ASCII 空格折叠，只有 U+2002 才能撑出间距）。
  static const String progressSeparator = '\u2002·\u2002';
}

/// 清单头部的进度串（原版 `progressLabel`，TodoPanel.tsx:51-63，逐行照抄）。
///
/// 规则：分别数三态，**零计数的段整段省略**（当作噪声）；空清单返回空串
/// ——但空清单根本不会走到这里（面板在 `todos.length == 0` 时整块不渲染）。
String todoProgressLabel(Iterable<TodoItem> todos) {
  var done = 0;
  var active = 0;
  var pending = 0;
  for (final item in todos) {
    if (item.status == TodoItem.completed) {
      done++;
    } else if (item.status == TodoItem.inProgress) {
      active++;
    } else {
      // 原版 pending = todos.length - done - active（:55）：不在三态词表里的
      // 状态也会被算作「待处理」，与内核侧 validateStatus 的封闭词表同义。
      pending++;
    }
  }
  return <String>[
    if (done > 0) TodoStrings.progressDone(done),
    if (active > 0) TodoStrings.progressActive(active),
    if (pending > 0) TodoStrings.progressPending(pending),
  ].join(TodoStrings.progressSeparator);
}

/// 任务清单条（原版 `TodoPanel`，`TodoPanel.tsx:65-100`）。
///
/// 形状逐条照抄：
///   * 容器是 `section`，`aria-label = t('todo.title')`（中文「任务」）、
///     `data-testid="todo-panel"`；
///   * `.body`：`display:flex; flex-direction:column; gap:8; padding:6px 12px`
///     （`TodoPanel.module.css:35-40`）；
///   * 头部是**整行可点的按钮**：`aria-expanded = !collapsed`，点击翻转折叠
///     （TodoPanel.tsx:72-84）；行内依次是 checklist 图标（aria-hidden）、
///     标题（13/24 w500 label-primary）、进度串（13/20 w400 label-tertiary，
///     flex 1 + 省略号）、chevron（`collapsed ? up : down`，aria-hidden）；
///   * 折叠态是**默认**（`useState(true)`，:66）；
///   * 展开时画 `ul`：每项 13/20 label-secondary，左侧 16×16 状态点槽
///     （`.glyph`），右侧正文单行省略（`.item` gap 10，`.content` nowrap
///     ——:99-121 的注释：「Figma strip is single-line; long items ellipsize
///     with no inline expand.」）；列表 `max-height: 180px` 可滚（:88-97）；
///   * 状态点用 ui-primitives 的 `StateDot`：completed→done、in_progress→ongoing、
///     pending→idle（:30-38），旁边用 `aria-label` 念状态文案（:41-49 与 :89）。
///
/// 渲染位置：原版注册进 `conversation.input.dock`，id `'todo'`、**order 0**
/// （:112-119），即输入卡上方那一列 dock 的第一条。
class TodoPanel extends StatefulWidget {
  const TodoPanel({
    super.key,
    required this.todos,
    required this.pal,
  });

  /// 当前清单；空表时整块不渲染（原版 :67 的 `todos.length === 0` 早退）。
  final List<TodoItem> todos;
  final DshPalette pal;

  @override
  State<TodoPanel> createState() => _TodoPanelState();
}

class _TodoPanelState extends State<TodoPanel> {
  /// 折叠态，原版初值就是 `true`（TodoPanel.tsx:66 的 `useState(true)`）。
  bool _collapsed = true;

  @override
  Widget build(BuildContext context) {
    if (widget.todos.isEmpty) return const SizedBox.shrink();
    final DshPalette pal = widget.pal;
    // `.root` 的水平几何照 css:6-21：宽度吃掉两侧 clearance 与 4 个 dock inset。
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    return Padding(
      // 与同槽的 QueueDock / GoalBar 一样，水平对齐输入卡。
      padding: EdgeInsets.symmetric(
        horizontal: metrics.sideClearance + metrics.dockInset * 2,
      ),
      child: Container(
        // `.root`：圆角 16（`--dsw-radius-lg`）、底色 `--dsw-specific-menu`、
        // `box-shadow: var(--dsw-elevation-panel)`（css:22-27）。
        decoration: BoxDecoration(
          color: pal.menuSurface,
          borderRadius: BorderRadius.circular(DshRadius.lg),
          border: Border.all(color: pal.borderL1, width: 0.5),
        ),
        child: Padding(
          // `.body`：`padding: 6px 12px`、`gap: 8`（css:35-40）。
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _header(pal),
              if (!_collapsed) ...<Widget>[
                const SizedBox(height: 8),
                _list(pal),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 头部：整行可点，折叠开关（原版 `.header`，css:42-52）。
  Widget _header(DshPalette pal) {
    return Semantics(
      expanded: !_collapsed,
      button: true,
      label: TodoStrings.title,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _collapsed = !_collapsed),
        child: Row(
          // `.header`：`gap: 10`（css:42-52）。
          children: <Widget>[
            // `.lead`：图标槽，颜色 label-tertiary（css:54-59）。
            DshIcon(
              path: _TodoGlyph.checklist,
              viewBox: _TodoGlyph.checklistVb,
              size: 14,
              color: pal.labelTertiary,
            ),
            const SizedBox(width: 10),
            // `.title`：13/24 w500 label-primary（css:61-67）。
            Text(
              TodoStrings.title,
              style: TextStyle(
                fontSize: 13,
                height: 24 / 13,
                fontWeight: FontWeight.w500,
                color: pal.labelPrimary,
              ),
            ),
            const SizedBox(width: 10),
            // `.progress`：flex 1、13/20 w400 label-tertiary、省略号（css:69-79）。
            Expanded(
              child: Text(
                todoProgressLabel(widget.todos),
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  fontWeight: FontWeight.w400,
                  color: pal.labelTertiary,
                ),
              ),
            ),
            const SizedBox(width: 10),
            // chevron：`collapsed ? up : down`（TodoPanel.tsx:81-83）。
            DshIcon(
              path: _collapsed ? DshIcons.chevronUp : DshIcons.chevronDown,
              viewBox: _collapsed
                  ? DshIcons.chevronUpVb
                  : DshIcons.chevronDownVb,
              size: 14,
              color: pal.labelTertiary,
            ),
          ],
        ),
      ),
    );
  }

  /// 展开后的清单（原版 `.list`，css:88-97；行 css:99-121）。
  Widget _list(DshPalette pal) {
    return ConstrainedBox(
      // `.list`：`max-height: 180px; overflow-y: auto`（css:88-97）。
      constraints: const BoxConstraints(maxHeight: 180),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            for (var i = 0; i < widget.todos.length; i++) ...<Widget>[
              // `.list` 的 `gap: 8`（css:91）。
              if (i > 0) const SizedBox(height: 8),
              _item(pal, widget.todos[i]),
            ],
          ],
        ),
      ),
    );
  }

  /// 一行任务（原版 `.item`，css:99-107）。
  Widget _item(DshPalette pal, TodoItem todo) {
    // 状态点取色照原版 `statusDotState`（TodoPanel.tsx:30-38）：
    // completed→done、in_progress→ongoing、pending→idle。
    final TeamStateDotState dot = switch (todo.status) {
      TodoItem.completed => TeamStateDotState.done,
      TodoItem.inProgress => TeamStateDotState.ongoing,
      _ => TeamStateDotState.idle,
    };
    final String statusLabel = switch (todo.status) {
      TodoItem.completed => TodoStrings.statusCompleted,
      TodoItem.inProgress => TodoStrings.statusInProgress,
      _ => TodoStrings.statusPending,
    };
    return Row(
      // `.item`：`gap: 10`（css:99-107）。
      children: <Widget>[
        // `.glyph`：16×16 状态点槽（css:109-115），旁边用 aria-label 念状态。
        Semantics(
          label: statusLabel,
          child: SizedBox(
            width: 16,
            height: 16,
            child: Center(
              child: TeamStateDot(state: dot, pal: pal),
            ),
          ),
        ),
        const SizedBox(width: 10),
        // `.content`：13/20 label-secondary，单行省略（css:99-121）。
        Expanded(
          child: Text(
            todo.content,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              height: 20 / 13,
              color: pal.labelSecondary,
            ),
          ),
        ),
      ],
    );
  }
}

/// 1px 虚线圆角框。
///
/// Flutter 的 `BorderStyle` 只有 none/solid，没有 dashed，所以只能走
/// `PathMetrics.extractPath` 自己按 3px 划、3px 空切段——这是 Chrome
/// 渲染 `1px dashed` 时的实际节奏（约 3×strokewidth）。
///
/// 描边完全画在框内侧（对应 CSS 的 `inset: 0` + `border-box`），
/// 所以路径按半个笔画宽内缩。
class _DashedRoundedBorder extends CustomPainter {
  const _DashedRoundedBorder({required this.color, required this.radius});

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    const stroke = 1.0;
    const dash = 3.0;
    const gap = 3.0;
    final rrect = RRect.fromRectAndRadius(
      Rect.fromLTWH(
        stroke / 2,
        stroke / 2,
        size.width - stroke,
        size.height - stroke,
      ),
      Radius.circular(radius - stroke / 2),
    );
    final path = Path()..addRRect(rrect);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke;
    for (final metric in path.computeMetrics()) {
      var d = 0.0;
      while (d < metric.length) {
        final end = d + dash;
        canvas.drawPath(
          metric.extractPath(d, end > metric.length ? metric.length : end),
          paint,
        );
        d = end + gap;
      }
    }
  }

  @override
  bool shouldRepaint(_DashedRoundedBorder old) =>
      old.color != color || old.radius != radius;
}

/// 让「内容变高」与「贴底」在**同一帧**完成的滚动物理层。
///
/// 背景：对话列表此前用 post-frame `jumpTo(maxScrollExtent)` 补跳。那种做法的问题是
/// 布局按旧 offset 完成、绘制也已经发生，offset 要等到**下一帧**才被纠正；流式时
/// 每段内容增长都会产生一次位置突变 —— 用户看到的就是「画面一直在跳」
/// （实测 40 段里有 29 次跳变）。
///
/// 这里改用 [ScrollPhysics.adjustPositionForNewDimensions]：它在**新尺寸算完、绘制之前**
/// 被调用，返回的 pixels 直接决定这一帧画在哪，于是内容变高的同一帧里就已贴底。
///
/// 只做一件事：跟随态且高度**变大**时贴底。其余情况一律交回父类，因此：
///   * 用户上翻（`_awayFromBottom` 真）后返回父类结果，**不被拉回**（24px/8px 滞回不变）；
///   * 内容变矮（思考块收起等）不主动往上滚；
///   * 短会话没有可滚范围，保持顶部对齐，不引入 `reverse: true`；
///   * 回到底部按钮、轮次跳转、切视图恢复都走各自的显式 jumpTo/animateTo，不受影响。
class _BottomStickyPhysics extends ScrollPhysics {
  const _BottomStickyPhysics({required this.follow, super.parent});

  /// 是否处于「跟随贴底」状态（外部注入，读 ChatPage 的 `_awayFromBottom`）。
  final bool Function() follow;

  /// **必须保留 parent 链**：父类才是平台默认 physics（Clamping / Bouncing /
  /// RangeMaintaining 等）。丢掉它等于把平台行为顶掉，回弹、越界、范围维持全变样。
  @override
  _BottomStickyPhysics applyTo(ScrollPhysics? ancestor) => _BottomStickyPhysics(
        follow: follow,
        parent: buildParent(ancestor),
      );

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    // 默认路径：完全交给父类（含用户上翻后的行为，与改动前逐字一致）。
    final double fallback = super.adjustPositionForNewDimensions(
      oldPosition: oldPosition,
      newPosition: newPosition,
      isScrolling: isScrolling,
      velocity: velocity,
    );

    // 1.9.44 起：**不再**在这里瞬跳到 maxScrollExtent。
    //
    // 用户要求「匀速缓慢上滑」：同帧贴底会让画面在模型输出突发时一次跳很远、
    // 停顿时又完全不动 —— 观感就是跳动。现在这里一律交给父类（保持平台行为），
    // 跟随态下的匀速追赶由 [_smoothFollowTick]（Ticker）负责。
    return fallback;
  }
}