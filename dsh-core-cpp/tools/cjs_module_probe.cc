// SPDX-License-Identifier: Apache-2.0
// tools/cjs_module_probe.cc —— 验证 CommonJS 兄弟文件与 CommonJS npm 包能跑起来。
//
// 背景（两条实测报错，同一个根因：宿主把 CommonJS 文件按 ES 模块跑了）：
//   import { createBridge } from '../lib/bridge-server.cjs'
//     -> Could not find export 'createBridge'
//   is-number（npm 装上的，纯 CJS）
//     -> module threw: ReferenceError: 'module' is not defined
//
// 本探针用**自造的**插件逐个钉住行为（走完整 session/prompt -> tool/result 链路）：
//   [a] 插件 install + compile + load 全通过（编译期不因 CJS 兄弟文件报错）
//   [b] 具名导入 import { add } from './lib/math.cjs' 拿到函数，add(2,3)==5
//   [c] 默认导入 import answer from './lib/default.cjs' 拿到整体（数字 42）
//   [d] 同一个 .cjs 被两处 import 只求值一次（CJS 缓存语义）
//   [e] CJS 内部能 require('node:os') 拿到宿主 home
//   [f] 纯 ESM 兄弟文件行为不变
//   [g] .mjs 扩展名仍走 ESM
//   [h] 语法坏的 .cjs 给出可读错误、不崩宿主
//   [i] 链式 CJS 依赖：a.cjs require('./b.cjs')
//
// 辅助类（FakeModelGateway 等）复用 tools/plugin_tools_probe.cc 的实现。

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


// ---- CommonJS 探针用的自造插件 ----

namespace {

void WritePluginFile(const std::string& path, const std::string& text) {
  std::error_code ec;
  fs::create_directories(fs::path(path).parent_path(), ec);
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  out.write(text.data(), static_cast<std::streamsize>(text.size()));
}

/// 自造插件：ESM 入口 + 各形态的 CommonJS 兄弟文件。
void CreateCjsPlugin(const std::string& root) {
  const std::string dir = root + "/plugins/probe-cjs";
  WritePluginFile(dir + "/package.json",
                  "{\"name\":\"probe-cjs\",\"version\":\"0.0.0\",\"type\":\"module\",\"main\":\"index.js\"}");
  WritePluginFile(dir + "/index.js",
    "import { add } from './lib/math.cjs'\n"
    "import answer from './lib/default.cjs'\n"
    "import { twice, bumpCount } from './lib/counter.cjs'\n"
    "import { esmValue } from './lib/plain.js'\n"
    "import { mjsValue } from './lib/only.mjs'\n"
    "import { chainValue } from './lib/chain-a.cjs'\n"
    "import { homedirValue } from './lib/uses-os.cjs'\n"
    "export function apply(ctx) {\n"
    "  ctx.tools.register({\n"
    "    name: 'cjs_probe',\n"
    "    description: 'CommonJS 兄弟文件自检',\n"
    "    parameters: { type: 'object', properties: {}, required: [] },\n"
    "    execute: function () {\n"
    "      return Promise.resolve(JSON.stringify({\n"
    "        add: add(2, 3),\n"
    "        answer: answer,\n"
    "        count: bumpCount() + bumpCount(),\n"
    "        twice: twice(5),\n"
    "        esm: esmValue(),\n"
    "        mjs: mjsValue(),\n"
    "        chain: chainValue(),\n"
    "        homedir: homedirValue(),\n"
    "      }))\n"
    "    },\n"
    "  })\n"
    "}\n");
  WritePluginFile(dir + "/lib/math.cjs",
                  "module.exports = { add: function (a, b) { return a + b } }\n");
  WritePluginFile(dir + "/lib/default.cjs", "module.exports = 42\n");
  WritePluginFile(dir + "/lib/counter.cjs",
                  "var n = 0\n"
                  "module.exports = {\n"
                  "  twice: function (x) { return x * 2 },\n"
                  "  bumpCount: function () { n += 1; return n },\n"
                  "}\n");
  WritePluginFile(dir + "/lib/plain.js",
                  "export function esmValue() { return 'esm-ok' }\n");
  WritePluginFile(dir + "/lib/only.mjs",
                  "export function mjsValue() { return 'mjs-ok' }\n");
  WritePluginFile(dir + "/lib/chain-a.cjs",
                  "var b = require('./chain-b.cjs')\n"
                  "module.exports = { chainValue: function () { return b.chainB() } }\n");
  WritePluginFile(dir + "/lib/chain-b.cjs",
                  "module.exports = { chainB: function () { return 'chain-ok' } }\n");
  WritePluginFile(dir + "/lib/uses-os.cjs",
                  "var os = require('node:os')\n"
                  "module.exports = { homedirValue: function () { return os.homedir() } }\n");
}

/// 语法坏掉的 .cjs（用例 [h]）。
void CreateBrokenCjsPlugin(const std::string& root) {
  const std::string dir = root + "/plugins/probe-cjs-bad";
  WritePluginFile(dir + "/package.json",
                  "{\"name\":\"probe-cjs-bad\",\"version\":\"0.0.0\",\"type\":\"module\",\"main\":\"index.js\"}");
  WritePluginFile(dir + "/index.js",
                  "import { boom } from './lib/broken.cjs'\n"
                  "export function apply(ctx) { void boom }\n");
  WritePluginFile(dir + "/lib/broken.cjs", "module.exports = { boom: 1\n");
}

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  FakeModelGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假模型网关 127.0.0.1:%u\n", static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/cjs_module_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);
  CreateCjsPlugin(home);
  CreateBrokenCjsPlugin(home);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-cjs";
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
    (void)engine.HandleHttp("GET", "/?token=probe-token-cjs", "", "", &resp);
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
  auto create_session = [&]() -> std::string {
    return value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
  };
  auto prompt = [&](const std::string& sid, const char* text) {
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string(text));
    JsonArray content;
    content.push_back(std::move(block));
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
  auto run_scenario = [&](const std::string& tool_name, const std::string& tool_args,
                          const char* user_text) -> std::string {
    gateway.Reset(tool_name, tool_args);
    const std::string sid = create_session();
    prompt(sid, user_text);
    WaitFor([&] { return gateway.requests() >= 2; }, 30000);
    WaitFor([&] { return event_count(sid, "tool/result") >= 1; }, 30000);
    std::this_thread::sleep_for(std::chrono::milliseconds(200));
    return sid;
  };

  // ---- [a] install + compile + load ----
  std::printf("\n[a] 安装 ESM 入口 + 多个 CommonJS 兄弟文件的插件\n");
  {
    const Json install_resp = rpc("plugin/install",
        "{\"spec\":\"local:" + home + "/plugins/probe-cjs\"}");
    const Json installed = value_of(install_resp);
    const std::string compile_err = installed.get_string("compileError");
    Check(compile_err.empty(), "[a] 编译通过（编译期不因 CommonJS 兄弟文件报错）" +
          (compile_err.empty() ? std::string() : std::string("，实际: ") + compile_err));
    const Json load_resp = rpc("plugin/load", "{\"id\":\"probe-cjs\"}");
    const Json loaded = value_of(load_resp);
    // plugin/load 的返回是 {id, ok, error}（不是 loadError）。
    const std::string load_err = loaded.get_string("error");
    Check(load_err.empty(), "[a] 载入通过（CommonJS 兄弟文件实例化成功）" +
          (load_err.empty() ? std::string() : std::string("，实际: ") + load_err));
    std::printf("  compileError='%s' loadError='%s'\n", compile_err.c_str(), load_err.c_str());
  }

  // ---- [b]-[g][i] 跑一次工具调用，读自检 JSON ----
  std::printf("\n[b-g,i] session/prompt -> tool/result 调 cjs_probe\n");
  {
    const std::string sid = run_scenario("cjs_probe", "{}", "跑一下自检");
    const std::string text = tool_text(sid);
    std::printf("  工具文本: %s\n", text.c_str());
    Json self;
    const bool ok = Json::Parse(text, &self).ok();
    Check(ok, "[a] 工具真的执行了并返回 JSON");
    if (ok) {
      Check(self.get_int64("add", 0) == 5,
            "[b] 具名导入 add(2,3)==5（实测 " + std::to_string(self.get_int64("add", -1)) + "）");
      Check(self.get_int64("answer", 0) == 42,
            "[c] 默认导入拿到整体 42（实测 " + std::to_string(self.get_int64("answer", -1)) + "）");
      // 两次 bumpCount() 分别返回 1 与 2，相加 = 3。
      // 若模块被求值两次，计数器会被重置，两次相加会 < 3（实测会是 1+1=2）。
      Check(self.get_int64("count", 0) == 3,
            "[d] 两次 bumpCount 相加为 3 => 模块只求值一次、计数器未被重置（实测 " +
                std::to_string(self.get_int64("count", -1)) + "）");
      Check(self.get_int64("twice", 0) == 10, "[b] twice(5)==10");
      Check(self.get_string("esm") == "esm-ok", "[f] 纯 ESM 兄弟文件仍可用");
      Check(self.get_string("mjs") == "mjs-ok", "[g] .mjs 仍走 ESM");
      Check(self.get_string("chain") == "chain-ok", "[i] 链式 CJS require 走通");
      const std::string hv = self.get_string("homedir");
      Check(hv.rfind(home, 0) == 0,
            "[e] CJS 里 require('node:os').homedir()（实测 " + hv + "）");
    }
  }

  // ---- [h] 语法坏的 .cjs ----
  std::printf("\n[h] 语法坏的 CommonJS 兄弟文件\n");
  {
    (void)rpc("plugin/install", "{\"spec\":\"local:" + home + "/plugins/probe-cjs-bad\"}");
    const Json bad = value_of(rpc("plugin/load", "{\"id\":\"probe-cjs-bad\"}"));
    const std::string err = bad.get_string("error");
    std::printf("  load error 原文: %s\n", err.c_str());
    Check(!err.empty(), "[h] 语法坏的 .cjs 载入失败且给出原因（不是静默成功）");
    Check(err.find("broken") != std::string::npos || err.find("CommonJS") != std::string::npos ||
          err.find("cjs") != std::string::npos,
          "[h] 错误文本点到了那个文件");
  }

  gateway.Stop();
  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
