import 'dart:convert';
import 'dart:io';

import 'package:dsh_flutter/dsh/paths.dart';

/// 输入框草稿的按会话持久化（原版 `dsh-client-ui-conversation` 的 per-session store）。
///
/// 原版依据：
///   * 键 = `dsh.conversation.<sessionId>`，`stores.ts:8`（CONVERSATION_STORE_KEY）
///     与 `stores.ts:47`（`${CONVERSATION_STORE_KEY}.${sessionId}`）；
///   * 值是**语义快照**：`{draft: {text, references, command?, quotes?}}`
///     （`stores.ts:49-51` 读 `stored.draft`，`draft.ts:34-59` 的 snapshotSchema）；
///   * 解码要容忍「更早的纯字符串形态」（`draft.ts:81-83`：值是字符串时直接当 text）；
///   * 回灌点在会话外壳挂载时：`apply.ts:370-384`（`from.draftSnapshot` -> `next.setDraft`），
///     草稿不为空（`draft.text !== ''`）才搬；hub 侧 `hub.ts:183` 每个 shell 建好就
///     `setDraft(readConversationDraft(...))`；
///   * 写盘由 `bindDraftPersistence`（`facade.ts:629-634`）拿到写入器，由会话外壳调用，
///     输入框本身不落盘（`apply.ts:428`）。
///
/// 为什么落到文件而不是 localStorage：Android 上没有 localStorage。本仓既有的
/// 持久化写法是 `<dsh home>` 下的纯文本文件（`lib/dsh/pwsh_install.dart:60,193` 的
/// `pwsh.installed` marker），这里沿用同一形态：一个会话一个 JSON 文件，
/// 目录 `<appSupportDir>/conversation/`，文件名 = URL 编码后的 sessionId。
///
/// 存储失败一律**静默降级**为「没有草稿」：原版 `stores.ts:52-55` 的 catch
/// 注释就是「Unavailable browser storage or malformed JSON has no usable saved draft」。
/// 读失败不能挡住输入框，写失败不能挡住发送。
class ComposerDraftStore {
  ComposerDraftStore({this.dir});

  /// 存储根目录；null 时按 [DshPaths.appSupportDir] 懒解析（便于测试注入临时目录）。
  final Future<String>? dir;

  /// 原版 `CONVERSATION_STORE_KEY`（`stores.ts:8`）。
  static const String storeKey = 'dsh.conversation';

  static const String _folder = 'conversation';

  Future<String>? _resolved;

  Future<String> _dir() async {
    final cached = _resolved;
    if (cached != null) return cached;
    final Future<String> value;
    final injected = dir;
    if (injected != null) {
      value = injected.then((p) => '$p/$_folder');
    } else {
      value = DshPaths.appSupportDir().then((p) => '$p/$_folder');
    }
    _resolved = value;
    return value;
  }

  /// 一个会话的草稿文件路径（原版 `stores.ts:47` 的键形状，转为文件名）。
  ///
  /// **不做整体小写化**（审计 round3 #86）：Android 默认的 ext4 / f2fs 是大小写
  /// 敏感的；而 `.toLowerCase()` 作用在**编码后的整串**上，会把本来无需百分号编码的
  /// 普通 ASCII 字母也折叠 —— 会话 `Session-ABC` 与 `session-abc` 会落到同一个
  /// 文件，切会话时读到别人的草稿、写空草稿时连别人的一起删掉。
  ///
  /// 改用「大小写敏感的百分号编码」：只对 `%` / `/` / `\\` 等会破坏路径或
  /// 文件名的字节做编码（Unicode 字母不在 [Uri.encodeComponent] 的保留集里，
  /// 保持原样即可），这样两个只差大小写的 id 一定得到两个不同的文件名。
  static String fileNameFor(String sessionId) =>
      '${_encodeSessionId(sessionId)}.json';

  /// 会话 id → 文件名主体（**保持大小写**）。
  ///
  /// 百分号编码只针对必须转义的字符，并且**二次编码 `%`**，避免
  /// 「先编码再解码」的歧义（例如 id `a%2Fb` 与 `a/b` 不该撞名）。
  static String _encodeSessionId(String id) {
    // 逐字符编码：保留可打印 ASCII 与 Unicode 字母数字，其余走 %XX。
    final buffer = StringBuffer();
    for (final rune in id.runes) {
      final ch = String.fromCharCode(rune);
      if (RegExp(r'[A-Za-z0-9_\-.]').hasMatch(ch)) {
        buffer.write(ch);
      } else if (rune < 0x80) {
        buffer.write('%${rune.toRadixString(16).toUpperCase().padLeft(2, '0')}');
      } else {
        // 非 ASCII（中文等）保持原样：ext4/f2fs 支持 UTF-8 文件名，
        // 编码反而会膨胀并可能撞名（编码后的字面量 id 不会被误认）。
        buffer.write(ch);
      }
    }
    return buffer.toString();
  }

  /// 读一个会话的草稿。无存档、存档损坏、存储不可用都返回空快照
  /// （`text: ''`），与原版 `stores.ts:43-56` 的 readConversationDraft 一致。
  Future<ComposerDraft> read(String sessionId) async {
    try {
      final file = File('${await _dir()}/${fileNameFor(sessionId)}');
      if (!file.existsSync()) return ComposerDraft.empty;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return ComposerDraft.empty;
      return decodeStoredDraft(decoded['draft']);
    } catch (_) {
      // 存储不可用 / JSON 损坏：按原版视为「没有可用草稿」。
      return ComposerDraft.empty;
    }
  }

  /// 写一个会话的草稿。空草稿**删档**（原版落库语义是「最新值即全部」，
  /// 覆盖写空串与删档在读取时不可区分，删档顺带避免磁盘上堆积空文件）。
  Future<void> write(String sessionId, ComposerDraft draft) async {
    try {
      final home = await _dir();
      final file = File('$home/${fileNameFor(sessionId)}');
      if (draft.isEmpty) {
        if (file.existsSync()) await file.delete();
        return;
      }
      await Directory(home).create(recursive: true);
      // 键名照原版 `stores.ts:50` 的 `'draft' in stored`：外层是 store 状态，草稿挂在 draft 下。
      await file.writeAsString(
        jsonEncode(<String, Object?>{'draft': draft.toJson()}),
        flush: true,
      );
    } catch (_) {
      // 写失败不阻断输入（原版同样是「存储不可用 = 无草稿」，不弹错）。
    }
  }
}

/// 一份草稿的语义快照（原版 `DraftSnapshot`，`contract/draft-editor.ts`，
/// 经 `draft.ts:34-59` 的 snapshotSchema 校验）。
///
/// 本移植版只落实**文本 + 引用块**两项：
///   * references：原版是 @/文件 chip 的投影（`draft.ts:7-16`），本内核没有
///     reference 编解码通道（`dsh-core-cpp` 无 fileReferences 命名空间），
///     所以这里恒为空表，只为保持存档形状可与原版互读；
///   * command：命令 chip 的 claim token（`draft.ts:18-20`），本内核命令菜单
///     「选中即改写纯文本」（`chat_page.dart:506-528 _pickCommand`），没有 claim 态，
///     故不写该字段；
///   * quotes：引用文本块，offset/length 是**剪贴板投影**坐标
///     （`projection.ts:203-230`：quote 作为一个 chip，clipboardText = formatQuoteText(text)）。
class ComposerDraft {
  const ComposerDraft({required this.text, this.quotes = const <DraftQuote>[]});

  final String text;
  final List<DraftQuote> quotes;

  static const ComposerDraft empty = ComposerDraft(text: '');

  bool get isEmpty => text.isEmpty && quotes.isEmpty;

  /// 序列化形状逐条照 `draft.ts:105-114` 的 snapshotDraft：
  /// references 恒写（哪怕空表），quotes 只在非空时写。
  Map<String, Object?> toJson() => <String, Object?>{
    'text': text,
    'references': const <Object?>[],
    if (quotes.isNotEmpty) 'quotes': quotes.map((q) => q.toJson()).toList(),
  };
}

/// 一个草稿内引用块（原版 `DraftQuote`，`draft.ts:27-32`）。
class DraftQuote {
  const DraftQuote({
    required this.offset,
    required this.length,
    required this.text,
  });

  /// 在草稿文本里的起点（含）。
  final int offset;

  /// 投影后的长度（= formatQuoteText(text) 的长度，`draft.ts:49-50`）。
  final int length;

  /// 引用正文（**未**加 > 标记）。
  final String text;

  Map<String, Object?> toJson() => <String, Object?>{
    'offset': offset,
    'length': length,
    'text': text,
  };
}

/// 解码一份存档（原版 `draft.ts:81-95` 的 parseStoredDraft）。
///
/// 接受两种形态：
///   1. 纯字符串（更早的实现只存 text，`draft.ts:82`）；
///   2. `{text, references, quotes?}` 快照。
///
/// 快照的偏移/长度校验按 `draft.ts:39-59` 的 refine 逐条落：
///   * 每个 quote 的 length 必须等于投影文本长度，且 text[offset..offset+length)
///     就等于投影文本（否则整份快照作废 —— 原版就是 safeParse 失败即 undefined）；
///   * quote 之间必须按 offset 有序且互不重叠（`draft.ts:52-57`）。
///
/// 本移植版没有 reference chip，所以 `draft.ts:43-47` 那条「references 必须首尾相接」
/// 的校验没有对象可校，略过。
ComposerDraft decodeStoredDraft(Object? value) {
  if (value is String) return ComposerDraft(text: value);
  if (value is! Map) return ComposerDraft.empty;
  final rawText = value['text'];
  if (rawText is! String) return ComposerDraft.empty;
  final text = rawText;

  final rawQuotes = value['quotes'];
  final quotes = <DraftQuote>[];
  if (rawQuotes is List) {
    for (final raw in rawQuotes) {
      if (raw is! Map) return ComposerDraft.empty;
      final offset = raw['offset'];
      final length = raw['length'];
      final qtext = raw['text'];
      if (offset is! int || offset < 0) return ComposerDraft.empty;
      if (length is! int || length <= 0) return ComposerDraft.empty;
      if (qtext is! String || qtext.trim().isEmpty) return ComposerDraft.empty;
      if (formatQuoteText(qtext).length != length) return ComposerDraft.empty;
      if (offset + length > text.length) return ComposerDraft.empty;
      if (text.substring(offset, offset + length) != formatQuoteText(qtext)) {
        return ComposerDraft.empty;
      }
      quotes.add(DraftQuote(offset: offset, length: length, text: qtext));
    }
  }
  // `draft.ts:52-57`：按 offset 排序后，每个 span 的起点不得早于上一个 span 的终点。
  //
  // 审计 round3 #87：早先注释写了「按 offset 排序」，代码却按**原始数组顺序**遍历。
  // 存档里 quotes 只是乱序但区间互不重叠时（写入端按编辑顺序插、或跨端同步写入），
  // `q.offset < end` 会误判成重叠 → 整份草稿（连正文 text）被当损坏丢弃。
  // 这里真的先排序再校验。重叠/越界仍按契约**整份作废**（行为不变，注释与实现一致）。
  final sorted = List<DraftQuote>.of(quotes)
    ..sort((a, b) => a.offset.compareTo(b.offset));
  var end = 0;
  for (final q in sorted) {
    if (q.offset < end) return ComposerDraft.empty;
    end = q.offset + q.length;
  }
  return ComposerDraft(text: text, quotes: quotes);
}

/// 引用正文 -> 提交给模型的 Markdown 文本（原版 formatQuoteText）。
///
/// **原版实现拿不到具体行号**：formatQuoteText 导出
/// `@deepseek-ai/dsh-client-ui-primitives`（`prompt.ts:2`、`QuoteNode.tsx:5`、`draft.ts:3`
/// 都是从这个包 import），而本机 node_modules 里该包**只有预构建产物、没有 src**。
/// 依据只有调用侧的契约：
///   * `QuoteNode.tsx:126-129` 的注释写明「Clipboard text is the exact model-visible
///     Markdown blockquote」；
///   * `prompt.ts:81` 提交时把 quote token 直接换成它的返回值；
///   * `quote-rule.ts:15-25` 反向认领**已提交消息**里的 > 行（正则 motif 是 ^ {0,3}>）。
///
/// 由此实现的形态：CRLF/CR 归一成 LF（与 `quote-text.ts:8-10` 的 quoteTextOf 同一归一），
/// 逐行前缀 `> `（空行只留 >，即 Markdown 的硬引用）。这一形态能被
/// [messageQuoteRanges] 原样认回。
String formatQuoteText(String text) {
  final normalized = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final lines = normalized.split('\n');
  final out = StringBuffer();
  for (var i = 0; i < lines.length; i++) {
    if (i > 0) out.write('\n');
    out.write(lines[i].isEmpty ? '>' : '> ${lines[i]}');
  }
  return out.toString();
}

/// 一个消息里的引用片段（原版 `MessageQuoteRange`，`quote-text.ts:13-16`）。
class MessageQuoteRange {
  const MessageQuoteRange({required this.start, required this.end});

  final int start;
  final int end;

  int get length => end - start;

  @override
  String toString() => 'MessageQuoteRange($start, $end)';
}

/// 识别已提交消息里的连续引用块（原版 `messageQuoteRanges`，`quote-text.ts:23-29`）。
///
/// 正则逐字照抄 `quote-text.ts:25`：`^ {0,3}>[^\r\n]*(?:\r?\n {0,3}>[^\r\n]*)*`，
/// 多行模式；空白引用（解码后 trim 为空）不算（`:26`）。
List<MessageQuoteRange> messageQuoteRanges(String text) {
  final re = RegExp(
    '^ {0,3}>[^\\r\\n]*(?:\\r?\\n {0,3}>[^\\r\\n]*)*',
    multiLine: true,
  );
  final ranges = <MessageQuoteRange>[];
  for (final m in re.allMatches(text)) {
    if (quoteTextOf(m.group(0)!).trim().isEmpty) continue;
    ranges.add(MessageQuoteRange(start: m.start, end: m.end));
  }
  return ranges;
}

/// 去掉每行的一个引用标记（原版 `quoteTextOf`，`quote-text.ts:8-10`，正则逐字照抄）。
String quoteTextOf(String text) => text
    .replaceAll('\r\n', '\n')
    .replaceAll('\r', '\n')
    .replaceAll(RegExp('^ {0,3}>[ \\t]?', multiLine: true), '');
