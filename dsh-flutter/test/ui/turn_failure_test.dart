/// turn_failure.dart 的行为证据（F9：轮末失败态分类 + 重试过程展示）。
///
/// 每条用例先钉原版依据，再钉本实现的行为：
/// * 五类失败 — `dsh-client-ui-chat/src/client/chat/MessageItem.tsx:56-60 failureMessage()`；
/// * 失败行判定 — `conversation-nodes/turn-error.ts:36-51 endFailure()`；
/// * 文案清洗 — `conversation-nodes/event-projection.ts:149-160 displayFailure()`；
/// * 行布局 — `chat/MessageItem.module.css:268-306`；
/// * 重试五态 — `MessageItem.tsx:99-106` 的 label 链式选择 +
///   `locale.ts:187-197` 的五条 `message.retry.*` 文案；
/// * 重试链折叠 — `conversation-nodes/retry.ts`（建链 / started / cancelled）；
/// * 词条 — `dsh-client-ui-chat/src/client/locale.ts` 的 zh 字典。
library;

import 'package:dsh_flutter/dsh/theme.dart';
import 'package:dsh_flutter/ui/chat_metrics.dart';
import 'package:dsh_flutter/ui/turn_failure.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

// ---- 原版文案常量：一律逐字抄 locale.ts，测试里自己写一遍是为了
// ---- 一旦有人改实现里的字，这里立刻红（而不是从实现 import 过来当同义反复）。
const String kRetryActive = '正在重试模型请求';
const String kRetryCancelled = '模型请求重试已取消';
const String kRetryStarted = '已重试模型请求';
const String kRetryScheduled = '等待重试模型请求';
const String kRetryDelayLabel = '重试延迟：';
const String kRetryFailureLabel = '失败原因：';
const String kTaskStopped = '任务已停止';
const String kTurnError = '本轮运行失败';
const String kMaxTokens = '已达到输出 token 上限';
const String kMaxTokensHint =
    '回答被截断，已有输出保留在对话中。发送“继续”可让模型接着输出。';
const String kAuth = 'API 密钥无效';
const String kQuota = '当前请求的额度已用尽';
const String kSignedOut = '任务已因退出 DeepSeek 登录而停止。';
const String kSignInRequired = '请先登录 DeepSeek，并确认请求地址支持账号认证。';
const String kInterrupted =
    'DSH 进程在本轮完成前退出（例如被强制结束、崩溃或关闭超时），重新启动后本轮已中止。'
    '未完成的工具调用结果未知。';

/// 挂一个 `TurnFailureView`（宽 320 = 实机逻辑宽）。
Widget hostNotice(TurnNotice notice, {Brightness brightness = Brightness.light,
        FontScale fonts = FontScale.defaults}) {
  final ChatMetrics m = ChatMetrics.forWidth(320, fonts: fonts);
  return MaterialApp(
    theme: buildDshTheme(brightness),
    home: Scaffold(
      body: ChatMetricsScope(
        metrics: m,
        child: SizedBox(
          width: 320,
          child: Align(
            alignment: Alignment.topLeft,
            child: TurnFailureView(notice: notice),
          ),
        ),
      ),
    ),
  );
}

/// 挂一个 `RetryTrace`；[clock] 缺省给一个固定时钟，倒计时可预测。
Widget hostRetry(RetryAttempt attempt,
    {DateTime Function()? clock,
    Brightness brightness = Brightness.light,
    bool inFlight = false,
    bool failed = false}) {
  return MaterialApp(
    theme: buildDshTheme(brightness),
    home: Scaffold(
      body: ChatMetricsScope(
        metrics: ChatMetrics.forWidth(320),
        child: SizedBox(
          width: 320,
          child: Align(
            alignment: Alignment.topLeft,
            child: RetryTrace(
              attempt: attempt,
              clock: clock,
              inFlight: inFlight,
              failed: failed,
            ),
          ),
        ),
      ),
    ),
  );
}

/// 在 RichText 里递归找到文本含 [needle] 的叶子 TextSpan（拿到它自己的 style）。
///
/// `Text.rich` 会在最外层再包一层带默认样式的 TextSpan（Text widget 的
/// effectiveTextStyle），所以不能按下标取 children。
TextSpan leafSpanOf(RichText rich, String needle) {
  TextSpan? found;
  void walk(InlineSpan span) {
    if (found != null) return;
    if (span is! TextSpan) return;
    final List<InlineSpan>? children = span.children;
    if (children == null || children.isEmpty) {
      if ((span.text ?? '').contains(needle)) found = span;
      return;
    }
    for (final InlineSpan child in children) {
      walk(child);
    }
  }

  walk(rich.text);
  expect(found, isNotNull, reason: '没找到承载 "$needle" 的叶子 span');
  return found!;
}

/// 一条 `llm/retry` 的 data（形状照 `dsh-core-cpp/src/core/engine.cc:7358-7369`）。
Map<String, dynamic> retryData({
  int retry = 1,
  String mode = 'normal',
  int maxRetries = 5,
  int delayMs = 2000,
  String failureMessage = 'server exploded',
  String failureCode = 'SERVER',
}) =>
    <String, dynamic>{
      'retryId': 'rid-1',
      'turn': 3,
      'step': 1,
      'provider': 'deepseek',
      'mode': mode,
      if (mode == 'normal') 'maxRetries': maxRetries,
      if (mode != 'normal') 'maxRetries': null,
      'policyKey': 'normal/5',
      'retry': retry,
      'delayMs': delayMs,
      'failure': <String, dynamic>{
        'message': failureMessage,
        'code': failureCode,
      },
    };

void main() {
  // ==========================================================================
  // 1) 五类失败态 × 每类至少 2 例（正例 + 邻例，钉住「不串档」）
  // ==========================================================================
  group('1) 五类失败态：code → 本地化文案（MessageItem.tsx:56-60）', () {
    test('accountSignedOut：ACCOUNT_SIGNED_OUT → 「任务已因退出 DeepSeek 登录而停止。」', () {
      final DisplayFailure d = displayFailure(<String, dynamic>{
        'code': 'ACCOUNT_SIGNED_OUT',
        'message': 'Stopped because you signed out of DeepSeek.',
      });
      expect(d.code, 'ACCOUNT_SIGNED_OUT');
      final TurnNotice n = TurnNotice.failure(message: d.message, code: d.code);
      expect(n.failureClass, TurnFailureClass.accountSignedOut);
      expect(n.body, kSignedOut);
      // 标题：被停止不是故障（:140 的 code 判据）。
      expect(n.title, kTaskStopped);
      // 行尾 code 小字展示（:143 只排除 INTERRUPTED）。
      expect(n.showsCode, isTrue);
    });

    test('accountSignedOut 邻例：用户取消（无 code）不该误判成 signed-out', () {
      // 原版 aborted 只有 hook+deepseek-account/signed-out 才出失败行（:41-44）。
      expect(turnNoticeFromEnd(<String, dynamic>{
        'kind': 'aborted',
        'reason': <String, dynamic>{'kind': 'user'},
      }), isNull);
      expect(classifyFailureCode(null), isNull);
      expect(classifyFailureCode('ABORTED'), isNull, reason: 'ABORTED 不在五类表里');
    });

    test('interrupted：INTERRUPTED → 「DSH 进程在本轮完成前退出…」且不画 code 小字', () {
      final TurnNotice n = TurnNotice.failure(
        message: 'The DSH process exited before this turn finished.',
        code: 'INTERRUPTED',
      );
      expect(n.failureClass, TurnFailureClass.interrupted);
      expect(n.body, kInterrupted);
      // :140 —— INTERRUPTED 用「任务已停止」。
      expect(n.title, kTaskStopped);
      // :143 —— INTERRUPTED 是 Client 侧合成码，原版刻意不展示。
      expect(n.showsCode, isFalse);
    });

    test('interrupted 邻例：同样是「任务已停止」标题，但 code 小字是否展示不同', () {
      final TurnNotice signedOut = TurnNotice.failure(
          message: 'x', code: 'ACCOUNT_SIGNED_OUT');
      final TurnNotice interrupted = TurnNotice.failure(
          message: 'x', code: 'INTERRUPTED');
      expect(signedOut.title, interrupted.title);
      expect(signedOut.showsCode, isTrue);
      expect(interrupted.showsCode, isFalse);
    });

    test('auth：AUTH 的 message 被清空，正文改用「API 密钥无效」', () {
      // event-projection.ts:155：AUTH 的 message 一律清空，防止凭据回显。
      final DisplayFailure d = displayFailure(<String, dynamic>{
        'code': 'AUTH',
        'message': 'invalid key sk-abcdefg',
      });
      expect(d.message, isEmpty);
      expect(d.code, 'AUTH');
      final TurnNotice n = TurnNotice.failure(message: d.message, code: d.code);
      expect(n.failureClass, TurnFailureClass.auth);
      expect(n.body, kAuth);
      expect(n.title, kTurnError);
    });

    test('auth 邻例：非 AUTH 的 message 原样保留（不清空）', () {
      const DisplayFailure d = DisplayFailure(
          message: 'rate limited, try later', code: 'RATE_LIMIT');
      expect(d.message, 'rate limited, try later');
      expect(d.message, isNotEmpty);
    });

    test('quota：QUOTA 与 ACCOUNT_QUOTA 是同一档（:59 一行判两个 code）', () {
      for (final String code in <String>['QUOTA', 'ACCOUNT_QUOTA']) {
        final TurnNotice n = TurnNotice.failure(message: 'quota msg', code: code);
        expect(n.failureClass, TurnFailureClass.quota, reason: code);
        expect(n.body, kQuota, reason: code);
        expect(n.title, kTurnError, reason: code);
      }
    });

    test('quota 邻例：别的额度相关码不落进 quota 档', () {
      for (final String code in <String>[
        'ACCOUNT_TOKEN_INVALID',
        'MISSING_CREDENTIAL',
        'INVALID_CREDENTIAL',
      ]) {
        expect(classifyFailureCode(code), isNull, reason: code);
      }
    });

    test('accountSignInRequired：ACCOUNT_SIGN_IN_REQUIRED → 请先登录 DeepSeek…', () {
      final TurnNotice n = TurnNotice.failure(
        message: 'Sign in to DeepSeek to use the account provider.',
        code: 'ACCOUNT_SIGN_IN_REQUIRED',
      );
      expect(n.failureClass, TurnFailureClass.accountSignInRequired);
      expect(n.body, kSignInRequired);
      expect(n.title, kTurnError, reason: '只有 SIGNED_OUT / INTERRUPTED 才用「任务已停止」');
      expect(n.showsCode, isTrue);
    });

    test('accountSignInRequired 邻例：它不等于 accountSignedOut（两档文案不串）', () {
      expect(classifyFailureCode('ACCOUNT_SIGN_IN_REQUIRED'),
          isNot(TurnFailureClass.accountSignedOut));
      expect(kSignInRequired, isNot(kSignedOut));
    });
  });

  // ==========================================================================
  // 2) turn/end.reason 的判定：有行 / 无行（turn-error.ts:36-51）
  // ==========================================================================
  group('2) reason → 有没有提示行（turn-error.ts:36-51）', () {
    test('error → 出失败行，message/code 走 displayFailure', () {
      final TurnNotice? n = turnNoticeFromEnd(<String, dynamic>{
        'kind': 'error',
        'message': 'server exploded',
        'error': <String, dynamic>{
          'message': 'server exploded',
          'code': 'SERVER',
        },
      });
      expect(n, isNotNull);
      expect(n!.kind, TurnNoticeKind.failure);
      expect(n.code, 'SERVER');
      expect(n.body, 'server exploded', reason: '不是五类 → 原样 message（:60）');
      expect(n.title, kTurnError);
    });

    test('error 但 error 字段缺失 → 整行不画（原版 return reason.error = undefined）', () {
      expect(
        turnNoticeFromEnd(<String, dynamic>{'kind': 'error', 'message': 'boom'}),
        isNull,
      );
      // error 字段存在但不是对象（形状坏掉）同样不画。
      expect(
        turnNoticeFromEnd(<String, dynamic>{'kind': 'error', 'error': 'boom'}),
        isNull,
      );
    });

    test('cancelled（内核的 aborted）→ 用户取消不出失败行', () {
      expect(
        turnNoticeFromEnd(<String, dynamic>{
          'kind': 'cancelled',
          'reason': <String, dynamic>{'kind': 'user'},
        }),
        isNull,
      );
    });

    test('cancelled + hook signed-out → 出 ACCOUNT_SIGNED_OUT 行（:42-44）', () {
      final TurnNotice? n = turnNoticeFromEnd(<String, dynamic>{
        'kind': 'cancelled',
        'reason': <String, dynamic>{
          'kind': 'hook',
          'reason': 'deepseek-account/signed-out',
        },
      });
      expect(n, isNotNull);
      expect(n!.code, 'ACCOUNT_SIGNED_OUT');
      expect(n.title, kTaskStopped);
      expect(n.body, kSignedOut);
    });

    test('cancelled + hook 其它原因 → 不出行（只有 signed-out 那一条才出）', () {
      expect(
        turnNoticeFromEnd(<String, dynamic>{
          'kind': 'cancelled',
          'reason': <String, dynamic>{'kind': 'hook', 'reason': 'other-hook'},
        }),
        isNull,
      );
    });

    test('interrupted → 恒出 INTERRUPTED 行（:45-46）', () {
      final TurnNotice? n = turnNoticeFromEnd(<String, dynamic>{'kind': 'interrupted'});
      expect(n, isNotNull);
      expect(n!.code, 'INTERRUPTED');
      expect(n.body, kInterrupted);
      expect(n.showsCode, isFalse);
    });

    test('max-tokens → 出提示行且不是失败行（turn-max-tokens.ts:41-44）', () {
      final TurnNotice? n = turnNoticeFromEnd(<String, dynamic>{'kind': 'max-tokens'});
      expect(n, isNotNull);
      expect(n!.kind, TurnNoticeKind.maxTokens);
      expect(n.title, kMaxTokens);
      expect(n.body, kMaxTokensHint);
      expect(n.showsCode, isFalse, reason: 'max-tokens 行没有 code 小字');
    });

    test('completed / blocked / forked → 不出行（:47-49 的 default）', () {
      for (final String kind in <String>['completed', 'blocked', 'forked', '']) {
        expect(turnNoticeFromEnd(<String, dynamic>{'kind': kind}), isNull,
            reason: kind);
      }
      expect(turnNoticeFromEnd(const <String, dynamic>{}), isNull);
    });
  });

  // ==========================================================================
  // 3) 字段缺失的兜底方向（原版：error 缺字段 = 不画；非 error = 不画）
  // ==========================================================================
  group('3) 字段缺失时的兜底方向', () {
    test('displayFailure 收到非对象 → 退回 String(failure)，不是 interrupted 兜底', () {
      // 原版 :150 `if (failure === null || typeof failure !== 'object') return { message: String(failure) }`
      expect(displayFailure(null).message, 'null');
      expect(displayFailure('boom').message, 'boom');
      expect(displayFailure(null).code, isNull);
    });

    test('displayFailure 的 message 不是字符串 → JSON 序列化（:158）', () {
      final DisplayFailure d = displayFailure(<String, dynamic>{
        'code': 'SERVER',
        'message': <String, dynamic>{'detail': 'x'},
      });
      // 原版 :158 序列化的是**整个 failure**（不是 message 字段本身）。
      expect(d.message, '{"code":"SERVER","message":{"detail":"x"}}');
      expect(d.code, 'SERVER');
    });

    test('五类之外的 code + 空 message：正文就是空串，不编造文案', () {
      final TurnNotice n = TurnNotice.failure(message: '', code: 'UNKNOWN');
      expect(n.failureClass, isNull);
      expect(n.body, isEmpty, reason: '原版 :60 的 : message —— 不替 provider 编句子');
      expect(n.showsCode, isTrue, reason: 'UNKNOWN 不是 INTERRUPTED，仍展示 code');
    });
  });

  // ==========================================================================
  // 4) TurnFailureView 的渲染（.turnErrorRow 的尺寸与配色）
  // ==========================================================================
  group('4) TurnFailureView 渲染', () {
    testWidgets('error 类：标题红、正文次级、行高 20 + 行内 padding 2', (WidgetTester tester) async {
      await tester.pumpWidget(hostNotice(
        const TurnNotice.failure(message: 'server exploded', code: 'SERVER'),
      ));
      expect(find.textContaining(kTurnError), findsOneWidget);
      expect(find.textContaining('server exploded'), findsOneWidget);
      // 行尾 code 小字。
      expect(find.text('SERVER'), findsOneWidget);

      final RichText rich = tester.widget<RichText>(
        find.byWidgetPredicate((Widget w) =>
            w is RichText && w.text.toPlainText().contains(kTurnError)),
      );
      final TextSpan titleSpan = leafSpanOf(rich, kTurnError);
      final TextSpan bodySpan = leafSpanOf(rich, 'server exploded');
      // `.turnErrorTitle { color: state-error-primary; font-weight: 600 }`
      expect(titleSpan.style!.color, const Color(0xFFEC1313));
      expect(titleSpan.style!.fontWeight, FontWeight.w600);
      // 次级轴：13px / calc(20px + secondary-delta)。
      expect(titleSpan.style!.fontSize, 13);
      expect(titleSpan.style!.height! * 13, closeTo(20, 1e-9));
      // `.turnErrorMessage { color: label-secondary }`
      expect(bodySpan.style!.color, DshPalette.byBrightness(Brightness.light).labelSecondary);
      expect(bodySpan.style!.fontWeight, FontWeight.w400);
    });

    testWidgets('max-tokens 类：标题琥珀色，圆点同色，正文是 hint 而不是失败文案',
        (WidgetTester tester) async {
      await tester.pumpWidget(hostNotice(const TurnNotice.maxTokens()));
      expect(find.textContaining(kMaxTokens), findsOneWidget);
      expect(find.textContaining(kMaxTokensHint), findsOneWidget);
      expect(find.textContaining(kTurnError), findsNothing);

      final RichText rich = tester.widget<RichText>(
        find.byWidgetPredicate((Widget w) =>
            w is RichText && w.text.toPlainText().contains(kMaxTokens)),
      );
      final TextSpan titleSpan = leafSpanOf(rich, kMaxTokens);
      // `.maxTokensTitle { color: state-warn-primary }` = amber-500 rgb(245,158,11)。
      expect(titleSpan.style!.color, const Color(0xFFF59E0B));
    });

    testWidgets('圆点：10px 槽 + inset 20%（核 6px），margin-top 5 与行齐',
        (WidgetTester tester) async {
      await tester.pumpWidget(hostNotice(
        const TurnNotice.failure(message: 'x', code: 'SERVER'),
      ));
      // 槽 = 10×10 的 SizedBox；里面是 6×6 的圆。
      final Finder slot = find.byWidgetPredicate((Widget w) =>
          w is SizedBox && w.width == 10 && w.height == 10);
      expect(slot, findsOneWidget);
      final Finder dot = find.byWidgetPredicate((Widget w) {
        if (w is! Container) return false;
        final BoxDecoration d = w.decoration! as BoxDecoration;
        return d.shape == BoxShape.circle;
      });
      expect(dot, findsOneWidget);
      final Container dotWidget = tester.widget<Container>(dot);
      expect(dotWidget.constraints!.maxWidth, 6);
      expect(dotWidget.constraints!.maxHeight, 6);
    });

    testWidgets('暗色：标题改用 state-error-primary 暗色档 red-400',
        (WidgetTester tester) async {
      await tester.pumpWidget(hostNotice(
        const TurnNotice.failure(message: 'x', code: 'SERVER'),
        brightness: Brightness.dark,
      ));
      final RichText rich = tester.widget<RichText>(
        find.byWidgetPredicate((Widget w) =>
            w is RichText && w.text.toPlainText().contains(kTurnError)),
      );
      final TextSpan titleSpan = leafSpanOf(rich, kTurnError);
      expect(titleSpan.style!.color, const Color(0xFFF25A5A));
    });

    testWidgets('字号轴：字号调到 22 时标题跟到 20px（secondary = min(21, max(13,20))）',
        (WidgetTester tester) async {
      await tester.pumpWidget(hostNotice(
        const TurnNotice.failure(message: 'x', code: 'SERVER'),
        fonts: const FontScale(textSize: 22),
      ));
      final RichText rich = tester.widget<RichText>(
        find.byWidgetPredicate((Widget w) =>
            w is RichText && w.text.toPlainText().contains(kTurnError)),
      );
      final TextSpan titleSpan = leafSpanOf(rich, kTurnError);
      // gradient-shadow-text.css:58 secondary = min(size-1, max(13, size-2)) = 20。
      expect(titleSpan.style!.fontSize, 20);
      // 行高 calc(20px + secondary-delta=7) = 27。
      expect(titleSpan.style!.height! * 20, closeTo(27, 1e-9));
    });
  });

  // ==========================================================================
  // 5) 重试五态文案（MessageItem.tsx:99-106 + locale.ts:187-197）
  // ==========================================================================
  group('5) 重试五态', () {
    test('五条文案逐字对应 message.retry.*', () {
      expect(retryTraceLabel(RetryTraceState.active), kRetryActive);
      expect(retryTraceLabel(RetryTraceState.cancelled), kRetryCancelled);
      expect(retryTraceLabel(RetryTraceState.started), kRetryStarted);
      expect(retryTraceLabel(RetryTraceState.scheduled), kRetryScheduled);
      expect(retryTraceLabel(RetryTraceState.delay), kRetryDelayLabel);
    });

    test('展示态推导：scheduled → active（active 优先于一切，:99-105）', () {
      const RetryAttempt scheduled = RetryAttempt(
        retry: 2, mode: 'normal', delayMs: 2000, retryState: 'scheduled',
        maxRetries: 5,
      );
      expect(retryTraceStateOf(scheduled), RetryTraceState.active);
    });

    test('展示态推导：cancelled / started 各自成态，不再是 active', () {
      const RetryAttempt cancelled = RetryAttempt(
        retry: 2, mode: 'normal', delayMs: 2000, retryState: 'cancelled',
        maxRetries: 5,
      );
      const RetryAttempt started = RetryAttempt(
        retry: 2, mode: 'normal', delayMs: 2000, retryState: 'started',
        maxRetries: 5,
      );
      expect(retryTraceStateOf(cancelled), RetryTraceState.cancelled);
      expect(retryTraceStateOf(started), RetryTraceState.started);
    });

    test('未知 retryState 兜底成 scheduled（原版 :105 的最后一个分支）', () {
      const RetryAttempt weird = RetryAttempt(
        retry: 1, mode: 'normal', delayMs: 1000, retryState: 'weird',
        maxRetries: 3,
      );
      expect(retryTraceStateOf(weird), RetryTraceState.scheduled);
    });

    test('状态行文案：{label}（{retry}/{maximum}） · {seconds}s 逐字（locale.ts:192）', () {
      const RetryAttempt a = RetryAttempt(
        retry: 2, mode: 'normal', delayMs: 2000, retryState: 'scheduled',
        maxRetries: 5,
      );
      expect(
        retryStatusLine(attempt: a, state: RetryTraceState.active, seconds: 2),
        '正在重试模型请求（2/5） · 2s',
      );
      // 取消态：标签换 cancelled，括号里的数字不变。
      expect(
        retryStatusLine(attempt: a, state: RetryTraceState.cancelled, seconds: 2),
        '模型请求重试已取消（2/5） · 2s',
      );
    });

    test('always 模式的上限是 ∞（原版 :72）', () {
      const RetryAttempt a = RetryAttempt(
        retry: 3, mode: 'always', delayMs: 500, retryState: 'scheduled',
      );
      expect(a.maximumLabel, '∞');
      expect(
        retryStatusLine(attempt: a, state: RetryTraceState.active, seconds: 1),
        '正在重试模型请求（3/∞） · 1s',
      );
    });

    test('normal 模式没有 maxRetries 时上限按 0 而不是崩（原版会读到 undefined）', () {
      const RetryAttempt a = RetryAttempt(
        retry: 1, mode: 'normal', delayMs: 1000, retryState: 'scheduled',
      );
      expect(a.maximumLabel, '0');
    });

    test('倒计时秒数：Math.max(1, ceil(ms/1000))（:42-44）', () {
      expect(retrySecondsOf(0), 1, reason: '0 毫秒也显示 1 秒');
      expect(retrySecondsOf(500), 1);
      expect(retrySecondsOf(1000), 1);
      expect(retrySecondsOf(1001), 2);
      expect(retrySecondsOf(2000), 2);
      expect(retrySecondsOf(-5000), 1, reason: '过期也夹到 1 秒');
    });

    test('duration.milliseconds 文案（locale.ts:84）', () {
      expect(formatMilliseconds(2000), '2000毫秒');
      expect(formatMilliseconds(0), '0毫秒');
    });
  });

  // ==========================================================================
  // 6) 重试链折叠（retry.ts）
  // ==========================================================================
  group('6) RetryChain 折叠', () {
    test('llm/retry 逐条追加，current 恒为最后一个', () {
      final RetryChain chain = RetryChain();
      expect(chain.addEvent('llm/retry', retryData(retry: 1)), isTrue);
      expect(chain.addEvent('llm/retry', retryData(retry: 2)), isTrue);
      expect(chain.attempts, hasLength(2));
      expect(chain.current!.retry, 2);
      expect(chain.current!.retryState, 'scheduled');
    });

    test('retryId 缺失或空串的事件不建链（retry.ts:46-47、:51-52）', () {
      final RetryChain chain = RetryChain();
      expect(chain.addEvent('llm/retry', retryData()..remove('retryId')), isFalse);
      expect(chain.addEvent('llm/retry', retryData()..['retryId'] = ''), isFalse);
      expect(chain.addEvent('llm/retry', retryData()..['retryId'] = 7), isFalse);
      expect(chain.isEmpty, isTrue);
      expect(chain.current, isNull);
    });

    test('llm/retry-started 把同 retry 号的 attempt 置 started（:66-72）', () {
      final RetryChain chain = RetryChain();
      chain.addEvent('llm/retry', retryData(retry: 1));
      chain.addEvent('llm/retry', retryData(retry: 2));
      expect(
        chain.addEvent('llm/retry-started', <String, dynamic>{
          'retryId': 'rid-1',
          'turn': 3,
          'step': 1,
          'retry': 2,
        }),
        isTrue,
      );
      expect(chain.attempts[0].retryState, 'scheduled', reason: '只有 2 号被置 started');
      expect(chain.attempts[1].retryState, 'started');
      expect(chain.current!.retryState, 'started');
      expect(retryTraceStateOf(chain.current!), RetryTraceState.started);
    });

    test('retry-started 找不到对应 retry 号时不改任何 attempt', () {
      final RetryChain chain = RetryChain();
      chain.addEvent('llm/retry', retryData(retry: 1));
      expect(
        chain.addEvent('llm/retry-started', <String, dynamic>{
          'retryId': 'rid-1',
          'turn': 3,
          'step': 1,
          'retry': 9,
        }),
        isFalse,
      );
      expect(chain.attempts.single.retryState, 'scheduled');
    });

    test('边界关闭 + 链末仍 scheduled → 展示为 cancelled（:35-38、:78-83）', () {
      final RetryChain chain = RetryChain();
      chain.addEvent('llm/retry', retryData(retry: 1));
      expect(chain.current!.retryState, 'scheduled');
      chain.closeBoundary();
      expect(chain.closed, isTrue);
      expect(chain.current!.retryState, 'cancelled');
      expect(retryTraceStateOf(chain.current!), RetryTraceState.cancelled);
      // 原始 attempt 不被改写（展示层才改）。
      expect(chain.attempts.single.retryState, 'scheduled');
    });

    test('边界关闭但链末已 started → 保持 started，不误判成 cancelled', () {
      final RetryChain chain = RetryChain();
      chain.addEvent('llm/retry', retryData(retry: 1));
      chain.addEvent('llm/retry-started', <String, dynamic>{
        'retryId': 'rid-1',
        'turn': 3,
        'step': 1,
        'retry': 1,
      });
      chain.closeBoundary();
      expect(chain.current!.retryState, 'started');
    });

    test('非 llm/retry 事件不入链', () {
      final RetryChain chain = RetryChain();
      expect(chain.addEvent('assistant/message', retryData()), isFalse);
      expect(chain.isEmpty, isTrue);
    });

    test('从内核事件体解析字段（engine.cc:7358-7369）', () {
      final RetryChain chain = RetryChain();
      chain.addEvent('llm/retry', retryData(retry: 3, delayMs: 4000), seq: 42, time: 1000);
      final RetryAttempt a = chain.current!;
      expect(a.retry, 3);
      expect(a.mode, 'normal');
      expect(a.maxRetries, 5);
      expect(a.delayMs, 4000);
      expect(a.failureCode, 'SERVER');
      expect(a.failureMessage, 'server exploded');
      expect(a.seq, 42, reason: 'seq 取自事件信封');
      expect(a.time, 1000);
    });
  });

  // ==========================================================================
  // 7) RetryTrace 渲染（.retryRow / .retrySummary / .retryDetails）
  // ==========================================================================
  group('7) RetryTrace 渲染', () {
    // rc2（A5）：可见文案拆成两段 —— 标题「{label}（{retry}/{max}）」+ 圆点 + 倒计时
    // 「{seconds}s」（MessageItem.tsx:132-133），整串 status 降级为读屏公告（:131,137）。
    testWidgets('scheduled：可见「正在重试模型请求（1/5）」+「3s」两段，整串进读屏',
        (WidgetTester tester) async {
      // 固定时钟：delayMs 3000 → ceil(3000/1000) = 3 秒。
      final DateTime fixed = DateTime(2026, 1, 1, 12);
      await tester.pumpWidget(hostRetry(
        const RetryAttempt(
          retry: 1, mode: 'normal', delayMs: 3000, retryState: 'scheduled',
          maxRetries: 5,
        ),
        clock: () => fixed,
      ));
      await tester.pump();
      expect(find.text('正在重试模型请求（1/5）'), findsOneWidget);
      expect(find.text('3s'), findsOneWidget);
      // 读屏公告：原版把整串 status 放进 visuallyHidden role="status"（rc2 :131,137），
      // 本端用 Semantics(label:) 承载；语义树里能找到这段文字。
      expect(
        find.bySemanticsLabel(RegExp(r'正在重试模型请求（1/5） · 3s')),
        findsOneWidget,
        reason: 'message.retry.status 整串仍是读屏公告',
      );
    });

    testWidgets('cancelled：文案换成「模型请求重试已取消」，且不再 shimmer',
        (WidgetTester tester) async {
      final DateTime fixed = DateTime(2026, 1, 1, 12);
      await tester.pumpWidget(hostRetry(
        const RetryAttempt(
          retry: 2, mode: 'normal', delayMs: 3000, retryState: 'cancelled',
          maxRetries: 5,
        ),
        clock: () => fixed,
      ));
      await tester.pump();
      expect(find.text('模型请求重试已取消（2/5）'), findsOneWidget);
      expect(find.text('3s'), findsOneWidget);
      expect(find.byType(ShaderMask), findsNothing,
          reason: '只有 active 才 shimmer（MessageItem.tsx:112 的 TextShimmer active）');
    });

    testWidgets('started：文案换成「已重试模型请求」', (WidgetTester tester) async {
      final DateTime fixed = DateTime(2026, 1, 1, 12);
      await tester.pumpWidget(hostRetry(
        const RetryAttempt(
          retry: 1, mode: 'normal', delayMs: 1000, retryState: 'started',
          maxRetries: 5,
        ),
        clock: () => fixed,
      ));
      await tester.pump();
      expect(find.text('已重试模型请求（1/5）'), findsOneWidget);
      expect(find.text('1s'), findsOneWidget);
    });

    testWidgets('inFlight：请求在飞时仍读作「正在重试模型请求」并保持 shimmer',
        (WidgetTester tester) async {
      // 原版 rc2 :121 的 retrying = active || inFlight（retry.ts:95-107）。
      final DateTime fixed = DateTime(2026, 1, 1, 12);
      await tester.pumpWidget(hostRetry(
        const RetryAttempt(
          retry: 1, mode: 'normal', delayMs: 1000, retryState: 'started',
          maxRetries: 5,
        ),
        clock: () => fixed,
        inFlight: true,
      ));
      await tester.pump();
      expect(find.text('正在重试模型请求（1/5）'), findsOneWidget);
      // 标题与倒计时两段各套一层 shimmer，所以是 2 个 ShaderMask。
      expect(find.byType(ShaderMask), findsNWidgets(2),
          reason: 'inFlight 也走 shimmer（rc2 :140 的 running={retrying}）');
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('点一下展开详情：重试延迟与失败原因（MessageItem.tsx:117-126）',
        (WidgetTester tester) async {
      final DateTime fixed = DateTime(2026, 1, 1, 12);
      await tester.pumpWidget(hostRetry(
        const RetryAttempt(
          retry: 1, mode: 'normal', delayMs: 2500, retryState: 'cancelled',
          maxRetries: 5,
          failureMessage: 'server exploded',
          failureCode: 'SERVER',
        ),
        clock: () => fixed,
      ));
      await tester.pump();
      // 折叠态：详情不可见。
      expect(find.textContaining(kRetryDelayLabel), findsNothing);

      await tester.tap(find.byType(GestureDetector).first);
      await tester.pump();
      expect(find.textContaining(kRetryDelayLabel), findsOneWidget);
      expect(find.textContaining('2500毫秒'), findsOneWidget);
      expect(find.textContaining(kRetryFailureLabel), findsOneWidget);
      expect(find.textContaining('server exploded'), findsOneWidget);
    });

    testWidgets('展开后的失败原因同样走五类分流（原版 :124 复用 failureMessage）',
        (WidgetTester tester) async {
      final DateTime fixed = DateTime(2026, 1, 1, 12);
      await tester.pumpWidget(hostRetry(
        const RetryAttempt(
          retry: 1, mode: 'normal', delayMs: 1000, retryState: 'started',
          maxRetries: 5,
          // provider 原话是英文，但 code 是 AUTH → 应显示本地化「API 密钥无效」。
          failureMessage: 'invalid api key',
          failureCode: 'AUTH',
        ),
        clock: () => fixed,
      ));
      await tester.pump();
      await tester.tap(find.byType(GestureDetector).first);
      await tester.pump();
      expect(find.textContaining(kAuth), findsOneWidget);
      expect(find.textContaining('invalid api key'), findsNothing);
    });

    testWidgets('行本体：tertiary 色 + 次级轴 13/24（rc2 .retryRow min-height）',
        (WidgetTester tester) async {
      final DateTime fixed = DateTime(2026, 1, 1, 12);
      await tester.pumpWidget(hostRetry(
        const RetryAttempt(
          retry: 1, mode: 'normal', delayMs: 1000, retryState: 'cancelled',
          maxRetries: 5,
        ),
        clock: () => fixed,
      ));
      await tester.pump();
      final Text text = tester.widget<Text>(
          find.text('模型请求重试已取消（1/5）'));
      final DshPalette pal = DshPalette.byBrightness(Brightness.light);
      expect(text.style!.color, pal.labelTertiary);
      expect(text.style!.fontSize, 13);
      // rc2 行高从 20 变成 24（MessageItem.module.css:196-206 的 min-height: 24）。
      expect(text.style!.height! * 13, closeTo(24, 1e-9));
    });

    testWidgets('倒计时随真实时间推进（active 时每 250ms 刷新）',
        (WidgetTester tester) async {
      // 可变时钟：让 3000ms 的延迟在 1.1 秒后真的掉到 2 秒。
      DateTime now = DateTime(2026, 1, 1, 12);
      await tester.pumpWidget(hostRetry(
        const RetryAttempt(
          retry: 1, mode: 'normal', delayMs: 3000, retryState: 'scheduled',
          maxRetries: 5,
        ),
        clock: () => now,
      ));
      await tester.pump();
      expect(find.text('3s'), findsOneWidget);
      now = now.add(const Duration(milliseconds: 1100));
      // 推进 250ms 的定时器一拍（连走 6 拍 = 1.5 秒虚拟时间）。
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('2s'), findsOneWidget);
      // 收尾：清掉仍在跑的定时器，避免「A Timer is still pending」告警。
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}

