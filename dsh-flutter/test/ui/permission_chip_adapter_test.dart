/// 权限读写口（[DshClientPermissionAccess]）对内核 RPC 的调用契约。
///
/// 内核侧事实（逐条对照源码）：
/// - 命名空间 `permission` 只注册在 `dsh-core-cpp/src/settings/endpoints.cc:300-308`，
///   唯一字段 `mode`，union 三档，默认 `workspace-write`；
/// - `settings/describe` 返回 `{writable, hasDocument, namespaces[]}`，
///   每个 namespace 带 `{ns, schema, value, base, revision, applies, secrets}`
///   （同文件 :147-198）；
/// - `settings/update` 是 CAS：`{ns, patch, expectedRevision}`（同文件 :200-218），
///   revision 不匹配回 `settings/conflict`。
///
/// 这里用一个按内核语义回值的假 RPC 钉住「发了什么请求」：端点名、ns、
/// patch 字段、CAS revision，以及写成功后是否重新 describe 回读。
/// 不用真 HTTP 桩：`flutter_test` 的 binding 会替换全局 HttpOverrides
/// （所有真连接被拦成 400），桩服务端在 widget/unit 测试里连不上。
library;

import 'package:dsh_flutter/ui/composer_controls.dart';
import 'package:flutter_test/flutter_test.dart';

/// 按内核 settings 语义回值的假 RPC，并记录每一次调用。
class _FakeKernelSettings {
  /// 服务端当前值（唯一事实来源）。
  String mode = 'workspace-write';

  /// 服务端 revision，每次写成功 +1。
  int revision = 1;

  /// 收到的方法名序列。
  final List<String> calls = <String>[];

  /// 每次 settings/update 收到的完整 args。
  final List<Map<String, dynamic>> updates = <Map<String, dynamic>>[];

  /// 置真时下一次 settings/update 回 `settings/conflict`（模拟别的客户端抢先写）。
  bool conflictNextUpdate = false;

  /// 三元组形式的 schema（endpoints.cc:303-304 的 UnionField 形状）。
  static const List<String> _modes = <String>[
    'read-only',
    'workspace-write',
    'danger-full-access',
  ];

  Map<String, dynamic> get _view => <String, dynamic>{
        'autoGenerate': false,
        'ns': 'permission',
        'schema': <String, dynamic>{
          'type': 'object',
          'dict': <String, dynamic>{
            'mode': <String, dynamic>{
              'type': 'union',
              'description': '权限模式',
              'default': 'workspace-write',
              'list': <Object?>[
                for (final String v in _modes)
                  <String, dynamic>{'type': 'const', 'value': v},
              ],
            },
          },
        },
        'value': <String, dynamic>{'mode': mode},
        'base': <String, dynamic>{'mode': 'workspace-write'},
        'applies': 'live',
        'secrets': const <Object?>[],
        'revision': revision,
      };

  Future<Map<String, dynamic>> call(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add(endpoint);
    switch (endpoint) {
      case 'settings/describe':
        return <String, dynamic>{
          'writable': true,
          'hasDocument': true,
          'namespaces': <Object?>[_view],
        };
      case 'settings/update':
        updates.add(args);
        if (conflictNextUpdate) {
          conflictNextUpdate = false;
          throw StateError('rpc settings/update: settings/conflict revision');
        }
        if (args['ns'] != 'permission') {
          throw StateError('settings/update 必须落在 permission 命名空间');
        }
        final int expected = (args['expectedRevision'] as num?)?.toInt() ?? -1;
        if (expected != revision) {
          throw StateError('rpc settings/update: settings/conflict revision');
        }
        final Map<String, dynamic> patch =
            (args['patch'] as Map<String, dynamic>?) ?? <String, dynamic>{};
        mode = patch['mode'] as String? ?? mode;
        revision++;
        return _view;
      default:
        throw StateError('unexpected endpoint $endpoint');
    }
  }
}

void main() {
  test('load 读 settings/describe 的 permission.mode 与 union 档位', () async {
    final _FakeKernelSettings kernel = _FakeKernelSettings();
    final PermissionSnapshot snapshot =
        await DshClientPermissionAccess.withRpc(kernel.call).load();

    expect(kernel.calls, <String>['settings/describe']);
    expect(snapshot.writable, isTrue);
    expect(snapshot.current, 'workspace-write');
    // 档位来自内核 schema 的 union 列表，不另写一份常量；文案照原版
    // locales.ts:44-46 的 accessZh。
    expect(
      snapshot.options.map((PermissionOption o) => o.value).toList(),
      <String>['read-only', 'workspace-write', 'danger-full-access'],
    );
    expect(
      snapshot.options.map((PermissionOption o) => o.label).toList(),
      <String>['仅可查看', '工作区内修改', '完全权限'],
    );
  });

  test('save 先读 revision、再 CAS 写、写成功后重新读回', () async {
    final _FakeKernelSettings kernel = _FakeKernelSettings();
    final DshClientPermissionAccess access =
        DshClientPermissionAccess.withRpc(kernel.call);

    final PermissionSnapshot before = await access.load();
    expect(before.current, 'workspace-write');

    final PermissionSnapshot after = await access.save('read-only');

    // 序列：describe（拿 revision）-> update -> describe（回读）。
    expect(
      kernel.calls,
      <String>[
        'settings/describe',
        'settings/describe',
        'settings/update',
        'settings/describe',
      ],
      reason: '写前取 revision、写后回读',
    );
    expect(kernel.updates.single['expectedRevision'], 1,
        reason: 'CAS 要带最新 revision');
    expect(kernel.updates.single['patch'], <String, dynamic>{'mode': 'read-only'});
    expect(kernel.mode, 'read-only', reason: '服务端必须真的被改了');
    expect(after.current, 'read-only',
        reason: '界面显示的值必须来自写后回读，而不是本地入参');
  });

  test('服务端值为只读以外的档位时如实上报，不做本地兜底', () async {
    final _FakeKernelSettings kernel = _FakeKernelSettings();
    kernel.mode = 'danger-full-access';

    final PermissionSnapshot snapshot =
        await DshClientPermissionAccess.withRpc(kernel.call).load();
    expect(snapshot.current, 'danger-full-access');
  });

  test('describe 里没有 permission 命名空间时抛错，不编造默认档位', () async {
    Future<Map<String, dynamic>> noPermission(
      String endpoint,
      Map<String, dynamic> args,
    ) async =>
        <String, dynamic>{
          'writable': true,
          'hasDocument': true,
          'namespaces': const <Object?>[],
        };

    await expectLater(
      DshClientPermissionAccess.withRpc(noPermission).load(),
      throwsStateError,
    );
  });

  test('CAS 冲突时抛错（不静默改成乐观值）', () async {
    final _FakeKernelSettings kernel = _FakeKernelSettings();
    final DshClientPermissionAccess access =
        DshClientPermissionAccess.withRpc(kernel.call);
    await access.load();
    // 模拟别的客户端抢先写：本客户端的 update 会带着已过期的 revision 撞车。
    kernel.conflictNextUpdate = true;

    await expectLater(access.save('read-only'), throwsStateError);
    expect(kernel.mode, 'workspace-write', reason: '冲突时服务端值不变');
  });
}
