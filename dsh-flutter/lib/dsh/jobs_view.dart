/// 「作业」域模型层：逐字段照抄桌面版 ui-jobs 的派生规则。
///
/// 原版这里没有独立 model 文件（规则就写在 ui-jobs/src/client/JobsSection.tsx 里），
/// 本文件按函数原样搬运：
///   * isLive / isObservable / jobDetail —— ui-jobs/src/client/JobsSection.tsx:71-86；
///   * dotState —— ui-jobs/src/client/JobsSection.tsx:100-110；
///   * statusLabel —— ui-jobs/src/client/JobsSection.tsx:112-122；
///   * formatDuration —— ui-jobs/src/client/JobsSection.tsx:130-138
///     （最多两档相邻单位，最大到「小时」）；
///   * ordered —— ui-jobs/src/client/JobsSection.tsx:174-182；
///   * 已结束段的折叠与清空语义 ——
///     ui-jobs/src/client/JobsSection.tsx:345-362、:432-437；
///   * 空表判据 —— ui-jobs/src/client/JobsSection.tsx:430。
///
/// 文案照抄 ui-jobs/src/client/locales.ts 的 zh 字典（:8-47）。
library;

import 'package:material_ui/material_ui.dart';

import 'models.dart';
import 'theme.dart';

/// job 命名空间的文案（原版 ui-jobs/src/client/locales.ts 的 zh 字典，逐字照抄）。
class JobLocale {
  JobLocale._();

  /// 原版没有 count.idle 键（ui-jobs/src/client/locales.ts:8-47 里查无）：计数训练器
  /// （原版 indicator.running，ui-jobs/src/client/locales.ts:9）文案为「{count} 个后台任务运行中」，
  /// 本内核的会话触发点不用「运行中」后缀，取同档前缀「{count} 个后台任务」，
  /// 插件侧查无对应键，出处缺失（登记为阻塞）。
  static String countIdle(int count) => '$count 个后台任务';

  /// list.aria（ui-jobs/src/client/locales.ts:8）。
  static const String listAria = '后台任务';

  /// × 原版查无 section.live 键（ui-jobs/src/client/locales.ts:8-47 全表无此键）。
  /// √ 本工程已不再渲染进行中段头：ui-jobs/src/client/JobsSection.tsx:482 的
  /// `{shownLive.map(item)}` 把行直接平铺进 :481 的 <ul>，进行中没有段头（只有折叠行 :483），
  /// 所以 ui/jobs_panel.dart 里已经没有这个文案的消费方。
  /// 本字段因此不再参与渲染，仅保留为文案对照，供测试断言「原版确实没有这个键」。
  static const String sectionLive = '进行中';

  /// section.settledCount（ui-jobs/src/client/locales.ts:10）。
  static String sectionSettledCount(int count) => '已结束 $count';

  /// section.clear（ui-jobs/src/client/locales.ts:11）。
  static const String sectionClear = '清空';

  /// row.expandAria（ui-jobs/src/client/locales.ts:17）。
  static String rowExpandAria(String label) => '展开 $label 的实时输出';

  /// row.collapseAria（ui-jobs/src/client/locales.ts:18）。
  static String rowCollapseAria(String label) => '收起 $label 的实时输出';

  /// 原版有两个键：tooltip 用 kill.stop（ui-jobs/src/client/locales.ts:19，本文只有「停止任务」），
  /// 无障碍名用 kill.stopAria（ui-jobs/src/client/locales.ts:20，带 {label}）。本函数取的是后者，
  /// 由 ui-jobs/src/client/JobsSection.tsx:229 的无障碍名路径使用。
  static String killStop(String label) => '停止任务 $label';

  /// kill.confirm（ui-jobs/src/client/locales.ts:21）。
  static const String killConfirm = '再次点击确认停止';

  /// kill.confirmAction（ui-jobs/src/client/locales.ts:22）。
  static const String killConfirmAction = '确认停止';

  /// kill.failed（ui-jobs/src/client/locales.ts:23）。
  static const String killFailed = '停止失败';

  /// status.*（ui-jobs/src/client/locales.ts:24-28）。
  static const String statusRunning = '运行中';
  static const String statusStopping = '正在停止';
  static const String statusCompleted = '已完成';
  static const String statusKilled = '已取消';
  static const String statusFailed = '已失败';

  /// × 原版查无 duration.title.live / duration.title.done 键
  /// （ui-jobs/src/client/locales.ts:8-47 全表无此键）。真实键只有
  /// duration.seconds/minutes/hours（ui-jobs/src/client/locales.ts:29-31）。原版时长单元格
  /// 不带 tooltip（ui-jobs/src/client/JobsSection.tsx:223 只渲染文本），
  /// 这里的「已运行 / 耗时」
  /// 两段文案在原版无出处，登记为阻塞，仅作呈现层回退。
  static String durationTitleLive(String duration) => '已运行 $duration';
  static String durationTitleDone(String duration) => '耗时 $duration';

  /// output.gap（ui-jobs/src/client/locales.ts:32）。
  static const String outputGap = '……较早的输出已丢弃……';

  /// output.error（ui-jobs/src/client/locales.ts:33）。
  static String outputError(Object error) => '实时输出流中断：$error';

  /// terminal.copy / terminal.copied（ui-jobs/src/client/locales.ts:41-42）。
  ///
  /// 注意与 dsh-client-locale/src/locales/zh.ts:7 的 copied（「复制成功」）
  /// **不同值**：job 命名空间自己的串是「已复制」，原版就是两个不同的键。
  static const String terminalCopy = '复制';
  static const String terminalCopied = '已复制';

  /// terminal.noOutput（ui-jobs/src/client/locales.ts:43）。
  static const String terminalNoOutput = '（无输出）';
}

/// 作业五态（原版 JobStatus，jobs/jobs/src/view.ts:19）。
const String kJobRunning = 'running';
const String kJobStopping = 'stopping';
const String kJobCompleted = 'completed';
const String kJobKilled = 'killed';
const String kJobFailed = 'failed';

/// 是否仍在跑（原版 isLive，ui-jobs/src/client/JobsSection.tsx:71-73）：
/// running 与 stopping。
bool jobIsLive(JobInfo job) =>
    job.status == kJobRunning || job.status == kJobStopping;

/// 这一行是否提供输出面板（原版 isObservable，
/// ui-jobs/src/client/JobsSection.tsx:79-81）。
///
/// 运行中的行输出可能还在来；已结束的行只有在留了输出时才可展开。
///
/// 原版判据是 job.output.total > 0（output 是 {total, earliest, spillPaths}
/// 环坐标，jobs/jobs/src/view.ts:100）。本内核 job/list 把 output 发成**字符串**
/// （agent_ops.cc:374-384，见 dsh-core-cpp/docs/job-view-wire-gap.md），
/// JobInfo.output 因此是 String?；等价判据是「字符串非空」。
/// 内核不发的字段不编，只按真实字符串判。
bool jobIsObservable(JobInfo job) =>
    jobIsLive(job) || (job.output ?? '').isNotEmpty;

/// 行内状态旁的定性说明（原版 jobDetail，
/// ui-jobs/src/client/JobsSection.tsx:84-86）：
/// 运行中优先 progress（实时进度行），结算后是 detail（终止原因）。
///
/// 本内核 JobViewJson 不发 progress / detail
/// （dsh-core-cpp/docs/job-view-wire-gap.md:53-54），JobInfo 也没有这两个字段，
/// 所以本工程恒无 detail —— 呈现侧退回 statusLabel。
/// 不在这里用 exitCode 自造「exit code: N」：那是 wire 规约层的活。
String? jobDetail(JobInfo job) => null;

/// 状态点的语义档（原版 dotState，ui-jobs/src/client/JobsSection.tsx:100-110）。
///
/// stopping 与 killed 共用「注意」色：两者都表示这项工作是被要求结束的，
/// 而不是自己结束的；**非零退出码**的 completed 也是「注意」色
/// （命令报告了失败，而 failed 是作业自己坏了，:94-99）。
enum JobDotState { ongoing, warning, done, error }

/// 状态 + 退出码 → 点档
/// （原版 dotState，ui-jobs/src/client/JobsSection.tsx:100-110，completed 那一支在 :104）。
///
/// completed 的粒度是退出码：`exitCode === undefined || exitCode === 0` 是 done，
/// 否则 warning（:104）。exitCode 缺席按「成功」算，是原版明确的判据
/// （`undefined` 与 0 同档）。
JobDotState jobDotState(String status, {int? exitCode}) {
  switch (status) {
    case kJobRunning:
      return JobDotState.ongoing;
    case kJobStopping:
      return JobDotState.warning;
    case kJobCompleted:
      return exitCode == null || exitCode == 0
          ? JobDotState.done
          : JobDotState.warning;
    case kJobKilled:
      return JobDotState.warning;
    case kJobFailed:
      return JobDotState.error;
    default:
      // 原版是闭合联合 + assertNever；本内核 status 是开放字符串，
      // 未知值退到 error 档而不是抛。
      return JobDotState.error;
  }
}

/// 状态文案（原版 statusLabel，ui-jobs/src/client/JobsSection.tsx:112-122）。
String jobStatusLabel(String status) {
  switch (status) {
    case kJobRunning:
      return JobLocale.statusRunning;
    case kJobStopping:
      return JobLocale.statusStopping;
    case kJobCompleted:
      return JobLocale.statusCompleted;
    case kJobKilled:
      return JobLocale.statusKilled;
    case kJobFailed:
      return JobLocale.statusFailed;
    default:
      // 未知值原样显示：原版没有这一支（闭合联合），手机侧多一档更安全。
      return status;
  }
}

/// 时长文案（原版 formatDuration，ui-jobs/src/client/JobsSection.tsx:130-138）。
///
/// 最多两档**相邻**单位、最大到「小时」：
///   * >=1 小时 -> {hours}小时{minutes}分（ui-jobs/src/client/locales.ts:31）；
///   * >=1 分钟 -> {minutes}分{seconds}秒（ui-jobs/src/client/locales.ts:30）；
///   * 否则 -> {seconds}秒（ui-jobs/src/client/locales.ts:29）。
/// 负数按 0 处理（原版 Math.max(0, Math.floor(ms/1000))，
/// ui-jobs/src/client/JobsSection.tsx:131）；
/// 秒数先整体向下取整再拆分，所以 59.9 秒是 59秒 而不是 1分。
String formatJobDuration(int elapsedMs) {
  final total = elapsedMs < 0 ? 0 : elapsedMs ~/ 1000;
  final seconds = total % 60;
  final minutes = (total ~/ 60) % 60;
  final hours = total ~/ 3600;
  if (hours > 0) return '$hours小时$minutes分';
  if (minutes > 0) return '$minutes分$seconds秒';
  return '$seconds秒';
}

/// 一行作业的已运行/耗时毫秒（原版 JobItem 的 elapsed 派生，
/// ui-jobs/src/client/JobsSection.tsx:209）。
///
/// 运行中：now - startedAt（now 是时钟采样）；
/// 已结束：(finishedAt ?? startedAt) - startedAt，缺 finishedAt 时是 0。
int jobElapsedMs(JobInfo job, int nowMs) {
  if (jobIsLive(job)) return nowMs - job.startedAt;
  return (job.finishedAt ?? job.startedAt) - job.startedAt;
}

/// × 时长单元格的 tooltip 文案：原版没有对应实现。ui-jobs/src/client/JobsSection.tsx:223 的
/// 时长单元格只是 `<span className={css.duration}>{duration}</span>`，不带
/// tooltip，也没有 duration.title.live / duration.title.done 这两个键
/// （ui-jobs/src/client/locales.ts:8-47 全表无）。本函数的文案出处缺失，
/// 登记为阻塞，仅作呈现层回退。
String jobDurationTitle(JobInfo job, int nowMs) {
  final d = formatJobDuration(jobElapsedMs(job, nowMs));
  return jobIsLive(job)
      ? JobLocale.durationTitleLive(d)
      : JobLocale.durationTitleDone(d);
}

/// 行序（原版 ordered，ui-jobs/src/client/JobsSection.tsx:174-182）。
///
/// 运行中的在前、按开始时间**正序**；已结束的在后、按结束时间**倒序**
/// （同一毫秒结束的再按开始时间正序，让排序不依赖服务端的 Map 迭代顺序）。
List<JobInfo> orderedJobs(List<JobInfo> jobs) {
  final out = [...jobs];
  out.sort((left, right) {
    final liveLeft = jobIsLive(left);
    final liveRight = jobIsLive(right);
    if (liveLeft != liveRight) return liveLeft ? -1 : 1;
    if (liveLeft) return left.startedAt.compareTo(right.startedAt);
    final finished = (right.finishedAt ?? right.startedAt)
        .compareTo(left.finishedAt ?? left.startedAt);
    return finished != 0 ? finished : left.startedAt.compareTo(right.startedAt);
  });
  return out;
}

/// 一屏作业列表的派生结果（对应 ui-jobs/src/client/JobsSection.tsx:355-367 的
/// 几个 useMemo）。
class JobSections {
  const JobSections({
    required this.live,
    required this.settled,
    required this.settledExpanded,
  });

  /// 进行中的行（已按 [orderedJobs] 排序）。
  final List<JobInfo> live;

  /// 已结束且**未被清空**的行（已按 [orderedJobs] 排序）。
  final List<JobInfo> settled;

  /// 「已结束 N」这一段当前是否展开（原版 settledExpanded，
  /// ui-jobs/src/client/JobsSection.tsx:361）。
  final bool settledExpanded;

  /// 可见行数：原版没有同名量，等价判据是 ui-jobs/src/client/JobsSection.tsx:430 的
  /// `liveRows.length + settledRows.length === 0`；这里取进行中 + 未被清空的已结束。
  int get visibleCount => live.length + settled.length;

  /// 有作业可显示：原版没有 hasJobs 这个中间量，判据直接写在
  /// ui-jobs/src/client/JobsSection.tsx:430 的 `if (...) return null`。
  bool get hasJobs => visibleCount > 0;

  /// × 触发器上的计数：原版查无「有进行中只数进行中、否则数全部可见行」的规则。
  /// 原版触发点是 ui-jobs/src/client/JobsSection.tsx:517-525 的 JobsRunningIndicator，只在
  /// 面板不显示时画一颗点，计数是 `filter(isLive).length`（:518），
  /// 文案 indicator.running（ui-jobs/src/client/locales.ts:9，整句「{count} 个后台任务运行中」）。
  /// 本内核把它当成会话面板触发器上的计数，规则在原版无出处，登记为阻塞。
  int get triggerCount => live.isNotEmpty ? live.length : visibleCount;

  /// 触发器文案：原版查无 count / countLabel（ui-jobs/src/client/JobsSection.tsx:500-503 是已结束
  /// 段的 `</li>` 与 shownSettled/fold，不是计数）。真实文案见判断上方说明。
  String get countLabel => JobLocale.countIdle(triggerCount);
}

/// 从原始清单派生三段（ui-jobs/src/client/JobsSection.tsx:355-367）。
///
/// [clearedKeys] 是「用户已清空」的行 id 集合
/// （ui-jobs/src/client/JobsSection.tsx:350 的 cleared，形状见 jobs-store.ts:17）。
/// 原版只是**客户端隐藏**：登记表仍有记录，之后结算的行会正常再出现。
/// [settledOpen] 是用户对「已结束」段的显式开合；未显式操作过（null）时，
/// 只在**没有进行中**工作的情况下才展开
/// （ui-jobs/src/client/JobsSection.tsx:345-346、:361）——
/// 纯已结束的列表默认打开。
JobSections buildJobSections(
  List<JobInfo> jobs, {
  Set<String> clearedKeys = const <String>{},
  bool? settledOpen,
}) {
  final rows = orderedJobs(jobs);
  final live = rows.where(jobIsLive).toList();
  final settled = rows
      .where((job) => !jobIsLive(job) && !clearedKeys.contains(job.id))
      .toList();
  final settledExpanded = settledOpen ?? live.isEmpty;
  return JobSections(
    live: live,
    settled: settled,
    settledExpanded: settledExpanded,
  );
}

/// 点「清空」之后的新集合（原版 clearSettled，
/// ui-jobs/src/client/JobsSection.tsx:432-437）。
///
/// 把当前**已结束段全部**加进隐藏集合；已结束段里被展开的那一行也随之收起
/// （ui-jobs/src/client/JobsSection.tsx:434-436）。进行中的行不受影响。
Set<String> clearSettledJobs(
  Set<String> clearedKeys,
  List<JobInfo> settledRows,
) {
  final next = <String>{...clearedKeys};
  for (final job in settledRows) {
    next.add(job.id);
  }
  return next;
}

/// 状态点颜色：原版 StateDot 的语义档绑定 --dsw-alias-state-* 四色。
///
/// DshPalette 只有 businessPrimary 一档是语义字段，其余取 DshColors 常量
/// （theme.dart:45-51，实测值即 --dsw-alias-state-* 的亮色绑定）。
Color jobDotColor(JobDotState state, DshPalette pal) {
  switch (state) {
    case JobDotState.ongoing:
      return pal.businessPrimary;
    case JobDotState.warning:
      return DshColors.warn;
    case JobDotState.done:
      return DshColors.success;
    case JobDotState.error:
      return DshColors.error;
  }
}