/// 未知 surface 事件的兜底（批次 W1Chat）。
///
/// 原版依据：
///   * `dsh-client-ui-chat/src/client/conversation-nodes/fallback.ts:16-33` ——
///     `kind: 'unknown-surface'`，match 条件是
///     `event.type !== 'assistant/live-chunk' && isAppendSurfaceEvent(event)`，
///     节点数据为 `{kind:'unknown', seq, time, type, data}`；
///   * `dsh-client-ui-conversation/src/client/contract/records.ts:216-223` ——
///     `UnknownSurfaceNode` 的字段；
///   * `dsh-session/src/surface.ts:50-56,89-93` —— `isAppendSurfaceEvent`：
///     事件类型属于五种 surface 类型之一（`system/message`、`developer/message`、
///     `user/message`、`assistant/message`、`tool/result`）**且** `surfaceOp === 'append'`；
///   * `dsh-client-ui-chat/src/client/chat/MessageItem.tsx:399-410` —— 渲染成
///     `<JsonBlock label={t('message.unknownSurface', {type})} payload={data.data}>`；
///   * `dsh-client-ui-chat/src/client/conversation-nodes/register.ts:35` ——
///     fallback **最后注册**（后面没有别的定义能认领才轮到它）；
///   * `locale.ts:162` —— `'message.unknownSurface': '未知 surface 事件：{type}'`。
///
/// 手机端的「认领」判据：`DshClient` 的事件分派里已经有分支的事件类型就是
/// 「被认领」的；落到 `default` 且仍是 append surface 的事件才是 unknown-surface。
/// 这与原版「注册顺序 + fallback 兜底」同一语义，只是把顺序表达成了显式表格。
library;

/// 五种 surface 事件类型（`dsh-session/src/surface.ts:50-56` 的 `SURFACE_EVENT_TYPES`）。
const Set<String> kSurfaceEventTypes = <String>{
  'system/message',
  'developer/message',
  'user/message',
  'assistant/message',
  'tool/result',
};

/// 一个未被任何渲染器认领的 append-surface 事件（原版 `UnknownSurfaceNode`）。
class UnknownSurface {
  const UnknownSurface({
    required this.seq,
    required this.time,
    required this.type,
    required this.data,
  });

  final int seq;

  /// 源事件的 epoch ms（`records.ts:219-220` 的 `time: number`）。
  final int time;

  /// 事件类型，用于文案 `{type}` 占位（`MessageItem.tsx:404`）。
  final String type;

  /// `records.ts:222` 的 `data: unknown`；原版 `MessageItem.tsx:405` 直接把它交给 JsonBlock。
  final Object? data;

  /// 原版 Data 的 `kind: 'unknown'`（`records.ts:217`）。
  String get kind => 'unknown';

  /// JSON 卡片的标题（`MessageItem.tsx:404`：`t('message.unknownSurface', {type})`）。
  String get label => unknownSurfaceLabel(type);

  /// JsonBlock 的 payload（`MessageItem.tsx:405` 的 `payload={data.data}`）。
  ///
  /// 原版 `JsonBlock`（`JsonBlock.tsx:15-27`，签名
  /// `{label, payload, defaultOpen, truncatedLabel}`）对 `payload` 做
  /// `JSON.stringify(t, null, 2) ?? String(t)`；`payload` 可以是任意 JSON 值。
  /// 手机的 [JsonPayloadBlock] 只吃 `Map<String, dynamic>`，所以标量/数组要
  /// 先包一层键 —— 用原版字段名 `data`（`records.ts:222`），不另造名字。
  Map<String, dynamic> get payload {
    final Object? value = data;
    if (value is Map<String, dynamic>) return value;
    if (value is Map) return Map<String, dynamic>.from(value);
    return <String, dynamic>{'data': value};
  }
}

/// `message.unknownSurface`（`locale.ts:162`，中文逐字照抄）。
String unknownSurfaceLabel(Object? type) => '未知 surface 事件：$type';

// `assistant/live-chunk` 不在手机端的事件流里（内核不发流式块序，正文由
// `assistant/message` 直接给出），所以原版 `fallback.ts:19` 的前半个排除条件
// 在本端恒不成立；后半个（append surface）由 [isUnknownSurfaceEvent] 判断。
/// 事件是否属于「未认领的 append-surface」。
bool isUnknownSurfaceEvent(
  String type,
  Object? surfaceOp, {
  required bool claimedByClient,
}) {
  if (claimedByClient) return false;
  if (!kSurfaceEventTypes.contains(type)) return false;
  // 原版 `surface.ts:89-93`：surfaceOp 必须是 'append'；旧内核不写 surfaceOp
  // 的兼容口径见 `models.dart:54-66` 的 [isAppendOrigin]（缺省按 append）。
  if (surfaceOp == null) return true;
  if (surfaceOp is String) return surfaceOp == 'append';
  if (surfaceOp is Map) return surfaceOp['op'] == 'append';
  return true;
}
