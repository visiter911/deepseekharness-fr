/// 量化「流式 Markdown 未闭合围栏/粗体」是否造成高度回跳（真实 MarkdownBody）。
library;
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('MEASURE: 未闭合围栏闭合瞬间的高度回跳', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final ValueNotifier<String> src = ValueNotifier<String>('');
    await tester.pumpWidget(MaterialApp(
      theme: buildDshTheme(Brightness.light),
      home: Scaffold(
        body: SizedBox(
          width: 340,
          child: ValueListenableBuilder<String>(
            valueListenable: src,
            builder: (BuildContext ctx, String v, Widget? _) =>
                MarkdownBody(data: v, selectable: false),
          ),
        ),
      ),
    ));
    await tester.pump();

    // 逐步到达：先散文字、再开围栏（未闭合）、填代码、最后闭合。
    const List<String> chunks = <String>[
      '这是说明文字。\n',
      '```dart\n',
      'void main() {\n',
      '  print("hi");\n',
      '}\n',
      '```\n',
      '结束，并加 **粗体** 与 `行内码`。\n',
    ];
    final StringBuffer acc = StringBuffer();
    final List<double> heights = <double>[];
    for (final String c in chunks) {
      acc.write(c);
      src.value = acc.toString();
      await tester.pump();
      heights.add(tester.getSize(find.byType(MarkdownBody)).height);
    }
    final List<String> deltas = <String>[
      for (int i = 1; i < heights.length; i += 1)
        (heights[i] - heights[i - 1]).toStringAsFixed(1),
    ];
    // ignore: avoid_print
    print('MD2_HEIGHTS=${heights.map((d) => d.toStringAsFixed(1)).join(",")}');
    // ignore: avoid_print
    print('MD2_DELTAS=${deltas.join(",")}');

    // **断言**（不是纯观察）：未闭合围栏/粗体在闭合瞬间**不得造成高度回跳**。
    // 高度只能持平或增长；任何负增量都说明出现了「内容先缩回去再长」的抖动。
    for (int i = 1; i < heights.length; i += 1) {
      expect(heights[i], greaterThanOrEqualTo(heights[i - 1] - 0.5),
          reason: '第 $i 块后高度回退了（${heights[i - 1]} -> ${heights[i]}）');
    }
    // 内容真的渲染进去了（不是空跑）：整段长高远超一行。
    expect(heights.last, greaterThan(heights.first + 80),
        reason: '总高度只长了 ${heights.last - heights.first}px，测量可能没覆盖到围栏');
    // 围栏闭合（第 6 块后）那一刻不得出现**跳变**：增量应与其前后同量级；
    // 若闭合导致整块重排，这里会出现远超正常行高的增量或负数。
    final double closingDelta = heights[5] - heights[4];
    expect(closingDelta, lessThan(40.0),
        reason: '围栏闭合当帧高度突增 ${closingDelta}px（疑似整块重排）');
  });
}
