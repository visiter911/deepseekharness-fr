# dsh-download-page

局域网下载页的 DSH 插件。手机/其它设备打开 http://<本机 LAN IP>:8899/ 就能看到当前可下载的文件列表
并点链接下载；**其它 agent 通过工具 download_add 提交文件**，不再需要手动拷进 _share/，
也不用改代码加文案。

## 它解决什么

旧形态 tools/share_server.js（282 行纯 CLI）有三个硬限制：

1. 只能手动把文件拷进 _share/，没有「提交一个可下载文件」的接口；
2. 每个下载项的标题/标签/说明是硬编码的 NOTES 表，加一项要改代码；
3. listApks() 只认 .apk。

本插件把这三件事拆开：登记表 downloads.json 是唯一事实来源，页面/JSON 接口/下载都读它；
agent 用工具写它；文件类型改成「拒绝可执行」而不是「只收 apk」。

## 目录与职责

| 路径 | 职责 |
|---|---|
| index.js | 插件入口：name / inject / apply(ctx, config)。播种登记表、注册三个工具、挂 GUI 前缀路由、桌面独享隔离 listener |
| src/catalog.js | 登记表读写（原子写 + 进程内串行）、addDownload / removeDownload / listDownloads、文件名与扩展名校验、首次播种、hash |
| src/page.js | HTML 渲染（从 tools/share_server.js 的 renderCard/renderPage 搬来改造）、content-type 映射、下载响应头 |
| src/http.js | 三个路由的处理器（/、/api/items、/<文件名>），CLI 与插件共用一份 |
| src/seed.js | 旧 NOTES 文案，只在「登记表不存在」时用于首次播种 |
| src/cli.js | node src/cli.js 8899 命令行形态（旧用法保留） |
| src/tool-def.js | 本地 defineTool（照 dsh-image-gen/tool-def.js 的形状，零运行时依赖） |
| cordis.patch.yml | bundle patch：profile 里怎么插入本插件（默认端口 8899） |
| tests/ + tools/ | 六个验证用例 + junction/汇总脚本 |

## 给 agent 的工具

### download_add

| 参数 | 类型 | 必填 | 说明 |
|---|---|---|---|
| path | string | 是 | 要登记的文件绝对路径；**basename 就是下载页上的名字** |
| title | string | 否 | 卡片标题，留空用文件名 |
| tag | string | 否 | 卡片小标签（如「推荐」「测试包」） |
| notes | string[] | 否 | 卡片说明行，最多 20 条、每条 500 字 |

行为：校验文件存在 -> 校验发布名/扩展名 -> **拷贝**到发布目录（不是移动）-> 算 sha256 -> 原子写登记表。
返回（JSON）：

```json
{ "ok": true, "name": "demo.bin", "title": "演示包", "size": 2063,
  "sha256": "...64 hex...", "url": "http://192.168.1.114:8899/demo.bin",
  "page": "http://192.168.1.114:8899/", "replaced": false }
```

失败返回 { "ok": false, "error": { "code": ..., "message": ... } }，错误码：

| code | 含义 |
|---|---|
| invalid-path | path 为空 |
| not-a-file | 路径不存在 / 不是普通文件 |
| invalid-filename | 名字为空、超 200 字、含路径分隔符或控制字符、隐藏文件 |
| reserved-name | downloads.json / index.html / api / health、.tmp/.idsig 附属文件 |
| dangerous-extension | 可执行/危险扩展名（见下） |
| invalid-notes | notes 不是字符串数组 |
| copy-failed / copy-mismatch | 拷贝失败 / 拷贝后大小不一致 |
| catalog-write-failed | 登记表写入失败 |

### download_list

无参数。返回 { ok, count, page, items:[{name,title,tag,notes,size,sha256,addedAt,url,exists,onDiskSize}] }。
exists 标明发布副本是否还在盘上（登记项在、文件被手删时是 false）。

### download_remove

参数 name（必填，精确匹配登记项）。删登记项 + 删发布目录副本；源文件不动。
返回 { ok, name, item, fileDeleted, warning? }，错误码 not-found / invalid-filename / catalog-write-failed。

## 文件类型策略：白名单语义 + 黑名单实现

不用白名单枚举（那样每来一种新交付物就得改代码），而是**默认放行 + 拒绝可执行/危险后缀**：

- 拒绝：.exe .msi .msp .com .scr .pif .cpl .sys .drv .bat .cmd .ps1 .psm1 .psd1 .vbs .vbe .js .jse
  .wsf .wsh .wsc .hta .lnk .url .reg .inf .scf .gadget .application .jar
- 允许（举例）：.apk .zip .tar .gz .tgz .bz2 .xz .7z .rar .bin .img .iso .pdf .txt .md .json .png .jpg
  .webp .gif .mp4 .webm .mp3 .wav .csv .whl，以及**任何其它**后缀（走 application/octet-stream）

理由：这个页面是「下载柜」，威胁模型是**收下的设备双击就执行**，不是「字节在传输中被篡改」
（后者用页面上的 SHA-256 比对就够了）。所以判据是「这个后缀在 Windows/macOS 上双击会不会执行或被
当成安装包」，而不是「这个字节流是什么格式」。.tar.gz 取最后一个点判成 .gz，不会误伤；APK 本身就是
安装包，但它需要用户显式在手机上点安装，和 .exe 的「桌面双击即跑」不是一个威胁等级，照常放行。

.idsig（APK 签名附属文件）也拒绝：它总是和同名 apk 一起被拷进 _share/，登记它只会让页面多一张
无意义卡片。

## 同名重复 add：覆盖

同一个 basename 再 download_add 一次，走**覆盖**：登记项替换成新内容、发布副本替换成新字节、
replaced 返回 true。理由：

1. 发布名来自 basename，调用方没有改名能力，所以「同名」几乎总是「同一个交付物的新一版」
   （重建 APK、重打包 zip），报错只会逼调用方先 remove 再 add；
2. 页面按名字做下载链接，**同名两条**会让链接指向哪一条变成未定义行为；
3. 覆盖时先拷副本（唯一 tmp + rename）再改登记表，失败发生在拷贝阶段时旧条目仍然完整。

实现上整段「读-改-写」在进程内串行队列里（serialize()），两个 agent 同时 add 不会互相覆盖；
登记表写入是 .tmp-<rand> -> rename，不会留下半截 JSON。

## 页面与接口

| 路由 | 说明 |
|---|---|
| GET/HEAD / | 下载页（渲染登记表全部条目） |
| GET/HEAD /api/items | 登记表 JSON（agent 也能直接 curl 查） |
| GET/HEAD /<文件名> | 下载。名字必须精确命中登记表，且结果仍在发布目录内（不拼路径） |

端口沿用 **8899**：本机已有只针对该端口的入站防火墙规则（_share/_fw.ps1，
DisplayName = DSH APK share 8899），换端口要再加一条规则。

## 手机端降级行为（重要）

手机内核的插件宿主（dsh-core-cpp/src/pluginhost/shims/ctx-compat.js）只有
ctx.webServer.register({kind, path, handler})，而且：

- **没有 ctx.isolate / ctx.plugin**：起不了第二个 listener，也就没有 8899；
- **不认 auth 字段**（桌面 WebServer 的 route 上虽写着 auth: anonymous，该实现本身也不做鉴权）；
- 插件路由**沿用内核 cookie 鉴权**（Engine::HandleHttp 里 route 分发点位于认证之后）。

所以本插件在两端行为不同：

| | 桌面（完整形态） | 手机内核（降级形态） |
|---|---|---|
| 8899 独立 listener | 有 | **无** |
| 页面位置 | http://<LAN IP>:8899/ | GUI 端口的 /download-page |
| 局域网其它设备能打开 | 能 | **不能**（需要内核 cookie） |
| 工具返回的 url | 绝对地址 http://<LAN IP>:8899/<name> | 相对路径 /download-page/<name>，page 为 null |
| sha256 | 计算 | **不计算**（手机内核 crypto.createHash 明确抛 TypeError），登记项 sha256 为 null，页面显示「未计算」 |
| 下载实现 | createReadStream 流式 | 整包读入内存后一次写出（大文件会占 JS 堆） |

应用启动时会在日志里明确写一行：

> download-page: 未取得独立 listener（手机内核或 WebServer 不可用）；只保留 GUI 端口的 /download-page，其它设备无法直接打开

**不会假装起了一个 8899。**

## 登记表

位置：默认 <发布目录>/downloads.json，桌面默认发布目录是 <插件根>/../_share。结构：

```json
{ "version": 1,
  "items": [ { "name": "...", "title": "...", "tag": "...", "notes": ["..."],
               "size": 123, "sha256": "... 或 null", "addedAt": 1796230546014 } ] }
```

- 写入原子：.tmp-<random> -> rename；
- 读-改-写整段串行，并发 add 不互相覆盖；
- 文件存在但不是合法登记表时**报错**而不是静默重置（静默重置会丢光所有登记项）；
- 首次启动（downloads.json 不存在）扫发布目录里的 .apk 自动登记，文案取自 src/seed.js。
  **只收 .apk**：其它历史文件（_fw.ps1、_server.err、.idsig）不该因为一次自动扫描就出现在
  下载页上，要上架请显式 download_add。

## 验证

```sh
node tools/link-deps.mjs   # junction 桌面 app 的 @deepseek-ai 包（仅插件形态用例需要）
node tools/run-tests.mjs
```

| 用例 | 证明 |
|---|---|
| s1-catalog | 登记/覆盖/并发/危险扩展名/原子写/损坏表报错/播种 |
| s2-http | 首页 200、/api/items、下载逐字节一致、HEAD 长度、未登记 404、穿越被拒、POST 405 |
| s3-plugin | 真实 Cordis + 真实 WebServer：工具进 ToolsService、8899 隔离 listener 三条路由可用、GUI 端口看不到根路由、/download-page 降级路由可用、可卸载 |
| s4-cli | 真实子进程起 CLI：首页 200、三个现存 apk 的 HEAD 200 且 content-length 与磁盘一致、GET 实得字节数 |
| s5-phone-fallback | 手机形状 ctx：apply 同步返回、只挂 /download-page、工具注册、url 退回相对路径、显式告警 |
| s6-concurrency | 两个**独立 node 进程**同时 add：两条都进登记表、副本都在、登记表是完整 JSON |

## 实测结果（2026-12-03，本机）

| 项 | 实测 |
|---|---|
| tools/run-tests.mjs | 6/6 suites passed |
| CLI 首页 `GET /` | 200，4974 字节 HTML |
| CLI `GET /api/items` | 200，count=4 |
| HEAD DSH-1.9.2-arm64-v8a.apk | 200，content-length=54610470（= 磁盘 54610470） |
| HEAD DSH-1.9.2-x86_64.apk | 200，content-length=55671323（= 磁盘 55671323） |
| HEAD DSH-1.9.2.apk | 200，content-length=44257224（= 磁盘 44257224） |
| GET DSH-1.9.2.apk | 200，实收 44257224 字节 |
| 经局域网 IP 192.168.1.114 访问 8899 | 200（首页与 APK HEAD 都通） |
| download_add 实测 | 3013 字节文件：拷贝 3013 字节、逐字节一致、sha256 前 12 位 8bac889e9c3e |
| 同名覆盖 | replaced=true，同名记录仍为 1 条，副本变为 1015 字节 |
| .exe 被拒 | code=dangerous-extension，且发布目录里没有 evil.exe |
| download_remove | 登记项与副本都删除，登记表回到 4 项 |
| 登记表播种 | 首次启动扫出 4 个 .apk（含 GSplat），sha256 与页面一致 |

## 怎么注册进 profile（用户自己决定何时装，未执行）

```powershell
# 1) 在 profile 的依赖里加本地链接（只改 profile 的 package.json，本插件目录不含任何权限）
cd "$env:USERPROFILE\.dsh\profiles\desktop"
pnpm add "dsh-download-page@link:<本仓库>/plugins-download-page"

# 2) 在 profile 的 package.json 里把包名加进 dsh.profile.bundles（与其它 bundle 并列）
#    "dsh-download-page"

# 3) 重启桌面 DSH（插件只在启动时加载）。
#    可选：在 profile 的 cordis.patch.yml 里覆盖配置（端口/目录），不写就用插件自带默认值：
#    - id: download-page
#      config:
#        port: 8899
#        shareDir: "<本仓库>/_share"
```

插件自带 cordis.patch.yml（insert 一条 id: download-page、inject: [webServer]、config.port: 8899），
所以只要包名进了 dsh.profile.bundles 就会被加载；要临时停用就在 profile 的 patch 里加
  - id: download-page
    disabled: true

**不要**改 profile 目录下的 `package.json`（本次交付有意不动它）。

## 已知限制

- 手机端没有独立端口，局域网设备打不开（上面表格已写）；要真机局域网可用，需要内核补
  ctx.isolate 与 auth 的语义。
- 手机端 sha256 不计算（crypto.createHash 未实现），页面显示「未计算」。
- 手机端大文件下载会把整包读进内存。
- 手机端**二进制文件下载不保证逐字节一致**：手机内核把插件响应体当作 UTF-8 文本回传
  （`makeWebResponse.end()` 把 Buffer 转成字符串，host.cc 再 JSON 引号化），非 UTF-8 字节
  会在这一层被重新编码。文本类文件没问题；APK/zip 这类二进制请在桌面端用 8899 下载。
  桌面端是真正的流式二进制响应，s2/s3/s4 用例都验证了 sha256 逐字节一致。
- 没有删除/上下线鉴权：谁能访问页面谁就能下载；页面本身不提供写接口（写只走 agent 工具）。
- tools/share_server.js 保持独立可用（未改行为，仅本插件复用同一套渲染逻辑）；两者不要同时占 8899。
