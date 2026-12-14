/// 插件设置页的「本页面插件同步」状态条（原版 `clientSync` 那一块）。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
///   * 渲染位置与顺序：同步中 → 同步失败（带每条失败 + 重试按钮）→ 骨架 → 失败 →
///     目录 —— dsh-client-ui-settings-plugin-inventory/src/client/PluginInventorySettingsTab.tsx:429-442。
///   * 三句话：「正在同步本页面的插件…」「本页面的插件未能完成同步；服务端的启用状态保持不变。」
///     「重试本页面同步」—— 同包 locales.ts:7-9。
///   * 数据形状：`{syncing: boolean, failures: [{id, message}]}` ——
///     dsh-client-modules/src/client/entries.ts:12-17（ClientEntryState）。
///   * 失败行的排版：错误色 + StateDot + gap 6/10 ——
///     PluginInventorySettingsTab.module.css:24-45。
///
/// 这里只负责「画」。状态由宿主喂进来（[PluginClientSyncState]），重试由宿主提供
/// 一个 Future（原版是 `ctx.modules.entries.retry()`）。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';

/// 一条同步失败（`{id, message}`，entries.ts:16）。
@immutable
class PluginClientSyncFailure {
  const PluginClientSyncFailure({required this.id, required this.message});

  final String id;
  final String message;

  factory PluginClientSyncFailure.fromJson(Map<String, dynamic> m) =>
      PluginClientSyncFailure(
        id: m['id'] as String? ?? '',
        message: m['message'] as String? ?? '',
      );
}

/// 本页面插件同步状态（entries.ts:12-17）。
@immutable
class PluginClientSyncState {
  const PluginClientSyncState({
    this.syncing = false,
    this.failures = const <PluginClientSyncFailure>[],
  });

  static const PluginClientSyncState idle = PluginClientSyncState();

  /// 正在应用快照 / 重试 / 换代码。
  final bool syncing;

  /// 最近一次对账里出错的包。
  final List<PluginClientSyncFailure> failures;

  factory PluginClientSyncState.fromJson(Map<String, dynamic> m) {
    final raw = m['failures'];
    return PluginClientSyncState(
      syncing: m['syncing'] == true,
      failures: raw is List
          ? raw
              .whereType<Map>()
              .map((Object? e) => PluginClientSyncFailure.fromJson(
                    Map<String, dynamic>.from(e as Map),
                  ))
              .toList(growable: false)
          : const <PluginClientSyncFailure>[],
    );
  }

  /// 是否要画任何一块（两边都空就完全占位为零高，原版两段都是条件渲染）。
  bool get visible => syncing || failures.isNotEmpty;
}

/// 三句固定文案（locales.ts:7-9）。
class PluginClientSyncCopy {
  PluginClientSyncCopy._();

  static const String syncing = '正在同步本页面的插件…';
  static const String failed = '本页面的插件未能完成同步；服务端的启用状态保持不变。';
  static const String retry = '重试本页面同步';
}

/// 同步状态条：同步中一行；失败时一行 + 每条失败 + 重试。
///
/// 顺序照 PluginInventorySettingsTab.tsx:429-442：同步中在上，失败块在下。
class PluginClientSyncNotice extends StatelessWidget {
  const PluginClientSyncNotice({
    super.key,
    required this.state,
    this.onRetry,
  });

  final PluginClientSyncState state;

  /// 重试本页面同步；进行中由 [state] 的 syncing 禁用按钮（TSX:440 的 disabled）。
  final void Function()? onRetry;

  @override
  Widget build(BuildContext context) {
    if (!state.visible) return const SizedBox.shrink();
    final DshPalette pal = DshPalette.of(context);
    final Color error = pal.dark ? const Color(0xFFF25A5A) : const Color(0xFFEC1313);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (state.syncing) ...<Widget>[
          Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const _OngoingDot(),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  PluginClientSyncCopy.syncing,
                  style: TextStyle(
                    fontSize: 13,
                    height: 20 / 13,
                    color: pal.labelTertiary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
        ],
        if (state.failures.isNotEmpty)
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(color: error, shape: BoxShape.circle),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      PluginClientSyncCopy.failed,
                      style: TextStyle(fontSize: 13, height: 20 / 13, color: error),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              // 原版 `<ul>` 逐条 `{id}: {message}`（TSX:439）。
              for (final PluginClientSyncFailure f in state.failures)
                Text(
                  '${f.id}: ${f.message}',
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    color: pal.labelTertiary,
                  ),
                ),
              const SizedBox(height: 8),
              // CSS:37-45：0.5px border-l3、r-sm、padding 4 10。
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: (state.syncing || onRetry == null) ? null : onRetry,
                child: Opacity(
                  opacity: state.syncing ? 0.4 : 1,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(DshRadius.sm),
                      border: Border.all(color: pal.borderL3, width: 0.5),
                    ),
                    child: Text(
                      PluginClientSyncCopy.retry,
                      style: TextStyle(
                        fontSize: 13,
                        height: 20 / 13,
                        color: pal.labelPrimary,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
      ],
    );
  }
}

/// 同步中的小点：原版 `StateDot state="ongoing"`（TSX:431）。
class _OngoingDot extends StatelessWidget {
  const _OngoingDot();

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    return Container(
      width: 6,
      height: 6,
      decoration: BoxDecoration(
        color: pal.businessPrimary,
        shape: BoxShape.circle,
      ),
    );
  }
}
