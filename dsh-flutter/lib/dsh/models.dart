import 'dart:convert';

import 'diff_hunk.dart';

/// 会话事件的最小模型。
///
/// 只保留渲染需要的字段；原始 JSON 留在 [raw]，需要时可以回看。
/// 字段语义与 `packages/api/session-controller/src/types.ts` 的
/// `SessionWireEvent` 一致：type / seq / time / data / ignorable。
class SessionEvent {
  const SessionEvent({
    required this.type,
    required this.seq,
    required this.time,
    required this.data,
    required this.raw,
    this.surfaceOp,
  });

  final String type;
  final int seq;
  final int time;
  final Map<String, dynamic> data;

  /// 事件在表面上的落位方式（原版 `dsh-session/src/types.ts:470-472` 的
  /// `SurfaceOp`）：字符串 `'append'`，或 `{op:'replace', startSeq, endSeq}`。
  /// 只有五种表面事件允许携带它（types.ts:454-455 的 SurfaceEvent）；
  /// 普通事件为 null（逻辑事件、日志记录）。
  final Object? surfaceOp;

  final Map<String, dynamic> raw;

  /// 从 `{type:'event', event:{...}}` 的意见信封里解析。
  factory SessionEvent.fromEnvelope(Map<String, dynamic> envelope) {
    final e = envelope['event'] as Map<String, dynamic>?;
    if (e == null) {
      throw const FormatException('event envelope without event');
    }
    return SessionEvent(
      type: (e['type'] as String?) ?? '',
      seq: (e['seq'] as num?)?.toInt() ?? -1,
      time: (e['time'] as num?)?.toInt() ?? 0,
      data: (e['data'] as Map<String, dynamic>?) ?? const {},
      surfaceOp: e['surfaceOp'],
      raw: e,
    );
  }

  /// 这条事件是否是「表面事件」（原版 `dsh-session/src/surface.ts:50-56`
  /// 的 SURFACE_EVENT_TYPES：system/developer/user/assistant 消息与 tool/result）。
  bool get isSurface => kSurfaceEventTypes.contains(type);

  /// 是否是**追加来源**的表面事件（原版 `dsh-session/src/surface.ts:89-93`
  /// isAppendSurfaceEvent：`surfaceOp === 'append'`）。
  ///
  /// 只有追加来源的事件才是人类可见对话的材料：替换副本（compaction 的概括）
  /// 是模型专用的，画进对话会抹掉用户已经看过的内容（surface.ts:81-88 的注释）。
  /// 旧内核不写 surfaceOp（notes/PHONE-DESKTOP-BRIDGE.md:107），缺省按 append 处理，
  /// 否则老内核的会话会整段不显示。
  bool get isAppendOrigin {
    final op = surfaceOp;
    if (op == null) return true;
    if (op is String) return op == 'append';
    if (op is Map) return op['op'] == 'append';
    return true;
  }
}

/// 聊天行的种类。与内核的 conversation node 分类对齐。
enum ChatRowKind {
  user,
  assistant,
  reasoning,
  toolCall,
  toolResult,
  notice,
  failure,

  /// 轮末的文件变更卡（`workspace/changes` 事件折叠而成）。
  changes,

  /// 上下文压缩标记 / 手动 /compact 的结果卡
  /// （原版 `CompactionItem` 与 `CompactionCommandCard`，都挂在 chat flow 里）。
  ///
  /// 原版是两个并行 node key（`compaction` 与 `manual-compaction`，
  /// 见 register-node-renderers.ts:76-79），手机上同一行高、同一条 flow gap，
  /// 合成一个行类型即可；具体画谁由 `CompactionCardView` 按数据分支决定。
  compaction,

  /// 系统提示变更 / 上下文注入行
  /// （原版 `SystemPromptRow` 与 `ContextInjectionRow`，
  /// 由 `system/message`、`developer/message` 事件折叠而成）。
  context,

  /// 整轮过程控件（原版 `turn-process` 节点，`conversation-nodes/turn-process.ts`）。
  ///
  /// 它是该轮**过程组的组头**：紧贴该轮首个过程证据之前（`controlAnchorSeq` +
  /// `CHAT_SYNTHETIC_SEQ_OFFSETS.processControl = -0.1`），不是列表末尾。
  /// 文案「已完成 / 已完成，用时 N / 处理失败 / 已停止」（`TurnProcessNodeView.tsx:26-33`）。
  turnProcess,

  /// 一个过程组（原版 `ProcessGroupData`，`contract/process-groups.ts:19-24`）。
  ///
  /// 组头是 [StepProcessRow] 的完成摘要态（「已读取文件并搜索代码」），
  /// 组体是其成员行。`closed` 表示这段过程已结束，不代表 UI 开合。
  processGroup,

  /// 未被任何渲染器认领的 append-surface 事件（原版 `unknown` 节点）。
  ///
  /// 原版 `conversation-nodes/fallback.ts:15-33`：注册顺序最后的兜底定义，
  /// 只要事件是 append-surface 且没人认领，就出这个节点；渲染成一张 JSON 卡
  /// （`chat/MessageItem.tsx:398-410` 的 `UnknownNodeView`，标题
  /// `t('message.unknownSurface', {type})`，正文是事件 data 的 JSON）。
  /// 数据装在 [ChatRow.unknownSurface]；没有它时这类事件在界面上静默消失。
  unknownSurface,
}

/// 一条聊天行。
///
/// [id] 是稳定业务键：RecyclerView/ListView 的 diff、动画、滚动定位都靠它。
/// 与原生版 `ChatNode.key` 的语义一致，跨更新不变。
class ChatRow {
  ChatRow({
    required this.id,
    required this.kind,
    this.text = '',
    this.reasoning = '',
    this.toolName,
    this.toolArgs,
    this.toolResult,
    this.diffs,
    this.running = false,
    this.failed = false,
    this.turnId = '',
    this.timeMs,
    this.compaction,
    this.contextUpdate = false,
    this.notice,
    this.interrupted = false,
    this.unknownBlocks = const <Map<String, dynamic>>[],
    this.toolContent,
    this.toolMeta,
    this.toolErrorCode,
    this.userExtraBlocks = const <Map<String, dynamic>>[],
    this.userAttachments = const <Map<String, dynamic>>[],
    this.unknownSurface,
  });

  final String id;
  final ChatRowKind kind;
  String text;
  String reasoning;
  String? toolName;
  String? toolArgs;

  /// 工具输出（原版工具行展开后的结果块）。
  String? toolResult;

  /// 写入类工具的结构化 diff（原版 diff 卡的数据源）。
  List<DiffHunk>? diffs;
  bool running;
  bool failed;
  final String turnId;

  /// 消息时间（epoch ms）；用于消息动作行的时间戳。
  final int? timeMs;

  /// 压缩卡数据（[ChatRowKind.compaction] 行专用，来自 `foldCompactionCards`）。
  ///
  /// 用 Object? 而不是具体类型，是为了不让 dsh 数据层依赖 ui 层的 widget 模型
  /// （models.dart 是纯数据层，compaction_card.dart 是渲染层）。
  /// 调用方传 `CompactionCardData?`，chat_row.dart 侧再转成该类型。
  final Object? compaction;

  /// [ChatRowKind.context] 行是否是「系统提示词更新」（`update: true`）而不是首次
  /// 注入。原版 `SystemPromptRow` 的 `update` prop 就是这个语义
  /// （SystemPromptRow.tsx:25-43：更新态用不同图标与文案）。
  final bool contextUpdate;

  /// 轮末失败的分类结果（[ChatRowKind.failure] 行专用）。
  ///
  /// 同样用 Object? 保持数据层不依赖渲染层：chat_row.dart 侧转回 `TurnNotice`。
  /// 原版 `TurnErrorNode` / `TurnMaxTokensNode` 带 code 与 maxTokens 两档
  /// （records.ts:115-160），只有 text 装不下。
  final Object? notice;

  /// 是否是「被中止的轮次留下的半截回复」。
  ///
  /// 原版语义：`AssistantMessageNode.interrupted` 是这个消息节点的字段
  /// （`dsh-client-ui-conversation/src/client/contract/records.ts:83-86` 的
  /// 「Prefix of an aborted turn, rendered with a 已停止 marker」），渲染层据此在
  /// 正文末尾补一个「已停止」标签（`chat/AssistantMarkdown.tsx:152-154` 的
  /// `.stopped`，文案 `message.stopped`，`locale.ts:172` = 已停止）。
  ///
  /// 数据来源是 `assistant/message` 事件的 **data 根** `interrupted: true`
  /// （`dsh-agent-loop/src/agent.ts:509-531` 在 append 时写 data.interrupted；
  /// 本内核同位置：`dsh-core-cpp/src/loop/agent_loop.cc:1416`）。
  /// [messageForType] 只取 `data.message`，所以这个标记必须由**折叠事件**
  /// 的调用方从 data 根读出来再落到行上。
  final bool interrupted;

  /// 本版本不认识的内容块（原版 `AssistantBlock` 的 `{kind:'other'; block}`
  /// 一支，`dsh-client-ui-conversation/src/client/contract/records.ts:34-39`，
  /// 由 `conversation-nodes/event-projection.ts:114-121` 的 default 分支产生）。
  ///
  /// 渲染层按原版画 JSON 兜底：`ui-chat/src/client/chat/AssistantMarkdown.tsx:137-145` 的
  /// `JsonBlock`，标题 `message.unknownBlock`（`locale.ts:163` = 未知内容块）。
  /// 只装 [messageUnknownBlocks] 挑出来的块；空表表示这条消息没有未知块。
  final List<Map<String, dynamic>> unknownBlocks;

  /// 工具结果的**内容块**（原版 `ToolResultNode.content`，
  /// `dsh-client-ui-conversation/src/client/contract/records.ts:179`）。
  ///
  /// 与 [toolResult] 的区别：后者是被折成一段文本的展示体（含 Shell 退出码
  /// 尾巴），只够普通工具行用；而原版卡片模型读的是**结构化块**
  /// （`ui-tool/src/client/tool/models/image-card-model.ts:213-217` 的
  /// `block.content`：image 块的 attachment 引用、text 块原文）。
  /// 图片卡/文件卡要靠它才能拿到附件 id，文本里没有这个事实。
  ///
  /// null 表示「没有内容块」（形状不对 / 工具行还没结果），与原版
  /// 「content 缺席」同义。
  final List<Object?>? toolContent;

  /// 工具私有展示载荷（原版 `ToolResultNode.meta`，records.ts:182；
  /// 事件来源 `dsh-client-ui-chat/src/client/conversation-nodes/tool.ts:115`
  /// 的 `meta: match.event.data.meta`）。
  ///
  /// 原版 `dsh-session/src/types.ts:370-393`：`meta` 挂在 **tool/result 事件的
  /// data 根**上对内核不透明（生产者自己的形状），例如 `read_image` 的
  /// `{path}`（image-card-model.ts:44-46 的 ImageMeta）。图片卡用它取展示路径。
  /// null 表示该结果没带 meta（嵌套调用、老日志、非写入类工具）。
  final Map<String, dynamic>? toolMeta;

  /// 工具失败的稳定错误码（原版 `ToolResultNode.error?.code`，
  /// records.ts:181 的 `error?: { name; code; reason? }`；事件来源
  /// `dsh-session/src/types.ts:391`）。
  ///
  /// 手机内核把三元组放在 **data.error**（`dsh-core-cpp/src/loop/agent_loop.cc:570-576`），
  /// 桌面内核在旧路径上还可能写 `data.message.error`；两处都读，读不到就是 null。
  /// 只做展示补充，不改变 [failed] 的既有判定（那仍以 isError 为准）。
  final String? toolErrorCode;

  /// 用户消息里的**附加内容块**（原版 `MessageItem.tsx:208-213` 的
  /// `extraBlocks: parts.rest`，由 `MessageItem.tsx:20-40` 的 `contentParts`
  /// 分出：text 进正文、image/file 带 attachment 的进附件，**其余一律进 rest**）。
  ///
  /// 渲染在用户气泡里，每块一张 JSON 卡（原版 `UserContent.tsx:47-52` 的
  /// `<JsonBlock label={t('message.extraBlock')}>`，中文 `locale.ts:130` =
  /// 附加内容块）。旧实现只存折好的正文 [text]，非 text 块在折叠时被丢掉，
  /// 于是这条渲染分支恒空。
  ///
  /// 空表 = 该消息没有附加块（原版 `extraBlocks.length > 0` 才画）；
  /// 不编造块。拆块口径见 [userExtraBlocksOf]。
  final List<Map<String, dynamic>> userExtraBlocks;

  /// 用户消息里的 image / file 块（原版 `UserContentParts.attachments`，
  /// `MessageItem.tsx:20-40` 的 contentParts 第二路；拆分口径见
  /// `dsh/user_content.dart:44-77` 的 `splitUserContent`）。
  ///
  /// 每项形如 `{type:'image'|'file', attachment:{attachmentId, mediaType?, bytes?, …}}`，
  /// 渲染层按 type 画缩略图或文件名行。空表 = 只有正文。
  final List<Map<String, dynamic>> userAttachments;

  /// 未知 surface 事件的载荷（[ChatRowKind.unknownSurface] 行专用，原版
  /// `UnknownSurfaceNode`，`records.ts:216-223`：seq / time / type / data）。
  ///
  /// 用 Object? 保持数据层不依赖渲染层：调用方传 `UnknownSurface?`（来自
  /// `unknown_surface.dart`），chat_row.dart 侧再转回 `UnknownSurfaceCard`。
  /// null 表示没有载荷（非该行类型或数据缺失），此时渲染层不画。
  final Object? unknownSurface;

  /// 不可变拷贝：diff 需要新旧对象比较，直接改引用会让对比失效。
  ChatRow copyWith({
    String? text,
    String? reasoning,
    bool? running,
    bool? failed,
    String? toolArgs,
    String? toolResult,
    List<DiffHunk>? diffs,
    List<Object?>? toolContent,
    Map<String, dynamic>? toolMeta,
    String? toolErrorCode,
    List<Map<String, dynamic>>? userExtraBlocks,
    List<Map<String, dynamic>>? userAttachments,
    Object? unknownSurface,
  }) {
    return ChatRow(
      id: id,
      kind: kind,
      text: text ?? this.text,
      reasoning: reasoning ?? this.reasoning,
      toolName: toolName,
      toolArgs: toolArgs ?? this.toolArgs,
      toolResult: toolResult ?? this.toolResult,
      diffs: diffs ?? this.diffs,
      compaction: compaction,
      contextUpdate: contextUpdate,
      notice: notice,
      interrupted: interrupted,
      unknownBlocks: unknownBlocks,
      toolContent: toolContent ?? this.toolContent,
      toolMeta: toolMeta ?? this.toolMeta,
      toolErrorCode: toolErrorCode ?? this.toolErrorCode,
      userExtraBlocks: userExtraBlocks ?? this.userExtraBlocks,
      userAttachments: userAttachments ?? this.userAttachments,
      unknownSurface: unknownSurface ?? this.unknownSurface,
      running: running ?? this.running,
      failed: failed ?? this.failed,
      turnId: turnId,
      timeMs: timeMs,
    );
  }
}

/// 五种「表面事件」类型（原版 `dsh-session/src/surface.ts:50-56` 的
/// SURFACE_EVENT_TYPES，与 types.ts:447-452 的 SurfaceEventType 同集）。
///
/// 只有这几种事件产生模型可见消息；也只有它们允许带 surfaceOp（types.ts:441-445）。
const Set<String> kSurfaceEventTypes = <String>{
  'system/message',
  'developer/message',
  'user/message',
  'assistant/message',
  'tool/result',
};

/// 从一条事件里取出它承载的 message 本体。
///
/// 逐字对照原版 `dsh-session/src/surface.ts:120-152` 的 deriveEventMessage：
///   * user/message → event.data **本体**（role/content/source/id 平铺在 data 根，
///     见 dsh-agent-loop/lib/index.js:867-879 与 surface.ts:132-134）；
///   * system/message / developer/message / assistant/message → event.data.message；
///     content 为空时返回 null（surface.ts:138-143：空 assistant 事件只承载
///     max-tokens 的 usage，不得注入无内容的一轮）；
///   * tool/result → event.data.message（surface.ts:144-146）。
///
/// 同时兼容旧内核形状：user/message 的 data 里包了一层 message
/// （notes/PHONE-DESKTOP-BRIDGE.md:104 记录的差异就是这么写的）。
/// 判定顺序：data 自身带 role/content 就当本体，否则回落到 data.message。
Map<String, dynamic>? eventMessage(SessionEvent event) =>
    messageForType(event.type, event.data);

/// 同 [eventMessage]，但只给类型与 data（供没有 SessionEvent 的调用方使用）。
Map<String, dynamic>? messageForType(String type, Map<String, dynamic> data) {
  if (data.isEmpty) return null;
  if (type == 'user/message') {
    // surface.ts:132-134：user/message **无条件**返回 event.data 本体，
    // 不检查 content 是否为空（普通 prompt 与注入的上下文都保留生产者给的
    // 包装，见 surface.ts:130-131 的注释）。
    if (data['role'] is String ||
        data['content'] is List ||
        data['content'] is String) {
      return data; // 原版形状：data 就是 message 本体
    }
    final wrapped = data['message'];
    if (wrapped is! Map<String, dynamic>) return null;
    // 旧内核形状：message 里只有 role/content，source 留在 data 根
    // （dsh-core-cpp/src/core/endpoints.cc:407-417）。补回去，
    // 让调用方只认 message 里的 source 也能拿到生产者的 kind。
    if (wrapped['source'] == null && data['source'] != null) {
      return <String, dynamic>{...wrapped, 'source': data['source']};
    }
    return wrapped; // 旧内核形状
  }
  final message = data['message'];
  if (message is! Map<String, dynamic>) return null;
  // surface.ts:138-143：system/developer/assistant 的 content 为空时不产生消息
  // （空 assistant 事件只承载 max-tokens 的 usage）；tool/result 不看 content
  // （surface.ts:144-146 直接返回 data.message）。
  if (type != 'tool/result' &&
      (message['content'] is! List || (message['content'] as List).isEmpty)) {
    return null;
  }
  return message;
}

/// 拆分 message 内容：思考块与正文块分开返回。
///
/// 块类型对照原版 `dsh-llm/src/types.ts:68-119`：
///   text 块、reasoning 块、tool-call 块（id/name/arguments，**没有 text 字段**）、
///   image/file 附件块、tool-addition/tool-removal 开发块。
///
/// 所以这里只认 text 与 reasoning 两种块：reasoning 归思考、text 归正文，
/// 其余一律不进正文——尤其 tool-call 块不是正文
/// （原版 client-ui-chat/.../event-projection.ts:114-121 把它映射成独立的
/// tool-call 块，AssistantMarkdown.tsx:134-136 明写「由工具行渲染」）。
/// 旧实现按「带 text 就拼进正文」取，任何未来的带 text 块都会污染正文。
(String reasoning, String text) messageParts(Map<String, dynamic>? message) {
  if (message == null) return ('', '');
  final content = message['content'];
  if (content is String) return ('', content);
  if (content is! List) return ('', '');
  final rs = StringBuffer();
  final tx = StringBuffer();
  for (final block in content) {
    if (block is! Map) continue;
    final t = block['text'];
    if (t is! String) continue;
    final kind = block['type'];
    if (kind == 'reasoning') {
      rs.write(t);
    } else if (kind == 'text') {
      tx.write(t);
    }
    // tool-call / image / file / tool-addition / tool-removal / 未知块：不进正文。
  }
  return (rs.toString(), tx.toString());
}

/// message 里的工具调用块（原版 `dsh-llm/src/types.ts:111-119` ToolCallBlock）。
///
/// 一轮里每个 step 的 assistant/message 都带着该 step 的 tool-call 块
/// （dsh-agent-loop/lib/index.js:954-971：content 来自 live.blocks()，之后
/// content.filter(block => block.type === tool-call) 才派发工具）。
/// 聊天里的工具行仍由 tool/call 事件建立；这里只用于去重与诊断。
List<Map<String, dynamic>> messageToolCalls(Map<String, dynamic>? message) {
  final content = message?['content'];
  if (content is! List) return const [];
  final out = <Map<String, dynamic>>[];
  for (final block in content) {
    if (block is Map && block['type'] == 'tool-call') {
      out.add(Map<String, dynamic>.from(block));
    }
  }
  return out;
}

/// 原版 `ContentBlockMap` 认识的全部块类型
/// （`dsh-llm/src/types.ts:144-152`：text/reasoning/image/file/tool-call/
/// tool-addition/tool-removal）。这张表是**已知集**，不在其中的就是原版
/// `toAssistantBlock` 走 default 那支的「未知块」
/// （`conversation-nodes/event-projection.ts:114-121`）。
///
/// 这里用 Set 而不是枚举：块类型是**合并可扩展**的字符串标签
/// （types.ts:139-143 的注释：新块由插件往 ContentBlockMap 里加），
/// 用枚举会在未知类型上直接抛错，而不是走兜底。
const Set<String> kKnownContentBlockTypes = <String>{
  'text',
  'reasoning',
  'image',
  'file',
  'tool-call',
  'tool-addition',
  'tool-removal',
};

/// 挑出 message 里本版本不认识的内容块（原版 `AssistantBlock` 的
/// `{kind:'other'; block}` 那一支，`records.ts:34-39`）。
///
/// 原版对未知块画 JSON 兜底而不是丢掉（`ui-chat/src/client/chat/AssistantMarkdown.tsx:137-145`
/// 的 default 分支 → `JsonBlock`，标题 `message.unknownBlock`）。丢掉会让用户
/// 看到「模型明明发了内容，界面上什么都没有」，所以这里把原文交出去。
///
/// 只返回 `{type:…, …}` 的映射块：content 是字符串时没有块结构，
/// 无法判断「未知」，按已知文本块处理。
List<Map<String, dynamic>> messageUnknownBlocks(Map<String, dynamic>? message) {
  final content = message?['content'];
  if (content is! List) return const <Map<String, dynamic>>[];
  final out = <Map<String, dynamic>>[];
  for (final block in content) {
    if (block is! Map) continue;
    final kind = block['type'];
    if (kind is String && kKnownContentBlockTypes.contains(kind)) continue;
    out.add(Map<String, dynamic>.from(block));
  }
  return out;
}

/// 只取正文纯文本（用户消息用；顺带兼容 content 为字符串的形态）。
String messageText(Map<String, dynamic>? message) => messageParts(message).$2;

/// 用户消息里的附加内容块（原版 `MessageItem.tsx:20-40` 的 `contentParts` 的
/// `rest` 一路；组装点 `MessageItem.tsx:207-213` 的 `extraBlocks: parts.rest`）。
///
/// 为什么单独取一份、不动 [messageText]：那个函数同时服务于**所有**消息类型
/// （user / assistant / tool），它只认 text 块是既定的「正文」定义；附加块是
/// 用户气泡独有的展示需求，另起一个只给用户行用的取数函数才不会牵连别的形状。
///
/// 判定逐条照 `MessageItem.tsx:30-37`：
///   * `type == 'text' && text is String` -> 进正文，**不算**附加块；
///   * `type == 'image' && attachment !== undefined` -> 进附件，不算附加块；
///   * `type == 'file' && attachment !== undefined` -> 进附件，不算附加块；
///   * 其余一律进 rest（包括非对象块、缺 attachment 的 image/file、
///     reasoning/未知类型块）。
///
/// content 是字符串（旧内核形态）时没有块结构，按「没有附加块」返回空表 ——
/// 原版 `contentParts` 只处理块数组，字符串形态在原版不存在，不猜。
/// 空表 = 没有附加块（原版 `extraBlocks.length > 0` 才画）。
List<Map<String, dynamic>> userExtraBlocksOf(Map<String, dynamic>? message) {
  final Object? content = message?['content'];
  if (content is! List) return const <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> rest = <Map<String, dynamic>>[];
  for (final Object? block in content) {
    if (block is! Map) {
      // 原版 `rest.push(block)`：非对象块也原样收下（画成 JSON 兜底）。
      rest.add(<String, dynamic>{'data': block});
      continue;
    }
    final Object? type = block['type'];
    if (type == 'text' && block['text'] is String) continue;
    if (type == 'image' && block['attachment'] != null) continue;
    if (type == 'file' && block['attachment'] != null) continue;
    rest.add(Map<String, dynamic>.from(block));
  }
  return rest;
}

/// 把一条 assistant-stream 的 chunk 转成（文本, 是否思考）。
///
/// 内核实际形态（实测抓帧）：
///   {type:'block-start', index, blockType:'text'|'reasoning'}
///   {type:'text-delta', index, text}          <- 正文增量
///   {type:'reasoning-delta', index, text}     <- 思考增量
///   {type:'block-stop'} / {type:'finish'} / {type:'usage'}  <- 无文本
(String text, bool isReasoning) chunkText(Map<String, dynamic> chunk) {
  final type = chunk['type'] as String? ?? '';
  if (type == 'text-delta') return ((chunk['text'] as String?) ?? '', false);
  if (type == 'reasoning-delta') return ((chunk['text'] as String?) ?? '', true);
  // baseline 快照里的 stream 是已累积的完整块，不是增量：
  //   {type:'text', text} / {type:'reasoning', text}
  if (type == 'text') return ((chunk['text'] as String?) ?? '', false);
  if (type == 'reasoning') return ((chunk['text'] as String?) ?? '', true);
  return ('', false);
}

/// 从 tool/result 事件 data 里取工具结果的**内容块**（原版 `ToolResultNode.content`）。
///
/// 形状依据 `dsh-client-ui-chat/src/client/conversation-nodes/tool.ts:100-118`
/// 的 rootResult：`content: message.content` —— 也就是 **data.message.content**
/// （`dsh-session/src/types.ts:386` 的 ToolResultMessage）。原版卡模型
/// （`ui-tool/src/client/tool/models/image-card-model.ts:213-217`）读的正是这个
/// 结构化的块列表；`image` 块的 `attachment`（attachmentId/mediaType/bytes/
/// width/height）只在块里，不在折成文本的 `toolResult` 里。
///
/// 兼容两种形状：content 是列表（原版）；旧内核可能把 content 序列化成字符串，
/// 解得出列表就用，解不出就当没有。返回 null 表示没有可用内容块。
List<Object?>? toolResultContent(Map<String, dynamic> data) {
  final message = data['message'];
  if (message is! Map) return null;
  final Object? content = message['content'];
  if (content is List) return List<Object?>.from(content);
  if (content is String && content.trim().isNotEmpty) {
    try {
      final Object? decoded = jsonDecode(content);
      if (decoded is List) return List<Object?>.from(decoded);
    } catch (_) {
      return null;
    }
  }
  return null;
}

/// 从 tool/result 事件 data 里取工具私有展示载荷（原版 `ToolResultNode.meta`）。
///
/// 原版取法逐字照抄 `conversation-nodes/tool.ts:115`：`meta: match.event.data.meta`
/// —— 在 **data 根**，不在 data.result 里。依据 `dsh-session/src/types.ts:370-393`：
/// `tool/result` 事件的 `meta` 是「对内核不透明、生产者自有形状」的展示载荷，
/// 例如 `dsh-tool-fs` 的 diff、`read_image` 的 `{path}`（image-card-model.ts:44-46）。
///
/// **不回落** data.result.meta：那是本内核信封自造的形状
/// （`dsh-core-cpp/src/core/engine.cc` 的工具信封 {ok,text,meta}），
/// 它装的是 meta.diffs / meta.exitCode 这类**渲染标记**，
/// 与宿主展示载荷不是同一个事实；混读会让图片卡拿到错误的 path。
///
/// 返回 null 表示该事件没带 meta（类型不对也算没有）。
Map<String, dynamic>? toolResultMeta(Map<String, dynamic> data) {
  final Object? meta = data['meta'];
  if (meta is Map<String, dynamic>) return meta;
  if (meta is Map) return Map<String, dynamic>.from(meta);
  return null;
}

/// 从 tool/result 事件 data 里取失败的稳定码（原版 `ToolResultNode.error?.code`）。
///
/// 原版形状 `dsh-session/src/types.ts:387-391`：`error?: { name, code, reason? }`，
/// 且只在 message.isError 为真时允许出现。本客户端三条路都读：
///   * `data.error` —— 手机内核（`dsh-core-cpp/src/loop/agent_loop.cc:570-576`）；
///   * `data.message.error` —— 桌面内核/旧日志可能把它放在消息本体里；
///   * `data.message.source.error` —— 部分工具把失败身份挂在 source 上。
/// 读不到（或 code 不是字符串）就是 null：原版 code 可选，没有就不展示。
String? toolResultErrorCode(Map<String, dynamic> data) {
  String? pick(Object? err) {
    if (err is! Map) return null;
    final Object? code = err['code'];
    return code is String && code.isNotEmpty ? code : null;
  }

  final String? direct = pick(data['error']);
  if (direct != null) return direct;
  final Object? message = data['message'];
  if (message is! Map) return null;
  final String? inMessage = pick(message['error']);
  if (inMessage != null) return inMessage;
  return pick(message['source'] is Map ? (message['source'] as Map)['error'] : null);
}

/// provider 自带的一枚模型标签（原版 `LlmModelBadge`，
/// `dsh-llm/src/types.ts:360-366`）。
///
/// `text` 是「一段字面文案」或「按语言 id 分组的译文（必须含 en）」
/// （`types.ts:362-363` 的 `LocalizedText`）。原版由
/// `dsh-client-locale/src/client/index.ts:215-221` 的 `resolveText` 按当前
/// 语言的回落链取值：字面串原样返回，字典按语言取、缺则回落到 `en`。
///
/// 这里保留 `Object` 而不是先解析成 String：语言在运行期可切换
/// （设置页「语言」那一行写 `language.locale`），解析必须留在渲染时。
class ModelBadge {
  const ModelBadge({required this.text, this.tone = 'neutral'});

  /// 字面串（`String`）或「语言 id → 译文」的 `Map`。
  final Object text;

  /// 强调度：`neutral` / `info` / `success` / `warning`
  /// （`types.ts:354-358`）；原版对**不认识的值回落 `neutral`**
  /// （`dsh-llm-deepseek/src/listing.ts:168`）。
  final String tone;

  /// 原版 `resolveText` 的等价物：字面串原样返回，字典按 [locale]
  /// 取；缺该语言时回落到 `en`，`en` 也缺则返回空串（原版就那么写的）。
  String resolveText({String locale = 'zh'}) {
    final Object value = text;
    if (value is String) return value;
    if (value is Map) {
      final Object? localized = value[locale];
      if (localized is String && localized.isNotEmpty) return localized;
      final Object? en = value['en'];
      if (en is String) return en;
    }
    return '';
  }

  /// 从目录条目里读一枚 badge。
  ///
  /// 形状来自 `dsh-llm-deepseek/src/listing.ts:150-170` 的 `badgeOf`：
  /// `{text, tone}`，`text` 为字面串或语言字典。任何缺失/非法都读成 null ——
  /// 原版对非法 badge 的处理就是「这一条不显示 badge」，不影响模型本身。
  static ModelBadge? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? text = raw['text'];
    if (text is String) {
      if (text.trim().isEmpty) return null;
      return ModelBadge(text: text.trim(), tone: _toneOf(raw['tone']));
    }
    if (text is Map) {
      // 字典必须含 en（listing.ts:137-140：缺 en 判非法）。
      if (text['en'] is! String) return null;
      return ModelBadge(
        text: Map<String, String>.from(text),
        tone: _toneOf(raw['tone']),
      );
    }
    return null;
  }

  /// 认不出的 tone 一律 `neutral`（`listing.ts:167-168` 的同一支）。
  static String _toneOf(Object? raw) {
    return raw is String && const <String>{'neutral', 'info', 'success', 'warning'}.contains(raw)
        ? raw
        : 'neutral';
  }

  @override
  String toString() => 'ModelBadge($tone)';
}

/// 模型目录里读不到的 provider（rc2 `ModelCatalog.failures[]`，
/// api/settings-controller/src/types.ts:72-77 的 ModelCatalogFailure）。
///
/// 原版对每个 provider 的 `listModels` 单独 try/catch，失败只进这张表，
/// 其余 provider 的分组照常可用；客户端据此在模型菜单里标出「读不到」。
class ModelCatalogProviderFailure {
  const ModelCatalogProviderFailure({
    required this.id,
    required this.name,
    this.message = '',
  });

  final String id;
  final String name;

  /// Host 侧给的诊断（原版是 error.message 原文）；空串表示内核没给原因。
  final String message;

  factory ModelCatalogProviderFailure.fromJson(Map<String, dynamic> json) =>
      ModelCatalogProviderFailure(
        id: (json['id'] as String?) ?? '',
        name: (json['name'] as String?) ?? (json['id'] as String?) ?? '',
        message: (json['message'] as String?) ?? '',
      );

  @override
  String toString() => 'ModelCatalogProviderFailure($id)';
}

/// 模型目录里的一条（内核 `models/catalog` 的 items[]；兼容别名
/// `session/modelCatalog` 给的是同一份形状）。
///
/// 兼容性约定：内核给的是「id/name 老字段 + 能力新字段」的并集，这里把
/// 新字段都设了缺省值，老内核（只回 id/name）也能解析成一条纯文本模型。
class ModelOption {
  const ModelOption({
    required this.id,
    required this.name,
    this.provider = '',
    this.providerName = '',
    this.contextWindow = 0,
    this.maxOutput = 0,
    this.inputTypes = const ['text'],
    this.reasoning = 'none',
    this.reasoningLevels = const <String>[],
    this.badge,
  });

  final String id;
  final String name;

  /// 所属 provider id（内核 `models.providers[*].id`）。
  final String provider;

  /// provider 的显示名；空则回落到 [provider]。
  final String providerName;

  final int contextWindow;
  final int maxOutput;
  final List<String> inputTypes;

  /// **能力上限**（旧字段，单个字符串），不是当前选择。
  ///
  /// 1.9.44 起模型可以**手动勾选多个**档位，那份集合在新字段 [reasoningLevels]；
  /// 本字段保留作兼容与「上限」语义（用户没配新字段时仍按它裁剪）。
  final String reasoning;

  /// 该模型允许选择的推理等级集合（升序，元素取自 [kAllReasoningLevels]）。
  ///
  /// 空 = 老内核/老数据，调用方回落到 [reasoning] 上限推导。
  final List<String> reasoningLevels;

  /// provider 自带的标签（原版 `ModelCatalogModel.badge`，
  /// `dsh-api-session-controller/src/types.ts:116-117`）。
  ///
  /// 没声明就是 null —— 原版同样「无 badge 不画」
  /// （`ModelSelect.tsx:416-421` 的 `model.badge === undefined ? model.name : …`），
  /// 绝不编一个默认标签出来。
  final ModelBadge? badge;

  factory ModelOption.fromJson(Map<String, dynamic> json) {
    final id = (json['id'] as String?) ?? '';
    final name = (json['name'] as String?) ?? id;
    final provider = (json['provider'] as String?) ?? '';
    final providerName = (json['providerName'] as String?) ?? '';
    final types = json['inputTypes'];
    return ModelOption(
      id: id,
      name: name.isEmpty ? id : name,
      provider: provider,
      providerName: providerName.isEmpty ? provider : providerName,
      contextWindow: asInt(json['contextWindow']),
      maxOutput: asInt(json['maxOutput']),
      inputTypes: types is List
          ? types.whereType<String>().toList(growable: false)
          : const ['text'],
      reasoning: (json['reasoning'] as String?) ?? 'none',
      reasoningLevels: reasoningLevelsFromJson(json['reasoning_levels']),
      badge: ModelBadge.fromJson(json['badge']),
    );
  }

  /// 菜单里显示的一行：多 provider 时带上网关名，避免同名模型分不清。
  String get label => providerName.isEmpty ? name : '$name · $providerName';

  @override
  String toString() => 'ModelOption($provider/$id)';
}

/// 全部推理等级，**升序**（强弱由弱到强）。
///
/// 1.9.44 起档位从四档（none/low/medium/high）扩到七档；顺序是唯一权威定义，
/// 裁剪、排序、取最高档都从这里派生，避免各处再写死一份列表。
const List<String> kAllReasoningLevels = <String>[
  'none',
  'minimal',
  'low',
  'medium',
  'high',
  'xhigh',
  'max',
];

/// 思考等级的显示文案。
String reasoningLabelOf(String effort) {
  switch (effort) {
    case 'minimal':
      return '最低';
    case 'low':
      return '低';
    case 'medium':
      return '中';
    case 'high':
      return '高';
    case 'xhigh':
      return '很高';
    case 'max':
      return '最高';
    default:
      return '无';
  }
}

/// 等级强弱（升序下标）。未知值按 0（无）。
int reasoningRankOf(String effort) {
  final int i = kAllReasoningLevels.indexOf(effort);
  return i < 0 ? 0 : i;
}

/// 解析 `reasoning_levels`：只保留合法档位，按 [kAllReasoningLevels] 升序归一。
List<String> reasoningLevelsFromJson(Object? raw) {
  if (raw is! List) return const <String>[];
  final Set<String> got = <String>{
    for (final Object? v in raw)
      if (v is String && kAllReasoningLevels.contains(v)) v,
  };
  return <String>[
    for (final String lv in kAllReasoningLevels)
      if (got.contains(lv)) lv,
  ];
}

/// 安全取 int。
int asInt(Object? v, [int fallback = 0]) => (v is num) ? v.toInt() : fallback;

/// 安全取 map。
Map<String, dynamic> asMap(Object? v) =>
    v is Map<String, dynamic> ? v : const <String, dynamic>{};

/// 调试用：把任意对象压成一行 JSON。
String compactJson(Object? v) {
  try {
    return jsonEncode(v);
  } catch (_) {
    return v.toString();
  }
}

/// 目录里的一项（`directoryPicker/list` 的 entries[]）。
///
/// `@` 引用菜单与右栏文件列表都用它列出当前工作区的文件与子目录。
class DirEntry {
  const DirEntry({
    required this.name,
    required this.path,
    this.isDirectory = false,
    this.hidden = false,
  });

  final String name;
  final String path;
  final bool isDirectory;

  /// 是否是「隐藏项」（名字以 `.` 开头）。
  ///
  /// 内核 `directoryPicker/list` 逐项下发 `hidden`
  /// （`dsh-core-cpp/src/core/endpoints.cc:1221` 的判据 `name[0] == '.'`、
  /// `:1226` 的 `item["hidden"]`）。原版两处消费方都按它过滤：
  ///   * 目录选择对话框 `DirectoryBrowser.tsx:210/216`（`showHidden || !entry.hidden`）；
  ///   * 侧栏文件树 `workspace-tree.ts:66-67`（`drawnEntries(level, showHidden)`）。
  /// 老内核不下发该字段时按 false 读（等价于「全部可见」，与改动前一致）。
  final bool hidden;

  factory DirEntry.fromJson(Map<String, dynamic> json) {
    final path = json['path'] as String? ?? '';
    final name = json['name'] as String? ??
        (path.contains('/') ? path.substring(path.lastIndexOf('/') + 1) : path);
    // 内核 `directoryPicker/list` 的字段是 `kind: "directory"|"file"`，
    // 不是布尔的 isDirectory。早先按 isDirectory 读，永远 false，
    // 结果文件树里所有目录都显示成文件（踩过）。
    final kind = json['kind'] as String? ?? '';
    return DirEntry(
      name: name,
      path: path,
      isDirectory: kind == 'directory' || json['isDirectory'] == true,
      // 字段缺失/形状不对时退回「名字以 . 开头」这一条与原版同源的判据
      // （workspace-tree.ts 的 isHiddenEntry 就是 `entry.name.startsWith('.')`，
      // search-rules.ts:231）。
      hidden: json['hidden'] is bool
          ? json['hidden'] as bool
          : (name.isNotEmpty && name.startsWith('.')),
    );
  }

  /// 当前可见的目录项。
  ///
  /// 逐字照原版两处过滤实现：
  ///   * `DirectoryBrowser.tsx:201-217` 的 visibleEntries ——
  ///     `showHidden || !entry.hidden`（另有「选中项豁免」与「以 . 开头的
  ///     前缀显式点名隐藏项」两条，本移植版的列表没有选中锚点与过滤框，
  ///     故只保留开关这一条）；
  ///   * `workspace-tree.ts:66-67` 的 drawnEntries —— 同一判据。
  ///
  /// 默认 `showHidden: false`：原版两处默认值都是隐藏
  /// （`DirectoryBrowser.tsx:292` 的 `useState(false)`、
  /// `sidebar-files` 的 `defaultSearchPreferences()` 里 `showHidden:false`），
  /// 即「默认隐藏 . 开头项」。
  static List<DirEntry> visible(
    Iterable<DirEntry> entries, {
    bool showHidden = false,
  }) {
    if (showHidden) return entries.toList(growable: false);
    return entries.where((e) => !e.hidden).toList(growable: false);
  }
}

/// 一条待办（原版 `TodoItem`，`@deepseek-ai/dsh-tool-todo/src/types.ts:23-28`）。
///
/// 原版刻意只给两个字段：给人看的一行 `content` + 三态 `status`；
/// **没有** id / priority / activeForm —— 整份清单每次 `todo_write` 全量替换
/// （last-write-wins），条目不需要稳定身份（types.ts:13-22 的注释）。
class TodoItem {
  const TodoItem({required this.content, required this.status});

  /// 这条任务是什么 —— 界面上显示的一行短祈使句（types.ts:25）。
  final String content;

  /// 生命周期状态：`pending` / `in_progress` / `completed`（types.ts:27）。
  final String status;

  /// 原版三态词表（`dsh-tool-todo/src/index.ts:26` 的 `STATUSES`）。
  static const String pending = 'pending';
  static const String inProgress = 'in_progress';
  static const String completed = 'completed';

  bool get isCompleted => status == completed;
  bool get isInProgress => status == inProgress;

  factory TodoItem.fromJson(Map<String, dynamic> json) => TodoItem(
        content: json['content'] as String? ?? '',
        status: json['status'] as String? ?? pending,
      );

  Map<String, dynamic> toJson() =>
      <String, dynamic>{'content': content, 'status': status};
}

/// 把会话事件折叠成「当前清单」（原版 `todos` 投影）。
///
/// 逐字照原版投影定义 `@deepseek-ai/dsh-tool-todo/src/index.ts:124-135`：
///
///     key: 'todos', init: () => null,
///     apply: (state, event) => {
///       if (event.type === 'todo/write') return event.data.todos
///       if (event.type === 'turn/start') return null
///       return state
///     }
///
/// 也就是三条规则，一条都不能少：
///   1. **整份替换**：每条 `todo/write` 携带完整清单，折法是 last-write-wins，
///      不是增量拼接（types.ts:37-47 的 whole-value 规则）；
///   2. **turn/start 清空**：新一轮开始时回到 `null`，而 `turn/end` **不清** ——
///      一轮跑完的清单还要留在界面上（index.ts:120-123 的注释原文：
///      "cleared by the next turn/start (turn/end keeps the finished checklist visible)"）；
///   3. 其它事件保持原值。
///
/// 事件形状：`data` 就是 `{todos:[{content,status}]}`
/// （types.ts:30-35 的 SessionEventMap 声明；本内核落盘处
/// `dsh-core-cpp/src/core/engine.cc:7246-7253`）。
///
/// [events] 传**按 seq 正序**的会话事件（客户端持有的持久事件流）。
/// 返回 `null` 表示「还没有写过清单 / 新一轮刚开始」——原版的 `null` 语义，
/// 消费方据此整块不渲染（TodoPanel.tsx:67 的 `if (todos.length === 0) return null`）。
List<TodoItem>? foldTodos(Iterable<SessionEvent> events) {
  List<TodoItem>? state;
  for (final event in events) {
    if (event.type == 'todo/write') {
      final raw = event.data['todos'];
      if (raw is! List) continue;
      state = <TodoItem>[
        for (final item in raw)
          if (item is Map) TodoItem.fromJson(item.cast<String, dynamic>()),
      ];
    } else if (event.type == 'turn/start') {
      state = null;
    }
  }
  return state;
}

/// 一个目标的受阻说明（原版 `GoalBlockReason`，`dsh-goal/src/types.ts:51-57`）。
///
/// `phase == 'blocked'` 时**必有**这个字段（原版折叠 `decodeBlockReason`
/// 强制它恰好在 blocked 快照里，`dsh-goal/src/fold.ts:73-85`）；其它阶段按约定
/// 不出现（`agent_ops.cc:603-606` 的 `GoalViewOf` 只在有值时输出）。
///
/// `code` 是 lower-kebab-case 的机器可路由分类（内核里实际出现过 `round-limit`、
/// `model-reported`、`queue-failed`、`prompt-rejected`，见
/// `dsh-tool-goal/src/index.ts:296-299` 与 `dsh-goal-round-driver/src/index.ts:183/215/431`），
/// `message` 是给人看的一句话。
class GoalBlockReason {
  const GoalBlockReason({required this.code, required this.message});

  final String code;
  final String message;

  /// 解析 wire 上的 `{code,message}`；缺任一非空字段返回 null（不编造原因）。
  static GoalBlockReason? fromJson(Object? v) {
    if (v is! Map) return null;
    final code = v['code'];
    final message = v['message'];
    if (code is! String || code.isEmpty) return null;
    if (message is! String || message.trim().isEmpty) return null;
    return GoalBlockReason(code: code, message: message.trim());
  }

  @override
  String toString() => '$code: $message';
}

/// 一个会话的长期目标（原版 `packages/goal/goal` 的 `GoalView` 子集）。
///
/// `phase` 取 `active` / `paused` / `blocked` / `complete`
/// （原版 `GoalPhase`，`dsh-goal/src/types.ts:44-49`）。目标条（`GoalBar`）只关心
/// 目标文本与阶段，轮次计数用于显示进度。
///
/// `id` + `revision` 一起构成原版的 **CAS 令牌** `GoalRef`
/// （`dsh-goal/src/types.ts:16-25`）：`revision` 是正整数，每次 durable 变更 +1，
/// 写操作必须带上它做 compare-and-set（原版 `expectCurrent`，
/// `dsh-goal/src/index.ts:457-468`）。内核 `goals/get` 一直回这个字段
/// （`dsh-core-cpp/src/session/goal_fold.cc` 的 `GoalViewOf` 第 2 个字段），
/// 早先 Flutter 没解析它，导致写操作永远不带令牌、内核 CAS 永远走不到。
class GoalInfo {
  const GoalInfo({
    required this.id,
    required this.objective,
    required this.phase,
    this.revision = 0,
    this.roundsStarted = 0,
    this.maxGoalRounds = 256,
    this.blockedReason,
    this.activation = '',
  });

  final String id;
  final String objective;
  final String phase;

  /// 当前目标的 durable revision（原版 `GoalRef.revision`）。
  ///
  /// 缺省 0 表示**未知**（老内核没回这个字段，或还没读到目标），不是合法的
  /// revision —— 原版要求正整数（`types.ts:23-24`）。[ref] 据此拒绝发坏令牌。
  final int revision;

  final int roundsStarted;
  final int maxGoalRounds;

  /// 进程内续跑授权（原版 `GoalView.activation`，`types.ts:97-98` 的
  /// `'armed' | 'disarmed'`；wire 上由 `GoalViewOf` 第 9 个字段给出，
  /// `dsh-core-cpp/src/session/goal_fold.cc:601-602`）。
  ///
  /// 空串表示**未知**（老内核不回这个字段）。它只影响目标条的阶段文案：
  /// 原版 active 且 disarmed 显示「待继续的目标」（`GoalBar.tsx:38-41`），
  /// 与「进行中的目标」区分开。
  final String activation;

  /// 受阻原因（原版 `GoalSnapshot.blockedReason`，`types.ts:65-66`）。
  ///
  /// 原版语义是「恰好在 `phase == 'blocked'` 时存在」；其它阶段为 null。
  /// 字段缺失/形状不合法时保持 null —— 目标条据此显示「受阻但没给原因」，
  /// 而不是编一句话。
  final GoalBlockReason? blockedReason;

  bool get isActive => phase == 'active';
  bool get isPaused => phase == 'paused';

  /// CAS 令牌 `{id, revision}`（原版 `GoalRef`，`types.ts:19-25`）。
  ///
  /// 拿不到合法令牌时返回 null，调用方据此**跳过** `ref`：内核侧 `ref` 可选
  /// （给了就严格校验、没给就跳过，见 `dsh-core-cpp/src/core/agent_ops.cc` 的
  /// `ReadGoalRefArg`），所以跳过等于退化成无校验，而不是发一个必被拒的令牌。
  Map<String, dynamic>? get ref {
    if (id.isEmpty || revision < 1) return null;
    return <String, dynamic>{'id': id, 'revision': revision};
  }

  bool get isBlocked => phase == 'blocked';

  /// 是否已完成（原版 `GoalPhase.complete`）。目标条对 complete **整条不渲染**
  /// （`dsh-client-ui-goal/src/client/GoalBar.tsx:87`），所以这条是渲染开关。
  bool get isComplete => phase == 'complete';

  factory GoalInfo.fromJson(Map<String, dynamic> json) => GoalInfo(
        id: json['id'] as String? ?? '',
        objective: json['objective'] as String? ?? '',
        phase: json['phase'] as String? ?? 'active',
        // 缺字段按 0（未知），不要按 1 猜：猜错会让内核把一次合法写操作拒成
        // GOAL_STALE_REVISION（revision 1 只在目标刚 create 时成立）。
        revision: asInt(json['revision']),
        roundsStarted: asInt(json['roundsStarted']),
        maxGoalRounds: asInt(json['maxGoalRounds'], 256),
        // 原版 blockedReason 是可选字段（types.ts:65-66），只在 blocked 阶段出现
        // （fold.ts:88-115 的 DecodeSnapshot 强制 blocked 快照恰好含它）。非 blocked
        // 阶段即使 wire 上意外带了值也不挂上，避免目标条显示一条过期的原因。
        blockedReason: json['phase'] == 'blocked'
            ? GoalBlockReason.fromJson(json['blockedReason'])
            : null,
        activation: json['activation'] is String
            ? json['activation'] as String
            : '',
      );
}

/// 一个后台作业（原版 `api/job-controller` 的 `JobView` 子集）。
class JobInfo {
  const JobInfo({
    required this.id,
    required this.command,
    required this.status,
    this.kind = 'shell',
    this.startedAt = 0,
    this.finishedAt,
    this.exitCode,
    this.output,
  });

  final String id;
  final String command;

  /// 生产者（内核）自己登记的作业种类。内核 dsh-core-cpp/src/core/agent_ops.cc:896
  /// 下发 `out["kind"] = job.kind`，为空时回落 "shell"；本字段与内核同一缺省值。
  ///
  /// 原版对 kind 的用法只有两处，且都不画可见文本：
  ///   * ui-jobs/src/client/JobsSection.tsx:222 的无障碍摘要 `${job.kind} · ${state}`；
  ///   * 同文件 :237 hover card 的 `lines: [job.kind]`。
  /// 原版 :217 的注释写得很明白："The row shows the command alone; the kind and state
  /// reach assistive technology here and sighted users in the hover card."
  final String kind;

  /// `running` / `stopping` / `completed` / `killed` / `failed`。
  final String status;
  final int startedAt;
  final int? finishedAt;
  final int? exitCode;

  /// 已产出的输出（内核在作业结束时回填，最多 4096 字符）。
  final String? output;

  bool get isRunning => status == 'running' || status == 'stopping';

  factory JobInfo.fromJson(Map<String, dynamic> json) => JobInfo(
        id: json['id'] as String? ?? '',
        command: json['command'] as String? ?? '',
        status: json['status'] as String? ?? 'unknown',
        // 内核缺省 "shell"（dsh-core-cpp/src/core/agent_ops.cc:896），与上面构造函数同一回落。
        kind: json['kind'] as String? ?? 'shell',
        startedAt: asInt(json['startedAt']),
        finishedAt: json['finishedAt'] is num
            ? asInt(json['finishedAt'])
            : null,
        exitCode: json['exitCode'] is num ? asInt(json['exitCode']) : null,
        output: json['output'] as String?,
      );
}

/// 一次 shell 执行的结果（`shell/run` / `shell/poll` 的返回）。
class ShellRunResult {
  const ShellRunResult({
    required this.stdout,
    required this.stderr,
    required this.exitCode,
    this.timedOut = false,
    this.running = false,
  });

  final String stdout;
  final String stderr;
  final int exitCode;
  final bool timedOut;
  final bool running;

  /// 合并输出：优先 stdout，空了回退 stderr。
  String get combined => stdout.isNotEmpty ? stdout : stderr;
}

/// 一次 PTY 读取的结果。
class PtyReadResult {
  const PtyReadResult({
    required this.data,
    this.exited = false,
    this.exitCode = -1,
  });

  /// 新增输出（原始字节，含 ANSI 转义序列，交给 xterm 解析）。
  final String data;
  final bool exited;
  final int exitCode;
}

/// 一个文件的原文内容（`fs/readFile` 的返回）。
class FileContent {
  const FileContent({
    required this.content,
    required this.size,
    this.truncated = false,
    this.binary = false,
  });

  final String content;
  final int size;
  final bool truncated;
  final bool binary;
}