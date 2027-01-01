/// 程序调用头行 + 子调用列表（批次 r2a，条目 A8 / A9 / A34 的渲染层）。
///
/// 原版依据：`ui-tool/src/client/tool/components/ProgramCallRow.tsx:98-137`（头行）
/// 与 `ui-tool/src/client/tool/ToolCallTree.tsx:59-112`（子调用限流行）。
/// 数据判据全部在 `r2a_program_call.dart`（活动表、标题、×N、状态尾、限流常量）。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';
import 'chat_metrics.dart';
import 'motion.dart';
import 'r2a_program_call.dart';

/// 活动 → 图标（原版 `ACTIVITY_ICONS`，`ProgramCallRow.tsx:28-46`）。
///
/// 原版用一整套 ui-primitives 线性图标；本工程 `DshIcons` 只有 16 个字形，
/// 所以按「同一语义家族」回落（与 `process_group_view.dart` 的
/// `processGroupIcon` 同一张回落表），**文案不受影响**。
(Path, List<double>) programActivityIcon(SubCallActivity activity) {
  switch (activity) {
    case SubCallActivity.read:
    case SubCallActivity.sessions:
      return (DshIcons.folderOpen, DshIcons.folderOpenVb);
    case SubCallActivity.search:
      return (DshIcons.search, DshIcons.searchVb);
    case SubCallActivity.edit:
    case SubCallActivity.plugins:
    case SubCallActivity.deliverables:
      return (DshIcons.dataIcon, DshIcons.dataIconVb);
    case SubCallActivity.commands:
    case SubCallActivity.web:
    case SubCallActivity.computer:
    case SubCallActivity.browser:
      return (DshIcons.dataIcon, DshIcons.dataIconVb);
    case SubCallActivity.agents:
    case SubCallActivity.messages:
      return (DshIcons.agentPreset, DshIcons.agentPresetVb);
    case SubCallActivity.plan:
    case SubCallActivity.tasks:
      return (DshIcons.planIcon, DshIcons.planIconVb);
    case SubCallActivity.questions:
    case SubCallActivity.skills:
    case SubCallActivity.workflows:
      return (DshIcons.sparkle, DshIcons.sparkleVb);
  }
}

/// 程calls 头行（原版 `ProgramCallRow`）。
///
/// 形态（`ProgramCallRow.module.css:1-5` 的注释逐行）：
/// `[16 leading] gap6 [activity][5 count] gap8 [2×2 dot] gap8 [description] gap8
///  [2×2 dot] gap8 [state]`；窄行只截断描述，其余保持完整。
///   * 计数从**第二个**子调用起出现（`:113`）；
///   * 状态尾只在失败/中断时出现（`:122-130`）。
class ProgramCallRow extends StatefulWidget {
  const ProgramCallRow({
    super.key,
    required this.toolName,
    required this.description,
    required this.phase,
    required this.subCallNames,
    this.denialSummary,
    this.open,
    this.collapsible = true,
    this.onToggle,
    this.body,
  });

  /// 程序工具的真实名（`run_code` / `cua_run_code`），用于 `data-program-call`。
  final String toolName;

  /// 参数摘要（原版 `model.summary`）；被自动审核拒绝时整段为空（`:77-78`）。
  final String description;

  /// 原版 `model.state`：`preparing` / `running` / `ok` / `error` / `stopped`。
  final String phase;

  final List<String> subCallNames;
  final String? denialSummary;

  /// 受控开合；null 表示自管（原版 `useDisclosure()`）。
  final bool? open;

  /// 原版 `collapsible`：Verbose 档为 false（强制展开且不可折叠，`ToolCallTree.tsx:196-210`）。
  final bool collapsible;

  final VoidCallback? onToggle;

  /// 展开后的正文（源码行 + 子调用行）。
  final Widget? body;

  @override
  State<ProgramCallRow> createState() => _ProgramCallRowState();
}

class _ProgramCallRowState extends State<ProgramCallRow> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final ChatMetrics m = ChatMetricsScope.of(context);
    final bool reduce = reduceMotionOf(context);
    final bool open = widget.open ?? _open;
    // 原版 `:97` 的 disclosed = state !== 'preparing'：准备阶段没有披露。
    final bool disclosed = widget.phase != 'preparing';
    final bool expandable = disclosed && widget.collapsible && widget.body != null;
    final SubCallActivity? activity = programHeaderActivity(widget.subCallNames);
    final String title = programHeaderTitle(
      subCallNames: widget.subCallNames,
      description: widget.description,
    );
    final String? count = programSubCallCount(widget.subCallNames.length);
    final String? stateDetail = programStateDetail(
      state: widget.phase,
      denialSummary: widget.denialSummary,
    );
    final bool running = widget.phase == 'running' || widget.phase == 'preparing';
    final bool failed = widget.phase == 'error';

    final (Path iconPath, List<double> iconVb) = activity == null
        ? (DshIcons.dataIcon, DshIcons.dataIconVb)
        : programActivityIcon(activity);
    final double size = m.secondarySize(13);
    final double line = m.line(24);
    final TextStyle titleStyle = DshText.secondary.copyWith(
      color: pal.labelTertiary,
      fontSize: size,
      height: line / size,
    );
    final TextStyle metaStyle = titleStyle.copyWith(color: pal.labelCaption);
    final Color errorColor = pal.dark
        ? const Color(0xFFF25A5A)
        : const Color(0xFFEC1313);
    final TextStyle detailStyle = metaStyle.copyWith(
      color: failed ? errorColor : pal.labelTertiary,
    );

    Widget sepp() => Container(
          width: 2,
          height: 2,
          margin: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: pal.labelCaption,
            borderRadius: BorderRadius.circular(1),
          ),
        );

    final Widget row = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: expandable
          ? () {
              final VoidCallback? onToggle = widget.onToggle;
              if (onToggle != null) {
                onToggle();
              } else {
                setState(() => _open = !_open);
              }
            }
          : null,
      child: SizedBox(
        height: line,
        child: Row(
          children: <Widget>[
            SizedBox(
              width: m.size(16),
              height: m.size(16),
              child: Center(
                child: DshIcon(
                  path: iconPath,
                  viewBox: iconVb,
                  size: m.size(14),
                  color: pal.labelTertiary,
                ),
              ),
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: titleStyle,
              ),
            ),
            if (count != null) ...<Widget>[
              // 原版 `.count { margin-left: 5px; ... tabular-nums }`（:21-28）。
              const SizedBox(width: 5),
              Text(count, style: metaStyle.copyWith(fontFeatures: const <FontFeature>[FontFeature.tabularFigures()])),
            ],
            if (widget.subCallNames.isNotEmpty && widget.description.isNotEmpty) ...<Widget>[
              sepp(),
              Flexible(
                child: Text(
                  widget.description,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: metaStyle,
                ),
              ),
            ],
            if (stateDetail != null) ...<Widget>[
              sepp(),
              Text(stateDetail, style: detailStyle),
            ],
            if (expandable) ...<Widget>[
              const SizedBox(width: 7),
              Padding(
                padding: const EdgeInsets.only(right: 2),
                child: Transform.rotate(
                  angle: (open ? 45 : -45) * 3.141592653589793 / 180,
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
          ],
        ),
      ),
    );

    // 运行中整行 shimmer（原版 `running={state === 'running' || state === 'preparing'}`
    // 交给 DisclosureRow 的 TextShimmer，`ProgramCallRow.tsx:105`）。
    final Widget decorated = running && !reduce
        ? _ProgramShimmer(pal: pal, child: row)
        : row;
    final Widget? body = widget.body;
    if (!expandable && !open) return decorated;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        decorated,
        // 同上：running/preparing 期间 body 持续增长，缓动追不上。
        // 不用 `Duration.zero`（RenderAnimatedSize 会在 performLayout 里重排自己
        // 触发断言），运行期直接渲染内容，跑完再恢复 160ms 动画。
        if (reduce || running)
          open && body != null ? body : const SizedBox(width: double.infinity)
        else
          AnimatedSize(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOut,
            alignment: Alignment.topCenter,
            child: open && body != null ? body : const SizedBox(width: double.infinity),
          ),
      ],
    );
  }
}

/// 子调用列表（原版 `SubCallList`，`ToolCallTree.tsx:59-112`）。
///
/// 上限内全列（行间 gap 4）；超过 24 条先列 20 条，末尾一行
/// 「显示更多（已折叠 N 项）」，每次激活把列数翻倍直到全部列出。
class SubCallList extends StatefulWidget {
  const SubCallList({
    super.key,
    required this.total,
    required this.builder,
  });

  final int total;

  /// 第 i 条（0 起）子调用的渲染。
  final Widget Function(int index) builder;

  @override
  State<SubCallList> createState() => _SubCallListState();
}

class _SubCallListState extends State<SubCallList> {
  late int _limit = kSubCallListInitial;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final ChatMetrics m = ChatMetricsScope.of(context);
    final int listed = subCallListedCount(total: widget.total, limit: _limit);
    final int omitted = widget.total - listed;
    final double size = m.secondarySize(13);
    final double line = m.line(24);
    void reveal() => setState(() => _limit = subCallNextLimit(_limit));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (int i = 0; i < listed; i++)
          Padding(
            padding: EdgeInsets.only(top: i == 0 ? 0 : 4),
            child: widget.builder(i),
          ),
        if (omitted > 0)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Semantics(
              button: true,
              label: subCallsOmittedLabel(omitted),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: reveal,
                child: SizedBox(
                  height: line,
                  child: Row(
                    children: <Widget>[
                      // 原版图标 `IconEllipsisOutlineRegular`；本工程无该字形，
                      // 用同族的三点省略号以 `…` 文字代替（差异写进报告）。
                      SizedBox(
                        width: m.size(16),
                        height: m.size(16),
                        child: Center(
                          child: Text('…', style: TextStyle(color: pal.labelTertiary, fontSize: size)),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        subCallsOmittedLabel(omitted),
                        style: DshText.secondary.copyWith(
                          color: pal.labelTertiary,
                          fontSize: size,
                          height: line / size,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// 运行中整行 shimmer：与 `process_group_view.dart` 的 `_ShimmerTitle` 同一机制
/// （ShaderMask 扫一条渐变），只是包住整行宽度。
class _ProgramShimmer extends StatefulWidget {
  const _ProgramShimmer({required this.pal, required this.child});

  final DshPalette pal;
  final Widget child;

  @override
  State<_ProgramShimmer> createState() => _ProgramShimmerState();
}

class _ProgramShimmerState extends State<_ProgramShimmer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
  );

  @override
  void initState() {
    super.initState();
    _c.repeat();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (BuildContext context, Widget? child) => ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (Rect bounds) => LinearGradient(
          begin: Alignment(-1.0 + 2.4 * _c.value, 0),
          end: Alignment(2.4 * _c.value - 1.0 + 1.0, 0),
          colors: <Color>[widget.pal.labelTertiary, Colors.white, widget.pal.labelTertiary],
          stops: const <double>[0.0, 0.5, 1.0],
        ).createShader(bounds),
        child: child,
      ),
      child: widget.child,
    );
  }
}
