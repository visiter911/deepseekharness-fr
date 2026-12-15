/// 会话恢复卡的渲染（原版 `RecoveryCard.tsx` + `RecoveryCard.module.css`）。
///
/// 尺寸逐条照 CSS（`RecoveryCard.module.css`）：
///   * 面板 `:1-22`：宽 `min(320, 100%-32)`、左右 16、标题栏下 84、内边距 16、
///     gap 16、radius-lg（16px）、底色 `bg-layer-2`、字号 13/20；
///   * 分节 `:37-46`：内部 gap 8，节与节之间上 16 + 0.5px 分隔线；
///   * 标题 `:55-60`：14px / 500 / 行高 22；提示 `:62-65`：label-secondary；
///   * 列表 `:67-77`：gap 4、最大高 232、右内边距 4、纵向可滚；较早运行里的列表最大高 120（`:194-196`）；
///   * 行 `:83-88`：gap 8、最小高 24（触屏 `:218-222` 提到 32）；
///   * 状态 `:131-138`：label-secondary；失败 `state-error-primary`；
///   * 原因 `:163-167`：左缩进 18、label-secondary、可断行；
///   * 动作 `:169-174`：右对齐、gap 8、可换行；
///   * 进度条 `:198-210`：高 4、radius-xs、底 border-l1、填充 brand-primary；
///   * 窄屏 `:224-230`：小于 480px 时左右 12、宽度自适应（横跨窗口）。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'accept_pointer.dart';

import '../dsh/theme.dart';
import 'recovery_card.dart';

/// 一枚状态点（原版 `StateDot` 的 idle/ongoing/done/error 四态，`RecoveryCard.tsx:49-51`）。
enum RecoveryDot { idle, ongoing, done, error }

/// 状态 → 点（`RecoveryCard.tsx:49-51` 的 `DOT` 表）。
RecoveryDot recoveryDotOf(AutoResumeStatus status) {
  switch (status) {
    case AutoResumeStatus.awaitingDecision:
    case AutoResumeStatus.queued:
      return RecoveryDot.idle;
    case AutoResumeStatus.resuming:
      return RecoveryDot.ongoing;
    case AutoResumeStatus.resumed:
      return RecoveryDot.done;
    case AutoResumeStatus.failed:
      return RecoveryDot.error;
  }
}

/// 状态文案（`status.{status}`，`locales.ts:24-27`）。
String? recoveryStatusLabel(AutoResumeStatus status) {
  switch (status) {
    case AutoResumeStatus.queued:
      return autoResumeText('status.queued');
    case AutoResumeStatus.resuming:
      return autoResumeText('status.resuming');
    case AutoResumeStatus.resumed:
      return autoResumeText('status.resumed');
    case AutoResumeStatus.failed:
      return autoResumeText('status.failed');
    case AutoResumeStatus.awaitingDecision:
      return null;
  }
}

/// 会话恢复卡（原版 `RecoveryCard`，`RecoveryCard.tsx:253-309`）。
class RecoveryCard extends StatefulWidget {
  const RecoveryCard({
    super.key,
    required this.view,
    required this.onDecide,
    this.onOpenSession,
    this.localeName = 'zh',
  });

  /// 最新一帧视图；null 时整卡不显示。
  final AutoResumeView? view;

  /// 发送决定；返回 false 表示没被接受，控件恢复可用。
  final Future<bool> Function(AutoResumeDecision decision) onDecide;

  /// 打开一个会话；本端没有跨会话导航时传 null（按钮照样画，只是点了没去处）。
  final void Function(String sessionId)? onOpenSession;

  /// 格式化较早运行时刻用的语言（原版 `mount.ts:255` 的 `useLocale`）。
  final String localeName;

  @override
  State<RecoveryCard> createState() => _RecoveryCardState();
}

class _RecoveryCardState extends State<RecoveryCard> {
  /// 决定是从哪一帧发出的：控件在下一帧替换它之前保持禁用
  /// （原版 `RecoveryCard.tsx:257,278`）。
  AutoResumeView? _sentFrom;

  /// 还在等待的候选是否为勾选（原版 `AskSection` 的 `excluded` 反过来存）。
  Set<String> _excluded = <String>{};

  Future<void> _send(AutoResumeDecision decision) async {
    final AutoResumeView? view = widget.view;
    if (!mounted) return;
    setState(() => _sentFrom = view);
    bool accepted = false;
    try {
      accepted = await widget.onDecide(decision);
    } catch (_) {
      accepted = false;
    }
    // 原版 `RecoveryCard.tsx:271-275`：被拒绝时**只**解除本帧的禁用；
    // 已经被新帧替换的情况由 build 里的 `pending` 判等自动解除。
    if (!accepted && mounted) {
      setState(() => _sentFrom = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final AutoResumeView? view = widget.view;
    // 原版 `:277`：没有视图或没有内容 → 不渲染。
    if (view == null || view.isEmpty) return const SizedBox.shrink();
    // 原版 `RecoveryCard.tsx:278` 的 `pending = sentFrom === view`：只有**发出决定
    // 的那一帧**处于禁用；一旦新帧（resuming / resumed / earlierRuns）替换掉它，
    // pending 自动解除。早先写成 `_sentFrom != null` —— 新帧到了也永远禁用，
    // 恢复卡就再也关不掉（1.9.16 真机回归）。
    final AutoResumeView? sentFrom = _sentFrom;
    final bool pending = sentFrom != null && identical(sentFrom, view);
    final List<AutoResumeItem> awaiting = view.awaiting;
    final List<AutoResumeItem> progress = view.progress;

    // 实际宽度在布局时才知道，这里用 LayoutBuilder 拿容器宽；
    // 拿不到有界宽（父级是 Stack 的松散约束）时退回屏幕宽。
    final double screenWidth = MediaQuery.sizeOf(context).width;
    // 根节点必须是**自己多大就多大**、且约束有限：Stack 的 loose 约束下若直接
    // 把父约束交给 LayoutBuilder/Align，卡片会撑满整块区域，点击区变成覆盖全页
    // （1.9.16 真机：会话列表 / 历史会话点不开）。旧的 `width: double.infinity`
    // 定位还会给子级**紧约束 infinity**，内部 Transform 算出非法矩阵并刷屏。
    // 这里外层用 shrinkWrap 的 Align（宽度仍由有限 maxWidth 决定、高度按子件），
    // 卡片因此只占右上角那块矩形。
    return Align(
      alignment: Alignment.topRight,
      widthFactor: 1,
      heightFactor: 1,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final double frameWidth = constraints.maxWidth.isFinite &&
                  constraints.maxWidth != double.infinity
              ? constraints.maxWidth
              : screenWidth;
          final bool narrow = frameWidth < 480;
          // 宽度必须是**有限值**：double.infinity 会让 Align 的 shrinkWrap 失效。
          final double cardWidth = narrow ? frameWidth - 24 : 320;
          // 留白不参与命中（见下）：这里只负责位置与间距，不吞事件。
          return Padding(
            padding: EdgeInsets.only(
              top: 84,
              left: narrow ? 12 : 16,
              right: narrow ? 12 : 16,
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: cardWidth,
                minWidth: cardWidth,
                maxHeight: 600,
              ),
              // 命中只限**面板本体**：84 / 12 / 16 的留白里点到的是下层页面
              // （会话列表 / 抽屉），面板身上才由卡片接管。留白在 Padding 里，
              // 所以这里用 AcceptPointer 稳稳地包住面板，留白本身不参与命中
              // （Padding 的 hitTest 只测子件，留白本来就透明）。
              child: AcceptPointer(
                accepting: true,
                child: Material(
                color: Colors.transparent,
                child: Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: pal.bgLayer2,
                    borderRadius: BorderRadius.circular(DshRadius.lg),
                    border: Border.all(color: pal.borderL1, width: 0.5),
                    boxShadow: const <BoxShadow>[
                      BoxShadow(color: Color(0x1A000000), blurRadius: 24, offset: Offset(0, 8)),
                    ],
                  ),
                  child: SingleChildScrollView(
                    // 窗口矮时整卡可滚：标题、进度条、动作留在视野里的原版做法是
                    // 「只有列表缩小」（CSS :24-35），本端以整卡滚动作为等价兜底。
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        if (awaiting.isNotEmpty)
                          _AskSection(
                            awaiting: awaiting,
                            previousRun: view.previousRun,
                            selectionLimit: view.selectionLimit,
                            pending: pending,
                            excluded: _excluded,
                            onToggle: (String id, bool checked) {
                              setState(() {
                                final Set<String> next = Set<String>.of(_excluded);
                                if (checked) {
                                  next.remove(id);
                                } else {
                                  next.add(id);
                                }
                                _excluded = next;
                              });
                            },
                            onSelectAll: (bool checked) {
                              setState(() {
                                _excluded = checked
                                    ? <String>{}
                                    : awaiting.map((AutoResumeItem i) => i.sessionId).toSet();
                              });
                            },
                            send: _send,
                            pal: pal,
                          ),
                        if (awaiting.isNotEmpty && progress.isNotEmpty)
                          const _SectionDivider(),
                        if (progress.isNotEmpty)
                          _ProgressSection(
                            progress: progress,
                            pending: pending,
                            send: _send,
                            onOpenSession: widget.onOpenSession,
                            pal: pal,
                          ),
                        if (view.earlierRuns.isNotEmpty) ...<Widget>[
                          if (awaiting.isNotEmpty || progress.isNotEmpty)
                            const _SectionDivider(),
                          _EarlierRuns(
                            runs: view.earlierRuns,
                            pending: pending,
                            send: _send,
                            onOpenSession: widget.onOpenSession,
                            pal: pal,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _SectionDivider extends StatelessWidget {
  const _SectionDivider();

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    // `.section + .section { padding-top: 16; border-top: 0.5px border-l1 }`
    return Padding(
      padding: const EdgeInsets.only(top: 16, bottom: 16),
      child: Container(height: 0.5, color: pal.borderL1),
    );
  }
}

/// 提问区（原版 `AskSection`，`RecoveryCard.tsx:124-191`）。
class _AskSection extends StatelessWidget {
  const _AskSection({
    required this.awaiting,
    required this.previousRun,
    required this.selectionLimit,
    required this.pending,
    required this.excluded,
    required this.onToggle,
    required this.onSelectAll,
    required this.send,
    required this.pal,
  });

  final List<AutoResumeItem> awaiting;
  final String previousRun;
  final int selectionLimit;
  final bool pending;
  final Set<String> excluded;
  final void Function(String sessionId, bool checked) onToggle;
  final void Function(bool checked) onSelectAll;
  final Future<void> Function(AutoResumeDecision decision) send;
  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    final bool bulk = autoResumeBulk(awaiting.length, selectionLimit);
    final int selected =
        awaiting.where((AutoResumeItem i) => !excluded.contains(i.sessionId)).length;
    final String heading = autoResumeText(
      awaiting.length == 1 ? 'ask.heading.one' : 'ask.heading.other',
      <String, Object?>{'count': awaiting.length},
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _Heading(text: heading, pal: pal),
        const SizedBox(height: 8),
        _Hint(
          text: autoResumeText(
            previousRun == 'settled' ? 'ask.hint.settled' : 'ask.hint.unsettled',
          ),
          pal: pal,
        ),
        if (bulk) ...<Widget>[
          const SizedBox(height: 8),
          _Hint(text: autoResumeText('ask.bulkHint'), pal: pal),
        ],
        if (!bulk) ...<Widget>[
          if (awaiting.length > 1) ...<Widget>[
            const SizedBox(height: 8),
            _RecoveryCheckbox(
              label: autoResumeText('ask.selectAll'),
              checked: selected == awaiting.length,
              indeterminate: selected > 0 && selected < awaiting.length,
              pal: pal,
              onChanged: pending ? null : onSelectAll,
            ),
          ],
          const SizedBox(height: 8),
          // `.list { max-height: 232; overflow-y: auto }`
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 232),
            child: ListView(
              shrinkWrap: true,
              primary: false,
              padding: const EdgeInsets.only(right: 4),
              children: <Widget>[
                for (final AutoResumeItem item in awaiting)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: _RecoveryCheckbox(
                      label: autoResumeLabel(title: item.title),
                      checked: !excluded.contains(item.sessionId),
                      indeterminate: false,
                      pal: pal,
                      onChanged: pending
                          ? null
                          : (bool v) => onToggle(item.sessionId, v),
                    ),
                  ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 8),
        _Actions(
          pal: pal,
          children: <Widget>[
            _RecoveryButton(
              label: autoResumeText('ask.dismiss'),
              pal: pal,
              enabled: !pending,
              onTap: () => send(AutoResumeDecision(
                dismiss: awaiting.map((AutoResumeItem i) => i.sessionId).toList(),
              )),
            ),
            if (bulk)
              _RecoveryButton(
                label: autoResumeText('ask.resumeAll'),
                primary: true,
                pal: pal,
                enabled: !pending,
                onTap: () => send(AutoResumeDecision(
                  resume: awaiting.map((AutoResumeItem i) => i.sessionId).toList(),
                )),
              )
            else
              _RecoveryButton(
                label: autoResumeText('ask.resume',
                    <String, Object?>{'count': selected}),
                primary: true,
                pal: pal,
                enabled: !pending && selected > 0,
                // 原版 `RecoveryCard.tsx:153-158`：只发 resume，不发 dismiss ——
                // README「『继续所选』忘记未勾选的会话」，未勾选的由用户另行处理。
                onTap: () => send(AutoResumeDecision(
                  resume: awaiting
                      .where((AutoResumeItem i) => !excluded.contains(i.sessionId))
                      .map((AutoResumeItem i) => i.sessionId)
                      .toList(),
                )),
              ),
          ],
        ),
      ],
    );
  }
}

/// 本轮进度（原版 `ProgressSection`，`RecoveryCard.tsx:194-222`）。
class _ProgressSection extends StatelessWidget {
  const _ProgressSection({
    required this.progress,
    required this.pending,
    required this.send,
    required this.onOpenSession,
    required this.pal,
  });

  final List<AutoResumeItem> progress;
  final bool pending;
  final Future<void> Function(AutoResumeDecision decision) send;
  final void Function(String sessionId)? onOpenSession;
  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    final int done = progress
        .where((AutoResumeItem i) =>
            i.status == AutoResumeStatus.resumed || i.status == AutoResumeStatus.failed)
        .length;
    final String heading = autoResumeSummary(
      progress.map((AutoResumeItem i) => _statusWire(i.status)).toList(),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(child: _Heading(text: heading, pal: pal)),
            if (done == progress.length)
              _RecoveryButton(
                label: autoResumeText('progress.close'),
                pal: pal,
                enabled: !pending,
                onTap: () => send(AutoResumeDecision(
                  dismiss: progress.map((AutoResumeItem i) => i.sessionId).toList(),
                )),
              ),
          ],
        ),
        if (done < progress.length) ...<Widget>[
          const SizedBox(height: 8),
          // `.track { height: 4; radius-xs; bg border-l1 }` + `.fill` brand-primary。
          ClipRRect(
            borderRadius: BorderRadius.circular(DshRadius.xs),
            child: SizedBox(
              height: 4,
              child: Stack(
                children: <Widget>[
                  Positioned.fill(child: ColoredBox(color: pal.borderL1)),
                  FractionallySizedBox(
                    widthFactor: progress.isEmpty ? 0 : done / progress.length,
                    child: ColoredBox(color: pal.businessPrimary),
                  ),
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: 8),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 232),
          child: ListView(
            shrinkWrap: true,
            primary: false,
            padding: const EdgeInsets.only(right: 4),
            children: <Widget>[
              for (final AutoResumeItem item in progress)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: _RecoveryRow(
                    label: autoResumeLabel(title: item.title),
                    status: item.status,
                    error: item.error,
                    errorCode: item.errorCode,
                    pal: pal,
                    onOpenSession: onOpenSession,
                    sessionId: item.sessionId,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 较早运行报告（原版 `RecoveryCard.tsx:299-306` + `EarlierRun` `:224-246`）。
class _EarlierRuns extends StatelessWidget {
  const _EarlierRuns({
    required this.runs,
    required this.pending,
    required this.send,
    required this.onOpenSession,
    required this.pal,
  });

  final List<AutoResumeEarlierRun> runs;
  final bool pending;
  final Future<void> Function(AutoResumeDecision decision) send;
  final void Function(String sessionId)? onOpenSession;
  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 320),
      child: ListView(
        shrinkWrap: true,
        primary: false,
        children: <Widget>[
          for (int i = 0; i < runs.length; i += 1) ...<Widget>[
            if (i > 0)
              Padding(
                padding: const EdgeInsets.only(top: 16, bottom: 16),
                child: Container(height: 0.5, color: pal.borderL1),
              ),
            _EarlierRun(
              run: runs[i],
              pending: pending,
              send: send,
              onOpenSession: onOpenSession,
              pal: pal,
            ),
          ],
        ],
      ),
    );
  }
}

class _EarlierRun extends StatelessWidget {
  const _EarlierRun({
    required this.run,
    required this.pending,
    required this.send,
    required this.onOpenSession,
    required this.pal,
  });

  final AutoResumeEarlierRun run;
  final bool pending;
  final Future<void> Function(AutoResumeDecision decision) send;
  final void Function(String sessionId)? onOpenSession;
  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    final String time = recoveryTimeText(run.startedAt);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: _Heading(
                text: autoResumeText('earlier.title', <String, Object?>{'time': time}),
                pal: pal,
              ),
            ),
            _RecoveryButton(
              label: autoResumeText('progress.close'),
              pal: pal,
              enabled: !pending,
              onTap: () => send(AutoResumeDecision(acknowledge: <String>[run.runId])),
            ),
          ],
        ),
        const SizedBox(height: 8),
        _Hint(
          text: autoResumeSummary(
            run.items.map((AutoResumeReportItem i) => _statusWire(i.status)).toList(),
          ),
          pal: pal,
        ),
        const SizedBox(height: 8),
        // `.run .list { max-height: 120 }`
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 120),
          child: ListView(
            shrinkWrap: true,
            primary: false,
            padding: const EdgeInsets.only(right: 4),
            children: <Widget>[
              for (final AutoResumeReportItem item in run.items)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: _RecoveryRow(
                    label: autoResumeLabel(title: item.title),
                    status: item.status,
                    error: item.error,
                    errorCode: item.errorCode,
                    pal: pal,
                    onOpenSession: onOpenSession,
                    sessionId: item.sessionId,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 一行进度/报告（原版 `Rows`，`RecoveryCard.tsx:75-104`）：
/// 点 + 会话名（可点，原版 `session.open` 的 aria-label）+ 状态文字 + 可选原因。
class _RecoveryRow extends StatelessWidget {
  const _RecoveryRow({
    required this.label,
    required this.status,
    required this.error,
    required this.errorCode,
    required this.pal,
    required this.onOpenSession,
    this.sessionId = '',
  });

  final String label;
  final AutoResumeStatus status;
  final String? error;
  final String? errorCode;
  final DshPalette pal;
  final void Function(String sessionId)? onOpenSession;
  final String sessionId;

  @override
  Widget build(BuildContext context) {
    final String? reason = autoResumeReason(
      status: _statusWire(status),
      errorCode: errorCode,
      error: error,
    );
    final String? statusLabel = recoveryStatusLabel(status);
    final bool failed = status == AutoResumeStatus.failed;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 32),
          child: Row(
            children: <Widget>[
              _RecoveryDot(dot: recoveryDotOf(status), pal: pal),
              const SizedBox(width: 8),
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: sessionId.isEmpty ? null : () => onOpenSession?.call(sessionId),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: pal.labelPrimary, fontSize: 13, height: 20 / 13),
                  ),
                ),
              ),
              if (statusLabel != null) ...<Widget>[
                const SizedBox(width: 8),
                Text(
                  statusLabel,
                  style: TextStyle(
                    color: failed ? recoveryErrorColor(pal) : pal.labelSecondary,
                    fontSize: 13,
                    height: 20 / 13,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (reason != null)
          Padding(
            // `.reason { margin: 0 0 0 18px }`
            padding: const EdgeInsets.only(left: 18),
            child: Text(
              reason,
              style: TextStyle(color: pal.labelSecondary, fontSize: 13, height: 20 / 13),
            ),
          ),
      ],
    );
  }
}

/// 复选行（原版 `Checkbox`，`RecoveryCard.tsx:109-121,167-172`）：只有标题。
class _RecoveryCheckbox extends StatelessWidget {
  const _RecoveryCheckbox({
    required this.label,
    required this.checked,
    required this.indeterminate,
    required this.pal,
    required this.onChanged,
  });

  final String label;
  final bool checked;
  final bool indeterminate;
  final DshPalette pal;
  final void Function(bool checked)? onChanged;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onChanged == null ? null : () => onChanged!(!checked),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 32),
        child: Row(
          children: <Widget>[
            SizedBox(
              width: 18,
              height: 18,
              child: _CheckBoxGlyph(checked: checked, indeterminate: indeterminate, pal: pal),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: pal.labelPrimary, fontSize: 13, height: 20 / 13),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CheckBoxGlyph extends StatelessWidget {
  const _CheckBoxGlyph({
    required this.checked,
    required this.indeterminate,
    required this.pal,
  });

  final bool checked;
  final bool indeterminate;
  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    final bool on = checked || indeterminate;
    return Container(
      decoration: BoxDecoration(
        color: on ? pal.businessPrimary : Colors.transparent,
        borderRadius: BorderRadius.circular(DshRadius.xs),
        border: Border.all(
          color: on ? pal.businessPrimary : pal.borderL3,
          width: 1,
        ),
      ),
      child: on
          ? Center(
              child: Container(
                width: indeterminate ? 8 : 7,
                height: indeterminate ? 1.5 : 7,
                decoration: BoxDecoration(
                  color: pal.labelOnColor,
                  borderRadius: BorderRadius.circular(indeterminate ? 1 : 1),
                ),
              ),
            )
          : null,
    );
  }
}

class _RecoveryDot extends StatelessWidget {
  const _RecoveryDot({required this.dot, required this.pal});

  final RecoveryDot dot;
  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    final Color color;
    switch (dot) {
      case RecoveryDot.idle:
        color = pal.labelCaption;
        break;
      case RecoveryDot.ongoing:
        color = pal.businessPrimary;
        break;
      case RecoveryDot.done:
        color = const Color(0xFF2E9E5B);
        break;
      case RecoveryDot.error:
        color = recoveryErrorColor(pal);
        break;
    }
    return Container(
      width: 8,
      height: 8,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }
}

class _Heading extends StatelessWidget {
  const _Heading({required this.text, required this.pal});

  final String text;
  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    // `.heading { font-size: 14; font-weight: 500; line-height: 22 }`
    return Text(
      text,
      style: TextStyle(
        color: pal.labelPrimary,
        fontSize: 14,
        fontWeight: FontWeight.w500,
        height: 22 / 14,
      ),
    );
  }
}

class _Hint extends StatelessWidget {
  const _Hint({required this.text, required this.pal});

  final String text;
  final DshPalette pal;

  @override
  Widget build(BuildContext context) {
    // `.hint { color: label-secondary }`
    return Text(
      text,
      style: TextStyle(color: pal.labelSecondary, fontSize: 13, height: 20 / 13),
    );
  }
}

class _Actions extends StatelessWidget {
  const _Actions({required this.pal, required this.children});

  final DshPalette pal;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    // `.actions { flex-wrap: wrap; justify-content: flex-end; gap: 8 }`
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Wrap(
        alignment: WrapAlignment.end,
        spacing: 8,
        runSpacing: 8,
        children: children,
      ),
    );
  }
}

/// 小号按钮（原版 `Button size="sm"`；主按钮 `variant="primary"`）。
class _RecoveryButton extends StatelessWidget {
  const _RecoveryButton({
    required this.label,
    required this.pal,
    required this.enabled,
    required this.onTap,
    this.primary = false,
  });

  final String label;
  final DshPalette pal;
  final bool enabled;
  final VoidCallback onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final Color fg = primary
        ? pal.labelOnColor
        : (enabled ? pal.labelSecondary : pal.labelCaption);
    final Color bg = primary
        ? (enabled ? pal.businessPrimary : pal.businessPrimary.withValues(alpha: 0.4))
        : pal.interactiveHover;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: enabled ? onTap : null,
      child: Container(
        constraints: const BoxConstraints(minHeight: 32),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(DshRadius.sm),
        ),
        child: Text(
          label,
          style: TextStyle(color: fg, fontSize: 13, height: 20 / 13),
        ),
      ),
    );
  }
}

/// 状态 → wire 字符串（`autoResumeSummary` 吃的是 wire 值）。
String _statusWire(AutoResumeStatus status) {
  switch (status) {
    case AutoResumeStatus.awaitingDecision:
      return 'awaiting-decision';
    case AutoResumeStatus.queued:
      return 'queued';
    case AutoResumeStatus.resuming:
      return 'resuming';
    case AutoResumeStatus.resumed:
      return 'resumed';
    case AutoResumeStatus.failed:
      return 'failed';
  }
}

/// `--dsw-alias-state-error-primary`（与 `compaction_card.dart` 同一档常量）。
Color recoveryErrorColor(DshPalette pal) =>
    pal.dark ? const Color(0xFFF25A5A) : const Color(0xFFEC1313);

/// 较早运行时刻的格式（原版 `Intl.DateTimeFormat(dateStyle: 'medium',
/// timeStyle: 'short')`，`RecoveryCard.tsx:287`）。Dart 没有 Intl 依赖，
/// 本端按同口径手工格式化：`2026年12月15日 07:08` 式的本地短格式。
String recoveryTimeText(int epochMs, {DateTime Function()? clock, String? locale}) {
  final DateTime t = DateTime.fromMillisecondsSinceEpoch(epochMs);
  final String date = '${t.year}年${t.month}月${t.day}日';
  final String hh = t.hour.toString().padLeft(2, '0');
  final String mm = t.minute.toString().padLeft(2, '0');
  return '$date $hh:$mm';
}

/// 卡片的整体位置容器（原版 `shell.overlay` + `RecoveryCard.module.css:1-33`）。
///
/// 手机上叠在聊天页正文之上（右上角、标题栏下 84px），不占布局高度。
class RecoveryCardOverlay extends StatelessWidget {
  const RecoveryCardOverlay({
    super.key,
    required this.card,
  });

  final Widget card;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      bottom: 0,
      child: IgnorePointer(
        ignoring: false,
        child: Stack(
          children: <Widget>[
            Positioned.fill(child: IgnorePointer(child: Container())),
            card,
          ],
        ),
      ),
    );
  }
}