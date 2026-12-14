# JS 侧 React 运行时（QuickJS）

原版 DSH 的 69 个客户端插件编译产物是 `window.__ModuleLoader__.load({ id, factory: require => ... })`
形态，依赖 `react` / `react/jsx-runtime` / `react-dom` / `clsx` 等共享模块。内核跑在
QuickJS 里，没有 DOM、没有 Node、没有 npm，所以这一层用**纯 JS** 重建了这些模块，
并在 JS 侧维护 fiber 树与 hooks 槽，最终产出**宿主元素树**（纯数据，交给 Dart 渲染）。

## 文件清单

### 运行时（内嵌进产物的）

| 文件 | 行数 | 字节 | 作用 |
|---|---|---|---|
| `loader.js` | 300 | 13 535 | `window.__ModuleLoader__` 门面 + CJS 模块注册表 + `__dshComponent` 解析 + `__dshApplyPlugin`（三种插件导出形态的统一调用入口） |
| `_internal.js` | 119 | 4 889 | 共享内核：元素标记、浅比较、deps 比较、children 摊平、currentFiber、调度槽 |
| `jsx-runtime.js` | 53 | 2 298 | `jsx / jsxs / jsxDEV / Fragment`（自动 JSX 运行时） |
| `react.js` | 606 | 20 840 | 元素工厂 + 全部 hooks + memo/forwardRef/context/Children/类组件 |
| `reconciler.js` | 820 | 28 761 | fiber 树、diff、批量 flush、effect 提交、宿主树产出 |
| `react-dom.js` | 116 | 4 439 | `createPortal`（降级）、`flushSync`、`render`/`createRoot`/`unmountComponentAtNode` |
| `clsx.js` | 42 | 1 598 | 最小 `clsx`/`classnames` |
| `dom.js` | 300 | 10 092 | 无头 DOM：document/window 元素树、localStorage、setTimeout、URL、`url`/`path` 内置模块兜底 |
| `cordis.js` | 150 | 4 804 | `@deepseek-ai/cordis`：Context/Service/Schema/inject |
| `client-store.js` | 133 | 5 185 | `@deepseek-ai/dsh-client-store`：createSnapshotStore/defineStore/shallowEqual |
| `ui-slots.js` | 344 | 14 482 | `@deepseek-ai/dsh-client-ui-slots`：SlotCore 及槽位辅助 |
| `schema-form.js` | 658 | 28 276 | `@deepseek-ai/dsh-client-schema-form`：设置表单 schema 校验 |
| `runtime-client.js` | 350 | 13 029 | `@deepseek-ai/dsh-client-runtime/client` 的纯函数面（会话事件判别、消息分块、路径、设置绑定） |
| `ctx-compat.js` | 700 | 27 958 | 把最小 ctx 扩成 cordis 形态（effect/slots/locale/sessions/remote/workspace/layout/conversation…），并在 `ctx.tools` 上补 get/definitions/schemas 三个只读方法 |
| `node-builtins.js` | 737 | 33 064 | 插件运行所需的 Node 内置模块：`node:buffer`（Buffer，utf8/base64/hex）、`node:fs` + `node:fs/promises`（writeFile/readFile/mkdir/existsSync/rm，IO 全经 `global.__dshHostBridge` 转发内核 `plugin/fs` 端点）、`node:os`（homedir/tmpdir 由内核注入）、`node:crypto`（randomBytes/randomUUID）、**`fetch`（真实现）**（HTTP 往返经内核 `plugin/http` 端点，见下节） |
| `ui-primitives/data.js` | 15 | 290 023 | 原版 CSS Modules 类名映射、47 个 module 的 CSS 文本、图标元数据、327 个运行时导出名（由 `ui-primitives/generate.mjs` 从构建产物提取） |
| `ui-primitives/controls.js` | 2 620 | 115 714 | 基础控件、菜单/弹层、品牌画稿、208 个图标、纯函数与退化 hooks |
| `ui-primitives/blocks.js` | 3 730 | 198 087 | 内容块（Terminal/Read/Diff/Search/Web/Code/Json）、设置表单、文件分类 |
| `ui-primitives/blocks-index.js` | 72 | 3 492 | 两半的早期聚合入口（先注册，作兜底） |
| `ui-primitives/index.js` | 182 | 7 942 | **最终聚合入口**：合并两半、占位让位真实现、补齐 47 个 module 的样式表、注册主入口与子路径 |
| 合计 | 9 808 | 632 107 |

### 构建与 C++ 侧

| 文件 | 行数 | 作用 |
|---|---|---|
| `install_shims.h` | 111 | 头文件式安装入口 `shims::InstallShims(JSContext*)` |
| `embed_shims.cmake` | 109 | 构建期把 .js 生成为 C++ 原始字符串常量头文件（可剥注释） |
| `build_probe.cmake` | 24 | 探针手工构建说明（产物不进 CMake 目标） |
| `../../shims.cc` | 53 | 非内联的 `InstallReactShims` / `EmbeddedShimNames` |
| `../../host.cc`（改动） | +20 | `PrepareContext` 里装 shim；`DrainJobs` 在 apply/Invoke/Emit 后 drain |
| `../../CMakeLists.txt`（改动） | +30 | configure 期生成头文件 + 依赖追踪 + `DSH_SHIM_TEST_ASSETS` 开关 |

### 测试（不内嵌进产物）

| 文件 | 行数 | 作用 |
|---|---|---|
| `test/cases.js` | 412 | Node 与 QuickJS **共用**的语义用例集（31 条） |
| `test/_harness.js` | 48 | Node 侧装载器 |
| `test/jsx-runtime.test.js` | 93 | jsx 元素构造语义 |
| `test/react.test.js` | 504 | hooks / memo / context / Children / 类组件 |
| `test/reconciler.test.js` | 331 | 挂载 / 局部重绘 / key 移位 / 卸载 / 宿主树 |
| `test/bundle.test.js` | 151 | 用**原版真实插件 bundle**（未改一字）验证兼容性 |
| `test/parity.test.js` | 17 | 跑共享用例集，保证 Node 侧与 QuickJS 侧同一批断言 |
| `ui-primitives/test/_harness.js` | 130 | ui-primitives 的 Node 装载器与宿主树断言工具 |
| `ui-primitives/test/controls.test.js` | 780 | 基础控件的类名 / data-* / 交互语义（64 条） |
| `ui-primitives/test/exports.test.js` | 240 | 导出完整性（327 个）× CSS module 一致性（16 条） |
| `ui-primitives/test/quickjs-order.test.js` | 130 | 模拟 QuickJS 无 CommonJS 环境按内嵌顺序求值（5 条） |
| `ui-primitives/test/bundle.test.js` | 105 | 用原版 `ui-file-actions` bundle 验证可注册可渲染（2 条） |
| `ui-primitives/generate.mjs` | 200 | 从原版构建产物生成 `data.js`（类名映射 / CSS / 图标 / 导出名） |
| `test/fixtures/layout-bottom.client.js` | 35 | 原版 bundle 副本 |
| `../../tools/qjs_shim_probe.cc` | 444 | QuickJS 侧探针（共享用例 + 插件形态 + 真实 bundle） |
| `../../tools/qjs_shims_host_probe.cc` | 176 | PluginHost 全链路探针（Compile→Load→apply→render→serialize） |
| `../../tools/strip_shims_check.cjs` | 108 | 证明"剥注释不改语义" |

## 为什么选「构建期生成头文件 + 原始字符串字面量」

三种做法都试过：

| 方案 | 62 KB 源码的产物 | 结论 |
|---|---|---|
| 手写 C 字符串常量（逐行转义） | 人工维护 | 否决：改一行就要手改转义，无法 review |
| 字节数组 `{0x2f, 0x3b, ...}` | 448 151 B 头文件（实测） | 否决：体积 7 倍，可读性最差 |
| **原始字符串 + 剥注释 `R"DSHSHIM(...)DSHSHIM"`** | **51 992 B 内嵌代码 + ~40 KB 头文件** | 采用 |

原始字符串不需要任何转义，UTF-8 中文注释原样保留，编译期就是 `constexpr`。
唯一的约束是源码里不能出现 `)DSHSHIM"`：`embed_shims.cmake` 在生成前用
`string(FIND ...)` 检查，命中直接 `FATAL_ERROR`，不会静默产出截断字符串。

生产构建默认**不**内嵌 `test/cases.js` 与 fixture（`DSH_SHIM_TEST_ASSETS=OFF`），
探针单独以 `ON` 生成一份头文件。

`SHIM_STRIP_COMMENTS`（默认 ON）在生成时剥掉**整行注释与连续空行**，只影响内嵌副本，
源文件保持完整注释。规则只有两条，等价性由 `tools/strip_shims_check.cjs` 证明：
它用同样的两条正则重建一份 shim，再跑全部 31 条共享用例 + 真实 bundle 渲染。

### 体积

按 UTF-8 字节计（中文注释占 3 字节/字，所以字节数明显大于字符数）：

| 范围 | 源文件 | 内嵌（剥注释后） | gzip |
|---|---|---|---|
| **react + jsx-runtime + reconciler** | 51 899 B (50.7 KB) | **40 931 B (39.97 KB)** | 9 452 B |
| 辅助 shim（loader/_internal/react-dom/clsx） | 16 015 B (15.6 KB) | 11 129 B (10.87 KB) | 3 631 B |
| 全部七个 | 67 914 B (66.3 KB) | 52 060 B (50.84 KB) | 13 083 B |

任务要求的核心三件套 **39.97 KB < 40 KB**；若把辅助层也算上则 50.84 KB
（辅助层是 QuickJS 载体必须的：loader 提供 CommonJS 注册表，_internal 共享元素标记，
react-dom 提供 portal，clsx 供 className 拼接）。

## API 覆盖表

### react/jsx-runtime
| API | 状态 |
|---|---|
| `jsx(type, props, key)` | 实现；key 第三参数，从 props 剔除 |
| `jsxs` | 实现（与 jsx 同路径，children 为数组） |
| `jsxDEV` | 实现（等价 jsx，无 dev 诊断） |
| `Fragment` | 实现（`Symbol.for('react.fragment')`） |
| `__source` / `__self` | 剥除，不写进 props |

### react
| API | 状态 | 备注 |
|---|---|---|
| `createElement` | 实现 | children 覆盖、defaultProps、key/ref 提取 |
| `cloneElement` | 实现 | |
| `isValidElement` | 实现 | 认 `$$typeof` |
| `createRef` | 实现 | |
| `Fragment` / `StrictMode` / `Profiler` / `Suspense` | 实现 | 全部透传 children |
| `memo(type, compare?)` | 实现 | 浅比较或自定义 compare；支持 `memo(memo(...))`、`memo(forwardRef(...))`、`memo(lazy(...))` |
| `forwardRef` | 实现 | ref 落到第一个宿主节点；卸载时置空 |
| `lazy` | 实现 | 同步 factory 立即解析；Promise factory 先渲染空、settle 后重绘 |
| `createContext` / `useContext` | 实现 | 沿 fiber 链向上找最近 Provider |
| `useState` | 实现 | 惰性初值、函数式更新、批量合并 |
| `useReducer` | 实现 | `init` 惰性初始化 |
| `useEffect` / `useLayoutEffect` | 实现 | deps 比较、cleanup 先跑后建、卸载清理 |
| `useMemo` / `useCallback` | 实现 | deps 缓存 |
| `useRef` | 实现 | 跨渲染同一对象 |
| `useId` | 实现 | fiber 自增 id + 槽位号，稳定且互不相同 |
| `useTransition` | 退化 | `isPending` 恒 false，回调立即执行 |
| `startTransition` | 退化 | 立即执行 |
| `useDeferredValue` | 退化 | 原样返回 |
| `useImperativeHandle` | 实现 | 基于 useLayoutEffect |
| `useSyncExternalStore` | 实现 | 快照变化的才 scheduleUpdate |
| `useDebugValue` | 空实现 | 只占槽位保证顺序 |
| `Children.map/forEach/count/toArray/only` | 实现 | |
| `Component` / `PureComponent` | 实现 | setState/forceUpdate/生命周期 |
| （原版未用）`useInsertionEffect` / `cache` / `useOptimistic` | 未实现 | 不在引用面内 |

### react-dom
| API | 状态 |
|---|---|
| `createPortal` | 降级：产出 `{type:'#portal', props:{portal:true, container}, children}` |
| `flushSync` | 实现：同步 flush 并透传回调返回值 |
| `render` / `hydrate` / `createRoot` / `unmountComponentAtNode` | 实现（按 container 缓存 root） |
| `findDOMNode` | 明确抛错（没有 DOM） |
| `react-dom/server.renderToString` | 明确抛错 |

### clsx
| API | 状态 |
|---|---|
| `clsx(...)` | 实现（字符串/数字/数组/对象/真值语义） |
| `classnames` | 同一实现别名 |

### ui-primitives（@deepseek-ai/dsh-client-ui-primitives）

原版 69 个客户端插件里 54 个依赖它，运行时命名空间 **327 个导出**（`export type` 不进
运行时，`export * from './icons'` 展开成 208 个图标组件）。本 shim 分两半：

| 文件 | 负责 |
|---|---|
| `ui-primitives/controls.js` | 基础控件、菜单/弹层、品牌画稿、图标组件、纯函数与退化 hooks |
| `ui-primitives/blocks.js` | 内容块（Terminal/Read/Diff/Search/Web/Code/Json/DetailDocument）、设置表单、文件分类、权限/引用/链接图标画稿 |
| `ui-primitives/index.js` | 最终聚合入口：合并两半、占位让位真实现、补齐 47 个 module 的样式表、注册主入口与 `/client`、`/markdown`、`/icons`、`/settings-form` |

**全部 327 个导出都有实现**（占位数 0）：`api.__placeholderCount === 0` 由单测断言。
未做真实现的那几个「导出」在 blocks 与 controls 里都有结构等价的替身，不是 `undefined`。

**className 与原版一致**：类名是 `<Module>_<local>`（例 `Button_button`），
local 名与原版 `.module.css` 一一对应。这套映射**不是猜的** —— `generate.mjs` 从原版
`lib/index.js` 里提 CSS Modules 的 `local -> hash` 表，并把原版 CSS 文本里的哈希名
逐条改写成同一套名字，所以元素类名与宿主拿到的样式表天然对齐：

```js
global.__dshCssModules.Button.button   // 'Button_button'
global.__dshCssSheets.Button           // '.Button_button{box-sizing:border-box;…}'
```

47 个 module 的类名表与 CSS 文本都由聚合入口挂在 `__dshCssModules` / `__dshCssSheets`，
宿主可一次性投影成完整样式表，不必猜哪个控件用哪个类。

**哪些是退化实现**（结构/类名/属性都对，交互交给宿主）：

| 组件/API | 退化的部分 | 保留的部分 |
|---|---|---|
| `Tooltip` | 悬停/聚焦计时与 CSS anchor 定位（无指针事件） | 锚点上的 `data-tooltip` / `data-tooltip-side`；`open` 时输出与原版同构的气泡 |
| `HoverCard` / `HoverCardGroup` | 悬停停留计时、portal 定位 | 锚点 `data-hover-card`、卡片结构；卡片是否渲染由 `open`/`defaultOpen` 控制 |
| `Menu` 的子菜单 | 侧边子面板（`SubmenuPanel`）与键盘走位 | `aria-haspopup="menu"` 与箭头图标 |
| `Modal` / `MenuSurface` | `createPortal` 到 body（退化为内联 + `data-modal` / `data-menu-backing`） | 完整对话框结构、mask、footer、backing 层 |
| `Toast` | 自动消失定时器 | `role="alert"`、`--dsh-toast-hold`、动作按钮 |
| `MarqueeText` / `useHoverMarquee` | 溢出测量与 CSS 动画 | 外层 `.text` + 内层 `.travel` 结构 |
| `AnimatedRows` | 位移/淡入（`getAnimations`/`DOMRect`） | 容器、`rowKeys`、`data-animated-*` 标记 |
| `ImageLightbox` / `DraggableImage` / `ZoomControls` | 手势、拖拽、菜单弹出 | 结构与 `data-*`、缩放按钮的边界禁用 |
| `useAnchoredMaxHeight` / `useDismissOnOutsidePointer` / `usePointerGrace` / `useModalLayer` / `useClipboardCopy` / `useRowDragPreview` | 真实测量、事件与定时器 | **函数都存在且签名一致**（返回 0 / cap / 空处理器），插件 import 与调用不崩 |
| `focusWithoutRing` | DOM 焦点（无 DOM） | 打 `data-dsh-automatic-focus` 标记；宿主有 `focus()` 就转调 |
| `writeClipboard` | `execCommand` 回退 | 优先 `navigator.clipboard`，否则委托宿主注入的 `__dshClipboard.write` |
| 图标（208 个） | 无（几何由 ui-theme 的 sprite 提供） | `<svg data-icon><use href="#dsw-icon-…"/></svg>`，主题替换照常生效 |
| `ICON_SYMBOLS` | 无 | 210 条 `dsw-icon-<glyph>-<weight>` → 完整 SVG 文档 |

**宿主需要额外知道的**：`Tooltip`/`HoverCard` 多了一个原版没有的 `open` prop，用来让宿主
驱动那些在原版里由悬停触发的展开状态；不传就保持原版语义（收起）。

### node 内置模块（node-builtins.js）

| 模块 | 提供 | 说明 |
|---|---|---|
| `node:buffer` / `buffer` | `Buffer.from/alloc/allocUnsafe/isBuffer/concat/byteLength`，实例的 `toString('utf8'\|'base64'\|'hex')`、`slice`、`equals` | 自带 UTF-8 与 base64/hex 编解码（QuickJS 没有 TextEncoder/atob）。用普通对象 + 数字下标承载字节，不用 Uint8Array 子类（QuickJS 的 typed array 子类化语义不稳） |
| `node:fs` | `writeFileSync/readFileSync/mkdirSync`（`{recursive}`）、`existsSync`、`rmSync/unlinkSync`，以及对应的回调形态 | IO **全部**经 `global.__dshHostBridge.invoke('plugin/fs', …)` 转发给内核，JS 侧不自己造文件访问 |
| `node:fs/promises` | `writeFile/mkdir/readFile/rm/unlink/access` | 同步实现包一层 `Promise.resolve().then`；插件 `await` 时由宿主（`InvokePluginTool`）把微任务 drain 到 settled |
| `node:os` | `homedir()` / `tmpdir()` / `cwd()` / `platform()` 等 | `home`/`tmp` 由内核 `plugin/fs` 的 `op:'paths'` 给（`tmp` 是 `<home>/tmp`，按需建） |
| `node:crypto` | `randomBytes` / `randomUUID` | 随机字节来自内核 `RandomBytes`（真随机）。`createHash` **没有**，调用明确抛 TypeError |
| `fetch` | **真实现**（见下节） | 浏览器 fetch 的子集：`res.ok/status/statusText/url/redirected`、`res.headers.get/has/forEach`、`res.text()`/`json()`/`arrayBuffer()`/`clone()`；`init.method/headers/body`；跟随最多 5 次重定向。**不走 Node 网络栈**：真正的 HTTP 往返由内核做（端点 `plugin/http` -> `src/net/http_request.cc`），JS 侧把同步结果包成 Promise，宿主 `DrivePromise` drain 后 `await` 拿到真响应 |

### `fetch` 的边界（重要）

桌面插件靠 `fetch` 调 API / 下载图片。手机宿主没有 Node 的 `net`/`http`，也没有事件循环，
所以这条能力是**内核代做**的：`src/pluginhost/shims/node-builtins.js` 同步调
`__dshHostBridge.invoke('plugin/http', …)`，内核端点 `Engine::PluginHttp`（`src/core/engine.cc`）
再用 `src/net/http_request.cc` 做一次 TCP/TLS 往返。返回的 Promise 是**已 settle** 的，
宿主在 `PluginHost::InvokePluginTool` 里 drain 微任务，于是插件里 `await fetch(...)` 拿到真响应。

**安全边界（用户须知，这也是本实现的显式取舍）**：
插件**可以访问任意 http(s) 地址，包括回环（127.0.0.1）与私网（192.168.x.x / 10.x.x.x）**。
本机 llm-router、本机生图端点、局域网桥接都长这样，拒掉它们等于砍掉插件真正要用的场景；
所以这里**不做私网拦截**（不是漏了，是刻意的）。要收紧的话，改动点在
`Engine::PluginHttp` 的协议白名单那一处。

| 项 | 现状 |
|---|---|
| 协议 | 只允许 `http://` / `https://`；`file://` / `ftp://` / `data:` 等一律 reject（错误文本点名被拒的协议） |
| 地址范围 | **不限制**：回环与私网都放行（理由见上） |
| 明文 / TLS | 都支持。https 走系统 CA 标准链校验（与 `net.h` 的 `ConnectOptions` 同一套），不 pin 证书 |
| 重定向 | 最多 5 次；301/302/303 退化为 GET（丢掉 body 与 Content-Type），307/308 保留方法与 body；`res.url`/`res.redirected` 反映最终 URL |
| 响应体上限 | 默认 8 MiB，超过**截断**并置 `res.truncated=true`（JS 侧可见）；可用 `init.maxResponseBytes` 收窄（下限 1 KiB） |
| 超时 | 默认 60 s，硬上限 120 s；可用 `init.timeoutMs` 收窄（下限 1 s）。超时是 **reject**，错误文本带秒数 |
| 流式 body | **不支持**：`res.body` 恒为 `null`，没有 `ReadableStream`/`res.getReader()`。整个响应体在内存里 |
| `AbortSignal` | **不支持**。`init.signal.aborted===true` 时仍会立即 reject（让插件的取消分支能跑），但请求发出后无法中途取消 —— 内核的 HTTP 是同步阻塞的 |
| 二进制请求体 | **不支持**：`init.body` 只接受字符串（对象会先 `JSON.stringify`）。`Uint8Array`/`Blob`/`FormData` 没有实现（JSON 通道只能传字符串） |
| `res.arrayBuffer()` | 返回真 `ArrayBuffer`（QuickJS 有 typed array；实测类型就是 `ArrayBuffer`）。宿主没有 `ArrayBuffer` 的构建会退回 `Uint8Array` —— 两者都能被 `Buffer.from` 吃掉 |
| `Response` / `Request` / `Headers` 构造器 | **不装到全局**。响应对象上的 `headers` 是工厂产物（有 `get/has/forEach`），不是可 `new` 的类；装上会让 `new Headers(...)` 报一条更难懂的错误 |
| `res.type` | 恒为 `'basic'`（没有 CORS / opaque 概念） |

### 原版用到但**没有**实现的
`zod`（3 处）、`@tanstack/react-virtual`（2 处）、`@deepseek-ai/dsh-client-store`、
`@deepseek-ai/cordis`、`@deepseek-ai/dsh-client-ui-slots`
—— 它们是**别的 shim 的职责**（store / cordis / slots 各有归属；ui-primitives 已由本目录实现），
loader 对未注册名字明确抛错 `cannot find module 'x'`，不静默返回 undefined。

## 更新时机：微任务批量 vs 同步

setState 默认走 **Promise 微任务批量**（与 React 一致：同一轮多次 setState 合并成一次渲染）。
QuickJS **不会自己跑微任务**——必须由宿主在每次跨边界调用后 drain：

```cpp
// src/pluginhost/host.cc
void DrainJobs(JSContext* ctx) {
  for (int i = 0; i < 10000; ++i) {
    JSContext* job_ctx = nullptr;
    if (JS_ExecutePendingJob(JS_GetRuntime(ctx), &job_ctx) <= 0) return;
  }
}
```

PluginHost 在 `apply()` / `InvokeEndpoint()` / `EmitEvent()` 之后各 drain 一次，
语义等价于浏览器在一轮任务结束时清空微任务队列。任何不 drain 的载体（例如只做一次性
求值的老探针）可以打开同步模式避免"点了没反应"：

```js
__dshReconciler.setSyncUpdates(true);   // 每次 setState 立即同步 flush，无批量
```

## 与 React 的语义差异

1. **没有 DOM**：宿主是 `{type, props, children}` 纯数据树；文本是 `{type:'#text', props:{value}}`。
2. **createPortal 不真的脱离父节点**：变成带 `portal:true` 标记的节点，物理挂载点由 Dart 决定；
   逻辑父子关系保留（事件冒泡语义不变）。
3. **无并发渲染**：没有时间切片/优先级，flush 是批量的同步循环；`useTransition`、
   `startTransition`、`useDeferredValue` 退化成同步。
4. **Suspense 不挂起**：`lazy` 的 Promise factory 先渲染 null，settle 后整树重绘
   （不保留 pending 边界）。
5. **无错误边界**：组件抛异常直接冒泡到 JS 调用方；effect 抛异常只打 `console.error`。
6. **无 hydration、无 Server Components、无 Profiler 采样**。
7. **ref 不是 DOM 元素**：`ref.current` 是宿主节点描述对象（`{type, props, children}`），
   没有 `focus()` / `scrollIntoView()` 等方法。
8. **`flushSync` 不阻止嵌套**：与 React 的警告语义不同，这里简单地重入数据安全性靠
   `flushing` 标志兜底。
9. **`useId` 的字符串形态不同**（`:1:0:` vs React 的 `:r0:`），但只要求唯一稳定。
10. **元素 `props.ref` 一分为二**：同 React 19，ref 既在元素上也在 props 里。
11. **文本数字处理**：`{0}` 渲染成 `"0"`，`{false}`/`{null}`/`{undefined}` 跳过（与 React 一致）。
12. **根节点空返回值**：组件返回 null 时宿主树是空 `#fragment` 而不是 `undefined`，
    让 Dart 侧无条件可读。
13. **微任务要宿主 drain**：见上一节，这是 QuickJS 与浏览器最本质的运行时差异。

## 验证

- Node 侧：`node --test src/pluginhost/shims/test/*.test.js src/pluginhost/shims/ui-primitives/test/*.test.js`
  —— **214 条断言全过**（其中 ui-primitives 135 条：控件 64 + 导出完整性 16 + QuickJS 顺序 5 +
  原版 bundle 兼容 2 + blocks 48）。
- 共享用例：`test/cases.js` 31 条，Node 与 QuickJS 逐行输出一致（`CASE ... ok` / `SUMMARY`）。
- QuickJS 侧：`tools/qjs_shim_probe.cc`（模拟器实测见文件顶部注释与构建记录）。
- 宿主集成：`tools/qjs_shims_host_probe.cc` 走 PluginHost 的 Compile→Load→apply 全链路。