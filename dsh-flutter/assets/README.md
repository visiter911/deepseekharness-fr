# assets/css 与 assets/plugin —— 插件宿主视图的输入

这些文件**不是手写的样式**，全部来自原版产物，可重新生成：

| 文件 | 来源 | 生成方式 |
|---|---|---|
| `plugin/ui_goal_tree.json` | ui-goal 插件在 QuickJS 里的真实渲染结果 | `adb pull /data/local/tmp/plugin_tree.json` |
| `plugin/ui_goal_styles.json` | 插件 bundle 的 `meta().stylesheets`（两个 .module.css 原文） | 同上，`.styles.json` |
| `css/GoalBar.module.css` | 上表拆出来的 `src/client/GoalBar.module.css` | 逐条落盘，类名哈希（`wAZXaW_*`）与原版一致 |
| `css/GoalCommandInputView.module.css` | 同上 | 同上 |
| `css/ui_primitives.css` | `ui-primitives` 的 InlineEditor / Tooltip 样式（从 shim 的 data.js 导出） | `node -e` 导出 `cssSheets` |
| `css/goal_tokens.css` | `ui-theme/src/styles/{base,design-platform,gradient-shadow-text}.css` 的令牌 | 手工摘录（只取 GoalBar 用到的），值逐条照抄 |
| `plugin/icons.json` | `ui-primitives/src/icons/artwork.ts` | `node tools/gen_icon_assets.cjs` |

重新生成完整链路：

```powershell
# 1) 内核 + 探针
cmake --build %REPO_ROOT%\dsh-core-cpp\build-android-x64
& %REPO_ROOT%\dsh-core-cpp\tools\build_e2e_goal_probe.ps1
# 2) 推模拟器跑（产出宿主树 + 样式表）
adb push build-android-x64/e2e_goal_probe /data/local/tmp/
adb shell /data/local/tmp/e2e_goal_probe /data/local/tmp/ui-goal.client.js /data/local/tmp/plugin_tree.json
# 3) 拉回 Flutter 资源目录
adb pull /data/local/tmp/plugin_tree.json        dsh-flutter/assets/plugin/ui_goal_tree.json
adb pull /data/local/tmp/plugin_tree.json.styles.json dsh-flutter/assets/plugin/ui_goal_styles.json
```
