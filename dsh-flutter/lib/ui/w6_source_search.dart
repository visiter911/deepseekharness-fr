import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';

/// 代码预览里「在文件中查找」的命中：位置区间 + 是否也是当前那一个。
class W6FindMatch {
  const W6FindMatch(this.start, this.end, this.current);

  /// 命中在正文里的起始下标（含）。
  final int start;

  /// 结束下标（不含）。
  final int end;

  /// 是否是「当前匹配项」（原版 `currentMatch`，`source/locales.ts:27`）。
  final bool current;
}

/// 在 [text] 里按 [query] 找全部命中（原版 CodeMirror 搜索面板的同一组开关：
/// 区分大小写 / 整词 / 正则）。
///
/// 纯函数，便于单测；[regexError] 为 true 表示正则写坏了——原版这时面板保留
/// 输入但不给命中，这里同口径返回空表。
class W6FindQuery {
  const W6FindQuery({
    required this.text,
    this.query = '',
    this.matchCase = false,
    this.wholeWord = false,
    this.regexp = false,
  });

  final String text;
  final String query;
  final bool matchCase;
  final bool wholeWord;
  final bool regexp;

  /// 原版 `SELECTED_MATCH_LIMIT = 100_000`（`source/editor.ts`）：全选时最多选这么多。
  static const int selectionLimit = 100000;

  /// 全部命中（按位置升序）。空查询 / 正则非法 -> 空表。
  List<({int start, int end})> matches() {
    if (query.isEmpty) return const <({int start, int end})>[];
    final String source = regexp ? query : RegExp.escape(query);
    // 整词（原版 CodeMirror 的 wholeWord）：只在命中两端**不是**标识字符时保留。
    // 不用 \\b：ECMAScript 的边界把 CJK 也当词字符，`整词` 搜 `整` 会误判；
    // 原版 CodeMirror 的 whole-word 判据同样是 ASCII 标识字符口径。
    final String wrapped = source;
    final RegExp pattern;
    try {
      pattern = RegExp(wrapped, caseSensitive: matchCase, multiLine: true);
    } catch (_) {
      // 正则写坏了：原版面板只报错、不给命中。
      return const <({int start, int end})>[];
    }
    final List<({int start, int end})> out = <({int start, int end})>[];
    for (final RegExpMatch m in pattern.allMatches(text)) {
      if (m.end <= m.start) continue; // 零宽匹配合法但不可选：跳过，避免死循环观感
      if (wholeWord && !_wordBounded(text, m.start, m.end)) continue;
      out.add((start: m.start, end: m.end));
    }
    return out;
  }

  /// 整词判据：命中前后紧邻的字符都不是标识字符（[A-Za-z0-9_]）。
  ///
  /// @param text 全文
  /// @param start 命中起点（含）
  /// @param end 命中终点（不含）
  /// @returns 两端都没有标识字符相邻时 true
  static bool _wordBounded(String text, int start, int end) {
    final bool leftOk = start == 0 || !_isWordChar(text.codeUnitAt(start - 1));
    final bool rightOk = end >= text.length || !_isWordChar(text.codeUnitAt(end));
    return leftOk && rightOk;
  }

  static bool _isWordChar(int codeUnit) {
    final bool digit = codeUnit >= 0x30 && codeUnit <= 0x39;
    final bool upper = codeUnit >= 0x41 && codeUnit <= 0x5A;
    final bool lower = codeUnit >= 0x61 && codeUnit <= 0x7A;
    return digit || upper || lower || codeUnit == 0x5F;
  }
}

/// 文案与工具条 / 搜索面板的成员（本哈希快照仓 `deepseek-harness` 里没有
/// `source-preview.tsx` 的源码，成员的唯一依据是 `_audit/rc2/B-sidebars-settings.md`
/// 的 B-33 / B-34 行与 `source/locales.ts:15-30` 的六条键：find / next /
/// previous / matchCase / wholeWord / regexp / all / partial / selectionLimited）。
/// 与原版 CodeMirror 面板的差别：原版「选择全部匹配项」改选区，这里没有
/// 可编程选区（Flutter 的 SelectableText 选区由用户手势驱动），故只给计数。
///
/// 文案逐字取 `source/locales.ts:15-31`：[W6SourceCopy]。
class W6SourceCopy {
  W6SourceCopy._();

  /// `editor`（`source/locales.ts:13`）：代码预览工具条左端的那一格。
  static const String editor = '代码';

  static const String copy = '复制';
  static const String copied = '已复制';
  static const String copyFailed = '复制失败，请重试';
  static const String search = '在文件中查找';
  static const String find = '查找';
  static const String next = '下一处';
  static const String previous = '上一处';
  static const String all = '选择全部匹配项';
  static const String matchCase = '区分大小写';
  static const String regexp = '正则表达式';
  static const String wholeWord = '整词匹配';
  static const String close = '关闭查找';
  static const String partial = '搜索仅包含已加载内容';
  static const String selectionLimited = '仅选中了前 {count} 个匹配项。';
}

/// 工具条上的两颗按钮：查找 + 复制（24×24、r-sm、label-secondary，
/// `SourceBody.module.css` 的 `.action`）。
class W6SourceActions extends StatelessWidget {
  const W6SourceActions({
    super.key,
    required this.pal,
    required this.onSearch,
    required this.onCopy,
  });

  final DshPalette pal;
  final VoidCallback onSearch;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _action(pal, DshIcons.search, DshIcons.searchVb, W6SourceCopy.search, onSearch),
        const SizedBox(width: 4),
        // 原版 `IconCopyOutlineRegular`；Material 的 copy_outlined 几何相近，
        // 与 `ui/message_actions.dart:105` 的复制钮同一枚。
        _icon(pal, Icons.copy_outlined, W6SourceCopy.copy, onCopy),
      ],
    );
  }

  /// Material 图标那一颗（复制按钮）：原版路径图标在 `DshIcons` 里没有对应项，
  /// 用 Material 的 `copy_outlined`，与 `ui/message_actions.dart:105` 同一枚，
  /// 尺寸仍照原版 `.action` 的 24×24 / 图标 14。
  Widget _icon(DshPalette pal, IconData icon, String label, VoidCallback onTap) {
    return Tooltip(
      message: label,
      waitDuration: const Duration(milliseconds: 500),
      child: Semantics(
        button: true,
        label: label,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: SizedBox(
            width: 24,
            height: 24,
            child: Center(child: Icon(icon, size: 14, color: pal.labelSecondary)),
          ),
        ),
      ),
    );
  }

  Widget _action(DshPalette pal, Path path, List<double> vb, String label, VoidCallback onTap) {
    return Tooltip(
      message: label,
      waitDuration: const Duration(milliseconds: 500),
      child: Semantics(
        button: true,
        label: label,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: SizedBox(
            width: 24,
            height: 24,
            child: Center(
              child: DshIcon(path: path, viewBox: vb, size: 14, color: pal.labelSecondary),
            ),
          ),
        ),
      ),
    );
  }
}

/// 复制正文到剪贴板；返回是否成功（失败时调用方显示 [W6SourceCopy.copyFailed]）。
Future<bool> w6CopyText(String text) async {
  try {
    await Clipboard.setData(ClipboardData(text: text));
    return true;
  } catch (_) {
    return false;
  }
}
