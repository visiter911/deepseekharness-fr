# DEVIATIONS - 与原版的已知差异

本文件登记「C++ 内核与原版 Node 内核不一致」的全部点。每条必须有：现象、原因、影响、是否可修。

## D-001 会话存储布局

**原版**（实测 `dsh-e2e-home/sessions/--G-deepseekharness_promote--/`）：
```
sessions/
  --<sanitized-cwd>--/
    session-<uuid>/
      session.v4.jsonl.zstd      <- 每会话一个子目录，文件名带版本号，内容是 zstd 压缩的 JSONL
```
实测 91 个会话全部是这个形状；文件头 `28 b5 2f fd` 是 zstd magic。

**本实现**：`<id>.jsonl` 扁平文件，未压缩。

**原因**：压缩需要引 zstd（第三方库）或自己实现（约 3k 行）。首个里程碑优先跑通协议。

**影响**：
- 不能直接读原版已有的会话历史（升级时旧会话不可见）；
- 磁盘占用约为原版的 3-5 倍（JSONL 文本 vs zstd 压缩）。

**可修**：是。两种做法——
1. 链 `zstd` 静态库（MIT/BSD，android 可编）；
2. 先不压缩但**改目录布局**为 `<id>/session.v4.jsonl`，至少路径形状对齐，为将来加压缩留位。

## D-002 session/list 的 projections 形状

**原版** `SessionProjectionHints`：
```ts
{ kind: 'cached' | 'sequenced', asOfSeq: number, values: {...} }
```

**本实现**：只给 `{values:{title}}`，缺 `kind` 与 `asOfSeq`。

**影响**：客户端若读 `projections.kind` 做增量判定会拿到 undefined。
**可修**：是，一行改动（补 `kind:'sequenced'` + `asOfSeq: cursor()`）。
**待办**：进 `src/session/events.cc` 的 `summary()`。

## D-003 无会话删除

原版内核也没有 `session/delete`，故两端一致。若将来原版加了，这里要跟。

## D-004 workspace 挂载缺 cwd 校验

原版 `attachSession` 要求 session header 的 cwd realpath 等于 workspace path。
本实现只做存在性 + 幂等校验，因为 workspace 模块不知道 session store。

**影响**：客户端可以把任意 session 挂到任意 workspace。
**可修**：是，装配层在调用 `AttachSession` 前先查 `SessionStore` 的 cwd。


## D-005 compaction 的计价只有启发式一轨（无路由价 / usage 基线）

**原版**：`ctx.tokenMeter.measure()` 返回的 `nodes[].tokens` 是**路由价**（图片按
adapter 的视觉 token 计价），`heuristicTokens` 才是固定启发式（4 字符/token）；
`totalTokens` 在有 provider usage 时以 usage 为基线 + surface 有符号增量
（K `dsh-token-meter/src/index.ts:151-196`）。

**本实现**：`dsh-core-cpp/src/session/compaction.cc` 的 `MeasureSurface` 只算启发式
一轨，`tokens == heuristic_tokens`，`total_tokens = 工具声明价 + surface 价`。

**原因**：
1. 本内核无图片输入（`llm/openai.cc:405` 注释；`image_url` 全仓仅该注释），两轨恒等；
2. 内核 loop 丢 usage（设计文档 K-10，`loop/agent_loop.cc:117`），没有 usage 基线可复用。

**影响**：阈值与选段的**数字**与原版可比（原版对 CJK 同样低估 2-3 倍，这是原版
已知取舍），但「最近一次真请求的 usage」不参与基线，压缩触发会**偏晚**而不是偏早。

**可修**：取决于 S5（usage 记账）是否落地。落地后把 `total_tokens` 的基线换成
usage，其余算法不动。

## D-006 compaction 设置层的「可选数字」用空串表达

**原版**：`retainTokens` / `maxTokens` 是 `number | undefined`（K
`dsh-compaction-basic/src/config.ts:76/:195-197`），undefined = 继承。

**本实现**：`SettingsStore` 的 schemastery 子集没有「可选 number」形态，所以这两个
字段注册为 `StringField`，**空串 = 未设置**；解析侧（`ParseOptionalInteger`）同时
接受数字与数字字符串，空串按继承处理。

**影响**：设置页面上这两个字段是文本框而不是数字框。语义与原版一致。

**为什么不做成 NumberField + 哨兵值**：哨兵值（如 -1）会把「未设置」伪装成一个合法
数字，序列化出去再读回来就分不清了；空串是本内核 bridge.port / image.timeout_ms /
web-deepseek-api.count 已经在用的同一口径。

## D-007 压缩后不新起 request 序列（缺 `startsSeries` 语义）

**原版**：surface 代次变化后，下一请求的 `request/header` 带 `reason:'series'` 或
`startsSeries:true`（K `dsh-agent-loop/src/agent.ts:671-697`、
`dsh-session/README.md:110`）。

**本实现**：`request/header` 的 `startsSeries` 恒为 true（每个 turn 都是新序列），
没有「surface 代次」这个量，所以压缩触发的序列重开**没有被单独标记**。

**影响**：客户端与服务端都无法从日志区分「这一条序列是因为压缩而重开的」。
对模型请求本身无影响（消息内容仍然正确）。

**可修**：是——设计文档 D7。需要先有 `replaceGeneration`（现在只有 `replacements`
列表，长度就是代次），在 `request/header` 落盘处比对上一轮的代次即可。

## D-008 reasoning 签名存在 content 块上（原版存在 replayState 信封里）

**原版**：pi-ai 的 thinking 块签名 `thinkingSignature` 持久化在 assistant 消息的
**`source.replayState`** 里（`dsh-llm-pi-ai/src/replay.ts:17-20` 的
`PiAiReplayBlock = {type:'reasoning'; thinkingSignature?; redacted?}`；信封是
`{kind:'pi-ai', version:2, api, provider, model, responseModel?, responseId?,
providerThinkingLevel?, stopReason, prefixDigest?, blocks[]}`，:22-38）。content 块
本身只有 `{type:'reasoning'; text}`（`dsh-llm/src/types.ts:74-78`）。

**本实现**：没有 replayState 通道（`stopReason`/`api`/`prefixDigest` 都没有采集点），
所以签名直接放在 reasoning 块上：`{type:"reasoning", text, signature?}`
（`src/loop/agent_loop.cc` 的 `MakeReasoningBlock`，:86-103）。

**影响**：
- 回传必需的那一项（`signature`）完整保住：anthropic 多轮工具调用不会再 400，
  探针实测签名原样出现在下一轮请求的 `{type:"thinking", thinking, signature}` 里；
- `stopReason`/`api`/`responseId`/`providerThinkingLevel`/`prefixDigest` 仍缺，
  所以「按前缀摘要判断历史思考块是否属于同一请求」的能力没有（见 D-009）；
- 签名与正文在同一块上，因此**任何** reasoning 块都带着它可以带的最大信息，
  不存在「正文在 content、签名在另一个信封」的对齐风险。

**可修**：是。加完整 replayState 需要同时具备 stopReason 与 prefixDigest 两个采集点
（前者要从 provider finish 原因映射，后者要用前缀摘要算法），是一条独立纵切。

## D-009 换模型时不清历史思考块签名（缺 isSameModel 判定）

**原版**：`pi-ai/dist/api/transform-messages.js:87-104` 对 assistant 消息算
`isSameModel = provider && api && model 三者全等`；为假时 thinking 块**整块丢弃**
（含签名）—— 注释写明「Signatures and encrypted reasoning are only valid for the model
that produced them」。另有 prefix-binding.ts:50-58 用 `prefixDigest` 判断签名属于哪个
请求前缀。

**本实现**：两层都没有。签名现在能回传了，所以**同一会话里第二轮换模型/provider 时，
上一轮的 anthropic 签名会被原样发给新模型**。后果依 provider 而异（anthropic 会以
「signature 不属于该请求前缀」拒绝；其它网关可能直接忽略该块）。

**为什么改动前不是问题**：本改动之前没有任何采集点，`reasoning_signature` 恒为空，
思考块走到 anthropic 的回传分支必然降级成 text（anthropic.cc 的 :1150-1160 同口径），
换模型天然安全。

**影响**：换模型 + 上一轮有思考的多轮会话可能 400。
**可修**：是。需要把 assistant 消息的 `source.model`/`source.provider` 传到
`LlmMessage`（现在丢了），在 llm 层做出同模型判定后再决定发 thinking 块还是降级 text。
属新的纵切，未在 task-92 内完成（任务书写明「不要把 anthropic 的签名透给 openai 网关」，
本实现靠「openai.cc 完全不读 signature 字段」满足这一条，但「anthropic 换到另一个
anthropic 模型」这一情形仍缺判定）。
