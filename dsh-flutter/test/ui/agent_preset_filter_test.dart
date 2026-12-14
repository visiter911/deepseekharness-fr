/// 「开发者工具偏好关闭时隐藏 PTC / 极简」的两处消费点。
///
/// 原版判据（dsh-client-ui-agent-preset）：
///   * 新任务胶囊 AgentPresetSeat.tsx:105-108
///     `state.options.filter(option => developerTools || !requiresCodingTools(option))`
///   * 设置页卡片列表 AgentPresetSection.tsx:106-107
///     `rows.filter(row => isBuiltInPreset(row) === builtIn
///       && (developerTools || !requiresCodingTools(row)))`
///   * 偏好来源 dsh-client-ui-settings/src/developer-tools-settings.ts:5,14-16
///     （`ui-settings.enabled`，schema 默认 true）。
///
/// 本仓新任务胶囊的**菜单条目**也走同一判据：AgentPresetChip 接一个
/// developerTools 开关（默认 true = 原版 schema 默认，四档全出）。
library;

import 'package:dsh_flutter/dsh/developer_tools.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/agent_preset.dart';
import 'package:dsh_flutter/ui/menu.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const List<String> _allPresets = <String>[
  'standard',
  'ptc',
  'minimal',
  'cordis',
];

const Map<String, String> _labels = <String, String>{
  'standard': '标准模式',
  'ptc': 'PTC 模式',
  'minimal': '极简模式',
  'cordis': '创造模式',
};

Widget _host({
  required List<String> presets,
  required bool developerTools,
}) {
  return MaterialApp(
    home: Builder(
      builder: (BuildContext context) {
        final DshPalette pal = DshPalette.of(context);
        return Scaffold(
          body: Center(
            child: AgentPresetChip(
              pal: pal,
              presets: presets,
              current: 'standard',
              labels: _labels,
              developerTools: developerTools,
            ),
          ),
        );
      },
    ),
  );
}

void main() {
  group('新任务胶囊的预设菜单（AgentPresetSeat.tsx:105-108）', () {
    testWidgets('偏好开启：四档全出', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        presets: _allPresets,
        developerTools: true,
      ));
      await tester.pumpAndSettle();
      // 同一份断言见下一个用例的 items 读取：这里先确认 chip 渲染出来了。
      expect(find.byType(AgentPresetChip), findsOneWidget);
    });

    testWidgets('偏好关闭：菜单里没有 PTC / 极简（只留 standard / cordis）',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        presets: _allPresets,
        developerTools: false,
      ));
      await tester.pumpAndSettle();

      // 读锚点挂在身上的 items（不真开面板：MenuItem 面板在测试宿主里
      // 会与 Scrollbar 抢 PrimaryScrollController，同既有测试的处理）。
      final DshMenuAnchor anchor = tester.widget<DshMenuAnchor>(
        find.byType(DshMenuAnchor),
      );
      final List<String> labels = anchor.items
          .map((DshMenuEntry it) => it.label)
          .toList();
      expect(labels, <String>['标准模式', '创造模式']);
      expect(labels, isNot(contains('PTC 模式')));
      expect(labels, isNot(contains('极简模式')));
    });

    testWidgets('偏好开启：菜单仍给四档', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        presets: _allPresets,
        developerTools: true,
      ));
      await tester.pumpAndSettle();
      final DshMenuAnchor anchor = tester.widget<DshMenuAnchor>(
        find.byType(DshMenuAnchor),
      );
      expect(
        anchor.items.map((DshMenuEntry it) => it.label).toList(),
        <String>['标准模式', 'PTC 模式', '极简模式', '创造模式'],
      );
    });
  });

  group('判据本身（settings-store.ts:53-55 与 display.ts:53-55）', () {
    test('内置 ptc/minimal 需要 Coding Tools；standard/cordis 不需要', () {
      expect(requiresCodingTools('ptc'), isTrue);
      expect(requiresCodingTools('minimal'), isTrue);
      expect(requiresCodingTools('standard'), isFalse);
      expect(requiresCodingTools('cordis'), isFalse);
    });

    test('发布了 name 的自定义预设永远不需要（即使 id 是 ptc）', () {
      expect(requiresCodingTools('ptc', hasPublishedName: true), isFalse);
    });

    test('偏好关闭时只隐藏这两档，其余顺序不变', () {
      expect(
        visibleAgentPresetIds(_allPresets, developerTools: false),
        <String>['standard', 'cordis'],
      );
    });
  });

  group('设置页卡片列表同一判据（AgentPresetSection.tsx:106-107）', () {
    test('过滤后的 id 与胶囊一致（两处必须同源）', () {
      for (final bool developerTools in <bool>[true, false]) {
        expect(
          visibleAgentPresetIds(_allPresets, developerTools: developerTools),
          developerTools ? _allPresets : <String>['standard', 'cordis'],
        );
      }
    });
  });

  group('偏好默认值（developer-tools-settings.ts:14-16 / 内核同一字段）', () {
    test('原版 schema 默认 true；内核 defaults 是 false（更该隐藏）', () {
      expect(developerToolsDefaultEnabled, isTrue);
      // 内核那侧：dsh-core-cpp/src/settings/endpoints.cc:381-384 默认 false。
      // 客户端读到 false 就直接按 false 过滤，不等价于「缺值回落 true」。
      expect(developerToolsNamespace, 'ui-settings');
      expect(developerToolsEnabledKey, 'enabled');
    });
  });
}
