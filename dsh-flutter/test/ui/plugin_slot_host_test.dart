import 'dart:async';
import 'dart:io';

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/ui/plugin_host_view.dart';
import 'package:dsh_flutter/ui/plugin_slot_host.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 假内核：把 plugin/slots 与 plugin/render 的返回值按脚本排队吐出来。
///
/// 为什么用 mock：plugin/slots 端点刚由另一条线（p1）落到内核里，本机模拟器
/// 上装的 APK 还是旧内核，跑不到真端点。这里的 mock JSON **逐字段照抄**
/// `Engine::PluginSlots` 的输出形状（见 dsh-core-cpp/src/pluginhost/install_rpc.cc），
/// 以及 ui-goal 在 ctx-data.js 里发布的 `__dshSlots.goal` 包装组件协议。
class FakeClient extends DshClient {
  FakeClient() : super(baseUrl: 'http://127.0.0.1:1');

  /// 端点 -> 依次返回的 payload。
  final Map<String, List<Map<String, dynamic>>> scripts =
      <String, List<Map<String, dynamic>>>{};

  /// 调用记录（断言顺序与参数用）。
  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    final List<Map<String, dynamic>>? queue = scripts[endpoint];
    if (queue == null || queue.isEmpty) {
      throw StateError('mock 里没有安排 $endpoint');
    }
    return queue.length == 1 ? queue.first : queue.removeAt(0);
  }
}

/// 内核 plugin/slots 里插件自己发布的样式表（Engine::PluginSlots 的 stylesheets）。
///
/// 内容直接取 assets/css 的两份 module.css：本用例只验证「宿主把内核给的
/// CSS 拿去级联」，不验证类名哈希是否与设备上的插件版本一致。
List<Object?> stylesheetsFixture() => <Object?>[
      for (final String path in <String>[
        'assets/css/GoalBar.module.css',
        'assets/css/GoalCommandInputView.module.css',
      ])
        <String, dynamic>{
          'path': path,
          'text': File(path).readAsStringSync(),
        },
    ];
/// ui-goal 的 GoalBar 元素树（简化到本测试需要的最小形状）：
/// 一个 dock/bar 两层盒子 + 一个带 onClick 的按钮。
Map<String, dynamic> goalTree() => <String, dynamic>{
      'type': 'div',
      'props': <String, dynamic>{'className': 'wAZXaW_dock'},
      'children': <Object?>[
        <String, dynamic>{
          'type': 'div',
          'props': <String, dynamic>{'className': 'wAZXaW_bar'},
          'children': <Object?>[
            <String, dynamic>{
              'type': 'span',
              'props': <String, dynamic>{'className': 'wAZXaW_label'},
              'children': <Object?>[
                <String, dynamic>{
                  'type': '#text',
                  'props': <String, dynamic>{'value': '进行中的目标'},
                },
              ],
            },
            <String, dynamic>{
              'type': 'span',
              'props': <String, dynamic>{'className': 'wAZXaW_objective'},
              'children': <Object?>[
                <String, dynamic>{
                  'type': '#text',
                  'props': <String, dynamic>{'value': '把插件 dock 画到输入框底部'},
                },
              ],
            },
            <String, dynamic>{
              'type': 'button',
              'props': <String, dynamic>{
                'className': 'wAZXaW_iconBtn',
                'aria-label': '清除目标',
                'onClick': <String, dynamic>{'__fn': 'fn:7'},
              },
              'children': <Object?>[
                <String, dynamic>{
                  'type': '#text',
                  'props': <String, dynamic>{'value': '×'},
                },
              ],
            },
          ],
        },
      ],
    };

Map<String, dynamic> renderResponse(String pluginId) => <String, dynamic>{
      'element': goalTree(),
      'hookCalls': <Object?>[],
      'effects': <Object?>[],
      'pluginId': pluginId,
      'componentPath': '__dshSlots.goal',
      'hookCount': 0,
      'hookOverflow': false,
    };


/// 可挂起 `plugin/slots` 的假客户端：用来验证换 slot 期间旧响应/旧状态不会串台。
class GatedClient extends FakeClient {
  final Map<String, Completer<Map<String, dynamic>>> gates =
      <String, Completer<Map<String, dynamic>>>{};

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) {
    final Completer<Map<String, dynamic>>? gate = gates[endpoint];
    if (gate != null) {
      calls.add((endpoint, args));
      return gate.future;
    }
    return super.rpc(endpoint, args);
  }
}

Map<String, dynamic> _slotCatalog(String slotName, String entryId) =>
    <String, dynamic>{
      'plugins': <Object?>[
        <String, dynamic>{
          'id': 'ui-goal',
          'slots': <Object?>[
            <String, dynamic>{
              'name': slotName,
              'id': entryId,
              'order': 10,
              'hasComponent': true,
            },
          ],
          'stylesheets': <Object?>[],
        },
      ],
    };

Widget _slotHost(String slotName, DshClient client) => MaterialApp(
      home: Scaffold(
        body: PluginSlotHost(
          slotName: slotName,
          client: client,
          context: const <String, dynamic>{'sessionId': 'sid-1'},
          fallback: const Text('fallback 占位'),
        ),
      ),
    );
void main() {
  // 资源内容预先同步读进内存：testWidgets 跑在 FakeAsync 里，真的
  // File.readAsString（真 IO）永远等不到回调，pump 再多帧也拿不到清单。
  final Map<String, String> assets = <String, String>{};
  setUpAll(() {
    for (final String path in defaultCssFiles) {
      assets[path] = File(path).readAsStringSync();
    }
    assets[defaultIconsPath] = File(defaultIconsPath).readAsStringSync();
    readPluginAsset = (String path) async =>
        assets[path] ?? (throw StateError('测试里没有预读 $path'));
  });

  test('筛 slot：只留匹配 name + hasComponent，按 order 升序', () {
    final Map<String, dynamic> response = <String, dynamic>{
      'plugins': <Object?>[
        <String, dynamic>{
          'id': 'ui-goal',
          'slots': <Object?>[
            <String, dynamic>{
              'name': 'conversation.input.dock',
              'id': 'goal',
              'order': 10,
              'locale': 'ui-goal',
              'hasComponent': true,
            },
            <String, dynamic>{
              'name': 'conversation.chat.node',
              'key': 'tool-call',
              'hasComponent': true,
            },
            <String, dynamic>{
              'name': 'conversation.input.dock',
              'id': 'declared-only',
              'order': 1,
              'hasComponent': false,
            },
          ],
        },
        <String, dynamic>{
          'id': 'ui-other',
          'slots': <Object?>[
            <String, dynamic>{
              'name': 'conversation.input.dock',
              'id': 'other',
              'order': 5,
              'hasComponent': true,
            },
          ],
        },
        <String, dynamic>{'id': 'no-context', 'slots': <Object?>[], 'error': 'x'},
      ],
    };
    final List<PluginSlotEntry> picked =
        selectSlotEntries(response, 'conversation.input.dock');
    expect(picked.length, 2);
    // order 5 的 ui-other 排在 order 10 的 ui-goal 前面。
    expect(picked[0].pluginId, 'ui-other');
    expect(picked[1].pluginId, 'ui-goal');
    // 没有组件的声明项不进结果。
    expect(
      picked.map((PluginSlotEntry e) => e.id),
      isNot(contains('declared-only')),
    );
  });

  test('componentPath：内核给的字段优先，且不依赖 key/id 的重名推导', () {
    // 内核（install_rpc.cc 的 plugin/slots）现在回每条注册项的真实路径。
    // 同名 key（user）在 ui-chat 与 ui-conversation 下都存在，只有 pluginId +
    // componentPath 能区分；两者路径相同（都用 key 做 slug），但组件不同。
    final Map<String, dynamic> response = <String, dynamic>{
      'plugins': <Object?>[
        <String, dynamic>{
          'id': 'ui-chat',
          'slots': <Object?>[
            <String, dynamic>{
              'name': 'conversation.chat.node',
              'key': 'user',
              'componentPath': '__dshSlots.user',
              'factory': false,
              'published': true,
              'hasComponent': true,
            },
            <String, dynamic>{
              'name': 'conversation.chat.user.content',
              'componentPath': '__dshSlots.user_content',
              'factory': true,
              'published': true,
              'hasComponent': true,
            },
          ],
        },
      ],
    };
    final List<PluginSlotEntry> nodes =
        selectSlotEntries(response, 'conversation.chat.node');
    expect(nodes.single.componentPath, '__dshSlots.user');
    expect(nodes.single.resolvedComponentPath, '__dshSlots.user');
    final List<PluginSlotEntry> factories =
        selectSlotEntries(response, 'conversation.chat.user.content');
    expect(factories.single.resolvedComponentPath, '__dshSlots.user_content');
    // 没有 id/key 的工厂定义也能拿到路径 —— 以前只能靠 name 推导。
    expect(factories.single.id, isNull);
    expect(factories.single.key, isNull);
  });

  test('componentPath 回退：老内核只回 component 字段时也认', () {
    const PluginSlotEntry entry = PluginSlotEntry(
      pluginId: 'ui-goal',
      name: 'conversation.input.dock',
      componentPath: '__dshSlots.goal',
    );
    expect(entry.resolvedComponentPath, '__dshSlots.goal');
  });

  test('componentPath 推导：按 ctx-data.js 的 __dshSlots.<slug> 规则', () {
    const PluginSlotEntry entry = PluginSlotEntry(
      pluginId: 'ui-goal',
      name: 'conversation.input.dock',
      id: 'goal-bar',
    );
    expect(entry.resolvedComponentPath, '__dshSlots.goal_bar');
    const PluginSlotEntry explicit = PluginSlotEntry(
      pluginId: 'ui-goal',
      name: 'conversation.input.dock',
      id: 'goal',
      componentPath: 'Panels.GoalBar',
    );
    // 内核显式给的路径优先。
    expect(explicit.resolvedComponentPath, 'Panels.GoalBar');
  });

  testWidgets('有注册项时渲染插件、并派发点击到 plugin/invoke',
      (WidgetTester tester) async {
    final FakeClient client = FakeClient();
    client.scripts['plugin/slots'] = <Map<String, dynamic>>[
      <String, dynamic>{
        'plugins': <Object?>[
          <String, dynamic>{
            'id': 'ui-goal',
            'slots': <Object?>[
              <String, dynamic>{
                'name': 'conversation.input.dock',
                'id': 'goal',
                'order': 10,
                'hasComponent': true,
              },
            ],
            'stylesheets': stylesheetsFixture(),
          },
        ],
      },
    ];
    client.scripts['plugin/render'] = <Map<String, dynamic>>[
      renderResponse('ui-goal'),
    ];
    client.scripts['plugin/invoke'] = <Map<String, dynamic>>[
      <String, dynamic>{'value': null},
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PluginSlotHost(
            slotName: 'conversation.input.dock',
            client: client,
            context: const <String, dynamic>{'sessionId': 'sid-1'},
          ),
        ),
      ),
    );
    // 两帧：第一帧发 plugin/slots，第二帧发 plugin/render。
    await tester.pump();
    await tester.pump();

    expect(client.calls.first.$1, 'plugin/slots');
    final (String, Map<String, dynamic>) renderCall = client.calls.firstWhere(
      ((String, Map<String, dynamic>) c) => c.$1 == 'plugin/render',
    );
    expect(renderCall.$2['pluginId'], 'ui-goal');
    expect(renderCall.$2['componentPath'], '__dshSlots.goal');
    expect(
      (renderCall.$2['props'] as Map<String, dynamic>)['sessionId'],
      'sid-1',
    );
    // 元素树已交给 PluginHostView。
    expect(find.byType(PluginHostView), findsOneWidget);

    // 点按钮：命中推导出来的那个 onClick 盒子。
    // 命中层是 PluginHostView 在插件树之上补的透明 GestureDetector，
    // 最后一个即 button（DOM 顺序最后、绘制在最上层）。
    final Finder hitLayers = find.byType(GestureDetector);
    expect(hitLayers, findsWidgets);
    final Finder button = hitLayers.last;
    debugPrint('hit layer rect = ${tester.getRect(button)}');
    await tester.tap(button);
    await tester.pump();
    expect(
      client.calls.where(
        ((String, Map<String, dynamic>) c) => c.$1 == 'plugin/invoke',
      ),
      isNotEmpty,
    );
  });

  testWidgets('没有插件注册时走 fallback，不占位', (WidgetTester tester) async {
    final FakeClient client = FakeClient();
    client.scripts['plugin/slots'] = <Map<String, dynamic>>[
      <String, dynamic>{'plugins': <Object?>[]},
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PluginSlotHost(
            slotName: 'conversation.input.dock',
            client: client,
            context: const <String, dynamic>{},
            fallback: const Text('fallback 占位'),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('fallback 占位'), findsOneWidget);
  });

  testWidgets('渲染失败时显示可读错误条（插件 id + 错误文本）',
      (WidgetTester tester) async {
    final FakeClient client = FakeClient();
    client.scripts['plugin/slots'] = <Map<String, dynamic>>[
      <String, dynamic>{
        'plugins': <Object?>[
          <String, dynamic>{
            'id': 'ui-goal',
            'slots': <Object?>[
              <String, dynamic>{
                'name': 'conversation.input.dock',
                'id': 'goal',
                'order': 10,
                'hasComponent': true,
              },
            ],
            'stylesheets': stylesheetsFixture(),
          },
        ],
      },
    ];
    // 不安排 plugin/render -> FakeClient 直接抛，模拟内核报「找不到组件」。
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PluginSlotHost(
            slotName: 'conversation.input.dock',
            client: client,
            context: const <String, dynamic>{'sessionId': 'sid-1'},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byType(PluginSlotErrorBar), findsOneWidget);
    expect(find.textContaining('ui-goal'), findsWidgets);
    expect(find.textContaining('mock 里没有安排'), findsWidgets);
  });

  testWidgets('内核没给插件样式表时，样式问题要画成可见错误条',
      (WidgetTester tester) async {
    final FakeClient client = FakeClient();
    client.scripts['plugin/slots'] = <Map<String, dynamic>>[
      <String, dynamic>{
        'plugins': <Object?>[
          <String, dynamic>{
            'id': 'ui-goal',
            'slots': <Object?>[
              <String, dynamic>{
                'name': 'conversation.input.dock',
                'id': 'goal',
                'order': 10,
                'hasComponent': true,
              },
            ],
            // 内核这版还不认识 stylesheets（或取不到）：主路径断，必须可见。
            'stylesheets': <Object?>[],
          },
        ],
      },
    ];
    client.scripts['plugin/render'] = <Map<String, dynamic>>[
      renderResponse('ui-goal'),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PluginSlotHost(
            slotName: 'conversation.input.dock',
            client: client,
            context: const <String, dynamic>{'sessionId': 'sid-1'},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byType(PluginSlotErrorBar), findsOneWidget);
    expect(find.textContaining('插件样式未完全生效'), findsOneWidget);
    expect(find.textContaining('stylesheets 为空'), findsOneWidget);
  });

  testWidgets('换 slotName：旧 entries 立即清掉（新结果回来之前不渲染旧内容）',
      (WidgetTester tester) async {
    final GatedClient client = GatedClient();
    client.scripts['plugin/render'] = <Map<String, dynamic>>[
      renderResponse('ui-goal'),
      renderResponse('ui-goal'),
    ];
    client.scripts['plugin/slots'] = <Map<String, dynamic>>[
      _slotCatalog('slot.a', 'goal-a'),
    ];

    await tester.pumpWidget(_slotHost('slot.a', client));
    await tester.pump();
    await tester.pump();
    expect(find.byType(PluginHostView), findsOneWidget);

    // 换到 slot.b：让它的 plugin/slots 挂起（新结果暂时回不来）。
    final Completer<Map<String, dynamic>> gate =
        Completer<Map<String, dynamic>>();
    client.gates['plugin/slots'] = gate;
    await tester.pumpWidget(_slotHost('slot.b', client));
    await tester.pump();
    // 旧 slot 的 entries 不能继续画：先落 fallback，而不是还显示 slot.a 的插件。
    expect(find.byType(PluginHostView), findsNothing);
    expect(find.text('fallback 占位'), findsOneWidget);

    gate.complete(_slotCatalog('slot.b', 'goal-b'));
    for (int k = 0; k < 8; k++) {
      await tester.pump();
    }
    expect(find.byType(PluginHostView), findsOneWidget);
  });

  testWidgets('换 slotName：旧的在途响应回来被 generation 丢弃', (WidgetTester tester) async {
    final GatedClient client = GatedClient();
    client.scripts['plugin/render'] = <Map<String, dynamic>>[
      renderResponse('ui-goal'),
    ];
    final Completer<Map<String, dynamic>> first =
        Completer<Map<String, dynamic>>();
    client.gates['plugin/slots'] = first;

    await tester.pumpWidget(_slotHost('slot.a', client));
    await tester.pump();
    expect(
      client.calls.where(((String, Map<String, dynamic>) c) => c.$1 == 'plugin/slots').length,
      1,
    );

    // 第一发还没回来就换成 slot.b（第二发另给一个挂起 gate）。
    final Completer<Map<String, dynamic>> second =
        Completer<Map<String, dynamic>>();
    client.gates['plugin/slots'] = second;
    await tester.pumpWidget(_slotHost('slot.b', client));
    await tester.pump();
    expect(
      client.calls.where(((String, Map<String, dynamic>) c) => c.$1 == 'plugin/slots').length,
      2,
    );

    // 旧 slot.a 的响应现在才回来：代数已变，必须丢弃，不能落到 slot.b 上。
    first.complete(_slotCatalog('slot.a', 'goal-a'));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.byType(PluginHostView), findsNothing,
        reason: '旧 slot 的在途响应不能落到新 slot 上');
    expect(find.text('fallback 占位'), findsOneWidget);

    second.complete(_slotCatalog('slot.b', 'goal-b'));
    for (int k = 0; k < 8; k++) {
      await tester.pump();
    }
    expect(find.byType(PluginHostView), findsOneWidget);
  });

  testWidgets('换 slotName：空清单重试计数重置（新 slot 从 1s 重新退避）',
      (WidgetTester tester) async {
    final FakeClient client = FakeClient();
    client.scripts['plugin/slots'] = <Map<String, dynamic>>[
      <String, dynamic>{'plugins': <Object?>[]},
      <String, dynamic>{'plugins': <Object?>[]},
      <String, dynamic>{'plugins': <Object?>[]},
    ];

    await tester.pumpWidget(_slotHost('slot.a', client));
    await tester.pump();
    await tester.pump();
    expect(
      client.calls.where(((String, Map<String, dynamic>) c) => c.$1 == 'plugin/slots').length,
      1,
    );
    // slot.a 的空清单已排了 1s 的重试定时器；趁它没响就换 slot。
    await tester.pumpWidget(_slotHost('slot.b', client));
    await tester.pump();
    await tester.pump();
    expect(
      client.calls.where(((String, Map<String, dynamic>) c) => c.$1 == 'plugin/slots').length,
      2,
    );
    // 计数若没重置，这次重试是第 2 次（2s）；重置后是第 1 次（1s）。
    await tester.pump(const Duration(milliseconds: 1100));
    await tester.pump();
    expect(
      client.calls.where(((String, Map<String, dynamic>) c) => c.$1 == 'plugin/slots').length,
      3,
      reason: '新 slot 的重试预算应从头算（1s 后重试）',
    );
  });

}