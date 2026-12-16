// SPDX-License-Identifier: Apache-2.0
// src/schedule/endpoints.cc —— 定时任务的 6 个一元 RPC 端点。
//
// 形状对齐 docs/SETTINGS-SCHEDULE-CONTRACT.md §3：args 全部扁平（原版是位置参数摊平），
// schedule_not_found 是「值里的 code」而不是 RemoteError——客户端靠它决定显示空态还是报错，
// 所以这里必须回成功信封。
// 业务状态（排序、分页、下次触发时刻）都在 ScheduleStore 里，本文件只做
// 「args 校验 -> 调 store -> 包形状」，避免出现第二套真相。

#include "dsh/schedule/endpoints.h"

#include "dsh/schedule/store.h"

#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace schedule {

// 由进程装配时填充；端点不持有 store 的所有权（生命周期由 Engine 管）。
namespace {

/// schedule/input-invalid 是我们对外的错误码字符串，而 ErrorCode 里最近的是
/// kArgumentsInvalid，所以约定把码字前缀写进 message，客户端按前缀判别。
Status InputInvalid(std::string detail) {
  return Status::Error(ErrorCode::kArgumentsInvalid,
                       "schedule/input-invalid: " + std::move(detail));
}

/// cron/rrule 在原版存在，本实现不支持；按契约单独带 invalid_rule 子码。
Status InvalidRule(std::string detail) {
  return Status::Error(ErrorCode::kArgumentsInvalid,
                       "schedule/input-invalid: invalid_rule: " + std::move(detail),
                       "{\"code\":\"invalid_rule\"}");
}

bool IsSpace(unsigned char c) {
  return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v';
}

/// 去掉首尾空白。标题/prompt 的「非空」是 trim 后判定，客户端会随手输空格。
std::string Trim(std::string_view text) {
  std::size_t begin = 0;
  std::size_t end = text.size();
  while (begin < end && IsSpace(static_cast<unsigned char>(text[begin]))) ++begin;
  while (end > begin && IsSpace(static_cast<unsigned char>(text[end - 1]))) --end;
  return std::string(text.substr(begin, end - begin));
}

/// 按 code point 计长：原版是 JS 的 String.length（UTF-16 单元），中文按字符算更贴近意图。
std::size_t CodePointCount(std::string_view text) {
  std::size_t count = 0;
  for (unsigned char c : text) {
    if ((c & 0xC0u) != 0x80u) ++count;  // 跳过 UTF-8 续字节
  }
  return count;
}

/// 取必须存在的字符串字段；空串也算缺失，客户端表单常见这种输入。
Status RequireNonEmptyString(const Json& args, std::string_view key, std::string* out) {
  const Json* value = args.find(key);
  if (value == nullptr || !value->is_string()) {
    return InputInvalid("missing string field '" + std::string(key) + "'");
  }
  *out = Trim(value->as_string());
  if (out->empty()) {
    return InputInvalid("field '" + std::string(key) + "' is empty after trim");
  }
  return Status();
}

/// 校验 timing：只认本实现支持的 5 种；cron/rrule 明确拒绝，其余字段交给 store 深校验。
Status ValidateTiming(const Json& args) {
  const Json* timing = args.find("timing");
  if (timing == nullptr || !timing->is_object()) {
    return InputInvalid("missing object field 'timing'");
  }
  const std::string kind = timing->get_string("kind");
  if (kind.empty()) {
    return InputInvalid("timing misses 'kind'");
  }
  if (kind == "cron" || kind == "rrule") {
    return InvalidRule("timing kind '" + kind + "' is not implemented");
  }
  if (kind != "after" && kind != "at" && kind != "every" && kind != "daily" &&
      kind != "weekly") {
    return InputInvalid("unknown timing kind '" + kind + "'");
  }
  return Status();
}

/// 校验写接口共用的 id 参数。
Status RequireId(const Json& args, std::string* out) {
  const Json* id = args.find("id");
  if (id == nullptr || !id->is_string() || id->as_string().empty()) {
    return InputInvalid("missing string field 'id'");
  }
  *out = id->as_string();
  return Status();
}

EndpointContext* Ctx(void* user) { return static_cast<EndpointContext*>(user); }

/// 每个写操作成功后都要落盘；store 自己可能也写过，重复 Save 只是多一次原子写，幂等。
Status SaveOrFail(ScheduleStore* store) {
  if (store == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "schedule store is not attached");
  }
  return store->Save();
}

Json DeletedValue(const std::string& id) {
  Json out(JsonObject{});
  out["id"] = Json(id);
  out["deleted"] = Json(true);
  return out;
}

/// 分页参数：limit 默认 100、范围 1..500；offset 不允许为负。
Status ReadPageArgs(const Json& args, int* limit, int* offset, bool* has_active_filter,
                    bool* active) {
  *limit = 100;
  *offset = 0;
  *has_active_filter = false;
  *active = false;

  const Json* limit_value = args.find("limit");
  if (limit_value != nullptr && !limit_value->is_null()) {
    if (!limit_value->is_number()) {
      return InputInvalid("'limit' must be a number");
    }
    const std::int64_t parsed = limit_value->as_int64();
    if (parsed < 1 || parsed > 500) {
      return InputInvalid("'limit' must be in 1..500, got " + std::to_string(parsed));
    }
    *limit = static_cast<int>(parsed);
  }

  const Json* offset_value = args.find("offset");
  if (offset_value != nullptr && !offset_value->is_null()) {
    if (!offset_value->is_number()) {
      return InputInvalid("'offset' must be a number");
    }
    const std::int64_t parsed = offset_value->as_int64();
    if (parsed < 0) {
      return InputInvalid("'offset' must be >= 0, got " + std::to_string(parsed));
    }
    // 超出 int 的 offset 只会返回空页，这里钳位避免实现定义行为。
    *offset = parsed > 2147483647 ? 2147483647 : static_cast<int>(parsed);
  }

  const Json* active_value = args.find("active");
  if (active_value != nullptr && !active_value->is_null()) {
    if (!active_value->is_bool()) {
      return InputInvalid("'active' must be a boolean");
    }
    *has_active_filter = true;
    *active = active_value->as_bool();
  }
  return Status();
}

}  // namespace

// ------------------------------------------------------------- deliveryLimits

Status ScheduleDeliveryLimits(const Json& args, Json* value, void* user) {
  (void)args;
  (void)user;
  // 原版用它限流「新建会话」类定时任务；本实现在启动线程里执行，60 秒够用。
  Json out(JsonObject{});
  out["newSessionIntervalSeconds"] = Json(static_cast<std::int64_t>(60));
  *value = std::move(out);
  return Status();
}

// -------------------------------------------------------------------- create

Status ScheduleCreate(const Json& args, Json* value, void* user) {
  ScheduleStore* store = Ctx(user) != nullptr ? Ctx(user)->store : nullptr;
  if (store == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "schedule store is not attached");
  }

  std::string title;
  Status st = RequireNonEmptyString(args, "title", &title);
  if (!st) return st;
  if (CodePointCount(title) > 120) {
    return InputInvalid("'title' is longer than 120 characters");
  }
  std::string prompt;
  st = RequireNonEmptyString(args, "prompt", &prompt);
  if (!st) return st;
  st = ValidateTiming(args);
  if (!st) return st;

  // target 缺失时由 store 决定默认值，这里只查类型。
  // 默认值是 new_once，依据原版 dsh-schedule/src/index.ts:389
  //   request.target ?? { kind: 'new_once' }
  // 以及 dsh-schedule/src/storage.ts:87（缺 target 的旧记录补成 new_once）。
  // 注意不要写成 this_session：原版没有 this_session 这个存储值，它只是
  // dsh-tool-schedule/src/index.ts:228 给模型看的三个选项之一，并在 :330 被翻译成
  // { kind: 'session', sessionId: agent.session.id }。落盘只有 session/new_once/new 三种。
  const Json* target = args.find("target");
  if (target != nullptr && !target->is_null() && !target->is_object()) {
    return InputInvalid("'target' must be an object");
  }
  // ---- 委派子会话禁止作为投递目标（rc2 schedule/src/index.ts:704,717）----
  //
  // 原版判据：`delegationDepthOf(agent) > 0` 对活 Agent；对已存储的会话读 header 的
  // delegationDepth（同文件 :666-667 的注释写明了这两条路）。错误码 `subagent_session`，
  // 文案逐字照 :121 的 SUBAGENT_SESSION_REFUSAL。
  //
  // `is_delegated_child` 由装配层注入（未装配时跳过本保护，行为与改动前一致）。
  {
    const EndpointContext* ctx = Ctx(user);
    if (ctx != nullptr && ctx->is_delegated_child &&
        target != nullptr && target->is_object()) {
      const std::string sid = target->get_string("sessionId");
      if (!sid.empty() && ctx->is_delegated_child(sid)) {
        return Status::Error(
            ErrorCode::kArgumentsInvalid,
            "This Session belongs to subagent routing, which never receives reminder "
            "delivery.",
            "{\"subcode\":\"subagent_session\"}");
      }
    }
  }

  // store 落盘的是它收到的 request，所以把校验后的 trim 结果回写进去，
  // 否则客户端填的空格会被永久保存。
  Json request = args;
  request["title"] = Json(title);
  request["prompt"] = Json(prompt);

  Task task;
  st = store->Create(request, &task);
  if (!st) return st;
  st = SaveOrFail(store);
  if (!st) return st;
  *value = task.ToJson();
  return Status();
}

// ---------------------------------------------------------------------- list

Status ScheduleList(const Json& args, Json* value, void* user) {
  ScheduleStore* store = Ctx(user) != nullptr ? Ctx(user)->store : nullptr;
  if (store == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "schedule store is not attached");
  }

  int limit = 100;
  int offset = 0;
  bool has_active_filter = false;
  bool active = false;
  Status st = ReadPageArgs(args, &limit, &offset, &has_active_filter, &active);
  if (!st) return st;

  int total = 0;
  const std::vector<Task> page = store->Page(has_active_filter, active, limit, offset, &total);

  JsonArray items;
  items.reserve(page.size());
  for (const Task& task : page) items.push_back(task.ToJson());

  Json out(JsonObject{});
  out["items"] = Json(std::move(items));
  out["shown"] = Json(static_cast<std::int64_t>(page.size()));
  out["total"] = Json(static_cast<std::int64_t>(total));
  out["limit"] = Json(static_cast<std::int64_t>(limit));
  out["offset"] = Json(static_cast<std::int64_t>(offset));
  *value = std::move(out);
  return Status();
}

// ------------------------------------------------------------------- catalog

Status ScheduleCatalog(const Json& args, Json* value, void* user) {
  (void)args;
  ScheduleStore* store = Ctx(user) != nullptr ? Ctx(user)->store : nullptr;
  if (store == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "schedule store is not attached");
  }
  // 契约里 catalog 直接返回数组，不是 {items}；客户端按数组遍历。
  const std::vector<Task> all = store->All();
  JsonArray items;
  items.reserve(all.size());
  for (const Task& task : all) items.push_back(task.ToJson());
  *value = Json(std::move(items));
  return Status();
}

// ---------------------------------------------------------------------- view

Status ScheduleView(const Json& args, Json* value, void* user) {
  ScheduleStore* store = Ctx(user) != nullptr ? Ctx(user)->store : nullptr;
  if (store == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "schedule store is not attached");
  }
  std::string id;
  Status st = RequireId(args, &id);
  if (!st) return st;

  // Find 返回的是值拷贝（store.h:168-170）：与表后续的任何增删改无关。
  const std::optional<Task> task = store->Find(id);
  if (!task.has_value()) {
    // 不是 RemoteError：客户端要用这份 value 渲染「已被删除」的空态。
    Json missing(JsonObject{});
    missing["id"] = Json(id);
    missing["code"] = Json(std::string("schedule_not_found"));
    *value = std::move(missing);
    return Status();
  }
  *value = task->ToJson();
  return Status();
}

// ---------------------------------------------------------------------- edit

Status ScheduleEdit(const Json& args, Json* value, void* user) {
  ScheduleStore* store = Ctx(user) != nullptr ? Ctx(user)->store : nullptr;
  if (store == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "schedule store is not attached");
  }

  std::string id;
  Status st = RequireId(args, &id);
  if (!st) return st;
  const std::string action = args.get_string("action");
  if (action.empty()) {
    return InputInvalid("missing string field 'action'");
  }
  if (action != "update" && action != "delete") {
    return InputInvalid("unknown action '" + action + "'");
  }
  // update 只允许改这些字段；rrule 属于不支持的形状，直接按 invalid_rule 拒。
  if (action == "update") {
    const Json* title = args.find("title");
    if (title != nullptr && !title->is_null()) {
      if (!title->is_string()) return InputInvalid("'title' must be a string");
      const std::string trimmed = Trim(title->as_string());
      if (trimmed.empty()) return InputInvalid("'title' is empty after trim");
      if (CodePointCount(trimmed) > 120) {
        return InputInvalid("'title' is longer than 120 characters");
      }
    }
    const Json* prompt = args.find("prompt");
    if (prompt != nullptr && !prompt->is_null()) {
      if (!prompt->is_string()) return InputInvalid("'prompt' must be a string");
      if (Trim(prompt->as_string()).empty()) {
        return InputInvalid("'prompt' is empty after trim");
      }
    }
    const Json* rrule = args.find("rrule");
    if (rrule != nullptr && !rrule->is_null()) {
      return InvalidRule("editing rrule schedules is not implemented");
    }
    const Json* target = args.find("target");
    if (target != nullptr && !target->is_null() && !target->is_object()) {
      return InputInvalid("'target' must be an object");
    }
    const Json* active = args.find("active");
    if (active != nullptr && !active->is_null() && !active->is_bool()) {
      return InputInvalid("'active' must be a boolean");
    }
  }

  // 先在本地判存在性：契约要求 miss 是成功的值（{id, code}），
  // 不让 store 的实现细节决定客户端看到错误还是空态。
  // Find 返回值拷贝，判存在与后续 Edit 之间没有「持着悬垂指针」的问题。
  if (!store->Find(id).has_value()) {
    Json missing(JsonObject{});
    missing["id"] = Json(id);
    missing["code"] = Json(std::string("schedule_not_found"));
    *value = std::move(missing);
    return Status();
  }

  // 与 create 同理：把 trim 后的字段交给 store，避免空格被持久化。
  Json request = args;
  const Json* title_in = args.find("title");
  if (action == "update" && title_in != nullptr && title_in->is_string()) {
    request["title"] = Json(Trim(title_in->as_string()));
  }
  const Json* prompt_in = args.find("prompt");
  if (action == "update" && prompt_in != nullptr && prompt_in->is_string()) {
    request["prompt"] = Json(Trim(prompt_in->as_string()));
  }

  Json result(JsonObject{});
  st = store->Edit(request, &result);
  if (!st) return st;
  // 命中与否由 result 里的 code 表达；只有真正改了东西才值得多一次落盘，
  // 但 store 已把变更写进内存，落盘是必须的，miss 时也安全（写回原样）。
  if (result.find("code") == nullptr) {
    st = SaveOrFail(store);
    if (!st) return st;
  }
  *value = std::move(result);
  return Status();
}

}  // namespace schedule
}  // namespace dsh