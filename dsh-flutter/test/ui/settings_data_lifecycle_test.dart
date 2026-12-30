import 'dart:async';

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/ui/settings/settings_data.dart';
import 'package:flutter_test/flutter_test.dart';

/// 审计 #22：SettingsData 继承 ChangeNotifier，各设置 section 在 dispose() 里
/// `_data.dispose()`；但 load()/save()/saveMany() 在 await 返回后无条件
/// `notifyListeners()` → dispose 之后在途 RPC 回来会触发
/// 「A SettingsData was used after being disposed」断言（debug）。
///
/// 这里用 Completer 控制 RPC 的返回时机：先 dispose，再让 RPC 返回，
/// 断言不再有通知、也不抛异常。
class _DeferredClient extends DshClient {
  _DeferredClient() : super(baseUrl: 'http://127.0.0.1:1');

  final Completer<Map<String, dynamic>> describe =
      Completer<Map<String, dynamic>>();
  final Completer<Map<String, dynamic>> update =
      Completer<Map<String, dynamic>>();
  final Completer<Map<String, dynamic>> mutate =
      Completer<Map<String, dynamic>>();

  @override
  Future<Map<String, dynamic>> rpc(String endpoint, Map<String, dynamic> args) {
    switch (endpoint) {
      case 'settings/describe':
        return describe.future;
      case 'settings/update':
        return update.future;
      case 'settings/mutate':
        return mutate.future;
    }
    throw StateError('unexpected $endpoint');
  }
}

Map<String, dynamic> _view() => <String, dynamic>{
      'ns': 'ui-theme',
      'revision': 4,
      'value': <String, dynamic>{'text_size': 15},
      'user': <String, dynamic>{'text_size': 15},
    };

void main() {
  test('dispose 后 settings/describe 返回：不再 notifyListeners、不抛', () async {
    final _DeferredClient client = _DeferredClient();
    final SettingsData data = SettingsData(client);
    int notified = 0;
    data.addListener(() => notified++);
    final Future<void> loading = data.load();
    expect(notified, 1, reason: 'load 开始先通知一次 loading');
    data.dispose();
    client.describe.complete(<String, dynamic>{
      'namespaces': <Object?>[
        <String, dynamic>{
          'ns': 'ui-theme',
          'revision': 4,
          'value': <String, dynamic>{'text_size': 15},
        },
      ],
    });
    await expectLater(loading, completes);
    expect(notified, 1, reason: 'dispose 之后不再通知');
    expect(data.hasNs('ui-theme'), isFalse, reason: 'dispose 后不再改内部状态');
  });

  test('dispose 后 settings/update 返回：save 不抛、不通知', () async {
    final _DeferredClient client = _DeferredClient();
    final SettingsData data = SettingsData(client);
    int notified = 0;
    data.addListener(() => notified++);
    final Future<String?> saving = data.save('ui-theme', 'text_size', 16);
    expect(notified, 1, reason: 'save 的乐观草案先通知一次');
    data.dispose();
    client.update.complete(_view());
    await expectLater(saving, completion(isNull));
    expect(notified, 1, reason: 'dispose 之后不再通知');
  });

  test('dispose 后 settings/mutate 返回：saveMany 不抛、不通知', () async {
    final _DeferredClient client = _DeferredClient();
    final SettingsData data = SettingsData(client);
    int notified = 0;
    data.addListener(() => notified++);
    final Future<String?> saving =
        data.saveMany('ui-theme', <String, Object?>{'text_size': 16});
    expect(notified, 1);
    data.dispose();
    client.mutate.complete(_view());
    await expectLater(saving, completion(isNull));
    expect(notified, 1, reason: 'dispose 之后不再通知');
  });

  test('未 dispose 时 load 正常完成并通知两次（回归对照）', () async {
    final _DeferredClient client = _DeferredClient();
    final SettingsData data = SettingsData(client);
    int notified = 0;
    data.addListener(() => notified++);
    final Future<void> loading = data.load();
    client.describe.complete(<String, dynamic>{
      'namespaces': <Object?>[
        <String, dynamic>{
          'ns': 'ui-theme',
          'revision': 7,
          'value': <String, dynamic>{'text_size': 15},
        },
      ],
    });
    await loading;
    expect(notified, 2);
    expect(data.loading, isFalse);
    expect(data.hasNs('ui-theme'), isTrue);
    expect(data.viewOf('ui-theme')['revision'], 7);
    data.dispose();
  });
}