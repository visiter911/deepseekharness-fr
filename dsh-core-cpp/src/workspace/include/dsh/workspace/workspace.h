// SPDX-License-Identifier: Apache-2.0
// src/workspace/include/dsh/workspace/workspace.h —— 工作区实体。
//
// 设计约束：
//   * 字段名对齐 wire 的 WorkspaceView（camelCase），内部用 snake_case 承载，
//     改名只在 ToJson 一处发生，避免调用点各自拼字符串；
//   * 路径是唯一身份：同一目录的不同拼写（尾斜杠、..、符号链接）规范化后
//     必须落到同一条记录，否则「重复创建」的幂等性就破了；
//   * 不用异常跨边界：文件系统的 error_code 重载一律显式检查。
#pragma once

#include <mutex>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {

/// 一个工作区。字段与 wire 的 WorkspaceView 一一对应，一个都不能少。
struct WorkspaceView {
  std::string workspace_id;             ///< wire: workspaceId（uuid，不随路径变化）
  std::string path;                     ///< 创建时的绝对目录，已规范化
  std::string title;                    ///< 展示名，默认取路径末段
  std::vector<std::string> session_ids; ///< wire: sessionIds，数组顺序即展示顺序
  std::string created_at;               ///< wire: createdAt，ISO 8601 毫秒 + Z
  std::string updated_at;               ///< wire: updatedAt，同上

  /// 序列化为 wire 形状的对象。
  Json ToJson() const;
};

/// 工作区注册表：内存是权威，整表落一个 JSON 文件。
/// 所有 public 方法互斥；类持锁故不可拷贝/移动。
class WorkspaceStore final {
 public:
  WorkspaceStore() = default;
  WorkspaceStore(const WorkspaceStore&) = delete;
  WorkspaceStore& operator=(const WorkspaceStore&) = delete;

  /// 按规范化后的 path 创建或复用；已存在时 created=false 且 id 不变。
  /// @param path 必须是绝对路径且指向已存在的目录，否则 kWorkspaceInvalidPath。
  /// @param out 成功时写入记录；不可为 nullptr。
  /// @param created 可为 nullptr；成功时写入本次是否新建。
  Status CreateOrGet(const std::string& path, WorkspaceView* out, bool* created);

  /// @returns 全部记录，保持插入顺序（创建/加载顺序即展示顺序）。
  std::vector<WorkspaceView> All() const;

  /// 删除一条记录。id 不存在返回 kWorkspaceNotFound。
  Status Remove(const std::string& workspace_id);

  /// 把 session 挂到工作区；已挂过则原样返回（幂等，不刷新 updated_at）。
  /// 新挂载的 id 前置到 session_ids 首部，与原版「新会话排最前」一致。
  Status AttachSession(const std::string& workspace_id, const std::string& session_id);

  /// 原子落盘：先写 <file>.tmp 再改名覆盖；失败时不破坏既有文件。
  Status SaveTo(const std::string& file_path);

  /// 读回整表。文件不存在视为首次启动（清空并成功返回）。
  Status LoadFrom(const std::string& file_path);

 private:
  mutable std::mutex mutex_;
  std::vector<WorkspaceView> workspaces_;
};

}  // namespace dsh
