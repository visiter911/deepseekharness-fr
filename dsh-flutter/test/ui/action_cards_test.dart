/// 轮末操作卡片的行为证据：折叠算法、提案选择、整块判定、回退体的状态与失败分支、
/// 以及尺寸常量是否照抄原版 CSS。
///
/// 原版依据全部写在用例里：
///   * 实验包 packages/experimental/client-ui-action-cards/src/client/Card.tsx
///     与 Card.module.css、ProposeRow.tsx 与 ProposeRow.module.css
///   * 宿主 packages/experimental/action-cards/src/types.ts 与 projection.ts
///   * 原语 packages/client/ui-primitives/src/Button.module.css
///   * 实验包 tests/card.client.spec.tsx（同一组边界值的来源）
library;

import 'dart:async';

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/action_cards.dart';
import 'package:dsh_flutter/ui/chat_metrics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 卡片宿主：360 宽（移动端典型列宽），并下发宽度轴与字号轴。
Widget _host(Widget child) {
  final ChatMetrics metrics = ChatMetrics.forWidth(360);
  return MaterialApp(
    theme: buildDshTheme(Brightness.light),
    home: Scaffold(
      body: ChatMetricsScope(
        metrics: metrics,
        child: SizedBox(width: 360, child: child),
      ),
    ),
  );
}

ActionCardProposal _proposal({
  String callId = 'call-1',
  int turn = 3,
  String action = 'test_action',
  String title = 'Counter',
  String brief = '让任务计数一直可见。',
}) =>
    ActionCardProposal(
      callId: callId,
      turn: turn,
      action: action,
      title: title,
      brief: brief,
    );

/// 永不被调用的动作：只渲染卡片、不点按钮的用例用它。
Future<ActionCardResult?> _never(
  String callId,
  String verb,
  ActionCardFields? payload,
) async =>
    throw StateError('本用例不期望发生动作调用');

void main() {
  // ------------------------------------------------------------ 宽字素判据
  group('宽字素判据（原版 WIDE_GRAPHEME，Card.tsx:39）', () {
    test('汉字 / 假名 / 谚文 / CJK 标点 / 全角形式算两倍宽', () {
      expect(isWideGrapheme('计'), isTrue);
      expect(isWideGrapheme('あ'), isTrue);
      expect(isWideGrapheme('ア'), isTrue);
      expect(isWideGrapheme('한'), isTrue);
      expect(isWideGrapheme('、'), isTrue); // U+3001，在 U+3000-303F 内
      expect(isWideGrapheme('。'), isTrue);
      expect(isWideGrapheme('Ａ'), isTrue); // U+FF21，全角形式
      expect(isWideGrapheme('￦'), isTrue); // U+FFE6，半角全角形式
    });

    test('拉丁字母 / 数字 / 空格 / emoji 都算一倍宽', () {
      expect(isWideGrapheme('a'), isFalse);
      expect(isWideGrapheme('Z'), isFalse);
      expect(isWideGrapheme('1'), isFalse);
      expect(isWideGrapheme(' '), isFalse);
      expect(isWideGrapheme('!'), isFalse);
      expect(isWideGrapheme('\u{1F600}'), isFalse);
    });
  });

  // ------------------------------------------------------------ 折叠算法
  group('折叠算法（原版 Card.tsx:52-61）', () {
    test('预算内不折叠：返回 null，原文一字不改', () {
      // 260 个拉丁字母恰好用满预算（累加到 260 不算超过），所以不折。
      expect(foldedPreview('a' * kActionCardFoldWidth), isNull);
      const String shortText = '让任务计数一直可见。\n\n跨对话保留。\n删除后可验证。';
      expect(foldedPreview(shortText), isNull);
    });

    test('超一个拉丁字母就折在超出的那个字素之前', () {
      expect(
        foldedPreview('a' * (kActionCardFoldWidth + 1)),
        '${'a' * kActionCardFoldWidth}\u2026',
      );
    });

    test('宽字素按 2 宽计数：130 个汉字刚好用满 260，131 个就折', () {
      expect(foldedPreview('计' * 130), isNull);
      expect(foldedPreview('计' * 131), '${'计' * 130}\u2026');
    });

    test('混合字宽边界：129 汉字 + 1 个 emoji（字素 1 宽）= 259，再加空格 260', () {
      // 与实验包 tests/card.client.spec.tsx:136-142 同一组边界：
      // 129 个宽字素 = 258，emoji 整个算一个字素 +1，空格 +1 刚好 260；
      // 下一个字素越界，折在它之前，尾部空白被 trimRight 掉。
      final String prefix = '${'计' * 129}\u{1F469}\u{1F3FD}\u{200D}\u{1F4BB}';
      expect(foldedPreview('$prefix\n\n保留完整方案，点击创建后交给 Creator。'),
          '$prefix\u2026');
      // 同一前缀单独成串也在预算内，不折叠。
      expect(foldedPreview('$prefix '), isNull);
    });

    test('连续空白先压成单空格再参与宽算，折叠前缀不带尾随空白', () {
      // 100 个 a + 100 个换行 + 161 个 a：压缩后 361 个字符，必然折叠。
      final String folded =
          foldedPreview('${'a' * 100}${'\n' * 100}${'a' * 161}')!;
      expect(folded, isNot(contains('\n')));
      expect(folded, endsWith('\u2026'));
      final String head = folded.substring(0, folded.length - 1);
      expect(head, isNot(endsWith(' ')));
      expect(head.length, kActionCardFoldWidth);
    });

    test('预算可自定义（含 0）：非空文本一律折，空文本不折', () {
      expect(foldedPreview('ab', foldWidth: 1), 'a\u2026');
      expect(foldedPreview('ab', foldWidth: 0), '\u2026');
      expect(foldedPreview('', foldWidth: 0), isNull);
    });
  });

  // ------------------------------------------------------------ 提案选择
  group('提案选择（原版 Card.tsx:69-80）', () {
    test('只取本轮；同轮多张取 call id 最小的那张', () {
      final ActionCardView view = ActionCardView(
        proposals: <String, ActionCardProposal>{
          'b': _proposal(callId: 'b', turn: 3),
          'a': _proposal(callId: 'a', turn: 3),
          'earlier': _proposal(callId: 'earlier', turn: 2),
          'z': _proposal(callId: 'z', turn: 3),
        },
      );
      expect(proposalOf(view, 3)!.callId, 'a');
      expect(proposalOf(view, 2)!.callId, 'earlier');
      expect(proposalOf(view, 9), isNull);
      expect(proposalOf(null, 3), isNull);
      expect(proposalOf(const ActionCardView(), 3), isNull);
    });

    test('决定按 call id 精确匹配，没有决定返回 null', () {
      final ActionCardView view = ActionCardView(
        decisions: <String, ActionCardDecision>{
          'a': const ActionCardDecision(
            callId: 'a',
            action: 'test_action',
            phase: 'dismissed',
          ),
        },
      );
      expect(decisionOf(view, 'a')!.phase, 'dismissed');
      expect(decisionOf(view, 'toString'), isNull);
      expect(decisionOf(null, 'a'), isNull);
    });
  });

  // ------------------------------------------------------------ 整块判定
  group('轮末整块判定（原版 Card.tsx:87-92 三条件同时成立）', () {
    final ActionCardView view = ActionCardView(
      proposals: <String, ActionCardProposal>{'call-1': _proposal(turn: 3)},
    );

    test('轮次未结束 / 不以正文收尾 / 无投影 / 轮次不符，任一缺失都不画', () {
      expect(
        tailProposal(view: view, turn: 3, turnEnded: false, turnTailClosing: true),
        isNull,
      );
      expect(
        tailProposal(view: view, turn: 3, turnEnded: true, turnTailClosing: false),
        isNull,
      );
      // 本内核没有 actionCards 投影：常态就是 view == null。
      expect(
        tailProposal(view: null, turn: 3, turnEnded: true, turnTailClosing: true),
        isNull,
      );
      expect(
        tailProposal(view: view, turn: 4, turnEnded: true, turnTailClosing: true),
        isNull,
      );
    });

    test('三条件都成立才给出那张卡', () {
      expect(
        tailProposal(view: view, turn: 3, turnEnded: true, turnTailClosing: true)!
            .callId,
        'call-1',
      );
    });
  });

  // ------------------------------------------------------------ 过程行状态
  group('过程行状态（原版 ProposeRow.tsx:13-18）', () {
    test('五个分支逐条对应，interrupted 优先于 isError', () {
      expect(
        proposeRowState(phase: 'preparing', isError: false),
        ProposeRowState.preparing,
      );
      expect(
        proposeRowState(phase: 'start', isError: false),
        ProposeRowState.running,
      );
      expect(
        proposeRowState(phase: 'result', isError: false),
        ProposeRowState.ok,
      );
      expect(
        proposeRowState(phase: 'result', isError: true),
        ProposeRowState.error,
      );
      expect(
        proposeRowState(phase: 'result', errorCode: 'interrupted', isError: true),
        ProposeRowState.stopped,
      );
    });
  });

  // ------------------------------------------------------------ 挂载点
  group('轮末挂载点（ActionCardTail）', () {
    testWidgets('投影为空时整块不占位（本内核常态）', (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        ActionCardTail(
          view: null,
          turn: 3,
          turnEnded: true,
          turnTailClosing: true,
          act: _never,
        ),
      ));
      await tester.pump();
      expect(find.byType(ActionCard), findsNothing);
      expect(find.text('Counter'), findsNothing);
      expect(find.text(ActionCardTexts.zh.dismiss), findsNothing);
    });

    testWidgets('轮次未结束时不画（原版流式期间不发布 turn-tail）',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        ActionCardTail(
          view: ActionCardView(
            proposals: <String, ActionCardProposal>{'call-1': _proposal()},
          ),
          turn: 3,
          turnEnded: false,
          turnTailClosing: true,
          act: _never,
        ),
      ));
      await tester.pump();
      expect(find.byType(ActionCard), findsNothing);
    });

    testWidgets('三条件成立时画出卡片：标题 16px、简介 13px、内边距 12/20/20',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(
        ActionCardTail(
          view: ActionCardView(
            proposals: <String, ActionCardProposal>{'call-1': _proposal()},
          ),
          turn: 3,
          turnEnded: true,
          turnTailClosing: true,
          act: _never,
        ),
      ));
      await tester.pump();
      expect(find.byType(ActionCard), findsOneWidget);
      expect(find.text('Counter'), findsOneWidget);
      expect(find.text('让任务计数一直可见。'), findsOneWidget);
      expect(find.text(ActionCardTexts.zh.dismiss), findsOneWidget);

      final Text title = tester.widget<Text>(find.text('Counter'));
      // .title：font-size 16px；font-weight 500；line-height 1.5（Card.module.css:3）
      expect(title.style!.fontSize, 16);
      expect(title.style!.fontWeight, FontWeight.w500);
      expect(title.style!.height, 1.5);

      final Text brief = tester.widget<Text>(find.text('让任务计数一直可见。'));
      // .text：font-size 13px；line-height 1.7；label-secondary（Card.module.css:4）
      expect(brief.style!.fontSize, 13);
      expect(brief.style!.height, 1.7);

      // .body：padding 12px 20px 20px（Card.module.css:2）
      final Padding body = tester.widget<Padding>(
        find.ancestor(of: find.text('Counter'), matching: find.byType(Padding)).first,
      );
      expect(body.padding, const EdgeInsets.fromLTRB(20, 12, 20, 20));

      // .card：margin 16px 0；0.5px border-l2；radius-lg 16（Card.module.css:1）
      final Container card = tester.widget<Container>(
        find.ancestor(of: find.text('Counter'), matching: find.byType(Container)).last,
      );
      expect(card.margin, const EdgeInsets.symmetric(vertical: 16));
      final BoxDecoration deco = card.decoration! as BoxDecoration;
      expect(deco.borderRadius, BorderRadius.circular(DshRadius.lg));
      expect((deco.border! as Border).top.width, 0.5);
    });
  });

  // ------------------------------------------------------------ 回退体
  group('回退体（原版 Card.tsx:121-149）', () {
    testWidgets('未决卡片给「暂不需要」；在途时按钮禁用；settled 后无提示',
        (WidgetTester tester) async {
      final Completer<ActionCardResult?> pending = Completer<ActionCardResult?>();
      final List<List<Object?>> calls = <List<Object?>>[];
      await tester.pumpWidget(_host(ActionCard(
        proposal: _proposal(),
        act: (String callId, String verb, ActionCardFields? payload) {
          calls.add(<Object?>[callId, verb, payload]);
          return pending.future;
        },
      )));
      await tester.pump();

      expect(find.text(ActionCardTexts.zh.dismiss), findsOneWidget);
      await tester.tap(find.text(ActionCardTexts.zh.dismiss));
      await tester.pump();

      // 动作绑在本卡的 call id 上、verb 是 dismiss、无 payload（Card.tsx:104/134）。
      expect(calls, hasLength(1));
      expect(calls.single[0], 'call-1');
      expect(calls.single[1], 'dismiss');
      expect(calls.single[2], isNull);

      // 在途时按钮禁用：再点一次不发第二次动作（Card.tsx:147 的 disabled）。
      await tester.tap(find.text(ActionCardTexts.zh.dismiss));
      await tester.pump();
      expect(calls, hasLength(1));
      // 禁用态视觉上也压到 0.4（Button.module.css:18-21）。
      final Opacity faded = tester.widget<Opacity>(
        find.ancestor(
          of: find.text(ActionCardTexts.zh.dismiss),
          matching: find.byType(Opacity),
        ).first,
      );
      expect(faded.opacity, 0.4);

      pending.complete(const ActionCardResult(ActionCardResultStatus.settled));
      await tester.pump();
      await tester.pump();
      // settled 不是失败：不出现提示行。
      expect(find.text(ActionCardTexts.zh.transport), findsNothing);
      expect(find.text(ActionCardTexts.zh.unavailable), findsNothing);
    });

    testWidgets('拒绝 / 回执丢失 / 异常 / unconfirmed 分成两种文案（Card.tsx:135-139）',
        (WidgetTester tester) async {
      final List<Future<ActionCardResult?> Function()> replies =
          <Future<ActionCardResult?> Function()>[
        () async => const ActionCardResult(ActionCardResultStatus.refused, reason: 'unknown'),
        () async => null,
        () async => throw StateError('disconnected'),
        () async => const ActionCardResult(ActionCardResultStatus.unconfirmed, reason: 'closing'),
      ];
      int index = 0;
      await tester.pumpWidget(_host(ActionCard(
        proposal: _proposal(),
        act: (String callId, String verb, ActionCardFields? payload) =>
            replies[index++](),
      )));
      await tester.pump();

      final List<String> expected = <String>[
        ActionCardTexts.zh.unavailable, // refused
        ActionCardTexts.zh.transport, // 回执丢失
        ActionCardTexts.zh.transport, // 抛异常
        ActionCardTexts.zh.unavailable, // unconfirmed
      ];
      for (final String text in expected) {
        await tester.tap(find.text(ActionCardTexts.zh.dismiss));
        await tester.pump();
        await tester.pump();
        expect(find.text(text), findsOneWidget);
      }
    });

    testWidgets('已决卡片：dismissed 显示状态行且不再给按钮',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(ActionCard(
        proposal: _proposal(),
        decision: const ActionCardDecision(
          callId: 'call-1',
          action: 'test_action',
          phase: 'dismissed',
        ),
        act: _never,
      )));
      await tester.pump();
      expect(find.text(ActionCardTexts.zh.dismissed), findsOneWidget);
      expect(find.text(ActionCardTexts.zh.dismiss), findsNothing);
    });

    testWidgets('replaced 与未知阶段：只有 replaced 有文案，两者都不给按钮',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(ActionCard(
        proposal: _proposal(),
        decision: const ActionCardDecision(
          callId: 'call-1',
          action: 'test_action',
          phase: 'replaced',
        ),
        act: _never,
      )));
      await tester.pump();
      expect(find.text(ActionCardTexts.zh.replaced), findsOneWidget);
      expect(find.text(ActionCardTexts.zh.dismiss), findsNothing);

      // 其它 kind 阶段（如 finished）只留摘要，不出现任何状态行（Card.tsx:129）。
      await tester.pumpWidget(_host(ActionCard(
        proposal: _proposal(),
        decision: const ActionCardDecision(
          callId: 'call-1',
          action: 'test_action',
          phase: 'finished',
        ),
        act: _never,
      )));
      await tester.pump();
      expect(find.text(ActionCardTexts.zh.dismissed), findsNothing);
      expect(find.text(ActionCardTexts.zh.replaced), findsNothing);
      expect(find.text(ActionCardTexts.zh.dismiss), findsNothing);
    });
  });

  // ------------------------------------------------------------ 折叠组件
  group('折叠组件（原版 Card.tsx:49-67）', () {
    testWidgets('未超预算：不出现展开按钮，正文原样', (WidgetTester tester) async {
      const String shortText =
          'Keep my task count visible.\n\nPersist across conversations.';
      await tester.pumpWidget(_host(const FoldedText(
        text: shortText,
        expandLabel: '展开',
        collapseLabel: '收起',
      )));
      await tester.pump();
      expect(find.text('展开'), findsNothing);
      expect(find.text(shortText), findsOneWidget);
    });

    testWidgets('超预算：折叠 → 展开 → 收起，三次文本各不相同',
        (WidgetTester tester) async {
      final String prefix =
          '${'计' * 129}\u{1F469}\u{1F3FD}\u{200D}\u{1F4BB}';
      final String long = '$prefix\n\n保留完整方案，点击创建后交给 Creator。';
      await tester.pumpWidget(_host(FoldedText(
        text: long,
        expandLabel: ActionCardTexts.zh.expandBrief,
        collapseLabel: ActionCardTexts.zh.collapseBrief,
      )));
      await tester.pump();

      // 折叠态：前缀 + 省略号，按钮文案是「展开」。
      expect(find.text('$prefix\u2026'), findsOneWidget);
      expect(find.text(ActionCardTexts.zh.expandBrief), findsOneWidget);
      expect(find.text(long), findsNothing);

      await tester.tap(find.text(ActionCardTexts.zh.expandBrief));
      await tester.pump();
      // 展开态：渲染原文（未压缩、未截断），按钮换「收起」。
      expect(find.text(long), findsOneWidget);
      expect(find.text(ActionCardTexts.zh.collapseBrief), findsOneWidget);
      expect(find.text('$prefix\u2026'), findsNothing);

      await tester.tap(find.text(ActionCardTexts.zh.collapseBrief));
      await tester.pump();
      expect(find.text('$prefix\u2026'), findsOneWidget);
      expect(find.text(ActionCardTexts.zh.expandBrief), findsOneWidget);
    });
  });

  // ------------------------------------------------------------ 过程行
  group('propose_action 过程行（原版 ProposeRow.tsx）', () {
    testWidgets('成功调用不可展开：没有失败原因就点不开',
        (WidgetTester tester) async {
      await tester.pumpWidget(_host(const ProposeActionRow(
        phase: 'result',
        title: 'Counter',
        texts: ActionCardTexts.zh,
      )));
      await tester.pump();
      expect(find.text(ActionCardTexts.zh.rowTitle), findsOneWidget);
      expect(find.text(ActionCardTexts.zh.rowOk), findsOneWidget);
      expect(find.text('Counter'), findsOneWidget);
      await tester.tap(find.text(ActionCardTexts.zh.rowTitle));
      await tester.pump();
      expect(find.text(ActionCardTexts.zh.rowInspect), findsNothing);
    });

    testWidgets('被拒绝的调用可展开，露出原因与「查看调用」',
        (WidgetTester tester) async {
      bool inspected = false;
      const String reason = 'Load skill demo first, then call propose_action.';
      await tester.pumpWidget(_host(ProposeActionRow(
        phase: 'result',
        title: 'Counter',
        isError: true,
        reason: reason,
        onInspect: () => inspected = true,
        texts: ActionCardTexts.zh,
      )));
      await tester.pump();
      // 失败态文案是「未显示」（ProposeRow.tsx:38 的 t('row.error')）。
      expect(find.text(ActionCardTexts.zh.rowError), findsOneWidget);
      expect(find.text(ActionCardTexts.zh.rowInspect), findsNothing);

      await tester.tap(find.text(ActionCardTexts.zh.rowTitle));
      await tester.pump();
      expect(find.text(reason), findsOneWidget);
      expect(find.text(ActionCardTexts.zh.rowInspect), findsOneWidget);

      await tester.tap(find.text(ActionCardTexts.zh.rowInspect));
      await tester.pump();
      expect(inspected, isTrue);
    });

    testWidgets('五个状态各自的摘要文案', (WidgetTester tester) async {
      Future<void> pumpState(String phase, {bool error = false, String? code}) async {
        await tester.pumpWidget(_host(ProposeActionRow(
          phase: phase,
          title: 'Counter',
          isError: error,
          errorCode: code,
          texts: ActionCardTexts.zh,
        )));
        await tester.pump();
      }

      await pumpState('preparing');
      expect(find.text(ActionCardTexts.zh.rowPreparing), findsOneWidget);
      await pumpState('start');
      expect(find.text(ActionCardTexts.zh.rowRunning), findsOneWidget);
      await pumpState('result');
      expect(find.text(ActionCardTexts.zh.rowOk), findsOneWidget);
      await pumpState('result', error: true);
      expect(find.text(ActionCardTexts.zh.rowError), findsOneWidget);
      await pumpState('result', error: true, code: 'interrupted');
      expect(find.text(ActionCardTexts.zh.rowStopped), findsOneWidget);
    });
  });
}
