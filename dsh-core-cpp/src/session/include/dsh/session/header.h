// SPDX-License-Identifier: Apache-2.0
// src/session/include/dsh/session/header.h —— 会话头（JSONL 首行的 `type:'session'` 行）。
//
// 原版依据（全部实读，行号对应本机
// %USERPROFILE%\<DSH_INSTALL>\resources\app\dsh\node_modules\@deepseek-ai）：
//   * 字段全集与语义：dsh-session/src/types.ts:95-136 的 `SessionHeader`
//       version(:100) / id(:102) / createdAt(:104) / cwd(:106)
//       parentSession(:107-112) / isSeeded(:113-117) / origin(:118-122)
//       delegationDepth(:123-128) / agentPreset(:129-135)
//   * 版本常量：同文件 :90 `SESSION_FORMAT_VERSION = 4`
//   * 落盘形状：dsh-session-persistence-jsonl/src/format.ts:83-98 `HeaderLine`
//       required 键 :96，optional 键 :97
//   * 键序与「可选字段缺省即省略」：dsh-session-format-v1-to-v2/src/codec.ts:164-175
//       （v4 只是在同一形状上把 version 换成 4：dsh-session-format-v3-to-v4/src/codec.ts:42-45）
//   * 严格校验（读侧对照物）：dsh-session-persistence-jsonl/src/format.ts:159-186 `isHeaderLine`
//
// 为什么要单独一个头文件：store（读写日志）与 events（折叠/摘要）都要用这个结构；
// 放在 store.h 里会让 events 反向依赖存储层，放在 events.h 里则相反。单独一层最干净。
#pragma once

#include <cstdint>
#include <string>

#include "dsh/core/json.h"

namespace dsh {

/// 会话格式版本。原版 dsh-session/src/types.ts:90。
///
/// 本内核只有一种落盘形态（没有 v0→v4 迁移链），写死 4 是为了让手机上写出的日志
/// 与桌面端 v4 reader 的 header 校验逐字段对得上。将来若要演进，必须先有迁移器，
/// 否则「换个版本号」等于把用户的旧日志判成损坏。
inline constexpr std::int64_t kSessionFormatVersion = 4;

/// 一条会话的不可变元数据，落盘为 JSONL 日志的**首行**（不是事件、不占 seq）。
///
/// 可选字段用空串表示「省略」而不是 std::optional：原版 header 的可选字段只有
/// 「键不存在」一种形态（types.ts:106/112/122/135 全是 `?: string`，从不写 null），
/// 空串是最省的「未设置」哨兵，序列化时直接省略该键。
struct SessionHeader {
  /// 格式版本（原版 types.ts:100）。本内核恒为 kSessionFormatVersion。
  std::int64_t version = kSessionFormatVersion;
  /// 会话 id（原版 :102）。
  std::string id;
  /// 创建时间：Unix epoch 毫秒，非负 safe-int（原版 :104）。
  std::int64_t created_at = 0;
  /// 绝对工作目录（原版 :106）；空串 = 省略该键。
  std::string cwd;
  /// 直接创建者的 SessionId（原版 :107-112）；空串 = 省略。
  ///
  /// 原版注释明写：普通 fork 也省略这个字段，历史普通 fork 可能残留来源 id，
  /// 所以**不能靠它判 subagent** —— 判据是 origin（types.ts:107-112 原文）。
  std::string parent_session;
  /// 是否含 fork 继承的事件前缀（原版 :113-117）。精确前缀长度不在 header 里，
  /// 而在最后一条带标记的 session/end-seed 事件上（format.ts:79-82）。
  bool is_seeded = false;
  /// 由另一会话产生的会话分类，取值只能是 "subagent" / "side" / "rewind"
  /// （原版 rc2 types.ts:131-139 的 SessionOrigin；读侧校验见 validation.ts:46-48）。
  ///   * subagent —— 子智能体子级（0.2.2 时代只有这一种）；
  ///   * side     —— 从另一会话分出的侧会话（不进侧栏列表，list.ts:181-183）；
  ///   * rewind   —— 撤回消息后顶替源会话的子级（在侧栏按普通会话列出）。
  /// 空串 = 省略（普通会话）。
  std::string origin;
  /// 委派深度：顶层 0，子级 = 父 depth + 1（原版 :123-128）。
  ///
  /// 必须持久化：原版 dsh-subagent/src/depth.ts:20-23 的注释原话是「运行期 depth
  /// 在重启/恢复后会归零，导致恢复的子级被当顶层，递归预算每次重启重置」。
  std::int64_t delegation_depth = 0;
  /// 组装该会话 agent 的 preset id（原版 :129-135）；空串 = 省略。
  std::string agent_preset;
};

/// 序列化一条 header 为 JSON 对象。
///
/// 键序逐字照 codec.ts:164-175：type / version / id / createdAt / cwd? /
/// parentSession? / isSeeded / origin? / delegationDepth / agentPreset?。
/// 可选字段（cwd/parentSession/origin/agentPreset）为空串时**整个键不写**，
/// 与原版 `...(x === undefined ? {} : {x})` 的展开语义一致。
Json SessionHeaderToJson(const SessionHeader& header);

/// 判断一个已解析的 JSON 值「看起来像不像一条 header 行」。
///
/// 用途只有一个：读日志时区分「首行是 header」与「首行是事件」。**不能**用
/// SessionHeaderFromJson 代替 —— 那要求全部 required 键齐全，一条损坏的 header
/// 会被误判成事件，然后带着 type:"session" 流进折叠器（seq 缺失、按 0 处理），
/// 把第一条真实事件的 seq 顶掉。这里只做**低风险**的形态判定：是对象，且
/// type === "session" 且带 version。原版靠「首行必是 header、否则整份日志 corrupt」
/// 来保证（format.ts:349-378），本内核不能拒旧日志，所以改成「像 header 就按
/// header 处理，不像就当事件行读」。
bool LooksLikeSessionHeader(const Json& value);

/// 校验并解析一条 header 行（形状校验照 format.ts:159-186 的 isHeaderLine）。
///
/// required 键必须齐全；type 必须等于 "session"；createdAt / delegationDepth 必须是
/// 非负整数；isSeeded 必须是 bool；origin 存在时必须是 "subagent" / "side" /
/// "rewind" 之一（rc2 validation.ts:46-48）。
///
/// **读侧有意放宽的两处**（写清楚，免得后来人以为是漏了）：
///   1. 不校验 cwd 是否绝对路径。原版 format.ts:175-177 用 isAbsolute 强校验；本内核
///      EngineConfig.cwd 允许相对路径（engine.cc:389 才转绝对），严格校验会让本内核
///      自己在测试/探针环境写出的日志读不回来。
///   2. 不拒绝未知键。原版 format.ts:163 的 `Object.keys.every(HEADER_KEYS.has)`
///      会拒绝任何多余键；但本内核没有迁移链，多加一个字段就把整份日志判成损坏 =
///      用户的会话从列表里直接消失（task-57 的教训：读侧过严 = 用户历史消失）。
///      未知键在解析时丢弃，不影响事件读取。
/// @returns 形状合法时返回 true 并写入 *out；否则返回 false 且不改动 *out。
bool SessionHeaderFromJson(const Json& value, SessionHeader* out);

}  // namespace dsh
