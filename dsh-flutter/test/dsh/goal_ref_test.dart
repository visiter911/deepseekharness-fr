/// goal 写操作的 CAS 令牌（`ref`）证据（task-112）。
///
/// 背景：内核 task-95 已实现原版 `expectCurrent` 的 compare-and-set
/// （`dsh-goal/src/index.ts:457-468`：`ref.id/revision` 与当前不符 ->
/// `GOAL_STALE_REVISION`），但采用**方案 A：ref 可选，缺失即跳过**。
/// Flutter 是唯一客户端，它从不传 ref 时，那套 CAS 代码永远不会被执行 ——
/// 属于「写好了但从不生效的死代码」。这里钉住三件事：
///
///   1) 除 `create` 外，每个目标写操作都自动带上 `ref: {id, revision}`，
///      令牌取最近一次 `goals/get` 的值（原版 `ui-goal/src/client/index.ts:90-95`
///      的 `refOf` 同样取自投影快照）；
///   2) `clear` **也要** ref —— 原版 `index.ts:434-449` 的 clear 先
///      `expectCurrent` 再拼墓碑，没有例外，不要自创；
///   3) 内核回 `GOAL_STALE_REVISION` 时必须有用户可读提示 + 重拉
///      `goals/get`，不能静默失败。
///
/// 拿不到合法令牌时（还没读到目标 / 老内核不回 revision）跳过 ref 而不是
/// 发一个 0：内核把 `revision` 非正整数当**形状错误**报
/// `gateway/arguments-invalid`（`agent_ops.cc` 的 `ReadGoalRefArg`），
/// 那就从「无校验」变成了「每次必失败」，比不传更糟。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:flutter_test/flutter_test.dart';

/// 假客户端：按端点脚本返回，并记录每次 RPC 的 (端点, 参数)。
///
/// 覆写 [rpc] 而不是 [rpcResult]：`mutateGoal`/`loadGoal` 都直接调 [rpc]，
/// 覆写它就覆盖了整条被验证的路径；[DshRpcError] 由脚本里的异常对象直接抛出，
/// 与真内核 `FillError` 走的是同一个构造形态。
class _FakeClient extends DshClient {
  _FakeClient() : super(baseUrl: 'http://127.0.0.1:1');

  /// 端点 -> 依次消费的脚本项。Map 当返回值，Exception 当抛出。
  final Map<String, List<Object>> script = <String, List<Object>>{};

  /// 记录全部调用（端点 + 实参），断言 ref 是否真的上了 wire。
  final List<(String, Map<String, dynamic>)> calls =
      <(String, Map<String, dynamic>)>[];

  String? _fakeSessionId = 'session-1';

  void setSession(String? sid) => _fakeSessionId = sid;

  int countOf(String endpoint) => calls.where((c) => c.$1 == endpoint).length;

  /// 取某端点第 [index] 次调用（从 0 起）的实参。
  Map<String, dynamic> argsOf(String endpoint, [int index = 0]) =>
      calls.where((c) => c.$1 == endpoint).elementAt(index).$2;

  @override
  String? get sessionId => _fakeSessionId;

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    final List<Object>? queue = script[endpoint];
    if (queue == null || queue.isEmpty) {
      throw StateError('mock 里没有安排 $endpoint');
    }
    final Object step = queue.length == 1 ? queue.first : queue.removeAt(0);
    // 注意别用 `step is Exception` 判抛出项：`DshRpcError` 继承
    // `StateError`，而 StateError 实现的是 Error 不是 Exception，那样写会把
    // 异常对象当成返回值去强转。
    if (step is Map<String, dynamic>) return step;
    throw step;
  }
}

/// 一个 `goals/get` 的返回值（原版 GoalView，字段照
/// `dsh-core-cpp/src/session/goal_fold.cc` 的 `GoalViewOf` 顺序）。
Map<String, dynamic> _goalValue({
  String id = 'goal-1',
  int revision = 3,
  String objective = '把客户端补完',
  String phase = 'active',
}) =>
    <String, dynamic>{
      'goal': <String, dynamic>{
        'id': id,
        'revision': revision,
        'objective': objective,
        'phase': phase,
        'roundsStarted': 1,
        'maxGoalRounds': 256,
        'createdAt': 1700000000000,
        'updatedAt': 1700000001000,
        'activation': 'armed',
      },
    };

/// 内核 `GOAL_STALE_REVISION` 在 wire 上的真实形状。
///
/// 两层 code：外层是 `gateway/arguments-invalid`（`GoalRejected` 统一用这个
/// ErrorCode），真正的稳定子码在 `error.details.code`
/// （`agent_ops.cc` 的 `GoalRejected` -> `wire/router.cc` 的 `FillError`）。
DshRpcError _staleRevisionError(String endpoint) => DshRpcError(
      'rpc $endpoint: gateway/arguments-invalid '
      'goal/input-invalid: GOAL_STALE_REVISION: stale goal ref "goal-1" '
      'revision 3; current is "goal-1" revision 7',
      endpoint: endpoint,
      code: 'gateway/arguments-invalid',
      details: <String, dynamic>{'code': 'GOAL_STALE_REVISION'},
    );

/// 顶层 await 的辅助：先把令牌读进客户端（模拟连上后那次 goals/get）。
Future<_FakeClient> _clientWithGoal(Map<String, dynamic> goal) async {
  final _FakeClient c = _FakeClient();
  c.script['goals/get'] = <Object>[goal];
  await c.loadGoal();
  return c;
}

void main() {
  group('GoalInfo：revision 与 CAS 令牌', () {
    test('fromJson 解析 revision（原版 GoalView 的必填字段）', () {
      final GoalInfo g = GoalInfo.fromJson(<String, dynamic>{
        'id': 'goal-9',
        'revision': 12,
        'objective': 'x',
        'phase': 'paused',
        'roundsStarted': 2,
        'maxGoalRounds': 40,
      });
      expect(g.revision, 12);
      expect(g.id, 'goal-9');
      expect(g.isPaused, isTrue);
    });

    test('旧内核缺 revision 时按 0（未知），不猜 1', () {
      final GoalInfo g = GoalInfo.fromJson(<String, dynamic>{
        'id': 'goal-1',
        'objective': 'x',
        'phase': 'active',
      });
      // 猜 1 会让一次合法写被内核拒成 GOAL_STALE_REVISION（revision 1 只在
      // 刚 create 时成立），所以必须留 0 表示未知。
      expect(g.revision, 0);
    });

    test('ref 只在 id 非空且 revision >= 1 时给出', () {
      expect(
        GoalInfo.fromJson(<String, dynamic>{'id': 'goal-1', 'revision': 4})
            .ref,
        <String, dynamic>{'id': 'goal-1', 'revision': 4},
      );
      expect(
        GoalInfo.fromJson(<String, dynamic>{'id': '', 'revision': 4}).ref,
        isNull,
      );
      expect(
        GoalInfo.fromJson(<String, dynamic>{'id': 'goal-1', 'revision': 0}).ref,
        isNull,
      );
    });
  });

  group('mutateGoal 自动带 ref', () {
    test('pause 带上 goals/get 拿到的 {id, revision}', () async {
      final _FakeClient c = await _clientWithGoal(_goalValue(revision: 3));
      c.script['goals/pause'] = <Object>[<String, dynamic>{}];
      c.script['goals/get'] = <Object>[_goalValue(revision: 4, phase: 'paused')];

      final String? err = await c.mutateGoal('pause', const <String, dynamic>{});

      expect(err, isNull);
      final Map<String, dynamic> sent = c.argsOf('goals/pause');
      expect(sent['request'], isA<Map<String, dynamic>>());
      final Map<String, dynamic> req =
          sent['request'] as Map<String, dynamic>;
      expect(req['sessionId'], 'session-1');
      expect(req['ref'], <String, dynamic>{'id': 'goal-1', 'revision': 3});
      // 成功后回读：目标条显示的必须是服务端新值。
      expect(c.goal?.revision, 4);
      expect(c.goal?.isPaused, isTrue);
    });

    test('edit 带 ref，且 objective 不被 ref 覆盖', () async {
      final _FakeClient c = await _clientWithGoal(_goalValue(revision: 5));
      c.script['goals/edit'] = <Object>[<String, dynamic>{}];
      c.script['goals/get'] = <Object>[_goalValue(revision: 6)];

      final String? err =
          await c.mutateGoal('edit', <String, dynamic>{'objective': '新目标'});
      expect(err, isNull);

      final Map<String, dynamic> req =
          c.argsOf('goals/edit')['request'] as Map<String, dynamic>;
      expect(req['ref'], <String, dynamic>{'id': 'goal-1', 'revision': 5});
      expect(req['objective'], '新目标');
    });

    test('resume 同样带 ref', () async {
      final _FakeClient c =
          await _clientWithGoal(_goalValue(revision: 2, phase: 'paused'));
      c.script['goals/resume'] = <Object>[<String, dynamic>{}];
      c.script['goals/get'] = <Object>[_goalValue(revision: 3)];

      expect(await c.mutateGoal('resume', const <String, dynamic>{}), isNull);
      final Map<String, dynamic> req =
          c.argsOf('goals/resume')['request'] as Map<String, dynamic>;
      expect(req['ref'], <String, dynamic>{'id': 'goal-1', 'revision': 2});
    });

    test('clear 也带 ref（原版 index.ts:434-449 先 expectCurrent 再拼墓碑）',
        () async {
      final _FakeClient c = await _clientWithGoal(_goalValue(revision: 8));
      c.script['goals/clear'] = <Object>[<String, dynamic>{}];
      c.script['goals/get'] = <Object>[
        <String, dynamic>{'goal': null},
      ];

      expect(await c.mutateGoal('clear', const <String, dynamic>{}), isNull);
      final Map<String, dynamic> req =
          c.argsOf('goals/clear')['request'] as Map<String, dynamic>;
      // 任务书要求「照原版核，不要自创」—— 原版 clear 的第二个位置参数
      // 就是 ref，没有例外。
      expect(req['ref'], <String, dynamic>{'id': 'goal-1', 'revision': 8});
      expect(c.goal, isNull, reason: 'clear 之后应该回读成「没有目标」');
    });

    test('create 不带 ref（原版 create 的入参没有 GoalRef）', () async {
      final _FakeClient c = _FakeClient();
      c.script['goals/create'] = <Object>[<String, dynamic>{}];
      c.script['goals/get'] = <Object>[_goalValue(revision: 1)];

      final String? err = await c.mutateGoal(
          'create', <String, dynamic>{'objective': '第一个目标'});
      expect(err, isNull);
      final Map<String, dynamic> req =
          c.argsOf('goals/create')['request'] as Map<String, dynamic>;
      expect(req.containsKey('ref'), isFalse);
      expect(req['objective'], '第一个目标');
    });

    test('还没读到目标时不带 ref（跳过 CAS，而不是发 0 必被拒）', () async {
      final _FakeClient c = _FakeClient();
      // 后台修改路径：没有任何 goals/get 结果，_goal 为 null。
      c.script['goals/pause'] = <Object>[<String, dynamic>{}];
      c.script['goals/get'] = <Object>[_goalValue()];

      await c.mutateGoal('pause', const <String, dynamic>{});
      final Map<String, dynamic> req =
          c.argsOf('goals/pause')['request'] as Map<String, dynamic>;
      expect(req.containsKey('ref'), isFalse);
    });
  });

  group('GOAL_STALE_REVISION：提示 + 重拉，不静默失败', () {
    test('返回可读提示、重拉 goals/get、标记冲突', () async {
      final _FakeClient c = await _clientWithGoal(_goalValue(revision: 3));
      c.script['goals/pause'] = <Object>[_staleRevisionError('goals/pause')];
      // 别处已经把目标改成 revision 7。
      c.script['goals/get'] = <Object>[
        _goalValue(revision: 7, phase: 'paused'),
      ];

      final String? err = await c.mutateGoal('pause', const <String, dynamic>{});

      expect(err, isNotNull);
      // 提示必须是用户能读懂的一句话，不是内核原文（原文里是英文 + 内部 id）。
      expect(err, contains('已被别处修改'));
      expect(err, contains('已刷新'));
      expect(err, isNot(contains('stale goal ref')));

      // 必须重拉：界面要显示服务端的真实状态，而不是用户以为的 revision 3。
      expect(c.countOf('goals/get'), 2,
          reason: '第一次是初始化，第二次是冲突后的重拉');
      expect(c.goal?.revision, 7);
      expect(c.goal?.isPaused, isTrue);

      // 标记只消费一次，避免同一条提示反复弹。
      expect(c.goalConflictPending, isTrue);
      expect(c.takeGoalConflict(), isTrue);
      expect(c.goalConflictPending, isFalse);
      expect(c.takeGoalConflict(), isFalse);
    });

    test('重拉失败也不吞提示（loadGoal 自身吞异常，这里仍要回话）', () async {
      final _FakeClient c = await _clientWithGoal(_goalValue(revision: 3));
      c.script['goals/edit'] = <Object>[_staleRevisionError('goals/edit')];
      c.script['goals/get'] = <Object>[StateError('网络断了')];

      final String? err =
          await c.mutateGoal('edit', <String, dynamic>{'objective': 'x'});
      expect(err, contains('已被别处修改'));
      expect(c.goalConflictPending, isTrue);
    });

    test('其它 goal 子码原样返回，不误判成冲突、不重拉', () async {
      final _FakeClient c = await _clientWithGoal(_goalValue(revision: 3));
      c.script['goals/pause'] = <Object>[
        DshRpcError(
          'rpc goals/pause: gateway/arguments-invalid '
          'goal/input-invalid: GOAL_INVALID_TRANSITION: cannot pause goal "goal-1"',
          endpoint: 'goals/pause',
          code: 'gateway/arguments-invalid',
          details: <String, dynamic>{'code': 'GOAL_INVALID_TRANSITION'},
        ),
      ];

      final String? err = await c.mutateGoal('pause', const <String, dynamic>{});
      expect(err, contains('GOAL_INVALID_TRANSITION'));
      expect(c.goalConflictPending, isFalse);
      expect(c.countOf('goals/get'), 1, reason: '非 CAS 冲突不该触发重拉');
    });
  });

  group('DshRpcError：既有解析面不被破坏', () {
    test('toString 与改动前逐字一致（plugins_install_page 按此解析）', () {
      final DshRpcError e = DshRpcError(
        'rpc gateway/install: gateway/not-found 包不存在',
        endpoint: 'gateway/install',
        code: 'gateway/not-found',
      );
      expect(e.toString(), 'Bad state: rpc gateway/install: gateway/not-found 包不存在');
      // 静态上已知是 StateError 子类，这里钉的是**运行期**仍能被既有
      // `catch (e)` + `e.toString()` 的调用方正确消费（plugins_install_page）。
      final StateError asStateError = e;
      expect(asStateError.toString(), e.toString());
      expect(e.subcode, 'gateway/not-found');
    });

    test('subcode 优先取 details.code（goal 的稳定子码在这里）', () {
      final DshRpcError e = DshRpcError(
        'x',
        endpoint: 'goals/edit',
        code: 'gateway/arguments-invalid',
        details: <String, dynamic>{'code': 'GOAL_STALE_REVISION'},
      );
      expect(e.subcode, 'GOAL_STALE_REVISION');
      expect(e.isSubcode('GOAL_STALE_REVISION'), isTrue);
      expect(e.isSubcode('gateway/arguments-invalid'), isFalse);
    });
  });
}
