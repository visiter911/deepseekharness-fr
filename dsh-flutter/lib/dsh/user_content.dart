/// 用户消息的附加内容块与引用会话摘要（批次 W1Chat）。
///
/// 原版依据：
///   * `dsh-client-ui-chat/src/client/chat/MessageItem.tsx:20-40` —— `contentParts`：
///     `type === 'text' && typeof text === 'string'` 进正文；`type === 'image'`/`'file'`
///     且带 `attachment` 进附件；**其余一律进 `rest`**；
///   * `MessageItem.tsx:208-213` —— `extraBlocks: parts.rest`（附件/正文/附加三路分开）；
///   * `dsh-client-ui-chat/src/client/chat/UserContent.tsx:17,20` ——
///     `showBubble = text !== '' || extraBlocks.length > 0`：只有附加块时气泡照样要画；
///   * `UserContent.tsx:49-51` —— 每个附加块渲染成
///     `<JsonBlock label={t('message.extraBlock')}>`；
///   * `locale.ts:130` —— `'message.extraBlock': '附加内容块'`；
///   * `UserContent.tsx:53-57` + `locale.ts:143-144` —— 引用摘要：
///     `'message.referenceSummary': '引用会话 · {labels}'`、`'message.referenceSeparator': '、'`；
///   * `MessageItem.module.css:22-26` —— `.referenceSummary`：`color: label-tertiary`、
///     字号 `--dsh-content-font-size-secondary`（13px）、行高 `calc(18px + delta)`。
library;

/// 用户消息里一个**非** text/image/file 的内容块（原版 `rest` 的一项）。
typedef UserExtraBlock = Map<String, dynamic>;

/// 用户消息按原版 `contentParts` 拆出来的三件（`MessageItem.tsx:20-40`）。
class UserContentParts {
  const UserContentParts({
    required this.text,
    required this.attachments,
    required this.extraBlocks,
  });

  /// 所有 text 块**直接相连**（原版 `texts.join('')`，无分隔符，`:30,39`）。
  final String text;

  /// image / file 块（原版 `UserContentAttachment`，`:26-36`）。
  final List<Map<String, dynamic>> attachments;

  /// 其余块（原版 `rest` → `extraBlocks`，`:27,37`）。
  final List<UserExtraBlock> extraBlocks;

  /// 是否要画气泡（原版 `UserContent.tsx:20`）。
  bool get showBubble => text != '' || extraBlocks.isNotEmpty;
}

/// 原版 `contentParts`（`MessageItem.tsx:20-40`）逐行移植。
UserContentParts splitUserContent(List<Object?> content) {
  final List<String> texts = <String>[];
  final List<Map<String, dynamic>> attachments = <Map<String, dynamic>>[];
  final List<UserExtraBlock> rest = <UserExtraBlock>[];
  for (final Object? block in content) {
    if (block is! Map) {
      rest.add(<String, dynamic>{'data': block});
      continue;
    }
    final Object? type = block['type'];
    // `if (b.type === 'text' && typeof b.text === 'string') texts.push(b.text)`
    if (type == 'text' && block['text'] is String) {
      texts.add(block['text'] as String);
      continue;
    }
    // `else if (b.type === 'image' && b.attachment !== undefined)`
    if (type == 'image' && block['attachment'] != null) {
      attachments.add(<String, dynamic>{
        'type': 'image',
        'image': <String, dynamic>{'attachment': block['attachment']},
      });
      continue;
    }
    if (type == 'file' && block['attachment'] != null) {
      attachments.add(<String, dynamic>{
        'type': 'file',
        'file': block['attachment'],
      });
      continue;
    }
    rest.add(Map<String, dynamic>.from(block));
  }
  return UserContentParts(text: texts.join(''), attachments: attachments, extraBlocks: rest);
}

/// `message.extraBlock`（`locale.ts:130`，中文逐字照抄）。
const String kMessageExtraBlock = '附加内容块';

/// `message.referenceSummary`（`locale.ts:143`，中文逐字照抄）。
const String kMessageReferenceSummary = '引用会话 · {labels}';

/// `message.referenceSeparator`（`locale.ts:144`，中文是顿号）。
const String kMessageReferenceSeparator = '、';

/// 引用会话摘要的整行文案（原版 `UserContent.tsx:55`：
/// `t('message.referenceSummary', {labels: referenceLabels.join(t('message.referenceSeparator'))})`）。
///
/// [labels] 为空时原版**整行不画**（`UserContent.tsx:53` 的 `referenceLabels.length > 0`），
/// 所以这里返回 null 表示「不渲染」。
String? referenceSummaryText(List<String> labels) {
  if (labels.isEmpty) return null;
  final String joined = labels.join(kMessageReferenceSeparator);
  return kMessageReferenceSummary.replaceAll('{labels}', joined);
}
