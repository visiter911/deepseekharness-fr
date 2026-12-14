// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/host.cc —— PluginHost：生命周期、编译、载入、卸载、端点分发。
//
// 关键实现要点（每条都是踩过的坑）：
//   1. 编译必须是 COMPILE_ONLY：
//        JS_Eval(..., JS_EVAL_TYPE_MODULE | JS_EVAL_FLAG_COMPILE_ONLY)
//      不加 COMPILE_ONLY 时 JS_Eval 会顺手把模块跑掉（返回 promise），
//      拿到的就不是字节码对象，JS_WriteObject 会返回 NULL。
//   2. 载入必须是字节码：JS_ReadObject(JS_READ_OBJ_BYTECODE) + JS_EvalFunction。
//      载入路径上绝不 eval 源码——否则固化白做，源码一改就绕过 hash 校验。
//   3. manifest.bytecodeHash 存的是**源码** sha256 前 16 hex：
//      载入前用它比对 source.js，不一致就重编（等价于「源码变了」）。
//   4. 字节码与 QuickJS 版本/指针宽度绑定，不能跨 ABI 搬运；同一 ABI 内可长期复用。
//   5. QuickJS 没有 js_std_eval_binary（那是 quickjs-libc 的），所以模块求值要自己走：
//      JS_ReadObject -> JS_ResolveModule -> JS_EvalFunction -> JS_GetModuleNamespace。
//      模块求值返回 promise：REJECTED 报错，PENDING 视为 top-level await（不支持）。
//   6. **每插件一个 JSContext**：QuickJS 把读过的模块挂在 ctx->loaded_modules 上，
//      直到 context 销毁才释放（实测同一 context 反复 load/unload 每轮泄 ~4 KB）。
//      所以卸载 = 销毁 context；编译用一个用完即弃的临时 context。
//   7. 运行期异常统一经 DescribeException 取 name+message+stack，行列号原样保留。
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <string>
#include <utility>
#include <vector>

#include "dsh/pluginhost/host.h"
#include "dsh/core/json.h"
#include "internal.h"
#include "dsh/pluginhost/data_bridge.h"
#include "dsh/pluginhost/event_bus.h"
#include "shims/install_shims.h"

// node:zlib 的后端（ZlibTransform）：与 fetch.cc 用同一份库。
// DSH_HAVE_ZLIB 由 src/pluginhost/CMakeLists.txt 在找到 zlib.h+libz 时定义
// （Android NDK 的 sysroot 自带两者）；桌面 MSVC 没装 zlib 开发包时退回「明确报
// 不支持」，绝不静默给假数据。
#if defined(DSH_HAVE_ZLIB)
#include <zlib.h>
#endif

namespace dsh::pluginhost {
namespace {

/// 本线程正在执行的插件 JS 调用深度（见 host.h 的 InPluginJsCall 说明）。
///
/// thread_local 而不是成员：它是**线程的**状态（同一个 PluginHost 可能被不同
/// 线程通过 plugin_mu_ 串行进入），一个线程同一时刻只有一条调用栈。
thread_local int g_plugin_js_depth = 0;

/// RAII：进/出一次插件 JS 调用时给深度加减一（异常/提前 return 都会正确退栈）。
struct PluginJsScope {
  PluginJsScope() { ++g_plugin_js_depth; }
  ~PluginJsScope() { --g_plugin_js_depth; }
};

using internal::DescribeException;
using internal::DescribeExceptionValue;

// ---------------------------------------------------------------------------
// ES module 的 import：module_normalize + module_loader
// ---------------------------------------------------------------------------
//
// 之前这里只有 RejectImports：一句 import 就让插件载不进来，而原版插件
// （dsh-image-gen 等）开头就是
//   import { promises as fs } from 'node:fs'
//   import { defineTool } from './tool-def.js'
// 所以必须补两个回调：
//
//   1) ModuleNormalize(base_name, name)：把 import 的写法归一成一个**稳定的键**。
//      规则只有三条：
//        * 裸模块名（node:fs / fs / react / @scope/pkg）原样返回，交给 loader 查 shim；
//        * 相对路径（./tool-def.js、../x.js）按 **base_name 的目录**折叠成
//          "plugin:<id>/<rel>"。base_name 就是发起 import 的那个模块名——
//          QuickJS 传进来的，不能自己去猜；
//        * 绝对路径与其它形态原样返回，让 loader 明确报错（不假装能解析）。
//      为什么要 plugin:<id>/ 这个前缀：loader 拿不到"这是哪个插件"，只能从归一化
//      后的名字里读 id，否则两个插件的 index.js 会撞成同一个模块名。
//
//   2) ModuleLoader(module_name)：归一化名 -> JSModuleDef*。优先级：
//        a) "plugin:<id>/<rel>"：从 <plugins>/<id>/<rel> 读源码，COMPILE_ONLY 编成
//           模块定义返回。**不自己写缓存**：QuickJS 的 js_new_module_def 一创建就把
//           模块挂进 ctx->loaded_modules，js_host_resolve_imported_module 会先查
//           这张表，所以同一 context 同一路径只读一次、只求值一次，循环 import 也
//           不会重复求值（模块在 resolve 之前就已登记）。
//        b) shim 名（node:fs / node:path / react…）：造 C 模块。导出分两步：
//           loader 阶段（模块实例化之前）把 __dshRequire(name) 的导出对象的**键**
//           逐个 JS_AddModuleExport，外加一个 default；把导出对象挂在模块的
//           private_value 上；init 阶段（求值时）再逐个 JS_SetModuleExport 赋值。
//           为什么必须这样分：js_create_module_function 只给**已登记**的导出建
//           var_ref，晚一步登记 JS_SetModuleExport 就会失败；而 C 模块的 init 在
//           js_execute_sync_module 才跑，那时模块已经 link 完，来不及补登记。
//        c) 其它：抛 ReferenceError，点名不支持 + 列出当前支持清单。
//
//    编译阶段（Compile 的临时 context）也会走到这两个回调：quickjs.c 的
//    __JS_EvalInternal 在 COMPILE_ONLY 之前就会 js_resolve_module（只解析依赖，
//    不 link 导出、不求值）。所以编译 context 必须能**解析**依赖，否则带 import 的
//    插件连编都编不过。但编译 context 没装 shim（__dshRequire 不存在），此时
//    b) 退化成"空占位 C 模块"——COMPILE_ONLY 不检查导出名，真正的导出/求值在
//    Load 阶段（插件 context）才做，所以编译产物里的依赖仍只是名字，不受影响。
//    代价：编译期不会因为"模块名拼错"而失败，这类错误在 Load 阶段以可读文本报出。

/// 归一化名的前缀：插件目录里的模块统一写成 "plugin:<id>/<rel>"。
constexpr const char* kPluginModulePrefix = "plugin:";

/// @returns "plugin:<id>/"（模块名前缀；Compile 与 loader 共用同一条规则）。
std::string plugin_module_prefix(const std::string& id) {
  return std::string(kPluginModulePrefix) + id + "/";
}

/// @returns JS 值的简短类型名（错误文本里用）。
const char* TypeName(JSContext* ctx, JSValueConst v) {
  if (JS_IsUndefined(v)) return "undefined";
  if (JS_IsNull(v)) return "null";
  if (JS_IsBool(v)) return "boolean";
  if (JS_IsNumber(v)) return "number";
  if (JS_IsString(v)) return "string";
  if (JS_IsFunction(ctx, v)) return "function";
  if (JS_IsObject(v)) return "object";
  return "value";
}

/// 支持清单（错误文本用；真正的解析以 JS 侧 __dshRequire 注册表为准）。
constexpr const char* kSupportedModulesText =
    "node:buffer / node:fs / node:fs/promises / node:os / node:crypto / "
    "node:path / node:url / node:events / node:net / node:http / node:zlib / "
    "node:timers/promises / node:module / node:child_process / node:perf_hooks / "
    "node:inspector（也可写不带 node: 前缀的 "
    "buffer/fs/os/crypto/path/url/events/net/http/zlib/child_process/perf_hooks/inspector）";

/// 把 "plugin:<id>/<rel>" 拆成 (id, rel)。不是这个形态返回 false。
bool SplitPluginModuleName(std::string_view full, std::string* id, std::string* rel) {
  const std::string_view prefix(kPluginModulePrefix);
  if (full.size() <= prefix.size() || full.compare(0, prefix.size(), prefix) != 0) {
    return false;
  }
  const std::size_t slash = full.find('/', prefix.size());
  if (slash == std::string_view::npos) return false;
  const std::string_view id_part = full.substr(prefix.size(), slash - prefix.size());
  const std::string_view rel_part = full.substr(slash + 1);
  if (id_part.empty() || rel_part.empty()) return false;
  *id = std::string(id_part);
  *rel = std::string(rel_part);
  return true;
}

/// 把 rel 折叠进 segs：'.' 跳过、'..' 回退一段，回退越界（逃出插件目录）返回 false。
bool FoldSegments(std::vector<std::string>* segs, std::string_view rel) {
  std::size_t begin = 0;
  for (;;) {
    const std::size_t slash = rel.find('/', begin);
    const std::size_t end = slash == std::string_view::npos ? rel.size() : slash;
    const std::string_view part = rel.substr(begin, end - begin);
    if (!part.empty() && part != ".") {
      if (part == "..") {
        if (segs->empty()) return false;
        segs->pop_back();
      } else {
        segs->push_back(std::string(part));
      }
    }
    if (slash == std::string_view::npos) break;
    begin = slash + 1;
  }
  return true;
}

/// @returns 插件内相对路径是否安全（非空、无绝对路径、无 ".." 段、无反斜杠）。
bool IsSafeModuleRelPath(std::string_view rel) {
  if (rel.empty() || rel.front() == '/' || rel.front() == '\\') return false;
  if (rel.find('\\') != std::string_view::npos) return false;
  if (rel.find(':') != std::string_view::npos) return false;
  std::size_t begin = 0;
  for (;;) {
    const std::size_t slash = rel.find('/', begin);
    const std::size_t end = slash == std::string_view::npos ? rel.size() : slash;
    const std::string_view part = rel.substr(begin, end - begin);
    if (part.empty() || part == "." || part == "..") return false;
    if (slash == std::string_view::npos) break;
    begin = slash + 1;
  }
  return true;
}

/// 模块规范化：import 写法 -> 稳定键。
char* ModuleNormalize(JSContext* ctx, const char* base_name, const char* name,
                      void* /*opaque*/) {
  const std::string spec = name == nullptr ? std::string() : std::string(name);
  const std::string base = base_name == nullptr ? std::string() : std::string(base_name);
  if (spec.empty()) {
    JS_ThrowSyntaxError(ctx, "import 的模块名为空");
    return nullptr;
  }
  const bool relative =
      spec == "." || spec == ".." || spec.compare(0, 2, "./") == 0 ||
      spec.compare(0, 3, "../") == 0;
  if (!relative) {
    // 裸模块名（含 node: 前缀、@scope/name、react 等）与绝对路径：原样交给 loader。
    return js_strdup(ctx, spec.c_str());
  }
  std::string id;
  std::string base_rel;
  if (!SplitPluginModuleName(base, &id, &base_rel)) {
    JS_ThrowReferenceError(
        ctx,
        "import '%s' 解析失败：发起 import 的模块 '%s' 不在插件目录里（旧字节码或宿主内部"
        "模块），手机插件宿主无法解析相对路径",
        spec.c_str(), base.c_str());
    return nullptr;
  }
  // base 的目录段 = base_rel 去掉最后一段（文件名）。
  std::vector<std::string> segs;
  if (!FoldSegments(&segs, base_rel)) {
    JS_ThrowReferenceError(ctx, "发起 import 的模块名不规范: '%s'", base.c_str());
    return nullptr;
  }
  if (!segs.empty()) segs.pop_back();
  if (!FoldSegments(&segs, spec)) {
    JS_ThrowSyntaxError(ctx,
                        "相对 import '%s' 越出插件目录（不允许用 ../ 逃出 <plugins>/<id>）",
                        spec.c_str());
    return nullptr;
  }
  std::string out = std::string(kPluginModulePrefix) + id + "/";
  for (std::size_t i = 0; i < segs.size(); ++i) {
    if (i != 0) out.push_back('/');
    out += segs[i];
  }
  return js_strdup(ctx, out.c_str());
}

/// @returns globalThis.__dshRequire 是否是函数（= 当前 context 装过 shim）。
bool HasShimRegistry(JSContext* ctx) {
  JSValue global = JS_GetGlobalObject(ctx);
  JSValue require = JS_GetPropertyStr(ctx, global, "__dshRequire");
  JS_FreeValue(ctx, global);
  const bool ok = JS_IsFunction(ctx, require);
  JS_FreeValue(ctx, require);
  return ok;
}

/// 取对象的**可枚举字符串**属性名（shim 的模块导出面）。
std::vector<std::string> OwnEnumerableNames(JSContext* ctx, JSValueConst obj) {
  std::vector<std::string> names;
  JSPropertyEnum* table = nullptr;
  uint32_t count = 0;
  if (JS_GetOwnPropertyNames(ctx, &table, &count, obj,
                             JS_GPN_STRING_MASK | JS_GPN_ENUM_ONLY) < 0) {
    JS_FreeValue(ctx, JS_GetException(ctx));  // 清掉异常：只是拿不到导出名
    return names;
  }
  for (uint32_t i = 0; i < count; ++i) {
    const char* text = JS_AtomToCString(ctx, table[i].atom);
    if (text != nullptr) {
      names.emplace_back(text);
      JS_FreeCString(ctx, text);
    }
  }
  if (table != nullptr) JS_FreePropertyEnum(ctx, table, count);
  return names;
}

/// @returns 当前 context 里 __dshRegister 登记过的模块名（诊断/错误文本用）；拿不到返回空。
std::vector<std::string> RegisteredShimNames(JSContext* ctx) {
  std::vector<std::string> names;
  JSValue global = JS_GetGlobalObject(ctx);
  JSValue report_fn = JS_GetPropertyStr(ctx, global, "__dshShimReport");
  JS_FreeValue(ctx, global);
  if (!JS_IsFunction(ctx, report_fn)) {
    JS_FreeValue(ctx, report_fn);
    return names;
  }
  JSValue report = JS_Call(ctx, report_fn, jsapi::Undefined(), 0, nullptr);
  JS_FreeValue(ctx, report_fn);
  if (JS_IsException(report)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return names;
  }
  JSValue modules = JS_GetPropertyStr(ctx, report, "modules");
  JS_FreeValue(ctx, report);
  if (JS_IsException(modules)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return names;
  }
  if (JS_IsArray(ctx, modules)) {
    JSValue length_value = JS_GetPropertyStr(ctx, modules, "length");
    std::uint32_t length = 0;
    (void)JS_ToUint32(ctx, &length, length_value);
    JS_FreeValue(ctx, length_value);
    for (std::uint32_t i = 0; i < length; ++i) {
      JSValue item = JS_GetPropertyUint32(ctx, modules, i);
      if (JS_IsException(item)) {
        JS_FreeValue(ctx, JS_GetException(ctx));
        break;
      }
      const char* text = JS_ToCString(ctx, item);
      if (text != nullptr) {
        names.emplace_back(text);
        JS_FreeCString(ctx, text);
      }
      JS_FreeValue(ctx, item);
    }
  }
  JS_FreeValue(ctx, modules);
  return names;
}

/// 调 __dshRequire(name) 取 shim 的 module.exports。
/// @param error 失败时写可读原因（异常已被清掉）。
JSValue RequireShim(JSContext* ctx, const std::string& name, std::string* error) {
  JSValue global = JS_GetGlobalObject(ctx);
  JSValue require = JS_GetPropertyStr(ctx, global, "__dshRequire");
  JS_FreeValue(ctx, global);
  if (!JS_IsFunction(ctx, require)) {
    JS_FreeValue(ctx, require);
    *error = "当前 context 没有 __dshRequire（shim 未装载）";
    return jsapi::Exception();
  }
  JSValue arg = JS_NewString(ctx, name.c_str());
  JSValue out = JS_Call(ctx, require, jsapi::Undefined(), 1, &arg);
  JS_FreeValue(ctx, arg);
  JS_FreeValue(ctx, require);
  if (JS_IsException(out)) {
    *error = DescribeException(ctx);
    return jsapi::Exception();
  }
  return out;
}

/// 编译期占位模块：只为了让 COMPILE_ONLY 阶段的依赖解析能过（没有导出、不起作用）。
int PlaceholderModuleInit(JSContext* /*ctx*/, JSModuleDef* /*m*/) { return 0; }

JSModuleDef* NewPlaceholderModule(JSContext* ctx, const std::string& name) {
  return JS_NewCModule(ctx, name.c_str(), &PlaceholderModuleInit);
}

/// shim C 模块的 init：把 loader 阶段挂在 private_value 上的导出对象赋值给各导出。
int ShimModuleInit(JSContext* ctx, JSModuleDef* m) {
  JSValue exports = JS_GetModulePrivateValue(ctx, m);
  if (JS_IsException(exports)) return -1;
  const std::vector<std::string> names = OwnEnumerableNames(ctx, exports);
  bool has_default = false;
  for (const std::string& name : names) {
    if (name == "default") has_default = true;
    JSValue value = JS_GetPropertyStr(ctx, exports, name.c_str());
    if (JS_IsException(value)) {
      JS_FreeValue(ctx, exports);
      return -1;
    }
    if (JS_SetModuleExport(ctx, m, name.c_str(), value) < 0) {
      JS_FreeValue(ctx, exports);
      return -1;
    }
  }
  if (!has_default) {
    if (JS_SetModuleExport(ctx, m, "default", JS_DupValue(ctx, exports)) < 0) {
      JS_FreeValue(ctx, exports);
      return -1;
    }
  }
  JS_FreeValue(ctx, exports);
  return 0;
}

/// 从「已经拿到的导出对象」造 C 模块：loader 阶段登记导出名，init 阶段赋值。
///
/// 为什么要抽出来：shim 模块（NewShimModule）与 CommonJS 兄弟文件
/// （NewCjsSiblingModule）**拿 exports 的方式不同**（前者按裸模块名查 shim
/// 注册表，后者先把文件源码登记进同一张注册表再查），但「登记哪些导出名 ->
/// 挂 private value -> init 阶段赋值」这三步是同一件事。抽出来避免两份逻辑
/// 各自漂移（历史教训：导出名登记晚一步就会 "Could not find export"）。
///
/// @param name    模块名（必须是 import 里出现的**原始**归一化名）。
/// @param exports 导出对象；所有权转给模块（失败时本函数负责释放）。
JSModuleDef* NewModuleFromExports(JSContext* ctx, const std::string& name, JSValue exports) {
  JSModuleDef* m = JS_NewCModule(ctx, name.c_str(), &ShimModuleInit);
  if (m == nullptr) {
    JS_FreeValue(ctx, exports);
    return nullptr;
  }
  const std::vector<std::string> names = OwnEnumerableNames(ctx, exports);
  bool has_default = false;
  for (const std::string& export_name : names) {
    if (export_name == "default") has_default = true;
    if (JS_AddModuleExport(ctx, m, export_name.c_str()) < 0) {
      JS_FreeValue(ctx, exports);
      return nullptr;
    }
  }
  // CJS 的 导出整体 就是 default：module.exports = {...} / function 时
  // registry 拿到的 exports 形状就是它，所以 `import X from './x.cjs'` 直接可用。
  if (!has_default && JS_AddModuleExport(ctx, m, "default") < 0) {
    JS_FreeValue(ctx, exports);
    return nullptr;
  }
  // 导出对象的所有权交给模块（模块释放时一起释放）。
  if (JS_SetModulePrivateValue(ctx, m, exports) < 0) {
    JS_FreeValue(ctx, exports);
    return nullptr;
  }
  return m;
}

/// 造一个 shim C 模块：loader 阶段登记导出名，init 阶段赋值。
JSModuleDef* NewShimModule(JSContext* ctx, const std::string& name) {
  std::string error;
  JSValue exports = RequireShim(ctx, name, &error);
  if (JS_IsException(exports)) {
    // 不可解析：文本点名"不支持 + 支持清单"，而不是 QuickJS 默认的
    // "could not load module"（后者不告诉用户能用什么）。
    const std::vector<std::string> registered = RegisteredShimNames(ctx);
    std::string list;
    for (std::size_t i = 0; i < registered.size(); ++i) {
      if (i != 0) list += ", ";
      list += registered[i];
    }
    if (list.empty()) list = "(无，shim 未装载)";
    JS_ThrowReferenceError(
        ctx,
        "import '%s' 解析失败：手机插件宿主只提供 %s 与已注册的 shim；不支持 '%s'。"
        "已注册的模块: %s",
        name.c_str(), kSupportedModulesText, name.c_str(), list.c_str());
    return nullptr;
  }
  return NewModuleFromExports(ctx, name, exports);
}

// ---------------------------------------------------------------------------
// 兄弟文件：ESM / CommonJS 判定 + CommonJS 包装
// ---------------------------------------------------------------------------
//
// 为什么需要这一段：插件目录里的兄弟文件以前一律按 **ES 模块** 编译
// （JS_EVAL_TYPE_MODULE | COMPILE_ONLY），于是两类真实文件必然失败：
//   1) 用 CommonJS 写的 .cjs（`import { createBridge } from '../lib/bridge-server.cjs'`）
//      —— ESM 编译能过（`module.exports = ...` 只是一条普通赋值语句），但 link
//      时找不到具名导出，报 evaluate module failed: SyntaxError: Could not find
//      export 'createBridge'；
//   2) npm 包里的 .js 也是 CommonJS（is-number 这种）—— ESM 求值时直接
//      "ReferenceError: 'module' is not defined"。
// 两者根因相同：**文件是 CommonJS，宿主按 ESM 跑了**。
//
// 判定顺序（保守优先，保证既有 ESM 插件行为零变化）：
//   * .cjs  -> CommonJS（扩展名是作者显式声明，不再猜）；
//   * .mjs  -> ESM（同上）；
//   * 其它（.js）-> 先看源码**像不像 CommonJS**：
//       - 有 `module.exports` 或 `exports.` 赋值，且没有 ESM 的 import/export
//         语句 -> CommonJS；
//       - 否则 -> ESM（沿用原来的编译路径，一个字节都不变）。
//     然后再叠加一层兜底：ESM 编译真的抛错时，若源码里出现过 `require(` 且没有
//     ESM 关键字，就按 CommonJS 再试一次，并把两个错误都写进最终文本。
//
// 为什么不能反过来「先试 CJS」：CJS 包装会把整份源码塞进函数体，ESM 的
// `export` 语法在函数体里是 SyntaxError，但很多 ESM 文件的语法错误信息会被
// 包装改变（行列号对不上），而且 ESM 文件本来能正常跑，先试 CJS 等于给每个
// 正常文件都加一次失败路径。先 ESM、识别到 CommonJS 再走 CJS 才是正确方向。
//
// 编译期 / 载入期的区分（关键）：
//   * 编译期用的是**临时 context**，没有装 shim —— `HasShimRegistry(ctx)` 为假。
//     那时 CommonJS 兄弟文件必须返回 NewPlaceholderModule：COMPILE_ONLY 只需要
//     "依赖能解析"，导出名绑定发生在实例化（载入）阶段。这里绝不能执行插件
//     代码（临时 context 里任何 require('node:fs') 都会炸）。
//   * 载入期是插件自己的 context，shim 已装好 —— 才把文件登记进 loader.js 的
//     注册表并按 shim C 模块的形状造模块。

/// 兄弟文件的模块形态。
enum class SiblingKind { kEsm, kCjs };

/// @returns 是否以 suffix 结尾（大小写敏感，Node 的扩展名就是大小写敏感）。
bool EndsWith(std::string_view text, std::string_view suffix) {
  return text.size() >= suffix.size() &&
         text.compare(text.size() - suffix.size(), suffix.size(), suffix) == 0;
}

/// @returns 源码里是否有 ESM 的静态 import/export 语句。
///
/// 为什么用这种粗粒度扫描：这里只服务于「.js 文件到底是 ESM 还是 CJS」这一个
/// 判定，且只在**没有扩展名提示**时才跑。真正的语法判定交给 QuickJS（先编 ESM，
/// 编不过再兜底）。扫描要躲开 `import(` 动态导入（那是 CJS 也合法的写法）。
bool SourceHasEsmSyntax(const std::string& source) {
  std::size_t at = 0;
  while ((at = source.find("import", at)) != std::string::npos) {
    const std::size_t after = at + 6;
    const bool word_end = after >= source.size() || source[after] == ' ' ||
                          source[after] == '\t' || source[after] == '\n' ||
                          source[after] == '\r';
    if (word_end) return true;
    at = after;
  }
  at = 0;
  while ((at = source.find("export", at)) != std::string::npos) {
    const std::size_t after = at + 6;
    const bool word_end = after >= source.size() || source[after] == ' ' ||
                          source[after] == '\t' || source[after] == '\n' ||
                          source[after] == '\r' || source[after] == '{';
    if (word_end) return true;
    at = after;
  }
  return false;
}

/// @returns 源码里是否有 CommonJS 的导出赋值（module.exports / exports.X）。
bool SourceLooksLikeCommonJs(const std::string& source) {
  if (source.find("module.exports") != std::string::npos) return true;
  if (source.find("exports.") != std::string::npos) return true;
  return false;
}

/// 判定兄弟文件的模块形态。
///
/// @param rel    插件目录内相对路径（扩展名判定用）。
/// @param source 文件源码（.js 的启发式判定用）。
SiblingKind ClassifySibling(std::string_view rel, const std::string& source) {
  if (EndsWith(rel, ".cjs")) return SiblingKind::kCjs;
  if (EndsWith(rel, ".mjs")) return SiblingKind::kEsm;
  // .js 及无扩展名：源码说了算，且必须有 CommonJS 导出赋值、不能有 ESM 关键字。
  if (SourceLooksLikeCommonJs(source) && !SourceHasEsmSyntax(source)) {
    return SiblingKind::kCjs;
  }
  return SiblingKind::kEsm;
}

/// 把一段文本转成 JSON 字符串字面量（含两端引号）。模块名里可能有 @ / . / -，
/// 直接拼进源码会破坏语法，必须转义。
std::string JsStringLiteral(const std::string& text) {
  std::string out;
  out.reserve(text.size() + 2);
  out.push_back('"');
  for (unsigned char c : text) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (c < 0x20) {
          static const char* kHex = "0123456789abcdef";
          out += "\\u00";
          out.push_back(kHex[(c >> 4) & 0x0f]);
          out.push_back(kHex[c & 0x0f]);
        } else {
          out.push_back(static_cast<char>(c));
        }
    }
  }
  out.push_back('"');
  return out;
}

/// 构造 CommonJS 包装脚本（用 GLOBAL eval 求值，只登记 factory、不执行）。
///
/// 形状（注意：**前缀与源码之间不换行**，这样源码的 1-based 行号与错误里的行号
/// 一一对应，只差首行的列偏移；否则 25 KB 的 bridge-server.cjs 报错行号全会 +4）：
///   (function(g){g.__dshRegister("<key>",function(module,exports,__dshBaseRequire){
///   var require=__dshCjsMakeRequire("<key>",__dshBaseRequire);
///   <原文件源码>
///   \n});})(globalThis);
///
/// 为什么 require 要重新包一层：registry 里 factory 的第三参数是全局 requireShim，
/// 它只会按名字查表；而 CommonJS 的 `require('./win-throttle.cjs')` 是相对路径，
/// 必须先折叠成 "plugin:<id>/<rel>" 才能命中。__dshCjsMakeRequire 在 loader.js 里，
/// 负责这件事（相对路径 -> __dshRequireCjs 按需登记兄弟文件）。
std::string BuildCjsWrapper(const std::string& key, std::string source) {
  // 源码首行的 #!（Node 的 shebang）在函数体里不是合法 token，先剥掉。
  if (source.compare(0, 2, "#!") == 0) {
    const std::size_t nl = source.find('\n');
    source = nl == std::string::npos ? std::string() : source.substr(nl + 1);
  }
  const std::string literal = JsStringLiteral(key);
  std::string out;
  out.reserve(source.size() + literal.size() * 2 + 200);
  out += "(function(g){g.__dshRegister(";
  out += literal;
  out += ",function(module,exports,__dshBaseRequire){var require=__dshCjsMakeRequire(";
  out += literal;
  out += ",__dshBaseRequire);";
  out += source;
  out += "\n});})(globalThis);\n";
  return out;
}

/// @returns 注册表里是否已经有这个名字（用 loader.js 的 __dshHasModule）。
///
/// 为什么要问：重复 __dshRegister 会把 registry 记录整个换掉，同一个 .cjs 被
/// 第二次 import/require 时会**再求值一次**，违反 CommonJS 的缓存语义。
bool HasRegisteredModule(JSContext* ctx, const std::string& name) {
  JSValue global = JS_GetGlobalObject(ctx);
  JSValue has_fn = JS_GetPropertyStr(ctx, global, "__dshHasModule");
  JS_FreeValue(ctx, global);
  if (!JS_IsFunction(ctx, has_fn)) {
    JS_FreeValue(ctx, has_fn);
    return false;
  }
  JSValue arg = JS_NewString(ctx, name.c_str());
  JSValue ret = JS_Call(ctx, has_fn, jsapi::Undefined(), 1, &arg);
  JS_FreeValue(ctx, arg);
  JS_FreeValue(ctx, has_fn);
  if (JS_IsException(ret)) {
    JS_FreeValue(ctx, JS_GetException(ctx));  // 纯诊断：拿不到就当作没登记过
    return false;
  }
  const int truth = JS_ToBool(ctx, ret);
  JS_FreeValue(ctx, ret);
  return truth > 0;
}

/// 把一份 CommonJS 兄弟文件登记进 loader.js 的注册表（只登记，不取 exports）。
///
/// 调用前提：**载入期**（插件 context、shim 已装）。编译期绝不能调——那时
/// 没有 __dshRegister，任何 require('node:fs') 都会炸在临时 context 里。
///
/// @param error 失败时写可读原因（异常已被清掉）。
/// @returns true = 注册表里一定有这个 key（本次登记或此前已登记）。
bool RegisterCjsSibling(JSContext* ctx, const std::string& full, const std::string& source,
                        std::string* error) {
  if (HasRegisteredModule(ctx, full)) return true;
  JSValue global = JS_GetGlobalObject(ctx);
  JSValue register_fn = JS_GetPropertyStr(ctx, global, "__dshRegister");
  JS_FreeValue(ctx, global);
  if (!JS_IsFunction(ctx, register_fn)) {
    JS_FreeValue(ctx, register_fn);
    *error = "当前 context 没有 __dshRegister（shim 未装载），无法登记 CommonJS 兄弟文件";
    return false;
  }
  JS_FreeValue(ctx, register_fn);
  const std::string wrapped = BuildCjsWrapper(full, source);
  // 用 GLOBAL eval：这里执行的是包装脚本（登记 factory），不是模块本身；原文件
  // 的正文只有在别人 require 它时才跑。
  JSValue ret =
      JS_Eval(ctx, wrapped.c_str(), wrapped.size(), full.c_str(), JS_EVAL_TYPE_GLOBAL);
  if (JS_IsException(ret)) {
    *error = DescribeException(ctx);  // 会清掉 ctx 上的异常
    return false;
  }
  JS_FreeValue(ctx, ret);
  return true;
}

/// 造 CommonJS 兄弟文件的模块定义：登记 -> 取 exports -> 按导出名造 C 模块。
///
/// 模块名必须是**原始的**归一化名（"plugin:<id>/<rel>"），不能换成注册表键——
/// QuickJS 用它从 loaded_modules 里查重，也是错误文本里的模块名。
JSModuleDef* NewCjsSiblingModule(JSContext* ctx, const std::string& full,
                                 const std::string& source, std::string* error) {
  if (!RegisterCjsSibling(ctx, full, source, error)) return nullptr;
  std::string require_error;
  JSValue exports = RequireShim(ctx, full, &require_error);
  if (JS_IsException(exports)) {
    *error = require_error;
    return nullptr;
  }
  return NewModuleFromExports(ctx, full, exports);
}

/// 读一份 CommonJS 兄弟文件的源码（ModuleLoader 与 require 桥共用）。
/// @param error 失败时写可读原因。
bool ReadSiblingSource(PluginHost* host, const std::string& id, const std::string& rel,
                       std::string* source, std::string* error) {
  const std::string path = host == nullptr ? rel : host->PluginDirPath(id) + "/" + rel;
  const Status read = internal::ReadFile(path, source);
  if (!read.ok()) {
    *error = "插件目录里读不到 " + path + "（" + read.message() + "）";
    return false;
  }
  return true;
}

/// global.__dshRequireCjs(key)：CommonJS 里相对路径 require 的落点（按需登记）。
///
/// 为什么需要它：`require('./win-throttle.cjs')` 发生时宿主**不在** ModuleLoader
/// 里（是 factory 自己在跑），没法回调 C++ 的 loader。这里补一个 C 函数，把
/// "读文件 -> 登记 -> 取 exports" 三步做成可直接调用的入口，链式 CJS 依赖
/// （bridge-server.cjs -> win-throttle.cjs）才能走通。
JSValue CjsRequireBridge(JSContext* ctx, JSValueConst /*this_val*/, int argc,
                         JSValueConst* argv) {
  PluginHost* host = static_cast<PluginHost*>(JS_GetContextOpaque(ctx));
  if (argc < 1 || !JS_IsString(argv[0])) {
    return JS_ThrowTypeError(ctx, "__dshRequireCjs(key): 需要一个字符串模块名");
  }
  const char* raw = JS_ToCString(ctx, argv[0]);
  if (raw == nullptr) return jsapi::Exception();
  const std::string key(raw);
  JS_FreeCString(ctx, raw);
  // 先看注册表：已经登记过（shim 或别的 .cjs）就直接取 exports。
  std::string error;
  JSValue exports = RequireShim(ctx, key, &error);
  if (!JS_IsException(exports)) return exports;
  // 注册表里没有：按 key 拆出 (id, rel)，读文件、登记、再取。
  std::string id;
  std::string rel;
  if (!SplitPluginModuleName(key, &id, &rel)) {
    return JS_ThrowReferenceError(ctx, "require('%s') 失败：%s", key.c_str(),
                                  error.c_str());
  }
  if (!IsSafeModuleRelPath(rel)) {
    return JS_ThrowReferenceError(ctx, "require('%s') 失败：路径不安全（绝对路径或 .. 段）",
                                  key.c_str());
  }
  std::string source;
  std::string read_error;
  if (!ReadSiblingSource(host, id, rel, &source, &read_error)) {
    return JS_ThrowReferenceError(ctx, "require('%s') 失败：%s", key.c_str(),
                                  read_error.c_str());
  }
  // require() 只能加载 CommonJS：相对路径的 ESM 兄弟文件在 Node 里会报
  // ERR_REQUIRE_ESM，这里给同一语义的可读错误，而不是把 ESM 当函数体硬塞。
  if (ClassifySibling(rel, source) != SiblingKind::kCjs) {
    return JS_ThrowReferenceError(
        ctx,
        "require('%s') 失败：'%s' 是 ES 模块，CommonJS 里不能 require 它（请改用 import）",
        key.c_str(), rel.c_str());
  }
  if (!RegisterCjsSibling(ctx, key, source, &error)) {
    return JS_ThrowReferenceError(ctx, "require('%s') 载入失败：%s", key.c_str(),
                                  error.c_str());
  }
  exports = RequireShim(ctx, key, &error);
  if (JS_IsException(exports)) {
    return JS_ThrowReferenceError(ctx, "require('%s') 载入失败：%s", key.c_str(),
                                  error.c_str());
  }
  return exports;
}

/// 把 __dshRequireCjs 装进一个 context（只对装了 shim 的插件 context 有意义）。
bool InstallCjsRequireBridge(JSContext* ctx) {
  JSValue global = JS_GetGlobalObject(ctx);
  if (JS_IsException(global)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return false;
  }
  const int rc = JS_SetPropertyStr(
      ctx, global, "__dshRequireCjs",
      JS_NewCFunction(ctx, &CjsRequireBridge, "__dshRequireCjs", 1));
  JS_FreeValue(ctx, global);
  return rc >= 0;
}
/// 模块加载器：归一化名 -> 模块定义。
JSModuleDef* ModuleLoader(JSContext* ctx, const char* module_name, void* opaque) {
  PluginHost* host = static_cast<PluginHost*>(opaque);
  const std::string full = module_name == nullptr ? std::string() : std::string(module_name);
  std::string id;
  std::string rel;
  if (SplitPluginModuleName(full, &id, &rel)) {
    // (a) 插件目录里的兄弟文件。
    if (!IsSafeModuleRelPath(rel)) {
      JS_ThrowReferenceError(ctx, "import '%s' 解析失败：路径不安全（绝对路径或 .. 段）",
                             full.c_str());
      return nullptr;
    }
    std::string source;
    std::string read_error;
    if (!ReadSiblingSource(host, id, rel, &source, &read_error)) {
      JS_ThrowReferenceError(ctx, "import '%s' 解析失败：%s", full.c_str(),
                             read_error.c_str());
      return nullptr;
    }
    const SiblingKind kind = ClassifySibling(rel, source);
    // CommonJS 兄弟文件：编译期只能给占位模块（见本文件上面「编译期 / 载入期的
    // 区分」），载入期才真登记 + 造 C 模块。
    //
    // 为什么编译期不能用占位以外的东西：COMPILE_ONLY 阶段的临时 context 没装
    // shim，在这里执行插件代码会把 require('node:fs') 直接炸出来，编译就失败，
    // 而真正能跑的插件反而装不上。导出名的绑定发生在 JS_ResolveModule
    // （= Load 阶段），所以占位模块足够让编译过去。
    if (kind == SiblingKind::kCjs) {
      if (!HasShimRegistry(ctx)) return NewPlaceholderModule(ctx, full);
      std::string cjs_error;
      JSModuleDef* cjs = NewCjsSiblingModule(ctx, full, source, &cjs_error);
      if (cjs == nullptr) {
        JS_ThrowSyntaxError(ctx, "import '%s' 解析失败（CommonJS 兄弟文件载入失败）：%s",
                            full.c_str(), cjs_error.c_str());
        return nullptr;
      }
      return cjs;
    }
    JSValue compiled = JS_Eval(ctx, source.c_str(), source.size(), full.c_str(),
                               JS_EVAL_TYPE_MODULE | JS_EVAL_FLAG_COMPILE_ONLY);
    if (JS_IsException(compiled)) {
      // 兜底：ESM 编译失败、且源码明显是 CommonJS 的写法（有 require( 但既没有
      // module.exports 也没有 ESM 关键字——例如只写 exports.foo = ... 但被上面
      // 的启发式判成 ESM 的极端形态）时，再按 CommonJS 试一次。
      //
      // 为什么要这层兜底而不是只靠启发式：npm 包形态千奇百怪（有的用
      // Object.defineProperty(exports, ...)），启发式宁可保守，真正的语法判定
      // 交给 QuickJS 编两遍。注意这里必须先**取走并保管 ESM 的错误文本**，
      // DescribeException 会清掉 ctx 上的异常状态。
      const std::string esm_error = DescribeException(ctx);
      const bool has_esm_syntax = SourceHasEsmSyntax(source);
      const bool mentions_require = source.find("require(") != std::string::npos;
      if (has_esm_syntax || !mentions_require || !HasShimRegistry(ctx)) {
        JS_ThrowSyntaxError(ctx, "import '%s' 解析失败：%s", full.c_str(),
                            esm_error.c_str());
        return nullptr;
      }
      std::string cjs_error;
      JSModuleDef* cjs = NewCjsSiblingModule(ctx, full, source, &cjs_error);
      if (cjs == nullptr) {
        JS_ThrowSyntaxError(
            ctx,
            "import '%s' 解析失败（ESM 编译与 CommonJS 兜底都失败）：ESM: %s；CommonJS: %s",
            full.c_str(), esm_error.c_str(), cjs_error.c_str());
        return nullptr;
      }
      return cjs;
    }
    if (!jsapi::IsModule(compiled)) {
      const std::string got = TypeName(ctx, compiled);
      JS_FreeValue(ctx, compiled);
      JS_ThrowSyntaxError(ctx, "import '%s' 解析失败：编译产物不是模块（%s）", full.c_str(),
                          got.c_str());
      return nullptr;
    }
    JSModuleDef* mod = static_cast<JSModuleDef*>(JS_VALUE_GET_PTR(compiled));
    // 只留 ctx->loaded_modules 那一份引用；rme->module 按弱引用语义指向它。
    JS_FreeValue(ctx, compiled);
    return mod;
  }
  // (b)/(c) 裸模块名：编译期（无 shim）用占位模块，插件 context 造真 C 模块。
  if (!HasShimRegistry(ctx)) return NewPlaceholderModule(ctx, full);
  return NewShimModule(ctx, full);
}

/// 跑完 QuickJS 的待处理 job（微任务）。
///
/// 为什么需要：React shim 的 setState 用 Promise 微任务批量 flush（见
/// src/pluginhost/shims/reconciler.js 的 scheduleFlush）。QuickJS 不会自己跑微
/// 任务——JS_Call 返回后队列里的 job 还挂着，必须由宿主显式 drain，否则界面上
/// 就是"点了按钮没反应"。这里在每次跨边界调用后跑一遍，语义等价于浏览器在
/// 一轮任务结束时清空微任务队列。
///
/// 上限 10000 轮：插件写出自我调度的死循环时宁可放弃 drain 也不要挂死宿主。
void DrainJobs(JSContext* ctx) {
  if (ctx == nullptr) return;
  for (int i = 0; i < 10000; ++i) {
    JSContext* job_ctx = nullptr;
    const int state = JS_ExecutePendingJob(JS_GetRuntime(ctx), &job_ctx);
    if (state <= 0) return;  // 0 = 队列空，<0 = 某个 job 抛异常（异常已记录在 ctx 上）
  }
}

/// 未处理的 Promise 拒绝：只记日志，不打断宿主（插件 bug 不该拖垮内核）。
void OnUnhandledRejection(JSContext* ctx, JSValueConst /*promise*/, JSValueConst reason,
                          JS_BOOL is_handled, void* /*opaque*/) {
  if (is_handled) return;
  PluginHost* host = static_cast<PluginHost*>(JS_GetContextOpaque(ctx));
  if (host == nullptr) return;
  host->Log("[pluginhost] unhandled promise rejection: " + DescribeExceptionValue(ctx, reason));
}

/// 建 runtime 并设好边界（内存/栈/模块加载器/Promise 拒绝回调）。
JSRuntime* NewRuntimeWithLimits(void* opaque) {
  JSRuntime* rt = JS_NewRuntime();
  if (rt == nullptr) return nullptr;
  // 内存与栈上限给出确定边界：插件写死循环/递归时炸在宿主里，而不是拖死进程。
  JS_SetMemoryLimit(rt, 48u * 1024u * 1024u);
  JS_SetMaxStackSize(rt, 512u * 1024u);
  // 模块加载器：归一化负责把 import 写法变成稳定键（相对路径按 base_name 折叠），
  // loader 负责把键解析成模块定义（插件兄弟文件 / shim C 模块 / 可读错误）。
  // 两个回调都挂在这个 runtime 上，编译 context 与插件 context 共用同一对函数。
  JS_SetModuleLoaderFunc(rt, &ModuleNormalize, &ModuleLoader, opaque);
  JS_SetHostPromiseRejectionTracker(rt, &OnUnhandledRejection, opaque);
  return rt;
}

}  // namespace

PluginHost::PluginHost(Options options) : options_(std::move(options)) {}

PluginHost::~PluginHost() {
  // 顺序：先按 id 卸载（它会在各自 context 里逐个释放 JSValue），再销毁服务
  // context，最后释放 runtime。先销毁 context 再释放 JSValue 会拿不到 ctx。
  std::vector<std::string> ids;
  ids.reserve(plugin_contexts_.size());
  for (const auto& entry : plugin_contexts_) ids.push_back(entry.first);
  for (const std::string& id : ids) Unload(id);

  // 兜底：万一还有残留注册项（例如 context 建失败路径漏撤），在这里清掉。
  endpoints_.clear();
  settings_.clear();
  plugin_tools_.clear();
  owned_endpoints_.clear();
  owned_settings_.clear();
  owned_tools_.clear();
  owned_events_.clear();
  loaded_.clear();
  plugin_ctx_objects_.clear();
  context_plugin_.clear();

  if (context_ != nullptr) {
    JS_FreeContext(context_);
    context_ = nullptr;
  }
  if (runtime_ != nullptr) {
    JS_FreeRuntime(runtime_);
    runtime_ = nullptr;
  }
}

void PluginHost::Log(const std::string& message) const {
  // 先留底再走 options_.log：即使装配层给的回调把日志丢掉了（Android 上
  // stderr 就是 /dev/null），诊断 RPC 仍然能读到这条日志。
  {
    std::lock_guard<std::mutex> lock(log_mu_);
    recent_logs_.push_back(message);
    while (recent_logs_.size() > kMaxRecentLogs) recent_logs_.pop_front();
  }
  if (options_.log) options_.log(message);
}

std::vector<std::string> PluginHost::RecentLogs(std::size_t max) const {
  std::lock_guard<std::mutex> lock(log_mu_);
  const std::size_t keep = (max == 0 || max > recent_logs_.size()) ? recent_logs_.size() : max;
  return std::vector<std::string>(recent_logs_.end() - static_cast<std::ptrdiff_t>(keep),
                                  recent_logs_.end());
}

// ---------------------------------------------------------------------------
// 插件工具（ctx.tools 的宿主侧实现）
// ---------------------------------------------------------------------------

namespace {

/// 取对象的字符串属性；不存在/类型不符/抛错都返回空串（诊断字段用）。
std::string PropText(JSContext* ctx, JSValueConst obj, const char* key) {
  JSValue value = JS_GetPropertyStr(ctx, obj, key);
  if (JS_IsException(value)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return std::string();
  }
  if (!JS_IsString(value)) {
    JS_FreeValue(ctx, value);
    return std::string();
  }
  const char* text = JS_ToCString(ctx, value);
  JS_FreeValue(ctx, value);
  if (text == nullptr) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return std::string();
  }
  std::string out(text);
  JS_FreeCString(ctx, text);
  return out;
}

/// 取对象属性的 JSON 文本；缺失/不可序列化返回 fallback。
///
/// parameters 是 JSON Schema 对象，要**原样**交给模型（不能重新解释再拼），
/// 所以这里走 JSON.stringify 而不是自己遍历属性。
std::string PropJson(JSContext* ctx, JSValueConst obj, const char* key,
                     const std::string& fallback) {
  JSValue value = JS_GetPropertyStr(ctx, obj, key);
  if (JS_IsException(value)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return fallback;
  }
  JSValue json = JS_JSONStringify(ctx, value, jsapi::Undefined(), jsapi::Undefined());
  JS_FreeValue(ctx, value);
  if (JS_IsException(json)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return fallback;
  }
  if (!JS_IsString(json)) {
    JS_FreeValue(ctx, json);
    return fallback;
  }
  const char* text = JS_ToCString(ctx, json);
  JS_FreeValue(ctx, json);
  if (text == nullptr) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return fallback;
  }
  std::string out(text);
  JS_FreeCString(ctx, text);
  return out;
}

/// 取对象的数值属性并转成十进制文本；缺失/类型不符返回 fallback。
///
/// 返回**文本**而不是 int：调用方要把它原样拼进一段 JSON（webServer 的响应描述），
/// 在那里再 parse 一遍是白费；而且插件可能给 200.0 这种值，走 JS_ToFloat64 后
/// 统一成整型文本反而更稳。
std::string PropNumberText(JSContext* ctx, JSValueConst obj, const char* key,
                           const std::string& fallback) {
  JSValue value = JS_GetPropertyStr(ctx, obj, key);
  if (JS_IsException(value)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return fallback;
  }
  if (!JS_IsNumber(value)) {
    JS_FreeValue(ctx, value);
    return fallback;
  }
  double number = 0;
  if (JS_ToFloat64(ctx, &number, value) < 0) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    JS_FreeValue(ctx, value);
    return fallback;
  }
  JS_FreeValue(ctx, value);
  if (number < 100 || number > 599) return fallback;  // 合法 HTTP 状态码区间
  return std::to_string(static_cast<int>(number));
}

/// 取对象的布尔属性；缺失/类型不符返回 false。
bool PropBool(JSContext* ctx, JSValueConst obj, const char* key) {
  JSValue value = JS_GetPropertyStr(ctx, obj, key);
  if (JS_IsException(value)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return false;
  }
  const int flag = JS_ToBool(ctx, value);
  JS_FreeValue(ctx, value);
  return flag > 0;
}

/// 把一段 UTF-8 文本转成 JSON 字符串字面量（含两端引号）。
///
/// 为什么不直接用 Json(...).dump()：这里只处理「一个字符串」这一种形态，
/// 而且调用点就在 JSON 拼装里，多包一层 Json 对象没有收益。
std::string JsonQuote(const std::string& text) {
  std::string out;
  out.reserve(text.size() + 2);
  out.push_back('"');
  for (unsigned char c : text) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (c < 0x20) {
          static const char* kHex = "0123456789abcdef";
          out += "\\u00";
          out.push_back(kHex[(c >> 4) & 0x0f]);
          out.push_back(kHex[c & 0x0f]);
        } else {
          out.push_back(static_cast<char>(c));
        }
    }
  }
  out.push_back('"');
  return out;
}

/// 时钟：drain 的墙钟上限用 steady_clock（系统时间被改也不影响）。
std::int64_t SteadyNowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

/// 一次插件工具调用最多 drain 多少轮微任务（与 DrainJobs 的 10000 同量级）。
constexpr int kMaxToolDrainRounds = 20000;

/// 一次插件工具调用的墙钟上限（毫秒）。
constexpr std::int64_t kPluginToolTimeoutMs = 120000;

/// 把 Promise 推进到 settled（或超时/轮次上限/抛异常）。
/// @returns 0 = settled；1 = 超过墙钟上限；2 = 轮次上限；3 = drain 里抛了异常。
int DrivePromise(JSContext* ctx, JSValueConst promise) {
  const std::int64_t deadline = SteadyNowMs() + kPluginToolTimeoutMs;
  for (int round = 0; round < kMaxToolDrainRounds; ++round) {
    const int state = jsapi::PromiseState(ctx, promise);
    if (state >= 0 && state != JS_PROMISE_PENDING) return 0;
    JSContext* job_ctx = nullptr;
    const int drained = JS_ExecutePendingJob(JS_GetRuntime(ctx), &job_ctx);
    if (drained < 0) return 3;
    if (SteadyNowMs() > deadline) return 1;
  }
  return 2;
}

/// 把 output.render(args, value) 的结果摊平成给模型看的纯文本。
///
/// 契约（原版 ToolOutputDefinition.render）：返回 ContentBlock[]，其中
/// {type:'text', text} 是模型侧可见的部分。这里只取 text 块；非 text 块
/// （图片等）手机内核无法表示，直接跳过而不是假装支持。
std::string RenderToText(JSContext* ctx, JSValueConst definition, JSValueConst args,
                         JSValueConst value, bool* ok) {
  if (ok != nullptr) *ok = false;
  JSValue output = JS_GetPropertyStr(ctx, definition, "output");
  if (JS_IsException(output)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return std::string();
  }
  JSValue render = JS_IsObject(output) ? JS_GetPropertyStr(ctx, output, "render")
                                       : jsapi::Undefined();
  JS_FreeValue(ctx, output);
  if (JS_IsException(render)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return std::string();
  }
  if (!JS_IsFunction(ctx, render)) {
    JS_FreeValue(ctx, render);
    return std::string();
  }
  JSValue argv[2] = {JS_DupValue(ctx, args), JS_DupValue(ctx, value)};
  JSValue blocks = JS_Call(ctx, render, jsapi::Undefined(), 2, argv);
  JS_FreeValue(ctx, argv[0]);
  JS_FreeValue(ctx, argv[1]);
  JS_FreeValue(ctx, render);
  if (JS_IsException(blocks)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return std::string();
  }
  if (!JS_IsArray(ctx, blocks)) {
    JS_FreeValue(ctx, blocks);
    return std::string();
  }
  std::string text;
  JSValue length_val = JS_GetPropertyStr(ctx, blocks, "length");
  std::int32_t length = 0;
  if (!JS_IsException(length_val)) JS_ToInt32(ctx, &length, length_val);
  JS_FreeValue(ctx, length_val);
  bool any = false;
  for (std::int32_t i = 0; i < length; ++i) {
    JSValue block = JS_GetPropertyUint32(ctx, blocks, static_cast<uint32_t>(i));
    if (JS_IsException(block)) {
      JS_FreeValue(ctx, JS_GetException(ctx));
      break;
    }
    if (!JS_IsObject(block)) {
      JS_FreeValue(ctx, block);
      continue;
    }
    const std::string type = PropText(ctx, block, "type");
    if (type == "text") {
      const std::string one = PropText(ctx, block, "text");
      if (any && !text.empty() && text.back() != '\n') text.push_back('\n');
      text += one;
      any = true;
    }
    JS_FreeValue(ctx, block);
  }
  JS_FreeValue(ctx, blocks);
  if (ok != nullptr) *ok = any;
  return text;
}

/// 值 -> 纯文本（render 缺失/失败时的兜底）：字符串原样，其余 JSON。
std::string ValueToText(JSContext* ctx, JSValueConst value) {
  if (JS_IsString(value)) {
    const char* text = JS_ToCString(ctx, value);
    if (text == nullptr) {
      JS_FreeValue(ctx, JS_GetException(ctx));
      return std::string();
    }
    std::string out(text);
    JS_FreeCString(ctx, text);
    return out;
  }
  JSValue json = JS_JSONStringify(ctx, value, jsapi::Undefined(), jsapi::Undefined());
  if (JS_IsException(json)) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return std::string();
  }
  const char* text = JS_ToCString(ctx, json);
  JS_FreeValue(ctx, json);
  if (text == nullptr) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return std::string();
  }
  std::string out(text);
  JS_FreeCString(ctx, text);
  return out;
}

}  // namespace

bool InPluginJsCall() noexcept { return g_plugin_js_depth > 0; }

// ---------------------------------------------------------------------------
// llm/stream 中间件链（真流式）的宿主侧
// ---------------------------------------------------------------------------
//
// 分工（与 ctx-compat.js 那段注释互为表里）：
//   * JS 侧只持有「源队列 + wantInput 标志」的源流，以及折叠好的 iterator；
//   * 宿主侧（这里）负责驱动：每个 provider delta 交一个 StreamChunk 进去，
//     再 pull 一次 iterator.next()，拿到值就还给内核发帧，拿不到且 wantInput
//     置真就是「等下一个 chunk」（正常态）。
//
// 为什么不用 DrivePromise：它会把一个 pending promise 死等到 settle，而这里的
// promise 本来就应该在「等下一个 token」时保持 pending —— 死等等于把流式变成
// 攒批。所以这里用有界 drain：每轮跑一遍微任务，再看 settle / wantInput。

namespace {

/// Pull 一次最多跑多少轮微任务（与 DrainJobs 的上限同量级）。
constexpr int kMaxLlmPullRounds = 5000;

/// 单次 Pull 的墙钟上限。只覆盖「把微任务跑干净」这段：真正的模型耗时不在
/// 这里计时（每来一个 provider delta 才 Pull 一次）。
constexpr std::int64_t kLlmPullTimeoutMs = 120000;

/// 一次 Open 最多折叠多少层 handler（防止病态注册表把栈跑穿）。
constexpr std::size_t kMaxLlmHandlers = 64;

}  // namespace

Status PluginHost::EnsureLlmContext() {
  const Status rt = EnsureRuntime();
  if (!rt.ok()) return rt;
  if (llm_ctx_ready_ && context_ != nullptr) return Status();
  if (context_ == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "service context missing");
  }
  // **必须先刷新栈顶再装 shim**：JSRuntime 由后台载入线程创建，它记下的栈上界
  // 与模型线程的栈地址毫无关系；不刷新时第一次 JS 调用就报
  // "loader.js: stack overflow"（实测在 Android x86_64 模拟器上稳定复现，
  // 见 PrepareContext 里同一段说明）。model 线程是 detached 的，这条尤其致命。
  JS_UpdateStackTop(runtime_);
  // 服务 context 也要装同一套 shim：__dshLlmOpen 系列定义在 ctx-compat.js。
  // InstallShims 重复求值是幂等的（后一次覆盖前一次全局绑定）。
  const shims::InstallResult shims_result = shims::InstallShims(context_);
  if (!shims_result.ok) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "install shims on service context failed: " + shims_result.error);
  }
  llm_ctx_ready_ = true;
  return Status();
}

JSValue PluginHost::LlmBridgeFunction(JSContext* ctx, const char* name) {
  JSValue global = JS_GetGlobalObject(ctx);
  JSValue fn = JS_GetPropertyStr(ctx, global, name);
  JS_FreeValue(ctx, global);
  if (JS_IsException(fn)) {
    JS_FreeValue(ctx, JS_GetException(ctx));  // 吃掉异常，不污染 context
    return jsapi::Undefined();
  }
  if (!JS_IsFunction(ctx, fn)) {
    JS_FreeValue(ctx, fn);
    return jsapi::Undefined();
  }
  return fn;
}

bool PluginHost::HasLlmStreamHandlers() const {
  for (const auto& entry : owned_events_) {
    for (const EventHandler& handler : entry.second) {
      if (handler.name != "llm/stream") continue;
      if (handler.context == nullptr) continue;
      if (JS_IsFunction(handler.context, handler.handler)) return true;
    }
  }
  return false;
}

bool PluginHost::LlmChainAlive(const std::string& handle) const {
  const auto it = llm_chain_plugins_.find(handle);
  if (it == llm_chain_plugins_.end()) return false;
  for (const std::string& id : it->second) {
    if (PluginContext(id) == nullptr) return false;
  }
  return true;
}

Status PluginHost::OpenLlmStream(const std::string& session_id,
                                 const std::string& provider, const std::string& model,
                                 const std::string& messages_json, std::string* handle_out,
                                 std::string* messages_json_out) {
  if (handle_out == nullptr || messages_json_out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "OpenLlmStream: null output");
  }
  const Status rt = EnsureLlmContext();
  if (!rt.ok()) return rt;
  JSContext* ctx = context_;
  if (ctx == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "OpenLlmStream: no service context");
  }
  JS_UpdateStackTop(runtime_);

  // 收集 handler。顺序是「插件 id 字典序 -> 该插件内的注册序」：owned_events_ 是
  // map<插件 id, vector>，这正好给出稳定顺序（桌面 cordis 缺省也是注册序）。
  std::vector<JSValue> handlers;
  std::vector<std::string> owners;
  for (const auto& entry : owned_events_) {
    for (const EventHandler& handler : entry.second) {
      if (handler.name != "llm/stream") continue;
      if (handler.context == nullptr) continue;
      if (!JS_IsFunction(handler.context, handler.handler)) continue;
      if (handlers.size() >= kMaxLlmHandlers) continue;
      handlers.push_back(JS_DupValue(ctx, handler.handler));
      owners.push_back(entry.first);
    }
  }
  if (handlers.empty()) {
    return Status::Error(ErrorCode::kUnsupported, "no llm/stream handlers");
  }

  JSValue args = JS_NewArray(ctx);
  for (std::size_t i = 0; i < handlers.size(); ++i) {
    JS_SetPropertyUint32(ctx, args, static_cast<std::uint32_t>(i), handlers[i]);
  }
  handlers.clear();  // 数组已接管这些引用

  JSValue open_fn = LlmBridgeFunction(ctx, "__dshLlmOpen");
  if (!JS_IsFunction(ctx, open_fn)) {
    JS_FreeValue(ctx, args);
    return Status::Error(ErrorCode::kUnsupported,
                         "llm/stream: shim lacks __dshLlmOpen (ctx-compat.js 版本过旧)");
  }

  const std::string options_json =
      "{\"sessionId\":" + JsonQuote(session_id) + ",\"provider\":" +
      JsonQuote(provider) + ",\"model\":" + JsonQuote(model) + ",\"messages\":" +
      (messages_json.empty() ? std::string("[]") : messages_json) + "}";

  JSValue argv[2] = {JS_NewString(ctx, options_json.c_str()), args};
  JSValue ret = JS_Call(ctx, open_fn, jsapi::Undefined(), 2, argv);
  JS_FreeValue(ctx, argv[0]);
  JS_FreeValue(ctx, args);
  JS_FreeValue(ctx, open_fn);
  DrainJobs(ctx);
  if (JS_IsException(ret)) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "llm/stream open threw: " + DescribeException(ctx));
  }
  const char* text = JS_ToCString(ctx, ret);
  JS_FreeValue(ctx, ret);
  if (text == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "llm/stream open result unreadable: " + DescribeException(ctx));
  }
  const std::string payload(text);
  JS_FreeCString(ctx, text);

  Json parsed;
  if (!Json::Parse(payload, &parsed).ok() || !parsed.is_object()) {
    return Status::Error(ErrorCode::kGatewayInternal, "llm/stream open returned bad JSON");
  }
  if (!parsed.get_bool("ok", false)) {
    // 失败要留进宿主日志（RecentLogs）：探针/用户排障都靠它，且明确「本轮回退」。
    const std::string why = parsed.get_string("error");
    Log("[pluginhost] llm/stream handler failed (fall back to the plain path): " + why);
    return Status::Error(ErrorCode::kGatewayInternal, "llm/stream handler failed: " + why);
  }
  const std::string handle = parsed.get_string("handleId");
  if (handle.empty()) {
    return Status::Error(ErrorCode::kGatewayInternal, "llm/stream open: empty handleId");
  }
  const Json* mutated = parsed.find("messages");
  *messages_json_out = (mutated == nullptr) ? std::string("[]") : mutated->dump();
  *handle_out = handle;
  llm_chain_plugins_[handle] = owners;
  Log("[pluginhost] llm/stream chain opened: " + handle + " (" +
      std::to_string(owners.size()) + " handler)");
  return Status();
}

Status PluginHost::PushLlmChunk(const std::string& handle, const std::string& chunk_json) {
  if (!LlmChainAlive(handle)) {
    return Status::Error(ErrorCode::kNotFound, "llm/stream chain is gone");
  }
  JSContext* ctx = context_;
  if (ctx == nullptr) return Status::Error(ErrorCode::kGatewayInternal, "no service context");
  JS_UpdateStackTop(runtime_);
  JSValue push_fn = LlmBridgeFunction(ctx, "__dshLlmPush");
  if (!JS_IsFunction(ctx, push_fn)) {
    return Status::Error(ErrorCode::kUnsupported, "llm/stream: shim lacks __dshLlmPush");
  }
  JSValue argv[2] = {JS_NewString(ctx, handle.c_str()), JS_NewString(ctx, chunk_json.c_str())};
  JSValue ret = JS_Call(ctx, push_fn, jsapi::Undefined(), 2, argv);
  JS_FreeValue(ctx, argv[0]);
  JS_FreeValue(ctx, argv[1]);
  JS_FreeValue(ctx, push_fn);
  if (JS_IsException(ret)) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "llm/stream push threw: " + DescribeException(ctx));
  }
  const int ok = JS_ToBool(ctx, ret);
  JS_FreeValue(ctx, ret);
  if (ok <= 0) return Status::Error(ErrorCode::kNotFound, "llm/stream push: handle unknown");
  return Status();
}

Status PluginHost::CloseLlmStream(const std::string& handle) {
  if (llm_chain_plugins_.find(handle) == llm_chain_plugins_.end()) {
    return Status::Error(ErrorCode::kNotFound, "llm/stream chain is gone");
  }
  JSContext* ctx = context_;
  if (ctx == nullptr) return Status::Error(ErrorCode::kGatewayInternal, "no service context");
  JS_UpdateStackTop(runtime_);
  JSValue close_fn = LlmBridgeFunction(ctx, "__dshLlmClose");
  if (!JS_IsFunction(ctx, close_fn)) {
    return Status::Error(ErrorCode::kUnsupported, "llm/stream: shim lacks __dshLlmClose");
  }
  JSValue argv[1] = {JS_NewString(ctx, handle.c_str())};
  JSValue ret = JS_Call(ctx, close_fn, jsapi::Undefined(), 1, argv);
  JS_FreeValue(ctx, argv[0]);
  JS_FreeValue(ctx, close_fn);
  const bool threw = JS_IsException(ret);
  JS_FreeValue(ctx, ret);
  if (threw) {
    JS_FreeValue(ctx, JS_GetException(ctx));
    return Status::Error(ErrorCode::kGatewayInternal, "llm/stream close threw");
  }
  return Status();
}

void PluginHost::DropLlmStream(const std::string& handle) {
  if (llm_chain_plugins_.find(handle) == llm_chain_plugins_.end()) return;
  JSContext* ctx = context_;
  const auto pending = llm_pull_pending_.find(handle);
  if (pending != llm_pull_pending_.end()) {
    if (ctx != nullptr && !JS_IsUndefined(pending->second)) {
      JS_FreeValue(ctx, pending->second);
    }
    llm_pull_pending_.erase(pending);
  }
  if (ctx != nullptr) {
    JSValue drop_fn = LlmBridgeFunction(ctx, "__dshLlmDrop");
    if (JS_IsFunction(ctx, drop_fn)) {
      JSValue argv[1] = {JS_NewString(ctx, handle.c_str())};
      JSValue ret = JS_Call(ctx, drop_fn, jsapi::Undefined(), 1, argv);
      JS_FreeValue(ctx, argv[0]);
      if (JS_IsException(ret)) {
        JS_FreeValue(ctx, JS_GetException(ctx));
      }
      JS_FreeValue(ctx, ret);
    }
    JS_FreeValue(ctx, drop_fn);
  }
  llm_chain_plugins_.erase(handle);
}

PluginHost::LlmPullStatus PluginHost::PullLlmChunk(const std::string& handle,
                                                  std::string* chunk_json,
                                                  std::string* error_out) {
  JSContext* ctx = context_;
  if (ctx == nullptr) {
    if (error_out != nullptr) *error_out = "no service context";
    return LlmPullStatus::kError;
  }
  JS_UpdateStackTop(runtime_);

  // 取（或复用）这次 iterator.next() 的 Promise。复用是关键：wantInput 为真
  // 时上一次 Pull 的 Promise 还 pending，再发一次 next() 会有两个并发迭代器。
  JSValue promise = jsapi::Undefined();
  const auto pend = llm_pull_pending_.find(handle);
  if (pend != llm_pull_pending_.end()) {
    promise = pend->second;
  } else {
    JSValue pull_fn = LlmBridgeFunction(ctx, "__dshLlmPull");
    if (!JS_IsFunction(ctx, pull_fn)) {
      if (error_out != nullptr) *error_out = "shim lacks __dshLlmPull";
      return LlmPullStatus::kError;
    }
    JSValue argv[1] = {JS_NewString(ctx, handle.c_str())};
    promise = JS_Call(ctx, pull_fn, jsapi::Undefined(), 1, argv);
    JS_FreeValue(ctx, argv[0]);
    JS_FreeValue(ctx, pull_fn);
    if (JS_IsException(promise)) {
      JS_FreeValue(ctx, JS_GetException(ctx));
      if (error_out != nullptr) *error_out = "iterator.next() threw synchronously";
      return LlmPullStatus::kError;
    }
    if (!jsapi::IsPromise(ctx, promise)) {
      // null / undefined = 状态表里没有这条链（关闭后已被丢弃）。
      JS_FreeValue(ctx, promise);
      return LlmPullStatus::kDone;
    }
    llm_pull_pending_[handle] = promise;
  }

  const std::int64_t deadline = SteadyNowMs() + kLlmPullTimeoutMs;
  // 连续多少轮「微任务队列空 + 没在等输入」才判死：刚建好的 async generator
  // 体还没跑，第一轮 drained 可能是 0，给它几轮缓冲再下结论。
  int idle_rounds = 0;
  for (int round = 0; round < kMaxLlmPullRounds; ++round) {
    // 先跑微任务再判状态：源流被唤醒后是靠微任务链才走到 yield 的。
    JSContext* job_ctx = nullptr;
    const int drained = JS_ExecutePendingJob(JS_GetRuntime(ctx), &job_ctx);
    if (drained < 0) {
      if (error_out != nullptr) *error_out = "a pending microtask threw";
      JS_FreeValue(ctx, promise);
      llm_pull_pending_.erase(handle);
      return LlmPullStatus::kError;
    }

    const int state = jsapi::PromiseState(ctx, promise);
    if (state == JS_PROMISE_REJECTED) {
      JSValue reason = JS_PromiseResult(ctx, promise);
      if (error_out != nullptr) {
        *error_out = "iterator.next() rejected: " + DescribeExceptionValue(ctx, reason);
      }
      JS_FreeValue(ctx, reason);
      JS_FreeValue(ctx, promise);
      llm_pull_pending_.erase(handle);
      return LlmPullStatus::kError;
    }
    if (state == JS_PROMISE_FULFILLED) {
      // {value, done}：done 为真即源流正常结束（含插件 flush 完的尾巴）。
      JSValue result = JS_PromiseResult(ctx, promise);
      JS_FreeValue(ctx, promise);
      llm_pull_pending_.erase(handle);
      if (!JS_IsObject(result)) {
        JS_FreeValue(ctx, result);
        if (error_out != nullptr) *error_out = "iterator.next() returned a non-object";
        return LlmPullStatus::kError;
      }
      JSValue done_val = JS_GetPropertyStr(ctx, result, "done");
      const int done = JS_IsException(done_val) ? 1 : JS_ToBool(ctx, done_val);
      if (JS_IsException(done_val)) {
        JS_FreeValue(ctx, JS_GetException(ctx));
      }
      JS_FreeValue(ctx, done_val);
      if (done > 0) {
        JS_FreeValue(ctx, result);
        return LlmPullStatus::kDone;
      }
      JSValue value = JS_GetPropertyStr(ctx, result, "value");
      JS_FreeValue(ctx, result);
      if (JS_IsException(value)) {
        JS_FreeValue(ctx, JS_GetException(ctx));
        if (error_out != nullptr) *error_out = "iterator value unreadable";
        return LlmPullStatus::kError;
      }
      JSValue json = JS_JSONStringify(ctx, value, jsapi::Undefined(), jsapi::Undefined());
      JS_FreeValue(ctx, value);
      if (JS_IsException(json)) {
        JS_FreeValue(ctx, JS_GetException(ctx));
        if (error_out != nullptr) *error_out = "StreamChunk is not JSON-serializable";
        return LlmPullStatus::kError;
      }
      const char* text = JS_ToCString(ctx, json);
      JS_FreeValue(ctx, json);
      if (text == nullptr) {
        JS_FreeValue(ctx, JS_GetException(ctx));
        if (error_out != nullptr) *error_out = "StreamChunk stringify failed";
        return LlmPullStatus::kError;
      }
      if (chunk_json != nullptr) *chunk_json = text;
      JS_FreeCString(ctx, text);
      return LlmPullStatus::kChunk;
    }

    // 还 pending：wantInput 置真 = 源流正等下一个 chunk，属正常态，不是错误。
    // 这时**保留** promise（下次 Pull 接着驱动同一个），直接告诉调用方「要输入」。
    JSValue want_fn = LlmBridgeFunction(ctx, "__dshLlmWantInput");
    int want = 0;
    if (JS_IsFunction(ctx, want_fn)) {
      JSValue argv[1] = {JS_NewString(ctx, handle.c_str())};
      JSValue ret = JS_Call(ctx, want_fn, jsapi::Undefined(), 1, argv);
      JS_FreeValue(ctx, argv[0]);
      if (JS_IsException(ret)) {
        JS_FreeValue(ctx, JS_GetException(ctx));
      } else {
        want = JS_ToBool(ctx, ret);
        JS_FreeValue(ctx, ret);
      }
    }
    JS_FreeValue(ctx, want_fn);
    if (want > 0) return LlmPullStatus::kNeedInput;

    // 队列已经空了、源流又没在等输入 = 这条链在等一个永远不会来的东西
    // （插件用了 setTimeout 之类）。连续若干轮都这样就直接判错误，不空转。
    idle_rounds = (drained == 0) ? (idle_rounds + 1) : 0;
    if (idle_rounds >= 8) {
      if (error_out != nullptr) {
        *error_out = "iterator.next() stayed pending with an empty job queue "
                     "(the handler awaits something the host cannot drive)";
      }
      JS_FreeValue(ctx, promise);
      llm_pull_pending_.erase(handle);
      return LlmPullStatus::kError;
    }

    if (SteadyNowMs() > deadline) {
      if (error_out != nullptr) *error_out = "llm/stream Pull exceeded the time budget";
      JS_FreeValue(ctx, promise);
      llm_pull_pending_.erase(handle);
      return LlmPullStatus::kError;
    }
  }
  if (error_out != nullptr) *error_out = "llm/stream Pull exceeded the round budget";
  JS_FreeValue(ctx, promise);
  llm_pull_pending_.erase(handle);
  return LlmPullStatus::kError;
}

std::vector<PluginHost::PluginToolInfo> PluginHost::PluginTools() const {
  std::vector<PluginToolInfo> out;
  // 这里要碰 JS（读 definition 的字段）：runtime 没建起来时直接空返回。
  if (runtime_ == nullptr) return out;
  out.reserve(plugin_tools_.size());
  for (const auto& entry : plugin_tools_) {
    PluginToolInfo info;
    info.name = entry.first;
    info.plugin_id = entry.second.plugin_id;
    JSContext* ctx = entry.second.context;
    if (ctx != nullptr) {
      // 刷新本线程栈顶：读取可能来自任意服务线程（见 host.h 的线程约定）。
      JS_UpdateStackTop(JS_GetRuntime(ctx));
      info.description = PropText(ctx, entry.second.definition, "description");
      info.parameters_json = PropJson(ctx, entry.second.definition, "parameters", "{}");
    } else {
      info.parameters_json = "{}";
    }
    out.push_back(std::move(info));
  }
  return out;
}

bool PluginHost::HasPluginTool(std::string_view name) const {
  return plugin_tools_.find(std::string(name)) != plugin_tools_.end();
}

Status PluginHost::InvokePluginTool(std::string_view name, const std::string& args_json,
                                    std::string* result_text, std::string* error_out) {
  PluginJsScope js_scope;
  if (result_text == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "result_text is null");
  }
  const auto it = plugin_tools_.find(std::string(name));
  if (it == plugin_tools_.end()) {
    return Status::Error(ErrorCode::kNotFound,
                         "plugin tool not found: " + std::string(name));
  }
  JSContext* ctx = it->second.context;
  if (ctx == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "plugin tool has no context: " + std::string(name));
  }
  JS_UpdateStackTop(JS_GetRuntime(ctx));

  // 参数：模型给的 JSON 文本 -> JS 值。空串按 {}（原版 execute 的第一个参数
  // 永远是对象；给 undefined 会让 args.prompt 这类读法直接炸）。
  JSValue args = JS_NewObject(ctx);
  if (!args_json.empty()) {
    JSValue parsed = JS_ParseJSON(ctx, args_json.c_str(), args_json.size(), "<tool-args>");
    if (JS_IsException(parsed)) {
      const std::string err = DescribeException(ctx);
      JS_FreeValue(ctx, args);
      if (error_out != nullptr) *error_out = "tool args are not valid JSON: " + err;
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "tool args are not valid JSON: " + err);
    }
    JS_FreeValue(ctx, args);
    args = parsed;
  }

  JSValue execute = JS_GetPropertyStr(ctx, it->second.definition, "execute");
  if (JS_IsException(execute)) {
    const std::string err = DescribeException(ctx);
    JS_FreeValue(ctx, args);
    if (error_out != nullptr) *error_out = err;
    return Status::Error(ErrorCode::kGatewayInternal,
                         "tool execute is unreadable: " + err);
  }
  if (!JS_IsFunction(ctx, execute)) {
    JS_FreeValue(ctx, execute);
    JS_FreeValue(ctx, args);
    if (error_out != nullptr) *error_out = "tool has no execute function";
    return Status::Error(ErrorCode::kGatewayInternal, "tool has no execute function");
  }

  // exec：原版契约里的第二参数（signal / toolCallId 等）。手机宿主没有
  // AbortController，也没有跨调用的取消通道，给一个**稳定形状**的空壳：
  // 插件里 exec && exec.signal 之类的读法全部安全，fetch 拿到 signal=undefined
  // 在浏览器语义里等于「不取消」，正好是这里的真实情况。
  JSValue exec = JS_NewObject(ctx);
  JS_SetPropertyStr(ctx, exec, "toolName", JS_NewString(ctx, it->first.c_str()));
  JS_SetPropertyStr(ctx, exec, "signal", jsapi::Undefined());
  JSValue argv[2] = {args, exec};
  JSValue ret = JS_Call(ctx, execute, it->second.definition, 2, argv);
  JS_FreeValue(ctx, execute);
  JS_FreeValue(ctx, exec);
  // args 必须活到最后：下面 RenderToText 还要把它传给 output.render。
  // （第一版在这里提前 free 了，真机上就是一帧 JS_FreeValue 的双重释放 SIGSEGV，
  //   调用栈落在 RenderToText 的 JS_FreeValue(ctx, argv[0]) 上。）
  if (JS_IsException(ret)) {
    const std::string err = DescribeException(ctx);
    JS_FreeValue(ctx, args);
    if (error_out != nullptr) *error_out = "tool threw: " + err;
    return Status::Error(ErrorCode::kGatewayInternal, "tool threw: " + err);
  }

  // execute 按原版契约是 async（返回 Promise）：先把微任务 drain 到 settled。
  // 这一步是「宿主不支持 async」这条老约束的**唯一**破例点，理由写在 host.h：
  // 不 drain 的话插件工具永远拿不到结果，模型侧看到的就是「工具没返回值」。
  JSValue value = jsapi::Undefined();
  const int promise_state = jsapi::PromiseState(ctx, ret);
  if (promise_state < 0) {
    // 同步返回也接受（插件作者可能写了个非 async 的 execute）。
    value = JS_DupValue(ctx, ret);
    JS_FreeValue(ctx, ret);
  } else {
    const int driven = DrivePromise(ctx, ret);
    if (driven != 0) {
      const int state = jsapi::PromiseState(ctx, ret);
      std::string detail;
      if (state == JS_PROMISE_REJECTED) {
        JSValue reason = JS_PromiseResult(ctx, ret);
        detail = "rejected: " + DescribeExceptionValue(ctx, reason);
        JS_FreeValue(ctx, reason);
      } else if (driven == 3) {
        detail = "a pending microtask threw";
      } else {
        detail = "the returned Promise never settled (async work that needs a real "
                 "event loop is not supported by this host)";
      }
      JS_FreeValue(ctx, ret);
      if (error_out != nullptr) *error_out = "tool did not finish: " + detail;
      return Status::Error(
          driven == 3 ? ErrorCode::kGatewayInternal : ErrorCode::kTransport,
          "tool did not finish: " + detail);
    }
    if (jsapi::PromiseState(ctx, ret) == JS_PROMISE_REJECTED) {
      JSValue reason = JS_PromiseResult(ctx, ret);
      const std::string err = DescribeExceptionValue(ctx, reason);
      JS_FreeValue(ctx, reason);
      JS_FreeValue(ctx, ret);
      if (error_out != nullptr) *error_out = "tool failed: " + err;
      return Status::Error(ErrorCode::kGatewayInternal, "tool failed: " + err);
    }
    value = JS_PromiseResult(ctx, ret);
    JS_FreeValue(ctx, ret);
  }

  // 模型侧文本：优先 output.render(args, value)，缺失/失败退回 value 的 JSON。
  bool rendered = false;
  std::string text = RenderToText(ctx, it->second.definition, argv[0], value, &rendered);
  if (!rendered) text = ValueToText(ctx, value);
  JS_FreeValue(ctx, args);
  JS_FreeValue(ctx, value);
  if (text.empty()) {
    // 空文本会让模型以为工具什么都没做；给一个明确的空结果标记。
    text = "(empty result)";
  }
  *result_text = std::move(text);
  return Status();
}

void PluginHost::Release(JSContext* ctx, JSValue* value) {
  if (value == nullptr) return;
  if (ctx == nullptr) {
    *value = jsapi::Undefined();
    return;
  }
  JS_FreeValue(ctx, *value);
  *value = jsapi::Undefined();
}

std::string PluginHost::DirFor(const std::string& id) const {
  return internal::PluginDir(options_.plugins_dir, id);
}

Status PluginHost::EnsureRuntime() {
  if (runtime_ != nullptr) return Status();
  runtime_ = NewRuntimeWithLimits(this);
  if (runtime_ == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "JS_NewRuntime failed");
  }
  // 服务 context：供同进程其它模块复用，**不**承载插件模块。建好就留着。
  context_ = JS_NewContext(runtime_);
  if (context_ == nullptr) {
    JS_FreeRuntime(runtime_);
    runtime_ = nullptr;
    return Status::Error(ErrorCode::kGatewayInternal, "JS_NewContext failed");
  }
  JS_SetContextOpaque(context_, this);
  return Status();
}

Status PluginHost::PrepareContext(JSContext* ctx, JSValue* out_ctx_obj) {
  if (ctx == nullptr || out_ctx_obj == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "PrepareContext: null argument");
  }
  JS_SetContextOpaque(ctx, this);

  // QuickJS 的栈上界是**创建 runtime 那一刻**记下的栈顶减去 stack_size
  // （quickjs.c:update_stack_limit）。JSRuntime 由后台载入线程创建、而
  // plugin/load、plugin/render 可能来自 HTTP 服务线程，两个线程的栈地址毫无
  // 关系——一旦调用线程的栈地址低于旧 stack_limit，第一次 JS 调用就报
  // "stack overflow"（实测在 Android x86_64 模拟器上稳定复现：插件的
  // InstallReactShims 直接失败，表现为 "loader.js: stack overflow"）。
  // 每次进入一个 context 之前刷新栈顶，语义等价于官方 quickjs-libc 在
  // 每个线程入口调用 JS_UpdateStackTop。
  JS_UpdateStackTop(JS_GetRuntime(ctx));

  // React 运行时 shim：客户端插件 bundle 是 window.__ModuleLoader__.load 的
  // CommonJS 形态，require('react') / require('react/jsx-runtime') 全由它提供。
  // 必须在模块求值前装好（apply() 里就要用到组件工厂）。
  {
    std::string shim_error;
    if (!InstallReactShims(ctx, &shim_error)) {
      return Status::Error(ErrorCode::kGatewayInternal,
                           "install react shims failed: " + shim_error);
    }
  }

  // 数据桥：global.__dshHostBridge（C 函数对象，见 data_bridge.h）。
  // 必须在插件模块求值 / apply 之前装好 —— ctx-compat.js 的 ctx.sessions /
  // ctx.remote 会在 apply 期间就读它。装不上不阻断载入：JS 侧会明确回
  // "host-bridge-unattached"，而不是让插件拿到假数据。
  {
    std::string bridge_error;
    if (!InstallHostBridge(ctx, &bridge_error)) {
      Log("[pluginhost] install __dshHostBridge failed: " + bridge_error);
    }
  }

  // CommonJS 兄弟文件的相对路径 require 落点（global.__dshRequireCjs）。
  // 必须在模块求值之前装好：CommonJS 文件求值时第一句就是 require('./x.cjs')，
  // 而那时宿主不在 ModuleLoader 里，只能靠这个 C 函数把链式依赖读进来。
  // 装不上只记日志：只有 CommonJS 兄弟文件会受影响，ESM 插件照常。
  if (!InstallCjsRequireBridge(ctx)) {
    JS_FreeValue(ctx, JS_GetException(ctx));  // 吃掉可能的异常，不污染装载
    Log("[pluginhost] install __dshRequireCjs failed");
  }

  // 重绘通道的 JS 入口：global.__dshPluginNeedsRender(id, path, sessionId)。
  // 协调器在「非渲染期」的 setState 上调用它（见 shims/reconciler.js），
  // event_bus 按插件合并后推给客户端。装不上只记日志：缺了它表现为
  // 「setState 后要等下一次 plugin/render 才刷新」，而不是插件崩掉。
  if (!InstallNeedsRenderBridge(ctx)) {
    Log("[pluginhost] install __dshPluginNeedsRender failed");
  }

  JSValue obj = internal::NewContextObject(this, ctx);
  if (JS_IsException(obj)) {
    const std::string err = DescribeException(ctx);
    return Status::Error(ErrorCode::kGatewayInternal, "create ctx failed: " + err);
  }
  *out_ctx_obj = obj;
  return Status();
}

// ---------------------------------------------------------------------------
// 编译
// ---------------------------------------------------------------------------

Status PluginHost::Compile(const Manifest& manifest, const std::string& source,
                           bool force) {
  if (options_.plugins_dir.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "plugins_dir is empty");
  }
  if (!internal::IsValidPluginId(manifest.id)) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "invalid plugin id: '" + manifest.id + "'");
  }
  const std::string dir = DirFor(manifest.id);
  const std::string bc_path = dir + "/plugin.bc";
  const std::string src_path = dir + "/source.js";
  const std::string hash = internal::SourceHash(source);

  // 已有产物且 hash 一致 -> 跳过（除非 force）。
  if (!force && hash == manifest.bytecode_hash && internal::FileExists(bc_path)) {
    Log("[pluginhost] compile skipped (hash unchanged): " + manifest.id);
    return Status();
  }

  const Status rt = EnsureRuntime();
  if (!rt.ok()) return rt;

  // 编译用**临时 context**：模块定义会挂在它身上，编完即销毁，不污染运行时。
  JSRuntime* compiled_runtime = runtime_;
  JSContext* cctx = JS_NewContext(compiled_runtime);
  if (cctx == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "JS_NewContext failed (compile)");
  }
  JS_SetContextOpaque(cctx, this);
  // 编译也在插件 context 之外的线程上跑：同上刷新栈顶（见 PrepareContext 说明）。
  JS_UpdateStackTop(compiled_runtime);

  // 文件名（= 模块名）用于错误里的 "at <file>:line:col"；entry 为空时退回 index.js，
  // 否则错误会变成 "at :5:1" 这种定位不到文件的形态。
  const std::string entry = manifest.entry.empty() ? std::string("index.js")
                                                   : manifest.entry;
  // 模块名必须带 "plugin:<id>/" 前缀：相对 import（./tool-def.js）的归一化靠
  // base_name 的目录，而 base_name 就是这个文件名。写成裸 entry（"index.js"）时
  // 连目录信息都没有，'./tool-def.js' 根本无从解析。同一条规则也保证两个插件
  // 各自 index.js 的模块名不撞车。
  //
  // 错误信息里的 "at ..." 会变成 "at plugin:<id>/index.js:3:15"——带着插件 id，
  // 反而比裸文件名更好定位。
  const std::string module_name = plugin_module_prefix(manifest.id) + entry;
  // 必须是 COMPILE_ONLY：否则 JS_Eval 会把模块跑掉，JS_WriteObject 拿不到字节码。
  //
  // 注意：即使是 COMPILE_ONLY，JS_Eval 内部也会先 js_resolve_module ——
  // 也就是说编译阶段就会调 ModuleNormalize/ModuleLoader（见本文件顶部说明）。
  // 这里**不装 shim**：裸模块名走"占位 C 模块"（不求导出、不求值），兄弟文件
  // 读源码后独立编译成"未解析"的模块定义，编完随这个临时 context 一起释放。
  JSValue module = JS_Eval(cctx, source.c_str(), source.size(), module_name.c_str(),
                           JS_EVAL_TYPE_MODULE | JS_EVAL_FLAG_COMPILE_ONLY);
  if (JS_IsException(module)) {
    const std::string err = DescribeException(cctx);
    JS_FreeContext(cctx);
    return Status::Error(ErrorCode::kParse,
                         "compile " + manifest.id + " failed: " + err);
  }
  if (!jsapi::IsModule(module)) {
    // 先取类型名再释放：TypeName 要读 tag，别在释放之后用。
    const std::string got = TypeName(cctx, module);
    JS_FreeValue(cctx, module);
    JS_FreeContext(cctx);
    return Status::Error(ErrorCode::kParse,
                         "compile " + manifest.id +
                             " failed: expected a module value, got " + got);
  }

  size_t bc_len = 0;
  uint8_t* bc = JS_WriteObject(cctx, &bc_len, module, JS_WRITE_OBJ_BYTECODE);
  if (bc == nullptr || bc_len == 0) {
    const std::string err = DescribeException(cctx);
    if (bc != nullptr) js_free(cctx, bc);
    JS_FreeValue(cctx, module);
    JS_FreeContext(cctx);
    return Status::Error(ErrorCode::kParse,
                         "serialize " + manifest.id +
                             " failed (JS_WriteObject returned NULL)" +
                             (err.empty() ? std::string() : ": " + err));
  }
  std::string bc_bytes(reinterpret_cast<const char*>(bc), bc_len);
  js_free(cctx, bc);
  JS_FreeValue(cctx, module);
  JS_FreeContext(cctx);

  // 先落源码与字节码，最后写 manifest：万一中途失败，manifest 仍指向旧产物，
  // 下次载入会因 hash 不一致而重编，不会读到半成品。
  Status st = internal::WriteFileAtomic(src_path, source);
  if (st.ok()) st = internal::WriteFileAtomic(bc_path, bc_bytes);
  if (!st.ok()) return st;

  Manifest written = manifest;
  if (written.entry.empty()) written.entry = "index.js";
  if (written.installed_at == 0) written.installed_at = internal::NowMillis();
  written.bytecode_hash = hash;
  st = internal::WriteManifestFile(dir, written);
  if (!st.ok()) return st;

  Log("[pluginhost] compiled " + written.id + ": source " +
      std::to_string(source.size()) + " B -> bytecode " + std::to_string(bc_bytes.size()) +
      " B (hash " + hash + ")");
  return Status();
}

// ---------------------------------------------------------------------------
// 载入
// ---------------------------------------------------------------------------


Status PluginHost::ApplyModule(const std::string& id, JSContext* ctx, JSValue ns,
                               const std::string& config_json, std::string* error) {
  PluginJsScope js_scope;
  // 原版客户端插件期望的是 cordis 形态的 ctx（effect/slots/locale/sessions/remote）。
  // 这些门面由 shims/ctx-compat.js 提供，宿主在这里把它补到 ctx 对象上；
  // 补不上（老 shim）就跳过，让插件自己走兜底分支，而不是让 apply 直接崩。
  {
    const auto it = plugin_ctx_objects_.find(id);
    JSValue ctx_obj = it != plugin_ctx_objects_.end() ? it->second : jsapi::Undefined();
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue extend = JS_GetPropertyStr(ctx, global, "__dshExtendContext");
    if (JS_IsFunction(ctx, extend)) {
      JSValue args[2] = {JS_DupValue(ctx, ctx_obj),
                         JS_NewString(ctx, id.c_str())};
      JSValue ret = JS_Call(ctx, extend, jsapi::Undefined(), 2, args);
      if (JS_IsException(ret)) {
        const std::string text = DescribeException(ctx);
        Log("[pluginhost] __dshExtendContext(" + id + ") failed: " + text);
      } else {
        JS_FreeValue(ctx, ret);
      }
      JS_FreeValue(ctx, args[0]);
      JS_FreeValue(ctx, args[1]);
    }
    JS_FreeValue(ctx, extend);
    JS_FreeValue(ctx, global);
  }

  // 同上：apply 会在插件 context 里跑 JS，先刷新本线程的栈顶。
  JS_UpdateStackTop(JS_GetRuntime(ctx));

  // 统一入口：交给 shim 的 __dshApplyPlugin 决定「怎么调」。
  //
  // 为什么把判断放 JS 侧：原版 bundle 的导出形态有三种 ——
  //   1) { apply(ctx), ... }（ui-goal 等大多数）；
  //   2) cordis Service 类本身（ui-shortcuts 直接 module.exports = ShortcutsService）；
  //   3) window.__ModuleLoader__.load({id, factory}) 的 CJS bundle —— 它作为 ES
  //      module 求值后命名空间是**空的**，真正的导出在模块登记表里。
  // 在 C++ 里逐个分辨既啰嗦又容易漏（漏一种就报 "Class constructor cannot be
  // invoked without 'new'" 这类与根因无关的假错误）。所以只把
  // (id, 模块命名空间, ctx) 交给 JS，返回值就是 apply 的返回值。
  const auto ctx_it = plugin_ctx_objects_.find(id);
  JSValue ctx_obj = ctx_it != plugin_ctx_objects_.end() ? ctx_it->second : jsapi::Undefined();
  JSValue global_obj = JS_GetGlobalObject(ctx);
  JSValue apply_plugin = JS_GetPropertyStr(ctx, global_obj, "__dshApplyPlugin");
  JS_FreeValue(ctx, global_obj);
  if (!JS_IsFunction(ctx, apply_plugin)) {
    JS_FreeValue(ctx, apply_plugin);
    const std::string text = "shim 缺少 __dshApplyPlugin（loader.js 版本过旧）";
    if (error != nullptr) *error = text;
    return Status::Error(ErrorCode::kGatewayInternal, text);
  }
  // 第 4 个参数：插件配置（原版 cordis 契约里 apply 的第二个形参）。
  //
  // 为什么必须有：原版 dsh-image-gen 的 apply(ctx, config = {}) 从 config 读
  // baseURL/model/apiKey/size/outDir/timeoutMs；宿主不传时插件永远用自己写死的
  // DEFAULTS 端点，用户在设置页改 image.base_url 就成了「改了也不生效」。
  //
  // 解析失败（理论上不该发生，config 由本进程自己组装）按「没有配置」处理并
  // 记一条日志：配置是插件的可选项，坏配置绝不能连累插件载入。
  JSValue apply_config = jsapi::Undefined();
  {
    const std::string text = config_json.empty() ? std::string("{}") : config_json;
    apply_config = JS_ParseJSON(ctx, text.c_str(), text.size(), "<apply-config>");
    if (JS_IsException(apply_config)) {
      JS_FreeValue(ctx, JS_GetException(ctx));  // 吃掉异常，不留到 apply
      Log("[pluginhost] " + id + " 的 apply config 不是合法 JSON，按 {} 处理");
      apply_config = JS_NewObject(ctx);
    }
  }
  JSValue apply_args[4] = {JS_NewString(ctx, id.c_str()), JS_DupValue(ctx, ns),
                           JS_DupValue(ctx, ctx_obj), apply_config};
  JSValue ret = JS_Call(ctx, apply_plugin, jsapi::Undefined(), 4, apply_args);
  for (JSValue& arg : apply_args) JS_FreeValue(ctx, arg);
  JS_FreeValue(ctx, apply_plugin);

  if (JS_IsException(ret)) {
    const std::string text = DescribeException(ctx);
    if (error != nullptr) *error = text;
    return Status::Error(ErrorCode::kGatewayInternal, text);
  }
  const int state = jsapi::PromiseState(ctx, ret);
  JS_FreeValue(ctx, ret);
  // apply 里可能已经 setState / 调度了渲染。
  DrainJobs(ctx);
  {
    // 诊断：把 ctx-compat 登记表（effect/slot/locale）的规模打进日志。
    // 为什么需要：原版插件的 apply 主要动作就是 ctx.slots.register / ctx.effect，
    // 它们不进 endpoints_，所以 plugin/endpoints 看不出「apply 到底干了什么」。
    // 这里读一次 __dshCtxReport(id)，失败就静默（纯诊断，不影响载入结果）。
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue report_fn = JS_GetPropertyStr(ctx, global, "__dshCtxReport");
    if (JS_IsFunction(ctx, report_fn)) {
      JSValue arg = JS_NewString(ctx, id.c_str());
      JSValue report = JS_Call(ctx, report_fn, jsapi::Undefined(), 1, &arg);
      JS_FreeValue(ctx, arg);
      if (!JS_IsException(report) && !JS_IsUndefined(report) && !JS_IsNull(report)) {
        JSValue text = JS_JSONStringify(ctx, report, jsapi::Undefined(), jsapi::Undefined());
        if (!JS_IsException(text) && JS_IsString(text)) {
          const char* raw = JS_ToCString(ctx, text);
          if (raw != nullptr) {
            Log("[pluginhost] " + id + " ctx registrations: " + raw);
            JS_FreeCString(ctx, raw);
          }
        }
        JS_FreeValue(ctx, text);
      } else if (JS_IsException(report)) {
        JS_FreeValue(ctx, JS_GetException(ctx));  // 吃掉异常，不留到调用方
      }
      JS_FreeValue(ctx, report);
    }
    JS_FreeValue(ctx, report_fn);
    JS_FreeValue(ctx, global);
  }
  if (state >= 0) {
    // 明确不支持，而不是「看起来成功了但什么都没发生」。
    const std::string text =
        "plugin '" + id + "' apply(ctx) returned a Promise; async plugins are not supported";
    if (error != nullptr) *error = text;
    return Status::Error(ErrorCode::kUnsupported, text);
  }
  return Status();
}

LoadResult PluginHost::Load(const std::string& id) {
  LoadResult result;
  result.id = id;

  if (!internal::IsValidPluginId(id)) {
    result.error = "invalid plugin id: '" + id + "'";
    return result;
  }
  Manifest manifest;
  Status st = internal::ReadManifestFile(DirFor(id), &manifest);
  if (!st.ok()) {
    result.error = st.message();
    return result;
  }
  if (manifest.id.empty()) manifest.id = id;

  // 载入前校验：源码 hash 与 manifest 不一致（或字节码缺失）就重编。
  const std::string dir = DirFor(id);
  const std::string src_path = dir + "/source.js";
  const std::string bc_path = dir + "/plugin.bc";
  // entry 为空时按约定退回 index.js（与 Compile 里的缺省一致）。
  const std::string entry_name =
      manifest.entry.empty() ? std::string("index.js") : manifest.entry;
  const std::string entry_path = dir + "/" + entry_name;

  std::string source;
  Status src_rd = internal::ReadFile(src_path, &source);
  // 源码回退（一次性自愈）：为什么需要它 —— 只有走 plugin/install（-> Compile）
  // 的插件才会被写出 source.js；手工放进 plugins 目录的插件、以及旧版本装下的
  // 老插件，目录里只有 <entry>（通常是 index.js）+ manifest.json。以前这里直接
  // 报 "open <dir>/source.js" 就返回了，于是这些插件永远载入不了。
  //
  // 为什么它是自愈的 —— 回退读到 entry 之后会按下面的既有逻辑算出源码 hash，
  // 走 Compile(manifest, source, /*force=*/true)，而 Compile 会**把源码写回
  // <dir>/source.js** 并更新 manifest.bytecodeHash。所以这次载入之后目录里就有
  // source.js 了，下一次 Load 直接走正常路径，不需要再回退、也不会重复编译。
  bool source_from_entry = false;
  if (!src_rd.ok()) {
    source_from_entry = true;
    src_rd = internal::ReadFile(entry_path, &source);
    if (!src_rd.ok()) {
      // 两条路径都试过了才报错：错误文本里同时给出两个路径 + 手工放置插件的修法，
      // 否则用户只看到 "open .../source.js" 根本不知道宿主期待的是什么布局。
      result.error = "plugin '" + id +
                     "' 没有可载入的源码：" + src_path + " 与 " + entry_path +
                     " 都不存在。如果是手工放入的插件，请确保目录里有 index.js 或 "
                     "manifest.json 指定的 entry。";
      return result;
    }
    Log("[pluginhost] " + id + " 缺少 source.js，回退到入口文件 " + entry_name +
        "（本次会编译并写回 source.js，下次载入走常规路径）");
  }
  const std::string hash = internal::SourceHash(source);
  // 从 entry 回退来的源码必然重编一次：即使 hash 碰巧与 manifest 一致，也把源码
  // 补写成 source.js，让自愈闭环成立（后续 Load 不再依赖回退）。
  bool compiled_this_load = false;
  if (source_from_entry || hash != manifest.bytecode_hash ||
      !internal::FileExists(bc_path)) {
    // 日志里区分两种起因，否则从 entry 自愈的那一次会被误读成「源码改过」。
    Log(source_from_entry
            ? "[pluginhost] bootstrap compile for " + id + " from entry " + entry_name +
                  " (no source.js yet), writing source.js"
            : "[pluginhost] source changed for " + id + " (manifest " +
                  manifest.bytecode_hash + " != " + hash + "), recompiling");
    st = Compile(manifest, source, /*force=*/true);
    if (!st.ok()) {
      result.error = st.message();
      return result;
    }
    compiled_this_load = true;
    st = internal::ReadManifestFile(DirFor(id), &manifest);
    if (!st.ok()) {
      result.error = st.message();
      return result;
    }
  }

  std::string bytecode;
  const Status bc_rd = internal::ReadFile(bc_path, &bytecode);
  if (!bc_rd.ok()) {
    result.error = bc_rd.message();
    return result;
  }

  const Status rt = EnsureRuntime();
  if (!rt.ok()) {
    result.error = rt.message();
    return result;
  }
  // 已载入则先卸载（销毁旧 context），Load 的语义是「热重载」。
  if (plugin_contexts_.count(id) != 0) {
    const Status un = Unload(id);
    if (!un.ok()) {
      result.error = un.message();
      return result;
    }
  }

  // 每个插件一个独立 context：模块定义随它一起释放，反复载入不累积。
  JSContext* ctx = JS_NewContext(runtime_);
  if (ctx == nullptr) {
    result.error = "JS_NewContext failed";
    return result;
  }
  JSValue ctx_obj = jsapi::Undefined();
  st = PrepareContext(ctx, &ctx_obj);
  if (!st.ok()) {
    JS_FreeContext(ctx);
    result.error = st.message();
    return result;
  }

  // 插件 id 暴露给 JS（global.__dshPluginId）：node:http 的服务器与 node:builtins
  // 的 plugin/httpServer 端点都要把「这条服务器是哪个插件的」带上（数据桥调用
  // 不带 JSContext 上下文，宿主不知道现在是谁在注册）。与 ctx-compat 用
  // __dshExtendContext(id) 传 id 是两条路：那条只在 apply 期间有效，而
  // createServer().listen() 可能在 apply 之外的任何时候发生。
  {
    JSValue global = JS_GetGlobalObject(ctx);
    if (!JS_IsException(global)) {
      JS_SetPropertyStr(ctx, global, "__dshPluginId", JS_NewString(ctx, id.c_str()));
      JS_FreeValue(ctx, global);
    } else {
      JS_FreeValue(ctx, JS_GetException(ctx));
    }
  }

  // 载入只吃字节码。
  JSValue module = JS_ReadObject(ctx, reinterpret_cast<const uint8_t*>(bytecode.data()),
                                 bytecode.size(), JS_READ_OBJ_BYTECODE);
  if (JS_IsException(module)) {
    result.error = "read bytecode failed: " + DescribeException(ctx);
    JS_FreeValue(ctx, ctx_obj);
    JS_FreeContext(ctx);
    return result;
  }
  if (!jsapi::IsModule(module)) {
    const std::string got = TypeName(ctx, module);
    JS_FreeValue(ctx, module);
    JS_FreeValue(ctx, ctx_obj);
    JS_FreeContext(ctx);
    result.error = "plugin.bc is not a module (got " + got + ")";
    return result;
  }

  JSModuleDef* mod = static_cast<JSModuleDef*>(JS_VALUE_GET_PTR(module));
  if (JS_ResolveModule(ctx, module) < 0) {
    result.error = "resolve module failed: " + DescribeException(ctx);
    JS_FreeValue(ctx, module);
    JS_FreeValue(ctx, ctx_obj);
    JS_FreeContext(ctx);
    return result;
  }

  // JS_EvalFunction 会消费传入的值，所以传 dup、自己留一份 module 用来取命名空间。
  JSValue evaluated = JS_EvalFunction(ctx, JS_DupValue(ctx, module));
  if (JS_IsException(evaluated)) {
    result.error = "evaluate module failed: " + DescribeException(ctx);
    JS_FreeValue(ctx, module);
    JS_FreeValue(ctx, ctx_obj);
    JS_FreeContext(ctx);
    return result;
  }
  const int state = jsapi::PromiseState(ctx, evaluated);
  if (state == JS_PROMISE_REJECTED) {
    JSValue reason = JS_PromiseResult(ctx, evaluated);
    result.error = "module threw: " + DescribeExceptionValue(ctx, reason);
    JS_FreeValue(ctx, reason);
    JS_FreeValue(ctx, evaluated);
    JS_FreeValue(ctx, module);
    JS_FreeValue(ctx, ctx_obj);
    JS_FreeContext(ctx);
    return result;
  }
  if (state == JS_PROMISE_PENDING) {
    // 有 top-level await：本宿主是同步的，明确拒绝而不是挂住。
    JS_FreeValue(ctx, evaluated);
    JS_FreeValue(ctx, module);
    JS_FreeValue(ctx, ctx_obj);
    JS_FreeContext(ctx);
    result.error =
        "module uses top-level await (pending promise); async plugins are not supported";
    return result;
  }
  JS_FreeValue(ctx, evaluated);

  JSValue ns = JS_GetModuleNamespace(ctx, mod);
  JS_FreeValue(ctx, module);
  if (JS_IsException(ns)) {
    result.error = "module namespace failed: " + DescribeException(ctx);
    JS_FreeValue(ctx, ctx_obj);
    JS_FreeContext(ctx);
    return result;
  }

  // 先登记 context 再调 apply：ctx 的 C 绑定要从 context 反查插件归属。
  plugin_contexts_[id] = ctx;
  plugin_ctx_objects_[id] = ctx_obj;
  context_plugin_[ctx] = id;

  // apply 的第二参数（插件配置）：由装配层按 manifest 的包名组装。
  // 用 manifest.name（package.json 的 name）而不是 id：桌面侧 cordis.patch.yml
  // 是按包名匹配的，同一个 bundle 的 id 与包名可能不同（'@scope/x' -> '@scope_x'）。
  std::string apply_config_json;
  if (options_.apply_config) {
    apply_config_json = options_.apply_config(id, manifest.name);
  }

  std::string apply_error;
  st = ApplyModule(id, ctx, ns, apply_config_json, &apply_error);
  if (!st.ok()) {
    DropRegistrations(id);
    JS_FreeValue(ctx, ns);
    context_plugin_.erase(ctx);
    plugin_ctx_objects_.erase(id);
    plugin_contexts_.erase(id);
    JS_FreeValue(ctx, ctx_obj);
    JS_FreeContext(ctx);
    result.error = apply_error.empty() ? st.message() : apply_error;
    return result;
  }

  loaded_[id] = ns;
  result.ok = true;
  // 载入成功的落点日志：带 bytecode 大小与「本轮是否编过」。重启后 LoadAll 走
  // 这条路时，日志里应该**没有** recompiling/bootstrap 行，只有这一行 ——
  // 这就是「从 plugin.bc 直接载入、不再编译」的证据。
  Log("[pluginhost] loaded " + id + " from plugin.bc (" +
      std::to_string(bytecode.size()) + " B, " +
      (compiled_this_load ? "recompiled this load" : "reused cached bytecode, no compile") +
      ")");
  return result;
}

std::string PluginHost::PluginDirPath(const std::string& id) const {
  // 兄弟文件（./tool-def.js 这类相对 import）从插件目录读；id 是从归一化后的
  // 模块名 "plugin:<id>/<rel>" 里摘出来的，必须在这里再校验一次才拼路径。
  if (!internal::IsValidPluginId(id)) return std::string();
  return DirFor(id);
}

std::vector<LoadResult> PluginHost::LoadAll() {
  std::vector<LoadResult> results;
  std::vector<Manifest> manifests;
  const Status st = internal::ListManifestDirs(
      options_.plugins_dir, &manifests, [this](const std::string& line) { Log(line); });
  if (!st.ok()) {
    LoadResult failure;
    failure.id = "(plugins dir)";
    failure.error = st.message();
    results.push_back(std::move(failure));
    return results;
  }
  results.reserve(manifests.size());
  for (const Manifest& m : manifests) {
    results.push_back(Load(m.id));  // 单个失败不影响其它插件
  }
  return results;
}

Status PluginHost::Unload(const std::string& id) {
  JSContext* ctx = nullptr;
  const auto pc = plugin_contexts_.find(id);
  if (pc != plugin_contexts_.end()) {
    ctx = pc->second;
    plugin_contexts_.erase(pc);
  }
  // 先撤注册项：handler 各自持有一份引用，不显式释放就会把闭包连同模块一起吊住。
  DropRegistrations(id);

  // 释放属于这个 context 的每个 JSValue，再销毁 context。
  // 顺序很重要：JSValue 只能由「创建它的 ctx」释放，而 ctx 一旦销毁就无从释放。
  const auto po = plugin_ctx_objects_.find(id);
  if (po != plugin_ctx_objects_.end()) {
    if (ctx != nullptr) JS_FreeValue(ctx, po->second);
    plugin_ctx_objects_.erase(po);
  }
  const auto ld = loaded_.find(id);
  if (ld != loaded_.end()) {
    if (ctx != nullptr) JS_FreeValue(ctx, ld->second);
    loaded_.erase(ld);
  }
  if (ctx == nullptr) return Status();  // 幂等
  context_plugin_.erase(ctx);
  // 模块定义挂在 ctx->loaded_modules 上，随 context 一起释放（这是每插件一个
  // context 的全部理由：同一 context 反复载入会把模块定义无限累积）。
  JS_FreeContext(ctx);
  return Status();
}

void PluginHost::DropRegistrations(const std::string& id) {
  const auto ep = owned_endpoints_.find(id);
  if (ep != owned_endpoints_.end()) {
    for (const std::string& path : ep->second) {
      const auto hit = endpoints_.find(path);
      if (hit == endpoints_.end()) continue;
      if (hit->second.context != nullptr) {
        JS_FreeValue(hit->second.context, hit->second.handler);
      }
      endpoints_.erase(hit);
    }
    owned_endpoints_.erase(ep);
  }
  const auto st = owned_settings_.find(id);
  if (st != owned_settings_.end()) {
    for (const std::string& ns : st->second) {
      const auto hit = settings_.find(ns);
      if (hit == settings_.end()) continue;
      if (hit->second.context != nullptr) {
        JS_FreeValue(hit->second.context, hit->second.object);
      }
      settings_.erase(hit);
    }
    owned_settings_.erase(st);
  }
  // 工具：与端点同一套清理。**必须**在这里释放 definition 的 JSValue
  // （它由插件 context 持有），否则卸载后这条引用会把闭包连同模块一起吊住，
  // 且 context 一销毁就再也没机会释放。
  const auto tl = owned_tools_.find(id);
  if (tl != owned_tools_.end()) {
    for (const std::string& name : tl->second) {
      const auto hit = plugin_tools_.find(name);
      if (hit == plugin_tools_.end()) continue;
      if (hit->second.context != nullptr) {
        JS_FreeValue(hit->second.context, hit->second.definition);
      }
      plugin_tools_.erase(hit);
    }
    owned_tools_.erase(tl);
  }
  const auto ev = owned_events_.find(id);
  if (ev != owned_events_.end()) {
    for (EventHandler& handler : ev->second) {
      if (handler.context != nullptr) JS_FreeValue(handler.context, handler.handler);
    }
    owned_events_.erase(ev);
  }
}

std::vector<Manifest> PluginHost::List() const {
  std::vector<Manifest> out;
  const Status st = internal::ListManifestDirs(
      options_.plugins_dir, &out, [this](const std::string& line) { Log(line); });
  if (!st.ok()) Log(st.message());
  return out;
}

Status PluginHost::ReadManifest(const std::string& id, Manifest* out) const {
  if (!internal::IsValidPluginId(id)) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "invalid plugin id: '" + id + "'");
  }
  return internal::ReadManifestFile(DirFor(id), out);
}

JSContext* PluginHost::PluginContext(const std::string& id) const {
  const auto it = plugin_contexts_.find(id);
  return it == plugin_contexts_.end() ? nullptr : it->second;
}

// ---------------------------------------------------------------------------
// 调用与派发
// ---------------------------------------------------------------------------

std::vector<std::string> PluginHost::Endpoints() const {
  std::vector<std::string> out;
  out.reserve(endpoints_.size());
  for (const auto& entry : endpoints_) out.push_back(entry.first);  // std::map 已排序
  return out;
}

std::vector<std::string> PluginHost::SettingsNamespaces() const {
  std::vector<std::string> out;
  out.reserve(settings_.size());
  for (const auto& entry : settings_) out.push_back(entry.first);
  return out;
}

// ---------------------------------------------------------------------------
// 插件 HTTP 路由（ctx.webServer）的分发半边
// ---------------------------------------------------------------------------
//
// 路由**表**住在 Engine（Engine::web_routes_，受 Engine::web_mu_ 保护）——
// 为什么不在宿主：登记发生在 apply(ctx) 期间，调用方已持 plugin_mu_，宿主侧
// 若再加一把锁就得考虑锁序，而这里是一条再直白不过的「写一个表项」。
// 宿主只负责一件事：把一次请求交给插件 context 里的 JS 分发入口。
//
// handler 本体不跨边界（留在插件 context 的 global.__dshWebRoutes 里），所以：
//   * 宿主不必管理跨 context 的 JSValue 生命周期；
//   * 插件卸载销毁 context 后，Engine 那边 PluginContext(id)==nullptr 就把这条
//     路由判定为失效（TryPluginHttp 里摘掉并回 404）。
//
// 线程约定：调用方必须持 plugin_mu_（QuickJS 的 JSRuntime 只允许单线程访问）。

Status PluginHost::DispatchWebRoute(const std::string& plugin_id,
                                    const std::string& handle_id,
                                    const std::string& request_json,
                                    std::string* response_json) {
  PluginJsScope js_scope;
  if (response_json == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "response_json is null");
  }
  JSContext* ctx = PluginContext(plugin_id);
  if (ctx == nullptr) {
    // 插件没载入（或已卸载）：调用方（Engine）据此摘掉失效路由并回 404。
    return Status::Error(ErrorCode::kNotFound,
                         "web route " + handle_id + " has no plugin context (plugin '" +
                             plugin_id + "' unloaded?)");
  }
  JS_UpdateStackTop(JS_GetRuntime(ctx));

  // 找不到 JS 侧的分发入口 = shim 太旧（ctx-compat.js 没有 __dshWebDispatch）。
  JSValue global = JS_GetGlobalObject(ctx);
  JSValue dispatch = JS_GetPropertyStr(ctx, global, "__dshWebDispatch");
  JS_FreeValue(ctx, global);
  if (JS_IsException(dispatch)) {
    const std::string err = DescribeException(ctx);
    return Status::Error(ErrorCode::kGatewayInternal,
                         "web route dispatch: __dshWebDispatch unreadable: " + err);
  }
  if (!JS_IsFunction(ctx, dispatch)) {
    JS_FreeValue(ctx, dispatch);
    return Status::Error(
        ErrorCode::kUnsupported,
        "web route dispatch: shim lacks __dshWebDispatch（ctx-compat.js 版本过旧）");
  }

  JSValue argv[2] = {JS_NewString(ctx, handle_id.c_str()),
                     JS_NewString(ctx, request_json.c_str())};
  JSValue state_obj = JS_Call(ctx, dispatch, jsapi::Undefined(), 2, argv);
  JS_FreeValue(ctx, argv[0]);
  JS_FreeValue(ctx, argv[1]);
  JS_FreeValue(ctx, dispatch);
  if (JS_IsException(state_obj)) {
    const std::string err = DescribeException(ctx);
    return Status::Error(ErrorCode::kGatewayInternal,
                         "web route handler threw: " + err);
  }
  if (!JS_IsObject(state_obj)) {
    JS_FreeValue(ctx, state_obj);
    return Status::Error(ErrorCode::kGatewayInternal,
                         "web route dispatch returned a non-object state");
  }

  // handler 可能返回 Promise（thinking-guard 明确 return handle(...).catch(...)）：
  // 必须真的等它 settle 再取 res 状态，否则响应会是「end 还没跑」的空体。
  // JS 侧把返回值挂在 state.promise 上（不是 Promise 时是 undefined）。
  JSValue pending = JS_GetPropertyStr(ctx, state_obj, "promise");
  if (JS_IsException(pending)) {
    const std::string err = DescribeException(ctx);
    JS_FreeValue(ctx, state_obj);
    return Status::Error(ErrorCode::kGatewayInternal, "web route promise unreadable: " + err);
  }
  if (jsapi::PromiseState(ctx, pending) >= 0) {
    const int driven = DrivePromise(ctx, pending);
    if (driven != 0) {
      const int state = jsapi::PromiseState(ctx, pending);
      std::string detail;
      if (state == JS_PROMISE_REJECTED) {
        JSValue reason = JS_PromiseResult(ctx, pending);
        detail = "rejected: " + DescribeExceptionValue(ctx, reason);
        JS_FreeValue(ctx, reason);
      } else if (driven == 3) {
        detail = "a pending microtask threw";
      } else {
        detail = "the returned Promise never settled";
      }
      JS_FreeValue(ctx, pending);
      JS_FreeValue(ctx, state_obj);
      return Status::Error(ErrorCode::kGatewayInternal,
                           "web route handler did not finish: " + detail);
    }
    // JS 侧的 catch 分支会把错误写进 state.error；这里不判 rejected 为失败，
    // 那条 catch 已负责写 500 响应（res 状态才是唯一事实来源）。
  }
  JS_FreeValue(ctx, pending);

  // 取 res 累积的状态。字段缺失一律按缺省（200 / 空头 / 空体），不让一条
  // 读不懂的字段把整次请求变成 500。
  std::string status_text = PropNumberText(ctx, state_obj, "status", "200");
  std::string headers_json = PropJson(ctx, state_obj, "headers", "{}");
  std::string body_text = PropText(ctx, state_obj, "body");
  const std::string error_text = PropText(ctx, state_obj, "error");
  const bool headers_sent = PropBool(ctx, state_obj, "headersSent");
  JS_FreeValue(ctx, state_obj);

  // 组装响应 JSON（Engine 侧解析后写进 HttpResponse）。
  std::string out = "{\"status\":" + status_text + ",\"headers\":" + headers_json +
                    ",\"body\":" + JsonQuote(body_text) + ",\"headersSent\":" +
                    (headers_sent ? "true" : "false");
  if (!error_text.empty()) out += ",\"error\":" + JsonQuote(error_text);
  out += "}";
  *response_json = std::move(out);
  return Status();
}

// ---------------------------------------------------------------------------
// 系统提示段落的文本求值（ctx.systemPrompt 的分发半边）
// ---------------------------------------------------------------------------
//
// 段落**登记**住在 Engine（Engine::system_sections_，受 Engine::system_prompt_mu_
// 保护）；段落**文本**（可能是每次组装都要重算的 JS 函数）留在插件 context 的
// global.__dshSysPromptProviders 里。这里只负责一件事：在插件 context 里把
// 那条 provider 调起来，拿回字符串。
//
// 为什么不用 DrivePromise：桌面契约里 text 是同步函数（返回 string）；
// 返回值不是 Promise 时这里是纯同步调用，零 drain。若插件真写了 async provider
// （桌面契约不支持），这里明确回 kUnsupported 让上层跳过该段，而不是把整轮
// 模型调用挂死在一个永不 settle 的 Promise 上。
//
// 线程约定：调用方必须持 plugin_mu_（QuickJS 的 JSRuntime 只允许单线程访问）。

Status PluginHost::EvalSystemPromptProvider(const std::string& plugin_id,
                                            const std::string& provider_key,
                                            const std::string& context_json,
                                            std::string* text_out) {
  PluginJsScope js_scope;
  if (text_out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "text_out is null");
  }
  text_out->clear();
  JSContext* ctx = PluginContext(plugin_id);
  if (ctx == nullptr) {
    // 插件没载入（或已卸载）：调用方（Engine）据此摘掉失效段落。
    return Status::Error(ErrorCode::kNotFound,
                         "system prompt provider '" + provider_key +
                             "' has no plugin context (plugin '" + plugin_id +
                             "' unloaded?)");
  }
  JS_UpdateStackTop(JS_GetRuntime(ctx));

  JSValue global = JS_GetGlobalObject(ctx);
  // 唯一的 JS 侧入口：global.__dshSysPromptEval(providerKey, contextJson)。
  // 为什么把「取 provider + 区分字符串/函数 + 调起来」全放在 JS 侧：注册表本身
  // 就在 JS 里（global.__dshSysPromptProviders），C++ 只该做一件事 —— 把键传进去、
  // 把文本拿回来。字符串段落与函数段落的分支因此只有一份实现。
  JSValue eval = JS_GetPropertyStr(ctx, global, "__dshSysPromptEval");
  JS_FreeValue(ctx, global);
  if (JS_IsException(eval)) {
    const std::string err = DescribeException(ctx);
    return Status::Error(ErrorCode::kGatewayInternal,
                         "system prompt eval unreadable: " + err);
  }
  if (!JS_IsFunction(ctx, eval)) {
    JS_FreeValue(ctx, eval);
    return Status::Error(ErrorCode::kUnsupported,
                         "system prompt eval: shim lacks __dshSysPromptEval（ctx-compat.js 版本过旧）");
  }

  JSValue argv[2] = {JS_NewString(ctx, provider_key.c_str()),
                     JS_NewString(ctx, context_json.c_str())};
  JSValue state_obj = JS_Call(ctx, eval, jsapi::Undefined(), 2, argv);
  JS_FreeValue(ctx, argv[0]);
  JS_FreeValue(ctx, argv[1]);
  JS_FreeValue(ctx, eval);
  if (JS_IsException(state_obj)) {
    const std::string err = DescribeException(ctx);
    return Status::Error(ErrorCode::kGatewayInternal,
                         "system prompt provider threw: " + err);
  }
  if (!JS_IsObject(state_obj)) {
    // 非对象 = 没有这条 provider（JS 侧明确回 undefined）；卸载/清理后正常发生。
    JS_FreeValue(ctx, state_obj);
    return Status::Error(ErrorCode::kNotFound,
                         "system prompt provider '" + provider_key + "' is not registered");
  }

  // provider 返回 Promise（async 求值）时必须等它 settle 再取文本；否则 C++
  // 拿到的会是一个 pending 的 Promise 对象（JS 侧不会把它塞进 text，见
  // ctx-compat 的 __dshSysPromptEval：它把 Promise 挂在 state.promise 上）。
  JSValue pending = JS_GetPropertyStr(ctx, state_obj, "promise");
  if (JS_IsException(pending)) {
    const std::string err = DescribeException(ctx);
    JS_FreeValue(ctx, state_obj);
    return Status::Error(ErrorCode::kGatewayInternal,
                         "system prompt promise unreadable: " + err);
  }
  if (jsapi::PromiseState(ctx, pending) >= 0) {
    const int driven = DrivePromise(ctx, pending);
    if (driven != 0) {
      const int state = jsapi::PromiseState(ctx, pending);
      std::string detail;
      if (state == JS_PROMISE_REJECTED) {
        JSValue reason = JS_PromiseResult(ctx, pending);
        detail = "rejected: " + DescribeExceptionValue(ctx, reason);
        JS_FreeValue(ctx, reason);
      } else if (driven == 3) {
        detail = "a pending microtask threw";
      } else {
        detail = "the returned Promise never settled";
      }
      JS_FreeValue(ctx, pending);
      JS_FreeValue(ctx, state_obj);
      return Status::Error(ErrorCode::kGatewayInternal,
                           "system prompt provider did not finish: " + detail);
    }
  }
  JS_FreeValue(ctx, pending);

  const std::string text = PropText(ctx, state_obj, "text");
  const std::string error_text = PropText(ctx, state_obj, "error");
  const bool missing = PropBool(ctx, state_obj, "missing");
  JS_FreeValue(ctx, state_obj);
  if (missing) {
    return Status::Error(ErrorCode::kNotFound,
                         "system prompt provider '" + provider_key + "' is not registered");
  }
  if (!error_text.empty()) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "system prompt provider threw: " + error_text);
  }
  *text_out = text;
  return Status();
}

// ---------------------------------------------------------------------------
// node:zlib 的后端（ZlibTransform）
// ---------------------------------------------------------------------------
//
// 为什么在 pluginhost 这个目标里：只有它定义了 DSH_HAVE_ZLIB 并链接 libz
// （见 src/pluginhost/CMakeLists.txt 与 fetch.cc 的解包）。core 目标不碰 zlib，
// 所以 Engine::PluginZlib 只是把字节转进来、把结果转出去。
//
// 语义与 Node 的对应关系（四个同步 API 走同一段代码，只是参数不同）：
//   inflateSync  -> inflateInit2(15+32)：自动识别 zlib 与 gzip 两种头
//   gunzipSync   -> inflateInit2(15+32) 但**只接受 gzip**（Node 的 gunzip 就是这条）
//   deflateSync  -> deflateInit2(15)：zlib 头（Node 默认）
//   gzipSync     -> deflateInit2(15+16)：gzip 头
//
// 上限 16 MiB：输入与**输出**都卡。输出上限更关键 —— 一个 64 KB 的压缩炸弹可以
// 展开到 GB 量级，光卡输入挡不住。超限返回 kArgumentsInvalid 而不是截断，因为
// 截断的结果对插件来说是「坏数据」，比可读的报错更难查。
Status ZlibTransform(const std::string& op, const std::string& input,
                     std::string* output) {
  if (output == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "ZlibTransform: output is null");
  }
  output->clear();
  if (op != "inflate" && op != "gunzip" && op != "deflate" && op != "gzip") {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/zlib: 未知 op '" + op +
                             "'（只支持 inflate / gunzip / deflate / gzip）");
  }
#if !defined(DSH_HAVE_ZLIB)
  return Status::Error(
      ErrorCode::kUnsupported,
      "plugin/zlib: 本构建没有编入 zlib（找不到 zlib.h / libz），"
      "inflate/gunzip/deflate/gzip 不可用");
#else
  constexpr std::size_t kMaxBytes = 16u * 1024u * 1024u;
  if (input.size() > kMaxBytes) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/zlib: 输入 " + std::to_string(input.size()) +
                             " 字节，超过单次上限 16 MiB");
  }

  const bool compressing = (op == "deflate" || op == "gzip");
  z_stream stream{};
  int init_rc = Z_OK;
  int window_bits = 15;
  if (op == "inflate" || op == "gunzip") {
    // +32 = 自动识别 gzip/zlib 头。gunzip 之后再用 head 检查强制只吃 gzip。
    window_bits = 15 + 32;
    init_rc = ::inflateInit2(&stream, window_bits);
  } else {
    // gzip 用 15+16；deflate 用 15（zlib 头）。
    window_bits = op == "gzip" ? 15 + 16 : 15;
    init_rc = ::deflateInit2(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, window_bits, 8,
                             Z_DEFAULT_STRATEGY);
  }
  if (init_rc != Z_OK) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "plugin/zlib: 初始化 " + op + " 失败（zlib rc=" +
                             std::to_string(init_rc) + "）");
  }

  // 输入缓冲按 zlib 要求去掉 const（它只读，但 API 是 Bytef*）。
  std::string scratch = input;
  stream.next_in = reinterpret_cast<Bytef*>(scratch.data());
  stream.avail_in = static_cast<uInt>(scratch.size());

  std::string out;
  out.reserve(input.size() * 2 + 1024);
  constexpr std::size_t kChunk = 64u * 1024u;
  int rc = Z_OK;
  for (;;) {
    const std::size_t have = out.size();
    out.resize(have + kChunk);
    stream.next_out = reinterpret_cast<Bytef*>(out.data() + have);
    stream.avail_out = static_cast<uInt>(kChunk);

    rc = compressing ? ::deflate(&stream, Z_FINISH) : ::inflate(&stream, Z_NO_FLUSH);
    const std::size_t produced = kChunk - stream.avail_out;
    out.resize(have + produced);

    if (rc == Z_STREAM_END) break;
    if (compressing) {
      // Z_FINISH 只有在输出缓冲写满时才返回 Z_OK（需要继续吐）；其余都是错误。
      if (rc != Z_OK && rc != Z_BUF_ERROR) break;
      if (stream.avail_out != 0) break;  // 没写满却没结束 = 卡住，按错误处理
      if (rc == Z_BUF_ERROR) break;
    } else {
      if (rc != Z_OK) {
        if (rc == Z_BUF_ERROR && stream.avail_in == 0) break;  // 输入耗尽
        if (rc == Z_BUF_ERROR) break;                          // 无可推进数据
        if (stream.avail_in == 0 && produced == 0) break;
      }
      if (stream.avail_in == 0 && produced == 0 && rc == Z_OK) break;
    }
    if (out.size() > kMaxBytes) {
      if (compressing) {
        ::deflateEnd(&stream);
      } else {
        ::inflateEnd(&stream);
      }
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "plugin/zlib: " + op + " 的输出超过 16 MiB 上限，已中止");
    }
  }

  const int end_rc = compressing ? ::deflateEnd(&stream) : ::inflateEnd(&stream);
  (void)end_rc;

  if (rc != Z_STREAM_END) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/zlib: " + op + " 失败（数据不完整或已损坏，zlib rc=" +
                             std::to_string(rc) + "）");
  }
  // gunzip 必须真的是 gzip：inflateInit2(15+32) 也能吃 zlib 头，Node 的 gunzip
  // 不接受 zlib 流，这里按同样的严格度报错（错误是可读的，不会给半截数据）。
  if (op == "gunzip" && (scratch.size() < 2 || scratch[0] != '\x1f' ||
                         scratch[1] != '\x8b')) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/zlib: gunzip 只接受 gzip 数据（输入头不是 1f 8b）");
  }
  if (out.size() > kMaxBytes) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "plugin/zlib: " + op + " 的输出超过 16 MiB 上限，已中止");
  }
  *output = std::move(out);
  return Status();
#endif  // DSH_HAVE_ZLIB
}

// ---------------------------------------------------------------------------
// node:http 的分发半边
// ---------------------------------------------------------------------------
//
// 与上面的 DispatchWebRoute 同一套模型，只是入口不同（__dshHttpDispatch 而不是
// __dshWebDispatch）。服务器表住在 Engine（Engine::http_servers_，受
// Engine::http_server_mu_ 保护），handler 在插件 context 的
// global.__dshHttpServers 里 —— 这里只负责「在正确的 context 里调一次」。
//
// 线程约定：调用方必须持 plugin_mu_。
Status PluginHost::DispatchHttpServer(const std::string& plugin_id,
                                      const std::string& server_id,
                                      const std::string& request_json,
                                      std::string* response_json) {
  PluginJsScope js_scope;
  if (response_json == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "response_json is null");
  }
  JSContext* ctx = PluginContext(plugin_id);
  if (ctx == nullptr) {
    return Status::Error(ErrorCode::kNotFound,
                         "node:http server " + server_id + " has no plugin context (plugin '" +
                             plugin_id + "' unloaded?)");
  }
  JS_UpdateStackTop(JS_GetRuntime(ctx));

  JSValue global = JS_GetGlobalObject(ctx);
  JSValue dispatch = JS_GetPropertyStr(ctx, global, "__dshHttpDispatch");
  JS_FreeValue(ctx, global);
  if (JS_IsException(dispatch)) {
    const std::string err = DescribeException(ctx);
    return Status::Error(ErrorCode::kGatewayInternal,
                         "node:http dispatch: __dshHttpDispatch unreadable: " + err);
  }
  if (!JS_IsFunction(ctx, dispatch)) {
    JS_FreeValue(ctx, dispatch);
    return Status::Error(
        ErrorCode::kUnsupported,
        "node:http dispatch: shim lacks __dshHttpDispatch（node-builtins.js 版本过旧）");
  }

  JSValue argv[2] = {JS_NewString(ctx, server_id.c_str()),
                     JS_NewString(ctx, request_json.c_str())};
  JSValue state_obj = JS_Call(ctx, dispatch, jsapi::Undefined(), 2, argv);
  JS_FreeValue(ctx, argv[0]);
  JS_FreeValue(ctx, argv[1]);
  JS_FreeValue(ctx, dispatch);
  if (JS_IsException(state_obj)) {
    const std::string err = DescribeException(ctx);
    return Status::Error(ErrorCode::kGatewayInternal,
                         "node:http handler threw: " + err);
  }
  if (!JS_IsObject(state_obj)) {
    JS_FreeValue(ctx, state_obj);
    return Status::Error(ErrorCode::kGatewayInternal,
                         "node:http dispatch returned a non-object state");
  }

  // handler 返回 Promise 时（async handler）必须真的等它 settle 再取 res 状态，
  // 否则响应会是「end 还没跑」的空体 —— 与 DispatchWebRoute 同一条理由。
  JSValue pending = JS_GetPropertyStr(ctx, state_obj, "promise");
  if (JS_IsException(pending)) {
    const std::string err = DescribeException(ctx);
    JS_FreeValue(ctx, state_obj);
    return Status::Error(ErrorCode::kGatewayInternal,
                         "node:http promise unreadable: " + err);
  }
  if (jsapi::PromiseState(ctx, pending) >= 0) {
    const int driven = DrivePromise(ctx, pending);
    if (driven != 0) {
      const int state = jsapi::PromiseState(ctx, pending);
      std::string detail;
      if (state == JS_PROMISE_REJECTED) {
        JSValue reason = JS_PromiseResult(ctx, pending);
        detail = "rejected: " + DescribeExceptionValue(ctx, reason);
        JS_FreeValue(ctx, reason);
      } else if (driven == 3) {
        detail = "a pending microtask threw";
      } else {
        detail = "the returned Promise never settled";
      }
      JS_FreeValue(ctx, pending);
      JS_FreeValue(ctx, state_obj);
      return Status::Error(ErrorCode::kGatewayInternal,
                           "node:http handler did not finish: " + detail);
    }
  }
  JS_FreeValue(ctx, pending);

  std::string status_text = PropNumberText(ctx, state_obj, "status", "200");
  std::string headers_json = PropJson(ctx, state_obj, "headers", "{}");
  std::string body_text = PropText(ctx, state_obj, "body");
  const std::string error_text = PropText(ctx, state_obj, "error");
  const bool headers_sent = PropBool(ctx, state_obj, "headersSent");
  const bool ended = PropBool(ctx, state_obj, "ended");
  JS_FreeValue(ctx, state_obj);

  std::string out = "{\"status\":" + status_text + ",\"headers\":" + headers_json +
                    ",\"body\":" + JsonQuote(body_text) + ",\"headersSent\":" +
                    (headers_sent ? "true" : "false") + ",\"ended\":" +
                    (ended ? "true" : "false");
  if (!error_text.empty()) out += ",\"error\":" + JsonQuote(error_text);
  out += "}";
  *response_json = std::move(out);
  return Status();
}

Status PluginHost::InvokeEndpoint(std::string_view path, const std::string& args_json,
                                  std::string* result_json) {
  PluginJsScope js_scope;
  if (result_json == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "result_json is null");
  }
  const std::string key = internal::NormalizeEndpointPath(path);
  const auto it = endpoints_.find(key);
  if (it == endpoints_.end()) {
    return Status::Error(ErrorCode::kNotFound, "endpoint not found: " + key);
  }
  // handler 活在它自己的 context 里，调用也必须用那个 context。
  JSContext* ctx = it->second.context;
  if (ctx == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "endpoint has no context: " + key);
  }

  // 端点 handler 可能在任意服务线程上被调用：刷新本线程栈顶（见 PrepareContext）。
  JS_UpdateStackTop(JS_GetRuntime(ctx));

  JSValue args = jsapi::Undefined();
  if (!args_json.empty()) {
    args = JS_ParseJSON(ctx, args_json.c_str(), args_json.size(), "<args>");
    if (JS_IsException(args)) {
      const std::string err = DescribeException(ctx);
      return Status::Error(ErrorCode::kArgumentsInvalid, "args JSON invalid: " + err);
    }
  }

  JSValue argv[1] = {args};
  JSValue ret = JS_Call(ctx, it->second.handler, jsapi::Undefined(), 1, argv);
  JS_FreeValue(ctx, args);
  // 事件回调里最常见的副作用就是 setState：先把微任务跑干净再取返回值，
  // 保证调用方拿到的结果与 UI 状态是同一时刻的。
  DrainJobs(ctx);
  if (JS_IsException(ret)) {
    const std::string err = DescribeException(ctx);
    return Status::Error(ErrorCode::kGatewayInternal,
                         "endpoint '" + key + "' threw: " + err);
  }
  if (jsapi::PromiseState(ctx, ret) >= 0) {
    JS_FreeValue(ctx, ret);
    return Status::Error(ErrorCode::kUnsupported,
                         "endpoint '" + key + "' returned a Promise; async handlers are "
                         "not supported");
  }

  // 返回值序列化：undefined/function/symbol 这类不可 JSON 化的值统一写 "null"。
  JSValue json = JS_JSONStringify(ctx, ret, jsapi::Undefined(), jsapi::Undefined());
  JS_FreeValue(ctx, ret);
  if (JS_IsException(json)) {
    const std::string err = DescribeException(ctx);
    return Status::Error(ErrorCode::kGatewayInternal,
                         "endpoint '" + key + "' returned a value that cannot be "
                         "serialized: " + err);
  }
  if (JS_IsUndefined(json)) {
    *result_json = "null";
    return Status();
  }
  const char* text = JS_ToCString(ctx, json);
  JS_FreeValue(ctx, json);
  if (text == nullptr) {
    const std::string err = DescribeException(ctx);
    return Status::Error(ErrorCode::kGatewayInternal,
                         "endpoint '" + key + "' result stringify failed: " + err);
  }
  *result_json = text;
  JS_FreeCString(ctx, text);
  return Status();
}

Status PluginHost::EmitEvent(std::string_view name, const std::string& payload_json,
                             int* delivered) {
  PluginJsScope js_scope;
  if (delivered != nullptr) *delivered = 0;
  if (runtime_ == nullptr) return Status();

  std::string first_error;
  int ok_count = 0;
  for (auto& entry : owned_events_) {
    for (EventHandler& handler : entry.second) {
      if (handler.name != name) continue;
      JSContext* ctx = handler.context;
      if (ctx == nullptr) continue;
      JS_UpdateStackTop(JS_GetRuntime(ctx));
      JSValue payload = jsapi::Undefined();
      if (!payload_json.empty()) {
        payload = JS_ParseJSON(ctx, payload_json.c_str(), payload_json.size(), "<event>");
        if (JS_IsException(payload)) {
          const std::string err = DescribeException(ctx);
          if (first_error.empty()) first_error = "event payload invalid: " + err;
          continue;
        }
      }
      JSValue argv[1] = {payload};
      JSValue ret = JS_Call(ctx, handler.handler, jsapi::Undefined(), 1, argv);
      JS_FreeValue(ctx, payload);
      DrainJobs(ctx);
      if (JS_IsException(ret)) {
        const std::string err = DescribeException(ctx);
        if (first_error.empty()) {
          first_error = "event '" + std::string(name) + "' handler in plugin '" +
                        entry.first + "' threw: " + err;
        }
        continue;
      }
      const int state = jsapi::PromiseState(ctx, ret);
      JS_FreeValue(ctx, ret);
      if (state >= 0) {
        if (first_error.empty()) {
          first_error = "event '" + std::string(name) + "' handler in plugin '" +
                        entry.first + "' returned a Promise; async handlers are "
                        "not supported";
        }
        continue;
      }
      ++ok_count;
    }
  }
  if (delivered != nullptr) *delivered = ok_count;
  if (!first_error.empty()) {
    return Status::Error(ErrorCode::kGatewayInternal, first_error);
  }
  return Status();
}

}  // namespace dsh::pluginhost