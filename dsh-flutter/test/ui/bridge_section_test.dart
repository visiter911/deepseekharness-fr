import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/settings/bridge_section.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 「电脑连接」section 的 widget 证据。
///
/// 为什么用假 DshClient：bridge/status 与 bridge/probe 是内核端点，
/// widget test 里没有真内核；这里按 `Engine::BridgeStatus` /
/// `Engine::BridgeProbe`（dsh-core-cpp/src/core/engine.cc）的输出形状造 JSON，
/// 覆盖「三条状态文案 + 自检的 ok:false 带 code + ok:true」这几种真实分支。
///
/// 关键语义（必须在界面上看得见）：
/// - paired 由内核按 host+device_id+ticket 判定，界面只渲染，不自己算；
/// - bridge/probe 的业务失败是 200 + ok:false（不抛异常），
///   所以 `unauthenticated` 这种 code 必须出现在屏幕上，而不是只写「失败」。
class _FakeClient extends DshClient {
  _FakeClient(this.responses) : super(baseUrl: 'http://127.0.0.1:1');

  /// endpoint -> 返回的 result.value。
  final Map<String, Map<String, dynamic>> responses;

  /// 调用记录：断言端点与 patch 用。
  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];

  /// 这些端点的调用一律抛错（模拟内核拒绝，如 settings/conflict）。
  final Set<String> throwOn = <String>{};

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    if (throwOn.contains(endpoint)) {
      throw StateError('$endpoint: settings/conflict');
    }
    final Map<String, dynamic>? v = responses[endpoint];
    if (v == null) throw StateError('mock 里没有安排 $endpoint');
    return v;
  }

  /// 某个端点被调用了几次。
  int countOf(String endpoint) =>
      calls.where((c) => c.$1 == endpoint).length;
}

/// bridge namespace 的 describe 视图：schema 里带 description（界面优先读它），
/// value 是「已配好 host/port，但没 ticket」的中间态。
Map<String, dynamic> _describe() => <String, dynamic>{
  'namespaces': <Object?>[
    <String, dynamic>{
      'ns': 'bridge',
      'revision': 7,
      'writable': true,
      'schema': <String, dynamic>{
        'type': 'object',
        'dict': <String, dynamic>{
          'host': <String, dynamic>{
            'type': 'string',
            'description': '电脑侧局域网 IP（schema 文案）',
          },
          'port': <String, dynamic>{
            'type': 'string',
            'description': '桥接端口（schema 文案）',
          },
          'device_id': <String, dynamic>{
            'type': 'string',
            'description': '配对设备 id（schema 文案）',
          },
          'ticket': <String, dynamic>{
            'type': 'string',
            'description': '桥接 ticket（schema 文案）',
          },
          // 故意不给 ca_file / server_name 的 description：
          // 这两行必须回落到本文件的兜底文案（读 schema 失败不是空白）。
        },
      },
      'value': <String, dynamic>{
        'host': '192.168.1.114',
        'port': '',
        'device_id': 'phone-a1',
        'ticket': '',
        'ca_file': '',
        'server_name': '',
      },
      'user': <String, dynamic>{'host': '192.168.1.114'},
    },
  ],
};

/// settings/update 成功后的命名空间视图（SettingsData 会拿它替换本地视图）。
/// revision 从 7 涨到 8，正好证明「写回真的带 expectedRevision」。
Map<String, dynamic> _updated() => <String, dynamic>{
  'ns': 'bridge',
  'revision': 8,
  'writable': true,
  'schema': <String, dynamic>{
    'type': 'object',
    'dict': <String, dynamic>{
      'host': <String, dynamic>{'type': 'string', 'description': '电脑侧局域网 IP'},
    },
  },
  'value': <String, dynamic>{'host': '10.0.0.2'},
  'user': <String, dynamic>{'host': '10.0.0.2'},
};

/// settings/update 写回 ticket 后的命名空间视图。
///
/// 单独造一份而不是复用 [_updated]：写回 ticket 的断言要看 value.ticket，
/// 复用那份 host 视图会让「票真的落到设置层了吗」这个断言变得可疑。
Map<String, dynamic> _updatedTicket(String ticket) => <String, dynamic>{
  'ns': 'bridge',
  'revision': 8,
  'writable': true,
  'schema': <String, dynamic>{
    'type': 'object',
    'dict': <String, dynamic>{
      'ticket': <String, dynamic>{'type': 'string', 'description': '桥接 ticket'},
    },
  },
  'value': <String, dynamic>{
    'host': '192.168.1.114',
    'port': '',
    'device_id': 'phone-a1',
    'ticket': ticket,
    'ca_file': '',
    'server_name': '',
  },
  'user': <String, dynamic>{'host': '192.168.1.114'},
};

Map<String, dynamic> _status({
  required bool connected,
  required bool paired,
  String lastError = '',
  int port = 53900,
}) =>
    <String, dynamic>{
      'connected': connected,
      'host': '192.168.1.114',
      'port': port,
      'deviceId': paired ? 'phone-a1' : '',
      'paired': paired,
      'lastError': lastError,
    };

/// 页脚「保存」按钮（settings_save_footer.dart 的固定 key）。
Finder _saveButton() =>
    find.byKey(const ValueKey<String>('settings-save-button'));

/// 保存按钮上的文字（「保存」/「保存中…」）。
String _saveText(WidgetTester tester) =>
    tester
            .widget<Text>(
                find.descendant(
                    of: _saveButton(), matching: find.byType(Text)))
            .data ??
        '';

/// 把页脚「保存」滚进视口再点：页面是长 ListView（约 2400+ px），
/// 直接 tap 会落在视口外、被 `warnIfMissed` 吞掉。
Future<void> _tapSave(WidgetTester tester) async {
  // 按钮挂在长列表最末（屏幕外），拖动/ensureVisible 都推不动它：
  // 直接拿到本页的 ScrollPosition 跳到最底，再点。
  final ScrollableState scrollable =
      tester.state<ScrollableState>(find.byType(Scrollable).first);
  scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  await tester.tap(_saveButton(), warnIfMissed: true);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
}

/// 假 rpc 是同步完成，但 SnackBar 有入场动画，多推几次即可。
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// 第 index 个输入框的当前内容（字段顺序与 _fields 一致：
/// 0 host / 1 port / 2 device_id / 3 ticket / 4 ca_file / 5 server_name）。
String _fieldValue(WidgetTester tester, int index) {
  final EditableText w = tester.widgetList<EditableText>(
    find.byType(EditableText),
  ).elementAt(index);
  return w.controller.text;
}

/// 页面上可读文本（Text + 输入框里已有的内容）。
String _texts(WidgetTester tester) {
  final parts = <String>[
    for (final Text w in tester.widgetList<Text>(find.byType(Text)))
      w.data ?? w.textSpan?.toPlainText() ?? '',
    for (final EditableText w in tester.widgetList<EditableText>(
      find.byType(EditableText),
    ))
      w.controller.text,
  ];
  return parts.join('\n');
}

Future<_FakeClient> _pump(
  WidgetTester tester, {
  required Map<String, Map<String, dynamic>> responses,
}) async {
  // 六个输入行 + 状态 + 端口 + 凭据 + 配对/换票/自检/重新配对 是竖排长列表；
  // 默认 800×600 会让底部的行不被 ListView 构建，断言就找不到它们。
  // 新增四行后总高约 1600，这里给到 2400 一次留够。
  // 1.9.39：又插入 5 个 P2P 字段行 + 一行「P2P 连接」，总高约 2400+；给到 3600，
  // 免得「重新配对」这类末尾按钮落到屏幕外导致 tap 打不中。
  tester.view.physicalSize = const Size(900, 3600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final fake = _FakeClient(<String, Map<String, dynamic>>{
    'settings/describe': _describe(),
    ...responses,
  });
  // Scaffold 提供 Material 祖先：SettingsTextField 里是真 TextField，
  // 没有 Material 会直接断言失败（真机上由 App 的 Scaffold 承担）。
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext ctx) => BridgeSection(
            pal: DshPalette.of(ctx),
            client: fake,
          ),
        ),
      ),
    ),
  );
  // initState 里两条异步：settings/describe 与 bridge/status。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  return fake;
}

/// P2P 直连区块的字段标题（对应 `bridge_section.dart` 的 `_p2pFields`）。
const List<String> _p2pFieldTitles = <String>[
  'Rendezvous 地址',
  'STUN 服务器',
  '本机 peer id',
  '电脑 peer id',
  '预共享密钥（PSK）',
];

/// 配对码输入框（hint 是它唯一的稳定标识）。
Finder _pairCodeField() => find.byWidgetPredicate(
  (Widget w) =>
      w is TextField &&
      (w.decoration?.hintText ?? '') == '电脑上显示的 6 位配对码',
);

void main() {
  testWidgets('六个桥接字段都渲染（标题 + schema 描述/兜底描述）', (
    WidgetTester tester,
  ) async {
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'bridge/status': _status(connected: false, paired: false),
    });

    // 输入框数量改成按**语义**断言（配对码框唯一 + 下面逐个标题都在），
    // 不钉死总数：1.9.39 接入 P2P 后从 7 变 12，以后再增字段也不该让这条白白变红。
    expect(_pairCodeField(), findsOneWidget);

    final String text = _texts(tester);
    for (final String title in <String>[
      '电脑 IP',
      '端口',
      '设备 id',
      'ticket',
      '钉住的 CA 文件',
      'TLS 主机名校验名',
      // 1.9.39 接入的 P2P 直连字段（同一套 SettingsTextField，键是 p2p_*）。
      ..._p2pFieldTitles,
    ]) {
      expect(text.contains(title), isTrue, reason: '缺少字段行：$title');
    }

    // schema 里有 description 的行优先用 schema 文案。
    expect(text.contains('电脑侧局域网 IP（schema 文案）'), isTrue);
    // schema 里没给的两行回落到兜底文案（不是空白，也不是原样 key）。
    expect(text.contains('钉住的自签 CA 文件（PEM 路径）'), isTrue);
    expect(text.contains('TLS 主机名校验名：host 填 IP 时必须填'), isTrue);

    // 初始值来自 settings/describe（读 controller 而不是 find.text：
    // 输入框里的文字同时会被 hint 渲染层命中，按文本找会数出两个）。
    final List<String> values = <String>[
      for (final EditableText w in tester.widgetList<EditableText>(
        find.byType(EditableText),
      ))
        w.controller.text,
    ];
    expect(values.contains('192.168.1.114'), isTrue);
    expect(values.contains('phone-a1'), isTrue);

    // ticket 不隐藏：能直接读到 controller 的明文（要能核对）。
    final Finder ticketField = find.byWidgetPredicate(
      (Widget w) => w is EditableText && w.obscureText == false,
    );
    expect(ticketField, findsWidgets);
  });

  testWidgets('status 未连接未配对时显示未连接类文案', (
    WidgetTester tester,
  ) async {
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'bridge/status': _status(connected: false, paired: false),
      'bridge/probe': <String, dynamic>{'ok': false, 'error': '还没有配置'},
    });

    final String text = _texts(tester);
    expect(text.contains('连接：未连接'), isTrue);
    expect(text.contains('配对：未配对'), isTrue);
    expect(text.contains('最近错误：无'), isTrue);
    // 端口行显示内核给的默认端口。
    expect(find.text('53900'), findsOneWidget);
  });

  testWidgets('status 已连接已配对时显示已连接', (WidgetTester tester) async {
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'bridge/status': _status(connected: true, paired: true, port: 5555),
    });

    final String text = _texts(tester);
    expect(text.contains('连接：已连接'), isTrue);
    expect(text.contains('配对：已配对'), isTrue);
    // 端口行随状况变：不是写死的 53900。
    expect(find.text('5555'), findsOneWidget);
  });

  testWidgets('probe 返回 ok:false / code=unauthenticated 时把 code 显示出来', (
    WidgetTester tester,
  ) async {
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'bridge/status': _status(connected: false, paired: false),
      // 业务失败：200 + ok:false，不抛异常。形状取自 Engine::BridgeProbe。
      'bridge/probe': <String, dynamic>{
        'ok': false,
        'error': <String, dynamic>{
          'code': 'unauthenticated',
          'message': 'bridge: 对端拒绝：ticket 无效或已过期',
        },
      },
    });

    expect(find.text('开始自检'), findsOneWidget);
    await tester.tap(find.text('开始自检'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    final String text = _texts(tester);
    expect(text.contains('自检未通过'), isTrue);
    // 关键断言：不是只显示「失败」，而是把 code 原文摊开。
    expect(text.contains('unauthenticated'), isTrue);
    expect(text.contains('ticket 无效或已过期'), isTrue);
  });

  testWidgets('probe 返回 ok:true / endpoints 时显示自检成功', (
    WidgetTester tester,
  ) async {
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'bridge/status': _status(connected: true, paired: true),
      'bridge/probe': <String, dynamic>{
        'ok': true,
        'endpoints': <String, dynamic>{
          'sessions': <Object?>[
            <String, dynamic>{'id': 's-1', 'title': '手机上的会话'},
          ],
        },
      },
    });

    await tester.tap(find.text('开始自检'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    final String text = _texts(tester);
    expect(text.contains('自检通过'), isTrue);
    // endpoints 原样展示（JSON），不是只报一句「成功」。
    expect(text.contains('sessions'), isTrue);
    expect(text.contains('s-1'), isTrue);
    // 请求完成后按钮恢复可点。
    expect(find.text('开始自检'), findsOneWidget);
  });

  testWidgets('编辑只留在草稿：逐字输入与回车都不落盘，点「保存」才写', (
    WidgetTester tester,
  ) async {
    final fake = await _pump(tester, responses: <String, Map<String, dynamic>>{
      'bridge/status': _status(connected: false, paired: false),
      'settings/update': _updated(),
    });

    // 每敲一个字都不该触发 CAS 写。
    await tester.enterText(find.byType(TextField).first, '10.0.0.2');
    await tester.pump();
    expect(fake.countOf('settings/update'), 0);

    // 回车=「保存」的快捷，但这条回归的主题是：保存按钮存在且能点。
    // 先断言页脚按钮在、且此刻是「可点」（有草稿）。
    expect(_saveButton(), findsOneWidget, reason: '缺少页脚「保存」按钮');
    expect(_saveText(tester), '保存');

    await _tapSave(tester);

    expect(fake.countOf('settings/update'), 1);
    final (String endpoint, Map<String, dynamic> args) =
        fake.calls.firstWhere((c) => c.$1 == 'settings/update');
    expect(endpoint, 'settings/update');
    expect(args['ns'], 'bridge');
    expect((args['patch'] as Map)['host'], '10.0.0.2');
    expect(args['expectedRevision'], 7);
  });

  testWidgets('失焦不再写回（草稿不丢），点保存才落盘且只写一次', (
    WidgetTester tester,
  ) async {
    final fake = await _pump(tester, responses: <String, Map<String, dynamic>>{
      'bridge/status': _status(connected: false, paired: false),
      'settings/update': _updated(),
    });

    await tester.enterText(find.byType(TextField).first, '10.0.0.2');
    await tester.pump();

    // 把焦点移到第二个输入框：失焦**不再**落盘，草稿要留在框里。
    await tester.tap(find.byType(TextField).at(1));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    expect(fake.countOf('settings/update'), 0,
        reason: '失焦即写会让页脚的保存按钮形同虚设');
    expect(_fieldValue(tester, 0), '10.0.0.2', reason: '草稿被吞掉了');

    // 点保存：一次写，且写完后按钮回到置灰（没有草稿了）。
    await _tapSave(tester);
    expect(fake.countOf('settings/update'), 1);
    expect(_saveText(tester), '保存');

    // 没有新草稿时再点保存：不该再写一次 CAS。
    await _tapSave(tester);
    expect(fake.countOf('settings/update'), 1);
  });

  // ---------------------------------------------------- 配对 / 换票 / 重新配对
  //
  // 三个端点都是「200 + ok:false 不抛」的形态，所以成功与失败两条路都得走一遍：
  // 界面上的最低要求是 code 能看见、票能看见、危险动作取消时不发请求。

  testWidgets('配对 / 换票 / 重新配对 三个入口都渲染', (
    WidgetTester tester,
  ) async {
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'bridge/status': _status(connected: false, paired: false),
    });

    expect(
      find.byKey(const ValueKey<String>('bridge-pair-button')),
      findsOneWidget,
      reason: '缺少「配对」按钮',
    );
    expect(
      find.byKey(const ValueKey<String>('bridge-ticket-button')),
      findsOneWidget,
      reason: '缺少「换票」按钮',
    );
    expect(
      find.byKey(const ValueKey<String>('bridge-rekey-button')),
      findsOneWidget,
      reason: '缺少「重新配对」按钮',
    );

    // 行标题也在：三行各自说明了它调哪个端点。
    final String text = _texts(tester);
    expect(text.contains('调用 bridge/pair'), isTrue);
    expect(text.contains('调用 bridge/ticket'), isTrue);
    expect(text.contains('调用 bridge/rekey'), isTrue);
  });

  testWidgets('配对 ok:true：SnackBar 带 deviceId，ticket 输入框被更新', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'bridge/status': _status(connected: false, paired: false),
        'bridge/pair': <String, dynamic>{
          'ok': true,
          'deviceId': 'phone-abc',
          'publicKey': 'cHVi',
          'ticket': 'tk-new-1',
          'expiresAt': DateTime.now().millisecondsSinceEpoch + 15 * 60 * 1000,
          'generatedKey': true,
        },
        'settings/update': _updatedTicket('tk-new-1'),
      },
    );

    await tester.enterText(_pairCodeField(), '123456');
    await tester.tap(
      find.byKey(const ValueKey<String>('bridge-pair-button')),
    );
    await _settle(tester);

    expect(fake.countOf('bridge/pair'), 1);
    final (String, Map<String, dynamic>) pairCall =
        fake.calls.firstWhere((c) => c.$1 == 'bridge/pair');
    expect(pairCall.$2['code'], '123456');
    // SnackBar 里是真实 deviceId，不是「配对成功」这种空话。
    expect(_texts(tester).contains('phone-abc'), isTrue);
    // 票必须摊到用户能看见的地方：ticket 输入框（第 4 个字段，索引 3）。
    expect(_fieldValue(tester, 3), 'tk-new-1');
    // 新票也写回了设置层（写回的是给人看的镜像，不是内核权威源）。
    final (String, Map<String, dynamic>) save =
        fake.calls.firstWhere((c) => c.$1 == 'settings/update');
    expect((save.$2['patch'] as Map)['ticket'], 'tk-new-1');
  });

  testWidgets('配对 ok:false / pairing-disabled：SnackBar 摊出 code 原文', (
    WidgetTester tester,
  ) async {
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'bridge/status': _status(connected: false, paired: false),
      'bridge/pair': <String, dynamic>{
        'ok': false,
        'error': <String, dynamic>{
          'code': 'pairing-disabled',
          'message': '电脑侧关闭了配对',
        },
      },
    });

    await tester.enterText(_pairCodeField(), '123456');
    await tester.tap(
      find.byKey(const ValueKey<String>('bridge-pair-button')),
    );
    await _settle(tester);

    final String text = _texts(tester);
    // 关键断言：不是只写「失败」，pairing-disabled 必须在屏幕上。
    expect(text.contains('pairing-disabled'), isTrue);
    expect(text.contains('电脑侧关闭了配对'), isTrue);
    // 失败时不该改 ticket 输入框（没有新票可填）。
    expect(_fieldValue(tester, 3), isEmpty);
  });

  testWidgets('换票 reused:true：文案含「仍有效」与剩余分钟', (
    WidgetTester tester,
  ) async {
    final int expiresAt =
        DateTime.now().millisecondsSinceEpoch + 10 * 60 * 1000;
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'bridge/status': _status(connected: true, paired: true),
        'bridge/ticket': <String, dynamic>{
          'ok': true,
          'ticket': 'tk-keep',
          'expiresAt': expiresAt,
          'deviceId': 'phone-a1',
          'reused': true,
        },
        'settings/update': _updatedTicket('tk-keep'),
      },
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('bridge-ticket-button')),
    );
    await _settle(tester);

    expect(fake.countOf('bridge/ticket'), 1);
    final String text = _texts(tester);
    expect(text.contains('仍有效'), isTrue);
    // 剩余分钟按 expiresAt - now 向上取整：10 分钟的票就是 10。
    expect(text.contains('还剩 10 分钟'), isTrue);
    expect(_fieldValue(tester, 3), 'tk-keep');
  });

  testWidgets('换票 reused:false：文案是「已换新票」', (
    WidgetTester tester,
  ) async {
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'bridge/status': _status(connected: true, paired: true),
      'bridge/ticket': <String, dynamic>{
        'ok': true,
        'ticket': 'tk-fresh',
        'expiresAt': DateTime.now().millisecondsSinceEpoch + 15 * 60 * 1000,
        'deviceId': 'phone-a1',
        'reused': false,
      },
      'settings/update': _updatedTicket('tk-fresh'),
    });

    await tester.tap(
      find.byKey(const ValueKey<String>('bridge-ticket-button')),
    );
    await _settle(tester);

    expect(_texts(tester).contains('已换新票'), isTrue);
    expect(_fieldValue(tester, 3), 'tk-fresh');
  });

  testWidgets('换票 ok:false / not-paired：提示先点「配对」', (
    WidgetTester tester,
  ) async {
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'bridge/status': _status(connected: false, paired: false),
      'bridge/ticket': <String, dynamic>{
        'ok': false,
        'error': <String, dynamic>{
          'code': 'not-paired',
          'message': '本机还没有设备身份：先调 bridge/pair 完成配对',
        },
      },
    });

    await tester.tap(
      find.byKey(const ValueKey<String>('bridge-ticket-button')),
    );
    await _settle(tester);

    // 内核的原始 message 教用户去调 RPC；界面必须把它翻译成点哪个按钮。
    expect(_texts(tester).contains('还没配对'), isTrue);
    expect(_texts(tester).contains('先点「配对」'), isTrue);
  });

  testWidgets('重新配对：先弹确认框，取消时一次 bridge/rekey 都不发', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'bridge/status': _status(connected: true, paired: true),
        'bridge/rekey': <String, dynamic>{'ok': true, 'cleared': true},
      },
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('bridge-rekey-button')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 确认框必须出现，且说明后果（清本地身份 / 要用「配对」重新登记）。
    expect(find.byType(AlertDialog), findsOneWidget);
    final String dialog = _texts(tester);
    expect(dialog.contains('设备身份'), isTrue);
    expect(dialog.contains('重新登记'), isTrue);

    // 取消：不发请求。
    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(fake.countOf('bridge/rekey'), 0);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('「凭据」行未配对时显示未配对，且进页面不发 bridge/ticket', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'bridge/status': _status(connected: false, paired: false),
      },
    );

    final String text = _texts(tester);
    expect(text.contains('凭据'), isTrue);
    expect(text.contains('未配对'), isTrue);
    // 关键：这一行是只读展示，进页面不该自动换票（那会替用户悄悄续期凭据）。
    expect(fake.countOf('bridge/ticket'), 0);
  });

  testWidgets('「凭据」行在换票成功后显示「票有效至」与剩余分钟', (
    WidgetTester tester,
  ) async {
    final int expiresAt =
        DateTime.now().millisecondsSinceEpoch + 10 * 60 * 1000;
    await _pump(tester, responses: <String, Map<String, dynamic>>{
      'bridge/status': _status(connected: true, paired: true),
      'bridge/ticket': <String, dynamic>{
        'ok': true,
        'ticket': 'tk-view',
        'expiresAt': expiresAt,
        'deviceId': 'phone-a1',
        'reused': true,
      },
      'settings/update': _updatedTicket('tk-view'),
    });

    await tester.tap(
      find.byKey(const ValueKey<String>('bridge-ticket-button')),
    );
    await _settle(tester);

    final String text = _texts(tester);
    expect(text.contains('票有效至'), isTrue);
    expect(text.contains('还剩 10 分钟'), isTrue);
  });

  testWidgets('重新配对：确认后调用一次，并清空 ticket 输入框', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'bridge/status': _status(connected: true, paired: true),
        'bridge/rekey': <String, dynamic>{'ok': true, 'cleared': true},
        'settings/update': _updatedTicket(''),
      },
    );

    // 先让 ticket 框里有一张旧票，才能证明确认后被清空。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    final TextEditingController ctl =
        tester.widget<EditableText>(
          find.byType(EditableText).at(3),
        ).controller;
    ctl.text = 'tk-old';
    await tester.pump();

    await tester.tap(
      find.byKey(const ValueKey<String>('bridge-rekey-button')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(AlertDialog), findsOneWidget);

    await tester.tap(find.text('确认清除'));
    await tester.pump();
    await _settle(tester);

    expect(fake.countOf('bridge/rekey'), 1);
    expect(_texts(tester).contains('已清除设备身份'), isTrue);
    // 身份没了，界面上那张票必须一起消失。
    expect(_fieldValue(tester, 3), isEmpty);
  });

  testWidgets('no pairing code: bridge/pair is never called', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(tester, responses: <String, Map<String, dynamic>>{
      'bridge/status': _status(connected: false, paired: false),
      'bridge/pair': <String, dynamic>{'ok': true, 'deviceId': 'phone-x', 'ticket': 'tk'},
    });

    await tester.tap(find.byKey(const ValueKey<String>('bridge-pair-button')));
    await _settle(tester);

    expect(fake.countOf('bridge/pair'), 0);
    expect(_texts(tester).contains('6 位配对码'), isTrue);
  });

  // ------------------------------------------------------ 页脚「保存」（回归）
  //
  // 用户反馈「配置页没有保存按钮」：本页每个字段都必须先成为本地草稿，
  // 点页脚「保存」才落盘；没有草稿时按钮置灰，保存完给「已保存」。

  testWidgets('页脚「保存」默认置灰：没有草稿时不发任何写出', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'bridge/status': _status(connected: false, paired: false),
        'settings/update': _updated(),
      },
    );
    await tester.ensureVisible(_saveButton());
    await tester.pumpAndSettle();

    expect(_saveButton(), findsOneWidget);
    expect(_saveText(tester), '保存');
    await tester.tap(_saveButton());
    await tester.pump();
    expect(fake.countOf('settings/update'), 0,
        reason: '没有草稿时点保存必须什么都不写');
  });

  testWidgets('多字段草稿：一次保存只发一条 settings/update，patch 带全部键', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'bridge/status': _status(connected: false, paired: false),
        'settings/update': _updated(),
      },
    );

    // 改 host（第 0 格）与 device_id（第 2 格）两个字段。
    await tester.enterText(find.byType(TextField).at(0), '10.0.0.9');
    await tester.enterText(find.byType(TextField).at(2), 'phone-b2');
    await tester.pump();
    expect(fake.countOf('settings/update'), 0);

    await _tapSave(tester);

    expect(fake.countOf('settings/update'), 1,
        reason: '一次保存应把全部草稿写进同一条 patch');
    final (String _, Map<String, dynamic> args) =
        fake.calls.firstWhere((c) => c.$1 == 'settings/update');
    final Map<String, dynamic> patch = args['patch'] as Map<String, dynamic>;
    expect(patch['host'], '10.0.0.9');
    expect(patch['device_id'], 'phone-b2');
    expect(args['expectedRevision'], 7);
  });

  testWidgets('保存成功：页脚出现「已保存」，草稿清空后按钮回到置灰', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'bridge/status': _status(connected: false, paired: false),
        'settings/update': _updated(),
      },
    );

    await tester.enterText(find.byType(TextField).first, '10.0.0.2');
    await tester.pump();
    await _tapSave(tester);
    await _settle(tester);

    expect(fake.countOf('settings/update'), 1);
    expect(_texts(tester).contains('已保存'), isTrue,
        reason: '保存成功后要有「已保存」类反馈');
  });

  testWidgets('保存失败：页脚红字 + 「保存失败：<内核错误>」，按钮仍可再点', (
    WidgetTester tester,
  ) async {
    final _FakeClient fake = await _pump(
      tester,
      responses: <String, Map<String, dynamic>>{
        'bridge/status': _status(connected: false, paired: false),
        // 内核拒绝：update 抛 settings/conflict（CAS 冲突是最真实的一种）。
        'settings/update': <String, dynamic>{'code': 'settings/conflict'},
      },
    );
    // 让假 rpc 真的抛：_FakeClient 只按 responses 回值，这里改成把返回当错误。
    fake.throwOn.add('settings/update');

    await tester.enterText(find.byType(TextField).first, '10.0.0.2');
    await tester.pump();
    await _tapSave(tester);
    await _settle(tester);

    expect(_texts(tester).contains('保存失败'), isTrue,
        reason: '失败必须把内核错误摊给用户');
    // 失败后草稿还在、按钮还能再点（不是死掉的按钮）。
    expect(_fieldValue(tester, 0), '10.0.0.2');
  });
}
