/// r4t：设置里新增模型后，回到聊天页模型菜单立刻能看到它（真机 1.9.24）。
///
/// 根因：`chat_page.dart` 的 `_onCoveringChanged`（设置页等覆盖路由 dismissed
/// 时）只重读主题；模型目录 `_models/_modelOptions` 只在 `connect()` 与
/// `selectModel()` 里 `_loadModels()`（`client.dart:1248`）。设置页里新增/修改
/// provider 与 model 之后，回到聊天页的菜单还是旧目录，必须重启 App（重启时
/// connect 再拉一次）才看得到新模型。
///
/// 修法：覆盖路由关闭时同时 `reloadModels()`（`chat_page.dart` 的
/// `_refreshModelsAfterSettings`）。本文件取证：
///   * 目录层（真 `DshClient` + RPC 替身）：旧目录 → 新目录，`reloadModels()`
///     后新模型出现在 `modelOptions`；当前已选模型不被目录默认值重置；
///   * 判据层：home 路由的 `secondaryAnimation` 在设置页 push/pop 后回到
///     dismissed —— `_onCoveringChanged` 就挂在这个信号上（ChatPage 自己会先
///     `connect()`，纯 widget 测试起不了真内核，所以这一环单独验判据）。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 一份内核 `models/catalog` 形状的目录（endpoints.cc:1219-1261 的键）。
Map<String, dynamic> _catalog({
  required List<String> modelIds,
  required String defaultModel,
  String provider = 'deepseek-official',
  bool withDefault = true,
}) {
  final Map<String, dynamic> out = <String, dynamic>{
    'groups': <Object?>[
      <String, Object?>{
        'id': provider,
        'name': provider,
        'models': <Object?>[
          for (final String id in modelIds) <String, Object?>{'id': id, 'name': id},
        ],
      },
    ],
    'items': <Object?>[
      for (final String id in modelIds)
        <String, Object?>{'id': id, 'name': id, 'provider': provider},
    ],
    'reasoningEffort': 'medium',
    'routableProviders': <Object?>[provider],
    'failures': <Object?>[],
  };
  if (withDefault) {
    out['default'] = <String, Object?>{'provider': provider, 'model': defaultModel};
  }
  return out;
}

void main() {
  group('目录层：reloadModels 让新模型出现', () {
    test('旧目录里没有新模型 → reloadModels 后出现在 modelOptions', () async {
      final DshClient client = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(client.dispose);
      final List<String> requested = <String>[];
      client.setRpcTransportForTest(
          (String endpoint, Map<String, dynamic> args) async {
        requested.add(endpoint);
        // 第一次（= connect）旧目录；之后（= 设置页返回）带上新模型。
        return requested.length == 1
            ? _catalog(
                modelIds: <String>['deepseek-chat'],
                defaultModel: 'deepseek-chat',
              )
            : _catalog(
                modelIds: <String>['deepseek-chat', 'deepseek-reasoner'],
                defaultModel: 'deepseek-chat',
              );
      });

      await client.reloadModels();
      expect(
        client.modelOptions.map((ModelOption m) => m.id).toList(),
        <String>['deepseek-chat'],
        reason: '刷新前：旧目录里只有 deepseek-chat',
      );

      await client.reloadModels();
      expect(
        client.modelOptions.map((ModelOption m) => m.id).toList(),
        <String>['deepseek-chat', 'deepseek-reasoner'],
        reason: '刷新后新模型必须出现在菜单目录里（真机 1.9.24 的 bug）',
      );
      expect(
        requested,
        <String>['models/catalog', 'models/catalog'],
        reason: '每次刷新都真的打了一次 models/catalog，不是读缓存',
      );
    });

    test('已选模型不被目录默认值重置（内核默认值如实回当前选择）', () async {
      final DshClient client = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(client.dispose);
      int calls = 0;
      client.setRpcTransportForTest(
          (String endpoint, Map<String, dynamic> args) async {
        calls = calls + 1;
        // 内核 endpoints.cc:1210-1222 的 `current = selected`、`def.model = current`：
        // 目录默认值就是当前选择。第一次是 A，切到 B 之后刷新时如实回 B。
        return calls == 1
            ? _catalog(modelIds: <String>['model-a', 'model-b'], defaultModel: 'model-a')
            : _catalog(
                modelIds: <String>['model-a', 'model-b', 'model-c'],
                defaultModel: 'model-b',
              );
      });
      await client.reloadModels();
      expect(client.selectedModel, 'model-a');

      // 用户在会话里选了 model-b（内核热切换），设置页返回时再刷新一次目录。
      client.setSelectedModelForTest('model-b');
      await client.reloadModels();
      expect(
        client.selectedModel,
        'model-b',
        reason: '刷新目录时目录默认值与当前选择一致，选择不被重置',
      );
      expect(client.modelOptions.length, 3, reason: '设置里新加的 model-c 也进来了');
    });

    test('目录没有默认值（老内核形状）→ 保留当前选择，不被改成第一个', () async {
      final DshClient client = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(client.dispose);
      int calls = 0;
      client.setRpcTransportForTest(
          (String endpoint, Map<String, dynamic> args) async {
        calls = calls + 1;
        return _catalog(
          modelIds: const <String>['model-a', 'model-b'],
          defaultModel: 'model-a',
          withDefault: calls == 1,
        );
      });
      await client.reloadModels();
      client.setSelectedModelForTest('model-b');
      await client.reloadModels();
      expect(
        client.selectedModel,
        'model-b',
        reason: '目录没给默认值时，绝不能把用户当前选择改成目录第一个',
      );
    });
  });

  group('判据层：覆盖路由关闭 = 设置页返回', () {
    testWidgets('home 的 secondaryAnimation push → pop 后回到 dismissed',
        (WidgetTester tester) async {
      late BuildContext homeContext;
      final List<AnimationStatus> statuses = <AnimationStatus>[];
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (BuildContext context) {
            homeContext = context;
            return const Text('chat', textDirection: TextDirection.ltr);
          },
        ),
      ));
      final Animation<double>? secondary =
          ModalRoute.of(homeContext)?.secondaryAnimation;
      expect(secondary, isNotNull);
      secondary!.addStatusListener(statuses.add);
      final NavigatorState nav = Navigator.of(homeContext);
      nav.push(
        MaterialPageRoute<void>(
          builder: (_) => const Text('settings', textDirection: TextDirection.ltr),
        ),
      );
      await tester.pumpAndSettle();
      expect(statuses, contains(AnimationStatus.forward), reason: '进设置页时 forward');
      nav.pop();
      await tester.pumpAndSettle();
      expect(statuses.last, AnimationStatus.dismissed,
          reason: '返回聊天页时回到 dismissed —— `_onCoveringChanged` 的触发点');
    });
  });
}