# DeepSeek Harness 安卓移植（DSH Android Port）

把 **DeepSeek Harness 桌面版**搬到安卓上。工程分四部分：

| 目录 | 内容 | 语言 |
|---|---|---|
| `dsh-core-cpp/` | 内核：HTTP/WS 服务、会话事件溯源、LLM 适配（OpenAI / Anthropic）、工具面、QuickJS 插件宿主 | C++20 |
| `dsh-flutter/` | 客户端 UI：聊天、轨迹、设置、插件渲染 | Dart / Flutter |
| `lan-bridge/` | 把手机内核与电脑侧 DSH 对接的局域网桥 | Node ESM |
| `plugins-download-page/` | 下载页插件 | Node ESM |

设计目标是**线协议兼容**：手机内核与桌面客户端说同一套 RPC 与事件语义，
所以桌面版的插件（`ctx.slots` / `ctx.systemPrompt` / `ctx.webServer` 等）能原样跑在手机上。

## 当前状态

内核与客户端都已能在安卓真机跑通完整对话：模型配置、多轮工具调用、流式输出、取消、
审批、问答、目标（goal）、定时任务、后台作业、上下文压缩、插件安装与热重载、
8 种原生工具（read / write / edit / glob / grep / pwsh / web_search / web_fetch）。

**已知未完成的宿主能力**（缺数据源，UI 侧按原版「没有数据就不画」处理）：

- 会话投影推送通道（`session/follow` 快照不带 `projections`）
- inbox / 消息队列（QueueDock 的非空分支不可达）
- 技能（`skills/list` 端点与 `skill` 工具）
- 账号体系与通知
- agent-team 任务板、action-cards 提案
- `/export`（ZIP / Markdown 导出，命令已登记但执行分支未实现）

## 构建

见各子目录 README。工具链需求：

- Android SDK + NDK 27.2.12479018，CMake 3.22.1
- Flutter（`flutter` 不在 PATH，构建脚本用绝对路径）
- Windows 上内核探针用 MSVC `cl`

测试脚本用到的环境变量：

- `DSH_INSTALL_DIR` —— 桌面版 DSH 安装目录（缺省按平台常见位置推导）
- `DSH_REPO_DIR` —— 本仓库根目录

## 许可

MIT。详见 `LICENSE` 与 `NOTICE`。

本项目是**第三方移植**，与 DeepSeek 官方无隶属或背书关系。
大量协议语义与版式数值源自原版 DSH 的 MIT 许可源码。
