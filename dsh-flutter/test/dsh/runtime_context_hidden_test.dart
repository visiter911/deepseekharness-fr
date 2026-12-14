/// 运行时上下文注入**不得**出现在对话视图（2026-12-04 实机点击测试回归）。
///
/// 实机复现（emulator-5554，1.9.4）：从界面输入 "hi" 并点发送后，对话区多出
/// 一个巨大的用户气泡，内容是整段
/// `<system-reminder>\nCurrent runtime context: ...\n</system-reminder>`。
/// 同一份数据在**轨迹视图**里却被正确归成 context 行（绿点），
/// 两个视图对同一事件分类不一致 —— 说明判定点用错了字段。
///
/// 根因：`client.dart` 原来用正文前缀判断
/// (`text.startsWith('Current runtime context')`)，但内核渲染的正文实际以
/// `<system-reminder>` 开头
/// （dsh-core-cpp/src/loop/runtime_context.cc:351
///   `"<system-reminder>\n" + intro + "\n\n" + body + "\n</system-reminder>"`），
/// 所以那个前缀永远不命中，整段被当成用户消息。
///
/// 正解照原版 producer-owned source，与正文文本无关：
///   * `dsh-session/src/surface.ts:130-131`（注入的上下文保留生产者给的包装）
///   * `dsh-agent-loop/src/agent.ts:469-483`（source.kind == 'runtime-context'）
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _env(
  String type,
  int seq,
  Map<String, dynamic> data,
) {
  return <String, dynamic>{
    'type': 'event',
    'event': <String, dynamic>{
      'type': type,
      'seq': seq,
      'time': 1000 + seq,
      'data': data,
      'surfaceOp': 'append',
    },
  };
}

Map<String, dynamic> _msg(
  String text, {
  String sourceKind = 'runtime-context',
  int seq = 1,
}) {
  return <String, dynamic>{
    'id': 'm$seq',
    'role': 'user',
    'content': <Map<String, dynamic>>[
      <String, dynamic>{'type': 'text', 'text': text},
    ],
    'source': <String, dynamic>{'kind': sourceKind},
  };
}

DshClient _client() {
  final c = DshClient(baseUrl: 'http://127.0.0.1:1');
  addTearDown(c.dispose);
  return c;
}

List<ChatRow> _users(DshClient c) =>
    c.rows.where((r) => r.kind == ChatRowKind.user).toList();

void main() {
  group('runtime-context 注入不得进对话视图', () {
    test('以 <system-reminder> 开头的注入被丢弃（实机复现的原文）', () {
      final c = _client();
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'user/message',
        3,
        _msg('<system-reminder>\n'
            'Current runtime context: none. Earlier runtime-context '
            'snapshots no longer apply.\n'
            '</system-reminder>'),
      )));
      // 这就是实机截图里那条不该出现的气泡。
      expect(
        _users(c),
        isEmpty,
        reason: '运行时上下文不是用户说的话，不能画成用户气泡',
      );
    });

    test('真实用户消息仍然显示', () {
      final c = _client();
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'user/message',
        6,
        _msg('你好，这是一句真正的话', sourceKind: 'user', seq: 6),
      )));
      final users = _users(c);
      expect(users.length, 1);
      expect(users.first.text, '你好，这是一句真正的话');
    });

    test('注入 + 用户消息混排：只留用户那条', () {
      final c = _client();
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'user/message',
        2,
        _msg('<system-reminder>\nCurrent working directory: /x\n'
            '</system-reminder>',
            seq: 2),
      )));
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'user/message',
        6,
        _msg('hi', sourceKind: 'user', seq: 6),
      )));
      final users = _users(c);
      expect(users.length, 1);
      expect(users.first.text, 'hi');
    });

    // 不是 user 来源的注入（goal 续跑提示、runtime-context）都不是用户说的话。
    //
    // 原版把这类消息渲染成独立的 ContextMessageNode —— 可折叠的「上下文」披露项
    // （dsh-client-ui-chat/src/client/chat/ContextBody.tsx:1-5：由 producer 声明
    // form，UI 只挑呈现方式）。本移动端当前**没有** context 行这种形态
    // （ChatRowKind 只有 user/assistant/reasoning/toolCall/toolResult/notice/
    // failure/changes），所以这里的选择是「不显示」，与轨迹视图把它们归成
    // context 行是同一判据（trajectory.dart:146-152），只是呈现粒度不同。
    test('goal 续跑注入不算用户消息（当前不显示，见注释）', () {
      final c = _client();
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'user/message',
        7,
        _msg('继续推进目标', sourceKind: 'goal', seq: 7),
      )));
      expect(_users(c), isEmpty, reason: 'goal 注入不能画成用户气泡');
    });

    test('注入文本变化（工作目录不同）仍按 source 判定，不依赖正文', () {
      final c = _client();
      c.foldEventForTest(SessionEvent.fromEnvelope(_env(
        'user/message',
        8,
        _msg('<system-reminder>\nCurrent DSH file policy: '
            'danger-full-access.\n</system-reminder>',
            seq: 8),
      )));
      expect(_users(c), isEmpty,
          reason: '正文随策略/目录变化，只有 source.kind 是稳定判据');
    });
  });
}
