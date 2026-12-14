import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import 'chat_metrics.dart';
import 'motion.dart';

/// 轮末操作卡片：原版 @deepseek-ai/dsh-client-ui-action-cards（client 侧 7 文件）。
///
/// 原版形状（逐条照抄，标注出处）：
///   * ui-action-cards/src/client/Card.tsx:87-92 的 HiddenCardBlock ——
///     Markdown 里隐藏 `action-card` 块：返回 null，块的 JSON 永不显示。
///   * ui-action-cards/src/client/Card.tsx:92-102 的 ActionCardTail —— 只有当「本轮已结束、
///     且以正文收尾（turn-tail 的 closing != null）、且该轮有被受理的提案」
///     时才画卡片；任一条件不成立就返回 null（整块不画）。
///   * ui-action-cards/src/client/Card.tsx:104-127 的 ActionCard 帧：section，aria-label
///     取提案标题，data-action-card 取卡片 id，data-action 取 kind 名；
///     内部要么交给 kind 注册的 Body，要么走 FallbackBody。
///   * ui-action-cards/src/client/Card.tsx:129-160 的 FallbackBody：标题 + 折叠简介 +
///     dismissed / replaced 两个可命名阶段的状态行 + 失败提示行 +
///     未决时右下角「暂不需要」。
///   * ui-action-cards/src/client/Card.tsx:42-66 的 FoldedText：按字素宽度折叠，
///     FOLD_WIDTH = 260（:40），宽字素算 2 宽（:38、:56），超出即截断加省略号（:57）。
///   * × 原引用 `src/client/ProposeRow.tsx:26-42` —— 原版**没有** ProposeRow.tsx
///     （packages/** 全仓 0 命中，检索关键词：ProposeRow / proposeRow），真名待查。
///     原引用按规则保留在下方「待查」条目里，不删。
///   * 尺寸全部取 Card.module.css 的字面 px。
///
/// 数据形状照宿主 `action-cards/src/types.ts`：ActionCardFields(:9) /
/// ActionCardProposal(:17-29) / ActionCardDecision(:31-42) / ActionCardView(:44-48) /
/// ActionCardResult(:50-60)。
/// 折叠语义照 `action-cards/src/projection.ts:103-116` 的 assistant/message 分支。
///
/// 路径缺口（如实记录，不编造）：原引用写 `src/client/...`，但 Card.tsx 在
/// `experimental/client-ui-action-cards/src/client/`（客户端包），
/// types.ts / projection.ts 在 `experimental/action-cards/src/`（宿主包），
/// 两个包不同；下文一律按真实包路径书写。
///
/// 本客户端恒走「kind 没注册 body」那条分支：原版 body 由
/// ui-action-cards/src/client/registry.ts 的 ActionCardRegistry 挂在 cordis 插件生命周期上，
/// 本内核既没有 actionCards 服务也没有任何一种 kind（见报告「阻塞」），
/// 因此 body === undefined 恒成立 —— 这正是原版 Card.tsx:109-127 里
/// 回退分支，不是自造形态。

// ---------------------------------------------------------------- 数据模型

/// kind 自定义的 JSON 字段（原版 action-cards/src/types.ts:9 的 ActionCardFields）。
typedef ActionCardFields = Map<String, Object?>;

/// 被受理的一张卡片（原版 action-cards/src/types.ts:17-29 的 ActionCardProposal）。
@immutable
class ActionCardProposal {
  const ActionCardProposal({
    required this.callId,
    required this.turn,
    required this.action,
    required this.title,
    required this.brief,
    this.details = const <String, Object?>{},
  });

  /// 记录在案的 propose_action 调用 id（原版 callId）。
  final String callId;

  /// 卡片跟随的那一轮（原版 turn）。
  final int turn;

  /// kind 名（原版 action，也就是 propose_action 的 action 参数）。
  final String action;

  /// 卡片标题（原版 title）。
  final String title;

  /// 这张卡做什么，用用户的语言写（原版 brief）。
  final String brief;

  /// kind 自己的字段（原版 details）。
  final ActionCardFields details;
}

/// 一张卡片的最新状态（原版 action-cards/src/types.ts:31-42 的 ActionCardDecision）。
///
/// phase 由 kind 自己定义，dismissed 是共享的；replaced 由投影从日志推导，
/// 从不记录（原版 action-cards/src/projection.ts:103-116 的 assistant/message 分支，
/// 尤其是 :110-113 那段 replaced 推导）。
@immutable
class ActionCardDecision {
  const ActionCardDecision({
    required this.callId,
    required this.action,
    required this.phase,
    this.data,
  });

  final String callId;
  final String action;
  final String phase;

  /// kind 自定义字段（如选定的位置、创建出的包）。
  final ActionCardFields? data;
}

/// 打开会话内的提案与决定，按 call id 索引（原版 action-cards/src/types.ts:44-48 的 ActionCardView）。
@immutable
class ActionCardView {
  const ActionCardView({
    this.proposals = const <String, ActionCardProposal>{},
    this.decisions = const <String, ActionCardDecision>{},
  });

  final Map<String, ActionCardProposal> proposals;
  final Map<String, ActionCardDecision> decisions;
}

/// 用户动作的结果状态（原版 action-cards/src/types.ts:50-60 的四种 status）。
enum ActionCardResultStatus {
  /// 已受理，后台工作自己记录进度。
  accepted,

  /// 现在生效的决定。
  settled,

  /// 什么都没改。
  refused,

  /// 结果丢在卸载中的宿主手里，kind 会在会话重开时对账。
  unconfirmed,
}

/// 用户动作的结果（原版 action-cards/src/types.ts:50-60 的 ActionCardResult）。
@immutable
class ActionCardResult {
  const ActionCardResult(this.status, {this.decision, this.reason});

  final ActionCardResultStatus status;

  /// 仅 [ActionCardResultStatus.settled] 会有。
  final ActionCardDecision? decision;

  /// 仅 refused / unconfirmed 会有。
  final String? reason;
}

/// 发一个用户动作（原版 Card.tsx:23 的 TailInjected.act）。
///
/// 返回 null 表示回执丢了（连接断了），不能据此判定失败 —— 原版
/// Card.tsx:144-147 把「回执丢失」与「拒绝」分成两种文案。
typedef ActionCardAct = Future<ActionCardResult?> Function(
  String callId,
  String verb,
  ActionCardFields? payload,
);

// ---------------------------------------------------------------- 文案

/// 卡片帧、回退体与过程行的文案。
///
/// 逐字照 ui-action-cards/src/client/locales.ts：英文 :2-7，中文（zh）:13-18。
/// 其余 6 种语言（ja/es/fr/de/ru/pt，:24-82）未搬 —— 本客户端只有中文界面，
/// 与 context_meter.dart:277-293 的同口径做法一致。
@immutable
class ActionCardTexts {
  const ActionCardTexts({
    required this.expandBrief,
    required this.collapseBrief,
    required this.dismiss,
    required this.dismissed,
    required this.replaced,
    required this.unavailable,
    required this.transport,
    required this.rowTitle,
    required this.rowPreparing,
    required this.rowRunning,
    required this.rowOk,
    required this.rowError,
    required this.rowStopped,
    required this.rowInspect,
  });

  final String expandBrief;
  final String collapseBrief;
  final String dismiss;
  final String dismissed;
  final String replaced;
  final String unavailable;
  final String transport;
  final String rowTitle;
  final String rowPreparing;
  final String rowRunning;
  final String rowOk;
  final String rowError;
  final String rowStopped;
  final String rowInspect;

  /// 中文（ui-action-cards/src/client/locales.ts:13-18 的 zh 字典）。
  static const ActionCardTexts zh = ActionCardTexts(
    expandBrief: '展开',
    collapseBrief: '收起',
    dismiss: '暂不需要',
    dismissed: '已忽略',
    replaced: '已替换',
    unavailable: '暂时无法执行，请到插件页面查看',
    transport: '暂时无法确认结果，请重新连接并查看卡片状态后再重试',
    rowTitle: '操作卡片',
    rowPreparing: '正在准备卡片',
    rowRunning: '正在提议',
    rowOk: '已提议',
    rowError: '未显示',
    rowStopped: '已中断',
    rowInspect: '查看调用',
  );

  /// 英文（ui-action-cards/src/client/locales.ts:2-7 的 en 字典）。
  static const ActionCardTexts en = ActionCardTexts(
    expandBrief: 'Show more',
    collapseBrief: 'Show less',
    dismiss: 'Not now',
    dismissed: 'Dismissed',
    replaced: 'Replaced',
    unavailable: 'This action is unavailable. Check the plugin in Plugins.',
    transport:
        'Could not confirm the result. Reconnect and check the card before retrying.',
    rowTitle: 'Action card',
    rowPreparing: 'Preparing a card',
    rowRunning: 'Proposing',
    rowOk: 'Proposed',
    rowError: 'Not shown',
    rowStopped: 'Interrupted',
    rowInspect: 'Inspect call',
  );
}

// ---------------------------------------------------------------- 折叠（纯函数）

/// 折叠预算，单位是「拉丁字母宽度」：原版 Card.tsx:40 的 FOLD_WIDTH = 260
/// （注释：约卡片正文两行）。
const int kActionCardFoldWidth = 260;

/// 宽字素判据：原版 Card.tsx:38 的 WIDE_GRAPHEME。
///
/// 覆盖 CJK 汉字、平假名、片假名、谚文，以及 CJK 标点（U+3000-303F）、
/// 全角形式（U+FF00-FF60）与半角全角形式（U+FFE0-FFE6）。
/// 这些字素按拉丁字母两倍宽计算，让中英文折在接近的行数上。
final RegExp _wideGrapheme = RegExp(
  r'^[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}'
  r'\u3000-\u303F\uFF00-\uFF60\uFFE0-\uFFE6]',
  unicode: true,
);

/// 该字素是否算两倍宽（原版 WIDE_GRAPHEME.test）。
bool isWideGrapheme(String grapheme) => _wideGrapheme.hasMatch(grapheme);

/// 按宽度折叠文本；返回 null 表示无需折叠。
///
/// 逐行照原版 Card.tsx:51-60（useMemo 里的预览）与 :61-66 的渲染：
///   1. 先把连续空白压成单个空格并 trim；
///   2. 按字素簇（不是码点）逐个累加宽度，宽字素 2、其余 1；
///   3. 一旦累加后超过预算，就在当前字素之前截断、去掉右侧空白、补省略号。
///
/// 原文永远不改写：展开时渲染的是入参 text 本身。
String? foldedPreview(String text, {int foldWidth = kActionCardFoldWidth}) {
  final String compact = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  final Characters characters = compact.characters;
  int width = 0;
  int index = 0;
  for (final String grapheme in characters) {
    width += isWideGrapheme(grapheme) ? 2 : 1;
    if (width > foldWidth) {
      return '${characters.take(index).string.trimRight()}\u2026';
    }
    index += 1;
  }
  return null;
}

// ---------------------------------------------------------------- 选择（纯函数）

/// 投影里本轮被受理的那张卡；一张都评不出时返回 null。
///
/// 原版 Card.tsx:68-75 的 proposalOf：一轮最多一张卡；万一有多张，取 card id 最小的那张
/// （注释写的就是 the lowest call id is shown）。这里用 compareTo 复刻字符串比较。
ActionCardProposal? proposalOf(ActionCardView? view, int turn) {
  ActionCardProposal? found;
  for (final ActionCardProposal proposal
      in (view?.proposals ?? const <String, ActionCardProposal>{}).values) {
    if (proposal.turn != turn) continue;
    if (found == null || proposal.callId.compareTo(found.callId) < 0) {
      found = proposal;
    }
  }
  return found;
}

/// 某张卡已记录的决定（原版 Card.tsx:77-79 的 decisionOf，Object.hasOwn 语义）。
ActionCardDecision? decisionOf(ActionCardView? view, String callId) {
  final ActionCardView? v = view;
  if (v == null) return null;
  return v.decisions.containsKey(callId) ? v.decisions[callId] : null;
}

/// ActionCardTail 的整块判定（原版 Card.tsx:96-102 的 ActionCardTail）。
///
/// 三个条件同时成立才画：
///   1. 该轮有被受理的提案；
///   2. 该轮已结束（turn.end !== undefined）；
///   3. 该轮以正文收尾（turn.data.get('turn-tail')?.closing != null）。
///
/// 任一不成立就整块不画 —— 包括本内核根本没有 action-card 数据时的常态。
ActionCardProposal? tailProposal({
  required ActionCardView? view,
  required int turn,
  required bool turnEnded,
  required bool turnTailClosing,
}) {
  if (!turnEnded || !turnTailClosing) return null;
  return proposalOf(view, turn);
}

/// 过程行的调用状态（× 原版未见 ProposeRow.tsx:11-18（检索关键词：ProposeRow / stateOf），
/// 真名待查；本枚举的字段语义＝ tool 块 phase 的五个取值）。
enum ProposeRowState {
  /// 参数还没攒齐。
  preparing,

  /// 已经开始跑。
  running,

  /// 调用成功：卡片已提议。
  ok,

  /// 调用失败：卡片没显示。
  error,

  /// 被中断（block.error.code === interrupted）。
  stopped,
}

/// 判定过程行状态（× 原版未见 ProposeRow.tsx:13-18（检索关键词：ProposeRow / stateOf），
/// 真名待查；判据＝ phase 的 preparing / start、errorCode 的 interrupted、isError）。
ProposeRowState proposeRowState({
  required String phase,
  String? errorCode,
  required bool isError,
}) {
  if (phase == 'preparing') return ProposeRowState.preparing;
  if (phase == 'start') return ProposeRowState.running;
  if (errorCode == 'interrupted') return ProposeRowState.stopped;
  return isError ? ProposeRowState.error : ProposeRowState.ok;
}

// ---------------------------------------------------------------- 配色

/// --dsw-alias-bg-layer-1：亮 = neutral-bluish-00，暗 = neutral-bluish-875
/// （design-platform.css:181 / :333）。DshPalette 还没有这一档，按 token 字面值写。
Color _bgLayer1(DshPalette pal) => pal.dark ? DshColors.nb875 : DshColors.nb00;

/// --dsw-alias-interactive-bg-active：亮 rgba(38,49,72,0.1)、
/// 暗 rgba(255,255,255,0.14)（design-platform.css:238 / :390）。
Color _interactiveActive(DshPalette pal) =>
    pal.dark ? const Color(0x24FFFFFF) : const Color(0x1A263148);

/// --dsw-alias-label-shimmer：亮 color-mix(neutral-1000 30%, transparent)、
/// 暗 color-mix(neutral-00 45%, transparent)（design-platform.css:261 / :413）。
Color _labelShimmer(DshPalette pal) =>
    pal.dark ? const Color(0x73FFFFFF) : const Color(0x4D000000);

// ---------------------------------------------------------------- 折叠文本

/// 标题下方那段「超出就折叠」的简介（原版 Card.tsx:42-66 的 FoldedText）。
///
/// 折叠是纯计算，不测量布局（原版注释：fold omitted text without measuring
/// layout）；展开态由本组件的本地状态持有（原版是 useState）。
class FoldedText extends StatefulWidget {
  const FoldedText({
    super.key,
    required this.text,
    required this.expandLabel,
    required this.collapseLabel,
  });

  /// 原文；折叠与否都不改写它。
  final String text;

  /// 展开按钮文案（t('expandBrief')）。
  final String expandLabel;

  /// 收起按钮文案（t('collapseBrief')）。
  final String collapseLabel;

  @override
  State<FoldedText> createState() => _FoldedTextState();
}

class _FoldedTextState extends State<FoldedText> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final String? preview = foldedPreview(widget.text);
    final String shown = _expanded || preview == null ? widget.text : preview;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        // .text：margin 8px 0 0；font-size 13px；line-height 1.7；
        // white-space pre-wrap；overflow-wrap anywhere；color label-secondary
        // （Card.module.css:4）
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            shown,
            style: TextStyle(
              fontSize: 13,
              height: 1.7,
              color: pal.labelSecondary,
            ),
          ),
        ),
        if (preview != null)
          // .toggle：margin 8px 0 0；padding-inline 0；height auto；
          // min-height 24px；font-size 12px（Card.module.css:5）
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: _GhostButton(
              pal: pal,
              text: _expanded ? widget.collapseLabel : widget.expandLabel,
              dense: true,
              tall: true,
              onTap: () => setState(() => _expanded = !_expanded),
            ),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------- 卡片帧

/// 一张轮末卡片（原版 Card.tsx:104-127 的 ActionCard）。
///
/// 原版返回 section（className css.card、aria-label 取标题、
/// data-action-card 取 callId、data-action 取 action），内容来自 kind 注册的
/// body，没注册就走 FallbackBody。本客户端没有 kind（见文件头注释），恒走回退体。
class ActionCard extends StatelessWidget {
  const ActionCard({
    super.key,
    required this.proposal,
    required this.act,
    this.decision,
    this.sessionId = '',
    this.texts = ActionCardTexts.zh,
  });

  final ActionCardProposal proposal;
  final ActionCardDecision? decision;

  /// 卡片所属会话 id（原版 sessionId，回退体用不到，保留同一份数据通道）。
  final String sessionId;

  /// 发用户动作。
  final ActionCardAct act;

  final ActionCardTexts texts;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    // 原版把动作绑到本卡的 card id（Card.tsx:114 的 send → act(proposal.cardId, verb, payload)）。
    Future<ActionCardResult?> send(String verb, ActionCardFields? payload) =>
        act(proposal.callId, verb, payload);
    return Semantics(
      container: true,
      // aria-label 取 proposal.title（Card.tsx:124）。
      label: proposal.title,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 16),
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          // .card：margin 16px 0；border 0.5px solid border-l2；
          // border-radius radius-lg（16）；overflow hidden；background bg-layer-1
          // （Card.module.css:1）
          color: _bgLayer1(pal),
          borderRadius: BorderRadius.circular(DshRadius.lg),
          border: Border.all(color: pal.borderL2, width: 0.5),
        ),
        child: FallbackBody(
          proposal: proposal,
          decision: decision,
          act: send,
          texts: texts,
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- 回退体

/// 该 kind 在本浏览器里没注册 body 时的卡片正文。
///
/// 原版 Card.tsx:129-160 的 FallbackBody：标题 + 折叠简介；dismissed /
/// replaced 两个阶段显示状态行；失败显示提示行；未决卡片右下角给「暂不需要」。
class FallbackBody extends StatefulWidget {
  const FallbackBody({
    super.key,
    required this.proposal,
    required this.act,
    this.decision,
    this.texts = ActionCardTexts.zh,
  });

  final ActionCardProposal proposal;
  final ActionCardDecision? decision;
  final Future<ActionCardResult?> Function(String verb, ActionCardFields? payload)
      act;
  final ActionCardTexts texts;

  @override
  State<FallbackBody> createState() => _FallbackBodyState();
}

class _FallbackBodyState extends State<FallbackBody> {
  /// 回退体能命名的阶段（原版 Card.tsx:130 的 NAMED_PHASES）；其它 kind 阶段
  /// 只留摘要。
  static const Map<String, String> _namedPhases = <String, String>{
    'dismissed': 'dismissed',
    'replaced': 'replaced',
  };

  bool _pending = false;
  String? _error;

  Future<void> _dismiss() async {
    setState(() {
      _pending = true;
      _error = null;
    });
    try {
      final ActionCardResult? result = await widget.act('dismiss', null);
      if (!mounted) return;
      if (result == null) {
        // 回执丢了：不能据此判定失败（Card.tsx:144-147，result === undefined 分支）。
        setState(() => _error = widget.texts.transport);
      } else if (result.status == ActionCardResultStatus.refused ||
          result.status == ActionCardResultStatus.unconfirmed) {
        setState(() => _error = widget.texts.unavailable);
      }
    } catch (_) {
      // 连接错不等于失败；重放会补上持久决定（Card.tsx:148-150 的 catch）。
      if (!mounted) return;
      setState(() => _error = widget.texts.transport);
    } finally {
      if (mounted) setState(() => _pending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final ActionCardDecision? decision = widget.decision;
    final String? phaseKey =
        decision == null ? null : _namedPhases[decision.phase];
    final String? phaseText = phaseKey == null
        ? null
        : (phaseKey == 'dismissed'
            ? widget.texts.dismissed
            : widget.texts.replaced);
    return Padding(
      // .body：padding 12px 20px 20px（Card.module.css:2）
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          // summary 的首行是 strong（Card.tsx:116）
          // .title：display block；font-size 16px；font-weight 500；
          // line-height 1.5；overflow-wrap anywhere（Card.module.css:3）
          Text(
            widget.proposal.title,
            style: TextStyle(
              fontSize: 16,
              height: 1.5,
              fontWeight: FontWeight.w500,
              color: pal.labelPrimary,
            ),
          ),
          FoldedText(
            text: widget.proposal.brief,
            expandLabel: widget.texts.expandBrief,
            collapseLabel: widget.texts.collapseBrief,
          ),
          if (phaseText != null) _StatusLine(pal: pal, text: phaseText),
          if (_error != null) _StatusLine(pal: pal, text: _error!),
          // 未决（没有任何决定）才给「暂不需要」（Card.tsx:157-159）。
          if (decision == null)
            Padding(
              // .footer：display flex；align-items center；
              // justify-content flex-end；gap 12px；margin-top 12px
              padding: const EdgeInsets.only(top: 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  _GhostButton(
                    pal: pal,
                    text: widget.texts.dismiss,
                    disabled: _pending,
                    onTap: _pending ? null : () => unawaited(_dismiss()),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 状态/提示行：.status 的 margin 12px 0 0；font-size 12px；line-height 1.6；
/// color label-secondary（Card.module.css:6）。
///
/// 原版分别是 role=status 与 role=alert（Card.tsx:155-156）；这里统一用
/// liveRegion，读屏会把它念出来。
class _StatusLine extends StatelessWidget {
  const _StatusLine({required this.pal, required this.text});

  final DshPalette pal;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Semantics(
        container: true,
        liveRegion: true,
        child: Text(
          text,
          style: TextStyle(
            fontSize: 12,
            height: 1.6,
            color: pal.labelSecondary,
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- 轮末挂载点

/// 轮末卡片挂载点（原版 Card.tsx:92-102 的 ActionCardTail）。
///
/// 原版由 conversation.chat.turnTail 槽在回合结束后调用一次；移动端由
/// chat_page 在「本轮收尾的助手行」之后调用（接线见报告）。
/// 三个条件任缺其一就返回空盒子 —— 与原版返回 null 等价。
class ActionCardTail extends StatelessWidget {
  const ActionCardTail({
    super.key,
    required this.turn,
    required this.turnEnded,
    required this.turnTailClosing,
    required this.act,
    this.view,
    this.sessionId = '',
    this.texts = ActionCardTexts.zh,
  });

  /// 投影值；本内核没有 actionCards 投影，常态是 null。
  final ActionCardView? view;

  /// 卡片所跟随的轮次号。
  final int turn;

  /// 该轮是否已 turn/end（原版 turn.end !== undefined）。
  final bool turnEnded;

  /// 该轮是否以正文收尾（原版 turn-tail.closing != null）。
  final bool turnTailClosing;

  final ActionCardAct act;
  final String sessionId;
  final ActionCardTexts texts;

  @override
  Widget build(BuildContext context) {
    final ActionCardProposal? proposal = tailProposal(
      view: view,
      turn: turn,
      turnEnded: turnEnded,
      turnTailClosing: turnTailClosing,
    );
    if (proposal == null) return const SizedBox.shrink();
    return ActionCard(
      proposal: proposal,
      decision: decisionOf(view, proposal.callId),
      act: act,
      sessionId: sessionId,
      texts: texts,
    );
  }
}

// ---------------------------------------------------------------- 过程行

/// propose_action 调用的一行过程摘要。
/// × 原版未见此文件：`ProposeRow.tsx` 在 deepseek-harness/packages/** 全仓 0 命中
/// （检索关键词：ProposeRow / proposeRow / ProposeRow.module.css），真名待查；
/// 在查清前本文件与该实现的原版对应关系不可核对。
///
/// 只有被拒绝的调用可展开，用来解释「为什么回答后面没有卡片」。
/// 注意：本内核没有 propose_action 工具（见报告「阻塞」），这一行目前不会出现，
/// 保留实现是为了与 tool.call.toolview 的注册形状对齐。
class ProposeActionRow extends StatefulWidget {
  const ProposeActionRow({
    super.key,
    required this.phase,
    required this.title,
    required this.texts,
    this.errorCode,
    this.isError = false,
    this.reason = '',
    this.onInspect,
  });

  /// 调用阶段（原版 props.phase：preparing / start / result）。
  final String phase;

  /// 卡片标题（原版从已记录参数里读 args.text('title')）。
  final String title;

  /// 失败原因（原版：结果块的文本块按行拼接）。
  final String reason;

  /// 是否失败（原版 props.block.isError）。
  final bool isError;

  /// 错误码；interrupted 表示被中断（原版 props.block.error?.code）。
  final String? errorCode;

  /// 「查看调用」回调；为空时不画该按钮（原版 inspect 可选）。
  final VoidCallback? onInspect;

  final ActionCardTexts texts;

  @override
  State<ProposeActionRow> createState() => _ProposeActionRowState();
}

class _ProposeActionRowState extends State<ProposeActionRow> {
  bool _expanded = false;

  ProposeRowState get _state => proposeRowState(
        phase: widget.phase,
        errorCode: widget.errorCode,
        isError: widget.isError,
      );

  /// 运行态：preparing 或 running（× 原版未见 ProposeRow.tsx:35（检索关键词：ProposeRow），
/// 真名待查）。
  bool get _running =>
      _state == ProposeRowState.preparing || _state == ProposeRowState.running;

  String get _stateLabel {
    switch (_state) {
      case ProposeRowState.preparing:
        return widget.texts.rowPreparing;
      case ProposeRowState.running:
        return widget.texts.rowRunning;
      case ProposeRowState.ok:
        return widget.texts.rowOk;
      case ProposeRowState.error:
        return widget.texts.rowError;
      case ProposeRowState.stopped:
        return widget.texts.rowStopped;
    }
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    // 原版 open={expanded && reason !== ''}、expandable={reason !== ''}、
    // expandOnRowClick、keepContentWhenOpen（× 原版未见 ProposeRow.tsx:36-37
    // （检索关键词：ProposeRow / expandOnRowClick），真名待查）。
    final bool expandable = widget.reason.isNotEmpty;
    final bool open = _expanded && expandable;
    final double rowLine = metrics.line(24);
    final double leading = metrics.size(16);
    final double glyph = metrics.size(14);
    final double titleSize = metrics.secondarySize(13);
    final TextStyle titleStyle = DshText.secondary.copyWith(
      color: pal.labelTertiary,
      fontSize: titleSize,
      height: rowLine / titleSize,
    );
    final TextStyle summaryStyle = TextStyle(
      fontSize: 12,
      height: 1.5,
      color: pal.labelTertiary,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          // expandOnRowClick：可展开时整行是展开目标
          // （× 原版未见 ProposeRow.tsx:36（检索关键词：ProposeRow），真名待查）。
          onTap:
              expandable ? () => setState(() => _expanded = !_expanded) : null,
          child: SizedBox(
            height: rowLine,
            child: Row(
              children: <Widget>[
                _Leading(pal: pal, open: open, size: leading, glyph: glyph),
                const SizedBox(width: 6),
                // .title：字号 secondary、行高 24px + delta
                // （ui-primitives DisclosureRow.module.css:104-109）
                _Shimmer(
                  pal: pal,
                  enabled: _running,
                  child: Text(widget.texts.rowTitle, style: titleStyle),
                ),
                const SizedBox(width: 8),
                // .summary：margin-left 8px；display flex；align-items center；
                // gap 8px；min-width 0；color inherit；font-size 12px
                // （× 原版未见 ProposeRow.module.css:2（检索关键词：ProposeRow），
                // 真名待查）；keepContentWhenOpen 时展开也留着。
                Expanded(
                  child: Row(
                    children: <Widget>[
                      Text(_stateLabel, style: summaryStyle),
                      const SizedBox(width: 8),
                      Expanded(
                        // .title：overflow hidden；text-overflow ellipsis；
                        // white-space nowrap（× 原版未见 ProposeRow.module.css:4，真名待查）
                        child: Text(
                          widget.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: summaryStyle,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        if (open) ...<Widget>[
          Padding(
            // .reason：margin 8px 0；padding 12px；border-radius radius-lg(16)；
            // background bg-layer-1；color label-secondary；white-space pre-wrap；
            // font-size 12px（× 原版未见 ProposeRow.module.css:5，真名待查）
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: _bgLayer1(pal),
                borderRadius: BorderRadius.circular(DshRadius.lg),
              ),
              child: Text(
                widget.reason,
                style: DshText.caption.copyWith(color: pal.labelSecondary),
              ),
            ),
          ),
          if (widget.onInspect != null)
            // .inspect：align-self flex-start；border none；padding 4px 0；
            // background transparent；color link；font inherit；font-size 12px
            // （× 原版未见 ProposeRow.module.css:6，真名待查）
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onInspect,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(
                  widget.texts.rowInspect,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.5,
                    color: pal.businessPrimary,
                  ),
                ),
              ),
            ),
        ],
      ],
    );
  }
}

/// 行首图标位：展开时是向上箭头，收起时是 apps-add
/// （× 原版未见 ProposeRow.tsx:35（检索关键词：ProposeRow），真名待查：
/// 原注说此处传 icon 为 IconAppsAddOutlineRegular 的 14px 实例，
/// 展开态由 DisclosureRow 换成 chevron-up）。
///
/// 原版 apps-add 是品牌图标集里的「三块入口 + 加号」；本仓库图标表
/// （dsh/icons.dart、assets/plugin/icons.json）没有这一枚，用 Material 的
/// Icons.apps 近似，尺寸仍按 14（DisclosureRow.module.css:71-74）。
class _Leading extends StatelessWidget {
  const _Leading({
    required this.pal,
    required this.open,
    required this.size,
    required this.glyph,
  });

  final DshPalette pal;
  final bool open;
  final double size;
  final double glyph;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: Center(
        child: open
            ? Icon(Icons.keyboard_arrow_up, size: glyph, color: pal.labelSecondary)
            : Icon(Icons.apps, size: glyph, color: pal.labelTertiary),
      ),
    );
  }
}

// ---------------------------------------------------------------- 控件

/// 文本扫光：原版 TextShimmer（ui-primitives）在 running 时叠一层被移动遮罩
/// 裁剪的副本（TextShimmer.module.css:34-67：1.5s、延时 0.3s、
/// steps(48, end)、无限循环）。
///
/// Flutter 的等价做法是同一段文字画两遍：底下一层正常色，上面一层 shimmer 色，
/// 用移动的线性渐变作遮罩（ShaderMask + srcIn）。
/// 差异：CSS 用的是 mask-image 加双层反向位移，这里的单层渐变在时间轴上是近似
/// （不影响任何静态像素，且 prefers-reduced-motion 同样直接关掉）。
class _Shimmer extends StatefulWidget {
  const _Shimmer({
    required this.pal,
    required this.enabled,
    required this.child,
  });

  final DshPalette pal;
  final bool enabled;
  final Widget child;

  @override
  State<_Shimmer> createState() => _ShimmerState();
}

class _ShimmerState extends State<_Shimmer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
  );

  @override
  void initState() {
    super.initState();
    if (widget.enabled) _controller.repeat();
  }

  @override
  void didUpdateWidget(covariant _Shimmer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.enabled && !oldWidget.enabled) {
      _controller.repeat();
    } else if (!widget.enabled && oldWidget.enabled) {
      _controller.stop();
      _controller.value = 0;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled || reduceMotionOf(context)) return widget.child;
    return AnimatedBuilder(
      animation: _controller,
      builder: (BuildContext context, Widget? child) {
        final double travel = -1.0 + 2.0 * _controller.value;
        return Stack(
          clipBehavior: Clip.hardEdge,
          children: <Widget>[
            child!,
            ShaderMask(
              blendMode: BlendMode.srcIn,
              shaderCallback: (Rect bounds) => LinearGradient(
                begin: Alignment(travel - 1.0, 0),
                end: Alignment(travel + 1.0, 0),
                colors: <Color>[
                  const Color(0x00FFFFFF),
                  _labelShimmer(widget.pal),
                  const Color(0x00FFFFFF),
                ],
                stops: const <double>[0.0, 0.5, 1.0],
              ).createShader(bounds),
              child: child,
            ),
          ],
        );
      },
      child: widget.child,
    );
  }
}

/// 幽灵按钮（原版 ui-primitives 的 Button variant=ghost size=sm）。
///
/// 尺寸取 Button.module.css：.sm 是 height 28px、font-size 12px、
/// line-height 18px、padding 0 10px、border-radius radius-sm（8）（:28-34），
/// 底色透明、文字 label-primary（:11-14），hover 底色 interactive-bg-hover、
/// 按下 interactive-bg-active（:46-53），禁用时 0.4 不透明度（:18-21）。
/// tall 对应 Card.module.css:5 给折叠开关的 height auto、min-height 24px。
class _GhostButton extends StatefulWidget {
  const _GhostButton({
    required this.pal,
    required this.text,
    required this.onTap,
    this.disabled = false,
    this.dense = false,
    this.tall = false,
  });

  final DshPalette pal;
  final String text;
  final VoidCallback? onTap;
  final bool disabled;

  /// 折叠开关：padding-inline 0。
  final bool dense;

  /// 折叠开关：height auto、min-height 24px。
  final bool tall;

  @override
  State<_GhostButton> createState() => _GhostButtonState();
}

class _GhostButtonState extends State<_GhostButton> {
  bool _hover = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final bool active = _hover || _pressed;
    final Color background = _pressed
        ? _interactiveActive(pal)
        : (active ? pal.interactiveHover : Colors.transparent);
    return Semantics(
      container: true,
      button: true,
      label: widget.text,
      enabled: !widget.disabled,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown:
              widget.disabled ? null : (_) => setState(() => _pressed = true),
          onTapUp:
              widget.disabled ? null : (_) => setState(() => _pressed = false),
          onTapCancel:
              widget.disabled ? null : () => setState(() => _pressed = false),
          onTap: widget.disabled ? null : widget.onTap,
          child: Opacity(
            opacity: widget.disabled ? 0.4 : 1,
            child: Container(
              height: widget.tall ? null : 28,
              constraints:
                  widget.tall ? const BoxConstraints(minHeight: 24) : null,
              padding: EdgeInsets.symmetric(horizontal: widget.dense ? 0 : 10),
              decoration: BoxDecoration(
                color: background,
                borderRadius: BorderRadius.circular(DshRadius.sm),
              ),
              child: Center(
                widthFactor: 1,
                child: Text(
                  widget.text,
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
