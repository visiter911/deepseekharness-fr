import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../dsh/client.dart';
import '../../dsh/developer_tools.dart';
import '../../dsh/theme.dart';
import '../dsh_switch.dart';
import 'settings_data.dart';
import 'settings_rows.dart';

/// 开发者工具偏好（「显示代码工作视图」）关闭时，把需要 Coding Tools 的
/// Agent 预设（内置 PTC / 极简）从**所有**呈现点上拿掉。
///
/// # 原版依据
///
/// 判据只有一处（\\`dsh-client-ui-agent-preset/src/client/settings-store.ts:53-55\\`）：
/// \`\`\`ts
/// requiresCodingTools(preset) = isBuiltInPreset(preset) && (id === 'ptc' || id === 'minimal')
/// \`\`\`
/// 消费点有两处，逐行都是 \\`developerTools || !requiresCodingTools(x)\\`：
///   * 新任务胶囊 \\`AgentPresetSeat.tsx:105-108\\` 的 options；
///   * 设置页卡片列表 \\`AgentPresetSection.tsx:106-107\\` 的 rows。
///
/// 本移植里这两处已经各自接了 [visibleAgentPresetIds]（\\`ui/agent_preset.dart:76-78\\`、
/// \\`ui/settings/presets_section.dart:105-107\\`）。**缺口在第三处**：
/// 偏好本身所在的那一行「显示代码工作视图」由 \\`ui-settings.enabled\\` 承载，
/// 通用设置里原本就没有那一行（原版是 \\`DeveloperToolsRow\\`，
/// \\`dsh-client-ui-settings-general/src/client/DeveloperToolsRow.tsx\\`，文案
/// \\`locales.ts:55-57\\`）。偏好读不到 → 只走 schema 默认 true → PTC/极简
/// **永远显示**，过滤形同虚设。这个文件补的就是那一行，外加一个能在任何
/// 列表上做同一过滤的纯函数。
class DeveloperToolsRow extends StatefulWidget {
  const DeveloperToolsRow({
    super.key,
    required this.pal,
    required this.client,
    this.onChanged,
  });

  final DshPalette pal;
  final DshClient client;

  /// 值变之后回调（宿主拿它刷新预设菜单/卡片列表）。
  final ValueChanged<bool>? onChanged;

  @override
  State<DeveloperToolsRow> createState() => _DeveloperToolsRowState();
}

/// 「显示代码工作视图」三条文案（\\`settings-general/src/client/locales.ts:55-57\\`）。
class DeveloperToolsCopy {
  DeveloperToolsCopy._();

  /// developerTools.title（locales.ts:55）。
  static const String title = '显示代码工作视图';

  /// developerTools.description（locales.ts:57）。
  static const String description = '开启后，显示轨迹、本轮代码差异，可选择完整的 Agent 预设切换';

  /// developerTools.error（locales.ts:56）：保存失败的短句。
  static const String error = '保存失败，请重试';
}

class _DeveloperToolsRowState extends State<DeveloperToolsRow> {
  late final SettingsData _data = SettingsData(widget.client);

  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _data.addListener(_onData);
    unawaited(_data.load());
  }

  @override
  void dispose() {
    _data.removeListener(_onData);
    _data.dispose();
    super.dispose();
  }

  void _onData() {
    if (mounted) setState(() {});
  }

  /// 偏好当前值：\\`ui-settings.enabled\\`；缺命名空间时按原版 schema 默认 true
  /// （\\`developer-tools-settings.ts:14-16\\`，见 \\`dsh/developer_tools.dart:41\\`）。
  bool get _value =>
      _data.hasNs(developerToolsNamespace)
          ? _data.boolOf(developerToolsNamespace, developerToolsEnabledKey, developerToolsDefaultEnabled)
          : developerToolsDefaultEnabled;

  Future<void> _toggle(bool next) async {
    if (_saving) return;
    setState(() => _saving = true);
    final String? err =
        await _data.save(developerToolsNamespace, developerToolsEnabledKey, next);
    if (!mounted) return;
    setState(() => _saving = false);
    if (err != null) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(DeveloperToolsCopy.error, maxLines: 2)),
      );
      return;
    }
    widget.onChanged?.call(next);
  }

  @override
  Widget build(BuildContext context) {
    return SettingsRow(
      pal: widget.pal,
      title: DeveloperToolsCopy.title,
      description: DeveloperToolsCopy.description,
      control: Opacity(
        opacity: _saving ? 0.4 : 1,
        child: DshSwitch(
          value: _value,
          onChanged: _saving ? null : (bool v) => unawaited(_toggle(v)),
        ),
      ),
    );
  }
}

/// 给任意 preset 呈现点用的过滤出口（与原版两处消费点同一判据，
/// 见 \\`dsh/developer_tools.dart:73-79\\`）。
///
/// 与 [visibleAgentPresetIds] 的差别只在于：这里接受的是带「是否已发布 name」
/// 对象的列表，能正确区分「自定义预设」与「内置预设」。
///
/// @param presets 候选预设
/// @param developerTools 偏好值
/// @param hasPublishedName 该预设是否自带发布名（原版 \\`preset.name !== undefined\\`）
/// @returns 允许显示的预设（保持原顺序）
List<T> filterAgentPresetsByDeveloperTools<T>(
  List<T> presets, {
  required bool developerTools,
  required String Function(T preset) idOf,
  required bool Function(T preset) hasPublishedName,
}) {
  return presets.where((T p) {
    if (developerTools) return true;
    return !requiresCodingTools(idOf(p), hasPublishedName: hasPublishedName(p));
  }).toList(growable: false);
}