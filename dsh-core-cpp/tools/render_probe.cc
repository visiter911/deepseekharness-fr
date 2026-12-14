// SPDX-License-Identifier: Apache-2.0
// tools/render_probe.cc —— React 元素树序列化探针。
//
// 验证 src/pluginhost/serialize.cc 的三件事：
//   1) 元素树递归序列化（含 #text 子节点、数组当 fragment）；
//   2) 函数 props -> {"__fn":"fn:N"}，且能按 id 回调；
//   3) 循环引用被中断（不栈溢出）、null/false 子节点被跳过。
// 另外跑一遍记录型 hooks：hookValues 从 C++ 传进去，检查 hookCalls/effects 对得上。
//
// 编译：quickjs 是 C99 + GNU 扩展（复合字面量、__attribute__((packed))、sys/time.h），
// MSVC 既编不过也用不上，所以这个探针按 NDK 交叉编译、推模拟器上跑（实测命令）：
//
//   clang++ --target=x86_64-linux-android24 //     --sysroot=<ndk>/toolchains/llvm/prebuilt/windows-x86_64/sysroot //     -O2 -fPIE -pie -static-libstdc++ -w //     -I include -I src/pluginhost/include -I third_party/quickjs //     tools/render_probe.cc src/pluginhost/serialize.cc src/foundation/json.cc //     third_party/quickjs/{quickjs,libregexp,libunicode,cutils,dtoa}.c //     -lm -o render_probe
//   adb push render_probe /data/local/tmp/ && adb shell /data/local/tmp/render_probe
//
// 非 MSVC 的桌面工具链上也可以直接 cmake --build --target dsh_render_probe
// （见 tools/CMakeLists.txt）。
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/pluginhost/js.h"
#include "dsh/pluginhost/serialize.h"

namespace {

void Print(const char* title, const dsh::Json& value) {
  std::printf("%s\n  %s\n", title, value.dump().c_str());
}

/// 执行一段 JS，返回求值结果（调用方释放）。
JSValue Eval(JSContext* ctx, const char* source) {
  JSValue out = JS_Eval(ctx, source, std::strlen(source), "<probe>",
                        JS_EVAL_TYPE_GLOBAL);
  if (JS_IsException(out)) {
    JSValue exception = JS_GetException(ctx);
    const char* text = JS_ToCString(ctx, exception);
    std::printf("  [JS 异常] %s\n", text == nullptr ? "(null)" : text);
    if (text != nullptr) JS_FreeCString(ctx, text);
    JS_FreeValue(ctx, exception);
    return JS_UNDEFINED;
  }
  return out;
}

}  // namespace

int main() {
  JSRuntime* runtime = JS_NewRuntime();
  JSContext* ctx = JS_NewContext(runtime);
  if (ctx == nullptr) {
    std::printf("JS_NewContext failed\n");
    return 1;
  }

  // ---------------------------------------------------------------- 1. 元素树
  dsh::pluginhost::InstallElementShim(ctx);
  JSValue element = Eval(ctx, R"JS(
    React.createElement('div', {className: 'goal-bar', dataN: 42, flag: true,
                                onClick: function () { return 'clicked'; }, note: undefined},
      React.createElement('span', {className: 'label'}, 'Hello'),
      null,
      false,
      React.createElement('b', null, 7),
      [React.createElement('i', null, 'a'), React.createElement('i', null, 'b')])
  )JS");
  if (!JS_IsException(element)) {
    const dsh::Json tree = dsh::pluginhost::SerializeElement(ctx, element);
    Print("[1] 元素树（函数 prop -> __fn，null/false 跳过，数组摊成 #fragment）", tree);
    JS_FreeValue(ctx, element);
  }

  // ---------------------------------------------------------------- 2. 回调
  {
    dsh::JsonArray args;
    args.push_back(dsh::Json(std::string("x")));
    // 直接从函数表里取第一个函数，证明 __fn 的 id 可用。
    auto& registry = dsh::pluginhost::FnRegistryFor(ctx);
    const std::vector<std::string> ids = registry.ids();
    std::printf("[2] 函数表 %zu 项", ids.size());
    if (!ids.empty()) {
      std::printf("，首项 %s", ids.front().c_str());
      JSValue fn = registry.Lookup(ctx, ids.front());
      JSValue argv[1] = {dsh::pluginhost::JsonToJs(ctx, args.front())};
      JSValue result = JS_Call(ctx, fn, JS_UNDEFINED, 1, argv);
      JS_FreeValue(ctx, argv[0]);
      if (JS_IsException(result)) {
        JSValue e = JS_GetException(ctx);
        const char* t = JS_ToCString(ctx, e);
        std::printf(" -> 调用异常: %s", t == nullptr ? "(null)" : t);
        if (t != nullptr) JS_FreeCString(ctx, t);
        JS_FreeValue(ctx, e);
      } else {
        std::printf(" -> 返回值 %s",
                    dsh::pluginhost::SerializeValue(ctx, result).dump().c_str());
        JS_FreeValue(ctx, result);
      }
    }
    std::printf("\n");
  }

  // ---------------------------------------------------------------- 3. 循环引用
  JSValue cyclic = Eval(ctx, R"JS(
    (function () {
      const a = {type: 'div', props: {}};
      const b = {type: 'span', props: {}, children: [a]};
      a.props = {child: b};
      a.children = [b];
      return a;
    })()
  )JS");
  if (!JS_IsException(cyclic)) {
    Print("[3] 循环引用（输出 __cycle 并中断，不栈溢出）",
          dsh::pluginhost::SerializeElement(ctx, cyclic));
    JS_FreeValue(ctx, cyclic);
  }

  // ---------------------------------------------------------------- 4. hooks
  {
    dsh::pluginhost::HookRecord record;
    dsh::JsonArray values;
    values.push_back(dsh::Json(std::int64_t(7)));         // useState 当前值
    values.push_back(dsh::Json());                        // useEffect 无返回值
    values.push_back(dsh::Json());                        // useMemo 现算
    values.push_back(dsh::Json(std::string("hi")));       // useRef 当前值（这里给字符串也行）
    record.hook_values = values;
    dsh::JsonArray ready;
    ready.push_back(dsh::Json(true));   // useState 已有历史值 7
    ready.push_back(dsh::Json(true));   // useEffect 已初始化
    ready.push_back(dsh::Json(false));  // useMemo 还没算过 -> 内核现算
    ready.push_back(dsh::Json(true));   // useRef 已有对象
    record.hook_ready = ready;
    dsh::JsonArray deps;
    deps.push_back(dsh::Json());
    dsh::JsonArray effect_deps;
    effect_deps.push_back(dsh::Json(std::int64_t(7)));
    deps.push_back(dsh::Json(effect_deps));
    deps.push_back(dsh::Json());
    deps.push_back(dsh::Json());
    record.hook_deps = deps;

    dsh::pluginhost::InstallRenderShim(ctx, &record);
    JSValue js = Eval(ctx, R"JS(
      (function () {
        const count = useState(0);
        useEffect(function () { return function () {}; }, [count]);
        const memo = useMemo(function () { return count * 2; }, [count]);
        const ref = useRef('init');
        const cb = useCallback(function () { return 1; }, []);
        return React.createElement('div', {value: count}, String(memo), String(ref));
      })()
    )JS");
    dsh::pluginhost::ClearRenderShim(ctx);
    if (!JS_IsException(js)) {
      Print("[4] hook 渲染出的元素", dsh::pluginhost::SerializeElement(ctx, js));
      JS_FreeValue(ctx, js);
    }
    dsh::Json hooks;
    dsh::pluginhost::SerializeHookCalls(record, &hooks);
    Print("[4] hookCalls / effects", hooks);
  }

  dsh::pluginhost::DropFnRegistry(ctx);
  JS_FreeContext(ctx);
  JS_FreeRuntime(runtime);
  std::printf("\nrender probe done\n");
  return 0;
}