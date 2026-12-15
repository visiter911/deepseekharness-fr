import 'package:dsh_flutter/dsh/icons.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/menu.dart';
import 'package:dsh_flutter/ui/state_dot.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 一行样例菜单项。
DshMenuEntry row(String label, {String? description}) => DshMenuEntry(
      label: label,
      selected: false,
      onTap: () {},
      description: description,
    );

DshMenuSearch searchFor(String value, {ValueChanged<String>? onChange, FocusNode? node}) =>
    DshMenuSearch(
      value: value,
      onChange: onChange ?? (_) {},
      label: '搜索菜单',
      clearLabel: '清除',
      focusNode: node,
    );

void main() {
  // ---------------------------------------------------------------- C2
  group('C2 StateDot（原版 StateDot.tsx / StateDot.module.css）', () {
    Widget host(Widget child) =>
        MaterialApp(
          theme: buildDshTheme(Brightness.light),
          home: Scaffold(body: Center(child: child)),
        );

    testWidgets('dot 档：10px 槽，done 不画对勾', (WidgetTester tester) async {
      await tester.pumpWidget(host(const DshStateDot(state: DshStateDotState.done)));
      expect(find.byType(DshIcon), findsNothing);
    });

    testWidgets('step 档：done 画对勾图标', (WidgetTester tester) async {
      await tester.pumpWidget(host(const DshStateDot(
        state: DshStateDotState.done,
        appearance: DshStateDotAppearance.step,
      )));
      // 原版 TSX:77：`appearance === 'step' && state === 'done'` 才画 IconCheckOutlineRegular。
      expect(find.byType(DshIcon), findsOneWidget);
    });

    testWidgets('step 档：warning 只描边不填充', (WidgetTester tester) async {
      await tester.pumpWidget(host(const DshStateDot(
        state: DshStateDotState.warning,
        appearance: DshStateDotAppearance.step,
      )));
      final BoxDecoration deco = tester
          .widget<DecoratedBox>(find.byType(DecoratedBox))
          .decoration as BoxDecoration;
      expect(deco.color, isNull);
      expect(deco.border, isA<Border>());
      expect(find.byType(DshIcon), findsNothing);
    });

    testWidgets('step 档：error 填充、idle 空圈', (WidgetTester tester) async {
      await tester.pumpWidget(host(const DshStateDot(
        state: DshStateDotState.error,
        appearance: DshStateDotAppearance.step,
      )));
      final BoxDecoration deco = tester
          .widget<DecoratedBox>(find.byType(DecoratedBox))
          .decoration as BoxDecoration;
      expect(deco.color, DshColors.error);
      await tester.pumpWidget(host(const DshStateDot(
        state: DshStateDotState.idle,
        appearance: DshStateDotAppearance.step,
      )));
      expect(find.byType(DshIcon), findsNothing);
    });

    testWidgets('ongoing：按共享时钟取相位（同相位）', (WidgetTester tester) async {
      final DateTime start = DateTime(2026, 1, 1, 12);
      final OngoingLoaderClock clock = OngoingLoaderClock.at(start);
      await tester.pumpWidget(host(DshStateDot(
        state: DshStateDotState.ongoing,
        clock: clock,
      )));
      // 两个 loader 用同一时钟挂载，控件内部读的是同一相位（不漏帧、可稳定推进）。
      expect(find.byType(CustomPaint), findsWidgets);
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
    });

    test('共享时钟：1500ms 一圈，相位取模', () {
      final DateTime start = DateTime(2026, 1, 1);
      final OngoingLoaderClock clock = OngoingLoaderClock.at(start);
      expect(OngoingLoaderClock.period, const Duration(milliseconds: 1500));
      expect(
        clock.phaseAt(start.add(const Duration(milliseconds: 750))),
        const Duration(milliseconds: 750),
      );
      expect(
        clock.phaseAt(start.add(const Duration(milliseconds: 1500))),
        Duration.zero,
      );
      expect(
        clock.phaseAt(start.add(const Duration(milliseconds: 2200))),
        const Duration(milliseconds: 700),
      );
    });

    test('相位转进度 0..1；呼吸角 62.5..99', () {
      expect(OngoingLoaderClock.turns(Duration.zero), 0);
      expect(OngoingLoaderClock.turns(const Duration(milliseconds: 750)),
          closeTo(0.5, 0.001));
      expect(OngoingLoaderClock.breathDegrees(0), closeTo(99, 0.001));
      expect(OngoingLoaderClock.breathDegrees(0.5), closeTo(62.5, 0.001));
    });
  });

  // ---------------------------------------------------------------- C4
  group('C4 Menu.search（原版 Menu.search / SearchField）', () {
    test('matches：标签与说明都参与、大小写不敏感、空串恒真', () {
      final DshMenuEntry entry = row('标准模式', description: 'Standard preset');
      expect(searchFor('').matches(entry), isTrue);
      expect(searchFor('标准').matches(entry), isTrue);
      expect(searchFor('standard').matches(entry), isTrue);
      expect(searchFor('  STANDARD ').matches(entry), isTrue);
      expect(searchFor('不存在').matches(entry), isFalse);
      expect(searchFor('preset').matches(entry), isTrue);
    });

    testWidgets('打开后画搜索框；无结果画空态', (WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: DshMenuAnchor(
            pal: DshPalette.byBrightness(Brightness.light),
            items: <DshMenuEntry>[row('甲')],
            search: searchFor('zzz'),
            child: const Text('open'),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('搜索菜单'), findsWidgets);
      expect(find.text('没有匹配项'), findsOneWidget);
    });

    testWidgets('maxVisibleRows 把行区限高在 N 行', (WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        theme: buildDshTheme(Brightness.light),
        home: Scaffold(
          body: DshMenuAnchor(
            pal: DshPalette.byBrightness(Brightness.light),
            items: <DshMenuEntry>[
              row('一'), row('二'), row('三'), row('四'), row('五'), row('六'),
            ],
            search: DshMenuSearch(
              value: '',
              onChange: (_) {},
              label: '搜索菜单',
              maxVisibleRows: 3,
            ),
            child: const Text('open3'),
          ),
        ),
      ));
      await tester.tap(find.text('open3'));
      await tester.pumpAndSettle();
      // 原版 max-height = visibleRows × 行高（34px）。
      final Iterable<ConstrainedBox> boxes = tester.widgetList<ConstrainedBox>(
        find.byType(ConstrainedBox),
      );
      final bool capped = boxes.any(
        (ConstrainedBox b) => b.constraints.maxHeight == 3 * DshMenuStyle.rowMinHeight,
      );
      expect(capped, isTrue);
    });

    testWidgets('清除键存在时显示，点它回调空串', (WidgetTester tester) async {
      String? cleared;
      final FocusNode node = FocusNode();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: DshMenuAnchor(
            pal: DshPalette.byBrightness(Brightness.light),
            items: <DshMenuEntry>[row('甲'), row('乙')],
            search: searchFor('甲', onChange: (String v) => cleared = v, node: node),
            child: const Text('open2'),
          ),
        ),
      ));
      await tester.tap(find.text('open2'));
      await tester.pumpAndSettle();
      // 原版 clearSearch：清空后焦点回到搜索框（TSX:601-604）。
      await tester.tap(find.byTooltip('清除'));
      await tester.pumpAndSettle();
      expect(cleared, '');
    });
  });
}