// SPDX-License-Identifier: MIT
// src/session/include/dsh/session/projections.h —— 会话投影单元（原版 ProjectionDefinition 的内核侧等价物）。
//
// 原版机制（dsh-session-projection/src/index.ts:83-138）：每个投影单元是一个
// {key, stateVersion, init, apply, wire:{viewSchema, view}} 的纯折叠器；宿主按事件
// 顺序 apply，把 wire.view(state) 的结果塞进 snapshot 的 projections.values。
//
// 本文件只实现**内核真正需要的那几个单元**，字段名与 wire 形状逐字照原版：
//   * contextPressure  —— token-meter/src/usage-projection.ts:167-213（stateVersion 5）
//   * contextBreakdown —— token-meter/src/breakdown-projection.ts:144-184（stateVersion 6）
//   * sessionStats     —— session-stats/src/projection.ts:107-207（stateVersion 1）
//   * tokenUsage       —— token-meter/src/usage-projection.ts:111-144（stateVersion 2）
//   * turnOutline      —— session-turn-outline/src/projection.ts（stateVersion 2，
//                         **summary:false**：只进 session/follow 的 baseline/增量，
//                         不进 session/list 的摘要键集）
//
// 为什么不全量照搬原版机制（注册表 + 动态注册）：本内核的投影集合是编译期固定的，
// 没有插件注册投影的需求；做静态类的直接成员比引入运行期注册表更简单，也更不容易漂。
#pragma once

#include <cstdint>

#include "dsh/core/json.h"
#include "dsh/session/header.h"

namespace dsh {

/// 四个投影折叠器的聚合体。
///
/// 生命周期：随 EventFolder 走（每条事件 Apply 一次）。reset() 用于换会话。
class SessionProjections final {
 public:
  SessionProjections() = default;

  /// 折叠一条事件。未知类型忽略（原版 apply 的 default 分支）。
  ///
  /// 为什么拆成三个参数而不是收一个完整的 Json 事件：调用方（EventFolder::Apply）
  /// 手上已经有 type/time/data 三件，而 data 可能是很大的对象（assistant/message
  /// 内嵌整个 stream 数组）。若在这里收 Json，调用方就得先把它组装成一个新
  /// Json —— 那是**一次深拷贝**，而 EventFolder::Apply 在「载入会话 / 每个新事件」
  /// 两条热路径上被调用，session/list 还会按会话 × 事件遍历，深拷贝会被放大到
  /// 秒级（实测：组装 envelope 后 session/list 卡死 >20s，拆参数后 74ms）。
  /// @param type 事件类型
  /// @param time 事件时刻（epoch ms）
  /// @param data 事件载荷（只读；不持有、不拷贝）
  /// @param seq  该事件的 seq；**只有 turnOutline 用**（turn/start 的 seq 是客户端
  ///             往回分页到整轮的锚点）。0 = 未知（不写该 turn 的 seq 锚点）。
  void Apply(const std::string& type, std::int64_t time, const Json& data,
             std::int64_t seq = 0);

  /// @returns {contextPressure?, contextBreakdown?, sessionStats?, tokenUsage?}
  ///
  /// 缺某个单元时**不写该键**（原版 wire schema 对 undocumented 键是 optional；
  /// 值与「键不存在」在客户端是两种语义，见 context-meter 的 `if (context === null) return null`）。
  ///
  /// **turnOutline 不在这里**：它是 summary:false 的单元（原版
  /// session-turn-outline/src/projection.ts 的 wire.summary），只走 session/follow 的
  /// baseline + 增量通道；混进摘要键集就等于改口径（见 events.cc summary() 的注释）。
  /// 读它请用 TurnOutline()。
  Json Values() const;

  /// turnOutline 的 wire 视图（原版 wire.view = state.turns）。
  ///
  /// 形状：`[{turn, seq, prompt, response}]`，按 turn 严格递增；prompt ≤ 50 字符、
  /// response ≤ 120 字符（超限以 '…' 收尾）。空数组表示「还没有任何 turn」（不是缺席）。
  Json TurnOutline() const;

  /// 与上一次 TurnOutline() 相比是否**变化**（增量推送的判据）。
  ///
  /// 原版靠「apply 返回同一个 state 引用」让 change feed 保持安静；本内核没有引用
  /// 语义，用这个版本号等价（draft-only 的 assistant/message 不会提升它）。
  std::int64_t TurnOutlineVersion() const { return turn_outline_version_; }

  /// 清空全部折叠状态（换会话用）。
  void Reset();

 private:
  // ---- contextPressure（原版 usage-projection.ts:167-213）----
  struct Pressure {
    int64_t context_window = 0;    // 0 = 未设（原版 optional）
    int64_t pressure_tokens = 0;   // prompt 侧（input + cacheRead + cacheWrite）
  } pressure_;

  // ---- contextBreakdown（原版 breakdown-projection.ts:144-184）----
  struct Breakdown {
    int64_t system_tokens = 0;
    int64_t tools_tokens = 0;
    int64_t message_tokens = 0;
  } breakdown_;

  // ---- sessionStats（原版 session-stats/src/projection.ts:107-207）----
  struct Stats {
    int64_t turns = 0;
    int64_t steps = 0;
    int64_t llm_ms = 0;
    int64_t tool_ms = 0;
    int64_t ttft_ms = 0;
    int64_t ttft_steps = 0;
    int64_t decode_ms = 0;
    int64_t decode_tokens = 0;
    int64_t last_turn = -1;        // -1 = 尚无
  } stats_;

  // ---- tokenUsage（原版 usage-projection.ts:111-144）----
  struct Usage {
    int64_t uncached_input = 0;
    int64_t output = 0;
    int64_t cache_read = 0;
    int64_t cache_write = 0;
  } usage_;

  // ---- turnOutline（原版 session-turn-outline/src/projection.ts）----
  /// 一条已开始 turn 的大纲事实（原版 TurnOutlineEntry）。
  struct OutlineEntry {
    std::int64_t turn = 0;      ///< turn/start 载荷里的 turn 号
    std::int64_t seq = 0;       ///< 该 turn/start 的 seq（分页锚点）
    std::string prompt;         ///< 首条人类输入的预览（≤50），空 = 还没有
    std::string response;       ///< 该轮最终回答的预览（≤120），空 = 还没有
  };
  std::vector<OutlineEntry> outline_turns_;
  /// 打开中那一轮的「最新带文本 assistant 消息」预览；turn/end 时提交到 response。
  /// 原版把它留在 state.draft 里、**不**投影到 wire —— 所以 draft 变化不算变化。
  std::string outline_draft_;
  /// wire 视图（= outline_turns_）的版本号：只在 turns 真正变化时 +1。
  std::int64_t turn_outline_version_ = 0;

  // sessionStats 的打开中 step 边界（原版 openStep）。
  struct OpenStep {
    bool valid = false;
    int64_t turn = 0;
    int64_t step = 0;
    int64_t start_time = 0;
    int64_t first_token_time = -1;  // -1 = 尚无
  } open_step_;
};

}  // namespace dsh