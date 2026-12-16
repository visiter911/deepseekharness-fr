// SPDX-License-Identifier: Apache-2.0
// src/tools/jobs_tool.cc —— 原版 dsh-tool-jobs 的 job_output / job_list / job_kill。
//
// 逐行对照（node_modules/@deepseek-ai/dsh-tool-jobs/src/ 与同仓库 dsh-jobs/src/）：
//
// 【job_output】index.ts:432-545
//   name        :433  'job_output'
//   description :434  'Read a background job: output since the previous read for stream jobs, or the result of a finished final-output job.'
//   parameters  :437-441 job_id(required)/wait/timeout_ms，描述逐字
//   output.render :452-456  正文（空则 '(no new output)'）＋状态行
//   execute     :458-543
//     * job_id 非空校验 :209-214 validateJobId + :459
//     * timeout_ms 正数校验 :460-462（文案逐字）
//     * wait 语义 :474-523（原版 awaits registry.wait；本内核轮询端口，见文件头差距 1）
//     * 消费式读取 readBody :232-238 + :524
//     * 通知撤回 :527-533（原版 pending notice；内核没有完成通知机制，见文件头差距 4）
//
// 【job_list】index.ts:547-567
//   description :549  'List your background jobs (running and finished) with their ids, kinds, and statuses.'
//   parameters  :550  {}
//   render      :555-561  空表 '(no background jobs)'，否则 '<id> [<kind>] <status> — <label>'
//   execute     :562-565  ctx.jobs.list(agent.id) -> map(publicJob)
//
// 【job_kill】index.ts:569-612
//   description :571  'Request cancellation of a running background job.'
//   parameters  :572-575 job_id(required)/reason
//   render      :590-595  'job <id> had already finished [status: …]' / 'requested cancellation of job <id>'
//   execute     :597-610  jobs.kill(...) -> {outcome, job}
//
// 【投影与渲染】render.ts
//   publicJob        :38-49   id/kind/label/status/detail?/startedAt/finishedAt?
//   statusLine       :56-60   '[status: <status>]' / '[status: <status>, <detail>]'
//   renderModelDelta :75-84   stdout 全拼在前，stderr 合成一段并加 '[stderr]\n' 前缀；
//                             lossy 或 gap 时在尾部补丢弃说明
//
// 【错误文案】原版把参数错误抛 ToolArgsError（schema.ts:461-471，message 是
//   'invalid arguments: ' + 各条违规以 '; ' 连接），把领域错误抛 JobError
//   （dsh-jobs/src/error.ts:29-42），pipeline 统一折成 `Error: <message>`
//   （dsh-tools/src/pipeline.ts:719-726 toolErrorResult）。本实现的 ToolResult.text
//   就是那句最终文本，ok=false 让引擎按 isError 交给模型。
#include "dsh/tools/jobs_tool.h"

#include <algorithm>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

namespace dsh::tools {
namespace {

// 原版 index.ts:9-11 的说明：job_output 自己管 deadline（等待超时返回「作业状态」
// 而不是 TOOL_TIMEOUT 错误），所以这里也是一次同步 sleep 轮询而不是外部超时。

/// 原版 ToolArgsError 的最终 message 形状（schema.ts:461-471）。
std::string ArgsError(std::string_view violation) {
  return std::string("invalid arguments: ") + std::string(violation);
}

/// 原版 pipeline.ts:719-726：工具错误一律渲染成 `Error: <message>`。
ToolResult ErrorResult(std::string message, const char* code) {
  ToolResult out;
  out.ok = false;
  out.text = "Error: " + std::move(message);
  Json meta(JsonObject{});
  meta["code"] = Json(std::string(code));
  out.meta = std::move(meta);
  return out;
}

/// 原版 Error 抛出值是 JSON.stringify(value)，即带引号的 JSON 文本
/// （index.ts:211、:461 的 `got ${JSON.stringify(value)}`）。
std::string JsonQuote(const Json& value) { return value.dump(); }

/// 原版 PUBLIC_JOB_SCHEMA（index.ts:77-93）里 status 的五个取值。
bool IsJobStatus(std::string_view status) {
  return status == "running" || status == "stopping" || status == "completed" ||
         status == "killed" || status == "failed";
}

/// 原版 isTerminal 的等价物（dsh-jobs-local/src/index.ts:495-505 用 isTerminal 判
/// 已结算）。running / stopping 之外一律视为终态；未知状态按「未结算」保守处理，
/// 因为把在跑的作业说成已结束会让模型放弃等待。
bool IsTerminal(const JobSnapshot& job) {
  if (job.status == "running" || job.status == "stopping") return false;
  return IsJobStatus(job.status);
}

/// 原版 renderModelDelta（render.ts:75-84）的逐字复刻。
/// @param out 增量 stdout；@param err 增量 stderr；@param lossy 是否有字节丢失；
///        @param spill_paths 完整输出文件（内核恒空）。
std::string RenderDelta(const std::string& out, const std::string& err, bool lossy,
                        const std::vector<std::string>& spill_paths) {
  const std::string separator = (!out.empty() && out.back() != '\n') ? "\n" : "";
  std::string body = out;
  if (!err.empty()) body += separator + "[stderr]\n" + err;
  if (!lossy) return body;
  std::string notice = "[some output was dropped from memory; full output: ";
  if (spill_paths.empty()) {
    notice += "(unavailable)";
  } else {
    for (std::size_t i = 0; i < spill_paths.size(); ++i) {
      if (i > 0) notice += ", ";
      notice += spill_paths[i];
    }
  }
  notice += "]";
  if (!body.empty() && body.back() != '\n') body += '\n';
  return body + notice;
}

/// 从累计文本里切出 @p at 之后的部分（UTF-8 字节游标；原版抓的是 ring 的偏移，
/// 这里抓的是同一个「累计字节数」，语义相同）。
std::string SliceFrom(const std::string& text, std::size_t at) {
  if (at >= text.size()) return std::string();
  return text.substr(at);
}

/// 定义在文件末尾的第二个匿名命名空间块里（同一 TU 的匿名命名空间是一个整体，
/// 这里先前置声明，避免把声明段与实现段拆成两个头文件内部符号）。
Json PublicJobSchema();

}  // namespace

JobsTool::JobsTool(std::unique_ptr<JobHost> host) : host_(std::move(host)) {}
JobsTool::~JobsTool() = default;

void JobsTool::ResetCursors() {
  const std::lock_guard<std::mutex> lock(mu_);
  cursors_.clear();
}

std::string JobsTool::CursorKey(const std::string& session_id,
                                const std::string& job_id) const {
  return session_id + "\n" + job_id;
}

// ---------------------------------------------------------------- 渲染

std::string JobsTool::RenderStatusLine(const JobSnapshot& job) {
  // render.ts:56-60
  if (job.has_detail) {
    return "[status: " + job.status + ", " + job.detail + "]";
  }
  return "[status: " + job.status + "]";
}

std::string JobsTool::RenderList(const std::vector<JobSnapshot>& jobs) {
  // index.ts:555-560
  if (jobs.empty()) return "(no background jobs)";
  std::string text;
  for (std::size_t i = 0; i < jobs.size(); ++i) {
    if (i > 0) text += "\n";
    // `${t.id} [${t.kind}] ${t.status} — ${t.label}`，分隔符是 U+2014 加空格。
    text += jobs[i].id + " [" + jobs[i].kind + "] " + jobs[i].status + " \xE2\x80\x94 " +
            jobs[i].label;
  }
  return text;
}

std::string JobsTool::RenderOutputText(const std::string& body,
                                      const JobSnapshot& job) {
  // index.ts:452-456：正文空则 '(no new output)'；正文已带换行就不补。
  const std::string shown = body.empty() ? "(no new output)" : body;
  const std::string separator = (!shown.empty() && shown.back() == '\n') ? "" : "\n";
  return shown + separator + RenderStatusLine(job);
}

std::string JobsTool::RenderKill(bool already_finished, const JobSnapshot& job) {
  // index.ts:590-595
  if (already_finished) {
    return "job " + job.id + " had already finished " + RenderStatusLine(job);
  }
  return "requested cancellation of job " + job.id;
}

// ---------------------------------------------------------------- 消费式读取

Status JobsTool::ConsumeDelta(const std::string& session_id,
                              const std::string& job_id, std::string* text,
                              JobSnapshot* job) {
  JobCumulative read;
  const Status status = host_->Read(session_id, job_id, &read);
  if (!status.ok()) return status;
  *job = read.job;

  const std::string key = CursorKey(session_id, job_id);
  // 游标只前进不后退：原版 ring.modelCursor 也是单调推进（jobs-local/src/index.ts:481-493）。
  // 记录被回收（jobs 表只保留最近 50 条，agent_ops.cc:403-404）后游标自然失效，
  // 下一个同 id 作业不会撞上旧游标 —— id 是 job-<uuid>。
  Cursor cursor;
  {
    const std::lock_guard<std::mutex> lock(mu_);
    const auto it = cursors_.find(key);
    if (it != cursors_.end()) cursor = it->second;
  }
  const std::string out = SliceFrom(read.stdout_text, cursor.stdout_at);
  const std::string err = SliceFrom(read.stderr_text, cursor.stderr_at);
  *text = RenderDelta(out, err, read.lossy, read.spill_paths);
  {
    const std::lock_guard<std::mutex> lock(mu_);
    Cursor next;
    next.stdout_at = read.stdout_text.size();
    next.stderr_at = read.stderr_text.size();
    cursors_[key] = next;
  }
  return Status();
}

// ---------------------------------------------------------------- 等待

Status JobsTool::WaitForSettle(const std::string& session_id,
                               const std::string& job_id,
                               std::int64_t timeout_ms, JobSnapshot* job) {
  // 原版 index.ts:506 `await jobs.wait(id, Math.min(args.timeout_ms ?? waitDefault, waitCap), …)`
  // 的上限夹取；这里同样夹到 kJobsMaxWaitTimeoutMs。
  const std::int64_t bound =
      timeout_ms > kJobsMaxWaitTimeoutMs ? kJobsMaxWaitTimeoutMs : timeout_ms;
  const auto deadline = std::chrono::steady_clock::now() +
                        std::chrono::milliseconds(bound);
  for (;;) {
    JobCumulative read;
    // 等待期间不消费输出（原版 wait 也返回投影、不推进游标），所以用 Read 的投影
    // 部分；Read 是只读端口，不动游标表。
    const Status status = host_->Read(session_id, job_id, &read);
    if (!status.ok()) return status;
    *job = read.job;
    if (IsTerminal(read.job)) return Status();
    const auto now = std::chrono::steady_clock::now();
    if (now >= deadline) return Status();  // 超时不是错误：带当前投影正常返回
    const auto remaining =
        std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now)
            .count();
    const std::int64_t step =
        remaining < kJobsWaitPollIntervalMs ? remaining : kJobsWaitPollIntervalMs;
    if (step <= 0) continue;
    std::this_thread::sleep_for(std::chrono::milliseconds(step));
  }
}

// ---------------------------------------------------------------- job_output

ToolResult JobsTool::RunOutput(const std::string& session_id, const Json& args) {
  // 原版 index.ts:437-441 的三个参数在同名 schema 里；这里做 execute 侧的
  // 非空 / 正数校验（schema 表达不了的约束，原版 :209-214、:460-462）。
  const Json* job_id_value = args.find("job_id");
  if (job_id_value == nullptr || !job_id_value->is_string()) {
    return ErrorResult(ArgsError(std::string("invalid job_id: expected a non-empty string, got ") +
                                     (job_id_value == nullptr ? std::string("undefined")
                                                              : JsonQuote(*job_id_value))),
                       "invalid-arguments");
  }
  const std::string job_id = job_id_value->as_string();
  if (job_id.empty()) {
    return ErrorResult(
        ArgsError("invalid job_id: expected a non-empty string, got \"\""),
        "invalid-arguments");
  }
  const Json* timeout_value = args.find("timeout_ms");
  std::int64_t timeout_ms = kJobsWaitTimeoutMs;
  if (timeout_value != nullptr && !timeout_value->is_null()) {
    if (!timeout_value->is_number()) {
      return ErrorResult(ArgsError(std::string("invalid timeout_ms: expected a positive number of milliseconds, got ") +
                                       JsonQuote(*timeout_value)),
                         "invalid-arguments");
    }
    const double requested = timeout_value->as_double(0);
    if (!(requested > 0)) {  // NaN 与 <=0 都落这里
      return ErrorResult(ArgsError(std::string("invalid timeout_ms: expected a positive number of milliseconds, got ") +
                                       JsonQuote(*timeout_value)),
                         "invalid-arguments");
    }
    timeout_ms = static_cast<std::int64_t>(requested);
    if (timeout_ms <= 0) timeout_ms = 1;
  }

  if (args.get_bool("wait", false)) {
    JobSnapshot settled;
    const Status status = WaitForSettle(session_id, job_id, timeout_ms, &settled);
    if (!status.ok()) {
      Json meta(JsonObject{});
      meta["code"] = Json(std::string("job/not-found"));
      ToolResult out;
      out.ok = false;
      out.text = "Error: " + status.message();
      out.meta = std::move(meta);
      return out;
    }
  }

  std::string text;
  JobSnapshot job;
  const Status status = ConsumeDelta(session_id, job_id, &text, &job);
  if (!status.ok()) {
    // 原版对未知/越权作业抛 JobError（jobs-local/src/index.ts:411、:423），
    // pipeline 折成 `Error: unknown job <id>` / `Error: job <id> belongs to another session`。
    Json meta(JsonObject{});
    meta["code"] = Json(std::string("job/not-found"));
    ToolResult out;
    out.ok = false;
    out.text = "Error: " + status.message();
    out.meta = std::move(meta);
    return out;
  }

  ToolResult result;
  result.ok = true;
  result.text = RenderOutputText(text, job);
  Json meta(JsonObject{});
  meta["text"] = Json(text);
  {
    // 原版 output.schema 是 {text, job}（index.ts:443-451）：text 是增量正文，
    // job 是 PublicJobSnapshot。客户端卡片按它取结构。
    Json job_json(JsonObject{});
    job_json["id"] = Json(job.id);
    job_json["kind"] = Json(job.kind);
    job_json["label"] = Json(job.label);
    job_json["status"] = Json(job.status);
    if (job.has_detail) job_json["detail"] = Json(job.detail);
    job_json["startedAt"] = Json(job.started_at);
    if (job.has_finished_at) job_json["finishedAt"] = Json(job.finished_at);
    meta["job"] = std::move(job_json);
    // 原版 output.schema（index.ts:443-451）的机器可读副本：客户端卡片据此校验，
    // 模型可见文本不受影响（见 PublicJobSchema 的注释）。
    meta["$schema"] = PublicJobSchema();
  }
  result.meta = std::move(meta);
  return result;
}

// ---------------------------------------------------------------- job_list

ToolResult JobsTool::RunList(const std::string& session_id, const Json& args) {
  (void)args;  // 原版 parameters:{}（index.ts:550），多余字段不影响语义
  std::vector<JobSnapshot> jobs;
  const Status status = host_->List(session_id, &jobs);
  if (!status.ok()) {
    Json meta(JsonObject{});
    meta["code"] = Json(std::string("job/host-unavailable"));
    ToolResult out;
    out.ok = false;
    out.text = "Error: " + status.message();
    out.meta = std::move(meta);
    return out;
  }
  ToolResult result;
  result.ok = true;
  result.text = RenderList(jobs);
  JsonArray rows;
  rows.reserve(jobs.size());
  for (const JobSnapshot& job : jobs) {
    Json row(JsonObject{});
    row["id"] = Json(job.id);
    row["kind"] = Json(job.kind);
    row["label"] = Json(job.label);
    row["status"] = Json(job.status);
    if (job.has_detail) row["detail"] = Json(job.detail);
    row["startedAt"] = Json(job.started_at);
    if (job.has_finished_at) row["finishedAt"] = Json(job.finished_at);
    rows.push_back(std::move(row));
  }
  Json meta(JsonObject{});
  meta["jobs"] = Json(std::move(rows));
  result.meta = std::move(meta);
  return result;
}

// ---------------------------------------------------------------- job_kill

ToolResult JobsTool::RunKill(const std::string& session_id, const Json& args) {
  const Json* job_id_value = args.find("job_id");
  if (job_id_value == nullptr || !job_id_value->is_string()) {
    return ErrorResult(ArgsError(std::string("invalid job_id: expected a non-empty string, got ") +
                                     (job_id_value == nullptr ? std::string("undefined")
                                                              : JsonQuote(*job_id_value))),
                       "invalid-arguments");
  }
  const std::string job_id = job_id_value->as_string();
  if (job_id.empty()) {
    return ErrorResult(
        ArgsError("invalid job_id: expected a non-empty string, got \"\""),
        "invalid-arguments");
  }
  // reason 是可选的自由文本，原版原样转发给生产者（index.ts:574、:600）。
  const std::string reason = args.get_string("reason");

  bool requested = false;
  JobSnapshot job;
  const Status status = host_->Kill(session_id, job_id, reason, &requested, &job);
  if (!status.ok()) {
    Json meta(JsonObject{});
    meta["code"] = Json(std::string("job/not-found"));
    ToolResult out;
    out.ok = false;
    out.text = "Error: " + status.message();
    out.meta = std::move(meta);
    return out;
  }

  ToolResult result;
  result.ok = true;
  result.text = RenderKill(!requested, job);
  Json meta(JsonObject{});
  meta["outcome"] = Json(std::string(requested ? "cancellation-requested" : "already-finished"));
  Json job_json(JsonObject{});
  job_json["id"] = Json(job.id);
  job_json["kind"] = Json(job.kind);
  job_json["label"] = Json(job.label);
  job_json["status"] = Json(job.status);
  if (job.has_detail) job_json["detail"] = Json(job.detail);
  job_json["startedAt"] = Json(job.started_at);
  if (job.has_finished_at) job_json["finishedAt"] = Json(job.finished_at);
  meta["job"] = std::move(job_json);
  result.meta = std::move(meta);
  return result;
}

// ---------------------------------------------------------------- 声明

namespace {

/// 原版 PUBLIC_JOB_SCHEMA（index.ts:77-93），供 job_kill / job_output 的
/// output.schema 使用。本内核的 call_tool 只把 text 交给模型、meta 交给客户端，
/// 所以这里把同一份 JSON Schema 放进 meta 的 $schema 字段，让卡片侧能按原版口径
/// 校验（不改变模型可见文本）。
Json PublicJobSchema() {
  // 1.9.21：`required` 只能出现在 **object 顶层**且必须是属性名数组。
  // 早先这份 schema 把必填性写成属性级 `"required": true`（与 team_tools.cc 同一
  // 个错误），严格校验的消费方会整份拒掉。现在改成顶层数组；
  // detail / finishedAt 可选，其余五个必填（与原版 index.ts:77-93 一致）。
  JsonObject status;
  status.emplace_back("type", Json(std::string("string")));
  JsonArray values;
  for (const char* value : {"running", "stopping", "completed", "killed", "failed"}) {
    values.emplace_back(Json(std::string(value)));
  }
  status.emplace_back("enum", Json(std::move(values)));

  JsonObject properties;
  properties.emplace_back("id",
                          Json(JsonObject{{"type", Json(std::string("string"))}}));
  properties.emplace_back("kind",
                          Json(JsonObject{{"type", Json(std::string("string"))}}));
  properties.emplace_back("label",
                          Json(JsonObject{{"type", Json(std::string("string"))}}));
  properties.emplace_back("status", Json(JsonObject(std::move(status))));
  properties.emplace_back("detail", Json(JsonObject{{"type", Json(std::string("string"))}}));
  properties.emplace_back("startedAt",
                          Json(JsonObject{{"type", Json(std::string("integer"))}}));
  properties.emplace_back("finishedAt",
                          Json(JsonObject{{"type", Json(std::string("integer"))}}));

  JsonObject schema;
  schema.emplace_back("type", Json(std::string("object")));
  schema.emplace_back("additionalProperties", Json(false));
  schema.emplace_back("properties", Json(JsonObject(std::move(properties))));
  JsonArray required;
  for (const char* name : {"id", "kind", "label", "status", "startedAt"}) {
    required.emplace_back(Json(std::string(name)));
  }
  schema.emplace_back("required", Json(std::move(required)));
  return Json(JsonObject(std::move(schema)));
}

/// 组装一条 OpenAI function 声明。与原版 defineTool 暴露给模型的形状一致：
/// {type:'function', function:{name, description, parameters}}。
Json Declaration(const char* name, const char* description, JsonObject properties,
                 std::vector<const char*> required) {
  JsonObject params_props = std::move(properties);
  JsonArray req;
  req.reserve(required.size());
  for (const char* key : required) req.emplace_back(Json(std::string(key)));
  JsonObject parameters;
  parameters.emplace_back("type", Json(std::string("object")));
  parameters.emplace_back("properties", Json(JsonObject(std::move(params_props))));
  if (!required.empty()) parameters.emplace_back("required", Json(std::move(req)));

  JsonObject fn;
  fn.emplace_back("name", Json(std::string(name)));
  fn.emplace_back("description", Json(std::string(description)));
  fn.emplace_back("parameters", Json(JsonObject(std::move(parameters))));
  JsonObject entry;
  entry.emplace_back("type", Json(std::string("function")));
  entry.emplace_back("function", Json(JsonObject(std::move(fn))));
  return Json(JsonObject(std::move(entry)));
}

Json Field(const char* type, const char* description) {
  JsonObject o;
  o.emplace_back("type", Json(std::string(type)));
  o.emplace_back("description", Json(std::string(description)));
  return Json(JsonObject(std::move(o)));
}

}  // namespace

Json JobsTool::OutputDeclaration() {
  // index.ts:433-441 原文。
  //   name        'job_output'
  //   description 'Read a background job: output since the previous read for stream jobs,
  //                or the result of a finished final-output job.'
  //   job_id      'Job id returned by the tool that started the background work.'
  //   wait        'Block until the job finishes or the timeout expires; a timed-out wait
  //                leaves the job running. Defaults to false.'
  //   timeout_ms  'Max wait in milliseconds with wait: true. Defaults to and is capped by configuration.'
  JsonObject properties;
  properties.emplace_back(
      "job_id", Field("string", "Job id returned by the tool that started the background work."));
  properties.emplace_back(
      "wait",
      Field("boolean",
            "Block until the job finishes or the timeout expires; a timed-out wait leaves the "
            "job running. Defaults to false."));
  properties.emplace_back(
      "timeout_ms",
      Field("number",
            "Max wait in milliseconds with wait: true. Defaults to and is capped by configuration."));
  return Declaration(
      "job_output",
      "Read a background job: output since the previous read for stream jobs, or the result of a "
      "finished final-output job.",
      std::move(properties), {"job_id"});
}

Json JobsTool::ListDeclaration() {
  // index.ts:548-550 原文：parameters 是空对象 {}。
  return Declaration(
      "job_list",
      "List your background jobs (running and finished) with their ids, kinds, and statuses.",
      JsonObject{}, {});
}

Json JobsTool::KillDeclaration() {
  // index.ts:570-575 原文。
  JsonObject properties;
  properties.emplace_back(
      "job_id", Field("string", "Job id returned by the tool that started the background work."));
  properties.emplace_back(
      "reason",
      Field("string",
            "Optional short reason, recorded in the log and forwarded to the job."));
  return Declaration("job_kill", "Request cancellation of a running background job.",
                     std::move(properties), {"job_id"});
}

// ---------------------------------------------------------------- 错误码翻译

ErrorCode JobToolErrorCode(const ToolResult& result) {
  const std::string code = result.meta.is_object() ? result.meta.get_string("code") : std::string();
  if (code == "invalid-arguments") return ErrorCode::kArgumentsInvalid;
  if (code == "job/not-found") return ErrorCode::kNotFound;
  if (code == "job/host-unavailable") return ErrorCode::kGatewayInternal;
  return ErrorCode::kGatewayInternal;
}

}  // namespace dsh::tools