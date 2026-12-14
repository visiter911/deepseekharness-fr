import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/plugin_inventory_presets.dart';
import 'package:dsh_flutter/ui/plugin_client_sync.dart';
import 'package:dsh_flutter/ui/preset_guide_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

AgentPresetGroup presetGroup(String id, List<AgentPresetRow> rows, {bool isDefault = false, String? broken}) =>
    AgentPresetGroup(id: id, isDefault: isDefault, broken: broken, displayName: id, rows: rows);

AgentPresetRow presetRow(String module,
    {bool? enabled, String? phase, Object? title}) =>
    AgentPresetRow(
      moduleName: module,
      enabled: enabled,
      fiberPhase: phase,
      title: title,
    );

void main() {
  group('会话插件投影（PluginInventorySettingsTab.tsx:110-319）', () {
    final AgentPresetGroup standard = presetGroup('standard', <AgentPresetRow>[
      presetRow('@deepseek-ai/dsh-host-browser', enabled: true, phase: 'active', title: 'Browser'),
      presetRow('@deepseek-ai/dsh-host-terminal', enabled: false),
    ], isDefault: true);
    final AgentPresetGroup minimal = presetGroup('minimal', <AgentPresetRow>[
      presetRow('@deepseek-ai/dsh-host-browser', enabled: false),
      presetRow('@deepseek-ai/dsh-host-schedule', enabled: true, phase: 'pending', title: 'Schedule'),
    ]);
    final List<AgentPresetGroup> presets = <AgentPresetGroup>[standard, minimal];

    test('fallbackPreset：默认优先，否则第一个', () {
      expect(fallbackPreset(presets)!.id, 'standard');
      final AgentPresetGroup none = presetGroup('a', const <AgentPresetRow>[]);
      expect(fallbackPreset(<AgentPresetGroup>[none])!.id, 'a');
      expect(fallbackPreset(const <AgentPresetGroup>[]), isNull);
    });

    test('presetLabel：默认加「（默认）」、坏掉加「（加载失败）」', () {
      expect(presetLabel(standard), 'standard（默认）');
      expect(presetLabel(minimal), 'minimal');
      expect(presetLabel(presetGroup('x', const <AgentPresetRow>[], broken: 'boom')), 'x（加载失败）');
    });

    test('presetProviders 只收 enabled 的行，按模块名归组', () {
      final Map<String, List<AgentPresetGroup>> providers = presetProviders(presets);
      expect(providers.containsKey('@deepseek-ai/dsh-host-browser'), isTrue);
      expect(providers['@deepseek-ai/dsh-host-browser'], hasLength(1));
      expect(providers['@deepseek-ai/dsh-host-browser']!.first.id, 'standard');
      expect(providers.containsKey('@deepseek-ai/dsh-host-terminal'), isFalse);
    });

    test('行标题回退到短模块名、entryId 只在不同于标题时显示', () {
      expect(presetRow('@deepseek-ai/dsh-host-browser').displayTitle, 'browser');
      final AgentPresetRow withId = AgentPresetRow(
        moduleName: 'm',
        entryId: 'include:m',
        enabled: true,
      );
      expect(withId.displayTitle, 'm');
      expect(withId.idAddsToTitle, isFalse);
      final AgentPresetRow otherId = AgentPresetRow(
        moduleName: 'm',
        entryId: 'other',
        enabled: true,
      );
      expect(otherId.idAddsToTitle, isTrue);
    });

    test('搜索匹配 + 其它预设里的匹配数', () {
      expect(selectedRows(standard, ''), hasLength(2));
      expect(selectedRows(standard, 'terminal'), hasLength(1));
      expect(selectedRows(minimal, 'terminal'), isEmpty);
      final List<AgentPresetGroup> others = otherPresetMatches(presets, standard, 'schedule');
      expect(others.single.id, 'minimal');
      expect(otherMatchCount(others, 'schedule'), 1);
      expect(matchesInOtherPresetsText(3), '其他预设中还有 3 个匹配：');
      expect(otherPresetMatches(presets, standard, ''), isEmpty);
    });

    test('展开状态与「什么都没有」', () {
      expect(inventoryGroupOpen(presetOpen: true, globalOpen: false, searching: false),
          (preset: true, global: false));
      expect(inventoryGroupOpen(presetOpen: false, globalOpen: false, searching: true),
          (preset: true, global: true));
      expect(inventoryNothingMatches(searching: true, globalCount: 0, selectedRowCount: 0, otherMatches: 0), isTrue);
      expect(inventoryNothingMatches(searching: false, globalCount: 0, selectedRowCount: 0, otherMatches: 0), isFalse);
      expect(inventoryNothingMatches(searching: true, globalCount: 1, selectedRowCount: 0, otherMatches: 0), isFalse);
    });

    test('快照解析：没有 agentPresets 就整组不渲染', () {
      expect(PluginInventorySnapshot.fromJson(<String, dynamic>{'entries': <Object?>[]}).presets, isEmpty);
      final PluginInventorySnapshot withPresets = PluginInventorySnapshot.fromJson(<String, dynamic>{
        'agentPresets': <Object?>[
          <String, dynamic>{'id': 'standard', 'isDefault': true, 'rows': <Object?>[
            <String, dynamic>{'moduleName': 'm', 'enabled': true, 'fiberPhase': 'active'},
          ]},
        ],
      });
      expect(withPresets.presets.single.id, 'standard');
      expect(withPresets.presets.single.rows.single.enabled, isTrue);
    });
  });
  group('本页面插件同步（PluginInventorySettingsTab.tsx:429-442）', () {
    test('没有任何状态时不画', () {
      expect(PluginClientSyncState.idle.visible, isFalse);
    });

    test('解析 {syncing, failures[]}', () {
      final PluginClientSyncState state = PluginClientSyncState.fromJson(<String, dynamic>{
        'syncing': true,
        'failures': <Object?>[
          <String, dynamic>{'id': 'pkg-a', 'message': 'boom'},
        ],
      });
      expect(state.visible, isTrue);
      expect(state.syncing, isTrue);
      expect(state.failures.single.id, 'pkg-a');
      expect(state.failures.single.message, 'boom');
    });

    testWidgets('失败块显示句子、逐条错误与重试键', (WidgetTester tester) async {
      var retried = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: PluginClientSyncNotice(
            state: const PluginClientSyncState(
              failures: <PluginClientSyncFailure>[
                PluginClientSyncFailure(id: 'pkg-a', message: 'boom'),
              ],
            ),
            onRetry: () => retried++,
          ),
        ),
      ));
      expect(find.text(PluginClientSyncCopy.failed), findsOneWidget);
      expect(find.text('pkg-a: boom'), findsOneWidget);
      expect(find.text(PluginClientSyncCopy.retry), findsOneWidget);
      await tester.tap(find.text(PluginClientSyncCopy.retry));
      expect(retried, 1);
    });

    testWidgets('同步中显示一行且重试键禁用', (WidgetTester tester) async {
      var retried = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: PluginClientSyncNotice(
            state: const PluginClientSyncState(
              syncing: true,
              failures: <PluginClientSyncFailure>[
                PluginClientSyncFailure(id: 'x', message: 'y'),
              ],
            ),
            onRetry: () => retried++,
          ),
        ),
      ));
      expect(find.text(PluginClientSyncCopy.syncing), findsOneWidget);
      await tester.tap(find.text(PluginClientSyncCopy.retry));
      expect(retried, 0);
    });
  });
  group('预设指南对话框（PresetGuideDialog.tsx:87-159）', () {
    testWidgets('默认开在「模式说明」，切到「如何使用」显示示例任务', (WidgetTester tester) async {
      late BuildContext captured;
      await tester.pumpWidget(MaterialApp(
        home: Builder(builder: (BuildContext context) {
          captured = context;
          return const SizedBox.shrink();
        }),
      ));
      showDialog<void>(
        context: captured,
        builder: (BuildContext ctx) => PresetGuideDialog(
          pal: DshPalette.of(ctx),
          guide: kPresetGuides['standard']!,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('标准模式'), findsOneWidget);
      expect(find.text(PresetGuideCopy.modeExplanation), findsOneWidget);
      expect(find.text('工作方式'), findsOneWidget);
      expect(find.text('示例任务'), findsNothing);
      await tester.tap(find.text(PresetGuideCopy.howToUse));
      await tester.pumpAndSettle();
      expect(find.text('示例任务'), findsNWidgets(2));
      expect(find.text('修复一个问题'), findsOneWidget);
    });
  });
}