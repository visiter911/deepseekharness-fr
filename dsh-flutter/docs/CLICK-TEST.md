# 点击测试核对表（终版）

设备 `emulator-5554`（Android 16 API 36，320x640 @160dpi），内核为 App 内 C++。
截图目录 `proofs/`。

## 一、对话与消息

| # | 操作 | 结果 | 截图 |
|---|---|---|---|
| 1 | 启动 hero | 鱼 logo + 标题 + 预览版胶囊 + 工作区行 + 输入卡 | `final-01-hero` |
| 2 | 发消息 | 流式回复 | `_t2` / `c10-header` |
| 3 | Markdown | 代码块圆角 16 / 内边距 16 / 11·19、表格无网格线 | `c20-chat-tools` |
| 4 | 用户气泡 | min(content×0.702, 82%)、行高 22 | √ |
| 5 | 思考行 | 24px 折叠 + 展开 | `c20-chat-tools` |
| 6 | 工具行 | 图标 + 中文动词 + 参数摘要 | `c43-diff` |
| 7 | 点工具行 | 参数 / 结果 / 变更三块 | `c48-expanded` |
| 8 | diff 卡 | `+ Hello, world!` 绿色行 | `c48-expanded` |
| 9 | 变更卡 | `1 个文件 +1 −0` | `c49-changes` |
| 10 | 消息动作 | 复制 / 点赞 / 点踩 | `t14-feedback` |
| 11 | 模型失败 | 红色错误行含 errno | √ |
| 12 | 运行中停止 | 主按钮变实心方块 | `t09-stop` |

## 二、输入区

| # | 操作 | 结果 | 截图 |
|---|---|---|---|
| 13 | 点 `+` | 命令菜单 6 条 | `t11-commands` |
| 14 | 输入 `/` | 斜杠菜单 | √ |
| 15 | 输入 `@` | 引用菜单 | √ |
| 16 | 工作区胶囊 | 3 工作区 + 新建 + 全访问 | `t04-workspace` |
| 17 | preset 胶囊 | default / 快速 / 深度 | `t05-preset` |
| 18 | 权限 chip | 三档 | `t06-perm` |
| 19 | 模型 chip | 模型列表 + 输入模型 id | `t07-model` |

## 三、交互面板

| # | 操作 | 结果 | 截图 |
|---|---|---|---|
| 20 | 问答面板 | 分页 + 序号块 + 最小化 + 关闭 | `c63-q` |
| 21 | 选中选项 | 序号块反色 + 提交启用 | `_sel1` |
| 22 | 审批面板 | amber 告示条 + 36px 按钮 | `c80-approval` |
| 23 | 目标条 | 目标文本 + 暂停/清除 | `t13-goalcmd` |
| 24 | `/目标` 命令 | 真的设置目标 | `t13-goalcmd` |

## 四、会话抽屉

| # | 操作 | 结果 | 截图 |
|---|---|---|---|
| 25 | 点鱼 logo | 开抽屉 | `final-02-drawer` |
| 26 | 行结构 | 16×20 槽 + 14/20 标题 + 10/16 时间 + More | `final-02-drawer` |
| 27 | 点 More | 重命名/复制ID/分支/归档 | `c03-more` |
| 28 | 点重命名 | 对话框预填当前名 | `c04-rename` |
| 29 | 搜索图标 | 展开搜索框 | `c03-search` |

## 五、页面

| # | 页面 | 结果 | 截图 |
|---|---|---|---|
| 30 | 设置 | 横向 tab + 34 高输入框 | `final-04-settings` |
| 31 | 插件 | 13 卡片 + 48×48 图标框 | `final-03-plugins` |
| 32 | 自动化任务 | 4 chip 横排 + 搜索框 + 列表 | `c54-tasks` |
| 33 | 新建任务 | 创建成功 `uicheck` | `c55-created` |
| 34 | 轨迹 | 工具栏 + 时间轴 + 行列表 | `c90-traj` |
| 35 | 右栏-文件 | `hello.txt` 可见 | `c95-rightpanel` |
| 36 | 右栏-终端 | `$ uname a` → `Linux` | `c99-termout` |
| 37 | 右栏-计划 | 读 goals/get | `c95-rightpanel` |

## 六、内核端点（60 个）

| 组 | 端点 | 实测 |
|---|---|---|
| 会话 | list/create/messages/prompt/cancel | √ |
| 会话操作 | rename/archive/unarchive/search/fork | √ |
| 模型 | modelCatalog/selectModel | √ 热切换 |
| 工作区 | create/list | √ |
| 目录 | directoryPicker/list | √ |
| 事件 | $events/result | √ |
| 设置 | describe/update/replace/mutate | √ |
| 目标 | get/create/edit/pause/resume/clear | √ |
| 作业 | list/kill | √ 真杀进程 |
| 反馈 | list/put/delete | √ |
| 命令 | list/execute | √ |
| 插件 | inventory/list + setEnabled/reload/setMeta | √ |
| 日程 | deliveryLimits/create/list/catalog/view/edit | √ |
| shell | run/start/poll/kill | √ |
| **PTY** | **ptyOpen/ptyWrite/ptyRead/ptyResize/ptyClose** | **√ `cd` 持久** |
| 文件 | fs/readFile | √ 预览 |

## 七、工具（7 个）

| 工具 | 实测 |
|---|---|
| `read` | √ 展开显示文件内容 |
| `write` | √ `hello.py` 落盘 9 字节 |
| `glob` | √ 连续 5 次调用 |
| `grep` | √ 同路径 |
| `shell` | √ `uname -a` 返回 Android 内核版本 |
| `shell_background` | √ 后台跑 `sleep 30`，job/kill 真杀 |
| `ask_question` | √ 问答面板弹出并回传 |

## 八、右侧栏的六个 tab

| 原版 tab | 移植版 | 实现 | 证据 |
|---|---|---|---|
| `files` | √ | 列表 + 目录导航 + 预览（文本/Markdown/图片/PDF/二进制） | `nav1.png` `dr4-diff.png` |
| `browser` | √ | WebView + 地址栏 | `v181-browser.png` |
| `terminal` | √ | **PTY 交互式**（`cd` 持久） | `pty3.png` |
| `plan` | √ | goals/get | `v181-browser.png`（计划 tab） |
| `changes-review` | √ | 整页 diff | `dr4-diff.png` |
| `documentpreview` | √ | PDF（pdfx，懒加载逐页渲染） | 组件就位 |

## 九、主题

像素采样验证（`GetPixel(160,300)`）：

| 页面 | 亮色 | 深色 |
|---|---|---|
| Hero | RGB(255,255,255) | RGB(21,21,23) |
| 抽屉 | — | RGB(21,21,23) |
| 插件 | — | RGB(21,21,23) |
| 任务 | RGB(243,244,245) | RGB(21,21,23) |
| 轨迹 | — | RGB(21,21,23) |
| 右栏 | — | RGB(21,21,23) |

`nb950 = 0xFF151517` = RGB(21,21,23)，与原版 `design-platform.css` 的 `bg-base` 暗色值一致。
外观设置在重启后保持（启动时读 `settings/describe` 应用）。

## 十、已知不等价

| 项 | 原因 |
|---|---|
| 子 Agent / 技能 / 团队 | 原版无数据时也是 `return null`，两边都不渲染；要真做需内核多 agent 运行时 |
| 插件动态加载 | 内核是静态能力表 + 端点门禁，不是运行时 dlopen |
| 作业是同步记录（`shell`）或真异步（`shell_background`） | 两条路径都在，语义不同 |

## 十一、新增依赖

| 包 | 用途 |
|---|---|
| `xterm 4.0.0` | 终端 ANSI 渲染 |
| `webview_flutter 4.14.1` | 浏览器 tab |
| `pdfx` | PDF 逐页渲染 |

## 十二、规模

| 项 | 数量 |
|---|---|
| Flutter 文件 | 53 |
| Flutter 代码 | ~18000 行 |
| 内核端点 | 60 |
| 内核工具 | 7 |
| `flutter analyze` | 0 issue |
