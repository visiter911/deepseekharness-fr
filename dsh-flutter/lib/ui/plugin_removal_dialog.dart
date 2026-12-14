/// 插件移除对话框（基于原版「更新四步」步骤条的结构）。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
///   * 步骤条的**结构**（状态行 + 步骤清单三态：未开始 / 进行中 / 完成，以及失败态）
///     取自「更新」对话框：dsh-client-ui-plugin-manager/src/client/versions.tsx 的
///     STEP_ORDER（checking / removing / installing / restoring）与 stepState、outcomeOf。
///   * 步骤行尺寸取同包 PluginManagerPage.module.css 的 wizard 系列
///     （hero 图标 28、标题 20/28、行间距 8）。
///
/// **为什么不是原版的更新流程**：原版更新 = 移除旧版 → 装新版 → 失败时回滚重装，
/// 全程由宿主的 `plugin-manager/update-state` 事件驱动。本机内核没有该事件
/// （dsh-core-cpp/src/pluginhost/include/dsh/pluginhost/event_bus.h:239 写明未接），
/// 也没有 updateBundle 端点（dsh-core-cpp 全树 `updateBundle|plugin/update` 0 命中），
/// 更没有版本 pin，无法「恢复原版本」。所以这里只把它用在**内核真有的流程**上：
/// 卸载（plugin/uninstall，内核 core/endpoints.cc:299）与重装（plugin/install，:298）。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';

/// 一步的完成态。
enum PluginStepStatus { pending, active, done, failed }

/// 一个步骤：标签 + 状态。
@immutable
class PluginStep {
  const PluginStep({required this.label, required this.status});

  final String label;
  final PluginStepStatus status;

  PluginStep copyWith({PluginStepStatus? status}) =>
      PluginStep(label: label, status: status ?? this.status);
}

/// 卸载 / 替换流程的步骤名（原版 STEP_ORDER 的移除段与收尾段）。
class PluginRemovalSteps {
  PluginRemovalSteps._();

  static const String removing = '正在移除旧版本';
  static const String installing = '正在安装新版本';
  static const String restoring = '正在恢复原版本';

  /// 只卸载：一步。
  static List<PluginStep> uninstallOnly() => const <PluginStep>[
        PluginStep(label: removing, status: PluginStepStatus.pending),
      ];

  /// 卸载再安装（三步：移除 → 安装 → 恢复原版本，失败落在最后一步）。
  static List<PluginStep> replace() => const <PluginStep>[
        PluginStep(label: removing, status: PluginStepStatus.pending),
        PluginStep(label: installing, status: PluginStepStatus.pending),
        PluginStep(label: restoring, status: PluginStepStatus.pending),
      ];
}

/// 推进一个步骤清单：把 [index] 标成 [status]，其前全部完成、其后全部未开始。
///
/// 与原版 stepState 同口径：走到的那一步 active，走完是 done，出错是 failed。
List<PluginStep> advanceStep(
  List<PluginStep> steps,
  int index,
  PluginStepStatus status,
) {
  if (index < 0 || index >= steps.length) return steps;
  return <PluginStep>[
    for (var i = 0; i < steps.length; i++)
      i < index
          ? steps[i].copyWith(status: PluginStepStatus.done)
          : i == index
              ? steps[i].copyWith(status: status)
              : steps[i].copyWith(status: PluginStepStatus.pending),
  ];
}

/// 步骤条：每行「点 + 标签」，点颜色随状态（done 绿 / active 蓝 / failed 红 / pending 灰）。
class PluginStepList extends StatelessWidget {
  const PluginStepList({super.key, required this.pal, required this.steps});

  final DshPalette pal;
  final List<PluginStep> steps;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (final PluginStep step in steps)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: <Widget>[
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: switch (step.status) {
                      PluginStepStatus.done => DshColors.success,
                      PluginStepStatus.active => pal.businessPrimary,
                      PluginStepStatus.failed => DshColors.error,
                      PluginStepStatus.pending => pal.labelCaption,
                    },
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    step.label,
                    style: TextStyle(
                      fontSize: 14,
                      height: 22 / 14,
                      color: switch (step.status) {
                        PluginStepStatus.pending => pal.labelTertiary,
                        PluginStepStatus.failed => DshColors.error,
                        _ => pal.labelPrimary,
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
