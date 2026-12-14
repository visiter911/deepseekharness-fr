# SETTINGS-SCHEDULE-CONTRACT

三个新页面（设置 / 插件 / 自动化）的端点契约。**形状照抄原版**，不可自作主张简化。

## 1. settings/*

### 1.1 settings/describe
```js
{}  // 无参数
-> {
  writable: bool,      // 本实现恒 true
  hasDocument: bool,   // 有 settings.json 时为 true
  namespaces: [{
    autoGenerate: bool,
    ns: string,             // 'llm' | 'general' | 'workspace' | 'permission'
    schema: <JsonValue>,    // schemastery 序列化结果，见 §1.5
    value: <JsonValue>,     // 生效值（defaults → base → user）
    base?: <JsonValue>,     // 合成基线
    user?: <JsonValue>,     // 用户层；某字段在此出现即表示被覆盖
    applies: 'live',
    secrets: [{ path: string[], set: bool }],
    revision: int           // 单调递增，写回时带回
  }]
}
```

### 1.2 settings/update(ns, patch, expectedRevision)
浅合并进 user 层。`expectedRevision` 与当前不符 → `settings/conflict`。
返回该 namespace 的新 `SettingsNamespaceView`。

### 1.3 settings/replace(ns, section, expectedRevision)
整体替换 user 层。

### 1.4 settings/mutate(ns, ops, expectedRevision)
```js
ops: [
  { op:'set',   path:['a','b'], value: <JsonValue> },
  { op:'unset', path:['a','b'] }
]
```
空 path 表示 section 根。按顺序应用。

### 1.5 schema 的最小子集
原版用 schemastery，`schema.toJSON()` 产出可重建的 envelope。本实现只需足以驱动表单的**子集**：
```js
{
  type: 'object',
  dict: {
    base_url: { type: 'string',  description: '...', default: '...' },
    api_key:  { type: 'string',  role: 'secret' },
    model:    { type: 'string',  description: '...' },
    theme:    { type: 'union',   list: [ {type:'const',value:'system'}, ... ] },
    enabled:  { type: 'boolean', default: true },
    count:    { type: 'number',  min: 0, max: 100, step: 1 }
  }
}
```
支持的类型：`string` / `number` / `boolean` / `union(const…)`。客户端按 `type` 选控件。

## 2. plugin-inventory/list

```js
{} -> {
  managementAvailable: bool,   // 本实现 false（无动态加载）
  entries: [{
    entryId: string,
    moduleName: string,        // 如 '@deepseek-ai/dsh-session-controller'
    meta?: { title?, description? },
    enabled: bool,
    fiberPhase: 'active' | 'pending' | 'failed',
    diagnostic?: string
  }],
  agentPresets?: []            // 本实现不提供
}
```

## 3. schedule/*

### 3.1 schedule/deliveryLimits()
```js
-> { newSessionIntervalSeconds: number }
```

### 3.2 schedule/create(request)
```js
request = {
  title: string,    // ≤120 字符，trim 后非空
  prompt: string,   // trim 后非空
  timing: ScheduleTiming,
  target?: { kind:'session', sessionId } | { kind:'new_once' } | { kind:'new' }
}
-> ScheduleCatalogEntry
```

ScheduleTiming 七种：
```js
{ kind:'after',   after_seconds: number }
{ kind:'at',      at: { at: '<RFC3339 UTC>' } }        // 原版 AtInput
{ kind:'every',   every_seconds: number }
{ kind:'daily',   daily: { time:'HH:MM', timeZone:'<IANA>' } }
{ kind:'weekly',  weekly: { time:'HH:MM', timeZone:'<IANA>', weekdays:[1..7] } }
{ kind:'cron',    cron: { expression:string, timeZone:string } }
{ kind:'rrule',   rrule: string }
```
**本实现只支持** `after` / `at` / `every` / `daily` / `weekly`；`cron` 与 `rrule` 返回 `schedule/input-invalid` + code `invalid_rule`。

### 3.3 schedule/list({active?, limit?, offset?})
```js
-> { items: ScheduleCatalogEntry[], shown, total, limit, offset }
```
limit 1..500，默认 100。排序：active 优先，然后按 scheduledAt 升序。

### 3.4 schedule/catalog()
```js
-> ScheduleCatalogEntry[]   // 全部，不分页
```

### 3.5 schedule/view({id})
```js
-> ScheduleCatalogEntry | { id, code: 'schedule_not_found' }
```

### 3.6 schedule/edit({id, action, title?, prompt?, rrule?, target?, active?, expectedUpdatedAt?})
```js
action: 'update' | 'delete'
-> ScheduleCatalogEntry | { id, deleted:true } | { id, code:'schedule_not_found' }
```

### 3.7 ScheduleCatalogEntry
```js
{
  id: 'schedule-<uuid>',
  kind: 'rrule' | 'cron' | 'every' | 'after' | 'at' | 'daily' | 'weekly',
  title: string,
  prompt: string,
  scheduledAt: '<RFC3339 UTC>',   // 下一次触发时刻
  target: { kind, sessionId? , create? },
  involvedSessionIds: string[],
  status: 'active' | 'paused' | 'ended',
  createdAt: '<RFC3339 UTC>',
  updatedAt: '<RFC3339 UTC>',
  // 视 kind 附加：afterSeconds / everySeconds / time / timeZone / weekdays / expression / rrule
}
```

## 4. 错误码

| code | 何时 |
|---|---|
| `settings/rejected` | ns 未注册或写入被拒 |
| `settings/conflict` | expectedRevision 不符 |
| `schedule/input-invalid` | timing / title / prompt 非法 |
| `schedule_not_found` | id 不存在（注意：这是**值里的 code**，不是 RemoteError） |
| `gateway/not-found` | 端点未实现 |

