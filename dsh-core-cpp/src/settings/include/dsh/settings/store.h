// SPDX-License-Identifier: Apache-2.0
// src/settings/include/dsh/settings/store.h —— 设置命名空间的存储层（无端点）。
//
// 设计约束：
//   * user 层是唯一真相：schema/defaults 由代码注册，落盘只写 {revision, user}，
//     升级后新增字段自动落到默认值，不需要迁移脚本；
//   * 合成顺序 defaults -> base -> user 全程深合并（对象递归，数组与标量整体替换），
//     与原版 schemastery 的解析结果一致；本实现没有独立的 base 层注册，
//     base 就是 defaults 的合成基线，wire 里仍按原版形状输出；
//   * secret 永不离开进程：ToJson() 把整条路径从 value/base/user 里整段删掉，
//     只留 {path, set} 让客户端知道「配过没有」；
//   * 一把 mutex 护全部状态，public 方法一律加锁。Find 返回的指针指向内部缓存，
//     下一次调用就可能被覆盖，调用方必须立即用完或拷走。
#pragma once

#include <map>
#include <mutex>
#include <string>
#include <string_view>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace settings {

/// wire 错误码。ErrorCode 枚举里没有 settings 位（公共头不可改），
/// 所以 code 落在 details.code 里，由端点层还原成 wire 的 error.code。
inline constexpr char kSettingRejected[] = "settings/rejected";
inline constexpr char kSettingConflict[] = "settings/conflict";

/// expectedRevision 的无条件写哨兵。
inline constexpr int kAnyRevision = -1;

/// schema 里 role == 'secret' 的字段：只暴露路径与「是否已配置」，不暴露值。
struct SecretSlot {
  std::vector<std::string> path;  ///< wire: path，从 section 根起算的键路径
  bool set = false;               ///< wire: set，user 层该字段是否存在且非空

  Json ToJson() const;
};

/// 一个 namespace 的完整视图。字段与 wire 的 SettingsNamespaceView 对应；
/// value/base/user 未脱敏，脱敏只发生在 ToJson()。
struct NamespaceView {
  std::string ns;
  Json schema;             ///< schemastery 子集，驱动客户端表单
  Json value;              ///< 生效值：defaults -> base -> user 深合成
  Json base;               ///< 合成基线（本实现即 defaults）
  Json user;               ///< 用户层；has_user 为 false 时无意义
  bool has_user = false;
  int revision = 0;
  std::vector<SecretSlot> secrets;

  /// 序列化为 wire 形状，并把 secret 路径从 value/base/user 里删掉。
  Json ToJson() const;
};

/// 设置存储：内存是权威，整表落 home_dir/settings.json。
/// 所有 public 方法互斥；类持锁故不可拷贝/移动。
class SettingsStore final {
 public:
  explicit SettingsStore(std::string home_dir);
  SettingsStore(const SettingsStore&) = delete;
  SettingsStore& operator=(const SettingsStore&) = delete;

  /// 注册一个 namespace。重复注册视为刷新 schema/defaults，不动 user 层与 revision。
  void Register(std::string ns, Json schema, Json defaults);

  /// @returns 全部已注册 namespace，顺序即注册顺序。
  std::vector<NamespaceView> Describe() const;

  /// @returns 单个 namespace 的视图；未注册返回 nullptr。
  /// 指针指向内部缓存，下一次 public 调用后内容即可能失效。
  const NamespaceView* Find(std::string_view ns) const;

  /// 浅合并（只合并一层）进 user 层。expected_revision 不匹配返回 settings/conflict。
  Status Update(const std::string& ns, const Json& patch, int expected_revision,
                NamespaceView* out);

  /// 整体替换 user 层（section 必须是对象）。
  Status Replace(const std::string& ns, const Json& section, int expected_revision,
                 NamespaceView* out);

  /// 按 path 逐条应用 ops（[{op:'set'|'unset', path:[...], value?}]）；空 path 表示根。
  /// 全部校验通过才落内存，任何一条非法都不留半截状态。
  Status Mutate(const std::string& ns, const Json& ops, int expected_revision,
                NamespaceView* out);

  /// @returns 该 namespace 的 secret 槽位（已注册才算，未注册返回空）。
  std::vector<SecretSlot> Secrets(const std::string& ns) const;

  /// 原子落盘：先写 <file>.tmp 再改名覆盖；失败时不破坏既有文件。
  Status Save() const;

  /// 读回 user 层与 revision。文件不存在视为首次启动（清空并成功返回）。
  Status Load();

  /// @returns 落盘文件绝对路径（home_dir 为空时为空串）。
  const std::string& file_path() const noexcept { return file_path_; }

  /// @returns settings.json 是否已存在（wire 的 hasDocument）。
  bool HasDocument() const;

 private:
  struct Entry {
    std::string ns;
    Json schema;
    Json defaults;
    std::vector<std::vector<std::string>> secret_paths;
  };

  /// 一个 namespace 的持久层：user 内容 + 版本号，是落盘的全部内容。
  struct Layer {
    Json user;
    bool has_user = false;
    int revision = 0;
  };

  const Entry* FindEntry(std::string_view ns) const;
  Layer LayerFor(const std::string& ns) const;
  NamespaceView BuildView(const Entry& entry) const;
  Status CheckRevision(const Entry& entry, int expected_revision) const;
  /// 写入 user 层并递增 revision；调用方必须已持锁。
  Status Commit(const Entry& entry, Json next_user, NamespaceView* out);

  mutable std::mutex mutex_;
  std::string home_dir_;
  std::string file_path_;
  std::vector<Entry> entries_;                 ///< 注册顺序即 wire 顺序
  std::map<std::string, Layer> layers_;        ///< 含未注册 ns，避免 Load 丢数据
  mutable std::map<std::string, NamespaceView> view_cache_;  ///< Find 的落脚点
};

}  // namespace settings
}  // namespace dsh
