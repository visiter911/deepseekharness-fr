import 'package:material_ui/material_ui.dart';

import '../../dsh/client.dart';
import '../../dsh/theme.dart';
import '../motion.dart';

/// 连接状态指示：断开 / 重连中 / 已恢复，外加原版两段最小可见时长。
///
/// # 原版依据（逐行）
///
/// * 状态合成（ui-settings-general/src/client/SettingsRoot.tsx:215-221）：
///   connecting 或 hold 时给 connecting，否则 disconnected 给 disconnected，
///   否则 showRecovery 时给 recovered。
/// * 「已恢复」置位（ui-settings-general/src/client/SettingsRoot.tsx:170-179）：
///   只有**前一个状态**是
///   disconnected / connecting、且本次是 connected 才置位；首次连接成功不置位。
/// * 确认窗口（ui-settings-general/src/client/SettingsRoot.tsx:183-187）：
///   showRecovery 真、且不在 hold 中时起 2000ms 计时，
///   到期收起。窗口从「已恢复」**可见**的那一刻开始，connecting 的 hold 会推迟它。
/// * 最小停留（ui-settings-general/src/client/SettingsRoot.tsx:189-205）：
///   connecting 每被看见一次都记展示起点；它消失时若
///   可见不足 CONNECTING_MIN_VISIBLE_MS，就补一段 hold（holdConnecting）。
///
/// 两段常量都在 ui-settings-general/src/client/SettingsRoot.tsx，是模块级旧式 const
/// （不是 shell-contract.ts 的导出，也没有被 import）：
///   * RECOVERY_CONFIRMATION_MS = 2_000 —— 同文件 :29，消费点 :185；
///   * CONNECTING_MIN_VISIBLE_MS = 800 —— 同文件 :32，消费点 :197。
/// √ 此前「本仓库没有这两个常量的源文件，settings-general 的 src 只 import 它们」
/// 的判断是错的；本文件的两个常量已按上面的真实原值对齐。
///
/// 800ms 这个值只影响 hold 的长度，不改变 hold 的触发条件与先后次序：
/// 原版 :189-205 在离开 connecting 时按「已显示多久」算 remaining =
/// CONNECTING_MIN_VISIBLE_MS - (Date.now() - shownAt)，remaining <= 0 就不挂 hold；
/// 本文件的 sync() 用 now < shownAt + connectingMinVisible 得到同一个判据，
/// 改值后只需跟上常量，逻辑无需改动。确认窗口仍从「已恢复」**可见**时起算
/// （原版 :181-182 的注释：「The confirmation window starts when the recovered pill
/// becomes visible, which the connecting minimum-visible hold can delay past the
/// transition」），本文件用 _pendingRecovered 在 hold 结束时才起算，语义一致。
///
/// 这个类不含 Widget：时间由调用方送进来（sync / tick），纯 test 可以按毫秒走窗口。
class ConnectionIndicatorLogic {
  ConnectionIndicatorLogic(this.clock);

  /// 原版 RECOVERY_CONFIRMATION_MS = 2_000（ui-settings-general/src/client/SettingsRoot.tsx:29，
  /// 消费点 :185）：recovered 药丸可见后 2 秒收起。
  static const Duration recoveryConfirmation = Duration(milliseconds: 2000);

  /// 原版 CONNECTING_MIN_VISIBLE_MS = 800（ui-settings-general/src/client/SettingsRoot.tsx:32，
  /// 消费点 :197）：connecting 药丸最短可见时长；更短的重试会被读成闪烁
  /// （原版 :31 的注释 "shorter attempts read as flicker"）。
  static const Duration connectingMinVisible = Duration(milliseconds: 800);

  /// 当前时刻（毫秒），由调用方注入。
  final int Function() clock;

  DshConnectionState? _previous;

  /// 「已恢复」窗口可见的起点（毫秒）；null = 没有在显示。
  int? _recoveredAt;

  /// hold 的到期时刻；null = 没有 hold。
  int? _holdUntil;

  /// hold 未走完、而宿主已回到 connected：「已恢复」等 hold 结束才可见。
  bool _pendingRecovered = false;

  /// 「已恢复」窗口的到期时刻（调用方据此安排下一帧）。
  int? get recoveredDeadline =>
      _recoveredAt == null ? null : _recoveredAt! + recoveryConfirmation.inMilliseconds;

  /// hold 的到期时刻；null = 当前没有生效中的 hold。
  ///
  /// √ 此前写成 `_expireHold(clock()) ? null : _holdUntil`（三目取反了），
  /// 使 hold 生效期间恒返回 null，调用方据此永远排不到下一帧、
  /// 「已恢复」要等下一次外部 tick 才出现。已改为 `?` 的正向取值。
  int? get holdDeadline => _expireHold(clock()) ? _holdUntil : null;

  /// hold 是否仍在生效；到期时顺手清掉（原版 clearTimeout）。
  bool _expireHold(int now) {
    final int? until = _holdUntil;
    if (until != null && now >= until) {
      _holdUntil = null;
    }
    return _holdUntil != null;
  }

  /// 送一个新状态进来（原版 connectionState 变化时的三个 layout effect 块）。
  ///
  /// @param next 宿主当前状态；null = 首次连接还没结果（原版 undefined）
  /// @returns 状态机是否发生了需要重画的变化
  bool sync(DshConnectionState? next) {
    final int now = clock();
    final DshConnectionState? previous = _previous;
    _previous = next;
    bool changed = false;

    // ui-settings-general/src/client/SettingsRoot.tsx:189-205 —— 离开 connecting 时判它
    // 可见了多久；不足 CONNECTING_MIN_VISIBLE_MS（800ms）则补 hold。
    if (next != DshConnectionState.connecting) {
      final int? shownAt = _shownAt;
      if (shownAt != null) {
        _shownAt = null;
        _holdUntil = now < shownAt + connectingMinVisible.inMilliseconds
            ? shownAt + connectingMinVisible.inMilliseconds
            : null;
        changed = true;
      }
    }

    // ui-settings-general/src/client/SettingsRoot.tsx:170-179 —— 非 connected 一律清掉
    // 「已恢复」；由断开/重连中回到 connected
    // 才置位（首次连接成功不算「恢复」）。
    if (next != DshConnectionState.connected) {
      _pendingRecovered = false;
      if (_recoveredAt != null) {
        _recoveredAt = null;
        changed = true;
      }
    } else if (previous == DshConnectionState.disconnected ||
        previous == DshConnectionState.connecting) {
      if (_expireHold(now)) {
        // hold 期间转场还没走完，「已恢复」等 hold 结束才可见
        // （ui-settings-general/src/client/SettingsRoot.tsx:181-182 的注释）。
        _pendingRecovered = true;
        changed = true;
      } else if (_recoveredAt == null) {
        _recoveredAt = now;
        changed = true;
      }
    } else if (previous == null) {
      _recoveredAt = null;
    }

    // connecting 冒头：从这一刻起算它「被看见」。
    if (next == DshConnectionState.connecting) {
      _shownAt ??= now;
      changed = true;
    }
    return changed;
  }

  /// 「重连中」展示起点（毫秒）；null = 当前不在 connecting。
  int? _shownAt;

  /// 时间推进：hold 到期后放出「已恢复」，确认窗口到期后收起。
  ///
  /// @param now 当前毫秒；缺省取 clock
  /// @returns 是否有窗口发生状态变化
  bool tick([int? now]) {
    final int at = now ?? clock();
    bool changed = false;
    final bool hold = _expireHold(at);
    if (!hold && _pendingRecovered) {
      _pendingRecovered = false;
      _recoveredAt = at;
      changed = true;
    }
    final int? recoveredAt = _recoveredAt;
    if (recoveredAt != null && at >= recoveredAt + recoveryConfirmation.inMilliseconds) {
      _recoveredAt = null;
      changed = true;
    }
    return changed;
  }

  /// 合成指示器状态（ui-settings-general/src/client/SettingsRoot.tsx:215-221）。
  ConnectionIndicatorState? get state {
    if (_expireHold(clock())) return ConnectionIndicatorState.connecting;
    switch (_previous) {
      case DshConnectionState.connecting:
        return ConnectionIndicatorState.connecting;
      case DshConnectionState.disconnected:
        return ConnectionIndicatorState.disconnected;
      case DshConnectionState.connected:
        return _recoveredAt != null ? ConnectionIndicatorState.recovered : null;
      case null:
        return null;
    }
  }
}

/// 原版 ConnectionIndicatorState（shell-contract.ts，三态）。
enum ConnectionIndicatorState { connecting, disconnected, recovered }

/// 指示器的胶囊本体（原版 ConnectionIndicator，ui-settings-general/src/client/SettingsRoot.tsx:250-258）。
///
/// 文案（settings-general/src/client/ui-settings-general/src/client/locales.ts:58-62）：
/// disconnectedLabel = connection.error / connectingLabel = connection.connecting /
/// recoveredLabel = connection.connected；无障碍名在 disconnected 时是
/// connection.reconnect、connecting 时是 connection.restart（:686-691 同一条三元）。
/// 原版只在 wide 布局显示（`state={wide && ... ? connectionIndicator : undefined}`），
/// 窄屏不画；是否挂载由宿主决定（见报告接线需求）。
class ConnectionIndicator extends StatelessWidget {
  const ConnectionIndicator({
    super.key,
    required this.pal,
    required this.state,
    required this.onReconnect,
  });

  final DshPalette pal;

  /// null = 不显示（原版 state 为 undefined）。
  final ConnectionIndicatorState? state;

  /// 点击重连：原版 onReconnect = connection.reconnect()
  /// （ui-settings-general/src/client/index.ts:157）。
  final VoidCallback onReconnect;

  static const String disconnectedLabel = ConnectionCopy.error;
  static const String connectingLabel = ConnectionCopy.connecting;
  static const String recoveredLabel = ConnectionCopy.connected;
  static const String reconnectActionLabel = ConnectionCopy.reconnect;
  static const String restartActionLabel = ConnectionCopy.restart;

  @override
  Widget build(BuildContext context) {
    final ConnectionIndicatorState? s = state;
    if (s == null) return const SizedBox.shrink();
    final bool tappable = s != ConnectionIndicatorState.recovered;
    final String label = switch (s) {
      ConnectionIndicatorState.disconnected => disconnectedLabel,
      ConnectionIndicatorState.connecting => connectingLabel,
      ConnectionIndicatorState.recovered => recoveredLabel,
    };
    final String semantics = switch (s) {
      ConnectionIndicatorState.disconnected => reconnectActionLabel,
      ConnectionIndicatorState.connecting => restartActionLabel,
      ConnectionIndicatorState.recovered => recoveredLabel,
    };
    final Color dot = switch (s) {
      ConnectionIndicatorState.disconnected => const Color(0xFFEC1313),
      ConnectionIndicatorState.connecting => DshColors.warn,
      ConnectionIndicatorState.recovered => DshColors.success,
    };
    return Semantics(
      button: tappable,
      label: semantics,
      child: Pressable(
        scale: 0.97,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: tappable ? onReconnect : null,
          child: Container(
            height: 24,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              color: pal.modulePlatform,
              borderRadius: BorderRadius.circular(DshRadius.sm),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
                ),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: TextStyle(fontSize: 12, height: 18 / 12, color: pal.labelSecondary),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
/// 连接指示的四条文案（settings-general/src/client/ui-settings-general/src/client/locales.ts:58-62，zh 字典）。
class ConnectionCopy {
  ConnectionCopy._();

  /// connection.error（ui-settings-general/src/client/locales.ts:58）。
  static const String error = '连接异常，刷新重试';

  /// connection.connecting（ui-settings-general/src/client/locales.ts:59）。
  static const String connecting = '重新连接中';

  /// connection.connected（ui-settings-general/src/client/locales.ts:60）。
  static const String connected = '连接成功';

  /// connection.reconnect（ui-settings-general/src/client/locales.ts:61）。
  static const String reconnect = '连接异常，点击立即重连';

  /// connection.restart（ui-settings-general/src/client/locales.ts:62）。
  static const String restart = '连接中断，正在重试，点击立即重连';
}