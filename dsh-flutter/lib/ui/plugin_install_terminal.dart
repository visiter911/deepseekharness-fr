/// 插件安装的「输出终端」：折叠的日志、命令第 n 行、退出码、复制。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
///   * 终端折叠规则 `INSTALL_TERMINAL_LINES = 12`：长日志只留首尾各 6 行，中间折叠 ——
///     dsh-client-ui-plugin-manager/src/client/PluginManagerPage.tsx:844-845；
///   * 终端文案接口（命令第 {n} 行 / 退出码 {code} / 信号 {signal} / 未正常退出 /
///     运行中 / 失败 / 已完成 / 复制 / 复制成功 / 无输出 / 收起 / 展开其余 {n} 行）——
///     PluginManagerPage.tsx:848-866（terminalLabels）配 locales.ts:244-257；
///   * 每次 pnpm 运行的输出块：`TerminalBlock command/output/running/exitCode/maxLines`
///     与「已尝试 · 第 i 个 · 源名」徽标 —— PluginManagerPage.tsx:1499-1517；
///   * 一次运行的数据形状 `InstallRun{command,cwd,output,exitCode}` ——
///     manager-store.ts:204-215；
///   * 终端外框：0.5px border-l1、代码小号字、最多 240px 高 ——
///     PluginManagerPage.module.css:1386-1394（.terminal）。
///
/// 内核现状（决定了本文件只能等调用方喂数据）：`plugin/install` 不是子进程，
/// 回包里没有 command / exitCode / output —— dsh-core-cpp/src/pluginhost/install_rpc.cc:817-832；
/// `plugin-manager/install-log` 事件在本内核未接（dsh-core-cpp/src/pluginhost/include/dsh/pluginhost/event_bus.h:239）。
/// 所以这里的 [InstallRun] 刻意与内核回包同形：调用方拿到什么就画什么。
library;

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';

// ---------------------------------------------------------------------------
// 文案（locales.ts:244-257 的中文，逐字照抄；键名同 terminalLabels）
// ---------------------------------------------------------------------------

/// 安装终端的全部可见文字。
class InstallTerminalCopy {
  InstallTerminalCopy._();

  static String commandLine(int n) => '命令第 $n 行';
  static const String running = '运行中';
  static const String failed = '失败';
  static const String done = '已完成';
  static const String copy = '复制';
  static const String copied = '复制成功';
  static const String noOutput = '无输出';
  static const String collapse = '收起';
  static const String collapseAria = '收起输出';
  static String expand(int hidden) => '… 其余 $hidden 行';
  static String expandAria(int hidden) => '展开其余 $hidden 行输出';
  static String exitCode(int code) => '退出码 $code';
  static String signal(String signal) => '信号 $signal';
  static const String noExitCode = '未正常退出';
}

// ---------------------------------------------------------------------------
// 纯逻辑
// ---------------------------------------------------------------------------

/// 一次安装运行（manager-store.ts:204-215）。
class InstallRun {
  const InstallRun({
    required this.jobId,
    this.command,
    this.cwd,
    this.output = '',
    this.exitCode,
    this.running,
  });

  final String jobId;

  /// 原版是宿主跑的那条命令（空格连接）。
  final String? command;

  /// 原版是 profile 目录。
  final String? cwd;

  /// stdout 与 stderr 按到达顺序交错。
  final String output;

  /// 结束时 pnpm 的退出码；null = 被信号中断或没跑起来；null-able 才能表达
  /// 「还没结束」与「没有退出码」两件事（原版用 undefined / null 分开）。
  final int? exitCode;

  /// 显式「还在跑」；缺省由 exitCode 是否已回填推断。
  final bool? running;

  bool get isRunning => running ?? exitCode == null;

  /// 服务端回包里根本没有运行的证据（本内核 install 回包同形）。
  bool get hasRun => command != null || output.isNotEmpty || exitCode != null;
}

/// 输出按行切分后要画的那几行：首 [maxLines] 半、折叠行、尾 [maxLines] 半。
///
/// 原版 TerminalBlock 的 `maxLines` 语义：超过 2×maxLines 才折叠；
/// 折叠行本身占 1 行，文案是「… 其余 {n} 行」（locales.ts:254）。
class TerminalLines {
  const TerminalLines({
    required this.head,
    required this.tail,
    required this.hidden,
    required this.collapsed,
  });

  /// 折叠时保留下来的前若干行。
  final List<String> head;

  /// 折叠时保留下来的后若干行。
  final List<String> tail;

  /// 被折叠掉的行数。
  final int hidden;

  final bool collapsed;

  /// 全部可见行（折叠行用 null 表示，由 UI 画成可点的那一行）。
  List<String> get visible => collapsed ? <String>[...head, ...tail] : <String>[...head];
}

/// 折叠规则（PluginManagerPage.tsx:844-845 + TerminalBlock maxLines 语义）。
///
/// [maxLines] 缺省 12（安装终端的常量）。
TerminalLines terminalLines(String output, {int maxLines = 12}) {
  final List<String> lines = output.isEmpty
      ? const <String>[]
      // 末尾换行不算一行（终端里那一行是空光标）。
      : output.replaceFirst(RegExp(r'\r?\n$'), '').split(RegExp(r'\r?\n'));
  if (lines.length <= maxLines * 2) {
    return TerminalLines(
      head: lines,
      tail: const <String>[],
      hidden: 0,
      collapsed: false,
    );
  }
  final int half = maxLines ~/ 2;
  return TerminalLines(
    head: lines.sublist(0, half),
    tail: lines.sublist(lines.length - (maxLines - half)),
    hidden: lines.length - maxLines,
    collapsed: true,
  );
}

/// 状态词：运行中 / 失败 / 已完成（terminalLabels 的 running/failed/done）。
String terminalStatusText(InstallRun run) {
  if (run.isRunning) return InstallTerminalCopy.running;
  return run.exitCode == 0 ? InstallTerminalCopy.done : InstallTerminalCopy.failed;
}

/// 退出码那一行：`退出码 {code}` / `信号 {signal}` / `未正常退出`（locales.ts:255-257）。
String terminalExitText(InstallRun run) {
  if (run.isRunning) return '';
  final int? code = run.exitCode;
  return code == null ? InstallTerminalCopy.noExitCode : InstallTerminalCopy.exitCode(code);
}

/// 一次要显示的运行块：命令第 n 行 + 输出 + 退出码。
///
/// 本内核没有运行证据时返回 `null` —— 这时调用方不该画终端，
/// 也不该假装有输出（原版 `installDetailsNoOutput` 是另一种状态：
/// 「详情收到了但没有终态输出」，见 PluginManagerPage.tsx:1494-1498）。
InstallTerminalView? installTerminalOf(InstallRun? run, {int maxLines = 12}) {
  if (run == null || !run.hasRun) return null;
  return InstallTerminalView(
    command: run.command,
    cwd: run.cwd,
    output: run.output,
    status: terminalStatusText(run),
    exitText: terminalExitText(run),
    lines: terminalLines(run.output, maxLines: maxLines),
  );
}

/// UI 需要的全部只读字段。
class InstallTerminalView {
  const InstallTerminalView({
    required this.command,
    required this.cwd,
    required this.output,
    required this.status,
    required this.exitText,
    required this.lines,
  });

  final String? command;
  final String? cwd;
  final String output;
  final String status;
  final String exitText;
  final TerminalLines lines;
}

// ---------------------------------------------------------------------------
// 组件
// ---------------------------------------------------------------------------

/// 输出终端块（PluginManagerPage.tsx:1506-1514 的 TerminalBlock 替身）。
///
/// 行为：
///   * 标题行：`命令第 n 行` + 状态词 + 退出码；
///   * 正文：首尾各 6 行；中间折叠成一行「… 其余 {n} 行」，点一下展开/收起；
///   * 右上角「复制」：写剪贴板，短暂显示「复制成功」；
///   * 无输出时画「无输出」。
class InstallTerminalBlock extends StatefulWidget {
  const InstallTerminalBlock({
    super.key,
    required this.run,
    this.maxLines = 12,
  });

  final InstallRun run;
  final int maxLines;

  @override
  State<InstallTerminalBlock> createState() => _InstallTerminalBlockState();
}

class _InstallTerminalBlockState extends State<InstallTerminalBlock> {
  /// 用户手动展开：展开时忽略折叠。
  bool _expanded = false;
  bool _copied = false;

  Future<void> _copy(TerminalLines lines) async {
    final String text = lines.visible.join('\n');
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (!mounted) return;
      setState(() => _copied = true);
    } catch (_) {
      if (!mounted) return;
      // 原版没有失败文案：只保持「复制」，不编新句子。
      setState(() => _copied = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    final InstallTerminalView? view = installTerminalOf(widget.run, maxLines: widget.maxLines);
    if (view == null) {
      return Text(
        InstallTerminalCopy.noOutput,
        style: TextStyle(fontSize: 12, height: 18 / 12, color: pal.labelTertiary),
      );
    }
    final TerminalLines lines = view.lines;
    final bool collapsed = lines.collapsed && !_expanded;
    final List<String> shown = _expanded || !lines.collapsed
        ? <String>[...lines.head, ...lines.tail]
        : lines.head;
    return Container(
      // CSS:1386-1394：0.5px border-l1、圆角（终端块的 r-md）、底色用浮动面板色。
      decoration: BoxDecoration(
        color: pal.menuSurface,
        borderRadius: BorderRadius.circular(DshRadius.md),
        border: Border.all(color: pal.borderL1, width: 0.5),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
            child: Row(
              children: <Widget>[
                if (view.command != null)
                  Flexible(
                    child: Tooltip(
                      message: view.command!,
                      child: Text(
                        InstallTerminalCopy.commandLine(1),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: DshFonts.code,
                          fontSize: 12,
                          height: 18 / 12,
                          color: pal.labelSecondary,
                        ),
                      ),
                    ),
                  ),
                if (view.exitText.isNotEmpty) ...<Widget>[
                  const SizedBox(width: 8),
                  Text(
                    view.exitText,
                    style: TextStyle(
                      fontFamily: DshFonts.code,
                      fontSize: 12,
                      height: 18 / 12,
                      color: widget.run.isRunning || widget.run.exitCode == 0
                          ? DshColors.success
                          : DshColors.error,
                    ),
                  ),
                ],
                const SizedBox(width: 8),
                Text(
                  view.status,
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    color: pal.labelTertiary,
                  ),
                ),
                const Spacer(),
                _miniButton(
                  pal,
                  label: _copied ? InstallTerminalCopy.copied : InstallTerminalCopy.copy,
                  onTap: () => _copy(lines),
                ),
              ],
            ),
          ),
          Container(height: 0.5, color: pal.borderL1),
          Container(
            // 最多 240px 高、超出在块内滚动（CSS:1390-1391 的 --dsl-terminal-output-max-height）。
            constraints: const BoxConstraints(maxHeight: 240),
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  for (final String line in shown) _codeLine(pal, line),
                  if (lines.collapsed)
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => setState(() => _expanded = !_expanded),
                      child: Semantics(
                        button: true,
                        label: collapsed
                            ? InstallTerminalCopy.expandAria(lines.hidden)
                            : InstallTerminalCopy.collapseAria,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Text(
                                collapsed
                                    ? InstallTerminalCopy.expand(lines.hidden)
                                    : InstallTerminalCopy.collapse,
                                style: TextStyle(
                                  fontFamily: DshFonts.code,
                                  fontSize: 12,
                                  height: 18 / 12,
                                  color: pal.businessPrimary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _codeLine(DshPalette pal, String line) {
    return Text(
      line.isEmpty ? ' ' : line,
      style: TextStyle(
        fontFamily: DshFonts.code,
        fontSize: 12,
        height: 18 / 12,
        color: pal.labelPrimary,
      ),
    );
  }

  Widget _miniButton(DshPalette pal, {required String label, required VoidCallback onTap}) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            height: 18 / 12,
            color: pal.labelSecondary,
          ),
        ),
      ),
    );
  }
}