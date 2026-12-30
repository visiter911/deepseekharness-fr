/// 过程组（原版 `ChatGroupSeat`）的手机端口径：组头 + 组体 + 开合。
///
/// 与 `step_process_row.dart` 的分工：那个文件是**独立的状态行**；本文件是**真正的
/// 过程组**（原版 `ChatGroupSeat.tsx:133-208`），两者共用同一套文案表
/// （`message.stepProcess.*`，逐字照抄 `locale.ts:8-53`）。
///
/// 原版依据（逐条照抄）：
///   * `dsh-client-ui-chat/src/client/chat/ChatGroupSeat.tsx:28` ——
///     `PROCESS_TITLE_MINIMUM_MS = 150`；
///   * `ChatGroupSeat.tsx:60-83` —— `useStableLiveProcessTitle`：desired 变化后
///     至少保留 150ms 才提交，到点只提交**最新**那一个；
///   * `ChatGroupSeat.tsx:104-114` —— 组头文案：关闭 → 完成摘要；未关闭 →
///     preparing 时 `prepare.*`，否则 `stepProcess.*`；详情只在详细档且未关闭时追加；
///   * `ChatGroupSeat.tsx:117-129` —— 组头是按钮，leading 16px 图标位 + 展开换 chevron，
///     标题 shimmer 只在未关闭时跑；
///   * `ChatGroupSeat.tsx:137,148-157` —— 外层整轮「隐藏」判据（见 [TurnProcessSeat]）；
///   * `ChatGroupSeat.tsx:176-179` —— 点标题翻转开合；
///
/// 尺寸（`ChatGroupSeat.module.css`）：
///   * 标题行 14px / 24px 行高（`:15-17`）；
///   * leading 16×16、图标 14×14（`:31-50`）；
///   * 展开时标题 `padding-bottom: 8px`（`:98-100`）；
///   * 组体成员之间的 flow gap 4（`:143-149`，`--dsh-chat-flow-gap: 4px`）。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/chat_process_seat.dart';
import '../dsh/icons.dart';
import '../dsh/process_groups.dart';
import '../dsh/theme.dart';
import 'motion.dart';
import 'stable_text.dart';
import 'step_process_row.dart' show StepActivity;

/// 运行中组标题的最短保留时长（原版 `ChatGroupSeat.tsx:28`）。
const int kProcessTitleMinimumMs = 150;

/// 组体成员之间的竖向间距（原版 `ChatGroupSeat.module.css:103` 的 `--dsh-chat-flow-gap: 4px`）。
const double kProcessGroupFlowGap = 4;

/// 组头图标（原版 `PROCESS_ICONS`，`ChatGroupSeat.tsx:38-54`）。
///
/// 原版是一整套 ui-primitives 线性图标；手机端 [DshIcons] 里有的照搬，
/// 缺的按「同一语义家族」回落 —— 只影响图标几何，不影响文案。
(Path, List<double>) processGroupIcon(ProcessActivity kind) {
  switch (kind) {
    case StepActivity.thinking:
      return (DshIcons.think, DshIcons.thinkVb);
    case StepActivity.read:
    case StepActivity.readImage:
    case StepActivity.webFetch:
      return (DshIcons.folderOpen, DshIcons.folderOpenVb);
    case StepActivity.search:
    case StepActivity.webSearch:
      return (DshIcons.search, DshIcons.searchVb);
    case StepActivity.plan:
      return (DshIcons.planIcon, DshIcons.planIconVb);
    case StepActivity.write:
    case StepActivity.edit:
    case StepActivity.commands:
    case StepActivity.code:
      return (DshIcons.dataIcon, DshIcons.dataIconVb);
    case StepActivity.subagents:
    case StepActivity.questions:
    case StepActivity.tools:
    case StepActivity.context:
      return (DshIcons.think, DshIcons.thinkVb);
  }
}

/// 过程组（原版 `ChatGroupSeat`，`ChatGroupSeat.tsx:133-208`）。
///
/// 手机端形态说明（不是缺失）：原版组体的 `max-height:min(400px,50vh)` 与
/// 24px 渐隐只属于 `capped = grouped` 分支（`ChatGroupSeat.tsx:187`、
/// `ChatGroupSeat.module.css:102-108`）；手机端所有轮次都走
/// `capped = false` 的 `.expandedBody`（`:151-155`：`max-height:none`、
/// `overflow:visible`），即「组体随页面滚动」。这里按 `.expandedBody` 画。
class ProcessGroupView extends StatefulWidget {
  const ProcessGroupView({
    super.key,
    required this.group,
    required this.members,
    this.liveProcessDetail = true,
    this.initiallyOpen = false,
    this.header,
    this.groupVersion,
  });

  /// 组数据（原版 `GroupSnapshot<ProcessGroupData>`）。
  final ProcessGroup group;

  /// 组成员行（原版 `data-step-process-body` 里的成员）。
  final List<Widget> members;

  /// 标准/详细档才在标题后追加运行中详情（`ChatGroupSeat.tsx:103,113-114`）。
  final bool liveProcessDetail;

  final bool initiallyOpen;

  /// 组头（传入时替换默认组头，例如把整轮控件画在组头位置）。
  final Widget? header;

  /// 组数据的**展示**版本号（closed / 标题 / 成员数变化的单调计数）。
  ///
  /// 为什么要它：组头 `ProcessGroupHeader` 自己用 `StableText` 保留最短展示时间，
  /// 而 `ProcessGroupView` 是 StatefulWidget、宿主每次重建都会传**新实例**；
  /// 只要 Element 被复用，`_ProcessGroupHeaderState._stable` 就还是旧的那个 ——
  /// 轮结束后 wish 变了（「正在运行命令 · pwsh」→「已运行命令」），但 StableText
  /// 仍停留在旧文案，界面上就一直显示运行态（1.9.41 真机实测）。
  /// 把版本号作为组头的 key 的一部分：组状态一变就换一个 state，标题立刻刷新。
  final Object? groupVersion;

  @override
  State<ProcessGroupView> createState() => _ProcessGroupViewState();
}

class _ProcessGroupViewState extends State<ProcessGroupView> {
  late bool _open = widget.initiallyOpen;

  @override
  void didUpdateWidget(covariant ProcessGroupView old) {
    super.didUpdateWidget(old);
    // 组体可见性的事实是 `initiallyOpen`（= 宿主的 seat.effectiveOpen）。
    // **不能**用 header.open 同步：live 轮 canCollapse=false，header.open 恒 false，
    // 而那时组体必须默认展开。
    //
    // 早先 _open 只在 initState 取一次，之后只由内部 setState 改 —— 宿主传的是
    // 自己的 ProcessGroupHeader（onToggle 改宿主状态），两者不同步，点组头只改
    // 了 padding 与行距、内容一动不动（用户实测「收不起来」）。
    // 现在：宿主那个开合事实一变，组体就跟着变（收起时内容真正消失）。
    if (widget.initiallyOpen != old.initiallyOpen) {
      _open = widget.initiallyOpen;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.members.isEmpty) {
      // 原版 `ChatGroupSeat.tsx:186`：members === undefined → null。
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        widget.header ??
            ProcessGroupHeader(
              key: ValueKey<String>('grp-${widget.group.key}-${widget.groupVersion}'),
              group: widget.group,
              liveProcessDetail: widget.liveProcessDetail,
              open: _open,
              onToggle: () => setState(() => _open = !_open),
            ),
        if (_open)
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (var i = 0; i < widget.members.length; i++)
                Padding(
                  padding: EdgeInsets.only(top: i == 0 ? 0 : kProcessGroupFlowGap),
                  child: widget.members[i],
                ),
            ],
          ),
      ],
    );
  }
}

/// 过程组的组头（原版 `ProcessGroupHeader`，`ChatGroupSeat.tsx:93-130`）。
///
/// 组关闭时标题是**完成摘要**（「已读取文件并搜索代码」），未关闭时是
/// 「正在…」，且运行中的更名走 [kProcessTitleMinimumMs] 的最短保留。
class ProcessGroupHeader extends StatefulWidget {
  const ProcessGroupHeader({
    super.key,
    required this.group,
    required this.open,
    required this.onToggle,
    this.liveProcessDetail = true,
  });

  final ProcessGroup group;
  final bool open;
  final VoidCallback onToggle;
  final bool liveProcessDetail;

  @override
  State<ProcessGroupHeader> createState() => _ProcessGroupHeaderState();
}

class _ProcessGroupHeaderState extends State<ProcessGroupHeader> {
  late final StableText _stable = StableText(
    minimumMs: kProcessTitleMinimumMs,
    onCommit: () {
      if (mounted) setState(() {});
    },
  );

  @override
  void dispose() {
    _stable.dispose();
    super.dispose();
  }

  String _wished() {
    final ProcessGroup group = widget.group;
    final String detail =
        widget.liveProcessDetail && !group.closed
        ? group.summary.runningDetail
        : '';
    final String label = group.closed
        ? processTitle(group.summary)
        : processLiveLabel(group.summary);
    return detail.isEmpty ? label : '$label$kTurnProcessSeparator$detail';
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final bool reduce = reduceMotionOf(context);
    final bool active = !widget.group.closed;
    final ProcessActivitySummary summary = widget.group.summary;
    _stable.wish(_wished(), active: active);
    final String title = active ? _stable.displayed : _wished();
    final ProcessActivity kind = widget.group.closed
        ? (summary.counts.isEmpty ? StepActivity.thinking : summary.counts.first.kind)
        : (summary.running ?? StepActivity.thinking);
    final (Path iconPath, List<double> iconVb) = processGroupIcon(kind);
    return Semantics(
      button: true,
      expanded: widget.open,
      label: title,
      child: InkWell(
        onTap: widget.onToggle,
        child: Padding(
          // `.title[aria-expanded="true"] { padding-bottom: 8px }`（module.css:98-100）。
          padding: EdgeInsets.only(bottom: widget.open ? 8 : 0),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              SizedBox(
                width: 16,
                height: 16,
                child: Stack(
                  alignment: Alignment.center,
                  children: <Widget>[
                    DshIcon(path: iconPath, viewBox: iconVb, size: 14, color: pal.labelTertiary),
                    if (widget.open)
                      DshIcon(
                        path: DshIcons.chevronUp,
                        viewBox: DshIcons.chevronUpVb,
                        size: 14,
                        color: pal.labelTertiary,
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Flexible(
                // 原版 `:125`：`<TextShimmer active={!data.closed}>`
                child: _TitleText(
                  text: title,
                  color: pal.labelTertiary,
                  shimmer: active && !reduce,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TitleText extends StatelessWidget {
  const _TitleText({required this.text, required this.color, required this.shimmer});

  final String text;
  final Color color;
  final bool shimmer;

  @override
  Widget build(BuildContext context) {
    if (!shimmer) {
      return Text(
        text,
        style: TextStyle(color: color, fontSize: 14, height: 24 / 14),
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
      );
    }
    return _ShimmerTitle(text: text, color: color);
  }
}

class _ShimmerTitle extends StatefulWidget {
  const _ShimmerTitle({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  State<_ShimmerTitle> createState() => _ShimmerTitleState();
}

class _ShimmerTitleState extends State<_ShimmerTitle>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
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
          begin: Alignment(-1.0 + 3.0 * _c.value, 0),
          end: Alignment(3.0 * _c.value + 1.0, 0),
          colors: <Color>[widget.color, Colors.white, widget.color],
          stops: const <double>[0.0, 0.5, 1.0],
        ).createShader(bounds),
        child: child,
      ),
      child: Text(
        widget.text,
        style: TextStyle(color: widget.color, fontSize: 14, height: 24 / 14),
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}
