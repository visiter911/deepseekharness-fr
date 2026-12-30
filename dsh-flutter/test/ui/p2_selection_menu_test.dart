/// P2：选区菜单把 Markdown 交出去（上游 rc.1 #10914）。
///
/// 纯函数口径见 `test/dsh/p2_selection_markdown_test.dart`；这里钉的是**接入点**：
/// 正文行的选区菜单里两条命令拿到的都是还原了结构的 Markdown。
library;

import 'package:dsh_flutter/dsh/composer_quote.dart' show quoteAddLabel;
import 'package:dsh_flutter/dsh/selection_markdown.dart';
import 'package:dsh_flutter/ui/chat_row.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  group('quoteMenuButtons（text-interaction 的两条命令）', () {
    List<ContextMenuButtonItem> build({
      required String selected,
      required String source,
      void Function(String s)? onQuote,
    }) => ChatRowView.quoteMenuButtons(
      selected: selected,
      markdown: selectionToMarkdown(source: source, selection: selected),
      baseItems: const <ContextMenuButtonItem>[],
      onQuote: onQuote ?? (String s) {},
    );

    test('两条命令都在：复制为 Markdown + 引用文本', () {
      final items = build(selected: '正文', source: '正文');
      expect(items.map((i) => i.label).toList(),
          <String>[copyAsMarkdownLabel, quoteAddLabel]);
    });

    test('空选区不追加任何命令（系统菜单照旧）', () {
      final items = build(selected: '   ', source: '正文');
      expect(items, isEmpty);
    });

    test('引用拿到的是带围栏的代码块，不是拍平的正文', () {
      const src = '说明\n\n```dart\nvoid main() {}\n```';
      String? quoted;
      final items = build(
        selected: 'void main() {}',
        source: src,
        onQuote: (String s) => quoted = s,
      );
      items.lastWhere((i) => i.label == quoteAddLabel).onPressed!();
      expect(quoted, '```dart\nvoid main() {}\n```');
    });

    test('复制为 Markdown 写进剪贴板的就是这份 Markdown', () {
      const src = '## 标题';
      String? copied;
      final restore = copySelection;
      addTearDown(() => copySelection = restore);
      copySelection = ({required String copyText}) async {
        copied = copyText;
      };
      final items = build(selected: '标题', source: src);
      items.lastWhere((i) => i.label == copyAsMarkdownLabel).onPressed!();
      expect(copied, '## 标题');
    });

    test('点命令前会收起选区浮层', () {
      final restore = copySelection;
      addTearDown(() => copySelection = restore);
      copySelection = ({required String copyText}) async {};
      var hidden = 0;
      final items = ChatRowView.quoteMenuButtons(
        selected: 'x',
        markdown: 'x',
        baseItems: const <ContextMenuButtonItem>[],
        onQuote: (String s) {},
        hide: () => hidden++,
      );
      for (final i in items) {
        i.onPressed!();
      }
      expect(hidden, 2);
    });
  });
}