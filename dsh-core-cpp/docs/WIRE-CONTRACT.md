# WIRE-CONTRACT - 对外 wire 形状（不可擅改）

本文件是 C++ 内核与 Flutter 客户端之间的协议基线。所有形状均来自实测，出处标注在每节。

## 1. 凭据交换

```
GET  /?token=<launch-token>
  -> 303  Location: ./
     Referrer-Policy: no-referrer
     Set-Cookie: dsh-auth-<b64url(sha256(host:port))>=v1.<b64url(payload)>.<b64url(HMAC-SHA256)>;
                 Max-Age=2592000; Path=/; Expires=<HTTP-date>; HttpOnly; SameSite=Strict
```

payload = `{"version":1,"authority":"<host:port>","issuedAt":<ms>,"expiresAt":<ms>}`；
签名密钥由 launch token 经 HMAC-SHA256 派生，**不落盘**，所以进程重启后旧 cookie 失效
（客户端重新交换一次凭据即可）。

**实测约束**：cookie 名里的哈希是 sha256("<host>:<port>")，不含 scheme，且取**完整**
32 字节摘要的 base64url（43 字符）——旧版是前 16 个 hex 字符，已废弃、不再接受。
例：127.0.0.1:18099 -> `dsh-auth-` + 43 字符；写成 http://127.0.0.1:18099 会算出不同的值。

**改动出处**（2026-12-04，task-68 / 审计 A4 #99）：此前 cookie 值就是 launch token
明文（无签名、无有效期、不绑 authority）。现按原版
`@deepseek-ai/dsh-client-connection/src/browser-auth.ts:142-180` 改成签名载荷；
实现在 `dsh-core-cpp/src/core/browser_auth.cc`，探针 `tools/cookie_auth_probe.cc`。
明文 token / 旧 16-hex 名 / 篡改载荷 / 篡改签名 / 过期 / authority 不符，一律 401。

## 2. 一元 RPC

```
POST /api/<namespace>/<method>
content-type: application/json

{ "type": "client-request", "rpcId": "<uuid>", "method": "<ns>/<method>",
  "payload": { "args": { ... } } }

-> 200 { "type": "server-response", "rpcId": "<same uuid>",
         "result": { "ok": true, "value": {...} } }
   或  { "result": { "ok": false, "error": { "code", "message", "details" } } }
```

### args 形状因方法而异（实测，必须逐条对齐）

| 方法 | 正确 args | 错误形状的报错 |
|---|---|---|
| session/list | {_request:{}} | missing "_request"; unexpected "request" |
| session/create | {request:{workspaceId?,cwd?}} | - |
| workspace/create | {request:{path}} | missing "request"; unexpected "path" |
| $events/result | 扁平 {clientId,eventId,outcome} | invalid Remote event result |
| directoryPicker/list | {path?} | unexpected "request" |

这是原版 Typert 装饰器的通用行为：方法的第一个参数若是对象且被包装，就走 request/_request；
$events/result 在 gateway 层单独用 exactKeys 校验，所以反而是扁平的。

## 3. 流：/api/remote.mux

WebSocket，文本帧 JSON。客户端发 open/item/end/cancel，服务端回 item/error/end。

```js
// 打开
{"type":"open","streamId":"<自铸 uuid>","endpoint":"session/follow","payload":{"args":{...}}}
// 上行项（带业务上行时需要）
{"type":"item","streamId":"...","value":{...}}
// 取消
{"type":"cancel","streamId":"..."}
```

### 3.1 $events 流

首帧必须是：
```js
{"type":"item","streamId":"events","value":{"type":"ready","clientId":"<opaque>","host":{"home":"..."}}}
```
clientId 是作答回执的唯一凭据，客户端必须保存并在 $events/result 里原样回传。

后续瀑布事件（实测到的全部）：
```js
{"type":"item","streamId":"events","value":{
  "type":"waterfall","event":"user-questions/request",
  "eventId":"<uuid>","agentId":"session-<uuid>",
  "request":{"questions":[{"id","question","header?","options":[{"label","description?"}],"multiSelect?"}],
             "wait":{"callId","timed?":true}}}}

{"type":"item","streamId":"events","value":{
  "type":"waterfall","event":"approval/request",
  "eventId":"<uuid>","agentId":"session-<uuid>",
  "request":{"toolName":"pwsh","callId":"call_...","reason?":"..."}}}
```

**关键**：waterfall 是 value.type，不是顶层帧 type。早期实现把它当顶层帧匹配，导致面板永不出现。

**审批回执（上行）**：客户端走一元 RPC `$events/result` 作答，args 是扁平
`{clientId,eventId,outcome}`（见 §2），clientId 原样回传 ready 帧给的那个值。
`outcome.value` 是**裸字符串**，不是对象：

```js
{"type":"client-request","rpcId":"<uuid>","method":"$events/result",
 "payload":{"args":{"clientId":"<ready 帧的 clientId>","eventId":"<uuid>",
                    "outcome":{"kind":"result","value":"allowed-once"}}}}
```

| value | 含义（原版注释原文） | 是否放行 |
|---|---|---|
| `allowed-once` | "a one-shot grant"，只对这一次调用生效、授权不落盘 | 勾（**唯一**放行的值） |
| `rejected` | "explicit rejection"，用户明确点了拒绝 | 叉 |
| `cancelled` | "withdrawn request"，请求被撤回（signal abort / 超时） | 叉 |
| `unavailable` | "unavailable answerer"，没有可用的作答通道 | 叉（**fail-closed**） |

**约束**：callers fail closed on `'unavailable'` —— 调用方必须把它与 `rejected` 同等对待，
一律拒绝，不得降级成放行。词表之外的值、以及作答方抛错，一律归一到 `'unavailable'`；
`outcome.kind` 为 `next`（本客户端不接管）或 `rejected`（作答方报错）时同样落
`'unavailable'`，不是 `'rejected'`。

**出处**：`outcome:{kind:'result', value?}` 的 value 是任意 lossless JSON，
`@deepseek-ai/dsh-api-gateway/src/stream-protocol.ts:88-95`、`:118-128`；
value **原样**交给瀑布作答方，`@deepseek-ai/dsh-api-remotes/src/index.ts:150-153`；
四值词表与 fail-closed 约束，`@deepseek-ai/dsh-user-approval/src/types.ts:28-32`；
归一化（默认答案 `'unavailable'`、词表外归一到 `'unavailable'`、作答方抛错吞成
`'unavailable'`），同包 `src/index.ts:293-318`。本内核实现在
`dsh-core-cpp/src/questions/waterfall.cc`（`ApprovalOutcomeName` / `NormalizeApprovalOutcome` /
`Deliver` 的审批分支），探针 `src/questions/probe/approval_outcome_probe.cc`。

### 3.2 session/follow

```js
{"type":"open","streamId":"follow-<ts>","endpoint":"session/follow",
 "payload":{"args":{"request":{
   "address":{"kind":"session","sessionId":"session-<uuid>"},
   "maxMessages":60,"assistantStream":true,"activate":true}}}}
```

activate: true 必须，否则 Agent 不跑、只有快照没有增量。

下行 value 类型：snapshot / event / assistant-stream。

### 3.3 assistant-stream chunk 类型

| chunk | 含义 |
|---|---|
| block-start{index,blockType:'text'或'reasoning'} | 新块开始 |
| text-delta{index,text} | 正文增量 |
| reasoning-delta{index,text} | 思考增量 |
| block-end{index,block:{type,text}} | 块结束，带整块文本 |
| usage / finish | 无文本 |

**baseline 例外**：snapshot.assistantStream.activeAttempt.stream[] 里是已累积整块
{type:'text'或'reasoning', text}，不是 delta。

## 4. 事件与投影

持久事件（session/follow 的 event 帧，以及 session/messages）：
```js
{"type":"event","event":{"type":"<event-type>","seq":<int>,"time":<ms>,"data":{...}}}
```

### 4.1 assistant/message 的 content
```js
{"message":{"role":"assistant","content":[
  {"type":"reasoning","text":"..."},
  {"type":"text","text":"..."}]}}
```
思考是独立 content 块，不是正文块的一部分。只按 block['text'] 拼接会把思考当正文。

### 4.2 session/title
```js
{"title":"...","messageSeqs":[...],"source":{"kind":"fallback"或"provider"或"user"}}
```
标题没有专门的推送帧，它是投影键 title，靠本事件更新。

## 5. 错误码

| code | 含义 |
|---|---|
| gateway/arguments-invalid | args 形状对不上描述符 |
| gateway/internal | 内部错误（含 invalid Remote event result） |
| directory-picker/unavailable | 该后端不支持该能力 |
| workspace/invalid-path 或 name-conflict 或 not-found | 工作区错误 |

