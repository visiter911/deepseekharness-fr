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
#include <functional>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh::schedule {

/// 一条定时任务。字段与 wire 的 ScheduleCatalogEntry 一一对应，
/// 一部分只在特定 kind 下有意义（见 ToJson 的分支）。
/// 创建目标（原版 storage.ts 的 ScheduleStoredCreate / ScheduleDestination，域 v3）。
///
///   * workspace ：会话从该工作区环境的主目录开始，并归属该工作区；
///   * directory ：会话从该目录开始，**不归属任何工作区**（不按目录反查工作区）；
///   * none      ：一切取 Host 缺省（原版 kind:'default'）。
/// 一个创建目标至多带 workspace / cwd 之一；二者皆无即 none。
enum class CreateDestinationKind { none = 0, workspace, directory };

/// 一条任务的创建目标。
struct CreateTarget {
  CreateDestinationKind kind = CreateDestinationKind::none;
  std::string workspace_id;  ///< kind==workspace
  std::string cwd;           ///< kind==directory
  std::string agent_preset;  ///< 可空：缺省用 Host 默认预设

  /// 是否为「旧版本用目录指定工作区」的形态（原版 legacyDirectoryOf）。
  /// 只有从 v1/v2 文件读回的 directory 才是；v3 写入的 directory 不是。
  bool legacy_directory = false;
};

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
  /// 创建目标（域 v3）。session 档不读它；new_once / new 读它。
  /// 旧版本只存 create.cwd（没有 destination），读回时 legacy_directory=true。
  CreateTarget target_create;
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
  /// 创建该会话时的目标（session 档为空）。装配层据此决定会话起始目录/归属。
  CreateTarget create;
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

  /// 测试专用：设置「WriteLocked() 取完快照并放掉 mutex_ 之后、写盘之前」的钩子。
  /// 用于并发回归测试确定性地制造「旧快照晚于新快照写盘」的交错；生产代码不设置。
  /// 传空函数清除。钩子调用时 mutex_ 已释放，钩子里可以再调本 store 的其它方法。
  void SetWriteBeforeWriteHookForTest(std::function<void()> hook);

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

  /// 装配层注入「某 workspaceId 是否存在」。未注入时 create/edit 跳过该校验。
  void SetWorkspaceExists(std::function<bool(const std::string&)> exists);

  /// 旧目录型创建目标的迁移（原版 workspace-targets.ts:adoptWorkspaceTargets）。
  ///
  /// 对每条 legacy_directory 的 new_once/new 目标：若**恰好一个**工作区从该目录
  /// 开始（按主目录），把它改写成 workspace 目标并落盘；零个/多个就保持目录形态，
  /// 下次再试。v3 写入的 directory **不参与**。
  /// @param sole_main_directory 给目录，返回唯一从该目录开始的工作区 id；
  ///        没有或不止一个返回空串。为空表示注册表未就绪，本轮不迁移。
  /// @returns 至少改写了一条时返回 true（调用方据此发 schedule/changed）。
  bool AdoptLegacyDirectoryTargets(
      const std::function<std::string(const std::string&)>& sole_main_directory);

 private:
  /// @returns "<home>/schedules.json"。
  std::string FilePath() const;


  /// 锁外入口：自己取一次快照（mutex_ 唯一的加锁点）后写盘。供 Save() 与迁移用。
  Status WriteLocked() const;

  /// **调用方已持 mutex_** 时用这个：不再加锁（mutex_ 非递归，重入会崩）。
  Status WriteLockedNoRelock() const;

  /// 纯写盘：只序列化+落盘，不碰 mutex_。
  /// @param snapshot 要写的任务表快照。
  /// @param snapshot_seq 取快照时在 mutex_ 下领到的序号（见 snapshot_seq_）。
  /// 写盘在 write_mu_ 下串行；序号比已写过的旧快照直接跳过（防旧快照覆盖新数据）。
  Status WriteSnapshot(const std::vector<Task>& snapshot,
                       std::uint64_t snapshot_seq) const;

  mutable std::mutex mutex_;

  /// 写盘串行化与「旧快照不覆盖新数据」。
  ///
  /// 为什么需要：WriteLocked()/Save() 在 mutex_ 内取完快照就放锁再写盘，两个写者
  /// 交错时（A 取旧快照 -> B 取新快照并写完 -> A 再写）旧快照会把新数据覆盖掉。
  /// 这里给每次取快照（在 mutex_ 内）领一个递增序号 snapshot_seq_，写盘时在
  /// write_mu_ 下检查：序号小于 last_write_seq_（已有更新的快照被写过/尝试过）就跳过。
  ///
  /// 锁序：mutex_ → write_mu_。WriteLockedNoRelock 的调用方已持 mutex_，在
  /// WriteSnapshot 内取 write_mu_；WriteLocked() 在 mutex_ 内只取快照+序号就放锁，
  /// 之后在 write_mu_ 下写盘（不持 mutex_），所以没有反向边。write_mu_ 下不再取
  /// mutex_（WriteSnapshot 是纯 IO，不碰任务表），不会成环。
  mutable std::mutex write_mu_;
  /// 快照序号，受 mutex_ 保护（每次取写盘快照 +1；序号顺序 == 快照先后）。
  mutable std::uint64_t snapshot_seq_ = 0;
  /// 已尝试写盘的最大快照序号，受 write_mu_ 保护。
  mutable std::uint64_t last_write_seq_ = 0;
  /// 测试专用钩子，受 mutex_ 保护；WriteLocked() 在锁内拷贝出来、锁外调用。
  std::function<void()> write_before_write_hook_;
  std::string home_dir_;
  std::vector<Task> tasks_;
  /// 创建时校验 workspace 是否存在（原版 validateTarget：arming 拒 invalid_rule）。
  /// 为空表示未装配（此时不做该校验，行为与改动前一致）。
  std::function<bool(const std::string& workspace_id)> workspace_exists_;
};

/// 把调用方给的目录规范化成**可与工作区主目录比对**的规范值。
///
/// 与 `WorkspaceStore` 的路径口径逐条一致（workspace.cc 的 CanonicalizeStoredDirectory）：
///   1. 用 u8string 做 UTF-8 桥（Windows 上 path::string() 会落回 ANSI 代码页）；
///   2. `weakly_canonical`（解析符号链接、容忍末段缺失）；
///   3. 失败退回 `lexically_normal`（纯词法：消 `.`/`..`/重复分隔符/尾斜杠）。
///
/// 为什么必须是同一口径：`WorkspaceStore::CountStartingIn` 按约定**不**规范化输入，
/// 而 `ResolveByPath` 会先规范化；旧记录里的 cwd 带尾斜杠或 `..` 时，不先规范化就
/// 会出现「数到 0 个工作区、却又能被 ResolveByPath 命中」的不一致。
/// @param directory 原始目录文本（可带尾斜杠、`.`、`..`）。
/// @returns 规范文本；空输入或无法得到规范值时返回空串。
std::string CanonicalScheduleDirectory(const std::string& directory);

/// @returns 严格晚于 after_now_ms 的下一次触发时刻（UTC 毫秒）。
/// at 返回其本身；after 若原定时刻已过则从现在重新计时；数据非法时退回
/// scheduled_at_ms，保证调用方总能拿到一个可用时刻。
std::int64_t NextOccurrenceMs(const Task& task, std::int64_t after_now_ms);

}  // namespace dsh::schedule
