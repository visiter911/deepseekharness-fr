// SPDX-License-Identifier: Apache-2.0
// src/session/include/dsh/session/events.h —— 会话事件与「事件流折叠成会话摘要」。
//
// 设计约束：
//   * 事件形状与 docs/WIRE-CONTRACT.md 第 4 节逐字一致，折叠结果直接喂给
//     session/list 的 items，不再做二次映射；
//   * 折叠是纯函数式的：未知事件类型必须被忽略而不是中断，因为插件会往日志里
//     写自定义类型，原版同样跳过；
//   * 不抛异常：坏 JSON 由 SessionEventFromJson 返回 false，由调用方按坏行丢弃。
#pragma once

#include <cstdint>
#include <string>

#include "dsh/core/json.h"
#include "dsh/session/goal_fold.h"
#include "dsh/session/header.h"
#include "dsh/session/inbox.h"
#include "dsh/session/projections.h"

namespace dsh {

/// 光标初值。事件 seq 从 0 起，所以「没有事件」必须小于任何合法 seq。
inline constexpr std::int64_t kNoEventCursor = -1;

/// 一条持久会话事件，对齐 wire 的
/// {"type","seq","time","surfaceOp?","sourceEventSeqs?","ignorable?","data"}。
struct SessionEvent {
  std::string type;
  std::int64_t seq = 0;
  std::int64_t time = 0;
  /// surface 标记：只在五种表面事件上存在；null（默认）＝无标记。
  ///
  /// 原版 SessionEvent.surfaceOp 是必填的联合类型 —— "append" 或
  /// {op:"replace",startSeq,endSeq}（dsh-session/src/types.ts:470-472；必填性
  /// 见 types.ts:525-528，持久化目录 dsh/docs/persistence-catalog.md:9391、
  /// 9328、8532、8360 均标 required）；isSurfaceEvent 正是靠
  /// "surfaceOp !== undefined" 判定（dsh-session/src/surface.ts:72-76）。
  ///
  /// 这里用 Json 原样承载两种形态而不是拆成多个 C++ 字段：本内核目前只产生
  /// "append"，替换形态由压缩/插件写入，读写两侧都必须无损透传。
  Json surface_op;
  /// 被本事件引用（遮蔽）的更早事件 seq 列表；只在非 assistant 表面事件上出现。
  ///
  /// 原版：SessionEvent.sourceEventSeqs?: SessionSeq[]（dsh-session/src/types.ts:478-486
  /// 的 SurfaceIntent；assistant/message 是 never，因为它把 provider stream 内嵌在
  /// data 里），语义校验在 surface.ts:329-365 的 assertSourceEventReferences
  /// （必须全部是更早的 seq、不得重复、replace 时必须覆盖全部被遮蔽节点）。
  ///
  /// 本内核目前**不产生**该字段（无 replace/compaction），但读写两侧必须无损透传，
  /// 否则 session/fork 与 session/import 搬到桌面端会丢信息（原版
  /// dsh-session-log-deepseek/src/index.ts:106 明确写盘）。
  /// 用 Json 原样承载数组，不在读日志阶段做语义校验（坏字段不该丢整行）。
  Json source_event_seqs;
  /// 未知事件类型是否可安全跳过（原版 SessionEvent.ignorable?: true）。
  ///
  /// 原版语义（dsh-session/src/types.ts:514-524）：**缺省 = required**，读到不认识
  /// 的 type 且没有这个标记，必须拒绝重建整个会话，而不是静默丢掉该事件。
  /// 本内核的折叠器与投影器目前一律忽略未知类型（见 events.cc 的兜底注释），
  /// 这里先只做无损透传，让「读进来再写回去」不丢这个标记（导出给桌面端时
  /// 它会决定对方是拒绝还是跳过）。
  bool ignorable = false;
  Json data;
};

/// 从 wire JSON 解析一条事件。
/// @param value 形如 {"type":...,"seq":...,"time":...,"surfaceOp"?...,
///        "sourceEventSeqs"?:...,"ignorable"?:true,"data":{...}} 的对象。
/// @param out 成功时写入；失败时不改动。
/// @returns type 缺失/非字符串，或输入不是对象时返回 false。
bool SessionEventFromJson(const Json& value, SessionEvent* out);

/// 序列化回 wire 形状，供 JSONL 落盘与对拍。
/// 可选字段只在存在时输出，键序与信封一致：
/// type/seq/time/surfaceOp?/sourceEventSeqs?/ignorable?/data。
Json SessionEventToJson(const SessionEvent& event);

/// 拆开一条 assistant/message 的 content。
/// 协议里 reasoning 与 text 是两个独立 content 块（WIRE-CONTRACT 4.1），
/// 只按 block.text 拼接会把思考混进正文，所以这里强制分成两路。
/// 同类块按出现顺序拼接；图片、工具调用等非文本块丢弃。
/// @param data 事件 data（含内层 message）或 message 本身，两者都接受。
/// @param reasoning 输出思考文本；可为 nullptr。
/// @param text 输出正文文本；可为 nullptr。
void SplitAssistantContent(const Json& data, std::string* reasoning, std::string* text);

/// 事件折叠器：把一条会话的事件流折成 session/list 需要的那几项状态。
///
/// 只保留列表投影需要的状态（标题 / 光标 / 运行态 / 空白态），
/// 消息正文不在此累积——正文属于会话日志，由事件流本身承载。
class EventFolder final {
 public:
  EventFolder() = default;

  /// @param sessionId 会话 id，原样进摘要。
  /// @param createdAt 会话头里的创建时间，作为 updatedAt 的下界（原版同语义）。
  explicit EventFolder(std::string sessionId, std::int64_t createdAt = 0);

  /// 挂上会话头：摘要要输出的 cwd / 血缘三项都从这里取。
  ///
  /// 为什么不直接读 SessionRuntime：本内核的 SessionRuntime（engine.h:178-200）在
  /// 另一个模块里，而 session/list 的 item 形状（原版
  /// dsh-api-session-controller/src/list.ts:372-382 `listFields`）属于会话层的事。
  /// 把 header 挂在折叠器上，summary() 就能一处产出完整 item，Engine 侧不必再拼一遍。
  ///
  /// 时序：必须在第一条事件 Apply 之前调用（Engine::LoadSessions 与 CreateSession 都
  /// 保证了这一点），否则 created_at 下界会用一个错的默认值算 updatedAt。
  void SetHeader(const SessionHeader& header);

  /// @returns 已挂上的会话头（没挂过时是默认值：version=4、depth=0、其余空）。
  const SessionHeader& header() const { return header_; }

  /// 该会话的日志里是否已经写过 header 行（仅供写入方做「只写一次」的短路）。
  ///
  /// 为什么把这个标志放在折叠器上：它是「本会话日志的落盘状态」，既不属于存储层
  /// （一个 SessionStore 服务整个 cwd 目录下的所有会话，它没有 per-session 状态），
  /// 也不适合塞进 Engine::SessionRuntime（装配层头文件由别的任务持有）。
  /// 语义很窄：只由 Engine 的落盘汇聚点读写，别的代码不要碰。
  bool header_persisted() const { return header_persisted_; }
  /// @see header_persisted
  void MarkHeaderPersisted() { header_persisted_ = true; }

  /// @returns 会话头里的 cwd；没挂 header 时为空串。
  const std::string& cwd() const { return header_.cwd; }

  /// 折叠一条事件。seq <= cursor() 视为重放/乱序旧事件，整条跳过。
  void Apply(const SessionEvent& event);

  /// @returns 最近一次 session/title 的标题；未出现过时为默认值。
  const std::string& title() const { return title_; }

  /// @returns 是否已经收到过 session/title（摘要据此决定是否暴露 title 键）。
  bool has_title() const { return has_title_; }

  /// @returns 已折叠的最大 seq；空流为 kNoEventCursor。
  std::int64_t cursor() const { return cursor_; }

  /// @returns 是否有 turn 正在跑（turn/start 置真，turn/end 置假）。
  bool running() const { return running_; }

  /// turnOutline 的 wire 视图（原版 session-turn-outline 的 wire.view）。
  ///
  /// **summary:false 的投影**：不进 session/list 的摘要键集，只走 session/follow 的
  /// baseline 与增量通道（engine.cc 的 baseline 与这里的版本号一起用）。
  Json TurnOutline() const { return projections_.TurnOutline(); }

  /// turnOutline 的版本号：只在 turns 真正变化时递增（draft-only 变化不算）。
  std::int64_t TurnOutlineVersion() const { return projections_.TurnOutlineVersion(); }

  /// inbox 折叠状态（0.4 rc.1 agent/inbox/spliced 等事件）：两个待发队列 + claim 账本。
  /// 原版 inbox 投影的 state；wire 只暴露 queues（见 Inbox()）。
  const InboxState& inbox() const { return inbox_; }

  /// inbox 的 wire 视图（原版 wire.view = queues）：{"next-turn":[...],"next-step":[...]}。
  /// **summary:false** 的投影：不进 session/list 的摘要键集，只走 session/follow 的 baseline。
  Json Inbox() const { return InboxWireView(inbox_); }

  /// @returns 会话是否仍未开始对话（首个 turn/start 或消息之前为真）。
  /// 这是「空会话」的唯一判定依据：session/list 用它过滤，存储层用它决定
  /// 是否真的落盘，避免出现只有标题/归档事件的空会话文件。
  bool blank() const { return blank_; }

  /// @returns 是否已经产生过对话内容，等价于 !blank()（语义更直白的别名）。
  bool has_content() const { return !blank_; }

  /// @returns 会话是否已归档。
  ///
  /// 原版没有「删除会话」，列表里移除的语义是**归档**（可撤销），
  /// 靠 `workspace/archiveSession` 记一条事件。这里用同一套事件形态，
  /// 折叠器只要看最后一条 `session/archive` 的 archived 值。
  bool archived() const { return archived_; }

  /// @returns 最近一条 user/message 的 time；没有则 0。
  std::int64_t last_prompt_at() const { return last_prompt_at_; }

  /// @returns max(createdAt, 最近一条用户提问时间)，与 wire 的 updatedAt 一致。
  std::int64_t updated_at() const;

  /// @returns 是否已经折叠过 assistant/message。
  bool has_assistant_message() const { return has_assistant_message_; }

  /// @returns 最近一条 assistant/message 的思考段（已与正文分开）。
  const std::string& last_reasoning() const { return last_reasoning_; }

  /// @returns 最近一条 assistant/message 的正文段。
  const std::string& last_text() const { return last_text_; }

  /// @returns 目标（goal）投影的折叠状态；本会话从未写过 goal/change 时是初值
  ///          （has_goal=false，GoalProjectionOf 产出 JSON null）。
  ///
  /// 为什么折叠器要维护它：原版 `goal` 是 SessionProjectionMap 的一个键
  /// （dsh-goal/src/types.ts:128-138），客户端 `useProjection('goal')` 读的是
  /// **会话列表快照**里的 `projections.values.goal`
  /// （dsh-session-projection/src/index.ts:514-528 的 snapshot() 把每个注册单元的
  /// wire.view 结果塞进 values），不是单独的 goals/get 单读。少了这个键，Web 侧
  /// ui-goal 的 useProjection('goal') 恒为 undefined。
  ///
  /// 状态是**边折叠边维护**的：EventFolder::Apply 把每条 goal/change（以及 goal
  /// 来源的 user/message 轮次账本）转给 ApplyGoalEventToFold，规则与
  /// goals/get 走的是同一份 goal_fold.cc，不在这里重写一份。
  const GoalFoldState& goal_fold() const { return goal_; }

  /// @returns 目标投影折叠的首个严格校验失败原因；空串表示一直合法。
  ///
  /// 只是诊断信息：summary() 不会因为它而丢掉 goal 键或整行失败（理由见
  /// ApplyGoalProjection 的实现注释）。保留它是因为「列表里显示的目标与
  /// goals/get 报错」这种不一致必须能在日志/探针里定位，而不是只能靠猜。
  const std::string& goal_failure() const { return goal_failure_; }

  /// @returns {sessionId, updatedAt, running, blank, cwd?, parentSessionId?, origin?,
  ///          delegationDepth?, projections:{values:{title?, goal}}}。
  ///
  /// 血缘三项 + cwd 的键名与形状逐字照原版 listFields
  /// （dsh-api-session-controller/src/list.ts:372-382）：
  ///   * parentSessionId ← header.parentSession（原版 :378）
  ///   * origin          ← header.origin（原版 :379）
  ///   * cwd             ← header.cwd（原版 :380）
  /// 原版是「有值才展开该键」，所以顶层会话**没有** parentSessionId/origin 这两个键，
  /// 而不是给 null。这里保持一致：客户端按 undefined 判定「这是根会话」。
  /// delegationDepth 原版不在 listFields 里（它是 header 字段，只在 wire header 上出现：
  /// dsh-api-session-controller/src/types.ts:443），但 task-67 的验收明确要求列表带它，
  /// 且它是「列表里能不能折叠/能不能投日程」的唯一持久判据
  /// （dsh-subagent 的 depth.ts:20-23 与 schedule/index.ts:658,670 都靠它）。
  /// 所以**总是**输出（顶层会话是 0），不做「有值才展开」。
  ///
  /// title 键只在收到过 session/title 后出现，避免把「无标题」伪装成空串
  /// 而让客户端放弃回退到工作区名。
  ///
  /// goal 键**总是**出现，没有目标时值是 JSON null。原版投影值域就是
  /// `GoalProjection | null`（dsh-goal/src/types.ts:128-138 与 index.ts:62-77 的
  /// wire schema），null 与「键不存在」是两种语义：前者是「这个会话确实没有目标」，
  /// 后者会让客户端以为该投影还没加载。
  ///
  /// 形状照原版 GoalProjection（types.ts:107-116）：
  ///   {goal:{id,revision,objective,phase,maxGoalRounds[,blockedReason]},
  ///    roundsStarted, createdAt, updatedAt}
  /// **不含 activation**：它是进程内状态、永不落盘（types.ts:71-72、:97-99，
  /// 以及 :104-105 的注释「Activation is process-local (never persisted) and
  /// deliberately absent — the projection reflects durable phase only」）。
  Json summary() const;

 private:
  /// 把一条事件折进目标（goal）投影状态（goal_ / goal_failure_）。
  ///
  /// 由 Apply 对**每条**事件调用；只对 goal/change 与 user/message 真正做事，
  /// 其余直接返回（判定与 goal_fold.cc 的 ApplyGoalEventToFold 分支是包含关系，
  /// 见实现处注释）。失败时保留上一次合法结果并记录首个失败原因。
  void ApplyGoalProjection(const SessionEvent& event);

  std::string session_id_;
  /// 会话头（血缘 + cwd）。EventFolder 自己不需要它做折叠，只用来产出 summary。
  SessionHeader header_;
  /// 本会话日志的首行 header 是否已落盘（见 header_persisted 的注释）。
  bool header_persisted_ = false;
  std::int64_t created_at_ = 0;
  std::int64_t cursor_ = kNoEventCursor;
  std::string title_;
  bool has_title_ = false;
  bool running_ = false;
  bool blank_ = true;
  std::int64_t last_prompt_at_ = 0;
  bool archived_ = false;
  bool has_assistant_message_ = false;
  std::string last_reasoning_;
  std::string last_text_;
  /// 目标（goal）投影的折叠状态（见 goal_fold() 的注释）。
  ///
  /// 折叠失败（严格校验不过）时**保留上一次成功的结果**并把失败信息记在
  /// goal_failure_ 里：原版投影在同一位置上走的是「保留最后一个合法值 +
  /// 记 failure，客户端视图停在旧值」（dsh-goal/src/index.ts:142-155 的
  /// applyGoalProjection：state.failure !== null 之后不再前进，返回
  /// `{...state, failure}`，current 不动），而不是把目标清空。
  /// summary() 据此**照旧输出 goal 键**（可能为 null），不让一行坏事件把
  /// 整条列表行打没。
  GoalFoldState goal_;
  /// 首个严格校验失败的原因；空串表示折叠一直合法。
  std::string goal_failure_;

  /// inbox 折叠状态（原版 agent-loop/src/inbox.ts 的 inboxProjectionDefinition）。
  InboxState inbox_;

  /// 会话投影折叠器（contextPressure / contextBreakdown / sessionStats / tokenUsage）。
  ///
  /// 原版这些是**独立的投影单元**（dsh-session-projection 的 register），由宿主按事件
  /// 顺序 apply 后取 wire.view 塞进 snapshot.projections.values。本内核把集合固定下来，
  /// 聚合成一个成员（理由见 projections.h 文件头）。
  ///
  /// 为什么放在 EventFolder 而不是另建对象：它和 title/goal 一样，都是「按日志顺序
  /// 折叠出来的会话级状态」，生命周期与 EventFolder 完全一致，分开反而要同步两处。
  SessionProjections projections_;
};

}  // namespace dsh
