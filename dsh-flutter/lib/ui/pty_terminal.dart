import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm/xterm.dart';

import '../dsh/client.dart';
import '../dsh/theme.dart';

/// 交互式终端：真 PTY + xterm 渲染。
///
/// 与上一版的区别：上一版每条命令起一个独立进程，`cd` 不持久、
/// 全屏程序跑不了、彩色输出是转义序列原样显示。
/// 现在内核起一个持久的 `/bin/sh -i` 挂在 PTY 上，
/// 前端用 xterm 解析 ANSI，和原版 `ui-sidebar-terminal` 的体验一致。
///
/// 轮询而非推送：内核没有 PTY 的推送通道，这里每 60ms 拉一次
/// `shell/ptyRead`。60ms 是「看起来像实时」与「不烧 CPU」的折中。
class PtyTerminal extends StatefulWidget {
  const PtyTerminal({super.key, required this.pal, required this.client});

  final DshPalette pal;
  final DshClient client;

  @override
  State<PtyTerminal> createState() => _PtyTerminalState();
}

class _PtyTerminalState extends State<PtyTerminal> {
  final Terminal _terminal = Terminal(maxLines: 4000);
  final TerminalController _controller = TerminalController();
  final FocusNode _focus = FocusNode();

  String? _ptyId;
  Timer? _poll;
  String? _error;
  bool _closed = false;

  @override
  void initState() {
    super.initState();
    // xterm 的输入出口：用户键入的字符从这里流回 PTY。
    _terminal.onOutput = _onOutput;
    _terminal.onResize = (w, h, pw, ph) {
      final id = _ptyId;
      if (id != null) unawaited(widget.client.ptyResize(id, w, h));
    };
    _open();
  }

  Future<void> _open() async {
    final id = await widget.client.ptyOpen(
      cwd: widget.client.currentWorkspacePath,
    );
    if (!mounted) return;
    if (id == null) {
      setState(() => _error = '无法打开终端');
      return;
    }
    setState(() => _ptyId = id);
    // 首帧给个尺寸，否则 shell 按 80x24 排版。
    unawaited(widget.client.ptyResize(id, 80, 24));
    _startPolling(id);
  }

  void _startPolling(String id) {
    _poll = Timer.periodic(const Duration(milliseconds: 60), (_) async {
      if (_closed || !mounted) return;
      final res = await widget.client.ptyRead(id);
      if (res == null || !mounted) return;
      if (res.data.isNotEmpty) _terminal.write(res.data);
      if (res.exited) {
        _poll?.cancel();
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _closed = true;
    _poll?.cancel();
    final id = _ptyId;
    if (id != null) unawaited(widget.client.ptyClose(id));
    _focus.dispose();
    super.dispose();
  }

  /// 把扫码/输入法产生的文本送给 PTY（xterm 的 onOutput 回调）。
  void _onOutput(String data) {
    final id = _ptyId;
    if (id == null) return;
    unawaited(widget.client.ptyWrite(id, data));
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    if (_error != null) {
      return Center(
        child: Text(
          _error!,
          style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
        ),
      );
    }
    return Container(
      color: pal.dark ? DshColors.nb950 : DshColors.nb00,
      child: TerminalView(
        _terminal,
        controller: _controller,
        autofocus: true,
        focusNode: _focus,
        onSecondaryTapDown: (details, offset) async {
          // 长按粘贴：手机上最常用的终端操作。
          final clip = await Clipboard.getData(Clipboard.kTextPlain);
          final text = clip?.text;
          if (text != null && text.isNotEmpty) {
            _onOutput(text);
          }
        },
        theme: _theme(pal),
        textStyle: const TerminalStyle(
          fontSize: 12,
          fontFamily: DshFonts.code,
        ),
      ),
    );
  }

  /// 终端配色：直接取主题 token，保证深浅色与 App 一致。
  TerminalTheme _theme(DshPalette pal) {
    return TerminalTheme(
      cursor: pal.labelPrimary,
      selection: pal.interactiveHover,
      foreground: pal.labelPrimary,
      background: pal.dark ? DshColors.nb950 : DshColors.nb00,
      black: pal.labelTertiary,
      red: DshColors.error,
      green: DshColors.success,
      yellow: DshColors.warn,
      blue: pal.businessPrimary,
      magenta: pal.businessPrimary,
      cyan: pal.businessPrimary,
      white: pal.labelSecondary,
      brightBlack: pal.labelCaption,
      brightRed: DshColors.error,
      brightGreen: DshColors.success,
      brightYellow: DshColors.warn,
      brightBlue: pal.businessPrimary,
      brightMagenta: pal.businessPrimary,
      brightCyan: pal.businessPrimary,
      brightWhite: pal.labelPrimary,
      searchHitBackground: pal.businessTertiary,
      searchHitBackgroundCurrent: pal.businessPrimary,
      searchHitForeground: pal.labelOnColor,
    );
  }
}