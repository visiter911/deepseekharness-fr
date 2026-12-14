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
  void Apply(const std::string& type, std::int64_t time, const Json& data);

  /// @returns {contextPressure?, contextBreakdown?, sessionStats?, tokenUsage?}
  ///
  /// 缺某个单元时**不写该键**（原版 wire schema 对 undocumented 键是 optional；
  /// 值与「键不存在」在客户端是两种语义，见 context-meter 的 `if (context === null) return null`）。
  Json Values() const;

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