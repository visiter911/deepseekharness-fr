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
#include <map>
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
/// 非断言类实测偏差计数（只打印、不计入退出码）。
int g_warnings = 0;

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
    two_calls_.clear();
    bodies_.clear();
    requests_ = 0;
  }

  /// 「一个 step 里发两条 tool_call」的场景（取消后孤儿结果用）。
  ///
  /// 与 Reset 的区别只有响应体：**本场景的第 1 个请求**回 2 条 tool_calls
  /// （tool_calls[].index 依次 0 / 1，id 固定 call_probe_1 / call_probe_2），
  /// 之后回正文收尾。为什么 index 必须不同：内核 openai.cc:1147-1165 按
  /// `index` 累积分片，两条都写 0 会被并成一条调用。
  void ResetTwoToolCalls(std::string name1, std::string args1,
                         std::string name2, std::string args2) {
    std::lock_guard<std::mutex> lock(mu_);
    tool_name_.clear();
    tool_args_.clear();
    two_calls_.clear();
    two_calls_.emplace_back(std::move(name1), std::move(args1));
    two_calls_.emplace_back(std::move(name2), std::move(args2));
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
    std::vector<std::pair<std::string, std::string>> two_calls;
    {
      std::lock_guard<std::mutex> lock(mu_);
      bodies_.push_back(body);
      tool_name = tool_name_;
      tool_args = tool_args_;
      two_calls = two_calls_;
    }
    std::string sse;
    // 本场景的第 1 个请求（Reset 把 requests_ 归零，所以 index 即场景内序号）。
    if (index == 1 && two_calls.size() == 2) {
      // 一个 step 两条 tool_call：两条各一个 delta 帧，index 0 / 1。
      for (std::size_t i = 0; i < two_calls.size(); ++i) {
        const std::string args_json =
            two_calls[i].second.empty() ? std::string("{}") : two_calls[i].second;
        std::string delta =
            "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":" +
            std::to_string(i) + ",\"id\":\"call_probe_" + std::to_string(i + 1) +
            "\",\"type\":\"function\",\"function\":{\"name\":\"" +
            two_calls[i].first + "\",\"arguments\":";
        delta += Json(args_json).dump();
        delta += "}}]},\"finish_reason\":null}]}";
        sse += "data: " + delta + "\n\n";
      }
      sse += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n";
    } else if (index == 1 && !tool_name.empty()) {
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
  /// 非空时第 1 个请求回两条 tool_call（取消孤儿结果的场景）。
  std::vector<std::pair<std::string, std::string>> two_calls_;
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
  (void)argc; (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  FakeModelGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假网关 127.0.0.1:%u\n", static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/history_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-history";
  cfg.default_workspace_root = home + "/workspace";
  cfg.llm_base_url = "http://127.0.0.1:" + std::to_string(gateway.port());
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";

  dsh::Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) { std::printf("engine.Start 失败: %s\n", started.message().c_str()); return 1; }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-history", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) { const std::size_t end = resp.find("\r\n", at); cookie = resp.substr(at, end - at); }
  }
  Check(!cookie.empty(), "凭据交换拿到 cookie");
  if (cookie.empty()) return 1;

  auto rpc = [&](const std::string& method, const std::string& args) -> Json {
    std::string response;
    const Status st = engine.HandleHttp("POST", "/api/" + method, cookie,
        "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" + method +
            "\",\"payload\":{\"args\":" + args + "}}", &response);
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
  auto prompt = [&](const std::string& sid, const char* text) {
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string(text));
    JsonArray content; content.push_back(std::move(block));
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)}, {"content", Json(std::move(content))}});
    (void)rpc("session/prompt", args.dump());
  };
  auto wait_requests = [&](int n) {
    for (int i = 0; i < 3000; ++i) { if (gateway.requests() >= n) return true; std::this_thread::sleep_for(std::chrono::milliseconds(10)); }
    return false;
  };
  /// 从请求体里取 messages，压成「role:content 摘要」便于断言。
  auto messages_of = [&](std::size_t idx) -> std::vector<std::string> {
    std::vector<std::string> rows;
    Json parsed;
    if (!Json::Parse(gateway.body_at(idx), &parsed).ok()) return rows;
    const Json* msgs = parsed.find("messages");
    if (msgs == nullptr || !msgs->is_array()) return rows;
    for (const Json& m : msgs->array()) {
      rows.push_back(m.get_string("role") + ":" + m.get_string("content"));
    }
    return rows;
  };
  /// 从请求体里取 messages 的**原始 JSON**（工具轮次要逐字段看 tool_calls /
  /// tool_call_id，摘要串看不出来）。索引口径与 messages_of 一致。
  auto messages_json_of = [&](std::size_t idx) -> JsonArray {
    Json parsed;
    if (!Json::Parse(gateway.body_at(idx), &parsed).ok()) return JsonArray();
    const Json* msgs = parsed.find("messages");
    return (msgs == nullptr || !msgs->is_array()) ? JsonArray() : msgs->array();
  };
  /// 逐条 message 的 dump（前缀比较用**整条 JSON**，比 role:content 更严：
  /// tool_calls / tool_call_id 任何字段漂移都会被抓住）。
  auto message_dumps = [&](std::size_t idx) -> std::vector<std::string> {
    std::vector<std::string> rows;
    for (const Json& m : messages_json_of(idx)) rows.push_back(m.dump());
    return rows;
  };
  /// 严格前缀判定：a 必须是 b 的前缀且**长度更短**（严格）。
  /// @returns -1 = 通过；-2 = a 不比 b 短（不是严格前缀）；>=0 = 首个差异下标。
  auto strict_prefix_diff = [](const std::vector<std::string>& a,
                               const std::vector<std::string>& b) -> long {
    if (a.size() >= b.size()) return -2;
    for (std::size_t k = 0; k < a.size(); ++k) {
      if (a[k] != b[k]) return static_cast<long>(k);
    }
    return -1;
  };
  /// 取一个会话的**全部事件**（records -> event 数组）。
  ///
  /// 为什么直接读日志而不是读请求体：task-44 的缺陷只在**日志顺序**上暴露
  /// （user/message 早于 system/message 落盘，但请求体里两个顺序都可能碰巧正确
  /// —— 旧实现靠内存 history 的 insert(begin) 纠正）。所以必须有「按 seq 看
  /// 事件先后」的断言，否则改了也测不出来。
  auto events_of = [&](const std::string& target) -> JsonArray {
    JsonArray events;
    // 用 R"JSON(...)JSON" 包一层：载荷里全是转义引号，普通字面量写易错。
    const Json resp = rpc("session/messages",
                          std::string(R"JSON({"request":{"sessionId":")JSON") + target +
                                      R"JSON(","maxMessages":0}})JSON");
    const Json value = value_of(resp);
    const Json* records = value.find("records");
    if (records == nullptr || !records->is_array()) return events;
    for (const Json& rec : records->array()) {
      const Json* ev = rec.find("event");
      if (ev != nullptr) events.push_back(*ev);
    }
    return events;
  };

  const std::string sid = value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
  Check(!sid.empty(), "session/create");
  if (sid.empty()) return 1;

  // ---- 第 1 轮 ----
  std::printf("\n[第 1 轮] 用户: 我的名字叫小明\n");
  gateway.Reset("", "");
  prompt(sid, "我的名字叫小明");
  Check(wait_requests(1), "第 1 轮模型收到请求");
  std::this_thread::sleep_for(std::chrono::milliseconds(500));
  {
    const std::vector<std::string> m1 = messages_of(0);
    std::printf("  第1轮 messages (%zu 条):\n", m1.size());
    for (const auto& row : m1) std::printf("    %s\n", row.substr(0, 120).c_str());
    Check(!m1.empty(), "第1轮有 messages");
  }

  // ---- 第 2 轮：关键断言 - 必须带上一轮的历史 ----
  std::printf("\n[第 2 轮] 用户: 我叫什么名字？（历史正确的话模型能看到上一轮）\n");
  const int before = gateway.requests();
  prompt(sid, "我叫什么名字？");
  Check(wait_requests(before + 1), "第 2 轮模型收到请求");
  std::this_thread::sleep_for(std::chrono::milliseconds(500));
  {
    const std::vector<std::string> m2 = messages_of(static_cast<std::size_t>(before));
    std::printf("  第2轮 messages (%zu 条):\n", m2.size());
    for (const auto& row : m2) std::printf("    %s\n", row.substr(0, 120).c_str());
    bool has_first_user = false;
    for (const auto& row : m2) {
      if (row.find("user:我的名字叫小明") != std::string::npos) has_first_user = true;
    }
    Check(has_first_user, "第2轮请求里带上了第1轮的用户消息（跨轮历史）");
    bool has_second_user = false;
    for (const auto& row : m2) {
      if (row.find("user:我叫什么名字") != std::string::npos) has_second_user = true;
    }
    Check(has_second_user, "第2轮请求里有当前这条用户消息");
    Check(m2.size() >= 2, "第2轮 messages 至少 2 条（不是只剩当前一条）");
    // 第2轮里 system 的**条数**与位置。
    //
    // 断言「恒为 1 条且在第 0 位」，依据原版：
    //   * dsh-agent-loop/src/runtime-context.ts:99-114 project()：
    //       :102-104  surface 上没有 system 节点 -> append 一条（首轮）
    //       :112      latest.text === rendered  -> return []（**文本相同不写**）
    //       :106-110  文本不同（或新序列）才 replace/append
    //     也就是说同一段渲染文本在 surface 上只会有一个存活节点，后续轮次
    //     只要渲染结果不变，就不会再产生第二条 system/message。
    //   * pi-ai/dist/api/openai-completions.js:917-929：只有 i===0 的 system 是
    //     完整系统提示，i>0 的会被渲染成
    //     "Updated system prompt section ..." —— 多一条同文本 system 会让模型
    //     看到一段「系统提示被更新了」（文本却一模一样），且请求前缀随轮次漂移。
    // 曾经的实测缺陷：第 2 轮请求在位置 0 与 4 出现两条逐字节相同的 system。
    // 根因是判据只认块数组形状的 content，而跨轮历史来自日志投影（content 是
    // 字符串），于是「有效系统提示」恒为空 -> 每轮都判定「文本变了」-> 追加。
    // 修复见 agent_loop.cc 的 message_text_of + 同文本去重。
    {
      const JsonArray raw = messages_json_of(static_cast<std::size_t>(before));
      std::vector<std::size_t> sys_at;
      std::vector<std::string> sys_text;
      for (std::size_t k = 0; k < raw.size(); ++k) {
        if (raw[k].get_string("role") != "system") continue;
        sys_at.push_back(k);
        sys_text.push_back(raw[k].get_string("content"));
      }
      std::printf("  第2轮 system 条数 %zu，位置: ", sys_at.size());
      for (std::size_t k : sys_at) std::printf("%zu ", k);
      std::printf("；首尾 system 文本逐字节相同=%s\n",
                  (sys_text.size() >= 2 && sys_text.front() == sys_text.back()) ? "是" : "否");
      // ---- 断言：system 条数**恒为 1**，且位置必须是 0 ----
      Check(sys_at.size() == 1, "第2轮请求 system 消息数量恒为 1（实测 " +
                                    std::to_string(sys_at.size()) + " 条；位置 " +
                                    [&] {
                                      std::string s;
                                      for (std::size_t k : sys_at) {
                                        if (!s.empty()) s += ",";
                                        s += std::to_string(k);
                                      }
                                      return s;
                                    }() +
                                    "）");
      Check(!raw.empty() && raw[0].get_string("role") == "system",
            "第2轮请求第 0 条是 system（原版 i===0 完整系统提示口径）");
      // 位置检查：system 只能出现在最前面。一旦出现过非 system 消息，后面再出现
      // system 就违反原版渲染口径（pi-ai openai-completions.js:917-929 只把 i===0
      // 那条当完整系统提示，其余渲染成 "Updated system prompt section ..."）。
      std::size_t system_after_non_system = 0;
      bool seen_non_system = false;
      for (std::size_t k = 0; k < raw.size(); ++k) {
        const std::string role = raw[k].get_string("role");
        if (role != "system") { seen_non_system = true; continue; }
        if (seen_non_system) ++system_after_non_system;
      }
      Check(system_after_non_system == 0,
            "第2轮请求里没有 system 落在非 system 消息之后（实测 " +
                std::to_string(system_after_non_system) + " 条）");
    }
    // 前缀稳定性：缓存命中率的前提。
    // 第1轮的 messages 必须是第2轮 messages 的**严格前缀**（逐字符串相等），
    // 否则网关的前缀缓存无法复用，整段历史按全价计费。
    {
      const std::vector<std::string> m1 = messages_of(0);
      bool prefix_ok = m1.size() <= m2.size();
      if (prefix_ok) {
        for (std::size_t k = 0; k < m1.size(); ++k) {
          if (m1[k] != m2[k]) { prefix_ok = false; break; }
        }
      }
      std::printf("  前缀检查: 第1轮 %zu 条, 第2轮 %zu 条 -> %s\n",
                  m1.size(), m2.size(), prefix_ok ? "第1轮是第2轮前缀" : "前缀漂移!");
      if (!prefix_ok) {
        for (std::size_t k = 0; k < m1.size() && k < m2.size(); ++k) {
          if (m1[k] != m2[k]) {
            std::printf("    首个差异 @%zu:\n      第1轮: %s\n      第2轮: %s\n",
                        k, m1[k].substr(0, 100).c_str(), m2[k].substr(0, 100).c_str());
            break;
          }
        }
      }
      Check(prefix_ok, "第1轮消息是第2轮的严格前缀（LLM 前缀缓存可复用）");
      // 更严的一版：用整条 JSON 做**严格**前缀（长度必须更短、逐条整 JSON 相等）。
      const std::vector<std::string> d1 = message_dumps(0);
      const std::vector<std::string> d2 = message_dumps(static_cast<std::size_t>(before));
      const long ddiff = strict_prefix_diff(d1, d2);
      std::printf("  严格前缀(整条 JSON): 第1轮 %zu 条, 第2轮 %zu 条 -> %s\n", d1.size(), d2.size(),
                  ddiff == -1 ? "成立" : ddiff == -2 ? "第1轮不比第2轮短" : "首个差异");
      Check(ddiff == -1, "第1轮 messages 是第2轮的**严格**前缀（整条 JSON，长度更短）");
    }
    // ---- 断言（task-44）：第 1 轮 messages 顺序必须是 [system, user] ----
    //
    // 原版 step()：system/message 提交在前（dsh-agent-loop/lib/index.js:867）、
    // user/message 追加在后（:873-879）、然后才 buildRequest（:881）。所以第一次
    // 请求的 messages 头两条必然是 [system, user]。
    // 旧内核在 prompt 入口就写 user/message，日志里 user 在 system 之前，只能靠
    // loop 内存历史 insert(begin) 把请求顺序纠正过来 —— 请求体看着对，日志是错的。
    {
      const std::vector<std::string> m1 = messages_of(0);
      std::printf("  第1轮 messages 顺序: ");
      for (const auto& row : m1) std::printf("%s ", row.substr(0, row.find(':')).c_str());
      std::printf("\n");
      const bool order_ok = m1.size() >= 2 && m1[0].rfind("system:", 0) == 0 &&
                            m1[1].rfind("user:", 0) == 0;
      Check(order_ok, "第1轮 messages 顺序是 [system, user]（原版 lib/index.js:867 -> 873）");
    }
  }

  // ---------------------------------------------------------------- 日志顺序
  // task-44 的核心验收：**同一 step 内 system/message 的 seq < user/message 的 seq**。
  //
  // 为什么必须查日志而不是查请求体：请求体的顺序由内存 history 决定，旧实现靠
  // insert(begin) 也能凑对；只有事件 seq 能证明「日志是唯一真源」这条不变式成立。
  //
  // 原版依据：
  //   * dsh-agent-loop/lib/index.js:770 step/start
  //   * :867  for (const {message,intent} of commits) append('system/message', …)
  //   * :873-879  if (firstAttempt) append('user/message', …)
  //   * :881  buildRequest(…)
  //   顺序固定：step/start -> system/message -> user/message -> 请求。
  std::printf("\n[日志顺序] 会话事件流里 system/message 与 user/message 的 seq\n");
  {
    const JsonArray events = events_of(sid);
    std::printf("  会话事件 %zu 条\n", events.size());
    struct StepPair {
      std::int64_t turn = 0;
      std::int64_t step = 0;
      std::int64_t system_seq = -1;
      std::int64_t user_seq = -1;
    };
    std::vector<StepPair> pairs;
    std::int64_t turn = 0;
    std::int64_t step = 0;
    // 首个 step 的表面事件（用于打印对照）。
    //
    // task-77 之后 user/message 可能有两种来源：人类/目标提问，以及 loop 自有的
    // runtime-context 快照（source.kind == "runtime-context"）。后者是**注入**，
    // 不是「本轮 user」，所以在「system 先于 user」这条断言里单独标记，
    // 但不从顺序快照里删掉 —— 它在原版里确实排在 system 之后、请求之前
    // （dsh-agent-loop/src/agent.ts:459-467 提交 system，:469-483 提交
    // decision.messages，其中就有 loop 自己的 runtime-context 候选；:485 才
    // buildRequest）。
    /// 首个 step 的一条表面事件：类型 + seq + 是否 loop 自有的 runtime-context 注入。
    struct StepSurface {
      std::string type;
      std::int64_t seq = -1;
      bool injected = false;
    };
    std::vector<StepSurface> step_surface;
    // **日志里第一个 turn 的全部事件类型**（按 seq 顺序），用于断言完整前缀。
    // 注意不能用「turn 号 == 1」判断：本内核每次 RunPrompt 都新建 AgentLoop，
    // turn 号每轮都从 1 开始（跨轮不连续，已知偏差），所以只能取**日志里的第一个**
    // turn —— 用 seen_first_turn_end 截断。
    std::vector<std::string> turn1_types;
    bool seen_first_turn_end = false;
    /// 一条 user/message 是否 loop 自有的 runtime-context 快照。
    const auto is_runtime_context = [](const Json* event_data) -> bool {
      if (event_data == nullptr) return false;
      const Json* source = event_data->find("source");
      return source != nullptr && source->is_object() &&
             source->get_string("kind") == "runtime-context";
    };
    for (const Json& ev : events) {
      const std::string type = ev.get_string("type");
      const std::int64_t seq = ev.get_int64("seq", -1);
      const Json* data = ev.find("data");
      // 首个 turn 的事件类型收集：turn/end 收完即停。
      if (!seen_first_turn_end) {
        if (type != "session/title" && type != "goal/change") turn1_types.push_back(type);
        if (type == "turn/end") seen_first_turn_end = true;
      }
      if (type == "turn/start") {
        turn = (data != nullptr) ? data->get_int64("turn", 0) : 0;
        step = 0;
        continue;
      }
      if (type == "step/start") {
        step = (data != nullptr) ? data->get_int64("step", 0) : 0;
        continue;
      }
      if (type != "system/message" && type != "user/message" && type != "assistant/message") {
        continue;
      }
      // runtime-context 快照也是 user/message，但它不是「本轮用户提问」，
      // 在下面的「system 先于 user」与「每 step 恰一条 user」两条断言里排除；
      // 顺序快照仍保留它（task-77：它确实在 system 之后、请求之前提交，
      // 原版 agent.ts:469-483 与 :485 同序）。
      if (type == "user/message") {
        if (step_surface.size() < 4) {
          step_surface.push_back(StepSurface{type, seq, is_runtime_context(data)});
        }
        if (!is_runtime_context(data)) {
          StepPair* slot = nullptr;
          for (StepPair& p : pairs) {
            if (p.turn == turn && p.step == step) { slot = &p; break; }
          }
          if (slot == nullptr) {
            pairs.push_back(StepPair{turn, step, -1, -1});
            slot = &pairs.back();
          }
          if (slot->user_seq < 0) slot->user_seq = seq;
        }
        continue;
      }
      if (step_surface.size() < 4) step_surface.push_back(StepSurface{type, seq, false});
      // 同一 (turn,step) 的记录：system 取第一条（每个 step 只应有一条）。
      StepPair* slot = nullptr;
      for (StepPair& p : pairs) {
        if (p.turn == turn && p.step == step) { slot = &p; break; }
      }
      if (slot == nullptr) {
        pairs.push_back(StepPair{turn, step, -1, -1});
        slot = &pairs.back();
      }
      if (type == "system/message" && slot->system_seq < 0) slot->system_seq = seq;
    }
    std::printf("  首个 step 的前 %zu 条表面事件: ", step_surface.size());
    for (const auto& kv : step_surface) {
      std::printf("%s%s(seq=%lld) ", kv.injected ? "[injected] " : "", kv.type.c_str(),
                  static_cast<long long>(kv.seq));
    }
    std::printf("\n");
    // 快照断言：首个转向的表面事件顺序必须是 system -> user -> assistant。
    //
    // task-77 之后多了一条 loop 自有的 runtime-context user/message
    // （source.kind == "runtime-context"），它的位置固定是
    // system -> user(人类) -> user(runtime-context) -> assistant
    // （原版 agent.ts:459-467 提交 system、:469-483 提交 decision.messages 与
    // runtime-context 候选、:485 才 buildRequest）。所以这里断言的是
    // 「去掉注入快照之后」仍然 system -> user -> assistant，且注入快照必须
    // 排在 system 之后、assistant 之前（否则模型会先看到提醒再看到提问）。
    {
      std::vector<StepSurface> core;
      std::size_t injected = 0;
      std::size_t injected_before_system = 0;
      std::size_t injected_after_assistant = 0;
      bool seen_system = false;
      bool seen_assistant = false;
      for (const StepSurface& item : step_surface) {
        if (item.injected) {
          ++injected;
          if (!seen_system) ++injected_before_system;
          if (seen_assistant) ++injected_after_assistant;
          continue;
        }
        if (item.type == "system/message") seen_system = true;
        if (item.type == "assistant/message") seen_assistant = true;
        core.push_back(item);
      }
      const bool snapshot_ok = core.size() == 3 &&
                               core[0].type == "system/message" &&
                               core[1].type == "user/message" &&
                               core[2].type == "assistant/message";
      std::string detail = std::string("events 顺序快照: system/message -> user/message -> assistant/message");
      if (injected > 0) {
        detail += "（另有 " + std::to_string(injected) + " 条 runtime-context 注入）";
      }
      Check(snapshot_ok, detail);
      if (injected > 0) {
        Check(injected_before_system == 0 && injected_after_assistant == 0,
              "runtime-context 注入落在 system 之后、assistant 之前（原版 agent.ts:459-483 的顺序）");
      }
    }
    // 完整前缀快照（task-44 验收第 3 条）：首个 turn 的事件顺序必须是
    //   turn/start -> step/start -> system/message -> user/message
    //   -> request/header -> assistant/message -> step/end -> turn/end
    // 逐条依据：lib/index.js:770（step/start）、:867（system）、:873-879（user）、
    // :881（buildRequest，本内核对应 request/header）、:954-968（assistant/message）、
    // :794-797（step/end）、:832-835（turn/end）。
    //
    // task-77 之后 user/message 可能多一条 runtime-context 注入（紧跟 system），
    // 所以这里按「允许的备选序列」比对：注入存在时插入一条 user/message。
    {
      // 先把 runtime-context 注入从序列里标出来（它们也是 user/message）。
      std::vector<std::string> seq_types;
      for (const std::string& t : turn1_types) seq_types.push_back(t);
      static const char* const kWantPlain[] = {"turn/start", "step/start", "system/message",
                                               "user/message", "request/header",
                                               "assistant/message", "step/end", "turn/end"};
      static const char* const kWantInjected[] = {
          "turn/start", "step/start", "system/message", "user/message", "user/message",
          "request/header", "assistant/message", "step/end", "turn/end"};
      auto matches = [](const std::vector<std::string>& seen,
                       const char* const* want, std::size_t want_count,
                       std::size_t* first_diff) -> bool {
        if (seen.size() != want_count) {
          *first_diff = seen.size() < want_count ? seen.size() : want_count;
          return false;
        }
        for (std::size_t k = 0; k < want_count; ++k) {
          if (seen[k] != want[k]) {
            *first_diff = k;
            return false;
          }
        }
        return true;
      };
      std::size_t diff_plain = 0;
      std::size_t diff_injected = 0;
      const bool ok_plain =
          matches(seq_types, kWantPlain, sizeof(kWantPlain) / sizeof(kWantPlain[0]), &diff_plain);
      const bool ok_injected = matches(seq_types, kWantInjected,
                                       sizeof(kWantInjected) / sizeof(kWantInjected[0]),
                                       &diff_injected);
      const bool ok = ok_plain || ok_injected;
      std::string seen;
      for (const auto& t : turn1_types) { if (!seen.empty()) seen += " -> "; seen += t; }
      std::printf("  首轮事件序列(%zu 条): %s\n", turn1_types.size(), seen.c_str());
      Check(ok, ok ? std::string("events 顺序快照: 首轮是 turn/start -> step/start -> system -> user -> request/header -> assistant -> step/end -> turn/end")
                   : "首轮事件序列与期望不符（无注入差异 @下标 " + std::to_string(diff_plain) +
                         "，带注入差异 @下标 " + std::to_string(diff_injected) + "，实测 " + seen + "）");
    }
    std::size_t both = 0;
    std::size_t violated = 0;
    for (const StepPair& p : pairs) {
      if (p.system_seq < 0 || p.user_seq < 0) continue;
      ++both;
      std::printf("    turn=%lld step=%lld: system seq=%lld, user seq=%lld -> %s\n",
                  static_cast<long long>(p.turn), static_cast<long long>(p.step),
                  static_cast<long long>(p.system_seq), static_cast<long long>(p.user_seq),
                  p.system_seq < p.user_seq ? "system 在前" : "顺序错误");
      if (!(p.system_seq < p.user_seq)) ++violated;
    }
    Check(both >= 1, "日志里有同一 step 同时含 system/message 与 user/message（实测 " +
                         std::to_string(both) + " 组）");
    Check(violated == 0,
          "同一 step 内 system/message 的 seq < user/message 的 seq（违反 " +
              std::to_string(violated) + " 组，实测 " + std::to_string(both) + " 组）");
    // user/message 的 data 必须是 message 本体（surface.ts:132-134），不是 {message} 包裹。
    {
      std::size_t checked = 0;
      std::size_t wrapped = 0;
      for (const Json& ev : events) {
        if (ev.get_string("type") != "user/message") continue;
        const Json* data = ev.find("data");
        if (data == nullptr || !data->is_object()) { ++wrapped; continue; }
        ++checked;
        if (data->get_string("role") != "user") ++wrapped;
      }
      std::printf("    user/message 共 %zu 条，data 本体带 role=user 的 %zu 条\n", checked,
                  checked - wrapped);
      Check(checked >= 2 && wrapped == 0,
            "user/message 的 data 是 message 本体（role=user 平铺，实测 " +
                std::to_string(checked - wrapped) + "/" + std::to_string(checked) + "）");
    }
  }

  // ---------------------------------------------------------------- 第 3 段
  // 工具轮次 + 前缀严格稳定（本轮新增）。
  //
  // 为什么要单独一段：跨「工具调用」的请求形状和纯文本轮次完全不同 ——
  // assistant 那条要带 tool_calls（OpenAI 协议：arguments 是**字符串化的 JSON**），
  // 紧随其后必须有一条 role:"tool" 且 tool_call_id 对得上的消息。少一条或 id 配错，
  // 服务端就整条 400/502 拒绝（见 engine.cc:4007-4009 的注释）。
  //
  // 原版依据：
  //   * 形状：@earendil-works/pi-ai/dist/api/openai-completions.js:1027-1053
  //       assistantMsg.tool_calls = toolCalls.map(tc => ({id, type:'function',
  //         function:{name: tc.name, arguments: JSON.stringify(tc.arguments)}}))
  //     以及 :1090-1097 tool 消息 {role:'tool', content, tool_call_id: toolMsg.toolCallId}
  //   * 配对不变式：dsh-session/src/index.ts:377-385（tool/result 的
  //     message.toolCallId 必须等于 source.callId，否则抛
  //     "message has mismatched tool call ids"）
  //   * 「模型可见即已记录」/前缀稳定：notes/DSH-B.md:89-100 与
  //     dsh-session/src/surface.ts:112（projectedMessages 来自同一日志前缀）
  //   * 本内核实现（不改 src，仅注释引用）：
  //       src/loop/agent_loop.cc:480-503  assistant 消息带 tool-call 块入历史
  //       src/loop/agent_loop.cc:549-552  tool 消息 toolCallId = call.id
  //       src/core/engine.cc:3814-3856    RebuildHistoryFromEvents: assistant -> tool_calls
  //       src/core/engine.cc:3858-3875    RebuildHistoryFromEvents: tool -> tool_call_id
  //       src/llm/openai.cc:397-413       wire 形状（tool_calls / tool_call_id）
  std::printf("\n[工具轮次] 第 1 轮模型发 tool_call -> 内核执行 -> 第 2 轮带 tool 结果\n");
  {
    const std::string tsid =
        value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
    Check(!tsid.empty(), "工具轮次 session/create");
    // 让模型调 read：先在工作区里放一个已知文件，工具结果才可核对。
    const std::string probe_file = home + "/probe_tool_readme.txt";
    WriteFile(probe_file, "tool-round-probe-marker\n");
    // 第 1 个请求：模型发 tool_calls（read，arguments 是字符串化 JSON）；
    // 第 2 个请求（工具结果回来之后）：模型回正文收尾。
    gateway.Reset("read", "{\"path\":\"" + probe_file + "\"}");
    const int req_before = gateway.requests();
    prompt(tsid, "请用 read 工具读一下 ${probe_file}");
    // 工具轮次至少要 2 个模型请求：发 tool_call 一次、带 tool 结果再问一次。
    const bool two = wait_requests(req_before + 2);
    Check(two, "工具轮次模型收到 2 个请求（发 tool_call + 带结果续问；实测 " +
                   std::to_string(gateway.requests() - req_before) + " 个）");
    std::this_thread::sleep_for(std::chrono::milliseconds(500));
    const std::size_t i1 = static_cast<std::size_t>(req_before);
    const std::size_t i2 = static_cast<std::size_t>(req_before + 1);
    const JsonArray msgs1 = messages_json_of(i1);
    const JsonArray msgs2 = messages_json_of(i2);
    (void)msgs1;

    // ---- 断言 1：第 2 轮请求里 assistant 带 tool_calls，且形状是 OpenAI 的 ----
    int assistant_with_calls = -1;
    for (std::size_t k = 0; k < msgs2.size(); ++k) {
      const Json& m = msgs2[k];
      if (m.get_string("role") != "assistant") continue;
      const Json* calls = m.find("tool_calls");
      if (calls == nullptr || !calls->is_array() || calls->array().empty()) continue;
      assistant_with_calls = static_cast<int>(k);
      break;
    }
    Check(assistant_with_calls >= 0,
          "第2轮请求里有 assistant 消息带 tool_calls（下标 " +
              std::to_string(assistant_with_calls) + "）");
    if (assistant_with_calls >= 0) {
      const Json& am = msgs2[static_cast<std::size_t>(assistant_with_calls)];
      const Json& call = am.find("tool_calls")->array().front();
      const std::string id = call.get_string("id");
      const std::string type = call.get_string("type");
      const Json* fn = call.find("function");
      const std::string name = fn == nullptr ? std::string() : fn->get_string("name");
      const std::string args_text = fn == nullptr ? std::string() : fn->get_string("arguments");
      std::printf("    assistant.tool_calls[0]: id=%s type=%s function.name=%s arguments=%s\n",
                  id.c_str(), type.c_str(), name.c_str(), args_text.substr(0, 100).c_str());
      Check(!id.empty(), "tool_calls[0].id 非空（实测「" + id + "」）");
      Check(type == "function", "tool_calls[0].type==function（实测「" + type + "」）");
      Check(name == "read", "tool_calls[0].function.name==read（实测「" + name + "」）");
      // arguments 必须是**字符串**（OpenAI 协议要求字符串化的 JSON），不是对象。
      const Json* raw_args = fn == nullptr ? nullptr : fn->find("arguments");
      Check(raw_args != nullptr && raw_args->is_string(),
            "tool_calls[0].function.arguments 是字符串而非对象（协议要求字符串化 JSON）");
      Json parsed_args;
      Check(Json::Parse(args_text, &parsed_args).ok(),
            "arguments 本身是合法 JSON（实测「" + args_text.substr(0, 80) + "」）");
      Check(parsed_args.get_string("path") == probe_file,
            "arguments.path 是探针指定的文件（实测「" + parsed_args.get_string("path") + "」）");

      // ---- 断言 2：紧随其后的 tool 消息，tool_call_id 对得上，内容是工具真结果 ----
      const std::size_t tool_idx = static_cast<std::size_t>(assistant_with_calls) + 1;
      const bool has_tool_next =
          tool_idx < msgs2.size() && msgs2[tool_idx].get_string("role") == "tool";
      Check(has_tool_next,
            "assistant(tool_calls) 紧接着一条 role=tool 的消息（下标 " +
                std::to_string(tool_idx) + "）");
      if (has_tool_next) {
        const Json& tm = msgs2[tool_idx];
        const std::string tool_call_id = tm.get_string("tool_call_id");
        std::printf("    tool 消息: role=tool tool_call_id=%s content=%s\n",
                    tool_call_id.c_str(), tm.get_string("content").substr(0, 80).c_str());
        Check(tool_call_id == id,
              "tool.tool_call_id 与 assistant.tool_calls[0].id 一致（「" + tool_call_id +
                  "」==「" + id + "」）");
        Check(tm.get_string("content").find("tool-round-probe-marker") != std::string::npos,
              "tool 消息带的是工具真结果（含文件里的 marker 文本）");
      }
    }

    // ---- 断言 3：请求1 的 messages 仍是请求2 的**严格前缀**（逐条整 JSON 相等）----
    // 注意口径：这里比的是两次「模型请求」的 messages 数组，不是两轮对话。
    // 工具轮次里请求1 只有 system/user，请求2 多出 assistant(tool_calls)/tool/user，
    // 所以请求1 的消息必须逐字节等于请求2 的前 N 条 —— 任何一条（尤其 system 的
    // 位置或 content）漂移都会让网关的前缀缓存失效。
    {
      const std::vector<std::string> d1 = message_dumps(i1);
      const std::vector<std::string> d2 = message_dumps(i2);
      const long diff = strict_prefix_diff(d1, d2);
      std::printf("    工具轮次前缀(整条 JSON): 请求1 %zu 条, 请求2 %zu 条 -> %s\n", d1.size(),
                  d2.size(),
                  diff == -1 ? "严格前缀成立"
                             : (diff == -2 ? "请求1 不比请求2 短" : "漂移"));
      if (diff >= 0) {
        std::printf("      首个差异 @%ld:\n        请求1: %s\n        请求2: %s\n", diff,
                    d1[static_cast<std::size_t>(diff)].substr(0, 140).c_str(),
                    d2[static_cast<std::size_t>(diff)].substr(0, 140).c_str());
      }
      Check(diff == -1, "工具轮次：请求1 的 messages 是请求2 的严格前缀（逐条整 JSON 相等）");
      Check(d2.size() > d1.size(), "请求2 确实更长（多了 assistant/tool 消息；实测 " +
                                       std::to_string(d1.size()) + " -> " +
                                       std::to_string(d2.size()) + "）");
      // 顺带把「严格前缀」同时用 role:content 摘要面复核一遍（两套口径互证）。
      const std::vector<std::string> s1 = messages_of(i1);
      const std::vector<std::string> s2 = messages_of(i2);
      const long sdiff = strict_prefix_diff(s1, s2);
      Check(sdiff == -1, "工具轮次：role:content 摘要面同样是严格前缀");
    }
  }

  // ---------------------------------------------------------------- 第 4 段
  // 取消后「孤儿 tool_call」必须补合成结果（task-48 / A2 审计 I1，P0）。
  //
  // 场景：一个 step 里模型发 2 条 tool_call；第 1 条派发后（工具体内）用户按停止，
  // 第 2 条不再派发。断言：
  //   1) 日志里 tool/result 条数 == tool/call 条数（含补的跳过结果）；
  //   2) 取消后**下一轮**请求里每个 tool_call 都有配对 tool 消息，id 对得上；
  //   3) 该请求 system 消息数量恒为 1。
  //
  // 为什么必须真跑：这个缺陷只在「assistant/message 已落盘、工具批次中途被取消」
  // 的时序里出现，纯静态检查看不出来。
  //
  // 原版依据：
  //   * dsh-tools/src/batch.ts:225-229  abort 时
  //       for (const call of group.slice(started)) settlement.skip(call.block)
  //   * dsh-tools/src/batch.ts:271-280  skip() 先 this.start(block) 再 commit：
  //       结果是 {content:[{type:'text',text:'Error: tool call aborted before dispatch'}],
  //               isError:true, error:{message:'tool call aborted before dispatch',
  //               info:{name:'AbortError', code:'ABORTED_BEFORE_DISPATCH'}}}
  //   * dsh-tools/src/batch.ts:252-266  commit() 的 tool/result 载荷
  //   * pi-ai/dist/api/transform-messages.js:138-166 closePendingToolCalls：
  //       请求投影侧的等价兜底（'No result provided'）；本内核在写日志侧补齐，
  //       所以这里应当看到占位文本与 isError:true。
  std::printf("\n[取消孤儿] 模型发 2 个 tool_call -> 派发第 1 个时取消 -> 补跳过结果\n");
  {
    const std::string csid =
        value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
    Check(!csid.empty(), "取消孤儿 session/create");
    const std::string cancel_file = home + "/probe_cancel_readme.txt";
    WriteFile(cancel_file, "cancel-orphan-probe-marker\n");
    // 第 1 条：shell `sleep 1`（**必须真的占住 1 秒**，否则两条调用会在同一
    //   毫秒内依次派发完，session/cancel 到达时窗口已经过去 —— 实测过）。
    // 第 2 条：read 另一个文件（应当**不派发**，由内核补跳过结果）。
    const std::string other_file = home + "/probe_cancel_readme2.txt";
    WriteFile(other_file, "second-call-should-not-run\n");
    gateway.ResetTwoToolCalls(
        "shell", "{\"command\":\"sleep 1; echo first-call-done\"}",
        "read", "{\"path\":\"" + other_file + "\"}");
    const int req_before = gateway.requests();
    prompt(csid, "请先后读这两个文件");
    // 等模型请求到达（说明 step 已开跑、assistant/message 已落盘）。
    Check(wait_requests(req_before + 1), "取消孤儿：模型收到第 1 个请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(300));
    // 置取消位：RunPrompt 的 is_cancelled 在每个工具调用前读一次。
    // 这里必须等第 1 条 tool/result 落盘之后再取消才叫「派发第 1 个后取消」；
    // 但取消位是轮询的，早置也能覆盖「第 2 条不派发」这个关键点 —— 探针里
    // 两条都读同一类工具，先置位最稳定（避免竞态导致第 2 条也被派发）。
    const Json cancel_resp =
        rpc("session/cancel", "{\"request\":{\"sessionId\":\"" + csid + "\"}}");
    Check(value_of(cancel_resp).get_bool("cancelled", false),
          "session/cancel 返回 cancelled=true");
    // 等本轮收尾（turn/end 落盘）。用 session/messages 轮询总不能超过 5s。
    JsonArray events;
    bool ended = false;
    for (int i = 0; i < 250; ++i) {
      events = JsonArray();
      const Json resp = rpc("session/messages",
                            "{\"request\":{\"sessionId\":\"" + csid +
                                "\",\"maxMessages\":0}}");
      const Json value = value_of(resp);
      const Json* records = value.find("records");
      if (records != nullptr && records->is_array()) {
        for (const Json& rec : records->array()) {
          const Json* ev = rec.find("event");
          if (ev == nullptr) continue;
          events.push_back(*ev);
        }
      }
      for (const Json& ev : events) {
        if (ev.get_string("type") == "turn/end") ended = true;
      }
      if (ended) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(20));
    }
    Check(ended, "取消孤儿：本轮以一条 turn/end 收尾");

    // ---- 断言 1：tool/result 条数 == tool/call 条数 ----
    std::size_t call_count = 0;
    std::size_t result_count = 0;
    std::vector<std::string> call_ids;
    std::vector<std::string> result_ids;
    std::vector<std::string> skipped_texts;
    std::vector<bool> skipped_is_error;
    // callId -> 工具名：断言 data.error.name 不是工具名时要用（原版 name 是错误类名）。
    std::map<std::string, std::string> call_names;
    for (const Json& ev : events) {
      const std::string type = ev.get_string("type");
      const Json* data = ev.find("data");
      if (data == nullptr || !data->is_object()) continue;
      if (type == "tool/call") {
        ++call_count;
        call_ids.push_back(data->get_string("callId"));
        call_names[data->get_string("callId")] = data->get_string("name");
      } else if (type == "tool/result") {
        ++result_count;
        const Json* message = data->find("message");
        if (message == nullptr) continue;
        result_ids.push_back(message->get_string("toolCallId"));
        // 跳过结果的判定：占位文本 + isError:true + error.code。
        std::string text;
        const Json* content = message->find("content");
        if (content != nullptr && content->is_array()) {
          for (const Json& b : content->array()) {
            if (b.get_string("type") == "text") text += b.get_string("text");
          }
        }
        if (text.find("aborted before dispatch") != std::string::npos) {
          skipped_texts.push_back(text);
          const Json* error = data->find("error");
          skipped_is_error.push_back(
              message->get_bool("isError", false) && error != nullptr &&
              error->get_string("code") == "ABORTED_BEFORE_DISPATCH");
        }
      }
    }
    std::printf("    日志: tool/call=%zu, tool/result=%zu, 跳过结果=%zu\n",
                call_count, result_count, skipped_texts.size());
    Check(call_count == 2, "取消孤儿：日志里有 2 条 tool/call（实测 " +
                               std::to_string(call_count) + "）");
    Check(result_count == call_count,
          "取消孤儿：tool/result 条数 == tool/call 条数（实测 " +
              std::to_string(result_count) + " == " + std::to_string(call_count) + "）");
    Check(skipped_texts.size() >= 1,
          "取消孤儿：至少 1 条合成跳过结果（实测 " + std::to_string(skipped_texts.size()) +
              " 条，文本「" + (skipped_texts.empty() ? std::string() : skipped_texts.front()) +
              "」）");
    Check(!skipped_is_error.empty() && skipped_is_error.front(),
          "取消孤儿：跳过结果带 isError:true 且 error.code==ABORTED_BEFORE_DISPATCH");

    // ---- 断言 1b：data.error 的形状 = 原版 {name, code} 两键（task-76）----
    //
    // 原版依据：
    //   * data.error 就是 result.error.info 原样搬运（dsh-tools/src/batch.ts:252-266，
    //     编译产物 dsh-tools/lib/pipeline.js:196-213）；skip 的结果同一条路。
    //   * info 的字段集 {name, code}（dsh-tools/src/contracts.ts:270-276；
    //     reason?: 存在但原版四个构造点从不赋值，且注释明写不进 model-facing content）。
    //   * name 是**错误类名**（HarnessError 的名字），不是工具名 ——
    //     pipeline.ts:689-696 errorInfo() 只搬 error.name/error.code。
    // 本内核此前的 {name:<工具名>, code:'TOOL_ERROR', reason:<文本>} 是本内核自创
    // 形状（notes/audit/A3-tools.md 的 X6），且 'TOOL_ERROR' 在原版词表里不存在。
    {
      std::size_t shaped = 0;
      std::size_t total_error = 0;
      std::string first_shape;
      for (const Json& ev : events) {
        if (ev.get_string("type") != "tool/result") continue;
        const Json* data = ev.find("data");
        if (data == nullptr || !data->is_object()) continue;
        const Json* error = data->find("error");
        if (error == nullptr) continue;
        ++total_error;
        if (!error->is_object()) continue;
        std::size_t key_count = 0;
        std::string name;
        std::string code;
        for (const auto& kv : error->object()) {
          ++key_count;
          if (kv.first == "name") name = kv.second.is_string() ? kv.second.as_string() : std::string();
          if (kv.first == "code") code = kv.second.is_string() ? kv.second.as_string() : std::string();
        }
        if (total_error == 1) first_shape = error->dump();
        // 严格两键 + 两键都非空 + code 不是自创的 TOOL_ERROR + name 不是工具名。
        const Json* msg = data->find("message");
        const std::string call_id = msg == nullptr ? std::string() : msg->get_string("toolCallId");
        const auto name_of_call = call_names.find(call_id);
        const bool name_is_tool =
            name_of_call != call_names.end() && name == name_of_call->second;
        if (key_count == 2 && !name.empty() && !code.empty() && code != "TOOL_ERROR" &&
            !name_is_tool) {
          ++shaped;
        }
      }
      std::printf("    data.error: %zu 条，形状合规 %zu 条%s%s\n", total_error, shaped,
                  first_shape.empty() ? "" : "，首条 ", first_shape.c_str());
      Check(total_error >= 1, "error 形状：日志里有带 data.error 的 tool/result（实测 " +
                                  std::to_string(total_error) + " 条）");
      Check(shaped == total_error,
            "error 形状：data.error 严格只有 {name:错误类名, code:稳定码} 两键（实测 " +
                std::to_string(shaped) + "/" + std::to_string(total_error) + "）");
    }
    // 每条 tool/call 的 id 都必须在 tool/result 里出现（配对守恒）。
    {
      bool all_paired = true;
      std::string missing;
      for (const std::string& id : call_ids) {
        bool found = false;
        for (const std::string& rid : result_ids) {
          if (rid == id) { found = true; break; }
        }
        if (!found) { all_paired = false; missing = id; break; }
      }
      Check(all_paired, all_paired ? std::string("取消孤儿：每条 tool/call 都有配对 tool/result")
                                   : "取消孤儿：tool/call 缺配对结果（" + missing + "）");
    }

    // ---- 断言 2：下一轮请求里每个 tool_call 都有配对 tool 消息 ----
    // 这里就是缺陷的**可观测后果**：坏历史进了下一轮请求，服务端 400。
    const int before_next = gateway.requests();
    prompt(csid, "继续");
    Check(wait_requests(before_next + 1), "取消孤儿：下一轮模型收到请求（会话没被 400 拒死）");
    std::this_thread::sleep_for(std::chrono::milliseconds(300));
    {
      const JsonArray next_msgs = messages_json_of(static_cast<std::size_t>(before_next));
      std::printf("    下一轮请求 messages %zu 条:\n", next_msgs.size());
      // 收集所有 assistant 声明的 tool_call id 与所有 tool 消息的 tool_call_id。
      std::vector<std::string> want_ids;
      std::vector<std::string> got_ids;
      std::size_t system_count = 0;
      for (std::size_t k = 0; k < next_msgs.size(); ++k) {
        const Json& m = next_msgs[k];
        const std::string role = m.get_string("role");
        if (role == "system") ++system_count;
        if (role == "assistant") {
          const Json* calls = m.find("tool_calls");
          if (calls == nullptr || !calls->is_array()) continue;
          for (const Json& c : calls->array()) want_ids.push_back(c.get_string("id"));
        } else if (role == "tool") {
          got_ids.push_back(m.get_string("tool_call_id"));
        }
      }
      std::printf("    assistant 声明 tool_call %zu 条，tool 消息 %zu 条，system %zu 条\n",
                  want_ids.size(), got_ids.size(), system_count);
      for (std::size_t k = 0; k < next_msgs.size(); ++k) {
        const Json& m = next_msgs[k];
        const Json* calls = m.find("tool_calls");
        std::printf("      [%zu] role=%s tool_calls=%s tool_call_id=%s content=%.60s\n", k,
                    m.get_string("role").c_str(),
                    (calls != nullptr && calls->is_array())
                        ? std::to_string(calls->array().size()).c_str()
                        : "-",
                    m.get_string("tool_call_id").c_str(),
                    m.get_string("content").c_str());
      }
      for (const std::string& id : want_ids) {
        std::printf("      call id=%s\n", id.c_str());
      }
      for (const std::string& id : got_ids) {
        std::printf("      tool_call_id=%s\n", id.c_str());
      }
      Check(want_ids.size() == 2,
            "下一轮请求里 assistant 有 2 条 tool_call（实测 " +
                std::to_string(want_ids.size()) + "）");
      bool every_call_paired = true;
      std::string unpaired;
      for (const std::string& id : want_ids) {
        bool found = false;
        for (const std::string& gid : got_ids) {
          if (gid == id) { found = true; break; }
        }
        if (!found) { every_call_paired = false; unpaired = id; break; }
      }
      Check(every_call_paired,
            every_call_paired
                ? std::string("下一轮请求里每个 tool_call 都有配对 tool 消息（tool_call_id 对得上）")
                : "下一轮请求里 tool_call 缺配对（" + unpaired + "）");
      Check(system_count == 1, "取消孤儿：下一轮请求 system 消息数量恒为 1（实测 " +
                                   std::to_string(system_count) + "）");
      // 顺带确认占位结果真的进了 wire 文本（模型能看到「被取消」而不是「没结果」）。
      bool placeholder_in_wire = false;
      for (const Json& m : next_msgs) {
        if (m.get_string("role") != "tool") continue;
        if (m.get_string("content").find("aborted before dispatch") != std::string::npos) {
          placeholder_in_wire = true;
        }
      }
      Check(placeholder_in_wire, "下一轮请求的 tool 消息里带「aborted before dispatch」占位文本");
    }
  }

  // ---------------------------------------------------------------- 第 5 段
  // 工具失败 error 身份（task-76）：正常失败路径也必须写原版形状的 data.error。
  //
  // 原版依据：
  //   * data.error = result.error.info 原样搬运（dsh-tools/src/batch.ts:252-266；
  //     编译产物 dsh-tools/lib/pipeline.js:196-213）
  //   * info = {name: 错误类名, code: 稳定码}，没有 reason
  //     （dsh-tools/src/contracts.ts:270-276；pipeline.ts:689-696 只在
  //       instanceof HarnessError 时给 info）
  //   * 工具不存在 -> ToolNotFoundError / UNKNOWN_TOOL（contracts.ts:292-308）
  //   本内核改动：agent_loop.cc 的 infer 映射把 Status 码反推成上面那对；
  //   反推不出的（例如 fs 工具的 kIo，原版 FS_* 码在内核里已丢失）**不写** data.error，
  //   与「非 HarnessError 则 info 缺席」一致，而不是编一个码。
  std::printf("\n[错误身份] 正常工具失败 -> data.error 形状\n");
  {
    // 5a：未知工具 -> {ToolNotFoundError, UNKNOWN_TOOL}
    const std::string usid =
        value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
    Check(!usid.empty(), "错误身份 session/create");
    gateway.Reset("no_such_tool", "{}");
    const int before_unknown = gateway.requests();
    prompt(usid, "调用一个不存在的工具");
    Check(wait_requests(before_unknown + 1), "错误身份：未知工具场景模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(500));
    {
      const JsonArray evs = events_of(usid);
      const Json* error = nullptr;
      bool is_error = false;
      for (const Json& ev : evs) {
        if (ev.get_string("type") != "tool/result") continue;
        const Json* data = ev.find("data");
        if (data == nullptr) continue;
        const Json* msg = data->find("message");
        is_error = msg != nullptr && msg->get_bool("isError", false);
        error = data->find("error");
      }
      Check(is_error, "错误身份：未知工具的 tool/result 是 isError");
      Check(error != nullptr && error->get_string("name") == "ToolNotFoundError" &&
                error->get_string("code") == "UNKNOWN_TOOL",
            "错误身份：未知工具 -> data.error 是 {ToolNotFoundError, UNKNOWN_TOOL}（实测 " +
                (error == nullptr ? std::string("缺席") : error->dump()) + "）");
      if (error != nullptr) {
        Check(error->object().size() == 2, "错误身份：data.error 只有两个键（实测 " +
                                               std::to_string(error->object().size()) + "）");
        Check(error->find("reason") == nullptr, "错误身份：data.error 没有 reason 键");
      }
    }

    // 5b：反推不出原版身份的正常失败（fs 工具 kIo）-> 只有 isError，不写 data.error
    const std::string esid =
        value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
    Check(!esid.empty(), "错误身份 session/create（无映射场景）");
    const std::string missing_file = home + "/definitely_missing_file_probe.txt";
    gateway.Reset("read", "{\"file_path\":" + Json(missing_file).dump() +
                              ",\"path\":" + Json(missing_file).dump() + "}");
    const int before_missing = gateway.requests();
    prompt(esid, "读一个不存在的文件");
    Check(wait_requests(before_missing + 1), "错误身份：缺文件场景模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(500));
    {
      const JsonArray evs = events_of(esid);
      bool is_error = false;
      const Json* error = nullptr;
      std::string text;
      for (const Json& ev : evs) {
        if (ev.get_string("type") != "tool/result") continue;
        const Json* data = ev.find("data");
        if (data == nullptr) continue;
        const Json* msg = data->find("message");
        is_error = msg != nullptr && msg->get_bool("isError", false);
        error = data->find("error");
        if (msg != nullptr) {
          const Json* content = msg->find("content");
          if (content != nullptr && content->is_array()) {
            for (const Json& b : content->array()) {
              if (b.get_string("type") == "text") text += b.get_string("text");
            }
          }
        }
      }
      std::printf("    fs 失败文本=%.80s\n", text.c_str());
      Check(is_error, "错误身份：读不存在文件时 tool/result 是 isError");
      // 关键断言：映射不出就不写，绝不编码。
      Check(error == nullptr,
            "错误身份：反推不出原版身份时 data.error 缺席（实测 " +
                (error == nullptr ? std::string("缺席") : error->dump()) + "）");
      // 失败文本仍然在 content 里（模型可见），这才是原版的失败信息通道。
      Check(!text.empty(), "错误身份：失败文本仍在 message.content（模型可见）");
    }
  }

  gateway.Stop();
  engine.Stop();
  std::printf("\n=== failures: %d, warnings: %d ===\n", g_failures, g_warnings);
  return g_failures;
}