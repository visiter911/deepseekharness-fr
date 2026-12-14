/// 会话内创建的任务卡片（turn tail）的模型层。
///
/// 逐条照抄原版 `ui-schedule/src/client`：
///   * `ui-schedule/src/client/schedule-create-card.ts:79-125` narrowScheduleRecord
///     —— 从 tool 结果 JSON 窄化出任务；缺 id / prompt / scheduledAt 或规则不完整的
///     返回 undefined。
///   * `ui-schedule/src/client/schedule-create-card.ts:127-135` pendingTitle —— 仍在跑的
///     调用从自己的参数里读标题，读不到就退回 wire 工具名。
///   * `ui-schedule/src/client/schedule-create-card.ts:137-156` scheduleCreateCardModel
///     —— task / title / output（函数本身在 `:143`，文档注释 `:137-142`）。
///   * `ui-schedule/src/client/ScheduleCreateCard.tsx:46-86` —— 有任务时画标题+频率+打开
///     按钮；没有任务时画标题加原始结果文本；currentTask === null 时写「已删除」。
///   * `ui-schedule/src/client/schedule-turn.ts:89-95` selectScheduleTasks —— 本回合
///     created 为空则不画；
///   * `ui-schedule/src/client/ScheduleTurnCard.tsx:78-90` —— 卡片按 catalog 复核：
///     读在卡片出现之后才落定时，才可能说出「已删除」。
/// 文案：`ui-schedule/src/client/task-manager-locales.ts:333-334`
/// （card.openLabel / card.deleted；原引用 `:327-328` 偏了一个区间）。
library;

import 'dart:convert';

import 'package:material_ui/material_ui.dart';

/// 卡片模型（原版 ScheduleCreateCardModel，schedule-create-card.ts:21-28）。
@immutable
class ScheduleCardModel {
  const ScheduleCardModel({required this.title, this.task, this.output});

  /// 从结果里窄化出的任务，或没有。
  final Map<String, dynamic>? task;

  /// 单行标题：结果里的任务名、调用参数里的标题，或 wire 工具名。
  final String title;

  /// 落定结果的原文（只有一整段文本时才有）。
  final String? output;
}

/// 判断一个值是不是普通 JSON 对象（原版 isRecord，:42-44）。
bool scheduleIsRecord(Object? value) =>
    value is Map && value is! List;

/// 指令的第一行（原版 firstLine，:47-50）：去首尾空白。
String scheduleFirstLine(String text) {
  final RegExpMatch? m = RegExp(r'\r?\n').firstMatch(text);
  final String line =
      m == null ? text : text.substring(0, m.start);
  return line.trim();
}

/// 一条任务是否属于该会话（用于「已删除」复核时的旧卡片）。
///
/// 原版按 catalog.records.find(id) 复核（ScheduleTurnCard.tsx:80-83）：
/// 找不到就是 null（已删除）。
Map<String, dynamic>? scheduleCatalogFind(
  List<Map<String, dynamic>> records,
  String id,
) {
  for (final Map<String, dynamic> record in records) {
    if (record['id'] == id) return record;
  }
  return null;
}

/// 卡片是否可打开（原版 ScheduleCreateCard.tsx:51：有任务且未被删除）。
bool scheduleCardOpenable(
  Map<String, dynamic>? task, {
  required bool deleted,
}) =>
    task != null && !deleted;

/// 卡片标题（原版 ScheduleCreateCard.tsx:50：复核后的任务名优先）。
String scheduleCardTitle(
  ScheduleCardModel model,
  Map<String, dynamic>? current, {
  String Function(Map<String, dynamic>)? nameOf,
}) {
  if (current != null) {
    final String Function(Map<String, dynamic>) name =
        nameOf ?? (Map<String, dynamic> r) => (r['title'] as String?) ?? '';
    return name(current);
  }
  return model.title;
}

/// 卡片副行（原版 ScheduleCreateCard.tsx:68-70）：有任务时写频率，
/// 被删除时写「已删除」；没有任务时整行不画。
String? scheduleCardSubtitle(
  Map<String, dynamic>? task, {
  required bool deleted,
  String Function(Map<String, dynamic>)? frequencyOf,
}) {
  if (task == null) return null;
  if (deleted) return '已删除';
  final String Function(Map<String, dynamic>) frequency =
      frequencyOf ?? scheduleDefaultFrequency;
  return frequency(task);
}

/// 兜底的频率句：取 kind 与常见字段直接拼（正式展示走 schedule_format.dart，
/// 这里只保证纯函数可测，不引入对展示层的运行时依赖）。
String scheduleDefaultFrequency(Map<String, dynamic> task) {
  final String kind = (task['kind'] as String?) ?? '';
  final String time = (task['time'] as String?) ?? '';
  switch (kind) {
    case 'daily':
      return '每天 $time';
    case 'weekly':
      return '每周$time';
    case 'after':
    case 'at':
      return '仅一次';
    case 'every':
      final int seconds = ((task['everySeconds'] as num?) ?? 0).toInt();
      return '每 $seconds 秒';
  }
  return '自定义';
}

/// 落定结果的唯一文本段（原版 resultText，schedule-create-card.ts:52-58）：
/// 只有恰好一段文本且非空时才返回。
String? scheduleResultText(List<Map<String, dynamic>> content) {
  if (content.length != 1) return null;
  final Map<String, dynamic> first = content.first;
  if ((first['type'] as String?) != 'text') return null;
  final String text = (first['text'] as String?) ?? '';
  if (text.isEmpty) return null;
  return text;
}

/// 窄化任务（原版 narrowScheduleRecord，schedule-create-card.ts:79-125）。
///
/// id/prompt/scheduledAt 必须是非空字符串；标题缺省取指令首行（:85-86）；
/// 每种 kind 还要求各自的字段齐全（:87-124）。返回 null 表示这张卡片
/// 认不出任务，原版此时只画标题和原始结果文本（ScheduleCreateCard.tsx:83）。
Map<String, dynamic>? scheduleNarrowRecord(Object? value) {
  if (value is! Map) return null;
  final String id = (value['id'] as String?) ?? '';
  final String prompt = (value['prompt'] as String?) ?? '';
  final Object? scheduledAt = value['scheduledAt'];
  if (id.isEmpty || prompt.isEmpty || scheduledAt is! String) return null;
  final Object? rawTitle = value['title'];
  final String title =
      rawTitle is String && rawTitle.trim().isNotEmpty
          ? rawTitle
          : scheduleFirstLine(prompt);
  if (title.isEmpty) return null;
  final String kind = (value['kind'] as String?) ?? '';
  final Map<String, dynamic> out = <String, dynamic>{};
  out['id'] = id;
  out['kind'] = kind;
  out['title'] = title;
  out['prompt'] = prompt;
  out['scheduledAt'] = scheduledAt;
  switch (kind) {
    case 'rrule':
      final String rrule = (value['rrule'] as String?) ?? '';
      if (rrule.isEmpty) return null;
      out['rrule'] = rrule;
    case 'after':
      final Object? seconds = value['afterSeconds'];
      if (seconds is! num) return null;
      out['afterSeconds'] = seconds;
    case 'at':
      break;
    case 'every':
      final Object? seconds = value['everySeconds'];
      if (seconds is! num) return null;
      out['everySeconds'] = seconds;
    case 'daily':
      final Object? time = value['time'];
      final Object? zone = value['timeZone'];
      if (time is! String || zone is! String) return null;
      out['time'] = time;
      out['timeZone'] = zone;
    case 'weekly':
      final Object? time = value['time'];
      final Object? zone = value['timeZone'];
      final Object? days = value['weekdays'];
      if (time is! String || zone is! String || days is! List) {
        return null;
      }
      for (final Object? day in days) {
        if (day is! num) return null;
      }
      out['time'] = time;
      out['timeZone'] = zone;
      out['weekdays'] = days;
    case 'cron':
      final Object? expression = value['expression'];
      final Object? zone = value['timeZone'];
      if (expression is! String || zone is! String) return null;
      out['expression'] = expression;
      out['timeZone'] = zone;
    default:
      return null;
  }
  return out;
}

/// 仍在跑的调用从自己的参数里读标题
/// （原版 pendingTitle，`ui-schedule/src/client/schedule-create-card.ts:127-135`）。
String? schedulePendingTitle(String argsRaw) {
  Object? parsed;
  try {
    parsed = scheduleJsonDecode(argsRaw);
  } catch (_) {
    return null;
  }
  if (parsed is! Map) return null;
  final Object? title = parsed['title'];
  if (title is String && title.trim().isNotEmpty) return title.trim();
  final Object? prompt = parsed['prompt'];
  if (prompt is! String) return null;
  final String line = scheduleFirstLine(prompt);
  return line.isEmpty ? null : line;
}

/// JSON 解析（原版 parseJson，:31-39）：解析失败返回 null 而不是抛。
Object? scheduleJsonDecode(String text) {
  try {
    return jsonDecode(text);
  } catch (_) {
    return null;
  }
}

/// 卡片模型（原版 scheduleCreateCardModel，
/// `ui-schedule/src/client/schedule-create-card.ts:137-156`，函数在 `:143`）。
///
/// settled 表示这是一次已落定的调用；resultText 是结果唯一文本段。
ScheduleCardModel scheduleCreateCardModel({
  required bool settled,
  required String argsRaw,
  required String toolName,
  String? resultText,
}) {
  final String effectiveArgs = settled ? argsRaw : argsRaw;
  final Object? parsed =
      settled ? scheduleJsonDecode(resultText ?? '') : null;
  final Map<String, dynamic>? task =
      settled ? scheduleNarrowRecord(parsed) : null;
  final String title = task != null
      ? (task['title'] as String)
      : (schedulePendingTitle(effectiveArgs) ?? toolName);
  return ScheduleCardModel(task: task, title: title, output: resultText);
}