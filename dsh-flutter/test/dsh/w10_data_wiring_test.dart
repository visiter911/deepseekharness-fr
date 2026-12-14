/// W10 数据层接线：w1 需求 2/3、w3 需求 2、w7 需求 3 的**真实行为**回归。
///
/// 期望值全部来自原版源码，不是手写的：
///   * 轮末时长与三档文案的判据：`dsh-client-ui-chat/src/client/chat/TurnProcessNodeView.tsx:20-33`
///     （reason.kind 三选一、`Math.max(1000, end.time - start.time)`）；
///   * turn-tail 的 turn 窗口与用量结算：`conversation-nodes/turn-tail.ts:90-100`；
///   * turn/end 的 time 与 reason 形状：`dsh-session/src/types.ts:296-303,206-235`；
///   * assistant/message 的 usage 样本：`dsh-session/src/types.ts:339-357`；
///   * 工具结果的 content/meta/error：`records.ts:163-185` 与
///     `conversation-nodes/tool.ts:100-118`、`dsh-session/src/types.ts:370-393`；
///   * 模型目录整条透传（badge 不能丢）：`dsh-llm-deepseek/src/listing.ts:150-170`、
///     `ModelSelect.tsx:416-421`。
library;


import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:dsh_flutter/dsh/turn_usage.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _env(
  String type,
  int seq,
  Map<String, dynamic> data, {
  int? time,
  Object? surfaceOp = 'append',
}) {
  return <String, dynamic>{
    'type': 'event',
    'event': <String, dynamic>{
      'type': type,
      'seq': seq,
      'time': time ?? 1000 + seq,
      'data': data,
      'surfaceOp': ?surfaceOp,
    },
  };
}

Map<String, dynamic> _usage({
  int input = 10,
  int output = 5,
  int? cacheRead,
  int? cacheWrite,
  int? reasoning,
  int? total,
}) => <String, dynamic>{
  'inputTokens': input,
  'outputTokens': output,
  'cacheReadTokens': ?cacheRead,
  'cacheWriteTokens': ?cacheWrite,
  'reasoningTokens': ?reasoning,
  'totalTokens': ?total,
};

Map<String, dynamic> _assistantMessage({
  required int turn,
  required int step,
  String text = '好的',
  Map<String, dynamic>? usage,
  String provider = 'deepseek',
  String model = 'deepseek-v4',
}) => <String, dynamic>{
  'turn': turn,
  'step': step,
  'usage': ?usage,
  'message': <String, dynamic>{
    'id': 'a$turn$step',
    'role': 'assistant',
    'content': <Map<String, dynamic>>[
      <String, dynamic>{'type': 'text', 'text': text},
    ],
    'source': <String, dynamic>{
      'kind': 'model',
      'provider': provider,
      'model': model,
    },
  },
};

Map<String, dynamic> _toolResult({
  required int turn,
  required int step,
  required String callId,
  List<Object?>? content,
  Object? meta,
  Object? error,
}) => <String, dynamic>{
  'turn': turn,
  'step': step,
  'error': ?error,
  'meta': ?meta,
  'message': <String, dynamic>{
    'id': 'tr-$callId',
    'role': 'tool',
    'toolCallId': callId,
    'content': content ?? <Object?>[],
    'isError': error != null,
    'source': <String, dynamic>{'kind': 'tool', 'callId': callId},
  },
};

/// 跑一整轮「单尝试、带 token 用量」的完整事件序列（与内核落库顺序一致：
/// turn/start → step/start → assistant/message → tool/call → tool/result → step/end → turn/end）。
void _playOneTurn(
  DshClient c,
  int turn, {
  int baseSeq = 1,
  int startTime = 5000,
  int endTime = 9000,
  String reasonKind = 'completed',
  Map<String, dynamic>? reasonExtra,
  Map<String, dynamic>? usage,
  bool withTool = true,
}) {
  int seq = baseSeq;
  c.foldEventForTest(SessionEvent.fromEnvelope(
    _env('turn/start', seq++, <String, dynamic>{'turn': turn}, time: startTime),
  ));
  c.foldEventForTest(SessionEvent.fromEnvelope(
    _env('step/start', seq++, <String, dynamic>{'turn': turn, 'step': 1}),
  ));
  c.foldEventForTest(SessionEvent.fromEnvelope(
    _env(
      'assistant/message',
      seq++,
      _assistantMessage(turn: turn, step: 1, usage: usage ?? _usage(input: 120, output: 80, total: 200)),
    ),
  ));
  if (withTool) {
    c.foldEventForTest(SessionEvent.fromEnvelope(
      _env('tool/call', seq++, <String, dynamic>{
        'turn': turn,
        'step': 1,
        'callId': 'call-$turn',
        'name': 'read_image',
        'arguments': '{"file_path":"/sdcard/a.png"}',
      }),
    ));
    c.foldEventForTest(SessionEvent.fromEnvelope(
      _env(
        'tool/result',
        seq++,
        _toolResult(
          turn: turn,
          step: 1,
          callId: 'call-$turn',
          content: <Object?>[
            <String, dynamic>{'type': 'text', 'text': '<path>/sdcard/a.png</path>'},
            <String, dynamic>{
              'type': 'image',
              'attachment': <String, dynamic>{
                'attachmentId': 'att-$turn',
                'mediaType': 'image/png',
                'bytes': 1234,
                'width': 10,
                'height': 20,
              },
            },
          ],
          meta: <String, dynamic>{'path': '/sdcard/a.png'},
        ),
      ),
    ));
  }
  c.foldEventForTest(SessionEvent.fromEnvelope(
    _env('step/end', seq++, <String, dynamic>{'turn': turn, 'step': 1}),
  ));
  final Map<String, dynamic> reason = <String, dynamic>{
    'kind': reasonKind,
    ...?reasonExtra,
  };
  c.foldEventForTest(SessionEvent.fromEnvelope(
    _env(
      'turn/end',
      seq,
      <String, dynamic>{'turn': turn, 'reason': reason},
      time: endTime,
    ),
  ));
}

void main() {
  group('w1 需求 2：turn/end 的 time 与 reason.kind 落到可读字段', () {
    test('原版口径：时长 = max(1000, end.time - start.time)（TurnProcessNodeView.tsx:22-23）', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      _playOneTurn(c, 1, startTime: 10000, endTime: 12500);

      expect(c.turnStartedAtMs, 10000, reason: '起点是 turn/start 的事件 time');
      expect(c.turnEndedAt, 12500, reason: '终点是 turn/end 的事件 time');
      expect(c.turnElapsedMs, 2500);
      expect(c.turnEndReasonKind, 'completed');
      expect(c.turnEndReason!['kind'], 'completed');
      expect(c.turnOpen, isFalse);
    });

    test('同毫秒内开合：下限夹到 1000ms（原版 Math.max(1000, …)）', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      _playOneTurn(c, 1, startTime: 7000, endTime: 7000);
      expect(c.turnElapsedMs, 1000, reason: '0ms 也显示成 1 秒，与原版一致');
    });

    test('aborted / interrupted：stopped 判据的两档 kind 原样保留（:21）', () {
      for (final String kind in <String>['aborted', 'interrupted']) {
        final c = DshClient(baseUrl: 'http://127.0.0.1:1');
        addTearDown(c.dispose);
        _playOneTurn(
          c,
          1,
          reasonKind: kind,
          reasonExtra: <String, dynamic>{
            'reason': <String, dynamic>{'kind': 'user'},
          },
        );
        expect(c.turnEndReasonKind, kind);
      }
    });

    test('error 档保留完整 reason 载荷（types.ts:212-218 的 {message, code}）', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      _playOneTurn(
        c,
        1,
        reasonKind: 'error',
        reasonExtra: <String, dynamic>{
          'error': <String, dynamic>{'message': '连接中断', 'code': 'NETWORK'},
        },
      );
      expect(c.turnEndReasonKind, 'error');
      final Object? err = c.turnEndReason!['error'];
      expect(err is Map && err['code'] == 'NETWORK', isTrue,
          reason: '只存 kind 会丢掉 error 细节');
    });

    test('新一轮开始必须清掉上一轮的结局（否则「已停止」会带进下一轮）', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      _playOneTurn(c, 1, reasonKind: 'aborted');
      expect(c.turnEndReasonKind, 'aborted');

      // 第二轮只开不收
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('turn/start', 100, <String, dynamic>{'turn': 2}, time: 20000),
      ));
      expect(c.turnEndReasonKind, isNull, reason: '新轮次的结局还是未知');
      expect(c.turnEndedAt, isNull);
      expect(c.turnElapsedMs, isNull, reason: '没有终点就没有时长');
      expect(c.turnStartedAtMs, 20000);
    });

    test('reason 缺失或 kind 不是字符串：kind 为 null，不编一个默认值', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('turn/start', 1, <String, dynamic>{'turn': 1}, time: 1000),
      ));
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('turn/end', 2, <String, dynamic>{'turn': 1}, time: 4000),
      ));
      expect(c.turnEndedAt, 4000, reason: '时刻照样要记下');
      expect(c.turnEndReasonKind, isNull);
      expect(c.turnElapsedMs, 3000);
    });
  });

  group('w1 需求 3：usage 按轮归集（turn-tail.ts:90-100）', () {
    test('单轮单尝试：结算出精确总量并挂在该轮键上', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      _playOneTurn(
        c,
        1,
        usage: _usage(input: 120, output: 80, cacheRead: 30, cacheWrite: 10, total: 240),
      );
      final String key = c.turnKey;
      expect(c.hasTurnUsage(key), isTrue, reason: 'turn/end 之后必须结过一次');
      final TurnTokenUsage? u = c.turnUsageOf(key);
      expect(u, isNotNull);
      expect(u!.uncachedInputTokens, 120);
      expect(u.outputTokens, 80);
      expect(u.cacheReadTokens, 30);
      expect(u.cacheWriteTokens, 10);
      expect(u.totalTokens, 240);
      expect(u.routes, <TurnTokenUsageRoute>[
        const TurnTokenUsageRoute(provider: 'deepseek', model: 'deepseek-v4'),
      ]);
    });

    test('两轮各自结算、互不串账（第二轮换模型）', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      _playOneTurn(
        c,
        1,
        baseSeq: 1,
        usage: _usage(input: 100, output: 40, total: 140),
      );
      final String k1 = c.turnKey;
      _playOneTurn(
        c,
        2,
        baseSeq: 50,
        reasonKind: 'max-tokens',
        usage: _usage(input: 900, output: 300, total: 1200),
        withTool: false,
      );
      final String k2 = c.turnKey;
      expect(k1, isNot(k2), reason: 'turn/start 递增轮次键');

      expect(c.turnUsageOf(k1)!.totalTokens, 140, reason: '第一轮的量不能被第二轮覆盖');
      expect(c.turnUsageOf(k2)!.totalTokens, 1200);
      expect(c.turnUsageOf(k2)!.uncachedInputTokens, 900);
      expect(c.turnUsages.length, 2);
      // 第一轮的结局也不会被第二轮覆盖
      expect(c.turnEndReasonKind, 'max-tokens');
      expect(c.turnUsageOf('t99'), isNull, reason: '不存在的轮次取不到');
      expect(c.hasTurnUsage('t99'), isFalse);
    });

    test('缺 step/end：状态机判不可用 -> 结过但为 null（绝不编数字）', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('turn/start', 1, <String, dynamic>{'turn': 1}, time: 1000),
      ));
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('step/start', 2, <String, dynamic>{'turn': 1, 'step': 1}),
      ));
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env(
          'assistant/message',
          3,
          _assistantMessage(turn: 1, step: 1, usage: _usage(total: 15)),
        ),
      ));
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('turn/end', 4, <String, dynamic>{
          'turn': 1,
          'reason': <String, dynamic>{'kind': 'completed'},
        }, time: 2000),
      ));
      expect(c.hasTurnUsage(c.turnKey), isTrue);
      expect(c.turnUsageOf(c.turnKey), isNull, reason: '不可用就是缺席');
    });

    test('重试轮次（llm/retry 已落）：整轮用量如实缺席', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('turn/start', 1, <String, dynamic>{'turn': 1}, time: 1000),
      ));
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('step/start', 2, <String, dynamic>{'turn': 1, 'step': 1}),
      ));
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env(
          'assistant/message',
          3,
          _assistantMessage(turn: 1, step: 1, usage: _usage(total: 15)),
        ),
      ));
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('llm/retry', 4, <String, dynamic>{'turn': 1, 'step': 1}),
      ));
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('step/end', 5, <String, dynamic>{'turn': 1, 'step': 1}),
      ));
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('turn/end', 6, <String, dynamic>{
          'turn': 1,
          'reason': <String, dynamic>{'kind': 'completed'},
        }, time: 2000),
      ));
      expect(c.turnUsageOf(c.turnKey), isNull, reason: 'turn-usage.ts:385-403 判矛盾');
    });

    test('内容为空的 assistant/message 也是样本（不能因为它不建行就漏掉）', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      int seq = 1;
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('turn/start', seq++, <String, dynamic>{'turn': 1}, time: 1000),
      ));
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('step/start', seq++, <String, dynamic>{'turn': 1, 'step': 1}),
      ));
      // 只有 usage、content 为空（types.ts:339-348 的空消息形态）
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('assistant/message', seq++, <String, dynamic>{
          'turn': 1,
          'step': 1,
          'usage': _usage(input: 7, output: 3, total: 10),
          'message': <String, dynamic>{
            'id': 'empty',
            'role': 'assistant',
            'content': <Map<String, dynamic>>[],
            'source': <String, dynamic>{
              'kind': 'model',
              'provider': 'deepseek',
              'model': 'deepseek-v4',
            },
          },
        }),
      ));
      expect(
        c.rows.where((ChatRow r) => r.kind == ChatRowKind.assistant),
        isEmpty,
        reason: '空 content 不建行（既有语义不变）',
      );
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('step/end', seq++, <String, dynamic>{'turn': 1, 'step': 1}),
      ));
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('turn/end', seq, <String, dynamic>{
          'turn': 1,
          'reason': <String, dynamic>{'kind': 'completed'},
        }, time: 2000),
      ));
      expect(c.turnUsageOf(c.turnKey)!.totalTokens, 10,
          reason: '样本没漏，总量才对得上');
    });
  });

  group('w3 需求 2：ChatRow 的 toolContent / toolMeta / toolErrorCode', () {
    test('tool/result 后能从行上读到结构化 content 与 data 根的 meta', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('turn/start', 1, <String, dynamic>{'turn': 1}),
      ));
      c.foldEventForTest(SessionEvent.fromEnvelope(_env('tool/call', 2, <String, dynamic>{
        'turn': 1,
        'step': 1,
        'callId': 'c1',
        'name': 'read_image',
        'arguments': '{"file_path":"/sdcard/a.png"}',
      })));
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'tool/result',
        3,
        _toolResult(
          turn: 1,
          step: 1,
          callId: 'c1',
          content: <Object?>[
            <String, dynamic>{'type': 'text', 'text': '<path>/sdcard/a.png</path>'},
            <String, dynamic>{
              'type': 'image',
              'attachment': <String, dynamic>{
                'attachmentId': 'att-1',
                'mediaType': 'image/png',
                'bytes': 88,
                'width': 30,
                'height': 40,
              },
            },
          ],
          meta: <String, dynamic>{'path': '/sdcard/a.png'},
        ),
      )));

      final ChatRow row = c.rows.firstWhere((ChatRow r) => r.id == 'tool:c1');
      expect(row.running, isFalse);
      expect(row.toolContent, isNotNull, reason: '原版 content = message.content');
      expect(row.toolContent!.length, 2);
      final Object? image = row.toolContent![1];
      expect(
        image is Map && (image['attachment'] as Map)['attachmentId'] == 'att-1',
        isTrue,
        reason: '附件 id 只在结构化块里，文本里没有',
      );
      expect(row.toolMeta, <String, dynamic>{'path': '/sdcard/a.png'},
          reason: '原版取 data.meta（tool.ts:115）');
      expect(row.toolErrorCode, isNull, reason: '成功结果没有错误码');
    });

    test('失败结果：data.error 的 code 落到 toolErrorCode，failed 判定不变', () {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      c.foldEventForTest(SessionEvent.fromEnvelope(
        _env('turn/start', 1, <String, dynamic>{'turn': 1}),
      ));
      c.foldEventForTest(SessionEvent.fromEnvelope(_env('tool/call', 2, <String, dynamic>{
        'turn': 1,
        'step': 1,
        'callId': 'c2',
        'name': 'bash',
        'arguments': '{"command":"false"}',
      })));
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'tool/result',
        3,
        _toolResult(
          turn: 1,
          step: 1,
          callId: 'c2',
          content: <Object?>[
            <String, dynamic>{'type': 'text', 'text': 'command failed'},
          ],
          error: <String, dynamic>{'name': 'ShellError', 'code': 'EXIT_1'},
        ),
      )));
      final ChatRow row = c.rows.firstWhere((ChatRow r) => r.id == 'tool:c2');
      expect(row.failed, isTrue, reason: '既有失败判定不变（仍以 isError 为准）');
      expect(row.toolErrorCode, 'EXIT_1');
      // 既有语义：本内核不写结果标记时由客户端补（_withShellExitMarker，
      // 照原版 dsh-tool-bash/src/render.ts:59-61 的只在非零时追加）。
      // 这里 result 不是信封对象，resultText 退化成 compactJson(result)=null，
      // 与原版「工具没回文本」同形，所以正文为 'null' 是既有行为，不是本批引入。
      expect(row.toolResult, 'null');
    });

    test('meta 不接受 result.meta（那是渲染标记，不是宿主展示载荷）', () {
      // 内核信封 {ok,text,meta} 的 meta 承载 diffs/exitCode；原版 ToolResultNode.meta
      // 只来自事件 data 根（types.ts:370-393）。混读会让图片卡拿到错的 path。
      final Map<String, dynamic> data = <String, dynamic>{
        'turn': 1,
        'step': 1,
        'message': <String, dynamic>{'content': <Object?>[]},
        'result': <String, dynamic>{
          'ok': true,
          'text': 'out',
          'meta': <String, dynamic>{'path': '/wrong'},
        },
      };
      expect(toolResultMeta(data), isNull);
      expect(toolResultContent(data), isEmpty);
      expect(toolResultErrorCode(data), isNull);
    });

    test('旧形状：content 是序列化字符串也能解出块；bad JSON 当没有', () {
      final Map<String, dynamic> ok = <String, dynamic>{
        'message': <String, dynamic>{
          'content': '[{"type":"text","text":"hi"}]',
        },
      };
      expect(toolResultContent(ok), hasLength(1));
      expect(
        toolResultContent(<String, dynamic>{
          'message': <String, dynamic>{'content': 'not-json'},
        }),
        isNull,
      );
      expect(toolResultContent(<String, dynamic>{}), isNull);
    });

    test('错误码另外两个落点也能读到（message.error / message.source.error）', () {
      expect(
        toolResultErrorCode(<String, dynamic>{
          'message': <String, dynamic>{
            'error': <String, dynamic>{'name': 'N', 'code': 'E_IN_MSG'},
          },
        }),
        'E_IN_MSG',
      );
      expect(
        toolResultErrorCode(<String, dynamic>{
          'message': <String, dynamic>{
            'source': <String, dynamic>{
              'error': <String, dynamic>{'name': 'N', 'code': 'E_IN_SRC'},
            },
          },
        }),
        'E_IN_SRC',
      );
      expect(
        toolResultErrorCode(<String, dynamic>{
          'error': <String, dynamic>{'name': 'N', 'code': 42},
        }),
        isNull,
        reason: 'code 不是字符串就当没有',
      );
    });

    test('copyWith 透传三个新字段（不传就原样保留）', () {
      final ChatRow row = ChatRow(
        id: 'tool:c9',
        kind: ChatRowKind.toolCall,
        toolContent: <Object?>[
          <String, dynamic>{'type': 'text', 'text': 'x'},
        ],
        toolMeta: <String, dynamic>{'path': '/p'},
        toolErrorCode: 'E',
      );
      final ChatRow updated = row.copyWith(running: false, failed: true);
      expect(updated.toolContent, same(row.toolContent));
      expect(updated.toolMeta, same(row.toolMeta));
      expect(updated.toolErrorCode, 'E');
      // 显式覆盖也生效
      final ChatRow replaced = row.copyWith(toolErrorCode: 'E2');
      expect(replaced.toolErrorCode, 'E2');
    });
  });

  group('w7 需求 3：模型目录整条透传，badge 不丢', () {
    Future<void> loadCatalog(
      DshClient c,
      Map<String, dynamic> catalog,
    ) => c.applyModelCatalogForTest(catalog);

    test('老内核 groups 形状（条目没 provider 但带 badge）：badge 必须保留', () async {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      await loadCatalog(c, <String, dynamic>{
        'groups': <Object?>[
          <String, dynamic>{
            'id': 'deepseek',
            'models': <Object?>[
              <String, dynamic>{
                'id': 'deepseek-v4',
                'name': 'DeepSeek V4',
                'badge': <String, dynamic>{'text': 'NEW', 'tone': 'info'},
              },
            ],
          },
        ],
      });
      expect(c.modelOptions, hasLength(1));
      final ModelOption opt = c.modelOptions.single;
      expect(opt.provider, 'deepseek', reason: '分组 id 补 provider 的既有行为不变');
      expect(opt.badge, isNotNull, reason: '手工挑字段会把 badge 丢掉，透传后必须在');
      expect(opt.badge!.resolveText(), 'NEW');
      expect(opt.badge!.tone, 'info');
      expect(c.modelGroups['deepseek'], <String>['deepseek-v4']);
    });

    test('新内核 items 形状：badge 与能力字段一起透传', () async {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      await loadCatalog(c, <String, dynamic>{
        'items': <Object?>[
          <String, dynamic>{
            'id': 'm1',
            'name': 'M1',
            'provider': 'p1',
            'providerName': 'P1',
            'contextWindow': 128000,
            'maxOutput': 8192,
            'inputTypes': <String>['text', 'image'],
            'reasoning': 'high',
            'badge': <String, dynamic>{
              'text': <String, dynamic>{'en': 'Preview', 'zh': '预览'},
              'tone': 'warning',
            },
          },
        ],
        'default': <String, dynamic>{'model': 'm1', 'provider': 'p1'},
      });
      final ModelOption opt = c.modelOptions.single;
      expect(opt.contextWindow, 128000);
      expect(opt.maxOutput, 8192);
      expect(opt.inputTypes, <String>['text', 'image']);
      expect(opt.reasoning, 'high');
      expect(opt.badge!.resolveText(locale: 'zh'), '预览');
      expect(opt.badge!.resolveText(locale: 'fr'), 'Preview', reason: '回落 en');
    });

    test('内核没下发 badge：字段仍为 null（显示逻辑不受影响）', () async {
      final c = DshClient(baseUrl: 'http://127.0.0.1:1');
      addTearDown(c.dispose);
      await loadCatalog(c, <String, dynamic>{
        'groups': <Object?>[
          <String, dynamic>{
            'id': 'deepseek',
            'models': <Object?>[
              <String, dynamic>{'id': 'plain', 'name': 'Plain'},
            ],
          },
        ],
      });
      final ModelOption opt = c.modelOptions.single;
      expect(opt.badge, isNull);
      expect(opt.provider, 'deepseek');
      expect(opt.label, 'Plain · deepseek');
    });
  });
}
