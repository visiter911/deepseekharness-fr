/// 一个待作答的问题。
///
/// 字段取自原版 `AskUserQuestionRequest`（`interaction/user-questions/src/types.ts`）：
/// `{id, question, header?, detail?, options[{label, description?}], multiSelect?}`。
class QuestionItem {
  const QuestionItem({
    required this.id,
    required this.question,
    this.header = '',
    this.options = const [],
    this.multiSelect = false,
  });

  final String id;
  final String question;
  final String header;
  final List<QuestionOption> options;
  final bool multiSelect;

  factory QuestionItem.fromJson(Map<String, dynamic> json) {
    final opts = json['options'] as List? ?? const [];
    return QuestionItem(
      id: json['id'] as String? ?? '',
      question: json['question'] as String? ?? '',
      header: json['header'] as String? ?? '',
      options: opts
          .map((e) => QuestionOption.fromJson(asMap(e)))
          .toList(growable: false),
      multiSelect: json['multiSelect'] == true,
    );
  }

  static Map<String, dynamic> asMap(Object? v) =>
      v is Map<String, dynamic> ? v : const <String, dynamic>{};
}

/// 一个可选项。
///
/// 答题时回传的是 **label 文本**，不是 id、不是下标
/// （原版工具 schema 写明 `selected` 是 Selected option labels）。
class QuestionOption {
  const QuestionOption({required this.label, this.description = ''});

  final String label;
  final String description;

  factory QuestionOption.fromJson(Map<String, dynamic> json) {
    return QuestionOption(
      label: json['label'] as String? ?? '',
      description: json['description'] as String? ?? '',
    );
  }
}

/// 一条待作答的提问请求。
///
/// 来源是 `$events` 流里的瀑布帧 `user-questions/request`：
/// `{type:'waterfall', event:'user-questions/request', eventId, agentId,
///   request:{questions:[...], wait?:{callId, timed?:true}}}`。
///
/// 作答两条路：前台计时内用 `$events/result`（带 eventId）；
/// 超时转 continued 后用 `userQuestions/answer`（带 agentId + callId）。
class PendingQuestion {
  const PendingQuestion({
    required this.eventId,
    required this.agentId,
    required this.callId,
    required this.questions,
  });

  /// 瀑布事件 id；前台作答要用它。
  final String eventId;

  /// 会话（agent）id；事后作答要用它。
  final String agentId;

  /// 工具调用 id；事后作答要用它。空表示不是 timed 提问。
  final String callId;

  final List<QuestionItem> questions;

  factory PendingQuestion.fromWire({
    required String eventId,
    required String agentId,
    required String callId,
    required List<Map<String, dynamic>> questions,
  }) {
    return PendingQuestion(
      eventId: eventId,
      agentId: agentId,
      callId: callId,
      questions: questions
          .map(QuestionItem.fromJson)
          .where((q) => q.id.isNotEmpty && q.question.isNotEmpty)
          .toList(growable: false),
    );
  }
}
/// 一条工具审批请求。
///
/// 来源同问答：`$events` 流的瀑布帧
/// `{type:'waterfall', event:'approval/request', eventId, agentId,
///   request:{toolName, callId, reason?}}`。
/// 典型场景是沙箱拒绝执行命令，需要人工放行。
class ApprovalRequest {
  const ApprovalRequest({
    required this.eventId,
    required this.toolName,
    required this.callId,
    this.reason = '',
  });

  /// 瀑布事件 id；作答回传要用它。
  final String eventId;

  /// 要执行的工具名（如 `pwsh`）。
  final String toolName;

  /// 工具调用 id。
  final String callId;

  /// 拒绝原因 / 审批说明。
  final String reason;
}
