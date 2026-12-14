/// 输入法组合期回车守卫的行为证据（任务 task-63 / 审计 A5-ui 第 99 行）。
///
/// 原版依据 dsh-client-ui-conversation/src/client/input/editor/keymap.ts：
///   * :52-56   isComposingEvent = event.isComposing || event.keyCode === 229 || recentlyComposing()
///   * :180-197 compositionstart/compositionend 状态机，compositionend 后多守 10ms
///   * :265-269 组合态 Enter 只被消费：不提交、不换行、不 preventDefault
///
/// Flutter 侧用 TextEditingValue.isComposingRangeValid
/// （flutter/lib/src/services/text_input.dart:1095）对应 event.isComposing；
/// keyCode 229 在 Flutter 的 KeyEvent 上没有等价字段（理由见 chat_page.dart 类注释）。
library;

import 'package:dsh_flutter/ui/chat_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 拼音候选未上屏：composing 区间合法。
TextEditingValue _composing(String text) => TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
      composing: TextRange(start: 0, end: text.length),
    );

/// 候选已上屏：composing 闭合。
TextEditingValue _committed(String text) => TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );

void main() {
  final start = DateTime(2026, 1, 1, 12);

  test('组合中：判定为 composing，回车不提交', () {
    final guard = ComposerImeGuard();
    final value = _composing('nihao');
    guard.onValueChanged(value, now: start);
    expect(guard.isComposing(value, now: start), isTrue);
  });

  test('组合刚结束（0~9ms 内）：仍判定为 composing，挡住上屏那一下回车', () {
    final guard = ComposerImeGuard();
    guard.onValueChanged(_composing('nihao'), now: start);
    final committed = _committed('你好');
    guard.onValueChanged(committed, now: start);
    expect(guard.isComposing(committed, now: start), isTrue,
        reason: '原版 keymap.ts:192 的 10ms 宽限窗口');
    expect(
      guard.isComposing(committed, now: start.add(const Duration(milliseconds: 9))),
      isTrue,
    );
  });

  test('组合结束满 10ms 后：回车恢复为正常提交', () {
    final guard = ComposerImeGuard();
    guard.onValueChanged(_composing('ni'), now: start);
    final committed = _committed('你');
    guard.onValueChanged(committed, now: start);
    expect(
      guard.isComposing(committed, now: start.add(const Duration(milliseconds: 10))),
      isFalse,
    );
    expect(
      guard.isComposing(committed, now: start.add(const Duration(milliseconds: 500))),
      isFalse,
    );
  });

  test('从未组合过的普通输入：回车不受守卫影响', () {
    final guard = ComposerImeGuard();
    final typed = _committed('hello');
    guard.onValueChanged(typed, now: start);
    expect(guard.isComposing(typed, now: start), isFalse);
  });

  test('组合区间越界（isComposingRangeValid=false）：按未组合处理', () {
    // 只有 composing.isValid 但没落在文本内时 Flutter 判区间无效
    // （text_input.dart:1092-1096），原版 event.isComposing 此时同样为 false。
    final guard = ComposerImeGuard();
    final stale = TextEditingValue(
      text: 'ab',
      selection: const TextSelection.collapsed(offset: 2),
      composing: const TextRange(start: 0, end: 8),
    );
    guard.onValueChanged(stale, now: start);
    expect(stale.isComposingRangeValid, isFalse);
    expect(guard.isComposing(stale, now: start), isFalse);
  });

  // ---- 真实 Flutter 时序：TextField 的 onSubmitted 路径 ----
  //
  // EditableText.performAction → _finalizeEditing 会**先** clearComposing()
  // （flutter/lib/src/widgets/editable_text.dart:3983）再回调 onSubmitted
  // （同文件 :4006-4013）。所以回调里永远看不到 composing 区间，
  // 只有 controller 的监听先看到闭合、记下时刻，随后 10ms 窗口拦住这一下回车。
  // 时钟用注入的假时钟：widget test 里 await tester.pump() 的真实耗时不可控，
  // 会把 10ms 窗口糊掉。
  testWidgets('onSubmitted：组合刚结束的回车只上屏，过了宽限窗口才提交',
      (WidgetTester tester) async {
    final controller = TextEditingController();
    var now = DateTime(2026, 1, 1, 12);
    final guard = ComposerImeGuard(clock: () => now);
    final submitted = <String>[];
    var blocked = 0;
    // 与 chat_page.dart 的接线一致：listener 推进状态机，onSubmitted 里问守卫。
    controller.addListener(() => guard.onValueChanged(controller.value));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: TextField(
          controller: controller,
          maxLines: 14,
          textInputAction: TextInputAction.newline,
          keyboardType: TextInputType.multiline,
          onSubmitted: (String text) {
            if (guard.isComposing(controller.value)) {
              blocked++;
              return;
            }
            submitted.add(text);
          },
        ),
      ),
    ));
    await tester.tap(find.byType(TextField));
    await tester.pump();

    // 拼音候选还没上屏。
    tester.testTextInput.updateEditingValue(_composing('nihao'));
    await tester.pump();

    // 上屏：composing 闭合，输入法把这一下回车当 done 动作上报。
    now = now.add(const Duration(milliseconds: 5));
    tester.testTextInput.updateEditingValue(_committed('你好'));
    await tester.pump();
    now = now.add(const Duration(milliseconds: 1));
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(blocked, 1, reason: '组合刚结束 10ms 内的回车只能上屏，不能提交');
    expect(submitted, isEmpty);

    // 过了宽限窗口：同样的动作变成真正的提交。
    // 上一发 done 让 EditableText 失焦并关掉了输入连接，先重新聚焦。
    now = now.add(const Duration(milliseconds: 20));
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(submitted, hasLength(1));
    expect(submitted.single, '你好');
  });
}
