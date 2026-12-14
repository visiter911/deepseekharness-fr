/// B2 批次：文件与插件两条接线的行为证据。
///
///
///   1. 内置插件页把 plugin-inventory/list 回包里的 agentPresets 解析成
///      PluginInventorySnapshot，并在搜索框之后、全局组之前画「会话插件」组
///      （原版 PluginInventorySettingsTab.tsx:462-548）。内核 inventory.cc:204-208
///      不返回该键，所以空组不画，也不许伪造预设数据。
///   2. 浏览器「上次打开」记录真正落到磁盘
///      （lib/dsh/b2_browser_restore_store.dart），读不回来就当作没有记录、
///      不画恢复卡（原版 browser/BrowserController.ts:91-102）。
library;

import 'dart:io';

import 'package:dsh_flutter/dsh/b2_browser_restore_store.dart';
import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/dsh/w4_local_store.dart';
import 'package:dsh_flutter/ui/plugin_inventory_presets.dart';
import 'package:dsh_flutter/ui/settings/plugin_inventory_presets_view.dart';
import 'package:dsh_flutter/ui/settings/plugin_inventory_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _FakeClient extends DshClient {
  _FakeClient(this.responses) : super(baseUrl: 'http://127.0.0.1:1');
  final Map<String, Map<String, dynamic>> responses;
  final List<String> calls = <String>[];
  @override
  Future<Map<String, dynamic>> rpc(String endpoint, Map<String, dynamic> args) async {
    calls.add(endpoint);
    final Map<String, dynamic>? v = responses[endpoint];
    if (v == null) throw StateError('mock 里没有安排 $endpoint');
    return v;
  }
  int countOf(String endpoint) => calls.where((c) => c == endpoint).length;
}

Map<String, dynamic> _kernelInventory() => <String, dynamic>{
  'managementAvailable': false,
  'entries': <Object?>[
    <String, dynamic>{
      'entryId': 'session-controller',
      'moduleName': '@deepseek-ai/dsh-api-session-controller',
      'meta': <String, dynamic>{'title': '会话控制', 'description': '会话的创建与发送'},
      'enabled': true,
      'fiberPhase': 'active',
    },
  ],
};

Map<String, dynamic> _inventoryWithPresets() => <String, dynamic>{
  ..._kernelInventory(),
  'agentPresets': <Object?>[
    <String, dynamic>{
      'id': 'standard',
      'isDefault': true,
      'rows': <Object?>[
        <String, dynamic>{
          'entryId': 'include:browser',
          'moduleName': '@deepseek-ai/dsh-host-browser',
          'enabled': true,
          'fiberPhase': 'active',
          'meta': <String, dynamic>{'title': '浏览器', 'description': '内嵌浏览器页'},
        },
      ],
    },
    <String, dynamic>{
      'id': 'minimal',
      'isDefault': false,
      'rows': <Object?>[
        <String, dynamic>{'moduleName': '@deepseek-ai/dsh-host-browser', 'enabled': false},
        <String, dynamic>{
          'moduleName': '@deepseek-ai/dsh-host-schedule',
          'enabled': true,
          'fiberPhase': 'pending',
          'meta': <String, dynamic>{'title': '日程'},
        },
      ],
    },
  ],
};

String _texts(WidgetTester tester) => <String>[
  for (final Text w in tester.widgetList<Text>(find.byType(Text)))
    w.data ?? w.textSpan?.toPlainText() ?? '',
].join('\n');

Future<_FakeClient> _pumpInventory(WidgetTester tester, {required Map<String, dynamic> inventory}) async {
  tester.view.physicalSize = const Size(900, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final _FakeClient fake = _FakeClient(<String, Map<String, dynamic>>{
    'plugin-inventory/list': inventory,
  });
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: Builder(
        builder: (BuildContext ctx) => PluginInventorySection(pal: DshPalette.of(ctx), client: fake),
      ),
    ),
  ));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  return fake;
}

void main() {
  group('会话插件组接线（PluginInventorySettingsTab.tsx:462-548）', () {
    testWidgets('内核不返回 agentPresets：整组不画，也不伪造预设（inventory.cc:204-208）', (WidgetTester tester) async {
      await _pumpInventory(tester, inventory: _kernelInventory());
      final String text = _texts(tester);
      expect(text.contains(InventoryPresetCopy.presetTitle), isFalse, reason: '原版 TSX:478 的 selected !== undefined 不成立');
      expect(text.contains(InventoryPresetCopy.presetSubtitle), isFalse);
      expect(text.contains(InventoryPresetCopy.switcherLabel), isFalse);
      expect(find.byType(InventoryPresetGroupView), findsNothing);
      expect(text.contains('全局插件'), isTrue);
    });

    test('PluginInventorySnapshot.fromJson：没有键就是空组（不编数据）', () {
      final PluginInventorySnapshot snap = PluginInventorySnapshot.fromJson(_kernelInventory());
      expect(snap.presets, isEmpty);
    });

    testWidgets('回包带 agentPresets：搜索框之后、全局组之前出现「会话插件」组', (WidgetTester tester) async {
      await _pumpInventory(tester, inventory: _inventoryWithPresets());
      final String text = _texts(tester);
      expect(text.contains(InventoryPresetCopy.presetTitle), isTrue);
      expect(text.contains(InventoryPresetCopy.presetSubtitle), isTrue);
      expect(find.byType(InventoryPresetGroupView), findsOneWidget);
      final List<Text> all = tester.widgetList<Text>(find.byType(Text)).toList();
      final int presetAt = all.indexWhere((Text t) => (t.data ?? '') == InventoryPresetCopy.presetTitle);
      final int globalAt = all.indexWhere((Text t) => (t.data ?? '') == '全局插件');
      expect(presetAt, greaterThanOrEqualTo(0));
      expect(globalAt, greaterThan(presetAt));
    });

    testWidgets('默认预设胜出：切换器显示「standard（默认）」，行按预设给', (WidgetTester tester) async {
      await _pumpInventory(tester, inventory: _inventoryWithPresets());
      final InventoryPresetGroupView view = tester.widget<InventoryPresetGroupView>(find.byType(InventoryPresetGroupView));
      expect(view.selected.id, 'standard', reason: 'fallbackPreset 取 isDefault');
      expect(view.expanded, isTrue, reason: '原版 TSX:316 预设组默认展开');
      expect(_texts(tester).contains('浏览器'), isTrue);
      expect(find.text('standard（默认）'), findsOneWidget);
    });

    testWidgets('搜索时两组都展开，且「其他预设中还有 N 个匹配」给出可点的预设名', (WidgetTester tester) async {
      await _pumpInventory(tester, inventory: _inventoryWithPresets());
      await tester.enterText(find.byType(TextField), 'schedule');
      await tester.pump();
      final InventoryPresetGroupView view = tester.widget<InventoryPresetGroupView>(find.byType(InventoryPresetGroupView));
      expect(view.expanded, isTrue);
      expect(view.selected.id, 'standard');
      final String text = _texts(tester);
      expect(text.contains(matchesInOtherPresetsText(1)), isTrue, reason: '其它预设（minimal）里 schedule 命中 1 条');
      expect(text.contains('minimal'), isTrue);
    });

    testWidgets('切换器选中另一档：组内容跟着换', (WidgetTester tester) async {
      await _pumpInventory(tester, inventory: _inventoryWithPresets());
      final InventoryPresetGroupView before = tester.widget<InventoryPresetGroupView>(find.byType(InventoryPresetGroupView));
      before.onSelectPreset('minimal');
      await tester.pump();
      final InventoryPresetGroupView after = tester.widget<InventoryPresetGroupView>(find.byType(InventoryPresetGroupView));
      expect(after.selected.id, 'minimal');
      expect(_texts(tester).contains('日程'), isTrue);
    });
  });
  group('浏览器「上次打开」落盘（BrowserController.ts:91-102 的数据面）', () {
    late Directory temp;
    late String path;
    setUp(() async {
      temp = await Directory.systemTemp.createTemp('b2-browser-');
      path = '${temp.path}/$kB2W4StoreDirName/$kB2BrowserRestoreFileName';
    });
    tearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    W4BrowserRestoreStore storeFor(String file) => W4BrowserRestoreStore(
      W4FileKeyValueStore(
        read: () async => b2ReadJsonText(file),
        write: (String text) async => b2WriteJsonText(file, text),
      ),
    );

    test('写进去再读回来：跨「进程」也能拿到同一条记录（真文件）', () async {
      await storeFor(path).recordUrl('browser', 'https://example.com/report');
      expect(File(path).existsSync(), isTrue, reason: '必须真的落盘，不是内存');
      final W4BrowserTabState? saved = await storeFor(path).read('browser');
      final W4RestoreCard card = w4RestoreCardOf(saved);
      expect(card.visible, isTrue);
      expect(card.url, 'https://example.com/report');
      expect(card.title, 'example.com', reason: 'url.ts:42：title 缺省取 hostname');
    });

    test('about:blank 不落档：存档保持上一条地址', () async {
      await storeFor(path).recordUrl('browser', 'https://a.example/one');
      await storeFor(path).recordUrl('browser', 'about:blank');
      final W4BrowserTabState? saved = await storeFor(path).read('browser');
      expect(saved?.current?.url, 'https://a.example/one', reason: 'w4_local_store.dart:199-202：about: 不是「上次打开的页面」');
    });

    test('文件不存在 = 没有记录：恢复卡不显示（不伪造「已恢复」）', () async {
      final W4BrowserTabState? saved = await storeFor(path).read('browser');
      expect(saved, isNull);
      expect(w4RestoreCardOf(saved).visible, isFalse);
    });

    test('文件坏掉（半截 JSON）：当作没存过，而不是画一张假恢复卡', () async {
      final Directory dir = Directory('${temp.path}/$kB2W4StoreDirName');
      await dir.create(recursive: true);
      await File(path).writeAsString('{"browser": {"entr');
      final W4BrowserTabState? saved = await storeFor(path).read('browser');
      expect(saved, isNull);
      expect(w4RestoreCardOf(saved).visible, isFalse);
    });

    test('写入不覆盖其它会话的片（键里保留「会话 + tab」两段）', () async {
      await storeFor(path).recordUrl('browser', 'https://s1.example/x');
      // 第一个「会话」走默认 sessionKey，第二个用 's2'：验证同文件里两片互不覆盖。
      await W4BrowserRestoreStore(
        W4FileKeyValueStore(
          read: () async => b2ReadJsonText(path),
          write: (String text) async => b2WriteJsonText(path, text),
        ),
        sessionKey: 's2',
      ).recordUrl('browser', 'https://s2.example/y');
      final W4KeyValueStore kv = W4FileKeyValueStore(
        read: () async => b2ReadJsonText(path),
        write: (String text) async => b2WriteJsonText(path, text),
      );
      final Map<String, Object?> all = await kv.readAll();
      final Map<String, Object?> ns = all[kW4BrowserPersistKey] as Map<String, Object?>;
      // 默认 store 的 sessionKey 是 'default'（w4_local_store.dart:168），
      // 第二片用显式 's2'；两片都在 = 同一文件里按会话分片、互不覆盖。
      expect(ns.keys.toSet(), <String>{'default', 's2'}, reason: 'store.ts:23 的 persist 键下按会话分片');
      expect((ns['s2'] as Map)['browser'], isNotNull);
      expect((ns['default'] as Map)['browser'], isNotNull);
    });

    test('b2BrowserRestoreFilePath 落在 <appSupportDir>/w4/ 下', () async {
      final String p = await b2BrowserRestoreFilePath();
      expect(p.endsWith('/$kB2W4StoreDirName/$kB2BrowserRestoreFileName'), isTrue);
      expect(p.contains('sidebar-browser'), isTrue);
    });

    test('b2EncodeTabState：序列化形状与 BrowserPersistence.ts:18-24 一致', () {
      final W4BrowserTabState state = W4BrowserTabState.checkpoint(W4BrowserTarget.fromUrl('https://example.com/a'));
      final String json = b2EncodeTabState(state);
      expect(json.contains('"entries"'), isTrue);
      expect(json.contains('"index":0'), isTrue);
      expect(json.contains('https://example.com/a'), isTrue);
    });
  });
}
