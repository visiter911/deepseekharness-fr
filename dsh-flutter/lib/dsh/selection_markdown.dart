/// 选区 -> Markdown 序列化（上游 rc.1 `087f4e1764 feat(chat): chat text-selection
/// to markdown content (#10914)`）。
///
/// 上游做法：把渲染后的 DOM 选区按节点结构反推成 mdast，再交
/// `mdast-util-to-markdown` 序列化（`ui-primitives/src/client/markdown/
/// range-to-markdown.ts`）。所以选区里是**代码块就还原成带围栏的代码块**、
/// 是列表项就还原成 `- ` / `1. `、是标题就还原成 `## `，而不是一段拍平的文字。
///
/// 本移植版没有 DOM：气泡用 `flutter_markdown_plus` 渲染，`row.text` 就是**原始
/// Markdown 源码**；用户在 SelectableText 里选中得到的却是**渲染后的纯文本**。
/// 因此这里的等价做法是：
///   1. 把源码按块切成「结构 + 渲染文本」（[parseMarkdownBlocks]）；
///   2. 用纯文本选区在渲染文本上定位，反查回块与块内偏移；
///   3. 按块类型重新序列化成 Markdown（[serializeMarkdownSelection]）。
///
/// 渲染文本的口径与 `flutter_markdown_plus-1.1.0/lib/src/builder.dart` 对齐：
///   * 代码块正文原样（`:361-378` 的 `text.text`，不折叠软换行）；
///   * 段落/标题/列表项的软换行被折成单个空格（`:352-356` 的
///     `replaceAll(softLineBreakPattern, ' ')`）；
///   * 行内标记（`**`、`` ` ``、链接语法、转义反斜杠）在渲染文本里**不出现**。
library;

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart' show immutable;

/// 块类型。
enum MdBlockKind {
  /// 围栏代码块（``` 或 ~~~）。
  fence,

  /// 缩进代码块（4 空格）。
  indentedCode,

  /// 标题（`#`~`######`）。
  heading,

  /// 无序 / 有序列表项（含嵌套，用 [MdBlock.indent] 表示层级）。
  listItem,

  /// 引用块（`>`）。
  blockquote,

  /// 分隔线（`---` / `***` / `___`）。
  thematicBreak,

  /// 段落（默认）。
  paragraph,
}

/// 一个块：源码片段 + 它在渲染文本里的样子 + 重新序列化要用的元信息。
@immutable
class MdBlock {
  const MdBlock({
    required this.kind,
    required this.source,
    required this.rendered,
    this.headingDepth = 0,
    this.fenceLang = '',
    this.fenceMeta = '',
    this.fenceFence = '```',
    this.listMarker = '',
    this.indent = 0,
    this.loose = false,
  });

  final MdBlockKind kind;

  /// 源码原文（含标记与换行，不含块后的分隔空行）。
  final String source;

  /// 渲染后的纯文本（选区就是在这上面定位的）。
  final String rendered;

  /// 标题层级 1..6。
  final int headingDepth;

  /// 围栏语言 / 元信息 / 围栏字符本身（``` 或更长）。
  final String fenceLang;
  final String fenceMeta;
  final String fenceFence;

  /// 列表项标记（`-` / `*` / `+` / `1.`）。
  final String listMarker;

  /// 列表项缩进层级（源里每 2/4 个空格算一层，取最小值口径）。
  final int indent;

  /// 列表项内是否含段落（原版 `looseItem`：`[...item.children].some(P)`）。
  final bool loose;
}

/// 围栏正则：``` 或 ~~~，至少三个。
final RegExp _fenceRe = RegExp(r'^([`~]{3,})(.*)$');

/// 标题正则：`#`~`######` + 空格 + 正文。
final RegExp _headingRe = RegExp(r'^(#{1,6})\s+(.*)$');

/// 列表项正则：缩进 + (`-`/`*`/`+` 或 `1.`/`1)` + 空格。
final RegExp _listRe = RegExp(r'^(\s*)([-*+]|\d+[.)])\s+(.*)$');

/// 分隔线正则（CommonMark：只由 `-` / `*` / `_` 组成且至少 3 个）。
final RegExp _ruleRe = RegExp(r'^(?:[-*_]\s?){3,}$');

/// 行内标记 → 渲染文本：把行内语法还原成「用户在 SelectableText 里看到的样子」。
///
/// 只处理**影响渲染文本**的那几类：行内代码、粗体/斜体、链接/图片、反斜杠转义、
/// 行内 HTML 与公式定界符。渲染文本对它们一律只留可见文字，所以这里一律剥掉标记。
/// 这正是上游「按节点类型重建 mdast」的对偶：我们按标记剥回纯文本去定位，
/// 定位成功后再按块类型重新加上标记。
String inlineToPlain(String source) {
  // 反斜杠转义**必须最先处理**：`\\*` 表示字面的星号，若让斜体规则先跑，
  // 它会把这个 `*` 当成定界符吃掉，渲染文本就对不上了。用哨兵占位保住它，
  // 全部剥离规则跑完再换回来。
  final escaped = <String>[];
  var s = source.replaceAllMapped(
    RegExp(r'\\(.)'),
    (m) {
      escaped.add(m.group(1)!);
      return '\uE000${escaped.length - 1}\uE001';
    },
  );
  String restore(String text) => text.replaceAllMapped(
    RegExp('\uE000(\\d+)\uE001'),
    (m) => escaped[int.parse(m.group(1)!)],
  );
  // 行内公式：`$...$` → 内容（KaTeX 渲染出来就是公式本身，不含 `$`）。
  s = s.replaceAllMapped(RegExp(r'\$([^$\n]+)\$'), (m) => m.group(1)!);
  // 图片：`![alt](url)` → alt（渲染成图片时 alt 是替代文字；alt 空则无从选择）。
  s = s.replaceAllMapped(
    RegExp(r'!\[([^\]]*)\]\([^)]*\)'),
    (m) => m.group(1) ?? '',
  );
  // 链接：`[text](url)` → text。
  s = s.replaceAllMapped(
    RegExp(r'\[([^\]]*)\]\([^)]*\)'),
    (m) => m.group(1) ?? '',
  );
  // 行内代码：`` `code` `` → code（内容原样，不做空白折叠）。
  s = s.replaceAllMapped(RegExp(r'`+([^`]+)`+'), (m) => m.group(1)!);
  // 粗体 / 斜体定界符。
  s = s.replaceAll('**', '').replaceAll('__', '');
  s = s.replaceAllMapped(RegExp(r'\*([^*\n]+)\*'), (m) => m.group(1)!);
  s = s.replaceAllMapped(RegExp(r'_([^_\n]+)_'), (m) => m.group(1)!);
  s = s.replaceAllMapped(RegExp(r'~~([^~\n]+)~~'), (m) => m.group(1)!);
  // 哨兵还原：`\\*` 变成的 `*` 在这里回到文本里。
  return restore(s);
}

/// 软换行折叠：与 `builder.dart:352-356` 同口径（`softLineBreakPattern`）。
final RegExp _softBreakRe = RegExp(r'\r?\n');

/// 块内的渲染文本（段落/标题/列表项正文）。
String _renderInlineText(String source) =>
    inlineToPlain(source).replaceAll(_softBreakRe, ' ').trim();

/// 把 Markdown 源码切成块（顺序与渲染顺序一致）。
///
/// 只认**影响渲染文本形状**的结构：围栏代码块、缩进代码块、标题、列表项、
/// 引用块、分隔线、段落。表格/HTML 块按段落处理（它们的渲染文本同样是
/// 拍平的行文本，选区能被正确切出来，只是不还原表格语法）。
List<MdBlock> parseMarkdownBlocks(String source) {
  final text = source.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final lines = text.split('\n');
  final blocks = <MdBlock>[];
  var i = 0;

  while (i < lines.length) {
    final line = lines[i];
    if (line.trim().isEmpty) {
      i++;
      continue;
    }

    // 1. 围栏代码块：从开栏找到同字符、且不短于开栏的闭栏。
    final fence = _fenceRe.firstMatch(line);
    if (fence != null) {
      final marker = fence.group(1)!;
      final info = fence.group(2)!.trim();
      var j = i + 1;
      var closed = false;
      while (j < lines.length) {
        final close = _fenceRe.firstMatch(lines[j]);
        if (close != null &&
            close.group(1)!.startsWith(marker[0]) &&
            close.group(1)!.length >= marker.length &&
            close.group(2)!.trim().isEmpty) {
          closed = true;
          break;
        }
        j++;
      }
      final codeLines = lines.sublist(
        i + 1,
        closed ? j : lines.length,
      );
      blocks.add(
        MdBlock(
          kind: MdBlockKind.fence,
          source: lines.sublist(i, closed ? j + 1 : lines.length).join('\n'),
          // 代码块正文原样参与渲染（`:361-378`），不做空白折叠。
          rendered: codeLines.join('\n'),
          fenceFence: marker,
          fenceLang: info.split(RegExp(r'\s+')).firstWhere(
            (s) => s.isNotEmpty,
            orElse: () => '',
          ),
          fenceMeta: info.contains(' ')
              ? info.substring(info.indexOf(' ') + 1).trim()
              : '',
        ),
      );
      i = closed ? j + 1 : lines.length;
      continue;
    }

    // 2. 缩进代码块：连续 4 空格起步的行。
    if (line.startsWith('    ') && !_listRe.hasMatch(line)) {
      var j = i;
      while (j < lines.length &&
          (lines[j].startsWith('    ') || lines[j].trim().isEmpty)) {
        j++;
      }
      // 末尾空行不属于代码块。
      var end = j;
      while (end > i && lines[end - 1].trim().isEmpty) {
        end--;
      }
      blocks.add(
        MdBlock(
          kind: MdBlockKind.indentedCode,
          source: lines.sublist(i, end).join('\n'),
          rendered: lines.sublist(i, end).map((l) => l.substring(4)).join('\n'),
        ),
      );
      i = j;
      continue;
    }

    // 3. 标题。
    final heading = _headingRe.firstMatch(line);
    if (heading != null) {
      final hashes = heading.group(1)!;
      blocks.add(
        MdBlock(
          kind: MdBlockKind.heading,
          source: line,
          rendered: _renderInlineText(heading.group(2)!),
          headingDepth: hashes.length,
        ),
      );
      i++;
      continue;
    }

    // 4. 分隔线（必须在列表项之前判：`---` 也是 `-` 起头）。
    if (_ruleRe.hasMatch(line.trim()) && line.trim().length >= 3) {
      blocks.add(MdBlock(kind: MdBlockKind.thematicBreak, source: line, rendered: ''));
      i++;
      continue;
    }

    // 5. 引用块：连续的 `>` 行。
    if (line.trimLeft().startsWith('>')) {
      var j = i;
      while (j < lines.length && lines[j].trimLeft().startsWith('>')) {
        j++;
      }
      final body = lines
          .sublist(i, j)
          .map((l) => l.trimLeft().substring(1).trimLeft())
          .join('\n');
      blocks.add(
        MdBlock(
          kind: MdBlockKind.blockquote,
          source: lines.sublist(i, j).join('\n'),
          rendered: _renderInlineText(body),
        ),
      );
      i = j;
      continue;
    }

    // 6. 列表项：逐行各成一块（与渲染一致 —— 每个 `<li>` 都是独立块）。
    final list = _listRe.firstMatch(line);
    if (list != null) {
      final indentText = list.group(1)!;
      final marker = list.group(2)!;
      final body = list.group(3)!;
      // 续行（更深缩进或同样的悬挂缩进）并入本项。
      var j = i + 1;
      final extra = <String>[];
      while (j < lines.length &&
          lines[j].trim().isNotEmpty &&
          !_listRe.hasMatch(lines[j]) &&
          lines[j].startsWith(' ') &&
          !_fenceRe.hasMatch(lines[j].trimLeft())) {
        extra.add(lines[j].trim());
        j++;
      }
      blocks.add(
        MdBlock(
          kind: MdBlockKind.listItem,
          source: lines.sublist(i, j).join('\n'),
          rendered: _renderInlineText(body),
          listMarker: marker,
          indent: indentText.length ~/ 2,
          loose: extra.isNotEmpty,
        ),
      );
      i = j;
      continue;
    }

    // 7. 段落：直到空行或下一个块起点。
    var j = i;
    final para = <String>[];
    while (j < lines.length && lines[j].trim().isNotEmpty) {
      final l = lines[j];
      if (j > i &&
          (_fenceRe.hasMatch(l) ||
              _headingRe.hasMatch(l) ||
              _listRe.hasMatch(l) ||
              l.trimLeft().startsWith('>') ||
              _ruleRe.hasMatch(l.trim()))) {
        break;
      }
      para.add(l);
      j++;
    }
    blocks.add(
      MdBlock(
        kind: MdBlockKind.paragraph,
        source: para.join('\n'),
        rendered: _renderInlineText(para.join('\n')),
      ),
    );
    i = j;
  }
  return blocks;
}

/// 一次选区命中的块内区间。
@immutable
class _BlockHit {
  const _BlockHit({
    required this.block,
    required this.start,
    required this.end,
    required this.partial,
  });

  final MdBlock block;

  /// 命中区间在渲染文本里的 [start, end)。
  final int start;
  final int end;

  /// true = 只选中了块的一部分（此时不能整块还原结构）。
  final bool partial;
}

/// 把渲染文本在块之间用 `\n` 串起来（块间在渲染里必然另起一段）。
///
/// 为什么用 `\n`：`SelectableText` 里相邻块之间就是一个换行，用户跨块选中时
/// 纯文本里也带着它，用同一个分隔符才能把选区偏移对回块。
String joinRendered(List<MdBlock> blocks) =>
    blocks.map((b) => b.rendered).join('\n');

/// 在 [source] 上定位选区 [selection]（渲染文本口径），返回逐块命中。
List<_BlockHit> _locate(List<MdBlock> blocks, String selection) {
  final sel = selection.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  if (sel.trim().isEmpty || blocks.isEmpty) return const <_BlockHit>[];
  // 块首字符在拼接文本里的偏移。
  final starts = <int>[];
  var cursor = 0;
  for (final b in blocks) {
    starts.add(cursor);
    cursor += b.rendered.length + 1;
  }
  // 选区首尾在拼接文本里的位置：先按整串精确找，找不到就按首尾行回退。
  final idx = cursor > 0 ? joinRendered(blocks).indexOf(sel) : -1;
  int selStart;
  int selEnd;
  if (idx >= 0) {
    selStart = idx;
    selEnd = idx + sel.length;
  } else {
    // 回退：用第一行与最后一行分别定位（用户可能选了跨块片段但带上了
    // 渲染层加的空行）。
    final lines = sel.split('\n');
    final full = joinRendered(blocks);
    final firstLine = lines.firstWhere((l) => l.trim().isNotEmpty, orElse: () => '');
    if (firstLine.isEmpty) return const <_BlockHit>[];
    final s = full.indexOf(firstLine);
    if (s < 0) return const <_BlockHit>[];
    final lastLine = lines.lastWhere((l) => l.trim().isNotEmpty, orElse: () => '');
    final e = full.indexOf(lastLine, s);
    selStart = s;
    selEnd = e < 0 ? s + sel.length : e + lastLine.length;
  }

  final hits = <_BlockHit>[];
  for (var bi = 0; bi < blocks.length; bi++) {
    final b = blocks[bi];
    final bStart = starts[bi];
    final bEnd = bStart + b.rendered.length;
    final lo = selStart > bStart ? selStart : bStart;
    final hi = selEnd < bEnd ? selEnd : bEnd;
    if (hi <= lo) continue;
    hits.add(
      _BlockHit(
        block: b,
        start: (lo - bStart).clamp(0, b.rendered.length),
        end: (hi - bStart).clamp(0, b.rendered.length),
        partial: lo > bStart || hi < bEnd,
      ),
    );
  }
  return hits;
}

/// 选区 -> Markdown（本模块的唯一入口）。
///
/// [source] 是这条正文的**原始 Markdown**（`ChatRow.text`），[selection] 是用户在
/// 渲染文本上选中的片段（`EditableTextState.selection.textInside(...)`）。
///
/// 规则（对应上游 `buildBlockNodes` / `buildCodeFenceNode` 的序列化口径）：
///   * **整块选中** → 还原该块的结构：代码块带围栏（语言与元信息原样）、标题带
///     `## `、列表项带 `- ` / `1. `（保持原始编号与缩进）、引用带 `> `、分隔线
///     还原成 `---`；
///   * **部分选中** → 只把选中的那一段按纯文本返回（不可能凭半截文字凭空补
///     出正确的围栏或列表结构，硬补反而会造出作者没写的 Markdown）；
///   * 单行代码块的整块选中「提升为围栏代码块」（上游 `feat(ui-primitives):
///     lift single-line code block selections to fenced code`）—— 见
///     [liftSingleLineFences]；
///   * 找不到选区（例如渲染文本与源码口径不一致）→ **退回原样返回选区**，
///     绝不返回空串：引用/复制不能因为解析失配而丢内容。
///
/// [fenceCodeBlocks] 为 true 时，整块选中的代码块输出围栏（默认 true）；
/// 纯文本复制入口把它设成 false 即可得到拍平的文字。
String selectionToMarkdown({
  required String source,
  required String selection,
  bool fenceCodeBlocks = true,
}) {
  final sel = selection.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  if (sel.trim().isEmpty) return '';
  final blocks = parseMarkdownBlocks(source);
  final hits = _locate(blocks, sel);
  if (hits.isEmpty) return sel.trim();

  final parts = <String>[];
  for (final hit in hits) {
    final b = hit.block;
    if (b.kind == MdBlockKind.thematicBreak) {
      // 分隔线渲染成一条横线、没有可选文字；只要选区覆盖到它所在位置就还原。
      parts.add('---');
      continue;
    }
    if (b.rendered.isEmpty) continue;
    if (hit.partial) {
      // 部分选中：只给选中的文字本身（与用户看到的一致）。
      parts.add(b.rendered.substring(hit.start, hit.end).trim());
      continue;
    }
    parts.add(_serializeWholeBlock(b, fenceCodeBlocks: fenceCodeBlocks));
  }
  final out = parts.where((s) => s.trim().isNotEmpty).join('\n\n').trim();
  return out.isEmpty ? sel.trim() : out;
}

/// 整块序列化（上游 `buildBlockNodes` 的分支）。
String _serializeWholeBlock(MdBlock b, {required bool fenceCodeBlocks}) {
  switch (b.kind) {
    case MdBlockKind.fence:
    case MdBlockKind.indentedCode:
      return fenceCodeBlocks ? _fenced(b) : b.rendered;
    case MdBlockKind.heading:
      return '${'#' * b.headingDepth} ${b.rendered}';
    case MdBlockKind.listItem:
      final pad = '  ' * b.indent;
      return '$pad${b.listMarker} ${b.rendered}';
    case MdBlockKind.blockquote:
      return b.rendered
          .split('\n')
          .map((l) => l.isEmpty ? '>' : '> $l')
          .join('\n');
    case MdBlockKind.thematicBreak:
      return '---';
    case MdBlockKind.paragraph:
      // 段落原样回源码：段落里的行内标记（粗体/行内代码/链接）应当保留，
      // 否则「复制为 Markdown」会把作者写的 `**粗体**` 弄丢。
      return b.source.trim();
  }
}

/// 代码块的围栏形态（语言与元信息原样，上游 `buildCodeFenceNode`）：
///   1. 正文里若出现比开栏更长的同字符串，围栏要加长到能容下它；
///   2. 正文末尾的空行**保留在围栏内**（上游 `preserve fence trailing blank lines`）。
String _fenced(MdBlock b) {
  final body = b.rendered;
  var fence = b.fenceFence.isEmpty ? '```' : b.fenceFence;
  final marker = fence[0];
  final runs = RegExp('$marker{3,}').allMatches(body);
  for (final run in runs) {
    if (run.group(0)!.length >= fence.length) {
      fence = run.group(0)!.substring(0, 1) * (run.group(0)!.length + 1);
    }
  }
  final info = <String>[
    if (b.fenceLang.isNotEmpty) b.fenceLang,
    if (b.fenceMeta.isNotEmpty) b.fenceMeta,
  ].join(' ');
  return '$fence$info\n$body\n$fence';
}

/// 上游 `lift single-line code block selections to fenced code` 的对偶：
///
/// 一个**只有一个自然行**的代码块（缩进代码块或围栏内只有一行），复制出去时
/// 若不给围栏，粘到编辑器里会被再解析成行内代码或普通文字。上游因此把这类
/// 选区一律提升为围栏。这里在序列化阶段已经处理（围栏块始终带围栏），
/// 本函数只给「部分选中但整行都在这一块里」的情形做同样的提升。
String liftSingleLineFences(MdBlock b, String picked) {
  if (b.kind != MdBlockKind.indentedCode && b.kind != MdBlockKind.fence) {
    return picked;
  }
  final body = picked.trim();
  if (body.isEmpty || body.contains('\n')) return picked;
  return _fenced(
    MdBlock(
      kind: MdBlockKind.fence,
      source: b.source,
      rendered: body,
      fenceLang: b.fenceLang,
      fenceMeta: b.fenceMeta,
    ),
  );
}

/// 选区 -> 纯文本（保留现在的「复制纯文本」入口）。
///
/// 上游在同一套序列化上加了一个 `Copy as Markdown` 快捷项，**纯文本复制仍在**
/// （`text-interaction.ts` 两条命令并存）。这里同样保留：把结构标记剥掉的版本
/// 就等于渲染文本本身，所以直接返回选区的规范化文本，避免多造一条口径。
String selectionToPlainText(String selection) =>
    selection.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim();

/// 「复制为 Markdown」的菜单项文案。
///
/// 上游把这条命令挂在 `text-interaction` 槽（同一处弹出选区操作），与
/// 「复制为纯文本」并存；文案取自本地化字典，本移植版按同一语义命名。
const String copyAsMarkdownLabel = '复制为 Markdown';

/// 把文本写进剪贴板（选区菜单的「复制为 Markdown」用）。
///
/// 抽成可替换的函数是为了让单测能拦住平台通道：widget 测试里直接调
/// `Clipboard.setData` 会打到真实平台通道。默认实现就是系统剪贴板。
Future<void> Function({required String copyText}) copySelection =
    ({required String copyText}) async {
      await Clipboard.setData(ClipboardData(text: copyText));
    };