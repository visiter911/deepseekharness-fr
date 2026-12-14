/// 步骤行（「四叶草 + 正在分析请求 / 正在读取文件 …」）可展开的证据。
///
/// 原版依据（packages/client/ui-chat/src/client/chat/）：
///   * ChatGroupSeat.tsx:138 `const { expanded: open, setExpanded: setOpen } = useDisclosure()`
///     —— 展开态归 group seat 自己，不是外部传进来的；
///   * ChatGroupSeat.tsx:117-118 `<button ... aria-expanded={open} onClick={... toggle()}>`
///     —— 标题整行是按钮，**没有任何 running 门控**，流式中照样能点；
///   * ChatGroupSeat.tsx:199-205 `data-step-process-body` —— 展开后是成员行容器；
///   * ChatGroupSeat.module.css:98-100 `.title[aria-expanded="true"] { padding-bottom: 8px }`；
///   * ChatGroupSeat.module.css:52-96 箭头常驻、仅 aria-expanded/hover/focus 时可见。
library;

import 'package:dsh_flutter/ui/step_process_row.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _host(Widget row) => MaterialApp(
      home: Scaffold(body: Center(child: row)),
    );

void main() {
  testWidgets('流式期间（preparing=false）点标题可以展开正文，再点折回', (WidgetTester tester) async {
    await tester.pumpWidget(_host(
      const StepProcessRow(
        activity: StepActivity.read,
        body: Text('工具明细'),
      ),
    ));
    await tester.pump();
    expect(find.text('正在读取文件'), findsOneWidget);
    expect(find.text('工具明细'), findsNothing, reason: '初始应当折叠');

    await tester.tap(find.text('正在读取文件'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('工具明细'), findsOneWidget, reason: '流式期间也必须能点开');

    await tester.tap(find.text('正在读取文件'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('工具明细'), findsNothing, reason: '再点应当折回');
  });

  testWidgets('没有正文时不可点（原版 expandable=false 不绑 onClick）', (WidgetTester tester) async {
    await tester.pumpWidget(_host(
      const StepProcessRow(activity: StepActivity.thinking),
    ));
    await tester.pump();
    expect(find.text('正在分析请求'), findsOneWidget);
    // 不可展开时不应画出箭头（否则等于骗用户去点）。
    expect(find.byType(InkWell), findsNothing);
    await tester.tap(find.text('正在分析请求'), warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('正在分析请求'), findsOneWidget);
  });

  testWidgets('受控模式：open/onTap 由调用方给定时听调用方', (WidgetTester tester) async {
    bool open = false;
    late StateSetter setOuter;
    await tester.pumpWidget(_host(
      StatefulBuilder(builder: (BuildContext context, StateSetter setState) {
        setOuter = setState;
        return StepProcessRow(
          activity: StepActivity.commands,
          open: open,
          onTap: () => setOuter(() => open = !open),
          body: const Text('命令明细'),
        );
      }),
    ));
    await tester.pump();
    expect(find.text('命令明细'), findsNothing);
    await tester.tap(find.text('正在运行命令'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('命令明细'), findsOneWidget);
  });
}
