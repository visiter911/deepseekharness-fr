// SPDX-License-Identifier: Apache-2.0
// src/autoresume/include/dsh/autoresume/storage.h —— 续跑标记与报告的持久化。
//
// 替代原版 rc2 `session_auto_resume` 存储域（session-auto-resume/src/domain.ts:61-66）：
//
//   { "version": 1,
//     "global": { "settled": bool },
//     "running": [ { "sessionId", "title"?, "awaitingDecision"?: true } ... ],
//     "runs":    [ { "runId", "startedAt", "items": [ {sessionId,title?,status,error?,errorCode?} ] } ... ] }
//
// 原版三张表（global / running / runs）在本内核压成一个 JSON 文件：手机内核没有
// storageDomain，既有的做法就是 home_dir 下的单文件 JSON（如 plugins.json）。
#pragma once

#include <cstdint>
#include <map>
#include <string>

#include "dsh/autoresume/state.h"
#include "dsh/core/status.h"

namespace dsh {
namespace autoresume {

/// 一份完整的持久状态（原版 autoResumeDomain 的三张表）。
struct PersistentState {
  /// 上一次 Host 进程是否稳定跑满 settleMs（domain.ts:64 的 global.settled，初始 true）。
  bool settled = true;
  std::map<std::string, RunningMarker> markers;
  std::map<std::string, RunReport> runs;
};

/// 文件读写（原版 domain 的 open / close / put / delete）。
class Storage final {
 public:
  /// @param path 文件路径（home_dir/session_auto_resume.json）。
  explicit Storage(std::string path);

  /// 读回状态；文件不存在按首次启动（清空并成功返回，与原版 :64 的 initial 一致）。
  Status Load(PersistentState* out) const;

  /// 原子落盘（先写 .tmp 再改名，与 settings::SettingsStore::Save 同一做法）。
  Status Save(const PersistentState& state) const;

  const std::string& path() const noexcept { return path_; }

 private:
  std::string path_;
};

}  // namespace autoresume
}  // namespace dsh
