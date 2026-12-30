/// inbox / next-step 队列的客户端投影与变更请求（上游 rc.1 契约）。
///
/// 契约来源：
///   * 投影条目 `SessionQueuedItem`（`session-controller/src/state/controller.ts:210-221`）：
///     `{id, placement, rpcId?, content}`，`placement` ∈ `queued`/`steering`/`context`；
///   * 变更 `updateQueue`（`src/commands.ts:449-521`）：`{sessionId, itemId, action}`，
///     `action` ∈ `{kind:'edit', content:[textBlock]}` | `{kind:'remove'}` | `{kind:'steer'}`；
///     edit 只收纯文本且必须有非空白内容；steer 只在「本轮正在跑且条目属于 next-turn」时可用。
///
/// 内核若不提供 inbox 投影，[inboxFromValue] 返回空队列 —— `QueueDock` 据此走
/// 「rowCount === 0 → 整块不画」，与原版空队列的表现一致。
library;

import 'package:material_ui/material_ui.dart';

/// 队列条目的放置位置（原版 `SessionQueuedItem.placement`）。
enum InboxPlacement {
  /// 下一轮才发出去（`next-turn`）。
  queued,

  /// 下一个 step 注入的用户引导（`next-step` + source 是 user）。
  steering,

  /// 下一个 step 注入的上下文（`next-step` + source 不是 user）。
  context,
}

/// 一条待发消息（原版 `SessionQueuedItem`）。
@immutable
class InboxItem {
  const InboxItem({
    required this.id,
    required this.placement,
    this.rpcId = '',
    this.content = const <Map<String, dynamic>>[],
  });

  final String id;
  final InboxPlacement placement;

  /// 发起这次提交的 rpcId（原版 `source.rpcId`，本地回显对账用）。可空。
  final String rpcId;

  /// 原始 content 块（`[{type:'text',text}]` / image / file …）。
  final List<Map<String, dynamic>> content;

  /// 纯文本内容（原版 `textOf`：只取 type:'text' 的块并拼接）。
  String get text => content
      .where((b) => b['type'] == 'text')
      .map((b) => (b['text'] as String?) ?? '')
      .join();

  /// content 里非 text 块的个数（原版 `textOf()` 返回 null 的判据）。
  int get nonTextBlocks => content.where((b) => b['type'] != 'text').length;
}

/// 从一个 inbox 投影值解析队列。
///
/// 接受两种形状，都按同一语义收窄（形状不对就当作空队列，绝不抛）：
///   * 投影对象 `{'next-turn': [...], 'next-step': [...]}`（上游 `useProjection('inbox')`）；
///   * 已经是条目数组：按条目自带的 `placement` 分。
List<InboxItem> inboxFromValue(Object? value) {
  if (value is! Map) {
    if (value is List) return _itemsFromList(value, null);
    return const <InboxItem>[];
  }
  return <InboxItem>[
    ..._itemsFromList(value['next-turn'], InboxPlacement.queued),
    ..._itemsFromList(value['next-step'], null),
  ];
}

List<InboxItem> _itemsFromList(Object? raw, InboxPlacement? forced) {
  if (raw is! List) return const <InboxItem>[];
  final out = <InboxItem>[];
  for (final entry in raw) {
    final m = entry is Map ? entry : null;
    if (m == null) continue;
    final id = m['id'];
    if (id is! String || id.isEmpty) continue;
    final placement = forced ?? _placementOf(m['placement']);
    final rpcId = m['rpcId'];
    final content = m['content'];
    out.add(
      InboxItem(
        id: id,
        placement: placement,
        rpcId: rpcId is String ? rpcId : '',
        content: content is List
            ? <Map<String, dynamic>>[
                for (final b in content)
                  if (b is Map) Map<String, dynamic>.from(b),
              ]
            : const <Map<String, dynamic>>[],
      ),
    );
  }
  return out;
}

InboxPlacement _placementOf(Object? raw) {
  switch (raw) {
    case 'steering':
      return InboxPlacement.steering;
    case 'context':
      return InboxPlacement.context;
    default:
      return InboxPlacement.queued;
  }
}

/// 队列操作（原版 `QueueAction`，`types.ts:136-143`）。
enum InboxActionKind { edit, remove, steer }

/// 一次队列变更请求的 `action` 载荷（wire 形状，避免调用方各写一遍）。
Map<String, dynamic> inboxActionBody(InboxActionKind kind, {String text = ''}) {
  switch (kind) {
    case InboxActionKind.edit:
      return <String, dynamic>{
        'kind': 'edit',
        'content': <Map<String, dynamic>>[
          <String, dynamic>{'type': 'text', 'text': text},
        ],
      };
    case InboxActionKind.remove:
      return <String, dynamic>{'kind': 'remove'};
    case InboxActionKind.steer:
      return <String, dynamic>{'kind': 'steer'};
  }
}

/// `updateQueue` 的完整请求体（`SessionUpdateQueueRequest`，`types.ts:346-350`）。
Map<String, dynamic> inboxUpdateQueueRequest({
  required String sessionId,
  required String itemId,
  required InboxActionKind kind,
  String text = '',
}) => <String, dynamic>{
  'sessionId': sessionId,
  'itemId': itemId,
  'action': inboxActionBody(kind, text: text),
};

/// 编辑内容是否会被内核接受（`commands.ts:450-466` 的两道校验）。
///
/// 提前判是为了不要把注定失败的请求发出去：原版在 Host 侧抛
/// `session/attachment-invalid` / `gateway/bad-request`，客户端只能等失败后弹错。
bool inboxEditAllowed(String text) => text.trim().isNotEmpty;

/// steer 是否可用（`commands.ts:494-496`）：必须还在跑，且该条目属于 next-turn。
bool inboxSteerAllowed({
  required InboxPlacement placement,
  required bool running,
}) => placement == InboxPlacement.queued && running;

/// 一个条目的可编辑文本；含非文本块时 null（原版 `textOf()` 的 null 分支）。
String? inboxEditableText(InboxItem item) =>
    item.nonTextBlocks == 0 ? item.text : null;