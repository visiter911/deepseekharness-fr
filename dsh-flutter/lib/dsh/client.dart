import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'bridge_transport.dart';
import 'diff_hunk.dart';
import 'models.dart';
import 'session_stats.dart';
// 压缩卡的折叠与数据类型（渲染层提供，数据层只在行里存引用）。
import '../ui/compaction_card.dart';
import '../ui/recovery_card.dart';
import '../ui/turn_failure.dart';
import 'question.dart';
import 'session_info.dart';
import 'slash_command.dart';
import 'turn_changes.dart';
import 'turn_usage.dart';
import 'user_content.dart' show UserContentParts, splitUserContent;
import 'trajectory.dart';
import 'unknown_surface.dart';
import 'workspace_info.dart';

/// 审批结论的封闭词表，**逐字**照原版
/// `@deepseek-ai/dsh-user-approval/src/types.ts:32`：
///
///     ApprovalOutcome = 'allowed-once' | 'rejected' | 'cancelled' | 'unavailable'
///
/// 交互界面只能产生前两个（原版 `ApprovalDecision`，
/// `dsh-client-ui-approval/src/client/contract/slots.ts:76`）；
/// `cancelled` / `unavailable` 由 Host 在撤回 / 无作答通道时给出，客户端不主动发。
///
/// 词表外的值一律按 [ApprovalDecision.unavailable] 归一化（原版
/// `dsh-user-approval/src/index.ts:306-318`，fail-closed）。
///
/// `allowedOnce` 是**一次性**授权：只覆盖当前这一条工具调用，不写任何持久授权；
/// 下一次同类调用会重新弹审批卡（原版 `dsh-sdk-protocol/src/types.ts:233`：
/// "One-shot client decision; grants never persist beyond this operation."）。
enum ApprovalDecision {
  /// allowed-once：唯一允许执行的值。
  allowedOnce('allowed-once'),

  /// rejected：用户明确拒绝。
  rejected('rejected'),

  /// cancelled：请求被撤回（超时也归这里）。
  cancelled('cancelled'),

  /// unavailable：没有可用作答通道，fail-closed。
  unavailable('unavailable');

  const ApprovalDecision(this.wire);

  /// wire 上的字面量，逐字等于原版。
  final String wire;

  /// 把 wire 字符串归一化成封闭词表；词表外（含 null）-> [ApprovalDecision.unavailable]。
  static ApprovalDecision fromWire(String? raw) {
    for (final value in ApprovalDecision.values) {
      if (value.wire == raw) return value;
    }
    return ApprovalDecision.unavailable;
  }

  /// 只有 [ApprovalDecision.allowedOnce] 允许执行。
  bool get allows => this == ApprovalDecision.allowedOnce;
}

/// 插件 setState 之后内核推来的一条重绘通知（plugin/needsRender）。
///
/// 字段语义与内核一致：pluginId 必填；componentPath / sessionId 可能缺省
/// （缺省表示「这个插件的任意/全部渲染位置」），消费方按缺省放宽匹配。
class PluginNeedsRender {
  const PluginNeedsRender({
    required this.pluginId,
    this.componentPath,
    this.sessionId,
  });

  final String pluginId;
  final String? componentPath;
  final String? sessionId;

  /// 这条通知是否命中某个具体的渲染位置。
  bool matches({
    required String pluginId,
    String? componentPath,
    String? sessionId,
  }) {
    if (this.pluginId != pluginId) return false;
    if (this.componentPath != null &&
        componentPath != null &&
        this.componentPath != componentPath) {
      return false;
    }
    if (this.sessionId != null &&
        sessionId != null &&
        this.sessionId != sessionId) {
      return false;
    }
    return true;
  }

  @override
  String toString() =>
      'PluginNeedsRender($pluginId, $componentPath, $sessionId)';
}

/// 一次 RPC 失败，带 wire 上的稳定码与 details。
///
/// 为什么不是裸 `StateError` 字符串：内核的 `error.code` 常常被收窄成只说明
/// 「哪一类」（goal 全家都是 `gateway/arguments-invalid`），真正的稳定子码在
/// `error.details.code` 里（`dsh-core-cpp/src/core/agent_ops.cc` 的
/// `GoalRejected` -> `wire/router.cc` 的 `FillError`）。靠 `message` 里有没有
/// 某个中文关键词判冲突，文案一改就静默失效，所以这里把码显式带出来。
///
/// 继承 [StateError] 是为了不破坏既有调用方：它们按
/// `Bad state: rpc <endpoint>: <code> <message>` 的文本解析
/// （`plugins_install_page.dart` 的 `_InstallFailure.from`），`toString()`
/// 与改动前逐字一致。
class DshRpcError extends StateError {
  DshRpcError(
    super.message, {
    required this.endpoint,
    this.code,
    this.details,
  });

  /// 出错的端点名（如 `goals/edit`）。
  final String endpoint;

  /// wire 上的 `error.code`（如 `gateway/arguments-invalid`）。
  final String? code;

  /// wire 上的 `error.details`（内核放稳定子码的地方）。
  final Map<String, dynamic>? details;

  /// 稳定子码：优先 `details.code`（目标域的真实子码在这里），否则外层 code。
  String? get subcode {
    final inDetails = details?['code'];
    if (inDetails is String && inDetails.isNotEmpty) return inDetails;
    return code;
  }

  /// 是否是 [name] 这个目标域子码。
  bool isSubcode(String name) => subcode == name;

  /// 失败是不是「这个端点根本不存在」。
  ///
  /// 线上两种形态都算：内核路由的 `kNotFound`（`gateway/not-found`，
  /// `foundation/status.cc:11`）与原版的「方法未注册」（`gateway/unsupported`）。
  /// 只有这一族才值得退回旧端点名；其它错误一律原样上抛。
  bool get isCatalogEndpointMissing =>
      code == 'gateway/not-found' || code == 'gateway/unsupported';
}
/// 一元 RPC 的最终出口：`{endpoint: expected, args: args}` 进、
/// `{value: ...}` 出；失败抛 [DshRpcError]。
///
/// 为什么要留这一层：连通内核时它包着真实的 HTTP [DshClient.rpcResult]，
/// 单测可以换成假实现来驱动「端点不存在→回退旧名」「端点存在但报错→整次失败」
/// 这类分支（批次2 验收 M3：新主名与回退路径先前零覆盖）。
typedef DshRpcTransport = Future<Map<String, dynamic>> Function(
  String endpoint,
  Map<String, dynamic> args,
);

/// 内核侧「数据变了」的一条通知（kernel/dataChanged）。
///
/// 与 [PluginNeedsRender] 的区别是**谁的状态变了**：那条是插件自己的内部状态
/// （setState），这条是内核里的持久数据（goals.json、会话事件流）。插件/客户端
/// 只读服务端数据时，没有这条通知界面就不会更新 —— 实测：用 RPC 直接把 goal
/// 改回 active，界面仍停在「已暂停」，必须点一下按钮（走 setState）才变。
///
/// 载荷刻意只带定位键、不带数据本体：收到后由消费方自己重拉（goals/get 等），
/// 内核不为客户端决定「该显示什么」。
class KernelDataChanged {
  const KernelDataChanged({
    required this.kind,
    this.sessionId,
    this.goalId,
    this.eventType,
  });

  /// 变化类别：`goal`（目标）或 `session`（会话事件流）。
  final String kind;

  /// 受影响的会话；null 表示「与具体会话无关」。
  final String? sessionId;

  /// kind == goal 时的目标 id。
  final String? goalId;

  /// kind == session 时的会话事件类型（turn/start、session/title…）。
  final String? eventType;

  /// 这条通知是否命中某个具体会话。
  ///
  /// 缺省 sessionId（内核没说）时按命中处理：宁可多刷一次，也不要漏掉一条
  /// 本该更新的界面（刷新的代价是一次 RPC，漏掉的代价是界面停在旧值）。
  bool matchesSession(String? sessionId) {
    final String? own = this.sessionId;
    if (own == null || own.isEmpty) return true;
    if (sessionId == null || sessionId.isEmpty) return false;
    return own == sessionId;
  }

  @override
  String toString() =>
      'KernelDataChanged($kind, $sessionId, goal=$goalId, event=$eventType)';
}

/// 连接生命周期的三态，**逐字**照原版 `ConnectionState`
/// （`@deepseek-ai/dsh-client-connection/src/client/connection.ts:43-46` 的
/// `'connected' | 'disconnected' | 'connecting'`）。
///
/// 原版把「首次尝试还没有结论」表示为 **undefined**（`:42` 的注释
/// "published after the first attempt has an outcome"，`:68-73` 的
/// ConnectionStateSource.getSnapshot 也返回 `ConnectionState | undefined`），
/// 所以这里同样用可空的 [DshConnectionState?]：首次连接出结果前是 null。
enum DshConnectionState {
  /// 原版 'connected'。
  connected,

  /// 原版 'disconnected'。
  disconnected,

  /// 原版 'connecting'。
  connecting,
}

/// 一条会话的客户端状态机。
///
/// 与原生版 C++ 投影层同样的职责，但用 Dart 重写：
///   1. `/connect` 换 Cookie（走 `/?token=` 或 `/connect`，两者都试）；
///   2. 一元 RPC：`POST /api/<namespace>/<method>`，信封 `{type,rpcId,method,payload:{args}}`；
///   3. 流：WebSocket `/api/remote.mux`，`open/item/end/cancel` 四帧；
///   4. 折叠：snapshot / event / assistant-stream -> [ChatRow] 列表。
///
/// 不变式（与内核一致）：
///   - assistant-stream 的 `revision` 单调；本地首帧当基线，不按 +1 判；
///   - `index` 从 0 稠密；不稠密就放弃当前 attempt；
///   - `session/follow` 必须带 `activate: true`，否则 Agent 不跑、没有增量。
class DshClient extends ChangeNotifier {
  DshClient({required this.baseUrl, this.bridgeTransport});

  final String baseUrl;

  /// 非空 = 运行期「远控电脑」模式：RPC 与流都走 [DshBridgeTransport]，
  /// 不再做 cookie 交换（桥接用 `x-bridge-ticket` 头）。
  ///
  /// 为 null 时**一行都不走**这条分支，本地回环路径与旧版逐字一致。
  final DshBridgeTransport? bridgeTransport;

  // ---- 公开状态 ----

  /// 当前聊天行；UI 直接监听它。
  ///
  /// 用 UnmodifiableListView 视图而不是 `List.unmodifiable(_rows)`：
  /// 后者每次调用都**整表拷贝**一遍，而 UI 每帧都要读它，
  /// 长对话下就是每帧一次 O(n) 分配。这里只包一层不可变视图。
  List<ChatRow> get rows => UnmodifiableListView(_rows);
  final List<ChatRow> _rows = [];

  /// 会话级统计折叠器（原版 `sessionStats` + `tokenUsage` 两个投影单元）。
  ///
  /// 为什么折叠在客户端做：本内核的 `session/follow` snapshot 帧**没有**
  /// `projections` 字段（原版有，见 dsh-api-session-controller/src/types.ts:559-568
  /// 的 SessionFollowFrame），而这两份投影在桌面版是由宿主算好后推给客户端的
  /// （ui-chat/src/client/StatsPills.tsx:168-170 的 useProjection）。缺这条通道时，唯一的真源就是
  /// 客户端手里的持久事件流，所以在这里折一份——折叠规则与内核/原版两个
  /// definition 逐条对齐（见 lib/dsh/session_stats.dart 顶部注释）。
  ///
  /// 将来内核补上省 projection 推送时，这份折叠可以被服务端值整体替换，
  /// 字段名（WindowStats / TokenUsageTotals）就是为此镜像原版命名的。
  final SessionStatsFolder _statsFolder = SessionStatsFolder();

  /// 本会话已收到的全部持久事件（压缩卡与上下文行要按整段日志重折叠，
  /// 不能逐条增量拼 —— 原版 `buildViewNode` 也是按窗口重算，
  /// 见 ui-chat/src/client/conversation-nodes/compaction.ts:51）。
  ///
  /// 只保留**与本会话展示相关**的事件：持久事件本身不大，但长会话会累积，
  /// 所以这里设上限（与原版窗口 maxMessages 同量级）。
  final List<SessionEvent> _sessionEvents = <SessionEvent>[];

  /// 重试链折叠器（原版 `retry.ts` 的 ModelRetryNode 序列）。
  ///
  /// 原版 `llm/retry` + `llm/retry-started` 两种事件折成一条条 attempt，
  /// 在 UI 上画「正在重试模型请求（1/3）· 5s」。内核已发这两个事件
  /// （dsh-core-cpp/src/core/engine.cc:7294-7398）。
  RetryChain _retryChain = RetryChain();

  /// 当前（未关闭的）重试链；null 表示这一轮没有在重试。
  RetryChain get retryChain => _retryChain;

  /// 事件缓存上限。原版 chat 窗口默认 60 条（session/follow 的 maxMessages），
  /// 压缩卡只需要最近若干条；更早的压缩事件不会再影响界面。
  static const int _kSessionEventCap = 400;

  /// 会话级计数与墙钟时间（StatsPills 的 ActivityPill 读它）。
  WindowStats get windowStats => _statsFolder.stats;

  /// 会话级 token 四桶（StatsPills 的 UsagePill 读它）。
  TokenUsageTotals get tokenUsage => _statsFolder.usage;

  /// 上下文压力投影（原版 `contextPressure`，token-meter/src/usage-projection.ts:167-213）。
  ///
  /// 形状 `{contextWindow?, pressureTokens?, projectedTokens?}`。本内核目前**不产出**
  /// 这份投影（session/follow 快照帧不带 projections 字段，也不落 `request/context`
  /// 事件），所以这里恒为 null —— 这不是「没做」，是「宿主没给」。
  /// 组件侧按原版 `ui-conversation/src/client/skeleton/ContextMeter.tsx:82` 的 `if (context === null) return null`
  /// 整块不画，而不是画一个 0% 的假环。
  ///
  /// 一旦内核补上投影推送，只需在 [_foldEvent] 或 follow 快照处理里给这个字段赋值，
  /// UI 侧不用改。
  Map<String, dynamic>? _contextPressure;

  /// @see _contextPressure
  Map<String, dynamic>? get contextPressure => _contextPressure;

  /// 轮次导航刻度数据（原版 `TurnRailItem`，turn-rail-items.ts:14-24）。
  ///
  /// 从已折叠的聊天行派生：每个 turnId 取该轮首条 user 文本作 prompt、
  /// 末条 assistant 文本作 response，再过原版的两档预览预算
  /// （turn-navigation.ts:12-13 的 PROMPT_PREVIEW_LIMIT=50 /
  /// RESPONSE_PREVIEW_LIMIT=120）。
  ///
  /// 为什么在这算而不在 UI 算：轮次是事件折叠的产物（turn/start 递增），
  /// UI 没有原始事件；而预览截断要用原版同一套阈值，放一处才不会漂。
  List<({int turn, String prompt, String response})> get turnRailItems {
    final out = <({int turn, String prompt, String response})>[];
    var current = '';
    var prompt = '';
    var response = '';
    void flush() {
      if (current.isEmpty) return;
      final n = int.tryParse(current.substring(1));
      if (n == null) return;
      out.add((turn: n, prompt: prompt, response: response));
    }

    for (final row in _rows) {
      if (row.turnId != current) {
        flush();
        current = row.turnId;
        prompt = '';
        response = '';
      }
      if (row.kind == ChatRowKind.user && prompt.isEmpty) {
        prompt = _preview(row.text, 50);
      } else if (row.kind == ChatRowKind.assistant) {
        response = _preview(row.text, 120);
      }
    }
    flush();
    return out;
  }

  /// 原版 `preview()`（turn-navigation.ts:19-41）：先折空白，超预算截断加省略号。
  static String _preview(String text, int limit) {
    final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (flat.isEmpty) return '';
    if (flat.length <= limit) return flat;
    return '${flat.substring(0, limit)}…';
  }

  /// 上下文组成投影（原版 `contextBreakdown`，token-meter/src/projection.ts:61-68）。
  ///
  /// 本内核同样不产出（依赖 `estimateMessage` 逐节点计价，只在压缩阈值里用）。
  Map<String, dynamic>? _contextBreakdown;

  /// @see _contextBreakdown
  Map<String, dynamic>? get contextBreakdown => _contextBreakdown;

  /// 由 follow 快照 / 投影帧写入上下文投影值（供将来内核补通道时用）。
  ///
  /// 现在没有任何地方调用它 —— 保留是因为「内核一补通道就要能用」，
  /// 且它不产生任何副作用。
  void applyContextProjections({
    Map<String, dynamic>? pressure,
    Map<String, dynamic>? breakdown,
  }) {
    if (pressure == _contextPressure && breakdown == _contextBreakdown) return;
    _contextPressure = pressure;
    _contextBreakdown = breakdown;
    notifyListeners();
  }

  /// 连接状态文案，显示在标题栏。
  String get status => _status;
  String _status = '未连接';

  /// 连接生命周期三态；null 表示**首次尝试还没有结论**。
  ///
  /// 原版 `ConnectionStateSource.getSnapshot()` 在首次尝试有结果前返回
  /// undefined（`dsh-client-connection/src/client/connection.ts:68-73`），
  /// 设置页的连接指示据此不画（`SettingsRoot.tsx:214-221` 的
  /// connectionIndicator 只在三态之一成立时才有值）。所以这里同样可空。
  ///
  /// 与 [status] 的分工：[status] 是给人看的自由文案（会带具体错误原因，
  /// 见 :1104 / :1150），本字段是**给状态机用的封闭三态**，供设置页的
  /// ConnectionIndicator 推导显示（`SettingsRoot.tsx:214-221`）。
  DshConnectionState? get connectionState => _connectionState;
  DshConnectionState? _connectionState;

  /// 写入连接三态；值不变就不通知（原版 emitState 的去重语义，
  /// `connection.ts:270-275`：`if (this.lastState === state) return`）。
  ///
  /// 公开可见性是**刻意**的：连接三态由连接载体（WebSocket 的 onDone /
  /// onError、connect 的成败）驱动，除 DshClient 自己外只有测试需要直接
  /// 摆状态（widget 测试没法真连内核）。原版对应的是 connection store 的
  /// publishState（`client/index.ts:252-262`），本就是可被外部驱动的入口。
  void setConnectionState(DshConnectionState? next) {
    if (_connectionState == next) return;
    _connectionState = next;
    notifyListeners();
  }

  /// 实际重建连接的钩子，由持有 token 的宿主注入（见 [reconnect]）。
  ///
  /// 为什么要有它：`_connect()` 在 chat_page.dart:287 里、token 在 ChatPage
  /// 手里，client 内部**没有** token。原版 `reconnect()`
  /// （`dsh-client-connection/src/client/connection.ts:112-121`）重置退避并
  /// abort 当前 generation，由 ConnectionController 自己重开物理连接；
  /// 本仓库的连接由 ChatPage 建立，所以等价物是「ChatPage 提供的重建函数」：
  /// client 只负责发号（置 connecting、调钩子），不碰 token 归属。
  Future<void> Function()? reconnectHook;

  /// 会话 id；null 表示还没建。
  String? get sessionId => _sessionId;
  String? _sessionId;

  /// 可用模型（内核 `session/modelCatalog` 的全量条目）。
  ///
  /// 老版这里只是 `List<String>`，因为内核只回一个模型；现在目录会
  /// 列出 `models.providers[*].models[*]` 的全部模型，所以升级成结构体，
  /// 顺带把 provider 与能力上限带出来给 composer 用。
  List<ModelOption> get modelOptions => UnmodifiableListView(_modelOptions);
  final List<ModelOption> _modelOptions = [];

  /// 可用模型 id（老接口，保留给只在乎字符串的调用方）。
  List<String> get models => UnmodifiableListView(_models);
  final List<String> _models = [];

  /// 当前选中的模型 id。
  String? get selectedModel => _selectedModel;
  String? _selectedModel;

  /// 当前选中的 provider id（选别家模型时要连别家的网关）。
  String? get selectedProvider => _selectedProvider;
  String? _selectedProvider;

  /// 所有 provider 的模型（provider -> [model ids]）。
  Map<String, List<String>> get modelGroups =>
      UnmodifiableMapView(_modelGroups);
  final Map<String, List<String>> _modelGroups = {};

  /// 模型目录上次加载失败的原因（原版 `directory.ts:34-35` 的 error）。
  String? _modelCatalogFailure;

  /// 读不到的 provider（rc2 `ModelCatalog.failures`，
  /// api/settings-controller/src/types.ts:72-77 的 ModelCatalogFailure）。
  ///
  /// 原版按 provider 逐个隔离失败：一个 provider 的目录读不到只列进 failures，
  /// 其余分组照常可用。内核不给这个键（老内核）时为空表。
  List<ModelCatalogProviderFailure> get modelCatalogFailures =>
      UnmodifiableListView(_modelCatalogFailures);
  List<ModelCatalogProviderFailure> _modelCatalogFailures =
      const <ModelCatalogProviderFailure>[];

  /// 测试用 RPC 替身（见 [DshRpcTransport]）；生产路径恒为 null。
  DshRpcTransport? _testRpcTransport;

  /// 测试入口：装上替身并**保持**到测试结束（附件选/传/发整条链都要走它）。
  ///
  /// 与 [loadModelsWithTransportForTest] 的区别：那个是「装一次、拉目录、即卸」。
  // ignore: use_setters_to_change_properties
  void setRpcTransportForTest(DshRpcTransport? transport) {
    _testRpcTransport = transport;
  }

  /// 测试入口：模拟「用户在会话里选了某个模型」（不经过 `session/selectModel`），
  /// 用来验证刷新目录时当前选择不被目录 default 重置。
  void setSelectedModelForTest(String modelId) {
    _selectedModel = modelId;
    notifyListeners();
  }

  /// 测试入口：装上替身并重拉一次目录，用来驱动主名/回退两条分支。
  Future<void> loadModelsWithTransportForTest(DshRpcTransport transport) async {
    _testRpcTransport = transport;
    try {
      await _loadModels();
    } finally {
      _testRpcTransport = null;
    }
  }

  /// 可路由的 provider（rc2 `ModelCatalog.routableProviders`，
  /// api/settings-controller/src/types.ts:87-90 的 ModelCatalog / :68 的产出）：至少有一个已加载模型的
  /// provider id，顺序同分组。
  ///
  /// 内核产出（endpoints.cc 的同名字段）；客户端目前只解析进面、不做菜单
  /// 过滤 —— 本仓的模型菜单按 provider 分组平铺（`models_section` /
  /// `ModelSelectMenu` 都以 groups 为准），没有「只列可路由 provider」的
  /// 独立消费者。原版这个字段只在 ui-model-selection 自己的状态里用于判断
  /// 「当前选择是否还在目录中」（directory.ts:190-200），本仓等价判定直接
  /// 比对 models，见报告。
  List<String> get routableProviders => UnmodifiableListView(_routableProviders);
  List<String> _routableProviders = const <String>[];

  /// 「开发者工具」偏好（原版 `ui-settings.enabled`）。
  ///
  /// 默认 **false** —— 这是照原版实测：`dsh-client-ui-settings/src/client/developer-tools.ts:16`
  /// 的 getSnapshot 是 `scope.getSnapshot().value?.enabled ?? false`，内核 schema
  /// （`src/settings/endpoints.cc:381-383`）defaults 也是 false。读不到时按 false 走。
  final bool _developerToolsEnabled = false;

  /// 界面语言（原版 `language.locale`），缺省 'zh' 与项目现有中文文案一致。
  final String _uiLocale = 'zh';

  /// 当前**生效**的思考等级（none/low/medium/high，已按模型能力裁剪）。
  String get reasoningEffort => _reasoningEffort;
  String _reasoningEffort = 'none';

  /// 当前模型支持的最高思考等级（能力上限）。
  String get reasoningCap {
    for (final m in _modelOptions) {
      if (m.id == _selectedModel) return m.reasoning;
    }
    return 'none';
  }

  /// 可以选的思考等级：从 none 到能力上限。模型只支持到 low 时，
  /// 菜单里就只出现「无 / 低」——不列出内核一定会裁掉的高档位。
  List<String> get reasoningChoices {
    final cap = reasoningRankOf(reasoningCap);
    const all = ['none', 'low', 'medium', 'high'];
    return [
      for (var i = 0; i < all.length; i++)
        if (i <= cap) all[i],
    ];
  }

  /// 会话列表，按 updatedAt 倒序。
  ///
  /// **这是服务端返回的全量行**（含空白会话）—— 原版 `session/list` 同样
  /// 不丢 blank 行（`dsh-api-session-controller/src/list.ts:145-178`）。界面要
  /// 显示的那一份是 [visibleSessions]。
  List<SessionInfo> get sessions => UnmodifiableListView(_sessions);
  final List<SessionInfo> _sessions = [];

  /// 侧栏真正可见的会话行，逐字照原版 `sessionVisible()`
  /// （`dsh-client-ui-workspace/src/client/tree.ts:249-256`）：
  ///   1. `origin === 'subagent' || origin === 'side'` 一律不可见（`:255`）；
  ///   2. 空白会话**只有当前那一个**可见（`:256`）；
  ///   3. 归档另有开关（本端归档直接不出现在 [sessions] 里）。
  ///
  /// 为什么 side 也藏：rc2 的 side 会话是「从源会话右栏打开的侧边对话」
  /// （`api/session-controller/src/list.ts:181-183` 与 `core/session` 的 origin 说明），
  /// 它在侧栏没有行；`rewind` 则是普通会话，照常显示（rc2 的判据里没有它）。
  ///
  /// 服务端现在照原版返回全部未归档会话（`core/endpoints.cc` 的 SessionList），
  /// 空白会话不再被内核过滤，所以显隐必须在这里决定：否则「新建 -> 设目标 ->
  /// 不发消息 -> 重启」留下的空白会话会全部出现在侧栏里。
  List<SessionInfo> get visibleSessions {
    final current = sessionId;
    // 从 [sessions] 派生（而不是直接读 _sessions）：子类覆写 sessions（测试里的
    // 假客户端）时显隐规则照样生效，不会因为绕过 getter 而拿到空表。
    return UnmodifiableListView<SessionInfo>(
      sessions.where(
        (s) => !s.isSubagent && s.origin != 'side' && (!s.blank || s.id == current),
      ),
    );
  }

  /// 轨迹行：由同一批事件并行折叠出来。
  ///
  /// 原版轨迹页只读自己的投影（`TrajectorySnapshot`），不读聊天快照；
  /// 这里用同一个事件源 + 独立的 [TrajectoryFold]，效果等价。
  List<TrajRow> get trajectoryRows => UnmodifiableListView(_traj.rows);
  final TrajectoryFold _traj = TrajectoryFold();

  /// 会话标题缓存：sessionId -> title。
  ///
  /// 原版没有专门的「标题推送帧」，标题是投影键 `title`，会随
  /// `session/title` 事件下发（`session-title/src/index.ts` 的 projection）。
  /// 所以这里直接监听该事件，不再依赖 `refreshSessions()` 才能看到新标题。
  final Map<String, String> _titles = {};

  /// 取会话标题；没有则返回 null。
  String? titleOf(String sessionId) => _titles[sessionId];

  /// 本会话已收到的持久事件（按 seq 正序，只读快照）。
  ///
  /// 这是客户端手里的**唯一事件真源**：内核不推投影
  /// （见 [contextPressure] 的注释），所以原版由宿主算好下发的那些投影键
  /// （如 [todos]），在这里只能从事件流现折。
  ///
  /// 长度有上限（[_kSessionEventCap]）：只留最近若干条，
  /// 与 `todos` / 压缩卡这些「最近窗口才有意义」的消费方同量级。
  List<SessionEvent> get sessionEvents => UnmodifiableListView(_sessionEvents);

  /// 工作区清单（来自 `workspace/follow` 的 baseline）。
  ///
  /// 远程层**没有** `workspace/list`：清单只能由流首帧 baseline 给出，
  /// 后续 upsert / remove / order 是增量。
  List<WorkspaceInfo> get workspaces => UnmodifiableListView(_workspaces);
  final List<WorkspaceInfo> _workspaces = [];

  /// 当前选中的工作区 id；null 表示还没选。
  String? get selectedWorkspaceId => _selectedWorkspaceId;
  String? _selectedWorkspaceId;

  /// 列表是否正在刷新。
  bool get sessionsLoading => _sessionsLoading;
  bool _sessionsLoading = false;

  /// 当前会话的待办清单（原版投影键 `todos`）。
  ///
  /// 数据源是 [sessionEvents]：原版由宿主的投影单元算好后推给客户端
  /// （`dsh-tool-todo/src/index.ts:124-135` 的 `sessionProjections.register({key:'todos'})`，
  /// 消费方 `conversation/skeleton/TodoPanel.tsx:106-108` 的 `useProjection('todos')`）。
  /// 本内核不推投影（session/follow 帧不带 projections），唯一真源是事件流，
  /// 于是这里用 [foldTodos] 现折 —— 折叠规则与该投影单元逐条一致（整份替换、
  /// turn/start 清空、turn/end 保留）。
  ///
  /// 返回 null 表示「还没有写过清单」或「新一轮刚开始」，与原版投影的 null 同义；
  /// 面板据此整块不渲染（TodoPanel.tsx:67 的 `if (todos.length === 0) return null`）。
  List<TodoItem>? get todos => foldTodos(_sessionEvents);

  // ---- 内部 ----

  HttpClient? _http;
  String _cookie = '';
  WebSocket? _ws;
  String? _followStreamId;
  bool _closed = false;
  int _rpcId = 0;

  // ---- 会话自动续跑（原版 session-auto-resume 的 `sessionAutoResume` 命名空间）----

  /// 最新一帧视图；null = 卡片不显示（原版 `mount.ts:32` 的 snapshot 初值）。
  AutoResumeView? _autoResumeView;

  /// watch 流的 streamId；null = 没有打开的流。
  String? _autoResumeStreamId;

  /// 流断开后的退避重开：已失败次数与定时器（原版 `mount.ts:37-57`）。
  int _autoResumeFailures = 0;
  Timer? _autoResumeRetry;

  /// 卡片的最新视图。
  AutoResumeView? get autoResumeView => _autoResumeView;

  /// 流断开后下一次重开的退避（只有测试与界面提示用）。
  Duration get autoResumeRetryDelay =>
      autoResumeBackoff(_autoResumeFailures);

  /// 已折叠到的事件序号。
  int _cursor = -1;

  /// assistant-stream 的本地 revision 与当前 attempt。
  int _revision = 0;
  String _attemptId = '';
  int _attemptIndex = 0;
  String? _attemptRowId;
  String? _reasoningRowId;
  String _turnKey = '';

  /// 本轮开始时刻（`turn/start` 事件到达时记录）。
  ///
  /// 底部运行状态行用它算「用时 N 秒」。为 null 表示还没进过任何一轮，
  /// 此时状态行只显示「深度求索中」不带时长。
  DateTime? _turnStartedAt;
  int _turnCounter = 0;

  /// 当前轮次是否还开着（turn/start 置真，turn/end 置假）。
  ///
  /// 原版「本轮收尾」是 turn/end 才定下来的事实：turn-tail 节点在
  /// turn/end 时发布（conversation-nodes/turn-tail.ts:104-124、
  /// chat-snapshot-builder.ts:683）。轮末动作行要等这个信号才能落到
  /// 「本轮最后一条有正文的助手行」上（turn-tail.ts:70-76 的
  /// finalized.findLast(hasText)），否则流式过程中动作行会一路往下跳。
  bool _turnOpen = false;

  /// 本轮结束时刻（`turn/end` 事件到达时记录）；null 表示本轮还没结束。
  ///
  /// 原版轮末时长读的是**事件时刻**而不是本地墙钟：
  /// `chat/TurnProcessNodeView.tsx:22-23` 的
  /// `Math.max(1000, turn.end.time - turn.start.time)` ——
  /// `turn.start.time` / `turn.end.time` 就是两条事件的 time（`turn-tail.ts:96`
  /// 的 `time: end.event.time`）。所以这里存的是事件 time（epoch ms），
  /// 与 [turnStartedAt]（本地 DateTime.now，只给运行中的「用时 N 秒」用）分开。
  int? _turnEndedAt;

  /// 本轮结束原因（`turn/end` 的 `data.reason.kind`，例如 completed / aborted /
  /// error / max-tokens / blocked / interrupted / forked）。
  ///
  /// 原版 `TurnProcessNodeView.tsx:20-21`：`const reason = turn.end?.data.reason.kind;
  /// const stopped = reason === 'aborted' || reason === 'interrupted'`，
  /// `:24-30` 据此把时长换成「已停止 / 处理失败」两档文案 —— 没有 kind 就分不出
  /// 这三种结局。词表见 `dsh-session/src/types.ts:206-235` 的 TurnEndReasonMap。
  /// 读完 reason 的完整结构（含 error 细节）在 [turnEndReason]。
  String? _turnEndReasonKind;

  /// 本轮结束原因的**完整载荷**（`turn/end` 的 data.reason 本体）。
  ///
  /// 只存 kind 会丢掉 `error` 档的 {message, code}（`types.ts:212-218`）。
  /// UI 侧已经有 `lib/ui/turn_failure.dart` 的 turnNoticeFromEnd 负责分类，
  /// 这里保留原始载荷供需要更多细节的地方取用，不在数据层重写一遍判定。
  Map<String, dynamic>? _turnEndReason;

  /// 本轮开始事件时刻（epoch ms，`turn/start` 事件的 time）；null 表示没有起点。
  ///
  /// 原版时长要用 start 与 end **两个事件**的 time 相减，
  /// 见 `TurnProcessNodeView.tsx:22-23`。
  int? _turnStartedAtMs;

  /// 本轮 token 用量（按轮归集）。
  ///
  /// 键是轮次业务键 [turnKey]（turn/start 递增得出），与行上的 turnId 同键；
  /// 值是 `deriveTurnTokenUsage` 对**该轮事件窗口**的结算结果
  /// （原版 `conversation-nodes/turn-tail.ts:90-92`：`context.start 是 turn/start`
  /// 时对 turn 窗口内的 SessionEvent 求 `deriveTurnTokenUsage`）。
  /// null 表示「这一轮用量不可用」（原版不推断：缺边界/样本不全就是缺席，
  /// 见 `turn-usage.ts:178-274` 与 `chat-nodes.ts` 的 `tokenUsage` 可选语义）。
  final Map<String, TurnTokenUsage?> _turnUsage = {};

  /// 每轮的事件窗口：turnKey -> 该轮折进来的 SessionEvent（按 seq 顺序）。
  ///
  /// 为什么留**原始事件**而不是只留增量：原版的结算器是状态机，
  /// `turn/start` / `step/start` / `assistant/message` / `llm/retry(-started)` /
  /// `step/end` / `turn/end` 必须按原顺序整轮重算；逐条累积的中间态反而会让
  /// 「重试轮次用量缺席」这类判定失真。一轮事件量很小（几十到几百条），
  /// 保留整段重算的代价可以忽略，换来的是与 `deriveTurnTokenUsage` 逐字同口径。
  final Map<String, List<TurnUsageEvent>> _turnUsageWindows = {};

  /// 在途轮次的事件窗口缓存上限：超过就丢最老的轮次，避免长会话无限增长。
  ///
  /// 50 轮足够覆盖「滚回去看上一轮用量」的全部场景，也把内存锁在可控规模。
  static const int _kTurnUsageWindowCap = 50;

  void _setStatus(String s) {
    _status = s;
    notifyListeners();
  }

  // -------------------------------------------------- 插件重绘通知（$events）

  /// 插件 setState 后内核推来的重绘通知流。
  ///
  /// 为什么要有它：插件点一次按钮 -> plugin/invoke 跑回调 -> 插件 setState
  /// 改变了它自己的内部状态，但**内核没有任何人告诉客户端「该重画了」**。
  /// 以前只能等下一次 plugin/render（例如用户切页面）才看到变化。
  /// 内核侧（pluginhost/event_bus.cc）把 setState 按 16ms 窗口合并后推成
  /// `plugin/needsRender` 事件，这里解出 pluginId/componentPath/sessionId，
  /// 由 slot 宿主只重渲染受影响的那个插件。
  ///
  /// 广播流：一个插件可能同时被多个 slot 位置/会话渲染，各自按 pluginId 过滤，
  /// 谁订阅谁重画，互不打扰。
  Stream<PluginNeedsRender> get pluginNeedsRender => _needsRender.stream;
  final StreamController<PluginNeedsRender> _needsRender =
      StreamController<PluginNeedsRender>.broadcast();

  /// 内核侧数据变化（goals.json / 会话事件流）的推送流。
  ///
  /// 广播流：同一个通知可能被多个 slot 位置/会话消费，各自按 sessionId 过滤。
  Stream<KernelDataChanged> get kernelDataChanged => _dataChanged.stream;
  final StreamController<KernelDataChanged> _dataChanged =
      StreamController<KernelDataChanged>.broadcast();

  /// 有多少条 goal 变化的重拉在途/合并中（防止一次批量变化引发 N 次 RPC）。
  bool _goalReloading = false;
  bool _goalReloadQueued = false;

  void _onKernelDataChanged(Map<String, dynamic> value) {
    final String kind = value['kind'] as String? ?? '';
    if (kind.isEmpty) return;
    final String? sessionId = value['sessionId'] as String?;
    final String? goalId = value['goalId'] as String?;
    final String? eventType = value['eventType'] as String?;
    debugPrint('[dsh] kernel/dataChanged $kind $sessionId $goalId $eventType');
    _dataChanged.add(
      KernelDataChanged(
        kind: kind,
        sessionId: sessionId == null || sessionId.isEmpty ? null : sessionId,
        goalId: goalId == null || goalId.isEmpty ? null : goalId,
        eventType: eventType == null || eventType.isEmpty ? null : eventType,
      ),
    );
    // 目标变了就顺手重拉：目标条是 Flutter 自己读 goals/get 画的（不走插件
    // slot），只把通知转给 slot 宿主并不足以让它更新。单飞 + 排队：一次批量
    // 变化（create 后紧跟轮次推进）只发一次 RPC。
    if (kind == 'goal') _reloadGoalCoalesced();
  }

  /// 目标重拉的单飞 + 排队（与 slot 宿主的 _render 同一套纪律）。
  Future<void> _reloadGoalCoalesced() async {
    if (_goalReloading) {
      _goalReloadQueued = true;
      return;
    }
    _goalReloading = true;
    try {
      await loadGoal();
    } finally {
      _goalReloading = false;
      if (_goalReloadQueued) {
        _goalReloadQueued = false;
        if (!_closed) unawaited(_reloadGoalCoalesced());
      }
    }
  }

  void _onNeedsRender(Map<String, dynamic> value) {
    final String pluginId = value['pluginId'] as String? ?? '';
    if (pluginId.isEmpty) return;
    final String? componentPath = value['componentPath'] as String?;
    final String? sessionId = value['sessionId'] as String?;
    // 一行诊断：重绘通道是否真的在推。真机验证「点按钮 -> 不切页面 -> 界面变」
    // 时，这条日志是「走的是内核推送而不是点击回执」的直接凭据。
    debugPrint('[dsh] plugin/needsRender $pluginId $componentPath $sessionId');
    _needsRender.add(
      PluginNeedsRender(
        pluginId: pluginId,
        componentPath:
            componentPath == null || componentPath.isEmpty ? null : componentPath,
        sessionId: sessionId == null || sessionId.isEmpty ? null : sessionId,
      ),
    );
  }

  // ------------------------------------------------------------------ 连接

  /// 建立会话并开始跟随。
  ///
  /// @param token 启动 token
  /// @return 成功时返回 null，失败返回错误描述
  Future<String?> connect(String token) async {
    try {
      debugPrint('[dsh] connect baseUrl=$baseUrl bridge=${bridgeTransport != null}');
      // 三态进 connecting（原版 connection.ts:185 的 emitState('connecting')
      // 在每次逻辑重试前发一次，:254 的成功分支发 'connected'）。
      setConnectionState(DshConnectionState.connecting);
      if (bridgeTransport != null) {
        // 远程电脑：没有 `/?token=` 这一步（桥接用设备票），实际的网络请求由
        // 传输层自带的钉扎客户端承担。
        //
        // 但 `_http` 仍要建：它不是“HTTP 连接”，而是本类内部的**「已就绪」
        // 标记** —— `refreshSessions` / `renameSession` / `archiveSession` /
        // `searchSessions` / `forkSession` / `importSessionToBridge` 等十几处入口
        // 都以 `_http == null` 判「未连接」。远控时建了传输层却没建它，会话列表
        // 就会直接回「未连接」而不发 `session/list`（实测：手机抽屉永远「还没有
        // 会话」，mock 侧一条请求都没收到）。
        //
        // 这个 HttpClient 在远控下**从不发请求**：rpcResult 与 _openEventStream
        // 在 bridge 分支里都提前转给了传输层。
        _http = HttpClient()..connectionTimeout = const Duration(seconds: 10);
        _setStatus('连接电脑…');
        await bridgeTransport!.ensureReady();
      } else {
        _http = HttpClient()..connectionTimeout = const Duration(seconds: 10);
        _setStatus('交换凭据…');
        final cookie = await _exchangeCookie(token);
        debugPrint('[dsh] cookie=${cookie == null ? "null" : "got"}');
        if (cookie == null) return '凭据交换失败';
        _cookie = cookie;
      }

      _setStatus('读取模型目录…');
      await _loadModels();


      _setStatus('创建会话…');
      final sid = await _createSession();
      if (sid == null) return '会话创建失败';
      _sessionId = sid;

      _setStatus('打开事件流…');
      await _openEventStream();
      await _openFollowStream(sid);

      _setStatus('已连接');
      // 三态进 connected（原版 connection.ts:254 的 emitState('connected')
      // 只在 readiness 握手成功后发一次）。
      setConnectionState(DshConnectionState.connected);
      notifyListeners();
      // 连接后就拉一次列表，侧栏不用等用户手动刷新。
      unawaited(refreshSessions());
      return null;
    } catch (e, st) {
      // 把异常打到 logcat：UI 上只有一行字，排查要靠完整栈。
      debugPrint('[dsh] connect failed: $e');
      debugPrint('[dsh] $st');
      // 三态进 disconnected（原版 run 的 connection lost 分支同样是
      // emitState('connecting') 之后走重试；这里没有自动重试循环，
      // 一次失败就是 disconnected，等用户点「立即重连」）。
      setConnectionState(DshConnectionState.disconnected);
      _setStatus('连接失败: $e');
      return e.toString();
    }
  }

  /// `/?token=` 换 Cookie；`/connect` 在新版内核上也支持，按顺序试。
  Future<String?> _exchangeCookie(String token) async {
    for (final path in [
      '/?token=$token',
      '/connect?token=$token&interactions=answer',
    ]) {
      try {
        // 1.9.38/1.9.39：path 里带 `token=`（配对 token），**不能**原样进 logcat
        // （用户报告 logcat 打印了带 token 的 URL）。先打码再打日志。
        debugPrint('[dsh] GET $baseUrl${redactToken(path)}');
        final req = await _http!.getUrl(Uri.parse('$baseUrl$path'));
        // 必须关掉自动重定向：内核回 303 -> ./，Dart 会自动跟到 /，
        // 而 Dart 的 HttpClient 没有 cookie jar，跟过去的那次请求不带 Cookie，
        // 于是最终 status 变成 401，Set-Cookie 也读不到。
        req.followRedirects = false;
        final res = await req.close().timeout(
          const Duration(seconds: 12),
          onTimeout: () => throw StateError('timeout'),
        );
        debugPrint('[dsh] status=${res.statusCode}');
        if (res.statusCode == 404) {
          await res.drain<void>();
          continue;
        }
        final cookies = res.cookies;
        await res.drain<void>();
        if (cookies.isEmpty) continue;
        return cookies.map((c) => '${c.name}=${c.value}').join('; ');
      } catch (e) {
        debugPrint('[dsh] connect probe failed for ${redactToken(path)}: ${redactToken('$e')}');
        continue;
      }
    }
    return null;
  }

  /// 一元 RPC。返回 `result.value`，失败抛 [DshRpcError]。
  ///
  /// 抛出的异常仍然是 `StateError` 的子类（既有调用方按
  /// `Bad state: rpc <endpoint>: <code> <message>` 解析，见
  /// `plugins_install_page.dart`），额外带上 wire 上的 `code` 与 `details`，
  /// 让需要稳定子码的调用方（goal 的 CAS 冲突）不必去猜 message 文案。
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    // 测试替身优先：让单测能在无网络的情况下驱动一元端点（见 r3z 附件测试）。
    final DshRpcTransport? transport = _testRpcTransport;
    if (transport != null) return transport(endpoint, args);
    final result = await rpcResult(endpoint, args);
    return asMap(result['value']);
  }

  /// 一元 RPC 的**完整** `result` 对象（`{ok:true, value}` / `{ok:false, error}`）。
  ///
  /// 与 [rpc] 的唯一区别是不把 `value` 剥出来：`goals/clear` 的成功值就是
  /// `{}`，而失败时只有这里能拿到 `error.details`（内核把稳定子码
  /// `GOAL_STALE_REVISION` 放 details.code，外层 code 一律是
  /// `gateway/arguments-invalid`，见 `dsh-core-cpp/src/wire/router.cc` 的
  /// `FillError`）。
  Future<Map<String, dynamic>> rpcResult(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    // 远控电脑：同一个端点、同一份语义，只是载体换成桥接；错误照旧抛
    // [DshRpcError]（code/details 原样透传，调用方不必区分本地/远端）。
    final bridge = bridgeTransport;
    if (bridge != null) {
      try {
        final value = await bridge.invoke(endpoint, args);
        return <String, dynamic>{'ok': true, 'value': value};
      } on BridgeException catch (e) {
        final details = e.details;
        throw DshRpcError(
          'rpc $endpoint: ${e.code} ${e.message}',
          endpoint: endpoint,
          code: e.code,
          details: details is Map<String, dynamic> ? details : null,
        );
      }
    }
    final body = jsonEncode({
      'type': 'client-request',
      'rpcId': 'f${_rpcId++}',
      'method': endpoint,
      'payload': {'args': args},
    });
    final req = await _http!.postUrl(Uri.parse('$baseUrl/api/$endpoint'));
    req.headers.set('content-type', 'application/json');
    if (_cookie.isNotEmpty) req.headers.set('cookie', _cookie);
    req.add(utf8.encode(body));
    final res = await req.close();
    final text = await res.transform(utf8.decoder).join();
    final decoded = jsonDecode(text) as Map<String, dynamic>;
    final result = decoded['result'] as Map<String, dynamic>?;
    if (result == null) throw StateError('rpc $endpoint: no result');
    if (result['ok'] != true) {
      final err = result['error'] as Map<String, dynamic>?;
      final rawDetails = err?['details'];
      throw DshRpcError(
        'rpc $endpoint: ${err?['code']} ${err?['message']}',
        endpoint: endpoint,
        code: err?['code'] as String?,
        details: rawDetails is Map<String, dynamic> ? rawDetails : null,
      );
    }
    return result;
  }


  // ================================================================
  // 新增宿主能力的客户端入口
  // ================================================================
  //
  // 这些方法把内核 2026-12-05 补齐的端点点对点接出来。每个方法的 args 形状
  // 都照内核 endpoints.cc 的 ArgsShape：
  //   * kFlat        -> args 就是字段本身（如 {sessionId}）
  //   * kRequest     -> args 是 {request:{...}}
  // 调用方（UI）只拿解析后的模型对象，不碰 wire 形状。

  /// 技能目录（自测：内核 `skills/list`，ArgsShape::kRequest）。
  ///
  /// 原版 skill-catalog.ts:78 只列 userInvocable 的技能，所以内核已经过滤过；
  /// 这里不再二次过滤，只是转成模型。
  /// 返回原始 wire 条目（`{path?,name,description,whenToUse?,modelInvocable}`）。
  ///
  /// 为什么不在数据层转成 `SkillEntry`：那个模型定义在 ui 层（skill_view.dart:120），
  /// 而 dsh/ 是纯数据层，不该反向依赖 ui。调用方按需解析。
  ///
  /// [sessionId] 是**必填**的取数目标：原版 fetchCatalog 以 `fetchCatalog(sessionId)`
  /// 作为唯一入口、把会话键交给 `skills.list({ sessionId }, …)`
  /// （dsh-client-ui-skill/src/client/index.ts:115-133，实参在 :129），
  /// **不读「当前会话」这种隐式状态**；因此这里也不回退到 `_sessionId`。
  /// 省略 sessionId 的旧签名会让切会话后取到别的会话的目录（本批 S1 的缺陷），
  /// 所以不保留可选参数版本。
  Future<List<Map<String, dynamic>>> loadSkills(String sessionId) async {
    final sid = sessionId;
    if (sid.isEmpty) return const [];
    try {
      final v = await rpc('skills/list', {
        'request': <String, dynamic>{'sessionId': sid},
      });
      final list = v['skills'];
      if (list is! List) return const [];
      return list
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .where((e) => (e['name'] as String?)?.isNotEmpty == true)
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  /// 按**完整图片引用**取附件字节（内核 `session/attachment`，ArgsShape::kRequest）。
  ///
  /// 内核的 ImageRefFromJson 要求 attachmentId/mediaType/bytes/width/height
  /// 全部在（attachment.h:82-116）：只给 attachmentId 会被判
  /// INVALID_ATTACHMENT_REF。这里必须把用户消息里的 ref 原样传回去。
  ///
  /// 返回 `(attachmentRef, bytes)`：ref 是内核**校验过**的引用（原版
  /// commands.ts:427-440 回的就是它），bytes 是解 base64 后的原始字节。
  /// 失败返回 null（UI 层按`原版「图片无法预览」`处理，不抛）。
  Future<({Map<String, dynamic> attachment, List<int> bytes})?> loadAttachment(
    Map<String, dynamic> attachment,
  ) async {
    final sid = sessionId;
    if (sid == null || sid.isEmpty) return null;
    if (attachment['attachmentId'] is! String) return null;
    try {
      final v = await rpc('session/attachment', {
        'request': <String, dynamic>{
          'sessionId': sid,
          'attachment': attachment,
        },
      });
      final ref = asMap(v['attachment']);
      final data = v['data'];
      if (ref.isEmpty || data is! String || data.isEmpty) return null;
      return (attachment: ref, bytes: base64Decode(data));
    } catch (_) {
      return null;
    }
  }

  /// 操作卡片的一个动作（内核 `actionCards/act`，ArgsShape::kFlat）。
  ///
  /// 原版 Remote act 的四个 wire 名：agentId / callId / verb / payload
  /// （dsh-action-cards/lib/typert.remote-client.js:41-135）。
  /// 失败返回 null（原版 mount.ts:54-57 的 `result.ok ? value : undefined`）。
  Future<Map<String, dynamic>?> actOnCard(
    String callId,
    String verb, {
    Map<String, dynamic>? payload,
  }) async {
    final sid = _sessionId;
    if (sid == null) return null;
    try {
      final v = await rpc('actionCards/act', {
        'agentId': sid,
        'callId': callId,
        'verb': verb,
        'payload': ?payload,
      });
      return v.isEmpty ? null : v;
    } catch (_) {
      return null;
    }
  }

  /// 插件市场的索引源列表（内核 `pluginMarket/listIndexes`，kFlat）。
  ///
  /// 返回 `[{url, title?, description?, error?}]` 原样，由 UI 侧模型解析。
  Future<List<Map<String, dynamic>>> listMarketIndexes() async {
    try {
      final v = await rpc('pluginMarket/listIndexes', const <String, dynamic>{});
      final list = v['indexes'];
      if (list is! List) return const [];
      return list.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
    } catch (_) {
      return const [];
    }
  }

  /// 插件市场检索（内核 `pluginMarket/search`，kFlat）。
  ///
  /// args 形状照原版 MarketQuery（dsh-plugin-market/src/types.ts:106-129）。
  Future<Map<String, dynamic>> searchMarket({
    required String url,
    String? query,
    int? offset,
    String? sort,
  }) async {
    final v = await rpc('pluginMarket/search', {
      'url': url,
      if (query != null && query.isNotEmpty) 'query': query,
      'offset': ?offset,
      'sort': ?sort,
    });
    return v;
  }

  /// 保存索引源（内核 `pluginMarket/setIndexes`，kFlat）。
  ///
  /// 成功返回 null；失败返回原版 `details.reason` 文案（UI 直接显示它）。
  Future<String?> setMarketIndexes(List<String> urls) async {
    try {
      await rpc('pluginMarket/setIndexes', {'indexes': urls});
      return null;
    } catch (e) {
      if (e is DshRpcError) {
        final details = e.details;
        if (details != null) {
          final reason = details['reason'];
          if (reason is String && reason.isNotEmpty) return reason;
        }
      }
      return '无法保存索引源';
    }
  }

  /// 插件市场条目详情（内核 `pluginMarket/readEntryDetail`，kFlat）。
  ///
  /// 内核当前恒回 `detail-unavailable{reason:"git-unavailable"}`（D7，如实拒绝），
  /// 所以这里恒返回 null，UI 走原版「详情不可用」分支。
  Future<Map<String, dynamic>?> readMarketEntryDetail({
    required String url,
    required String name,
  }) async {
    try {
      final v = await rpc('pluginMarket/readEntryDetail', {
        'url': url,
        'name': name,
      });
      return v.isEmpty ? null : v;
    } catch (_) {
      return null;
    }
  }

  /// 插件推荐状态（内核 `pluginRecommendations/describe`，kFlat）。
  ///
  /// 内核当前恒回 `refused{reason:"unknown"}`（D8），UI 走原版拒绝分支。
  Future<Map<String, dynamic>?> describeRecommendations(String packageName) async {
    try {
      final v = await rpc('pluginRecommendations/describe', {
        'packageName': packageName,
      });
      return v.isEmpty ? null : v;
    } catch (_) {
      return null;
    }
  }

  /// 账号状态（内核 `account/getState`，kFlat，无参数）。
  ///
  /// 本内核是**恒未登录**的占位实现（不该连公司服务端），所以返回值恒为
  /// `{status:'signed-out', attempt:null, links:{usageUrl:'',topUpUrl:''}}`。
  /// 返回 null 表示端点在旧内核上不存在。
  Future<Map<String, dynamic>?> accountState() async {
    try {
      return await rpc('account/getState', const <String, dynamic>{});
    } catch (_) {
      return null;
    }
  }

  /// 登录成功后把默认模型初始化成账户模型（rc2 `models/initializeDefaultModel`，
  /// api/settings-controller/src/models.ts:116-137（@Remote 在 :121-122）；调用点在同包
  /// `ui-settings-account/src/client/index.ts:147-160`：只在「刚从未登录变成
  /// credential-stored 且 attempt.phase === 'succeeded'」那一刻调一次）。
  ///
  /// **当前无调用方，等账户流**：本内核 `account/*` 是恒未登录的占位实现
  /// （`dsh-core-cpp/src/account/endpoints.cc`），登录状态永远不会变成
  /// 'succeeded'，所以 #[account_section] 的登录按钮走不到这里。
  /// 先把协议入口准备好：等账户流接上，就在「登录成功」那一刻调它一次。
  ///
  /// 返回 null 表示内核认了这个请求；返回错误字符串表示内核拒绝，两种稳定
  /// 子码按 rc2 语义原样带出：
  ///   * `models/provider-credentials-unavailable`（settings/凭据服务不可用）
  ///   * `models/provider-models-unavailable`（账户 provider 没有可用模型）
  Future<String?> initializeDefaultModel() async {
    try {
      final DshRpcTransport call = _testRpcTransport ??
          (String e, Map<String, dynamic> a) => rpc(e, a);
      await call('models/initializeDefaultModel', const <String, dynamic>{});
      return null;
    } on DshRpcError catch (e) {
      // 内核把原版 code 放在 message 前缀与 details.subcode（ErrorCode 枚举
      // 未加值，见报告）；两处都认，避免只认一处时漏掉。
      final String detail = e.toString();
      for (final String known in const <String>[
        'models/provider-credentials-unavailable',
        'models/provider-models-unavailable',
      ]) {
        if (e.isSubcode(known) || detail.contains(known)) return known;
      }
      // 旧内核没有这个端点：不算失败，也不该在登录流程里报错。
      if (e.isCatalogEndpointMissing) return null;
      return e.message;
    }
  }

  /// 测试入口：用替身驱动 [initializeDefaultModel]（见 [DshRpcTransport]）。
  Future<String?> initializeDefaultModelWithTransportForTest(
      DshRpcTransport transport) async {
    final DshRpcTransport? previous = _testRpcTransport;
    _testRpcTransport = transport;
    try {
      return await initializeDefaultModel();
    } finally {
      _testRpcTransport = previous;
    }
  }

  /// 账号资料 / 余额（内核 `account/getProfile` / `account/getBalance`，kFlat）。
  /// 未登录恒为 null（原版 index.ts:230-231、:348-350 的同一分支）。
  Future<Map<String, dynamic>?> accountProfile() async {
    try {
      return await rpc('account/getProfile', const <String, dynamic>{});
    } catch (_) {
      return null;
    }
  }

  /// @see accountProfile
  Future<Map<String, dynamic>?> accountBalance() async {
    try {
      return await rpc('account/getBalance', const <String, dynamic>{});
    } catch (_) {
      return null;
    }
  }

  /// 读模型目录：先打 rc2 的权威端点 `models/catalog`，只有**端点不存在**时
  /// 才退回旧名 `session/modelCatalog`。
  ///
  /// 为什么只认「端点不存在」这一种失败（B2 验收 M3）：`models/catalog` 存在
  /// 但调用本身报错（参数/内部错误）时，再打一次别名只会把真实错误掩成
  /// 「目录没变或整次失败」，诊断信息直接丢掉。旧内核的「没有这个端点」是
  /// 内核 `wire/router.cc:190-193` 的 `kNotFound`，线上 code 是
  /// `gateway/not-found`（`foundation/status.cc:11`）；因此只在这一族上回退，
  /// 其余错误照旧抛给 `.catch` 走整次失败路径（`_modelCatalogFailure`）。
  Future<Map<String, dynamic>> _loadModelCatalog() async {
    final DshRpcTransport? transport = _testRpcTransport;
    final DshRpcTransport call =
        transport ?? (String e, Map<String, dynamic> a) => rpc(e, a);
    try {
      return await call('models/catalog', const <String, dynamic>{});
    } on DshRpcError catch (e) {
      if (!e.isCatalogEndpointMissing) rethrow;
    }
    // 旧内核：`session/modelCatalog` 与 `models/catalog` 是同一个实现、同一份
    // 形状（内核 endpoints.cc 的兼容别名），下面的解析两路都成立。
    return call('session/modelCatalog', const <String, dynamic>{});
  }

  Future<void> _loadModels() async {
    try {
      final Map<String, dynamic> catalog = await _loadModelCatalog();
      final groups = catalog['groups'] as List? ?? const [];
      // 必须先清空：重复调用（切模型后会再拉一次）否则会把同一个模型
      // 追加成多条，菜单里出现重复项。
      _models.clear();
      _modelOptions.clear();
      _modelGroups.clear();
      _modelCatalogFailures = const <ModelCatalogProviderFailure>[];
      _routableProviders = const <String>[];

      // 新内核给扁平 items[]（含 provider/能力），老内核只给 groups。
      // 两条路都走一遍，用 (provider, id) 去重，避免同一个模型出现两次。
      final seen = <String>{};
      void consider(Map<String, dynamic> raw, String fallbackProvider) {
        final probe = ModelOption.fromJson(raw);
        if (probe.id.isEmpty) return;
        // 老内核的 groups[] 条目没有 provider 字段，用分组 id 补上。
        final provider =
            probe.provider.isEmpty ? fallbackProvider : probe.provider;
        final key = '$provider\u0000${probe.id}';
        if (!seen.add(key)) return;
        // 字段一律**整条透传**，不再手工挑：原版目录条目就是
        // `dsh-llm-deepseek/src/listing.ts:150-170` 解析出的 {...model, badge}，
        // 模型显示按 `ModelSelect.tsx:416-421` 的 `model.badge === undefined
        // ? model.name : <名字+徽标>` 走。早先这里手工重建 ModelOption 时漏了
        // badge，provider 缺省（老内核 groups[]）那一支的徽标整枚丢失。
        // 用 {...raw, 'provider': provider} 把原字段原样交给 fromJson，
        // 只补 provider 这一处缺省；内核没下发 badge 时该字段仍为 null，
        // 显示逻辑不受影响（原版口径「无 badge 不画」）。
        final opt = ModelOption.fromJson(
            <String, dynamic>{...raw, 'provider': provider});
        _modelOptions.add(opt);
        _models.add(opt.id);
        (_modelGroups[provider] ??= <String>[]).add(opt.id);
      }

      final items = catalog['items'];
      if (items is List && items.isNotEmpty) {
        for (final it in items) {
          consider(asMap(it), '');
        }
      }
      for (final g in groups) {
        final gm = asMap(g);
        final provider = gm['id'] as String? ?? 'unknown';
        for (final m in (gm['models'] as List? ?? const [])) {
          consider(asMap(m), provider);
        }
      }

      // 缺省选择与思考等级走共用的解析（与测试入口同一份逻辑）。
      _applyCatalogDefault(catalog);
      // rc2 的失败隔离（ModelCatalog.failures）：provider 目录读不到时，原版把该
      // provider 的 id/name/message 单列出来而不让整份目录失败。内核给了就记下，
      // 没给（老内核）保持空表——不伪造失败项。
      final failures = catalog['failures'];
      if (failures is List) {
        final rows = failures.map(asMap).toList(growable: false);
        _modelCatalogFailures = rows
            .map(ModelCatalogProviderFailure.fromJson)
            .where((ModelCatalogProviderFailure f) => f.id.isNotEmpty)
            .toList(growable: false);
      }
      _modelCatalogFailure = null;
      notifyListeners();
    } catch (e) {
      // 模型目录读不到不影响主流程，但**必须记下失败原因**：
      // 原版 `dsh-client-ui-model-selection/src/client/directory.ts:34-35` 把错误存进
      // 目录状态，`ModelSelect.tsx:547-561` 据此渲染「模型操作失败 / 重试」行
      // （逐分组的 `warning.groupLoad` 行在同文件 :624-629）。
      // 早先这里静默吞掉，于是空目录整块消失、用户坏了也不知道（审计 batch8 #2）。
      _modelCatalogFailure = e.toString();
      notifyListeners();
    }
  }

  /// 模型目录上次加载失败的原因；null 表示上次是成功的。
  ///
  /// 原版等价物：`directory.ts:34-35` 的 `error` 字段。
  String? get modelCatalogFailure => _modelCatalogFailure;

  /// 重新拉取模型目录（原版 `ModelSelect.tsx:153-156` 的 reload）。
  Future<void> reloadModels() => _loadModels();

  /// 「开发者工具」偏好是否开启（原版 `ui-settings.enabled`，默认 true）。
  ///
  /// 用途：agent-preset 的 PTC / 极简两项需要 Coding Tools，偏好关闭时**隐藏**
  /// （原版 `settings-store.ts:53-55` 的 requiresCodingTools 判据）。
  bool get developerToolsEnabled => _developerToolsEnabled;

  /// 界面语言（原版 `language.locale`），用于 badge 这类多语言字段的取值。
  String get uiLocale => _uiLocale;

  /// 当前工作区里可复用的空白会话 id（原版 `createInWorkspace` 的等价判定）。
  ///
  /// 依据 `dsh-client-ui-workspace/src/client/navigation.ts:234-250`：
  /// `sessions.ids.find(id => summary.blank && summary.cwd === workspace.path &&
  /// workspace.sessionIds.includes(id) && !archived.includes(id))`。
  /// 本客户端没有归档集合（归档会直接从列表里摘掉）也没有 workspace.sessionIds
  /// 的本地副本，所以用「blank + 未运行 + cwd 与当前工作区一致」近似。**当前那一个
  /// 空白会话也会被选中**（原版就这样：在一个空白会话上再点「新建」不会多出一行）；
  /// 复用是否成立的最终判定在内核 `SessionCreate`（blank/未归档/cwd 三项）。
  /// 找不到就返回 null —— 内核会新生成一个 id（原版 createMinted 分支）。
  String? _reusableBlankSession() {
    final cwd = currentWorkspacePath;
    // 原版的复用判据里有一条 `workspace.sessionIds.includes(id)`：**必须**能确认
    // 这个空白会话属于当前工作区才复用（navigation.ts:241-242）。本客户端没有
    // workspace.sessionIds 的本地副本，工作区路径也还没解析出来时无法确认归属，
    // 这时一律不复用（宁可多一个空会话，也不要把别处的空白会话抢过来）。
    if (cwd == null || cwd.isEmpty) return null;
    for (final s in sessions) {
      if (!s.blank || s.running) continue;
      // cwd 未知的行不算同工作区（原版是 `summary.cwd === workspace.path`，
      // undefined 不等于任何路径）。
      if (s.cwd != cwd) continue;
      return s.id;
    }
    return null;
  }


  /// 只把 `session/list` 的行填进内存列表，不做其它副作用。
  ///
  /// 与 [refreshSessions] 的差别：后者会在工作区清单为空时用首个会话的 cwd
  /// 建一个工作区（那条兜底属于「首屏没工作区」的补救）。连接阶段只想拿到
  /// 「有没有可复用的空白会话」，不该顺手改工作区，所以单独留一条安静路径。
  /// 失败不抛：列表读不到时按「没有可复用会话」处理，照常新建。
  Future<void> _loadSessionsQuietly() async {
    if (_http == null) return;
    try {
      final v = await rpc('session/list', {'_request': <String, dynamic>{}});
      final items = v['items'] as List? ?? const [];
      _sessions
        ..clear()
        ..addAll(
          items
              .map((e) => SessionInfo.fromJson(asMap(e)))
              .where((s) => s.id.isNotEmpty),
        );
      _sessions.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    } catch (_) {
      // 读不到列表不影响建会话。
    }
  }

  Future<String?> _createSession() async {
    try {
      // `session/create` 的 args 是 `{workspaceId?, cwd?, sessionId?, agentPreset?}`，
      // `workspaceId` 与 `cwd` **互斥**（给 workspaceId 时 Host 从 workspace.path 取 cwd）。
      // 注意：新版内核把它包了一层 `request`，这里同时下发两处以兼容——
      // 实测本机内核只认 `request` 这层。
      final args = <String, dynamic>{};
      if (_selectedWorkspaceId != null) {
        args['workspaceId'] = _selectedWorkspaceId;
      }
      // 复用可用的空白会话：原版 `createInWorkspace`
      // （dsh-client-ui-workspace/src/client/navigation.ts:234-250）从列表里找
      // 第一个「blank + 同工作区 + 未归档」的会话，用 `sessionId` 请 Host 复用，
      // Host 侧判定见 dsh-api-session-controller/src/agent.ts:332-380 的 claim。
      // 不传这个参数的话，每点一次「新建」都会多留一个永远不可见的空会话。
      //
      // 列表可能还没拉过（连接后第一件事就是 create）：先安静地读一次，否则首次
      // 连接永远看不到可复用行。
      if (_sessions.isEmpty) await _loadSessionsQuietly();
      final reuse = _reusableBlankSession();
      if (reuse != null) args['sessionId'] = reuse;
      final v = await rpc('session/create', {'request': args});
      return v['sessionId'] as String?;
    } catch (_) {
      return null;
    }
  }

  // ------------------------------------------------------------------ 流

  Future<void> _openEventStream() async {
    // 远控电脑：wss://host:port/bridge/mux（帧形状与 /api/remote.mux 同构），
    // 认证走设备票头而不是 cookie。
    final bridge = bridgeTransport;
    final WebSocket ws = bridge != null
        ? await bridge.connectMux()
        : await WebSocket.connect(
            '${baseUrl.replaceFirst('http', 'ws')}/api/remote.mux',
            headers: {if (_cookie.isNotEmpty) 'cookie': _cookie},
          );
    _ws = ws;
    ws.listen(
      _onFrame,
      onDone: _onSocketDone,
      onError: (Object e) {
        // 载体断了：三态进 disconnected（原版把 generation 丢失后的
        // 重试前状态发成 'connecting'、彻底不可用时是 'disconnected'，
        // 见 connection.ts:167-185；这里没有自动重试循环，所以直接落
        // disconnected，等用户点指示条重连）。
        if (!_closed) setConnectionState(DshConnectionState.disconnected);
        _setStatus('连接断开: $e');
      },
    );
    ws.add(
      jsonEncode({
        'type': 'open',
        'streamId': 'events',
        'endpoint': r'$events',
        'payload': {'args': <String, dynamic>{}},
      }),
    );
    // 工作区清单没有一元方法（远程层不存在 workspace/list），
    // 只能开 workspace/follow 流，首帧 baseline.items 就是全量。
    ws.add(
      jsonEncode({
        'type': 'open',
        'streamId': 'workspaces',
        'endpoint': 'workspace/follow',
        'payload': {'args': <String, dynamic>{}},
      }),
    );
    // 会话自动续跑视图流（rc2 `sessionAutoResume/watch`）：接上 WS 就开，
    // 打开时内核先推一帧完整视图（`auto_resume_ops.cc:251-258` 的
    // `Engine::OpenAutoResumeWatch` 首帧；原版 `mount.ts:37-43` 的 `open()`）。
    _autoResumeFailures = 0;
    _openAutoResumeStream();
  }

  /// 打开 `sessionAutoResume/watch`（原版 `mount.ts:37-45` 的 `open()`）。
  ///
  /// 帧形状：`{"type":"item","streamId":id,"value":{"type":"session-auto-resume","view":{…}}}`。
  ///
  /// 内核侧有两处构造同样的帧（以 r2n 工作树 `dsh-core-cpp/src/core/auto_resume_ops.cc` 为准）：
  ///   * `Engine::PublishAutoResume` :187-206（每次视图变化整帧推给订阅者）；
  ///   * `Engine::OpenAutoResumeWatch` :236-259（打开时先发一帧完整视图）。
  /// 服务没开（或已停）时 `OpenAutoResumeWatch` 只回一帧 `end`，见同一函数
  /// :243-248（`auto_resume_stopping_ || auto_resume_ == nullptr` 分支），
  /// 本端把它当流断开处理，按原版退避重开。
  void _openAutoResumeStream() {
    _autoResumeRetry?.cancel();
    _autoResumeRetry = null;
    final WebSocket? ws = _ws;
    if (ws == null || _closed) return;
    final String id =
        'autoresume-${DateTime.now().microsecondsSinceEpoch}';
    _autoResumeStreamId = id;
    ws.add(
      jsonEncode({
        'type': 'open',
        'streamId': id,
        'endpoint': 'sessionAutoResume/watch',
        'payload': {'args': <String, dynamic>{}},
      }),
    );
  }

  /// 流结束/失败后的退避重开（原版 `mount.ts:50-57`）：
  /// 先清空视图（卡片隐藏），再按 `1s、2s、4s … 最长 30s` 重开。
  void _autoResumeStreamEnded() {
    _autoResumeStreamId = null;
    _autoResumeView = null;
    notifyListeners();
    if (_closed || _ws == null) return;
    final Duration delay = autoResumeBackoff(_autoResumeFailures);
    _autoResumeFailures = _autoResumeFailures + 1;
    _autoResumeRetry?.cancel();
    _autoResumeRetry = Timer(delay, () {
      _autoResumeRetry = null;
      if (!_closed) _openAutoResumeStream();
    });
  }

  /// 发送一次决定（原版 `RecoveryCard.tsx:268-276` + `mount.ts:62-66`）。
  ///
  /// 端点内核侧：`sessionAutoResume/decide` 注册在 `dsh-core-cpp/src/core/endpoints.cc:240`，
  /// 处理函数 `Engine::SessionAutoResumeDecide`（声明见 `engine.h:328`）；r2n 工作树里
  /// 它**只有声明没有定义**（待并入 Decide 之后再补实现行号）。
  /// 效果由 watch 流的下一帧体现；调用失败时返回 false，卡片据此恢复控件。
  Future<bool> decideAutoResume(AutoResumeDecision decision) async {
    try {
      await rpc('sessionAutoResume/decide', decision.toJson());
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _openFollowStream(String sid) async {
    _followStreamId = 'follow';
    _ws!.add(
      jsonEncode({
        'type': 'open',
        'streamId': _followStreamId,
        'endpoint': 'session/follow',
        'payload': {
          'args': {
            'request': {
              'address': {'kind': 'session', 'sessionId': sid},
              'maxMessages': 60,
              'assistantStream': true,
              // 关键：不传 activate，Agent 不会跑，也就没有增量。
              'activate': true,
            },
          },
        },
      }),
    );
  }

  void _onSocketDone() {
    if (_closed) return;
    // 载体正常关闭也是连接丢失（原版：generation 的 source promise settle
    // 即视为该代结束，loop 回到重试分支 connection.ts:263-267）。
    setConnectionState(DshConnectionState.disconnected);
    _setStatus('连接已关闭');
  }

  // ------------------------------------------------------------ 立即重连

  /// 立即重连：原版 `ConnectionHandle.reconnect()`
  /// （`dsh-client-connection/src/client/index.ts:290-292` ->
  /// `ConnectionController.reconnect()`，
  /// `connection.ts:112-121`）。
  ///
  /// 原版那四步的语义与这里的对应：
  ///   1. `attempt = 0`          —— 重置重试序号。本仓库没有退避循环
  ///      （chat_page 的 `_connect()` 是一次性的），等价物就是「再从第一次
  ///      试起」，由注入的 [reconnectHook] 重新走一遍 `_connect()`；
  ///   2. `immediateRetry = true` —— 跳过退避等待，立即重试。这里同样是
  ///      立即调用钩子，不排任何定时器；
  ///   3. `emitState('connecting')` —— 先让指示条显示「重新连接中」。
  ///      这里就是第一行的 [setConnectionState]；
  ///   4. `abort` 当前 generation / retryDelay —— 丢掉在途的那一代。
  ///      Dart 侧对应「关掉旧 ws 与 HttpClient」，见下方代码。
  ///
  /// 没有注入钩子时返回 false 并保持原状：那说明宿主没给重连通道
  /// （例如纯只读的设置页），此时不假装「正在重连」。
  /// @returns 是否真的发起了重连。
  Future<bool> reconnect() async {
    final Future<void> Function()? hook = reconnectHook;
    if (hook == null) return false;
    // 先置 connecting：原版 emitState 在 abort 之前发（connection.ts:117），
    // 这样指示条立刻变「重新连接中」而不是等钩子跑完。
    setConnectionState(DshConnectionState.connecting);
    _setStatus('正在重连…');
    // 丢在途的那一代：旧 ws 不再推帧，旧 HttpClient 的连接也放掉。
    // 与 dispose 的两句同源（:3100-3101），只是不清 _closed。
    _ws?.close();
    _ws = null;
    _http?.close(force: true);
    _http = null;
    try {
      await hook();
      return true;
    } catch (e) {
      // 钩子自己失败时把三态落回 disconnected，别停在「正在重连」。
      setConnectionState(DshConnectionState.disconnected);
      _setStatus('重连失败: $e');
      return false;
    }
  }

  /// 处理一条 WebSocket 文本帧。
  void _onFrame(dynamic data) {
    if (data is! String) return;
    Map<String, dynamic> frame;
    try {
      frame = jsonDecode(data) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    switch (frame['type']) {
      case 'item':
        // attachWait 的下行是 `{type:'item', streamId, value:{remainingMs}}`，
        // 没有 `type` 子字段（原版 dsh-user-questions/src/index.ts:221 直接 yield
        // {remainingMs}，gateway stream-server.ts:276 原样塞进 value），
        // 所以要在 _onItem 之前按 streamId 分流。
        if (frame['streamId'] == _waitStreamId) {
          final rem = asMap(frame['value'])['remainingMs'];
          if (rem is num) _onWaitRemaining(rem.toInt());
          break;
        }
        // 会话自动续跑视图：`{type:'session-auto-resume', view:{…}}`
        // （原版 `mount.ts:45-48`：每帧整份替换 view 并 accept）。
        if (frame['streamId'] == _autoResumeStreamId) {
          final value = asMap(frame['value']);
          if (value['type'] == 'session-auto-resume') {
            _autoResumeFailures = 0;
            _autoResumeView = AutoResumeView.fromJson(value);
            notifyListeners();
          }
          break;
        }
        _onItem(asMap(frame['value']));
        break;
      case 'error':
        {
          final err = asMap(frame['error']);
          final code = err['code'] as String? ?? '';
          final message = err['message'] as String? ?? '';
          _setStatus('流错误: $code $message');
          // 切换会话失败时 streamId 是 follow-*，必须让用户看到原因，
          // 否则界面停在空会话上「点了没反应」。
          final streamId = frame['streamId'] as String? ?? '';
          // 自动续跑视图流出错同样按「流断开」处理（退避重开）。
          if (streamId == _autoResumeStreamId) {
            _autoResumeStreamEnded();
            break;
          }
          if (streamId.startsWith('follow')) {
            _switching = false;
            _rows.add(
              ChatRow(
                id: 'e:switch:${DateTime.now().microsecondsSinceEpoch}',
                kind: ChatRowKind.failure,
                text: '切换会话失败: $code $message',
                turnId: _turnKey,
              ),
            );
            notifyListeners();
          }
          break;
        }
      case 'end':
        // attachWait 的正常收尾：原版 stream-server.ts:297-298「生成器返回 -> 发 end」。
        // 两种情形都会到这里：① 提问已结算（答案/超时/客户端放弃）—— 内核在
        // Unregister 时补 end；② 打开时没有登记中的等待 —— 内核立刻发 end、一个
        // item 帧都没有（原版 index.ts:223-224 的 if，timed-wait.ts:47-50 的过期分支）。
        // 两种都不该继续本地倒计时：倒计时只在收到 remainingMs 后才有意义，
        // 结算后继续跳秒会让用户以为提问还活着。
        if (frame['streamId'] == _waitStreamId) {
          _waitStreamId = null;
          _questionTick?.cancel();
          _questionTick = null;
          _questionRemainingMs = null;
          notifyListeners();
        }
        // sessionAutoResume/watch 的收尾（服务停/没开，内核 `auto_resume_ops.cc`
        // `Engine::OpenAutoResumeWatch` :243-248 的 end 帧）。
        if (frame['streamId'] == _autoResumeStreamId) {
          _autoResumeStreamEnded();
        }
        break;
      default:
        break;
    }
  }

  // -------------------------------------------------------------- 交互问答

  /// 待作答的提问；null 表示当前没有。
  PendingQuestion? get pendingQuestion => _pendingQuestion;
  PendingQuestion? _pendingQuestion;

  // -------------------------------------------------------------- 工具审批

  /// 待审批的请求；null 表示没有。
  ApprovalRequest? get pendingApproval => _pendingApproval;
  ApprovalRequest? _pendingApproval;

  void _onApprovalRequest(Map<String, dynamic> value) {
    final req = asMap(value['request']);
    _pendingApproval = ApprovalRequest(
      eventId: value['eventId'] as String? ?? '',
      toolName: req['toolName'] as String? ?? '',
      callId: req['callId'] as String? ?? '',
      reason: req['reason'] as String? ?? '',
    );
    notifyListeners();
  }

  /// 审批结果：`allow` / `deny`。
  ///
  /// `outcome.value` 是**裸字符串**，取值来自原版的封闭词表
  /// `ApprovalOutcome`（`@deepseek-ai/dsh-user-approval/src/types.ts:32`）：
  ///
  ///     'allowed-once' | 'rejected' | 'cancelled' | 'unavailable'
  ///
  /// 界面上的两枚按钮只对应前两个值（原版同样只有这两个可交互返回值：
  /// `dsh-client-ui-approval/src/client/contract/slots.ts:76`
  /// `ApprovalDecision = 'allowed-once' | 'rejected'`；
  /// `ApprovalPanel.tsx:17-18` 把「允许一次」映射成 'allowed-once'）。
  /// 'cancelled' / 'unavailable' 由 Host 侧在撤回/无通道时给出，交互 UI 不产生。
  ///
  /// 早期实现发的是 `{'approved': allow}` 对象，那是自创形状：原版客户端
  /// 永远回裸字符串，内核按对象校验就会把一次正常的「允许」判成无效回执
  /// （审计 A4 #87）。内核侧现在也接受字符串了（见
  /// `dsh-core-cpp/src/questions/waterfall.cc` 的 Deliver）。
  Future<String?> answerApproval(bool allow) async {
    final a = _pendingApproval;
    if (a == null) return '没有待审批的请求';
    try {
      await rpc(r'$events/result', {
        'clientId': _eventClientId ?? '',
        'eventId': a.eventId,
        'outcome': {
          'kind': 'result',
          // 只有「允许」是一次性授权；「拒绝」就是明确拒绝。
          'value': (allow ? ApprovalDecision.allowedOnce : ApprovalDecision.rejected).wire,
        },
      });
      _pendingApproval = null;
      notifyListeners();
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// 剩余作答时间（毫秒）；null 表示不计时（阻塞式提问）。
  int? get questionRemainingMs => _questionRemainingMs;
  int? _questionRemainingMs;

  /// 计时用的本地递减（`attachWait` 只在变化时下发，不是每秒一滴）。
  Timer? _questionTick;
  int _questionDeadline = 0;

  /// 是否正在切换会话（snapshot 到达前为 true）。
  bool _switching = false;

  /// 正在切换会话：UI 用它显示加载态而不是空对话。
  bool get switching => _switching;

  /// 当前轮次键（每次 turn/start 递增）。UI 用它判断「进入新的一轮」。
  String get turnKey => _turnKey;

  /// 本轮开始时刻（未开始/已结束时为 null，用于运行状态行的时长）。
  DateTime? get turnStartedAt => _turnStartedAt;

  /// 当前轮次是否还在进行（turn/start 之后、turn/end 之前为真）。
  ///
  /// UI 用它决定「这一轮是否已经可以落轮末动作行」——原版在 turn/end 之后
  /// 才发布 turn-tail（conversation-nodes/turn-tail.ts:104-124），此前没有
  /// 动作行。见 [ChatRowView.isTurnTail] 的说明。
  bool get turnOpen => _turnOpen;

  /// 本轮结束时刻（epoch ms，来自 `turn/end` 事件的 time）；未结束为 null。
  ///
  /// 界面侧「用时 N」的**结束端**：原版 `ui-chat/src/client/chat/TurnProcessNodeView.tsx:22-23` 的
  /// `Math.max(1000, turn.end.time - turn.start.time)`，两端都是事件时刻。
  int? get turnEndedAt => _turnEndedAt;

  /// 本轮开始事件时刻（epoch ms，来自 `turn/start` 事件的 time）；未开始为 null。
  ///
  /// 与 [turnStartedAt]（本地墙钟，给运行中的秒表用）不是一回事：
  /// 这一对 [turnStartedAtMs] / [turnEndedAt] 才是原版时长口径的两端。
  int? get turnStartedAtMs => _turnStartedAtMs;

  /// 本轮结束原因 kind（`completed` / `aborted` / `error` / `max-tokens` /
  /// `blocked` / `interrupted` / `forked` 之一，或内核新增的扩展值）；未结束为 null。
  ///
  /// 取用方式对着原版 `TurnProcessNodeView.tsx:20-30`：
  ///   * `kind == 'aborted' || kind == 'interrupted'` -> 文案「已停止」（message.stopped）；
  ///   * `kind == 'error'` -> 文案「处理失败」（message.turnProcess.failed）；
  ///   * 其余且两端时刻都在 -> 「用时 N」（message.turnProcess.took）；
  ///   * 其余但没有时刻 -> 「已完成」（message.turnProcess.worked）。
  String? get turnEndReasonKind => _turnEndReasonKind;

  /// 本轮结束原因的完整载荷（`turn/end` 的 data.reason 本体）；未结束为 null。
  ///
  /// 需要 error 档细节（{message, code}，`dsh-session/src/types.ts:212-218`）时读它；
  /// 只分三档文案的地方读 [turnEndReasonKind] 就够了。
  Map<String, dynamic>? get turnEndReason => _turnEndReason;

  /// 本轮时长（毫秒，原版口径）；起点或终点任一缺席时为 null。
  ///
  /// 逐字照抄 `chat/TurnProcessNodeView.tsx:22-23` 的
  /// `Math.max(1000, turn.end.time - turn.start.time)`：**下限 1 秒**，
  /// 事件时钟可能给出 0ms（同一毫秒内开合），原版同样夹到 1000。
  /// 注意原版 `:24-25` 对「已停止 / 处理失败」两档**不显示时长** ——
  /// 那是文案选择，由 UI 按 [turnEndReasonKind] 决定，这里只给原始数字。
  int? get turnElapsedMs {
    final int? start = _turnStartedAtMs;
    final int? end = _turnEndedAt;
    if (start == null || end == null) return null;
    return max(1000, end - start);
  }

  /// 取某一轮的 token 用量（键是 [turnKey]，即行上的 turnId）。
  ///
  /// 原版 `turn-tail.ts:90-100`：轮末动作行的 `tokenUsage` 是可选字段
  /// （`chat-nodes.ts:70-104` 的注释：loaded evidence 不完整时缺席）。
  /// 返回 null 有两种含义，与原版同义：
  ///   * 这一轮**没有**可用用量（结算器判不可用，绝不编数字）；
  ///   * 这一轮还不存在（键没命中）。
  /// 要区分「不存在」用 [hasTurnUsage]。
  TurnTokenUsage? turnUsageOf(String turnKey) => _turnUsage[turnKey];

  /// 这一轮是否已经有结算结果（有结果也可能是 null = 不可用）。
  bool hasTurnUsage(String turnKey) => _turnUsage.containsKey(turnKey);

  /// 全部已结算的轮用量，键是 turnId（按折入顺序）。
  ///
  /// 给需要整体呈现（例如用量总览）的地方用；单轮取用 [turnUsageOf]。
  Map<String, TurnTokenUsage?> get turnUsages =>
      Map<String, TurnTokenUsage?>.unmodifiable(_turnUsage);

  /// 每轮的文件变更（turnKey -> 变更摘要）。
  final Map<String, TurnChanges> _turnChanges = {};

  /// 取某一轮的文件变更；没有则 null。
  TurnChanges? changesOf(String turnKey) => _turnChanges[turnKey];

  /// 是否有回答正在流式生成。
  ///
  /// 由 assistant-stream 的 start/end 帧维护：start 置真、end 置假。
  /// 发送按钮据此在「发送」与「停止」两态之间切换（原版行为）。
  ///
  /// 1.9.32：**还认「有未结束的轮」**。用户实测：强杀后冷启、auto-resume 已在服务端
  /// 起了一轮新 turn，而客户端刚 `session/follow` 时 baseline 里**没有**
  /// activeAttempt，只有 baseline 记录里的 `turn/start` → `_turnOpen == true`
  /// 但 `_attemptId` 为空。早先只认 `_attemptId`，界面就停在「发送箭头」，
  /// 用户发不出 `session/cancel`，那个 `sleep 600` 只能等到超时。
  /// 现在：有未结束的轮（或仍有流式 attempt）都算 running，主按钮变停止。
  bool get streaming => _attemptId.isNotEmpty || _turnOpen;

  /// `attachWait` 流的 streamId。
  String? _waitStreamId;

  /// `$events` 流 ready 帧下发的 clientId；作答回传时必须带上。
  String? _eventClientId;

  void _onQuestionRequest(Map<String, dynamic> frame) {
    final req = asMap(frame['request']);
    final qs = req['questions'] as List? ?? const [];
    if (qs.isEmpty) return;
    final wait = asMap(req['wait']);
    final callId = wait['callId'] as String? ?? '';
    _pendingQuestion = PendingQuestion.fromWire(
      eventId: frame['eventId'] as String? ?? '',
      agentId: frame['agentId'] as String? ?? _sessionId ?? '',
      callId: callId,
      questions: qs.map(asMap).toList(growable: false),
    );
    // 有 callId 才是 timed 提问：开 attachWait 流拿剩余时间做倒计时。
    if (callId.isNotEmpty) {
      _openWaitStream(_pendingQuestion!.agentId, callId);
    }
    notifyListeners();
  }

  /// 打开 `userQuestions/attachWait`：下行 `{remainingMs}`，Close 即释放 claim。
  ///
  /// 原版就是靠这个流做倒计时，两处出处：
  ///   * 服务端：`dsh-user-questions/src/index.ts:220-225`（@Remote mode:stream）+
  ///     `timed-wait.ts:45-69`（只 yield 一帧 remainingMs，然后等结算）；
  ///   * 客户端：`dsh-client-ui-user-questions/src/client/index.ts:225-234`
  ///     （`attachWait(sessionId, callId, claimSignal)`，首帧算 deadline）。
  /// 参数顺序是 (agentId, callId)，与描述符 `typert.host.js:120-176` 一致；
  /// args 形状是 `{args:{agentId, callId}}`（gateway index.ts:1274-1282 要求
  /// payload 恰好只有一个 args 字段）。
  void _openWaitStream(String agentId, String callId) {
    _closeWaitStream();
    final id = 'wait-${DateTime.now().microsecondsSinceEpoch}';
    _waitStreamId = id;
    _ws?.add(
      jsonEncode({
        'type': 'open',
        'streamId': id,
        'endpoint': 'userQuestions/attachWait',
        'payload': {
          'args': {'agentId': agentId, 'callId': callId},
        },
      }),
    );
  }

  void _closeWaitStream() {
    _questionTick?.cancel();
    _questionTick = null;
    _questionRemainingMs = null;
    final id = _waitStreamId;
    _waitStreamId = null;
    if (id != null) {
      _ws?.add(jsonEncode({'type': 'cancel', 'streamId': id}));
    }
  }

  /// 收到 `attachWait` 的剩余毫秒：记下截止时刻并起本地递减。
  void _onWaitRemaining(int remainingMs) {
    _questionDeadline = DateTime.now().millisecondsSinceEpoch + remainingMs;
    _questionRemainingMs = remainingMs;
    _questionTick?.cancel();
    _questionTick = Timer.periodic(const Duration(milliseconds: 500), (t) {
      final left = _questionDeadline - DateTime.now().millisecondsSinceEpoch;
      if (left <= 0) {
        _questionRemainingMs = 0;
        t.cancel();
        _questionTick = null;
      } else {
        _questionRemainingMs = left;
      }
      notifyListeners();
    });
    notifyListeners();
  }

  /// 回答当前提问。
  ///
  /// 两条路径（原版同样两条）：
  /// 1. 前台 claim 还在计时 → `$events/result`，带 eventId；
  /// 2. 已超时转 continued → `userQuestions/answer`，带 agentId + callId。
  ///
  /// 这里优先 1（有 eventId 就是前台），失败再退 2。
  Future<String?> answerQuestions(Map<String, List<String>> selected) async {
    final q = _pendingQuestion;
    if (q == null) return '没有待作答的问题';
    // 作答即释放 claim：先关 attachWait，Host 侧才会把这次提问结算掉。
    _closeWaitStream();
    final answers = [
      for (final item in q.questions)
        {
          'id': item.id,
          // **选项文本**，不是 option id 也不是下标（原版 schema 明确）。
          'selected': selected[item.id] ?? const <String>[],
        },
    ];
    try {
      if (q.eventId.isNotEmpty) {
        // **实测**：`$events/result` 的 args 就是 `{clientId, eventId, outcome}` 三个字段，
        // 不套 `request` 层——`parseRemoteEventResult` 要求 `exactKeys`，
        // 多一层就报 `invalid Remote event result`。
        await rpc(r'$events/result', {
          'clientId': _eventClientId ?? '',
          'eventId': q.eventId,
          'outcome': {
            'kind': 'result',
            'value': {'answers': answers},
          },
        });
      } else {
        // args **扁平**，三键且只有这三键：原版描述符（该作业三个参数的定义）
        // × 原引用 typert.host.js:48-119 无法核实：「typert.host.js」是 typert 生成器的**构建产物**，
        //   只出现在各包 lib/ 下，不在 packages/**/src 里（检索关键词: typert.host.js + lib/ 生成物）；
        //   本作业涉及 interaction/user-questions，其 lib/typert.host.js（954 行）确有
        //   `userQuestions_answer_parameter_0/1/2` 三段 schema（:6-17），与「三键」吻合，
        //   但 :48-119 这一区间在生成文件里落不到确切符号上，真名与行号待查。
        // 的三个参数是 agent（wire 名 agentId，source=lookup）+ callId + answer，
        // 没有名为 request 的参数；api-gateway 的 assertExactArguments
        // （dsh-api-gateway/src/index.ts:1630-1656）按 wire 名做 exactKeys 校验，
        // 多包一层就是 gateway/arguments-invalid: unexpected "request"。
        // 对比 session/prompt 那种「描述符里本来就有一个叫 request 的参数」的端点，
        // 才需要 {'request': {...}} —— 包装层是**按端点**的，不是统一层。
        await rpc('userQuestions/answer', {
          'agentId': q.agentId,
          'callId': q.callId,
          'answer': {'answers': answers},
        });
      }
      _pendingQuestion = null;
      notifyListeners();
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// 放弃作答（把这次提问交给别处处理）。
  Future<void> dismissQuestion() async {
    _closeWaitStream();
    final q = _pendingQuestion;
    _pendingQuestion = null;
    notifyListeners();
    if (q == null || q.eventId.isEmpty) return;
    try {
      // 同样不套 `request` 层（`exactKeys` 校验）。
      await rpc(r'$events/result', {
        'clientId': _eventClientId ?? '',
        'eventId': q.eventId,
        'outcome': {'kind': 'next'},
      });
    } catch (_) {
      // 关闭失败不影响本地状态：Host 侧最终会超时转 continued。
    }
  }

  void _onItem(Map<String, dynamic> value) {
    switch (value['type']) {
      case 'snapshot':
        _onSnapshot(value);
        break;
      case 'event':
        _onEvent(value);
        break;
      case 'assistant-stream':
        _onAssistantStream(asMap(value['frame']));
        break;
      case 'ready':
        // ready 帧带 `clientId`，作答时必须原样回传：
        // Host 用它把结果关联到这一代事件流（`RemoteEventResult.clientId`）。
        final cid = value['clientId'];
        if (cid is String && cid.isNotEmpty) _eventClientId = cid;
        _setStatus('已连接（事件流就绪）');
        break;
      // 工作区流：首帧 baseline 是全量，之后 upsert / remove / order 是增量。
      case 'baseline':
        _onWorkspaceBaseline(value);
        break;
      case 'upsert':
        _onWorkspaceUpsert(value);
        break;
      case 'remove':
        _onWorkspaceRemove(value);
        break;
      case 'replace':
        _onWorkspaceBaseline(value);
        break;
      // 交互问答 / 工具审批都走这里：**waterfall 是 item 的 value.type**，
      // 不是顶层帧类型（实测：`{type:'item', value:{type:'waterfall',
      //   event:'user-questions/request', eventId, agentId, request:{...}}}`）。
      case 'waterfall':
        _onWaterfall(value);
        break;
      // 插件 setState 的重绘通知（内核 pluginhost/event_bus.cc 推）：
      // {type:'plugin/needsRender', pluginId, componentPath?, sessionId?}
      case 'plugin/needsRender':
        _onNeedsRender(value);
        break;
      // 内核数据变化（goals.json / 会话事件流）：event_bus 的第三条通道。
      // {type:'kernel/dataChanged', kind, sessionId?, goalId?, eventType?}
      case 'kernel/dataChanged':
        _onKernelDataChanged(value);
        break;
      default:
        break;
    }
  }

  /// 瀑布请求分发。原版清单见 `api/remotes/src/remote-events.ts`。
  void _onWaterfall(Map<String, dynamic> value) {
    switch (value['event']) {
      case 'user-questions/request':
        _onQuestionRequest(value);
        break;
      // 工具审批（如沙箱拒绝执行命令）：与问答同一条瀑布通道。
      case 'approval/request':
        _onApprovalRequest(value);
        break;
      // 同一事件也可能走瀑布信封（value.event 而不是 value.type）。
      case 'plugin/needsRender':
        _onNeedsRender(value);
        break;
      case 'kernel/dataChanged':
        _onKernelDataChanged(value);
        break;
      default:
        break;
    }
  }

  // -------------------------------------------------------------- 工作区流

  /// `workspace/follow` 的 baseline：`{items:[WorkspaceView], archivedSessionIds, pinnedSessionIds}`。
  void _onWorkspaceBaseline(Map<String, dynamic> value) {
    final items = value['items'] as List? ?? const [];
    _workspaces
      ..clear()
      ..addAll(
        items
            .map((e) => WorkspaceInfo.fromJson(asMap(e)))
            .where((w) => w.id.isNotEmpty),
      );
    // 没选过就默认第一个：原版会 `workspace/initializeDefault`，
    // 这里退一步——直接选 baseline 首项，省一次 RPC。
    _selectedWorkspaceId ??= _workspaces.isEmpty ? null : _workspaces.first.id;
    notifyListeners();
  }

  void _onWorkspaceUpsert(Map<String, dynamic> value) {
    final ws = asMap(value['workspace']);
    final info = WorkspaceInfo.fromJson(ws);
    if (info.id.isEmpty) return;
    final idx = _workspaces.indexWhere((w) => w.id == info.id);
    if (idx >= 0) {
      _workspaces[idx] = info;
    } else {
      _workspaces.add(info);
    }
    _selectedWorkspaceId ??= info.id;
    notifyListeners();
  }

  void _onWorkspaceRemove(Map<String, dynamic> value) {
    final id = value['workspaceId'] as String? ?? '';
    if (id.isEmpty) return;
    _workspaces.removeWhere((w) => w.id == id);
    if (_selectedWorkspaceId == id) {
      _selectedWorkspaceId = _workspaces.isEmpty ? null : _workspaces.first.id;
    }
    notifyListeners();
  }

  /// 选定工作区（只影响本地选择；新建会话时随 `session/create` 一起下发）。
  void selectWorkspace(String id) {
    if (_selectedWorkspaceId == id) return;
    _selectedWorkspaceId = id;
    notifyListeners();
  }

  /// 按路径创建（或复用）工作区：`workspace/create`。
  ///
  /// **实测**：本机内核的 args 要包一层 `request`——
  /// `{request:{path}}` 成功，`{path}` 报 `gateway/arguments-invalid`
  /// （"args fields do not match the descriptor: missing \"request\"; unexpected \"path\""）。
  Future<String?> createWorkspace(String path) async {
    try {
      final v = await rpc('workspace/create', {
        'request': {'path': path},
      });
      final ws = WorkspaceInfo.fromJson(asMap(v['workspace']));
      if (ws.id.isNotEmpty) {
        final idx = _workspaces.indexWhere((w) => w.id == ws.id);
        if (idx >= 0) {
          _workspaces[idx] = ws;
        } else {
          _workspaces.add(ws);
        }
        _selectedWorkspaceId = ws.id;
        notifyListeners();
      }
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// 把某个目录注册成工作区并选中它（供 UI 的「选择工作区」入口用）。
  ///
  /// 内核没有 `directoryPicker` 之外的目录选择能力，而 `directoryPicker/pick`
  /// 会弹 Host 端原生框（手机上没有），所以这里直接根据当前会话的 cwd
  /// 或调用方给的路径创建——这是能跑通的最小路径。
  Future<String?> ensureWorkspace(String path) async {
    final existing = _workspaces.where((w) => w.path == path).firstOrNull;
    if (existing != null) {
      selectWorkspace(existing.id);
      return null;
    }
    return createWorkspace(path);
  }

  /// 内核的配置文件路径（设置页「打开配置文件」显示用）。
  ///
  /// 桌面宿主能直接打开它；手机上只能把路径给用户看（可复制）。
  /// 路径规则与 C++ 内核一致：`<home>/settings.json`。
  String get configFilePath {
    final ws = currentWorkspacePath;
    if (ws == null || ws.isEmpty) return '（还没有工作区）';
    // 工作区是 <home>/workspace，配置在同级的 settings.json。
    final trimmed = ws.endsWith('/') ? ws.substring(0, ws.length - 1) : ws;
    final slash = trimmed.lastIndexOf('/');
    final home = slash > 0 ? trimmed.substring(0, slash) : trimmed;
    return '$home/settings.json';
  }

  /// 当前工作区路径（没有工作区时为 null）。
  ///
  /// `@` 引用菜单要用它列目录；UI 的工作区胶囊也用它显示目录名。
  String? get currentWorkspacePath {
    final id = _selectedWorkspaceId;
    if (id == null) return null;
    for (final w in _workspaces) {
      if (w.id == id) return w.path;
    }
    return null;
  }

  /// 列目录（`@` 引用用）。
  ///
  /// 内核的 `directoryPicker/list` 是扁平 args `{path}`，回 `{entries:[{name,path,isDirectory}]}`。
  /// 失败返回空表：引用菜单拿不到候选只是少个便利功能，不该阻断输入。
  Future<List<DirEntry>> listDirectory(String path) async {
    try {
      final v = await rpc('directoryPicker/list', {'path': path});
      final list = v['entries'] as List? ?? const [];
      return list
          .map((e) => DirEntry.fromJson(asMap(e)))
          .where((e) => e.name.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  /// 重建压缩卡行：整段重折叠，然后按 anchorSeq 插到对应位置。
  ///
  /// 为什么整段重折：压缩是**替换**语义（后来的 checkpoint 覆盖先前的 surface），
  /// 逐条增量拼会把被覆盖的旧摘要留在界面上。原版同样是每窗口重算
  /// （compaction.ts:51 的 buildViewNode）。
  void _rebuildCompactionRows() {
    List<CompactionCardData> cards;
    try {
      cards = foldCompactionCards(_sessionEvents);
    } catch (_) {
      return; // 折叠失败不打断聊天：压缩卡少显示一行，聊天气泡不能因此丢
    }
    // 先摘掉旧的压缩行（它们会被整体替换）。
    _rows.removeWhere((r) => r.kind == ChatRowKind.compaction);
    for (final card in cards) {
      // 定位：按 anchorSeq 找到「seq 小于它的最后一条用户/助手行」之后插入。
      // 原版 compaction 节点在 flow 里的位置就是它遮蔽的那段之前
      // （conversation-nodes/compaction.ts 的 anchor 语义）。
      final anchor = card.anchorSeq;
      int insertAt = _rows.length;
      for (var i = 0; i < _rows.length; i += 1) {
        final id = _rows[i].id;
        // 行 id 里带 seq（如 'u:12' / 'a:34'），解析出来比较。
        final sep = id.indexOf(':');
        if (sep < 0) continue;
        final seq = int.tryParse(id.substring(sep + 1));
        if (seq == null) continue;
        if (seq > anchor) {
          insertAt = i;
          break;
        }
      }
      _rows.insert(
        insertAt,
        ChatRow(
          id: 'compact:${card.anchorSeq}',
          kind: ChatRowKind.compaction,
          turnId: _turnKey,
          compaction: card,
        ),
      );
    }
    _reindex();
  }

  void _onSnapshot(Map<String, dynamic> value) {
    _switching = false;
    _rows.clear();
    // 统计折叠器与行表同生命周期：切会话就是换一份日志，旧会话的计数
    // 绝不能带进新会话（否则「476 轮」会显示在新开的会话上）。
    _statsFolder.reset();
    // 事件缓存与压缩行同样是会话态：不清会让新会话画出旧会话的压缩卡。
    _sessionEvents.clear();
    // 每轮用量窗口与结算结果同样是会话态：旧会话的用量绝不能挂到
    // 新会话的轮次键上（轮次键只是本地递增的 t1/t2…，跨会话会重名）。
    _turnUsageWindows.clear();
    _turnUsage.clear();
    // 轮末结局（结束时刻/原因）同理：重放前先清，由重放里的 turn/end 重建。
    _turnEndedAt = null;
    _turnEndReasonKind = null;
    _turnEndReason = null;
    _turnStartedAtMs = null;
    _rows.removeWhere((r) => r.kind == ChatRowKind.compaction);
    // 上下文投影也是「会话态」：换会话必须清，否则新会话会显示旧会话的占用率。
    _contextPressure = null;
    _contextBreakdown = null;
    _traj.reset();
    _cursor = asInt(value['cursor'], -1);
    final records = value['records'] as List? ?? const [];
    for (final r in records) {
      final rm = asMap(r);
      if (rm['type'] != 'event') continue;
      _foldEvent(SessionEvent.fromEnvelope(rm), recordChanges: false);
    }
    // 打开时可能已有正在进行的 attempt，从 baseline 恢复。
    final baseline = asMap(value['assistantStream']);
    final active = asMap(baseline['activeAttempt']);
    if (active.isNotEmpty) {
      _revision = asInt(baseline['revision']);
      _attemptId = active['attemptId'] as String? ?? '';
      _attemptIndex = asInt(active['nextIndex']);
      _attemptRowId = 'as:$_attemptId';
      _reasoningRowId = 'rs:$_attemptId';
      // baseline 里的 stream 是已累积的紧凑块，直接铺平。
      for (final chunk in (active['stream'] as List? ?? const [])) {
        final (text, isReasoning) = chunkText(asMap(chunk['chunk']));
        if (text.isEmpty) continue;
        _appendDelta(text, isReasoning);
      }
    }
    notifyListeners();
  }

  void _onEvent(Map<String, dynamic> envelope) {
    final event = SessionEvent.fromEnvelope(envelope);
    if (event.seq <= _cursor) return; // 幂等
    _foldEvent(event);
    notifyListeners();
  }

  /// 把一条持久事件折叠进行列表。
  void _foldEvent(SessionEvent event, {bool recordChanges = true}) {
    if (event.seq > _cursor) _cursor = event.seq;
    // 轨迹与聊天共用同一批事件：聊天侧只保留渲染需要的信息，
    // 会丢掉工具参数/结果等细节，所以轨迹在入口处再折一份。
    _traj.add(event);
    // 统计折叠与轨迹同源：都是「每条持久事件进来就折一次」，
    // 顺序与日志一致，所以折叠结果与内核重放同一份日志等价。
    _statsFolder.apply(event);
    _sessionEvents.add(event);
    if (_sessionEvents.length > _kSessionEventCap) {
      _sessionEvents.removeRange(0, _sessionEvents.length - _kSessionEventCap);
    }
    final data = event.data;

    switch (event.type) {
      case 'session/title':
        // 标题变更（last-wins）。原版把它折进 `title` 投影；
        // 这里同样只留最新值，并刷新内存里的会话列表行，
        // 让抽屉与顶栏立刻看到新标题，不必等 session/list。
        final t = data['title'];
        if (t is! String || t.isEmpty) break;
        final sid = _sessionId;
        if (sid == null) break;
        _titles[sid] = t;
        final idx = _sessions.indexWhere((s) => s.id == sid);
        if (idx >= 0) {
          _sessions[idx] = _sessions[idx].copyWith(title: t);
        }
        break;
      // ---- 压缩事件：重建压缩卡行 ----
      //
      // 原版 compaction 节点由 projection 从 `compaction/start|summary|end` +
      // checkpoint `user/message` 推出（conversation-nodes/compaction.ts:21-57），
      // 每个窗口重算、按 anchorSeq 排位。这里同口径：事件攒在 _sessionEvents，
      // 收到压缩事件就整段重折一次并替换旧的 compaction 行 —— 不做增量拼接
      // （增量拼不出「摘要被后来的 checkpoint 覆盖」这种替换语义）。
      case 'compaction/start':
      case 'compaction/end':
      case 'compaction/summary':
        _rebuildCompactionRows();
        break;
      // 重试事件：折进链里（原版 retry.ts:44-83 的建链语义）。
      case 'llm/retry':
      case 'llm/retry-started':
        // 重试事件既是重试链的边界，也是用量状态机的边界
        // （`turn-usage.ts:331-343` 的 retry-started 开新尝试、`:385-403` 的
        // llm/retry 结算旧尝试）。缺席任何一条，整轮用量都会被判不可用。
        _pushUsageEvent(event.type, data);
        if (_retryChain.addEvent(
          event.type,
          data,
          seq: event.seq,
          time: event.time,
        )) {
          // 只有真的折进去了才通知（未变化的帧不该触发重绘）。
        }
        break;
      case 'turn/start':
        // 新一轮 = 新重试链（上一轮的 attempt 不再显示）。
        _retryChain = RetryChain();
        _turnCounter++;
        _turnKey = 't$_turnCounter';
        _turnOpen = true;
        // 记录本轮开始时刻：底部「深度求索中，用时 N 秒」要用它算时长。
        // 只在 turn/start 重置，不在流式帧里刷新 —— 否则时长会一直从 0 开始。
        _turnStartedAt = DateTime.now();
        // 原版时长口径的另一端：事件的 time（`TurnProcessNodeView.tsx:22-23`
        // 的 `turn.start.time`，由 turn-tail 存在 turn 位置数据上）。
        // 本地墙钟与事件时钟不同源，不能混用，所以单存一份。
        _turnStartedAtMs = event.time;
        // 本会话已经开跑：它不再是空白会话。
        // 原版判据是「有过用户消息 / 有过回合」（`list.ts:145-178` 的 blank）；
        // 这里在同一语义下就地清掉缓存里的 blank 位。否则新会话发完消息、
        // 用户切到老会话后，visibleSessions 的 `!s.blank || s.id == current`
        // 会把这条**已经发过消息**的新会话藏掉（实机反馈「要退出重进才可见」）。
        _markSessionStarted();
        // 新一轮必须清掉上一轮的结局，否则「已停止 / 用时 N」会带进下一轮。
        _turnEndedAt = null;
        _turnEndReasonKind = null;
        _turnEndReason = null;
        // 开一个新的用量窗口并折进 turn/start 本身 —— 原版结算器的第一个
        // 事件就是它（`turn-usage.ts:299-306`：非 turn/start 开头直接作废）。
        _pushUsageEvent(event.type, data);
        break;
      // 一轮以错误收尾时必须落到界面：早期版本不处理 turn/end，
      // 模型调用失败只会让「正在思考」一直转圈，用户看不到任何原因。
      case 'turn/end':
        // 轮次结束：原版在 turn/end 时才生成 turn-tail（轮末动作行），
        // 见 dsh-client-ui-chat/src/client/conversation-nodes/turn-tail.ts:105-124
        // 与 chat-snapshot-builder.ts:683 的「Every ended Turn publishes its
        // turn-tail Node on turn/end whatever the reason」。UI 据此判断
        // 「本轮是否还有收尾动作行」。内核侧同语义见
        // dsh-core-cpp/src/session/events.cc:116-125（turn/start 置真、turn/end 置假）。
        _turnOpen = false;
        _retryChain.closeBoundary();
        // 轮末结局三项：结束时刻、原因 kind、原因全载荷。
        // 原版 `TurnProcessNodeView.tsx:20-25` 靠 turn.end 的 **time** 与
        // **reason.kind** 三选一（已停止 / 处理失败 / 用时 N）；turn-tail.ts:96
        // 的 `time: end.event.time` 就是这里的 event.time。
        // 早先只把 reason 喂给 turnNoticeFromEnd 判失败档，没有把这两个事实
        // 留下来，于是「用时 N」与「已停止」在界面上无米下锅。
        _turnEndedAt = event.time;
        final Map<String, dynamic> endReason = asMap(data['reason']);
        _turnEndReason = endReason.isEmpty ? null : endReason;
        final Object? reasonKind = endReason['kind'];
        _turnEndReasonKind = reasonKind is String && reasonKind.isNotEmpty
            ? reasonKind
            : null;
        // 原版 rc2 `retry.ts:40-50` 的 `finallyFailed` 只看轮次是不是 error 收尾；
        // 重试行把它画成失败态（A5）。标记必须在 `closeBoundary()` 之后再给，
        // 因为 `failed` 读的是「最后一次重试 + 本轮 error 收尾」两个事实。
        if (reasonKind == 'error') _retryChain.markTurnFailed();
        // 结算本轮的 token 用量：窗口先折进 turn/end 再整轮重算。
        // 原版 turn-tail.ts:90-92 就是拿「含 turn/end 的整段轮事件」调
        // `deriveTurnTokenUsage`；结算器要求末尾看到 turn/end 才给结果
        // （`turn-usage.ts:416` 的 `!sawEnd` 直接判不可用）。
        _pushUsageEvent(event.type, data);
        _settleTurnUsage();
        {
          final reason = asMap(data['reason']);
          // 原版五类分流 + max-tokens 档（turn-error.ts:36-51 / turn-max-tokens.ts:41-44）。
          // 判定表在 lib/ui/turn_failure.dart 的 turnNoticeFromEnd（逐行照抄）；
          // 这里只负责把结果塞进行里，不在数据层重写一遍判定。
          final notice = turnNoticeFromEnd(reason);
          if (notice != null) {
            _rows.add(
              ChatRow(
                id: 'e:${event.seq}',
                kind: ChatRowKind.failure,
                // 兼容纯文本消费方（老的行渲染、无障碍朗读）：正文放 text，
                // 结构化两档放 notice。
                text: notice.body.isEmpty ? notice.title : notice.body,
                notice: notice,
                turnId: _turnKey,
              ),
            );
          }
          break;
        }
      // 步边界：用量状态机按 step/start 开尝试、按 step/end 收尝试
      // （`turn-usage.ts:323-330`、`:404-414`）。这里没有别的折叠语义，
      // 只把事件送进本轮窗口（不建行、不改状态）。
      case 'step/start':
      case 'step/end':
        _pushUsageEvent(event.type, data);
        break;
      // 轮末的文件变更：内核在写过文件时追加这条事件。
      // 折成一条 changes 行，客户端渲染成「N 个文件 +12 −3」的卡片。
      case 'workspace/changes': {
        final files = data['files'];
        if (files is! List || files.isEmpty) break;
        final added = asInt(data['added']);
        final removed = asInt(data['removed']);
        _rows.add(
          ChatRow(
            id: 'chg:${event.seq}',
            kind: ChatRowKind.changes,
            text: '$added|$removed',
            turnId: _turnKey,
          ),
        );
        _turnChanges[_turnKey] = TurnChanges.fromEvent(data);
        break;
      }
      case 'user/message':
        // 形状兼容：原版 data 就是 message 本体（surface.ts:132-134，
        // dsh-agent-loop/lib/index.js:867-879）；旧内核包了一层 data.message
        // （notes/PHONE-DESKTOP-BRIDGE.md:104）。两种都读，只显示一次。
        // 另外只认追加来源：替换副本是模型专用（surface.ts:81-88）。
        if (!event.isAppendOrigin) break;
        final text = messageText(eventMessage(event));
        // 附加内容块（原版 `MessageItem.tsx:207-213` 的 `extraBlocks: parts.rest`）：
        // 只取非 text / 非附件块，正文仍走 [messageText]，两者互不影响。
        final extraBlocks = userExtraBlocksOf(eventMessage(event));
        // 附件块（原版 `UserContentParts.attachments`）：用 `splitUserContent`
        // 的同一套口径拆出 image/file 块，渲染层据此画缩略图/文件名行。
        final UserContentParts parts =
            splitUserContent((eventMessage(event)?['content'] as List?) ?? const []);
        final userAttachments = parts.attachments;
        // 建行判据：「这一条消息有没有任何可画的内容」。
        //
        // 原版的 `UserContent.tsx:20` 只算 `showBubble = text !== '' || extraBlocks.length > 0`
        // （不含 attachments），但那是因为附件行（:23-46）与气泡（:47-52）在 :22 的
        // userStack 里**并列**：只有附件、没有正文的消息，原版画的是「附件行、无气泡」，
        // **仍旧会建 Node**。所以本端要按「内容」判，而不是按「要不要画气泡」判。
        //
        // 1.9.17 真机回归：这里早先漏了 attachments —— 纯图片消息（正文为空）在服务端
        // 回放事件里被整条 break 掉，本地乐观行又没带附件，于是只剩一个空白气泡框，
        // 轨迹页也没有附件行。
        if (text.isEmpty && extraBlocks.isEmpty && userAttachments.isEmpty) break;
        // 跳过运行时上下文注入（它不是用户说的话）。
        //
        // 判据必须看 source.kind，不能看正文前缀 —— 之前这里写的是
        // `text.startsWith('Current runtime context')`，但内核渲染的正文
        // 实际以 "<system-reminder>\nCurrent runtime context: ..." 开头
        // （dsh-core-cpp/src/loop/runtime_context.cc:351 的
        //  "<system-reminder>\n" + intro + "\n\n" + body + "\n</system-reminder>"），
        // 所以前缀永远不命中，整段运行时上下文被当成用户消息画进了对话
        // （实机截图：一条气泡里是 <system-reminder> + 工作目录 + 文件策略）。
        //
        // 原版的分流依据是 producer-owned source（surface.ts:130-131
        // 「注入的上下文保留生产者给的包装」；
        // dsh-agent-loop/src/agent.ts:469-483 用 source.kind=='runtime-context'），
        // 与正文文本无关 —— 这才是稳定判据。
        //
        // 而且**不只** runtime-context：goal 续跑提示也是以 user/message 形状
        // 追加的注入（source.kind=='goal'，dsh-goal-round-driver/lib/index.js
        // 的 createUserMessage），它同样不是用户说的话。原版把这类消息渲染成
        // 独立的 ContextMessageNode（可折叠的「上下文」披露项，
        // dsh-client-ui-chat/src/client/chat/ContextBody.tsx:1-5：producer
        // 声明 form，UI 只挑呈现方式），从不进用户气泡。
        //
        // 本移动端没有 context 行这种形态（ChatRowKind 只有
        // user/assistant/reasoning/toolCall/toolResult/notice/failure/changes），
        // 所以选择「不显示」—— 与轨迹视图把它们归成 context 行同一判据
        // （trajectory.dart:146-152：kind == 'user' ? user : context）。
        //
        // 判据写成「只有 source.kind=='user' 才显示」，而不是逐个排除已知注入：
        // 后者每加一种注入就要改一次，而且旧日志/外来日志里的未知 kind 会漏进来。
        final src = eventMessage(event)?['source'];
        final srcKind = src is Map ? (src['kind'] as String? ?? '') : '';
        if (srcKind != 'user') break;
        // 去重：本地已回显过同样的文本，就把那条临时行换成持久 id，
        // 否则消息会显示两遍（本地一条 + 服务端事件一条）。
        //
        // 纯附件消息两边正文都是空串：按文本配对会把**任意**一条待定本地用户行
        // 误当回显。所以正文为空时额外要求「这是一条附件消息」，并取最后一条
        // 正文为空的本地用户行（它就是刚发出去的那条）。
        final bool attachmentOnly = text.trim().isEmpty;
        final echoIdx = _rows.lastIndexWhere(
          (r) =>
              r.kind == ChatRowKind.user &&
              r.id.startsWith('local:') &&
              (attachmentOnly
                  ? r.text.trim().isEmpty
                  : r.text.trim() == text.trim()) &&
              (text.trim().isNotEmpty || userAttachments.isNotEmpty),
        );
        if (echoIdx >= 0) {
          _rows[echoIdx] = ChatRow(
            id: 'u:${event.seq}',
            kind: ChatRowKind.user,
            text: text,
            turnId: _turnKey,
            userExtraBlocks: extraBlocks,
            userAttachments: userAttachments,
          );
        } else {
          _rows.add(
            ChatRow(
              id: 'u:${event.seq}',
              kind: ChatRowKind.user,
              text: text,
              turnId: _turnKey,
              userExtraBlocks: extraBlocks,
              userAttachments: userAttachments,
            ),
          );
        }
        break;
      case 'assistant/message':
        // 原版一轮可以有**多条** assistant/message：每个 step 结束发一条
        // （dsh-agent-loop/lib/index.js:954-968），content 来自该 step 的
        // live.blocks() —— reasoning/text/**tool-call** 三种块混在一起
        // （dsh-llm/src/types.ts:111-119）。
        //
        // 折叠规则：
        //   * 只认追加来源（surface.ts:81-93）：替换副本是模型专用；
        //   * content 为空 → 不产生任何行（surface.ts:141-142 投影成 null，
        //     空 assistant 事件只承载 max-tokens 的 usage）；
        //   * reasoning 块归独立思考行、text 块归正文行；
        //   * tool-call 块**不当正文**（AssistantMarkdown.tsx:134-136 明写由工具行
        //     渲染；工具行仍由 tool/call 事件建立，见下面 'tool/call' 分支）。
        // 用量窗口与「是否建行」无关：空 assistant 事件只承载 usage
        // （`dsh-session/src/types.ts:339-348`），它同样是结算器的一个样本，
        // 丢了整轮用量就作废（`turn-usage.ts:368-384` 判样本不完整即 invalid）。
        // 所以这一步必须放在 content 判空**之前**。
        _pushUsageEvent(event.type, data);
        if (!event.isAppendOrigin) break;
        final message = eventMessage(event);
        final (rsText, asText) = messageParts(message);
        final callIds = [
          for (final call in messageToolCalls(message))
            (call['id'] ?? call['callId'] ?? '').toString(),
        ].where((id) => id.isNotEmpty).toList(growable: false);
        if (rsText.isEmpty && asText.isEmpty) {
          // 纯工具调用的 step（只有 tool-call 块）：没有正文也没有思考，
          // 不建行；工具行由 tool/call 建立，不在这里补。
          break;
        }
        // 提交时把流式行就地换成持久行：流式期间是 'rs:<attemptId>' / 'as:<attemptId>'，
        // 提交后改挂 'r:<seq>' / 'a:<seq>'，否则同一段内容会显示两遍
        // （客户端本地已画过流式内容，服务端事件又推一遍同一段）。
        //
        // 一轮多 step 时取**最后一条**流式行（lastIndexWhere）：前面的 step 已经
        // 换成 'a:<seq>' / 'r:<seq>'，不会被误替换；而 'as:<attemptId>' 这个 id
        // 在改名后就不存在了，下一个 step 的 delta 会自愈出一条新的流式行，
        // 于是每个 step 各自成行、顺序与日志一致。
        final streamRIdx = _rows.lastIndexWhere(
          (r) => r.kind == ChatRowKind.reasoning && r.id.startsWith('rs:'),
        );
        final streamAIdx = _rows.lastIndexWhere(
          (r) => r.kind == ChatRowKind.assistant && r.id.startsWith('as:'),
        );
        final oldR = streamRIdx >= 0 ? _rows[streamRIdx] : null;
        final oldA = streamAIdx >= 0 ? _rows[streamAIdx] : null;

        // 先落正文行，记住它最终落在哪个下标——思考行要插在它**正前方**。
        // 不能按"列表里第一条 assistant 行"找位置：那是历史轮次的第一条，
        // 会让本轮的思考跑到整段对话最上面（已复现）。
        var anchor = -1;
        if (asText.isNotEmpty) {
          final row = ChatRow(
            id: 'a:${event.seq}',
            kind: ChatRowKind.assistant,
            text: asText,
            turnId: _turnKey,
            timeMs: event.time,
            // 被中止轮次的半截回复：标记在 assistant/message 的 **data 根**
            // （dsh-agent-loop/src/agent.ts:509-531 的 `interrupted: true`；
            // 本内核 dsh-core-cpp/src/loop/agent_loop.cc:1416）。messageForType
            // 只取 data.message，所以必须在这里从 data 读出来落到行上。
            interrupted: data['interrupted'] == true,
            // 本版本不认识的内容块：原版画 JSON 兜底而不是丢掉
            // （AssistantMarkdown.tsx:137-145 的 default → JsonBlock）。
            unknownBlocks: messageUnknownBlocks(message),
          );
          if (streamAIdx >= 0) {
            _rows[streamAIdx] = row;
            anchor = streamAIdx;
          } else {
            final dupIdx = _rows.indexWhere((r) => r.id == row.id);
            if (dupIdx >= 0) {
              _rows[dupIdx] = row;
              anchor = dupIdx;
            } else {
              _rows.add(row);
              anchor = _rows.length - 1;
            }
          }
        }
        if (rsText.isNotEmpty) {
          final row = ChatRow(
            id: 'r:${event.seq}',
            kind: ChatRowKind.reasoning,
            reasoning: rsText,
            turnId: _turnKey,
            timeMs: event.time,
          );
          if (streamRIdx >= 0) {
            _rows[streamRIdx] = row;
          } else {
            final dupIdx = _rows.indexWhere((r) => r.id == row.id);
            if (dupIdx >= 0) {
              _rows[dupIdx] = row;
            } else if (anchor >= 0) {
              _rows.insert(anchor, row);
            } else {
              _rows.add(row);
            }
          }
        }
        // 清掉内容为空的流式占位行（按对象身份删，避免下标漂移）。
        if (oldR != null && rsText.isEmpty && streamRIdx >= 0) {
          _rows.removeWhere((r) => identical(r, oldR));
        }
        if (oldA != null && asText.isEmpty && streamAIdx >= 0) {
          _rows.removeWhere((r) => identical(r, oldA));
        }
        // 流式身份**不要**在这里清空：一次 attempt 覆盖整轮（内核 start 帧每个
        // RunPrompt 只发一次，见 dsh-core-cpp/src/core/engine.cc:3894-3902、
        // 4122-4132 的 revision/index 跨 step 连续约定）。上面把 'as:<attemptId>'
        // 就地改名为 'a:<seq>' 之后，下一个 step 的 delta 找不到该行，会自愈成
        // 一条新的 'as:<attemptId>' 行 —— 这正是多 step 各自成行所需的顺序。
        // 若在这里清空 _attemptRowId，后续 step 的流式增量会全部被丢掉。
        _reindex();
        // callIds 只做一致性诊断：一条 assistant/message 里的 tool-call 块
        // 应当随后由 tool/call 事件建行；数量不符说明内核漏发，留痕便于核对。
        if (callIds.isNotEmpty) {
          final missing =
              callIds.where((id) => !_rows.any((r) => r.id == 'tool:$id'));
          if (missing.isNotEmpty && kDebugMode) {
            // 仅调试构建输出：release 下 debugPrint 仍会打印，按内核正常顺序
            // （assistant/message 早于 tool/call）每个带工具的 step 都会命中。
            debugPrint('[dsh] assistant/message seq=${event.seq} '
                'tool-call 尚未建行: ${missing.join(',')}');
          }
        }
        break;
      case 'tool/call':
        final callId = data['callId'] as String? ?? 'call-${event.seq}';
        final name = data['name'] as String? ?? 'tool';
        _rows.add(
          ChatRow(
            id: 'tool:$callId',
            kind: ChatRowKind.toolCall,
            toolName: name,
            // 内核 `tool/call` 的 `arguments` 是**已序列化的 JSON 字符串**
            // （`engine.cc` 里由模型 tool_calls 原样带下，会话日志实测形如
            //  `"arguments":"{\\\"file_path\\\":\\\"/storage/...\\\"}"`），
            // 不是对象。早先这里又套了一层 `compactJson`（= jsonEncode），
            // 于是字符串被再编码成 `"{\\\"file_path\\\":...}"`，下游
            // `jsonDecode(widget.args)` 解出 String 而非 Map，路径摘要、todo 摘要
            // 全部失效，工具行只能退化成显示原始转义 JSON（真机复现）。
            // 现在按类型分流：字符串原样用，对象才编码。
            toolArgs: _toolArgsText(data['arguments'] ?? data['input']),
            running: true,
            turnId: _turnKey,
          ),
        );
        break;
      case 'tool/result':
        // 内核把 callId 放在 `data.message.toolCallId`；
        // 早先按 `data.callId` 读，永远空串，于是 tool/result 找不到对应行，
        // 工具行会一直停在「运行中」（踩过）。
        final callId = (data['callId'] as String?) ??
            (asMap(data['message'])['toolCallId'] as String?) ??
            '';
        final idx = _rows.indexWhere((r) => r.id == 'tool:$callId');
        if (idx >= 0) {
          final old = _rows[idx];
          // 结果正文：内核回 `{text, ok, meta}`，展开体要的是 text。
          final result = data['result'] ?? data['output'];
          final resultMap = asMap(result);
          final resultText = resultMap['text'] as String? ??
              (result is String ? result : compactJson(result));
          // 写入类工具在 meta.diffs 里给结构化变更，供 diff 卡渲染。
          final meta = asMap(resultMap['meta']);
          final rawDiffs = meta['diffs'];
          List<DiffHunk>? diffs;
          if (rawDiffs is List && rawDiffs.isNotEmpty) {
            diffs = rawDiffs
                .whereType<Map>()
                .map((e) => DiffHunk.fromJson(Map<String, dynamic>.from(e)))
                .where((d) => d.path.isNotEmpty)
                .toList();
          }
          // 退出码：本内核**只**把它放在 meta.exitCode（有输出时不写结果标记，
          // dsh-core-cpp/src/core/engine.cc:6925-6930、:6937-6940）。原版是 Host 的
          // 结果渲染器把状态写成正文尾部标记（@deepseek-ai/dsh-tool-bash/src/render.ts:43-65
          // 的 markers + :62-65 拼装），客户端再按同一契约把标记解析成胶囊
          // （ui-tool/src/client/tool/models/terminal-card-model.ts:293-299）。
          // 所以这里补的是原版**渲染**那一步（ChatRow 承载结果正文，标记即载体）：
          // 不补，非空输出失败的命令在手机上永远看不到退出码。
          final exitCode = meta['exitCode'] is num ? asInt(meta['exitCode']) : null;
          final displayText = _withShellExitMarker(resultText, exitCode);
          _rows[idx] = old.copyWith(
            running: false,
            // 失败态两种形状都读（原版 dsh-session/src/surface.ts:212-218：
            // tool/result 的失败判定以 message.isError===true 为准，
            // error 只是附带的 {name, code, reason} 身份信息，
            // 见 dsh-tools/src/batch.ts:256-265 与 types.ts:383-393）。
            // 手机内核当前把 {name,code,reason} 放在 data.error（
            // dsh-core-cpp/src/loop/agent_loop.cc:570-576），
            // 旧版本还额外写过 data.isError；三者任一为真即失败。
            failed: _toolResultFailed(data),
            toolResult: displayText,
            diffs: diffs,
            // 原版 ToolResultNode 的另外三个事实（records.ts:179-182）：
            //   * content —— `message.content` 的结构化块列表
            //     （tool.ts:112 的 `content: message.content`），图片卡的
            //     attachment 引用只在块里，文本里没有；
            //   * meta —— **事件 data 根**上的工具私有展示载荷
            //     （tool.ts:115 的 `meta: match.event.data.meta`，形状依据
            //     dsh-session/src/types.ts:370-393），read_image 的展示路径在这；
            //   * error?.code —— 失败稳定码（types.ts:387-391），
            //     本内核落在 data.error {name,code,reason}。
            // 三个字段都是增量：不改 toolResult/failed 的既有语义。
            toolContent: toolResultContent(data),
            toolMeta: toolResultMeta(data),
            toolErrorCode: toolResultErrorCode(data),
          );
        }
        break;
      default:
        // 未被任何分支认领的 append-surface 事件：原版兜底成 unknown 节点并画
        // 一张 JSON 卡（`conversation-nodes/fallback.ts:16-33` 的 match +
        // `chat/MessageItem.tsx:398-410` 的 `UnknownNodeView`），而不是静默丢弃。
        // 认领判据就是本 switch 的 case 表：能走到这里 = 没有任何分支认领。
        // 例外是 `system/message`：原版由 `request-prompt.ts:64-88` 认领成
        // system-prompt 卡（该注释明写「so the unknown-surface fallback never
        // renders the prompt as a transcript row」）；手机端暂时还没有这类行，
        // 所以按原版**认领但不落地**，不能当未知事件画出来（见报告「没做的」）。
        if (!kClaimedSurfaceTypes.contains(event.type) &&
            isUnknownSurfaceEvent(
              event.type,
              event.surfaceOp,
              claimedByClient: false,
            )) {
          _rows.add(
            ChatRow(
              // 原版 `fallback.ts:32` 的 `chatNode(context, 'unknown', context.state.seq, ...)`：
              // 锚点就是该事件的 seq。行 id 沿用本端 `前缀:seq` 的约定。
              id: 'u:unknown:${event.seq}',
              kind: ChatRowKind.unknownSurface,
              turnId: _turnKey,
              timeMs: event.time,
              unknownSurface: UnknownSurface(
                seq: event.seq,
                time: event.time,
                type: event.type,
                data: data,
              ),
            ),
          );
        }
        break;
    }
  }

  /// 「本端已经有分支认领」的 surface 事件类型（原版「注册顺序 + 兜底」的等价表）。
  ///
  /// 只有 [isUnknownSurfaceEvent] 的五个 surface 类型里**不该落到兜底**的部分
  /// 需要列出来；其余类型（`user/message`、`assistant/message`、`tool/result`）
  /// 都有显式 `case`，永远走不到 `default`。
  static const Set<String> kClaimedSurfaceTypes = <String>{
    // 原版 `conversation-nodes/request-prompt.ts:64-88` 的 system-message 定义
    // 认领全部 system/message（含替换副本），并渲染成系统提示词卡。
    'system/message',
  };

  /// 把一条事件折进**当前轮**的用量窗口（原版 turn 窗口的等价物）。
  ///
  /// 原版 `turn-tail.ts:107-116` 的 match 规则把 turn/start、turn/end、
  /// tool/call、tool/result 与「带 turn/step 坐标的步事件」都划进同一个 turn
  /// 窗口，结算时 `context.matches.map(match => match.event)` 整段喂给
  /// `deriveTurnTokenUsage`（`turn-tail.ts:90-92`）。
  ///
  /// 本客户端也照这个窗口收：上面各个 case 只在**结算器真正会用到的**事件上
  /// 调它（turn/start / step/start / step/end / assistant/message /
  /// assistant/attempt / llm/retry 两条 / turn/end）。tool/call、tool/result 在
  /// 窗口里但状态机不认（`turn-usage.ts:296-415` 没有这两支），收不收都不影响
  /// 结果，所以按「最小必要」不收，省掉无关事件的内存。
  ///
  /// 窗口在 turn/start 时开新的；其它事件若出现在任何一轮之外（缺失流的
  /// 截断窗口里），丢弃即可 —— 原版同样以 turn/start 作为窗口起点，
  /// 起点之前的事件不参与本轮结算（`turn-usage.ts:299-306`）。
  void _pushUsageEvent(String type, Map<String, dynamic> data) {
    if (_turnKey.isEmpty) return;
    final List<TurnUsageEvent> window =
        (_turnUsageWindows[_turnKey] ??= <TurnUsageEvent>[]);
    window.add(TurnUsageEvent(type: type, data: data));
    // 轮次窗口的容量上限：丢掉最老的轮次（Map 迭代顺序即插入顺序）。
    while (_turnUsageWindows.length > _kTurnUsageWindowCap) {
      final String oldest = _turnUsageWindows.keys.first;
      _turnUsageWindows.remove(oldest);
      _turnUsage.remove(oldest);
    }
  }

  /// 结算当前轮的 token 用量（turn/end 时调用一次）。
  ///
  /// 原版 `turn-tail.ts:90-100`：`deriveTurnTokenUsage` 的结果**可选**
  /// （`tokenUsage === undefined ? {} : { tokenUsage }`），不可用就缺席而不是
  /// 给 0。这里照同一口径：结算器返回 null 时也写进表（值为 null），
  /// 让 UI 能区分「这一轮结过了但不可用」与「这一轮还没结算」。
  void _settleTurnUsage() {
    final List<TurnUsageEvent>? window = _turnUsageWindows[_turnKey];
    if (window == null) return;
    // 同一轮重复收到 turn/end（重连补发）时按最后一次重算，结果幂等：
    // 结算器是纯函数，同一段事件必然得到同一份用量。
    _turnUsage[_turnKey] =
        deriveTurnTokenUsage(List<TurnUsageEvent>.unmodifiable(window));
  }

  /// 测试入口：把一条持久事件直接喂给折叠器，验证事件形状兼容。
  ///
  /// 与 [_onEvent] 的区别：不校验 seq 游标、不 notifyListeners，
  /// 免得单测为了造出「一轮多条 assistant/message」还要维护快照游标。
  void foldEventForTest(SessionEvent event) {
    _foldEvent(event);
  }

  /// 测试入口：读 / 写当前的聊天行表（验证「纯图片消息是否建行」这类
  /// 折叠结果，不需要起内核）。
  List<ChatRow> get rowListForTest => _rows;

  /// 测试入口：把一条「本地乐观行」塞进行表（与 [send] 里那条同形）。
  void localRowForTest(ChatRow row) => _rows.add(row);

  /// 处理 assistant-stream 帧。
  ///
  /// 测试入口：`applyAssistantFrameForTest` 直接把这套折叠逻辑暴露给单测，
  /// 免得为了验证「增量是否逐块进 rows」去起一个真内核。
  void applyAssistantFrameForTest(Map<String, dynamic> frame) {
    _onAssistantStream(frame);
  }

  /// 测试入口：把一份**模型目录**（`session/modelCatalog` 的 value 本体）
  /// 直接喂给解析器，不经过 WebSocket/HTTP。
  ///
  /// 存在的理由：目录的两种形状（新内核扁平 items[] 与老内核 groups[]）
  /// 决定了徽标/能力字段会不会被丢掉，这是纯解析行为，不该为了验证它去起
  /// 一个真内核。返回的 Future 在本次解析（含 `_loadModels`）完成后结束。
  ///
  /// 只有测试用；生产路径仍然是 connect 时的 `_loadModels()`。
  Future<void> applyModelCatalogForTest(Map<String, dynamic> catalog) async {
    _models.clear();
    _modelOptions.clear();
    _modelGroups.clear();
    // rc2 failures / routableProviders 与生产路径同口径：先清空再解析（不累积）。
    _modelCatalogFailures = const <ModelCatalogProviderFailure>[];
    _routableProviders = const <String>[];
    final failures = catalog['failures'];
    if (failures is List) {
      final rows = failures.map(asMap).toList(growable: false);
      _modelCatalogFailures = rows
          .map(ModelCatalogProviderFailure.fromJson)
          .where((ModelCatalogProviderFailure f) => f.id.isNotEmpty)
          .toList(growable: false);
    }
    final seen = <String>{};
    void consider(Map<String, dynamic> raw, String fallbackProvider) {
      final probe = ModelOption.fromJson(raw);
      if (probe.id.isEmpty) return;
      final provider =
          probe.provider.isEmpty ? fallbackProvider : probe.provider;
      final key = '$provider\u0000${probe.id}';
      if (!seen.add(key)) return;
      final opt = ModelOption.fromJson(
          <String, dynamic>{...raw, 'provider': provider});
      _modelOptions.add(opt);
      _models.add(opt.id);
      (_modelGroups[provider] ??= <String>[]).add(opt.id);
    }

    final items = catalog['items'];
    if (items is List && items.isNotEmpty) {
      for (final it in items) {
        consider(asMap(it), '');
      }
    }
    for (final g in (catalog['groups'] as List? ?? const [])) {
      final gm = asMap(g);
      final provider = gm['id'] as String? ?? 'unknown';
      for (final m in (gm['models'] as List? ?? const [])) {
        consider(asMap(m), provider);
      }
    }
    _applyCatalogDefault(catalog);
    notifyListeners();
  }

  /// 把目录的 default（provider/model/reasoningEffort）落到当前选择上。
  ///
  /// 生产路径 [_loadModels] 与测试入口 [applyModelCatalogForTest] 共用，
  /// 免得两条路在「缺省如何解析」上漂移（老内核没有 default 时保持原选择）。
  void _applyCatalogDefault(Map<String, dynamic> catalog) {
    // rc2 routableProviders：只收字符串，缺键=空表（老内核），不伪造。
    final routable = catalog['routableProviders'];
    _routableProviders = routable is List
        ? routable
            .whereType<String>()
            .where((String id) => id.isNotEmpty)
            .toList(growable: false)
        : const <String>[];
    final Map<String, dynamic> def = asMap(catalog['default']);
    // 目录里的 default 就是内核的「当前选择」（`endpoints.cc:1210-1222` 的
    // `current = selected`、`def.model = current`），有它就以它为准。
    final String? defModel = def['model'] as String?;
    if (defModel != null && defModel.isNotEmpty) {
      _selectedModel = defModel;
    } else if (_selectedModel != null && _models.contains(_selectedModel)) {
      // **没有 default**（老内核形状）：注释早就写着「保持原选择」，但早先的实现
      // 会退化成 `_models.first`。真机 1.9.24 的后果是：设置页返回时重拉目录，
      // 目录不含 default 就把用户当前会话的模型悄悄换回目录第一个 —— 之后发的
      // 请求用的就是另一个模型（也正是「额度已用尽」这类误报的温床，见报告）。
      // 当前选择仍在目录里 → 原样保留；不在目录里（模型被删掉）才落到目录第一个。
    } else {
      _selectedModel = _models.isNotEmpty ? _models.first : null;
    }
    // 'default' 是内核给旧式单网关配置补的占位 provider，不算真 provider。
    final defProvider = def['provider'] as String?;
    if (defProvider != null &&
        defProvider.isNotEmpty &&
        defProvider != 'default') {
      _selectedProvider = defProvider;
    }
    final effort = catalog['reasoningEffort'] ?? def['reasoningEffort'];
    if (effort is String && effort.isNotEmpty) _reasoningEffort = effort;
  }

  /// 测试入口：把一条瀑布帧直接喂给分发器（问答/审批同一条通道）。
  ///
  /// 与 [_onFrame] 的区别：不解 JSON、不校验流状态、不碰 WebSocket，
  /// 单测只要造出「一条 user-questions/request」即可验证作答回传的 args 形状。
  void applyWaterfallFrameForTest(Map<String, dynamic> frame) {
    _onWaterfall(frame);
  }

  /// assistant-stream 帧的 acceptance 规则（逐帧）。
  ///
  /// **revision 是 attempt 内的计数，不是会话级游标。** 内核 `dsh-core-cpp/src/
  /// core/engine.cc:5599-5608` 每次 RunPrompt 都新建 `revision = 0` 与新的
  /// attemptId，start 帧的 revision 恒为 0；chunk 帧 `:6027-6028` 的
  /// revision = ++revision、index = revision-1。跟随快照的 baseline
  /// (`:2206-2210`) 只给 `revision: 0` 且**从不下发 activeAttempt**。
  ///
  /// 所以每个新 attempt（start 帧的 attemptId 与当前不同）都要**重新锚定**
  /// revision 基准；同一 attempt 内仍要求 +1 稠密，乱序/重放帧照旧丢弃。
  /// 原版对「跳号」的处理见 `packages/api/session-controller/src/client/
  /// transport.ts:242-248`（`expected = (assistantRevision ?? 0) + 1`），其基准
  /// 同样在 `assistantRevision = frame.assistantStream.revision`（:228）处随
  /// 新快照重建 —— 锚点属于「一次流」，不属于整条会话。
  void _onAssistantStream(Map<String, dynamic> frame) {
    final type = frame['type'] as String? ?? '';
    final revision = asInt(frame['revision']);

    if (type == 'start') {
      final attemptId = frame['attemptId'] as String? ?? '';
      // 新 attempt 的起点：锚定 revision 基准并重置稠密序号。
      // 旧实现把 revision 当成会话级 +1 计数，第二轮（revision 从 0 重开）
      // 的第一帧就被判「非稠密」→ 丢掉整帧并清空 attemptId，之后再无 start
      // 帧可等，整轮流式内容全部进不了 rows，界面只能等 turn/end 的
      // assistant/message 一次性落地（这就是「第二轮起对话页不流式」）。
      _revision = revision;
      _attemptIndex = 0;
      _attemptId = attemptId;
      _attemptRowId = 'as:$attemptId';
      _reasoningRowId = 'rs:$attemptId';
    } else if (type == 'chunk') {
      final attempt = frame['attemptId'] as String? ?? '';
      final index = asInt(frame['index'], -1);
      // 串话防护：不是当前 attempt 的帧一律不收（不落到别人的行上）。
      if (attempt != _attemptId) {
        return;
      }
      // 同一 attempt 内：revision 必须 +1、index 必须接上，否则是乱序/重放，
      // 丢弃但不打断当前 attempt（行还在，后续正常帧可以继续接上）。
      if (revision != _revision + 1 || index != _attemptIndex) {
        return;
      }
      _revision = revision;
      _attemptIndex++;
      final (text, isReasoning) = chunkText(asMap(frame['chunk']));
      if (text.isNotEmpty) _appendDelta(text, isReasoning);
    } else if (type == 'end') {
      // 串话防护：只认当前 attempt 的 end。旧 attempt 迟到的 end 不能把
      // 新 attempt 的流式行摘掉（否则新一轮刚开始就被标成「已结束」）。
      final attempt = frame['attemptId'] as String? ?? '';
      if (_attemptId.isNotEmpty && attempt != _attemptId) return;
      // 收尾：把本次 attempt 的思考行/正文行从「运行中」摘下来。
      //
      // 为什么必须在这里清：_appendDelta 新建的行 running=true，而旧实现
      // 只把 _reasoningRowId 置空就完事，行上的 running 永远留在 true。
      // 后果不只是「三个跳动的点」不消失 —— 思考块的自动展开（见
      // chat_row.dart 的 _autoOpen）也依赖 running，于是流结束后思考块
      // 永远保持展开、再也折不上。
      for (final id in [_reasoningRowId, _attemptRowId]) {
        if (id == null) continue;
        final idx = _indexOfRow(id);
        if (idx >= 0 && _rows[idx].running) {
          _rows[idx] = _rows[idx].copyWith(running: false);
        }
      }
      _attemptRowId = null;
      _reasoningRowId = null;
      _attemptId = '';
    }
    notifyListeners();
  }

  /// id -> 行下标 的索引，避免逐 token 做 O(n) 的 indexWhere。
  ///
  /// 流式期间每来一个 token 都要定位目标行；跟着 _rows 增删同步维护。
  /// 只在结构变化（增删/换行）时重建，定位走 O(1)。
  final Map<String, int> _rowIndex = {};

  void _reindex() {
    _rowIndex.clear();
    for (var i = 0; i < _rows.length; i++) {
      _rowIndex[_rows[i].id] = i;
    }
  }

  /// 定位行下标；索引失效时重建一次。
  int _indexOfRow(String id) {
    final i = _rowIndex[id];
    if (i != null && i < _rows.length && _rows[i].id == id) return i;
    _reindex();
    return _rowIndex[id] ?? -1;
  }

  /// 工具调用参数转成「一行 JSON 文本」（工具行摘要的输入）。
  ///
  /// 内核 `tool/call` 的 `arguments` 是**字符串**（模型 tool_calls 原样带下），
  /// 已经是序列化好的 JSON；也有来源给对象的情况（`data.input`）。
  /// 这里按类型分流，避免对字符串二次编码——那会让下游
  /// `jsonDecode` 解出 String 而不是 Map，所有基于参数对象的摘要全部失效。
  static String _toolArgsText(Object? raw) {
    if (raw == null) return '';
    if (raw is String) {
      final t = raw.trim();
      // 已经是合法 JSON（对象/数组）就直接用；半截流式片段也原样留着，
      // 由工具行的 `jsonDecode` 失败分支当成「还没有路径」处理。
      return t;
    }
    return compactJson(raw);
  }

  /// 把 meta.exitCode 补成原版的结果尾部标记，供工具行解析成退出码胶囊。
  ///
  /// 逐字照原版结果渲染器的标记契约：
  ///   * 字面 `[exit code: N]`、独占一行、**只在非零时**追加
  ///     （@deepseek-ai/dsh-tool-bash/src/render.ts:59-61 的 `else if (exitCode !== 0)`）；
  ///   * 追加前若正文不以换行结尾就补一个（render.ts:64）；
  ///   * 正文为空时不加（本内核此时已写自己的 `[exit code N]`，engine.cc:6930）。
  ///
  /// 原版把「状态写进结果正文」放在 Host 渲染侧（render.ts:28-66），客户端只做
  /// 反向解析（terminal-card-model.ts:293-299）；本内核的 shell 工具不写该标记
  /// （engine.cc 只在正文为空时补），所以这一步由客户端补上，解析侧才拿得到与
  /// 原版相同形状的输入。
  ///
  /// **pwsh 例外（1.9.27）**：pwsh 工具的结果正文由 Host 侧渲染（
  /// dsh-core-cpp/include/dsh/tools/pwsh_result_text.h 的 PwshResultText，
  /// 对齐原版 dsh-tool-pwsh 的 renderResult），非零时**已经**自带一行
  /// `[exit code: N]`。这里必须先判重：正文末尾已有同一个标记就不再追加，
  /// 否则工具行会显示两枚退出码胶囊、展开体里也会出现两行标记。
  static String _withShellExitMarker(String text, int? exitCode) {
    if (exitCode == null || exitCode == 0 || text.isEmpty) return text;
    final marker = '[exit code: $exitCode]';
    // 已有标记（Host 渲染过）：原样返回，不重复追加。
    if (text == marker || text.endsWith('\n$marker')) return text;
    final head = text.endsWith('\n') ? text : '$text\n';
    return '$head$marker';
  }

  /// tool/result 的失败态，三种载荷形状都读。
  ///
  /// 原版形状（dsh-session/src/types.ts:383-393、surface.ts:212-218）：
  ///   data.message.isError === true 是**权威判定**；
  ///   data.error = {name, code, reason?} 是附带的失败身份，
  ///   `error` 存在时 message.isError 必须为 true，否则事件本身非法。
  /// 手机内核（dsh-core-cpp/src/loop/agent_loop.cc:549-576）同时写了
  /// message.isError 与 data.error；更早的版本只写过顶层 data.isError。
  /// 所以这里三者取或，任一成立即算失败。
  static bool _toolResultFailed(Map<String, dynamic> data) {
    if (data['isError'] == true) return true;
    final message = asMap(data['message']);
    if (message['isError'] == true) return true;
    return data['error'] != null;
  }

  /// 把增量追加到正文或思考行；不存在时新建。
  void _appendDelta(String text, bool isReasoning) {
    final id = isReasoning ? _reasoningRowId : _attemptRowId;
    if (id == null) return;
    final kind = isReasoning ? ChatRowKind.reasoning : ChatRowKind.assistant;
    final idx = _indexOfRow(id);
    if (idx >= 0) {
      final old = _rows[idx];
      _rows[idx] = isReasoning
          ? old.copyWith(reasoning: old.reasoning + text)
          : old.copyWith(text: old.text + text);
    } else {
      _rows.add(
        ChatRow(
          id: id,
          kind: kind,
          text: isReasoning ? '' : text,
          reasoning: isReasoning ? text : '',
          running: true,
          turnId: _turnKey,
        ),
      );
    }
  }

  // ------------------------------------------------------------------ 会话列表

  /// 当前会话已经产生回合：把列表缓存里它的 blank 位清掉（问题 A 的修复点）。
  ///
  /// 原版 `session-visible` 判据只看「是否有过用户消息」（`list.ts:145-178`），
  /// 与本内核 `session/list` 的 `blank` 字段同义。客户端在 `turn/start` 到达时
  /// 就已经知道这一条不再是空白会话，不必等下一次 `session/list`（切会话时
  /// 根本不会重新拉列表），所以就地更新缓存。
  /// 测试入口：驱动 [turn/start] 的 blank 清位分支（见 [_markSessionStarted]）。
  void markSessionStartedForTest({List<SessionInfo>? rows}) =>
      _markSessionStarted(rows: rows);

  void _markSessionStarted({List<SessionInfo>? rows}) {
    final List<SessionInfo> list = rows ?? _sessions;
    final String sid = sessionId ?? '';
    if (sid.isEmpty) return;
    final int idx = list.indexWhere((SessionInfo s) => s.id == sid);
    if (idx < 0 || !list[idx].blank) return;
    list[idx] = list[idx].copyWith(blank: false);
  }

  /// 拉取会话列表。
  Future<String?> refreshSessions() async {
    if (_http == null) return '未连接';
    _sessionsLoading = true;
    notifyListeners();
    try {
      final v = await rpc('session/list', {'_request': <String, dynamic>{}});
      final items = v['items'] as List? ?? const [];
      _sessions
        ..clear()
        ..addAll(
          items
              .map((e) => SessionInfo.fromJson(asMap(e)))
              .where((s) => s.id.isNotEmpty),
        );
      _sessions.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      // 原版首屏会自动建一个默认工作区（`workspace/initializeDefault`），
      // 所以参考截图里工作区胶囊直接显示目录名而不是「选择工作区」。
      // 远程层没有 initializeDefault 的等价物，这里退一步：
      // 清单为空且已有会话时，拿首个会话的 cwd 建一个工作区。
      if (_workspaces.isEmpty && _sessions.isNotEmpty) {
        final cwd = _sessions.first.cwd;
        if (cwd != null && cwd.isNotEmpty) {
          unawaited(createWorkspace(cwd));
        }
      }
      return null;
    } catch (e) {
      return e.toString();
    } finally {
      _sessionsLoading = false;
      notifyListeners();
    }
  }

  /// 切换到既有会话：先 cancel 旧 follow 流，再开新的。
  Future<String?> switchSession(String sid) async {
    if (_ws == null) return '未连接';
    _switching = true;
    try {
      final old = _followStreamId;
      if (old != null) {
        _ws!.add(jsonEncode({'type': 'cancel', 'streamId': old}));
      }
      // 重置本地折叠状态：新会话从自己的快照重建。
      _rows.clear();
      _traj.reset();
      _cursor = -1;
      _revision = 0;
      _attemptId = '';
      _attemptIndex = 0;
      _attemptRowId = null;
      _reasoningRowId = null;
      _turnKey = '';
      _turnCounter = 0;
      _turnOpen = false;
      // 轮末结局与每轮用量：与 _turnKey/_turnCounter 同属会话态，一起清。
      _turnStartedAt = null;
      _turnStartedAtMs = null;
      _turnEndedAt = null;
      _turnEndReasonKind = null;
      _turnEndReason = null;
      _turnUsageWindows.clear();
      _turnUsage.clear();
      _sessionId = sid;
      notifyListeners();

      _followStreamId = 'follow-${DateTime.now().microsecondsSinceEpoch}';
      _ws!.add(
        jsonEncode({
          'type': 'open',
          'streamId': _followStreamId,
          'endpoint': 'session/follow',
          'payload': {
            'args': {
              'request': {
                'address': {'kind': 'session', 'sessionId': sid},
                'maxMessages': 60,
                'assistantStream': true,
                'activate': true,
              },
            },
          },
        }),
      );
      final tail = sid.length > 8 ? sid.substring(sid.length - 8) : sid;
      _setStatus('已切换到会话 $tail');
      return null;
    } catch (e) {
      _switching = false;
      return e.toString();
    }
  }

  /// 新建会话并切过去。
  Future<String?> newSession() async {
    final sid = await _createSession();
    if (sid == null) return '会话创建失败';
    // 原版「新建会话」会先找当前工作区里可复用的空白会话，用 sessionId 参数请
    // 内核复用（`dsh-client-ui-workspace/src/client/navigation.ts:234-250` 的
    // `createInWorkspace`：`sessions.ids.find(id => summary.blank && summary.cwd ===
    // workspace.path && ...)`）。内核侧等价判定与回退在 SessionCreate 的注释里。
    //
    // 复用回的就是当前这个空白会话时什么都不做：原版也不再切一次（同一个会话
    // 再点「新建」等于原地不动）。不早返回会把 rows/cursor 清空重开 follow 流，
    // 用户看到屏幕闪一下。
    if (sid == _sessionId) {
      await refreshSessions();
      return null;
    }
    final err = await switchSession(sid);
    if (err != null) return err;
    await refreshSessions();
    return null;
  }

  // -------------------------------------------- 会话重命名 / 归档 / 搜索 / 分支
  //
  // 原版这几个动作都在行菜单里
  // （`ui-workspace/src/client/session-actions/context-menus.tsx:52-85`），
  // 端点分别走 session/rename、session/archive、session/unarchive、
  // session/fork；搜索走 session/search。

  /// 重命名会话：`session/rename`，args `{request:{sessionId,title}}`。
  ///
  /// 成功后就地改写本地列表项与标题缓存，抽屉不必等下一次 refresh。
  /// @param sid 会话 id
  /// @param title 新标题（去掉首尾空白后不能为空）
  /// @return 成功 null，失败为错误文本
  Future<String?> renameSession(String sid, String title) async {
    if (_http == null) return '未连接';
    final trimmed = title.trim();
    if (trimmed.isEmpty) return '标题不能为空';
    try {
      final v = await rpc('session/rename', {
        'request': {'sessionId': sid, 'title': trimmed},
      });
      final applied = v['title'] as String? ?? trimmed;
      final idx = _sessions.indexWhere((s) => s.id == sid);
      if (idx >= 0) _sessions[idx] = _sessions[idx].copyWith(title: applied);
      _titles[sid] = applied;
      notifyListeners();
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// 归档会话：`session/archive`，args `{request:{sessionId}}`。
  ///
  /// 原版归档行会从默认列表里消失（`Rows.module.css:238-247` 只保留灰色行
  /// 给「显示已归档」过滤），所以这里直接把它从本地列表摘掉；
  /// 不重新拉 `session/list`，否则刚归档的行可能被再次带回来。
  Future<String?> archiveSession(String sid) async {
    if (_http == null) return '未连接';
    try {
      await rpc('session/archive', {
        'request': {'sessionId': sid},
      });
      _sessions.removeWhere((s) => s.id == sid);
      notifyListeners();
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// 取消归档：`session/unarchive`，args `{request:{sessionId}}`。
  ///
  /// 列表在归档时被摘掉过，取消归档后必须重拉才能拿回该行。
  Future<String?> unarchiveSession(String sid) async {
    if (_http == null) return '未连接';
    try {
      await rpc('session/unarchive', {
        'request': {'sessionId': sid},
      });
      await refreshSessions();
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// 搜索会话：`session/search`，args 扁平 `{query, limit}`。
  ///
  /// 内核回的是**命中片段**（`SessionSearchItem`：`{sessionId, snippet}`，
  /// 见 `api/session-controller/src/types.ts:161-168`），不是完整 summary；
  /// 这里把它与本地列表合并成 [SessionInfo]，没有本地行时退回命中自带的字段。
  /// @return 命中项与是否还有更多；失败时返回空结果（不抛异常）
  Future<SessionSearchResult> searchSessions(String query) async {
    final q = query.trim();
    if (_http == null || q.isEmpty) {
      return const SessionSearchResult(items: [], hasMore: false);
    }
    try {
      final v = await rpc('session/search', {'query': q, 'limit': 20});
      final items = v['items'] as List? ?? const [];
      final out = <SessionInfo>[];
      for (final raw in items) {
        final m = asMap(raw);
        final id = m['sessionId'] as String? ?? '';
        if (id.isEmpty) continue;
        final idx = _sessions.indexWhere((s) => s.id == id);
        // 命中项本身只有 sessionId + snippet，没有标题/时间：
        // 本地列表有这一行就复用它，否则造一个占位行（label 退回 id 尾号）。
        out.add(
          idx >= 0
              ? _sessions[idx]
              : SessionInfo(id: id, updatedAt: 0, running: false, blank: false),
        );
      }
      return SessionSearchResult(items: out, hasMore: v['hasMore'] == true);
    } catch (_) {
      // 搜索失败不该打断抽屉：当作没有命中。
      return const SessionSearchResult(items: [], hasMore: false);
    }
  }

  /// 分支会话：`session/fork`，args `{request:{sessionId}}`。
  ///
  /// 原版分支成功后直接打开子会话（`ui-workspace/src/client/index.ts:284-295`
  /// 的 forkSession 会 open 子会话），这里照做：先回列表再切过去。
  Future<String?> forkSession(String sid) async {
    if (_http == null) return '未连接';
    try {
      final v = await rpc('session/fork', {
        'request': {'sessionId': sid},
      });
      final childId = v['sessionId'] as String? ?? '';
      await refreshSessions();
      if (childId.isEmpty) return null;
      return await switchSession(childId);
    } catch (e) {
      return e.toString();
    }
  }

  /// 把本机会话搬到电脑（内核 `bridge/import`，args 扁平
  /// `{sessionId, cwd?, sessionIdOnDesktop?}`）。
  ///
  /// 业务失败是 **200 + ok:false（不抛异常）**，所以这里读返回值里的 `ok`；
  /// 成功时**不**刷新会话列表、也**不** notifyListeners —— 搬过去的是电脑侧
  /// 的新会话，手机侧列表里没有它，这次操作不改本机任何状态。
  /// error 可能是对象也可能是字符串，统一由 [ImportResult.fromValue] 转成可读文本。
  /// @param sid 本机会话 id
  /// @param cwd 电脑侧工作目录；留空则由电脑侧沿用原会话的目录
  /// @return 成功 `ok == true`（带 eventCount）；失败带可读错误文本
  Future<ImportResult> importSessionToBridge(String sid, {String? cwd}) async {
    if (_http == null) return const ImportResult(error: '未连接');
    try {
      final v = await rpc('bridge/import', {
        'sessionId': sid,
        if (cwd != null && cwd.isNotEmpty) 'cwd': cwd,
      });
      return ImportResult.fromValue(v);
    } catch (e) {
      return ImportResult(error: e.toString());
    }
  }

  /// 修改当前会话的模型。
  ///
  /// [provider] 必须跟着模型一起发：目录里可能有多个 provider 的模型，
  /// 只发模型名的话内核会拿默认 provider 的 base_url/api_key 去发，
  /// 换到别家模型时必然失败。手输模型（没有 provider）时传 null，
  /// 由内核沿用当前 provider。
  Future<String?> selectModel(String model, {String? provider}) async {
    final sid = _sessionId;
    if (sid == null) return '会话未就绪';
    // 没显式给 provider 时，先按目录里同名条目反查。
    var pid = provider;
    if (pid == null || pid.isEmpty) {
      for (final m in _modelOptions) {
        if (m.id != model) continue;
        pid = m.provider;
        break;
      }
    }
    if (pid == 'default') pid = null;
    try {
      final selection = <String, dynamic>{'model': model};
      if (pid != null && pid.isNotEmpty) selection['provider'] = pid;
      await rpc('session/selectModel', {
        'request': {'sessionId': sid, 'selection': selection},
      });
      _selectedModel = model;
      if (pid != null && pid.isNotEmpty) _selectedProvider = pid;
      // 切模型会换掉能力上限（models[*].reasoning），思考等级要跟着重算，
      // 否则会出现「模型只支持 none，chip 却写着高」。
      notifyListeners();
      // 内核是热切换，但模型目录里可能还没有这个 id（用户手输的模型）；
      // 重新拉一次目录，让菜单与当前选择保持一致。
      await _loadModels();
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// 设置思考等级（热生效：下一条消息即用新值）。
  ///
  /// 走内核的 `session/setReasoning`：内核写 ui-chat.reasoning_effort，
  /// 并按当前模型的能力上限裁剪后回**生效值**。所以这里必须以内核返回值
  /// 为准，不能乐观地直接存用户点的档位。
  Future<String?> setReasoningEffort(String effort) async {
    try {
      final v = await rpc('session/setReasoning', {'effort': effort});
      final applied = v['effort'];
      _reasoningEffort = applied is String && applied.isNotEmpty ? applied : effort;
      notifyListeners();
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  // ------------------------------------------------------------ 附件上传

  /// 上传一个普通文件（内核 `fileUploads/uploadFile`，ArgsShape::kRequest）。
  ///
  /// args 形状：`{'request': {sessionId, name, data}}`，data 是 base64。
  /// 返回 `{'file': {attachmentId, name?, bytes}}` —— `name` 键可能缺席
  /// （内核回显名不是必填），所以这里只要求 attachmentId 非空。
  ///
  /// 失败（含内核拒收）返回带原因的失败结果，不抛。
  Future<UploadResult> uploadAttachmentFile(
    String name,
    List<int> bytes, {
    String? sessionId,
  }) async {
    final String? sid = sessionId ?? _sessionId;
    if (sid == null || sid.isEmpty) {
      return const UploadResult.failed('会话未就绪');
    }
    try {
      final Map<String, dynamic> v = await rpc('fileUploads/uploadFile', {
        'request': <String, dynamic>{
          'sessionId': sid,
          'name': name,
          'data': base64Encode(bytes),
        },
      });
      final Map<String, dynamic> file = asMap(v['file']);
      final String id = file['attachmentId'] as String? ?? '';
      if (id.isEmpty) return const UploadResult.failed('内核未返回附件 id');
      return UploadResult(
        ref: <String, dynamic>{
          'attachmentId': id,
          if (file['name'] is String) 'name': file['name'],
          if (file['bytes'] is num) 'bytes': (file['bytes'] as num).toInt(),
        },
      );
    } catch (e) {
      return UploadResult.failed(_uploadErrorText(e));
    }
  }

  /// 上传一张图片（内核 `fileUploads/uploadImage`，ArgsShape::kRequest）。
  ///
  /// args 形状：`{'request': {sessionId, name, mediaType, data}}`。
  /// 返回 `{'image': {attachmentId, mediaType, bytes, width, height, name?}}`；
  /// 发给 `session/prompt` 的 image 块用它整份做 `attachment` 引用。
  Future<UploadResult> uploadAttachmentImage(
    String name,
    List<int> bytes, {
    required String mediaType,
    String? sessionId,
  }) async {
    final String? sid = sessionId ?? _sessionId;
    if (sid == null || sid.isEmpty) {
      return const UploadResult.failed('会话未就绪');
    }
    try {
      final Map<String, dynamic> v = await rpc('fileUploads/uploadImage', {
        'request': <String, dynamic>{
          'sessionId': sid,
          'name': name,
          'mediaType': mediaType,
          'data': base64Encode(bytes),
        },
      });
      final Map<String, dynamic> image = asMap(v['image']);
      final String id = image['attachmentId'] as String? ?? '';
      if (id.isEmpty) return const UploadResult.failed('内核未返回附件 id');
      return UploadResult(
        ref: <String, dynamic>{
          'attachmentId': id,
          'mediaType': image['mediaType'] as String? ?? mediaType,
          if (image['bytes'] is num) 'bytes': (image['bytes'] as num).toInt(),
          if (image['width'] is num) 'width': (image['width'] as num).toInt(),
          if (image['height'] is num) 'height': (image['height'] as num).toInt(),
          if (image['name'] is String) 'name': image['name'],
        },
      );
    } catch (e) {
      return UploadResult.failed(_uploadErrorText(e));
    }
  }

  /// 上传失败的展示文案：内核错误多半是 `{code, message}` 字符串，取可读的那句。
  String _uploadErrorText(Object e) {
    final String raw = e.toString();
    if (e is DshRpcError) {
      // 内核的 `error.message` 已经可读；details 里可能有更具体的 `message`。
      final Map<String, dynamic> details = e.details ?? const <String, dynamic>{};
      final String detailMessage = details['message'] as String? ?? '';
      if (detailMessage.isNotEmpty) return detailMessage;
      if (e.message.isNotEmpty) return e.message;
    }
    return raw;
  }

  // ------------------------------------------------------------------ 发送

  /// 发一条用户输入。
  ///
  /// [attachments] 是**已上传成功**的附件引用（要发给 `session/prompt` 的
  /// image / file 块，见 [AttachmentBlock]），每项含 `type`（image/file）与
  /// `attachment`（内核上传回执里那份引用）。无附件时请求与以前**逐字节一致**
  /// （只有一条 text 块）；有附件时 text 为空也允许发（纯附件消息，内核已允许）。
  Future<String?> send(String text, {List<AttachmentBlock> attachments = const []}) async {
    // 用 sessionId getter 而不是 `_sessionId`：与 [uploadAttachmentFile] 一致，
    // 也让测试的假客户端能用覆写 getter 注入会话。
    final sid = sessionId;
    if (sid == null) return '会话未就绪';
    // 纯附件消息允许空正文；既没正文也没附件才算空。
    if (text.trim().isEmpty && attachments.isEmpty) return null;

    // 斜杠命令走 commands/execute，不直接发 prompt。
    // 原版也是这样：`/goal x` 由命令层解析，产出的 prompt 才进模型。
    // 纯附件消息不是命令（即便正文为空也不走命令层）。
    if (attachments.isEmpty && text.trimLeft().startsWith('/')) {
      return _runCommand(sid, text.trim());
    }

    // 本地回显：立刻上屏，不等往返。
    // 附件也要带上：否则纯图片/纯文件消息在服务端事件回来之前是一个**空白气泡**
    // （1.9.17 真机上用户先看到空白框，回放事件又曾被整条丢掉）。带的是同形的
    // `{type, attachment}` 块，聊天行据此直接用上传回执里的 attachmentId 取缩略图。
    _rows.add(
      ChatRow(
        id: 'local:${DateTime.now().microsecondsSinceEpoch}',
        kind: ChatRowKind.user,
        text: text,
        turnId: _turnKey,
        userAttachments: <Map<String, dynamic>>[
          for (final AttachmentBlock a in attachments) a.toJson(),
        ],
      ),
    );
    notifyListeners();

    try {
      await rpc('session/prompt', {
        'request': {
          'requestId': 'f${DateTime.now().microsecondsSinceEpoch}',
          'sessionId': sid,
          'mode': 'queue',
          'content': <Map<String, dynamic>>[
            if (text.isNotEmpty) {'type': 'text', 'text': text},
            // wire 上的 type 是字面量 `image` / `file`（枚举的名字不是 wire 值）。
            for (final AttachmentBlock a in attachments) a.toJson(),
          ],
        },
      });
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// 执行一条斜杠命令。
  ///
  /// 内核回 `{handled, message?, prompt?}`：
  ///   * `prompt` 非空 -> 把这段当用户输入发给模型；
  ///   * `message` 非空 -> 作为一条 notice 行上屏；
  ///   * `handled == false` -> 未知命令，当普通消息发出去（原版行为）。
  Future<String?> _runCommand(String sid, String line) async {
    try {
      final v = await rpc('commands/execute', {'sessionId': sid, 'line': line});
      final prompt = v['prompt'] as String? ?? '';
      final message = v['message'] as String? ?? '';
      final handled = v['handled'] == true;
      // `/目标 x` 不直接写存储，内核回一个目标文本，这里调 goals/create 落到
      // `goals.json`（与目标条同一写入路径）。
      final goalText = v['goal'] as String? ?? '';
      if (goalText.isNotEmpty) {
        final created = await mutateGoal(
          goal == null ? 'create' : 'edit',
          {'objective': goalText},
        );
        if (created != null) {
          // CAS 冲突的文案已经是完整的一句（见 mutateGoal），别再套
          // 「设置目标失败:」前缀，否则「已刷新为最新状态」读起来自相矛盾。
          final conflict = takeGoalConflict();
          _rows.add(ChatRow(
            id: 'n:${DateTime.now().microsecondsSinceEpoch}',
            kind: ChatRowKind.notice,
            text: conflict ? created : '设置目标失败: $created',
            turnId: _turnKey,
          ));
          notifyListeners();
        } else {
          _rows.add(ChatRow(
            id: 'n:${DateTime.now().microsecondsSinceEpoch}',
            kind: ChatRowKind.notice,
            text: '目标已设置: $goalText',
            turnId: _turnKey,
          ));
          notifyListeners();
        }
        return null;
      }
      if (prompt.isNotEmpty) {
        // 命令产出的 prompt 也要本地回显，否则用户看不到自己触发了什么。
        _rows.add(
          ChatRow(
            id: 'local:${DateTime.now().microsecondsSinceEpoch}',
            kind: ChatRowKind.user,
            text: line,
            turnId: _turnKey,
          ),
        );
        notifyListeners();
        await rpc('session/prompt', {
          'request': {
            'requestId': 'f${DateTime.now().microsecondsSinceEpoch}',
            'sessionId': sid,
            'mode': 'queue',
            'content': [
              {'type': 'text', 'text': prompt},
            ],
          },
        });
        return null;
      }
      if (message.isNotEmpty) {
        _rows.add(
          ChatRow(
            id: 'n:${DateTime.now().microsecondsSinceEpoch}',
            kind: ChatRowKind.notice,
            text: message,
            turnId: _turnKey,
          ),
        );
        notifyListeners();
        return null;
      }
      if (!handled) {
        // 未知命令按普通文本发送。
        return await send(line);
      }
      return null;
    } catch (e) {
      // 内核没实现该端点时（旧内核）退化成普通消息。
      return await send(line);
    }
  }

  /// 拉斜杠命令目录（供输入菜单用）。
  Future<List<SlashCommand>> loadCommands() async {
    try {
      final v = await rpc('commands/list', const {});
      final items = v['items'] as List? ?? const [];
      return items
          .map((e) => SlashCommand.fromJson(asMap(e)))
          .where((c) => c.name.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  // ------------------------------------------------------------- 目标 / 作业

  /// 当前会话的目标；没有目标时为 null。
  ///
  /// 原版 `ui-goal` 的 `GoalBar` 靠 `goals/get` 拿这个状态，`goals/*` 六个端点
  /// 覆盖创建/编辑/暂停/恢复/清除。内核已实现（`src/core/agent_ops.cc`）。
  Future<GoalInfo?> loadGoal() async {
    // 读 getter 而不是 _sessionId：单测可以像 visible_sessions_test.dart 那样
    // 覆写 sessionId 注入会话，不必为此在客户端上开一个改私有字段的测试洞。
    final sid = sessionId;
    if (sid == null) return null;
    try {
      final v = await rpc('goals/get', {'sessionId': sid});
      final g = v['goal'];
      final next = g is Map
          ? GoalInfo.fromJson(Map<String, dynamic>.from(g))
          : null;
      // 必须落到字段里：调用方（chat_page 的会话切换 / 轮末重拉）是
      // fire-and-forget，不看返回值；只 return 不存的话目标条永远不出现。
      _goal = next;
      notifyListeners();
      return next;
    } catch (_) {
      return null;
    }
  }

  /// 最近一次 goal 写入是否撞上 CAS 冲突（内核 `GOAL_STALE_REVISION`）。
  ///
  /// UI 读一次拿到提示后就该清掉，避免同一条提示反复弹。
  bool get goalConflictPending => _goalConflictPending;
  bool _goalConflictPending = false;

  /// 消费掉「刚撞过 CAS 冲突」这一次标记。
  bool takeGoalConflict() {
    final pending = _goalConflictPending;
    _goalConflictPending = false;
    return pending;
  }

  /// 创建/编辑/暂停/恢复/清除目标；成功返回 null，失败返回错误文本。
  ///
  /// **CAS 令牌**：除 `create` 外的每个写操作都自动带上
  /// `ref: {id, revision}`（原版 `GoalRef`，`dsh-goal/src/types.ts:19-25`）。
  /// 令牌取自最近一次 `goals/get`（[_goal]），因为原版客户端的令牌也来自
  /// 投影快照（`ui-goal/src/client/index.ts:90-95` 的 `refOf`），而不是另存
  /// 一份副本。
  ///
  /// 原版 `clear` 同样要 ref（`index.ts:434-449`：先 `expectCurrent` 再拼墓碑），
  /// 所以这里**不**给 clear 开例外。拿不到合法令牌（还没读到目标 / 老内核没回
  /// revision）时跳过 ref：内核侧 ref 可选，跳过等于退化成无校验，而不是发一个
  /// 必被拒的令牌。
  ///
  /// 撞上 `GOAL_STALE_REVISION` 时：重拉 `goals/get` 把界面刷成最新，
  /// 置位 [goalConflictPending]，并返回一句用户能懂的提示（不是内核原文）。
  Future<String?> mutateGoal(String op, Map<String, dynamic> request) async {
    final sid = sessionId;
    if (sid == null) return '会话未就绪';
    final ref = op == 'create' ? null : _goal?.ref;
    try {
      await rpc('goals/$op', {
        'request': {
          'sessionId': sid,
          // 拿不到合法令牌就不发这个键（内核 ref 可选，缺失=跳过 CAS）。
          'ref': ?ref,
          ...request,
        },
      });
      _goal = await loadGoal();
      notifyListeners();
      return null;
    } catch (e) {
      // 冲突时先把本地状态刷成服务端最新，再回提示：用户看到的目标条必须是
      // 真实状态，不能停在他以为的那个 revision 上。
      if (e is DshRpcError && e.isSubcode('GOAL_STALE_REVISION')) {
        _goalConflictPending = true;
        await loadGoal();
        notifyListeners();
        return '目标已被别处修改，已刷新为最新状态，请重试';
      }
      return e.toString();
    }
  }

  /// 标记目标完成（本内核 `goals/complete`，原版 Remote 端点
  /// `dsh-goal/src/index.ts:392-402`）。
  ///
  /// 原版允许的来源阶段是 active / paused / blocked，其它（含已 complete）
  /// 报 `GOAL_INVALID_TRANSITION`（`index.ts:394-401`）；内核逐条照抄
  /// （`dsh-core-cpp/src/core/agent_ops.cc:1456-1459`）。所以按钮不必自己先判阶段，
  /// 让端点拒就行 —— 但 UI 仍按 [GoalInfo.isComplete] 决定要不要画。
  Future<String?> completeGoal() => mutateGoal('complete', const <String, dynamic>{});

  /// 标记目标受阻（本内核 `goals/block`，**原版 wire 上无此端点**）。
  ///
  /// 原版 block 是进程内服务方法（`dsh-goal/src/index.ts:411-426` 无 @Remote），
  /// 由模型工具与轮次驱动直接调；本内核没有进程内服务层，把它开成 RPC 端点
  /// （`agent_ops.cc:1474-1539` 的注释写明这是有意的形状扩展）。
  ///
  /// wire 形状：`request.reason` 是 `{code, message}`，code 必须 lower-kebab-case
  /// 且 message 非空（原版 resolveBlockReason，`index.ts:218-233`；内核
  /// `agent_ops.cc:745-761`）。只允许 active -> blocked（`agent_ops.cc:1512-1514`）。
  ///
  /// [code] 的取值：原版实际出现的四个 code（round-limit / queue-failed /
  /// prompt-rejected / model-reported）都由模型或驱动产生，**没有「人手动标阻塞」
  /// 这一条**。这里用 `user-reported`（同样 lower-kebab-case，语义自明）。
  /// 这是本内核 UI 的扩展枚举值，不是原版既有 code —— 已经写在这里提醒未来不要
  /// 把它当成原版依据。
  Future<String?> blockGoal(String message, {String code = 'user-reported'}) =>
      mutateGoal('block', <String, dynamic>{
        'reason': <String, dynamic>{'code': code, 'message': message},
      });

  /// 作业列表（后台命令）。内核当前恒返回空表，等 shell.cc 接上。
  Future<List<JobInfo>> loadJobs() async {
    final sid = _sessionId;
    if (sid == null) return const [];
    try {
      final v = await rpc('job/list', {'sessionId': sid});
      final items = v['items'] as List? ?? const [];
      return items
          .map((e) => JobInfo.fromJson(asMap(e)))
          .where((j) => j.id.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  /// 同步跑一条 shell 命令（终端面板用）。
  ///
  /// 走内核的 `shell/run` 端点，不经过模型：早期版本为了先跑通把命令
  /// 包成 prompt 让模型代跑，结果命令进了对话历史、模型还可能改写它、
  /// 每条命令烧一次模型调用。内核现在有直连端点了，这处改回正道。
  Future<ShellRunResult?> runShell(String command, {String? cwd}) async {
    final sid = _sessionId;
    try {
      final v = await rpc('shell/run', {
        'sessionId': sid ?? '',
        'command': command,
        'cwd': ?cwd,
      });
      return ShellRunResult(
        stdout: v['stdout'] as String? ?? '',
        stderr: v['stderr'] as String? ?? '',
        exitCode: asInt(v['exitCode'], -1),
        timedOut: v['timedOut'] == true,
      );
    } catch (e) {
      return null;
    }
  }

  /// 后台启动一条命令（终端用）：`shell/start`。
  Future<String?> startShell(String command, {String? cwd}) async {
    try {
      final v = await rpc('shell/start', {
        'command': command,
        'cwd': ?cwd,
      });
      return v['jobId'] as String?;
    } catch (e) {
      return null;
    }
  }

  /// 轮询后台命令输出：`shell/poll`。
  Future<ShellRunResult?> pollShell(String jobId) async {
    try {
      final v = await rpc('shell/poll', {'jobId': jobId});
      return ShellRunResult(
        stdout: v['stdout'] as String? ?? '',
        stderr: v['stderr'] as String? ?? '',
        exitCode: asInt(v['exitCode'], -1),
        running: v['running'] == true,
      );
    } catch (e) {
      return null;
    }
  }

  /// 读文件原文（右侧栏文件预览用）。
  ///
  /// 不复用 `read` 工具：那个加行号且限 2000 行，预览要的是原文。
  Future<FileContent?> readFile(String path, {int? maxBytes}) async {
    try {
      final v = await rpc('fs/readFile', {
        'path': path,
        'maxBytes': ?maxBytes,
      });
      return FileContent(
        content: v['content'] as String? ?? '',
        size: asInt(v['size']),
        truncated: v['truncated'] == true,
        binary: v['binary'] == true,
      );
    } catch (e) {
      return null;
    }
  }

  /// 向上游拉取模型列表（设置页「从上游拉取」用）。
  ///
  /// 走内核的 `models/fetch`：它用系统 OpenSSL 建 TLS、发 GET {base}/v1/models。
  /// 手机端不能自己发请求——TLS 与 DNS 都是内核实现的，Dart 侧没有对等能力。
  /// @returns 模型 id 列表；失败返回 null 并带出错误文本。
  Future<List<String>?> fetchModels(
    String baseUrl, {
    String? apiKey,
    String protocol = 'openai-chat',
    /// false = baseUrl 已是**完整** API 基址（如生图端点 `…/quna-image/v1`）：
    /// 内核只追加 `/models`，不再补 `/v1`（否则会拼成 `/v1/v1/models`）。
    /// 默认 true，与普通模型页的旧行为逐字一致。
    bool appendV1 = true,
  }) async {
    try {
      final v = await rpc('models/fetch', {
        'baseUrl': baseUrl,
        'apiKey': ?apiKey,
        'protocol': protocol,
        'appendV1': appendV1,
      });
      final list = v['models'] as List? ?? const [];
      return list
          .map((e) => asMap(e)['id'])
          .whereType<String>()
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
    } catch (e) {
      fetchModelsError = e.toString();
      return null;
    }
  }

  /// 最近一次 [fetchModels] 的错误文本（UI 直接显示，不解析）。
  String? fetchModelsError;

  /// 写文件（配置文件编辑器用）。返回 null 表示成功。
  Future<String?> writeFile(String path, String content) async {
    try {
      await rpc('fs/writeFile', {'path': path, 'content': content});
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// 打开一个交互式 PTY 会话（终端面板用）。
  Future<String?> ptyOpen({String? cwd}) async {
    try {
      final v = await rpc('shell/ptyOpen', {'cwd': ?cwd});
      return v['ptyId'] as String?;
    } catch (e) {
      return null;
    }
  }

  /// 向 PTY 写按键。
  Future<String?> ptyWrite(String ptyId, String data) async {
    try {
      await rpc('shell/ptyWrite', {'ptyId': ptyId, 'data': data});
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// 读 PTY 输出（非阻塞）。
  Future<PtyReadResult?> ptyRead(String ptyId) async {
    try {
      final v = await rpc('shell/ptyRead', {'ptyId': ptyId});
      return PtyReadResult(
        data: v['data'] as String? ?? '',
        exited: v['exited'] == true,
        exitCode: asInt(v['exitCode'], -1),
      );
    } catch (e) {
      return null;
    }
  }

  /// 调整 PTY 窗口尺寸。
  Future<void> ptyResize(String ptyId, int cols, int rows) async {
    try {
      await rpc('shell/ptyResize', {
        'ptyId': ptyId,
        'cols': cols,
        'rows': rows,
      });
    } catch (_) {
      // 尺寸调整失败不影响输入输出。
    }
  }

  /// 关闭 PTY。
  Future<void> ptyClose(String ptyId) async {
    try {
      await rpc('shell/ptyClose', {'ptyId': ptyId});
    } catch (_) {
      // 关闭失败无副作用。
    }
  }

  /// 终止后台命令：`shell/kill`。
  Future<String?> killShell(String jobId) async {
    try {
      await rpc('shell/kill', {'jobId': jobId});
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// 杀掉一个作业。
  Future<String?> killJob(String id) async {
    try {
      await rpc('job/kill', {'id': id});
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// 最近一次读到的目标，供 UI 直接取。
  GoalInfo? get goal => _goal;
  GoalInfo? _goal;

  /// 取消当前轮次。
  Future<void> cancel() async {
    final sid = _sessionId;
    if (sid == null) return;
    try {
      await rpc('session/cancel', {
        'request': {'sessionId': sid},
      });
    } catch (_) {
      // 取消失败不阻塞 UI。
    }
  }

  @override
  void dispose() {
    _closed = true;
    // 先关两条推送流：slot 宿主的订阅会在它之后被取消。
    unawaited(_needsRender.close());
    unawaited(_dataChanged.close());
    // 自动续跑的退避定时器随连接一起停（原版 `mount.ts:72-77` 的 disposer）。
    _autoResumeRetry?.cancel();
    _autoResumeRetry = null;
    _ws?.close();
    _http?.close(force: true);
    super.dispose();
  }
}


/// 一次上传的结果（内核 `fileUploads/uploadFile|uploadImage` 的回执）。
///
/// [ref] 是内核返回的整份引用对象（file：`{attachmentId, name?, bytes}`；
/// image：`{attachmentId, mediaType, bytes, width, height, name?}`），原样作为
/// `session/prompt` 里 image/file 块的 `attachment` 字段发回内核 —— 与
/// [DshClient.loadAttachment] 取回的那份同形（内核只校验、不改写）。
class UploadResult {
  const UploadResult({required this.ref}) : error = null;
  const UploadResult.failed(this.error) : ref = null;

  final Map<String, dynamic>? ref;
  final String? error;

  bool get ok => ref != null;

  String get attachmentId => ref?['attachmentId'] as String? ?? '';

  /// 发给 `session/prompt` 的一个内容块（image 或 file）。
  AttachmentBlock? block(AttachmentBlockType type) {
    final Map<String, dynamic>? r = ref;
    if (r == null) return null;
    return AttachmentBlock(type: type, attachment: r);
  }
}

/// prompt 里的附件块类型（内核 `session/prompt` 的 content 项）。
enum AttachmentBlockType {
  /// `{type:'image', attachment: <uploadImage 回执>}`
  image,

  /// `{type:'file', attachment: <uploadFile 回执>}`
  file,
}

/// 一个可以直接塞进 `session/prompt` content 的附件块。
class AttachmentBlock {
  const AttachmentBlock({required this.type, required this.attachment});

  final AttachmentBlockType type;

  /// 内核上传回执里的引用（[UploadResult.ref]）。
  final Map<String, dynamic> attachment;

  /// wire 上的 `type` 字面量：`image` / `file`。
  String get wireType =>
      type == AttachmentBlockType.image ? 'image' : 'file';

  /// 回执里的展示名（file 回执可能没有 name 键）。
  String? get name => attachment['name'] as String?;

  int? get bytes => (attachment['bytes'] as num?)?.toInt();

  Map<String, dynamic> toJson() => <String, dynamic>{
        'type': wireType,
        'attachment': attachment,
      };
}

/// `session/search` 的结果：命中行 + 是否还有更多。
///
/// 对应内核 `SessionSearchValue`（`api/session-controller/src/types.ts:253-257`）：
/// `{items, hasMore}`，`items` 是 `{sessionId, snippet}` 命中片段，
/// 这里已按本地列表还原成 [SessionInfo]，抽屉直接当行渲染。
class SessionSearchResult {
  const SessionSearchResult({required this.items, required this.hasMore});

  final List<SessionInfo> items;
  final bool hasMore;
}

/// `bridge/import` 的结果：错误文本 + 真实事件数 + 电脑侧新会话 id。
///
/// 内核的返回形状（`dsh-core-cpp/src/core/engine.cc` 的 `Engine::BridgeImport`）：
/// - 成功：`{ok:true, sessionId:"<电脑侧新 id>", eventCount:N, localEventCount:M}`；
/// - 失败：**200 + ok:false（不抛）**，`error` 可能是 `{code,message}` 对象，
///   也可能是字符串（如 `"no-such-session"`），`code` 与 `error` 还可能同时出现。
///
/// 做成结果类而不是裸字符串，是因为界面上要显示**真实事件数**（「已搬到电脑
/// （N 条事件）」），N 只能从返回值里带回来。
class ImportResult {
  const ImportResult({
    this.error,
    this.eventCount = 0,
    this.desktopSessionId,
  });

  /// 失败原因；null 表示成功。
  final String? error;

  /// 电脑侧收到的事件条数；成功才有效。
  final int eventCount;

  /// 电脑侧的新会话 id；内核没给时为 null。
  final String? desktopSessionId;

  /// `ok == true` 即成功。
  bool get ok => error == null;

  /// 从 `bridge/import` 的 `result.value` 解析。
  ///
  /// error 取值顺序：`Map`（取 code+message，两者都空就 jsonEncode）→
  /// `String` 原样 → 退回 `message` → 兜底「搬到电脑失败」。
  factory ImportResult.fromValue(Map<String, dynamic> v) {
    if (v['ok'] == true) {
      return ImportResult(
        eventCount: asInt(v['eventCount']),
        desktopSessionId: v['sessionId'] as String?,
      );
    }
    final Object? raw = v['error'];
    String text;
    if (raw is Map) {
      final String code = raw['code']?.toString() ?? '';
      final String message = raw['message']?.toString() ?? '';
      if (code.isEmpty && message.isEmpty) {
        text = jsonEncode(raw);
      } else if (code.isEmpty) {
        text = message;
      } else if (message.isEmpty) {
        text = code;
      } else {
        text = '$code: $message';
      }
    } else if (raw is String && raw.isNotEmpty) {
      text = raw;
    } else {
      final String msg = v['message']?.toString() ?? '';
      text = msg.isEmpty ? '搬到电脑失败' : msg;
    }
    return ImportResult(error: text);
  }
}

/// 1.9.38：把 URL/文本里的 `token=` 值打码（日志只能看到 `token=***`）。
///
/// 用户实测 logcat 里出现过 `GET http://…/?token=<明文>`：配对 token 属凭据，
/// 任何能读 logcat 的人都能拿到。这里只做字符串级替换，不改请求本身。
/// @param text 待打日志的 URL 或异常文本；null/空原样返回。
/// @returns 把 `token=` 之后到下一个分隔符（`&`、`#`、空格、引号、`)`）的部分换成 `***`。
String redactToken(String text) {
  if (text.isEmpty) return text;
  const String key = 'token=';
  if (!text.contains(key)) return text;
  final StringBuffer out = StringBuffer();
  int i = 0;
  while (i < text.length) {
    final int at = text.indexOf(key, i);
    if (at < 0) {
      out.write(text.substring(i));
      break;
    }
    out.write(text.substring(i, at + key.length));
    int j = at + key.length;
    while (j < text.length) {
      final String ch = text[j];
      if (ch == '&' || ch == '#' || ch == ' ' || ch == '\'' || ch == '"' || ch == ')') break;
      j++;
    }
    out.write('***');
    i = j;
  }
  return out.toString();
}
