# test/fixtures —— 测试夹具

本目录的每个文件都是**测试输入**，不是产物、不是形状基准。文件名里的 `.records.json`
表示「会话事件流快照」，`.client.js` 表示「原版插件 bundle 副本」。

## 文件清单

| 文件 | 字节 | 来源 | 当前用途 |
|---|---|---|---|
| `chat-node-user.records.json` | 7314 | 真机快照（emulator-5554；首条事件时间 2026-11-23 18:44:58 +08:00） | `test/chat-node-fold.test.js` 的折叠输入 |
| `layout-bottom.client.js` | 1566 | 原版 bundle 逐字副本（`apps/web/tests/fixtures/plugins/fixture-layout-bottom/client.js`） | `test/bundle.test.js` / `strip_shims_check.cjs` / `qjs_shim_probe.cc` |

## `chat-node-user.records.json` 是**历史快照**，不是当前形状基准

这个文件是**真机抓的历史数据**：emulator-5554 上会话
`session-a19e320f-d707-4698-896b-1b270f123c98` 的完整 `session/messages`，
20 条事件、`seq` 0..19、首条 `time` = 1795430698474（= 2026-11-23T10:44:58.474Z）。
文件本身在 2026-11-24 15:37 落盘（`LastWriteTime`），即会话抓下来之后才写的这份 fixtures。

它作为**历史数据**是对的：回放老会话就必须按当年落盘的形状读。但它**不是**、
也**不许**被当成「当前内核输出形状」的基准。做形状断言请以这两处为准：

* `notes/task-53-report.md` —— read / write 的当前形状（逐条带原版 `file:line`）
* `dsh-core-cpp/src/tools/include/dsh/tools/fs_tools.h` —— `FsTools::Read/Write` 的 meta 键

### 它在 read / write 上的过时之处（实测）

该快照抓于 task-53 之前，其中 read / write 两条 `tool/result` 还是**旧形状**：

| 位置 | 快照里的值（旧） | 当前内核（新） |
|---|---|---|
| read `result.text` | `"1: a\n2: b\n3: c\n"`（裸行号，15 字节） | 原版信封 `<path>…</path>\n<type>file</type>\n<content>\n1: a\n…\n(End of file - total 3 lines)\n</content>`（191 字节，含绝对路径） |
| read `result.meta` | `path, offset, limit, lines(数字), endLine, truncated, linesTruncated` | `path, offset, lines[{number,text}], totalLines`，可选 `lang`（扩展名命中语言表时）/ `truncatedByBytes`（仅字节截断时） |
| write `result.text` | `"已写入 notes/hello.txt（6 字节）"`（39 字节 UTF-8） | `<path>…</path>\n<type>file</type>\n<content>\nCreated file\n</content>`（158 字节） |
| write `result.meta` | `path, bytes, diffs` | `path, operation, before, after, diffs` |

旧形状的 C++ 出处（基线提交 956bb81 的 `src/tools/fs_tools.cc:910-916`、`:990-992`），
新形状的 C++ 出处 `src/tools/fs_tools.cc:1739-1757`（read）与 `:1879-1883`（write）。

表中「当前内核」那一列的字节数不是真机跑出来的：它是把 `read-render.ts:152-170`
与 `write.ts:36-43` 的函数体逐字照抄成 JS 后、喂本 fixture 里同一个绝对路径算出的
（191 / 158 字节），并与上面那两段 C++ 的拼接代码逐行核对过。旧形状的 15 / 39 字节
则是 fixture 里 `result.text` 的**实际字节数**。

**另外注意**：快照里 `user/message` 的 `data` 是 `{message, source}`，
而当前内核 `data` **本体**就是 message（`agent_loop.cc:731`，原版
`dsh-session/src/types.ts:315` 的 `'user/message': UserMessage`）。
所以这个 fixture 连 user/message 的形状也不能拿来当基准 —— 它的价值是
「历史数据能被读懂」，不是「当前写出的形状长这样」。

### 为什么采用「加说明文件」而不是「就地加注释」

`.json` 语法不支持注释：给这个文件插一行 `// …` 会让 `JSON.parse` / `require()`
直接抛 `SyntaxError`（已实测 `Unexpected token '/'`），唯一消费者
`test/chat-node-fold.test.js:16` 的 `require(...)` 会在加载期失败，
该文件的 7 条测试全挂（其余 13 个 shim 测试文件不读本 fixture，不受影响）。也**没有**改用
`.jsonc`：那要改消费者 `chat-node-fold.test.js:16` 的 `require`（Node 的
`require` 只按 `.json` 后缀走 JSON 解析），而收益只是省掉一个说明文件。

所以说明放在本 README（同目录、随 fixture 一起被看到），JSON 文件一个字节不动
（SHA-256 `E015B0B9…F0D9C6C3`，与 task-53 报告时相同）。

### 为什么不再抓一份「新形状」fixture

考虑过另存 `chat-node-user.records.v2.json`，否决理由：

1. **没有真机新快照**。手写一份「新形状」等于把当前实现的输出抄一遍，
   它证明的是「代码与其自身一致」，没有独立证据价值；真要覆盖新形状，
   正确做法是重跑真机会话重新抓，那是独立任务（需要 emulator + 完整跑一轮
   read/write），不该在这里伪造。
2. **当前形状已有更强的回归网**：`tools/fs_shape_probe.cc` 在真机跑，源码里
   69 处 `Check` 调用点，覆盖 50 KiB 预算、lang 表、hunk 与原版 `diff@9` 对拍；
   read 正文还与 `_read_expected.cjs`（逐字复刻原版 `read-render.ts`）做过
   逐字节对拍。再加一份手抄 JSON fixture 只会多一份会漂移的副本。
3. **本目录的定位是「测试输入」**：`layout-bottom.client.js` 是原版产物逐字副本，
   本文件是真机历史数据 —— 两者都是**外部来源**。一份自己生成的形状副本
   会把「外部来源」与「实现回响」混在一起，后人更难判断哪份可信。

## 新增 fixture 的规矩

* 外部来源（真机抓包、原版产物副本）优先：它才有独立证据价值。
* 若数据形状会随实现演进，在**本 README** 记下抓取时间、来源、以及「是否当前基准」，
  不要往 `.json` 里塞注释。
* 本目录的 `.json` 不会被 `embed_shims.cmake` 内嵌：`SHIM_FILES` 由「显式列出的
  21 个 `.js`」+「`foreach` 追加的 5 个 `ui-primitives/*.js`」组成，不含任何 `.json`；
  其中本目录的 `test/fixtures/layout-bottom.client.js` 只在
  `DSH_SHIM_TEST_ASSETS=ON` 时内嵌（默认 OFF）。也不参与 `node --test`
  （`*.test.js` 通配不匹配本文件）。
