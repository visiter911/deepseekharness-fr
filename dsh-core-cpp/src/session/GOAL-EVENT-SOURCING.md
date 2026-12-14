# goal 事件溯源：原版对照、投影规则与迁移方案

任务：task-60（P1）。产出：本文件（`dsh-core-cpp/src/session/GOAL-EVENT-SOURCING.md`）。
代码落点：`dsh-core-cpp/src/session/goal_fold.{h,cc}`（新增，纯折叠）、
`dsh-core-cpp/src/core/agent_ops.cc`（端点改成读写会话事件流）、
`dsh-core-cpp/src/session/CMakeLists.txt`（把 goal_fold.cc 编进 dsh_session）。
真机探针源码：`dsh-core-cpp/src/session/probes/goal_fold_selftest.cc`、
`dsh-core-cpp/src/session/probes/goal_migration_probe.cc`。

一句话结论：**目标现在是事件溯源的**（每次变更 append 一条 `goal/change`，
读侧折叠），旧 `goals.json` 只作为升级迁移的输入，迁移后该会话的记录从文件里删除。
两处有意偏差（迁移基线、旧续跑消息兼容）写在下面 §5，都已代码注释标注。

---

## 1. 原版证据链（file:line 全部实测核对）

原版根目录：
`%USERPROFILE%\<DSH_INSTALL>\resources\app\dsh\node_modules\@deepseek-ai\`

### 1.1 事件定义与载荷

| 事实 | 原版位置 | 内容 |
|---|---|---|
| 事件名注册 | `dsh-goal/src/domain.ts:61-68` | `declare module '@deepseek-ai/dsh-session/types' { interface SessionEventMap { 'goal/change': GoalChangeMeta } }` |
| 快照变更载荷 | `dsh-goal/src/domain.ts:23-32` | `{kind:'goal/change', version:1, operation, goal:GoalSnapshot, roundsStarted, createdAt, updatedAt}`，operation ∈ create/edit/pause/resume/complete/block |
| clear 墓碑载荷 | `dsh-goal/src/domain.ts:34-41` | `{kind:'goal/change', version:1, operation:'clear', cleared:GoalRef, clearedAt}` |
| 操作闭集 | `dsh-goal/src/domain.ts:13-21` | `GoalOperation = 'create'\|'edit'\|'pause'\|'resume'\|'complete'\|'block'\|'clear'` |
| 续跑消息来源 | `dsh-goal/src/domain.ts:45-53` | `GoalMessageSource {kind:'goal', goalId, revision, round}`（挂在 user/message 的 source 上） |
| 载荷版本常量 | `dsh-goal/src/runtime.ts:7-8` | `export const GOAL_CHANGE_VERSION = 1` |
| 事件类型全集 | `dsh-session/src/known-event-types.ts:41` | `'goal/change'` 在 KNOWN_SESSION_EVENT_TYPES 里 |
| v0 载荷成员清单 | `dsh-session-format-v0-to-v1/src/dispositions.ts:61-64` | required: `kind/version/operation`；optional: `goal/roundsStarted/createdAt/updatedAt/cleared/clearedAt` |
| 旧格式迁移 | `dsh-session-format-v1-to-v2/src/migration.ts:428-448` | 旧日志把变更塞在 `user/message.source.change` 里，迁移器拆成独立 `goal/change` 事件，并把该消息的 source 改成 `{kind:'plugin', plugin:'goal'}` |

### 1.2 surfaceOp：`goal/change` **不是**表面事件

- `dsh-session/src/surface.ts:50-56`：`SURFACE_EVENT_TYPES` 只有 system/message、
  developer/message、user/message、assistant/message、tool/result 五种。
- `dsh-session/src/surface.ts:72-76`：`isSurfaceEvent` 要求「类型命中 **且** surfaceOp !== undefined」。
- `dsh-session/src/types.ts:525-528`：非表面事件的 envelope 是 `{surfaceOp?: never, sourceEventSeqs?: never}`。

结论：落盘的 `goal/change` 行**不得带 surfaceOp**。探针断言了这一条（§6 的 E 组第 5/6 条）。

### 1.3 严格折叠与转移校验

| 规则 | 原版位置 |
|---|---|
| strict 解码入口 | `dsh-goal/src/fold.ts:134-172`（decodeGoalChange：kind/version 先判，字段集必须**恰好**相等） |
| blockedReason 解码 | `dsh-goal/src/fold.ts:73-85`（恰好 code+message；code 必须 lower-kebab-case；message 非空且已 trim） |
| snapshot 解码 | `dsh-goal/src/fold.ts:88-115`（字段集按 phase 分两种；revision/maxGoalRounds 必须正整数） |
| create 约束 | `dsh-goal/src/fold.ts:289-294`（revision===1 且 phase==='active' 且 roundsStarted===0 且当前目标不存在或已 complete 且 id 未用过） |
| revision 必须 +1 | `dsh-goal/src/fold.ts:193-197` |
| 计数器/时间戳必须保持 | `dsh-goal/src/fold.ts:209-213`（createdAt 不变、updatedAt 不倒退、roundsStarted 不变） |
| edit 只能改 objective/maxGoalRounds | `dsh-goal/src/fold.ts:215-220` |
| pause 只能 active→paused | `dsh-goal/src/fold.ts:221-224` |
| resume 只能 active/paused/blocked→active 且轮次没耗尽 | `dsh-goal/src/fold.ts:225-236` |
| complete 不能重复 complete | `dsh-goal/src/fold.ts:237-240` |
| block 只能 active→blocked | `dsh-goal/src/fold.ts:241-244` |
| clear 要求当前目标存在 + revision+1 + clearedAt ≥ updatedAt | `dsh-goal/src/fold.ts:273-288` |
| 轮次账本 | `dsh-goal/src/fold.ts:321-331`（只有 goal 来源的 user/message 推进，且校验 active/id/revision/round=roundsStarted+1/round≤maxGoalRounds） |
| 整段折叠 | `dsh-goal/src/fold.ts:339-348` |

### 1.4 投影（读侧视图）

| 事实 | 原版位置 |
|---|---|
| 投影键名 `goal` | `dsh-goal/src/types.ts:128-138`（`SessionProjectionMap { goal: GoalProjection \| null }`） |
| 投影值形状 | `dsh-goal/src/types.ts:107-116`：`{goal:GoalSnapshot, roundsStarted, createdAt, updatedAt}`，**没有 activation** |
| activation 是进程内状态 | `dsh-goal/src/types.ts:71-72、97-99`（`GoalView.activation` 注释「never persisted」） |
| activation 变化点 | `dsh-goal/src/index.ts:484-514`（runtimeStates / setActivation）；`agent/created` 一律 disarmed（`index.ts:258-260`）；create 置 armed（`index.ts:320`）；resume 置 armed（`index.ts:383`）；pause/complete/block 置 disarmed（`index.ts:355/394-401/411-425`） |
| 投影应用器 | `dsh-goal/src/index.ts:142-155`（`applyGoalProjection`：只吃 `goal/change` 与 goal 来源的 `user/message`，首个失败写进 `failure` 并冻结） |
| 投影定义 | `dsh-goal/src/index.ts:158-165`（`{key:'goal', stateVersion:6, wire.view}`） |
| 提交路径 | `dsh-goal/src/index.ts:607-625`（`commit`：`agent.session.append('goal/change', change)`，随后读投影并 emit `goal/changed`） |
| `goal/changed` 事件 | `dsh-goal/src/domain.ts:84-90、104-115` |
| action 端点集 | `dsh-goal/src/index.ts:278-282（get）/305-321（create）/330-345（edit）/352-356（pause）/365-384（resume）/392-402（complete）/411-426（block）/434-449（clear）` |
| CAS 拒绝 | `dsh-goal/src/index.ts:457-468`（`expectCurrent`：id 或 revision 不符 → `GOAL_STALE_REVISION`） |
| 错误码全集 | `dsh-goal/src/domain.ts:92-102` |
| 默认轮次上限 256 | `dsh-goal/src/index.ts:239-241`（`Config.defaultMaxGoalRounds` 默认 256） |

### 1.5 客户端如何消费

- Web 插件 `dsh-client-ui-goal` 用 `useProjection('goal')` 读投影
  （`dsh-client-ui-goal/src/client/index.ts:110-112`），并订阅
  `goal/activation-changed` 拿进程内 activation（同文件 125-127 行，
  实现在 `activation-source.ts:41-141`）。
- 投影值为 `null` 表示「没有目标」，`undefined` 表示「还没加载」
  （`dsh-goal/src/types.ts:128-138` 的注释）。本内核的 `goals/get` 因此回
  `{goal: null}` 而不是省略字段。

---

## 2. 原版事件全集 -> 本内核落点对照表

| 原版 | 本内核落点 | 状态 |
|---|---|---|
| `goal/change`（快照 6 种 operation） | `goal_fold.cc` 的 `DecodeGoalChange` + `ApplySnapshotChange`；写入在 `agent_ops.cc` 的 `SnapshotChange`/`CommitGoalChange` | 已对齐（含字段集严格校验） |
| `goal/change`（clear 墓碑） | `ApplyClearChange`（清状态、记 lastRef、roundsStarted 归零）；写入在 `GoalsClear` | 已对齐 |
| `user/message` 的 `source.kind==='goal'`（轮次账本） | `ApplyGoalEventToFold` 的 user/message 分支 | 已对齐（严格校验 5 条） |
| 投影 `goal`（`{goal,roundsStarted,createdAt,updatedAt}`） | `GoalProjectionOf`（纯投影，不含 activation） | 已实现；**未注册进 session/list 的 projections 袋**（见 §7 缺口 1） |
| `GoalView`（投影 + activation） | `GoalViewOf` + `GoalActivationOf`；`goals/get` 回它 | 已对齐 10 字段 |
| `goal/changed`（cordis 事件） | 未实现（仍只发 `goal/activation-changed`） | 缺口（见 §7 缺口 3） |
| `get/create/edit/pause/resume/complete/block/clear` 8 个端点 | 本内核有 get/create/edit/pause/resume/clear（6 个）；complete/block **仍缺** | 缺口（审计 G4，不属本任务） |
| CAS（`GoalRef{id,revision}`） | 未实现（端点只收 sessionId） | 缺口（审计 G5，不属本任务） |
| 默认 maxGoalRounds 256 | `kDefaultMaxGoalRounds = 256` | 已对齐 |
| 轮次耗尽自动 `block({code:'round-limit'})` | 未实现（只 disarmed） | 缺口（审计 G10，不属本任务） |

---

## 3. 字段映射：旧 `goals.json` -> `goal/change`(create)

迁移实现：`agent_ops.cc` 的 `LegacyRecordToBaselineChange`（读侧触发，见 §4）。

| 旧 goals.json 字段 | 事件字段 | 转换规则 |
|---|---|---|
| `id` | `goal.id` | 空则生成 `goal-<uuidv4>` |
| `revision` | `goal.revision` | <1 按 1；旧内核每次写 +1，语义一致 |
| `objective` | `goal.objective` | **trim 后必须非空**，否则整条丢弃（原版 resolveObjective 口径） |
| `phase` | `goal.phase` | 非法值一律降级 `paused`（绝不让它自动续跑）；`blocked` 且 blockedReason 不合法时也降为 `paused` |
| `blockedReason` | `goal.blockedReason` | 只在 `phase==='blocked'` 且 code=`round-limit`、message 非空时保留；否则整个降级 paused，不伪造 reason |
| `roundsStarted` | `roundsStarted` | <0 按 0 |
| `createdAt` | `createdAt` | ≤0 时退到 `updatedAt`，再退到 now |
| `updatedAt` | `updatedAt` | 小于 createdAt 时取 createdAt（原版要求 updatedAt ≥ createdAt） |
| `maxGoalRounds` | `goal.maxGoalRounds` | <1 按 256 |

旧表里**没有**的东西：`lastRef`、`seenGoalIds`。前者只在 clear 之后有意义（本内核 clear 直接写墓碑，
所以不需要从旧表推），后者从第一条 create 起累积。

---

## 4. 迁移方案（向后兼容）

**触发点**：`LoadGoalState`（`agent_ops.cc`），每次 `goals/get` 与每个写端点都先走它。

算法：
1. 读该会话的事件流（磁盘 jsonl + 引擎内存里的 `pending_wire_events`）；
2. 严格折叠；
3. 若折叠结果「没有当前目标」**且**「日志里从未出现过 goal/change」**且**
   `goals.json` 里有该会话的记录 → 把旧记录转成一条 `operation=create` 的
   `goal/change` 追加进日志；
4. 追加成功后删除 `goals.json` 里该会话的记录（`RemoveLegacyGoal`）；
5. 迁移只在第一次读到该会话时发生，之后 `saw_change` 恒真，不会重复迁移。

**为什么必须放宽 create 的三条约束**（偏差 D1）：原版 `fold.ts:289-294` 要求
`revision===1 && phase==='active' && roundsStarted===0`。旧安装的目标可能已经
`paused` / `roundsStarted=3` / `revision=7`。若照原版严格校验，迁移必然失败，
旧用户的目的就丢了。所以：**只在这条日志里还没有任何 goal/change 时**（首次基线）
放行任意合法 phase / revision≥1 / roundsStarted≥0；一旦出现过 change，后续
所有 create 仍按原版严格校验。这条偏差在 `goal_fold.h` 头注释的 D1 与
`goal_fold.cc` 的 create 分支注释里都写明了。

**兼容旧日志的第二处偏差**（D2）：本内核在 goal 事件上线**之前**就往日志里写过
`source.kind='goal'` 的 user/message（续跑提示，见 engine.cc 的续跑分支）。
按原版 `fold.ts:321-331`，这种消息前面没有当前目标 → 抛
`goal round ... is not the next admitted round`，整个会话的历史目标都会被判失败。
所以：**在见到第一条 goal/change 之前忽略 goal 来源的 user/message**；见到之后完全严格。

**旧数据的实际形态实测**（真机 `goal_round_probe` 升级后跑）：
`/data/local/tmp/goal_round_home` 下已无 `goals.json`（端点不再写它），
每个会话的 jsonl 里有 1-2 条 `goal/change`，形如：

```json
{"type":"goal/change","seq":0,"time":1796325215386,"data":{"kind":"goal/change","version":1,"operation":"create","goal":{"id":"goal-8d043cd5-...","revision":1,"objective":"probe goal B","phase":"active","maxGoalRounds":10},"roundsStarted":0,"createdAt":1796325215386,"updatedAt":1796325215386}}
```

---

## 5. 落地改动清单

| 文件 | 改动 | 行数（改后） |
|---|---|---|
| `dsh-core-cpp/src/session/include/dsh/session/goal_fold.h` | **新增**：折叠状态、`ApplyGoalEventToFold`、`FoldGoalEvents`、`GoalProjectionOf`、`GoalActivationOf`、`GoalViewOf`，头注释含完整原版 file:line 与两处偏差 D1/D2 | 134 |
| `dsh-core-cpp/src/session/goal_fold.cc` | **新增**：严格解码（snapshot/ref/blockedReason/载荷字段集）+ 转移校验 + 折叠 + 视图 | 619 |
| `dsh-core-cpp/src/session/CMakeLists.txt` | 把 `goal_fold.cc` 编进 `dsh_session` | +1 行 |
| `dsh-core-cpp/src/core/agent_ops.cc` | 目标存储从 goals.json 换成事件流：新增会话日志定位/读取、`GoalEventIo`、`LoadGoalState`、`CommitGoalChange`、迁移助手；6 个端点全部改写；`ReadGoalView`/`AdvanceGoalRound` 改成折叠式 | 66-1136 行区间大改（全文 1204 行，diff +653/-312） |
| `dsh-core-cpp/src/session/probes/goal_fold_selftest.cc` | **新增**：纯折叠自测（6 组 36 条断言） | 272 |
| `dsh-core-cpp/src/session/probes/goal_migration_probe.cc` | **新增**：真机端到端探针（迁移/幂等/clear/再 create/pause/resume/edit 写事件） | 325 |

`engine.cc` **一行未改**（续跑驱动的前置声明 `ReadGoalView`/`AdvanceGoalRound` 签名不变，
语义从「读写 goals.json”换成「读折叠 + 只校验」——见 `agent_ops.cc` 的 goal 续跑段注释）。
`events.h`/`events.cc`/`engine.h` 未改（本任务写范围只有 `agent_ops.cc` 与 `session/`）。

---

## 6. 真机实测（emulator-5554，NDK 27.2 x86_64）

### 6.1 纯折叠自测 `goal_fold_selftest`（failures: 0）

```
[1] 完整生命周期：create -> edit -> pause -> resume -> complete -> clear   14/14 ok
[2] 严格拒绝：坏载荷 / 跳 revision / 改 objective 的 pause                  7/7 ok
[3] 迁移兼容：基线 create（revision>1 / roundsStarted>0）                  4/4 ok
[4] 旧日志兼容：goal/change 之前的 goal 续跑消息被忽略                      2/2 ok
[5] 轮次账本严格性：跳号 / 超上限 / revision 不匹配                         5/5 ok
[6] 非目标事件被忽略（turn/step/tool 等）                                  3/3 ok
=== failures: 0 ===
```

### 6.2 端点端到端 `goal_migration_probe`（failures: 0）

覆盖并全部通过（35 条断言）：旧 goals.json 迁移、迁移后文件记录删除、
重复读不重复迁移、clear 墓碑（含 cleared/clearedAt）、clear 后 get 回 null、
clear 后再 create 换新 id、已有 active 目标时 create 被拒（GOAL_ALREADY_EXISTS）、
pause/resume/edit 的 revision 递增与日志事件、`goal/change` 行内**无 surfaceOp**。

### 6.3 续跑回归 `goal_round_probe`（failures: 0）

原有 4 个场景（轮次上限 / maxAutoRounds 安全阀 / 暂停不续跑 / 网关报错不续跑）
在改成事件溯源后行为不变，全部 ok —— 说明 engine.cc 的续跑判定没被破坏。

---

## 7. 未确定项与风险（如实列出）

1. **投影没有进 session/list**。原版 `goal` 是 `SessionProjectionMap` 的键
   （types.ts:128-138），客户端 `useProjection('goal')` 读的是会话列表快照里的
   `projections.values.goal`。本内核的 `EventFolder::summary()`
   （`src/session/events.cc` 的 `EventFolder::summary()`（约 185 行））只装 `title` 一个键，所以 Web 插件仍读不到
   `goal` 投影，只能走 `goals/get`（Flutter 与 `ctx-data.js` 的 shim 都走后者）。
   要补需要改 `events.h/events.cc`（本任务写范围外）+ 让 `EventFolder` 折叠 goal
   事件，且 summary 会从 O(n) 变成还要读 goal 状态。
2. ~~**空白会话上的目标在进程重启后会丢**~~ **已修（task-94）**。原先 `AppendEvent`
   对「还没有任何对话内容」的会话把**所有**事件都暂存在内存（`pending_wire_events`），
   不落盘，所以「新建会话 -> 立刻设目标 -> 一次都不发消息 -> 重启 App」目标会消失。
   核过原版后确认这是本内核的偏差：原版的 first append 与事件类型无关
   （`dsh-session-persistence-jsonl/src/storage.ts:549-553` 把每条 `session/event` 都
   路由给写句柄，首次写走 `materialize(header+events)`），`goal/change` 就是 first
   append。原版靠 `blank` 投影 + 客户端显隐（`list.ts:51`、`client/tree.ts:229-248`）
   来避免「一堆空会话」，而不是靠不落盘。现在 `AppendEvent` 只把 `session/title`、
   `session/archive` 这两种装饰事件暂存，`goal/change` 直接物化。
   探针 `tools/blank_goal_probe.cc` 实测 49/49 通过（含跨重启 D1-D3、pending 补写
   顺序 G1-G9）。**遗留的用户可见限制**：goal/change 不清 `blank`（原版同样），
   所以这种会话仍被服务端 `session/list` 的 blank 过滤挡住（A1 审计 P1 第 8 条，
   另一个改动）；目标不丢，但要进入那个会话才看得到目标条。
3. **`goal/changed` 通知仍未发**。原版 `domain.ts:104-115` 有这条 cordis 事件，
   goal-round-driver 靠它重启驱动（`dsh-goal-round-driver/src/index.ts:302-313`）。
   本内核仍只发 `goal/activation-changed` + 客户端 dataChanged。审计 G13 仍成立。
4. **CAS 仍缺**（审计 G5）：端点只收 `{sessionId}`，模型拿旧 revision 去 edit 会
   静默覆盖用户修改。事件溯源后**具备**了实现 CAS 的全部材料（`revision` 就在
   折叠结果里），但改 wire 形状会打断 Flutter 客户端，故本任务不动。
5. **complete / block 端点仍缺**（审计 G4）：`GoalView` 里的 `blockedReason`
   现在只能从迁移来的旧数据里出现，新产生的目标永远拿不到 blocked 状态。
   `ApplySnapshotChange` 已经支持这两种 operation（有 selftest 覆盖），缺的只是
   端点接线（`endpoints.cc` 与本任务写范围内的 `agent_ops.cc`）。
6. **读取路径的 O(目录数) 开销**：`FindSessionLogPath` 枚举 `<home>/sessions/*`
   找文件名。子目录数 = 用过的 cwd 数量（通常个位数），实测无感；但极端情况
   （几百个工作区）会变慢。根治要把 cwd 写进会话头或索引。
7. **折叠失败时端点会报错而不是回空**：这是有意为之（回空会让用户以为目标丢了），
   但如果日志里真的混进了坏事件，该会话的目标会一直报错。目前没有修复工具。
8. **两处过期注释（不在本任务写范围，留给后续）**：`dsh-core-cpp/src/core/commands.cc:92`
   仍写着「目标的唯一事实来源是 goals.json」；`dsh-core-cpp/src/pluginhost/include/dsh/pluginhost/event_bus.h:146`
   仍写着「目标（goals.json）变了」。两处现在都不成立（目标在会话事件流里），
   但这两个文件不属于本任务写范围，未改。
9. **未跑全量构建**（按任务约束）：只做了 `clang++ -fsyntax-only` 与两个探针的
   目标文件编译 + 链接（`-fPIC` 与 CMake 的 `CMAKE_POSITION_INDEPENDENT_CODE ON` 一致）。
   全量 cmake 与 16 段 bridge 探针由协调者串行执行。
