import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/dsh_switch.dart';
import 'package:dsh_flutter/ui/settings/subagent_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 「子智能体」设置页的 widget 证据。
///
/// 本机内核没有子智能体运行时，也没有 subagent /
/// subagent-model-selection-settings 这两个设置命名空间，所以这个 section 是
/// **纯只读**的：它不接 DshClient、不发任何 RPC。测试因此不需要假客户端 ——
/// 「一个 RPC 都没发」这件事是构造上成立的，用「没有 client 入参」直接证明。
///
/// 断言的都是原版定义过的行为，不是自创的：
/// - 文案逐字取自 locales.ts:64-100 的 zh 字典（子智能体 / 设置子智能体的递归
///   层级、数量和模型。 / 运行限制 / 最大递归深度 / 子智能体并行数量上限 /
///   模型选择 / 允许 Agent 为子智能体选择模型 / 该插件当前未加载，暂时无法配置。
///   / 保存）；
/// - 字段值来自宿主默认值 maxDepth=1 / maxActiveSubagents=8
///   （dsh-subagent/src/index.ts:197）；
/// - 深度说明是一张两行示例表：0 = 禁用子智能体、1 = 仅允许主 Agent 创建子智能体
///   （SubagentLimitsFields.tsx:28-39）＋ 一句「工具自己的上限优先」（:40）；
/// - 容量说明是 locales.ts:83 那一整句；
/// - 开关默认关（model-selection-settings.ts:46），开关「关」时下方说明走
///   subagentModelSelectionOff（SubagentModelSelectionFields.tsx:73-75）；
/// - 没有输入框：原版这里是 input，但本机 writable 恒假，禁用态在这里画成
///   只读文本，所以不该出现任何可编辑控件；
/// - 保存按钮存在但禁用（原版 SettingsForm 在 available=false 时其实不画
///   footer，打平这条差异是故意的，见文件头差异 4）。

/// 页面上可读文本（Text 的所有 data/span，掠一遍即可）。
String _texts(WidgetTester tester) {
  final List<String> parts = <String>[
    for (final Text w in tester.widgetList<Text>(find.byType(Text)))
      w.data ?? w.textSpan?.toPlainText() ?? '',
  ];
  return parts.join('|');
}

Future<void> _pump(
  WidgetTester tester, {
  bool hostDefaultsAbsent = true,
  Size size = const Size(400, 1400),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext ctx) => SubagentSection(
            pal: DshPalette.of(ctx),
            hostDefaultsAbsent: hostDefaultsAbsent,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}
void main() {
  group('页面骨架与文案', () {
    testWidgets('标题 / 简介 / 两个 section 标题全部按原版文案渲染', (
      WidgetTester tester,
    ) async {
      await _pump(tester);
      final String text = _texts(tester);
      // index.ts:89 的 nav label、SubagentCard.tsx:27 的 summary 文案、
      // SubagentCard.tsx:35 与 :44 的两个 h3。
      expect(text.contains('子智能体'), isTrue);
      expect(text.contains('设置子智能体的递归层级、数量和模型。'), isTrue);
      expect(text.contains('运行限制'), isTrue);
      expect(text.contains('模型选择'), isTrue);
    });

    testWidgets('本机缺能力时画原版 unavailable 文案 + 本机事实说明', (
      WidgetTester tester,
    ) async {
      await _pump(tester);
      final String text = _texts(tester);
      // locales.ts:68 的 unavailable，逐字。
      expect(text.contains('该插件当前未加载，暂时无法配置。'), isTrue);
      // 原版没有这一行；它必须存在，否则用户会以为可以填。
      expect(text.contains('既没有子智能体运行时'), isTrue);
      expect(text.contains('subagent-model-selection-settings'), isTrue);
    });

    testWidgets('hostDefaultsAbsent=false 时不画那两行提示（为将来接线留的分支）', (
      WidgetTester tester,
    ) async {
      await _pump(tester, hostDefaultsAbsent: false);
      final String text = _texts(tester);
      expect(text.contains('该插件当前未加载，暂时无法配置。'), isFalse);
      expect(text.contains('既没有子智能体运行时'), isFalse);
      // 形状仍然在。
      expect(text.contains('最大递归深度'), isTrue);
    });
  });
  group('运行限制字段', () {
    testWidgets('两个字段标签 + 宿主默认值 1 / 8 都可见', (WidgetTester tester) async {
      await _pump(tester);
      final String text = _texts(tester);
      expect(text.contains('最大递归深度'), isTrue);
      expect(text.contains('子智能体并行数量上限'), isTrue);
      // dsh-subagent/src/index.ts:197 的两个默认值。
      expect(text.contains('1'), isTrue);
      expect(text.contains('8'), isTrue);
    });

    testWidgets('没有可编辑控件：本机 writable 恒假，值只能只读展示', (
      WidgetTester tester,
    ) async {
      await _pump(tester);
      expect(find.byType(EditableText), findsNothing);
      expect(find.byType(TextField), findsNothing);
      // 只读值控件本身在。
      expect(find.byType(SubagentReadOnlyInput), findsNWidgets(2));
    });

    testWidgets('深度说明展开后是一张两行示例表 + 工具上限优先那句', (
      WidgetTester tester,
    ) async {
      await _pump(tester);
      // 默认收起：这两句原版也在 DOM 里但没有可见面，这里完全不在树里。
      expect(find.byType(SubagentDepthTable), findsNothing);
      expect(_texts(tester).contains('禁用子智能体'), isFalse);

      // 点第一个信息按钮（深度）展开。
      await tester.tap(find.byType(SubagentInfoButton).first);
      await tester.pump();

      expect(find.byType(SubagentDepthTable), findsOneWidget);
      final String text = _texts(tester);
      // SubagentLimitsFields.tsx:28-39 的两行表 + locales.ts:77/:78/:79/:80。
      expect(text.contains('限制 Agent 创建子智能体的递归层级。'), isTrue);
      expect(text.contains('禁用子智能体'), isTrue);
      expect(text.contains('仅允许主 Agent 创建子智能体'), isTrue);
      expect(
        text.contains('如果某个工具单独设置了最大递归深度，以该工具的设置为准。'),
        isTrue,
      );
    });

    testWidgets('容量说明展开后是 locales.ts:83 那一整句', (WidgetTester tester) async {
      await _pump(tester);
      expect(_texts(tester).contains('主 Agent 不计入'), isFalse);

      await tester.tap(find.byType(SubagentInfoButton).last);
      await tester.pump();

      final String text = _texts(tester);
      expect(
        text.contains('同一主 Agent 下，所有递归层级同时存活的子智能体总数，主 Agent 不计入。'),
        isTrue,
      );
      expect(text.contains('达到上限时，新的启动请求会被拒绝。'), isTrue);
      // 容量说明里没有示例表（原版只有一句）。
      expect(find.byType(SubagentDepthTable), findsNothing);
    });

    testWidgets('信息按钮再点一次收起', (WidgetTester tester) async {
      await _pump(tester);
      await tester.tap(find.byType(SubagentInfoButton).first);
      await tester.pump();
      expect(find.byType(SubagentDepthTable), findsOneWidget);
      await tester.tap(find.byType(SubagentInfoButton).first);
      await tester.pump();
      expect(find.byType(SubagentDepthTable), findsNothing);
    });
  });
  group('模型选择', () {
    testWidgets('开关默认关、下方说明走「关闭后」那一句', (WidgetTester tester) async {
      await _pump(tester);
      final String text = _texts(tester);
      expect(text.contains('允许 Agent 为子智能体选择模型'), isTrue);
      expect(
        text.contains('关闭后，子智能体使用配置的默认模型或继承父 Agent 的模型；已选模型会保留。'),
        isTrue,
      );
      expect(text.contains('仅影响新会话。'), isFalse);
    });

    testWidgets('开关是禁用态（原版 disabled 判据 !writable || saving）', (
      WidgetTester tester,
    ) async {
      await _pump(tester);
      final DshSwitch sw = tester.widget<DshSwitch>(find.byType(DshSwitch));
      expect(sw.value, isFalse);
      expect(sw.onChanged, isNull, reason: '本机没有可写字段，开关必须禁用');
    });

    testWidgets('enabled=true 时说明换成 subagentModelSelectionChoose（原版三元）', (
      WidgetTester tester,
    ) async {
      // 本机运行期恒 false，但分支必须真实可用，否则将来接线时文案会错。
      // 直接渲染字段组件（而不是整页）走 true 分支。
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (BuildContext ctx) =>
                  subagentModelSelectionFields(DshPalette.of(ctx), true),
            ),
          ),
        ),
      );
      await tester.pump();
      final String text = _texts(tester);
      expect(
        text.contains(
          '开启后，Agent 可以从下方授权模型中，为每个子智能体选择提供方、模型和推理强度。',
        ),
        isTrue,
      );
      expect(text.contains('仅影响新会话。'), isTrue);
      expect(
        text.contains('关闭后，子智能体使用配置的默认模型或继承父 Agent 的模型；已选模型会保留。'),
        isFalse,
      );
      // 即便走 true 分支，开关仍然禁用（没有可写字段）。
      final DshSwitch sw = tester.widget<DshSwitch>(find.byType(DshSwitch));
      expect(sw.value, isTrue);
      expect(sw.onChanged, isNull);
    });

    testWidgets('关分支下不画模型列表：没有 fieldset / 没有 Checkbox', (
      WidgetTester tester,
    ) async {
      await _pump(tester);
      // SubagentModelSelectionFields.tsx:77-122 的整块只在 enabled 时渲染：
      // 关分支既没有逐路由勾选框，也没有「Agent 可选择的模型」这个 legend。
      expect(find.byType(Checkbox), findsNothing);
      expect(_texts(tester).contains('Agent 可选择的模型'), isFalse);
    });
  });

  group('footer', () {
    testWidgets('保存按钮存在且整块 0.4 透明（.save:disabled 的 opacity）', (
      WidgetTester tester,
    ) async {
      await _pump(tester);
      expect(_texts(tester).contains('保存'), isTrue);
      final Iterable<Opacity> all = tester.widgetList<Opacity>(
        find.byType(Opacity),
      );
      expect(all.any((Opacity o) => o.opacity == 0.4), isTrue);
    });

    testWidgets('不画「保存中…」这种只属于写入态的文案', (WidgetTester tester) async {
      await _pump(tester);
      expect(_texts(tester).contains('保存中…'), isFalse);
    });
  });
  group('subagentLimitsColumns（照 .limits 的 auto-fit 公式）', () {
    test('内容区够窄时只有 1 列（手机竖屏）', () {
      // 320 宽屏减去设置页左右各 16 的内边距 = 288。
      expect(subagentLimitsColumns(288), 1);
      expect(subagentLimitsColumns(235), 1);
      // 恰好 220：一列放得下，两列要 220+16+220=456，放不下。
      expect(subagentLimitsColumns(220), 1);
    });

    test('宽屏按 220 最小列宽 + 16 gap 折算列数', () {
      // 456 = 220 + 16 + 220 -> 2 列。
      expect(subagentLimitsColumns(456), 2);
      expect(subagentLimitsColumns(700), 3);
      // 220+16+220+16+220 = 692 -> 3 列；691 -> 2 列。
      expect(subagentLimitsColumns(692), 3);
      expect(subagentLimitsColumns(691), 2);
    });

    test('边界值不返回 0 列', () {
      expect(subagentLimitsColumns(0), 1);
      expect(subagentLimitsColumns(-100), 1);
      expect(subagentLimitsColumns(1), 1);
    });
  });

  group('subagentLimitAccepts（原版 limitField 的判据）', () {
    test('下限：maxDepth 允许 0，maxActiveSubagents 从 1 起', () {
      expect(subagentLimitAccepts(0, subagentMaxDepthMinimum), isTrue);
      expect(subagentLimitAccepts(-1, subagentMaxDepthMinimum), isFalse);
      expect(subagentLimitAccepts(0, subagentMaxActiveMinimum), isFalse);
      expect(subagentLimitAccepts(1, subagentMaxActiveMinimum), isTrue);
    });

    test('null 不接受（空草稿是 clear，不是 set）', () {
      expect(subagentLimitAccepts(null, subagentMaxDepthMinimum), isFalse);
    });

    test('安全整数上界之外的数不接受（Number.isSafeInteger 的边界）', () {
      // 2^53 - 1 = 9007199254740991 是最后一个安全整数。
      expect(subagentLimitAccepts(9007199254740991, 1), isTrue);
      expect(subagentLimitAccepts(9007199254740992, 1), isFalse);
    });

    test('宿主默认值本身必须合法', () {
      expect(
        subagentLimitAccepts(
          subagentHostDefaultMaxDepth,
          subagentMaxDepthMinimum,
        ),
        isTrue,
      );
      expect(
        subagentLimitAccepts(
          subagentHostDefaultMaxActiveSubagents,
          subagentMaxActiveMinimum,
        ),
        isTrue,
      );
    });
  });
  group('常量与原版逐字对齐', () {
    test('文案常量逐字等于 locales.ts 的 zh 值', () {
      // locales.ts:72-77。
      expect(subagentTitleText, '子智能体');
      expect(subagentDescriptionText, '设置子智能体的递归层级、数量和模型。');
      expect(subagentLimitsTitleText, '运行限制');
      expect(subagentMaxDepthText, '最大递归深度');
      expect(subagentDepthHelpLabelText, '最大递归深度说明');
      expect(subagentDepthHelpText, '限制 Agent 创建子智能体的递归层级。');
      expect(subagentDepthZeroText, '禁用子智能体');
      expect(subagentDepthOneText, '仅允许主 Agent 创建子智能体');
      // locales.ts:86-89。
      expect(subagentModelSelectionTitleText, '模型选择');
      expect(subagentModelSelectionToggleText, '允许 Agent 为子智能体选择模型');
    });

    test('字段名与宿主 subagent 设置分节的键一致', () {
      // subagent-limits-card-controller.ts:11-12。
      expect(subagentMaxDepthField, 'maxDepth');
      expect(subagentMaxActiveField, 'maxActiveSubagents');
    });

    test('字段 id 与 SubagentLimitsFields.tsx 逐字一致', () {
      expect(subagentDepthFieldId, 'plugin-config-subagent-depth');
      expect(subagentCapacityFieldId, 'plugin-config-subagent-capacity');
    });

    test('下限与宿主默认值与原版一致', () {
      expect(subagentMaxDepthMinimum, 0);
      expect(subagentMaxActiveMinimum, 1);
      expect(subagentHostDefaultMaxDepth, 1);
      expect(subagentHostDefaultMaxActiveSubagents, 8);
    });
  });

  group('配色换算', () {
    test('bg-layer-3 亮色取纯白、暗色取 modulePlatform（n800）', () {
      expect(subagentLayerThree(DshPalette.byBrightness(Brightness.light)), DshColors.nb00);
      expect(
        subagentLayerThree(DshPalette.byBrightness(Brightness.dark)),
        DshPalette.byBrightness(Brightness.dark).modulePlatform,
      );
    });

    test('错误色按 design-platform.css 的 red-600 / red-400 取', () {
      expect(subagentErrorLight, const Color(0xFFEC1313));
      expect(subagentErrorDark, const Color(0xFFF25A5A));
    });
  });
}
