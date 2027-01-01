/// 1.9.44 ② 流式重复：按 attempt 的 index 水位去重。
///
/// 现象：新会话首条消息流式输出时，代码块从某行起每行出现两份，轮末恢复。
/// 会话日志的 text-chunks 与最终 block 文本完全一致 → 数据没错，是客户端把某个
/// chunk 应用了两次。这里用「按 attempt 的 index 水位」把重复投递挡掉。
library;

import 'package:dsh_flutter/dsh/client.dart';
import 'package:dsh_flutter/dsh/models.dart' show ChatRowKind;
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _frame(String type, {String attempt = 'a1', int revision = 0, int index = 0, String text = ''}) =>
    <String, dynamic>{
      'type': type,
      'attemptId': attempt,
      'revision': revision,
      if (type == 'chunk') 'index': index,
      if (type == 'chunk') 'chunk': <String, dynamic>{'type': 'text', 'text': text},
    };

void main() {
  test('同一条 chunk 被重复投递：只应用一次（index 水位）', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    c.applyAssistantFrameForTest(_frame('start'));
    c.applyAssistantFrameForTest(_frame('chunk', index: 0, text: 'line1\n'));
    // 网络/订阅层把同一帧又投了一次（index 相同）。
    c.applyAssistantFrameForTest(_frame('chunk', index: 0, text: 'line1\n'));
    c.applyAssistantFrameForTest(_frame('chunk', index: 1, text: 'line2\n'));
    c.applyAssistantFrameForTest(_frame('chunk', index: 1, text: 'line2\n'));
    final String text = c.rows
        .where((r) => r.kind == ChatRowKind.assistant)
        .map((r) => r.text)
        .join();
    expect(text, 'line1\nline2\n', reason: '重复帧不该让文本出现两份');
  });

  test('按时间线顺序喂 105 个 chunk（含重复帧）：文本与源串完全一致', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    c.applyAssistantFrameForTest(_frame('start'));
    final List<String> chunks = <String>[
      for (int i = 0; i < 105; i++) '第$i段；',
    ];
    for (int i = 0; i < chunks.length; i++) {
      c.applyAssistantFrameForTest(_frame('chunk', index: i, text: chunks[i]));
      // 每隔 7 帧模拟一次重复投递（同 index 再来一次）。
      if (i % 7 == 0) {
        c.applyAssistantFrameForTest(_frame('chunk', index: i, text: chunks[i]));
      }
    }
    final String text = c.rows
        .where((r) => r.kind == ChatRowKind.assistant)
        .map((r) => r.text)
        .join();
    expect(text, chunks.join(), reason: '105 段拼出来必须与源串逐字一致');
  });

  test('新 attempt（start）重置水位：新 id 的 chunk 正常应用', () {
    final DshClient c = DshClient(baseUrl: 'http://127.0.0.1:1');
    c.applyAssistantFrameForTest(_frame('start', attempt: 'a1'));
    c.applyAssistantFrameForTest(_frame('chunk', attempt: 'a1', index: 0, text: 'old'));
    c.applyAssistantFrameForTest(_frame('end', attempt: 'a1'));
    c.applyAssistantFrameForTest(_frame('start', attempt: 'a2'));
    c.applyAssistantFrameForTest(_frame('chunk', attempt: 'a2', index: 0, text: 'new'));
    final String text = c.rows
        .where((r) => r.kind == ChatRowKind.assistant)
        .map((r) => r.text)
        .join();
    expect(text.contains('new'), isTrue);
  });
}