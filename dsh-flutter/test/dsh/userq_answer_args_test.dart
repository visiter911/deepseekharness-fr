/// `userQuestions/answer` 的 args 形状证据（task-121）。
///
/// 原版这一端点的描述符（`dsh-user-questions/lib/typert.host.js:48-119`）只有三个
/// 参数：`agent`（wire 名 `agentId`，source=lookup）、`callId`、`answer`。
/// 网关的 `assertExactArguments`（`dsh-api-gateway/src/index.ts:1630-1656`）按
/// **wire 名**做 exactKeys 校验：多一个 `request` 键就是
/// `gateway/arguments-invalid: unexpected "request"`。
///
/// 所以「要不要套 `request`」是**按端点**的，不存在统一包装层：
///   * `session/prompt` / `goals/pause` 等端点的描述符里本来就有一个名为
///     `request` 的参数，客户端才发 `{'request': {...}}`；
///   * `userQuestions/answer` / `$events/result` 没有，必须扁平。
/// 这条测试钉住后者：真实 App 的「超时后作答」不能再被网关拒。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeClient extends DshClient {
  _FakeClient() : super(baseUrl: 'http://127.0.0.1:1');

  /// endpoint -> 返回的 result.value。
  final Map<String, Map<String, dynamic>> responses = <String, Map<String, dynamic>>{
    'userQuestions/answer': <String, dynamic>{},
  };

  final List<(String, Map<String, dynamic>)> calls = <(String, Map<String, dynamic>)>[];

  @override
  Future<Map<String, dynamic>> rpc(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    calls.add((endpoint, args));
    return responses[endpoint] ?? <String, dynamic>{};
  }
}

/// 一条 timed 提问的瀑布帧（`eventId` 留空 = 前台 claim 已超时，走 continued 回传）。
Map<String, dynamic> _timedQuestion() => <String, dynamic>{
      'type': 'waterfall',
      'event': 'user-questions/request',
      'eventId': '',
      'agentId': 'session-1',
      'request': <String, dynamic>{
        'questions': <Object?>[
          <String, dynamic>{
            'id': 'q1',
            'question': '选哪个？',
            'options': <Object?>[
              <String, dynamic>{'label': 'A'},
              <String, dynamic>{'label': 'B'},
            ],
          },
        ],
        'wait': <String, dynamic>{'callId': 'call-1', 'timed': true},
      },
    };

void main() {
  test('continued 作答回传的 args 是扁平三键，没有 request 包装', () async {
    final _FakeClient c = _FakeClient();
    addTearDown(c.dispose);

    c.applyWaterfallFrameForTest(_timedQuestion());
    expect(c.pendingQuestion, isNotNull);
    expect(c.pendingQuestion!.callId, 'call-1');

    final String? err = await c.answerQuestions(<String, List<String>>{
      'q1': <String>['A'],
    });
    expect(err, isNull, reason: 'mock 不会拒绝，返回 null 代表走了成功分支');

    final List<(String, Map<String, dynamic>)> answers =
        c.calls.where(((String, Map<String, dynamic>) e) => e.$1 == 'userQuestions/answer').toList();
    expect(answers.length, 1, reason: 'eventId 为空时必须走 userQuestions/answer');

    final Map<String, dynamic> args = answers.single.$2;
    // 键集合封闭：恰好这三个，顺序无关。
    expect(args.keys.toSet(), <String>{'agentId', 'callId', 'answer'});
    expect(args.containsKey('request'), isFalse,
        reason: '多包一层 request 会被网关判 gateway/arguments-invalid');
    expect(args['agentId'], 'session-1');
    expect(args['callId'], 'call-1');
    expect(args['answer'], <String, dynamic>{
      'answers': <Object?>[
        <String, dynamic>{
          'id': 'q1',
          'selected': <String>['A'],
        },
      ],
    });
  });

  test(r'前台作答走 $events/result，同样不套 request 包装', () async {
    final _FakeClient c = _FakeClient();
    addTearDown(c.dispose);

    final Map<String, dynamic> frame = _timedQuestion();
    frame['eventId'] = 'ev-9';
    c.applyWaterfallFrameForTest(frame);

    await c.answerQuestions(<String, List<String>>{'q1': <String>['B']});

    final List<(String, Map<String, dynamic>)> results =
        c.calls.where(((String, Map<String, dynamic>) e) => e.$1 == r'$events/result').toList();
    expect(results.length, 1);
    expect(results.single.$2.keys.toSet(), <String>{'clientId', 'eventId', 'outcome'});
    expect(results.single.$2['eventId'], 'ev-9');
  });
}
