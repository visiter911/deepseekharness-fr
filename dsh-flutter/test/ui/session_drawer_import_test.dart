/// 「搬到电脑」行菜单项的 widget 证据。
///
/// 为什么用假 DshClient：bridge/status 与 bridge/import 都是内核端点，
/// widget test 里没有真内核；这里按 `Engine::BridgeStatus` /
/// `Engine::BridgeImport`（dsh-core-cpp/src/core/engine.cc）的输出形状造 JSON。
///
/// 必须看见的四件事：
/// - 未配对时点「搬到电脑」只提示去设置页配对，**不发** bridge/import；
/// - 已配对 + 成功时 SnackBar 里是**真实**事件数（7），不是写死的文案；
/// - 失败是 200 + ok:false（不抛），所以 error 的两种形态
///   （`{code,message}` 对象 / 纯字符串 `no-such-session`）都必须原样显示。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/session_info.dart';
import 'package:dsh_flutter/ui/session_drawer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 假客户端：rpc 走预设响应表，并记录每一次调用。
class _FakeClient extends DshClient {
  _FakeClient(this.responses)
      : _rows = <SessionInfo>[
          const SessionInfo(
            id: 'sess-phone-1',
            updatedAt: 1700000000000,
            running: false,
            blank: false,
            title: '手机上的会话',
          ),
        ],
        super(baseUrl: 'http://127.0.0.1:1');

  /// endpoint -> 返回的 result.value。
  final Map<String, Map<String, dynamic>> responses;

  /// 调用记录：断言端点与次数用。
  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];

  final List<SessionInfo> _rows;

  @override
  List<SessionInfo> get sessions => _rows;

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    final Map<String, dynamic>? v = responses[endpoint];
    if (v == null) throw StateError('mock 里没有安排 $endpoint');
    return v;
  }

  /// 真实现会先看 `_http == null` 而这里没有连接，所以覆写它：
  /// 解析仍走真实的 [ImportResult.fromValue]，只是数据来自上面的响应表。
  @override
  Future<ImportResult> importSessionToBridge(String sid, {String? cwd}) async {
    final v = await rpc('bridge/import', <String, dynamic>{
      'sessionId': sid,
      if (cwd != null && cwd.isNotEmpty) 'cwd': cwd,
    });
    return ImportResult.fromValue(v);
  }

  /// 某个端点被调用了几次。
  int countOf(String endpoint) =>
      calls.where((c) => c.$1 == endpoint).length;
}

/// bridge/status 的真实形状（只列本条用到的字段）。
Map<String, dynamic> _status({required bool paired}) => <String, dynamic>{
  'connected': paired,
  'host': '192.168.1.114',
  'port': 53900,
  'deviceId': paired ? 'phone-a1' : '',
  'paired': paired,
  'lastError': '',
};

/// 页面上所有可读文本（菜单行与 SnackBar 都是 Text）。
String _texts(WidgetTester tester) {
  final parts = <String>[
    for (final Text w in tester.widgetList<Text>(find.byType(Text)))
      w.data ?? w.textSpan?.toPlainText() ?? '',
  ];
  return parts.join('\n');
}

/// 挂载抽屉，返回假客户端。
Future<_FakeClient> _pump(
  WidgetTester tester, {
  required Map<String, Map<String, dynamic>> responses,
}) async {
  tester.view.physicalSize = const Size(360, 720);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final _FakeClient fake = _FakeClient(
    <String, Map<String, dynamic>>{...responses},
  );
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 320,
          height: 640,
          child: SessionDrawer(client: fake),
        ),
      ),
    ),
  );
  await tester.pump();
  return fake;
}

/// 面包屑菜单打开后的排空：MenuAnchor 面板里的 Scrollbar 与本页 ListView 会
/// 在测试宿主里抢 PrimaryScrollController（这属测试环境限制，
/// 见 `composer_controls_layout_test.dart` 的同样说明），真实设备上不触发。
/// 把这层断言吞掉，才能继续断言菜单文字与点击行为。
void _drainMenuAssertions(WidgetTester tester) {
  for (var i = 0; i < 4; i++) {
    tester.takeException();
  }
}

/// 打开某行的「更多」菜单。
Future<void> _openMenu(WidgetTester tester) async {
  await tester.tap(find.byIcon(Icons.more_horiz).first);
  await tester.pump();
  _drainMenuAssertions(tester);
  await tester.pump(const Duration(milliseconds: 400));
  _drainMenuAssertions(tester);
}

void main() {
  testWidgets('行尾菜单里有「搬到电脑」，且排在归档之前', (
    WidgetTester tester,
  ) async {
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'bridge/status': _status(paired: false),
    });
    await _openMenu(tester);

    final String menu = _texts(tester);
    for (final String label in <String>[
      '重命名',
      '复制会话 ID',
      '分支',
      '搬到电脑',
      '归档',
    ]) {
      expect(menu.contains(label), isTrue, reason: '菜单缺少项：$label');
    }
    // 顺序：搬到电脑在分支之后、归档之前（不在破坏性动作区）。
    final int forkAt = menu.indexOf('分支');
    final int importAt = menu.indexOf('搬到电脑');
    final int archiveAt = menu.indexOf('归档');
    expect(forkAt < importAt, isTrue, reason: '搬到电脑 应在 分支 之后');
    expect(importAt < archiveAt, isTrue, reason: '搬到电脑 应在 归档 之前');
  });

  testWidgets('未配对：提示去 设置 → 电脑连接，且不发 bridge/import', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'bridge/status': _status(paired: false),
      },
    );
    await _openMenu(tester);
    await tester.tap(find.text('搬到电脑'));
    await tester.pump();
    _drainMenuAssertions(tester);
    await tester.pump(const Duration(milliseconds: 400));
    _drainMenuAssertions(tester);

    expect(_texts(tester).contains('设置 → 电脑连接'), isTrue);
    expect(fake.countOf('bridge/import'), 0);
    expect(fake.countOf('bridge/status'), 1);
  });

  testWidgets('已配对 + ok:true：SnackBar 显示真实事件数 7', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'bridge/status': _status(paired: true),
        'bridge/import': <String, dynamic>{
          'ok': true,
          'sessionId': 'desktop-sess-9',
          'eventCount': 7,
          'localEventCount': 7,
        },
      },
    );
    await _openMenu(tester);
    await tester.tap(find.text('搬到电脑'));
    await tester.pump();
    _drainMenuAssertions(tester);
    await tester.pump(const Duration(milliseconds: 400));
    _drainMenuAssertions(tester);

    final String text = _texts(tester);
    expect(text.contains('已搬到电脑'), isTrue);
    expect(text.contains('7 条事件'), isTrue, reason: '事件数必须是返回值里的 7');
    expect(fake.countOf('bridge/import'), 1);
    // 参数是扁平 {sessionId}，与内核 ArgsShape::kFlat 对应。
    final Map<String, dynamic> args = fake.calls
        .firstWhere((c) => c.$1 == 'bridge/import')
        .$2;
    expect(args['sessionId'], 'sess-phone-1');
  });

  testWidgets('已配对 + error 是对象：SnackBar 含 unauthenticated', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'bridge/status': _status(paired: true),
        'bridge/import': <String, dynamic>{
          'ok': false,
          'error': <String, dynamic>{
            'code': 'unauthenticated',
            'message': 'unauthenticated',
          },
        },
      },
    );
    await _openMenu(tester);
    await tester.tap(find.text('搬到电脑'));
    await tester.pump();
    _drainMenuAssertions(tester);
    await tester.pump(const Duration(milliseconds: 400));
    _drainMenuAssertions(tester);

    expect(_texts(tester).contains('unauthenticated'), isTrue);
    expect(fake.countOf('bridge/import'), 1);
  });

  testWidgets('已配对 + error 是字符串：SnackBar 含 no-such-session', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'bridge/status': _status(paired: true),
        'bridge/import': <String, dynamic>{
          'ok': false,
          'error': 'no-such-session',
        },
      },
    );
    await _openMenu(tester);
    await tester.tap(find.text('搬到电脑'));
    await tester.pump();
    _drainMenuAssertions(tester);
    await tester.pump(const Duration(milliseconds: 400));
    _drainMenuAssertions(tester);

    expect(_texts(tester).contains('no-such-session'), isTrue);
    expect(fake.countOf('bridge/import'), 1);
  });

  group('ImportResult.fromValue', () {
    test('ok:true 带出 eventCount 与电脑侧 id', () {
      final ImportResult r = ImportResult.fromValue(<String, dynamic>{
        'ok': true,
        'sessionId': 'desktop-sess-9',
        'eventCount': 7,
      });
      expect(r.ok, isTrue);
      expect(r.error, isNull);
      expect(r.eventCount, 7);
      expect(r.desktopSessionId, 'desktop-sess-9');
    });

    test('error 对象：code 与 message 都拼进可读文本', () {
      final ImportResult r = ImportResult.fromValue(<String, dynamic>{
        'ok': false,
        'error': <String, dynamic>{
          'code': 'unauthenticated',
          'message': 'unauthenticated',
        },
      });
      expect(r.ok, isFalse);
      expect(r.error, 'unauthenticated: unauthenticated');
    });

    test('error 对象里只有 code 时用 code', () {
      final ImportResult r = ImportResult.fromValue(<String, dynamic>{
        'ok': false,
        'error': <String, dynamic>{'code': 'pair-required'},
      });
      expect(r.error, 'pair-required');
    });

    test('error 对象为空 {} 时 jsonEncode 兜底（不是空串）', () {
      final ImportResult r = ImportResult.fromValue(<String, dynamic>{
        'ok': false,
        'error': <String, dynamic>{},
      });
      expect(r.error, '{}');
    });

    test('error 是字符串就用原文', () {
      final ImportResult r = ImportResult.fromValue(<String, dynamic>{
        'ok': false,
        'error': 'no-such-session',
      });
      expect(r.error, 'no-such-session');
    });

    test('error 既不是对象也不是字符串：退回 message', () {
      final ImportResult r = ImportResult.fromValue(<String, dynamic>{
        'ok': false,
        'message': '电脑侧拒绝了这次搬运',
      });
      expect(r.error, '电脑侧拒绝了这次搬运');
    });

    test('啥都没有时兜底「搬到电脑失败」', () {
      final ImportResult r = ImportResult.fromValue(<String, dynamic>{"ok": false});
      expect(r.error, '搬到电脑失败');
    });
  });
}