// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/serialize.cc —— React 元素树序列化 + 记录型 hooks shim。
//
// 协议（关键设计：hooks 状态留在 Dart 侧）
// ---------------------------------------
// 内核里的 QuickJS 是**无状态**的，随时可以随宿主重启；React 的状态（useState 的
// 当前值、useEffect 上次的 deps、useRef 的对象、useMemo 的缓存）全部由 Flutter 侧
// 持有。所以渲染被建模成一次「带状态的渲染请求」：
//
//   Flutter -> 内核  plugin/render
//     { pluginId, componentPath, props, hookValues: [...], hookDeps: [[..]], hookCount }
//   内核 -> Flutter
//     { element: {type,key,props,children},
//       hookCalls: [{index,kind,initial,value,deps}],
//       effects: [{index,run,cleanup}] }
//
// 本文件做三件事：
//   1) InstallRenderShim：把 useState/useEffect/... 换成**记录型**实现——只记录
//      本次渲染遇到哪些 hook，并返回请求里 hookValues[i] 给的值；不做状态机。
//   2) SerializeElement：把 JS 元素树递归转成可 JSON 的形状；函数 props 变成
//      {"__fn":"fn:N"} 并把函数本体存进 FnRegistry，供 plugin/invoke 回调。
//   3) SerializeHookCalls / effects：把记录转成响应里的两段。
//
// 线程约定：全部函数都碰 JSContext，必须与 PluginHost 同线程、不得并发。
// 依赖：vendor 的 quickjs 不含 quickjs-libc，这里也只用核心 API。

#include "dsh/pluginhost/serialize.h"

#include <cmath>
#include <cstdint>
#include <cstring>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <utility>
#include <vector>

namespace dsh::pluginhost {
namespace {

// ---------------------------------------------------------------- 小工具

/// 整数能精确表示的上界；超出就走浮点，避免 double -> int64 的未定义行为。
constexpr double kMaxExactInt = 9007199254740992.0;  // 2^53

std::string ToUtf8(JSContext* ctx, JSValueConst value) {
  std::size_t len = 0;
  const char* text = JS_ToCStringLen(ctx, &len, value);
  if (text == nullptr) {
    JS_GetException(ctx);  // 消费掉异常，避免污染后续调用
    return std::string();
  }
  std::string out(text, len);
  JS_FreeCString(ctx, text);
  return out;
}

/// React 语义：null / undefined / false / true 都不产生节点。
bool IsFalseyChild(JSValueConst value) {
  if (JS_IsUndefined(value) || JS_IsNull(value)) return true;
  return JS_IsBool(value) && JS_VALUE_GET_BOOL(value) == 0;
}

/// 逐项比较两个 JSON（数组/对象递归），用于 deps 的相等判断。
bool JsonEqual(const Json& a, const Json& b) {
  if (a.type() != b.type()) return false;
  switch (a.type()) {
    case Json::Type::kNull:
      return true;
    case Json::Type::kBool:
      return a.as_bool() == b.as_bool();
    case Json::Type::kNumber:
      return a.as_double() == b.as_double();
    case Json::Type::kString:
      return a.as_string() == b.as_string();
    case Json::Type::kArray: {
      const JsonArray& x = a.array();
      const JsonArray& y = b.array();
      if (x.size() != y.size()) return false;
      for (std::size_t i = 0; i < x.size(); ++i) {
        if (!JsonEqual(x[i], y[i])) return false;
      }
      return true;
    }
    case Json::Type::kObject: {
      const JsonObject& x = a.object();
      const JsonObject& y = b.object();
      if (x.size() != y.size()) return false;
      for (const auto& kv : x) {
        const Json* other = b.find(kv.first);
        if (other == nullptr || !JsonEqual(kv.second, *other)) return false;
      }
      return true;
    }
  }
  return false;
}

std::string HookKindName(int magic) {
  switch (magic) {
    case 0: return "useState";
    case 1: return "useEffect";
    case 2: return "useLayoutEffect";
    case 3: return "useMemo";
    case 4: return "useRef";
    case 5: return "useCallback";
    case 6: return "useReducer";
    default: return "useContext";
  }
}

/// 每个 JSContext 一张函数表 + 一份当前渲染记录。
struct ContextState {
  FnRegistry fns;
  HookRecord* active = nullptr;   ///< 正在渲染的记录（InstallRenderShim 期间有效）
};

std::map<JSContext*, std::unique_ptr<ContextState>>& States() {
  static std::map<JSContext*, std::unique_ptr<ContextState>> states;
  return states;
}

ContextState* StateFor(JSContext* ctx) {
  auto& states = States();
  auto it = states.find(ctx);
  if (it != states.end()) return it->second.get();
  auto state = std::make_unique<ContextState>();
  ContextState* raw = state.get();
  states.emplace(ctx, std::move(state));
  return raw;
}

// ------------------------------------------------------------- 值序列化

class ValueWriter final {
 public:
  explicit ValueWriter(JSContext* ctx) : ctx_(ctx) {}

  /// @returns 值 JSON；skippable=true 表示调用方应跳过这个键（undefined/symbol）。
  Json Write(JSValueConst value, bool* skippable) {
    if (skippable != nullptr) *skippable = false;
    if (JS_IsUndefined(value) || JS_IsSymbol(value)) {
      if (skippable != nullptr) *skippable = true;
      return Json();
    }
    if (JS_IsNull(value)) return Json();
    if (JS_IsBool(value)) return Json(JS_VALUE_GET_BOOL(value) != 0);
    if (JS_IsNumber(value)) {
      double d = 0;
      if (JS_ToFloat64(ctx_, &d, value) < 0) {
        JS_GetException(ctx_);
        return Json();
      }
      if (!std::isfinite(d)) return Json();  // NaN/Inf 不是合法 JSON
      if (std::floor(d) == d && std::fabs(d) <= kMaxExactInt) {
        return Json(static_cast<std::int64_t>(d));
      }
      return Json(d);
    }
    if (JS_IsString(value)) return Json(ToUtf8(ctx_, value));
    if (JS_IsBigInt(ctx_, value)) return Json(ToUtf8(ctx_, value));
    if (JS_IsFunction(ctx_, value)) {
      // 函数 props：存表，序列化成标记。
      const std::string id = FnRegistryFor(ctx_).Store(ctx_, value);
      JsonObject obj;
      obj.emplace_back("__fn", Json(id));
      return Json(std::move(obj));
    }
    if (JS_IsObject(value)) return WriteObject(value);
    return Json();
  }

 private:
  Json WriteObject(JSValueConst value) {
    const void* ptr = JS_VALUE_GET_PTR(value);
    if (ptr != nullptr && path_.count(ptr) != 0) {
      // 循环引用：中断，绝不再往下递归（否则栈溢出）。
      JsonObject cycle;
      cycle.emplace_back("__cycle", Json(true));
      return Json(std::move(cycle));
    }
    if (depth_ >= kMaxDepth) {
      JsonObject deep;
      deep.emplace_back("__depth", Json(true));
      return Json(std::move(deep));
    }
    if (ptr != nullptr) path_.insert(ptr);
    ++depth_;

    Json out;
    if (JS_IsArray(ctx_, value) == 1) {
      JsonArray arr;
      for (std::uint32_t i = 0;; ++i) {
        JSValue item = JS_GetPropertyUint32(ctx_, value, i);
        if (JS_IsException(item)) {
          JS_GetException(ctx_);
          break;
        }
        if (JS_IsUndefined(item)) {  // 稀疏数组到末尾
          JS_FreeValue(ctx_, item);
          break;
        }
        bool skip = false;
        Json v = Write(item, &skip);
        JS_FreeValue(ctx_, item);
        arr.push_back(skip ? Json() : std::move(v));
      }
      out = Json(std::move(arr));
    } else {
      JsonObject obj;
      JSPropertyEnum* props = nullptr;
      std::uint32_t count = 0;
      if (JS_GetOwnPropertyNames(ctx_, &props, &count, value,
                                 JS_GPN_STRING_MASK | JS_GPN_ENUM_ONLY) == 0) {
        for (std::uint32_t i = 0; i < count; ++i) {
          const char* name = JS_AtomToCString(ctx_, props[i].atom);
          if (name == nullptr) {
            JS_GetException(ctx_);
            continue;
          }
          std::string key(name);
          JS_FreeCString(ctx_, name);
          JSValue member = JS_GetProperty(ctx_, value, props[i].atom);
          if (JS_IsException(member)) {
            JS_GetException(ctx_);
            continue;
          }
          bool skip = false;
          Json v = Write(member, &skip);
          JS_FreeValue(ctx_, member);
          if (!skip) obj.emplace_back(std::move(key), std::move(v));
        }
        JS_FreePropertyEnum(ctx_, props, count);
      } else {
        JS_GetException(ctx_);
      }
      out = Json(std::move(obj));
    }

    --depth_;
    if (ptr != nullptr) path_.erase(ptr);
    return out;
  }

  static constexpr int kMaxDepth = 64;
  JSContext* ctx_;
  std::set<const void*> path_;
  int depth_ = 0;
};

bool HasOwnString(JSContext* ctx, JSValueConst obj, const char* name) {
  JSAtom atom = JS_NewAtomLen(ctx, name, std::strlen(name));
  if (atom == JS_ATOM_NULL) return false;
  JSPropertyDescriptor desc{};
  const int found = JS_GetOwnProperty(ctx, &desc, obj, atom);
  JS_FreeAtom(ctx, atom);
  if (found <= 0) return false;
  JS_FreeValue(ctx, desc.value);
  JS_FreeValue(ctx, desc.getter);
  JS_FreeValue(ctx, desc.setter);
  return true;
}

/// 组件/元素的 type -> 字符串。
std::string TypeName(JSContext* ctx, JSValueConst type) {
  if (JS_IsString(type)) return ToUtf8(ctx, type);
  if (JS_IsFunction(ctx, type)) {
    // 函数型组件：把函数存进表里，Dart 侧可以用 "comp:<id>" 再请内核渲染它。
    const std::string id = FnRegistryFor(ctx).Store(ctx, type);
    return "comp:" + id;
  }
  if (JS_IsNull(type) || JS_IsUndefined(type)) return "#fragment";
  return "#fragment";
}

/// 判断一个 JS 对象是不是 React 元素（有 type / $$typeof）。
bool LooksLikeElement(JSContext* ctx, JSValueConst obj) {
  return HasOwnString(ctx, obj, "type") || HasOwnString(ctx, obj, "$$typeof");
}

}  // namespace

// --------------------------------------------------------------- FnRegistry

std::string FnRegistry::Store(JSContext* ctx, JSValueConst fn) {
  const void* ptr = JS_VALUE_GET_PTR(fn);
  if (ptr != nullptr) {
    auto it = by_ptr_.find(ptr);
    if (it != by_ptr_.end()) return it->second;
  }
  const std::string id = "fn:" + std::to_string(next_id_++);
  fns_.emplace(id, JS_DupValue(ctx, fn));
  if (ptr != nullptr) by_ptr_.emplace(ptr, id);
  return id;
}

JSValue FnRegistry::Lookup(JSContext* ctx, std::string_view id) const {
  (void)ctx;
  auto it = fns_.find(std::string(id));
  if (it == fns_.end()) return JS_UNDEFINED;
  return it->second;
}

bool FnRegistry::Erase(JSContext* ctx, std::string_view id) {
  auto it = fns_.find(std::string(id));
  if (it == fns_.end()) return false;
  const void* ptr = JS_VALUE_GET_PTR(it->second);
  JS_FreeValue(ctx, it->second);
  fns_.erase(it);
  if (ptr != nullptr) by_ptr_.erase(ptr);
  return true;
}

void FnRegistry::Clear(JSContext* ctx) {
  for (auto& kv : fns_) JS_FreeValue(ctx, kv.second);
  fns_.clear();
  by_ptr_.clear();
}

std::vector<std::string> FnRegistry::ids() const {
  std::vector<std::string> out;
  out.reserve(fns_.size());
  for (const auto& kv : fns_) out.push_back(kv.first);
  return out;
}

FnRegistry& FnRegistryFor(JSContext* ctx) { return StateFor(ctx)->fns; }

void DropFnRegistry(JSContext* ctx) {
  auto& states = States();
  auto it = states.find(ctx);
  if (it == states.end()) return;
  it->second->fns.Clear(ctx);
  states.erase(it);
}

// -------------------------------------------------------------- 元素序列化

Json SerializeValue(JSContext* ctx, JSValueConst value) {
  ValueWriter writer(ctx);
  bool skip = false;
  Json out = writer.Write(value, &skip);
  return skip ? Json() : out;
}

namespace {

/// 取全局同名函数（不存在/不是函数返回 JS_UNDEFINED）。
JSValue GlobalFunction(JSContext* ctx, const char* name) {
  JSValue global = JS_GetGlobalObject(ctx);
  if (JS_IsException(global)) {
    JS_GetException(ctx);
    return JS_UNDEFINED;
  }
  JSValue fn = JS_GetPropertyStr(ctx, global, name);
  JS_FreeValue(ctx, global);
  if (JS_IsException(fn)) {
    JS_GetException(ctx);
    return JS_UNDEFINED;
  }
  if (!JS_IsFunction(ctx, fn)) {
    JS_FreeValue(ctx, fn);
    return JS_UNDEFINED;
  }
  return fn;
}

/// 消费当前异常并取可读文本（不调用方负责）。
std::string TakeJsError(JSContext* ctx) {
  JSValue exception = JS_GetException(ctx);
  std::string text = "JS 抛出异常";
  if (JS_IsObject(exception)) {
    JSValue message = JS_GetPropertyStr(ctx, exception, "message");
    if (!JS_IsException(message) && !JS_IsUndefined(message)) {
      std::string got = ToUtf8(ctx, message);
      if (!got.empty()) text = got;
    }
    if (JS_IsException(message)) JS_GetException(ctx);
    JS_FreeValue(ctx, message);
    JSValue name = JS_GetPropertyStr(ctx, exception, "name");
    if (!JS_IsException(name) && JS_IsString(name)) {
      std::string prefix = ToUtf8(ctx, name);
      if (!prefix.empty() && text.rfind(prefix, 0) != 0) text = prefix + ": " + text;
    }
    if (JS_IsException(name)) JS_GetException(ctx);
    JS_FreeValue(ctx, name);
  } else {
    std::string got = ToUtf8(ctx, exception);
    if (!got.empty()) text = got;
  }
  JS_FreeValue(ctx, exception);
  return text;
}

/// 元素树序列化器。
///
/// 单独一个类而不是自由函数，是为了持有「当前递归路径上的对象指针」集合：
/// React 元素树完全可能是自引用的（组件里把父节点塞进 props），元素级递归
/// 也必须能中断，否则直接栈溢出——ValueWriter 里的循环检测只覆盖值层面。
///
/// 嵌套组件（本文件的核心职责之二）
/// --------------------------------
/// type 是函数（或 memo/forwardRef/lazy/Provider/Consumer 这类对象）时，**就地展开**：
/// 把 type + props + 该元素在树里的路径交给 JS 侧的 __dshExpandComponent，
/// 由它在协调器的 fiber 上下文里调用组件（组件里的 useState 因此落在正确的
/// fiber 槽位，不会报 "hook 在 fiber 外"），再把返回值递归序列化。
///
/// 展开会话由 render_rpc.cc 用 __dshExpandBegin/__dshExpandEnd 打开与关闭；
/// 没有活跃会话（例如探针直接调 SerializeElement）时退回旧行为，把函数组件
/// 序列化成 "comp:fn:N"。
class ElementWriter final {
 public:
  explicit ElementWriter(JSContext* ctx) : ctx_(ctx) {
    expand_component_ = GlobalFunction(ctx_, "__dshExpandComponent");
    if (!JS_IsUndefined(expand_component_)) {
      expand_active_ = GlobalFunction(ctx_, "__dshExpandActive");
      expanding_ = IsExpandActive();
    }
  }

  ~ElementWriter() {
    if (!JS_IsUndefined(expand_component_)) JS_FreeValue(ctx_, expand_component_);
    if (!JS_IsUndefined(expand_active_)) JS_FreeValue(ctx_, expand_active_);
  }

  ElementWriter(const ElementWriter&) = delete;
  ElementWriter& operator=(const ElementWriter&) = delete;

  Json Write(JSValueConst element) {
    // 已经有过一次展开失败：后面的节点不再产出，树里只留那个 #error 节点，
    // 由 render_rpc 把错误原文回给客户端（不吞错、不糊成空白）。
    if (failed_) return Json();
    if (IsFalseyChild(element)) return Json();
    if (JS_IsString(element) || JS_IsNumber(element)) {
      JsonObject text;
      text.emplace_back("type", Json(std::string("#text")));
      JsonObject props;
      props.emplace_back("value", SerializeValue(ctx_, element));
      text.emplace_back("props", Json(std::move(props)));
      text.emplace_back("children", Json(JsonArray{}));
      return Json(std::move(text));
    }
    if (JS_IsArray(ctx_, element) == 1) {
      return WriteArrayAsFragment(element);
    }
    if (!JS_IsObject(element)) return Json();

    const void* ptr = JS_VALUE_GET_PTR(element);
    if (ptr != nullptr && path_.count(ptr) != 0) {
      // 元素级循环引用：中断。Dart 侧看到 __cycle 就知道这里断了。
      JsonObject cycle;
      cycle.emplace_back("type", Json(std::string("#cycle")));
      cycle.emplace_back("props", Json(JsonObject{}));
      cycle.emplace_back("children", Json(JsonArray{}));
      return Json(std::move(cycle));
    }
    if (depth_ >= kMaxDepth) {
      JsonObject deep;
      deep.emplace_back("type", Json(std::string("#depth")));
      deep.emplace_back("props", Json(JsonObject{}));
      deep.emplace_back("children", Json(JsonArray{}));
      return Json(std::move(deep));
    }

    if (!LooksLikeElement(ctx_, element)) {
      // 不是元素（普通对象/函数）：退回通用值序列化。
      return SerializeValue(ctx_, element);
    }

    if (ptr != nullptr) path_.insert(ptr);
    ++depth_;

    JSValue type_val = JS_GetPropertyStr(ctx_, element, "type");
    if (JS_IsException(type_val)) {
      JS_GetException(ctx_);
      type_val = JS_UNDEFINED;
    }

    Json key_json;
    JSValue key_val = JS_GetPropertyStr(ctx_, element, "key");
    if (JS_IsException(key_val)) {
      JS_GetException(ctx_);
    } else if (!JS_IsUndefined(key_val) && !JS_IsNull(key_val)) {
      key_json = SerializeValue(ctx_, key_val);
    }
    JS_FreeValue(ctx_, key_val);

    // ---- 函数组件：就地展开到它的 fiber 里（不再序列化成 comp:fn:N）----
    //
    // 判定顺序：
    //   1) 字符串 type = 宿主标签（div/span/...）或 #text/#fragment 这类标记，
    //      照旧按元素处理；
    //   2) 其余（函数 / memo / forwardRef / lazy / Provider / Consumer）都是
    //      「要执行的组件」，交给协调器在 fiber 上下文里调用它；
    //   3) 没有展开会话（探针直接调 SerializeElement）时退回 comp:fn:N。
    if (!JS_IsString(type_val) && !JS_IsUndefined(type_val) &&
        !JS_IsNull(type_val) && expanding_) {
      Json expanded = ExpandComponent(element, type_val);
      JS_FreeValue(ctx_, type_val);
      --depth_;
      if (ptr != nullptr) path_.erase(ptr);
      return expanded;
    }

    const std::string type = TypeName(ctx_, type_val);
    JS_FreeValue(ctx_, type_val);

    Json props = WriteProps(element);
    JsonArray children = WriteChildren(element);

    --depth_;
    if (ptr != nullptr) path_.erase(ptr);

    JsonObject out;
    out.emplace_back("type", Json(type));
    out.emplace_back("key", std::move(key_json));
    out.emplace_back("props", std::move(props));
    out.emplace_back("children", Json(std::move(children)));
    return Json(std::move(out));
  }

 private:
  Json WriteArrayAsFragment(JSValueConst element) {
    JsonObject fragment;
    fragment.emplace_back("type", Json(std::string("#fragment")));
    fragment.emplace_back("props", Json(JsonObject{}));
    JsonArray children;
    for (std::uint32_t i = 0;; ++i) {
      JSValue item = JS_GetPropertyUint32(ctx_, element, i);
      if (JS_IsException(item)) {
        JS_GetException(ctx_);
        break;
      }
      if (JS_IsUndefined(item)) {
        JS_FreeValue(ctx_, item);
        break;
      }
      // 每个子节点占一个路径段：组件 fiber 的身份就是「元素在树里的路径」，
      // 路径唯一才能让同一位置的组件跨渲染复用 hooks 槽。
      const std::string saved = element_path_;
      element_path_ = saved + "." + std::to_string(i);
      Json child = Write(item);
      element_path_ = saved;
      JS_FreeValue(ctx_, item);
      if (!child.is_null()) children.push_back(std::move(child));
    }
    fragment.emplace_back("children", Json(std::move(children)));
    return Json(std::move(fragment));
  }

  Json WriteProps(JSValueConst element) {
    JsonObject props;
    JSValue props_val = JS_GetPropertyStr(ctx_, element, "props");
    if (JS_IsException(props_val) || !JS_IsObject(props_val)) {
      if (JS_IsException(props_val)) JS_GetException(ctx_);
      JS_FreeValue(ctx_, props_val);
      return Json(std::move(props));
    }
    JSPropertyEnum* table = nullptr;
    std::uint32_t count = 0;
    if (JS_GetOwnPropertyNames(ctx_, &table, &count, props_val,
                               JS_GPN_STRING_MASK | JS_GPN_ENUM_ONLY) != 0) {
      JS_GetException(ctx_);
      JS_FreeValue(ctx_, props_val);
      return Json(std::move(props));
    }
    for (std::uint32_t i = 0; i < count; ++i) {
      const char* name = JS_AtomToCString(ctx_, table[i].atom);
      if (name == nullptr) {
        JS_GetException(ctx_);
        continue;
      }
      std::string name_str(name);
      JS_FreeCString(ctx_, name);
      // children / key 由外层字段承载，ref 是 JS 侧对象（不可 JSON 化）。
      if (name_str == "children" || name_str == "key" || name_str == "ref") {
        continue;
      }
      JSValue member = JS_GetProperty(ctx_, props_val, table[i].atom);
      if (JS_IsException(member)) {
        JS_GetException(ctx_);
        continue;
      }
      bool skippable = false;
      Json value = SerializeValue(ctx_, member);
      JS_FreeValue(ctx_, member);
      (void)skippable;
      // 函数 prop 额外带上事件名：Dart 侧按 __ev 分派（onChange/onKeyDown…），
      // 不必从 prop 名反推语义，也不会因为把回调挂在嵌套对象里而丢名字。
      if (value.is_object() && value.find("__fn") != nullptr &&
          value.find("__ev") == nullptr) {
        value["__ev"] = Json(name_str);
      }
      // undefined prop 与「没有这个 prop」等价，直接丢掉。
      if (!value.is_null()) props.emplace_back(std::move(name_str), std::move(value));
    }
    JS_FreePropertyEnum(ctx_, table, count);
    JS_FreeValue(ctx_, props_val);
    return Json(std::move(props));
  }

  JsonArray WriteChildren(JSValueConst element) {
    JsonArray children;
    JSValue children_val = JS_GetPropertyStr(ctx_, element, "children");
    if (JS_IsException(children_val)) {
      JS_GetException(ctx_);
      return children;
    }
    if (JS_IsUndefined(children_val) || JS_IsNull(children_val)) {
      JS_FreeValue(ctx_, children_val);
      // 手搓元素可能把 children 放在 props 里。
      JSValue props_val = JS_GetPropertyStr(ctx_, element, "props");
      if (JS_IsException(props_val)) {
        JS_GetException(ctx_);
        return children;
      }
      JSValue inner = JS_IsObject(props_val)
                          ? JS_GetPropertyStr(ctx_, props_val, "children")
                          : JS_UNDEFINED;
      JS_FreeValue(ctx_, props_val);
      if (!JS_IsException(inner) && !JS_IsUndefined(inner) && !JS_IsNull(inner)) {
        AppendChildren(inner, &children);
      } else if (JS_IsException(inner)) {
        JS_GetException(ctx_);
      }
      JS_FreeValue(ctx_, inner);
      return children;
    }
    AppendChildren(children_val, &children);
    JS_FreeValue(ctx_, children_val);
    return children;
  }

  void AppendChildren(JSValueConst src, JsonArray* out) {
    if (JS_IsArray(ctx_, src) != 1) {
      Json single = Write(src);
      if (!single.is_null()) out->push_back(std::move(single));
      return;
    }
    for (std::uint32_t i = 0;; ++i) {
      JSValue item = JS_GetPropertyUint32(ctx_, src, i);
      if (JS_IsException(item)) {
        JS_GetException(ctx_);
        break;
      }
      if (JS_IsUndefined(item)) {
        JS_FreeValue(ctx_, item);
        break;
      }
      const std::string saved = element_path_;
      element_path_ = saved + "." + std::to_string(i);
      Json child = Write(item);
      element_path_ = saved;
      JS_FreeValue(ctx_, item);
      if (!child.is_null()) out->push_back(std::move(child));
    }
  }

  /// 展开会话是否活跃（协调器装了才可能活跃）。
  bool IsExpandActive() {
    if (JS_IsUndefined(expand_active_)) return false;
    JSValue out = JS_Call(ctx_, expand_active_, JS_UNDEFINED, 0, nullptr);
    if (JS_IsException(out)) {
      JS_GetException(ctx_);
      return false;
    }
    const int truthy = JS_ToBool(ctx_, out);
    JS_FreeValue(ctx_, out);
    return truthy == 1;
  }

  /// 组件类型 -> 可读名字（函数名 / displayName；没有就用 <anonymous>）。
  std::string ComponentLabel(JSValueConst type) const {
    const char* keys[] = {"displayName", "name"};
    for (const char* key : keys) {
      JSValue name = JS_GetPropertyStr(ctx_, type, key);
      if (JS_IsException(name)) {
        JS_GetException(ctx_);
        continue;
      }
      if (JS_IsString(name)) {
        const std::string text = ToUtf8(ctx_, name);
        JS_FreeValue(ctx_, name);
        if (!text.empty()) return text;
        continue;
      }
      JS_FreeValue(ctx_, name);
    }
    return "<anonymous>";
  }

  /// 错误节点：tree 里留一个明确的 #error，render_rpc 据此把整次渲染判失败。
  static Json ErrorNode(const std::string& path, const std::string& message) {
    JsonObject props;
    props.emplace_back("message", Json(message));
    props.emplace_back("path", Json(path));
    JsonObject out;
    out.emplace_back("type", Json(std::string("#error")));
    out.emplace_back("props", Json(std::move(props)));
    out.emplace_back("children", Json(JsonArray{}));
    return Json(std::move(out));
  }

  /// 就地展开一个函数组件（含 memo / forwardRef / lazy / Provider / Consumer）：
  /// 把 type + props + 路径交给协调器，由它在 fiber 上下文里调用组件，再递归序列化返回值。
  Json ExpandComponent(JSValueConst element, JSValueConst type) {
    // 组件嵌套深度上限：A 渲染 B、B 又渲染 A 这类互相引用的组件会无限递归，
    // 元素级 depth_ 挡不住（每层展开完就减回去了），所以单独计数。
    if (component_depth_ >= kMaxComponentDepth) {
      component_depth_ = 0;
      JsonObject deep;
      deep.emplace_back("type", Json(std::string("#depth")));
      deep.emplace_back("props", Json(JsonObject{}));
      deep.emplace_back("children", Json(JsonArray{}));
      return Json(std::move(deep));
    }
    ++component_depth_;
    Json result = ExpandComponentInner(element, type);
    --component_depth_;
    return result;
  }

  Json ExpandComponentInner(JSValueConst element, JSValueConst type) {
    JSValue props = JS_GetPropertyStr(ctx_, element, "props");
    if (JS_IsException(props)) {
      JS_GetException(ctx_);
      props = JS_NewObject(ctx_);
    } else if (!JS_IsObject(props)) {
      JS_FreeValue(ctx_, props);
      props = JS_NewObject(ctx_);
    }

    const std::string element_path = element_path_;
    const std::string parent_component =
        component_stack_.empty() ? std::string() : component_stack_.back();
    JSValue argv[4] = {
        JS_DupValue(ctx_, type),
        props,
        JS_NewStringLen(ctx_, element_path.data(), element_path.size()),
        JS_NewStringLen(ctx_, parent_component.data(), parent_component.size()),
    };
    JSValue out = JS_Call(ctx_, expand_component_, JS_UNDEFINED, 4, argv);
    for (JSValue& arg : argv) JS_FreeValue(ctx_, arg);

    if (JS_IsException(out)) {
      // 错误里带上组件名与路径：宿主只报 "not a function" 时，
      // 光看路径不知道是 GoalDock 还是它里面的 GoalBar 出的问题。
      const std::string label = element_path + "(" + ComponentLabel(type) + ")";
      const std::string message = TakeJsError(ctx_);
      failed_ = true;
      return ErrorNode(label, message);
    }

    // 组件返回值的根元素占一个合成路径段：否则「组件返回另一个组件」时
    // 两者会落到同一个路径上，fiber 身份冲突。
    const std::string saved_path = element_path_;
    element_path_ = element_path + "*";
    component_stack_.push_back(element_path);
    Json serialized = Write(out);
    component_stack_.pop_back();
    element_path_ = saved_path;
    JS_FreeValue(ctx_, out);
    return serialized;
  }

  static constexpr int kMaxDepth = 64;
  /// 组件嵌套深度上限（防止 A->B->A 这类互相渲染无限递归）。
  static constexpr int kMaxComponentDepth = 64;
  JSContext* ctx_;
  std::set<const void*> path_;
  int depth_ = 0;
  /// 当前路径上的组件祖先（最近的在末尾），给 useContext 找 Provider 用。
  std::vector<std::string> component_stack_;
  /// 元素在树里的路径（如 "r.0.1"）；组件 fiber 的身份与父链都靠它。
  std::string element_path_ = "r";
  JSValue expand_component_ = JS_UNDEFINED;  ///< 全局 __dshExpandComponent
  JSValue expand_active_ = JS_UNDEFINED;     ///< 全局 __dshExpandActive
  bool expanding_ = false;                   ///< 本次序列化是否就地展开组件
  int component_depth_ = 0;                  ///< 当前组件嵌套深度
  bool failed_ = false;                      ///< 展开已经失败（树里已放 #error）
};

}  // namespace

Json SerializeElement(JSContext* ctx, JSValueConst element) {
  ElementWriter writer(ctx);
  return writer.Write(element);
}

// ------------------------------------------------------------ Json -> JS

JSValue JsonToJs(JSContext* ctx, const Json& value) {
  switch (value.type()) {
    case Json::Type::kNull:
      return JS_NULL;
    case Json::Type::kBool:
      return JS_NewBool(ctx, value.as_bool());
    case Json::Type::kNumber: {
      const double d = value.as_double();
      if (std::floor(d) == d && std::fabs(d) <= kMaxExactInt) {
        return JS_NewInt64(ctx, static_cast<std::int64_t>(d));
      }
      return JS_NewFloat64(ctx, d);
    }
    case Json::Type::kString:
      return JS_NewStringLen(ctx, value.as_string().data(), value.as_string().size());
    case Json::Type::kArray: {
      JSValue arr = JS_NewArray(ctx);
      if (JS_IsException(arr)) return arr;
      std::uint32_t i = 0;
      for (const Json& item : value.array()) {
        JSValue v = JsonToJs(ctx, item);
        if (JS_IsException(v)) {
          JS_FreeValue(ctx, arr);
          return v;
        }
        JS_SetPropertyUint32(ctx, arr, i++, v);
      }
      return arr;
    }
    case Json::Type::kObject: {
      JSValue obj = JS_NewObject(ctx);
      if (JS_IsException(obj)) return obj;
      for (const auto& kv : value.object()) {
        JSValue v = JsonToJs(ctx, kv.second);
        if (JS_IsException(v)) {
          JS_FreeValue(ctx, obj);
          return v;
        }
        JS_SetPropertyStr(ctx, obj, kv.first.c_str(), v);
      }
      return obj;
    }
  }
  return JS_NULL;
}

// ---------------------------------------------------------------- hooks shim

namespace {

/// 把第 index 个槽的当前值（请求里的 hookValues）转成 JS 值；没有则 undefined。
JSValue SlotValue(JSContext* ctx, HookRecord* record, int index) {
  if (record == nullptr || index < 0) return JS_UNDEFINED;
  const std::size_t at = static_cast<std::size_t>(index);
  if (at >= record->hook_values.size()) return JS_UNDEFINED;
  // hookReady 明确说「这个槽还没有值」时返回 undefined，让 hook 走初值/现算；
  // 没有 hookReady 的旧客户端退回「null 也算没值」（useState 存 null 的场景
  // 由新客户端显式声明，不会误判）。
  if (at < record->hook_ready.size() && record->hook_ready[at].is_bool() &&
      !record->hook_ready[at].as_bool()) {
    return JS_UNDEFINED;
  }
  return JsonToJs(ctx, record->hook_values[at]);
}

/// 取 deps（args[1]）并转成 Json；没有返回 null Json。
Json ReadDeps(JSContext* ctx, int argc, JSValueConst* argv) {
  if (argc < 2 || !JS_IsObject(argv[1])) return Json();
  return SerializeValue(ctx, argv[1]);
}

/// 记录一次 hook 调用；返回该槽的当前值（没有则 undefined）。
JSValue RecordCall(JSContext* ctx, int magic, int argc, JSValueConst* argv) {
  HookRecord* record = StateFor(ctx)->active;
  if (record == nullptr) return JS_UNDEFINED;

  const int index = record->next_index++;
  HookCall call;
  call.index = index;
  call.kind = HookKindName(magic);
  call.deps = Json();

  const bool is_effect = (magic == 1 || magic == 2);
  const bool wants_deps = is_effect || magic == 3 || magic == 5;

  // 初值：useState(0) / useRef(x) / useReducer(reducer, init) 的 args[0]。
  if (!is_effect && argc > 0) {
    JSValue init = JS_UNDEFINED;
    if (magic == 6 && argc > 1) {
      init = JS_DupValue(ctx, argv[1]);
    } else if (JS_IsFunction(ctx, argv[0]) && magic != 5) {
      // useState(() => 0) 这种惰性初值：直接求值，把结果当 initial 记下来。
      init = JS_Call(ctx, argv[0], JS_UNDEFINED, 0, nullptr);
      if (JS_IsException(init)) {
        JS_GetException(ctx);
        init = JS_UNDEFINED;
      }
    } else {
      init = JS_DupValue(ctx, argv[0]);
    }
    call.initial = SerializeValue(ctx, init);
    JS_FreeValue(ctx, init);
  } else {
    call.initial = Json();
  }

  if (wants_deps) call.deps = ReadDeps(ctx, argc, argv);

  JSValue current = SlotValue(ctx, record, index);
  // 「内核是否真的从 hookValues 拿到了历史值」——决定 hookCalls[].hasValue。
  // Dart 看到 hasValue=false 就知道这次用的是初值/现算值，可以自己决定要不要
  // 把它写回槽位（首渲染写回，后续渲染不会覆盖宿主已经推进的值）。
  bool from_history = true;
  // 旧客户端没有 hookReady：null 对 useMemo/useRef/useCallback/useReducer/
  // useContext 来说不可能是「有效历史值」（它们本来就该是对象/函数/初值），
  // 一律当作「还没有值」来处理，避免首渲染把 null 当成缓存返回。
  const bool has_ready_flag = static_cast<std::size_t>(index) < record->hook_ready.size();
  if (!has_ready_flag && JS_IsNull(current) &&
      (magic == 3 || magic == 4 || magic == 5 || magic == 6 || magic == 7)) {
    JS_FreeValue(ctx, current);
    current = JS_UNDEFINED;
  }
  if (JS_IsUndefined(current)) {
    from_history = false;
    if (static_cast<std::size_t>(index) >= record->hook_values.size()) {
      record->overflow = true;
    }
    // 没有历史值：退回初值（effect 类没有返回值）。
    if (is_effect) {
      current = JS_UNDEFINED;
    } else if (magic == 4) {
      // useRef：没有历史值时给一个 {current: initial}。
      current = JS_NewObject(ctx);
      if (argc > 0) {
        JS_SetPropertyStr(ctx, current, "current", JS_DupValue(ctx, argv[0]));
      }
    } else if (magic == 3) {
      // useMemo(fn, deps)：没有缓存就现算。
      current = (argc > 0 && JS_IsFunction(ctx, argv[0]))
                    ? JS_Call(ctx, argv[0], JS_UNDEFINED, 0, nullptr)
                    : JS_UNDEFINED;
      if (JS_IsException(current)) {
        JS_GetException(ctx);
        current = JS_UNDEFINED;
      }
    } else if (magic == 5) {
      // useCallback(fn, deps)：没有缓存就把 fn 原样给回去。
      current = argc > 0 ? JS_DupValue(ctx, argv[0]) : JS_UNDEFINED;
    } else if (magic == 7) {
      // useContext(ctx)：没有历史值就退回 context 的默认值。
      if (argc > 0 && JS_IsObject(argv[0])) {
        JSValue dv = JS_GetPropertyStr(ctx, argv[0], "defaultValue");
        if (JS_IsException(dv)) {
          JS_GetException(ctx);
          dv = JS_UNDEFINED;
        }
        if (JS_IsUndefined(dv)) {
          JS_FreeValue(ctx, dv);
          dv = JS_GetPropertyStr(ctx, argv[0], "_currentValue");
          if (JS_IsException(dv)) {
            JS_GetException(ctx);
            dv = JS_UNDEFINED;
          }
        }
        current = dv;
      }
    } else if (magic == 6) {
      current = argc > 1 ? JS_DupValue(ctx, argv[1]) : JS_UNDEFINED;
    } else {
      current = call.initial.is_null() ? JS_UNDEFINED
                                       : JsonToJs(ctx, call.initial);
    }
  }

  call.value = SerializeValue(ctx, current);
  call.has_value = from_history;

  // effect：deps 变了（或请求没带上次 deps）就要求跑一次。
  if (is_effect) {
    bool run = true;
    if (static_cast<std::size_t>(index) < record->hook_deps.size()) {
      const Json& prev = record->hook_deps[index];
      if (!prev.is_null() && !call.deps.is_null()) {
        run = !JsonEqual(prev, call.deps);
      }
    }
    JsonObject eff;
    eff.emplace_back("index", Json(static_cast<std::int64_t>(index)));
    eff.emplace_back("run", Json(run));
    eff.emplace_back("cleanup", Json(false));
    record->effects.push_back(Json(std::move(eff)));
  }

  record->calls.push_back(std::move(call));
  return current;
}

JSValue HookThunkMagic(JSContext* ctx, JSValueConst /*this_val*/, int argc,
                       JSValueConst* argv, int magic) {
  return RecordCall(ctx, magic, argc, argv);
}

/// createElement(type, props, ...children)。
JSValue CreateElement(JSContext* ctx, JSValueConst /*this_val*/, int argc,
                      JSValueConst* argv) {
  if (argc < 1) return JS_NULL;
  JSValue el = JS_NewObject(ctx);
  if (JS_IsException(el)) return el;

  JS_SetPropertyStr(ctx, el, "type", JS_DupValue(ctx, argv[0]));

  // 注意所有权：JS_NewObject 产出的值必须先释放再换成 dup，否则这个空对象
  // 永远留在 gc_obj_list 上（JS_FreeRuntime 的断言会直接 abort）。
  JSValue props = (argc > 1 && JS_IsObject(argv[1]) && !JS_IsNull(argv[1]))
                      ? JS_DupValue(ctx, argv[1])
                      : JS_NewObject(ctx);
  JSValue key = JS_GetPropertyStr(ctx, props, "key");
  if (!JS_IsException(key) && !JS_IsUndefined(key) && !JS_IsNull(key)) {
    JS_SetPropertyStr(ctx, el, "key", JS_DupValue(ctx, key));
  }
  JS_FreeValue(ctx, key);
  if (argc > 2) {
    JS_SetPropertyStr(ctx, props, "children", JS_NULL);  // 下面整体替换
    JSValue arr = JS_NewArray(ctx);
    std::uint32_t at = 0;
    for (int i = 2; i < argc; ++i) {
      JS_SetPropertyUint32(ctx, arr, at++, JS_DupValue(ctx, argv[i]));
    }
    JS_SetPropertyStr(ctx, el, "children", arr);
  }
  JS_SetPropertyStr(ctx, el, "props", props);
  return el;
}

void DefineGlobalFunction(JSContext* ctx, const char* name, JSCFunction* fn,
                          int length) {
  JSValue global = JS_GetGlobalObject(ctx);
  if (JS_IsException(global)) {
    JS_GetException(ctx);
    return;
  }
  JS_SetPropertyStr(ctx, global, name, JS_NewCFunction(ctx, fn, name, length));
  JS_FreeValue(ctx, global);
}

void DefineGlobalFunctionMagic(JSContext* ctx, const char* name,
                               JSCFunctionMagic* fn, int length, int magic) {
  JSValue global = JS_GetGlobalObject(ctx);
  if (JS_IsException(global)) {
    JS_GetException(ctx);
    return;
  }
  JS_SetPropertyStr(ctx, global, name,
                    JS_NewCFunctionMagic(ctx, fn, name, length,
                                         JS_CFUNC_generic_magic, magic));
  JS_FreeValue(ctx, global);
}

bool GlobalIsUndefined(JSContext* ctx, const char* name) {
  JSValue global = JS_GetGlobalObject(ctx);
  if (JS_IsException(global)) {
    JS_GetException(ctx);
    return false;
  }
  JSValue v = JS_GetPropertyStr(ctx, global, name);
  const bool is_undef = !JS_IsException(v) && JS_IsUndefined(v);
  if (JS_IsException(v)) JS_GetException(ctx);
  JS_FreeValue(ctx, v);
  JS_FreeValue(ctx, global);
  return is_undef;
}

}  // namespace

void InstallRenderShim(JSContext* ctx, HookRecord* record) {
  StateFor(ctx)->active = record;
  DefineGlobalFunctionMagic(ctx, "useState", HookThunkMagic, 1, 0);
  DefineGlobalFunctionMagic(ctx, "useEffect", HookThunkMagic, 2, 1);
  DefineGlobalFunctionMagic(ctx, "useLayoutEffect", HookThunkMagic, 2, 2);
  DefineGlobalFunctionMagic(ctx, "useMemo", HookThunkMagic, 2, 3);
  DefineGlobalFunctionMagic(ctx, "useRef", HookThunkMagic, 1, 4);
  DefineGlobalFunctionMagic(ctx, "useCallback", HookThunkMagic, 2, 5);
  DefineGlobalFunctionMagic(ctx, "useReducer", HookThunkMagic, 2, 6);
  DefineGlobalFunctionMagic(ctx, "useContext", HookThunkMagic, 1, 7);
}

void ClearRenderShim(JSContext* ctx) {
  auto& states = States();
  auto it = states.find(ctx);
  if (it != states.end()) it->second->active = nullptr;
}

void InstallElementShim(JSContext* ctx) {
  const bool need_react = GlobalIsUndefined(ctx, "React");
  const bool need_h = GlobalIsUndefined(ctx, "h");
  const bool need_cx = GlobalIsUndefined(ctx, "cx");
  if (!need_react && !need_h && !need_cx) return;

  JSValue global = JS_GetGlobalObject(ctx);
  if (JS_IsException(global)) {
    JS_GetException(ctx);
    return;
  }
  JSValue create = JS_NewCFunction(ctx, CreateElement, "createElement", 2);
  if (need_react) {
    JSValue react = JS_NewObject(ctx);
    JS_SetPropertyStr(ctx, react, "createElement", JS_DupValue(ctx, create));
    JS_SetPropertyStr(ctx, react, "Fragment", JS_NewString(ctx, "#fragment"));
    JS_SetPropertyStr(ctx, global, "React", react);
  }
  if (need_h) {
    JS_SetPropertyStr(ctx, global, "h", JS_DupValue(ctx, create));
  }
  if (need_cx) {
    JS_SetPropertyStr(ctx, global, "cx", JS_DupValue(ctx, create));
  }
  JS_FreeValue(ctx, create);
  JS_FreeValue(ctx, global);
}

// ------------------------------------------------------------ HookCalls 输出

void SerializeHookCalls(const HookRecord& record, Json* value) {
  if (value == nullptr) return;
  JsonArray calls;
  calls.reserve(record.calls.size());
  for (const HookCall& call : record.calls) {
    JsonObject item;
    item.emplace_back("index", Json(static_cast<std::int64_t>(call.index)));
    item.emplace_back("kind", Json(call.kind));
    item.emplace_back("initial", call.initial);
    item.emplace_back("value", call.value);
    item.emplace_back("hasValue", Json(call.has_value));
    item.emplace_back("deps", call.deps);
    calls.push_back(Json(std::move(item)));
  }
  (*value)["hookCalls"] = Json(std::move(calls));
  (*value)["effects"] = Json(record.effects);
  (*value)["hookCount"] = Json(static_cast<std::int64_t>(record.next_index));
  (*value)["hookOverflow"] = Json(record.overflow);
}

// -------------------------------------------------------------- 渲染运行时

namespace {
RenderRuntime& RuntimeSlot() {
  static RenderRuntime runtime;
  return runtime;
}
}  // namespace

void AttachRenderRuntime(const RenderRuntime& runtime) {
  RuntimeSlot() = runtime;
}

RenderRuntime CurrentRenderRuntime() { return RuntimeSlot(); }

}  // namespace dsh::pluginhost