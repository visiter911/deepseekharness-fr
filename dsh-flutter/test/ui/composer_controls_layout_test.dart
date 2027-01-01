/// 输入卡控件行布局回归：六种宽度下发送按钮必须完整可见且在行末。
///
/// 背景（实测缺陷）：360 宽时右组「思考 chip + 模型 chip + 发送」自然宽度
/// 373.3 > 控件行可用宽 344，外层却按 MediaQuery.sizeOf().width <= 420
/// 判 compact（整屏宽而非控件行宽），模型触发器没退图标，于是
/// RenderFlex overflowed by 29 pixels，发送按钮中心 x=365.3 直接跑到屏幕外。
///
/// 这里把判据钉在**实测几何**上：不溢出、且发送按钮 right 距视口右边缘
/// 不超过一个行内边距（8），即确实贴在行末。
library;

import 'package:dsh_flutter/dsh/icons.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_metrics.dart';
import 'package:dsh_flutter/ui/composer_controls.dart';
import 'package:dsh_flutter/ui/menu.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const List<double> _widths = <double>[320, 360, 393, 411, 480, 560];

/// 控件行左右内边距（原版 .row 的 8px）。
const double _rowPadding = 8.0;

Widget _host({
  required double width,
  required List<String> choices,
  String modelName = 'deepseek-chat',
  bool planActive = false,
}) {
  return MaterialApp(
    home: Builder(
      builder: (BuildContext context) {
        final DshPalette pal = DshPalette.of(context);
        return Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              child: ComposerControls(
                pal: pal,
                models: <ModelOption>[ModelOption(id: 'm1', name: modelName)],
                selectedModel: 'm1',
                canSend: true,
                sending: false,
                // 外层已不再做宽度猜测（chat_page 传 false），这里也一样。
                modelCompact: false,
                reasoning: 'none',
                reasoningChoices: choices,
                running: false,
                planActive: planActive,
              ),
            ),
          ),
        );
      },
    ),
  );
}

/// 发送按钮本体（32×32 的 AnimatedContainer，控件行里只有它一个）。
Finder _sendButton() => find.descendant(
      of: find.byType(ComposerControls),
      matching: find.byType(AnimatedContainer),
    );

/// 思考 chip 的 think 图标。
Finder _reasoningIcon() => find.descendant(
      of: find.byType(ComposerControls),
      matching: find.byWidgetPredicate(
        (Widget w) => w is DshIcon && w.path == DshIcons.think,
      ),
    );

/// 读思考等级锚点上的菜单条目（不展开菜单，避免测试宿主里的滚动条冲突）。
///
/// 控件行里只有思考锚点的条目是「无/低/中/高」四档，模型锚点第一项是模型名。
List<DshMenuEntry> _reasoningEntries(WidgetTester tester) {
  for (final Element e in find.byType(DshMenuAnchor).evaluate()) {
    final DshMenuAnchor anchor = e.widget as DshMenuAnchor;
    final List<String> labels = anchor.items
        .map((DshMenuEntry it) => it.label)
        .toList();
    if (labels.isEmpty) continue;
    if (labels.first == '无') return anchor.items;
  }
  return const <DshMenuEntry>[];
}

/// 模型 chip 的数据库图标。
Finder _modelIcon() => find.descendant(
      of: find.byType(ComposerControls),
      matching: find.byWidgetPredicate(
        (Widget w) => w is DshIcon && w.path == DshIcons.dataIcon,
      ),
    );

void main() {
  group('控件行在窄屏不溢出（问题 A）', () {
    for (final double width in _widths) {
      testWidgets('${width.toInt()} 宽：不溢出，发送按钮在行末且完整可见',
          (WidgetTester tester) async {
        tester.view.physicalSize = Size(width, 300);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        // 目录没给能力上限 -> reasoningChoices 只有一项（设备实测就是这样）。
        await tester.pumpWidget(_host(
          width: width,
          choices: const <String>['none'],
        ));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull,
            reason: '${width.toInt()} 宽不该再有 RenderFlex overflow');

        final Rect send = tester.getRect(_sendButton());
        final Offset center = send.center;
        final double gapToRight = width - send.right;

        // 1) 中心不越界：不能像缺陷那样跑到 x=365.3（屏幕只有 360）。
        expect(center.dx, lessThanOrEqualTo(width),
            reason: '${width.toInt()} 宽：发送按钮中心 x=${center.dx} 越界');
        // 2) 完整可见：右边界 <= 视口宽。
        expect(send.right, lessThanOrEqualTo(width),
            reason: '${width.toInt()} 宽：发送按钮 right=${send.right} 被裁');
        expect(send.left, greaterThanOrEqualTo(0.0),
            reason: '${width.toInt()} 宽：发送按钮 left=${send.left} 出了左边');
        // 3) 确实在行末：距右边缘不超过一个行内边距（8）。
        expect(gapToRight, lessThanOrEqualTo(_rowPadding + 0.5),
            reason: '${width.toInt()} 宽：距右边缘 $gapToRight，没贴行末');
        expect(gapToRight, greaterThanOrEqualTo(0.0),
            reason: '${width.toInt()} 宽：距右边缘为负，已被挤出');
        // 4) 尺寸恒为 34×34：没有被压扁。
        // 34 是原版实测值（InputBar.module.css 的 .primary { width:34; height:34 }），
        // 早先这里断言 32 是照旧稿写的，与实现一起错。
        expect(send.width, closeTo(34.0, 0.01));
        expect(send.height, closeTo(34.0, 0.01));
      });
    }
  });

  group('能力上限未配置时思考 chip 仍可见（问题 B）', () {
    testWidgets('reasoningChoices 只有一项时 chip 照样渲染，菜单给全七档',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // 设备实测：所有模型 reasoningCap 都是 none -> reasoningChoices = ['none']。
      await tester.pumpWidget(_host(
        width: 360,
        choices: const <String>['none'],
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 改造前这里 find 不到：if (reasoningChoices.length > 1) 把 chip 藏了。
      expect(_reasoningIcon(), findsOneWidget,
          reason: '能力上限没配置时也必须保留对话内的档位入口');
      expect(_modelIcon(), findsOneWidget);

      // 不真开菜单（MenuAnchor 面板的 SingleChildScrollView 在测试宿主里会与
      // Scrollbar 抢 PrimaryScrollController，属测试环境限制，不是产品缺陷）；
      // 直接读锚点挂在身上的 items：**七档**全部可选（1.9.44 从四档扩展），
      // 超上限的值由内核裁。
      final List<DshMenuEntry> entries = _reasoningEntries(tester);
      expect(entries.length, kAllReasoningLevels.length,
          reason: '菜单应列出全部七档 无/最低/低/中/高/很高/最高');
      for (final String label in <String>['无', '最低', '低', '中', '高', '很高', '最高']) {
        expect(entries.map((DshMenuEntry e) => e.label).toList(), contains(label),
            reason: '菜单缺少档位「$label」');
      }
    });

    testWidgets('目录给了多档时仍按上限裁剪，不列高档位',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(_host(
        width: 360,
        choices: const <String>['none', 'low'],
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(_reasoningIcon(), findsOneWidget);

      final List<DshMenuEntry> entries = _reasoningEntries(tester);
      expect(entries.length, 2, reason: '上限 low 时只列 无/低，不列 中/高');
      expect(entries.map((DshMenuEntry e) => e.label).toList(),
          <String>['无', '低']);
      expect(entries.map((DshMenuEntry e) => e.label).toList(),
          isNot(contains('中')));
      expect(entries.map((DshMenuEntry e) => e.label).toList(),
          isNot(contains('高')));
    });
  });

  group('最挤的组合也不溢出（长模型名 + Plan + 能力未配置）', () {
    for (final double width in <double>[320, 360, 393]) {
      testWidgets('${width.toInt()} 宽 + plan + 长模型名',
          (WidgetTester tester) async {
        tester.view.physicalSize = Size(width, 300);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(_host(
          width: width,
          choices: const <String>['none'],
          modelName: 'deepseek-v4.1-flash-eco',
          planActive: true,
        ));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull,
            reason: '${width.toInt()} 宽最挤组合不该溢出');
        final Rect send = tester.getRect(_sendButton());
        expect(send.right, lessThanOrEqualTo(width));
        expect(width - send.right, lessThanOrEqualTo(_rowPadding + 0.5));
      });
    }
  });

  group('按真实链路宽度（屏幕 -> 输入卡 -> 控件行）也不溢出', () {
    // 真机链路：屏幕宽 -> ChatMetrics（cardMaxWidth / sideClearance）->
    // 输入卡宽度 -> 控件行可用宽（再减掉行内边距 8+8）。
    // 360 屏时卡片实际只有 328 宽、控件行可用 312，比拿屏幕宽当门限的旧判定紧得多，
    // 所以这条链路必须一起钉住。
    for (final double screen in _widths) {
      testWidgets('${screen.toInt()} 屏对应的卡片宽', (WidgetTester tester) async {
        final ChatMetrics metrics = ChatMetrics.forWidth(screen);
        final double byMax = metrics.cardMaxWidth;
        final double byScreen = screen - 2 * metrics.sideClearance;
        final double card = byMax < byScreen ? byMax : byScreen;
        tester.view.physicalSize = Size(screen, 300);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(_host(
          width: card,
          choices: const <String>['none'],
        ));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull,
            reason: '${screen.toInt()} 屏 / 卡片 ${card.toStringAsFixed(1)} 不该溢出');

        final Rect send = tester.getRect(_sendButton());
        expect(send.right, lessThanOrEqualTo(card));
        expect(card - send.right, lessThanOrEqualTo(_rowPadding + 0.5),
            reason: '${screen.toInt()} 屏：发送按钮没贴在卡片行末');
      });
    }
  });

  group('七档文案与内核一致', () {
    test('reasoningLabelOf 覆盖七档', () {
      expect(reasoningLabelOf('none'), '无');
      expect(reasoningLabelOf('minimal'), '最低');
      expect(reasoningLabelOf('low'), '低');
      expect(reasoningLabelOf('medium'), '中');
      expect(reasoningLabelOf('high'), '高');
      expect(reasoningLabelOf('xhigh'), '很高');
      expect(reasoningLabelOf('max'), '最高');
    });
  });
}
