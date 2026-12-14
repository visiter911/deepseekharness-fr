/// ask_user_question 已回答转录卡（卡片本体 + 行摘要/状态的推导）。
///
/// 原版三段：
///   1. 行渲染（toolviews/ask-question-row.tsx:150-186 的 answeredPresentation、
///      :177-186 的 answeredSummary 兜底、:124-148 的 pairAnswers 配对）；
///   2. 卡片（components/AskQuestionCard.tsx:11-39 的 answered / unanswered 两支，
///      几何见 AskQuestionCard.module.css:1-67）；
///   3. 行上的「查看回答」按钮（components/QuestionToolRow.tsx:39-43，
///      几何见 QuestionToolRow.module.css:1-31）。
///
/// 文案（dsh-client-ui-conversation/src/client/locales.ts）：
///   * ask.answered = {answered}/{total} 已回答（:317）；
///   * ask.skipped = 未回答（:318）；
///   * ask.review = 查看回答（:310）；
///   * 四档结论 ask.cancelled / cancelledDetail / interrupted / interruptedDetail
///     （:312-316）。
///
/// 本内核的数据面：engine.cc:7160-7163 把答案整体放进结果文本
/// （out.text = answers.dump()，即 {answers:[{id,selected,custom?}]}），
/// 所以**已作答**这一支数据完整，可正常出转录卡；
/// 「仍可作答 / 已结束 / 已取消 / 已中断」四支依赖 userQuestions 投影与 inbox
/// 队列（原版 useProjection，:224-241），内核没有对应投影面，
/// 这四支不会被选中（见报告「阻塞」一节）。
library;

import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import 'chat_metrics.dart';

/// 一个问题的选项（原版 AskUserQuestionOption，ask-question-row.tsx:78-89）。
@immutable
class AskQuestionOption {
  const AskQuestionOption({required this.label, this.description});

  final String label;
  final String? description;
}

/// 一个问题（原版 AskUserQuestionItem，ask-question-row.tsx:98-121 的收窄）。
@immutable
class AskQuestionItem {
  const AskQuestionItem({
    required this.id,
    required this.question,
    this.header,
    this.detail,
    this.options,
    this.multiSelect = false,
  });

  final String id;
  final String question;
  final String? header;
  final String? detail;
  final List<AskQuestionOption>? options;

  /// 工具 schema 里写的是 snake_case 的 multi_select（:116-117）。
  final bool multiSelect;
}

/// 一条答案（原版 AskUserQuestionAnswerItem，ask-question-row.tsx:47-65）。
@immutable
class AskQuestionAnswer {
  const AskQuestionAnswer({
    required this.id,
    required this.selected,
    this.custom,
  });

  final String id;
  final List<String> selected;
  final String? custom;

  /// 这一条是否算「已回答」（:163）：有选中项，或 custom 非空。
  bool get answeredByUser =>
      selected.isNotEmpty || (custom != null && custom != '');
}

/// 一对问答（原版 AnsweredQuestion，ask-question-row.tsx:19-23）。
@immutable
class AnsweredQuestion {
  const AnsweredQuestion({
    required this.question,
    required this.answers,
  });

  final AskQuestionItem question;

  /// 选中的 label 按序 + custom（custom 为空串时不追加，:141-144）。
  final List<String> answers;
}

/// 转录卡数据（原版 AskQuestionCardModel 的两支，AskQuestionCard.tsx:11-39）。
@immutable
class AskQuestionCardModel {
  const AskQuestionCardModel({
    required this.answered,
    this.answeredQuestions,
    this.unansweredQuestions,
    this.skippedLabel,
    this.verdict,
  });

  /// 已作答一支（AskQuestionCard.tsx:24-38）。
  final bool answered;

  /// 已作答时的一对对问答；未作答时为 null。
  final List<AnsweredQuestion>? answeredQuestions;

  /// 未作答时的问题清单；已作答时为 null。
  final List<AskQuestionItem>? unansweredQuestions;

  /// 已作答一支的「未回答」占位文案（ask.skipped）。
  final String? skippedLabel;

  /// 未作答一支的结论句（cancelledDetail / interruptedDetail 等）。
  final String? verdict;
}

/// 工具名（原版 toolview 的注册键，read-image-row.tsx:58 同款）。
const String kAskUserQuestionTool = 'ask_user_question';

/// 文案常量（locales.ts:305-318 的 zh 值）。
class AskLocale {
  AskLocale._();

  /// ask.rowTitle（:305）。
  static const String rowTitle = '提问';

  /// ask.answered（:317）。
  static String answered(int answered, int total) => '$answered/$total 已回答';

  /// ask.skipped（:318）。
  static const String skipped = '未回答';

  /// ask.review（:310）。
  static const String review = '查看回答';

  /// ask.cancelled / cancelledDetail（:313-314）。
  static const String cancelled = '已取消';
  static const String cancelledDetail = '本轮已取消，未提交回答';

  /// ask.interrupted / interruptedDetail（:315-316）。
  static const String interrupted = '已中断';
  static const String interruptedDetail = '本轮已中断，未提交回答';
}
/// 解析 JSON，失败返回 null（原版 parseJson，ask-question-row.tsx:38-44）。
Object? _parseJson(String text) {
  try {
    return jsonDecode(text);
  } catch (_) {
    return null;
  }
}

/// 问题清单（原版 questionEntries，ask-question-row.tsx:98-121）。
///
/// 任一条目不合法、id 重复、或清单为空，整份返回 null —— 原版就是用
/// 「配对是否可靠」来决定要不要出转录卡（:92-97 的注释）。
/// 展示字段（header/detail/options）坏了只丢字段、不废整条（:110-118）。
List<AskQuestionItem>? askQuestionItems(String argsJson) {
  final parsed = _parseJson(argsJson);
  if (parsed is! Map) return null;
  final raw = parsed['questions'];
  if (raw is! List || raw.isEmpty) return null;
  final out = <AskQuestionItem>[];
  final ids = <String>{};
  for (final item in raw) {
    if (item is! Map) return null;
    final id = item['id'];
    final question = item['question'];
    if (id is! String || question is! String || ids.contains(id)) return null;
    ids.add(id);
    final options = _optionEntries(item['options']);
    out.add(
      AskQuestionItem(
        id: id,
        question: question,
        header: item['header'] is String ? item['header'] as String : null,
        detail: item['detail'] is String ? item['detail'] as String : null,
        options: options,
        multiSelect: item['multi_select'] == true,
      ),
    );
  }
  return out;
}

/// 选项清单（原版 optionEntries，ask-question-row.tsx:78-89）：
/// 任一条目不是对象或缺 label，整份放弃。
List<AskQuestionOption>? _optionEntries(Object? value) {
  if (value is! List) return null;
  final out = <AskQuestionOption>[];
  for (final option in value) {
    if (option is! Map) return null;
    final label = option['label'];
    if (label is! String) return null;
    out.add(
      AskQuestionOption(
        label: label,
        description:
            option['description'] is String ? option['description'] as String : null,
      ),
    );
  }
  return out;
}

/// 答案批次（原版 answerEntries，ask-question-row.tsx:47-65）。
///
/// 结果文本就是这些进度：{answers:[{id,selected,custom?}]}。
/// 任一条目不合法即整份放弃（不做部分渲染）。
List<AskQuestionAnswer>? askAnswerEntries(String resultText) {
  final parsed = _parseJson(resultText);
  if (parsed is! Map) return null;
  final answers = parsed['answers'];
  if (answers is! List) return null;
  final out = <AskQuestionAnswer>[];
  for (final answer in answers) {
    if (answer is! Map) return null;
    final id = answer['id'];
    if (id is! String) return null;
    final selected = answer['selected'];
    if (selected is! List) return null;
    if (!selected.every((e) => e is String)) return null;
    final custom = answer['custom'];
    if (custom != null && custom is! String) return null;
    out.add(
      AskQuestionAnswer(
        id: id,
        selected: selected.cast<String>(),
        custom: custom as String?,
      ),
    );
  }
  return out;
}

/// 按回显的稳定 id 配对（原版 pairAnswers，ask-question-row.tsx:124-148）。
///
/// 条数不等、id 重复、或任一条问题缺答案，整份返回 null（转录卡不出，
/// 只留摘要计数）。
List<AnsweredQuestion>? askPairAnswers(
  List<AskQuestionItem> questions,
  List<AskQuestionAnswer> answers,
) {
  if (questions.length != answers.length) return null;
  final byId = <String, AskQuestionAnswer>{};
  for (final answer in answers) {
    if (byId.containsKey(answer.id)) return null;
    byId[answer.id] = answer;
  }
  final paired = <AnsweredQuestion>[];
  for (final question in questions) {
    final answer = byId[question.id];
    if (answer == null) return null;
    final lines = <String>[
      ...answer.selected,
      if (answer.custom != null && answer.custom != '') answer.custom!,
    ];
    paired.add(AnsweredQuestion(question: question, answers: lines));
  }
  return paired;
}

/// 已回答计数（原版 answeredPresentation 的 answered，:163 与 answeredSummary 的
/// 同一条判据，:182-184）：有选中项或 custom 非空即算 answered。
int askAnsweredCount(List<AskQuestionAnswer> answers) =>
    answers.where((a) => a.answeredByUser).length;

/// 行摘要（原版 answeredPresentation 的 summary，:166；文案 :317）。
String askAnsweredSummary(List<AskQuestionAnswer> answers) =>
    AskLocale.answered(askAnsweredCount(answers), answers.length);

/// 整条已作答行的派生物：摘要 + 转录卡（原版 answeredPresentation，:158-174）。
({String summary, AskQuestionCardModel? transcript}) askAnsweredPresentation(
  List<AskQuestionItem>? questions,
  List<AskQuestionAnswer> answers,
) {
  final paired = questions == null ? null : askPairAnswers(questions, answers);
  return (
    summary: askAnsweredSummary(answers),
    transcript: paired == null
        ? null
        : AskQuestionCardModel(
            answered: true,
            answeredQuestions: paired,
            skippedLabel: AskLocale.skipped,
          ),
  );
}

/// 兜底的「已回答 N/M」（原版 answeredSummary，:177-186）：只数、不配对。
String? askAnsweredSummaryOrNull(String resultText) {
  final answers = askAnswerEntries(resultText);
  if (answers == null) return null;
  return askAnsweredSummary(answers);
}
/// 作答结论（原版 ask-question-row.tsx:258-333 的六支）。
///
/// 这里把**能判的**几支抽成纯函数：
///   * cancelled / interrupted：由失败码 ASK_CANCELLED / ASK_ABORTED 决定
///     （:258-271，文案 :313-316）；
///   * answered：结果文本里有合法 answers 批次（:316-333）；
///   * waiting：仍在运行（:272-274，文案 ask.waiting，:306）。
/// 「仍可作答 / 已结束」两支要 userQuestions 投影（:224-241），本内核没有
/// 该投影面，所以不在这里判，见报告「阻塞」。
enum AskRowVerdict { running, cancelled, interrupted, answered, waiting }

/// 一行提问的派生结果。
@immutable
class AskRowModel {
  const AskRowModel({
    required this.summary,
    required this.verdict,
    this.transcript,
    this.reviewAvailable = false,
  });

  final String summary;
  final AskRowVerdict verdict;
  final AskQuestionCardModel? transcript;

  /// 是否提供「查看回答」入口（原版 :327-331 只在有 record 时给）。
  final bool reviewAvailable;
}

/// 从一行提问的全部输入推导摘要与转录卡。
///
/// 判序逐条照原版 ask-question-row.tsx:249-334：
///   1. ASK_CANCELLED → 摘要「已取消」，结论「本轮已取消，未提交回答」，
///      问题清单若可解析则出未作答卡（:258-264）；
///   2. ASK_ABORTED → 摘要「已中断」，结论「本轮已中断，未提交回答」（:265-271）；
///   3. 运行中 → 摘要「等待回答」（:272-274，文案 :306）；
///   4. 已结算成功：结果里有合法答案批次 → 已回答摘要 + 转录卡
///      （配对失败时退回「N/M 已回答」计数，:316-325）；
///      否则保留工具行自己的摘要（:324 的 model.summary 兜底）。
///
/// [errorCode] 是 tool/result 的 data.error.code（原版 block.error?.code，:249）；
/// 本内核把它放在 data.error（dsh-core-cpp/src/loop/agent_loop.cc:1711-1718）。
AskRowModel askRowModel({
  required String argsJson,
  required String? resultText,
  required bool running,
  required bool failed,
  required String? errorCode,
  String? fallbackSummary,
}) {
  final questions = askQuestionItems(argsJson);
  final fallback = fallbackSummary ?? '';
  if (errorCode == 'ASK_CANCELLED') {
    return AskRowModel(
      summary: AskLocale.cancelled,
      verdict: AskRowVerdict.cancelled,
      transcript: questions == null
          ? null
          : AskQuestionCardModel(
              answered: false,
              unansweredQuestions: questions,
              verdict: AskLocale.cancelledDetail,
            ),
    );
  }
  if (errorCode == 'ASK_ABORTED') {
    return AskRowModel(
      summary: AskLocale.interrupted,
      verdict: AskRowVerdict.interrupted,
      transcript: questions == null
          ? null
          : AskQuestionCardModel(
              answered: false,
              unansweredQuestions: questions,
              verdict: AskLocale.interruptedDetail,
            ),
    );
  }
  if (running) {
    // ask.waiting（locales.ts:306）。
    return const AskRowModel(summary: '等待回答', verdict: AskRowVerdict.running);
  }
  if (!failed && resultText != null) {
    final answers = askAnswerEntries(resultText);
    if (answers != null) {
      final p = askAnsweredPresentation(questions, answers);
      // 配对失败但答案本身合法：原版只保留计数（:324 的 answeredSummary 兜底）。
      final summary = p.transcript == null
          ? (askAnsweredSummaryOrNull(resultText) ?? fallback)
          : p.summary;
      return AskRowModel(
        summary: summary,
        verdict: AskRowVerdict.answered,
        transcript: p.transcript,
        // 原版「查看回答」只对有 record 的调用出现（:327-331），
        // record 与 transcript 同生同灭（:167-172 的注释）。
        reviewAvailable: p.transcript != null,
      );
    }
  }
  // 其余情况保留工具行自己的摘要（:324 的兜底支）。
  return AskRowModel(summary: fallback, verdict: AskRowVerdict.waiting);
}
/// 转录卡（原版 AskQuestionCard.tsx:11-39）。
///
/// 几何逐条照 AskQuestionCard.module.css:1-67：
///   * .card：纵向 flex、gap 16、max-height 360、margin 4 0 4 4、
///     padding 16 20、0.5px border-l1、圆角 lg、底色 bg-base、可纵向滚动；
///   * .item：纵向 flex、gap 2；
///   * .question / .answer：pre-wrap、14/24（正文轴），色 tertiary / primary；
///   * .answerLine：块级（每个答案独占一行）；
///   * .skipped：tertiary；
///   * .verdict：0 外边距、primary、14/24；
///   * .questionList：纵向 gap 8、padding-left 20；
///   * .unansweredQuestion：tertiary、pre-wrap、14/24。
class AskQuestionCard extends StatelessWidget {
  const AskQuestionCard({super.key, required this.pal, required this.card});

  final DshPalette pal;
  final AskQuestionCardModel card;

  @override
  Widget build(BuildContext context) {
    final metrics = ChatMetricsScope.of(context);
    final size = metrics.size(14);
    final line = metrics.line(24);
    final bodyStyle = TextStyle(
      fontSize: size,
      height: line / size,
      color: pal.labelPrimary,
    );
    final mutedStyle = bodyStyle.copyWith(color: pal.labelTertiary);
    final children = <Widget>[];
    if (card.answered) {
      final items = card.answeredQuestions ?? const <AnsweredQuestion>[];
      for (var i = 0; i < items.length; i++) {
        final item = items[i];
        children.add(
          Padding(
            // .card 的 gap 16 落在每对问答之间。
            padding: EdgeInsets.only(bottom: i == items.length - 1 ? 0 : 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(item.question.question, style: mutedStyle),
                const SizedBox(height: 2),
                if (item.answers.isEmpty)
                  Text(card.skippedLabel ?? AskLocale.skipped, style: mutedStyle)
                else
                  for (final answer in item.answers)
                    Text(answer, style: bodyStyle),
              ],
            ),
          ),
        );
      }
    } else {
      final verdict = card.verdict ?? '';
      children.add(
        Text(
          verdict,
          style: bodyStyle,
        ),
      );
      for (final question in card.unansweredQuestions ?? const <AskQuestionItem>[]) {
        children.add(
          Padding(
            padding: const EdgeInsets.only(left: 20, top: 8),
            child: Text(question.question, style: mutedStyle),
          ),
        );
      }
    }
    return Padding(
      // .card 的 margin 4 0 4 4。
      padding: const EdgeInsets.fromLTRB(4, 4, 0, 4),
      child: Container(
        constraints: const BoxConstraints(maxHeight: 360),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
        decoration: BoxDecoration(
          color: pal.bgBase,
          border: Border.all(color: pal.borderL1, width: 0.5),
          borderRadius: BorderRadius.circular(DshRadius.lg),
        ),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: children,
          ),
        ),
      ),
    );
  }
}

/// 「查看回答」按钮（原版 QuestionToolRow.tsx:39-43 的 panelButton）。
///
/// 几何照 QuestionToolRow.module.css:1-31：inline-flex、gap 4、margin-left 8、
/// padding 0 10、高 22px、圆角 999、底色 button-floating-fill、字 primary、
/// 字号 secondary-1（13-1=12）、图标 13px。
class AskQuestionAction extends StatelessWidget {
  const AskQuestionAction({
    super.key,
    required this.pal,
    required this.label,
    required this.onPressed,
  });

  final DshPalette pal;
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final metrics = ChatMetricsScope.of(context);
    final size = metrics.secondarySize(13) - 1;
    return Semantics(
      button: true,
      label: label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onPressed,
        child: Container(
          height: metrics.size(22),
          margin: const EdgeInsets.only(left: 8),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: pal.buttonFloatingFill,
            borderRadius: BorderRadius.circular(DshRadius.pill),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.help_outline, size: 13, color: pal.labelPrimary),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: size,
                  height: 1,
                  color: pal.labelPrimary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}