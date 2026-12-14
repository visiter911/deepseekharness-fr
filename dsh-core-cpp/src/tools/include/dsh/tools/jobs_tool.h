// SPDX-License-Identifier: Apache-2.0
// src/tools/include/dsh/tools/jobs_tool.h —— 原版 dsh-tool-jobs 的三个面向模型工具。
//
// 原版位置：node_modules/@deepseek-ai/dsh-tool-jobs/src/index.ts
//   * job_output 注册点 :432-545（defineTool name/description/parameters :433-441、
//     output.schema/render :443-457、execute :458-543、presentCall :544）
//   * job_list   注册点 :547-567（description :549、parameters {} :550、render :555-561、
//     execute :562-565）
//   * job_kill   注册点 :569-612（description :571、parameters :572-575、render :590-595、
//     execute :597-610）
// 输出渲染（状态行、列表行、增量正文）在同包 src/render.ts：
//   * publicJob      render.ts:38-49
//   * statusLine     render.ts:56-60
//   * renderModelDelta（stdout，然后一个 [stderr] 段）render.ts:75-84
//   * 正文/状态行的拼接顺序见 index.ts:232-238（readBody）、:452-456（job_output render）
//
// 为什么这三个工具必须由内核原生实现（与 web/生图同一条理由）：
//   桌面插件宿主有 ctx.jobs 服务与 ctx.tools 注册面；手机插件宿主（QuickJS）只有
//   node:path / node:url 两个 shim，没有 jobs 服务，插件包也装不起来。所以工具层
//   必须落在内核里。
//
// 本内核的作业数据在 src/core/agent_ops.cc 的匿名命名空间（JobRecord / g_jobs），
// 工具层看不到它，因此这里只定义**端口**（JobHost），由装配层（agent_ops.cc 的
// EngineJobHost）实现；工具层负责原版的全部模型可见语义：
//   * 三份 schema / description 逐字照抄；
//   * job_list / job_output / job_kill 的输出文案逐字照抄；
//   * job_output 的**消费式增量读取**（原版游标在 registry 里，这里在游标表里，
//     语义等价：每次读取把游标推进到当前末尾，下次只给新增字节）；
//   * wait / timeout_ms 的有界等待（原版是 Promise + AbortSignal，内核没有异步
//     作业句柄，只能轮询端口；轮询间隔与上限见下面的常量）。
//
// 与原版的**已知差距**（全部在报告里列明，不在这里偷偷补齐）：
//   1) 原版 job_output 的 wait 会被「用户 steer」提前打断（index.ts:484-522，
//      依赖 agent/inbox/inserted 与 user 来源消息）。内核的 call_tool 没有这条
//      信号，本实现只做「作业结算 / 超时」两种结束，无法复刻 steer 分支。
//   2) 原版 read 的 chunks 带 channel 与 gapBefore 标记、还能带一次性的 outcome.result
//      （types.ts:216-225）。内核的作业是 shell/pwsh，生产者从不设 result
//      （原版 background.ts:54-65 也只给 status/detail），所以本端口不设 result 字段；
//      gapBefore 在内核没有产生者（输出要么整段追加、要么被尾部上限截断），
//      只有 lossy 一种丢失情形（见下）。
//   3) 原版 ring 超限丢**最旧**的头部并报 lossy（index.ts:84-87 的契约说明）；
//      内核 ShellTool 的单流上限是 1 MiB 且丢**最新**的尾部
//      （src/tools/shell.cc:44-45、:534-539 AppendCapped）。端口只能报
//      「游标大于当前正文长度」这一种 lossy（真实发生概率极低），尾部截断
//      无法用 lossy 表达 —— 这是内核数据面的差距，不是工具层的取舍。
//   4) 原版在作业结算时给业主发「完成通知」（createUserMessage + inbox，
//      index.ts:370-411；系统提示的承诺句是 dsh-tool-jobs/lib/index.js:298 的
//      "You are notified in-session when a job finishes"），job_output 还会撤回
//      尚未读到的通知（:527-533）。
//      内核的 AgentLoop 没有「向运行中的会话注入一条 user 消息」的通道
//      （loop/agent_loop.cc 的 step 循环只消费用户 prompt），所以本实现没有
//      完成通知；模型只能显式 poll job_output / job_list 去收。
//      口径校正（task-118）：内核的系统提示**从来没有**承诺通知（旧代码 build
//      的 fallback 段是 "poll job/list" 型，不是通知型），所以这是**能力缺口**，
//      不是「承诺了兑现不了」。现在的提示已明确写成 "You are not notified when
//      a job finishes; poll job_list yourself"。这一条要补，得先在 AgentLoop 开
//      一条注入通道，不在工具层范围内。
#pragma once

#include <cstdint>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/tools/fs_tools.h"

namespace dsh::tools {

// ---------------------------------------------------------------- 等待语义常量
//
// 逐条对齐原版 index.ts:68-74 的 Config 默认值：
//   waitTimeoutMs    默认 30_000（:69）
//   maxWaitTimeoutMs 硬上限 600_000（:70，:506 的 Math.min 会夹到它）
inline constexpr std::int64_t kJobsWaitTimeoutMs = 30000;
inline constexpr std::int64_t kJobsMaxWaitTimeoutMs = 600000;
// 内核没有作业结算回调，只能按固定间隔问端口。25ms 是「够快但不空转」的取值：
// 一次 wait 上限 10 分钟最坏 24000 次端口调用，端口实现必须便宜（只读内存 + 轮询 shell）。
inline constexpr std::int64_t kJobsWaitPollIntervalMs = 25;

// ---------------------------------------------------------------- 模型可见投影
//
// 对齐原版 PUBLIC_JOB_SCHEMA（index.ts:77-93）：id / kind / label / status /
// detail? / startedAt / finishedAt?。owner 与 output 坐标不上模型面。
struct JobSnapshot {
  std::string id;
  std::string kind;
  std::string label;
  /// running | stopping | completed | killed | failed（view.ts:19）。
  std::string status;
  /// 终态原因（原版 JobView.detail，view.ts:83-84）；没有就不设。
  bool has_detail = false;
  std::string detail;
  /// 原版是 epoch ms（view.ts:85-88）。
  std::int64_t started_at = 0;
  bool has_finished_at = false;
  std::int64_t finished_at = 0;
};

/// 一次端口的**非消费式**读取：累计输出 + 当前投影。
///
/// 为什么是非消费式：模型游标属于「工具面」的状态（原版 registry 替工具记着），
/// 内核的作业记录里没有它，若放进 core 就得给 JobRecord 加字段；放在工具层既
/// 不改数据面，也让「同一个作业被多次 job_output」的增量语义集中在一处可测。
struct JobCumulative {
  /// 累计 stdout / stderr（各自从进程启动算起，不裁剪）。
  std::string stdout_text;
  std::string stderr_text;
  /// 端口自己判定「模型游标已经落在保留窗口之前」。内核目前恒为 false。
  bool lossy = false;
  /// 原版 JobView.output.spillPaths（view.ts:89-98）；内核不落 spill 文件，恒空。
  std::vector<std::string> spill_paths;
  JobSnapshot job;
};

/// 工具层对装配层的唯一依赖：三个操作，全部按「调用方会话」做归属围栏。
///
/// 实现约定（原版 jobs-local 的可见语义，src/index.ts:408-425）：
///   * List：只回「调用方自己的作业 + 无主作业」，按注册顺序；
///   * Read/Kill：不属于调用方的作业必须报 JOB_FOREIGN_SESSION 的文案
///     `job <id> belongs to another session`，查不到报 `unknown job <id>`
///     （原版 error 文案：dsh-jobs-local/src/index.ts:411、:423）；
///   * 这些失败用 Status 的 message 原样交给工具层，工具层加 "Error: " 前缀
///     （原版 pipeline.ts:719-726 的 toolErrorResult 就是 `Error: ${message}`）。
///
/// 实现方还必须把两个数据面差距在端口里按原版口径补齐（否则工具输出是错的）：
///   * 非零退出码在原版是 **completed + detail "exit code: N"**，不是 failed
///     （dsh-tool-bash/src/background.ts:54-65、render.ts:59-61）；
///   * 被 kill 的任务 detail 用 `killed before exit`（原版拿不到信号名时的兜底，
///     background.ts:60-62）。
class JobHost {
 public:
  virtual ~JobHost() = default;

  /// 列出调用方可见的作业（原版 JobRegistry.list）。
  virtual Status List(const std::string& session_id,
                      std::vector<JobSnapshot>* out) = 0;

  /// 读一次累计输出与当前投影（原版 JobRegistry.get + ring 的累计视图）。
  virtual Status Read(const std::string& session_id, const std::string& job_id,
                      JobCumulative* out) = 0;

  /// 请求取消（原版 JobRegistry.kill）。
  /// @param requested 输出：true = 本次真的发了取消；false = 作业已结算。
  /// @param out 输出：结算前后都必须是当前投影。
  virtual Status Kill(const std::string& session_id, const std::string& job_id,
                      const std::string& reason, bool* requested,
                      JobSnapshot* out) = 0;
};

/// job_output / job_list / job_kill 的宿主侧实现。
///
/// 调用约定：传给 Run* 的 session_id 是「发起这次工具调用的会话」，引擎的
/// call_tool 已经持有它（与 shell/pwsh 分支同源）；JobHost 用它做归属围栏。
class JobsTool final {
 public:
  /// 接管 host 的生命周期（端口实现通常是装配层的一个适配器）。
  explicit JobsTool(std::unique_ptr<JobHost> host);
  ~JobsTool();

  JobsTool(const JobsTool&) = delete;
  JobsTool& operator=(const JobsTool&) = delete;

  /// job_output。args {job_id, wait?, timeout_ms?}。
  /// 失败（参数非法 / 查无此作业 / 越权）一律 ToolResult{ok=false, text="Error: …"}。
  ToolResult RunOutput(const std::string& session_id, const Json& args);

  /// job_list。args {}（忽略任何多余字段，与原版 parameters:{} 一致）。
  ToolResult RunList(const std::string& session_id, const Json& args);

  /// job_kill。args {job_id, reason?}。
  ToolResult RunKill(const std::string& session_id, const Json& args);

  // ---- 声明（OpenAI function 形状）----
  // 逐字对齐原版 defineTool 的 name/description/parameters（index.ts:433-441 /
  // :548-550 / :570-575）。引擎 list_tools 直接 push_back 这三个。
  static Json OutputDeclaration();
  static Json ListDeclaration();
  static Json KillDeclaration();

  // ---- 渲染（纯函数，逐字对齐原版 output.render）----
  /// render.ts:56-60：`[status: <status>]` 或 `[status: <status>, <detail>]`。
  static std::string RenderStatusLine(const JobSnapshot& job);
  /// index.ts:555-560：空表 `(no background jobs)`，否则
  /// `<id> [<kind>] <status> — <label>` 按行拼接。
  static std::string RenderList(const std::vector<JobSnapshot>& jobs);
  /// index.ts:453-455：正文空则 `(no new output)`，再接状态行（必要时补换行）。
  static std::string RenderOutputText(const std::string& body,
                                     const JobSnapshot& job);
  /// index.ts:590-595。
  static std::string RenderKill(bool already_finished, const JobSnapshot& job);

  /// 清空模型游标（只给探针/测试用；正常运行不需要）。
  void ResetCursors();

 private:
  /// 每个作业的模型游标：两个流的已消费字节数（原版 ring.modelCursor 的等价物）。
  struct Cursor {
    std::size_t stdout_at = 0;
    std::size_t stderr_at = 0;
  };

  /// 消费式读取：算增量、推进游标、渲染成模型正文（原版 readBody 的 delta 部分）。
  /// @param job 输出：读取时的投影（渲染状态行要用）。
  Status ConsumeDelta(const std::string& session_id, const std::string& job_id,
                      std::string* text, JobSnapshot* job);

  /// wait=true 时的有界轮询：结算或超时即返回当前投影（不消费输出）。
  Status WaitForSettle(const std::string& session_id, const std::string& job_id,
                       std::int64_t timeout_ms, JobSnapshot* job);

  std::string CursorKey(const std::string& session_id,
                        const std::string& job_id) const;

  std::unique_ptr<JobHost> host_;
  std::mutex mu_;
  std::map<std::string, Cursor> cursors_;
};

/// ToolResult.meta.code -> ErrorCode。
///
/// 引擎的 call_tool 必须把失败折成非 ok 的 Status（AgentLoop 才会把它标成
/// isError 并把 text 原样交给模型，见 src/loop/agent_loop.cc:688-708），
/// 所以接线时用这个函数翻译错误码；模型看到的仍然只有 text。
ErrorCode JobToolErrorCode(const ToolResult& result);

}  // namespace dsh::tools