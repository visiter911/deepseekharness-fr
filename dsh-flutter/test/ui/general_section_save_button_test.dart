import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/general_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 通用设置页的「草稿 + 保存按钮」回归：
/// 选择器（权限/语言/外观/工作步骤展示/繁忙发送行为/性能与用量）改动只进本地草稿，
/// 不发 RPC；点页脚「保存」才按 namespace 一次 settings/update 写回。
class _FakeClient extends DshClient {
  _FakeClient() : super(baseUrl: 'http://127.0.0.1:1');

  final Map<String, Map<String, dynamic>> _ns = <String, Map<String, dynamic>>{
    'permission': <String, dynamic>{
      'ns': 'permission',
      'revision': 3,
      'writable': true,
      'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
      'value': <String, dynamic>{'mode': 'workspace-write'},
      'user': <String, dynamic>{},
    },
    'language': <String, dynamic>{
      'ns': 'language',
      'revision': 2,
      'writable': true,
      'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
      'value': <String, dynamic>{'locale': 'zh'},
      'user': <String, dynamic>{},
    },
    'general': <String, dynamic>{
      'ns': 'general',
      'revision': 5,
      'writable': true,
      'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
      'value': <String, dynamic>{'theme': 'system', 'max_steps': '32'},
      'user': <String, dynamic>{},
    },
    'ui-chat': <String, dynamic>{
      'ns': 'ui-chat',
      'revision': 4,
      'writable': true,
      'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
      'value': <String, dynamic>{
        'transcript_view': 'compact',
        'performance_usage': 'detailed',
      },
      'user': <String, dynamic>{},
    },
    'ui-conversation': <String, dynamic>{
      'ns': 'ui-conversation',
      'revision': 3,
      'writable': true,
      'schema': <String, dynamic>{'type': 'object', 'dict': <String, dynamic>{}},
      'value': <String, dynamic>{'composer_enter': 'queue'},
      'user': <String, dynamic>{},
    },
  };

  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];

  /// 置 true 时 settings/update 抛错（测保存失败路径）。
  bool failUpdates = false;

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    if (endpoint == 'settings/describe') {
      return <String, dynamic>{
        'writable': true,
        'namespaces': <Object?>[for (final m in _ns.values) m],
      };
    }
    if (endpoint == 'settings/update') {
      if (failUpdates) throw StateError('gateway/internal: disk full');
      final String ns = args['ns'] as String;
      final Map<String, dynamic> patch =
          Map<String, dynamic>.from(args['patch'] as Map);
      final Map<String, dynamic> cur = _ns[ns]!;
      final Map<String, dynamic> value =
          Map<String, dynamic>.from(cur['value'] as Map)..addAll(patch);
      final Map<String, dynamic> user =
          Map<String, dynamic>.from(cur['user'] as Map)..addAll(patch);
      final Map<String, dynamic> view = <String, dynamic>{
        ...cur,
        'value': value,
        'user': user,
        'revision': (cur['revision'] as int) + 1,
      };
      _ns[ns] = view;
      return view;
    }
    throw StateError('mock 里没有安排 $endpoint');
  }

  int countOf(String endpoint) => calls.where((c) => c.$1 == endpoint).length;
}

Future<_FakeClient> _pump(WidgetTester tester) async {
  tester.view.physicalSize = const Size(420, 3200);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final _FakeClient fake = _FakeClient();
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: Builder(
        builder: (BuildContext ctx) => GeneralSection(
          pal: DshPalette.of(ctx),
          client: fake,
          versionLoader: () async => null,
        ),
      ),
    ),
  ));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  return fake;
}

Future<void> _tapSave(WidgetTester tester) async {
  final Finder btn = find.byKey(const ValueKey<String>('general-save-button'));
  await tester.ensureVisible(btn);
  await tester.pump();
  await tester.tap(btn);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
}

void main() {
  testWidgets('选择器只改本地草稿（不发 RPC）；点「保存」才写回所选 namespace', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(tester);
    expect(find.text('工作区可写'), findsOneWidget);

    // 打开权限选择器，选「完全访问」。
    await tester.tap(find.text('工作区可写'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('完全访问').last);
    await tester.pumpAndSettle();
    // DshMenuItem 只调 onTap、不自动收起菜单（既有行为）：点菜单外关闭。
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    // 界面立刻显示草稿值，但还没有任何写请求。
    expect(find.text('完全访问'), findsOneWidget);
    expect(fake.countOf('settings/update'), 0, reason: '选择器只写草稿，保存才落盘');

    await _tapSave(tester);
    expect(fake.countOf('settings/update'), 1);
    final (String, Map<String, dynamic>) save =
        fake.calls.firstWhere((c) => c.$1 == 'settings/update');
    expect(save.$2['ns'], 'permission');
    expect((save.$2['patch'] as Map)['mode'], 'danger-full-access');
    expect(save.$2['expectedRevision'], 3);
    expect(find.textContaining('已保存'), findsOneWidget);

    // 再点一次保存：没有新的修改 → 不再发 RPC。
    await _tapSave(tester);
    expect(fake.countOf('settings/update'), 1);
  });

  testWidgets('多处草稿（选择器 + max_steps）点一次保存：按 namespace 写回，草稿清空', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(tester);

    // 语言：简体中文 -> English。
    await tester.tap(find.text('简体中文'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('English').last);
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    // 单轮步数上限：32 -> 8。
    final Finder field = find.byWidgetPredicate(
      (Widget w) => w is TextField && w.controller?.text == '32',
    );
    await tester.enterText(field, '8');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(fake.countOf('settings/update'), 0);

    await _tapSave(tester);
    final List<Map<String, dynamic>> updates = <Map<String, dynamic>>[
      for (final (String e, Map<String, dynamic> a) in fake.calls)
        if (e == 'settings/update') a,
    ];
    expect(updates, hasLength(2), reason: 'language 与 general 两个 namespace 各一条');
    final Map<String, dynamic> lang =
        updates.firstWhere((Map<String, dynamic> a) => a['ns'] == 'language');
    expect((lang['patch'] as Map)['locale'], 'en');
    final Map<String, dynamic> gen =
        updates.firstWhere((Map<String, dynamic> a) => a['ns'] == 'general');
    expect((gen['patch'] as Map)['max_steps'], '8');
    expect(find.textContaining('已保存'), findsOneWidget);

    // 草稿已清空：再点保存没有新 RPC。
    await _tapSave(tester);
    expect(fake.countOf('settings/update'), 2);
  });

  testWidgets('保存失败：SnackBar 展示内核错误，草稿保留', (WidgetTester tester) async {
    final _FakeClient fake = await _pump(tester);
    // 打开权限选择器选「只读」后，把下一次 settings/update 变成失败：用子类覆盖不方便，
    // 这里直接点保存前把 fake 的 update 行为破坏掉 —— 用一个抛错的 map 替身。
    await tester.tap(find.text('工作区可写'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('只读').last);
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    fake.failUpdates = true;
    await _tapSave(tester);
    expect(fake.countOf('settings/update'), 1);
    expect(find.textContaining('保存失败'), findsOneWidget);
    // 草稿仍在：界面还是「只读」。
    expect(find.text('只读'), findsOneWidget);
  });
}