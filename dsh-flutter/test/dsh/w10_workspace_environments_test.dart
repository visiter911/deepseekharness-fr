/// 0.4 工作区环境（Flutter 端）的行为测试。
///
/// 对齐 `dsh-v0.4.0-alpha.1` 的 `workspace-client-environments` 指南与
/// `packages/api/workspace-controller/src/types.ts`：
///   * `WorkspaceView.defaultEnvironmentId` 必填，`path` = 默认环境主目录；
///   * `WorkspaceBaseline.environments` 必填，与 `items` 同序；
///   * 增量多了 `environment` / `environmentRemoved`；
///   * `workspace/edit`、`workspace/updateEnvironment`、`workspace/checkResources`。
///
/// 帧一律经 `DshClient.feedFrameForTest`（与 WS 收到的字符串同一条路径），
/// RPC 由 [_FakeClient] 记录与回放，所以测的是真行为不是构造。
library;

import 'dart:convert';

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/workspace_info.dart';
import 'package:dsh_flutter/ui/edit_workspace_dialog.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeClient extends DshClient {
  _FakeClient(this.responses) : super(baseUrl: 'http://127.0.0.1:1');

  final Map<String, Object?> responses;
  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    final Object? v = responses[endpoint];
    if (v == null) throw StateError('mock 未安排 $endpoint');
    // 字符串响应 = 让该端点以这个错误码失败。
    if (v is String) {
      throw DshRpcError('失败: $v', endpoint: endpoint, code: v);
    }
    return v as Map<String, dynamic>;
  }
}

Map<String, dynamic> _ws(String id, String path, String title, String envId) =>
    <String, dynamic>{
      'workspaceId': id,
      'path': path,
      'title': title,
      'defaultEnvironmentId': envId,
      'sessionIds': const <String>[],
      'createdAt': '2026-01-01T00:00:00Z',
      'updatedAt': '2026-01-01T00:00:00Z',
    };

Map<String, dynamic> _env(String id, List<String> dirs) => <String, dynamic>{
  'environmentId': id,
  'resources': <Object?>[
    for (final d in dirs) <String, dynamic>{'kind': 'dir', 'path': d},
  ],
  'createdAt': '2026-01-01T00:00:00Z',
  'updatedAt': '2026-01-01T00:00:00Z',
};

/// 一条 item 帧：外层是 `type:'item' + streamId`，**帧种类在 value.type 里**
/// （`_onItem` 读的是 `value['type']`，见 `lib/dsh/client.dart:2120-2121`）。
void feedItem(DshClient c, Map<String, dynamic> frame) {
  c.feedFrameForTest(
    jsonEncode(<String, dynamic>{
      'type': 'item',
      'streamId': 'workspaces',
      'value': frame,
    }),
  );
}

void main() {
  group('模型解析（0.4 WorkspaceView / EnvironmentView）', () {
    test('defaultEnvironmentId 与 path 都从 WorkspaceView 解析', () {
      final ws = WorkspaceInfo.fromJson(_ws('w1', '/home/u/proj', 'proj', 'e1'));
      expect(ws.id, 'w1');
      expect(ws.path, '/home/u/proj');
      expect(ws.defaultEnvironmentId, 'e1');
    });

    test('EnvironmentView：resources 有序，first 是主目录', () {
      final env = EnvironmentInfo.fromJson(
          _env('e1', <String>['/home/u/proj', '/home/u/shared']));
      expect(env.id, 'e1');
      expect(env.resources.length, 2);
      expect(env.resources[1].kind, 'dir');
      expect(env.mainDirectory, '/home/u/proj');
    });

    test('坏资源项被跳过，不整份崩', () {
      final env = EnvironmentInfo.fromJson(<String, dynamic>{
        'environmentId': 'e1',
        'resources': <Object?>[
          <String, dynamic>{'kind': 'dir', 'path': '/a'},
          <String, dynamic>{'kind': 'dir'},
          'junk',
        ],
      });
      expect(env.resources.length, 1);
      expect(env.mainDirectory, '/a');
    });

    test('label：用户改过名显示 title，没改过仍是目录末段', () {
      expect(WorkspaceInfo.fromJson(_ws('w1', '/home/u/proj', '我的项目', 'e1'))
          .label, '我的项目');
      expect(WorkspaceInfo.fromJson(_ws('w2', '/home/u/proj', 'proj', 'e2')).label,
          'proj');
    });

    test('sameResources 按顺序比较', () {
      const a = EnvironmentResource(kind: 'dir', path: '/a');
      const b = EnvironmentResource(kind: 'dir', path: '/b');
      expect(sameResources(<EnvironmentResource>[a, b],
          <EnvironmentResource>[a, b]), isTrue);
      expect(sameResources(<EnvironmentResource>[a, b],
          <EnvironmentResource>[b, a]), isFalse);
      expect(sameResources(<EnvironmentResource>[a],
          <EnvironmentResource>[a, b]), isFalse);
    });
  });

  group('workspace/follow：baseline 与两种增量', () {
    test('baseline 收 items + environments，只留默认环境；主目录=resources.first'
        , () {
      final c = _FakeClient(const <String, Object?>{});
      feedItem(c, <String, dynamic>{
        'type': 'baseline',
        'value': <String, dynamic>{
          'items': <Object?>[
            _ws('w1', '/a', 'a', 'e1'),
            _ws('w2', '/b', 'b', 'e2'),
          ],
          'environments': <Object?>[
            _env('e1', <String>['/a', '/a-extra']),
            _env('e2', <String>['/b']),
            _env('e9', <String>['/orphan']),
          ],
        },
      });
      expect(c.workspaces.length, 2);
      expect(c.environments.keys.toSet(), <String>{'e1', 'e2'},
          reason: '不属于任何已列工作区的环境不下发给本端');
      expect(c.environmentOf('w1')?.resources.length, 2);
      expect(c.mainDirectoryOf('w1'), '/a');
      expect(c.currentWorkspacePath, '/a');
    });

    test('environment 增量换主目录；environmentRemoved 回到 WorkspaceView.path'
        , () {
      final c = _FakeClient(const <String, Object?>{});
      feedItem(c, <String, dynamic>{
        'type': 'baseline',
        'value': <String, dynamic>{
          'items': <Object?>[_ws('w1', '/a', 'a', 'e1')],
          'environments': <Object?>[_env('e1', <String>['/a'])],
        },
      });
      expect(c.mainDirectoryOf('w1'), '/a');

      feedItem(c, <String, dynamic>{
        'type': 'environment',
        'environment': _env('e1', <String>['/b', '/a']),
      });
      expect(c.mainDirectoryOf('w1'), '/b');
      expect(c.currentWorkspacePath, '/b');

      feedItem(c, <String, dynamic>{
        'type': 'environmentRemoved',
        'environmentId': 'e1',
      });
      expect(c.environments.containsKey('e1'), isFalse);
      expect(c.mainDirectoryOf('w1'), '/a');
    });

    test('upsert 改名后 label 跟着变', () {
      final c = _FakeClient(const <String, Object?>{});
      feedItem(c, <String, dynamic>{
        'type': 'baseline',
        'value': <String, dynamic>{
          'items': <Object?>[_ws('w1', '/a', 'a', 'e1')],
          'environments': <Object?>[_env('e1', <String>['/a'])],
        },
      });
      feedItem(c, <String, dynamic>{
        'type': 'upsert',
        'workspace': _ws('w1', '/a', '新名字', 'e1'),
      });
      expect(c.workspaces.single.label, '新名字');
    });

    test('remove 删掉工作区后选中项换到第一个，环境被清掉', () {
      final c = _FakeClient(const <String, Object?>{});
      feedItem(c, <String, dynamic>{
        'type': 'baseline',
        'value': <String, dynamic>{
          'items': <Object?>[
            _ws('w1', '/a', 'a', 'e1'),
            _ws('w2', '/b', 'b', 'e2'),
          ],
          'environments': <Object?>[_env('e1', <String>['/a']), _env('e2', <String>['/b'])],
        },
      });
      feedItem(c, <String, dynamic>{'type': 'remove', 'workspaceId': 'w1'});
      expect(c.workspaces.single.id, 'w2');
      expect(c.environments.keys.toSet(), <String>{'e2'});
    });
  });
  group('0.4 三个 RPC 的形状', () {
    // 审计 L1：workspace/edit 注册形状是 **kFlat**，args 是 {workspaceId, title}
    // 两个并列键；早先这里断言的是「title 塞进 request」那个真机必失败的形状。
    test('workspace/edit 发 kFlat {workspaceId, title}，并落回本地清单', () {
      final c = _FakeClient(<String, Object?>{
        'workspace/edit': <String, dynamic>{
          'workspace': _ws('w1', '/a', '改过的名字', 'e1'),
        },
      });
      feedItem(c, <String, dynamic>{
        'type': 'baseline',
        'value': <String, dynamic>{
          'items': <Object?>[_ws('w1', '/a', 'a', 'e1')],
          'environments': <Object?>[_env('e1', <String>['/a'])],
        },
      });
      return c.editWorkspace('w1', title: '改过的名字').then((r) {
        expect(r.error, isNull);
        final call = c.calls.single;
        expect(call.$1, 'workspace/edit');
        expect(call.$2['workspaceId'], 'w1');
        expect(call.$2['title'], '改过的名字');
        expect(call.$2.containsKey('request'), isFalse,
            reason: 'kFlat 带 request 会被 Router 直接拒成 unexpected "request"');
        expect(c.workspaces.single.label, '改过的名字');
      });
    });

    // 审计 L1：kFlat，args 是 {environmentId, resources}（不套 request）。
    test('workspace/updateEnvironment 发 kFlat {environmentId, resources}', () {
      final c = _FakeClient(<String, Object?>{
        'workspace/updateEnvironment': <String, dynamic>{
          'environment': _env('e1', <String>['/b', '/a']),
        },
      });
      return c
          .updateWorkspaceEnvironment('e1', resources: const <EnvironmentResource>[
        EnvironmentResource(kind: 'dir', path: '/b'),
        EnvironmentResource(kind: 'dir', path: '/a'),
      ]).then((r) {
        expect(r.error, isNull);
        expect(r.environment?.mainDirectory, '/b');
        final args = c.calls.single.$2;
        expect(args.containsKey('request'), isFalse,
            reason: 'kFlat 不能带 request');
        expect(args['environmentId'], 'e1');
        final res = args['resources'] as List;
        expect((res[0] as Map)['kind'], 'dir');
        expect((res[0] as Map)['path'], '/b');
      });
    });

    test('workspace/checkResources 只回不可用项，失败时当全可用', () {
      final c = _FakeClient(<String, Object?>{
        'workspace/checkResources': <String, dynamic>{
          'unavailable': <Object?>[
            <String, dynamic>{'kind': 'dir', 'path': '/gone'},
          ],
        },
      });
      return c.checkWorkspaceResources(const <EnvironmentResource>[
        EnvironmentResource(kind: 'dir', path: '/ok'),
        EnvironmentResource(kind: 'dir', path: '/gone'),
      ]).then((bad) {
        expect(bad.single.path, '/gone');
        // 没安排该端点的客户端：返回空表而不是抛。
        return _FakeClient(const <String, Object?>{})
            .checkWorkspaceResources(const <EnvironmentResource>[
          EnvironmentResource(kind: 'dir', path: '/x'),
        ]).then((none) => expect(none, isEmpty));
      });
    });
  });

  group('编辑工作区的纯逻辑（原版 EditProjectDialog）', () {
    test('makeMainResources：命中那条挪到最前，其余顺序不变', () {
      const a = EnvironmentResource(kind: 'dir', path: '/a');
      const b = EnvironmentResource(kind: 'dir', path: '/b');
      const c2 = EnvironmentResource(kind: 'dir', path: '/c');
      final out = makeMainResources(const <EnvironmentResource>[a, b, c2], '/b');
      expect(out.map((r) => r.path).toList(), <String>['/b', '/a', '/c']);
    });

    test('addFolderResource 去重；removeFolderResource 只删那一条', () {
      const a = EnvironmentResource(kind: 'dir', path: '/a');
      final once = addFolderResource(const <EnvironmentResource>[a], '/a');
      expect(once.length, 1, reason: '列过的不重复');
      final added = addFolderResource(const <EnvironmentResource>[a], '/b');
      expect(added.map((r) => r.path).toList(), <String>['/a', '/b']);
      expect(added.last.kind, 'dir');
      final removed = removeFolderResource(added, '/a');
      expect(removed.map((r) => r.path).toList(), <String>['/b']);
    });

    test('titleChanged：与 title 或显示名同一都算没改', () {
      final ws = WorkspaceInfo.fromJson(_ws('w1', '/home/u/proj', 'proj', 'e1'));
      expect(workspaceTitleChanged(' proj ', ws), isFalse);
      expect(workspaceTitleChanged('新名字', ws), isTrue);
    });

    test('planEditWorkspace：只写变了的（原版 save 的两分支）', () {
      final ws = WorkspaceInfo.fromJson(_ws('w1', '/home/u/proj', 'proj', 'e1'));
      const a = EnvironmentResource(kind: 'dir', path: '/a');
      const b = EnvironmentResource(kind: 'dir', path: '/b');
      final none = planEditWorkspace(
        draftTitle: 'proj',
        workspace: ws,
        folders: const <EnvironmentResource>[a],
        listedFolders: const <EnvironmentResource>[a],
      );
      expect(none.writesNothing, isTrue);
      final both = planEditWorkspace(
        draftTitle: '改名',
        workspace: ws,
        folders: const <EnvironmentResource>[b, a],
        listedFolders: const <EnvironmentResource>[a],
      );
      expect(both.titleChanged, isTrue);
      expect(both.foldersChanged, isTrue);
    });

    test('错误码分类与文案（原版 failureOf / errorText）', () {
      expect(workspaceEditFailureCode('workspace/environment-resources-invalid'),
          EditWorkspaceErrorKind.foldersInvalid);
      expect(workspaceEditFailureCode('workspace/not-found'),
          EditWorkspaceErrorKind.gone);
      expect(workspaceEditFailureCode('workspace/environment-not-found'),
          EditWorkspaceErrorKind.gone);
      expect(workspaceEditFailureCode('workspace/session-owned'),
          EditWorkspaceErrorKind.saveFailed);
      expect(
        workspaceEditErrorText(EditWorkspaceErrorKind.foldersInvalid,
            anyUnavailable: true),
        EditWorkspaceLabels.errorFoldersUnavailable,
      );
      expect(
        workspaceEditErrorText(EditWorkspaceErrorKind.foldersInvalid,
            anyUnavailable: false),
        EditWorkspaceLabels.errorFoldersInvalid,
      );
      expect(
        workspaceEditErrorText(EditWorkspaceErrorKind.gone, anyUnavailable: false),
        '这个工作区已不存在。',
      );
      expect(
        workspaceEditErrorText(EditWorkspaceErrorKind.pick,
            anyUnavailable: false, pickMessage: '目录不可读'),
        '目录不可读',
      );
    });
  });
  group('workspace/delete（0.4）', () {
    test('发 kFlat {workspaceId}；成功时摘行、选中回落、环境被清', () {
      final c = _FakeClient(<String, Object?>{
        'workspace/delete': <String, dynamic>{'deleted': true},
      });
      feedItem(c, <String, dynamic>{
        'type': 'baseline',
        'value': <String, dynamic>{
          'items': <Object?>[
            _ws('w1', '/a', 'a', 'e1'),
            _ws('w2', '/b', 'b', 'e2'),
          ],
          'environments': <Object?>[_env('e1', <String>['/a']), _env('e2', <String>['/b'])],
        },
      });
      c.selectWorkspace('w1');
      expect(c.selectedWorkspaceId, 'w1');
      return c.deleteWorkspace('w1').then((r) {
        expect(r.deleted, isTrue);
        expect(r.error, isNull);
        final args = c.calls.single.$2;
        expect(c.calls.single.$1, 'workspace/delete');
        // 审计 L1：kFlat，直接 {workspaceId}，不套 request。
        expect(args.containsKey('request'), isFalse,
            reason: 'kFlat 不能带 request');
        expect(args['workspaceId'], 'w1');
        // 列表里没了，选中回落到第一项（原 w2）。
        expect(c.workspaces.map((w) => w.id).toList(), <String>['w2']);
        expect(c.selectedWorkspaceId, 'w2');
        expect(c.currentWorkspacePath, '/b');
        // 环境跟着工作区一起清掉。
        expect(c.environments.keys.toSet(), <String>{'e2'});
      });
    });

    test('内核拒绝（workspace/not-found）时不动本地清单', () {
      final c = _FakeClient(<String, Object?>{
        'workspace/delete': 'workspace/not-found',
      });
      feedItem(c, <String, dynamic>{
        'type': 'baseline',
        'value': <String, dynamic>{
          'items': <Object?>[_ws('w1', '/a', 'a', 'e1')],
          'environments': <Object?>[_env('e1', <String>['/a'])],
        },
      });
      return c.deleteWorkspace('w1').then((r) {
        expect(r.deleted, isFalse);
        expect(r.error, isNotNull);
        expect(c.workspaces.length, 1, reason: '失败不能把行摘掉');
        expect(c.environments.containsKey('e1'), isTrue);
      });
    });

    test('内核回 deleted:false 视为未删除', () {
      final c = _FakeClient(<String, Object?>{
        'workspace/delete': <String, dynamic>{'deleted': false},
      });
      return c.deleteWorkspace('w1').then((r) {
        expect(r.deleted, isFalse);
        expect(r.error, isNotNull);
      });
    });
  });
}