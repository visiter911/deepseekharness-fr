/// W3 批次：ask_user_question 已回答转录卡（原版 ask-question-row.tsx + AskQuestionCard.tsx）。
///
/// 测真实行为：摘要计数（有选中 / 有自定义才算已回答）、按 id 配对、
/// 配对失败退回计数、取消 / 中断两支的结论句、以及「查看回答」只在有转录卡时出现。
library;

import 'dart:convert';

import 'package:dsh_flutter/ui/ask_question_card.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _args() => {
  'questions': [
    {
      'id': 'q1',
      'question': '用哪个包管理器？',
      'options': [
        {'label': 'npm'},
        {'label': 'pnpm'},
      ],
    },
    {'id': 'q2', 'question': '要不要跑测试？'},
  ],
};

String _argsJson() => jsonEncode(_args());

/// 结果文本：内核把答案整体塞进 out.text（engine.cc:7160-7163）。
String _answersJson(List<Map<String, dynamic>> answers) =>
    jsonEncode({'answers': answers});

void main() {
  group('askQuestionItems（ask-question-row.tsx:98-121）', () {
    test('正常清单逐字段读出', () {
      final items = askQuestionItems(_argsJson())!;
      expect(items.length, 2);
      expect(items[0].id, 'q1');
      expect(items[0].question, '用哪个包管理器？');
      expect(items[0].options!.map((o) => o.label), ['npm', 'pnpm']);
      expect(items[1].options, isNull);
    });

    test('multi_select 读 snake_case', () {
      final json = jsonEncode({
        'questions': [
          {'id': 'q', 'question': 'x', 'multi_select': true},
        ],
      });
      expect(askQuestionItems(json)!.single.multiSelect, isTrue);
    });

    test('id 重复 / 缺 id / 空清单都整份放弃', () {
      final dup = jsonEncode({
        'questions': [
          {'id': 'q', 'question': 'a'},
          {'id': 'q', 'question': 'b'},
        ],
      });
      expect(askQuestionItems(dup), isNull);
      final noId = jsonEncode({
        'questions': [
          {'question': 'a'},
        ],
      });
      expect(askQuestionItems(noId), isNull);
      expect(askQuestionItems(jsonEncode({'questions': []})), isNull);
      expect(askQuestionItems('not json'), isNull);
    });

    test('坏选项只丢字段、不废整条（:110-118）', () {
      final json = jsonEncode({
        'questions': [
          {
            'id': 'q',
            'question': 'x',
            'options': [
              {'label': 'ok'},
              {'label': 1},
            ],
          },
        ],
      });
      final items = askQuestionItems(json)!;
      expect(items.single.options, isNull);
      expect(items.single.question, 'x');
    });
  });
  group('askAnswerEntries / askAnsweredCount（:47-65、:163）', () {
    test('选中项 + 自定义非空才算已回答', () {
      final answers = askAnswerEntries(
        _answersJson([
          {'id': 'q1', 'selected': ['pnpm']},
          {'id': 'q2', 'selected': <String>[], 'custom': '暂时不跑'},
        ]),
      )!;
      expect(askAnsweredCount(answers), 2);
    });

    test('空选中 + 空自定义 = 未回答（ask.skipped 那一支）', () {
      final answers = askAnswerEntries(
        _answersJson([
          {'id': 'q1', 'selected': <String>[], 'custom': ''},
        ]),
      )!;
      expect(askAnsweredCount(answers), 0);
    });

    test('不合法批次整份放弃：selected 非数组 / 含非字符串 / id 非字符串', () {
      expect(askAnswerEntries(_answersJson([{'id': 'q1', 'selected': 'pnpm'}])), isNull);
      expect(askAnswerEntries(_answersJson([{'id': 'q1', 'selected': [1]}])), isNull);
      expect(askAnswerEntries(_answersJson([{'id': 1, 'selected': <String>[]}])), isNull);
      expect(askAnswerEntries('{"answers":"no"}'), isNull);
    });
  });

  group('askPairAnswers（:124-148）', () {
    test('按回显 id 配对，custom 追加在选中项之后', () {
      final items = askQuestionItems(_argsJson())!;
      final answers = askAnswerEntries(
        _answersJson([
          {'id': 'q2', 'selected': <String>[], 'custom': '暂时不跑'},
          {'id': 'q1', 'selected': ['pnpm']},
        ]),
      )!;
      final paired = askPairAnswers(items, answers)!;
      expect(paired.map((p) => p.question.id), ['q1', 'q2']);
      expect(paired[0].answers, ['pnpm']);
      expect(paired[1].answers, ['暂时不跑']);
    });

    test('条数不等 / id 重复：配对失败返回 null', () {
      final items = askQuestionItems(_argsJson())!;
      final short = askAnswerEntries(
        _answersJson([
          {'id': 'q1', 'selected': <String>[]},
        ]),
      )!;
      expect(askPairAnswers(items, short), isNull);
      final dup = askAnswerEntries(
        _answersJson([
          {'id': 'q1', 'selected': ['a']},
          {'id': 'q1', 'selected': ['b']},
        ]),
      )!;
      expect(askPairAnswers(items, dup), isNull);
    });
  });

  group('askAnsweredPresentation / 摘要（:158-186）', () {
    test('摘要计数按 answered / total', () {
      final answers = askAnswerEntries(
        _answersJson([
          {'id': 'q1', 'selected': ['pnpm']},
          {'id': 'q2', 'selected': <String>[]},
        ]),
      )!;
      expect(askAnsweredSummary(answers), '1/2 已回答');
    });

    test('配对成功时有转录卡，questions 为 null 时只有计数', () {
      final items = askQuestionItems(_argsJson());
      final answers = askAnswerEntries(
        _answersJson([
          {'id': 'q1', 'selected': ['pnpm']},
          {'id': 'q2', 'selected': <String>[], 'custom': '暂时不跑'},
        ]),
      )!;
      final p = askAnsweredPresentation(items, answers);
      expect(p.summary, '2/2 已回答');
      expect(p.transcript, isNotNull);
      expect(p.transcript!.answered, isTrue);
      expect(p.transcript!.skippedLabel, '未回答');
      final broken = askAnsweredPresentation(null, answers);
      expect(broken.summary, '2/2 已回答');
      expect(broken.transcript, isNull);
    });
  });
  group('askRowModel（ask-question-row.tsx:249-334）', () {
    test('ASK_CANCELLED：摘要「已取消」+ 未作答卡（结论句 cancelledDetail）', () {
      final m = askRowModel(
        argsJson: _argsJson(),
        resultText: null,
        running: false,
        failed: true,
        errorCode: 'ASK_CANCELLED',
      );
      expect(m.summary, '已取消');
      expect(m.verdict, AskRowVerdict.cancelled);
      expect(m.transcript!.answered, isFalse);
      expect(m.transcript!.verdict, '本轮已取消，未提交回答');
      expect(m.transcript!.unansweredQuestions!.length, 2);
      expect(m.reviewAvailable, isFalse);
    });

    test('ASK_ABORTED：摘要「已中断」+ interruptedDetail', () {
      final m = askRowModel(
        argsJson: _argsJson(),
        resultText: null,
        running: false,
        failed: true,
        errorCode: 'ASK_ABORTED',
      );
      expect(m.summary, '已中断');
      expect(m.verdict, AskRowVerdict.interrupted);
      expect(m.transcript!.verdict, '本轮已中断，未提交回答');
    });

    test('运行中：摘要「等待回答」、无卡', () {
      final m = askRowModel(
        argsJson: _argsJson(),
        resultText: null,
        running: true,
        failed: false,
        errorCode: null,
      );
      expect(m.summary, '等待回答');
      expect(m.transcript, isNull);
    });

    test('已作答：摘要计数 + 转录卡 + 「查看回答」可用', () {
      final result = _answersJson([
        {'id': 'q1', 'selected': ['pnpm']},
        {'id': 'q2', 'selected': <String>[], 'custom': '暂时不跑'},
      ]);
      final m = askRowModel(
        argsJson: _argsJson(),
        resultText: result,
        running: false,
        failed: false,
        errorCode: null,
      );
      expect(m.summary, '2/2 已回答');
      expect(m.verdict, AskRowVerdict.answered);
      expect(m.transcript!.answeredQuestions!.length, 2);
      expect(m.reviewAvailable, isTrue);
    });

    test('答案合法但问题表坏了：只留计数、不出卡、不给查看入口', () {
      final m = askRowModel(
        argsJson: 'not json',
        resultText: _answersJson([
          {'id': 'q1', 'selected': ['pnpm']},
        ]),
        running: false,
        failed: false,
        errorCode: null,
        fallbackSummary: '提问',
      );
      expect(m.summary, '1/1 已回答');
      expect(m.transcript, isNull);
      expect(m.reviewAvailable, isFalse);
    });

    test('结果不是答案批次：保留工具行自己的摘要', () {
      final m = askRowModel(
        argsJson: _argsJson(),
        resultText: 'some plain text',
        running: false,
        failed: false,
        errorCode: null,
        fallbackSummary: '提问',
      );
      expect(m.summary, '提问');
      expect(m.transcript, isNull);
    });
  });

  group('文案（ui-conversation/src/client/locales.ts:305-318）', () {
    test('逐字取值', () {
      expect(AskLocale.rowTitle, '提问');
      expect(AskLocale.answered(1, 3), '1/3 已回答');
      expect(AskLocale.skipped, '未回答');
      expect(AskLocale.review, '查看回答');
      expect(AskLocale.cancelled, '已取消');
      expect(AskLocale.interrupted, '已中断');
    });
  });
}