// SPDX-License-Identifier: Apache-2.0
// src/schedule/include/dsh/schedule/store.h —— 定时任务实体与存储。
//
// 设计约束：
//   * 字段用 snake_case 承载，只在 Task::ToJson 一处翻成 wire 的 camelCase，
//     避免各端点各自拼键名（键名是协议的一部分，只能有一个出口）；
//   * 时间是毫秒整数，原因是排序、比较、落盘都用它；ISO 8601 只在 wire 边界出现，
//     所以格式化/解析也集中在本模块；
//   * 落盘是整表一个 JSON：任务量小（人手工建的提醒），原子替换比追加日志更好维护；
//   * 不用异常跨边界：文件系统的 error_code 重载一律显式检查。
#pragma once

#include <cstdint>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh::schedule {

/// 一条定时任务。字段与 wire 的 ScheduleCatalogEntry 一一对应，
/// 一部分只在特定 kind 下有意义（见 ToJson 的分支）。
struct Task {
  std::string id;        ///< 'schedule-<uuid>'
  std::string kind;      ///< after / at / every / daily / weekly
  std::string title;     ///< trim 后非空，≤120 字符
  std::string prompt;    ///< trim 后非空
  std::int64_t after_seconds = 0;  ///< kind=after 时的延迟
  std::int64_t every_seconds = 0;  ///< kind=every 时的周期
  std::string time;      ///< 'HH:MM'，daily/weekly
  std::string time_zone; ///< IANA 名或固定偏移，daily/weekly
  std::vector<int> weekdays;  ///< 1=周一 .. 7=周日，weekly
  std::string expression;     ///< 仅 cron，本实现不产生
  std::string rrule;          ///< 仅 rrule，本实现不产生
  /// 投递目的地。三种取值与原版 dsh-schedule/src/types.ts:352-373 的 ScheduleTarget 对应：
  ///   'session'  每次触发都投给同一个已存在的会话（wire 里的 this_session 在
  ///              dsh-tool-schedule/src/index.ts:330 被翻译成这个值，落盘没有 this_session）
  ///   'new_once' 原版语义 = 创建时预留一个 sessionId，第一次触发创建它、之后都投给它
  ///   'new'      每次触发新开一个会话
  /// 字段缺失（请求没给 target、或旧记录没有 target）时的缺省是 'new_once'，
  /// 依据 dsh-schedule/src/index.ts:389 与 dsh-schedule/src/storage.ts:87。
  std::string target_kind;
  /// 预留/绑定的会话 id。
  ///
  ///   'session'  已存在的绑定会话；
  ///   'new_once' 创建时预留的会话 id（原版 dsh-schedule/src/index.ts:635 的
  ///              session-<uuid>，旧记录由 storage.ts:58-60 的
  ///              session-schedule-<sha256(task id)> 补）。触发时优先激活它，
  ///              激活不到才用它作为新会话的 id 创建；
  ///   'new'      恒为空（每次触发新开一个，不预留）。
  std::string target_session_id;
  std::string status;           ///< 'active' | 'paused' | 'ended'
  std::int64_t scheduled_at_ms = 0;  ///< 下一次触发（UTC 毫秒）
  std::int64_t created_at_ms = 0;
  std::int64_t updated_at_ms = 0;
  std::vector<std::string> involved_session_ids;  ///< wire: involvedSessionIds

  /// 序列化为 wire 形状的对象（时间戳 ISO 8601 毫秒 + Z）。
  Json ToJson() const;
};

/// 一次投递的会话计划。
///
/// 只复刻原版 dsh-schedule/src/runtime.ts:417-451 resolveTarget 里**不碰会话表**的
/// 那部分判断：用哪个会话 id、要不要用这个 id 创建、投递后要不要把 target 固化。
/// 会话是否真的存在由装配层（Engine）查，所以本结构是纯数据、可单测。
struct DeliveryPlan {
  /// 本次投递要用（必要时创建）的会话 id。
  std::string session_id;
  /// true 表示这个 id 可能还没有会话：找不到就用它来创建（原版 :437-447 先
  /// activate 预留会话，激活不到才 createAgent(sessionId)）。false 表示必须已存在。
  bool create_if_missing = false;
  /// true 表示投递成功后要把 new_once 固化成 session 绑定
  /// （原版 runtime.ts:389-405 的 delivered()）。
  bool bind_after_delivery = false;
};

/// 解析一条任务的投递计划（原版的三种 target 语义）：
///   session  -> 绑定会话 id；必须已存在（create_if_missing=false）；
///   new_once -> 创建时预留的 id（记录里缺 id 的极端情况现生成一个），
///               找不到会话就用这个 id 创建；首次投递成功后固化；
///   new      -> 每次一个新的随机 id，找不到就创建，不固化。
DeliveryPlan PlanDelivery(const Task& task);

/// 渲染一条提醒的模型可见文本。
///
/// 逐字复刻原版 dsh-schedule/src/domain.ts:1151-1169 的 renderReminderFraming：
///   '[SCHEDULE REMINDER]'
///   'This is a scheduled message from the user'
///   'schedule_id_json: '<JSON.stringify(id)>
///   'occurrence_at: '<ISO8601 毫秒 Z>
///   'reminder_prompt_json: '<JSON.stringify(prompt)>
/// 为什么必须包这一层：原版靠它把「这是定时消息、不是用户新说的话」告诉模型，
/// 并让 schedule_id_json / reminder_prompt_json 里的用户文本以 JSON 转义出现
/// （防提示注入）。本内核早期直接把 task.prompt 当用户消息，模型无法区分
/// 「用户刚说的」和「到点触发的」。
/// @param task 触发中的任务；occurrence_at 取本次应触发的时刻（scheduled_at_ms）。
std::string RenderReminderFraming(const Task& task);

/// 给「投递到新会话」的任务生成会话标题。
///
/// 复刻原版 dsh-schedule/src/runtime.ts:493-502 的 nameSession：
///   target.kind === 'new' ? `${title} · ${localTime}` : title
/// 即 'new' 每次新建一个会话，标题后面要带本次启动的本地时间（同一任务的
/// 多个会话在侧栏里才分得清）；'session' / 'new_once' 用任务标题本身。
/// @param task 触发中的任务。
/// @param now_ms 本次触发的本地时刻（UTC 毫秒）。
std::string RenderSessionTitle(const Task& task, std::int64_t now_ms);

/// 定时任务表：内存是权威，整表落 `$DSH_HOME/schedules.json`。
///
/// 线程安全：所有 public 方法内部持同一把互斥量（mutex_），且互斥量包住
/// **每一次**对 tasks_ 的读写（含重载、落盘写入任务副本）。任务一律按值进出：
/// Find/DueTasks 返回拷贝，Create/Edit 输出副本 —— 不向调用方交出内部元素的
/// 指针或引用，因此任何调用都可以跨越别的线程的写操作持有返回值。
///
/// 为什么必须是值语义（1.9.21 审查高 #3）：Scheduler::TickOnce 取到任务后要
/// 调 fire 钩子，钩子会跑几百毫秒并回头调 BindDeliveredSession / 读任务字段；
/// 同一时段 RPC 线程的 schedule/create 会 tasks_.push_back 触发 vector 重分配，
/// 旧实现交出的 const Task* 随即悬垂（use-after-free）。
class ScheduleStore final {
 public:
  /// @param home_dir DSH home 目录（文件落在其下的 schedules.json）。
  explicit ScheduleStore(std::string home_dir);

  ScheduleStore(const ScheduleStore&) = delete;
  ScheduleStore& operator=(const ScheduleStore&) = delete;

  /// 值语义快照：{tasks, home_dir}（1.9.21 审查高 #3 的连带修复）。
  ///
  /// 只给「排空」用（Scheduler::Stop 要把 fire 钩子从调度对象里摘出来，让
  /// 仍被 detach 线程使用的临时 store 独立于被析构的 store_）。故意不用拷贝
  /// 构造：mutex_ 不可拷贝，且拷贝语义容易被误用来「fork 一个可写 store」。
  /// 来源 store 的 home_dir 为空时，快照里的 home_dir 也为空。
  struct Snapshot {
    std::vector<Task> tasks;
    std::string home_dir;
  };
  Snapshot CaptureSnapshot() const;  ///< 持锁拷贝整表 + home_dir。

  /// 用快照重建一个 store；写方法只作用于这份独立副本，与源 store 无关。
  static ScheduleStore FromSnapshot(Snapshot snapshot);

  /// 读回整表；文件不存在视为首次启动（清空并成功返回）。
  Status Load();

  /// 原子落盘：先写 <file>.tmp 再改名覆盖；失败时不破坏既有文件。
  Status Save() const;

  /// @returns 全部任务，保持插入顺序。
  std::vector<Task> All() const;

  /// schedule/list 的分页视图。
  /// @param has_active_filter 是否按 active 过滤（false 时忽略 active）。
  /// @param active 期望的「是否 active」。
  /// @param limit 取多少条；≤0 表示不截断。
  /// @param offset 跳过前面多少条。
  /// @param out_total 可为 nullptr；写入过滤后、分页前的总数。
  /// 排序：active 优先，其次 scheduledAt 升序（同刻按 id 稳定）。
  std::vector<Task> Page(bool has_active_filter, bool active, int limit, int offset,
                         int* out_total) const;

  /// @returns 命中任务的一份拷贝；不存在返回 std::nullopt。
  /// 拷贝在返回后与本表完全无关 —— 调用方可任意跨写操作持有（1.9.21 审查高 #3）。
  std::optional<Task> Find(const std::string& id) const;

  /// schedule/create：校验 request 后追加并落盘。
  /// @param out 成功时写入新任务；不可为 nullptr。
  /// @returns 校验失败 code=kArgumentsInvalid（message 带 schedule/input-invalid）；
  ///          cron/rrule 同样走该路径（message 带 invalid_rule）。
  Status Create(const Json& request, Task* out);

  /// schedule/edit：action=update|delete，支持 active 切换与 expectedUpdatedAt 冲突检测。
  /// @param result 成功时写入 ScheduleCatalogEntry 或 {id, deleted:true}；
  ///                id 不存在时写入 {id, code:'schedule_not_found'} 并返回成功。
  /// @returns expectedUpdatedAt 不符时 code=kGatewayInternal（message 带 schedule_conflict）。
  Status Edit(const Json& request, Json* result);

  /// @returns 所有 scheduled_at_ms <= now_ms 且 status=='active' 的任务**拷贝**（不改状态）。
  ///
  /// 原实现只回 id，调度器再逐条 Find；两段之间任务可能被删或改，且两次取快照
  /// 之间存在不必要的 TOCTOU 窗口。这里一次持锁取齐，返回的副本与表无关
  /// （1.9.21 审查高 #3 的修复点之一）。
  std::vector<Task> DueTasks(std::int64_t now_ms) const;

  /// 一次触发后的推进：after/at 置 ended，其余算下一次 scheduledAt。
  Status Advance(const std::string& id, std::int64_t now_ms);

  /// 直接改 status（'active' | 'paused' | 'ended'），从暂停恢复时重算下一次。
  Status SetStatus(const std::string& id, const std::string& status);

  /// 首次投递成功后把 new_once 的预留会话固化成 session 绑定。
  ///
  /// 复刻原版 dsh-schedule/src/runtime.ts:389-405 的 delivered()：
  ///   target: task.target.kind === 'new_once' ? { kind: 'session', sessionId: receipt.targetSessionId } : task.target
  /// 以及 involvedSessionIds 的并集更新（:395-397）。
  /// 幂等：记录已经不是 'new_once' 时直接返回成功，不改任何字段。
  /// @param id 任务 id。
  /// @param session_id 本次真正投递到的会话 id（应等于预留 id）。
  /// @returns 落盘失败时回滚内存并返回错误；任务不存在返回 kNotFound。
  Status BindDeliveredSession(const std::string& id, const std::string& session_id);

 private:
  /// @returns "<home>/schedules.json"。
  std::string FilePath() const;

  /// 落盘；调用方必须已持锁，避免与 public Save() 自锁。
  Status WriteLocked() const;

  mutable std::mutex mutex_;
  std::string home_dir_;
  std::vector<Task> tasks_;
};

/// @returns 严格晚于 after_now_ms 的下一次触发时刻（UTC 毫秒）。
/// at 返回其本身；after 若原定时刻已过则从现在重新计时；数据非法时退回
/// scheduled_at_ms，保证调用方总能拿到一个可用时刻。
std::int64_t NextOccurrenceMs(const Task& task, std::int64_t after_now_ms);

}  // namespace dsh::schedule