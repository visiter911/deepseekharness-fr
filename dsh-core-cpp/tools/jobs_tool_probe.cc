// SPDX-License-Identifier: Apache-2.0
// tools/jobs_tool_probe.cc —— job_output / job_list / job_kill 工具层的桌面探针。
//
// 不碰 App、不连网、不起 Engine：只把 JobsTool 接到一个**假的 JobHost**（内存里
// 维护作业表），逐条验证原版语义。这样能把「工具层」与「内核作业数据面」
// （agent_ops.cc 的 JobRecord / EngineJobHost）分开测 —— 后者由真机探针覆盖。
//
// 覆盖（任务验收要求的三项全在其中）：
//   [A] job_list   空表 / 非空表的逐字渲染（index.ts:555-560）
//   [B] job_output 首次读全量、第二次读增量（"output since the previous read"）、
//                  再追加后只给新增、空增量给 "(no new output)"（index.ts:452-456）
//   [C] job_kill   运行中 -> "requested cancellation of ..."、
//                  已结算 -> "job <id> had already finished [status: ...]"
//                  （index.ts:590-595）
//   [D] 错误文案   job_id 空/缺失、timeout_ms<=0、未知作业（原版
//                  "invalid arguments: …" 与 "unknown job <id>"，见
//                  dsh-tools/src/schema.ts:461-471、dsh-jobs-local/src/index.ts:411）
//   [E] 声明逐字   三条 description / parameters（index.ts:433-441/548-550/570-575）
//   [F] 等待       wait=true 超时返回 running（不是错误）、结算前跑完返回终态
//
// 构建/运行（桌面 MSVC，见 tools/build_jobs_tool_probe.ps1）：
//   powershell -File tools/build_jobs_tool_probe.ps1           # 只编
//   ...\build-msvc\jobs_tool_probe.exe                       # 编 + 跑
#include <chrono>
#include <cstdio>
#include <map>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/tools/jobs_tool.h"

namespace {

using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::Status;
using dsh::tools::JobCumulative;
using dsh::tools::JobHost;
using dsh::tools::JobsTool;
using dsh::tools::JobSnapshot;
using dsh::tools::ToolResult;

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

void CheckEq(const std::string& actual, const std::string& expected, const std::string& what) {
  const bool ok = actual == expected;
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) {
    std::printf("        expected: %s\n", expected.c_str());
    std::printf("        actual  : %s\n", actual.c_str());
    ++g_failures;
  }
}

/// 假端口：内存作业表，语义照 jobs-local（归属围栏、unknown job 文案逐字）。
class FakeJobHost final : public JobHost {
 public:
  struct Entry {
    JobSnapshot job;
    std::string stdout_text;
    std::string stderr_text;
    bool owner_set = false;
    std::string owner;
  };

  std::map<std::string, Entry> jobs;

  Entry* Find(const std::string& id) {
    const auto it = jobs.find(id);
    return it == jobs.end() ? nullptr : &it->second;
  }

  /// 原版 jobs-local/src/index.ts:408-425 的两句文案。
  Status Veto(const Entry& entry, const std::string& caller) {
    if (entry.owner_set && entry.owner != caller) {
      return Status::Error(dsh::ErrorCode::kForbidden,
                           "job " + entry.job.id + " belongs to another session");
    }
    return Status();
  }

  Status List(const std::string& session_id, std::vector<JobSnapshot>* out) override {
    for (const auto& kv : jobs) {
      if (kv.second.owner_set && kv.second.owner != session_id) continue;
      out->push_back(kv.second.job);
    }
    return Status();
  }

  Status Read(const std::string& session_id, const std::string& job_id,
              JobCumulative* out) override {
    Entry* entry = Find(job_id);
    if (entry == nullptr) {
      return Status::Error(dsh::ErrorCode::kNotFound, "unknown job " + job_id);
    }
    const Status veto = Veto(*entry, session_id);
    if (!veto.ok()) return veto;
    out->stdout_text = entry->stdout_text;
    out->stderr_text = entry->stderr_text;
    out->lossy = false;
    out->spill_paths.clear();
    out->job = entry->job;
    return Status();
  }

  Status Kill(const std::string& session_id, const std::string& job_id,
              const std::string& reason, bool* requested,
              JobSnapshot* out) override {
    Entry* entry = Find(job_id);
    if (entry == nullptr) {
      return Status::Error(dsh::ErrorCode::kNotFound, "unknown job " + job_id);
    }
    const Status veto = Veto(*entry, session_id);
    if (!veto.ok()) return veto;
    const bool live = entry->job.status == "running" || entry->job.status == "stopping";
    if (live) {
      // 原版 killJob 先请求取消再置 stopping，最终由生产者结算 killed
      // （jobs-local/src/index.ts:495-505）；这里模拟「立刻结算」这一最常见路径。
      entry->job.status = "killed";
      entry->job.has_detail = true;
      entry->job.detail = reason.empty() ? std::string("killed before exit")
                                         : ("killed before exit; " + reason);
      entry->job.has_finished_at = true;
      entry->job.finished_at = entry->job.started_at + 5;
      *requested = true;
    } else {
      *requested = false;
    }
    *out = entry->job;
    return Status();
  }
};

FakeJobHost* g_host = nullptr;

std::unique_ptr<JobsTool> MakeTool() {
  auto host = std::make_unique<FakeJobHost>();
  g_host = host.get();
  return std::make_unique<JobsTool>(std::move(host));
}

FakeJobHost::Entry MakeJob(const std::string& id, const std::string& command,
                           const std::string& status) {
  FakeJobHost::Entry entry;
  entry.job.id = id;
  entry.job.kind = "shell";
  entry.job.label = command;
  entry.job.status = status;
  entry.job.started_at = 1700000000000LL;
  if (status != "running" && status != "stopping") {
    entry.job.has_finished_at = true;
    entry.job.finished_at = 1700000002000LL;
  }
  return entry;
}

Json JobIdArgs(const std::string& id) {
  JsonObject o;
  o.emplace_back("job_id", Json(id));
  return Json(JsonObject(std::move(o)));
}

// ---------------------------------------------------------------- [A] job_list

void TestList(JobsTool* tool) {
  std::printf("[A] job_list\n");
  {
    const ToolResult r = tool->RunList("s1", Json(JsonObject{}));
    Check(r.ok, "empty list ok");
    CheckEq(r.text, "(no background jobs)", "empty list text");
  }
  {
    g_host->jobs["job-1"] = MakeJob("job-1", "npm run build", "running");
    g_host->jobs["job-1"].owner_set = true;
    g_host->jobs["job-1"].owner = "s1";
    g_host->jobs["job-2"] = MakeJob("job-2", "sleep 5", "completed");
    g_host->jobs["job-2"].owner_set = true;
    g_host->jobs["job-2"].owner = "s1";
    g_host->jobs["job-2"].job.has_detail = true;
    g_host->jobs["job-2"].job.detail = "exit code: 0";
    const ToolResult r = tool->RunList("s1", Json(JsonObject{}));
    Check(r.ok, "non-empty list ok");
    // 原版 index.ts:559 的行格式，分隔符是 U+2014（em dash）。
    CheckEq(r.text,
            "job-1 [shell] running \xE2\x80\x94 npm run build\n"
            "job-2 [shell] completed \xE2\x80\x94 sleep 5",
            "non-empty list text");
    const Json* rows = r.meta.find("jobs");
    Check(rows != nullptr && rows->is_array() && rows->array().size() == 2, "meta.jobs has 2 rows");
  }
  {
    // 归属围栏：别人的作业不出现在列表里（jobs-local list 的 owner 过滤）。
    g_host->jobs["job-3"] = MakeJob("job-3", "other session work", "running");
    g_host->jobs["job-3"].owner_set = true;
    g_host->jobs["job-3"].owner = "s2";
    const ToolResult r = tool->RunList("s1", Json(JsonObject{}));
    Check(r.text.find("job-3") == std::string::npos, "foreign job hidden from list");
    g_host->jobs.erase("job-3");
  }
}

// ---------------------------------------------------------------- [B] job_output

void TestOutput(JobsTool* tool) {
  std::printf("[B] job_output\n");
  g_host->jobs["job-out"] = MakeJob("job-out", "echo hi", "running");
  g_host->jobs["job-out"].stdout_text = "line1\n";
  g_host->jobs["job-out"].stderr_text = "warn\n";
  {
    const ToolResult r = tool->RunOutput("s1", JobIdArgs("job-out"));
    Check(r.ok, "first read ok");
    // render.ts:75-84：stdout 在前（已带换行所以不加分隔符），再一段 [stderr]。
    // render.ts:75-84 的 body 以 stderr 段落收尾（err 自带换行），index.ts:453-455
    // 见到正文已带换行就不再补，所以状态行紧接在 warn 的换行之后。
    CheckEq(r.text, "line1\n[stderr]\nwarn\n[status: running]",
            "first read gives cumulative stdout+stderr then status line");
    const Json* body = r.meta.find("text");
    Check(body != nullptr && body->as_string() == "line1\n[stderr]\nwarn\n",
          "meta.text is the delta body");
  }
  {
    // 没有新输出：正文空 -> "(no new output)"（index.ts:453）。
    const ToolResult r = tool->RunOutput("s1", JobIdArgs("job-out"));
    Check(r.ok, "second read ok");
    CheckEq(r.text, "(no new output)\n[status: running]", "second read has no new output");
  }
  {
    // 追加后只给新增字节（"output since the previous read"）。
    g_host->jobs["job-out"].stdout_text += "line2\n";
    const ToolResult r = tool->RunOutput("s1", JobIdArgs("job-out"));
    CheckEq(r.text, "line2\n[status: running]", "incremental read gives only new bytes");
  }
  {
    // 结算后：状态行带 detail（render.ts:56-60）。
    g_host->jobs["job-out"].job.status = "completed";
    g_host->jobs["job-out"].job.has_detail = true;
    g_host->jobs["job-out"].job.detail = "exit code: 0";
    g_host->jobs["job-out"].job.has_finished_at = true;
    g_host->jobs["job-out"].job.finished_at = 1700000002000LL;
    const ToolResult r = tool->RunOutput("s1", JobIdArgs("job-out"));
    CheckEq(r.text, "(no new output)\n[status: completed, exit code: 0]",
            "settled status line carries detail");
    const Json* job = r.meta.find("job");
    Check(job != nullptr && job->get_string("status") == "completed" &&
              job->get_int64("finishedAt") == 1700000002000LL,
          "meta.job is the PublicJobSnapshot");
  }
  {
    // 增量游标按 (session, job) 隔离：换一个会话读同一个无主作业应拿到全量。
    const ToolResult r = tool->RunOutput("s2", JobIdArgs("job-out"));
    Check(r.text.find("line1") == 0, "cursor is per (session, job)");
  }
}

// ---------------------------------------------------------------- [C] job_kill

void TestKill(JobsTool* tool) {
  std::printf("[C] job_kill\n");
  g_host->jobs["job-live"] = MakeJob("job-live", "sleep 100", "running");
  g_host->jobs["job-live"].owner_set = true;
  g_host->jobs["job-live"].owner = "s1";
  {
    JsonObject args;
    args.emplace_back("job_id", Json(std::string("job-live")));
    args.emplace_back("reason", Json(std::string("user asked")));
    const ToolResult r = tool->RunKill("s1", Json(JsonObject(std::move(args))));
    Check(r.ok, "kill live ok");
    CheckEq(r.text, "requested cancellation of job job-live", "kill live text");
    Check(r.meta.get_string("outcome") == "cancellation-requested", "kill live outcome");
  }
  {
    const ToolResult r = tool->RunKill("s1", JobIdArgs("job-live"));
    Check(r.ok, "kill settled ok");
    CheckEq(r.text,
            "job job-live had already finished [status: killed, killed before exit; user asked]",
            "kill already-finished text");
    Check(r.meta.get_string("outcome") == "already-finished", "kill settled outcome");
  }
  {
    const ToolResult r = tool->RunKill("s1", JobIdArgs("no-such-job"));
    Check(!r.ok, "kill unknown fails");
    CheckEq(r.text, "Error: unknown job no-such-job", "kill unknown text");
  }
}

// ---------------------------------------------------------------- [D] 错误文案

void TestErrors(JobsTool* tool) {
  std::printf("[D] error texts\n");
  {
    const ToolResult r = tool->RunOutput("s1", Json(JsonObject{}));
    Check(!r.ok, "missing job_id fails");
    CheckEq(r.text,
            "Error: invalid arguments: invalid job_id: expected a non-empty string, got undefined",
            "missing job_id text");
  }
  {
    const ToolResult r = tool->RunOutput("s1", JobIdArgs(""));
    CheckEq(r.text,
            "Error: invalid arguments: invalid job_id: expected a non-empty string, got \"\"",
            "empty job_id text");
  }
  {
    JsonObject args;
    args.emplace_back("job_id", Json(std::string("job-out")));
    args.emplace_back("timeout_ms", Json(static_cast<std::int64_t>(0)));
    const ToolResult r = tool->RunOutput("s1", Json(JsonObject(std::move(args))));
    Check(!r.ok, "timeout_ms=0 fails");
    CheckEq(r.text,
            "Error: invalid arguments: invalid timeout_ms: expected a positive number of "
            "milliseconds, got 0",
            "timeout_ms=0 text");
  }
  {
    JsonObject args;
    args.emplace_back("job_id", Json(std::string("job-out")));
    args.emplace_back("timeout_ms", Json(std::string("soon")));
    const ToolResult r = tool->RunOutput("s1", Json(JsonObject(std::move(args))));
    Check(!r.ok, "non-numeric timeout_ms fails");
    CheckEq(r.text,
            "Error: invalid arguments: invalid timeout_ms: expected a positive number of "
            "milliseconds, got \"soon\"",
            "timeout_ms type text");
  }
}

// ---------------------------------------------------------------- [E] 声明逐字

void TestDeclarations() {
  std::printf("[E] declarations\n");
  {
    const Json d = JobsTool::OutputDeclaration();
    const Json* fn = d.find("function");
    Check(fn != nullptr && fn->get_string("name") == "job_output", "job_output name");
    CheckEq(fn == nullptr ? std::string() : fn->get_string("description"),
            "Read a background job: output since the previous read for stream jobs, or the "
            "result of a finished final-output job.",
            "job_output description verbatim");
    const Json* params = fn == nullptr ? nullptr : fn->find("parameters");
    const Json* props = params == nullptr ? nullptr : params->find("properties");
    Check(props != nullptr && props->find("job_id") != nullptr && props->find("wait") != nullptr &&
              props->find("timeout_ms") != nullptr,
          "job_output has job_id/wait/timeout_ms");
    const Json* req = params == nullptr ? nullptr : params->find("required");
    Check(req != nullptr && req->is_array() && req->array().size() == 1 &&
              req->array()[0].as_string() == "job_id",
          "job_output requires job_id only");
  }
  {
    const Json d = JobsTool::ListDeclaration();
    const Json* fn = d.find("function");
    Check(fn != nullptr && fn->get_string("name") == "job_list", "job_list name");
    CheckEq(fn == nullptr ? std::string() : fn->get_string("description"),
            "List your background jobs (running and finished) with their ids, kinds, and "
            "statuses.",
            "job_list description verbatim");
    const Json* params = fn == nullptr ? nullptr : fn->find("parameters");
    const Json* props = params == nullptr ? nullptr : params->find("properties");
    Check(props != nullptr && props->is_object() && props->object().empty(),
          "job_list parameters is an empty object");
  }
  {
    const Json d = JobsTool::KillDeclaration();
    const Json* fn = d.find("function");
    Check(fn != nullptr && fn->get_string("name") == "job_kill", "job_kill name");
    CheckEq(fn == nullptr ? std::string() : fn->get_string("description"),
            "Request cancellation of a running background job.",
            "job_kill description verbatim");
    const Json* params = fn == nullptr ? nullptr : fn->find("parameters");
    const Json* props = params == nullptr ? nullptr : params->find("properties");
    Check(props != nullptr && props->find("job_id") != nullptr && props->find("reason") != nullptr,
          "job_kill has job_id/reason");
  }
}

// ---------------------------------------------------------------- [F] wait

void TestWait(JobsTool* tool) {
  std::printf("[F] job_output wait\n");
  g_host->jobs["job-slow"] = MakeJob("job-slow", "sleep 5", "running");
  g_host->jobs["job-slow"].owner_set = true;
  g_host->jobs["job-slow"].owner = "s1";
  {
    // 超时：作业没结算 -> 正常结果（不是错误），状态行仍是 running。
    // 原版 index.ts:435-436 的注释：超时返回 job state 而不是 TOOL_TIMEOUT 错误。
    JsonObject args;
    args.emplace_back("job_id", Json(std::string("job-slow")));
    args.emplace_back("wait", Json(true));
    args.emplace_back("timeout_ms", Json(static_cast<std::int64_t>(60)));
    const auto start = std::chrono::steady_clock::now();
    const ToolResult r = tool->RunOutput("s1", Json(JsonObject(std::move(args))));
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
                             std::chrono::steady_clock::now() - start)
                             .count();
    Check(r.ok, "wait timeout is not an error");
    Check(r.text.find("[status: running]") != std::string::npos,
          "wait timeout returns the running status line");
    Check(elapsed >= 50, "wait actually waited (>=50ms)");
    std::printf("        waited %lld ms\n", static_cast<long long>(elapsed));
  }
  {
    // 结算先到：wait 在该作业结算后立刻返回终态。
    std::thread settler([] {
      std::this_thread::sleep_for(std::chrono::milliseconds(80));
      FakeJobHost::Entry* entry = g_host->Find("job-slow");
      if (entry != nullptr) {
        entry->job.status = "completed";
        entry->job.has_detail = true;
        entry->job.detail = "exit code: 0";
        entry->job.has_finished_at = true;
        entry->job.finished_at = 1700000003000LL;
      }
    });
    JsonObject args;
    args.emplace_back("job_id", Json(std::string("job-slow")));
    args.emplace_back("wait", Json(true));
    args.emplace_back("timeout_ms", Json(static_cast<std::int64_t>(5000)));
    const auto start = std::chrono::steady_clock::now();
    const ToolResult r = tool->RunOutput("s1", Json(JsonObject(std::move(args))));
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
                             std::chrono::steady_clock::now() - start)
                             .count();
    settler.join();
    Check(r.ok, "wait settle ok");
    Check(r.text.find("[status: completed, exit code: 0]") != std::string::npos,
          "wait returns the settled status line");
    Check(elapsed < 1000, "wait returned as soon as the job settled");
  }
}

}  // namespace

int main() {
  std::unique_ptr<JobsTool> tool = MakeTool();
  std::printf("jobs_tool_probe: job_output / job_list / job_kill 工具层\n");
  TestList(tool.get());
  TestOutput(tool.get());
  TestKill(tool.get());
  TestErrors(tool.get());
  TestDeclarations();
  TestWait(tool.get());
  if (g_failures == 0) {
    std::printf("ALL PASS\n");
    return 0;
  }
  std::printf("%d FAILURE(S)\n", g_failures);
  return 1;
}