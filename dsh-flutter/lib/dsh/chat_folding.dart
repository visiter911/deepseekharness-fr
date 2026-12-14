/// 收起时机 + 收起后显示的回复（批次 W1Chat）。
///
/// 对应原版两条设置（`chat-settings.ts:12-33`）：
///   * 工作步骤收起时机 `ui-chat.collapseTiming` = `completion` / `next-input`
///     （默认 `completion`，`chat-settings.ts:15-21`）；
///   * 收起后显示的回复 `ui-chat.foldedReplies` = `all` / `final`
///     （默认 `all`，`chat-settings.ts:27-33`）。
///
/// 折叠规则逐条照抄 `ChatNodeSeat.tsx:72-91`：
///   * `replyRow`：`keepReplies && assistant-step && groupPart !== 'reasoning'
///     && hasAssistantReplyContent` —— 全部回复档时，回复行留在折叠窗口之外；
///   * `processAnswer`：`!liveProcess && groupPart !== 'reasoning' && assistant-step
///     && data.step === spec.answerStep` —— 仅最终回答档时，最终回答**也**折进去；
///   * `processMember`：`anchorSeq >= processStartSeq && (live || answerAnchorSeq === null
///     || anchorSeq < answerAnchorSeq || (reasoning && step === answerStep))`。
///
/// 本端答复边界：手机内核不发 `assistant/live-chunk` 的块序，无法逐块取
/// `answerAnchorSeq`；退一是「本轮最后一条有正文的 assistant 行」，与既有的
/// 轮末动作行判据同一个（`chat_page.dart` 的 `_isTurnTail`，对应原版
/// `turn-tail.ts:70-76` 的 `finalized.findLast(hasText)`）。
library;

import 'chat_process_seat.dart' show CollapseTiming, FoldedReplies;
import 'models.dart' show ChatRow, ChatRowKind;
import 'process_groups.dart' show isProcessMember;

/// 一轮里哪些行属于「折叠窗口」（原版 `processMember` / `replyRow` / `processAnswer`）。
class TurnFoldWindow {
  const TurnFoldWindow({
    required this.processMemberIds,
    required this.keptReplyIds,
  });

  /// 折起来会被藏掉的行 id（原版 `processMember`）。
  final Set<String> processMemberIds;

  /// 全部回复档下**留在窗口之外**的回复行 id（原版 `replyRow`）。
  final Set<String> keptReplyIds;

  bool hides(String rowId) =>
      processMemberIds.contains(rowId) && !keptReplyIds.contains(rowId);

  @override
  String toString() => 'TurnFoldWindow(members: ${processMemberIds.length}, '
      'keptReplies: ${keptReplyIds.length})';
}

/// 算出本轮折叠窗口（原版 `ChatNodeSeat.tsx:72-91`）。
///
/// [rows] 是本轮的全部行；[processStartIndex] 是「过程窗口起点」在本轮行里的下标
/// （原版 `processStartSeq`，取 `turn/start` 之后的第一条过程证据，见
/// `turn-process.ts:198-207`）。手机端用「第一条过程行」近似。
TurnFoldWindow turnFoldWindow(
  List<ChatRow> rows, {
  required FoldedReplies foldedReplies,
  required int processStartIndex,
}) {
  final keepReplies = foldedReplies == FoldedReplies.all;
  final Set<String> members = <String>{};
  final Set<String> kept = <String>{};
  // answerAnchorSeq 的近似：本轮最后一条有正文的 assistant 行的下标。
  int answerIndex = -1;
  for (int i = rows.length - 1; i >= 0; i--) {
    if (rows[i].kind == ChatRowKind.assistant && rows[i].text.trim().isNotEmpty) {
      answerIndex = i;
      break;
    }
  }
  for (int i = 0; i < rows.length; i++) {
    final ChatRow row = rows[i];
    if (i < processStartIndex) continue;
    final bool isReply = row.kind == ChatRowKind.assistant && row.text.trim().isNotEmpty;
    if (isReply) {
      // 原版 `ChatNodeSeat.tsx:81-88`：keepReplies 时回复行是 replyRow —— 它留在
      // 折叠窗口之外。但 replyRow 与 processMember 是**互斥**的两个角色（`:85-91`
      // 的 processMember 带 `!replyRow`），所以这里不加进 processMemberIds，
      // 也不登记成「被藏」。
      if (keepReplies) {
        kept.add(row.id);
        continue;
      }
      // 仅最终回答档：`processAnswer`（step === answerStep）也折进去。
      if (i == answerIndex) {
        members.add(row.id);
        continue;
      }
      // 非最终答复（中间回复）一律随过程一起收起（README.zh.md:151）。
      members.add(row.id);
      continue;
    }
    // 由于「回复行」已在上面的 isReply 分支处理，这里剩下的就是过程成员：
    // 工具行、思考行（原版 groupPart === 'reasoning'，ChatNodeSeat.tsx:91）、
    // 压缩卡、变更卡 —— 与 `isProcessMember` 同一张表（process_groups.dart:217-234）。
    if (isProcessMember(row.kind) || row.kind == ChatRowKind.reasoning) {
      members.add(row.id);
    }
  }
  return TurnFoldWindow(processMemberIds: members, keptReplyIds: kept);
}

/// 收起时机（原版 `ChatGroupSeat.tsx:141,166,180-183` 的 `deferCollapse`）。
///
///   * `completion`：本轮一结束就收起（原版 `foldCompletedTurns` + 立即折叠）；
///   * `next-input`：**最新一轮**保持展开，直到下一轮输入到达才收起
///     （`ChatGroupSeat.tsx:166` 的 `deferCompletedTurns = collapseTiming === 'next-input'`
///     与 `:141` 的 `deferCollapse = bottom === true && props.deferCollapse`）。
///
/// [isLatestTurn] 表示该轮是不是本轮对话的最后一轮（原版 `bottom` 的等价的
/// 「该轮仍在尾部」判据，`chat_page.dart` 的 `_isTurnTail` 同口径）。
bool foldNow({
  required CollapseTiming collapseTiming,
  required bool isLatestTurn,
}) => collapseTiming == CollapseTiming.completion || !isLatestTurn;

/// 读者选择在某一轮上的落地（原版 `stores.ts:54-59` 的 `setTurnProcessOpen`）。
///
/// 原版按键是「轮 + 答案步」：同一轮换了答案步就回到默认开合（`stores.ts:36-44`）。
class TurnProcessChoices {
  final Map<int, int> _answerStep = <int, int>{};
  final Map<int, bool> _open = <int, bool>{};

  /// 该轮该答案步的开合；没存过返回 null（交给调用方用默认值）。
  bool? storedOpen(int turn, int answerStep) => _answerStep[turn] == answerStep ? _open[turn] : null;

  /// 记下读者选择；`stores.ts:54-59` 的 `{turn, answerStep}` 或
  /// `{turn, answerStep, collapsed: true}`。
  void set(int turn, int answerStep, {required bool open}) {
    _answerStep[turn] = answerStep;
    _open[turn] = open;
  }

  int get length => _open.length;
}
