import 'dart:async';

import 'package:material_ui/material_ui.dart';

/// 稳定显示的文本（原版 `useStableLiveProcessTitle`，`ChatGroupSeat.tsx:60-83`）。
///
/// 逐条对照原版语义：
///   * 第一次提交立刻生效（原版 `useState(desired)` 的初始值，`:61`）；
///   * wished 与当前显示值相同则**不安排定时器**（`:67`）；
///   * 否则剩余 = minimumMs - (now - 上次提交时刻)；<= 0 立刻提交，否则延时提交
///     （`:68-80`）；
///   * 到点只提交**最新**的 wished —— 中间的都被吞掉（`:69-74` 的 `desiredRef` 只留最新）；
///   * `active` 为假时不走稳定器，直接显示 wished（`:82` 的 `active ? displayed : desired`）。
///
/// 组标题的最短保留时长见 `ChatGroupSeat.tsx:28` 的 `PROCESS_TITLE_MINIMUM_MS = 150`。
class StableText {
  StableText({
    required this.onCommit,
    this.minimumMs = 150,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// 到点提交后的回调（渲染层据此重建）。
  final VoidCallback onCommit;
  final int minimumMs;
  final DateTime Function() _clock;

  String? _displayed;
  String _desired = '';
  int _displayedAtMs = 0;
  Timer? _timer;

  /// 已提交的显示值（原版 `displayed`）。
  String get displayed => _displayed ?? _desired;

  /// 是否有已安排但未提交的更名（原版「定时器还在跑」）。
  bool get pending => _timer != null;

  /// 提交 wished，必要时在 [minimumMs] 之后回调 [onCommit]。
  void wish(String next, {bool active = true}) {
    _desired = next;
    if (!active) {
      _cancel();
      _displayed = next;
      _displayedAtMs = _clock().millisecondsSinceEpoch;
      return;
    }
    final String? current = _displayed;
    if (current == null) {
      _displayed = next;
      _displayedAtMs = _clock().millisecondsSinceEpoch;
      return;
    }
    if (current == next) return;
    final int now = _clock().millisecondsSinceEpoch;
    final int remaining = minimumMs - (now - _displayedAtMs);
    if (remaining <= 0) {
      _commitNow();
      return;
    }
    _cancel();
    _timer = Timer(Duration(milliseconds: remaining), _commitNow);
  }

  void _commitNow() {
    _cancel();
    _displayed = _desired;
    _displayedAtMs = _clock().millisecondsSinceEpoch;
    onCommit();
  }

  void _cancel() {
    _timer?.cancel();
    _timer = null;
  }

  void dispose() => _cancel();
}
