// SPDX-License-Identifier: Apache-2.0
// tools/sysprompt_probe.cc —— 真机探针：ctx.systemPrompt（插件改写系统提示）端到端。
//
// 背景：桌面 DSH 的 @deepseek-ai/dsh-system-prompt 挂了 systemPrompt 服务，
// 插件用 ctx.systemPrompt.section({name, order, text}) 注册具名段落，
// dsh-custom-sysprompt 正是靠它遮蔽 harness:identity / deployment:persona-prefix /
// deployment:persona-suffix 三段。手机内核以前没有这个服务，插件 apply 里
//   sub.systemPrompt.section({...})   -> TypeError: cannot read property 'section' of undefined
//
// 本探针覆盖的断言（每段一行 [ok]/[FAIL]，编号对应任务书）：
//   (0)  改动前基线：不装任何插件时抓一份完整系统提示（用于改后逐字节对比）
//   (a)  插件 apply 成功；ctx.systemPrompt 存在且 section 是函数
//   (b)  getSectionOrder('HARNESS_IDENTITY') = -1000（实测值）；另两段也点名核对
//   (c)  系统提示里 PROBE-IDENTITY 在最前、PROBE-PREFIX 其次
//   (d)  PROBE-SUFFIX 在最后
//   (e)  内核既有工具说明文案仍在（兜底段落没被插件顶掉）
//   (f)  卸载插件后再跑一轮：三段探针文本全消失，系统提示与基线一字不差
//   (g)  另一个插件注册同名段落 -> 报错，且错误文本点名重名
//   (h)  text 是函数时每次组装都重新求值（第二次请求里的计数变了）
//   (i)  complete: true 的段落是唯一系统提示（兜底段落也不在）
//   (j)  真插件 dsh-custom-sysprompt（role=preset）install+compile+load+apply 全过
//        （设备上有 /data/local/tmp/dsh-custom-sysprompt 时才跑）
//
// 驱动方式与 tools/plugin_tools_probe.cc 同一套：进程内起一个 OpenAI 兼容假网关
// （只回正文、不发 tool_call，但**记录请求体**），真起 Engine，走完整 HTTP 路由
// session/create -> session/prompt，再从假网关收到的请求体里读 messages[0]。
//
// 用法（见 tools/build_bridge_probe.ps1 第十六段）：
//   adb push sysprompt_probe /data/local/tmp/
//   adb shell chmod 755 /data/local/tmp/sysprompt_probe
//   adb shell /data/local/tmp/sysprompt_probe
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/pluginhost/host.h"

namespace {

namespace fs = std::filesystem;

using dsh::Connection;
using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::Status;

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

std::string ReadFile(const std::string& path) {
  std::ifstream in(path, std::ios::binary);
  if (!in) return std::string();
  return std::string((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
}

void WriteFile(const std::string& path, const std::string& text) {
  std::error_code ec;
  fs::create_directories(fs::path(path).parent_path(), ec);
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  out.write(text.data(), static_cast<std::streamsize>(text.size()));
  out.close();
}

/// 读一次完整 HTTP 请求（头 + Content-Length 指定的正文）。
std::string ReadHttpRequest(Connection* conn) {
  std::string buf;
  char chunk[4096];
  std::size_t content_length = 0;
  bool have_head = false;
  for (;;) {
    std::size_t got = 0;
    if (!conn->ReadSome(chunk, sizeof(chunk), &got).ok() || got == 0) break;
    buf.append(chunk, got);
    if (!have_head) {
      const std::size_t at = buf.find("\r\n\r\n");
      if (at == std::string::npos) continue;
      have_head = true;
      const std::size_t cl = buf.find("Content-Length: ");
      if (cl != std::string::npos && cl < at) {
        content_length = std::strtoul(buf.c_str() + cl + 16, nullptr, 10);
      }
    }
    if (have_head && buf.size() >= buf.find("\r\n\r\n") + 4 + content_length) break;
  }
  return buf;
}

void SendJson(Connection* conn, int status, const char* reason, const std::string& body) {
  std::string resp = "HTTP/1.1 " + std::to_string(status) + " " + reason + "\r\n";
  resp += "Content-Type: application/json; charset=utf-8\r\n";
  resp += "Content-Length: " + std::to_string(body.size()) + "\r\n";
  resp += "Connection: close\r\n\r\n";
  resp += body;
  conn->WriteAll(resp.data(), resp.size());
  conn->Close();
}

/// 假的 OpenAI 兼容网关：只回一段正文（不发 tool_call），但把每个请求体都记下来
/// —— 系统提示的全部断言都从请求体的 messages[0] 里读。
class FakeModelGateway final {
 public:
  bool Start() {
    Status st = dsh::Listen("127.0.0.1", 0, 16, &listener_);
    if (!st.ok()) {
      std::printf("  Listen 失败: %s\n", st.message().c_str());
      return false;
    }
    port_ = listener_->Port();
    thread_ = std::thread([this] { Serve(); });
    return true;
  }

  void Stop() {
    stopping_ = true;
    if (listener_ != nullptr) listener_->Close();
    if (thread_.joinable()) thread_.join();
  }

  std::uint16_t port() const { return port_; }

  void Reset() {
    std::lock_guard<std::mutex> lock(mu_);
    bodies_.clear();
    requests_ = 0;
  }

  int requests() const { return requests_.load(); }

  std::string body_at(std::size_t index) {
    std::lock_guard<std::mutex> lock(mu_);
    return index < bodies_.size() ? bodies_[index] : std::string();
  }

 private:
  void Serve() {
    while (!stopping_) {
      std::unique_ptr<Connection> conn;
      const Status st = listener_->Accept(100, &conn);
      if (!st.ok() || conn == nullptr) continue;
      Handle(std::move(conn));
    }
  }

  void Handle(std::unique_ptr<Connection> conn) {
    const std::string request = ReadHttpRequest(conn.get());
    if (request.rfind("POST ", 0) != 0 ||
        request.find("/v1/chat/completions") == std::string::npos) {
      SendJson(conn.get(), 404, "Not Found", "{}");
      return;
    }
    const std::size_t head = request.find("\r\n\r\n");
    const std::string body = head == std::string::npos ? std::string() : request.substr(head + 4);
    {
      std::lock_guard<std::mutex> lock(mu_);
      bodies_.push_back(body);
      ++requests_;
    }
    std::string sse;
    sse += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"done\"},"
           "\"finish_reason\":null}]}\n\n";
    sse += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
    sse += "data: [DONE]\n\n";
    std::string resp("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n");
    resp += "Content-Length: " + std::to_string(sse.size()) + "\r\n";
    resp += "Connection: close\r\n\r\n";
    resp += sse;
    conn->WriteAll(resp.data(), resp.size());
    conn->Close();
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::atomic<int> requests_{0};
  std::mutex mu_;
  std::vector<std::string> bodies_;
};

template <typename Predicate>
bool WaitFor(Predicate done, int timeout_ms) {
  for (int waited = 0; waited < timeout_ms; waited += 20) {
    if (done()) return true;
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  }
  return done();
}

// ---------------------------------------------------------------- 三个测试插件
//
// 第一个：三段探针段落（identity / prefix / suffix），全部走
// ctx.inject(['systemPrompt'], sub => sub.effect(...)) —— 这是 dsh-custom-sysprompt
// 的真实写法，所以它同时证明「inject 真能拿到 systemPrompt 服务」。
const char kSectionsPlugin[] = R"DSHSYS(
export const inject = ['systemPrompt']

// 求值计数：text 是函数时每次组装都要重新调一次，计数必须递增（断言 h 用）。
var identityCalls = 0

export function apply(ctx) {
  if (ctx === null || ctx === undefined) throw new Error('apply: ctx is missing')
  var sp = ctx.systemPrompt
  if (sp === null || sp === undefined || typeof sp !== 'object') {
    throw new Error('apply: ctx.systemPrompt is not an object (got ' + String(sp) + ')')
  }
  if (typeof sp.section !== 'function') {
    throw new Error('apply: ctx.systemPrompt.section 不是函数')
  }
  if (typeof sp.getSectionOrder !== 'function') {
    throw new Error('apply: ctx.systemPrompt.getSectionOrder 不是函数')
  }
  var orders = {
    identity: sp.getSectionOrder('HARNESS_IDENTITY'),
    prefix: sp.getSectionOrder('DEPLOYMENT_PERSONA_PREFIX'),
    suffix: sp.getSectionOrder('DEPLOYMENT_PERSONA_SUFFIX'),
  }
  ctx.inject(['systemPrompt'], function (sub) {
    sub.effect(function () {
      return sub.systemPrompt.section({
        name: 'harness:identity',
        order: orders.identity,
        text: function () { identityCalls += 1; return 'PROBE-IDENTITY#' + identityCalls },
      })
    })
    sub.effect(function () {
      return sub.systemPrompt.section({
        name: 'deployment:persona-prefix',
        order: orders.prefix,
        text: 'PROBE-PREFIX',
      })
    })
    sub.effect(function () {
      return sub.systemPrompt.section({
        name: 'deployment:persona-suffix',
        order: orders.suffix,
        text: function () { return 'PROBE-SUFFIX' },
      })
    })
  })
  // 自证端点：把 ctx.systemPrompt 的实际形态与 order 实测值回给探针。
  ctx.endpoint('probe/sysprompt-selfcheck', function () {
    return {
      spType: typeof ctx.systemPrompt,
      sectionType: typeof sp.section,
      orderType: typeof sp.getSectionOrder,
      identityOrder: orders.identity,
      prefixOrder: orders.prefix,
      suffixOrder: orders.suffix,
      identityIsNumber: typeof orders.identity === 'number',
      hasContext: typeof sp.context === 'function',
      hasGetContextOrder: typeof sp.getContextOrder === 'function',
      inject: inject.join(','),
      getHasValue: typeof ctx.get === 'function' && ctx.get('systemPrompt') !== undefined,
    }
  })
}
)DSHSYS";

// 第二个：故意注册同名段落（harness:identity），必须报错且错误文本点名。
const char kDupPlugin[] = R"DSHDUP(
export const inject = ['systemPrompt']

export function apply(ctx) {
  ctx.systemPrompt.section({
    name: 'harness:identity',
    order: -1000,
    text: 'DUP-IDENTITY',
  })
}
)DSHDUP";

// 第三个：complete: true 的段落 —— 它必须是唯一系统提示。
const char kCompletePlugin[] = R"DSHCOMP(
export const inject = ['systemPrompt']

export function apply(ctx) {
  ctx.systemPrompt.section({
    name: 'probe:complete',
    order: 500,
    text: 'PROBE-COMPLETE-ONLY',
    complete: true,
  })
}
)DSHCOMP";

// 第四个：agentPresets 只读桩的形状（dsh-custom-sysprompt 的 host 角色只用读方法）。
const char kPresetsPlugin[] = R"DSHPRE(
export const inject = ['agentPresets']

export function apply(ctx) {
  if (ctx.agentPresets === undefined || ctx.agentPresets === null ||
      typeof ctx.agentPresets !== 'object') {
    throw new Error('apply: ctx.agentPresets 不是对象')
  }
  if (typeof ctx.agentPresets.list !== 'function') {
    throw new Error('apply: ctx.agentPresets.list 不是函数')
  }
  if (typeof ctx.agentPresets.inspectCompositions !== 'function') {
    throw new Error('apply: ctx.agentPresets.inspectCompositions 不是函数')
  }
  ctx.endpoint('probe/agentpresets-selfcheck', function () {
    // inspectCompositions 是同步的：现在真调一次，确认「不抛、回空数组」。
    var compositions = null
    var compositionsError = null
    try {
      compositions = ctx.agentPresets.inspectCompositions()
    } catch (e) {
      compositionsError = e !== null && e !== undefined && e.message !== undefined
        ? String(e.message) : String(e)
    }
    return {
      presetsType: typeof ctx.agentPresets,
      listType: typeof ctx.agentPresets.list,
      inspectType: typeof ctx.agentPresets.inspectCompositions,
      compositionsIsArray: Object.prototype.toString.call(compositions) === '[object Array]',
      compositionsLength: compositions !== null && compositions !== undefined &&
        typeof compositions.length === 'number' ? compositions.length : -1,
      compositionsError: compositionsError,
      getHasValue: typeof ctx.get === 'function' && ctx.get('agentPresets') !== undefined,
      inject: inject.join(','),
    }
  })
}
)DSHPRE";

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  FakeModelGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假模型网关 127.0.0.1:%u\n", static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/sysprompt_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-sysprompt";
  cfg.default_workspace_root = home + "/workspace";
  cfg.llm_base_url = "http://127.0.0.1:" + std::to_string(gateway.port());
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";

  dsh::Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-sysprompt", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) {
      const std::size_t end = resp.find("\r\n", at);
      cookie = resp.substr(at, end - at);
    }
  }
  Check(!cookie.empty(), "凭据交换拿到 cookie");
  if (cookie.empty()) return 1;

  auto rpc = [&](const std::string& method, const std::string& args) -> Json {
    std::string response;
    const Status st = engine.HandleHttp(
        "POST", "/api/" + method, cookie,
        "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" + method +
            "\",\"payload\":{\"args\":" + args + "}}",
        &response);
    if (!st.ok()) return Json();
    const std::size_t head = response.find("\r\n\r\n");
    Json out;
    if (head == std::string::npos) return out;
    if (!Json::Parse(response.substr(head + 4), &out).ok()) return out;
    return out;
  };
  auto value_of = [](const Json& resp) -> Json {
    const Json* result = resp.find("result");
    if (result == nullptr) return Json();
    const Json* value = result->find("value");
    return value == nullptr ? Json() : *value;
  };

  /// 装插件：写 <plugins>/<id>/index.js + manifest.json，走 plugin/load。
  auto install = [&](const std::string& id, const char* source) -> Json {
    const std::string dir = home + "/plugins/" + id;
    WriteFile(dir + "/index.js", std::string(source));
    JsonObject manifest;
    manifest.emplace_back("id", Json(id));
    manifest.emplace_back("name", Json(id));
    manifest.emplace_back("version", Json(std::string("0.0.1")));
    manifest.emplace_back("entry", Json(std::string("index.js")));
    manifest.emplace_back("source", Json(std::string("local")));
    manifest.emplace_back("platform", Json(std::string("web")));
    manifest.emplace_back("inject", Json(std::string("[\"systemPrompt\"]")));
    manifest.emplace_back("installedAt", Json(static_cast<std::int64_t>(0)));
    manifest.emplace_back("bytecodeHash", Json(std::string()));
    WriteFile(dir + "/manifest.json", Json(JsonObject(std::move(manifest))).dump() + "\n");
    return value_of(rpc("plugin/load", "{\"id\":\"" + id + "\"}"));
  };
  auto uninstall = [&](const std::string& id) {
    (void)value_of(rpc("plugin/unload", "{\"id\":\"" + id + "\"}"));
  };
  auto create_session = [&]() -> std::string {
    return value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
  };
  auto prompt = [&](const std::string& sid, const char* text) {
    JsonArray content;
    {
      Json block(JsonObject{});
      block["type"] = Json(std::string("text"));
      block["text"] = Json(std::string(text));
      content.push_back(std::move(block));
    }
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)},
                                      {"content", Json(std::move(content))}});
    (void)rpc("session/prompt", args.dump());
  };
  /// 跑一轮并等假网关收到请求；返回该请求的 messages[0] 的 system 正文。
  auto system_text_of_last_request = [&](const std::string& sid) -> std::string {
    WaitFor([&] { return gateway.requests() >= 1; }, 30000);
    std::this_thread::sleep_for(std::chrono::milliseconds(300));
    Json parsed;
    if (!Json::Parse(gateway.body_at(static_cast<std::size_t>(gateway.requests()) - 1),
                     &parsed).ok()) {
      return std::string();
    }
    const Json* messages = parsed.find("messages");
    if (messages == nullptr || !messages->is_array() || messages->array().empty()) {
      return std::string();
    }
    const Json& first = messages->array().front();
    if (first.get_string("role") != "system") return std::string();
    const Json* content = first.find("content");
    if (content == nullptr) return std::string();
    if (content->is_string()) return content->as_string();
    // 原始 wire 形状（块数组）也要能读：兼容两种投影。
    std::string text;
    if (content->is_array()) {
      for (const Json& block : content->array()) {
        if (block.get_string("type") == "text") text += block.get_string("text");
      }
    }
    return text;
  };
  auto run_and_capture = [&](const char* user_text) -> std::string {
    gateway.Reset();
    const std::string sid = create_session();
    prompt(sid, user_text);
    WaitFor([&] { return gateway.requests() >= 1; }, 30000);
    std::this_thread::sleep_for(std::chrono::milliseconds(300));
    return system_text_of_last_request(sid);
  };

  // ======================================================= (0) 改动前基线
  //
  // 不装任何插件的系统提示就是「兜底段落」的全部内容。改动后只要没有插件注册，
  // 这段必须**逐字节**不变（这是本任务最重要的回归点）。
  std::printf("\n[0] 基线：没有任何插件注册时的系统提示\n");
  const std::string baseline = run_and_capture("基线一轮");
  std::printf("    === 基线系统提示原文（BEGIN）===\n%s\n    === END ===\n",
              baseline.c_str());
  Check(!baseline.empty(), "基线拿到了 system 消息");
  Check(baseline.find("You are a coding agent with real tools available:") != std::string::npos,
        "基线含工具说明开头");
  Check(baseline.find("- ask_question asks the user when requirements are unclear.") !=
            std::string::npos,
        "基线含工具选择规则结尾");

  // ======================================================= (a)/(b) 段落注册
  std::printf("\n[a] 插件 apply(ctx) 里的 ctx.systemPrompt\n");
  const Json inst = install("probe-sysprompt", kSectionsPlugin);
  const bool applied = inst.get_bool("ok", false);
  Check(applied, "plugin/load 成功（apply 里 sub.systemPrompt.section 没抛）");
  if (!applied) {
    std::printf("    loadError: %s\n", inst.get_string("error").c_str());
    std::printf("\n=== failures: %d ===\n", g_failures);
    return g_failures;
  }
  Json self;
  {
    std::lock_guard<std::mutex> lock(engine.plugin_mutex());
    dsh::pluginhost::PluginHost* host = engine.plugin_host();
    if (host != nullptr) {
      std::string result;
      const Status inv = host->InvokeEndpoint("probe/sysprompt-selfcheck", "{}", &result);
      if (inv.ok()) (void)Json::Parse(result, &self);
      else std::printf("    自证端点调用失败: %s\n", inv.message().c_str());
    }
  }
  Check(self.get_string("spType") == "object", "ctx.systemPrompt 是对象（实测 typeof=" +
                                                  self.get_string("spType") + "）");
  Check(self.get_string("sectionType") == "function",
        "ctx.systemPrompt.section 是函数（实测 typeof=" + self.get_string("sectionType") + "）");
  Check(self.get_string("inject") == "systemPrompt",
        "插件 inject 声明为 ['systemPrompt']（inject 真把服务注进去了）");
  Check(self.get_bool("getHasValue", false), "ctx.get('systemPrompt') 也有值（服务表已登记）");
  Check(self.get_bool("hasContext", false), "ctx.systemPrompt.context 是函数（形状兼容）");
  Check(self.get_bool("hasGetContextOrder", false), "ctx.systemPrompt.getContextOrder 是函数");

  std::printf("\n[b] getSectionOrder 实测值\n");
  const std::int64_t identity_order = self.get_int64("identityOrder", 9999);
  const std::int64_t prefix_order = self.get_int64("prefixOrder", 9999);
  const std::int64_t suffix_order = self.get_int64("suffixOrder", 9999);
  std::printf("    HARNESS_IDENTITY=%lld  DEPLOYMENT_PERSONA_PREFIX=%lld  "
              "DEPLOYMENT_PERSONA_SUFFIX=%lld\n",
              static_cast<long long>(identity_order), static_cast<long long>(prefix_order),
              static_cast<long long>(suffix_order));
  Check(self.get_bool("identityIsNumber", false), "getSectionOrder 返回的是数字（不是字符串/undefined）");
  Check(identity_order == -1000, "getSectionOrder('HARNESS_IDENTITY') = -1000（实测 " +
                                     std::to_string(identity_order) + "）");
  Check(prefix_order == 0, "getSectionOrder('DEPLOYMENT_PERSONA_PREFIX') = 0（实测 " +
                               std::to_string(prefix_order) + "）");
  Check(suffix_order == 10200, "getSectionOrder('DEPLOYMENT_PERSONA_SUFFIX') = 10200（实测 " +
                                   std::to_string(suffix_order) + "）");

  // ======================================================= (c)(d)(e)(h) 组装
  std::printf("\n[c/d/e] 组装结果：identity 最前 / prefix 其次 / 内核兜底在中 / suffix 最后\n");
  const std::string with_plugin = run_and_capture("装插件后一轮");
  std::printf("    === 装插件后的系统提示原文（BEGIN）===\n%s\n    === END ===\n",
              with_plugin.c_str());
  const std::size_t pos_identity = with_plugin.find("PROBE-IDENTITY");
  const std::size_t pos_prefix = with_plugin.find("PROBE-PREFIX");
  const std::size_t pos_kernel = with_plugin.find("You are a coding agent with real tools available:");
  const std::size_t pos_suffix = with_plugin.find("PROBE-SUFFIX");
  std::printf("    位置: IDENTITY=%zu PREFIX=%zu 内核兜底=%zu SUFFIX=%zu 总长=%zu\n",
              pos_identity, pos_prefix, pos_kernel, pos_suffix, with_plugin.size());
  Check(pos_identity != std::string::npos, "系统提示里有 PROBE-IDENTITY");
  Check(pos_prefix != std::string::npos, "系统提示里有 PROBE-PREFIX");
  Check(pos_suffix != std::string::npos, "系统提示里有 PROBE-SUFFIX");
  Check(pos_identity != std::string::npos && pos_prefix != std::string::npos &&
            pos_identity < pos_prefix,
        "PROBE-IDENTITY 在 PROBE-PREFIX 之前（order -1000 < 0）");
  Check(pos_prefix != std::string::npos && pos_kernel != std::string::npos &&
            pos_prefix < pos_kernel,
        "PROBE-PREFIX 在内核兜底段落之前（order 0 < 1000）");
  Check(pos_suffix != std::string::npos && pos_suffix > pos_kernel,
        "PROBE-SUFFIX 在内核兜底段落之后（order 10200 最大）");
  // suffix 必须是真的最后一段：它后面不能再有别的非空白内容。
  bool suffix_is_last = false;
  if (pos_suffix != std::string::npos) {
    suffix_is_last = true;
    for (std::size_t i = pos_suffix + std::strlen("PROBE-SUFFIX"); i < with_plugin.size(); ++i) {
      const char c = with_plugin[i];
      if (c != ' ' && c != '\n' && c != '\r' && c != '\t') {
        suffix_is_last = false;
        break;
      }
    }
  }
  Check(suffix_is_last, "PROBE-SUFFIX 是系统提示的最后一段");
  Check(pos_identity == 0 || with_plugin.find_first_not_of(" \n\r\t") == pos_identity,
        "PROBE-IDENTITY 是系统提示的第一段");
  Check(pos_kernel != std::string::npos &&
            with_plugin.find("- ask_question asks the user when requirements are unclear.") !=
                std::string::npos,
        "(e) 内核既有工具说明文案仍在（兜底段落没被插件顶掉）");
  Check(with_plugin.find("- shell_background starts a command and returns immediately.") !=
            std::string::npos,
        "(e) 内核工具选择规则三段都在");

  std::printf("\n[h] text 是函数：每次组装重新求值\n");
  const std::string second = run_and_capture("再跑一轮看计数");
  std::printf("    第一轮装配里的 identity 文本: %s\n",
              with_plugin.substr(pos_identity, 16).c_str());
  const std::size_t second_id = second.find("PROBE-IDENTITY");
  std::printf("    第二轮装配里的 identity 文本: %s\n",
              second_id == std::string::npos ? "(缺失)"
                                             : second.substr(second_id, 16).c_str());
  const std::size_t hash1 = with_plugin.find("PROBE-IDENTITY#");
  const std::size_t hash2 = second.find("PROBE-IDENTITY#");
  std::int64_t counter1 = -1;
  std::int64_t counter2 = -1;
  if (hash1 != std::string::npos) {
    counter1 = std::strtoll(with_plugin.c_str() + hash1 + std::strlen("PROBE-IDENTITY#"),
                            nullptr, 10);
  }
  if (hash2 != std::string::npos) {
    counter2 = std::strtoll(second.c_str() + hash2 + std::strlen("PROBE-IDENTITY#"),
                            nullptr, 10);
  }
  std::printf("    求值计数: 第一轮=%lld 第二轮=%lld\n", static_cast<long long>(counter1),
              static_cast<long long>(counter2));
  Check(counter1 >= 1, "第一轮 text 函数被调用（计数 >= 1，实测 " +
                           std::to_string(counter1) + "）");
  Check(counter2 > counter1, "第二轮计数比第一轮大（函数每次组装都重新求值：" +
                                 std::to_string(counter1) + " -> " + std::to_string(counter2) +
                                 "）");

  // ------------------------------------------------------- (g) 同名段落报错
  std::printf("\n[g] 另一个插件注册同名段落 -> 报错并点名\n");
  {
    const Json dup = install("probe-sysprompt-dup", kDupPlugin);
    const bool dup_ok = dup.get_bool("ok", false);
    const std::string error = dup.get_string("error");
    std::printf("    plugin/load(probe-sysprompt-dup) ok=%s\n", dup_ok ? "true" : "false");
    std::printf("    错误原文: %s\n", error.c_str());
    Check(!dup_ok, "重名注册让 apply 失败（不是静默覆盖）");
    Check(error.find("harness:identity") != std::string::npos,
          "错误文本点名了重名的段落名 harness:identity");
    Check(error.find("already registered") != std::string::npos,
          "错误文本说明 already registered");
    Check(error.find("probe-sysprompt") != std::string::npos,
          "错误文本点名了先注册它的插件 probe-sysprompt");
  }

  // ---------------------------------------------------- (i) complete 段落
  std::printf("\n[i] complete: true 的段落是唯一系统提示\n");
  {
    // 先卸掉正在注册三段的那一个，避免 complete 与它们互相干扰（complete 语义
    // 本来就是「其余全丢」，所以其实卸不卸都该只剩它；卸掉是为了让这一段的
    // 结论只依赖 complete 这一条规则）。
    uninstall("probe-sysprompt");
    const Json comp = install("probe-sysprompt-complete", kCompletePlugin);
    Check(comp.get_bool("ok", false), "complete 插件载入成功");
    if (!comp.get_bool("ok", true)) {
      std::printf("    loadError: %s\n", comp.get_string("error").c_str());
    }
    const std::string only = run_and_capture("complete 一轮");
    std::printf("    === complete 时的系统提示原文（BEGIN）===\n%s\n    === END ===\n",
                only.c_str());
    Check(only.find("PROBE-COMPLETE-ONLY") != std::string::npos, "complete 段落在系统提示里");
    Check(only.find("You are a coding agent with real tools available:") == std::string::npos,
          "兜底段落被丢掉（complete 是唯一系统提示）");
    // 唯一性：去掉 complete 文本与空白后不应还有别的内容。
    std::string rest = only;
    const std::size_t at = rest.find("PROBE-COMPLETE-ONLY");
    if (at != std::string::npos) rest.erase(at, std::strlen("PROBE-COMPLETE-ONLY"));
    bool rest_blank = true;
    for (char c : rest) {
      if (c != ' ' && c != '\n' && c != '\r' && c != '\t') rest_blank = false;
    }
    Check(rest_blank, "系统提示里除 complete 段落之外没有任何其它内容（实测剩余 " +
                          std::to_string(rest.size()) + " 字节）");
    uninstall("probe-sysprompt-complete");
  }

  // ------------------------------------------------ (f) 卸载后回基线
  std::printf("\n[f] 卸载插件后再跑一轮：探针文本全消失，提示与基线一字不差\n");
  {
    uninstall("probe-sysprompt");
    const std::string after = run_and_capture("卸载后一轮");
    std::printf("    === 卸载后的系统提示原文（BEGIN）===\n%s\n    === END ===\n",
                after.c_str());
    Check(after.find("PROBE-IDENTITY") == std::string::npos, "PROBE-IDENTITY 已消失");
    Check(after.find("PROBE-PREFIX") == std::string::npos, "PROBE-PREFIX 已消失");
    Check(after.find("PROBE-SUFFIX") == std::string::npos, "PROBE-SUFFIX 已消失");
    Check(after == baseline, "卸载后的系统提示与改动前基线逐字节相同（长度 " +
                                 std::to_string(baseline.size()) + " vs " +
                                 std::to_string(after.size()) + "）");
    if (after != baseline) {
      std::printf("    !!! 基线差异 !!!\n    基线 %zu B，现在 %zu B\n", baseline.size(),
                  after.size());
    }
  }

  // ------------------------------------------------ (k) agentPresets 只读桩
  std::printf("\n[k] agentPresets 只读桩（dsh-custom-sysprompt 的 host 角色只用读方法）\n");
  {
    const Json pre = install("probe-agentpresets", kPresetsPlugin);
    Check(pre.get_bool("ok", false), "agentPresets 插件载入成功（list/inspectCompositions 都在）");
    Json self;
    {
      std::lock_guard<std::mutex> lock(engine.plugin_mutex());
      dsh::pluginhost::PluginHost* host = engine.plugin_host();
      if (host != nullptr) {
        std::string result;
        const Status inv = host->InvokeEndpoint("probe/agentpresets-selfcheck", "{}", &result);
        if (inv.ok()) (void)Json::Parse(result, &self);
      }
    }
    Check(self.get_string("presetsType") == "object", "ctx.agentPresets 是对象");
    Check(self.get_string("listType") == "function", "ctx.agentPresets.list 是函数");
    Check(self.get_string("inspectType") == "function",
          "ctx.agentPresets.inspectCompositions 是函数");
    Check(self.get_bool("getHasValue", false), "ctx.get('agentPresets') 也有值（服务表已登记）");
    Check(self.get_string("inject") == "agentPresets", "插件 inject 声明为 ['agentPresets']");
    // 空结果是**有意为之**的降级（插件拿到空数组会正常显示缺省预设），
    // 所以除了类型，还断言 inspectCompositions() 真调起来不抛且返回长度 0 的数组。
    Check(self.get_string("compositionsError").empty(),
          "ctx.agentPresets.inspectCompositions() 调用不抛（错误: " +
              self.get_string("compositionsError").substr(0, 80) + "）");
    Check(self.get_bool("compositionsIsArray", false), "inspectCompositions() 返回数组");
    Check(self.get_int64("compositionsLength", -1) == 0,
          "inspectCompositions() 返回空列表（实测长度 " +
              std::to_string(self.get_int64("compositionsLength", -1)) + "）");
    uninstall("probe-agentpresets");
  }

  // ------------------------------------------- (j) 真插件 dsh-custom-sysprompt
  std::printf("\n[j] 真插件 dsh-custom-sysprompt（role=preset）\n");
  {
    const std::string real_src = "/data/local/tmp/dsh-custom-sysprompt";
    std::error_code real_ec;
    if (!fs::is_regular_file(real_src + "/package.json", real_ec)) {
      std::printf("    跳过：%s 不存在（真机上先 adb push 这个插件目录）\n", real_src.c_str());
    } else {
      // 关键：这个包一个包两种角色，package.json 的 exports/dsh.client 指向的是
      // **浏览器半边** client.js（整份功能是设置页 UI）。内核按包清单自选入口时
      // 选中的正是 client.js，它的 apply 只登记 slots，不会注册 systemPrompt 段。
      // 要验的是「宿主半边」index.js（role=preset 时注册三段），所以照
      // plugin_matrix_probe 的 B 遍做法：复制一份源码树（.js 字节不动），只改写
      // 副本的 package.json 让 main=index.js。这等价于桌面 DSH 里「预设子插件」
      // 实际加载的那半边，不是改插件源码。
      const std::string staging = home + "/staging/dsh-custom-sysprompt-host";
      std::error_code stage_ec;
      fs::remove_all(staging, stage_ec);
      fs::create_directories(staging, stage_ec);
      // 逐文件复制（不用 fs::copy(recursive)：在 Android 上它对「目标目录刚建好」
      // 这种组合会报 ENOENT，逐文件更稳，也顺便跳过目录）。
      for (const auto& entry : fs::directory_iterator(real_src, stage_ec)) {
        if (stage_ec) break;
        if (!entry.is_regular_file()) continue;
        fs::copy_file(entry.path(), fs::path(staging) / entry.path().filename(),
                      fs::copy_options::overwrite_existing, stage_ec);
        if (stage_ec) break;
      }
      if (stage_ec) {
        std::printf("    跳过：复制副本失败 %s\n", stage_ec.message().c_str());
      } else {
        JsonObject pkg;
        pkg.emplace_back("name", Json(std::string("@local/dsh-custom-sysprompt")));
        pkg.emplace_back("version", Json(std::string("0.0.0-probe")));
        pkg.emplace_back("type", Json(std::string("module")));
        pkg.emplace_back("main", Json(std::string("index.js")));
        WriteFile(staging + "/package.json", Json(JsonObject(std::move(pkg))).dump() + "\n");
      }
      const std::string host_src = staging;
      const Json inst_real =
          value_of(rpc("plugin/install", "{\"spec\":\"local:" + host_src + "\"}"));
      Check(inst_real.get_bool("compiled", false), "dsh-custom-sysprompt 编译通过");
      Check(inst_real.get_bool("loaded", false), "dsh-custom-sysprompt 载入通过（apply 跑了）");
      if (!inst_real.get_bool("compiled", true)) {
        std::printf("    compileError: %s\n", inst_real.get_string("compileError").c_str());
      }
      if (!inst_real.get_bool("loaded", true)) {
        std::printf("    loadError: %s\n", inst_real.get_string("loadError").c_str());
      }
      // 它的 apply(ctx, config) 在 config.role != 'host' 时走 applyPreset，直接
      // 注册三段（不读 webServer）。所以「载入成功」= 三段注册进了内核。
      // 再跑一轮，看默认三段是否生效（默认 identity/personaPrefix 是插件写死的
      // 那两句；personaSuffix 默认空 -> 该段丢弃）。
      if (inst_real.get_bool("loaded", false)) {
        const std::string real_prompt = run_and_capture("真插件一轮");
        std::printf("    === 真插件时的系统提示原文（BEGIN）===\n%s\n    === END ===\n",
                    real_prompt.c_str());
        const bool has_identity =
            real_prompt.find("You are an AI agent powered by DeepSeek Harness.") !=
            std::string::npos;
        const bool has_prefix =
            real_prompt.find("You are a coding agent powered by the {{model}} model.") !=
            std::string::npos;
        std::printf("    默认 identity 段: %s；默认 personaPrefix 段: %s\n",
                    has_identity ? "出现" : "未出现", has_prefix ? "出现" : "未出现");
        Check(has_identity, "真插件注册的 harness:identity 段生效（替换了默认段）");
        Check(has_prefix, "真插件注册的 deployment:persona-prefix 段生效");
        Check(real_prompt.find("You are a coding agent with real tools available:") !=
                  std::string::npos,
              "真插件只遮蔽三段，内核兜底工具说明仍在（与插件注释一致）");
      }
      (void)value_of(rpc("plugin/unload", "{\"id\":\"dsh-custom-sysprompt\"}"));
      (void)value_of(rpc("plugin/uninstall", "{\"id\":\"dsh-custom-sysprompt\"}"));
    }
  }

  // ---------------------------------------------------------------- 收尾
  gateway.Stop();
  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
