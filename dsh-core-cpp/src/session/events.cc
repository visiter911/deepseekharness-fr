// SPDX-License-Identifier: Apache-2.0
// src/session/events.cc —— 会话事件折叠。
//
#include "dsh/session/events.h"

#include <string>
#include <utility>

namespace dsh {
namespace {

// data 既可能包一层 {"message":{...}}（wire 4.1），也可能直接就是 message（内部构造）。
const Json& MessageOf(const Json& data) {
  const Json* message = data.find("message");
  return (message != nullptr && message->is_object()) ? *message : data;
}

void AppendBlocks(const Json& content, std::string* reasoning, std::string* text) {
  // 纯字符串 content 是旧格式的正文，按 text 处理。
  if (content.is_string()) {
    text->append(content.as_string());
    return;
  }
  if (!content.is_array()) return;
  for (const Json& block : content.array()) {
    if (!block.is_object()) continue;
    const Json* piece = block.find("text");
    if (piece == nullptr || !piece->is_string()) continue;
    const std::string kind = block.get_string("type");
    if (kind == "reasoning") {
      reasoning->append(piece->as_string());
    } else if (kind == "text") {
      text->append(piece->as_string());
    }
    // 其余块类型（图片、工具调用）不是可渲染文本，交给专门渲染器。
  }
}

}  // namespace

bool SessionEventFromJson(const Json& value, SessionEvent* out) {
  if (out == nullptr || !value.is_object()) return false;
  const Json* type = value.find("type");
  if (type == nullptr || !type->is_string() || type->as_string().empty()) return false;

  SessionEvent event;
  event.type = type->as_string();
  event.seq = value.get_int64("seq", 0);
  event.time = value.get_int64("time", 0);
  // surfaceOp：两种合法形态都要**原样**保留。
  //   * "append"（字符串）—— 追加到 surface 尾部；
  //   * {op:"replace",startSeq,endSeq}（对象）—— 替换一段既有节点。
  // 依据 dsh-session/src/types.ts:470-472（SurfaceOp 联合类型）、
  // surface.ts:301-327 的 surfaceOpOf：字符串只认 "append"，对象必须是
  // 恰好 {op,startSeq,endSeq} 的 replace。这里只做形态过滤（字符串或对象才收），
  // 不做语义校验 —— 校验属于折叠器，读日志的阶段不该因为一条坏事件丢掉整行。
  if (const Json* op = value.find("surfaceOp");
      op != nullptr && (op->is_string() || op->is_object())) {
    event.surface_op = *op;
  }
  // sourceEventSeqs：原版是「只在非 assistant 表面事件上出现的更早 seq 数组」
  // （dsh-session/src/types.ts:478-486 的 SurfaceIntent，assistant/message 为
  // never；wire 侧 dsh-api-session-controller/src/types.ts:466-467 把它标成
  // JsonValue，因为未知 ignorable 记录上它是不透明的）。
  // 这里**只按形态收**（数组才收，其他一概丢），原样保留内容不做 semantic 校验：
  // 本内核不产生 replace/compaction，透传是为了 fork/import 不丢桌面端要的信息。
  if (const Json* sources = value.find("sourceEventSeqs"); sources != nullptr && sources->is_array()) {
    event.source_event_seqs = *sources;
  }
  // ignorable：原版 SessionEvent.ignorable?: true（types.ts:514-524），缺省＝required。
  // 只认 true（client 侧 session-wire-event.ts:39 同样要求非 undefined 时必须 === true），
  // 其他值当作没写，避免把 false 这种非法值再写回去污染日志。
  event.ignorable = value.get_bool("ignorable", false);
  // data 缺失或为 null 时保留 null：折叠只读对象成员，读不到就自然跳过。
  if (const Json* data = value.find("data"); data != nullptr) event.data = *data;
  *out = std::move(event);
  return true;
}

Json SessionEventToJson(const SessionEvent& event) {
  JsonObject obj;
  obj.emplace_back("type", Json(event.type));
  obj.emplace_back("seq", Json(event.seq));
  obj.emplace_back("time", Json(event.time));
  // 只在有标记时输出：非表面事件必须**没有**这个键。
  // 依据 dsh-session/src/types.ts:525-528（非表面事件 surfaceOp?: never）与
  // persistence-catalog 里只有五种表面事件的 envelope 才列 surfaceOp。
  if (!event.surface_op.is_null()) obj.emplace_back("surfaceOp", event.surface_op);
  // 同上：没有就不写，有就原样写回。原版 wireEvent 的取值集合见
  // dsh-session-log-deepseek/src/index.ts:90-123（sourceEventSeqs 只在
  // 非 assistant 表面事件上输出；未知 ignorable 记录把它当不透明值透传）。
  // 键序不影响 JSON 语义，本函数固定按 type/seq/time/surfaceOp/sourceEventSeqs/
  // ignorable/data 输出，与 events.h 的文档注释一致。
  if (!event.source_event_seqs.is_null()) {
    obj.emplace_back("sourceEventSeqs", event.source_event_seqs);
  }
  // 只写 true：原版类型是 `ignorable?: true`（types.ts:524），false 不是合法取值。
  if (event.ignorable) obj.emplace_back("ignorable", Json(true));
  obj.emplace_back("data", event.data);
  return Json(std::move(obj));
}

void SplitAssistantContent(const Json& data, std::string* reasoning, std::string* text) {
  const Json& message = MessageOf(data);
  std::string reasoning_buf;
  std::string text_buf;
  if (const Json* content = message.find("content"); content != nullptr) {
    AppendBlocks(*content, &reasoning_buf, &text_buf);
  }
  if (reasoning != nullptr) *reasoning = std::move(reasoning_buf);
  if (text != nullptr) *text = std::move(text_buf);
}

EventFolder::EventFolder(std::string sessionId, std::int64_t createdAt)
    : session_id_(std::move(sessionId)), created_at_(createdAt) {}

void EventFolder::SetHeader(const SessionHeader& header) {
  header_ = header;
  // 全部会话都至少应该有一个合法 id；调用方漏填时用构造时的 id 兜底，
  // 免得 summary() 里出现空 sessionId（客户端按 id 去重，空 id 会把行吞掉）。
  if (header_.id.empty()) header_.id = session_id_;
  // createdAt 是 updatedAt 的下界（events.h 的构造注释 + 原版语义
  // dsh-api-session-controller/src/list.ts:368-370）。header 里有更可信的值时以它为准，
  // 但只**抬不降**：EventFolder 构造时可能已经拿到了内存里的创建时刻。
  if (header_.created_at > created_at_) created_at_ = header_.created_at;
}

void EventFolder::Apply(const SessionEvent& event) {
  // seq 单调：不大于光标的都是重放或乱序旧事件，不能回退已折叠的状态。
  if (event.seq <= cursor_) return;
  cursor_ = event.seq;

  // 目标投影与其余折叠项互不依赖，先折它，再走下面的类型分派。
  // 放在这里而不是末尾，是因为下面每个分支都 return —— 挂在末尾会被全部越过。
  ApplyGoalProjection(event);
  // 会话投影同理：下面每个分支都 return，所以必须在分派前折。
  // 它只读 event.type / data / time，与各分支的折叠逻辑无耦合。
  // 直接传三个字段，**不组装 Json**：data 可能是很大的对象
  // （assistant/message 内嵌整个 stream），组装就是一次深拷贝，
  // 而本函数在「载入会话 / 每个新事件」两条热路径上被调用。
  // seq 一并传入：turnOutline 需要 turn/start 的 seq 作为分页锚点。
  projections_.Apply(event.type, event.time, event.data, event.seq);
  // 0.4 rc.1 inbox：agent/inbox/spliced / step/start / turn/end / session/end-seed。
  // 原版 inboxProjectionDefinition.apply 的等价物；坏 splice 保持原状态（不抛异常）。
  // 同样在分派前折 —— 下面每个分支都 return。
  InboxApplyEvent(&inbox_, event.type, event.data);

  if (event.type == "session/title") {
    // 标题 last-wins：重命名与 LLM 回填都是追加新事件，不是改旧事件。
    if (const Json* title = event.data.find("title");
        title != nullptr && title->is_string()) {
      title_ = title->as_string();
      has_title_ = true;
    }
    return;
  }
  if (event.type == "session/archive") {
    // 归档是最后一条事件说了算：撤销归档就是再追加一条 archived=false。
    if (const Json* archived = event.data.find("archived");
        archived != nullptr && archived->is_bool()) {
      archived_ = archived->as_bool();
    }
    return;
  }
  if (event.type == "turn/start") {
    running_ = true;
    // 原版以首个 turn/start 判定「对话已开始」，即使该轮还没有用户文本。
    blank_ = false;
    return;
  }
  if (event.type == "turn/end") {
    running_ = false;
    return;
  }
  if (event.type == "user/message") {
    blank_ = false;
    // 只有人类提问才刷新列表活跃时间；子代理/系统注入的 user/message 不算。
    const Json* source = event.data.find("source");
    if (source != nullptr && source->is_object() &&
        source->get_string("kind") == "user") {
      last_prompt_at_ = event.time;
    }
    return;
  }
  if (event.type == "assistant/message") {
    // 截断的日志可能从会话中段开始；出现过助手消息就一定不是空白会话。
    blank_ = false;
    has_assistant_message_ = true;
    SplitAssistantContent(event.data, &last_reasoning_, &last_text_);
    return;
  }
  // 其余类型（插件自定义、配置、工具、步骤等）一律忽略：原版同样跳过，
  // 报错或中断会让任何装了插件的会话无法列出。
}

void EventFolder::ApplyGoalProjection(const SessionEvent& event) {
  // 快速路径：goal 折叠的入参是 wire JSON，而 ApplyGoalEventToFold 只读
  // type / seq / data 三项（见 goal_fold.cc 的 ApplyGoalEventToFold）。会话日志里
  // user/message 数量最多、payload 最大，每来一条都整份深拷贝一次 data 不划算
  // （LoadSessions 会把所有会话的全部历史重放一遍），所以先用一次**只读探测**
  // 跳过不可能改变目标的事件，真正命中时再构造 Json。
  //
  // 探测的判定与 goal_fold.cc 的 UserMessageOf + source.kind 检查逐条同构
  // （那里是：data.message 是对象就用它，否则用 data 本身；source 必须是对象且
  // kind == "goal"）。它只决定「跑不跑」，命中的事件仍交给 goal_fold.cc 自己
  // 解码校验 —— 规则只有一份，在 goal_fold.cc。
  //
  // 探测漏报会让该事件不被计入列表投影（轮次账本少一格），所以
  // tools/goal_projection_probe.cc 的 [A3]/[A4] 用 EventFolder::Apply 走一遍
  // goal 来源与人类来源的 user/message（前者推进 roundsStarted、后者不推进），
  // 防止这两处判定形状漂移。
  if (event.type != "goal/change" && event.type != "user/message") return;
  // 一旦出现过严格校验失败就**永久冻结**：原版 applyGoalProjection 的第一句是
  // `if (state.failure !== null) return state`（dsh-goal/src/index.ts:143），
  // 之后的合法事件也不再前进，客户端视图停在最后一个合法值上。这里照抄这条语义，
  // 而不是「跳过坏的、继续吃好的」—— 后者会让投影变成一个日志里并不存在的混合态。
  if (!goal_failure_.empty()) return;
  if (event.type == "user/message") {
    const Json& message = MessageOf(event.data);
    const Json* source = message.find("source");
    if (source == nullptr || !source->is_object() ||
        source->get_string("kind") != "goal") {
      return;
    }
  }

  const Json wire = SessionEventToJson(event);
  GoalFoldState next = goal_;
  const Status status = ApplyGoalEventToFold(wire, &next);
  if (!status.ok()) {
    // 严格校验失败（fields 不恰好相等 / revision 没 +1 / 轮次不连续…）：
    // **保持上一次合法的折叠结果**，与 goal_fold.h 的口径一致 —— 那边的
    // FoldGoalEvents 是「首个失败即整段失败」，调用方（goals/get）据此报错，
    // 不把目标当空；这里在列表路径上既不能抛也没法让整行失败（原版
    // session-projection 的 applyGoalProjection 也是吞掉失败、把 projection
    // 停在最后一个合法值、把原因记进 state.failure，见 dsh-goal/src/index.ts:142-155）。
    // 记第一条失败原因，便于排查；不覆盖为后续的失败，避免掩盖首个根因。
    if (goal_failure_.empty()) {
      goal_failure_ = "goal replay failed at session event " + std::to_string(event.seq) +
                      ": " + status.message();
    }
    return;
  }
  goal_ = std::move(next);
}

std::int64_t EventFolder::updated_at() const {
  return last_prompt_at_ > created_at_ ? last_prompt_at_ : created_at_;
}

Json EventFolder::summary() const {
  JsonObject values;
  if (has_title_) values.emplace_back("title", Json(title_));
  // ---- goal 投影 ----
  //
  // 原版 `goal` 是 SessionProjectionMap 的一个键（dsh-goal/src/types.ts:128-138），
  // 由 goalProjectionDefinition（dsh-goal/src/index.ts:158-165，stateVersion 6）
  // 注册，wire 值是 `GoalProjection | null`（同文件 :61-77 的 goalProjectionSchema）。
  // 会话列表读的是 `projections.values.goal`（
  // dsh-api-session-controller/src/list.ts:304-323 的 projectionsFor → snapshot），
  // 而不是单独的 goals/get。所以这里**总是**输出该键：没有目标时值是 JSON null
  // （原版口径「键在、值为 null」），不是省略键。
  //
  // 形状严格照 GoalProjection（types.ts:107-116）：goal/roundsStarted/createdAt/
  // updatedAt 四个字段，**不含 activation**（activation 是进程内状态、永不落盘，
  // types.ts:71-72、:97-99、:104-105）。GoalProjectionOf 是 zero-copy 的视图：
  // 只做字段选择，不重新校验（校验在折叠时已做过）。
  values.emplace_back("goal", GoalProjectionOf(goal_));
  // ---- 其余会话投影（contextPressure / sessionStats / tokenUsage）----
  //
  // 原版这些键由各投影单元注册后由 snapshot() 统一塞进 values
  // （dsh-session-projection/src/index.ts:514-528）。本内核的单元集合固定，
  // 所以由 SessionProjections::Values() 一次产出，再逐键并入。
  //
  // 缺键语义：Values() 只输出「确实有值」的键（没有 contextWindow 就不出
  // contextPressure），客户端据此走「没有数据就不画」分支，与上下文环的
  // `if (context === null) return null` 同效。
  {
    Json extra = projections_.Values();
    if (extra.is_object()) {
      for (const auto& kv : extra.object()) {
        values.emplace_back(kv.first, kv.second);
      }
    }
  }
  // ---- actionCards **不在**这里 ----
  //
  // 原版这个投影单元声明的 wire 是 `{ summary: false, viewSchema, view }`
  // （dsh-action-cards/src/projection.ts:123），类型标记 SessionProjectionSummaryExcluded
  // （types.ts:24-33、:74-77）。运行期唯一的判据就是那个 summary:false ——
  // dsh-session-projection/src/index.ts:570-584 的 deriveSummaryKeys 里
  //   `if (registration.def.wire === undefined || !registration.def.wire.summary) continue`
  // 会把它从**摘要键集**剔掉，而 session/list 读的正是摘要键集
  // （api-session-controller/src/list.ts:304-330 的 projectionsFor -> summaryKeys()）。
  //
  // 所以它**不该**出现在 session/list 的 projections.values 里；它走的是非摘要那条通道
  // —— session/follow 的 projections baseline（engine.cc 的 OpenSessionFollow 里已按
  // 同一口径并入），客户端 useProjection('actionCards') 从那里读
  // （Card.tsx:88；client 侧 store 见 projection-store.ts:52-57）。
  //
  // actionCards 的折叠值由 actioncards::ProjectionValuesOf 现算（读事件），
  // 不并入 EventFolder：它是 summary-excluded 的单元，混进这里就等于改口径。

  // 原版 `SessionProjectionHints` 是 `{kind, asOfSeq, values}` 三件套；
  // 客户端会读 kind 判增量、读 asOfSeq 对齐游标，缺了会拿到 undefined。
  // 我们每次都是全量折叠，所以 kind 恒为 `sequenced`、asOfSeq 就是当前游标。
  JsonObject projections;
  projections.emplace_back("kind", Json(std::string("sequenced")));
  projections.emplace_back("asOfSeq", Json(cursor_));
  projections.emplace_back("values", Json(std::move(values)));

  JsonObject out;
  out.emplace_back("sessionId", Json(session_id_));
  out.emplace_back("updatedAt", Json(updated_at()));
  out.emplace_back("running", Json(running_));
  out.emplace_back("blank", Json(blank_));
  // ---- 血缘与 cwd：形状逐字照原版 listFields ----
  // dsh-api-session-controller/src/list.ts:372-382：
  //   parentSessionId <- header.parentSession (:378，有值才展开)
  //   origin          <- header.origin        (:379，有值才展开)
  //   cwd             <- header.cwd           (:380，有值才展开)
  // 原版对「没有」的表示是**键不存在**而不是 null；客户端（lineage.ts:64）正是按
  // parentSessionId !== undefined 区分根与子，给 null 会让它把顶层会话当子会话。
  if (!header_.parent_session.empty()) {
    out.emplace_back("parentSessionId", Json(header_.parent_session));
  }
  if (!header_.origin.empty()) out.emplace_back("origin", Json(header_.origin));
  if (!header_.cwd.empty()) out.emplace_back("cwd", Json(header_.cwd));
  // delegationDepth 总是输出（顶层为 0）：原版它是 header 字段而不是 listFields 的键
  // （只有 SessionWireHeader 才有，dsh-api-session-controller/src/types.ts:443），
  // 但它是「能不能投日程 / 能不能再派子级」的唯一持久判据
  // （dsh-subagent/src/depth.ts:20-23；dsh-schedule/src/index.ts:658,670），
  // 也是 task-67 验收要求的列表三键之一。
  out.emplace_back("delegationDepth", Json(header_.delegation_depth));
  out.emplace_back("projections", Json(std::move(projections)));
  return Json(std::move(out));
}

}  // namespace dsh
