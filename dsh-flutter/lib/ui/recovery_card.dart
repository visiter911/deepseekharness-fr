/// 会话恢复卡（原版 `packages/experimental/session-auto-resume/src/client/RecoveryCard.tsx`，rc2）。
///
/// 行为逐条照原版 + `README.zh.md`「恢复卡片」段：
///   * 卡片在窗口右上、标题栏下方（`RecoveryCard.module.css:4-5` 的
///     `top: chrome-top + 84px; right: 16px`），宽度 `min(320px, 100% - 32px)`（:12），
///     窄屏（<480px）横跨窗口（`:224-230`：`left: 12px; right: 12px; width: auto`）；
///   * 待决定的会话：全部默认勾选；`>=2` 个显示「全选」，部分取消显示半选（`RecoveryCard.tsx:166-172`）；
///     超过 `selectionLimit` 个时只能「全部继续 / 全部不继续」（`:134,163-188`）；
///   * 「继续所选（{count}）」「全部不继续」，失败时控件恢复可用（`:256-276`）；
///   * 进度：有未完成项时出进度条（`:213-218`），标题按
///     `progress.running` / `progress.partial` / `progress.done.one|other`（`:67-73`）；
///   * 失败原因：`session/agent-busy`、`session/writer-held`、
///     `SESSION_AUTO_RESUME_UNFLUSHED` 走本地化说明，其余走 `failure.other`（`:53-64`）；
///   * 较早运行报告：每份一个「{time} 重启后的恢复」区块 + 自己的「关闭」（`:224-246`），
///     多份共用一个滚动区（`:299-306`）；
///   * 决定后没有可显示内容时卡整体关闭（`:277`）；
///   * 点击会话名打开它（`:91-93`；本端没有跨会话导航，按原版「动作存在但宿主不给」处理）。
///
/// 本文件只做**数据模型 + 文案 + 纯判定**；渲染在 `recovery_card_view.dart`。
library;

import 'dart:math' as math;

/// 命名空间（原版 `locales.ts:4`）。
const String kSessionAutoResumeNs = 'sessionAutoResume';

/// 会话自动续跑的进度状态（原版 `SessionAutoResumeStatus`，`types.ts:22`）。
enum AutoResumeStatus { awaitingDecision, queued, resuming, resumed, failed }

/// wire 字符串 → 状态；未知值按原版「不在列表里就不画」处理成 null。
AutoResumeStatus? autoResumeStatusOf(Object? value) {
  switch (value) {
    case 'awaiting-decision':
      return AutoResumeStatus.awaitingDecision;
    case 'queued':
      return AutoResumeStatus.queued;
    case 'resuming':
      return AutoResumeStatus.resuming;
    case 'resumed':
      return AutoResumeStatus.resumed;
    case 'failed':
      return AutoResumeStatus.failed;
    default:
      return null;
  }
}

/// 本轮的候选项（原版 `SessionAutoResumeItem`，`types.ts:25-42`）。
class AutoResumeItem {
  const AutoResumeItem({
    required this.sessionId,
    required this.status,
    this.title,
    this.error,
    this.errorCode,
  });

  final String sessionId;
  final AutoResumeStatus status;
  final String? title;

  /// 失败（或未确认落盘的继续消息）的英文诊断（`types.ts:32-36`）。
  final String? error;

  /// 浏览器据此本地化的代码（`types.ts:37-41`）：RemoteError 的 code，
  /// 或 `SESSION_AUTO_RESUME_UNFLUSHED`。
  final String? errorCode;

  static AutoResumeItem? fromJson(Map<String, dynamic> json) {
    final Object? id = json['sessionId'];
    if (id is! String || id.isEmpty) return null;
    final AutoResumeStatus? status = autoResumeStatusOf(json['status']);
    if (status == null) return null;
    final Object? title = json['title'];
    final Object? error = json['error'];
    final Object? code = json['errorCode'];
    return AutoResumeItem(
      sessionId: id,
      status: status,
      title: title is String && title.isNotEmpty ? title : null,
      error: error is String && error.isNotEmpty ? error : null,
      errorCode: code is String && code.isNotEmpty ? code : null,
    );
  }
}

/// 较早运行报告里的一条（原版 `SessionAutoResumeReportItem`，`types.ts:45-62`）：
/// 状态只有 `resumed` / `failed` 两种。
class AutoResumeReportItem {
  const AutoResumeReportItem({
    required this.sessionId,
    required this.status,
    this.title,
    this.error,
    this.errorCode,
  });

  final String sessionId;
  final AutoResumeStatus status;
  final String? title;
  final String? error;
  final String? errorCode;

  static AutoResumeReportItem? fromJson(Map<String, dynamic> json) {
    final Object? id = json['sessionId'];
    if (id is! String || id.isEmpty) return null;
    final AutoResumeStatus? status = autoResumeStatusOf(json['status']);
    if (status != AutoResumeStatus.resumed && status != AutoResumeStatus.failed) {
      return null;
    }
    final Object? title = json['title'];
    final Object? error = json['error'];
    final Object? code = json['errorCode'];
    return AutoResumeReportItem(
      sessionId: id,
      status: status!,
      title: title is String && title.isNotEmpty ? title : null,
      error: error is String && error.isNotEmpty ? error : null,
      errorCode: code is String && code.isNotEmpty ? code : null,
    );
  }
}

/// 一份未被用户关闭的较早运行报告（原版 `SessionAutoResumeEarlierRun`，`types.ts:65-72`）。
class AutoResumeEarlierRun {
  const AutoResumeEarlierRun({
    required this.runId,
    required this.startedAt,
    required this.items,
  });

  final String runId;

  /// 那次 Host 启动的时刻（epoch ms）。
  final int startedAt;
  final List<AutoResumeReportItem> items;

  static AutoResumeEarlierRun? fromJson(Map<String, dynamic> json) {
    final Object? runId = json['runId'];
    if (runId is! String || runId.isEmpty) return null;
    final Object? startedAt = json['startedAt'];
    if (startedAt is! int) return null;
    final Object? raw = json['items'];
    if (raw is! List) return null;
    final List<AutoResumeReportItem> items = <AutoResumeReportItem>[];
    for (final Object? entry in raw) {
      if (entry is! Map) continue;
      final AutoResumeReportItem? item =
          AutoResumeReportItem.fromJson(Map<String, dynamic>.from(entry));
      if (item != null) items.add(item);
    }
    return AutoResumeEarlierRun(runId: runId, startedAt: startedAt, items: items);
  }
}

/// 一帧完整视图（原版 `SessionAutoResumeView`，`types.ts:75-84`）。
class AutoResumeView {
  const AutoResumeView({
    required this.previousRun,
    required this.selectionLimit,
    required this.items,
    required this.earlierRuns,
  });

  /// `settled` / `unsettled`（`types.ts:16`）。未知值按 `unsettled` 处理更保守
  /// （原版提示是「上次启动后很快就退出了」那一句）。
  final String previousRun;

  /// 逐个列出待决定会话的上限；超过就只能全选/全不选（`types.ts:78-79`）。
  final int selectionLimit;

  final List<AutoResumeItem> items;
  final List<AutoResumeEarlierRun> earlierRuns;

  /// 卡片是否有内容可显示（原版 `RecoveryCard.tsx:277`：
  /// `items.length === 0 && earlierRuns.length === 0` 时返回 null）。
  bool get isEmpty => items.isEmpty && earlierRuns.isEmpty;

  /// 待决定的会话（`RecoveryCard.tsx:279`）。
  List<AutoResumeItem> get awaiting => items
      .where((AutoResumeItem i) => i.status == AutoResumeStatus.awaitingDecision)
      .toList(growable: false);

  /// 其它状态的会话（进度区，`RecoveryCard.tsx:280`）。
  List<AutoResumeItem> get progress => items
      .where((AutoResumeItem i) => i.status != AutoResumeStatus.awaitingDecision)
      .toList(growable: false);

  /// 从 watch 流的 `value` 解析（`{type:'session-auto-resume', view:{…}}`）。
  static AutoResumeView fromJson(Map<String, dynamic> json) {
    final Object? view = json['view'];
    final Map<String, dynamic> body =
        view is Map ? Map<String, dynamic>.from(view) : json;
    final Object? rawItems = body['items'];
    final Object? rawRuns = body['earlierRuns'];
    final List<AutoResumeItem> items = <AutoResumeItem>[];
    if (rawItems is List) {
      for (final Object? entry in rawItems) {
        if (entry is! Map) continue;
        final AutoResumeItem? item =
            AutoResumeItem.fromJson(Map<String, dynamic>.from(entry));
        if (item != null) items.add(item);
      }
    }
    final List<AutoResumeEarlierRun> runs = <AutoResumeEarlierRun>[];
    if (rawRuns is List) {
      for (final Object? entry in rawRuns) {
        if (entry is! Map) continue;
        final AutoResumeEarlierRun? run =
            AutoResumeEarlierRun.fromJson(Map<String, dynamic>.from(entry));
        if (run != null) runs.add(run);
      }
    }
    return AutoResumeView(
      previousRun: body['previousRun'] == 'settled' ? 'settled' : 'unsettled',
      selectionLimit: body['selectionLimit'] is int
          ? body['selectionLimit'] as int
          : kDefaultSelectionLimit,
      items: items,
      earlierRuns: runs,
    );
  }
}

/// 原版内核默认的 `selectionLimit`（`session-auto-resume/src/index.ts` 的
/// `selectionLimit: 10`；view 缺席该键时用它）。
const int kDefaultSelectionLimit = 10;

/// 一次决定（原版 `SessionAutoResumeDecision`，`types.ts:87-95`）。
class AutoResumeDecision {
  const AutoResumeDecision({
    this.resume = const <String>[],
    this.dismiss = const <String>[],
    this.acknowledge = const <String>[],
  });

  final List<String> resume;
  final List<String> dismiss;
  final List<String> acknowledge;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'resume': resume,
        'dismiss': dismiss,
        if (acknowledge.isNotEmpty) 'acknowledge': acknowledge,
      };
}

// ---------------------------------------------------------------- 文案（zh，逐字）

/// 原版 `locales.ts:8-33` 的简体中文字典，逐字照抄。
const Map<String, String> kAutoResumeZh = <String, String>{
  'panel.label': '会话恢复',
  'ask.heading.one': '{count} 个会话因重启中断',
  'ask.heading.other': '{count} 个会话因重启中断',
  'ask.hint.settled': '继续时会告知模型发生过重启',
  'ask.hint.unsettled': '上次启动后很快就退出了，因此没有自动继续会话。请选择要继续的会话',
  'ask.resume': '继续所选（{count}）',
  'ask.selectAll': '全选',
  'ask.bulkHint': '会话较多，只能全部继续或全部不继续',
  'ask.resumeAll': '全部继续',
  'ask.dismiss': '全部不继续',
  'progress.running': '正在继续会话 {done}/{total}',
  'progress.done.one': '已继续 {count} 个会话',
  'progress.done.other': '已继续 {count} 个会话',
  'progress.partial': '已继续 {resumed}/{total} 个会话，{failed} 个失败',
  'progress.close': '关闭',
  'earlier.title': '{time} 重启后的恢复',
  'status.queued': '等待中',
  'status.resuming': '正在继续',
  'status.resumed': '已继续',
  'status.failed': '继续失败',
  'failure.session/agent-busy': '会话正忙，请稍后再继续',
  'failure.session/writer-held': '另一个应用实例正在使用此会话',
  'failure.SESSION_AUTO_RESUME_UNFLUSHED': '继续消息可能未保存',
  'failure.other': '无法继续：{message}',
  'session.untitled': '未命名会话',
  'session.open': '打开会话：{title}',
};

/// 取一条文案并按原版占位符替换（`{name}`）。
String autoResumeText(String key, [Map<String, Object?> params = const {}]) {
  String text = kAutoResumeZh[key] ?? key;
  params.forEach((k, v) {
    text = text.replaceAll('{$k}', '${v ?? ''}');
  });
  return text;
}

/// 行标题：`item.title ?? session.untitled`（`RecoveryCard.tsx:57`）。
String autoResumeLabel({String? title}) =>
    title ?? autoResumeText('session.untitled');

/// 失败/未落盘原因（`RecoveryCard.tsx:59-64`）：
/// 三个已知 code 走本地化说明；否则 failed 才有 `failure.other` 这一行。
String? autoResumeReason({String? status, String? errorCode, String? error}) {
  const Set<String> reasons = <String>{
    'session/agent-busy',
    'session/writer-held',
    'SESSION_AUTO_RESUME_UNFLUSHED',
  };
  final String? code = errorCode;
  if (code != null && reasons.contains(code)) {
    return kAutoResumeZh['failure.$code'];
  }
  if (status == 'failed') {
    return autoResumeText('failure.other', <String, Object?>{'message': error ?? ''});
  }
  return null;
}

/// 进度标题（`RecoveryCard.tsx:67-73`）：
///   * 还有没结束的 → `progress.running {done}/{total}`；
///   * 全结束且有失败 → `progress.partial`；
///   * 全成功 → `progress.done.one|other`。
String autoResumeSummary(List<String> statuses) {
  final int total = statuses.length;
  final int resumed = statuses.where((String s) => s == 'resumed').length;
  final int failed = statuses.where((String s) => s == 'failed').length;
  if (resumed + failed < total) {
    return autoResumeText('progress.running',
        <String, Object?>{'done': resumed + failed, 'total': total});
  }
  if (failed > 0) {
    return autoResumeText('progress.partial', <String, Object?>{
      'resumed': resumed,
      'failed': failed,
      'total': total,
    });
  }
  return autoResumeText(resumed == 1 ? 'progress.done.one' : 'progress.done.other',
      <String, Object?>{'count': resumed});
}

/// 是否超过逐个列出的上限（`RecoveryCard.tsx:134`）。
bool autoResumeBulk(int awaitingCount, int selectionLimit) =>
    awaitingCount > selectionLimit;

/// 流断开后的退避（原版 `mount.ts:19-22,56`）：
/// 第一次 1s，之后每次翻倍，最长 30s。[failures] 是已经失败过的次数（0 起）。
Duration autoResumeBackoff(int failures) {
  const int base = 1000;
  const int max = 30000;
  final double raw = base * math.pow(2, failures.toDouble()).toDouble();
  return Duration(milliseconds: raw < max ? raw.toInt() : max);
}
