/// 会话恢复卡数据层单测（批次 r3k，条目：会话自动续跑恢复卡）。
///
/// 覆盖原版 `session-auto-resume` 的 wire 解析、文案、摘要、退避与判定。
library;

import 'package:dsh_flutter/ui/recovery_card.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('视图解析（SessionAutoResumeView，types.ts:75-84）', () {
    test('value 里的 view 拆出 items / earlierRuns / previousRun / selectionLimit', () {
      final AutoResumeView v = AutoResumeView.fromJson(<String, dynamic>{
        'type': 'session-auto-resume',
        'view': <String, dynamic>{
          'previousRun': 'settled',
          'selectionLimit': 10,
          'items': <Object?>[
            <String, dynamic>{'sessionId': 's1', 'title': '会话一', 'status': 'awaiting-decision'},
            <String, dynamic>{
              'sessionId': 's2',
              'status': 'failed',
              'error': 'agent busy',
              'errorCode': 'session/agent-busy',
            },
          ],
          'earlierRuns': <Object?>[
            <String, dynamic>{
              'runId': 'r1',
              'startedAt': 1765000000000,
              'items': <Object?>[
                <String, dynamic>{'sessionId': 's3', 'status': 'resumed'},
              ],
            },
          ],
        },
      });
      expect(v.previousRun, 'settled');
      expect(v.selectionLimit, 10);
      expect(v.items.length, 2);
      expect(v.awaiting.map((AutoResumeItem i) => i.sessionId), <String>['s1']);
      expect(v.progress.map((AutoResumeItem i) => i.sessionId), <String>['s2']);
      expect(v.earlierRuns.single.runId, 'r1');
      expect(v.earlierRuns.single.items.single.status, AutoResumeStatus.resumed);
      expect(v.isEmpty, isFalse);
    });

    test('没有 items 也没有 earlierRuns → isEmpty（原版不画卡）', () {
      final AutoResumeView v = AutoResumeView.fromJson(<String, dynamic>{
        'type': 'session-auto-resume',
        'view': <String, dynamic>{
          'previousRun': 'unsettled',
          'selectionLimit': 10,
          'items': null,
          'earlierRuns': null,
        },
      });
      expect(v.isEmpty, isTrue);
      expect(v.previousRun, 'unsettled');
    });

    test('未知 status / 缺 sessionId 的条目丢弃，不影响其它条目', () {
      final AutoResumeView v = AutoResumeView.fromJson(<String, dynamic>{
        'view': <String, dynamic>{
          'items': <Object?>[
            <String, dynamic>{'sessionId': 's1', 'status': 'queued'},
            <String, dynamic>{'sessionId': 's2', 'status': 'gone'},
            <String, dynamic>{'status': 'queued'},
          ],
        },
      });
      expect(v.items.single.sessionId, 's1');
    });

    test('selectionLimit 缺席时取内核默认 10', () {
      final AutoResumeView v = AutoResumeView.fromJson(<String, dynamic>{
        'view': <String, dynamic>{},
      });
      expect(v.selectionLimit, kDefaultSelectionLimit);
    });

    test('决定序列化（SessionAutoResumeDecision，types.ts:87-95）', () {
      const AutoResumeDecision d = AutoResumeDecision(
        resume: <String>['a'],
        dismiss: <String>['b'],
        acknowledge: <String>['r1'],
      );
      final Map<String, dynamic> json = d.toJson();
      expect(json['resume'], <String>['a']);
      expect(json['dismiss'], <String>['b']);
      expect(json['acknowledge'], <String>['r1']);
      // 空的 acknowledge 不出现（原版 `acknowledge?` 可选）。
      final Map<String, dynamic> plain = const AutoResumeDecision(resume: <String>['a']).toJson();
      expect(plain.containsKey('acknowledge'), isFalse);
    });
  });

  group('文案（locales.ts:8-33 逐字）', () {
    test('已知 key 与占位符替换', () {
      expect(autoResumeText('panel.label'), '会话恢复');
      expect(autoResumeText('ask.heading.one', <String, Object?>{'count': 3}), '3 个会话因重启中断');
      expect(autoResumeText('ask.resume', <String, Object?>{'count': 2}), '继续所选（2）');
      expect(autoResumeText('ask.dismiss'), '全部不继续');
      expect(autoResumeText('ask.resumeAll'), '全部继续');
      expect(autoResumeText('ask.selectAll'), '全选');
      expect(autoResumeText('ask.bulkHint'), '会话较多，只能全部继续或全部不继续');
      expect(autoResumeText('progress.close'), '关闭');
    });

    test('两个提示按 previousRun 分档', () {
      expect(autoResumeText('ask.hint.settled'), '继续时会告知模型发生过重启');
      expect(autoResumeText('ask.hint.unsettled'),
          '上次启动后很快就退出了，因此没有自动继续会话。请选择要继续的会话');
    });

    test('状态文案与未知 key 原样返回', () {
      expect(autoResumeText('status.queued'), '等待中');
      expect(autoResumeText('status.resuming'), '正在继续');
      expect(autoResumeText('status.resumed'), '已继续');
      expect(autoResumeText('status.failed'), '继续失败');
      expect(autoResumeText('unknown.key'), 'unknown.key');
    });

    test('会话名：无标题回落「未命名会话」', () {
      expect(autoResumeLabel(title: '甲'), '甲');
      expect(autoResumeLabel(), '未命名会话');
    });
  });

  group('失败原因本地化（RecoveryCard.tsx:53-64）', () {
    test('三个已知 code 走本地化说明', () {
      expect(
        autoResumeReason(status: 'failed', errorCode: 'session/agent-busy'),
        '会话正忙，请稍后再继续',
      );
      expect(
        autoResumeReason(status: 'failed', errorCode: 'session/writer-held'),
        '另一个应用实例正在使用此会话',
      );
      expect(
        autoResumeReason(status: 'resumed', errorCode: 'SESSION_AUTO_RESUME_UNFLUSHED'),
        '继续消息可能未保存',
      );
    });

    test('未知 code + failed → failure.other 带诊断原文', () {
      expect(
        autoResumeReason(status: 'failed', errorCode: 'X', error: 'boom'),
        '无法继续：boom',
      );
      expect(autoResumeReason(status: 'failed'), '无法继续：');
    });

    test('非失败且无已知 code → 无原因行', () {
      expect(autoResumeReason(status: 'queued'), isNull);
      expect(autoResumeReason(status: 'resumed'), isNull);
    });
  });

  group('进度标题（RecoveryCard.tsx:67-73）', () {
    test('还有未结束 → 正在继续 N/M', () {
      expect(autoResumeSummary(<String>['resumed', 'resuming']), '正在继续会话 1/2');
      expect(autoResumeSummary(<String>['queued']), '正在继续会话 0/1');
    });

    test('全结束且有失败 → partial', () {
      expect(autoResumeSummary(<String>['resumed', 'failed']), '已继续 1/2 个会话，1 个失败');
    });

    test('全成功 → done.one / done.other', () {
      expect(autoResumeSummary(<String>['resumed']), '已继续 1 个会话');
      expect(autoResumeSummary(<String>['resumed', 'resumed']), '已继续 2 个会话');
    });
  });

  group('全选/逐个列出阈值（RecoveryCard.tsx:134）与退避（mount.ts:19-22,56）', () {
    test('超过 selectionLimit 才是 bulk', () {
      expect(autoResumeBulk(10, 10), isFalse);
      expect(autoResumeBulk(11, 10), isTrue);
      expect(autoResumeBulk(3, 10), isFalse);
    });

    test('退避 1s 起翻倍，封顶 30s', () {
      expect(autoResumeBackoff(0), const Duration(seconds: 1));
      expect(autoResumeBackoff(1), const Duration(seconds: 2));
      expect(autoResumeBackoff(2), const Duration(seconds: 4));
      expect(autoResumeBackoff(3), const Duration(seconds: 8));
      expect(autoResumeBackoff(4), const Duration(seconds: 16));
      expect(autoResumeBackoff(5), const Duration(seconds: 30));
      expect(autoResumeBackoff(9), const Duration(seconds: 30));
    });
  });

  group('状态映射（RecoveryCard.tsx:49-51）', () {
    test('wire 字符串 → 枚举，未知为 null', () {
      expect(autoResumeStatusOf('awaiting-decision'), AutoResumeStatus.awaitingDecision);
      expect(autoResumeStatusOf('resuming'), AutoResumeStatus.resuming);
      expect(autoResumeStatusOf('nope'), isNull);
      expect(autoResumeStatusOf(null), isNull);
    });
  });
}
