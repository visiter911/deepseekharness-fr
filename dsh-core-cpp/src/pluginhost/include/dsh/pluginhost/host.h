// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/include/dsh/pluginhost/host.h —— 插件宿主：编译、固化、载入、卸载。
//
// 线程约定（**重要**）：本类不是线程安全的。
//   * 内部持有一个 JSRuntime，QuickJS 的运行时只能被一个线程访问；
//   * 所有 public 方法（含 InvokeEndpoint / EmitEvent）必须在同一个线程上调用，
//     且调用期间不得把 JSValue 交给别的线程；
//   * 本类内部**不加锁**——需要并发路由时，由调用方把调用串行化到宿主线程
//     （或自己包一层互斥量），不要指望这里替你兜底。
//
// 设计约束：
//   * vendor 的 quickjs 不含 quickjs-libc，所以 JS 侧没有 fs/os/stdio/std/require；
//     插件能做的只有调用注入的 ctx 对象（日志/端点/设置/事件订阅）；
//   * 运行时只吃固化后的字节码（plugin.bc），源码（source.js）只出现在编译期，
//     载入路径上绝不 eval 源码——否则固化白做；
//   * 错误一律以 Status / LoadResult.error 返回（带行列号），不跨边界抛异常；
//   * 不支持 async：ctx 的 handler / apply 返回 Promise 时明确报错，不假装支持。
//
// 上下文布局（为什么不是一个 JSContext）：
//   QuickJS 把**每个**读过字节码的模块挂进 ctx->loaded_modules，直到这个 context
//   被销毁才释放。实测「同一 context 反复 load/unload」每轮泄漏约 4 KB 模块定义。
//   所以这里：
//     * 每个插件一个独立 JSContext（ctx 对象也在它里面造），卸载时整只销毁；
//     * 编译用一次性的临时 JSContext，写完字节码立刻销毁；
//     * context() 返回一个长期存在的「服务 context」，供同进程其它模块（渲染 RPC
//       等）复用一个干净的 JS 环境，它**不**承载插件模块，因此不会累积。
#pragma once

#include <cstdint>
#include <deque>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "dsh/core/status.h"
#include "dsh/pluginhost/js.h"

namespace dsh::pluginhost {

namespace internal {
struct ContextBinder;  ///< context.cc：ctx 对象的 C 绑定（实现见 context.cc）
}  // namespace internal

/// @returns 本线程此刻是否正处在一次**插件 JS 调用**里（即 plugin_mu_ 由本线程持有）。
///
/// 为什么需要：插件会在自己的 tool execute / webServer handler 里 fetch **自己的**
/// node:http 端口（dsh-lceda 的 bridgeHost.ensure() 就是 fetch(`${bridge}/ping`),
/// 而 ensure 是在 tool execute 里被调用的）。那条链路是
///   插件 JS -> fetch -> 内核 plugin/http（同步）-> TCP 连回环端口 -> accept 线程
///   -> 需要 plugin_mu_ 进插件 context
/// 而此刻发起方**正持着** plugin_mu_ 等 fetch 返回 —— 标准的「持锁等锁」死锁
/// （实际表现是 fetch 超时、工具卡住 120 秒）。Engine::PluginHttp 用这个信号判断
/// 「这是插件在打自己的端口」，改成**同线程内联直通**（直接调 handler，不走
/// socket）：同一个 handler、同一个 req/res 形状，只省掉一次 TCP 往返，也就不
/// 存在跨线程等锁。
bool InPluginJsCall() noexcept;

/// 插件侧 node:zlib 的后端：inflate / gunzip / deflate / gzip 的**真**编解码。
///
/// 为什么是**自由函数**而不是 PluginHost 的成员：它不碰 JS、不碰宿主状态，纯粹是
/// 字节进/字节出。放在 host.cc 是因为 dsh_pluginhost 这个目标本来就定义了
/// DSH_HAVE_ZLIB 并链接 libz（fetch.cc 的解包用同一份库）；core 目标没有这些，
/// 而调用点（Engine::PluginZlib）只是把参数转进来。
///
/// @param op   "inflate" | "gunzip" | "deflate" | "gzip"（小写）
/// @param input 原始字节
/// @param output 成功时写入结果字节（失败时不动）
/// @returns 未知 op / 数据损坏 / 超限 / 本构建没编入 zlib 时返回非 ok 状态，
///          message 是可读中文原因。
Status ZlibTransform(const std::string& op, const std::string& input,
                     std::string* output);

/// 一个已安装插件的清单，落盘为 <plugins>/<id>/manifest.json。
struct Manifest {
  std::string id;
  std::string name;
  std::string version;
  std::string entry;   ///< 入口模块名，默认 "index.js"
  std::string source;  ///< "npm" | "github" | "local"
  /// 原版 DSH 客户端插件的诊断字段（来自 package.json 的 dsh.client）：
  ///   platform 如 "web"；inject 是依赖注入清单的 JSON 文本（数组）。
  /// 两者**都允许为空**——非原版插件就是空。只做诊断展示（plugin/list 能看出
  /// 「这是不是原版插件」），不参与任何生命周期判断，也绝不因为缺它而失败。
  std::string platform;
  std::string inject;
  std::int64_t installed_at = 0;  ///< 安装时间（UTC 毫秒）
  /// **源码**的 sha256 前 16 hex（不是字节码的）：
  /// 用来判断「源码变了要重编」，与容器/编译器的版本无关。
  std::string bytecode_hash;
};

/// 单个插件的载入结果。失败也返回一条，便于逐条展示。
struct LoadResult {
  std::string id;
  bool ok = false;
  std::string error;  ///< 语法错/运行错原文，带行列号
};

/// 插件宿主。一个实例 = 一个 JSRuntime + 每插件一个 JSContext。
class PluginHost final {
 public:
  struct Options {
    std::string plugins_dir;                      ///< <home>/plugins
    std::function<void(const std::string&)> log;  ///< ctx.log 的输出（可为空）

    /// 给插件 apply 的**第二个参数**（原版 cordis 契约里的插件配置）。
    ///
    /// 为什么要有它：原版 dsh-image-gen 的 `apply(ctx, config = {})` 里是
    /// `const cfg = { ...DEFAULTS, ...(config || {}) }`，从 config 读
    /// baseURL / model / apiKey / size / outDir / timeoutMs —— 不传就等于插件永远
    /// 用自己写死的 DEFAULTS 端点（127.0.0.1:18950），用户在 设置 → 图像生成
    /// 里改的 base_url 完全不生效。配置属于设置层，宿主不认识它，所以由装配层
    /// （Engine::Start）注入这个回调。
    ///
    /// 边界用 **JSON 文本**而不是 Json/JSValue：与 InvokePluginTool 的
    /// args_json 同一口径（host.h 顶部：跨边界不共享 JSValue）。
    /// 回调返回空串表示「这个插件没有配置」，那时 apply 的第二参数是 {}。
    /// @param plugin_id   插件目录 id（<plugins>/<id>）
    /// @param plugin_name manifest 里的包名（package.json 的 name，可能含 '/'）
    std::function<std::string(const std::string& plugin_id,
                              const std::string& plugin_name)> apply_config;
  };

  /// 一个已注册端点：handler + 它所属的 context（调用必须在那个 context 里做）。
  struct Endpoint {
    JSContext* context = nullptr;
    JSValue handler = jsapi::Undefined();
    std::string plugin_id;
  };

  /// 一个插件注册的**工具**（对应桌面 DSH 的 ToolsService 里的一条登记）。
  ///
  /// 为什么 definition 整只持有而不是拆成几个字段：defineTool 的产物里有
  /// parameters / output.render / output.schema / execute 四块，宿主只用到
  /// 前两块给模型看、后两块在调用时现取；把它当不透明对象存下来，插件作者
  /// 以后往定义上挂别的字段（presentCall 之类）也不需要改宿主。
  struct PluginTool {
    JSContext* context = nullptr;                 ///< 定义对象所属的 context
    JSValue definition = jsapi::Undefined();     ///< defineTool 产物（持有引用）
    std::string plugin_id;                        ///< 注册它的插件
    std::string name;                             ///< 工具名（注册表键）
  };

  /// 插件工具的**声明快照**：已经从 JS 对象上取好的纯文本。
  ///
  /// 为什么不在内核侧直接读 JS：内核里能碰 QuickJS 的只有持有 plugin_mu_ 的
  /// 那几个入口（host.h 的线程约定），把 JSON 文本取出来再交出去，内核就不必
  /// 为了「列个工具」而持锁跑 JS 属性访问以外的任何东西。
  struct PluginToolInfo {
    std::string name;
    std::string description;
    std::string parameters_json;  ///< JSON Schema 对象文本（原样透传给模型）
    std::string plugin_id;
  };

  explicit PluginHost(Options options);
  ~PluginHost();

  PluginHost(const PluginHost&) = delete;
  PluginHost& operator=(const PluginHost&) = delete;

  /// 编译源码 -> 字节码，写 plugin.bc、source.js 与 manifest.json。
  ///
  /// 已安装、manifest.bytecodeHash == sha256(source)[:16] 且 plugin.bc 存在时跳过
  /// （除非 force）。编译失败时**不**写 plugin.bc / manifest.json，旧产物保持原样。
  /// @param manifest 清单；entry 为空时按 "index.js"，installed_at 为 0 时取当前时间。
  /// @param source 插件源码（ES module）。
  /// @param force true 时无条件重编。
  /// @returns 失败 kArgumentsInvalid（id 非法）/ kParse（含 SyntaxError 行列号）/ kIo。
  Status Compile(const Manifest& manifest, const std::string& source, bool force);

  /// 载入全部插件：读 plugin.bc -> JS_ReadObject -> 求值 -> 调 apply(ctx)。
  /// 单个插件失败不影响其它插件，结果逐条返回（顺序同 List()）。
  std::vector<LoadResult> LoadAll();

  /// 载入一个插件（已载入时先卸载其 context，语义是热重载）。
  LoadResult Load(const std::string& id);

  /// 卸载：销毁该插件的 JSContext（连带释放模块、handler、注册项）。
  /// @returns 未载入时返回成功（幂等）。
  Status Unload(const std::string& id);

  /// 列出已安装插件（读 plugins 目录下各子目录的 manifest.json；坏条目跳过并记日志）。
  std::vector<Manifest> List() const;

  /// @returns 读 <plugins>/<id>/manifest.json；不存在 kIo、坏 JSON kParse。
  Status ReadManifest(const std::string& id, Manifest* out) const;

  /// 调用插件注册的 RPC 端点（路由层接线用）。
  ///
  /// handler 以「args_json 解析出的 JS 值」单参数调用；返回值 JSON.stringify 后写回。
  /// @param path ctx.endpoint(path, fn) 注册时用的路径（逐字节比较，忽略前导 '/'）。
  /// @param args_json 参数 JSON 文本；空串表示以 undefined 调用。
  /// @param result_json 成功时写入返回值 JSON；undefined/函数返回写 "null"。
  /// @returns 端点不存在 kNotFound；handler 抛异常 kGatewayInternal（带行列号）；
  ///          返回 Promise kUnsupported（明确「不支持 async」）。
  Status InvokeEndpoint(std::string_view path, const std::string& args_json,
                        std::string* result_json);

  /// @returns 全部已注册端点路径（字典序）。
  std::vector<std::string> Endpoints() const;

  // ---- 插件工具（桌面 DSH 的 ToolsService 在手机宿主里的对应物）----
  //
  // 桌面版：@deepseek-ai/dsh-tools 的 ToolsService 挂 ctx.tools，插件用
  //   ctx.tools.register(defineTool({name, description, parameters, output, execute}))
  // 登记；手机宿主以前**根本没有这一层**（ctx 只有 log/endpoint/settings/on），
  // 于是 inject:['tools'] 的插件（dsh-image-gen 等）apply 里第一句就崩。下面这组
  // 方法把那一层补齐：登记（context.cc 的 ctx.tools 绑定写这里）、列出（内核
  // 合并进模型工具表）、调用（内核分发链的兜底分支）。
  //
  // 线程约定同上：全部要求宿主线程 + plugin_mu_。

  /// @returns 已注册的插件工具声明（按名字字典序；不含 execute/render）。
  std::vector<PluginToolInfo> PluginTools() const;

  /// @returns 某名字是否已注册（原生同名遮蔽的判定用它）。
  bool HasPluginTool(std::string_view name) const;

  /// 同步执行一个插件工具。
  ///
  /// 插件的 execute 按原版契约是 **async**（返回 Promise），而本宿主没有事件
  /// 循环；这里在调用点把微任务队列 drain 到 Promise settled 为止（同样的做法
  /// 已经在 InvokeEndpoint / EmitEvent 上用着，见 host.cc 的 DrainJobs）。超过
  /// rounds 上限还没 settle 就报 kTimeout，绝不让整轮 agent 挂死。
  ///
  /// @param name 工具名（与 register 时一致）。
  /// @param args_json 模型给的参数 JSON（空串按 {} 处理）。
  /// @param result_text 成功时写入**给模型看的纯文本**：
  ///        output.render(args, value) 里的 text 块拼接结果；render 缺失/抛错
  ///        时退回 value 的 JSON 文本。
  /// @param error_out 失败时写入人读错误（带插件 id 与行列号）。
  /// @returns 工具不存在 kNotFound；execute 抛错/被拒 kGatewayInternal；
  ///          Promise 一直不 settle kTimeout。
  Status InvokePluginTool(std::string_view name, const std::string& args_json,
                          std::string* result_text, std::string* error_out);

  /// @returns 已注册的设置命名空间（字典序）。
  std::vector<std::string> SettingsNamespaces() const;

  /// 向订阅了 name 的 handler 逐个派发（payload_json 空串 -> undefined）。
  /// 单个 handler 失败不影响后续 handler；delivered 计入成功次数（可为 nullptr）。
  /// @returns 无订阅者或全部成功 ok；有 handler 失败 kGatewayInternal（首条错误）。
  Status EmitEvent(std::string_view name, const std::string& payload_json, int* delivered);

  // ---- 插件 HTTP 路由（ctx.webServer）----
  //
  // 桌面 DSH 的 webServer 服务让插件真挂 HTTP 路由（dsh-live-tps / dsh-thinking-guard /
  // dsh-custom-sysprompt 全部依赖它）。手机内核的 HTTP 栈在 Engine::HandleHttp，
  // 而 handler 是插件 context 里的 JS 函数 —— 所以：
  //   * 路由表（kind/path/pluginId/handle）住在 Engine（见 Engine::web_routes_），
  //     由 Engine 自己的 web_mu_ 保护，**不需要** plugin_mu_；
  //   * handler 本体不跨边界：它留在插件自己的 JS 注册表
  //     （shims/ctx-compat.js 的 global.__dshWebRoutes），这里只在插件 context 里
  //     调 global.__dshWebDispatch(handle, reqJson)。
  // 这样登记路由（apply(ctx) 期间，调用方已持 plugin_mu_）不会因为再拿
  // plugin_mu_ 而自锁；而插件卸载销毁 context 后，Engine 那边发现
  // PluginContext(id)==nullptr 就把这条路由判定为失效并摘掉。

  /// 在插件自己的 context 里跑一次 handler。
  /// @param plugin_id 路由所属插件（由 Engine 的路由表给出）。
  /// @param handle_id JS 侧注册表里的键。
  /// @param request_json 内核组好的 req 描述（method/url/path/headers/query/body）。
  /// @param response_json 成功时写入 {status, headers, body, headersSent} JSON 文本。
  /// @returns 插件未载入/无 context 时 kNotFound（调用方据此摘路由并落 404）；
  ///          handler 抛异常 kGatewayInternal；promise 不 settle kTimeout
  ///          （复用 InvokePluginTool 的 DrivePromise）。
  /// 线程约定：调用方必须持 plugin_mu_（JS 单线程）。
  Status DispatchWebRoute(const std::string& plugin_id, const std::string& handle_id,
                          const std::string& request_json, std::string* response_json);

  // ---- 系统提示段落的文本求值（ctx.systemPrompt）----
  //
  // 桌面 DSH 的 systemPrompt.section 允许 text 是**函数**（每次组装求值），
  // 所以内核不能把文本存起来，只能存 provider 句柄；组装时回到插件 context 里
  // 调 global.__dshSysPromptEval(key, contextJson)，拿回求值后的字符串。
  // 与 DispatchWebRoute 完全同一套模型（JS 侧注册表 + 宿主侧驱动）。
  //
  // 线程约定：调用方必须持 plugin_mu_（JS 单线程），与 DispatchWebRoute 一致。
  /// 在插件 context 里求值一条段落文本。
  /// @param plugin_id  段落所属插件。
  /// @param provider_key JS 注册表（global.__dshSysPromptProviders）里的键。
  /// @param context_json 组装上下文（JSON 文本；插件侧只读）。
  /// @param text_out   成功时写入求值后的文本（非字符串按 String() 转换）。
  /// @returns 插件未载入/键不存在 kNotFound（调用方据此摘掉失效段落）；
  ///          provider 抛错 / Promise 不 settle kGatewayInternal（调用方记日志并跳过该段）。
  Status EvalSystemPromptProvider(const std::string& plugin_id,
                                  const std::string& provider_key,
                                  const std::string& context_json, std::string* text_out);

  // ---- node:http 的最小 Server（插件自己的监听端口）----
  //
  // 与上面的 ctx.webServer 是两条不同的通道，别混：
  //   * webServer  挂在内核自己的 HTTP 服务上（要 cookie 鉴权），路径是内核路由；
  //   * node:http  是插件自己 listen 的端口（插件自己决定鉴权），内核只做
  //                Bind/Listen/Accept 与「把请求交给哪个插件」。
  //
  // 分工与 webServer 同形：服务器表（id/plugin/host/port/listener/线程）住在
  // Engine（受 Engine::http_server_mu_ 保护），handler 本体留在插件 context 的
  // JS 注册表（global.__dshHttpServers），这里只在插件 context 里调
  // global.__dshHttpDispatch(serverId, reqJson)。
  //
  // 线程约定：调用方必须持 plugin_mu_（JS 单线程），与 DispatchWebRoute 一致。

  /// 在插件自己的 context 里跑一次 node:http 的 request handler。
  /// @param plugin_id 服务器所属插件。
  /// @param server_id JS 注册表（global.__dshHttpServers）里的键。
  /// @param request_json 内核组好的 req 描述。
  /// @param response_json 成功时写入 {status,headers,body,headersSent,ended,error} JSON。
  /// @returns 插件未载入/无 context 时 kNotFound（调用方据此回 503 并摘服务器）；
  ///          handler 抛异常 kGatewayInternal；promise 不 settle kTimeout。
  Status DispatchHttpServer(const std::string& plugin_id, const std::string& server_id,
                            const std::string& request_json, std::string* response_json);

  // ---- llm/stream 中间件链（真流式）----
  //
  // 桌面 DSH 把 llm/stream 当成 waterfall：handler 签名 (options, next)，
  // next() 返回**源流**（async iterable），handler 返回变换后的流。手机内核
  // 不能「攒完整段再处理」（首字延迟=整段耗时），所以驱动权在内核：
  //   * OpenLlmStream：在**专用桥 context**里把该插件注册的 handler 按顺序折成
  //     一条 next() 链，JS 侧只持「源队列 + 待输入标志」（见 ctx-compat.js 的
  //     __dshLlmOpen）；返回 handle 与**被 handler 就地改过的 messages** ——
  //     这就是「发请求前生效」（thinking-guard 裁历史 reasoning 块）的实现点。
  //   * PushLlmChunk：每收到一个 provider delta 就喂一个 StreamChunk；
  //   * PullLlmChunk：**有界 drain**（见 host.cc）——promise settle 就取值，
  //     没 settle 但 wantInput 置真就是「需要输入」（正常态，不是错误），
  //     墙钟/轮次上限才报错。绝不用 DrivePromise：那会在等输入时死等。
  //   * CloseLlmStream：请求结束，让源流收尾（插件 flush 缓冲的尾巴）。
  //
  // 线程约定同 DispatchWebRoute：调用方必须持 plugin_mu_（JS 单线程）。
  // 插件 context 可能已被卸载，但链在**专用桥 context**里，卸载不会让状态消失；
  // 桥 context 自身随宿主生命周期存活（懒建，见 EnsureLlmContext）。

  /// @returns 是否有插件注册了 llm/stream（false 时内核走原路径，零开销）。
  bool HasLlmStreamHandlers() const;

  /// 打开一条 llm/stream 链。
  /// @param session_id  会话 id（插件按它读会话级规则）
  /// @param provider    当前 provider id（插件按它决定是否回传思考块）
  /// @param model       当前模型 id（诊断/规则用）
  /// @param messages_json wire 形状的 messages 数组（插件可能就地裁剪）
  /// @param handle_out  成功时写入 handle（关闭/推送都用它）
  /// @param messages_json_out 成功时写入**可能被改过**的 messages 数组 JSON
  /// @returns 没有可用的桥（shim 太旧/运行时未建）kUnsupported；handler 抛错
  ///          kGatewayInternal（调用方据此回退原路径，**不让整轮失败**）。
  Status OpenLlmStream(const std::string& session_id, const std::string& provider,
                       const std::string& model, const std::string& messages_json,
                       std::string* handle_out, std::string* messages_json_out);

  /// 喂一个 StreamChunk（JSON 文本）。handle 失效返回 kNotFound。
  Status PushLlmChunk(const std::string& handle, const std::string& chunk_json);

  /// 让源流收尾（之后继续 Pull 直到 kDone 才能拿到缓冲的尾巴）。
  Status CloseLlmStream(const std::string& handle);

  /// Pull 的结果分类。
  enum class LlmPullStatus {
    kChunk,      ///< 拿到一个 StreamChunk（chunk_json 有效）
    kNeedInput,  ///< 源流在等下一个 chunk（正常态，调用方应回到「等 provider delta」）
    kDone,       ///< 源流已结束（没有更多 chunk）
    kError,      ///< 硬错误（error_out 有效；调用方应回退原路径并记日志）
  };

  /// 有界 drain 地拿一个 StreamChunk。
  /// @returns kChunk 时 chunk_json 写入**插件侧产出的 StreamChunk** JSON。
  LlmPullStatus PullLlmChunk(const std::string& handle, std::string* chunk_json,
                             std::string* error_out);

  /// 丢掉一条链的 JS 侧状态（异常/卸载路径；不跑插件 flush）。
  void DropLlmStream(const std::string& handle);

  /// @returns 长期存在的「服务 context」（未创建前为 nullptr）。
  /// 给同进程其它模块复用；它不承载插件模块，反复使用不会累积模块定义。
  /// 调用方必须遵守上面的单线程约定。
  JSContext* context() const noexcept { return context_; }

  /// @returns 底层 JSRuntime（未创建前 nullptr）；同上，单线程约束。
  JSRuntime* runtime() const noexcept { return runtime_; }

  /// @returns 某插件当前的 JSContext（未载入时 nullptr）。给渲染/调试用。
  JSContext* PluginContext(const std::string& id) const;

  /// @returns 插件的安装目录 "<plugins_dir>/<id>"；id 非法时返回空串。
  ///
  /// 为什么把这条让人读的入口放在 public：ES module 的 loader 是 C 回调
  /// （host.cc 的 ModuleLoader），按归一化后的模块名 "plugin:<id>/<rel>" 去读
  /// 兄弟文件源码，需要一个"从模块名里的 id 得到目录"的唯一入口，而不是在
  /// 回调里随手拼字符串、绕过 id 校验。
  std::string PluginDirPath(const std::string& id) const;

  /// 内部日志出口（options_.log 为空时静默）。运行时回调也用它，故为 public。
  /// 每条日志同时进一个有界环形缓冲（见 RecentLogs），供 RPC 诊断读取。
  void Log(const std::string& message) const;

  /// @returns 最近至多 max 条日志（旧→新）。
  ///
  /// 为什么要有它：Android 上进程的 stdout/stderr 指向 /dev/null（新版本系统
  /// 不再支持 log.redirect-stdio），引擎侧 fprintf(stderr) 的 [plugin] 行在
  /// logcat 里根本看不到，排查「插件到底跑没跑」就断了线索。这里把同样的
  /// 文本留在内存里，RPC（plugin/endpoints）可以直接取回来。属于只增不改的
  /// 诊断设施：不影响 options_.log 的既有行为，也不参与任何生命周期。
  std::vector<std::string> RecentLogs(std::size_t max) const;

  /// 环形缓冲容量（条）。够覆盖一次启动 + 若干次 load/reload 的日志量。
  static constexpr std::size_t kMaxRecentLogs = 256;

 private:
  // ---- 以下全部要求运行在宿主线程上 ----

  /// 懒创建 JSRuntime 与「服务 context」（插件 context 各自独立）。
  Status EnsureRuntime();

  /// 给一个 context 造 ctx 对象（log/endpoint/settings/on 四个 C 函数）。
  Status PrepareContext(JSContext* ctx, JSValue* out_ctx_obj);

  /// 调 apply(ctx, config)；失败时把错误文本写进 error。
  /// @param config_json apply 的第二参数（JSON 对象文本；空串按 {} 处理）。
  Status ApplyModule(const std::string& id, JSContext* ctx, JSValue ns,
                     const std::string& config_json, std::string* error);

  /// 撤掉某插件注册的全部端点/设置/事件订阅（不碰 context）。
  void DropRegistrations(const std::string& id);

  /// 释放一个 JSValue 并把槽位置为 undefined（避免二次释放）。
  void Release(JSContext* ctx, JSValue* value);

  /// @returns "<plugins_dir>/<id>"。
  std::string DirFor(const std::string& id) const;

  Options options_;
  JSRuntime* runtime_ = nullptr;

  /// 最近日志的环形缓冲。日志可能来自插件 context 的跨边界回调，
  /// 所以这把锁只保护这个 deque（不改变「PluginHost 其它状态单线程」的约定）。
  mutable std::mutex log_mu_;
  mutable std::deque<std::string> recent_logs_;

  /// 服务 context（供其它模块复用；不承载插件模块）。
  JSContext* context_ = nullptr;

  /// 每个插件一个 context：模块定义随 context 一起释放，热重载不累积。
  std::map<std::string, JSContext*> plugin_contexts_;
  /// 每个插件 context 里造出来的 ctx 对象（与该 context 同时消亡）。
  std::map<std::string, JSValue> plugin_ctx_objects_;

  /// id -> 模块导出对象（模块命名空间），属于该插件的 context。
  std::map<std::string, JSValue> loaded_;

  /// path -> 端点（handler + 所属 context）。路径跨插件全局唯一。
  std::map<std::string, Endpoint> endpoints_;
  /// 插件 -> 它注册过的端点路径 / 设置 ns。
  std::map<std::string, std::vector<std::string>> owned_endpoints_;
  std::map<std::string, std::vector<std::string>> owned_settings_;
  /// 插件 -> 它注册过的工具名（卸载时 DropRegistrations 连带清掉）。
  std::map<std::string, std::vector<std::string>> owned_tools_;

  /// name -> 插件工具。名字跨插件全局唯一（与 endpoints_ 同一条规矩）：
  /// 重名必须抛错，否则卸载 A 插件会把 B 插件的同名工具一起带走。
  std::map<std::string, PluginTool> plugin_tools_;

  /// ns -> 设置的三个键 {ns, schema, value}（保存在所属插件 context 里）。
  struct SettingEntry {
    JSContext* context = nullptr;
    JSValue object = jsapi::Undefined();
    std::string plugin_id;
  };
  std::map<std::string, SettingEntry> settings_;
  /// 插件 -> [(事件名, handler)](保存在所属插件 context 里)
  struct EventHandler {
    std::string name;
    JSContext* context = nullptr;
    JSValue handler = jsapi::Undefined();
  };
  std::map<std::string, std::vector<EventHandler>> owned_events_;

  /// context -> 所属插件 id：ctx 的 C 绑定靠它判断注册归属（服务 context 不在表里）。
  std::map<JSContext*, std::string> context_plugin_;

  /// llm/stream 链的 JS 侧状态住在**服务 context**（services context）里：
  /// 插件 context 会随卸载销毁，而链一旦建起来就要活过整个模型请求；服务
  /// context 随宿主生命周期存活，且它的 shim 是幂等补装的（见 EnsureLlmContext）。
  bool llm_ctx_ready_ = false;

  /// handle -> 参与这条链的插件 id（按注册顺序）。每次 Push/Pull 前先用它
  /// 校验「这些插件的 context 还在」：插件中途被卸载时 JS 侧函数已失效，
  /// 不能继续调用（会踩到已销毁的 realm），必须整条链判失效并让内核回退。
  std::map<std::string, std::vector<std::string>> llm_chain_plugins_;

  /// 懒建服务 context 上的 llm 桥（装 shim + 校验 __dshLlmOpen 存在）。
  Status EnsureLlmContext();

  /// @returns handle 对应的链是否仍然有效（插件 context 都在）。
  bool LlmChainAlive(const std::string& handle) const;

  /// @returns JS 全局里名为 name 的函数（调用方负责 JS_FreeValue）；缺失返回
  /// undefined 并清空异常。
  JSValue LlmBridgeFunction(JSContext* ctx, const char* name);

  /// handle -> 已发出但还没 settle 的 iterator.next() Promise（持有引用）。
  ///
  /// 为什么必须记住它：JS 侧的 wantInput 置真表示「源流正等下一个 chunk」，
  /// 此时那次 next() 的 Promise 还 pending。再调一次 next() 会得到两个并发
  /// 迭代器推进，语义就乱了。所以 Pull 的「需要输入」返回把这个 Promise 留在
  /// 这里，下一次 Pull 接着驱动同一个 Promise。
  std::map<std::string, JSValue> llm_pull_pending_;

  friend struct internal::ContextBinder;
};

}  // namespace dsh::pluginhost