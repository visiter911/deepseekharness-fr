import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/plugin_inventory_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 「内置插件列表」section 的 widget 证据。
///
/// 数据面照 dsh-core-cpp/src/plugins/inventory.cc 的真实返回造：
/// managementAvailable 恒 false、entries 里每条是
/// {entryId, moduleName, meta:{title,description}, enabled, fiberPhase[, diagnostic]}，
/// 且**没有** agentPresets。测试因此必须挡住两类回归：
/// - 内核不给预设，界面不许画出一组空的「会话插件」；
/// - 状态文案/标签/诊断必须按内核四种推导分支（active / pending / failed /
///   一整个没注册）分别正确。
class _FakeClient extends DshClient {
  _FakeClient(this.responses, {this.delay}) : super(baseUrl: 'http://127.0.0.1:1');

  final Map<String, Map<String, dynamic>> responses;

  /// 让 RPC 真的在途一段时间，用来断言「加载完成前」的分支。
  final Duration? delay;

  final List<String> calls = <String>[];

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add(endpoint);
    final Duration? wait = delay;
    if (wait != null) await Future<void>.delayed(wait);
    final Map<String, dynamic>? v = responses[endpoint];
    if (v == null) throw StateError('mock 里没有安排 $endpoint');
    return v;
  }

  int countOf(String endpoint) => calls.where((c) => c == endpoint).length;
}

/// 内核 inventory.cc:189-211 的返回形状。
Map<String, dynamic> _inventory(List<Map<String, dynamic>> entries) =>
    <String, dynamic>{
  'managementAvailable': false,
  'entries': entries,
};

Map<String, dynamic> _entry({
  required String entryId,
  required String moduleName,
  required String title,
  String description = '',
  required bool enabled,
  required String fiberPhase,
  String? diagnostic,
}) => <String, dynamic>{
  'entryId': entryId,
  'moduleName': moduleName,
  'meta': <String, dynamic>{'title': title, 'description': description},
  'enabled': enabled,
  'fiberPhase': fiberPhase,
  'diagnostic': ?diagnostic,
};

/// 全 active 的「正常部署」。
List<Map<String, dynamic>> _healthy() => <Map<String, dynamic>>[
      _entry(
        entryId: 'session-controller',
        moduleName: '@deepseek-ai/dsh-api-session-controller',
        title: '会话控制',
        description: '会话的创建、消息读取、发送与取消',
        enabled: true,
        fiberPhase: 'active',
      ),
      _entry(
        entryId: 'settings-controller',
        moduleName: '@deepseek-ai/dsh-api-settings-controller',
        title: '设置',
        description: '设置描述与写回',
        enabled: true,
        fiberPhase: 'active',
      ),
    ];

String _texts(WidgetTester tester) {
  return <String>[
    for (final Text w in tester.widgetList<Text>(find.byType(Text)))
      w.data ?? w.textSpan?.toPlainText() ?? '',
    for (final EditableText w in tester.widgetList<EditableText>(
      find.byType(EditableText),
    ))
      w.controller.text,
  ].join('\n');
}

Future<_FakeClient> _pump(
  WidgetTester tester, {
  Map<String, Map<String, dynamic>>? responses,
}) async {
  tester.view.physicalSize = const Size(900, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final _FakeClient fake = _FakeClient(
    responses ??
        <String, Map<String, dynamic>>{
          'plugin-inventory/list': _inventory(_healthy()),
        },
  );
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext ctx) => PluginInventorySection(
            pal: DshPalette.of(ctx),
            client: fake,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  return fake;
}

void main() {
  // 「内置插件」页是只读清单：没有任何会落盘的编辑，所以**不应该**有
  // 页脚「保存」按钮（挂一个永远置灰的假按钮会把用户引到死路）。
  // 真实开关写入在插件页的 plugin-manager/setEnabled，不在本页。
  testWidgets('只读清单页：不画页脚「保存」，也不会发任何 settings 写', (
    WidgetTester tester,
  ) async {
    final fake = await _pump(tester);
    expect(find.byKey(const ValueKey<String>('settings-save-button')),
        findsNothing,
        reason: '本页没有可保存的编辑，不许挂假保存按钮');
    expect(
        fake.calls.where((String e) => e.startsWith('settings/')).toList(),
        isEmpty,
        reason: '本页只读 plugin-inventory/list，不许写设置');
  });

  testWidgets('页头、搜索框与「全局插件」组标题都渲染', (WidgetTester tester) async {
    await _pump(tester);

    final String text = _texts(tester);
    // 页头取 PluginsSettingsSection 的中文原文（locales.ts:19-21）。
    expect(text.contains('内置插件'), isTrue);
    expect(text.contains('查看内置部署的插件列表'), isTrue);
    // 组标题与副标题（plugin-inventory locales.ts:21-22 与 65-66）。
    expect(text.contains('全局插件'), isTrue);
    expect(text.contains('系统与所有会话共用'), isTrue);
    // 搜索框（locales.ts:13 的 search「搜索插件」）。
    expect(find.byType(TextField), findsNWidgets(1));
    expect(
      tester.widget<TextField>(find.byType(TextField)).decoration?.hintText,
      '搜索插件',
    );
  });

  testWidgets('内核不给 agentPresets：不许画出「会话插件」组', (WidgetTester tester) async {
    await _pump(tester);

    final String text = _texts(tester);
    expect(text.contains('会话插件'), isFalse);
    expect(text.contains('选择要查看的 Agent 预设'), isFalse);
  });

  testWidgets('全局组默认折叠：卡片不渲染，点标题后展开', (WidgetTester tester) async {
    await _pump(tester);

    // 折叠态：只有组标题，没有卡片标题。
    expect(_texts(tester).contains('会话控制'), isFalse);

    await tester.tap(find.text('全局插件'));
    await tester.pump();
    expect(_texts(tester).contains('会话控制'), isTrue);
    expect(_texts(tester).contains('设置'), isTrue);
  });

  testWidgets('active 条目：显示「已启用」标签与否都不画标签（原版 enabled 无标签）', (
    WidgetTester tester,
  ) async {
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'plugin-inventory/list': _inventory(<Map<String, dynamic>>[
        _entry(
          entryId: 'session-controller',
          moduleName: '@deepseek-ai/dsh-api-session-controller',
          title: '会话控制',
          description: '会话的创建、消息读取、发送与取消',
          enabled: true,
          fiberPhase: 'active',
        ),
      ]),
    });
    await tester.tap(find.text('全局插件'));
    await tester.pump();

    // 原版 StateTag 对 enabled 返回 null（TSX:248），所以卡片上没有状态标签。
    expect(_texts(tester).contains('已启用'), isFalse);
    // active 也不画相位点（TSX:221-223 只认 pending/loading/unloading）。
    expect(_texts(tester).contains('运行中'), isFalse);
  });

  testWidgets('pending + diagnostic：条件启用标签与诊断原文都展示', (
    WidgetTester tester,
  ) async {
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'plugin-inventory/list': _inventory(<Map<String, dynamic>>[
        _entry(
          entryId: 'goal',
          moduleName: '@deepseek-ai/dsh-goal',
          title: '目标',
          enabled: false,
          fiberPhase: 'pending',
          diagnostic: 'missing endpoints: goals/get',
        ),
      ]),
    });
    await tester.tap(find.text('全局插件'));
    await tester.pump();

    final String text = _texts(tester);
    // 内核的 diagnostic 是英文机器串，原样展示（不做本地化包装）。
    expect(text.contains('missing endpoints: goals/get'), isTrue);
    // enabled=false 走 disabledTag「已停用」（locales.ts:27）。
    expect(text.contains('已停用'), isTrue);
  });

  testWidgets('failed 条目：显示「启动失败」标签', (WidgetTester tester) async {
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'plugin-inventory/list': _inventory(<Map<String, dynamic>>[
        _entry(
          entryId: 'plugin-inventory',
          moduleName: '@deepseek-ai/dsh-host-plugin-inventory',
          title: '插件清单',
          enabled: false,
          fiberPhase: 'failed',
        ),
      ]),
    });
    await tester.tap(find.text('全局插件'));
    await tester.pump();

    expect(_texts(tester).contains('启动失败'), isTrue);
  });

  testWidgets('failed 组在列表里先于普通条目（原版 filteredFailed 先画）', (
    WidgetTester tester,
  ) async {
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'plugin-inventory/list': _inventory(<Map<String, dynamic>>[
        _entry(
          entryId: 'aaa-active',
          moduleName: '@deepseek-ai/dsh-active',
          title: '先写的正常条目',
          enabled: true,
          fiberPhase: 'active',
        ),
        _entry(
          entryId: 'zzz-failed',
          moduleName: '@deepseek-ai/dsh-failed',
          title: '后写的失败条目',
          enabled: false,
          fiberPhase: 'failed',
        ),
      ]),
    });
    await tester.tap(find.text('全局插件'));
    await tester.pump();

    final List<Text> texts = tester.widgetList<Text>(find.byType(Text)).toList();
    final int failedIndex = texts.indexWhere(
      (Text t) => (t.data ?? '').contains('后写的失败条目'),
    );
    final int activeIndex = texts.indexWhere(
      (Text t) => (t.data ?? '').contains('先写的正常条目'),
    );
    expect(failedIndex, greaterThan(0));
    expect(activeIndex, greaterThan(failedIndex));
  });

  testWidgets('搜索命中：按标题/模块名过滤，全局组自动展开', (WidgetTester tester) async {
    await _pump(tester);

    // 折叠态下搜索也应展开组（原版 searching || ...）。
    await tester.enterText(find.byType(TextField), 'settings');
    await tester.pump();

    final String text = _texts(tester);
    expect(text.contains('设置'), isTrue);
    // 没命中的条目按模块名被过滤掉。
    expect(text.contains('会话控制'), isFalse);
  });

  testWidgets('搜索无命中：显示原版 emptySearch「没有匹配的插件。」', (
    WidgetTester tester,
  ) async {
    await _pump(tester);

    await tester.enterText(find.byType(TextField), 'zzzz-no-such-plugin');
    await tester.pump();

    expect(_texts(tester).contains('没有匹配的插件。'), isTrue);
  });

  testWidgets('清单为空：显示原版 empty「暂无插件。」', (WidgetTester tester) async {
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'plugin-inventory/list': _inventory(<Map<String, dynamic>>[]),
    });

    expect(_texts(tester).contains('暂无插件。'), isTrue);
  });

  testWidgets('点开卡片：展开出完整名称与运行状态等事实行', (WidgetTester tester) async {
    await _pump(tester);
    await tester.tap(find.text('全局插件'));
    await tester.pump();

    await tester.tap(find.text('会话控制'));
    await tester.pump();

    final String text = _texts(tester);
    expect(text.contains('完整名称'), isTrue);
    expect(text.contains('@deepseek-ai/dsh-api-session-controller'), isTrue);
    expect(text.contains('配置状态'), isTrue);
    // active 的 phaseLabel 是「运行中」（locales.ts:39）。
    expect(text.contains('运行状态'), isTrue);
    expect(text.contains('运行中'), isTrue);
    // 展开后卡片底部回显完整 entryId（原版 CardFacts 的 data-loader-entry）。
    expect(text.contains('session-controller'), isTrue);
  });

  testWidgets('读失败：显示 error 文案与重试按钮，点重试会再拉一次', (
    WidgetTester tester,
  ) async {
    // 没安排 plugin-inventory/list -> rpc 抛错。
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{},
    );

    expect(_texts(tester).contains('暂时无法读取插件。'), isTrue);
    expect(find.text('重试'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(fake.countOf('plugin-inventory/list'), 2);
  });

  testWidgets('加载完成前先画骨架（4 条占位）与「正在读取插件…」', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(900, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final _FakeClient fake = _FakeClient(
      <String, Map<String, dynamic>>{
        'plugin-inventory/list': _inventory(_healthy()),
      },
      delay: const Duration(milliseconds: 200),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (BuildContext ctx) => PluginInventorySection(
              pal: DshPalette.of(ctx),
              client: fake,
            ),
          ),
        ),
      ),
    );
    // RPC 故意在途：应停在 loading 分支（原版加载态是 4 张骨架卡）。
    await tester.pump();
    expect(_texts(tester).contains('正在读取插件…'), isTrue);
    expect(_texts(tester).contains('全局插件'), isFalse);

    // 让在途的 RPC 落地，避免测试结束时还有未完成的定时器。
    await tester.pump(const Duration(milliseconds: 250));
    expect(_texts(tester).contains('全局插件'), isTrue);
  });
}
