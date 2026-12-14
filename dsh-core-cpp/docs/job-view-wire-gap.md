# job/list 的 wire 差异核对清单（JobViewJson vs 上游 JobView）

状态：待拍板。本文只记录事实与影响面，不含修法结论；内核侧改动（agent_ops.cc）不在本次范围内。

## 一句话

内核 `job/list` 回的记录与上游 `JobView` **字段名和 output 类型都对不上**。任何消费上游 `JobView` 的组件（ui-jobs 的 JobsSection / JobsRunningIndicator，以及 job_output 的卡片模型）拿到真实行都会读错字段或读到 undefined。

## 内核发什么（<REPO_ROOT>/dsh-core-cpp/src/core/agent_ops.cc:374-384）

```json
{
  "id": "job-xxxx",
  "command": "<命令行>",
  "status": "running | stopping | completed | killed | failed",
  "startedAt": 1700000000000,
  "finishedAt": 1700000002000,     // 可选：仅已结算
  "exitCode": 3,                    // 可选：仅已结算
  "output": "line1\nline2\n"       // 字符串（已保留输出）
}
```

记录结构见 `JobRecord`（agent_ops.cc:356-369），对外包装见 `JobViewJson`（agent_ops.cc:374-384）。

## 上游要什么（<DSH_SRC>/packages/jobs/jobs/src/view.ts:64-101）

```ts
interface JobView {
  id: JobId
  kind: string                       // 生产者种类
  label: string                      // 生产者给的一行标签
  owner?: SessionId
  outputLimitBytes?: number
  status: JobStatus
  progress?: string
  detail?: string
  exitCode?: number
  startedAt: number
  finishedAt?: number
  output: { total: number; earliest: number; spillPaths?: readonly string[] }
}
```

## 逐字段差异

| 字段 | 内核 | 上游 | 差异 | 后果 |
| --- | --- | --- | --- | --- |
| id | `id` | `id` | 一致 | — |
| 标签 | `command` | `label` | 名字不同 | 读 `label` 得 undefined |
| 种类 | 无 | `kind` | 内核不发 | 读 `kind` 得 undefined |
| owner | 不发 | `owner?` | 内核用内部字段过滤，不对外发 | 上游按可选处理，可接受 |
| status | 同五态 | `JobStatus` | 一致 | — |
| progress | 无 | `progress?` | 内核不发 | 可选，可接受 |
| detail | 无 | `detail?` | 内核不发 | 可选，可接受 |
| exitCode | `exitCode?` | `exitCode?` | 一致 | — |
| startedAt / finishedAt | 同名字 | 同名字 | 一致 | — |
| **output** | **字符串** | **`{total, earliest, spillPaths?}`** | **类型不同** | **最严重：`job.output.total` 必炸** |
| outputLimitBytes | 无 | `outputLimitBytes?` | 内核不发 | 可选，可接受 |

## 影响哪些组件

`packages/client/ui-jobs/src/client/JobsSection.tsx`：
- `isObservable(job)`（:79-81）第一句 `job.output.total > 0` —— output 是字符串时读 `undefined > 0` 为 false，不会立刻抛，但会让所有行都判成不可观测；
- 行渲染（:439-460 起的 `JobItem`）与状态/时长展示依赖 `status`、`startedAt/finishedAt`、`detail/progress`、`label`；`label` 缺失时标题栏空白。

`packages/client/ui-tool/src/client/tool/models/control-details-model.ts:57`（`jobList`）：`job_list` 工具结果的卡片模型，同样按 `JobView` 读，受影响。

## 当前处置（已在 ctx-data.js 落地，见 src/pluginhost/shims/ctx-data.js 的 jobs 观测面）

在 `ctx.jobs` 的规约层做据实推导，不改内核 wire：

| 上游字段 | 现状来源 | 推导规则 |
| --- | --- | --- |
| id / status / startedAt / finishedAt / exitCode | 内核原样 | 直接映射 |
| kind | 内核未发 | 命令首词；shell 命令取其第一个非旗标词；推不出给空串 |
| label | 内核未发 | 命令首行（空白压平）截断 80 字符 |
| detail | 内核未发 | 仅 `exitCode != 0` 时写 `exit code: N`，其余省略 |
| output.total | 内核字符串 | 该字符串的真实 UTF-8 字节数 |
| output.earliest | 内核无 retention 丢弃 | 恒 0（4096 字符截断不是 retention 丢弃） |
| output.spillPaths | 内核不落 spill | 省略 |
| progress / outputLimitBytes / owner | 内核不发 | 省略（不填 0、不编造） |

## 建议的内核侧修法（待拍板，本次不做）

`JobViewJson`（agent_ops.cc:374-384）改成上游形状：`kind` 由 `JobRecord` 增一个字段记录生产者种类，`label` 直接复用 `command`，`output` 改成 `{total: <已保留输出的字节数>, earliest: 0}`，`detail` 按 exitCode/超时写。改完可由 ctx-data 的规约层退化成直通（保留兜底以防旧内核）。
