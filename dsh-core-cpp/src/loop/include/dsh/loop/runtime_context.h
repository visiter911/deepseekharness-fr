// SPDX-License-Identifier: Apache-2.0
// src/loop/include/dsh/loop/runtime_context.h —— 运行时上下文快照（<system-reminder>）。
//
// 本文件逐字对照原版 @deepseek-ai/dsh-agent-loop/src/runtime-context.ts:124-181
// 的 RuntimeContextProjection。原版的三件事在这里**各归各位**：
//   1) 注入什么内容：sections（具名贡献）的 text 用空行拼接，外层套
//      <system-reminder>…</system-reminder>，见 runtime-context.ts:171-175；
//   2) 何时提交：内容不变**不提交**（:165-167 的 deepEqualJson 短路），
//      sections 为空且曾有过快照时提交 CLEARED 文本（:21、:173-174）；
//   3) 首帧与替换帧的措辞不同（:168-170），让模型知道「上一份已作废」。
//
// 本模块**不提交**任何东西：Project/ProjectMessage 只产出候选消息，也不推进
// 内部状态。调用方拿到候选后自己 session.append('user/message', …,
// {surfaceOp:'append'})，事件真的落地以后才调 Commit() 推进状态 —— 与原版
// 「提案不改变已提交状态」（runtime-context.ts:157-163 的 doc 注释）一致。
//
// 原版注入位置：agent.ts:469-483，在 system/message 提交之后、发请求之前，
// 且只在首个 attempt（firstAttempt）消费 decision.messages；本内核没有重试
// 循环，每个 step 一次调用，等价位置见 agent_loop.cc 的接线补丁。
#pragma once

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

#include "dsh/core/json.h"

namespace dsh {

/// 一份具名运行时上下文贡献（原版 dsh-llm/src/message.ts:69-75 的
/// ContextSnapshotSection：{name, text}，name 是贡献方子系统名）。
struct RuntimeContextSection {
  std::string name;
  std::string text;

  friend bool operator==(const RuntimeContextSection&, const RuntimeContextSection&) = default;
};

/// 空快照的固定文本（原版 runtime-context.ts:21 的 CLEARED，逐字节相同）。
extern const char kRuntimeContextCleared[];

/// 把正文里的 `</system-reminder...>` 转义成 `<\/system-reminder...>`（插入一个反斜杠）。
///
/// 原版 runtime-context.ts:172：
///   .replace(/<\/system-reminder\s*>/gi, tag => tag.slice(1) 前加一个反斜杠)
/// 大小写不敏感；\s* 在 JS 里含 Unicode 空白，本实现只认 ASCII 空白（差异已登记）。
/// @param text 贡献方给的原始文本。
/// @returns 转义后的文本；没有可转义的片段时原样返回。
std::string EscapeRuntimeContextClosers(const std::string& text);

/// 渲染一段「当前工作目录」贡献。
///
/// 原版 dsh-working-directory/src/index.ts:197-199：
///   `Current working directory: ${JSON.stringify(this.get(session))}.`
///
/// **rc2 起它不再进运行时上下文快照**：原版把它挪进 system prompt 的 required
/// context 条目（packages/context/working-directory-context/src/index.ts:18,35-40
/// 的 `working-directory:current` + order 100），运行时快照只剩 sandbox/approval
/// 两段（见 BuildRuntimeContextSections）。本函数保留给 system prompt 那一路用。
/// @param cwd 会话的绝对工作目录（本内核取 SessionRuntime::cwd）。
std::string RenderWorkingDirectorySection(const std::string& cwd);

/// 渲染一段「文件沙箱策略」贡献。
///
/// 原版 dsh-sandbox-policy/src/index.ts:60-80 的 renderPolicyContext()，三种模式
/// 的句子逐字相同（这也是本内核 permission.mode 的三个取值）。
/// @param mode read-only / workspace-write / danger-full-access；其余取值返回空串
///        （原版走不可达分支抛错，这里选择「不声明」而不是自创一句话）。
/// @param workspace_root workspace-write 的边界；空串按 cwd 处理由调用方决定。
/// @param additional_writable_roots 额外可写目录；nullptr 表示没有（本内核暂无来源）。
/// @returns 模型可见文本；未知模式为空串。
std::string RenderSandboxPolicySection(const std::string& mode,
                                       const std::string& workspace_root,
                                       const std::vector<std::string>* additional_writable_roots);

/// 渲染一段「审批策略」贡献。
///
/// 原版 dsh-user-approval/src/index.ts:73-76 的两句原文。本内核没有 per-session
/// 审批策略字段（grep 全仓只有命令级 waterfall），所以**默认不接线**：
/// RuntimeContextFacts::approval_policy 留空即不产出这一段。
/// @param policy "ask" | "never"；其余取值返回空串。
std::string RenderApprovalPolicySection(const std::string& policy);

/// 生成运行时上下文所需的本内核事实（全部来自既有会话字段/设置，不新造状态）。
struct RuntimeContextFacts {
  /// 会话工作目录（SessionRuntime::cwd）。
  std::string cwd;
  /// 文件沙箱/权限模式；取自设置 `permission.mode`，空串表示不声明。
  std::string sandbox_mode;
  /// workspace-write 的边界；空串时用 cwd（原版 sessionWorkspaceRoot 就是会话 cwd）。
  std::string sandbox_workspace_root;
  /// 额外可写目录；本内核没有对应设置，保持 nullptr。
  const std::vector<std::string>* additional_writable_roots = nullptr;
  /// 审批策略；本内核没有会话级字段，保持空串（见 RenderApprovalPolicySection）。
  std::string approval_policy;
};

/// 按原版 rc2 CONTEXT_ORDERS（packages/core/system-prompt/src/index.ts:234-243）
/// 的顺序渲染运行时快照贡献，返回 [{name, order, text}]，已按 (order, name) 升序、
/// 已丢掉空文本。
///
/// rc2 起顺序里**不再有** working-directory:current：工作目录改由
/// `packages/context/working-directory-context/src/index.ts:18,41-47` 以 required
/// context 条目 `Current working directory: "<path>".` 直接进 system prompt
/// （order 仍是 WORKING_DIRECTORY=100）。运行时快照只剩：
/// sandbox:policy(110) -> approval:policy(115)。
/// 之所以返回 JSON 而不是 RuntimeContextSection：交给 AgentLoop 的
/// LoopCallbacks 只需要一个 std::function<std::vector<Json>()>，接线补丁最小。
std::vector<Json> BuildRuntimeContextSections(const RuntimeContextFacts& facts);

/// 把 [{name, order?, text}] 解析成按 (order, name) 升序的 section 列表。
///
/// 等价于原版 assemble() 里 `contexts.sort((a,b)=>a.order-b.order)` 之后
/// renderContextSections()（dsh-system-prompt/src/index.ts:337-344）的过滤：
/// 只保留 text 非空的贡献，name 为空或非对象的条目丢弃。
/// @param items 回调返回的原始条目。
/// @param out 成功时写入有序 section 列表。
/// @returns 永远成功；保留返回值是为了让调用链形状与其它 Build* 一致。
bool ParseRuntimeContextSections(const std::vector<Json>& items,
                                 std::vector<RuntimeContextSection>* out);

/// 运行时上下文快照的增量投影（原版 runtime-context.ts:125-181）。
///
/// 生命周期：原版一个 Agent 一个实例（agent.ts:129、153），本内核 AgentLoop 是
/// **每轮新建**的，所以每轮由引擎用 RestoreFromEvents() 从会话日志重建状态 ——
/// 这与原版构造函数「先按会话历史恢复一次」(:134-143) 是同一件事，日志本来就是
/// 唯一真源（notes/DSH-B.md:89-91）。
class RuntimeContextProjection final {
 public:
  RuntimeContextProjection() = default;
  RuntimeContextProjection(const RuntimeContextProjection&) = delete;
  RuntimeContextProjection& operator=(const RuntimeContextProjection&) = delete;

  /// 按会话事件恢复投影状态（原版构造函数 :134-143）。
  ///
  /// 规则逐条对应原版：
  ///   * 只认 user/message 且 source.kind === 'runtime-context'（:136-137）；
  ///   * 从最新往旧扫，命中第一条**仍在 surface 上**的就停（:139-142）；
  ///   * 被 replace 遮蔽过的节点不算「仍在 surface」（:139 的 surface.has）；
  ///   * 扫到过 owned 事件但全被遮蔽 -> retained = null（:138 的 retained ??= null）。
  /// @param events 会话日志（按 seq 升序；引擎 store_->ReadAll 的输出）。
  void RestoreFromEvents(const std::vector<Json>& events);

  /// 判断这一次是否需要提交新快照（原版 :164-180 的 project()）。
  ///
  /// 与 project() 的差别只有一处：原版顺带 createUserMessage，这里把
  /// 「要不要发」与「发什么」拆开，避免在只想知道是否变化时白构造一条消息。
  /// @param sections 本次渲染出的贡献（顺序即拼接顺序）。
  /// @returns true 表示需要提交；false 表示内容与已提交的一致，一个字节都不写。
  bool NeedsCommit(const std::vector<RuntimeContextSection>& sections) const;

  /// 生成候选 user/message（不推进状态）。
  ///
  /// 形状对齐原版 :176-179 的 createUserMessage({content:[{type:'text',text}],
  /// source:{kind:'runtime-context', form:'snapshot', sections}})，外加本内核
  /// 用户消息都带的 id（原版是随机 uuid，见 createMessage dsh-llm/src/message.ts:221-228）。
  /// @param sections 本次渲染出的贡献。
  /// @param message_id 写进 message.id 的会话内唯一 id（本内核用 runtime-context-<turn>）。
  /// @param out 成功时写入消息对象（data 本体，不是 {message:…} 包一层）。
  /// @returns true 表示 out 有效（= NeedsCommit 为真）。
  bool ProjectMessage(const std::vector<RuntimeContextSection>& sections,
                      const std::string& message_id, Json* out) const;

  /// 事件真的落地后推进状态（对应原版 :145-154 的 session/event 监听器）。
  /// @param sections 刚落盘那条快照的贡献。
  void Commit(const std::vector<RuntimeContextSection>& sections);

  /// 是否出现过任何一份快照（区分「首帧」与「替换帧」的措辞）。
  bool has_snapshot() const noexcept { return retained_exists_; }

  /// 已提交快照的具名贡献；nullopt = 该快照没有结构化 sections（旧日志/非 snapshot 形态）。
  const std::optional<std::vector<RuntimeContextSection>>& retained() const noexcept {
    return retained_sections_;
  }

  /// 当前保留节点在会话日志里的 seq（原版 retained.seq，runtime-context.ts:127）；
  /// 从没有过快照时为 -1。
  std::int64_t admitted_seq() const noexcept { return admitted_seq_; }

  /// 丢掉全部状态（新会话/分叉后重建时用）。
  void Reset();

 private:
  /// 原版 retained 的三态：undefined（从没有过）/ null（有过但已被遮蔽或替换）/
  /// {seq, sections}。这里用 retained_exists_ + retained_sections_ 表达三态中的
  /// 「是否提交过」与「sections 是否已知」两件事，project() 只读这两件事。
  bool retained_exists_ = false;
  std::optional<std::vector<RuntimeContextSection>> retained_sections_;
  /// 当前保留节点的 seq（surface 上的那份）；-1 表示没有。
  std::int64_t admitted_seq_ = -1;
};

}  // namespace dsh
