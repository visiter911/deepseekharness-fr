import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../dsh/client.dart';
import '../../dsh/theme.dart';
import '../../dsh/icons.dart';
import '../motion.dart';

/// 退出登录确认对话框，含「任务影响」三态。
///
/// # 原版依据
///
/// * 打开方（\\`AccountMenu.tsx:48-53\\`）：
///
/// \`\`\`text
/// const requestSignOut = async () => {
///   setBusy(true)
///   try { setSignOutImpact(await hasRunningAccountTasks()); setOpen(false) }
///   catch (_error) { setSignOutImpact('unknown'); setOpen(false) }
///   finally { setBusy(false) }
/// }
/// \`\`\`
///
///   请求失败就落到 'unknown'，**不**改弹普通确认 —— 这正是「三态」的来源。
/// * 挂载条件（\\`AccountMenu.tsx:90-91\\`）：只有已登录、且影响态已拿到时才挂。
/// * 正文三选一（\\`SignOutDialog.tsx:32\\`）：
///   \`t(running === 'unknown' ? 'signOutUnknownDescription' : running ? 'signOutRunningDescription' : 'signOutDescription')\`
/// * 按钮（\\`SignOutDialog.tsx:35-39\\`）：取消（outline）在左、退出登录（primary）在右，
///   忙时两颗都禁用；执行中按 Esc / 关闭按钮**不**关闭（\\`dismiss\\` 里\\`if (!busy)\\`，:16）。
/// * 失败（\\`SignOutDialog.tsx:33\\`）：保留对话框，正文下补一行 \\`t('failed')\\`。
///
/// 三条正文逐字取自 \\`client/locales.ts:55-57\\`（zh）。
///
/// # 数据面
///
/// 判定「有没有正在跑的任务」需要 \\`account/hasRunningAccountTasks\\`。
/// 本内核**没有注册**该端点（\\`dsh-core-cpp/src/account/endpoints.cc:52-56\\` 明写
/// 刻意不注册），所以 [SignOutDialog.checkRunningTasks] 的默认实现走哪个端点
/// 由调用方注入；不给就按原版的 catch 分支落到 'unknown'。
/// 需要「真判」时必须由宿主提供实现（报告「接线需求」）。
class SignOutDialog extends StatefulWidget {
  const SignOutDialog({
    super.key,
    required this.pal,
    required this.client,
    required this.onClose,
    this.checkRunningTasks,
  });

  final DshPalette pal;
  final DshClient client;

  /// 关闭回调（取消 / 关闭按钮 / 成功退出后都走它）。
  final VoidCallback onClose;

  /// 任务影响判定：返回 true / false；抛错 = 原版的 catch 分支（'unknown'）。
  /// null 表示本部署没有该端点，直接落到 'unknown'。
  final Future<bool> Function()? checkRunningTasks;

  /// 三态转成正文（原版 \\`SignOutDialog.tsx:32\\` 同一表达式）。
  static String descriptionFor(bool? running) {
    if (running == null) return SignOutCopy.signOutUnknownDescription;
    return running ? SignOutCopy.signOutRunningDescription : SignOutCopy.signOutDescription;
  }

  @override
  State<SignOutDialog> createState() => _SignOutDialogState();
}

/// 退出登录的三条正文与两条按钮 + 失败文案（原版 \\`client/locales.ts:54-60\\`）。
class SignOutCopy {
  SignOutCopy._();

  /// signOut（locales.ts:54）：标题、主按钮、菜单项同一句。
  static const String signOut = '退出登录';

  /// cancel（locales.ts:57）。
  static const String cancel = '取消';

  /// close（locales.ts:44）：关闭按钮的无障碍名。
  static const String close = '关闭';

  /// signOutUnknownDescription（locales.ts:55）。
  static const String signOutUnknownDescription = '暂时无法确认任务状态。退出登录可能会中断使用此账号的任务，是否继续？';

  /// signOutDescription（locales.ts:56）。
  static const String signOutDescription = '退出登录不会丢失任何数据，你仍可以登录此账号。';

  /// signOutRunningDescription（locales.ts:57）。
  static const String signOutRunningDescription = '当前有进程正在执行中，点击“退出登录”，将会打断进程，是否即刻退出登录？';

  /// failed（locales.ts:60）。
  static const String failed = '操作未完成，请重试。';
}

class _SignOutDialogState extends State<SignOutDialog> {
  /// 打开那刻的影响态（原版 \\`signOutImpact\\`）：undefined = 还在查。
  bool? _impact;

  bool _busy = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadImpact());
  }

  Future<void> _loadImpact() async {
    final Future<bool> Function()? check = widget.checkRunningTasks;
    bool? impact;
    if (check != null) {
      try {
        impact = await check();
      } catch (_) {
        // 原版 catch 分支：setSignOutImpact('unknown')（AccountMenu.tsx:51）。
        impact = null;
      }
    }
    if (!mounted) return;
    setState(() => _impact = impact);
  }

  /// 关闭守卫（SignOutDialog.tsx:16）：执行中不许关。
  void _dismiss() {
    if (_busy) return;
    widget.onClose();
  }

  Future<void> _confirm() async {
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      // 原版 \\`await signOut(); close()\\`（SignOutDialog.tsx:20）。
      await widget.client.rpc('account/signOut', const <String, dynamic>{});
      if (!mounted) return;
      widget.onClose();
    } catch (_) {
      setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 420),
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
        decoration: BoxDecoration(
          color: pal.bgBase,
          borderRadius: BorderRadius.circular(DshRadius.lg),
          border: Border.all(color: pal.borderL3, width: 0.5),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _header(pal),
            const SizedBox(height: 12),
            Text(
              SignOutDialog.descriptionFor(_impact),
              style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelSecondary),
            ),
            if (_failed) ...<Widget>[
              const SizedBox(height: 8),
              Semantics(
                liveRegion: true,
                child: Text(
                  SignOutCopy.failed,
                  style: TextStyle(
                    fontSize: 13,
                    height: 20 / 13,
                    color: pal.dark ? const Color(0xFFF25A5A) : const Color(0xFFEC1313),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 20),
            _actions(pal),
          ],
        ),
      ),
    );
  }

  Widget _header(DshPalette pal) {
    return Row(
      children: <Widget>[
        Expanded(
          child: Text(
            SignOutCopy.signOut,
            style: TextStyle(
              fontSize: 16,
              height: 24 / 16,
              fontWeight: FontWeight.w500,
              color: pal.labelPrimary,
            ),
          ),
        ),
        Semantics(
          button: true,
          label: SignOutCopy.close,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _busy ? null : _dismiss,
            child: SizedBox(
              width: 24,
              height: 24,
              child: Center(
                child: DshIcon(
                  path: DshIcons.close,
                  viewBox: DshIcons.closeVb,
                  size: 14,
                  color: _busy ? pal.labelCaption : pal.labelTertiary,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 取消在左、确认在右（SignOutDialog.tsx:35-39）。
  Widget _actions(DshPalette pal) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: <Widget>[
        Opacity(
          opacity: _busy ? 0.4 : 1,
          child: Pressable(
            scale: 0.97,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _busy ? null : _dismiss,
              child: Container(
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(DshRadius.md),
                  border: Border.all(color: pal.borderL4, width: 0.5),
                ),
                child: Text(
                  SignOutCopy.cancel,
                  style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelPrimary),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Opacity(
          opacity: _busy ? 0.4 : 1,
          child: Pressable(
            scale: 0.97,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _busy ? null : () => unawaited(_confirm()),
              child: Container(
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: pal.labelPrimary,
                  borderRadius: BorderRadius.circular(DshRadius.md),
                ),
                child: Text(
                  SignOutCopy.signOut,
                  style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.bgBase),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}