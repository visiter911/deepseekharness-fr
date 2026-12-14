# src/recommend —— 插件市场索引服务 + 推荐空态（gap-B7）

## 这是什么东西

两份东西，对应原版三个包：

| 本模块文件 | 原版对应包 | 原版性质 |
|---|---|---|
| `market_index.h/.cc` | `@deepseek-ai/dsh-plugin-market-index/src/{types,index}.ts` | 纯离线：format-1 索引的 JSON 校验器（334 行） |
| `plugin_market.h/.cc` | `@deepseek-ai/dsh-plugin-market/src/index.ts`（520 行） | 服务：从**用户配置的**索引 URL 抓文档、校验、分页、投影 |
| `plugin_market.cc` 的 `PluginRecommendationDescribe` | `@deepseek-ai/dsh-plugin-recommendations/src/index.ts:87-98` | 服务：读一条推荐卡片的目录文案 |

另外两个原版包**不做**，理由见下节：

- `@deepseek-ai/dsh-personalized-recommendations` —— 原版整个包只有一行
  `export {}`（`src/index.ts:1-2`，原文注释：「Personalized recommendations
  composition; runtime rows live in cordis.patch.yml.」）。它没有任何代码可言。
- `@deepseek-ai/dsh-creation-recommendations` —— 原版 **一个 `@Remote` 都没有**
  （`src/` 里 `@Remote` 命中 0；`lib/` 里方法表命中 0）。它的全部行为靠
  `actionCards` 的卡片记录 + `subagent` 起子 agent + `pluginManager.installBundle`，
  三者手机内核都没有。

## 关键判断：这不是「DeepSeek 公司云服务客户端」

任务书要求「如果是公司云服务，就不该补」。逐个核对原版之后，结论是**不是**：

1. `dsh-plugin-market` 的索引来源是 `Config.indexes`，一个 **volatile `string[]`，
   默认 `[]`**（`src/index.ts:112`）。全包代码里**没有任何预置的官方索引 URL**；
   `listIndexes` 返回的就是「用户在设置里填的那些 URL」（`src/index.ts:179-190`），
   抓取用的也是这个 URL（`src/index.ts:424-444`）。也就是说：**这套服务在设计上
   就是「自带索引源」的客户端，公司那份只是一个可被用户替换的源**。
2. `dsh-plugin-recommendations` 是**纯本地**的：`describe` 读的是本机
   `pluginManager.listBundles()` 与本会话 `actionCards.view()` 的卡片记录
   （`src/index.ts:91-97`），与网络无关。
3. `dsh-personalized-recommendations` 是空文件。

所以本模块的落地方式是：**索引来源完全可配置、一个默认 URL 都不预置**，
与原版行为逐字一致。内核里 grep 不到任何 deepseek 服务地址。

## 端点（5 个，名字逐字照抄原版的 `<service>/<method>`）

| 端点 | 原版出处 | args（kFlat） | value |
|---|---|---|---|
| `pluginMarket/listIndexes` | `plugin-market/src/index.ts:179-190` | `{}` | `[{url, title?, description?, error?}]` |
| `pluginMarket/setIndexes` | `:200-215` | `{urls: string[]}` | `{}`（原版 void） |
| `pluginMarket/search` | `:228-252` | `{url, query}` | `MarketSearchResult` |
| `pluginMarket/readEntryDetail` | `:285-314` | `{url,name,version,language,options?}` | 恒 `detail-unavailable` |
| `pluginRecommendations/describe` | `plugin-recommendations/src/index.ts:87-98` | `{agentId, callId}` | 恒 `refused` |

**`pluginMarket/entry` 刻意不开端点**：原版 `entry()`（`index.ts:263-266`）没有
`@Remote` 装饰器，方法表 `lib/typert.host.js:196-393` 里只有上面四个。它是进程内
方法，只被 `plugin_market` 工具的 `list_versions` 调（`tools.ts:127`）。本内核没有
那条工具链，因此不造一个原版不存在的端点。

## settings namespace：`plugin-market`（新增，理由）

为什么必须新增（任务要求先确认 `settings/endpoints.cc` 没有同类）：该文件里搜
`indexes` / `marketplace` / `recommend` **零命中**，这是本项目第一次出现的命名空间。

字段名逐字照抄原版 `PluginMarket.Config`（`src/index.ts:111-124`）的 camelCase：

| 字段 | 原版行 | 原版默认 | 本内核 |
|---|---|---|---|
| `indexes` | `:112` | `[]`（volatile） | 多行文本，一行一个 URL；空 = 不配置任何源 |
| `fetchTimeoutMs` | `:113` | 15000 | 透传（1..INT_MAX） |
| `maxBytes` | `:114` | 128 MiB | 收口到 8 MiB（`net::HttpRequestOptions` 的硬顶） |
| `cacheTtlMs` | `:115` | 600000 | 只保留形状（本内核不缓存文档） |
| `detailMaxBytes` | `:116` | 1 MiB | 只保留形状（本内核不读详情） |

`indexes` 用 `StringField` 而不是数组表单，是因为本内核的设置 schema 是
schemastery 子集、Flutter 设置页没有「多行文本 → 迭代器」渲染器；读取侧按行
拆开，语义与原版数组一致。

## 与原版的偏离清单（如实列出，逐条有原因）

| # | 偏离 | 原因 | 影响 |
|---|---|---|---|
| D1 | **不缓存索引文档**：每次 `search` 现抓 | 原版 `cacheTtlMs` 缓存需要后台失效线程，本内核没有事件循环 | 结果永远最新；`refresh` / `fetchedAt` 只做形状接受 |
| D2 | `MarketCompatibility.runtimeVersion = "0.1.0"` | 内核是独立实现，没有桌面发行版版本号；冒充 `0.2.2-rc.5` 会让「兼容」判据变成谎话 | 声明了 `engines.dsh` 的版本一律判 `compatible:false`（无法评估就如实说不兼容），并给出真实 runtimeVersion |
| D3 | 没有 SemVer 范围**求值**，只有**语法校验** | 原版 `semver.satisfies` 需要一个可比的运行时版本；见 D2，本内核不做这项求值 | `IsSemverRange` 实现 node-semver `validRange` 的子集（精确/x/~/^/比较符/连字符/多空/并集） |
| D4 | `MarketListingVersion.update` 恒 `false` | 原版要 `pluginManager` 的 `pinnedGitOrigin`，内核 `plugin/list` 只记 `source` 字符串 | 不会出现「可原地更新」的提示 |
| D5 | 文本搜索不做编辑距离模糊匹配，CJK 不切重叠二元组 | 原版依赖 MiniSearch 的整套索引结构与 NFKC 归一；搬进来等于内核里再养一个全文索引 | 布尔匹配（小写 + 词前缀/子串）；召回率略低，形状与错误码不变 |
| D6 | `relevance` 排序与 `index` 同序 | 布尔匹配没有分数可比 | 只在用户明确按 relevance 排时可见 |
| D7 | `readEntryDetail` 恒回 `detail-unavailable{reason:"git-unavailable"}` | 详情文档要从 npm CDN（jsdelivr/unpkg/npmmirror）或 Git 部分克隆读；内核两者都没有 | 明确报错，不编假文档 |
| D8 | `eligible()` 不实现，`describe` 恒回 `refused{reason:"unknown"}` | `eligible` 需要 `BundleInfo` 的 `official`/`optional`/`availability`/`readOnlyReason`/`error` 五个字段，内核的插件清单一个都没有 | 空态；不编造 title/description |
| D9 | `setIndexes` 写的是设置层 `plugin-market.indexes`（string），非 `string[]` | 见上节 schema 限制 | 客户端读回来是「一行一个 URL」的文本 |
| D10 | 索引文档字节上限 128 MiB → 8 MiB | `net::HttpRequestOptions.max_response_bytes` 硬顶 8 MiB | 超大索引会被截断后判 parse 失败，不静默成功 |

## 为什么 creation-recommendations 只做空态

原版 `dsh-creation-recommendations/src/index.ts`（385 行）做的事是：
用户点「创建」→ `subagents.startActivation` 起一个 `cordis` 预设子 agent
（`index.ts:269-294`）→ 让它写出一个**可热插拔的 client 页面插件** →
`validateGeneratedBundle` → `cp` 到 profile 目录 → `pluginManager.installBundle`
（`:317-320`）。

这套流程在手机内核上**根本不该补**，四个理由：

1. 没有 `subagent` 服务（内核没有 subagent 会话编排）；
2. 没有 `pluginManager` 的 profile 概念（内核的插件是 `<home>/plugins/<id>/` 目录）；
3. 没有 `cordis` 预设（内核的 `agent-preset` 只是字符串白名单，见 `engine.cc` 的 `CurrentPreset`）；
4. UI 是 Flutter **编译期固定**的，没有「运行期装入一个新页面 slot」的可能 ——
   补出来只能是一个假的「创建成功」。

所以它连端点都不开（原版本来也没有 `@Remote`），只在报告里写明。

## 探针

- `probe/recommend_probe.cc` —— 业务面（空态 / 配假索引后解析 / 校验器逐条规则）。
- `probe/recommend_wire_probe.cc` —— 接线面（5 个端点注册 + kFlat 形状守卫 + 信封）。
- `probe/build_probe.ps1` —— NDK 交叉编译（只单编本模块 3 个 TU，其余吃已有静态库）。

两个探针在 Android x86_64 模拟器（SDK 36）上全绿：`ALL CHECKS PASSED (0 failure(s))`。

## 一个已知约束（必读）

`pluginMarket/*` 的 `EndpointContext` 住在 `src/core/endpoints.cc` 的函数内
`static`（`RecommendContextHolder`），不是 `Engine` 成员。原因：本任务的写入范围
只允许 `src/recommend` 与 `endpoints.cc`，而 `Engine::settings_` 是私有成员；
`engine.h` / `engine.cc` 一行都没动（可用 `git status` 核对）。

约束：该 holder 里的 `list_installed` lambda 捕获了 `Engine* this`。它的生命周期
是进程，但 `Router` 是 `Engine` 的成员 —— `Engine` 析构后 `Router` 同时销毁，
不会再分发任何请求，因此不存在「用已析构的 Engine 跑回调」。FFI 层是单例引擎，
所以也不会有第二个 `Engine` 覆盖这个 holder。
