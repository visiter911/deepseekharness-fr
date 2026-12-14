# PATCH —— agentTeam 投影接进 session/list 的 projections.values

本文件是给 k-proj-channel（task-155）或 lead 的**可直接套用补丁**。
按 lead 的批复，src/session 与 src/core/endpoints.cc 不在本任务写域内，所以我只在
源码树之外的临时目录里验证过这 4 行**能编译通过**（见下方「验证」）。

## 为什么需要它

原版 `agentTeam` 是 SessionProjectionMap 的一个键（`dsh-agent-team/src/types.ts:104-109`），
由 `teamProjectionDefinition` 注册（`projection.ts:210-217`，stateVersion 7），
客户端读的是**会话列表快照**里的 `projections.values.agentTeam`：
`dsh-api-session-controller/src/list.ts:304-323` 的 `projectionsFor` → `snapshot()`。
本内核的等价位置是 `src/session/events.cc` 的 `EventFolder::summary()`（goal 就在这里输出，
见 `events.cc:240-292`）。少了这 4 行，UI 侧 `agent_team_view.dart` 仍然拿不到数据。

## 补丁（4 行代码 + 3 行注释，全部是新增，不含删除）

### 1) `src/session/include/dsh/session/events.h`

锚点 A：include 区（紧跟 goal_fold.h 之后，`events.h:16` 附近）：

```cpp
#include "dsh/session/goal_fold.h"
// Agent Teams 任务板投影（原版 dsh-agent-team/src/projection.ts 的 agentTeam 单元）。
#include "dsh/team/team_board.h"
```

锚点 B：成员字段（`events.h:256-258` 的 goal_ / goal_failure_ 之后，仍在 private 段）：

```cpp
  /// Agent Teams 任务板折叠状态（见 team_board.h）。
  /// agentTeam 是 SessionProjectionMap 的键（dsh-agent-team/src/types.ts:104-109），
  /// 折叠规则只有一份，在 src/team/team_board.cc（逐条照 projection.ts:107-153）。
  team::TeamState team_;
```

锚点 C：public 访问器（`events.h:184` 的 `goal_failure()` 访问器之前）：

```cpp
  /// @returns Agent Teams 任务板折叠状态。
  const team::TeamState& team_fold() const { return team_; }
```

### 2) `src/session/events.cc`

锚点 D：`EventFolder::Apply` 里 `ApplyGoalProjection(event);`（`events.cc:135`）之后：

```cpp
  ApplyGoalProjection(event);
  // Agent Teams 任务板：与 goal 同一处汇聚点、同一条「边折叠边维护」。
  // TeamId 恒等于会话自己的 id（原版 TeamId(root Session id)，types.ts:7-17）。
  // 与 ApplyGoalProjection 同样先做一次**只读探测**：只有 team/mode 与 team/task
  // 可能改变状态，其余事件（user/message 最多、payload 最大）不付整份深拷贝的代价
  // —— LoadSessions 会把所有会话的全部历史重放一遍。
  if (event.type == "team/mode" || event.type == "team/task") {
    ApplyTeamEventToFold(SessionEventToJson(event), session_id_, &team_);
  }
```

锚点 E：`summary()` 里 `values.emplace_back("goal", GoalProjectionOf(goal_));`（`events.cc:257`）之后：

```cpp
  values.emplace_back("goal", GoalProjectionOf(goal_));

  // ---- Agent Teams（agentTeam）投影 ----
  // 原版：types.ts:104-109 的键 + projection.ts:169-173 的 wire schema。
  // 与会话列表读 projections.values.goal 是同一条路径（list.ts:304-323）。
  // 总是输出该键（没有任务时是 {"enabled":bool,"tasks":[]}），与 goal 的
  // 「键在、值可为 null」同一取舍：少键会让客户端以为该投影还没加载。
  values.emplace_back("agentTeam", TeamProjectionOf(team_));
```

### 3) 构建接线（本任务已自行完成，见下）

`src/core/CMakeLists.txt` 已加 `dsh_team` 依赖与 `../team/include`（否则 `dsh_session`
找不到 `dsh/team/team_board.h`）。**如果 k-proj-channel 从干净树重来，记得这两条**：

```cmake
  ${CMAKE_CURRENT_SOURCE_DIR}/../team/include      # target_include_directories
  dsh_team                                         # target_link_libraries
```

注意循环依赖：`dsh_team` 只依赖 `dsh_foundation`（以及 `../tools/include` 的头文件路径），
不依赖 `dsh_session`，所以 `dsh_session` → `dsh_team` 是合法的单向依赖。

## 验证

把 events.h / events.cc 复制到源码树外（`build-android-x64/k-team/patchcheck/`），应用上述
A~E 五行后单编：

```
clang++ --target=x86_64-linux-android24 --sysroot=<NDK sysroot> -O2 -std=c++20 \
  -Wall -Wextra -fPIC \
  -I<repo>/include -I<repo>/src/session/include -I<repo>/src/team/include \
  -I<repo>/src/tools/include -I<patchcheck> \
  -c <patchcheck>/events.cc -o <patchcheck>/events.o
==> EXIT=0（无 warning）
```

（注意：`team::TeamState` 必须带 `team::` 限定 —— team_board.h 在 `dsh::team` 命名空间里，
而 EventFolder 在 `dsh` 命名空间里；第一次尝试漏写限定符，编译报 unknown type name。）

## 语义要点（合成时别改）

1. **键总是输出**：原版 wire schema（projection.ts:169-173）的 `tasks` 是 required，
   `enabled` 是 required；没有任务时值是 `{"enabled":...,"tasks":[]}`，不是省略键、
   也不是 null。
2. **`enabled` 取 `EffectiveTeamEnabled(state)`**（team_board.cc），即「日志里有
   team/mode 就以日志为准，没有就取部署缺省 true」。本内核没有 agentTeams/setEnabled
   端点，照原版缺省 false 会让任务板在本部署永远不可用（见 team_board.h 的 D1 说明）。
3. **failure 只在失败时出现**（projection.ts:184 的 `...failure === undefined ? {} : {failure}`），
   与 goal 的「键恒在」不同：这里 team 自己处理。
4. **PROJECTION 状态不进 failure 也要照常输出任务板**：team_ 的折叠失败会保留最后
   合法任务（原版 applyProjectionEvent 同款），所以 summary() 调用不需要额外判错。