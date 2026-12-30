// SPDX-License-Identifier: Apache-2.0
// src/workspace/include/dsh/workspace/workspace.h —— 工作区与环境（存储域 v3）。
//
// 0.4.0-alpha.1 语义（docs/upgrade-guide/v0.4.0-alpha.1/workspace-environment）：
//   * 工作区**不再记一个目录**，而是拥有一个**环境**（environments 表里的一条）；
//   * 环境 = 一组**有序、非空**的 {kind:'dir', path} 资源，第一个是主目录；
//   * WorkspaceView.path（线上名不变）语义改为「默认环境的主目录」；
//   * 多个工作区可以有同一个主目录：create/resolveByPath 取**注册表顺序的第一个**；
//   * attachSession 不再比对 cwd；已被**其它**工作区记账的会话会被拒绝；
//   * 落盘写 version 3；读到更高版本以 version-mismatch 拒绝。
#pragma once

#include <cstdint>
#include <map>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {

/// 一条环境资源：本机上的一个目录（原版 EnvironmentResource）。
/// 0.4 只支持 kind='dir'；其它 kind 在读取时按非法拒绝（原版同口径）。
struct EnvironmentResource {
  std::string kind;  ///< "dir"
  std::string path;  ///< 规范化后的绝对路径（可不存在，见 checkResources）
};

/// 一个环境（原版 EnvironmentView：environmentId/resources/createdAt/updatedAt）。
struct EnvironmentView {
  std::string environment_id;
  std::vector<EnvironmentResource> resources;  ///< 有序非空；[0] 是主目录
  std::string created_at;
  std::string updated_at;

  Json ToJson() const;
};

/// 一个工作区（原版 WorkspaceView）。
struct WorkspaceView {
  std::string workspace_id;
  std::string title;
  /// 默认环境 id：新会话从这里开始（原版 defaultEnvironmentId，**必填**）。
  std::string default_environment_id;
  std::vector<std::string> session_ids;  ///< 数组顺序即展示顺序
  std::string created_at;
  std::string updated_at;

  /// wire 形状：path 名字保留，值 = **默认环境的主目录**（指南要求）。
  /// @param main_directory 默认环境的第一条资源路径；环境缺失时为空串。
  Json ToJson(const std::string& main_directory) const;
};

/// 资源在 Host 上是否**不可用**（workspace/checkResources）。
struct CheckedResource {
  EnvironmentResource resource;
  bool available = true;
};

/// 工作区注册表：内存是权威，整表落一个 JSON 文件（version 3）。
/// 所有 public 方法互斥；类持锁故不可拷贝/移动。
class WorkspaceStore final {
 public:
  /// 当前存储域版本（原版 workspace 域 v3）。
  static constexpr std::int64_t kVersion = 3;

  WorkspaceStore() = default;
  WorkspaceStore(const WorkspaceStore&) = delete;
  WorkspaceStore& operator=(const WorkspaceStore&) = delete;

  /// 按**主目录**创建或复用：返回注册表顺序中第一个主目录等于 `path` 的工作区。
  /// 都不匹配时新建一个工作区 + 一个只含该目录的环境。
  /// @param path 必须是绝对路径且指向已存在的目录，否则 kWorkspaceInvalidPath。
  Status CreateOrGet(const std::string& path, WorkspaceView* out, bool* created);

  /// 按**主目录**找注册表顺序中第一个匹配的工作区；没有则 nullopt。
  std::optional<WorkspaceView> ResolveByPath(const std::string& path) const;

  /// 按 id 取工作区（w6 schedule 的 arming/投递用）；没有则 nullopt。
  std::optional<WorkspaceView> Get(const std::string& workspace_id) const;

  /// 默认环境主目录等于 `path` 的工作区有几个（w6 旧 schedule cwd 迁移的「恰好一个」判定）。
  /// @param canonical_path 调用方应先规范化；本函数**不会**再规范化输入。
  std::size_t CountStartingIn(const std::string& canonical_path) const;

  /// 所有工作区的主目录（按注册表顺序，w6 迁移对账用）。
  std::vector<std::string> MainDirectories() const;

  /// @returns 全部记录，保持插入顺序（创建/加载顺序即展示顺序）。
  std::vector<WorkspaceView> All() const;

  /// 全部环境（按 environmentId 索引）——workspace/follow 的 baseline 需要。
  std::map<std::string, EnvironmentView> AllEnvironments() const;

  /// 取某个工作区的默认环境；不存在返回 nullopt。
  std::optional<EnvironmentView> DefaultEnvironment(const std::string& workspace_id) const;

  /// 默认环境的主目录（第一条资源）；环境缺失返回空串（原版 mainDirectory）。
  std::string MainDirectory(const std::string& workspace_id) const;

  /// 替换某环境的资源（原版 setResources）：列表必须**非空**且每项 kind='dir'。
  /// 成功时刷新该环境 updated_at，并回调记录变化（供 follow 增量）。
  Status SetResources(const std::string& environment_id,
                      const std::vector<EnvironmentResource>& resources,
                      EnvironmentView* out);

  /// 删除一条工作区（连同其默认环境）。id 不存在返回 kWorkspaceNotFound。
  ///
  /// 0.4 delete 语义：**只删注册与环境**，目录、会话与日志一律不动。
  /// @param removed_environment_id 可为 nullptr；成功时写入被删环境的 id（follow 增量用）。
  Status Remove(const std::string& workspace_id, std::string* removed_environment_id = nullptr);

  // ---- 事务式删除的配套原语（复审 M2）----
  //
  // `workspace/delete` 必须做到「要么内存与磁盘一起删、要么一起留」。端点层的做法是：
  // 删除前先取一份登记快照，落盘失败就用它把内存恢复回去。下面两个原语只服务于这条
  // 回滚路径，不改 Remove 的任何既有语义（所以既有调用方零影响）。

  /// 取一条工作区及其默认环境的完整登记快照（只读，不改任何状态）。
  /// @param out_workspace 成功时写入工作区记录。
  /// @param out_environment 成功时写入其默认环境（工作区存在但环境缺失时留空 id）。
  /// @param out_index 成功时写入它在注册表里的下标（恢复时要放回原位置）。
  /// @returns id 不存在 -> kWorkspaceNotFound。
  Status SnapshotForRestore(const std::string& workspace_id, WorkspaceView* out_workspace,
                            EnvironmentView* out_environment, std::size_t* out_index) const;

  /// 把 [SnapshotForRestore] 取到的记录**放回原位置**（事务式删除的回滚用）。
  ///
  /// 幂等：若该工作区已经在注册表里（说明回滚发生了两次，或删除其实没生效），
  /// 直接返回成功不动数据。环境若已存在同 id 也按已恢复处理。
  /// @param index 期望的位置；越界时夹到合法范围（注册表可能已被别的请求改动过）。
  Status RestoreDeleted(const WorkspaceView& workspace, const EnvironmentView& environment,
                        std::size_t index);

  /// 把 session 挂到工作区（幂等）。
  /// 0.4：不再比对 cwd；若该会话已被**另一个**工作区记账 -> kWorkspaceSessionOwned。
  Status AttachSession(const std::string& workspace_id, const std::string& session_id);

  /// 该会话已属于哪个工作区（没有则空串）——会话首轮写 environment/change 用。
  std::string OwnerOfSession(const std::string& session_id) const;

  /// 改名（workspace/edit）。标题允许与其它工作区同名（0.4：name-conflict 不存在）。
  Status Rename(const std::string& workspace_id, const std::string& title, WorkspaceView* out);

  // ---- 0.4 rc.1：注册表级置顶与归档集合（原版 workspace/src/index.ts:562-732）----
  //
  // 两个集合都是会话 id 数组，默认空，不带逐项对象或时间戳；落盘在
  // workspaces.json 的全局状态里（archivedSessionIds / pinnedSessionIds）。
  // 置顶数组把最近置顶的 id 放在最前（原版 pinSession 前插）。

  /// 归档集合（会话在所有分组界面上都隐藏），按入档顺序。
  std::vector<std::string> ArchivedSessionIds() const;

  /// 置顶集合，最近的在前。
  std::vector<std::string> PinnedSessionIds() const;

  /// 归档一个会话（原版 archiveSession:589-612）。
  /// 已归档时不写、直接返回成功；否则在同一次写入里加入归档集合并
  /// 同时清掉它的置顶（置顶与归档互斥，原版 :606-607）。
  Status ArchiveSession(const std::string& session_id);

  /// 取消归档（原版 unarchiveSession:664-676）。不在集合里时不写。
  /// 不做会话存在性探测（原版：删 id 不可能引入未知 id）；
  /// 不恢复置顶（归档时已经清掉，恢复归档不会把置顶加回来）。
  Status UnarchiveSession(const std::string& session_id);

  /// 置顶（原版 pinSession:694-711）：已有则不动；已归档则拒绝（原版
  /// WorkspaceArchivedSessionPinError，wire 上由端点映射为 gateway/bad-request）；
  /// 成功时前插到置顶数组最前。
  /// @param out_pinned 成功时写入完整置顶集合（最近的在前）。
  Status PinSession(const std::string& session_id, std::vector<std::string>* out_pinned);

  /// 取消置顶（原版 unpinSession:721-732）：不在集合里不是错误（幂等，
  /// 与并发归档的竞态丢了也不报），只做移除。
  /// @param out_pinned 成功时写入完整置顶集合。
  Status UnpinSession(const std::string& session_id, std::vector<std::string>* out_pinned);

  /// 落盘（先写唯一临时文件，再原子替换）。
  ///
  /// 并发安全（L6）：整个「取快照 -> 写临时 -> 替换」由 `save_mutex_` 串行化。
  /// 早先只有取快照那段持 `mutex_`，写文件与替换都在锁外，两个并发请求会同时以
  /// `trunc` 打开**同一个** `.tmp` 造成内容交错，替换也会互相踩踏。
  /// 临时文件名带进程内唯一后缀（`.tmp.<pid>.<seq>`），不同调用方之间不再共用同一个
  /// 文件名（跨进程同样成立）。
  ///
  /// 替换语义：
  ///   * Windows：`MoveFileExW(MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)`，
  ///     单次调用原子覆盖，**绝不**先 `remove(target)` 再 rename；
  ///   * POSIX：`std::filesystem::rename`（同一目录内即原子替换）。
  ///
  /// 失败时**保留原文件与临时文件**（早先在 rename 失败后连 `.tmp` 一起删，若此前已
  /// `remove(target)`，磁盘上的整份注册表就彻底没了）；临时文件留给排障，下一次成功
  /// 的保存会把同前缀的残留清掉。
  /// @returns 失败时 code=kIo，message 带目标路径与系统错误文本。
  Status SaveTo(const std::string& file_path);

  /// 读回整表：支持 v1（只有 path）、v2（workspaces 数组）、v3；
  /// 读到**更高**版本 -> kParse("version-mismatch")；v1/v2 在内存里就地迁移到 v3。
  Status LoadFrom(const std::string& file_path);

 private:
  mutable std::mutex mutex_;
  /// 串行化「取快照 -> 写临时 -> 原子替换」整段（见 SaveTo 的说明）。
  /// 与 `mutex_` 的锁序固定为：**先 save_mutex_，再短暂持 mutex_ 取快照**；
  /// 任何路径都不允许反向持有（即不得在持 `mutex_` 时调 SaveTo）。
  mutable std::mutex save_mutex_;
  /// 临时文件名的进程内序号（配合 pid 保证唯一）。
  mutable std::size_t save_sequence_ = 0;
  std::vector<WorkspaceView> workspaces_;
  std::map<std::string, EnvironmentView> environments_;
  /// 0.4 rc.1 全局状态：归档集合（按入档顺序）与置顶集合（最近的在前）。
  std::vector<std::string> archived_session_ids_;
  std::vector<std::string> pinned_session_ids_;
};

}  // namespace dsh
