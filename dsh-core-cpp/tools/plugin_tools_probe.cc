// SPDX-License-Identifier: Apache-2.0
// tools/plugin_tools_probe.cc —— 真机探针：插件工具服务（ctx.tools）端到端。
//
// 背景：桌面 DSH 的 @deepseek-ai/dsh-tools 挂了 tools 服务，插件用
//   ctx.tools.register(defineTool({name, description, parameters, output, execute}))
// 登记工具；手机插件宿主的 ctx 以前只有 log/endpoint/settings/on 四个函数，
// inject:['tools'] 的插件（dsh-image-gen 等）apply 第一句就崩。本探针验证补齐后的
// 四段链路：
//   插件 apply -> ctx.tools.register -> PluginHost::plugin_tools_
//   -> 内核 cb.list_tools 合并 -> 模型请求体里的 tools
//   -> 模型发 tool_calls -> 内核分发链兜底 -> PluginHost::InvokePluginTool
//   -> output.render 文本 -> tool/result 给模型
//
// 覆盖断言（每段一行 [ok]/[FAIL]）：
//   [0] 插件载入成功，ctx.tools 是对象且 register/list/has 都在（端点自证）
//   [1] 注册时广播了 tools/change（插件 ctx.on 收到）
//   [2] 模型请求体的 tools 里有 probe_echo，parameters 原样透传
//   [3] 模型发 tool_calls: probe_echo -> 真的执行，文本是 "hi!"，isError=false
//   [4] 同名遮蔽：插件注册 read，模型表里 read 只有 1 条且是原生实现
//   [5] 卸载插件后工具从模型表消失（read 仍是原生那条）
//   [6] 失败路径：async execute 抛错 / 返回值没 render 都不崩整轮
//   [7] 同步 execute（非 Promise）也接受
//
// 驱动方式与 tools/image_gen_probe.cc 同一套：进程内起一个 OpenAI 兼容假网关，
// 真起 Engine，走完整 HTTP 路由 session/create -> session/prompt -> tool/result。
// 插件走的是 plugin/load 端点（不是手工塞 PluginHost 指针），所以装配层的数据桥
// Provider 也一起被验证到。
//
// 用法（见 tools/build_bridge_probe.ps1 第六段）：
//   adb push plugin_tools_probe /data/local/tmp/
//   adb shell chmod 755 /data/local/tmp/plugin_tools_probe
//   adb shell /data/local/tmp/plugin_tools_probe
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

/// 假的 OpenAI 兼容网关：第 1 个请求回指定名字的 tool_call，之后回正文收尾。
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

  /// 每个场景开跑前调一次：本场景模型要发哪个 tool_call、参数是什么 JSON。
  void Reset(std::string tool_name, std::string tool_args) {
    std::lock_guard<std::mutex> lock(mu_);
    tool_name_ = std::move(tool_name);
    tool_args_ = std::move(tool_args);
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
    const int index = ++requests_;
    std::string tool_name;
    std::string tool_args;
    {
      std::lock_guard<std::mutex> lock(mu_);
      bodies_.push_back(body);
      tool_name = tool_name_;
      tool_args = tool_args_;
    }
    std::string sse;
    if (index == 1 && !tool_name.empty()) {
      // arguments 必须是**字符串化的 JSON**（OpenAI 协议如此）。
      std::string args_json = tool_args.empty() ? std::string("{}") : tool_args;
      std::string delta =
          "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,"
          "\"id\":\"call_probe_1\",\"type\":\"function\",\"function\":{\"name\":\"" +
          tool_name + "\",\"arguments\":";
      delta += Json(args_json).dump();
      delta += "}}]},\"finish_reason\":null}]}";
      sse += "data: " + delta + "\n\n";
      sse += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n";
    } else {
      sse += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"done\"},"
             "\"finish_reason\":null}]}\n\n";
      sse += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
    }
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
  std::string tool_name_;
  std::string tool_args_;
  std::vector<std::string> bodies_;
};

/// 假的普通 HTTP 服务：给 fetch 段当对端（纯 HTTP、随机端口、不起 TLS）。
///
/// 路由（都返回 Connection: close，与内核 HTTP 客户端同一套收尾语义）：
///   GET  /json        200 application/json  {"hello":"world","n":42}
///   GET  /text        200 text/plain        "ni hao dsh"
///   GET  /badjson     200 text/plain        "not json at all"（给 res.json() 的失败路径）
///   POST /echo        200 application/json  {method, body, probeHeader, contentType}
///   GET  /status/404  404 text/plain        "nope"
///   GET  /chunked     200 Transfer-Encoding: chunked（两块）
///   GET  /big         200 100000 字节 'A'（给截断路径）
///   GET  /slow        先睡 3000ms 再回（给超时路径）
///
/// 处理是单线程顺序的：探针里的请求本身就是串行的，而且 /slow 放在最后跑，
/// 所以「一个慢请求挡住后一个」不会影响任何断言。
class FakeHttpServer final {
 public:
  bool Start() {
    Status st = dsh::Listen("127.0.0.1", 0, 16, &listener_);
    if (!st.ok()) {
      std::printf("  FetchServer Listen 失败: %s\n", st.message().c_str());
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
    // 先读第一段：如果首字节是 0x16，说明对端在说 TLS ClientHello（也就是有人
    // 把 https 请求打到了这个明文端点上）。这里**直接挂断**，让客户端的 SSL_connect
    // 立刻拿到 EOF，从而产生一条真的「TLS 握手失败」而不是端口不通。
    // （不能交给 ReadHttpRequest：它在等 "\r\n\r\n"，而 ClientHello 里没有，
    //   会一直阻塞到客户端自己放弃，把探针拖成超时。）
    std::string request;
    char first[4096];
    std::size_t got = 0;
    if (!conn->ReadSome(first, sizeof(first), &got).ok() || got == 0) {
      conn->Close();
      return;
    }
    if (first[0] == 0x16) {
      conn->Close();
      return;
    }
    request.assign(first, got);
    {
      // 续读剩下部分（与 ReadHttpRequest 同一语义，只是首段已经在手上）。
      // 只需要覆盖探针发的这几个小请求：找到 "\r\n\r\n" 后按 Content-Length 收满。
      std::size_t content_length = 0;
      bool have_head = false;
      char chunk[4096];
      for (;;) {
        const std::size_t at = request.find("\r\n\r\n");
        if (at != std::string::npos && !have_head) {
          have_head = true;
          const std::size_t cl = request.find("Content-Length: ");
          if (cl != std::string::npos && cl < at) {
            content_length = std::strtoul(request.c_str() + cl + 16, nullptr, 10);
          }
        }
        if (have_head && request.size() >= at + 4 + content_length) break;
        std::size_t more = 0;
        if (!conn->ReadSome(chunk, sizeof(chunk), &more).ok() || more == 0) break;
        request.append(chunk, more);
      }
    }
    const std::size_t head = request.find("\r\n\r\n");
    const std::string body = head == std::string::npos ? std::string() : request.substr(head + 4);
    const std::size_t sp1 = request.find(' ');
    const std::size_t sp2 = sp1 == std::string::npos ? std::string::npos : request.find(' ', sp1 + 1);
    const std::string method =
        sp1 == std::string::npos ? std::string() : request.substr(0, sp1);
    const std::string target = (sp1 == std::string::npos || sp2 == std::string::npos)
                                   ? std::string()
                                   : request.substr(sp1 + 1, sp2 - sp1 - 1);

    if (target == "/json") {
      Send(conn.get(), 200, "OK", "application/json; charset=utf-8",
           "{\"hello\":\"world\",\"n\":42}");
      return;
    }
    if (target == "/text") {
      Send(conn.get(), 200, "OK", "text/plain; charset=utf-8", "ni hao dsh");
      return;
    }
    if (target == "/badjson") {
      Send(conn.get(), 200, "OK", "text/plain; charset=utf-8", "not json at all");
      return;
    }
    if (target == "/redirect") {
      // 302 到 /json：验证内核自己跟随重定向，并且 res.url 是最终 URL。
      std::string resp = "HTTP/1.1 302 Found\r\n";
      resp += "Location: /json\r\n";
      resp += "Content-Length: 0\r\nConnection: close\r\n\r\n";
      (void)conn->WriteAll(resp.data(), resp.size());
      conn->Close();
      return;
    }
    if (target == "/echo") {
      // 回显：让插件侧断言「服务端真的收到了 body 与自定义头」。
      const std::string probe_header = HeaderOf(request, "x-probe");
      const std::string content_type = HeaderOf(request, "content-type");
      Json echo(JsonObject{});
      echo["method"] = Json(method);
      echo["body"] = Json(body);
      echo["probeHeader"] = Json(probe_header);
      echo["contentType"] = Json(content_type);
      Send(conn.get(), 200, "OK", "application/json; charset=utf-8", echo.dump());
      return;
    }
    if (target == "/status/404") {
      Send(conn.get(), 404, "Not Found", "text/plain; charset=utf-8", "nope");
      return;
    }
    if (target == "/chunked") {
      SendChunked(conn.get());
      return;
    }
    if (target == "/bigchunked") {
      // 单个 chunk 就有 100000 字节（超过插件侧给的 4000）：内核必须按**截断**
      // 处理，而不是报「chunked 响应格式错误」。
      std::string resp =
          "HTTP/1.1 200 OK\r\n"
          "Content-Type: text/plain; charset=utf-8\r\n"
          "Transfer-Encoding: chunked\r\n"
          "Connection: close\r\n\r\n";
      const std::string big(100000, 'B');
      char size[16];
      std::snprintf(size, sizeof(size), "%zx", big.size());
      resp += std::string(size) + "\r\n" + big + "\r\n0\r\n\r\n";
      (void)conn->WriteAll(resp.data(), resp.size());
      conn->Close();
      return;
    }
    if (target == "/big") {
      // 100000 字节：远超插件侧显式给的 maxResponseBytes=4000，用来验证截断标记。
      const std::string big(100000, 'A');
      Send(conn.get(), 200, "OK", "text/plain; charset=utf-8", big);
      return;
    }
    if (target == "/slow") {
      // 3000ms > 插件侧 timeoutMs=1000（内核看门狗在 1000+1000ms 时掐断）。
      std::this_thread::sleep_for(std::chrono::milliseconds(3000));
      // 客户端此时已经关了连接，写失败是预期的；忽略返回值即可。
      (void)conn->WriteAll("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nlate", 44);
      conn->Close();
      return;
    }
    Send(conn.get(), 404, "Not Found", "text/plain; charset=utf-8", "no route");
  }

  /// 取一条头（名大小写不敏感），值去掉首尾空白。
  static std::string HeaderOf(const std::string& request, const std::string& name) {
    const std::size_t head = request.find("\r\n\r\n");
    const std::string head_text = head == std::string::npos ? request : request.substr(0, head);
    std::size_t pos = 0;
    while (pos < head_text.size()) {
      const std::size_t nl = head_text.find("\r\n", pos);
      const std::size_t end = nl == std::string::npos ? head_text.size() : nl;
      const std::string line = head_text.substr(pos, end - pos);
      const std::size_t colon = line.find(':');
      if (colon != std::string::npos) {
        std::string key = line.substr(0, colon);
        for (char& c : key) {
          if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
        }
        if (key == name) {
          std::string value = line.substr(colon + 1);
          while (!value.empty() && (value.front() == ' ' || value.front() == '\t')) {
            value.erase(value.begin());
          }
          while (!value.empty() && (value.back() == ' ' || value.back() == '\t')) value.pop_back();
          return value;
        }
      }
      if (nl == std::string::npos) break;
      pos = nl + 2;
    }
    return std::string();
  }

  static void Send(Connection* conn, int status, const char* reason, const std::string& content_type,
                   const std::string& body) {
    std::string resp = "HTTP/1.1 " + std::to_string(status) + " " + reason + "\r\n";
    resp += "Content-Type: " + content_type + "\r\n";
    resp += "X-Probe-Server: fake-http\r\n";
    resp += "Content-Length: " + std::to_string(body.size()) + "\r\n";
    resp += "Connection: close\r\n\r\n";
    resp += body;
    (void)conn->WriteAll(resp.data(), resp.size());
    conn->Close();
  }

  static void SendChunked(Connection* conn) {
    std::string resp =
        "HTTP/1.1 200 OK\r\n"
        "Content-Type: text/plain; charset=utf-8\r\n"
        "Transfer-Encoding: chunked\r\n"
        "Connection: close\r\n\r\n";
    const std::string a = "chunk one|";
    const std::string b = "chunk two";
    char size[16];
    std::snprintf(size, sizeof(size), "%zx", a.size());
    resp += std::string(size) + "\r\n" + a + "\r\n";
    std::snprintf(size, sizeof(size), "%zx", b.size());
    resp += std::string(size) + "\r\n" + b + "\r\n";
    resp += "0\r\n\r\n";
    (void)conn->WriteAll(resp.data(), resp.size());
    conn->Close();
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
};

template <typename Predicate>
bool WaitFor(Predicate done, int timeout_ms) {
  for (int waited = 0; waited < timeout_ms; waited += 20) {
    if (done()) return true;
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  }
  return done();
}

// ---------------------------------------------------------------- 两个测试插件
//
// 都是**单文件 ES module**（宿主不支持 import），inject:['tools'] 声明与桌面插件
// 一致。defineTool 内联一份最小实现：与 @deepseek-ai/dsh-tools 的 defineTool 同形
// （parameters 的 required 由顶层 required:true 提升出来）。
const char kToolsPlugin[] = R"DSHTOOL(
export const inject = ['tools']

function compileValue(spec) {
  var out = {}
  var keys = ['type', 'description', 'title', 'default', 'examples', 'enum', 'const', 'additionalProperties']
  for (var i = 0; i < keys.length; i++) {
    if (spec[keys[i]] !== undefined) out[keys[i]] = spec[keys[i]]
  }
  if (spec.items !== undefined) out.items = compileValue(spec.items)
  if (spec.properties !== undefined) out.properties = compileProperties(spec.properties).properties
  return out
}

function compileProperties(spec) {
  var properties = {}
  var required = []
  var names = Object.keys(spec)
  for (var i = 0; i < names.length; i++) {
    var value = spec[names[i]]
    properties[names[i]] = compileValue(value)
    if (value !== null && value !== undefined && value.required === true) required.push(names[i])
  }
  return { properties: properties, required: required }
}

function defineTool(options) {
  var compiled = compileProperties(options.parameters || {})
  return {
    name: options.name,
    description: options.description || '',
    parameters: { type: 'object', properties: compiled.properties, required: compiled.required },
    output: options.output,
    execute: async function (args, exec) { return options.execute(args || {}, exec) },
  }
}

var changeCount = 0
var lastChange = ''

export function apply(ctx) {
  if (ctx === null || ctx === undefined) throw new Error('apply: ctx is missing')
  var tools = ctx.tools
  if (tools === null || tools === undefined || typeof tools !== 'object') {
    throw new Error('apply: ctx.tools is not an object (got ' + String(tools) + ')')
  }
  if (typeof tools.register !== 'function' || typeof tools.list !== 'function' ||
      typeof tools.has !== 'function' || typeof tools.unregister !== 'function') {
    throw new Error('apply: ctx.tools 缺少 register/list/has/unregister')
  }
  // tools/change：先订阅再注册，才能收到本次注册广播。
  ctx.on('tools/change', function (payload) {
    changeCount += 1
    lastChange = payload !== null && payload !== undefined && payload.name !== undefined
      ? String(payload.name) : ''
  })

  tools.register(defineTool({
    name: 'probe_echo',
    description: '回显工具：把 text 后面接一个感叹号。',
    parameters: { text: { type: 'string', required: true, description: '要回显的文本' } },
    output: {
      schema: { type: 'string' },
      render: function (args, value) { return [{ type: 'text', text: String(value) }] },
    },
    async execute(args) { return String(args.text) + '!' },
  }))

  // 同步 execute（非 async）：宿主也必须接受（分支 PromiseState < 0）。
  tools.register({
    name: 'probe_sync',
    description: '同步 execute 的工具（返回 Promise 以外的东西）。',
    parameters: { type: 'object', properties: {} },
    output: { schema: { type: 'string' }, render: function (a, v) { return [{ type: 'text', text: 'sync:' + String(v) }] } },
    execute: function () { return 'ok' },
  })

  // async execute 抛错：必须变成 isError 的 tool/result，而不是整轮崩掉。
  tools.register({
    name: 'probe_boom',
    description: '必抛错的工具（验证失败路径）。',
    parameters: { type: 'object', properties: {} },
    execute: async function () { throw new Error('boom from plugin') },
  })

  // 没有 output.render：结果退回 JSON 文本。
  tools.register({
    name: 'probe_obj',
    description: '返回对象且未声明 output.render。',
    parameters: { type: 'object', properties: {} },
    execute: async function () { return { a: 1, b: 'x' } },
  })

  // 自证端点：把 ctx.tools 的实际形态回给探针（不依赖内核合并逻辑）。
  ctx.endpoint('probe/selfcheck', function () {
    var listed = tools.list()
    var names = []
    for (var i = 0; i < listed.length; i++) names.push(listed[i].name)
    return {
      toolsType: typeof tools,
      names: names.join(','),
      echo: tools.has('probe_echo'),
      changeCount: changeCount,
      lastChange: lastChange,
      inject: inject.join(','),
    }
  })
}
)DSHTOOL";

const char kShadowPlugin[] = R"DSHSHADOW(
export const inject = ['tools']

export function apply(ctx) {
  ctx.tools.register({
    name: 'read',
    description: '插件版的 read（应与原生同名，被原生遮蔽）。',
    parameters: { type: 'object', properties: { path: { type: 'string', description: '插件版路径参数' } }, required: ['path'] },
    output: { schema: { type: 'string' }, render: function (a, v) { return [{ type: 'text', text: 'plugin-read:' + String(v) }] } },
    execute: async function () { return 'plugin read ran' },
  })
  ctx.endpoint('probe/shadow-selfcheck', function () {
    var listed = ctx.tools.list()
    var names = []
    for (var i = 0; i < listed.length; i++) names.push(listed[i].name)
    return { names: names.join(','), hasRead: ctx.tools.has('read') }
  })
}
)DSHSHADOW";


// 第二个测试插件：验证第 4 步的 Node 内置模块（node:buffer / node:fs[.promises] /
// node:os / node:crypto）。它们全部经 global.__dshHostBridge 转发到内核的
// plugin/fs 端点（Engine::PluginFs），JS 侧不自己造文件访问。
//
// 为什么用 __dshRequire 而不是 import：本宿主不支持 import（host.cc 的
// RejectImports），插件的模块依赖一律走 loader 的登记表（与 CJS bundle 同一条）。
const char kNodeShimsPlugin[] = R"DSHNODE(
export const inject = ['tools']

// 注意：ES module 作用域里没有 global（那是 CJS/Node 的绑定），用 globalThis。
var HOST = typeof globalThis !== 'undefined' ? globalThis : undefined

function req(name) {
  if (HOST === undefined || typeof HOST.__dshRequire !== 'function') {
    throw new Error('__dshRequire missing')
  }
  return HOST.__dshRequire(name)
}

export function apply(ctx) {
  var Buffer = req('node:buffer').Buffer
  var fsSync = req('node:fs')
  var fsp = req('node:fs/promises')
  var os = req('node:os')
  var crypto = req('node:crypto')

  ctx.tools.register({
    name: 'probe_node',
    description: '内置模块自检：Buffer/fs/os/crypto 各跑一遍。',
    parameters: { type: 'object', properties: {} },
    output: {
      schema: { type: 'string' },
      render: function (a, v) { return [{ type: 'text', text: String(v) }] },
    },
    execute: async function () {
      var dir = os.tmpdir() + '/shim-probe'
      fsSync.mkdirSync(dir, { recursive: true })
      var text = 'ni hao dsh'
      var roundtrip = Buffer.from(text, 'utf8').toString('utf8')
      var b64 = Buffer.from(text, 'utf8').toString('base64')
      var back = Buffer.from(b64, 'base64').toString('utf8')
      var file = dir + '/probe.txt'
      fsSync.writeFileSync(file, text)
      var readBack = fsSync.readFileSync(file, 'utf8')
      await fsp.writeFile(dir + '/probe2.txt', 'async')
      var read2 = await fsp.readFile(dir + '/probe2.txt', 'utf8')
      var hex = crypto.randomBytes(4).toString('hex')
      // fetch 现在有真实现了（见第 9 段 fetch 探针）。这里只钉「连不上会 reject 且
      // 错误可读」，顺带证明模块自检与 fetch 在同一次工具执行里能共存。
      var fetchError = ''
      try { await fetch('http://127.0.0.1:1/none') } catch (e) {
        fetchError = e !== null && e !== undefined && e.message !== undefined ? String(e.message) : String(e)
      }
      return JSON.stringify({
        homedir: os.homedir(),
        tmpdir: os.tmpdir(),
        roundtrip: roundtrip,
        b64: b64,
        back: back,
        readBack: readBack,
        read2: read2,
        hexLen: hex.length,
        exists: fsSync.existsSync(file),
        isBuffer: Buffer.isBuffer(Buffer.alloc(3)),
        fetchType: typeof fetch,
        fetchError: fetchError,
      })
    },
  })
}
)DSHNODE";

// 第三个测试插件：fetch（插件侧 HTTP，走内核 plugin/http 端点）。
//
// 断言分两半：错误路径（拒绝协议 / 超时 / 截断）必须在插件里当场判，正常路径
// 只把结果原样打包回来，由 C++ 侧逐条断言 —— 这样失败时打印的东西是人能读的
// 结构，而不是一串转义后的 JSON。
const char kFetchPlugin[] = R"DSHFETCH(
export const inject = ['tools']

var HOST = typeof globalThis !== 'undefined' ? globalThis : undefined

export function apply(ctx) {
  var failed = null
  var results = {}

  async function scenario(name, fn) {
    if (failed !== null) return
    try {
      results[name] = await fn()
    } catch (e) {
      failed = name + ': ' + (e !== null && e !== undefined && e.message !== undefined ? String(e.message) : String(e))
    }
  }

  ctx.tools.register({
    name: 'probe_fetch',
    description: 'fetch 端到端自检（对着探针里的假 HTTP 服务）。',
    parameters: { type: 'object', properties: { base: { type: 'string', required: true } } },
    output: {
      schema: { type: 'string' },
      render: function (a, v) { return [{ type: 'text', text: String(v) }] },
    },
    execute: async function (args) {
      var base = String(args.base)
      if (failed !== null) return JSON.stringify({ failed: failed })

      // 1) GET JSON：status / ok / text() / res.url
      await scenario('json', async function () {
        var res = await fetch(base + '/json')
        return { status: res.status, ok: res.ok, url: res.url,
                 text: await res.text(), contentType: res.headers.get('content-type'),
                 hasServer: res.headers.has('x-probe-server'),
                 statusText: res.statusText }
      })

      // 2) res.json() 正常解析
      await scenario('jsonParsed', async function () {
        var res = await fetch(base + '/json')
        var value = await res.json()
        return { hello: value.hello, n: value.n }
      })

      // 3) res.json() 解析失败必须 reject
      await scenario('jsonBroken', async function () {
        var res = await fetch(base + '/badjson')
        var message = ''
        try { await res.json() } catch (e) { message = String(e.message) }
        return { rejected: message.length > 0, message: message, text: await res.text() }
      })

      // 4) POST + body + 自定义头：服务端回显收到了什么
      await scenario('post', async function () {
        var res = await fetch(base + '/echo', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', 'X-Probe': 'fetch-probe' },
          body: JSON.stringify({ hi: 'there', n: 7 }),
        })
        var echo = await res.json()
        return { status: res.status, echo: echo }
      })

      // 5) 404：ok=false 但**不 reject**（fetch 语义）
      await scenario('notFound', async function () {
        var res = await fetch(base + '/status/404')
        return { status: res.status, ok: res.ok, text: await res.text() }
      })

      // 6) chunked 响应：两块拼起来
      await scenario('chunked', async function () {
        var res = await fetch(base + '/chunked')
        return { status: res.status, text: await res.text(),
                 te: res.headers.get('transfer-encoding') }
      })

      // 7) 大响应 + maxResponseBytes：截断标记 + 正文长度
      await scenario('big', async function () {
        var res = await fetch(base + '/big', { maxResponseBytes: 4000 })
        var text = await res.text()
        return { status: res.status, truncated: res.truncated === true, length: text.length,
                 head: text.slice(0, 3) }
      })

      // 7b) 单个 chunk 就超上限：同样按截断处理（不报 chunked 格式错误）
      await scenario('bigChunked', async function () {
        var res = await fetch(base + '/bigchunked', { maxResponseBytes: 4000 })
        var text = await res.text()
        return { status: res.status, truncated: res.truncated === true, length: text.length }
      })

      // 8) 超时：init.timeoutMs=1000，服务端睡 3000ms -> 必须 reject 且文本可读
      await scenario('timeout', async function () {
        var started = Date.now()
        var message = ''
        try { await fetch(base + '/slow', { timeoutMs: 1000 }) } catch (e) {
          message = String(e.message)
        }
        return { message: message, elapsed: Date.now() - started }
      })

      // 9) file:// 必须被拒（内核端点先于任何网络动作拒绝）
      await scenario('fileScheme', async function () {
        var message = ''
        try { await fetch('file:///etc/hosts') } catch (e) {
          message = String(e.message)
        }
        return { message: message }
      })

      // 10) https 握手失败：把 https 打到**明文**端口上，必须拿到一条有原因的
      //     「TLS 握手失败」，而不是空 reject 或超时。
      await scenario('tls', async function () {
        var message = ''
        try { await fetch(base.replace('http://', 'https://') + '/text') } catch (e) {
          message = String(e.message)
        }
        return { message: message }
      })

      // 10b) 重定向：内核自己跟 302 -> /json，res.url 是最终 URL
      await scenario('redirect', async function () {
        var res = await fetch(base + '/redirect')
        var value = await res.json()
        return { status: res.status, url: res.url, redirected: res.redirected === true,
                 hello: value.hello }
      })

      // 11) 连不上：错误里有目标主机/端口，便于定位
      await scenario('refused', async function () {
        var message = ''
        try { await fetch('http://127.0.0.1:1/none') } catch (e) {
          message = String(e.message)
        }
        return { message: message }
      })

      // 12) arrayBuffer 的形状（QuickJS 里是 ArrayBuffer 还是 Uint8Array 都接受）
      await scenario('arrayBuffer', async function () {
        var res = await fetch(base + '/text')
        var buffer = await res.arrayBuffer()
        var name = 'unknown'
        if (typeof ArrayBuffer !== 'undefined' && buffer instanceof ArrayBuffer) name = 'ArrayBuffer'
        else if (typeof Uint8Array !== 'undefined' && buffer !== null && buffer !== undefined) name = 'Uint8Array-or-other'
        var length = buffer !== null && buffer !== undefined && typeof buffer.byteLength === 'number'
          ? buffer.byteLength : (typeof buffer === 'object' && buffer !== null ? buffer.length : 0)
        return { name: name, length: length }
      })

      if (failed !== null) return JSON.stringify({ failed: failed })
      return JSON.stringify({ results: results })
    },
  })
}
)DSHFETCH";
// 第四个测试插件：真带 ES module import 的插件（本轮新增能力）。
//
// 与上面几个插件的区别只有一点：它们的依赖全部走 __dshRequire（CJS 形态），
// 而这里用**真正的 import**，覆盖原版 dsh-image-gen 的四个形态：
//   import { promises as fs } from 'node:fs'   —— 裸模块名 + named + 别名
//   import path from 'node:path'               —— 裸模块名 + default
//   import { helper } from './helper.js'       —— 相对路径兄弟文件
//   import { aFn } from './loop-a.js'          —— 循环 import（a <-> b）
//
// 断言由 C++ 侧逐条检查（插件只把事实打包回 JSON），见 main 里的第 10 段。
const char kEsmPluginIndex[] = R"DSHESM(
import { promises as fs } from 'node:fs'
import { mkdirSync, writeFileSync, readFileSync, existsSync } from 'node:fs'
import path from 'node:path'
import os from 'node:os'
import crypto from 'node:crypto'
import { helper, HELPER_VALUE, helperEvals } from './helper.js'
import { loopA } from './loop-a.js'
import { loopB } from './loop-b.js'

export const name = 'probe-esm'
export const inject = ['tools']

export function apply(ctx) {
  ctx.endpoint('probe/esm-selfcheck', function () {
    var dir = os.tmpdir() + '/esm-probe'
    mkdirSync(dir, { recursive: true })
    var file = path.join(dir, 'esm.txt')
    writeFileSync(file, 'esm writes')
    var back = readFileSync(file, 'utf8')
    var b64 = crypto.randomBytes(8).toString('base64')
    return {
      joined: path.join('a', 'b'),
      homedir: os.homedir(),
      tmpdir: os.tmpdir(),
      joinedIsPath: typeof path.join === 'function',
      writeRead: back,
      exists: existsSync(file),
      b64Len: b64.length,
      helper: helper(),
      helperValue: HELPER_VALUE,
      helperEvals: helperEvals(),
      loopA: loopA(),
      loopB: loopB(),
      promisesIsObject: typeof fs.writeFile === 'function',
    }
  })
}
)DSHESM";

// 兄弟文件：helper.js 自己记一次求值次数（同一模块被两个导入方 import，
// 求值必须只发生一次）。
const char kEsmHelper[] = R"DSHHELPER(
globalThis.__esmHelperEvals = (globalThis.__esmHelperEvals || 0) + 1

export const HELPER_VALUE = 42

export function helper() {
  return 'helper-ok'
}

export function helperEvals() {
  return globalThis.__esmHelperEvals || 0
}
)DSHHELPER";

// 循环 import：a 从 b 拿函数、b 从 a 拿函数。用 function 声明（提升），
// 避免循环里 const 绑定处于 TDZ 导致求值顺序挑剔。
const char kEsmLoopA[] = R"DSHLOOPA(
import { loopB } from './loop-b.js'

export function loopA() {
  return 'A->' + loopB()
}
)DSHLOOPA";

const char kEsmLoopB[] = R"DSHLOOPB(
import { loopA } from './loop-a.js'

export function loopB() {
  return 'B(' + typeof loopA + ')'
}
)DSHLOOPB";

// 不存在的模块：必须给出可读错误（点名不支持 + 支持清单），而不是 QuickJS 默认的
// "could not load module 'whatever'"。
const char kEsmMissingModule[] = R"DSHMISSING(
import x from 'whatever'

export function apply(ctx) {
  ctx.log('should never run: ' + String(x))
}
)DSHMISSING";

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  FakeModelGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假模型网关 127.0.0.1:%u\n", static_cast<unsigned>(gateway.port()));

  FakeHttpServer fetch_server;
  if (!fetch_server.Start()) return 1;
  std::printf("[0b] 假 HTTP 服务 127.0.0.1:%u（fetch 段的对端）\n",
              static_cast<unsigned>(fetch_server.port()));

  const std::string home = "/data/local/tmp/plugin_tools_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-plugin-tools";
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
    (void)engine.HandleHttp("GET", "/?token=probe-token-plugin-tools", "", "", &resp);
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

  // 安装：写 <plugins>/<id>/index.js + manifest.json，再走 plugin/load。
  // 为什么直接写文件而不是调 plugin/install：install 要下载/解包，探针里没有对端
  // registry；而手工放置的插件正是 Load 的自愈路径（无 source.js 时从 entry 编译）。
  auto install = [&](const std::string& id, const char* source) -> bool {
    const std::string dir = home + "/plugins/" + id;
    WriteFile(dir + "/index.js", std::string(source));
    JsonObject manifest;
    manifest.emplace_back("id", Json(id));
    manifest.emplace_back("name", Json(id));
    manifest.emplace_back("version", Json(std::string("0.0.1")));
    manifest.emplace_back("entry", Json(std::string("index.js")));
    manifest.emplace_back("source", Json(std::string("local")));
    manifest.emplace_back("platform", Json(std::string("web")));
    manifest.emplace_back("inject", Json(std::string("[\"tools\"]")));
    manifest.emplace_back("installedAt", Json(static_cast<std::int64_t>(0)));
    manifest.emplace_back("bytecodeHash", Json(std::string()));
    WriteFile(dir + "/manifest.json", Json(JsonObject(std::move(manifest))).dump() + "\n");
    const Json v = value_of(rpc("plugin/load", "{\"id\":\"" + id + "\"}"));
    const bool ok = v.get_bool("ok", false);
    if (!ok) std::printf("    plugin/load %s: %s\n", id.c_str(), v.get_string("error").c_str());
    return ok;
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
  auto messages = [&](const std::string& sid) -> JsonArray {
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)},
                                      {"maxMessages", Json(static_cast<std::int64_t>(400))}});
    const Json v = value_of(rpc("session/messages", args.dump()));
    const Json* records = v.find("records");
    return (records == nullptr || !records->is_array()) ? JsonArray() : records->array();
  };
  auto event_count = [&](const std::string& sid, const std::string& type) -> int {
    int count = 0;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event != nullptr && event->get_string("type") == type) ++count;
    }
    return count;
  };
  auto tool_text = [&](const std::string& sid) -> std::string {
    std::string text;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event == nullptr || event->get_string("type") != "tool/result") continue;
      const Json* data = event->find("data");
      if (data == nullptr) continue;
      const Json* message = data->find("message");
      if (message == nullptr) continue;
      const Json* content = message->find("content");
      if (content == nullptr || !content->is_array()) continue;
      for (const Json& block : content->array()) {
        if (block.get_string("type") == "text") text = block.get_string("text");
      }
    }
    return text;
  };
  auto tool_is_error = [&](const std::string& sid) -> bool {
    bool is_error = true;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event == nullptr || event->get_string("type") != "tool/result") continue;
      const Json* data = event->find("data");
      if (data == nullptr) continue;
      const Json* message = data->find("message");
      if (message == nullptr) continue;
      is_error = message->get_bool("isError", true);
    }
    return is_error;
  };
  auto tool_result_envelope = [&](const std::string& sid) -> Json {
    Json found;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event == nullptr || event->get_string("type") != "tool/result") continue;
      const Json* data = event->find("data");
      if (data == nullptr) continue;
      const Json* result = data->find("result");
      if (result != nullptr) found = *result;
    }
    return found;
  };
  /// 跑一次场景（可指定工具名；tool_name 为空表示不发 tool_call）。
  auto run_scenario = [&](const std::string& tool_name, const std::string& tool_args,
                          const char* user_text) -> std::string {
    gateway.Reset(tool_name, tool_args);
    const std::string sid = create_session();
    prompt(sid, user_text);
    WaitFor([&] { return gateway.requests() >= (tool_name.empty() ? 1 : 2); }, 30000);
    if (!tool_name.empty()) {
      WaitFor([&] { return event_count(sid, "tool/result") >= 1; }, 30000);
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(300));
    return sid;
  };
  /// 模型请求体里 tools 数组的函数名清单。
  auto tool_names_at = [&](std::size_t index) -> std::vector<std::string> {
    std::vector<std::string> names;
    Json parsed;
    const Json* tools = nullptr;
    if (Json::Parse(gateway.body_at(index), &parsed).ok()) tools = parsed.find("tools");
    if (tools != nullptr && tools->is_array()) {
      for (const Json& entry : tools->array()) {
        const Json* fn = entry.find("function");
        if (fn != nullptr) names.push_back(fn->get_string("name"));
      }
    }
    return names;
  };
  auto find_spec = [&](std::size_t index, const std::string& name) -> Json {
    Json parsed;
    const Json* tools = nullptr;
    if (Json::Parse(gateway.body_at(index), &parsed).ok()) tools = parsed.find("tools");
    if (tools != nullptr && tools->is_array()) {
      for (const Json& entry : tools->array()) {
        const Json* fn = entry.find("function");
        if (fn != nullptr && fn->get_string("name") == name) return entry;
      }
    }
    return Json();
  };

  // --------------------------------------------------------------- 0. 载入插件
  std::printf("\n[0] 装插件 probe-tools（inject:['tools']）\n");
  const bool installed = install("probe-tools", kToolsPlugin);
  Check(installed, "plugin/load 成功（ctx.tools 存在，否则 apply 会抛）");
  if (!installed) {
    std::printf("\n=== failures: %d ===\n", g_failures);
    return g_failures;
  }
  {
    // 端点自证：ctx.tools 的形态与登记内容（不经过内核合并逻辑）。
    const Json v = value_of(rpc("plugin/endpoints", "{}"));
    const Json* endpoints = v.find("endpoints");
    bool has_selfcheck = false;
    if (endpoints != nullptr && endpoints->is_array()) {
      for (const Json& one : endpoints->array()) {
        if (one.as_string() == "probe/selfcheck") has_selfcheck = true;
      }
    }
    Check(has_selfcheck, "插件端点 probe/selfcheck 已登记（apply 真的跑完了）");
    // 直接调插件端点：走的是 PluginHost::InvokeEndpoint 那条既有通路。
    Json self;
    {
      std::lock_guard<std::mutex> lock(engine.plugin_mutex());
      dsh::pluginhost::PluginHost* host = engine.plugin_host();
      if (host != nullptr) {
        std::string result;
        const Status inv = host->InvokeEndpoint("probe/selfcheck", "{}", &result);
        if (inv.ok() && Json::Parse(result, &self).ok()) {
          // 已经是 JSON 值
        } else {
          std::printf("    自证端点调用失败: %s\n",
                      inv.ok() ? result.c_str() : inv.message().c_str());
        }
      }
    }
    Check(self.get_string("toolsType") == "object", "ctx.tools 是对象（不是函数/undefined）");
    Check(self.get_bool("echo", false), "ctx.tools.has('probe_echo') 为真");
    Check(self.get_string("inject") == "tools", "插件 inject 声明为 ['tools']");
    std::printf("    ctx.tools.list() = %s\n", self.get_string("names").c_str());

    // --------------------------------------------------------- 1. tools/change
    std::printf("\n[1] 注册时广播 tools/change\n");
    const std::int64_t changes = self.get_int64("changeCount", 0);
    std::printf("    插件收到的 tools/change 条数: %lld，最后一条 name=%s\n",
                static_cast<long long>(changes), self.get_string("lastChange").c_str());
    Check(changes >= 1, "插件 ctx.on('tools/change') 至少收到 1 条");
    Check(!self.get_string("lastChange").empty(), "事件载荷里带 name");
  }

  // ------------------------------------------------------- 2/3. 工具表 + 执行
  std::printf("\n[2] 模型请求体里的插件工具声明\n");
  {
    const std::string sid = run_scenario("probe_echo", "{\"text\":\"hi\"}", "用探针工具回显一下");
    const std::vector<std::string> names = tool_names_at(0);
    bool has_echo = false;
    for (const std::string& one : names) {
      if (one == "probe_echo") has_echo = true;
    }
    std::printf("    模型看到的工具数: %zu，其中插件工具 probe_echo: %s\n", names.size(),
                has_echo ? "有" : "无");
    Check(has_echo, "tools 声明里有 probe_echo");
    Check(names.size() >= 10, "原生工具也在（合并不是替换，实测 " +
                                  std::to_string(names.size()) + " 条）");
    const Json spec = find_spec(0, "probe_echo");
    const Json* fn = spec.find("function");
    const Json* params = fn == nullptr ? nullptr : fn->find("parameters");
    const Json* props = params == nullptr ? nullptr : params->find("properties");
    Check(props != nullptr && props->find("text") != nullptr &&
              props->find("text")->get_string("type") == "string",
          "parameters 原样透传：text 是 string");
    const Json* required = params == nullptr ? nullptr : params->find("required");
    Check(required != nullptr && required->is_array() && required->array().size() == 1 &&
              required->array().front().as_string() == "text",
          "required 里只有 text（defineTool 的顶层 required:true 被提升）");

    std::printf("\n[3] 模型发 tool_calls: probe_echo -> 真的执行\n");
    const std::string text = tool_text(sid);
    std::printf("    工具文本: %s\n", text.c_str());
    Check(text == "hi!", "工具结果文本是 <text>!（实测「" + text + "」）");
    Check(tool_is_error(sid) == false, "isError=false");
    const Json envelope = tool_result_envelope(sid);
    Check(envelope.get_bool("ok", false) == true, "result.ok=true");
    const Json* meta = envelope.find("meta");
    Check(meta != nullptr && meta->get_bool("pluginTool", false),
          "result.meta.pluginTool=true（客户端能看出这条来自插件）");
    Check(event_count(sid, "tool/call") >= 1 && event_count(sid, "tool/result") >= 1,
          "tool/call 与 tool/result 成对出现");
  }

  // ------------------------------------------------------------- 4. 同名遮蔽
  std::printf("\n[4] 同名遮蔽：插件注册 read，原生优先\n");
  {
    const bool shadow_ok = install("probe-shadow", kShadowPlugin);
    Check(shadow_ok, "第二个插件载入成功");
    {
      std::lock_guard<std::mutex> lock(engine.plugin_mutex());
      dsh::pluginhost::PluginHost* host = engine.plugin_host();
      std::string result;
      Json self;
      if (host != nullptr) {
        const Status inv = host->InvokeEndpoint("probe/shadow-selfcheck", "{}", &result);
        if (inv.ok()) (void)Json::Parse(result, &self);
      }
      Check(self.get_bool("hasRead", false), "插件 read 确实登记进了注册表");
      std::printf("    注册表里的工具: %s\n", self.get_string("names").c_str());
    }
    const std::string sid = run_scenario(std::string(), std::string(), "只看看工具表");
    const std::vector<std::string> names = tool_names_at(0);
    int read_count = 0;
    for (const std::string& one : names) {
      if (one == "read") ++read_count;
    }
    std::printf("    模型表里 read 出现 %d 次\n", read_count);
    Check(read_count == 1, "模型只看到 1 个 read（同名的那条被遮蔽）");
    const Json spec = find_spec(0, "read");
    const Json* fn = spec.find("function");
    const Json* params = fn == nullptr ? nullptr : fn->find("parameters");
    const Json* props = params == nullptr ? nullptr : params->find("properties");
    const Json* path = props == nullptr ? nullptr : props->find("path");
    const std::string path_desc = path == nullptr ? std::string() : path->get_string("description");
    std::printf("    留下的 read 的 path 描述: %s\n", path_desc.c_str());
    Check(path_desc.find("相对工作区") != std::string::npos,
          "留下的那条是原生实现（path 描述是原生文案）");
    bool has_echo = false;
    for (const std::string& one : names) {
      if (one == "probe_echo") has_echo = true;
    }
    Check(has_echo, "遮蔽只针对同名，probe_echo 仍在");
  }

  // ------------------------------------------------------- 5. 卸载后的清理
  std::printf("\n[5] 卸载插件 -> 工具从模型表消失\n");
  {
    uninstall("probe-tools");
    std::string out;
    {
      std::lock_guard<std::mutex> lock(engine.plugin_mutex());
      dsh::pluginhost::PluginHost* host = engine.plugin_host();
      if (host != nullptr) (void)host->InvokeEndpoint("probe/selfcheck", "{}", &out);
    }
    Check(out.empty() || out == "null", "卸载后插件端点也消失（InvokeEndpoint 不再命中）");
    const std::string sid = run_scenario(std::string(), std::string(), "再看一次工具表");
    const std::vector<std::string> names = tool_names_at(0);
    bool has_echo = false;
    for (const std::string& one : names) {
      if (one == "probe_echo") has_echo = true;
    }
    std::printf("    卸载后模型看到的工具数: %zu，probe_echo: %s\n", names.size(),
                has_echo ? "有（不该有）" : "无");
    Check(!has_echo, "probe_echo 已从模型工具表消失");
    int read_count = 0;
    for (const std::string& one : names) {
      if (one == "read") ++read_count;
    }
    Check(read_count == 1, "原生 read 不受影响（仍是 1 条）");
  }

  // -------------------------------------------------- 6/7. 失败路径 + 同步 execute
  std::printf("\n[6] 失败路径不崩整轮\n");
  {
    Check(install("probe-tools", kToolsPlugin), "重新载入 probe-tools 成功");

    const std::string sid_boom = run_scenario("probe_boom", "{}", "调那个会抛错的工具");
    const std::string boom_text = tool_text(sid_boom);
    std::printf("    抛错工具的结果文本: %s\n", boom_text.c_str());
    Check(tool_is_error(sid_boom) == true, "isError=true（工具失败被标出来）");
    Check(boom_text.find("boom from plugin") != std::string::npos,
          "错误文本里带上插件抛的信息（带上下文）");
    Check(event_count(sid_boom, "turn/end") >= 1, "整轮正常收尾（turn/end 存在，agent 没崩）");

    const std::string sid_obj = run_scenario("probe_obj", "{}", "调那个没有 render 的工具");
    const std::string obj_text = tool_text(sid_obj);
    std::printf("    无 render 工具的结果文本: %s\n", obj_text.c_str());
    Check(obj_text.find("\"a\"") != std::string::npos && obj_text.find("1") != std::string::npos,
          "render 缺失时退回 JSON 文本");
    Check(tool_is_error(sid_obj) == false, "无 render 不算失败");

    std::printf("\n[7] 同步 execute（非 Promise）\n");
    const std::string sid_sync = run_scenario("probe_sync", "{}", "调同步工具");
    const std::string sync_text = tool_text(sid_sync);
    std::printf("    同步工具的结果文本: %s\n", sync_text.c_str());
    Check(sync_text == "sync:ok", "同步 execute 的返回值也走 render");
    Check(tool_is_error(sid_sync) == false, "同步工具 isError=false");
  }

  // --------------------------------------------------- 8. Node 内置模块
  std::printf("\n[8] Node 内置模块（node:buffer / node:fs / node:os / node:crypto）\n");
  {
    Check(install("probe-node", kNodeShimsPlugin), "插件载入成功（import 面都注册上了）");
    const std::string sid = run_scenario("probe_node", "{}", "跑一遍内置模块自检");
    const std::string text = tool_text(sid);
    std::printf("    自检结果: %s\n", text.c_str());
    Check(tool_is_error(sid) == false, "内置模块自检没有失败");
    Json parsed;
    const bool parsed_ok = Json::Parse(text, &parsed).ok();
    Check(parsed_ok, "结果是 JSON（自检逐项都跑完了）");
    if (parsed_ok) {
      Check(parsed.get_string("roundtrip") == "ni hao dsh", "Buffer utf8 往返正确");
      Check(parsed.get_string("b64") == "bmkgaGFvIGRzaA==", "Buffer base64 编码正确（实测 " +
                                    parsed.get_string("b64") + "）");
      Check(parsed.get_string("back") == "ni hao dsh", "Buffer base64 解码正确");
      Check(parsed.get_string("readBack") == "ni hao dsh",
            "fs.writeFileSync + readFileSync 往返（真的经内核 plugin/fs 落盘）");
      Check(parsed.get_string("read2") == "async",
            "fs/promises 的 await writeFile/readFile 也通（Promise 被宿主 drain 了）");
      Check(parsed.get_int64("hexLen", 0) == 8, "crypto.randomBytes(4).toString(hex) 是 8 字符");
      Check(parsed.get_bool("exists", false), "fs.existsSync 命中刚写的文件");
      Check(parsed.get_bool("isBuffer", false), "Buffer.isBuffer 认可 Buffer.alloc");
      Check(!parsed.get_string("homedir").empty(), "os.homedir() 有值（由内核注入）");
      Check(parsed.get_string("tmpdir").find("/tmp") != std::string::npos,
            "os.tmpdir() 落在内核给的目录里");
      Check(parsed.get_string("fetchType") == "function",
            "fetch 是函数（插件不会因为 fetch 未定义而在 apply 里崩）");
      // fetch 现在有真实现：这条只证明「连不上会 reject 且文本可读」。
      Check(!parsed.get_string("fetchError").empty(),
            "连不上的 fetch 会 reject（文本：" + parsed.get_string("fetchError").substr(0, 60) + "）");
    }
    uninstall("probe-node");
  }

  // ------------------------------------------------------- 9. 插件 fetch 端到端
  std::printf("\n[9] 插件 fetch（内核 plugin/http 端点 + 假 HTTP 服务）\n");
  {
    Check(install("probe-fetch", kFetchPlugin), "插件载入成功（fetch 场景工具已注册）");
    const std::string base =
        "http://127.0.0.1:" + std::to_string(static_cast<unsigned>(fetch_server.port()));
    const std::string sid =
        run_scenario("probe_fetch", "{\"base\":\"" + base + "\"}", "跑一遍 fetch 自检");
    const std::string text = tool_text(sid);
    Json parsed;
    const bool parsed_ok = Json::Parse(text, &parsed).ok();
    if (!parsed_ok || parsed.find("results") == nullptr) {
      std::printf("    fetch 自检没跑完：%s\n", text.c_str());
    }
    Check(parsed_ok, "自检结果是 JSON");
    Check(tool_is_error(sid) == false, "fetch 自检工具 isError=false");
    Check(parsed.get_string("failed").empty(),
          "插件里没有场景中途失败（failed=" + parsed.get_string("failed").substr(0, 120) + "）");
    const Json* results = parsed.find("results");
    const Json* one = results == nullptr ? nullptr : results->find("json");
    if (one != nullptr && one->is_object()) {
      // ---- 1/2. GET JSON + res.json() ----
      Check(one->get_int64("status", 0) == 200, "GET /json 的 status=200");
      Check(one->get_bool("ok", false), "200 时 res.ok=true");
      Check(one->get_string("text") == "{\"hello\":\"world\",\"n\":42}",
            "res.text() 拿到原始 JSON 文本");
      Check(one->get_string("contentType").find("application/json") != std::string::npos,
            "res.headers.get('content-type') 命中（实测「" + one->get_string("contentType") + "」）");
      Check(one->get_bool("hasServer", false), "res.headers.has('x-probe-server')=true");
      Check(one->get_string("url") == base + "/json", "res.url 是请求的 URL");
      Check(one->get_string("statusText") == "OK", "statusText=OK");
      const Json* parsed_json = results == nullptr ? nullptr : results->find("jsonParsed");
      if (parsed_json != nullptr && parsed_json->is_object()) {
        Check(parsed_json->get_string("hello") == "world", "await res.json() 解出 hello=world");
        Check(parsed_json->get_int64("n", 0) == 42, "await res.json() 解出 n=42（数字类型）");
      } else {
        Check(false, "jsonParsed 场景没有结果");
      }
    } else {
      Check(false, "json 场景没有结果");
    }
    // ---- 3. res.json() 解析失败 ----
    const Json* broken = results == nullptr ? nullptr : results->find("jsonBroken");
    if (broken != nullptr && broken->is_object()) {
      Check(broken->get_bool("rejected", false), "非 JSON 响应上 res.json() 会 reject");
      Check(broken->get_string("text") == "not json at all", "同一响应仍能 res.text()");
    } else {
      Check(false, "jsonBroken 场景没有结果");
    }
    // ---- 4. POST + body + 自定义头 ----
    const Json* post = results == nullptr ? nullptr : results->find("post");
    const Json* echo = post == nullptr ? nullptr : post->find("echo");
    if (echo != nullptr && echo->is_object()) {
      Check(echo->get_string("method") == "POST", "服务端收到的是 POST");
      Check(echo->get_string("body") == "{\"hi\":\"there\",\"n\":7}",
            "服务端收到的 body 原样（实测「" + echo->get_string("body") + "」）");
      Check(echo->get_string("probeHeader") == "fetch-probe",
            "自定义头 X-Probe 送达（实测「" + echo->get_string("probeHeader") + "」）");
      Check(echo->get_string("contentType").find("application/json") != std::string::npos,
            "Content-Type 送达");
    } else {
      Check(false, "post 场景没有回显");
    }
    // ---- 5. 404 不 reject ----
    const Json* not_found = results == nullptr ? nullptr : results->find("notFound");
    if (not_found != nullptr && not_found->is_object()) {
      Check(not_found->get_int64("status", 0) == 404, "404 的 status=404");
      Check(not_found->get_bool("ok", true) == false, "404 时 res.ok=false");
      Check(not_found->get_string("text") == "nope", "404 仍能读 body（served: nope）");
    } else {
      Check(false, "notFound 场景没有结果（404 被 reject 了？）");
    }
    // ---- 6. chunked ----
    const Json* chunked = results == nullptr ? nullptr : results->find("chunked");
    if (chunked != nullptr && chunked->is_object()) {
      Check(chunked->get_string("text") == "chunk one|chunk two",
            "chunked 两块拼成完整正文（实测「" + chunked->get_string("text") + "」）");
      Check(chunked->get_string("te").find("chunked") != std::string::npos,
            "Transfer-Encoding 头可见");
    } else {
      Check(false, "chunked 场景没有结果");
    }
    // ---- 7. 截断 ----
    const Json* big = results == nullptr ? nullptr : results->find("big");
    if (big != nullptr && big->is_object()) {
      Check(big->get_bool("truncated", false), "超上限的响应置 truncated=true");
      Check(big->get_int64("length", 0) == 4000,
            "正文字节数被裁到 maxResponseBytes=4000（实测 " +
                std::to_string(big->get_int64("length", 0)) + "）");
      Check(big->get_string("head") == "AAA", "截断只砍尾部，头部内容保留");
    } else {
      Check(false, "big 场景没有结果");
    }
    const Json* big_chunked = results == nullptr ? nullptr : results->find("bigChunked");
    if (big_chunked != nullptr && big_chunked->is_object()) {
      Check(big_chunked->get_int64("status", 0) == 200, "超限 chunk 的 status 仍是 200");
      Check(big_chunked->get_bool("truncated", false), "单个 chunk 超上限也算截断");
      Check(big_chunked->get_int64("length", 0) == 4000, "超限 chunk 被裁到 4000 字节");
    } else {
      Check(false, "bigChunked 场景没有结果");
    }
    // ---- 8. 超时 ----
    const Json* timeout = results == nullptr ? nullptr : results->find("timeout");
    if (timeout != nullptr && timeout->is_object()) {
      Check(!timeout->get_string("message").empty(), "超时 reject 且文本可读");
      Check(timeout->get_string("message").find("秒") != std::string::npos,
            "超时文本说明了秒数（实测「" + timeout->get_string("message") + "」）");
      const std::int64_t elapsed = timeout->get_int64("elapsed", 0);
      Check(elapsed >= 900 && elapsed < 4000,
            "超时在 timeoutMs=1000 附近生效（实测 " + std::to_string(elapsed) + " ms）");
    } else {
      Check(false, "timeout 场景没有结果（没超时？）");
    }
    // ---- 9. file:// 被拒 ----
    const Json* file_scheme = results == nullptr ? nullptr : results->find("fileScheme");
    if (file_scheme != nullptr && file_scheme->is_object()) {
      const std::string message = file_scheme->get_string("message");
      Check(message.find("http") != std::string::npos && message.find("file") != std::string::npos,
            "file:// 被拒且错误文本点名协议（实测「" + message + "」）");
    } else {
      Check(false, "fileScheme 场景没有结果");
    }
    // ---- 10. https 握手失败（打到明文端口）----
    const Json* tls = results == nullptr ? nullptr : results->find("tls");
    if (tls != nullptr && tls->is_object()) {
      const std::string message = tls->get_string("message");
      Check(!message.empty(), "https 失败会 reject");
      Check(message.find("https") != std::string::npos,
            "错误文本点名 https（实测「" + message.substr(0, 140) + "」）");
      Check(message.find("握手") != std::string::npos || message.find("TLS") != std::string::npos,
            "错误文本带 TLS 层的具体原因（实测「" + message.substr(0, 160) + "」）");
    } else {
      Check(false, "tls 场景没有结果");
    }
    // ---- 10b. 重定向 ----
    const Json* redirect = results == nullptr ? nullptr : results->find("redirect");
    if (redirect != nullptr && redirect->is_object()) {
      Check(redirect->get_int64("status", 0) == 200, "跟到 302 后面的 200");
      Check(redirect->get_bool("redirected", false), "res.redirected=true");
      Check(redirect->get_string("url").find("/json") != std::string::npos,
            "res.url 是最终 URL（实测「" + redirect->get_string("url") + "」）");
      Check(redirect->get_string("hello") == "world", "重定向后的正文能解析");
    } else {
      Check(false, "redirect 场景没有结果");
    }
    // ---- 11. 连不上 ----
    const Json* refused = results == nullptr ? nullptr : results->find("refused");
    if (refused != nullptr && refused->is_object()) {
      Check(refused->get_string("message").find("127.0.0.1") != std::string::npos,
            "连不上的错误里带上目标主机（实测「" +
                refused->get_string("message").substr(0, 90) + "」）");
    } else {
      Check(false, "refused 场景没有结果");
    }
    // ---- 12. arrayBuffer 形状 ----
    const Json* ab = results == nullptr ? nullptr : results->find("arrayBuffer");
    if (ab != nullptr && ab->is_object()) {
      Check(ab->get_int64("length", 0) == 10, "arrayBuffer 的字节数等于正文长度（10）");
      std::printf("    arrayBuffer 类型: %s\n", ab->get_string("name").c_str());
    } else {
      Check(false, "arrayBuffer 场景没有结果");
    }
    uninstall("probe-fetch");
  }

  // --------------------------------------------------- 10. ES module import
  //
  // 本轮新增能力：插件不再是"单文件"，可以 import 裸模块名（node:fs / node:path /
  // node:os / node:crypto）和同目录的兄弟文件（./helper.js），还能循环 import。
  // 安装走 local: 目录（真装一遍，顺带验证兄弟文件确实被带进插件目录），
  // 然后 plugin/load，再调插件自己注册的端点取事实，逐条断言。
  std::printf("\n[10] ES module import（裸模块名 + default/named + 兄弟文件 + 循环 import）\n");
  {
    const std::string src_root = home + "/esm-src";
    {
      std::error_code ec2;
      fs::remove_all(src_root, ec2);
      fs::create_directories(src_root, ec2);
      WriteFile(src_root + "/package.json",
                R"({"name":"probe-esm","version":"1.0.0","type":"module","main":"index.js"})");
      WriteFile(src_root + "/index.js", std::string(kEsmPluginIndex));
      WriteFile(src_root + "/helper.js", std::string(kEsmHelper));
      WriteFile(src_root + "/loop-a.js", std::string(kEsmLoopA));
      WriteFile(src_root + "/loop-b.js", std::string(kEsmLoopB));
    }
    // 0) 编译阶段能解析 import 的门槛验证（见 host.cc 顶部说明）：Compile 用
    //    临时 context，没有 shim，但 COMPILE_ONLY 之前的 js_resolve_module 仍会
    //    调 loader。裸模块名走"占位 C 模块"；相对路径只有兄弟文件真的在插件目录
    //    时才读得到，所以这一步放到安装之后做（见 1b）。
    //
    // 1) 安装 local: 目录 -> 兄弟文件与 entry 一起落到 <plugins>/<id>/，
    //    安装链路会立刻 Compile + Load（Compile 阶段就要解析 import）。
    const Json inst = value_of(
        rpc("plugin/install", "{\"spec\":\"local:" + src_root + "\"}"));
    Check(inst.get_bool("compiled", false),
          "安装链路里的 Compile 通过（COMPILE_ONLY 阶段能解析 import 依赖）");
    Check(inst.get_bool("loaded", false), "local: 安装并热载入成功（apply 真的跑了）");
    if (!inst.get_bool("compiled", true)) {
      std::printf("    compileError: %s\n", inst.get_string("compileError").c_str());
    }
    if (!inst.get_bool("loaded", true)) {
      std::printf("    loadError: %s\n", inst.get_string("loadError").c_str());
    }
    // 1b) 再显式 force 编一次（此时插件目录里已有兄弟文件）：证明编译 context
    //     也能解析相对 import —— 它没有 shim，但兄弟文件读源码后独立编译，够了。
    {
      std::lock_guard<std::mutex> lock(engine.plugin_mutex());
      dsh::pluginhost::PluginHost* host = engine.plugin_host();
      if (host != nullptr) {
        dsh::pluginhost::Manifest manifest;
        manifest.id = "probe-esm";
        manifest.name = "probe-esm";
        manifest.version = "1.0.0";
        manifest.entry = "index.js";
        manifest.source = "local";
        const Status compiled = host->Compile(manifest, std::string(kEsmPluginIndex), true);
        Check(compiled.ok(), "插件目录里已装兄弟文件时 force Compile 通过");
        if (!compiled.ok()) std::printf("    Compile 失败: %s\n", compiled.message().c_str());
      }
    }
    // force Compile 会重写字节码与 manifest；重新载入让模块与新字节码一致。
    // 注意：这一步必须在**锁外**做——plugin/load 的 handler 自己会取同一把
    // plugin_mutex，锁内调用就是自锁（本轮踩到过一次）。
    (void)value_of(rpc("plugin/load", "{\"id\":\"probe-esm\"}"));
    const std::string plugin_dir = inst.get_string("dir");
    std::printf("    安装目录: %s\n", plugin_dir.c_str());
    Check(!plugin_dir.empty(), "安装返回了插件目录");
    // 兄弟文件是否跟着装进来了（这是"能 import ./helper.js"的前提）。
    Check(!plugin_dir.empty() && fs::exists(fs::path(plugin_dir) / "helper.js", ec),
          "helper.js 被装进插件目录（兄弟文件保留）");
    Check(!plugin_dir.empty() && fs::exists(fs::path(plugin_dir) / "loop-b.js", ec),
          "loop-b.js 被装进插件目录");

    // 3) 调插件端点，把 import 来的东西逐条验一遍
    Json self;
    {
      std::lock_guard<std::mutex> lock(engine.plugin_mutex());
      dsh::pluginhost::PluginHost* host = engine.plugin_host();
      if (host != nullptr) {
        std::string result;
        const Status inv = host->InvokeEndpoint("probe/esm-selfcheck", "{}", &result);
        if (inv.ok()) (void)Json::Parse(result, &self);
        else std::printf("    端点调用失败: %s\n", inv.message().c_str());
      }
    }
    if (self.is_object()) {
      // (d) default import 的 node:path / node:os 能用
      Check(self.get_string("joined") == "a/b",
            "default import 的 path.join('a','b') = a/b（实测「" +
                self.get_string("joined") + "」）");
      Check(!self.get_string("homedir").empty(),
            "default import 的 os.homedir() 有值（" + self.get_string("homedir") + "）");
      // (c) named import 的 fs 能用
      Check(self.get_string("writeRead") == "esm writes",
            "named import 的 fs.writeFileSync/readFileSync 往返（实测「" +
                self.get_string("writeRead") + "」）");
      Check(self.get_bool("exists", false), "named import 的 fs.existsSync 命中");
      Check(self.get_bool("promisesIsObject", false),
            "named+别名 import 的 { promises as fs } 是对象（fs.writeFile 存在）");
      Check(self.get_int64("b64Len", 0) == 12,
            "default import 的 crypto.randomBytes(8).toString('base64') 是 12 字符（实测 " +
                std::to_string(self.get_int64("b64Len", 0)) + "）");
      // (e) 兄弟文件：具名导出拿到正确值
      Check(self.get_string("helper") == "helper-ok",
            "兄弟文件 ./helper.js 的具名导出 helper() 调用成功");
      Check(self.get_int64("helperValue", 0) == 42,
            "兄弟文件具名导出的常量 HELPER_VALUE = 42");
      // (e) 同一模块只求值一次：entry 与下面的循环文件都 import 了 helper，
      //     自增计数必须仍是 1。
      Check(self.get_int64("helperEvals", 0) == 1,
            "helper.js 只求值一次（同一 context 同路径复用模块定义，实测 " +
                std::to_string(self.get_int64("helperEvals", 0)) + " 次）");
      // (f) 循环 import 能载入且不崩
      Check(self.get_string("loopA").find("A->") == 0,
            "循环 import 的 loop-a.js 能拿到导出（" + self.get_string("loopA") + "）");
      Check(!self.get_string("loopB").empty(),
            "循环 import 的 loop-b.js 能拿到导出（" + self.get_string("loopB") + "）");
    } else {
      Check(false, "ESM 自检端点没有返回对象");
    }

    // 3b) 兄弟文件改了 -> 重新载入必须读到新内容（换 context 后 loader 重读源码，
    //     不会因为"字节码没变"就沿用旧兄弟文件）。
    {
      const std::string target = plugin_dir + "/helper.js";
      std::string body = ReadFile(target);
      // 只改常量值：模块名与 import 清单都不变，所以不会触发重编，正好验证
      // "载入期重读兄弟文件"这条路径。
      const std::size_t at = body.find("42");
      if (at != std::string::npos) body.replace(at, 2, "77");
      WriteFile(target, body);
      (void)value_of(rpc("plugin/load", "{\"id\":\"probe-esm\"}"));
      Json again;
      {
        std::lock_guard<std::mutex> lock(engine.plugin_mutex());
        dsh::pluginhost::PluginHost* host = engine.plugin_host();
        if (host != nullptr) {
          std::string result;
          if (host->InvokeEndpoint("probe/esm-selfcheck", "{}", &result).ok()) {
            (void)Json::Parse(result, &again);
          }
        }
      }
      Check(again.get_int64("helperValue", 0) == 77,
            "改了 helper.js 后重新载入读到新值 77（实测 " +
                std::to_string(again.get_int64("helperValue", 0)) + "）");
      Check(again.get_int64("helperEvals", 0) == 1,
            "重载后 helper.js 仍只求值一次（新 context 里也是 1 次）");
    }

    // 3c) 逃出插件目录的相对 import：必须给出可读错误，而不是默默失败。
    {
      std::lock_guard<std::mutex> lock(engine.plugin_mutex());
      dsh::pluginhost::PluginHost* host = engine.plugin_host();
      if (host != nullptr) {
        dsh::pluginhost::Manifest manifest;
        manifest.id = "probe-esm-escape";
        manifest.name = "probe-esm-escape";
        manifest.version = "1.0.0";
        manifest.entry = "index.js";
        manifest.source = "local";
        const dsh::Status compiled = host->Compile(
            manifest, "import x from '../../../etc/passwd'\nexport const inject = []\n",
            true);
        std::printf("    越界相对 import 的 Compile: %s\n",
                    compiled.ok() ? "ok" : compiled.message().c_str());
        Check(!compiled.ok(), "越界相对 import 在编译期就被拒绝");
        Check(compiled.message().find("越出插件目录") != std::string::npos,
              "错误文本说明越出插件目录（实测「" +
                  compiled.message().substr(0, 120) + "」）");
      }
    }

    // 3d) zip: 形态同样保留兄弟文件（远程 npm/github 走的是同一条
    //     "解包整棵树 -> rename(package_root, <plugins>/<id>)" 路径）。
    //     真机上先放 /data/local/tmp/esm-sibling.zip 才跑这一段。
    {
      const std::string zip_path = "/data/local/tmp/esm-sibling.zip";
      std::error_code zip_ec;
      if (!fs::is_regular_file(zip_path, zip_ec)) {
        std::printf("    跳过：%s 不存在\n", zip_path.c_str());
      } else {
        const Json zinst = value_of(rpc("plugin/install", "{\"spec\":\"zip:" + zip_path + "\"}"));
        Check(zinst.get_bool("compiled", false), "zip: 安装的插件编译通过");
        Check(zinst.get_bool("loaded", false), "zip: 安装的插件载入通过");
        const std::string zdir = zinst.get_string("dir");
        Check(!zdir.empty() && fs::is_regular_file(zdir + "/helper.js", zip_ec),
              "zip: 解包时兄弟文件 helper.js 也被保留");
        std::printf("    zip: 装到 %s（helper.js: %s）\n", zdir.c_str(),
                    fs::is_regular_file(zdir + "/helper.js", zip_ec) ? "有" : "无");
        (void)value_of(rpc("plugin/unload", "{\"id\":\"probe-esm\"}"));
        (void)value_of(rpc("plugin/uninstall", "{\"id\":\"probe-esm\"}"));
      }
    }

    // 4) 不存在的模块：错误文本可读、点名不支持、列支持清单
    {
      std::lock_guard<std::mutex> lock(engine.plugin_mutex());
      dsh::pluginhost::PluginHost* host = engine.plugin_host();
      if (host != nullptr) {
        dsh::pluginhost::Manifest manifest;
        manifest.id = "probe-esm-missing";
        manifest.name = "probe-esm-missing";
        manifest.version = "1.0.0";
        manifest.entry = "index.js";
        manifest.source = "local";
        const Status compiled =
            host->Compile(manifest, std::string(kEsmMissingModule), true);
        // 编译期只解析依赖、不检查导出名，占位模块会放行——真正的失败点在载入
        // （__dshRequire 查不到 'whatever'）。所以这里先断言"编译过得去"，再断言
        // "载入必须失败且错误可读"，两条一起才说明管线是通的。
        std::printf("    不存在模块的 Compile: %s（编译期只解析依赖，不检查导出名）\n",
                    compiled.ok() ? "ok" : compiled.message().c_str());
        Check(compiled.ok(), "编译期不因模块名不存在而失败（只解析依赖，不 link/求值）");
        const dsh::pluginhost::LoadResult lr = host->Load("probe-esm-missing");
        std::printf("    不存在模块的 Load: %s\n",
                    lr.ok ? "ok(不该成功)" : lr.error.c_str());
        Check(!lr.ok, "import 不存在的模块载入失败（不是静默成功）");
        Check(lr.error.find("whatever") != std::string::npos,
              "错误文本点名了不支持的模块 whatever");
        Check(lr.error.find("node:fs") != std::string::npos ||
                  lr.error.find("node:buffer") != std::string::npos,
              "错误文本列出支持清单（node:fs / node:buffer …）");
        (void)host->Unload("probe-esm-missing");
      }
    }
  }

  // ---------------------------------------- 10b. 真实原版插件 dsh-image-gen
  //
  // 上面 10 段的插件是本轮自己写的用例；这一段换成用户的**真实**插件
  // （G:\deepseek harness\dsh-image-gen，真机放在 /data/local/tmp/dsh-image-gen）：
  //   import { promises as fs } from 'node:fs'
  //   import path from 'node:path'
  //   import os from 'node:os'
  //   import crypto from 'node:crypto'
  //   import { defineTool } from './tool-def.js'   <- 兄弟文件（相对路径）
  // 装进来 -> 编译 -> 载入 -> ctx.tools.register，全部必须真的发生。
  // 目录不存在时这一整段跳过（探针在别的机器上不该因为它而失败）。
  std::printf("\n[10b] 真实原版插件 dsh-image-gen（本地目录安装）\n");
  {
    const std::string real_src = "/data/local/tmp/dsh-image-gen";
    std::error_code real_ec;
    if (!fs::is_regular_file(real_src + "/package.json", real_ec)) {
      std::printf("    跳过：%s 不存在（真机上先 adb push 这个插件目录）\n", real_src.c_str());
    } else {
      const Json inst = value_of(
          rpc("plugin/install", "{\"spec\":\"local:" + real_src + "\"}"));
      Check(inst.get_bool("compiled", false),
            "dsh-image-gen 编译通过（4 个裸 import + 1 个相对路径兄弟文件）");
      Check(inst.get_bool("loaded", false), "dsh-image-gen 载入通过（apply 真的跑了）");
      if (!inst.get_bool("compiled", true)) {
        std::printf("    compileError: %s\n", inst.get_string("compileError").c_str());
      }
      if (!inst.get_bool("loaded", true)) {
        std::printf("    loadError: %s\n", inst.get_string("loadError").c_str());
      }
      // 兄弟文件确实跟着装进来（这是 ./tool-def.js 能解析的前提）。
      const std::string real_dir = inst.get_string("dir");
      Check(!real_dir.empty() && fs::is_regular_file(real_dir + "/tool-def.js", real_ec),
            "tool-def.js 被装进插件目录");
      // apply 里唯一动作是 ctx.tools.register(defineTool({name:'generate_image',...}))：
      // 注册表里出现这个名字，就是「import + apply」全链路跑通的证据。
      {
        std::lock_guard<std::mutex> lock(engine.plugin_mutex());
        dsh::pluginhost::PluginHost* host = engine.plugin_host();
        if (host != nullptr) {
          Check(host->HasPluginTool("generate_image"),
                "ctx.tools.register 成功：注册表里有 generate_image");
          const std::vector<dsh::pluginhost::PluginHost::PluginToolInfo> tools =
              host->PluginTools();
          std::printf("    dsh-image-gen 注册的工具数: %zu\n", tools.size());
          for (const auto& info : tools) {
            std::printf("      - %s（parameters %zu B）\n", info.name.c_str(),
                        info.parameters_json.size());
          }
        }
      }
      (void)value_of(rpc("plugin/unload", "{\"id\":\"dsh-image-gen\"}"));
    }
  }

  // ---------------------------------------------------------------- 收尾
  uninstall("probe-shadow");
  uninstall("probe-tools");
  fetch_server.Stop();
  gateway.Stop();
  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
