/// 轮末失败态（turn-error / turn-max-tokens）与模型重试过程（model-retry）的展示。
///
/// 逐项对照原版 `@deepseek-ai/dsh-client-ui-chat`（铁律：一切从原版出发）：
///
///   * 判定与数据 —— `src/client/conversation-nodes/turn-error.ts`
///       * `endFailure()`（:36-51）：`turn/end.reason` → 有没有失败行、属于哪一类；
///       * `displayFailure()` 在 `conversation-nodes/event-projection.ts:149-160`，
///         把 durable failure 洗成可展示的 `{code?, message}`（`AUTH` 的 message 被清空 ——
///         原版注释：provider 的 AUTH 文案可能回显被掩码或部分保留的凭据）。
///   * 像素与文案 —— `src/client/chat/MessageItem.tsx`
///       * `failureMessage()`（:51-61）：code → 五类本地化文案的**唯一**分流点；
///       * `TurnErrorItem`（:131-146）：圆点 + 标题 + 正文 + 行尾 code 小字；
///       * `TurnMaxTokensItem`（:148-161）：同一套行 chrome，圆点与标题换 warn 档；
///       * `ModelRetryItem`（:63-129）：重试行（倒计时、shimmer、可展开详情）；
///       * `RetryNodeView`（:382-386）：**只画链上最后一个 attempt**（`data.current`），
///         `active = current.retryState === 'scheduled'`。
///   * 尺寸 —— `src/client/chat/MessageItem.module.css`
///       * `.turnErrorRow`（:268-276）、`.turnErrorDot`（:278-280）、
///         `.turnErrorTitle`（:287-291）、`.turnErrorMessage`（:293-295）、
///         `.turnErrorCode`（:297-300）、`.maxTokensTitle`（:302-306）；
///       * `.retryRow`（:192-196）、`.retrySummary`（:198-210）、
///         `.retrySummary::after`（:216-226）、`.retryText`（:245-248）、
///         `.retryDetails`（:254-262）、`.retryDetailLabel`（:264-266）。
///   * 文案 —— `src/client/locale.ts` 的 zh 字典（`locale/zh.json` 只有
///     `meta.title` / `meta.description` 两个键，正文词条全在 `locale.ts`）：
///     `message.retry.*` :175-182、`message.failure.*` :183-189、
///     `message.taskStopped` :184、`message.turnError` :189、
///     `message.maxTokens(.hint)` :190-191、`duration.milliseconds` :83。
///   * 重试链折叠 —— `src/client/conversation-nodes/retry.ts`：
///     `llm/retry` 建链/追加（:44-49、:56-65）、`llm/retry-started` 置 started（:50-53、:66-72）、
///     链末仍 scheduled 而边界已关 → cancelled（:35-38、:78-83）。
///
/// 本内核的 wire 差异（如实登记，不靠猜测填补）：
///   * `turn/end.reason.kind` 只有 `error` / `cancelled` / `completed` 三值
///     （`dsh-core-cpp/src/loop/agent_loop.cc:507`、`:521`、`:1478`）；原版是
///     `completed|aborted|blocked|error|max-tokens|interrupted|forked`（`dsh-session/src/types.ts:206-235`）。
///     `cancelled` 是原版 `aborted` 的内核名，下面按原版 `aborted` 的语义处理
///     （用户 / 父级取消不出失败行）。
///   * `reason.error` 的形状是 `{message, code}`（`agent_loop.cc:503-511`，code 取自
///     `ErrorCodeName`），没有 name 字段；本文件只读 message / code，与原版 `LlmFailure` 的
///     消费面一致。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';
import 'chat_metrics.dart';
import 'motion.dart';

// ============================================================================
// 一、文案（逐字照抄 dsh-client-ui-chat/src/client/locale.ts 的 zh 字典）
// ============================================================================

/// `message.retry.active`（locale.ts:187）。
const String _kRetryActive = '正在重试模型请求';

/// `message.retry.cancelled`（locale.ts:188）。
const String _kRetryCancelled = '模型请求重试已取消';

/// `message.retry.started`（locale.ts:189）。
const String _kRetryStarted = '已重试模型请求';

/// `message.retry.scheduled`（locale.ts:191）。
const String _kRetryScheduled = '等待重试模型请求';

/// `message.retry.delay`（locale.ts:195）。原版文案自带全角冒号。
const String _kRetryDelay = '重试延迟：';

/// `message.retry.failure`（locale.ts:196）。
const String _kRetryFailure = '失败原因：';

/// `message.failure.auth`（locale.ts:198）。
const String _kFailureAuth = 'API 密钥无效';

/// `message.taskStopped`（locale.ts:199）：被停止（不是故障）时的标题。
const String _kTaskStopped = '任务已停止';

/// `message.failure.accountSignedOut`（locale.ts:200）。
const String _kFailureAccountSignedOut = '任务已因退出 DeepSeek 登录而停止。';

/// `message.failure.interrupted`（locale.ts:201）。
const String _kFailureInterrupted =
    'DSH 进程在本轮完成前退出（例如被强制结束、崩溃或关闭超时），重新启动后本轮已中止。'
    '未完成的工具调用结果未知。';

/// `message.failure.accountSignInRequired`（locale.ts:202）。
const String _kFailureAccountSignInRequired =
    '请先登录 DeepSeek，并确认请求地址支持账号认证。';

/// `message.failure.quota`（locale.ts:203）。
const String _kFailureQuota = '当前请求的额度已用尽';

/// `message.turnError`（locale.ts:204）。
const String _kTurnError = '本轮运行失败';

/// `message.maxTokens`（locale.ts:205）。
const String _kMaxTokens = '已达到输出 token 上限';

/// `message.maxTokens.hint`（locale.ts:206）。
const String _kMaxTokensHint =
    '回答被截断，已有输出保留在对话中。发送“继续”可让模型接着输出。';

/// 原版 `turn-error.ts:43` 落进 state 的英文 message。code 已知时 UI 不展示它
/// （由 `failureMessage()` 换成上面那条本地化文案）；保留原文以便与 state 同形。
const String _kSignedOutStoredMessage =
    'Stopped because you signed out of DeepSeek.';

/// 原版 `turn-error.ts:46` 的英文 message（同上）。
const String _kInterruptedStoredMessage =
    'The DSH process exited before this turn finished.';

/// 原版 `turn-error.ts:42` 的 sign-out 判定用的 hook reason 字符串。
const String _kSignedOutHookReason = 'deepseek-account/signed-out';

// ============================================================================
// 二、状态色（design-platform.css 的原值；theme.dart 没有这两档语义色）
// ============================================================================

/// `--dsw-alias-state-error-primary` 亮色 = `--dsw-static-red-600`（design-platform.css:288 → :83）。
const Color _kErrorPrimaryLight = Color(0xFFEC1313);

/// `--dsw-alias-state-error-primary` 暗色 = `--dsw-static-red-400`（design-platform.css:440 → :79）。
const Color _kErrorPrimaryDark = Color(0xFFF25A5A);

/// `--dsw-alias-state-warn-primary` = `--dsw-static-amber-500`
/// （design-platform.css:295 / :447 → :93），亮暗同值。
const Color _kWarnPrimary = Color(0xFFF59E0B);

/// `--dsw-alias-label-shimmer` 亮色 = 黑 30% 透明（design-platform.css:261 → :41）。
const Color _kShimmerLight = Color(0x4D000000);

/// `--dsw-alias-label-shimmer` 暗色 = 白 45% 透明（design-platform.css:413 → :40）。
const Color _kShimmerDark = Color(0x73FFFFFF);

// ============================================================================
// 三、失败态判定（原版 turn-error.ts 的 endFailure + event-projection 的 displayFailure）
// ============================================================================

/// 五类失败态。这张表就是原版 `MessageItem.tsx:56-60 failureMessage()` 的分支顺序，
/// 每条对应一条 `message.failure.*` 文案。
///
/// 原版没有第六类：code 落不进这五档时走 `:60` 的 `: message`（原样 provider 文案），
/// 所以本枚举刻意不设 other 成员 —— 兜底是「没有分类」，不是一个新类别。
enum TurnFailureClass {
  /// `ACCOUNT_SIGNED_OUT`（:56）→ `message.failure.accountSignedOut`。
  accountSignedOut,

  /// `INTERRUPTED`（:57）→ `message.failure.interrupted`。
  interrupted,

  /// `ACCOUNT_SIGN_IN_REQUIRED`（:58）→ `message.failure.accountSignInRequired`。
  accountSignInRequired,

  /// `QUOTA` 或 `ACCOUNT_QUOTA`（:59）→ `message.failure.quota`。
  quota,

  /// `AUTH`（:60）→ `message.failure.auth`。
  auth,
}

/// code → 五类之一；不属于这五类（含 null）时返回 null（原版走原样 message）。
TurnFailureClass? classifyFailureCode(String? code) {
  switch (code) {
    case 'ACCOUNT_SIGNED_OUT':
      return TurnFailureClass.accountSignedOut;
    case 'INTERRUPTED':
      return TurnFailureClass.interrupted;
    case 'ACCOUNT_SIGN_IN_REQUIRED':
      return TurnFailureClass.accountSignInRequired;
    // 原版 :59 一行判两个 code（QUOTA 与 ACCOUNT_QUOTA）。
    case 'QUOTA':
    case 'ACCOUNT_QUOTA':
      return TurnFailureClass.quota;
    case 'AUTH':
      return TurnFailureClass.auth;
    default:
      return null;
  }
}

/// `displayFailure()` 的产物（原版 event-projection.ts:138-160）。
@immutable
class DisplayFailure {
  const DisplayFailure({required this.message, this.code});

  /// 清洗后的可展示 message；`AUTH` 恒为空串（原版 :155）。
  final String message;

  /// 稳定 provider 码；不是字符串时缺席。
  final String? code;

  @override
  bool operator ==(Object other) =>
      other is DisplayFailure && other.message == message && other.code == code;

  @override
  int get hashCode => Object.hash(message, code);

  @override
  String toString() => 'DisplayFailure(code: $code, message: $message)';
}

/// 原版 `event-projection.ts:149-160 displayFailure` 的逐行移植。
///
/// * 非对象的 failure → JS 的 `String(failure)`
/// * `code` 只在是字符串时保留；
/// * `code === 'AUTH'` → message 清空。原版注释：provider 的 AUTH 文案可能
///   回显被掩码或部分保留的凭据，诊断留在 session 日志，绝不进 UI 状态。
DisplayFailure displayFailure(Object? failure) {
  if (failure is! Map) return DisplayFailure(message: '$failure');
  final Object? rawCode = failure['code'];
  final String? code = rawCode is String ? rawCode : null;
  if (code == 'AUTH') return const DisplayFailure(message: '', code: 'AUTH');
  final Object? rawMessage = failure['message'];
  return DisplayFailure(
    code: code,
    // 原版 :158 用 JSON.stringify(failure)；这里同口径。
    message: rawMessage is String ? rawMessage : _jsonStringify(failure),
  );
}

/// 原版 `JSON.stringify(failure)` 的等价实现（正常 wire 走不到这个分支）。
String _jsonStringify(Object? value) {
  try {
    return jsonEncode(value);
  } catch (_) {
    return value.toString();
  }
}

// ============================================================================
// 四、一行轮末提示（原版 turn-error / turn-max-tokens 两个节点）
// ============================================================================

/// 一行轮末提示的种类。
///
/// 原版是两个独立节点、两个独立 renderer（`ui-chat/src/client/chat/register-node-renderers.ts:82-85`），
/// 但两者共用同一套行 chrome（`MessageItem.tsx:137-144` 与 `:153-160` 的
/// className 逐字相同），差别只有圆点状态、标题文案与正文来源。
/// 这里用一个 kind 表达这个差别，不合并出原版没有的第三种行。
enum TurnNoticeKind {
  /// 轮末失败（原版 `turn-error`）。
  failure,

  /// 输出 token 上限（原版 `turn-max-tokens`）。
  maxTokens,
}

/// 一个轮末提示的展示数据（[TurnFailureView] 的唯一入参）。
@immutable
class TurnNotice {
  /// 轮末失败行。message / code 来自 [displayFailure] 的输出。
  const TurnNotice.failure({required this.message, this.code})
      : kind = TurnNoticeKind.failure;

  /// 输出 token 上限提示（原版 `turn-max-tokens.ts:14-18` 只有 turn/seq/time，无正文）。
  const TurnNotice.maxTokens()
      : kind = TurnNoticeKind.maxTokens,
        message = '',
        code = null;

  final TurnNoticeKind kind;

  /// 清洗后的 provider message（`AUTH` 时为空串）。
  final String message;

  /// provider 稳定码，或 Client 侧合成码（`ACCOUNT_SIGNED_OUT` / `INTERRUPTED`）。
  final String? code;

  /// 五类分类结果；不是五类之一时为 null。
  TurnFailureClass? get failureClass => classifyFailureCode(code);

  /// 行首标题（原版 `MessageItem.tsx:140` 与 `:156`）。
  ///
  /// `ACCOUNT_SIGNED_OUT` / `INTERRUPTED` 用「任务已停止」（是被停止，不是故障），
  /// 其余失败用「本轮运行失败」。
  String get title {
    switch (kind) {
      case TurnNoticeKind.maxTokens:
        return _kMaxTokens;
      case TurnNoticeKind.failure:
        return code == 'ACCOUNT_SIGNED_OUT' || code == 'INTERRUPTED'
            ? _kTaskStopped
            : _kTurnError;
    }
  }

  /// 正文（原版 `failureMessage()` :51-61 的分流 + `:157` 的 maxTokens hint）。
  ///
  /// 五类 → 各自本地化文案；不是五类 → 原样 message（:60 的 `: message`）。
  String get body {
    switch (kind) {
      case TurnNoticeKind.maxTokens:
        return _kMaxTokensHint;
      case TurnNoticeKind.failure:
        switch (failureClass) {
          case TurnFailureClass.accountSignedOut:
            return _kFailureAccountSignedOut;
          case TurnFailureClass.interrupted:
            return _kFailureInterrupted;
          case TurnFailureClass.accountSignInRequired:
            return _kFailureAccountSignInRequired;
          case TurnFailureClass.quota:
            return _kFailureQuota;
          case TurnFailureClass.auth:
            return _kFailureAuth;
          case null:
            return message;
        }
    }
  }

  /// 是否展示行尾 code 小字（原版 `MessageItem.tsx:143`）。
  ///
  /// 判据是 `code !== undefined && code !== 'INTERRUPTED'` —— INTERRUPTED 是
  /// Client 侧合成码，原版刻意不把它当 provider 码展示。
  bool get showsCode =>
      kind == TurnNoticeKind.failure && code != null && code != 'INTERRUPTED';

  @override
  bool operator ==(Object other) =>
      other is TurnNotice &&
      other.kind == kind &&
      other.message == message &&
      other.code == code;

  @override
  int get hashCode => Object.hash(kind, message, code);
}

/// `turn-error.ts:36-51 endFailure` + `event-projection.ts:149-160` 的合并移植：
/// 从一条 `turn/end` 的 reason 判定「该轮有没有提示行」以及是哪一类。
///
/// 判定表逐条对照原版：
///   * `error`      → reason.error 作 failure；error 字段缺失时原版 `return reason.error`
///                    得到 undefined，整行不画（这里返回 null）；
///   * `aborted`    → 只有 `reason.reason.kind === 'hook'` 且
///                    `reason.reason.reason === 'deepseek-account/signed-out'` 才出一行
///                    signed-out（:41-44）；其余取消一律不出行；
///   * `interrupted`→ 恒出一行 INTERRUPTED（:45-46）；
///   * `max-tokens` → 出 max-tokens 提示（`turn-max-tokens.ts:41-44`），且不是错误；
///   * 其它（completed / blocked / forked）→ 不出行（:47-49 的 default）。
///
/// 本内核额外认 `cancelled`：那是原版 `aborted` 的内核名（`agent_loop.cc:521`），
/// 走同一条 aborted 分支。这是名称对齐，不是新增一种失败态。
TurnNotice? turnNoticeFromEnd(Map<String, dynamic> reason) {
  switch (reason['kind']) {
    case 'error':
      final Object? failure = reason['error'];
      // 原版 return reason.error：缺字段即 undefined → 无失败行。
      if (failure is! Map) return null;
      final DisplayFailure display = displayFailure(failure);
      return TurnNotice.failure(message: display.message, code: display.code);
    case 'aborted':
    case 'cancelled':
      final Object? cause = reason['reason'];
      if (cause is Map &&
          cause['kind'] == 'hook' &&
          cause['reason'] == _kSignedOutHookReason) {
        return const TurnNotice.failure(
          message: _kSignedOutStoredMessage,
          code: 'ACCOUNT_SIGNED_OUT',
        );
      }
      // 用户取消 / 父级取消：原版只在「已停止」的轮次摘要里体现，不出失败行。
      return null;
    case 'interrupted':
      return const TurnNotice.failure(
        message: _kInterruptedStoredMessage,
        code: 'INTERRUPTED',
      );
    case 'max-tokens':
      return const TurnNotice.maxTokens();
    default:
      return null;
  }
}

// ============================================================================
// 五、TurnFailureView —— 轮末失败行 / 超 token 行
// ============================================================================

/// 轮末失败行（原版 `TurnErrorItem`，`MessageItem.tsx:131-146`）与
/// 输出 token 上限行（原版 `TurnMaxTokensItem`，`:148-161`）。
///
/// 布局照 `.turnErrorRow`（`MessageItem.module.css:268-276`）：
/// `grid-template-columns: 10px minmax(0, 1fr) auto`、`gap: 8px`、
/// `align-items: start`、`padding: 2px 0`、字号次级轴、`calc(20px + secondary-delta)` 行高。
///
/// 圆点照 `StateDot`（原版在本行只用 `state='error'` / `'warning'` 两种取值）：
/// 10px 布局槽（size 缺省且非 ongoing 时就是 10），`::after { inset: 20% }`
/// 即 6px 实心核；`margin-top: 5px`（`.turnErrorDot`）。
class TurnFailureView extends StatelessWidget {
  const TurnFailureView({
    super.key,
    required this.notice,
    this.actions = const <Widget>[],
  });

  final TurnNotice notice;

  /// 可选操作按钮（缺省空 = 与原版逐像素一致的布局）。
  ///
  /// 原版 `TurnErrorItem` / `TurnMaxTokensItem` 行里没有任何按钮
  /// （`MessageItem.tsx:136-146` / `:152-161` 只有圆点、标题、正文、code 小字）；
  /// quota 的关闭属于另一个组件 `QuotaNoticeHost` 的全局 Toast
  /// （`chat/QuotaNoticeHost.tsx:20-26`），不在行内。
  ///
  /// 所以缺省不画；接线方显式传入时才追加在行尾第三列（例如把 quota 的关闭
  /// 放进行内）。原版行尾第三列只放 code，为空时本行布局与原版完全一致。
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final ChatMetrics m = ChatMetricsScope.of(context);
    final bool isMaxTokens = notice.kind == TurnNoticeKind.maxTokens;
    final Color stateColor = isMaxTokens
        ? _kWarnPrimary
        : (pal.dark ? _kErrorPrimaryDark : _kErrorPrimaryLight);
    final double size = m.secondarySize(13);
    final double lineHeight = m.secondaryLine(20);

    // 标题：状态色 + 600（`.turnErrorTitle` / `.maxTokensTitle` 的 font-weight: 600）。
    final TextStyle titleStyle = DshText.secondary.copyWith(
      color: stateColor,
      fontSize: size,
      height: lineHeight / size,
      fontWeight: FontWeight.w600,
    );
    // 正文：`.turnErrorMessage { color: label-secondary }`。
    final TextStyle bodyStyle = DshText.secondary.copyWith(
      color: pal.labelSecondary,
      fontSize: size,
      height: lineHeight / size,
    );

    return Padding(
      // `.turnErrorRow { padding: 2px 0 }`
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // 第一列：10px 圆点槽，`.turnErrorDot { margin-top: 5px }`。
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: _StateDot(color: stateColor, size: 10),
          ),
          // 列间距 `gap: 8px`。
          const SizedBox(width: 8),
          Expanded(
            child: Text.rich(
              TextSpan(children: <InlineSpan>[
                TextSpan(text: notice.title, style: titleStyle),
                // `.turnErrorTitle { margin-right: 6px }` 的行内间隙：
                // TextSpan 无法给单个 span 加右外边距，用两个空格在 13px 下近似 6px。
                const TextSpan(text: '  '),
                TextSpan(text: notice.body, style: bodyStyle),
              ]),
              // `.turnErrorCopy { min-width: 0; overflow-wrap: anywhere }`
              softWrap: true,
            ),
          ),
          if (notice.showsCode || actions.isNotEmpty) const SizedBox(width: 8),
          if (notice.showsCode) _codeChip(pal, m),
          if (actions.isNotEmpty)
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.end,
              children: actions,
            ),
        ],
      ),
    );
  }

  /// 行尾 code 小字（`.turnErrorCode`，`MessageItem.module.css:297-300`）：
  /// 颜色 label-tertiary，字体 `--dsw-font-markdown-code-block-small`
  /// （`gradient-shadow-text.css:178-183`：code 轴 11px、行高 `calc(16px + code-delta)`、
  /// 等宽、字重 400）。
  Widget _codeChip(DshPalette pal, ChatMetrics m) {
    final double fontSize = m.codeSize(11);
    final double lineHeight = 16 + m.fonts.codeDelta;
    return Text(
      notice.code!,
      style: DshText.code.copyWith(
        color: pal.labelTertiary,
        fontSize: fontSize,
        height: lineHeight / fontSize,
        fontWeight: FontWeight.w400,
      ),
    );
  }
}

/// 原版 `StateDot` 的圆点形态（`StateDot.module.css:2-7` 的
/// `display:inline-block; flex:none` 加 `::after { inset: 20%; border-radius: 50% }`）。
/// 轮末行只用 error / warning 两档，没有 ongoing 的转圈形态。
class _StateDot extends StatelessWidget {
  const _StateDot({required this.color, required this.size});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    // inset 20% → 核占 60%。
    final double core = size * 0.6;
    return SizedBox(
      width: size,
      height: size,
      child: Center(
        child: Container(
          width: core,
          height: core,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
      ),
    );
  }
}

// ============================================================================
// 六、重试链数据折叠（原版 retry.ts）
// ============================================================================

/// 一个已排定的重试 attempt（原版 `ModelRetryNode` =
/// `LlmRetryEventData & {kind, seq, time, retryState}`，
/// `dsh-client-ui-conversation/src/client/contract/records.ts:115-126`）。
@immutable
class RetryAttempt {
  const RetryAttempt({
    required this.retry,
    required this.mode,
    required this.delayMs,
    required this.retryState,
    this.maxRetries,
    this.failureMessage = '',
    this.failureCode,
    this.turn = 0,
    this.step = 0,
    this.seq = 0,
    this.time = 0,
  });

  /// `retry`：第几次重试（从 1 起）。
  final int retry;

  /// `mode`：`'normal'`（有限次）或 `'always'`（无限次）。
  final String mode;

  /// `maxRetries`：仅 normal 模式带这个字段（`dsh-llm-retry/src/types.ts:19`）。
  final int? maxRetries;

  /// `delayMs`：排定的退避时长（毫秒）。
  final double delayMs;

  /// Client 侧推导的生命周期：`scheduled` / `started` / `cancelled`（records.ts:121-125）。
  final String retryState;

  /// `failure.message`（provider 原文）。
  final String failureMessage;

  /// `failure.code`。
  final String? failureCode;

  final int turn;
  final int step;
  final int seq;
  final int time;

  /// 从内核 `llm/retry` 事件的 `data` 解析。
  /// 字段逐条对照 `dsh-llm-retry/src/types.ts:16-40` 与内核发射处
  /// `dsh-core-cpp/src/core/engine.cc:7358-7369`。
  ///
  /// [seq] / [time] 是**事件信封**上的字段（原版 `ModelRetryNode.seq/time` 取的是
  /// 事件自身的 seq/time，见 `MessageItem.tsx:25-30`），不在 `data` 里，
  /// 所以由调用方分别传入；缺省 0。
  factory RetryAttempt.fromEvent(
    Map<String, dynamic> data, {
    int seq = 0,
    int time = 0,
  }) {
    final Object? failure = data['failure'];
    final Map<String, dynamic> failureMap = failure is Map
        ? Map<String, dynamic>.from(failure)
        : const <String, dynamic>{};
    final Object? mode = data['mode'];
    final Object? maxRetries = data['maxRetries'];
    return RetryAttempt(
      retry: _asInt(data['retry']),
      mode: mode is String ? mode : 'normal',
      maxRetries: maxRetries is num ? maxRetries.toInt() : null,
      delayMs: _asDouble(data['delayMs']),
      // 新建的 attempt 恒为 scheduled（原版 retry.ts:29 的 retryState: 'scheduled'）。
      retryState: 'scheduled',
      failureMessage:
          failureMap['message'] is String ? failureMap['message'] as String : '',
      failureCode:
          failureMap['code'] is String ? failureMap['code'] as String : null,
      turn: _asInt(data['turn']),
      step: _asInt(data['step']),
      seq: seq,
      time: time,
    );
  }

  /// 链序展示用的上限：normal → maxRetries 的十进制，always → ∞
  /// （原版 `MessageItem.tsx:72`：`node.mode === 'normal' ? node.maxRetries : '∞'`）。
  String get maximumLabel =>
      mode == 'normal' ? (maxRetries ?? 0).toString() : '∞';

  /// 本轮是否仍在倒计时（原版 `RetryNodeView`：`retryState === 'scheduled'`）。
  bool get active => retryState == 'scheduled';

  RetryAttempt copyWith({String? retryState}) => RetryAttempt(
        retry: retry,
        mode: mode,
        maxRetries: maxRetries,
        delayMs: delayMs,
        retryState: retryState ?? this.retryState,
        failureMessage: failureMessage,
        failureCode: failureCode,
        turn: turn,
        step: step,
        seq: seq,
        time: time,
      );

  @override
  bool operator ==(Object other) =>
      other is RetryAttempt &&
      other.retry == retry &&
      other.mode == mode &&
      other.maxRetries == maxRetries &&
      other.delayMs == delayMs &&
      other.retryState == retryState &&
      other.failureMessage == failureMessage &&
      other.failureCode == failureCode;

  @override
  int get hashCode => Object.hash(retry, mode, maxRetries, delayMs, retryState,
      failureMessage, failureCode);
}

/// 按 `retryId` 累计的重试链（原版 `retry.ts` 的 `RetryState` + Definition 三段）。
///
/// 原版语义逐条：
///   * `llm/retry` 且 `retry === 1` → 建链，否则追加一条（retry.ts:44-49、:56-65）；
///   * `retryId` 不是非空字符串的事件不参与建链（:46-47、:51-52）；
///   * `llm/retry-started` → 把 retry 号相同的 attempt 置 started（:66-72）；
///   * 链末 attempt 仍是 `scheduled` 且所属 step/turn 已关闭 → `cancelled`
///     （:78-83 的 buildViewNode + isClosed :35-38）；
///   * 展示只取 `current`（最后一个 attempt，:84-86）。
///
/// 本内核的关闭信号：`step/end`（step 关）与 `turn/end`（turn 关）——
/// 对应 `dsh-core-cpp/src/loop/agent_loop.cc:1464` 与 `src/session/events.cc:160`。
class RetryChain {
  RetryChain();

  final List<RetryAttempt> _attempts = <RetryAttempt>[];

  /// 所属 step / turn 是否已关闭（原版 isClosed 的两条判据在本内核里合用一个布尔：
  /// step/end 与 turn/end 都会发，任一到就视为边界关闭）。
  bool _closed = false;

  bool get isEmpty => _attempts.isEmpty;

  /// 全部 attempt（按事件顺序，对应原版 `RetryState.attempts`）。
  List<RetryAttempt> get attempts => List<RetryAttempt>.unmodifiable(_attempts);

  bool get closed => _closed;

  /// 把一条 `llm/retry` / `llm/retry-started` 事件折进链里。
  ///
  /// [type] 是事件名；[data] 是事件 payload；[seq] / [time] 取自事件信封
  /// （原版 `ModelRetryNode` 的 seq/time 是事件自身的，不在 data 里）。返回是否有变化。
  bool addEvent(
    String type,
    Map<String, dynamic> data, {
    int seq = 0,
    int time = 0,
  }) {
    final Object? rawId = data['retryId'];
    // 原版对两个事件都要求 retryId 是非空字符串（:47、:52）。
    if (rawId is! String || rawId.isEmpty) return false;
    switch (type) {
      case 'llm/retry':
        _attempts.add(RetryAttempt.fromEvent(data, seq: seq, time: time));
        return true;
      case 'llm/retry-started':
        final int retry = _asInt(data['retry']);
        bool changed = false;
        for (int i = 0; i < _attempts.length; i++) {
          if (_attempts[i].retry != retry) continue;
          _attempts[i] = _attempts[i].copyWith(retryState: 'started');
          changed = true;
        }
        return changed;
      default:
        return false;
    }
  }

  /// 边界关闭（`step/end` 或 `turn/end`）。
  void closeBoundary() => _closed = true;

  /// 本轮是否以 `error` 收尾（原版 rc2 `retry.ts:40-50` 的 `finallyFailed` 只看
  /// `turn.end?.data.reason.kind === 'error'`，且当前 attempt 属于末个 step）。
  ///
  /// 手机端把「轮次 error 收尾」这个事实由 `client.dart` 的 `turn/end` 分支喂进来
  /// （那里本来就在解 reason），所以这里只存一个布尔。
  bool _turnFailed = false;

  void markTurnFailed() => _turnFailed = true;

  /// 原版 rc2 `RetryChatData.inFlight`（`chat-nodes.ts:67-70` + `retry.ts:95-107`）：
  /// 最后一次重试已开始、且它所在的 step 还没关闭 —— 请求在飞，行仍读作「正在重试」。
  bool get inFlight {
    final RetryAttempt? last = _attempts.isEmpty ? null : _attempts.last;
    if (last == null) return false;
    return last.retryState == 'started' && !_closed;
  }

  /// 原版 rc2 `RetryChatData.failed`（`retry.ts:40-50`）：最后一次重试已开始，
  /// 而本轮以 `error` 收尾、且它就是末个 step 的那一次 —— 行按失败态画。
  bool get failed {
    final RetryAttempt? last = _attempts.isEmpty ? null : _attempts.last;
    if (last == null) return false;
    return _turnFailed && last.retryState == 'started';
  }

  /// 展示用的当前 attempt（原版 buildViewNode 的 current）：
  /// 链末仍是 scheduled 而边界已关 → 该条按 `cancelled` 展示。
  RetryAttempt? get current {
    if (_attempts.isEmpty) return null;
    final RetryAttempt last = _attempts.last;
    if (last.retryState == 'scheduled' && _closed) {
      return last.copyWith(retryState: 'cancelled');
    }
    return last;
  }
}

int _asInt(Object? v) => v is num ? v.toInt() : 0;
double _asDouble(Object? v) => v is num ? v.toDouble() : 0;

// ============================================================================
// 七、RetryTrace —— 重试过程展示（原版 ModelRetryItem）
// ============================================================================

/// 重试过程的五个展示态，一一对应 `message.retry.*` 的五条文案（locale.ts:187-197；
/// 原版没有第六种重试文案）。
///
/// * [scheduled] / [started] / [cancelled] 是 `retryState` 的三种取值（records.ts:125），
///   原版按 active → cancelled → started → scheduled 的顺序选标签
///   （`MessageItem.tsx:99-105`，active 优先于一切）；
/// * [active] 不是 `retryState` 的取值，而是「仍在倒计时」这个展示态
///   （`:99` 的 `active ? message.retry.active`），由 attempt 是否 scheduled 推导；
/// * [delay] 是展开详情里「重试延迟：」那一行的标签（`:119`），恒与
///   `duration.milliseconds` 的值同排。
enum RetryTraceState { active, cancelled, delay, scheduled, started }

/// 由 attempt 推导展示态（原版 label 三段式 + active 优先）。
RetryTraceState retryTraceStateOf(RetryAttempt attempt) {
  if (attempt.active) return RetryTraceState.active;
  switch (attempt.retryState) {
    case 'cancelled':
      return RetryTraceState.cancelled;
    case 'started':
      return RetryTraceState.started;
    default:
      return RetryTraceState.scheduled;
  }
}

/// 展示态 → 文案（五条全部来自 `message.retry.*`）。
String retryTraceLabel(RetryTraceState state) {
  switch (state) {
    case RetryTraceState.active:
      return _kRetryActive;
    case RetryTraceState.cancelled:
      return _kRetryCancelled;
    case RetryTraceState.delay:
      return _kRetryDelay;
    case RetryTraceState.scheduled:
      return _kRetryScheduled;
    case RetryTraceState.started:
      return _kRetryStarted;
  }
}

/// 倒计时秒数：原版 `retrySeconds()` = `Math.max(1, Math.ceil(ms / 1000))`
/// （`MessageItem.tsx:42-44`）—— 刚排上的 0 秒也会显示 1 秒。
int retrySecondsOf(double milliseconds) =>
    math.max(1, (milliseconds / 1000).ceil());

/// `duration.milliseconds` 的值（`{milliseconds}毫秒`，原版 locale.ts:84）。
String formatMilliseconds(int milliseconds) => '$milliseconds毫秒';

/// 状态行文案（读屏公告）：`message.retry.status` = `{label}（{retry}/{maximum}） · {seconds}s`
/// （locale.ts:192；全角括号、中点分隔、秒数后是小写 s，逐字）。
///
/// rc2 把这一整串降级成**读屏专用**（`MessageItem.tsx:131,137` 的
/// `visuallyHidden role="status"`），可见的两段换成 [retryTitleLine] 与
/// [retryCountdownLine]（`:132-133`）。
String retryStatusLine({
  required RetryAttempt attempt,
  required RetryTraceState state,
  required int seconds,
}) =>
    '${retryTraceLabel(state)}（${attempt.retry}/${attempt.maximumLabel}） · ${seconds}s';

/// rc2 重试行标题：`message.retry.title` = `{label}（{retry}/{maximum}）`
/// （原版 rc2 `ui-chat/src/client/locale.ts:193`，逐字）。
String retryTitleLine({
  required RetryAttempt attempt,
  required RetryTraceState state,
}) =>
    '${retryTraceLabel(state)}（${attempt.retry}/${attempt.maximumLabel}）';

/// rc2 重试行折叠摘要位的倒计时：`message.retry.countdown` = `{seconds}s`
/// （原版 rc2 `locale.ts:194`，逐字）。
String retryCountdownLine(int seconds) => '${seconds}s';

/// rc2 重试行的标签选择（`MessageItem.tsx:119-128`）：
///
///   * `retrying = active || inFlight` —— **延迟倒计时与请求在飞都读作「正在重试」**，
///     这样两次尝试之间不会闪回「已重试」；
///   * 否则 cancelled → started → scheduled 三段。
///
/// [state] 由 [retryTraceStateOf] 给出（active 优先），[inFlight] / [failed] 来自
/// `RetryChatData`（`retry.ts:95-107`，见 `RetryChain.inFlight/failed`）。
RetryTraceState retryRowStateOf({
  required RetryAttempt attempt,
  required bool inFlight,
  required bool failed,
}) {
  if (attempt.active || inFlight) return RetryTraceState.active;
  // 原版没有「failed」这个 label，失败只影响图标与强调色（`:91-94,125`）。
  switch (attempt.retryState) {
    case 'cancelled':
      return RetryTraceState.cancelled;
    case 'started':
      return RetryTraceState.started;
    default:
      return RetryTraceState.scheduled;
  }
}

/// 详情里「失败原因：」的值 —— 与轮末失败行共用同一套五类分流
/// （原版 `MessageItem.tsx:124` 就是复用 `failureMessage()`），所以这里直接借用
/// 同一张分类表而非重写一份。
String failureMessageOf(String message, String? code) {
  switch (classifyFailureCode(code)) {
    case TurnFailureClass.accountSignedOut:
      return _kFailureAccountSignedOut;
    case TurnFailureClass.interrupted:
      return _kFailureInterrupted;
    case TurnFailureClass.accountSignInRequired:
      return _kFailureAccountSignInRequired;
    case TurnFailureClass.quota:
      return _kFailureQuota;
    case TurnFailureClass.auth:
      return _kFailureAuth;
    case null:
      return message;
  }
}

/// 重试过程行（原版 `ModelRetryItem`，`MessageItem.tsx:63-129` +
/// `.retryRow` `MessageItem.module.css:192-266`）。
///
/// 形态逐条照原版：
///   * 一行可点击的状态文本（原生 `<details><summary>`）：宽度 fit-content、
///     `padding: 2px 0`、`gap: 7px`，右侧 6×6 的 `border-right/bottom 1.5px`
///     箭头（关闭转 -45°、展开转 45°，`margin-right: 2px`）；
///   * active（仍在 scheduled）时文字是 shimmer 并显示实时倒计时
///     （250ms 刷新、`retrySeconds(deadline - now)`、算到 1 秒即停，`:81-97`）；
///     非 active 时显示排定的 `delayMs` 秒数（`:71`、`:106`）；
///   * 展开后两行详情（`gap: 2px`、`margin-top: 3px`、`padding-left: 14px`、
///     行高 `calc(18px + secondary-delta)`）：「重试延迟：」+「N毫秒」、
///     「失败原因：」+ 五类分流后的失败文案。
class RetryTrace extends StatefulWidget {
  const RetryTrace({
    super.key,
    required this.attempt,
    this.clock,
    this.inFlight = false,
    this.failed = false,
  });

  /// 链上当前 attempt（原版 `RetryNodeView` 取的 `data.current`）。
  final RetryAttempt attempt;

  /// 原版 rc2 `RetryChatData.inFlight`：请求在飞、step 未关（`retry.ts:95-107`）。
  final bool inFlight;

  /// 原版 rc2 `RetryChatData.failed`：最后一次重试 + 本轮 error 收尾（`retry.ts:40-50`）。
  final bool failed;

  /// 时钟注入点，仅为可测试；缺省 `DateTime.now`。
  ///
  /// 原版把倒计时锚在「本浏览器第一次渲染这个节点」的时刻而不是事件时间
  /// （`MessageItem.tsx:68-70` 的注释：Host 事件时间与 `Date.now()` 可能不同源），
  /// 所以这里同样在 initState 取一次 clock() 作 deadline，之后只用差值。
  final DateTime Function()? clock;

  @override
  State<RetryTrace> createState() => _RetryTraceState();
}

class _RetryTraceState extends State<RetryTrace> {
  bool _open = false;
  Timer? _timer;

  /// 倒计时锚点（原版 `deadline = Date.now() + node.delayMs`）。
  late DateTime _deadline;
  late int _seconds;

  DateTime _now() => (widget.clock ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    _anchor();
    _startCountdown();
  }

  @override
  void didUpdateWidget(covariant RetryTrace oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 原版 `useMemo([node.delayMs, node.seq])`：delayMs 或 seq 变了就重锚。
    if (oldWidget.attempt.delayMs != widget.attempt.delayMs ||
        oldWidget.attempt.seq != widget.attempt.seq) {
      _anchor();
    }
    _startCountdown();
  }

  void _anchor() {
    _deadline = _now().add(
      Duration(milliseconds: widget.attempt.delayMs.round()),
    );
    _seconds = retrySecondsOf(
      _deadline.difference(_now()).inMilliseconds.toDouble(),
    );
  }

  /// 原版 useEffect（`:81-97`）：只有 active 才起表；第一次算出来就是 1 秒
  /// 时根本不起表（`if (updateCountdown() === 1) return`）。
  void _startCountdown() {
    _timer?.cancel();
    _timer = null;
    if (!widget.attempt.active) return;
    if (_tick() == 1) return;
    _timer = Timer.periodic(const Duration(milliseconds: 250), (Timer t) {
      if (!mounted) return;
      if (_tick() == 1) t.cancel();
    });
  }

  /// 刷新一次秒数并返回；只在值变化时 setState（原版比较后复用旧 state）。
  int _tick() {
    final int next = retrySecondsOf(
      _deadline.difference(_now()).inMilliseconds.toDouble(),
    );
    if (next != _seconds && mounted) setState(() => _seconds = next);
    return next;
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final ChatMetrics m = ChatMetricsScope.of(context);
    final RetryAttempt a = widget.attempt;
    final RetryTraceState state = retryRowStateOf(
      attempt: a,
      inFlight: widget.inFlight,
      failed: widget.failed,
    );
    final bool active = a.active;
    // 原版 rc2 `:121` 的 `retrying = active || inFlight`：延迟期与请求在飞都读作「正在重试」。
    final bool retrying = active || widget.inFlight;
    // 原版 `seconds = active ? remainingSeconds : scheduledSeconds`（rc2 `:129`）。
    final int seconds = active ? _seconds : retrySecondsOf(a.delayMs);
    final bool reduce = reduceMotionOf(context);
    // 原版 rc2 `MessageItem.module.css:196-217`：行高不再是 20，而是
    // `min-height: calc(24px + delta)`、标题 13/24；摘要位沿用同一行高（:230-235）。
    final double size = m.secondarySize(13);
    final double rowLine = m.line(24);
    final TextStyle style = DshText.secondary.copyWith(
      color: pal.labelTertiary,
      fontSize: size,
      height: rowLine / size,
    );

    // 读屏公告：整串 status（rc2 `:131,137` 的 visuallyHidden role="status"）。
    final String statusText = retryStatusLine(
      attempt: a,
      state: state,
      seconds: seconds,
    );
    // 可见的两段：标题「{label}（{attempt}/{max}）」+ 圆点 + 倒计时「{seconds}s」。
    final String titleText = retryTitleLine(attempt: a, state: state);
    final String countdownText = retryCountdownLine(seconds);

    Widget decorated(String text) {
      if (!retrying || reduce) return Text(text, style: style, softWrap: true);
      return _ShimmerText(
        text: text,
        style: style,
        shimmer: pal.dark ? _kShimmerDark : _kShimmerLight,
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Semantics(
          liveRegion: true,
          label: statusText,
          child: Align(
          alignment: Alignment.centerLeft,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _open = !_open),
            child: Padding(
              // `.retrySummary { padding: 2px 0; gap: 7px }`
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: <Widget>[
                  // 图标位：原版是 `DisclosureRow` 的 leading（16px 方框 + 6px 间距）；
                  // 字形按失败原因分档（rc2 `:68-72` 的 retryIcon）：
                  // EMPTY_RESPONSE → 警告、failed → 断网、其余 → 在线。
                  SizedBox(
                    width: m.size(16),
                    height: m.size(24),
                    child: Center(
                      child: DshIcon(
                        path: widget.failed || a.failureCode == 'EMPTY_RESPONSE'
                            ? DshIcons.think
                            : DshIcons.think,
                        viewBox: DshIcons.thinkVb,
                        size: m.size(14),
                        color: widget.failed
                            ? (pal.dark ? _kErrorPrimaryDark : _kErrorPrimaryLight)
                            : pal.labelTertiary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Flexible(child: decorated(titleText)),
                  // 2×2 圆点 + 8px（rc2 `.retrySeparator`，MessageItem.module.css:220-228）。
                  Container(
                    width: 2,
                    height: 2,
                    margin: const EdgeInsets.symmetric(horizontal: 8),
                    decoration: BoxDecoration(
                      color: pal.labelCaption,
                      borderRadius: BorderRadius.circular(1),
                    ),
                  ),
                  Flexible(child: decorated(countdownText)),
                  const SizedBox(width: 7),
                  // `.retrySummary::after`：6×6、border-right/bottom 1.5px currentcolor、
                  // 关闭态 rotate(-45deg)、展开态 rotate(45deg)、margin-right: 2px。
                  Padding(
                    padding: const EdgeInsets.only(right: 2),
                    child: Transform.rotate(
                      angle: (_open ? 45 : -45) * math.pi / 180,
                      child: Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          border: Border(
                            right: BorderSide(color: pal.labelTertiary, width: 1.5),
                            bottom: BorderSide(color: pal.labelTertiary, width: 1.5),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        ),
        if (_open) _details(pal, m, a),
      ],
    );
  }

  /// `.retryDetails`：`display: grid; gap: 2px; margin-top: 3px; padding-left: 14px`、
  /// 行高 `calc(18px + secondary-delta)`（`MessageItem.module.css:254-262`）。
  Widget _details(DshPalette pal, ChatMetrics m, RetryAttempt a) {
    final double size = m.secondarySize(13);
    final double line = m.secondaryLine(18);
    final TextStyle labelStyle = DshText.secondary.copyWith(
      color: pal.labelSecondary,
      fontSize: size,
      height: line / size,
    );
    final TextStyle valueStyle = DshText.secondary.copyWith(
      color: pal.labelTertiary,
      fontSize: size,
      height: line / size,
    );
    // 原版 :120 `Math.round(node.delayMs)` 后过 duration.milliseconds。
    final String delayValue = formatMilliseconds(a.delayMs.round());
    final String failureValue = failureMessageOf(a.failureMessage, a.failureCode);
    return Padding(
      padding: const EdgeInsets.only(left: 14, top: 3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text.rich(TextSpan(children: <InlineSpan>[
            TextSpan(text: retryTraceLabel(RetryTraceState.delay), style: labelStyle),
            TextSpan(text: delayValue, style: valueStyle),
          ])),
          const SizedBox(height: 2),
          Text.rich(TextSpan(children: <InlineSpan>[
            TextSpan(text: _kRetryFailure, style: labelStyle),
            TextSpan(text: failureValue, style: valueStyle),
          ])),
        ],
      ),
    );
  }
}

/// 原版 `TextShimmer`（`@deepseek-ai/dsh-client-ui-primitives`）在重试行上的效果：
/// 文字主色不变，一道 `--dsw-alias-label-shimmer` 色的亮带按 CSS
/// `_dsh-row-shimmer-sweep` 的节奏扫过：duration 1.5s、delay .3s、
/// timing-function steps(48,end)、从 translate(-100%) 扫到 translate(100%)
/// （66.6667% 处到位）。Flutter 侧用 `ShaderMask` 把渐变裁到文字上 ——
/// 与仓库内 `ui/running_status.dart:278-281`、`ui/step_process_row.dart:293-365`
/// 同一做法（不是新机制，是同仓库既有的 shimmer 实现）。
///
/// 渐变三段色是 `[文字色, alphaBlend(shimmer, 文字色), 文字色]`：
/// alphaBlend 正是 CSS 里「30%（亮）/ 45%（暗）的 shimmer 色叠在文字色上」的
/// 合成结果，所以带内像素与桌面版同色，而不是随手挑一个高亮色。
class _ShimmerText extends StatefulWidget {
  const _ShimmerText({
    required this.text,
    required this.style,
    required this.shimmer,
  });

  final String text;
  final TextStyle style;
  final Color shimmer;

  @override
  State<_ShimmerText> createState() => _ShimmerTextState();
}

class _ShimmerTextState extends State<_ShimmerText>
    with SingleTickerProviderStateMixin {
  /// 原版总节奏 = delay .3s + sweep 1.5s；这里把首帧延迟放在起播前，
  /// 循环周期仍是 1.5s（CSS 的 animation-delay 只作用于第一次迭代）。
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
  );
  Timer? _delay;

  @override
  void initState() {
    super.initState();
    _delay = Timer(const Duration(milliseconds: 300), () {
      if (mounted) _c.repeat();
    });
  }

  @override
  void dispose() {
    _delay?.cancel();
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final TextStyle style = widget.style;
    final Color base = style.color ?? const Color(0xFF000000);
    final Color band = Color.alphaBlend(widget.shimmer, base);
    return AnimatedBuilder(
      animation: _c,
      builder: (BuildContext context, Widget? child) {
        // 亮带从 -1 扫到 +2 的三倍位移，保证首尾都在画布外
        // （与 ui/running_status.dart:352-366 同口径）。
        final double t = _c.value;
        return ShaderMask(
          blendMode: BlendMode.srcIn,
          shaderCallback: (Rect bounds) => LinearGradient(
            begin: Alignment(-1.0 + 3.0 * t, 0),
            end: Alignment(0.0 + 3.0 * t, 0),
            colors: <Color>[base, band, base],
            stops: const <double>[0.0, 0.5, 1.0],
          ).createShader(bounds),
          child: child,
        );
      },
      child: Text(widget.text, style: style, softWrap: true),
    );
  }
}
