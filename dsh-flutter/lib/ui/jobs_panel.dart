/// 作业面板：进行中 / 已结束分组 + 已结束计数 + 清空 + 行内实时输出面板。
///
/// 逐条对照桌面版 ui-jobs/src/client/JobsSection.tsx（该包里没有
/// JobListAction.tsx 这个文件，真名是 JobsSection.tsx）：
///
///   1. 段头（只有已结束段有，进行中没有）
///      * √ 进行中行直接平铺进列表，`前面没有段头`：ui-jobs/src/client/JobsSection.tsx:482
///        `{shownLive.map(item)}` 直接把行塞进 :481 的 <ul>，进行中只有折叠行（:483）。
///        原版 locales ui-jobs/src/client/locales.ts:8-47 也无 section.live 键；
///      * 已结束段头 = 折叠开关「已结束 {count}」+「清空」——
///        ui-jobs/src/client/JobsSection.tsx:486-501
///        （.sectionToggle / .sectionClear，ui-jobs/src/client/JobsSection.module.css:44-68：
///        gap 2、padding 0、tertiary、xxs-12、tabular-nums；
///        chevron 收起 -90 度、展开 0 度，ui-jobs/src/client/JobsSection.module.css:70-77）；
///      * 段头容器 .sectionHeader（ui-jobs/src/client/JobsSection.module.css:28-42）：min-height 24、
///        margin-top 4（:33）、padding 0 6（:34）、上边 0.5px border-l1（:35）；
///        只有它是 <ul> 第一个子元素时（即没有任何进行中行、只有已结束段）才去掉
///        上外边距与上分隔线（.sectionHeader:first-child，ui-jobs/src/client/JobsSection.module.css:39-42）。
///   2. 行
///      * 一行 = 状态点 + 命令（等宽、单行省略）+ 时长 + chevron，
///        kind 与状态进无障碍摘要与 hover card —— 行本体 body，
///        ui-jobs/src/client/JobsSection.tsx:218-225；容器 :243-291
///        （.rowLine，ui-jobs/src/client/JobsSection.module.css:88-97：min-height 28、padding 4 6、gap 8、
///        圆角 sm；.row 同文件 :110-122；.glyph :139-145；.label :147-151；
///        .duration :153-159：12px、tabular-nums）；
///      * 原版不再画 kind 徽章与独立状态列（这两项进了 :222 的 visuallyHidden 摘要与
///        hover card），本工程手机端保留，属呈现层差异；
///      * 原版没有「运行中行是真卡片」的整行底色，只有 :99-103 的 hover 底色；
///      * 行是可点开的按钮（仅当可观测）：:248-261，带 16x20 的 chevron 槽
///        （.chevron，ui-jobs/src/client/JobsSection.module.css:164-173）、展开 180 度
///        （.chevronOpen，ui-jobs/src/client/JobsSection.module.css:175-177）；
///      * 两段式停止按钮 ui-jobs/src/client/JobsSection.tsx:262-286
///        （.stop / .stopArmed / .stopLabel / .stopFailed，
///        ui-jobs/src/client/JobsSection.module.css:181-232）。
///   3. 输出面板
///      * 展开后：gap 提示（ui-jobs/src/client/JobsSection.tsx:297，locales.ts:32）、
///        error 提示（同文件 :299）、终端块（同文件 :301-312：command=label、
///        copyText=label、无自己的状态点、maxLines 不封顶、输出区最高 288px 并自己滚动，
///        ui-jobs/src/client/JobsSection.module.css:234-242）；
///      * .panel margin 2px 6px 6px、.notice margin 0 8px 6px
///        （ui-jobs/src/client/JobsSection.module.css:234-235、:257-266）；
///      * 观察跟随可见性：展开才开流、收起即停（ui-jobs/src/client/JobsSection.tsx:380-390）。
///   4. 时钟
///      * 只有列表打开且**有进行中**时每秒采样一次（ui-jobs/src/client/JobsSection.tsx:372-378），
///        时长文案由 formatDuration 派生（同文件 :130-138，ui-jobs/src/client/locales.ts:29-31）。
///   5. 空表
///      * 可见行为 0 时整段 return null（ui-jobs/src/client/JobsSection.tsx:430）。
///
/// 数据面（本内核）：job/list 回 {id, command, status, startedAt, finishedAt?,
/// exitCode?, output?}（dsh-core-cpp/src/core/agent_ops.cc:374-384）。没有
/// job/follow 观测流（src/pluginhost/shims/ctx-data.js:1137 明写），所以
/// 「实时输出」在本工程等于「拉取时内核已回填的那段输出」：面板结构、复制、
/// 丢失提示都照原版，只是内容不是逐帧增长。该差异登记在报告「阻塞」一节。
library;


import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../dsh/client.dart';
import '../dsh/jobs_view.dart';
import '../dsh/models.dart';
import '../dsh/theme.dart';
import 'chat_metrics.dart';
import 'motion.dart';

/// 一次「停止」按下的阶段（原版 KillState，
/// ui-jobs/src/client/JobsSection.tsx:190）。
enum _KillState { idle, armed, pending, failed }

/// 「待确认」自动解除时长（原版 KILL_ARM_MS=3000，
/// ui-jobs/src/client/JobsSection.tsx:65）。
const int _kKillArmMs = 3000;

/// 停止失败提示保留时长（原版 KILL_FAILED_MS=4000，
/// ui-jobs/src/client/JobsSection.tsx:68）。
const int _kKillFailedMs = 4000;


/// 会话里的作业面板（原版 JobsSection 组件的列表本体，
/// ui-jobs/src/client/JobsSection.tsx:336-507，见文件头对照表）。
class JobsPanel extends StatefulWidget {
  const JobsPanel({super.key, required this.pal, required this.client});

  /// 语义配色（由宿主页面传入，避免每行重建主题查找）。
  final DshPalette pal;

  /// 会话客户端：job/list 与 job/kill 都走它。
  final DshClient client;

  @override
  State<JobsPanel> createState() => JobsPanelState();
}

/// [JobsPanel] 的状态：清单、清空集、开合态、时钟与停止按钮节奏。
class JobsPanelState extends State<JobsPanel> {
  List<JobInfo> _items = const [];

  /// 已被「清空」隐藏的行 id（原版 cleared，ui-jobs/src/client/JobsSection.tsx:350；
  /// 形状见 ui-jobs/src/client/jobs-store.ts:17）。
  final Set<String> _clearedKeys = <String>{};

  /// 「已结束」段的显式开合；null = 用户还没动过（原版 settledOpen，
  /// ui-jobs/src/client/JobsSection.tsx:347）。
  bool? _settledOpen;

  /// 当前展开的那一行（原版 expandedKey，ui-jobs/src/client/JobsSection.tsx:343）。
  String? _expandedKey;

  /// 时钟采样（原版 now，ui-jobs/src/client/JobsSection.tsx:344）：
  /// 有进行中工作时每秒推进（同文件 :372-378）。
  int _now = DateTime.now().millisecondsSinceEpoch;

  /// 停止按钮的阶段与所属行（原版 killPhase，
  /// ui-jobs/src/client/JobsSection.tsx:353）：同时只允许一行
  /// 处于 armed / pending / failed。
  String? _killKey;
  _KillState _killState = _KillState.idle;

  Timer? _killTimer;

  /// 轮询定时器。原版靠 jobs roster 流自动推送，本内核没有该推送
  /// （ctx-data.js:1137）；有进行中时 1s 一次（秒针 + 状态收敛），
  /// 只有已结束时 3s 一次（只为新作业出现），全空停表。
  Timer? _poll;

  bool _loading = false;

  @override
  void initState() {
    super.initState();
    unawaited(refresh());
  }

  @override
  void didUpdateWidget(covariant JobsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.client != widget.client) unawaited(refresh());
  }

  @override
  void dispose() {
    _poll?.cancel();
    _killTimer?.cancel();
    super.dispose();
  }

  /// 重新拉一次 job/list（供宿主在切会话等时机调用）。
  Future<void> refresh() async {
    if (_loading || !mounted) return;
    _loading = true;
    try {
      final list = await widget.client.loadJobs();
      if (!mounted) return;
      setState(() => _items = list);
      _syncPolling();
    } finally {
      _loading = false;
    }
  }

  /// 只拉清单、不重排轮询（轮询回调自己用）。
  Future<void> _reload() async {
    if (_loading || !mounted) return;
    _loading = true;
    try {
      final list = await widget.client.loadJobs();
      if (!mounted) return;
      setState(() => _items = list);
    } finally {
      _loading = false;
    }
  }

  void _syncPolling() {
    _poll?.cancel();
    _poll = null;
    if (_items.isEmpty) return;
    final hasLive = _items.any(jobIsLive);
    _poll = Timer.periodic(Duration(seconds: hasLive ? 1 : 3), (_) {
      if (!mounted) return;
      if (hasLive) {
        setState(() => _now = DateTime.now().millisecondsSinceEpoch);
      }
      unawaited(_reload());
    });
  }

  /// 「清空」：把当前已结束段全部隐藏，并收起其中被展开的行
  /// （原版 ui-jobs/src/client/JobsSection.tsx:432-437）。
  void _clearSettled(List<JobInfo> settledRows) {
    setState(() {
      _clearedKeys.addAll(clearSettledJobs(_clearedKeys, settledRows));
      if (_expandedKey != null &&
          settledRows.any((job) => job.id == _expandedKey)) {
        _expandedKey = null;
      }
    });
  }

  /// 切换展开（原版 ui-jobs/src/client/JobsSection.tsx:446-448）：同一行再点即收起。
  void _toggle(String id) {
    setState(() => _expandedKey = _expandedKey == id ? null : id);
  }

  /// 两段式停止（原版 pressKill，ui-jobs/src/client/JobsSection.tsx:411-428）：
  /// 第一下 arm，第二下才真发。
  void _pressKill(JobInfo job) {
    final key = job.id;
    if (_killKey != key || _killState != _KillState.armed) {
      _setKill(key, _KillState.armed);
      return;
    }
    _setKill(key, _KillState.pending);
    unawaited(widget.client.killJob(key).then((ok) {
      if (!mounted) return;
      // 被受理就先保持 pending：行状态由下一次 job/list 收敛成 stopping，
      // 按钮随之消失（原版 ui-jobs/src/client/JobsSection.tsx:418-423 的注释同义）。
      // job/kill 的返回值是错误文本（null = 成功），不是布尔（client.dart:3247-3255）。
      if (_killKey == key) {
        _setKill(key, ok == null ? _KillState.pending : _KillState.failed);
      }
      unawaited(_reload());
    }));
  }

  void _setKill(String key, _KillState state) {
    _killTimer?.cancel();
    _killTimer = null;
    setState(() {
      _killKey = key;
      _killState = state;
    });
    // armed / failed 自行退场（原版 ui-jobs/src/client/JobsSection.tsx:396-403）；
    // pending 等 RPC 或行状态。
    if (state == _KillState.armed || state == _KillState.failed) {
      final ms = state == _KillState.armed ? _kKillArmMs : _kKillFailedMs;
      _killTimer = Timer(Duration(milliseconds: ms), () {
        if (!mounted) return;
        setState(() {
          _killKey = null;
          _killState = _KillState.idle;
        });
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final sections = buildJobSections(
      _items,
      clearedKeys: _clearedKeys,
      settledOpen: _settledOpen,
    );
    // 可见行为 0 时整段不画（原版 ui-jobs/src/client/JobsSection.tsx:430）。
    if (!sections.hasJobs) return const SizedBox.shrink();

    final pal = widget.pal;
    final labelStyle = TextStyle(
      fontSize: 11,
      height: 16 / 11,
      color: pal.labelTertiary,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        // √ 进行中行直接平铺，前面不画段头：原版
        // ui-jobs/src/client/JobsSection.tsx:482 `{shownLive.map(item)}` 就是把行
        // 直接塞进 :481 的 <ul>，进行中只有折叠行（:483），没有段头容器。
        // 原版 locales ui-jobs/src/client/locales.ts:8-47 也没有 section.live 这个键。
        for (final job in sections.live) _jobItem(pal, job, live: true),
        if (sections.settled.isNotEmpty) ...[
          _SectionHeader(
            pal: pal,
            // √ 原版 .sectionHeader:first-child（ui-jobs/src/client/JobsSection.module.css:39-42）
            // 在只有已结束段时才命中——那时这个段头是 <ul> 的第一个子元素，于是
            // 去掉上外边距与上分隔线（:40-41）；一旦前面有进行中行，它就是第 N 个子元素，
            // 保留 :33 的 margin-top 4 与 :35 的 0.5px border-top。
            // 进行中段头删掉后，本工程这里的判据与原版完全同构，不再是自造逻辑。
            first: sections.live.isEmpty,
            // 折叠开关「已结束 {count}」（原版
            // ui-jobs/src/client/JobsSection.tsx:486-495）。
            childWidget: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () =>
                  setState(() => _settledOpen = !sections.settledExpanded),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    AnimatedRotation(
                      turns: sections.settledExpanded ? 0 : -0.25,
                      duration: reduceMotionOf(context)
                          ? Duration.zero
                          : const Duration(milliseconds: 120),
                      child: Icon(
                        Icons.expand_more,
                        size: 12,
                        color: pal.labelTertiary,
                      ),
                    ),
                    const SizedBox(width: 3),
                    Text(
                      JobLocale.sectionSettledCount(sections.settled.length),
                      style: labelStyle,
                    ),
                  ],
                ),
              ),
            ),
            // 「清空」（原版 ui-jobs/src/client/JobsSection.tsx:496-498）。
            trailing: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _clearSettled(sections.settled),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Text(JobLocale.sectionClear, style: labelStyle),
              ),
            ),
          ),
          if (sections.settledExpanded)
            for (final job in sections.settled)
              _jobItem(pal, job, live: false),
        ],
      ],
    );
  }

  Widget _jobItem(DshPalette pal, JobInfo job, {required bool live}) {
    final observable = jobIsObservable(job);
    final expanded = observable && _expandedKey == job.id;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _JobRowLine(
          pal: pal,
          job: job,
          now: _now,
          live: live,
          observable: observable,
          expanded: expanded,
          onToggle: observable ? () => _toggle(job.id) : null,
          killState: _killKey == job.id ? _killState : _KillState.idle,
          onKill: job.status == kJobRunning ? () => _pressKill(job) : null,
        ),
        if (expanded) _JobOutputPanel(pal: pal, job: job, live: live),
      ],
    );
  }
}

/// 段头容器（.sectionHeader，ui-jobs/src/client/JobsSection.module.css:28-42）：
/// min-height 24、margin-top 4、padding 0 6、上边 0.5px border-l1；
/// 第一段去掉上边线与上外边距（同文件 :39-42）。
class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    required this.pal,
    required this.childWidget,
    this.first = false,
    this.trailing,
  });

  final DshPalette pal;
  final Widget childWidget;
  final bool first;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: EdgeInsets.only(left: 4, right: 4, top: first ? 0 : 4, bottom: 1),
      padding: const EdgeInsets.only(top: 4, bottom: 3),
      decoration: first
          ? null
          : BoxDecoration(
              border: Border(
                top: BorderSide(color: pal.borderL1, width: 0.5),
              ),
            ),
      child: Row(
        children: [
          Expanded(
            child: Align(alignment: Alignment.centerLeft, child: childWidget),
          ),
          ?trailing,
        ],
      ),
    );
  }
}
/// 一条作业行（原版 JobItem 的 rowLine 部分，
/// ui-jobs/src/client/JobsSection.tsx:243-291）。
///
/// 几何逐条照 ui-jobs/src/client/JobsSection.module.css:84-177：
///   * .rowLine：flex、align-items center、gap 8、min-height 28、padding 4 6、圆角 sm；
///   * .row：flex 1、gap 8、min-width 0；
///   * .glyph：16x20 居中；.label：13/20、flex 1；
///   * .duration：12px、20 行高、tabular-nums、tertiary；
///   * .chevron：16x20、pointer-events none、tertiary；
///   * √ kind 不画可见文本：原版 ui-jobs/src/client/JobsSection.tsx:217 明写
///     "The row shows the command alone"，kind 只进 :222 的 visuallyHidden 摘要与
///     :237 的 hover card。本工程此前画过一个写死 'shell' 的可见徽章，已删除，
///     改为把 kind 放进行的 Semantics label。
///   * × 原版行内也没有独立的 .status 列（状态同样只进 :222 摘要与 :237 hover card）；
///     × 也没有运行中行的专属底色（只有 :99-103 的 hover 底色）。
///     这两项仍是本工程的呈现层差异，登记为阻塞。
class _JobRowLine extends StatelessWidget {
  const _JobRowLine({
    required this.pal,
    required this.job,
    required this.now,
    required this.live,
    required this.observable,
    required this.expanded,
    required this.onToggle,
    required this.killState,
    required this.onKill,
  });

  final DshPalette pal;
  final JobInfo job;
  final int now;
  final bool live;
  final bool observable;
  final bool expanded;
  final VoidCallback? onToggle;
  final _KillState killState;
  final VoidCallback? onKill;

  @override
  Widget build(BuildContext context) {
    final reduce = reduceMotionOf(context);
    final status = jobStatusLabel(job.status);
    final detail = jobDetail(job);
    // 时长 tooltip：运行中「已运行 {duration}」，已结束「耗时 {duration}」
    // × 原版时长单元格不带 tooltip（ui-jobs/src/client/JobsSection.tsx:223），
    // 也无 duration.title.* 键（ui-jobs/src/client/locales.ts:8-47 全表无）。
    // 文案出处缺失，登记为阻塞。
    final durationCell = Tooltip(
      message: jobDurationTitle(job, now),
      child: Text(
        formatJobDuration(jobElapsedMs(job, now)),
        style: TextStyle(
          fontSize: 11,
          height: 18 / 11,
          color: pal.labelTertiary,
          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        ),
      ),
    );

    // √ 原版把 kind 与状态放进一行**对视觉隐藏**的摘要，供读屏读取：
    // ui-jobs/src/client/JobsSection.tsx:222
    // `<span className={css.visuallyHidden}>{`${job.kind} · ${state}`}</span>`。
    // 行内不再画任何 kind 可见文本（:217 的注释：「The row shows the command alone;
    // the kind and state reach assistive technology here and sighted users in the hover card」）。
    // 本工程没有 hover card，所以 hover card 那一路（:237 的 lines: [job.kind]）不落地；
    // 这里用 Semantics 的 label 承接同一份摘要，视觉上不可见，行为与原版一致。
    final String kindStateSummary = '${job.kind} · ${detail ?? status}';

    final List<Widget> body = live
        // 运行中：叠排主副两行（原版把 kind 与状态收进 :222 的无障碍摘要，
        // 行内只画一行 body，见 ui-jobs/src/client/JobsSection.tsx:218-225）。
        ? <Widget>[
            // 点档由状态 + 退出码一起决定（原版 dotState(job)，ui-jobs/src/client/JobsSection.tsx:100-110）。
            _StateDot(pal: pal, state: jobDotState(job.status, exitCode: job.exitCode)),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    job.command,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: DshFonts.code,
                      fontSize: 12,
                      height: 17 / 12,
                      color: pal.labelPrimary,
                    ),
                  ),
                  Row(
                    children: [
                      // × 原版行内不画 kind 可见文本（只进无障碍摘要与 hover card，
                      // ui-jobs/src/client/JobsSection.tsx:217、:222、:237）。
                      // 这里原先是一个写死 'shell' 的可见徽章：既是编造值，又与原版不符，已删除。
                      // 运行中显示 detail（没有就用状态文案）：
                      // 原版 ui-jobs/src/client/JobsSection.tsx:216 与 :222。
                      Expanded(
                        child: Text(
                          detail ?? status,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10,
                            height: 16 / 10,
                            color: pal.labelTertiary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      durationCell,
                      const SizedBox(width: 6),
                      _ChevronBox(pal: pal, open: expanded, reduce: reduce),
                    ],
                  ),
                ],
              ),
            ),
          ]
        // 已结束：单行横排（原版 ui-jobs/src/client/JobsSection.tsx:218-225）。
        : <Widget>[
            // 已结束行同理：completed 且退出码非 0 / 非缺席时是 warning（.tsx:104）。
            _StateDot(pal: pal, state: jobDotState(job.status, exitCode: job.exitCode)),
            // × 同上：kind 不作为可见文本出现在行内（JobsSection.tsx:217/:222/:237），已删除徽章。
            Expanded(
              child: Text(
                job.command,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: DshFonts.code,
                  fontSize: 12,
                  height: 17 / 12,
                  color: pal.labelTertiary,
                ),
              ),
            ),
            const SizedBox(width: 6),
            // .status 的 max-width: 60% 换成 132px 上限（行宽在手机上不定死）。
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 132),
              child: Text(
                detail ?? status,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10,
                  height: 16 / 10,
                  color: pal.labelTertiary,
                ),
              ),
            ),
            const SizedBox(width: 6),
            durationCell,
            if (observable) ...[
              const SizedBox(width: 6),
              _ChevronBox(pal: pal, open: expanded, reduce: reduce),
            ],
          ];

    return Padding(
      padding: const EdgeInsets.only(bottom: 1),
      child: Container(
        // × 原版没有运行中行的专属卡片样式：.rowLine 对所有行 ，
        // 只有 :99-103 的 hover 底色。本工程整行底色属呈现层差异，登记为阻塞。
        margin: EdgeInsets.only(left: live ? 2 : 0, right: live ? 8 : 0),
        padding: live ? const EdgeInsets.fromLTRB(2, 4, 8, 4) : EdgeInsets.zero,
        decoration: live
            ? BoxDecoration(
                color: pal.dark ? DshColors.nb900 : DshColors.nb75,
                borderRadius: BorderRadius.circular(DshRadius.md),
              )
            : null,
        child: Row(
          children: [
            // 行本体：min-height 28、padding 4 6、gap 8、圆角 sm
            // （.rowLine，ui-jobs/src/client/JobsSection.module.css:88-97）。
            Expanded(
              child: Semantics(
                button: onToggle != null,
                // √ kind 与状态的无障碍摘要（原版 ui-jobs/src/client/JobsSection.tsx:222）。
                // 带上它之后，读屏会念「pwsh · 运行中」这样的整句，而屏幕上只显示命令。
                label: kindStateSummary,
                child: GestureDetector(
                  onTap: onToggle,
                  behavior: HitTestBehavior.opaque,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 28),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 4,
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: body,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (onKill != null) ...[
              const SizedBox(width: 6),
              _KillButton(
                pal: pal,
                state: killState,
                label: job.command,
                onPress: onKill!,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 状态点（原版 StateDot）：ongoing 是品牌蓝呼吸点，其余是实心点。
class _StateDot extends StatefulWidget {
  const _StateDot({required this.pal, required this.state});

  final DshPalette pal;
  final JobDotState state;

  @override
  State<_StateDot> createState() => _StateDotState();
}

class _StateDotState extends State<_StateDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  );

  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    if (widget.state != JobDotState.ongoing || reduceMotionOf(context)) {
      _c.value = 1;
    } else {
      _c.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  Widget _dot(Color color) => Container(
        width: 6,
        height: 6,
        margin: const EdgeInsets.only(right: 6),
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      );

  @override
  Widget build(BuildContext context) {
    final color = jobDotColor(widget.state, widget.pal);
    if (widget.state != JobDotState.ongoing) return _dot(color);
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        final t = Curves.easeInOut.transform(_c.value);
        return _dot(color.withValues(alpha: 0.35 + 0.65 * t));
      },
    );
  }
}

/// 展开指示（本工程自绘方框；原版是裸 .chevron 槽，16x20 且无描边，
/// ui-jobs/src/client/JobsSection.module.css:164-173）。20x20、0.5px 描边、圆角 sm
/// 属呈现层差异，登记为阻塞。
class _ChevronBox extends StatelessWidget {
  const _ChevronBox({
    required this.pal,
    required this.open,
    required this.reduce,
  });

  final DshPalette pal;
  final bool open;
  final bool reduce;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 20,
      height: 20,
      decoration: BoxDecoration(
        border: Border.all(color: pal.borderL2, width: 0.5),
        borderRadius: BorderRadius.circular(DshRadius.sm),
      ),
      child: Center(
        child: AnimatedRotation(
          // 展开 180 度（.chevronOpen，ui-jobs/src/client/JobsSection.module.css:175-177）。
          turns: open ? 0.5 : 0,
          duration: reduce ? Duration.zero : const Duration(milliseconds: 120),
          child: Icon(Icons.expand_more, size: 12, color: pal.labelTertiary),
        ),
      ),
    );
  }
}

/// 两段式停止按钮（原版 ui-jobs/src/client/JobsSection.tsx:262-286；
/// .stop / .stopArmed / .stopLabel / .stopFailed，
/// ui-jobs/src/client/JobsSection.module.css:181-232）。
///
/// 原版是 24px 高、margin -2px -4px 的图标按钮；armed 时撑成「图标 + 确认停止」
/// 胶囊（.stopArmed :214-222、.stopLabel :224-228），failed 转错误色
/// （.stopFailed :230-232）。本工程的 20px 方框属呈现层差异，登记为阻塞。
class _KillButton extends StatelessWidget {
  const _KillButton({
    required this.pal,
    required this.state,
    required this.label,
    required this.onPress,
  });

  final DshPalette pal;
  final _KillState state;
  final String label;
  final VoidCallback onPress;

  @override
  Widget build(BuildContext context) {
    final armed = state == _KillState.armed;
    final failed = state == _KillState.failed;
    final pending = state == _KillState.pending;
    // --dsw-alias-state-error-primary：亮 red-600 / 暗 red-400
    // （design-platform.css:288 / :440，与 tool_row.dart:680-683 同一取值）。
    final errorPrimary =
        pal.dark ? const Color(0xFFF25A5A) : const Color(0xFFEC1313);
    final title = armed
        ? JobLocale.killConfirm
        : failed
            ? JobLocale.killFailed
            : JobLocale.killStop(label);
    return Semantics(
      button: true,
      enabled: !pending,
      label: title,
      child: Tooltip(
        message: title,
        child: GestureDetector(
          onTap: pending ? null : onPress,
          behavior: HitTestBehavior.opaque,
          child: Container(
            height: 20,
            padding: armed
                ? const EdgeInsets.symmetric(horizontal: 7)
                : const EdgeInsets.symmetric(horizontal: 5),
            decoration: BoxDecoration(
              border: Border.all(
                color: armed || failed
                    ? errorPrimary.withValues(alpha: 0.45)
                    : pal.borderL2,
                width: 0.5,
              ),
              borderRadius: BorderRadius.circular(DshRadius.sm),
              color: armed
                  ? errorPrimary.withValues(alpha: 0.12)
                  : (pal.dark ? DshColors.nb850 : DshColors.nb00),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.stop,
                  size: 10,
                  color: armed || failed ? errorPrimary : pal.labelSecondary,
                ),
                if (armed) ...[
                  const SizedBox(width: 4),
                  Text(
                    JobLocale.killConfirmAction,
                    style: TextStyle(
                      fontSize: 11,
                      height: 18 / 11,
                      color: errorPrimary,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 行内输出面板（原版 ui-jobs/src/client/JobsSection.tsx:294-315）。
///
/// 结构：gap 提示 → error 提示 → 终端块。
///   * .panel margin 2px 6px 6px（ui-jobs/src/client/JobsSection.module.css:234-242）；
///   * .notice margin 0 8px 6px、11/16、tertiary；.noticeError 转错误色
///     （ui-jobs/src/client/JobsSection.module.css:257-266）；
///   * 终端块：命令 = label（等宽）、输出区最高 288px 并在自己内部滚动（不折中段行）、
///     不画自己的状态点（行上已经有）、复制的是**命令**
///     （原版 ui-jobs/src/client/JobsSection.tsx:305 copyText={job.label}）。
class _JobOutputPanel extends StatefulWidget {
  const _JobOutputPanel({
    required this.pal,
    required this.job,
    required this.live,
  });

  final DshPalette pal;
  final JobInfo job;
  final bool live;

  @override
  State<_JobOutputPanel> createState() => _JobOutputPanelState();
}

class _JobOutputPanelState extends State<_JobOutputPanel> {
  bool _copied = false;
  Timer? _copiedTimer;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.job.command));
    if (!mounted) return;
    setState(() => _copied = true);
    _copiedTimer?.cancel();
    // 原版 TerminalBlock 的「已复制」1.2s 后回退成「复制」。
    _copiedTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    final text = widget.job.output ?? '';
    final labelStyle = TextStyle(
      fontSize: 11,
      height: 16 / 11,
      color: pal.labelTertiary,
    );
    return Padding(
      // .panel：margin 0 8 8。
      padding: const EdgeInsets.only(left: 8, right: 8, bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // 「……较早的输出已丢弃……」：原版由观测视图的 gapBefore 驱动
          // （ui-jobs/src/client/JobsSection.tsx:297）。本内核没有 job/follow 环坐标
          // （agent_ops.cc:374-384），
          // 条件不存在，所以整行不画（不编）。
          if (jobOutputGapVisible())
            Padding(
              padding: const EdgeInsets.only(left: 8, right: 8, bottom: 6),
              child: Text(JobLocale.outputGap, style: labelStyle),
            ),
          if (text.isEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 8, right: 8, bottom: 6),
              child: Text(JobLocale.terminalNoOutput, style: labelStyle),
            ),
          _TerminalBlock(
            pal: pal,
            command: widget.job.command,
            output: text,
            running: widget.live,
            copied: _copied,
            onCopy: _copy,
          ),
        ],
      ),
    );
  }
}

/// 终端块（原版 TerminalBlock 在 job 面板里的用法）。
///
/// 视觉取本工程既有的 IN/OUT 卡片口径（tool_row.dart:621-657 的 .ioSection：
/// 11/16 小标题、底色 markdown-code-block、圆角 sm、内边距 8）；
/// 顶栏左是运行态文案（ui-jobs/src/client/locales.ts:38-40），
/// 右是「复制/已复制」（ui-jobs/src/client/locales.ts:41-42）；
/// 输出区最高 288px、内部滚动
/// （ui-jobs/src/client/JobsSection.module.css:241）。
class _TerminalBlock extends StatelessWidget {
  const _TerminalBlock({
    required this.pal,
    required this.command,
    required this.output,
    required this.running,
    required this.copied,
    required this.onCopy,
  });

  final DshPalette pal;
  final String command;
  final String output;
  final bool running;
  final bool copied;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final ChatMetrics metrics = ChatMetricsScope.of(context);
    final labelStyle = TextStyle(
      fontSize: metrics.codeSize(11),
      height: metrics.codeSize(16) / metrics.codeSize(11),
      color: pal.labelCaption,
    );
    final bodyStyle = TextStyle(
      fontFamily: DshFonts.code,
      fontSize: metrics.codeSize(12),
      height: metrics.codeSize(18) / metrics.codeSize(12),
      color: pal.labelSecondary,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Text(
              running ? JobLocale.statusRunning : JobLocale.statusCompleted,
              style: labelStyle,
            ),
            const Spacer(),
            GestureDetector(
              onTap: onCopy,
              behavior: HitTestBehavior.opaque,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Text(
                  copied ? JobLocale.terminalCopied : JobLocale.terminalCopy,
                  style: labelStyle,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 2),
        Container(
          width: double.infinity,
          constraints: const BoxConstraints(maxHeight: 288),
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: pal.dark ? DshColors.nb900 : DshColors.nb50,
            borderRadius: BorderRadius.circular(DshRadius.sm),
          ),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                // 命令行：等宽、长命令整行折开（原版 pre-wrap，
                // ui-jobs/src/client/JobsSection.module.css:239-240）。
                Text(command, style: bodyStyle),
                if (output.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  SelectableText(output, style: bodyStyle),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// 输出面板的「输出丢失」提示是否可见。
///
/// 原版由观测流视图的 view.gapBefore 驱动
/// （ui-jobs/src/client/JobsSection.tsx:297，
/// 文案 ui-jobs/src/client/locales.ts:32）。本内核没有 job/follow 环坐标（agent_ops.cc:374-384
/// 只给字符串 output），所以恒 false —— 结构与文案保留，条件不编。
bool jobOutputGapVisible() => false;