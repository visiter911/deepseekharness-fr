# dsh-core-cpp — 原生 DSH 内核（C++20）

## 目标

用 C++ 重写 DSH 内核，**外部接口与原版逐字节一致**，这样：

- 现有 Flutter 客户端（`dsh-flutter`）不改一行 UI 就能连上；
- 原版 Web UI 也能直接连；
- 插件面（`@Remote` 端点、`$events` 瀑布、`/api/remote.mux` 流）全部保留原形状。

不追求重写原版的全部 257 个 `@Remote` 方法，只实现「跑通一次完整对话 + 工作区 + 问答/审批 + 轨迹」所需的子集，
其余端点返回结构化的 `gateway/unsupported` 错误，而不是静默失败。

## 为什么是 C++

| 维度 | Node 内核（原版） | C++ 内核（本项目） |
|---|---|---|
| 运行时 | 需要 Node 24（88 MB 单 exe，或 nodejs-mobile 113 MB `.so`） | 无解释器 |
| 启动 | V8 冷启动 + 模块加载 | 直接 mmap |
| 内存 | V8 堆 + 双份字符串 | 单一 arena + 零拷贝视图 |
| 体积 | 584 MB（含 libreoffice/sharp/koffi 等平台包） | 目标 < 15 MB |
| 跨端 | Windows/Linux/macOS/Android 各编一份 Node | 一份 C++ 全平台 |

## 目录

```
dsh-core-cpp/
  include/dsh/core/     公开头文件（只有 C ABI + 少数 C++ 接口对外）
  src/foundation/       Status/Result、JSON、SHA-256、Base64、时间、日志
  src/wire/             HTTP/1.1 + WebSocket + Typert 端点分发
  src/session/          会话存储（JSONL）、事件模型、投影
  src/llm/              OpenAI-compatible / Anthropic 客户端
  src/loop/             Agent 循环（turn/step、工具调用、assistant-stream）
  src/tools/            pwsh、fs、glob、grep、todo
  src/workspace/        工作区实体
  src/questions/        问答与审批（瀑布事件）
  src/ffi/              Dart FFI / JNI 导出层
  tests/                协议一致性测试（重放同一 wire）
  docs/                 本文件与 wire 契约
```

## 铁律

1. **协议优先**：任何内部设计都不得改变对外 wire 形状。改动必须先改 `docs/WIRE-CONTRACT.md` 并说明影响。
2. **不碰原仓库**：`%REPO_ROOT%\deepseek-harness` 只读，禁止写入。
3. **不碰 Flutter 的 UI**：`dsh-flutter/lib/ui/**` 由另一人负责，内核侧只提供数据。
4. **每个模块必须有测试**，且 `ctest` 在 Windows(MSVC) 与 Android(NDK) 两端都能过。
5. **零 Node 依赖**：不使用 nodejs-mobile、不链接 libnode。

