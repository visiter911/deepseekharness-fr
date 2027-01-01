/// 步骤状态行：工具行上方那一行「四叶草图标 + 正在分析请求 / 正在读取文件 …」。
///
/// 对应桌面版 `ChatGroupSeat.tsx` 的 `ProcessGroupHeader`（`ChatGroupSeat`
/// 的标题按钮）与 `message.stepProcess.*` 文案表。桌面版的数据来自
/// `ProcessActivitySummary`：`{counts, running, runningDetail, preparing}`，
/// 其中 `running` 是正在执行的活动种类、`preparing` 表示「还没到 tool/call」。
///
/// **手机内核没有这份摘要**（实测 `step/start` 只带 `{turn, step}`），所以这里
/// 按「本机已有的事件」自己推导：由工具行集合算活动种类，由流式状态判准备期。
/// 推导规则写得保守 —— 拿不准时显示「正在分析请求」，而不是编一个更具体的动名词。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';
import 'motion.dart';

/// 步骤活动种类（对应桌面版 `ProcessActivity`，但只取手机端能判出来的那些）。
enum StepActivity {
  thinking,
  read,

  /// 读图片（`read_image` / `readImage`），原版独立类别
  /// （`process-activity.ts:11` 的 `readImage`、`locale.ts:11` 的「正在读取图片」）。
  readImage,
  search,
  write,
  edit,
  commands,
  code,
  webSearch,
  webFetch,
  subagents,
  plan,
  questions,
  tools,

  /// 只有当一组的成员**全部**是 Context 时出现的类别
  /// （`process-activity.ts:163`：`nodes.every(node => node.kind === 'context')`），
  /// 计数 = 成员数。它不是工具类别，所以不出现在 [activityOfTool] 的映射里。
  context,
}

/// 工具名 -> 步骤活动。
///
/// 映射口径照桌面版：**按工具语义分类**，不按工具名字面。
/// 未知工具归 `tools`（桌面版也是这个兜底），不要硬塞进某个具体类别。
///
/// 过程组（`ProcessGroupHeader`）的组头文案直接吃 `ProcessActivitySummary`
/// 的活动种类（`ChatGroupSeat.tsx:104-114`），**不走这个映射** —— 这个函数
/// 只服务 [labelOfActivity] 与 [iconOfActivity] 两处的单活动口径。
StepActivity activityOfTool(String name) {
  switch (name) {
    case 'read_image':
    case 'readImage':
      // 原版把读图片单独成类（process-activity.ts:11），因为它有专属文案与图标。
      return StepActivity.readImage;
    case 'read':
      return StepActivity.read;
    case 'glob':
    case 'grep':
      return StepActivity.search;
    case 'write':
      return StepActivity.write;
    case 'edit':
    case 'apply_patch':
      return StepActivity.edit;
    case 'shell':
    case 'pwsh':
    case 'shell_background':
      return StepActivity.commands;
    case 'web_search':
    case 'webSearch':
    case 'image_search':
      return StepActivity.webSearch;
    case 'web_fetch':
    case 'webFetch':
      return StepActivity.webFetch;
    case 'subagent':
    case 'subagent_fork':
    case 'subagent_workbuddy':
      return StepActivity.subagents;
    case 'todo_write':
    case 'plan':
      return StepActivity.plan;
    case 'ask_question':
    case 'ask_user_question':
      return StepActivity.questions;
    default:
      return StepActivity.tools;
  }
}

/// 活动 -> (图标 path, viewBox)，公开给过程组的组头用。
///
/// 原版组头图标取 `PROCESS_ICONS[activity]`（`ChatGroupSeat.tsx:38-54,120`），
/// 而 `process_group_view.dart` 自己另有一份 `processGroupIcon`（那张表按
/// 「同一语义家族回落」写）。两处都指同一组字形，所以相符：这里给出的是
/// 本文件 `_iconFor` 的同一份值，供没有 render 依赖的调用方（如测试、
/// `process_group_view.dart`）读到。
(Path, List<double>) iconOfActivity(StepActivity a) => _iconFor(a);

/// 程序调用行里「源码」工具的标题键（原版 rc2 `tool.title.code`，见
/// `ui-tool/src/client/tool/toolviews/source-code-row.tsx:21`）。中文值在
/// `r2a_program_call.dart` 的 [kToolTitleCode]，这里只转发一次，避免两处写法漂移。
const String programSourceTitle = '源代码';

/// 活动 -> 文案（对应 `message.stepProcess.*`）。
///
/// 用的是桌面版**同一份中文文案**，不自己另写一套 —— 两端口径一致，
/// 用户不会在两个端看到两种说法。
String labelOfActivity(StepActivity a, {bool preparing = false}) {
  switch (a) {
    case StepActivity.thinking:
      return preparing ? '正在分析请求' : '正在分析请求';
    case StepActivity.read:
      return preparing ? '准备读取文件' : '正在读取文件';
    case StepActivity.readImage:
      // locale.ts:11 / :23 逐字
      return preparing ? '准备读取图片' : '正在读取图片';
    case StepActivity.search:
      return preparing ? '准备搜索代码' : '正在搜索代码';
    case StepActivity.write:
      return preparing ? '准备写入文件' : '正在写入文件';
    case StepActivity.edit:
      return preparing ? '准备编辑文件' : '正在编辑文件';
    case StepActivity.commands:
      return preparing ? '准备运行命令' : '正在运行命令';
    case StepActivity.code:
      return preparing ? '准备运行代码' : '正在运行代码';
    case StepActivity.webSearch:
      return preparing ? '准备搜索网页' : '正在搜索网页';
    case StepActivity.webFetch:
      return preparing ? '准备访问网页' : '正在访问网页';
    case StepActivity.subagents:
      return preparing ? '准备协调子智能体' : '正在协调子智能体';
    case StepActivity.plan:
      return preparing ? '准备更新计划' : '正在更新计划';
    case StepActivity.questions:
      return preparing ? '准备提问' : '等待你的操作';
    case StepActivity.tools:
      return preparing ? '准备调用工具' : '正在调用工具';
    case StepActivity.context:
      // 原版没有 running 态的 context 文案（只有 done.context，locale.ts:50），
      // 运行中回落到 thinking 文案（README.zh.md:177）。
      return '正在分析请求';
  }
}

/// 步骤状态行，携带自己的展开态。
///
/// 原版的展开态**不在标题里，而在 group seat 上**：
/// `ChatGroupSeat.tsx:138` `const { expanded: open, setExpanded: setOpen } = useDisclosure()`，
/// 再经 `:197` 把 `open`/`toggle` 传给 `ProcessGroupHeader`；
/// 标题本身只是 `:117-118` 的 `<button ... aria-expanded={open} onClick={toggle}>`。
/// 展开后正文是 `:199-205` 的 `data-step-process-body` 容器。
///
/// 所以这里也必须自己持有展开态：早先版本把 `open`/`onTap` 全交给调用方，
/// 而调用方（`chat_page.dart:1288`）两个都没传，于是标题既没有箭头、也点不动。
///
/// 与原版一致的两条约束：
///   * `expandable` 为假时不可点（原版 `DisclosureRow` 的 `expandable && expandOnRowClick`
///     才绑定 onClick；见 `ui-primitives` 的 DisclosureRow 实现 `const E=n&&c`）；
///   * 展开态与 `running` 无关 —— 流式期间照样能点开/折回
///     （原版按钮没有任何 running 门控，`:117-118`）。
class StepProcessRow extends StatefulWidget {
  const StepProcessRow({
    super.key,
    required this.activity,
    this.preparing = false,
    this.running = false,
    this.open,
    this.onTap,
    this.detail = '',
    this.body,
  });

  final StepActivity activity;

  /// 「还没到 tool/call」的文案标记（如「正在分析请求」）。
  /// **只影响文案**，与是否正在执行无关。
  final bool preparing;

  /// 这一步**确实在执行**（工具在跑、内容还在增长）。
  ///
  /// 为什么与 [preparing] 分开：`preparing` 只是「还没到 tool/call」的文案阶段，
  /// 工具真正执行时它是 false；而「展开的 body 会不会持续增长」取决于后者。
  /// 尺寸动画只该在**执行期间**关掉，否则缓动目标每帧都变、永远追不上、底部被裁。
  final bool running;

  /// 受控展开态；`null` 表示由本组件自己管（推荐，原版就是这个所有权）。
  /// 传了它就必须同时传 [onTap]，否则点了不会变。
  final bool? open;

  /// 受控切换回调；与 [open] 成对使用。
  final VoidCallback? onTap;

  /// 活动细节（桌面版 `runningDetail`）；空串时不显示。
  final String detail;

  /// 展开后的正文（原版 `data-step-process-body` 里的成员行）。
  /// `null` 表示这一行没有可展开内容 —— 此时与原版一样不可点。
  final Widget? body;

  @override
  State<StepProcessRow> createState() => _StepProcessRowState();
}

class _StepProcessRowState extends State<StepProcessRow> {
  /// 自管展开态（原版 `ChatGroupSeat.tsx:138` 的 useDisclosure）。
  bool _open = false;

  /// 实际展开态：受控优先，否则用自己的。
  bool get _expanded => widget.open ?? _open;

  /// 有没有可展开的内容：原版 expandable = 要么给了正文、要么调用方声明可展开。
  bool get _expandable => widget.body != null || (widget.open != null && widget.onTap != null);

  void _toggle() {
    final VoidCallback? onTap = widget.onTap;
    if (onTap != null) {
      onTap();
      return;
    }
    setState(() => _open = !_open);
  }

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    final reduce = reduceMotionOf(context);
    final label = labelOfActivity(widget.activity, preparing: widget.preparing);
    final title = widget.detail.isEmpty ? label : '$label · ${widget.detail}';
    final open = _expanded;

    final header = Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        SizedBox(
          width: 14,
          height: 14,
          child: _ActivityIcon(activity: widget.activity, color: pal.labelTertiary),
        ),
        // 原版 `:121-123`：箭头常驻 DOM，只在 `[aria-expanded=true]`/hover/focus
        // 时可见（ChatGroupSeat.module.css:52-96）。触屏没有 hover，因此
        // 只有「可展开」时才画箭头 —— 不可展开还画箭头等于骗用户去点。
        if (_expandable) ...[
          const SizedBox(width: 2),
          SizedBox(
            width: 12,
            height: 12,
            child: DshIcon(
              path: open ? DshIcons.chevronUp : DshIcons.chevronDown,
              viewBox: open ? DshIcons.chevronUpVb : DshIcons.chevronDownVb,
              size: 12,
              color: pal.labelTertiary,
            ),
          ),
        ],
        const SizedBox(width: 6),
        Flexible(
          // 原版 `ChatGroupSeat.tsx:125` 的 `<TextShimmer active={!data.closed}>`：
          // shimmer 只看「这一组还在跑」，与是否展开无关。
          child: _ShimmerLabel(
            text: title,
            color: pal.labelTertiary,
            active: !reduce,
          ),
        ),
      ],
    );

    // 原版 `.title[aria-expanded="true"] { padding-bottom: 8px }`
    // （ChatGroupSeat.module.css:98-100）。
    final Widget padded = Padding(
      padding: EdgeInsets.only(top: 4, bottom: open ? 8 : 4),
      child: header,
    );

    final Widget row = _expandable
        ? InkWell(
            onTap: _toggle,
            child: padded,
          )
        : padded;

    final Widget? body = widget.body;
    if (body == null) return row;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        row,
        // 与思考块同因：**运行中不包 `AnimatedSize`**。
        //
        // 这一步的 body 在运行中会持续增长（工具输出/结果陆续追加），160ms 缓动
        // 的目标每帧都变 → 永远追不上，底部内容被裁掉。
        //
        // 不能用 `duration: Duration.zero`：`RenderAnimatedSize` 会在 performLayout
        // 里重启动画并 markNeedsLayout，触发「re-dirty itself while laid out」断言。
        // 所以执行期**直接渲染内容**，跑完（`!widget.running`）再恢复动画。
        if (reduce || widget.running)
          open ? body : const SizedBox(width: double.infinity)
        else
          AnimatedSize(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeInOut,
            alignment: Alignment.topCenter,
            child: open ? body : const SizedBox(width: double.infinity),
          ),
      ],
    );
  }
}

/// 活动图标。
class _ActivityIcon extends StatelessWidget {
  const _ActivityIcon({required this.activity, required this.color});

  final StepActivity activity;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final (path, vb) = _iconFor(activity);
    return DshIcon(path: path, viewBox: vb, size: 14, color: color);
  }
}

/// 活动 -> (图标 path, viewBox)。
(Path, List<double>) _iconFor(StepActivity a) {
  switch (a) {
    case StepActivity.read:
      return (DshIcons.folderOpen, DshIcons.folderOpenVb);
    case StepActivity.search:
    case StepActivity.webSearch:
    case StepActivity.webFetch:
      return (DshIcons.search, DshIcons.searchVb);
    case StepActivity.plan:
      return (DshIcons.planIcon, DshIcons.planIconVb);
    case StepActivity.commands:
    case StepActivity.code:
    case StepActivity.write:
    case StepActivity.edit:
      return (DshIcons.dataIcon, DshIcons.dataIconVb);
    default:
      return (DshIcons.think, DshIcons.thinkVb);
  }
}

/// shimmer 标签（与 RunningStatus 里的 shimmer 同一效果，但只包一层文字）。
class _ShimmerLabel extends StatefulWidget {
  const _ShimmerLabel({
    required this.text,
    required this.color,
    required this.active,
  });

  final String text;
  final Color color;
  final bool active;

  @override
  State<_ShimmerLabel> createState() => _ShimmerLabelState();
}

class _ShimmerLabelState extends State<_ShimmerLabel>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );

  @override
  void initState() {
    super.initState();
    if (widget.active) _c.repeat();
  }

  @override
  void didUpdateWidget(covariant _ShimmerLabel old) {
    super.didUpdateWidget(old);
    if (widget.active && !_c.isAnimating) {
      _c.repeat();
    } else if (!widget.active && _c.isAnimating) {
      _c.stop();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = DshText.secondary.copyWith(
      color: widget.color,
      fontSize: 12,
      height: 20 / 12,
    );
    if (!widget.active) {
      return Text(widget.text, style: style, maxLines: 1,
          overflow: TextOverflow.ellipsis);
    }
    return AnimatedBuilder(
      animation: _c,
      builder: (context, child) => ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (Rect bounds) => LinearGradient(
          begin: Alignment(-1.0 + 3.0 * _c.value, 0),
          end: Alignment(3.0 * _c.value - 0.0 + 1.0, 0),
          colors: <Color>[widget.color, Colors.white, widget.color],
          stops: const <double>[0.0, 0.5, 1.0],
        ).createShader(bounds),
        child: child,
      ),
      child: Text(widget.text, style: style, maxLines: 1,
          overflow: TextOverflow.ellipsis),
    );
  }
}
