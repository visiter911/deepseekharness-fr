/// 创作推荐卡片（原版 create_personalized_page 卡片的正文）。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
/// - 正文与状态推导：dsh-client-ui-creation-recommendations/src/client/Card.tsx
///   （:26-41 阶段/原因/应用结果表，:43-61 地点选择器，:68-159 渲染与动作）
/// - 尺寸：同包 src/client/Card.module.css（逐条标在下方）
/// - 折叠预览算法：dsh-client-ui-action-cards/src/client/Card.tsx:38-67
///   （FOLD_WIDTH = 260，宽字素算 2）
/// - 文案：同包 src/client/locales.ts:44-78 的 zh 字典（逐字照抄）
/// - 数据形状：dsh-creation-recommendations/src/types.ts:4-38
///   （CreationSlot / PageDetails / PagePhase / PageData / PageVerb / PageLocation）
/// - 提示块记忆：同包 src/client/info-store.ts:6-8（浏览器级持久偏好）
///
/// 宿主能力：本机内核没有 actionCards 服务，也没有 creation 相关的
/// 远程方法（dsh-core-cpp/src 里 grep actionCards 0 命中）。按 F14 口径，
/// 这里只做可注入接口：act 由调用方传，本文件不发网络请求、不建插件包。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';
import 'menu.dart';
import 'plugin_recommendations.dart'
    show ActionCardFrame, DshCardTokens, RecButton, RecButtonVariant;

// ---------------------------------------------------------------------------
// 文案（原版 locales.ts:44-78 的 zh 字典，逐字照抄）
// ---------------------------------------------------------------------------

/// 卡片中文文案，键与顺序同原版 zh 字典（locales.ts:45-77）。
const Map<String, String> kCreationRecommendationZh = <String, String>{
  'heading': '个性化页面',
  'location': '添加到',
  'creationInfo': '创建方式与 token 消耗',
  'creationMethod': '用创造模式制作新页面，可随时移除',
  'creationCost': '创建可能耗时较长，并消耗大量 token',
  'creationBackground': '点击「创建」后在后台运行，你可以继续聊天',
  'initialContent': '预填内容',
  'expandContent': '展开内容',
  'collapseContent': '收起内容',
  'sidebar-right': '右侧栏',
  'page': '会话 Tab',
  'sidebar-left': '全局页面',
  'custom': '自行撰写',
  'sidebar-rightHint': '在当前会话旁查看',
  'pageHint': '与「对话」「轨迹」并列',
  'sidebar-leftHint': '从左侧入口打开',
  'customHint': '描述你希望放在哪里',
  'customLabel': '你希望放在哪里？',
  'customPlaceholder': '例如：在左侧加一个入口，打开全屏日历',
  'create': '创建',
  'starting': '开始创建…',
  'dismiss': '暂不需要',
  'retry': '重新创建',
  'undo': '撤销',
  'restore': '恢复',
  'restoring': '恢复中…',
  'dismissed': '已忽略',
  'replaced': '已替换',
  'creating': '正在后台创建',
  'cancel': '取消创建',
  'cancelling': '正在取消…',
  'installing': '正在安装…',
  'sourceRetained': '撤销后，源码仍保留在原工作区的 .dsh-created-plugins/ 文件夹中',
  'installed': '已安装',
  'kept': '已保留',
  'removed': '已移除',
  'failed': '创建失败，可重试',
  'interrupted': '创建中断，可重试',
  'unconfirmed': '结果待确认，请重试',
  'invalid-location': '请选择位置，或填写不超过 1,000 字的位置说明',
  'restart-required': '变更已保存，重启 DSH 后生效',
  'overridden': '其他配置覆盖了本次变更',
  'cancelled': '已取消',
  'applicationFailed': '上一步更改未生效，请到插件页查看',
  'applicationCancelled': '上一步更改已取消',
  'transport': '暂时无法确认结果，请重新连接并查看卡片状态后再重试',
  'unknown': '这条推荐已不可用',
  'unavailable': '暂时无法执行，请到插件页面查看',
  'access-denied': '当前连接没有修改插件的权限',
  'not-live-root': '请打开原会话后使用这张卡片',
  'closing': '创建插件正在停止，请等待重新加载后再试',
  'read-only': '当前会话为只读模式，创建页面需要切换权限预设',
  'source-missing': '页面文件已不在，需要重新提案',
};

/// 取文案。原版 zh 是键齐全的 Record；这里缺键回落键名。
String creationRecommendationText(String key) =>
    kCreationRecommendationZh[key] ?? key;

// ---------------------------------------------------------------------------
// 原版常量表
// ---------------------------------------------------------------------------

/// 地点（原版 CreationSlot，types.ts:5）。
enum CreationSlot {
  sidebarRight('sidebar-right'),
  page('page'),
  sidebarLeft('sidebar-left');

  const CreationSlot(this.wire);

  /// wire 上的字面量，逐字等于原版。
  final String wire;

  static CreationSlot? fromWire(Object? raw) {
    for (final CreationSlot slot in CreationSlot.values) {
      if (slot.wire == raw) return slot;
    }
    return null;
  }
}

/// 菜单里的四个选项：三个地点 + custom（Card.tsx:53-55）。
enum CreationLocationChoice {
  sidebarRight('sidebar-right'),
  page('page'),
  sidebarLeft('sidebar-left'),
  custom('custom');

  const CreationLocationChoice(this.wire);

  final String wire;

  static CreationLocationChoice ofSlot(CreationSlot slot) {
    switch (slot) {
      case CreationSlot.sidebarRight:
        return CreationLocationChoice.sidebarRight;
      case CreationSlot.page:
        return CreationLocationChoice.page;
      case CreationSlot.sidebarLeft:
        return CreationLocationChoice.sidebarLeft;
    }
  }
}

/// 自带状态文案的阶段（Card.tsx:26-28）。
const List<String> kCreationPhaseKeys = <String>[
  'dismissed',
  'replaced',
  'creating',
  'installing',
  'cancelled',
  'installed',
  'kept',
  'removed',
  'failed',
  'interrupted',
  'unconfirmed',
];

/// 自带文案的拒绝原因（Card.tsx:30-32）。
const List<String> kCreationReasonKeys = <String>[
  'unknown',
  'access-denied',
  'not-live-root',
  'closing',
  'unavailable',
  'invalid-location',
  'read-only',
  'source-missing',
];

/// 应用结果文案（Card.tsx:35-37）；applied 没有文案。
const Map<String, String> kCreationApplicationKeys = <String, String>{
  'restart-required': 'restart-required',
  'overridden': 'overridden',
  'failed': 'applicationFailed',
  'cancelled': 'applicationCancelled',
};

/// 从候选表里取值，命中就返回（Card.tsx:39-41 的 keyOf）。
String? creationKeyOf(List<String> keys, String value) =>
    keys.contains(value) ? value : null;

// ---------------------------------------------------------------------------
// 数据形状（types.ts:4-38 与 Card.tsx 的 zod schema）
// ---------------------------------------------------------------------------

/// 卡片提议的 details（detailsSchema，Card.tsx:19）。
@immutable
class CreationCardDetails {
  const CreationCardDetails({required this.slot, this.initialContent});

  /// 推荐地点。
  final CreationSlot slot;

  /// 预填内容；新建空页面时为 null（types.ts:11）。
  final String? initialContent;

  /// 解析 proposal.details；失败返回 null（原版此时只画摘要，Card.tsx:82）。
  static CreationCardDetails? fromWire(Object? raw) {
    if (raw is! Map) return null;
    final CreationSlot? slot = CreationSlot.fromWire(raw['slot']);
    if (slot == null) return null;
    final Object? initialContent = raw['initialContent'];
    return CreationCardDetails(
      slot: slot,
      initialContent: initialContent is String ? initialContent : null,
    );
  }
}

/// 卡片已记录的决定里的 data（dataSchema，Card.tsx:20-23）。
@immutable
class CreationCardData {
  const CreationCardData({
    required this.slot,
    this.customLocation,
    this.bundleName,
    this.application,
  });

  /// 用户创建/忽略时选的地点。
  final CreationSlot slot;

  /// 用户自写的地点说明；null 表示用 slot（types.ts:22）。
  final String? customLocation;

  /// 宿主保留的包名（types.ts:24）。
  final String? bundleName;

  /// 最近一次安装/移除的应用结果（types.ts:27）。
  final String? application;

  /// 从宿主 decision.data 解析；形状不符返回 null（原版 parsed.success 为假）。
  static CreationCardData? fromWire(Object? raw) {
    if (raw is! Map) return null;
    final CreationSlot? slot = CreationSlot.fromWire(raw['slot']);
    if (slot == null) return null;
    final Object? customLocation = raw['customLocation'];
    final Object? bundleName = raw['bundleName'];
    final Object? application = raw['application'];
    return CreationCardData(
      slot: slot,
      customLocation: customLocation is String ? customLocation : null,
      bundleName: bundleName is String ? bundleName : null,
      application: application is String ? application : null,
    );
  }
}

/// 卡片已记录的决定（`{callId, action, phase, data?}`）。
@immutable
class CreationCardDecision {
  const CreationCardDecision({required this.phase, this.data});

  /// 阶段原文（可能是共享的 dismissed/replaced，也可能是 PagePhase）。
  final String phase;

  /// 记录的数据；解析失败时为 null。
  final CreationCardData? data;

  static CreationCardDecision? fromWire(Object? raw) {
    if (raw is! Map) return null;
    final Object? phase = raw['phase'];
    if (phase is! String || phase.isEmpty) return null;
    return CreationCardDecision(
      phase: phase,
      data: CreationCardData.fromWire(raw['data']),
    );
  }
}

/// 发给宿主的地点（types.ts:34-38 的 PageLocation）。
@immutable
class CreationPlacement {
  const CreationPlacement({required this.slot, this.customLocation});

  final CreationSlot slot;

  /// 自写地点；最多 1000 字，列表地点时为 null。
  final String? customLocation;

  Map<String, Object?> toJson() => <String, Object?>{
    'slot': slot.wire,
    if (customLocation != null) 'customLocation': customLocation,
  };
}

/// 一次动作的结论（原版 ActionCardResult 的三种 status）。
enum CreationActStatus { settled, refused, unconfirmed }

@immutable
class CreationActResult {
  const CreationActResult(this.status, {this.reason = ''});

  final CreationActStatus status;

  /// 拒绝/待确认原因码。
  final String reason;
}

/// 卡片用到的宿主能力。
///
/// 本机内核没有 actionCards 服务，这里全部由调用方注入；本文件不发网络请求。
abstract interface class CreationCardServices {
  /// 发送一次动作。只有 create / dismiss 带地点（Card.tsx:96）。
  Future<CreationActResult?> act(String verb, {CreationPlacement? placement});

  /// 记住「创建说明已读」，跨会话持久（原版 info-store.ts:7 的浏览器偏好）。
  void setInfoDismissed(bool dismissed);
}

// ---------------------------------------------------------------------------
// 折叠预览（原版 ui-action-cards/Card.tsx:38-67 的 FoldedText）
// ---------------------------------------------------------------------------

/// 折叠预览预算，按拉丁字母宽度计（原版 FOLD_WIDTH，Card.tsx:41）。
const int kFoldedTextWidth = 260;

/// 宽字素算 2 个宽度单位：CJK 汉字、假名、谚文、CJK 标点与全角形式
/// （原版 WIDE_GRAPHEME 正则，ui-action-cards/Card.tsx:39）。
bool isWideFoldedGrapheme(String grapheme) {
  if (grapheme.isEmpty) return false;
  final int c = grapheme.runes.first;
  return (c >= 0x4E00 && c <= 0x9FFF) || // Han
      (c >= 0x3040 && c <= 0x30FF) || // Hiragana + Katakana
      (c >= 0xAC00 && c <= 0xD7AF) || // Hangul syllables
      (c >= 0x1100 && c <= 0x11FF) || // Hangul Jamo
      c == 0x3000 || // 全角空格
      (c >= 0x3001 && c <= 0x303F) || // CJK 标点
      (c >= 0xFF00 && c <= 0xFF60) || // 全角形式
      (c >= 0xFFE0 && c <= 0xFFE6);
}

/// 计算折叠后的预览文本；不折叠时返回 null。
///
/// 原版逻辑（ui-action-cards/Card.tsx:52-61）：先把空白压成单个空格并 trim，
/// 再按**字素**累加宽度（宽字素 2、其余 1），第一次超预算就切到前一个字素并
/// 补 `…`；之后再不超预算就返回 undefined（不折叠）。原文永不被改写。
String? foldedTextPreview(String text) {
  final String compact = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  // Dart 的 characters 扩展把「一个用户可见字符」当一个字素（含 emoji 组合）。
  final List<String> characters = compact.characters.toList(growable: false);
  int width = 0;
  for (int i = 0; i < characters.length; i++) {
    width += isWideFoldedGrapheme(characters[i]) ? 2 : 1;
    if (width > kFoldedTextWidth) {
      final String head = characters.sublist(0, i).join();
      return '${head.trimRight()}…';
    }
  }
  return null;
}

/// 可折叠文本：正文 + 展开/收起按钮（ui-action-cards/Card.tsx:62-66）。
class FoldedText extends StatefulWidget {
  const FoldedText({
    super.key,
    required this.pal,
    required this.text,
    required this.expandLabel,
    required this.collapseLabel,
  });

  final DshPalette pal;
  final String text;
  final String expandLabel;
  final String collapseLabel;

  @override
  State<FoldedText> createState() => _FoldedTextState();
}

class _FoldedTextState extends State<FoldedText> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final String? preview = foldedTextPreview(widget.text);
    final bool folded = preview != null && !_expanded;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          folded ? preview : widget.text,
          style: TextStyle(
            // ui-action-cards/Card.module.css:4 的 .text：
            // margin 8 0 0、font-size 13、line-height 1.7、white-space pre-wrap、
            // color label-secondary。
            fontSize: 13,
            height: 22.1 / 13,
            color: pal.labelSecondary,
          ),
        ),
        if (preview != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: _GhostTextButton(
              pal: pal,
              label: _expanded ? widget.collapseLabel : widget.expandLabel,
              onPressed: () => setState(() => _expanded = !_expanded),
            ),
          ),
      ],
    );
  }
}

/// 纯文字幽灵按钮：原版 `.toggle{margin:8px 0 0; padding-inline:0; height:auto;
/// min-height:24px; font-size:12px}`（ui-action-cards/Card.module.css:5）。
class _GhostTextButton extends StatelessWidget {
  const _GhostTextButton({
    required this.pal,
    required this.label,
    required this.onPressed,
  });

  final DshPalette pal;
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onPressed,
      child: Container(
        constraints: const BoxConstraints(minHeight: 24),
        alignment: Alignment.centerLeft,
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            height: 18 / 12,
            color: pal.labelPrimary,
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 状态推导（纯函数，便于逐阶段测试）
// ---------------------------------------------------------------------------

/// 一张创作卡片此刻该画什么（原版 Card.tsx:82-90 推导的结果）。
@immutable
class CreationCardView {
  const CreationCardView({
    required this.heading,
    required this.phaseKey,
    required this.infoOpen,
    required this.offer,
    required this.installed,
    required this.location,
    required this.slot,
    required this.customLocation,
    this.applicationKey,
    this.statusKey,
    this.rendered = true,
  });

  /// 头部标题（原版 t('heading')）。
  final String heading;

  /// 头部右侧状态（原版 `<span className={css.phase}>{t(phase)}</span>`）。
  final String? phaseKey;

  /// 创建说明块是否展开（原版 infoOpen）。
  final bool infoOpen;

  /// 还提供「创建 / 暂不需要」控制区。
  final bool offer;

  /// 已安装或已保留（显示「撤销」）。
  final bool installed;

  /// 当前选中的地点（菜单值）。
  final CreationLocationChoice location;

  /// 落库用的地点（custom 时仍是它之前的地）。
  final CreationSlot slot;

  /// 自写地点当前文本。
  final String customLocation;

  /// 应用结果文案键（restart-required / overridden / applicationFailed /
  /// applicationCancelled）；null 表示不显示。
  final String? applicationKey;

  /// 失败/错误文案键（动作失败或拒绝原因）。
  final String? statusKey;

  /// 该卡片是否渲染（details 解析失败时为 false，只画摘要）。
  final bool rendered;
}

/// 依据原版 Card.tsx:82-90 推导卡片显示状态。
CreationCardView resolveCreationCardView({
  required CreationCardDetails details,
  required CreationCardDecision? decision,
  required CreationLocationChoice? selected,
  required String? custom,
  required bool? info,
  required bool noticeDismissed,
}) {
  // 原版 Card.tsx:84-86
  final CreationSlot slot =
      selected != null && selected != CreationLocationChoice.custom
      ? _slotOf(selected)
      : (decision?.data?.slot ?? details.slot);
  final CreationLocationChoice location =
      selected ??
      (decision?.data?.customLocation == null
          ? CreationLocationChoice.ofSlot(slot)
          : CreationLocationChoice.custom);
  final String customLocation = custom ?? decision?.data?.customLocation ?? '';
  // 原版 Card.tsx:87：无决定、或处于可重试的阶段时还提供控制区。
  final String? phase = decision?.phase;
  final bool offer =
      decision == null ||
      phase == 'cancelled' ||
      phase == 'failed' ||
      phase == 'interrupted' ||
      phase == 'unconfirmed';
  // 原版 Card.tsx:88：用户没手动切过就用「还提供控制区且未勾掉说明」。
  final bool infoOpen = info ?? (offer && !noticeDismissed);
  // 原版 Card.tsx:89。
  final bool installed = phase == 'installed' || phase == 'kept';
  // 原版 Card.tsx:116：阶段文案只在阶段有名时显示。
  final String? phaseKey = phase == null
      ? null
      : creationKeyOf(kCreationPhaseKeys, phase);
  // 原版 Card.tsx:130-131：应用结果只在非 applied 且阶段不是 failed 时显示。
  final String? application = decision?.data?.application;
  final String? applicationKey =
      application != null && application != 'applied' && phase != 'failed'
      ? kCreationApplicationKeys[application]
      : null;
  return CreationCardView(
    heading: creationRecommendationText('heading'),
    phaseKey: phaseKey,
    infoOpen: infoOpen,
    offer: offer,
    installed: installed,
    location: location,
    slot: slot,
    customLocation: customLocation,
    applicationKey: applicationKey,
    statusKey: null,
    rendered: true,
  );
}

CreationSlot _slotOf(CreationLocationChoice choice) {
  switch (choice) {
    case CreationLocationChoice.sidebarRight:
      return CreationSlot.sidebarRight;
    case CreationLocationChoice.page:
      return CreationSlot.page;
    case CreationLocationChoice.sidebarLeft:
      return CreationSlot.sidebarLeft;
    case CreationLocationChoice.custom:
      // 原版 LocationChoice 的 custom 不落到 slot 上；调用方先判过这一支。
      return CreationSlot.sidebarRight;
  }
}

// ---------------------------------------------------------------------------
// 卡片本体
// ---------------------------------------------------------------------------

/// 创作推荐卡片：头部（标题 + 说明按钮 + 阶段）、提示块、摘要、控制区或落位行。
///
/// 头部尺寸 .header（creation-recommendations/Card.module.css:1）：
/// `display:flex; align-items:center; justify-content:space-between;
///  gap:8px 12px; padding:12px 20px 0; font-size:12px; line-height:1.5;
///  color:label-secondary; flex-wrap:wrap`。
/// .heading `display:inline-flex; align-items:center; gap:4px`；
/// .infoButton `width:28px; padding:0; color:label-secondary`。
class CreationRecommendationCard extends StatefulWidget {
  const CreationRecommendationCard({
    super.key,
    required this.pal,
    required this.details,
    required this.services,
    required this.summary,
    this.decision,
    this.noticeDismissed = false,
    this.text = creationRecommendationText,
  });

  final DshPalette pal;

  /// 卡片提议：details 里是 slot 与可选 initialContent（Card.tsx:69）。
  final Object? details;
  final CreationCardServices services;

  /// 外框给的摘要（标题 + 折叠后的 brief）。
  final Widget summary;
  final CreationCardDecision? decision;

  /// 「创建说明」是否已被用户勾掉（原版 infoDismissed 快照，Card.tsx:77）。
  final bool noticeDismissed;

  /// 取词函数（原版 t 座位）。
  final String Function(String) text;

  @override
  State<CreationRecommendationCard> createState() =>
      _CreationRecommendationCardState();
}

class _CreationRecommendationCardState
    extends State<CreationRecommendationCard> {
  /// 用户在选择器里改过的地点；null 表示还没改过。
  CreationLocationChoice? _selected;

  /// 用户写下的自定义地点；null 表示还没输入过。
  String? _custom;

  /// 用户手动切换过的提示块状态；null 表示跟随原版推导。
  bool? _info;

  /// 在途动作（create / dismiss / cancel / undo / restore）。
  String? _pending;

  /// 动作失败或拒绝时的文案键。
  String? _error;

  /// 「创建说明」的本地勾掉状态：挂载时取宿主传入值，交互后以本地为准。
  late bool _noticeDismissed = widget.noticeDismissed;

  @override
  void didUpdateWidget(CreationRecommendationCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_noticeDismissed && widget.noticeDismissed) {
      _noticeDismissed = true;
    }
  }

  /// 发一次动作（原版 run，Card.tsx:90-103）。
  Future<void> _run(String verb) async {
    final CreationCardDetails? details = CreationCardDetails.fromWire(
      widget.details,
    );
    if (details == null) return;
    setState(() {
      _pending = verb;
      _error = null;
    });
    // 原版 Card.tsx:93：create/dismiss 会顺手勾掉创建说明。
    if (verb == 'create' || verb == 'dismiss') {
      _noticeDismissed = true;
      widget.services.setInfoDismissed(true);
      _info = false;
    }
    final CreationCardView view = resolveCreationCardView(
      details: details,
      decision: widget.decision,
      selected: _selected,
      custom: _custom,
      info: _info,
      noticeDismissed: _noticeDismissed,
    );
    // 原版 Card.tsx:94：只有 create/dismiss 带地点，其余动作不带。
    final CreationPlacement? placement = (verb == 'create' || verb == 'dismiss')
        ? CreationPlacement(
            slot: view.slot,
            customLocation: view.location == CreationLocationChoice.custom
                ? view.customLocation.trim()
                : null,
          )
        : null;
    try {
      final CreationActResult? result = await widget.services.act(
        verb,
        placement: placement,
      );
      if (!mounted) return;
      if (result == null) {
        setState(() => _error = 'transport');
      } else if (result.status != CreationActStatus.settled) {
        setState(() {
          _error =
              creationKeyOf(kCreationReasonKeys, result.reason) ??
              'unavailable';
        });
      }
    } catch (_) {
      // 回包丢失不证明失败；重放靠宿主的持久决定补齐（Card.tsx:99-101）。
      if (mounted) setState(() => _error = 'transport');
    } finally {
      if (mounted) setState(() => _pending = null);
    }
  }

  void _toggleInfo() {
    final CreationCardView view = _view();
    setState(() {
      _info = !view.infoOpen;
      if (view.infoOpen) {
        _noticeDismissed = true;
        widget.services.setInfoDismissed(true);
      }
    });
  }

  CreationCardView _view() {
    final CreationCardDetails? details = CreationCardDetails.fromWire(
      widget.details,
    );
    if (details == null) {
      return const CreationCardView(
        heading: '',
        phaseKey: null,
        infoOpen: false,
        offer: false,
        installed: false,
        location: CreationLocationChoice.sidebarRight,
        slot: CreationSlot.sidebarRight,
        customLocation: '',
        rendered: false,
      );
    }
    return resolveCreationCardView(
      details: details,
      decision: widget.decision,
      selected: _selected,
      custom: _custom,
      info: _info,
      noticeDismissed: _noticeDismissed,
    );
  }

  void _selectLocation(CreationLocationChoice choice) {
    setState(() => _selected = choice);
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final CreationCardDetails? details = CreationCardDetails.fromWire(
      widget.details,
    );
    if (details == null) {
      // 原版 Card.tsx:82：details 解析失败时只画摘要（.body padding 12 20 20）。
      return ActionCardFrame(
        pal: pal,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
            child: widget.summary,
          ),
        ],
      );
    }
    final CreationCardView view = _view();
    final bool busy = _pending != null;
    final String? displayStatus = _error != null && view.offer
        ? widget.text(_error!)
        : (view.statusKey == null ? null : widget.text(view.statusKey!));
    return ActionCardFrame(
      pal: pal,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
          child: Wrap(
            spacing: 12,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    widget.text('heading'),
                    style: TextStyle(
                      fontSize: 12,
                      height: 18 / 12,
                      color: pal.labelSecondary,
                    ),
                  ),
                  const SizedBox(width: 4),
                  _InfoButton(
                    pal: pal,
                    semanticsLabel: widget.text('creationInfo'),
                    onPressed: _toggleInfo,
                  ),
                ],
              ),
              if (view.phaseKey != null)
                Text(
                  widget.text(view.phaseKey!),
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    // .phase{color:label-primary}（creation Card.module.css:8）。
                    color: pal.labelPrimary,
                  ),
                ),
            ],
          ),
        ),
        if (view.infoOpen)
          Padding(
            // .info{margin:12px 20px 0; padding:12px; border-radius:md;
            //  background:bg-module-platform; font-size:13px; line-height:1.7}
            // （creation Card.module.css:4）。
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: pal.modulePlatform,
                borderRadius: BorderRadius.circular(DshRadius.md),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  _InfoLine(pal: pal, text: widget.text('creationMethod')),
                  _InfoLine(
                    pal: pal,
                    text: widget.text('creationCost'),
                    bold: true,
                  ),
                  _InfoLine(pal: pal, text: widget.text('creationBackground')),
                  if (widget.decision?.data?.bundleName != null)
                    _InfoLine(pal: pal, text: widget.text('sourceRetained')),
                ],
              ),
            ),
          ),
        Padding(
          // .body{padding:12px 20px 20px}（creation Card.module.css:9）。
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              widget.summary,
              if (details.initialContent != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        widget.text('initialContent'),
                        style: TextStyle(
                          // .contentLabel{font-size:12px;line-height:1.6;
                          //  color:label-secondary}（creation Card.module.css:11）。
                          fontSize: 12,
                          height: 19.2 / 12,
                          color: pal.labelSecondary,
                        ),
                      ),
                      FoldedText(
                        pal: pal,
                        text: details.initialContent!,
                        expandLabel: widget.text('expandContent'),
                        collapseLabel: widget.text('collapseContent'),
                      ),
                    ],
                  ),
                ),
              if (view.applicationKey != null)
                _CreationStatus(
                  pal: pal,
                  text: widget.text(view.applicationKey!),
                ),
              if (displayStatus != null)
                _CreationStatus(pal: pal, text: displayStatus),
              if (view.offer)
                _CreationControls(
                  pal: pal,
                  view: view,
                  busy: busy,
                  pending: _pending,
                  text: widget.text,
                  onSelect: _selectLocation,
                  onCustomChanged: (String value) =>
                      setState(() => _custom = value),
                  onCreate: () => unawaited(_run('create')),
                  onDismiss: () => unawaited(_run('dismiss')),
                )
              else
                _CreationPlacementRow(
                  pal: pal,
                  view: view,
                  busy: busy,
                  pending: _pending,
                  text: widget.text,
                  onCancel: () => unawaited(_run('cancel')),
                  onUndo: () => unawaited(_run('undo')),
                  onRestore: () => unawaited(_run('restore')),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 说明按钮的告警图标（14px，原版 `IconWarningTriangleOutlineRegular size={14}`，
/// Card.tsx:112）。几何见 ui-primitives/icons/artwork.ts 的 warning-triangle-outline。
class _InfoButton extends StatefulWidget {
  const _InfoButton({
    required this.pal,
    required this.semanticsLabel,
    required this.onPressed,
  });

  final DshPalette pal;
  final String semanticsLabel;
  final VoidCallback onPressed;

  @override
  State<_InfoButton> createState() => _InfoButtonState();
}

class _InfoButtonState extends State<_InfoButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: widget.semanticsLabel,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: widget.onPressed,
        child: Container(
          // .infoButton{width:28px; padding:0; color:label-secondary}
          // （creation Card.module.css:3）。
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: _pressed
                ? DshCardTokens.interactiveActive(widget.pal)
                : null,
            borderRadius: BorderRadius.circular(DshRadius.sm),
          ),
          child: Center(child: _WarningIcon(color: widget.pal.labelSecondary)),
        ),
      ),
    );
  }
}

/// 提示块里的一行：`.info p{margin:0}`、`p + p{margin-top:4px}`、
/// `strong{font-weight:500}`（creation Card.module.css:5-7）。
class _InfoLine extends StatelessWidget {
  const _InfoLine({required this.pal, required this.text, this.bold = false});

  final DshPalette pal;
  final String text;
  final bool bold;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Text(
        text,
        style: TextStyle(
          // .info{font-size:13px; line-height:1.7}（creation Card.module.css:4）。
          fontSize: 13,
          height: 22.1 / 13,
          fontWeight: bold ? FontWeight.w500 : FontWeight.w400,
          color: pal.labelPrimary,
        ),
      ),
    );
  }
}

/// 状态行：`.status{margin:12px 0 0; font-size:12px; line-height:1.6;
/// color:label-secondary}`（creation Card.module.css:16）。
class _CreationStatus extends StatelessWidget {
  const _CreationStatus({required this.pal, required this.text});

  final DshPalette pal;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          height: 19.2 / 12,
          color: pal.labelSecondary,
        ),
      ),
    );
  }
}

/// 控制区：地点行 + （custom 时）自写输入 + 底部动作。
///
/// .controls{display:flex;align-items:center;flex-wrap:wrap;gap:12px;
///  margin-top:16px;padding-top:16px;border-top:.5px solid border-l1}；
/// .controls .footer{margin:0 0 0 auto}；.locationRow{display:flex;
///  align-items:center;gap:8px}；.locationLabel{font-size:12px;line-height:1.6;
///  color:label-secondary}；.locationButton{gap:8px;font-size:13px}
/// （creation Card.module.css:17-21）。
class _CreationControls extends StatelessWidget {
  const _CreationControls({
    required this.pal,
    required this.view,
    required this.busy,
    required this.pending,
    required this.text,
    required this.onSelect,
    required this.onCustomChanged,
    required this.onCreate,
    required this.onDismiss,
  });

  final DshPalette pal;
  final CreationCardView view;
  final bool busy;
  final String? pending;
  final String Function(String) text;
  final ValueChanged<CreationLocationChoice> onSelect;
  final ValueChanged<String> onCustomChanged;
  final VoidCallback onCreate;
  final VoidCallback onDismiss;

  /// 菜单宽度：`.locationMenu{width:264px; max-width:calc(100vw - 24px)}`
  /// （creation Card.module.css:22）。
  static const double kMenuWidth = 264;

  @override
  Widget build(BuildContext context) {
    final bool custom = view.location == CreationLocationChoice.custom;
    final bool customEmpty = view.customLocation.trim().isEmpty;
    return Container(
      margin: const EdgeInsets.only(top: 16),
      padding: const EdgeInsets.only(top: 16),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: pal.borderL1, width: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                text('location'),
                style: TextStyle(
                  fontSize: 12,
                  height: 19.2 / 12,
                  color: pal.labelSecondary,
                ),
              ),
              const SizedBox(width: 8),
              _LocationPicker(
                pal: pal,
                value: view.location,
                disabled: busy,
                menuWidth: kMenuWidth,
                text: text,
                onSelect: onSelect,
              ),
            ],
          ),
          if (custom) ...<Widget>[
            const SizedBox(height: 12),
            Text(
              text('customLabel'),
              style: TextStyle(
                fontSize: 12,
                height: 19.2 / 12,
                color: pal.labelSecondary,
              ),
            ),
            const SizedBox(height: 6),
            _CustomLocationField(
              pal: pal,
              value: view.customLocation,
              enabled: !busy,
              placeholder: text('customPlaceholder'),
              onChanged: onCustomChanged,
            ),
          ],
          Padding(
            // .footer{display:flex;align-items:center;
            //  justify-content:space-between;gap:12px;margin-top:12px}（:14），
            // 且在 .controls 里 margin 归零、只剩靠右（.controls .footer）。
            padding: const EdgeInsets.only(top: 12),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              spacing: 8,
              children: <Widget>[
                RecButton(
                  pal: pal,
                  label: text('dismiss'),
                  onPressed: busy ? null : onDismiss,
                ),
                RecButton(
                  pal: pal,
                  variant: RecButtonVariant.primary,
                  // 原版 Card.tsx:147 的三段文案。
                  label: text(
                    pending == 'create'
                        ? 'starting'
                        : pending == null
                        ? 'create'
                        : 'retry',
                  ),
                  onPressed: busy || (custom && customEmpty) ? null : onCreate,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 地点菜单的面板外壳（外观同 menu.dart 的 DshMenuPanel，不含滚动视图）。
class _LocationMenuPanel extends StatelessWidget {
  const _LocationMenuPanel({
    required this.pal,
    required this.minWidth,
    required this.maxWidth,
    required this.child,
  });

  final DshPalette pal;
  final double minWidth;
  final double maxWidth;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: BoxConstraints(minWidth: minWidth, maxWidth: maxWidth),
      padding: DshMenuStyle.panelPadding,
      decoration: BoxDecoration(
        color: pal.menuSurface,
        borderRadius: BorderRadius.circular(DshMenuStyle.radius),
        boxShadow: <BoxShadow>[
          BoxShadow(color: pal.borderL1, spreadRadius: 0.5),
          const BoxShadow(
            color: Color(0x0A000000),
            blurRadius: 8,
            offset: Offset(0, 3),
          ),
          const BoxShadow(color: Color(0x0D000000), blurRadius: 20),
        ],
      ),
      child: child,
    );
  }
}

/// 地点选择器：outline 小按钮 + 菜单（Card.tsx:43-61）。
///
/// 菜单四项各含一行主标签 + 一行提示（`.locationOption{display:flex;
/// flex-direction:column;gap:2px;line-height:1.5}`，第二行 12px
/// label-secondary，creation Card.module.css:23-24）。
///
/// 为什么不用 menu.dart 的 DshMenuAnchor：原版选一项后菜单**收起**
/// （Card.tsx:52 的 `onSelect` 里 `setOpen(false)`），而 DshMenuAnchor 的
/// 开关手势由它自己握住、不暴露控制器；这里直接用 MenuAnchor + 面板，
/// 选中后关掉自己。面板与行的外观全部取 menu.dart 的同一套常量与组件。
class _LocationPicker extends StatefulWidget {
  const _LocationPicker({
    required this.pal,
    required this.value,
    required this.disabled,
    required this.menuWidth,
    required this.text,
    required this.onSelect,
  });

  final DshPalette pal;
  final CreationLocationChoice value;
  final bool disabled;
  final double menuWidth;
  final String Function(String) text;
  final ValueChanged<CreationLocationChoice> onSelect;

  @override
  State<_LocationPicker> createState() => _LocationPickerState();
}

class _LocationPickerState extends State<_LocationPicker> {
  final MenuController _controller = MenuController();

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    return MenuAnchor(
      controller: _controller,
      // 与 menu.dart:228-240 同一套面板样式。
      style: MenuStyle(
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
        backgroundColor: WidgetStatePropertyAll(pal.menuSurface),
        elevation: const WidgetStatePropertyAll(0),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(DshMenuStyle.radius),
          ),
        ),
      ),
      menuChildren: <Widget>[
        // 面板外观照 menu.dart:54-83 的 DshMenuPanel（同一组常量与阴影），
        // 但**不包 SingleChildScrollView**：本菜单只有四行、不需要滚动，而面板内
        // 的滚动视图会与宿主页面抢 PrimaryScrollController（真机上 Scrollbar 会
        // 断言「多于一个 ScrollPosition」）。
        _LocationMenuPanel(
          pal: pal,
          minWidth: widget.menuWidth,
          maxWidth: widget.menuWidth,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              for (final CreationLocationChoice choice
                  in CreationLocationChoice.values)
                DshMenuItem(
                  pal: pal,
                  label: widget.text(choice.wire),
                  description: widget.text('${choice.wire}Hint'),
                  selected: choice == widget.value,
                  onTap: () {
                    widget.onSelect(choice);
                    _controller.close();
                  },
                ),
            ],
          ),
        ),
      ],
      builder: (BuildContext context, MenuController controller, Widget? _) {
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.disabled
              ? null
              : () {
                  if (controller.isOpen) {
                    controller.close();
                  } else {
                    controller.open();
                  }
                },
          child: Opacity(
            // 原版 `:disabled` 整颗 0.4（Button.module.css:18-21）。
            opacity: widget.disabled ? 0.4 : 1,
            child: RecButton(
              pal: pal,
              variant: RecButtonVariant.outline,
              label: widget.text(widget.value.wire),
              padding: const EdgeInsets.symmetric(horizontal: 12),
              gap: 8,
              // 命中由外层 GestureDetector 掌握，按钮自己不接点击。
              interactive: false,
              onPressed: () {},
              trailing: DshIcon(
                path: DshIcons.chevronDown,
                viewBox: DshIcons.chevronDownVb,
                size: 14,
                color: pal.labelPrimary,
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 自写地点输入：`.customLocation textarea{width:100%;min-height:72px;
///  padding:8px 10px;border:.5px solid border-l4;border-radius:md;
///  background:bg-layer-1;color:label-primary;font-size:13px;line-height:1.7}`
/// 与 `.customLocation{display:flex;flex-direction:column;gap:6px}`
/// （creation Card.module.css:25-28）。maxLength 1000 见 Card.tsx:140。
class _CustomLocationField extends StatelessWidget {
  const _CustomLocationField({
    required this.pal,
    required this.value,
    required this.enabled,
    required this.placeholder,
    required this.onChanged,
  });

  final DshPalette pal;
  final String value;
  final bool enabled;
  final String placeholder;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 72),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: DshCardTokens.layer1(pal),
          borderRadius: BorderRadius.circular(DshRadius.md),
          border: Border.all(color: pal.borderL4, width: 0.5),
        ),
        child: TextFormField(
          initialValue: value,
          enabled: enabled,
          maxLines: 2,
          minLines: 2,
          maxLength: 1000,
          cursorColor: pal.businessPrimary,
          onChanged: onChanged,
          style: TextStyle(
            fontSize: 13,
            height: 22.1 / 13,
            color: pal.labelPrimary,
          ),
          decoration: InputDecoration(
            isDense: true,
            border: InputBorder.none,
            contentPadding: EdgeInsets.zero,
            counterText: '',
            hintText: placeholder,
            hintStyle: TextStyle(
              fontSize: 13,
              height: 22.1 / 13,
              color: pal.labelSecondary,
            ),
          ),
        ),
      ),
    );
  }
}

/// 落位行（不再提供控制区时）：地点说明 + 阶段动作。
///
/// `.placement{display:flex;align-items:center;justify-content:space-between;
///  gap:12px;margin-top:16px;padding-top:12px;border-top:.5px solid border-l1}；
/// .description{font-size:12px;line-height:1.6;color:label-secondary}
/// （creation Card.module.css:12-13）。
class _CreationPlacementRow extends StatelessWidget {
  const _CreationPlacementRow({
    required this.pal,
    required this.view,
    required this.busy,
    required this.pending,
    required this.text,
    required this.onCancel,
    required this.onUndo,
    required this.onRestore,
  });

  final DshPalette pal;
  final CreationCardView view;
  final bool busy;
  final String? pending;
  final String Function(String) text;
  final VoidCallback onCancel;
  final VoidCallback onUndo;
  final VoidCallback onRestore;

  @override
  Widget build(BuildContext context) {
    // 原版 Card.tsx:152 的行文案：`{t('location')} · {customLocation ?? t(slot)}`。
    final String description = view.customLocation.isEmpty
        ? '${text('location')} · ${text(view.slot.wire)}'
        : '${text('location')} · ${view.customLocation}';
    final bool creating = view.phaseKey == 'creating';
    final bool removed = view.phaseKey == 'removed';
    return Container(
      margin: const EdgeInsets.only(top: 16),
      padding: const EdgeInsets.only(top: 12),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: pal.borderL1, width: 0.5)),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              description,
              style: TextStyle(
                fontSize: 12,
                height: 19.2 / 12,
                color: pal.labelSecondary,
              ),
            ),
          ),
          if (creating)
            RecButton(
              pal: pal,
              label: text(pending == 'cancel' ? 'cancelling' : 'cancel'),
              onPressed: busy ? null : onCancel,
            ),
          if (view.installed)
            RecButton(
              pal: pal,
              label: text('undo'),
              onPressed: busy ? null : onUndo,
            ),
          if (removed)
            RecButton(
              pal: pal,
              variant: RecButtonVariant.primary,
              label: text(pending == 'restore' ? 'restoring' : 'restore'),
              onPressed: busy ? null : onRestore,
            ),
        ],
      ),
    );
  }
}

/// 14px 警告三角（原版 `IconWarningTriangleOutlineRegular size={14}`，
/// Card.tsx:112 / 107）。几何抄自 ui-primitives/icons/artwork.ts 的
/// warning-triangle-outline（viewBox 0 0 16 16，外框与感叹号两段）。
class _WarningIcon extends StatelessWidget {
  const _WarningIcon({required this.color});

  final Color color;

  /// 原版传 14（Card.tsx:112）。
  static const double size = 14;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: _WarningIcon.size,
      height: _WarningIcon.size,
      child: CustomPaint(painter: _WarningPainter(color: color)),
    );
  }
}

class _WarningPainter extends CustomPainter {
  const _WarningPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    // 16×16 的 viewBox 缩放到给定边长。
    final double s = size.width / 16.0;
    final Paint stroke = Paint()
      ..color = color
      // 原版 regular 档笔画 1，且 non-scaling-stroke（尺寸变化不改粗细）。
      ..strokeWidth = 1
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    // 外三角：M6.87 2.6 a1.33 1.33 ... 用折线近似（沿 16 点位取控制点）。
    final Path triangle = Path()
      ..moveTo(6.87 * s, 2.6 * s)
      ..lineTo(13.47 * s, 11.93 * s)
      ..lineTo(2.67 * s, 11.93 * s)
      ..close();
    canvas.drawPath(triangle, stroke);
    // 感叹号：M8 6v3 与 m0 2.33 h.01（后两点近似成小圆点）。
    canvas.drawLine(Offset(8 * s, 6 * s), Offset(8 * s, 9 * s), stroke);
    canvas.drawCircle(Offset(8 * s, 11.33 * s), 0.5 * s, stroke);
  }

  @override
  bool shouldRepaint(covariant _WarningPainter old) => old.color != color;
}
