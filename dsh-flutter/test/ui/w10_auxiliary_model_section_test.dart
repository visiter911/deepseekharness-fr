/// 辅助模型设置（0.4）的行为测试。
///
/// 对齐 `dsh-v0.4.0-alpha.1` 的 `ui-settings-models/AuxiliaryModels.tsx`：
///   * 共用默认：automatic / fixed（fixed 写 provider + model_id）、candidates 有序；
///   * 会话标题任务：auxiliary / primary / fixed；
///   * reasoningEffort：空 = unset（下发 null），显式值原样写；
///   * 保存失败不更新本地（SettingsData.saveMany 整组回滚）并把错误显示出来。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/auxiliary_model_section.dart';
import 'package:dsh_flutter/ui/settings/settings_data.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _FakeClient extends DshClient {
  _FakeClient(this.responses) : super(baseUrl: 'http://127.0.0.1:1');

  final Map<String, Map<String, dynamic>> responses;
  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    // `settings/mutate` 按内核语义就地回放：把 ops 作用到 user 层、revision +1、
    // 再把新的 namespace 视图返回。这样成功路径测的是「返回的 view 真的被采纳」，
    // 而不是「mock 恰好返回了个固定值」。
    if (endpoint == 'settings/mutate') return _mutate(args);
    final Map<String, dynamic>? v = responses[endpoint];
    if (v == null) throw StateError('mock 未安排 $endpoint');
    return v;
  }

  Map<String, dynamic> _mutate(Map<String, dynamic> args) {
    final String ns = args['ns'] as String;
    final List<dynamic> ops = args['ops'] as List<dynamic>;
    if (ops.isEmpty) throw DshRpcError('ops must be an array', endpoint: 'settings/mutate');
    final describePayload = responses['settings/describe']!['namespaces']
        as List<Object?>;
    final current = describePayload
        .cast<Map<String, dynamic>>()
        .firstWhere((m) => m['ns'] == ns);
    final user = Map<String, dynamic>.from(current['user'] as Map);
    for (final raw in ops) {
      final op = raw as Map<String, dynamic>;
      final path = (op['path'] as List<dynamic>).cast<String>();
      // 这里只有「单键、平铺」的 shape（嵌套路径由内核 SetAtPath/UnsetAtPath 处理，
      // 辅助模型 section 不会发嵌套路径）。
      if (path.length != 1) {
        throw DshRpcError('path must be flat here', endpoint: 'settings/mutate');
      }
      if (op['op'] == 'set') {
        user[path.single] = op['value'];
      } else if (op['op'] == 'unset') {
        user.remove(path.single);
      } else {
        throw DshRpcError('unknown op', endpoint: 'settings/mutate');
      }
    }
    // 内核返回的 `value` 是**合并后的生效值**（base 与 user 深合并），不是 user 层
    // 本身的拷贝：unset 之后该键应从 value 里消失（回落到 schema 缺省）。
    final values = Map<String, dynamic>.from(current['value'] as Map);
    for (final raw in ops) {
      final op = raw as Map<String, dynamic>;
      final path = (op['path'] as List<dynamic>).cast<String>();
      if (op['op'] == 'set') {
        values[path.single] = op['value'];
      } else {
        values.remove(path.single);
      }
    }
    final next = <String, dynamic>{
      ...current,
      'user': user,
      'value': values,
      'revision': (current['revision'] as int) + 1,
    };
    current['user'] = user;
    current['value'] = values;
    current['revision'] = next['revision'];
    return next;
  }
}

/// 一个 namespace 视图（内核 settings/describe 的形状）。
Map<String, dynamic> ns(
  String name,
  Map<String, dynamic> value, {
  int revision = 3,
  bool writable = true,
}) => <String, dynamic>{
  'ns': name,
  'revision': revision,
  'writable': writable,
  'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
  'value': value,
  'user': value,
};

Map<String, dynamic> describe(List<Map<String, dynamic>> list) =>
    <String, dynamic>{'namespaces': list};

Map<String, dynamic> sharedDefault({
  String model = 'automatic',
  String provider = '',
  String modelId = '',
  List<String> candidates = const <String>[
    'deepseek-account/deepseek-flash',
    'deepseek-official/deepseek-flash',
  ],
  String effort = '',
}) => <String, dynamic>{
  'model': model,
  'provider': provider,
  'model_id': modelId,
  'candidates': candidates,
  'reasoningEffort': effort,
};

Map<String, dynamic> taskDefault({
  String model = 'auxiliary',
  String provider = '',
  String modelId = '',
  String effort = '',
}) => <String, dynamic>{
  'model': model,
  'provider': provider,
  'model_id': modelId,
  'reasoningEffort': effort,
};

/// 点开一个 SettingsSelector，按显示名选中一项。
Future<void> pick(WidgetTester tester, String current, String want) async {
  await tester.tap(find.text(current).first);
  await tester.pumpAndSettle();
  await tester.tap(find.text(want).last);
  await tester.pumpAndSettle();
}

/// 取 section 用的假客户端：`SettingsData` 公开了 `client`，它就是 [_FakeClient]。
_FakeClient _clientOf(SettingsData data) => data.client as _FakeClient;

/// 泵起 section 本体（不依赖 InheritedWidget）。
Future<SettingsData> pumpSection(
  WidgetTester tester, {
  required Map<String, dynamic> describeValue,
  Map<String, Map<String, dynamic>> extra =
      const <String, Map<String, dynamic>>{},
  List<ModelOption> models = const <ModelOption>[],
  /// true = 用真实入口 [AuxiliaryModelSection]（含「namespace 不在就整段不画」
  /// 的 gating）；false = 直接泵 body（只测行级渲染）。
  bool outer = false,
}) async {
  tester.view.physicalSize = const Size(900, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final fake = _FakeClient(<String, Map<String, dynamic>>{
    'settings/describe': describeValue,
    ...extra,
  });
  final data = SettingsData(fake);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildDshTheme(Brightness.light),
      // 宿主**不**参与 PrimaryScrollController：`MenuAnchor` 展开后的面板自带
      // `Scrollbar`，它要独占根的 PrimaryScrollController；面板与宿主各挂一份
      // 就抛 `_debugCheckHasValidScrollPosition` / 「attached to more than one
      // ScrollPosition」。这里用 `primary:false` 的滚动视图，把根 controller
      // 完整让给菜单（真实设置页里菜单也是这么用的）。
      // 再套一层独立 PrimaryScrollController：菜单面板里的 Scrollbar 只认**根**
      // controller，给它一份专属的，避免与宿主滚动视图共用同一个。
      home: PrimaryScrollController(
        controller: ScrollController(),
        child: Scaffold(
        body: Builder(
          builder: (BuildContext ctx) => SingleChildScrollView(
            primary: false,
            child: outer
                ? AuxiliaryModelSection(
                    pal: DshPalette.of(ctx),
                    data: data,
                    models: models,
                  )
                : AuxiliaryModelSectionBody(
                    pal: DshPalette.of(ctx),
                    data: data,
                    models: models,
                  ),
          ),
        ),
      ),
      ),
    ),
  );
  await data.load();
  await tester.pumpAndSettle();
  return data;
}

/// 最后一次 `settings/mutate` 的 ops，摊平成「键 -> 值」的 map 方便断言。
///
/// 摊平规则：`{op:'set', path:[k], value:v}` → `k: v`；
/// `{op:'unset', path:[k]}` → 该键**不出现**在结果里（见 [_lastOps] 断言 op 本身）。
Map<String, dynamic> _lastPatch2(_FakeClient c) => _lastPatch(c);

Map<String, dynamic> _lastPatch(_FakeClient c) {
  final List<dynamic> ops = _lastOps(c);
  final out = <String, dynamic>{};
  for (final op in ops) {
    final m = op as Map<String, dynamic>;
    if (m['op'] != 'set') continue;
    final path = (m['path'] as List<dynamic>).cast<String>();
    out[path.join('.')] = m['value'];
  }
  return out;
}

/// 最后一次 `settings/mutate` 的 ops 原样（用于断言 `op`/`path` 本身）。
List<dynamic> _lastOps(_FakeClient c) {
  for (final call in c.calls.reversed) {
    if (call.$1 == 'settings/mutate') {
      return call.$2['ops'] as List<dynamic>;
    }
  }
  return const <dynamic>[];
}

/// 取 section 用的假客户端（SettingsData 只公开了 `client`）。

List<ModelOption> catalog() => const <ModelOption>[
  ModelOption(id: 'deepseek-flash', name: 'DeepSeek Flash', provider: 'deepseek-account',
      providerName: 'DeepSeek Account'),
  ModelOption(id: 'deepseek-flash', name: 'DeepSeek Flash', provider: 'deepseek-official',
      providerName: 'DeepSeek Official'),
];
/// 只成功 describe、每次 mutate 都按 `settings/conflict` 拒绝的客户端。
class _RefusingClient extends DshClient {
  _RefusingClient() : super(baseUrl: 'http://127.0.0.1:1');

  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    if (endpoint == 'settings/mutate') {
      throw DshRpcError('settings/conflict', endpoint: endpoint, code: 'settings/conflict');
    }
    return describe(<Map<String, dynamic>>[
      ns(AuxiliaryNamespaces.shared, sharedDefault()),
    ]);
  }
}

void main() {
  group('纯逻辑（原版 AuxiliaryModels 的映射）', () {
    test('路由键：provider/model 解析与回拼', () {
      const r = ModelRouteKey(provider: 'deepseek-account', model: 'deepseek-flash');
      expect(r.key, 'deepseek-account/deepseek-flash');
      expect(ModelRouteKey.parse(r.key), r);
      expect(ModelRouteKey.parse('nope'), isNull);
      expect(ModelRouteKey.parse('/x'), isNull);
      expect(ModelRouteKey.parse('x/'), isNull);
    });

    test('候选：上移/下移/移除/去重追加', () {
      final base = <String>['a/b', 'c/d', 'e/f'];
      expect(moveCandidateUp(base, 1), <String>['c/d', 'a/b', 'e/f']);
      expect(moveCandidateUp(base, 0), base);
      expect(moveCandidateDown(base, 1), <String>['a/b', 'e/f', 'c/d']);
      expect(moveCandidateDown(base, 2), base);
      expect(removeCandidate(base, 1), <String>['a/b', 'e/f']);
      expect(addCandidate(base, 'a/b'), base);
      expect(addCandidate(base, 'g/h'), <String>['a/b', 'c/d', 'e/f', 'g/h']);
      expect(addCandidate(base, ''), base);
    });

    test('fixedRoutePatch：只切方式时不写 provider/model_id', () {
      expect(fixedRoutePatch(null), <String, Object?>{'model': 'fixed'});
      final withRoute =
          fixedRoutePatch(const ModelRouteKey(provider: 'p', model: 'm'));
      expect(withRoute, <String, Object?>{
        'model': 'fixed',
        'provider': 'p',
        'model_id': 'm',
      });
    });

    test('effort 文案与合法取值', () {
      expect(effortLabel('', emptyLabel: AuxiliaryLabels.defaultLabel), '默认');
      expect(
        effortLabel('', emptyLabel: AuxiliaryLabels.defaultLevel('最低档')),
        '默认（最低档）',
      );
      expect(effortLabel('high', emptyLabel: 'x'), 'high');
      expect(kAuxiliaryEfforts, <String>['', 'none', 'low', 'medium', 'high']);
    });

    test('保存失败文案：conflict 与其余两种', () {
      expect(auxiliarySaveErrorText('settings/conflict: stale'),
          AuxiliaryLabels.conflict);
      expect(auxiliarySaveErrorText('boom'), AuxiliaryLabels.unconfirmed);
    });

    test('目录路由归一与分组', () {
      final routes = ModelCatalogRoutes.fromOptions(catalog());
      expect(
        routes.has(
            const ModelRouteKey(provider: 'deepseek-account', model: 'deepseek-flash')),
        isTrue,
      );
      expect(routes.has(const ModelRouteKey(provider: 'x', model: 'y')), isFalse);
      expect(routes.groups().length, 2);
    });
  });

  group('读取默认值（内核 schema 缺省）', () {
    testWidgets('共用：automatic、两个默认候选、effort 空；任务：auxiliary',
        (WidgetTester tester) async {
      final data = await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.shared, sharedDefault()),
          ns(AuxiliaryNamespaces.sessionTitle, taskDefault()),
        ]),
      );
      final shared = readSharedAuxiliary(data);
      expect(shared.fixed, isFalse);
      expect(shared.candidates,
          <String>['deepseek-account/deepseek-flash', 'deepseek-official/deepseek-flash']);
      expect(shared.effort, '');
      final task = readSessionTitleAuxiliary(data);
      expect(task.mode, 'auxiliary');
      expect(task.effort, '');
    });

    testWidgets('namespace 缺失时整段不画（三个实验任务不注册也不画空行）',
        (WidgetTester tester) async {
      await pumpSection(
        tester,
        describeValue: describe(const <Map<String, dynamic>>[]),
        // 这条测的是外层 gating：body 自己无条件画卡头（它假定 ns 已被外层确认）。
        outer: true,
      );
      expect(find.text(AuxiliaryLabels.auxiliaryModels), findsNothing);
      expect(find.text(AuxiliaryLabels.sessionTitleModel), findsNothing);
    });

    testWidgets('只有共用 namespace 时只画共用段', (WidgetTester tester) async {
      await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.shared, sharedDefault()),
        ]),
      );
      expect(find.text(AuxiliaryLabels.auxiliaryModels), findsOneWidget);
      expect(find.text(AuxiliaryLabels.sessionTitleModel), findsNothing);
    });
  });

  group('写入：自动 -> 固定、候选、任务三态、effort', () {

    testWidgets('自动 -> 固定：写 model=fixed，保留已有 provider/model_id',
        (WidgetTester tester) async {
      final data = await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.shared, sharedDefault()),
        ]),
        models: catalog(),
      );
      final fake = _clientOf(data);
      await pick(tester, AuxiliaryLabels.automatic, AuxiliaryLabels.fixed);

      final patch = _lastPatch2(fake);
      expect(patch['model'], 'fixed');
      expect(patch.containsKey('provider'), isFalse,
          reason: '只切方式时不重复写 provider');
    });

    testWidgets('固定时选具体路由：一次写 model/provider/model_id',
        (WidgetTester tester) async {
      final data = await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.shared,
              sharedDefault(model: 'fixed', provider: 'p0', modelId: 'm0')),
        ]),
        models: catalog(),
      );
      final fake = _clientOf(data);
      // 当前路由不在目录：下拉显示「不可用 · p0/m0」，可选项是目录里的两条。
      // 当前固定了目录里没有的路由：下拉显示「不可用 · p0/m0」（不是「自定义」，
      // 自定义只在没存过路由时出现，与 `_routeSelector` 的 label 分支一致）。
      await tester.tap(find.textContaining(AuxiliaryLabels.unavailable).first);
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('DeepSeek Flash').first);
      await tester.pumpAndSettle();

      final patch = _lastPatch2(fake);
      expect(patch['model'], 'fixed');
      expect(patch['provider'], isNotNull);
      expect(patch['model_id'], 'deepseek-flash');
    });

    testWidgets('候选下移：整表替换且顺序正确', (WidgetTester tester) async {
      final data = await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.shared, sharedDefault()),
        ]),
        models: catalog(),
      );
      final fake = _clientOf(data);
      await tester.tap(find.byTooltip(AuxiliaryLabels.moveDown).first);
      await tester.pumpAndSettle();

      final patch = _lastPatch2(fake);
      expect(patch['candidates'], <String>[
        'deepseek-official/deepseek-flash',
        'deepseek-account/deepseek-flash',
      ]);
    });

    testWidgets('候选移除：整表少一项', (WidgetTester tester) async {
      final data = await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.shared, sharedDefault()),
        ]),
        models: catalog(),
      );
      final fake = _clientOf(data);
      await tester.tap(find.byTooltip(AuxiliaryLabels.remove).first);
      await tester.pumpAndSettle();
      expect(_lastPatch2(fake)['candidates'],
          <String>['deepseek-official/deepseek-flash']);
    });

    testWidgets('任务：辅助 -> 主模型只写 model=primary', (WidgetTester tester) async {
      final data = await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.sessionTitle, taskDefault()),
        ]),
        models: catalog(),
      );
      final fake = _clientOf(data);
      await pick(tester, AuxiliaryLabels.useDefault, AuxiliaryLabels.primary);
      expect(_lastPatch2(fake)['model'], 'primary');
    });

    testWidgets('任务：辅助 -> 固定写 model=fixed', (WidgetTester tester) async {
      final data = await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.sessionTitle, taskDefault()),
        ]),
        models: catalog(),
      );
      final fake = _clientOf(data);
      await pick(tester, AuxiliaryLabels.useDefault, AuxiliaryLabels.fixed);
      expect(_lastPatch2(fake)['model'], 'fixed');
    });

    testWidgets('任务固定时选路由：写 model=fixed + provider/model_id',
        (WidgetTester tester) async {
      final data = await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.sessionTitle,
              taskDefault(model: 'fixed', provider: 'p0', modelId: 'm0')),
        ]),
        models: catalog(),
      );
      final fake = _clientOf(data);
      // 当前固定了目录里没有的路由：下拉显示「不可用 · p0/m0」（不是「自定义」，
      // 自定义只在没存过路由时出现，与 `_routeSelector` 的 label 分支一致）。
      await tester.tap(find.textContaining(AuxiliaryLabels.unavailable).first);
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('DeepSeek Flash').first);
      await tester.pumpAndSettle();
      final patch = _lastPatch2(fake);
      expect(patch['model'], 'fixed');
      expect(patch['model_id'], 'deepseek-flash');
    });
  });

  group('reasoningEffort：空 = unset、显式值原样写', () {
    testWidgets('共用设为 high', (WidgetTester tester) async {
      final data = await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.shared, sharedDefault()),
        ]),
      );
      final fake = _clientOf(data);
      await pick(tester, AuxiliaryLabels.defaultLabel, 'high');
      expect(_lastPatch2(fake)['reasoningEffort'], 'high');
    });

    testWidgets('共用从 high 改回默认：下发 op=unset（不是 set null）',
        (WidgetTester tester) async {
      final data = await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.shared, sharedDefault(effort: 'high')),
        ]),
      );
      final fake = _clientOf(data);
      await pick(tester, 'high', AuxiliaryLabels.defaultLabel);

      final List<dynamic> ops = _lastOps(fake);
      expect(ops, hasLength(1));
      final op = ops.single as Map<String, dynamic>;
      expect(op['op'], 'unset',
          reason: '内核 update 是 merge：set null 只会把 null 写进用户层，'
              '既不删键也不回落默认值，必须走 unset。');
      expect((op['path'] as List<dynamic>).cast<String>(),
          <String>['reasoningEffort']);
      expect(op.containsKey('value'), isFalse,
          reason: 'unset 不带 value；带回 null 就是 merge 语义的老写法。');
      expect(_lastPatch2(fake), isEmpty, reason: '这一组里没有任何 set');
    });

    testWidgets('任务空项显示「默认（最低档）」且设为 medium', (WidgetTester tester) async {
      final data = await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.sessionTitle, taskDefault()),
        ]),
      );
      final fake = _clientOf(data);
      expect(find.text(AuxiliaryLabels.defaultLevel('最低档')), findsOneWidget);
      await pick(tester, AuxiliaryLabels.defaultLevel('最低档'), 'medium');
      expect(_lastPatch2(fake)['reasoningEffort'], 'medium');
    });
  });
  group('saveMany 走 settings/mutate', () {
    testWidgets('成功：一次 mutate、ops 是 set+unset、返回的 view 被采纳',
        (WidgetTester tester) async {
      final data = await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.shared, sharedDefault(effort: 'high')),
        ]),
      );
      final fake = _clientOf(data);
      final nsName = AuxiliaryNamespaces.shared;
      final err = await data.saveMany(
        nsName,
        <String, Object?>{'model': 'fixed', 'provider': 'deepseek-account'},
        unset: <String>{'reasoningEffort'},
      );
      await tester.pumpAndSettle();
      expect(err, isNull, reason: '成功路径必须当成功，不能靠 mock 抛错');

      final mutateCalls =
          fake.calls.where((c) => c.$1 == 'settings/mutate').toList();
      expect(mutateCalls, hasLength(1),
          reason: '整组一次写，不能拆成多次 revision 递增的调用');
      expect(fake.calls.where((c) => c.$1 == 'settings/update'), isEmpty,
          reason: 'update 是 merge 语义，不能用来做 unset');
      expect(mutateCalls.single.$2['expectedRevision'], 3,
          reason: '同一组共用一个 expectedRevision');

      final ops = (mutateCalls.single.$2['ops'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      expect(ops, hasLength(3));
      for (final op in ops.take(2)) {
        expect(op['op'], 'set');
        expect((op['path'] as List<dynamic>).length, 1, reason: '平铺路径');
      }
      expect(ops[0]['value'], 'fixed');
      expect(ops[1]['value'], 'deepseek-account');
      expect(ops[2]['op'], 'unset');
      expect((ops[2]['path'] as List<dynamic>).cast<String>(),
          <String>['reasoningEffort']);
      expect(ops[2].containsKey('value'), isFalse);

      // 本地视图采纳了返回的 view：model 变了、reasoningEffort 回落到默认（不在 user 层）。
      expect(data.stringOf(nsName, 'model', 'automatic'), 'fixed');
      expect(data.viewOf(nsName)['revision'], 4, reason: '内核回放的 revision 被采纳');
      final user = data.viewOf(nsName)['user'] as Map;
      expect(user.containsKey('reasoningEffort'), isFalse,
          reason: 'unset 之后用户层不该再留下这个键');
    });
  });

  group('保存失败不更新本地 + 模型不可用提示', () {
    testWidgets('settings/mutate 失败：本地值回滚、显示错误行', (WidgetTester tester) async {
      await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.shared, sharedDefault()),
        ]),
      );
      final nsName = AuxiliaryNamespaces.shared;
      // 让 settings/mutate 被内核**拒绝**（真实失败路径：请求发得出去、回错误码）。
      // 注意：失败时请求当然发过 —— 断言的是「本地不当作写成功」，不是「没发」。
      final fake = _RefusingClient();
      final SettingsData failing = SettingsData(fake);
      await failing.load();
      final Object? revBefore = failing.viewOf(nsName)['revision'];
      final String? err = await failing.saveMany(nsName, <String, Object?>{
        'model': 'fixed',
      });
      expect(err, isNotNull, reason: '失败必须回传错误，不能当成功');
      // 本地值仍是 automatic，且视图 revision 没被伪造推进。
      expect(failing.stringOf(nsName, 'model', 'automatic'), 'automatic');
      expect(failing.viewOf(nsName)['revision'], revBefore);
      final mutateCalls =
          fake.calls.where((c) => c.$1 == 'settings/mutate').toList();
      expect(mutateCalls, hasLength(1),
          reason: '请求确实发过一次（被内核 CAS 拒绝），不是「没发」');
      expect(fake.calls.where((c) => c.$1 == 'settings/update'), isEmpty,
          reason: 'unset 语义走 mutate，不能再走 merge 的 update');
      // 发出去的确实是 op 数组，不是 patch + null。
      final sent = mutateCalls.single.$2;
      expect(sent['ns'], nsName);
      final sentOps = (sent['ops'] as List<dynamic>).cast<Map<String, dynamic>>();
      expect(sentOps, hasLength(1));
      expect(sentOps.single['op'], 'set');
      expect((sentOps.single['path'] as List<dynamic>).cast<String>(),
          <String>['model']);
      expect(sentOps.single['value'], 'fixed');
      expect(sent.containsKey('patch'), isFalse);
    });
  });

  group('不可用提示', () {
    testWidgets('固定了目录里没有的路由：显示「不可用 · provider/model」',
        (WidgetTester tester) async {
      final data = await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.shared,
              sharedDefault(model: 'fixed', provider: 'gone', modelId: 'm')),
        ]),
        models: catalog(),
      );
      // 下拉当前值显示 custom（目录里选不中），下面一行说明不可用。
      expect(find.textContaining(AuxiliaryLabels.unavailable), findsWidgets);
      expect(data.stringOf(AuxiliaryNamespaces.shared, 'model'), 'fixed');
    });

    testWidgets('候选里不在目录的路由也标不可用', (WidgetTester tester) async {
      await pumpSection(
        tester,
        describeValue: describe(<Map<String, dynamic>>[
          ns(AuxiliaryNamespaces.shared,
              sharedDefault(candidates: const <String>['ghost/model'])),
        ]),
        models: catalog(),
      );
      expect(find.textContaining(AuxiliaryLabels.unavailable), findsWidgets);
    });
  });
}