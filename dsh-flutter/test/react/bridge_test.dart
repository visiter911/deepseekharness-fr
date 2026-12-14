import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/react/bridge.dart';
import 'package:dsh_flutter/react/hooks.dart';
import 'package:flutter_test/flutter_test.dart';

/// 假客户端：把 plugin/render 的返回值按脚本排队吐出来，不发网络。
class FakeClient extends DshClient {
  FakeClient() : super(baseUrl: 'http://127.0.0.1:0');

  final List<Map<String, dynamic>> responses = <Map<String, dynamic>>[];
  final List<MapEntry<String, Map<String, dynamic>>> calls =
      <MapEntry<String, Map<String, dynamic>>>[];

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add(MapEntry<String, Map<String, dynamic>>(endpoint, args));
    if (responses.isEmpty) return <String, dynamic>{};
    return responses.removeAt(0);
  }
}

void main() {
  test('render 把 hookReady/hookValues 传下去并按 hookCalls 建槽', () async {
    final FakeClient client = FakeClient();
    client.responses.add(<String, dynamic>{
      'element': <String, dynamic>{
        'type': 'div',
        'key': null,
        'props': <String, dynamic>{'className': 'goal-bar'},
        'children': <dynamic>[
          <String, dynamic>{'type': '#text', 'props': <String, dynamic>{'value': 'hi'}},
        ],
      },
      'hookCalls': <dynamic>[
        <String, dynamic>{
          'index': 0,
          'kind': 'useState',
          'initial': 0,
          'value': 0,
          'hasValue': false,
        },
      ],
      'effects': <dynamic>[],
      'hookCount': 1,
      'hookOverflow': true,
    });

    final PluginRenderBridge bridge =
        PluginRenderBridge(client: client, pluginId: 'ui-goal');
    final RenderResponse resp = await bridge.render(componentPath: 'GoalBar');

    expect(bridge.hookCount, 1);
    expect(bridge.slots.first.kind, HookKind.state);
    expect(bridge.slots.first.value, 0);
    expect(resp.element.classNames, <String>['goal-bar']);
    expect(resp.element.children.first.text, 'hi');
    expect(client.calls.first.key, 'plugin/render');
    // 首次渲染时还没有槽位，hookReady / hookValues 都是空数组。
    expect(client.calls.first.value['hookReady'], isEmpty);
    expect(client.calls.first.value['hookValues'], isEmpty);

    // 第二次渲染带上刚建立的槽位：hookReady=[true]，值为上一步回的 0。
    client.responses.add(<String, dynamic>{
      'element': <String, dynamic>{'type': 'div', 'props': <String, dynamic>{}},
      'hookCalls': <dynamic>[
        <String, dynamic>{
          'index': 0,
          'kind': 'useState',
          'initial': 0,
          'value': 0,
          'hasValue': true,
        },
      ],
      'effects': <dynamic>[],
      'hookCount': 1,
    });
    await bridge.render(componentPath: 'GoalBar');
    expect(client.calls.last.value['hookReady'], <bool>[true]);
    expect(client.calls.last.value['hookValues'], <Object?>[0]);
  });

  test('槽位变短会销毁尾部并跑 cleanup', () async {
    final FakeClient client = FakeClient();
    Map<String, dynamic> response(int hooks) => <String, dynamic>{
          'element': <String, dynamic>{'type': 'div', 'props': <String, dynamic>{}},
          'hookCalls': <dynamic>[
            for (var i = 0; i < hooks; i++)
              <String, dynamic>{
                'index': i,
                'kind': i == 0 ? 'useState' : 'useEffect',
                'value': i,
                'hasValue': true,
              },
          ],
          'effects': <dynamic>[],
          'hookCount': hooks,
        };
    client.responses.add(response(2));
    client.responses.add(response(1));

    final PluginRenderBridge bridge =
        PluginRenderBridge(client: client, pluginId: 'p');
    await bridge.render(componentPath: 'A');
    expect(bridge.hookCount, 2);
    var cleaned = false;
    bridge.slots[1].cleanup = () => cleaned = true;
    await bridge.render(componentPath: 'A');
    expect(bridge.hookCount, 1);
    expect(cleaned, isTrue);
  });

  test('__fn 被反序列化成可调用对象，调用走 plugin/invoke', () async {
    final FakeClient client = FakeClient();
    client.responses.add(<String, dynamic>{
      'element': <String, dynamic>{
        'type': 'div',
        'props': <String, dynamic>{
          'onClick': <String, dynamic>{'__fn': 'fn:3'},
        },
        'children': <dynamic>[],
      },
      'hookCalls': <dynamic>[],
      'effects': <dynamic>[],
    });
    client.responses.add(<String, dynamic>{'value': 'clicked'});

    final PluginRenderBridge bridge =
        PluginRenderBridge(client: client, pluginId: 'p');
    final RenderResponse resp = await bridge.render(componentPath: 'A');
    final Object? handler = resp.element.props['onClick'];
    expect(handler, isA<PluginCallback>());
    expect((handler! as PluginCallback).fnId, 'fn:3');
    final Object? out = await (handler as PluginCallback).call();
    expect(out, 'clicked');
    expect(client.calls.last.key, 'plugin/invoke');
    expect(client.calls.last.value['fnId'], 'fn:3');
  });

  test('__ev 事件名被记进 bridge.fnEvents（命中层按它分派）', () async {
    final FakeClient client = FakeClient();
    client.responses.add(<String, dynamic>{
      'element': <String, dynamic>{
        'type': 'input',
        'props': <String, dynamic>{
          'onChange': <String, dynamic>{'__fn': 'fn:4', '__ev': 'onChange'},
          'onKeyDown': <String, dynamic>{'__fn': 'fn:5', '__ev': 'onKeyDown'},
        },
        'children': <dynamic>[],
      },
      'hookCalls': <dynamic>[],
      'effects': <dynamic>[],
    });
    client.responses.add(<String, dynamic>{'value': 'ok'});

    final PluginRenderBridge bridge =
        PluginRenderBridge(client: client, pluginId: 'p');
    final RenderResponse resp = await bridge.render(componentPath: 'A');
    expect(bridge.fnEvents['fn:4'], 'onChange');
    expect(bridge.fnEvents['fn:5'], 'onKeyDown');

    // PluginEventCallback 把事件数据合并进第一个参数。
    final PluginCallback base = resp.element.props['onChange'] as PluginCallback;
    final PluginEventCallback withEvent = PluginEventCallback(
      base,
      <String, dynamic>{'target': <String, dynamic>{'value': 'x'}},
    );
    await withEvent.callWith(<String, dynamic>{'type': 'change'});
    final List<Object?> args =
        client.calls.last.value['args'] as List<Object?>;
    final Map<String, dynamic> arg = args.first as Map<String, dynamic>;
    expect(arg['type'], 'change');
    expect((arg['target'] as Map<String, dynamic>)['value'], 'x');
  });

  test('hook 顺序不稳定会抛错', () async {
    final FakeClient client = FakeClient();
    client.responses.add(<String, dynamic>{
      'element': <String, dynamic>{'type': 'div', 'props': <String, dynamic>{}},
      'hookCalls': <dynamic>[
        <String, dynamic>{'index': 0, 'kind': 'useState', 'value': 1},
      ],
    });
    client.responses.add(<String, dynamic>{
      'element': <String, dynamic>{'type': 'div', 'props': <String, dynamic>{}},
      'hookCalls': <dynamic>[
        <String, dynamic>{'index': 0, 'kind': 'useRef', 'value': 1},
      ],
    });
    final PluginRenderBridge bridge =
        PluginRenderBridge(client: client, pluginId: 'p');
    await bridge.render(componentPath: 'A');
    expect(
      () => bridge.render(componentPath: 'A'),
      throwsA(isA<StateError>()),
    );
  });
}
