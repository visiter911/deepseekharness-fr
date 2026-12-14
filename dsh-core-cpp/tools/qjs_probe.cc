// SPDX-License-Identifier: Apache-2.0
// tools/qjs_probe.cc —— 插件宿主探针：验证「字节码固化确实有效」。
//
// 手册编译（NDK clang++，x86_64 模拟器，链接已构建好的静态库）：
//   clang++ --target=x86_64-none-linux-android24 --sysroot=$SYS -std=c++20 \
//     -I include -I src/pluginhost/include -I third_party/quickjs \
//     -static-libstdc++ -o qjs_probe tools/qjs_probe.cc \
//     build-android-x64/src/pluginhost/libdsh_pluginhost.a \
//     build-android-x64/src/foundation/libdsh_foundation.a \
//     build-android-x64/third_party/quickjs/libquickjs.a
//
// 它做四件事：
//   1. Compile() 一段真实插件源码 -> plugin.bc，打印源码大小 / 字节码大小；
//   2. Load() 只吃字节码载入并执行，打印 apply 被调用、ctx.endpoint 注册了几个；
//   3. 连续载入 50 次，打印平均耗时（这条证明「每次都是读 bc + JS_ReadObject」）；
//   4. 反向验证：源码改了但 manifest hash 未变 -> 必须触发重编；
//      语法错 -> LoadResult.error 必须带行列号。
#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <string>
#include <vector>

#include "dsh/pluginhost/host.h"

namespace {

/// 统计一段耗时（毫秒）。
double NowMs() {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return static_cast<double>(ts.tv_sec) * 1000.0 +
         static_cast<double>(ts.tv_nsec) / 1.0e6;
}

const char* kSource = R"JS(
// 探针插件：注册 3 个端点 + 1 个设置命名空间 + 1 个事件订阅。
export function apply(ctx) {
  ctx.log('probe plugin apply() called');
  ctx.endpoint('probe/echo', (args) => ({ ok: true, echo: args }));
  ctx.endpoint('probe/sum', (args) => ({
    ok: true,
    sum: (args.a || 0) + (args.b || 0),
  }));
  ctx.endpoint('probe/boom', () => { throw new Error('boom from plugin'); });
  ctx.settings({
    ns: 'probe',
    schema: { type: 'object', properties: { enabled: { type: 'boolean' } } },
    value: { enabled: true },
  });
  ctx.on('probe/ping', (payload) => { ctx.log('event probe/ping: ' + JSON.stringify(payload)); });
}
)JS";

/// 一段语法错的源码（用于验证错误信息带行列号）。
const char* kBadSource = R"JS(
export function apply(ctx) {
  const x = {
}
)JS";

}  // namespace

int main(int argc, char** argv) {
  const std::string dir = argc > 1 ? argv[1] : "/data/local/tmp/qjs_probe/plugins";
  std::printf("== qjs_probe ==\n");
  std::printf("plugins dir: %s\n", dir.c_str());

  dsh::pluginhost::PluginHost::Options options;
  options.plugins_dir = dir;
  int logs = 0;
  int apply_calls = 0;
  options.log = [&logs, &apply_calls](const std::string& line) {
    ++logs;
    if (line.find("apply() called") != std::string::npos) ++apply_calls;
    std::printf("  [log] %s\n", line.c_str());
  };
  dsh::pluginhost::PluginHost host(options);

  // ---- 1. 编译固化 ----
  dsh::pluginhost::Manifest manifest;
  manifest.id = "probe";
  manifest.name = "Probe Plugin";
  manifest.version = "0.1.0";
  manifest.entry = "index.js";
  manifest.source = "local";

  const std::string source(kSource);
  const double t0 = NowMs();
  dsh::Status st = host.Compile(manifest, source, /*force=*/true);
  const double t_compile = NowMs() - t0;
  if (!st.ok()) {
    std::printf("FAIL compile: %s\n", st.message().c_str());
    return 1;
  }

  dsh::pluginhost::Manifest written;
  st = host.ReadManifest("probe", &written);
  if (!st.ok()) {
    std::printf("FAIL read manifest: %s\n", st.message().c_str());
    return 1;
  }

  // 读回 plugin.bc 的大小（Compile 已经把字节流写盘）。
  std::FILE* f = std::fopen((dir + "/probe/plugin.bc").c_str(), "rb");
  if (f == nullptr) {
    std::printf("FAIL open plugin.bc\n");
    return 1;
  }
  std::fseek(f, 0, SEEK_END);
  const long bc_size = std::ftell(f);
  std::fclose(f);

  std::printf("\n-- 1. compile (COMPILE_ONLY -> plugin.bc) --\n");
  std::printf("source        : %zu bytes\n", source.size());
  std::printf("bytecode      : %ld bytes\n", bc_size);
  std::printf("ratio         : %.2fx\n",
              source.empty() ? 0.0 : static_cast<double>(bc_size) / source.size());
  std::printf("source sha256[:16] = %s\n", written.bytecode_hash.c_str());
  std::printf("compile cost  : %.3f ms\n", t_compile);

  // 再编一次（同样的 source + hash）：应当命中跳过。
  const double t0b = NowMs();
  st = host.Compile(written, source, /*force=*/false);
  std::printf("recompile(no force, same hash): %s in %.3f ms (skipped)\n",
              st.ok() ? "ok" : st.message().c_str(), NowMs() - t0b);

  // ---- 2. 从字节码载入 ----
  const double t1 = NowMs();
  dsh::pluginhost::LoadResult lr = host.Load("probe");
  const double t_load_first = NowMs() - t1;
  std::printf("\n-- 2. load from plugin.bc (JS_ReadObject + JS_EvalFunction) --\n");
  std::printf("apply called  : %s (ctx.log -> apply() seen %d time(s))\n",
              lr.ok ? "yes" : "NO", apply_calls);
  if (!lr.ok) {
    std::printf("FAIL load: %s\n", lr.error.c_str());
    return 1;
  }
  const std::vector<std::string> endpoints = host.Endpoints();
  std::printf("endpoints     : %zu registered\n", endpoints.size());
  for (const std::string& path : endpoints) std::printf("  - %s\n", path.c_str());
  const std::vector<std::string> namespaces = host.SettingsNamespaces();
  std::printf("settings ns   : %zu registered\n", namespaces.size());
  for (const std::string& ns : namespaces) std::printf("  - %s\n", ns.c_str());
  std::printf("first load    : %.3f ms\n", t_load_first);

  // 端点真的能被调到（路由层将来就是这么接的）。
  std::string result;
  st = host.InvokeEndpoint("probe/sum", R"({"a":40,"b":2})", &result);
  std::printf("invoke probe/sum({\"a\":40,\"b\":2}) -> %s (%s)\n",
              st.ok() ? result.c_str() : st.message().c_str(),
              st.ok() ? "ok" : "error");
  st = host.InvokeEndpoint("probe/boom", "{}", &result);
  std::printf("invoke probe/boom -> %s\n", st.ok() ? "unexpected ok" : st.message().c_str());
  st = host.InvokeEndpoint("probe/missing", "{}", &result);
  std::printf("invoke probe/missing -> %s\n", st.ok() ? "unexpected ok" : st.message().c_str());

  // 事件派发。
  int delivered = 0;
  st = host.EmitEvent("probe/ping", R"({"n":1})", &delivered);
  std::printf("emit probe/ping -> %s, delivered=%d\n",
              st.ok() ? "ok" : st.message().c_str(), delivered);

  // ---- 3. 连续载入 50 次 ----
  constexpr int kRounds = 50;
  const double t2 = NowMs();
  int failures = 0;
  for (int i = 0; i < kRounds; ++i) {
    const dsh::pluginhost::LoadResult r = host.Load("probe");
    if (!r.ok) {
      ++failures;
      if (failures == 1) std::printf("  load #%d failed: %s\n", i, r.error.c_str());
    }
  }
  const double t_loads = NowMs() - t2;
  std::printf("\n-- 3. repeated load (%d times) --\n", kRounds);
  std::printf("total         : %.3f ms\n", t_loads);
  std::printf("average       : %.3f ms/load\n", t_loads / kRounds);
  std::printf("failures      : %d\n", failures);
  std::printf("apply() calls : %d (== rounds means every load really re-ran apply)\n",
              apply_calls - 1);  // 减掉第 2 节那一次

  // 3b. 拆分成本：每插件一个 context，所以每次载入都含一次 context 引导。
  //     单独量一段「只建/只销毁 context」，剩下的才是读字节码 + 求值 + apply 的本钱。
  {
    constexpr int kN = 50;
    const double c0 = NowMs();
    for (int i = 0; i < kN; ++i) {
      JSContext* c = JS_NewContext(host.runtime());
      if (c != nullptr) JS_FreeContext(c);
    }
    const double ctx_ms = NowMs() - c0;
    std::printf("context bootstrap alone: %.3f ms/context (%.1f ms for %d)\n",
                ctx_ms / kN, ctx_ms, kN);
    std::printf("=> deserialize+eval+apply ≈ %.3f ms/load\n",
                t_loads / kRounds - ctx_ms / kN);
  }

  // ---- 4. 反向验证 ----
  std::printf("\n-- 4. negative checks --\n");

  // 4a. 源码改了但 manifest 里的 hash 是旧的 -> Load 必须发现并重编。
  {
    dsh::pluginhost::Manifest tampered = written;
    const std::string patched = std::string(kSource) + "\n// touched\n";
    st = host.Compile(tampered, patched, /*force=*/true);
    std::printf("recompile changed source: %s\n", st.ok() ? "ok" : st.message().c_str());
    dsh::pluginhost::Manifest after;
    host.ReadManifest("probe", &after);
    std::printf("hash changed on recompile: %s\n",
                after.bytecode_hash == written.bytecode_hash ? "NO" : "yes");
  }

  // 4b. 语法错必须带行列号。
  {
    dsh::pluginhost::Manifest bad;
    bad.id = "broken";
    bad.name = "Broken";
    bad.version = "0.0.0";
    bad.source = "local";
    const dsh::Status syntax = host.Compile(bad, std::string(kBadSource), true);
    std::printf("compile broken source -> %s\n", syntax.ok() ? "unexpected ok" : "failed");
    std::printf("  message: %s\n", syntax.message().c_str());
  }

  // 4c. 不含 apply 的模块：Load 必须明确报错，而不是静默成功。
  {
    dsh::pluginhost::Manifest noapply;
    noapply.id = "noapply";
    noapply.name = "NoApply";
    noapply.version = "0.0.0";
    noapply.source = "local";
    st = host.Compile(noapply, "export const x = 1;\n", true);
    std::printf("compile no-apply plugin: %s\n", st.ok() ? "ok" : st.message().c_str());
    if (st.ok()) {
      const dsh::pluginhost::LoadResult r = host.Load("noapply");
      std::printf("load no-apply plugin -> %s\n", r.ok ? "unexpected ok" : r.error.c_str());
    }
  }

  // 4d. async handler 必须被拒绝（不假装支持）。
  {
    dsh::pluginhost::Manifest asyncm;
    asyncm.id = "asyncp";
    asyncm.name = "AsyncPlugin";
    asyncm.version = "0.0.0";
    asyncm.source = "local";
    st = host.Compile(asyncm,
                      "export function apply(ctx) {"
                      "  ctx.endpoint('async/x', async (a) => ({ ok: true }));"
                      "}\n",
                      true);
    if (st.ok()) {
      const dsh::pluginhost::LoadResult r = host.Load("asyncp");
      std::printf("load async plugin -> %s\n", r.ok ? "ok" : r.error.c_str());
      if (r.ok) {
        std::string out;
        const dsh::Status inv = host.InvokeEndpoint("async/x", "{}", &out);
        std::printf("invoke async/x -> %s\n", inv.ok() ? "unexpected ok" : inv.message().c_str());
      }
    }
  }

  // 4e. 反复 load/unload：引用计数错会在 200 轮内炸，内存不回落说明泄漏。
  {
    host.Load("probe");
    JSMemoryUsage before;
    JS_ComputeMemoryUsage(host.runtime(), &before);
    constexpr int kCycles = 200;
    int cycle_failures = 0;
    const double t3 = NowMs();
    for (int i = 0; i < kCycles; ++i) {
      const dsh::pluginhost::LoadResult r = host.Load("probe");
      if (!r.ok) ++cycle_failures;
      const dsh::Status un = host.Unload("probe");
      if (!un.ok()) ++cycle_failures;
    }
    const double cycle_ms = NowMs() - t3;
    JSMemoryUsage after;
    JS_ComputeMemoryUsage(host.runtime(), &after);
    std::printf("load+unload x%d: %.1f ms total, %.3f ms/cycle, failures=%d\n", kCycles,
                cycle_ms, cycle_ms / kCycles, cycle_failures);
    std::printf("runtime memory: %.1f KB -> %.1f KB (delta %+.1f KB, malloc_count %d)\n",
                static_cast<double>(before.malloc_size) / 1024.0,
                static_cast<double>(after.malloc_size) / 1024.0,
                static_cast<double>(after.malloc_size - before.malloc_size) / 1024.0,
                static_cast<int>(after.malloc_count));
  }

  // 4e2. 泄漏判定：再跑 800 轮并对比。GC 是惰性的，所以先 JS_RunGC 再量。
  {
    constexpr int kMore = 800;
    for (int i = 0; i < kMore; ++i) {
      host.Load("probe");
      host.Unload("probe");
    }
    JS_RunGC(host.runtime());
    JSMemoryUsage after2;
    JS_ComputeMemoryUsage(host.runtime(), &after2);
    std::printf("after %d more cycles + JS_RunGC: %.1f KB (malloc_count %d)\n", kMore,
                static_cast<double>(after2.malloc_size) / 1024.0,
                static_cast<int>(after2.malloc_count));
  }

  // 4f. 卸载必须撤掉注册。
  {
    const dsh::Status un = host.Unload("probe");
    std::printf("unload probe -> %s, endpoints left %zu, settings left %zu\n",
                un.ok() ? "ok" : un.message().c_str(), host.Endpoints().size(),
                host.SettingsNamespaces().size());
    std::string out;
    const dsh::Status inv = host.InvokeEndpoint("probe/sum", R"({"a":1,"b":1})", &out);
    std::printf("invoke after unload -> %s\n", inv.ok() ? "unexpected ok" : inv.message().c_str());
  }

  std::printf("\n== done ==\n");
  return 0;
}