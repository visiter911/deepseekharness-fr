// SPDX-License-Identifier: Apache-2.0
// tools/http_module_probe.cc -- 真机探针：node:http（真监听端口）/ node:net.isIP / node:zlib。
//
// 背景（插件矩阵实测出来的三个模块缺口，卡住 3 个插件）：
//   * dsh-agenthub 的 lib/webhook.js：import { createServer } from node:http，起一个
//     webhook 接收器（要真的 listen / accept / 响应）；
//   * dsh-lceda 的 lib/bridge-server.cjs：一个完整的本地 HTTP 服务（20 多条路由、
//     long-poll /wait），另需 node:net 的 isIP 校验 host 只能是回环；
//   * dsh-session-firstpaint 的 lib/tail-read.js：只用 zstdDecompressSync 解 .jsonl.zstd。
//
// 本探针钉死十一件事（每条一行 [ok]/[FAIL]），全部是**真**行为，没有桩：
//   (a) createServer(...).listen(0, 127.0.0.1) 成功、server.address().port > 0；
//   (b) C++ 侧用真 TCP 连上去，handler 真的被调用，回 200/201 + handler 写的正文；
//   (c) req.method / req.url / req.headers（自定义头）在 handler 里正确；
//   (d) res.writeHead(201, {content-type}) 生效（状态码 201 + 头都在）；
//   (e) res.end 调两次只发一次（第二次静默忽略、不抛）；
//   (f) handler 返回 Promise（await 50ms 再 end）也能等到；
//   (g) server.close() 后端口不再接受连接（再连报连接失败）；
//   (h) isIP：127.0.0.1 -> 4、::1 -> 6、abc -> 0；
//   (i) gunzipSync 对一段真 gzip 数据解出正确明文；
//   (j) zstdDecompressSync 抛可读错误、带 code，不崩宿主；
//   (k) 绑定 0.0.0.0 被拒并给可读原因。
//
// 另外两条「真实插件会踩到」的补充断言：
//   [L] 插件在自己的 tool execute 里 fetch 自己的监听端口不会死锁（走内联直通）；
//   [M] deflate/gzip 往返（node:zlib 的四个同步 API 都可用）；
//   [N] 插件卸载后宿主仍然健康（监听线程不会悬垂）。
//
// 用法（见 tools/build_bridge_probe.ps1 第十四段）：
//   adb push http_module_probe /data/local/tmp/
//   adb shell chmod 755 /data/local/tmp/http_module_probe
//   adb shell /data/local/tmp/http_module_probe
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

/// 真 TCP 客户端：连 127.0.0.1:port，发一个 HTTP/1.1 请求，读回完整响应头 + 正文。
///
/// 为什么自己写而不是走插件那套：这一半必须走 **真 socket** 才能证明「真监听」，
/// 用内联直通测就不是同一件事了。
struct RawHttpResult {
  bool connected = false;
  std::string error;
  int status = 0;
  std::string headers_text;
  std::string body;
  long long elapsed_ms = 0;
};

RawHttpResult RawHttpRequest(std::uint16_t port, const std::string& method,
                             const std::string& target,
                             const std::vector<std::pair<std::string, std::string>>& headers,
                             const std::string& body, int timeout_ms = 20000) {
  RawHttpResult out;
  const auto started = std::chrono::steady_clock::now();
  dsh::ConnectOptions options;
  options.host = "127.0.0.1";
  options.port = port;
  options.timeout_ms = timeout_ms;
  std::unique_ptr<dsh::Connection> conn;
  const Status st = dsh::Connect(options, &conn);
  if (!st.ok() || conn == nullptr) {
    out.error = st.message();
    return out;
  }
  out.connected = true;
  std::string request = method + " " + target + " HTTP/1.1\r\n";
  bool has_host = false;
  for (const auto& kv : headers) {
    if (kv.first == "Host" || kv.first == "host") has_host = true;
    request += kv.first + ": " + kv.second + "\r\n";
  }
  if (!has_host) request += "Host: 127.0.0.1:" + std::to_string(port) + "\r\n";
  if (!body.empty()) request += "Content-Length: " + std::to_string(body.size()) + "\r\n";
  request += "Connection: close\r\n\r\n";
  request += body;
  const Status wrote = conn->WriteAll(request.data(), request.size());
  if (!wrote.ok()) {
    out.error = wrote.message();
    conn->Close();
    return out;
  }
  std::string raw;
  char buf[4096];
  for (;;) {
    std::size_t n = 0;
    const Status read = conn->ReadSome(buf, sizeof(buf), &n);
    if (!read.ok() || n == 0) break;
    raw.append(buf, n);
    const std::size_t head_end = raw.find("\r\n\r\n");
    if (head_end != std::string::npos) {
      std::size_t cl = raw.find("Content-Length: ");
      if (cl != std::string::npos) {
        const std::size_t want =
            static_cast<std::size_t>(std::strtoul(raw.c_str() + cl + 16, nullptr, 10));
        if (raw.size() >= head_end + 4 + want) break;
      }
    }
  }
  conn->Close();
  out.elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                       std::chrono::steady_clock::now() - started)
                       .count();
  const std::size_t head_end = raw.find("\r\n\r\n");
  if (head_end == std::string::npos) {
    out.error = "响应没有完整头（收到 " + std::to_string(raw.size()) + " 字节）";
    return out;
  }
  out.headers_text = raw.substr(0, head_end);
  out.body = raw.substr(head_end + 4);
  const std::size_t sp = out.headers_text.find(' ');
  if (sp != std::string::npos) {
    out.status = static_cast<int>(std::strtol(out.headers_text.c_str() + sp + 1, nullptr, 10));
  }
  return out;
}

/// 取一条头（名大小写不敏感），给断言用。
std::string HeadOf(const std::string& head_text, const std::string& name) {
  std::string lower_name = name;
  for (char& c : lower_name) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  std::size_t pos = 0;
  while (pos < head_text.size()) {
    std::size_t eol = head_text.find("\r\n", pos);
    if (eol == std::string::npos) eol = head_text.size();
    const std::string line = head_text.substr(pos, eol - pos);
    pos = eol + 2;
    const std::size_t colon = line.find(':');
    if (colon == std::string::npos) continue;
    std::string key = line.substr(0, colon);
    for (char& c : key) {
      if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    if (key == lower_name) {
      std::string value = line.substr(colon + 1);
      while (!value.empty() && (value.front() == ' ' || value.front() == '\t')) {
        value.erase(value.begin());
      }
      return value;
    }
  }
  return std::string();
}

// 真 gzip 数据（node 侧 gzipSync 对 kGzipPlain 的输出）与同一段明文的 zlib 流。
// 由 C++ 侧作为工具参数传给插件，插件再用 node:zlib 解 —— 这样夹具是外部真数据，
// 不是插件自己造的一段（自己造等于「自己验自己」）。
const char kGzipB64[] = "H4sIAAAAAAAACsvLVMhIzFdIKc5Q0FWoyslMUigoyk9KVShIrMzJT0xRMDA0MjYxNTO3sAQArX5VlCoAAAA=";
const char kZlibB64[] = "eJzLy1TISMxXSCnOUNBVqMrJTFIoKMpPSlUoSKzMyU9MUTAwNDI2MTUzt7AEAC0EDRw=";
const char kPlain[] = "ni hao dsh - zlib probe payload 0123456789";

}  // namespace

// 一个 CommonJS 兄弟文件（与 dsh-lceda 的 lib/bridge-server.cjs 同一形态：CJS +
// node:http + EventEmitter + removeAllListeners）。插件 index.js 里用
// __dshRequireCjs 取它，用来证明「真插件那种写法」在本宿主里走得通。
const char kHttpSiblingCjs[] = R"DSHCJS(
const http = require('node:http');
const { EventEmitter } = require('node:events');

module.exports = function createCjsServer(handler) {
  if (typeof handler !== 'function') throw new TypeError('createCjsServer(handler) needs a function');
  const server = http.createServer(handler);
  const started = new EventEmitter();
  const state = { port: 0, closedEvents: 0, removedListeners: 0 };
  server.on('close', function () {
    state.closedEvents += 1;
    // dsh-lceda 的 disposeServer 就是这么收尾的（close 回调里 removeAllListeners）。
    state.removedListeners += server.listenerCount('close');
    server.removeAllListeners();
  });
  started.on('listening', function () {});
  return {
    start: function (cb) {
      server.listen(0, '127.0.0.1', function () {
        state.port = server.address().port;
        started.emit('listening', state.port);
        if (typeof cb === 'function') cb(state.port);
      });
      return state;
    },
    close: function (cb) { server.close(cb); },
    state: state,
  };
};
)DSHCJS";

// 自造插件的源码。用 __dshRequire 取 node 内置模块（与 plugin_tools_probe 的
// kNodeShimsPlugin 同一条理由：宿主不支持 import，插件依赖一律走 loader 登记表）。
//
// 注意 gzip/zlib 夹具是**外部真数据**（由 C++ 侧拼进源码，是 Node 的 gzipSync /
// deflateSync 产出的字节），不是插件自己造一段再自己解 —— 那样等于自己验自己。
// 第二个 CommonJS 兄弟文件：顶层 require 一个宿主**没有**的模块
// （与 dsh-lceda 的 lib/win-throttle.cjs 顶层 require 一个宿主没有的模块同一形态；
//  这里用 node:vm —— 宿主确实不提供，也不会像 child_process 那样有明确拒绝的空壳）。
// 目的有两个：一是把「CJS 链路里缺模块」的错误原文抓出来（dsh-lceda 的真实卡点），
// 二是验证这种失败是可读错误而不是空文本。
const char kHttpSiblingBadCjs[] = R"DSHCJSBAD(
const vmModule = require('node:vm');
module.exports = function () { return typeof vmModule.runInThisContext; };
)DSHCJSBAD";

const char kHttpPlugin[] = R"DSHHTTP(
export const inject = ['tools']

var HOST = typeof globalThis !== 'undefined' ? globalThis : undefined
function req(name) {
  if (HOST === undefined || typeof HOST.__dshRequire !== 'function') {
    throw new Error('__dshRequire missing')
  }
  return HOST.__dshRequire(name)
}
function text(v) { return v === undefined || v === null ? '' : String(v) }

// 状态：handler 真的被调过几次、都看到了什么。
var state = { calls: [], port: 0, host: '', listenError: '', bindDenied: '', closeCalls: 0 }
var server = null

var GZIP_B64 = 'H4sIAAAAAAAACsvLVMhIzFdIKc5Q0FWoyslMUigoyk9KVShIrMzJT0xRMDA0MjYxNTO3sAQArX5VlCoAAAA='
var ZLIB_B64 = 'eJzLy1TISMxXSCnOUNBVqMrJTFIoKMpPSlUoSKzMyU9MUTAwNDI2MTUzt7AEAC0EDRw='

export function apply(ctx) {
  var http = req('node:http')
  var net = req('node:net')
  var zlib = req('node:zlib')
  var timers = req('node:timers/promises')
  var Buffer = req('node:buffer').Buffer

  // ---- (k) 绑定 0.0.0.0 必须被拒 ----
  try {
    http.createServer(function () {}).listen(0, '0.0.0.0')
    state.bindDenied = '(没有抛错，这不正常)'
  } catch (error) {
    state.bindDenied = text(error && error.message)
  }

  // ---- (a) 起一个真监听的 loopback 服务器 ----
  server = http.createServer(function (req, res) {
    state.calls.push({
      method: text(req.method),
      url: text(req.url),
      probeHeader: text(req.headers['x-probe']),
      host: text(req.headers.host),
      remoteAddress: text(req.socket && req.socket.remoteAddress),
      httpVersion: text(req.httpVersion),
    })
    // ---- (f) handler 返回 Promise（await 50ms 再 end）----
    if (text(req.url).indexOf('/slow') === 0) {
      return (async function () {
        await timers.setTimeout(50)
        res.writeHead(200, { 'content-type': 'text/plain' })
        res.end('slow-ok')
      })()
    }
    // ---- (d) writeHead 生效 + (e) end 只生效一次 ----
    res.writeHead(201, { 'content-type': 'text/plain', 'x-probe-response': 'yes' })
    res.end('probe-body')
    res.end('should-be-ignored')
  })
  try {
    server.listen(0, '127.0.0.1')
    var address = server.address()
    state.port = address.port
    state.host = address.address
  } catch (error) {
    state.listenError = text(error && error.message)
  }

  // ---- 状态工具：端口 / handler 调用记录 / isIP ----
  ctx.tools.register({
    name: 'probe_http_state',
    description: 'node:http 探针状态（端口 / handler 调用记录 / isIP）。',
    parameters: { type: 'object', properties: {} },
    output: {
      schema: { type: 'string' },
      render: function (a, v) { return [{ type: 'text', text: String(v) }] },
    },
    execute: function () {
      return JSON.stringify({
        port: state.port, host: state.host, listenError: state.listenError,
        bindDenied: state.bindDenied, calls: state.calls, closeCalls: state.closeCalls,
        badCjsError: state.badCjsError,
        shimGaps: state.shimGaps,
        shimGapTypes: state.shimGapTypes,
        isIP: [net.isIP('127.0.0.1'), net.isIP('::1'), net.isIP('abc'),
               net.isIP('256.1.1.1'), net.isIP('127.0.0.1.1'), net.isIP('127.0.0.1')],
      })
    },
  })

  // ---- (h)(i)(j)(M) 模块自检 ----
  ctx.tools.register({
    name: 'probe_http_modules',
    description: 'node:zlib / node:net 自检。',
    parameters: { type: 'object', properties: {} },
    output: {
      schema: { type: 'string' },
      render: function (a, v) { return [{ type: 'text', text: String(v) }] },
    },
    execute: function () {
      var result = { ok: true }
      try {
        result.gunzip = zlib.gunzipSync(Buffer.from(GZIP_B64, 'base64')).toString('utf8')
        result.inflate = zlib.inflateSync(Buffer.from(ZLIB_B64, 'base64')).toString('utf8')
        // (M) 压缩方向：deflate/gzip 往返
        result.deflateRound = zlib.inflateSync(
          zlib.deflateSync(Buffer.from('round-trip', 'utf8'))).toString('utf8')
        result.gzipRound = zlib.gunzipSync(
          zlib.gzipSync(Buffer.from('round-trip', 'utf8'))).toString('utf8')
      } catch (error) {
        result.ok = false
        result.error = text(error && error.message)
      }
      // (j) zstd 必须是可读错误 + 带 code，不能静默返回垃圾
      result.zstd = { threw: false, message: '', code: '' }
      try {
        zlib.zstdDecompressSync(Buffer.from([0x28, 0xb5, 0x2f, 0xfd]))
      } catch (error) {
        result.zstd.threw = true
        result.zstd.message = text(error && error.message)
        result.zstd.code = text(error && error.code)
      }
      return JSON.stringify(result)
    },
  })

  // ---- [L] 插件在自己的工具执行里 fetch 自己的端口（不能死锁）----
  ctx.tools.register({
    name: 'probe_http_inline',
    description: '从工具执行里 fetch 自己的监听端口（验证内联直通、无死锁）。',
    parameters: { type: 'object', properties: {} },
    output: {
      schema: { type: 'string' },
      render: function (a, v) { return [{ type: 'text', text: String(v) }] },
    },
    execute: async function () {
      var started = Date.now()
      try {
        var res = await fetch('http://127.0.0.1:' + state.port + '/probe?via=inline')
        var body = await res.text()
        return JSON.stringify({ ok: true, status: res.status, body: body,
          elapsed: Date.now() - started })
      } catch (error) {
        return JSON.stringify({ ok: false, error: text(error && error.message),
          elapsed: Date.now() - started })
      }
    },
  })

  // ---- [O] CommonJS 兄弟文件形态：真插件 dsh-lceda 的 bridge-server.cjs 走这条 ----
  //
  // 这一段用 __dshRequireCjs 取一个 .cjs 兄弟文件（CJS + node:http +
  // EventEmitter + close 里 removeAllListeners），完全照 dsh-lceda 的写法：
  // 证明「CJS 文件里的 require('node:http')」也能落地，而不只是 ESM 能。
  var cjsServer = null
  var cjsState = null
  try {
    var createCjsServer = HOST.__dshRequireCjs('plugin:probe-http/http-sibling.cjs')
    if (typeof createCjsServer !== 'function') {
      createCjsServer = createCjsServer && createCjsServer['default']
    }
    if (typeof createCjsServer !== 'function') {
      state.cjsError = 'http-sibling.cjs 的导出不是函数（拿到 ' + typeof createCjsServer + '）'
    } else {
      cjsServer = createCjsServer(function (req, res) {
        res.setHeader('Access-Control-Allow-Origin', '*')
        res.writeHead(200, { 'Content-Type': 'application/json' })
        res.end(JSON.stringify({ ok: true, cjs: true, url: text(req.url) }))
      })
      cjsState = cjsServer.start()
    }
  } catch (error) {
    state.cjsError = text(error && error.message)
  }

  // 两段：先取端口（此时服务器在监听），由 C++ 侧用真 TCP 打进来，再单独 close。
  ctx.tools.register({
    name: 'probe_http_cjs_state',
    description: 'CommonJS 兄弟文件里的 node:http 服务器状态（端口 / 错误）。',
    parameters: { type: 'object', properties: {} },
    output: {
      schema: { type: 'string' },
      render: function (a, v) { return [{ type: 'text', text: String(v) }] },
    },
    execute: function () {
      return JSON.stringify({ error: state.cjsError || '',
        port: cjsState ? cjsState.port : 0 })
    },
  })
  ctx.tools.register({
    name: 'probe_http_cjs_close',
    description: '关闭 CommonJS 兄弟文件里起的服务器。',
    parameters: { type: 'object', properties: {} },
    output: {
      schema: { type: 'string' },
      render: function (a, v) { return [{ type: 'text', text: String(v) }] },
    },
    execute: async function () {
      var result = { error: state.cjsError || '', port: cjsState ? cjsState.port : 0 }
      if (cjsState && cjsState.port > 0) {
        await new Promise(function (done) { cjsServer.close(function () { done() }) })
        result.booted = true
      }
      return JSON.stringify(result)
    },
  })

  // ---- [P] CJS 链路里的缺模块错误（dsh-lceda 的真实卡点）：原文必须可读 ----
  state.badCjsError = ''
  try {
    HOST.__dshRequireCjs('plugin:probe-http/http-sibling-bad.cjs')
    state.badCjsError = '(没有抛错，这不正常)'
  } catch (error) {
    state.badCjsError = text(error && error.message)
  }

  // ---- [Q] fs/shim 面缺口自检：列出 dsh-lceda bridge-server 会用到但宿主可能没有的 API ----
  state.shimGaps = []
  try {
    var fsSync2 = req('node:fs')
    var need = ['realpathSync', 'lstatSync', 'unlinkSync', 'mkdtempSync', 'openSync',
                'fstatSync', 'ftruncateSync', 'writeFileSync', 'readFileSync',
                'readdirSync', 'renameSync', 'mkdirSync', 'closeSync', 'constants']
    for (var n = 0; n < need.length; n++) {
      var key = need[n]
      var present = fsSync2[key] !== undefined && fsSync2[key] !== null
      if (!present) state.shimGaps.push(key)
    }
    state.shimGapTypes = {
      openSync: typeof fsSync2.openSync,
      fstatSync: typeof fsSync2.fstatSync,
      constantsType: typeof fsSync2.constants,
    }
  } catch (error) {
    state.shimGapError = text(error && error.message)
  }

  // ---- (g) close ----
  ctx.tools.register({
    name: 'probe_http_close',
    description: '关闭监听服务器。',
    parameters: { type: 'object', properties: {} },
    output: {
      schema: { type: 'string' },
      render: function (a, v) { return [{ type: 'text', text: String(v) }] },
    },
    execute: async function () {
      state.closeCalls += 1
      await new Promise(function (done) { server.close(function () { done() }) })
      return JSON.stringify({ ok: true, closeCalls: state.closeCalls,
        stillListening: server.listening })
    },
  })
}
)DSHHTTP";

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  const std::string home = "/data/local/tmp/http_module_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-http-module";
  cfg.default_workspace_root = home + "/workspace";

  dsh::Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-http-module", "", "", &resp);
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

  const std::string id = "probe-http";
  const std::string dir = home + "/plugins/" + id;
  WriteFile(dir + "/index.js", std::string(kHttpPlugin));
  WriteFile(dir + "/http-sibling.cjs", std::string(kHttpSiblingCjs));
  WriteFile(dir + "/http-sibling-bad.cjs", std::string(kHttpSiblingBadCjs));
  {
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
  }

  std::printf("\n[0] 载入自造插件 %s\n", id.c_str());
  {
    const Json v = value_of(rpc("plugin/load", "{\"id\":\"" + id + "\"}"));
    const bool ok = v.get_bool("ok", false);
    if (!ok) {
      std::printf("    plugin/load 失败: %s\n", v.get_string("error").c_str());
    }
    Check(ok, "plugin/load 成功（node:http / node:net / node:zlib 都能被 require）");
    if (!ok) {
      std::printf("\n=== failures: %d ===\n", g_failures);
      return g_failures;
    }
  }

  // 直接调插件工具：走 PluginHost::InvokePluginTool（与内核分发链同一条实现）。
  auto call_tool = [&](const std::string& name) -> Json {
    std::string text;
    std::string error;
    Status st;
    {
      std::lock_guard<std::mutex> lock(engine.plugin_mutex());
      dsh::pluginhost::PluginHost* host = engine.plugin_host();
      if (host == nullptr) return Json();
      st = host->InvokePluginTool(name, "{}", &text, &error);
    }
    if (!st.ok()) {
      std::printf("    工具 %s 调用失败: %s (%s)\n", name.c_str(), st.message().c_str(),
                  error.c_str());
      Json failure(JsonObject{});
      failure["error"] = Json(error.empty() ? st.message() : error);
      return failure;
    }
    Json parsed;
    if (!Json::Parse(text, &parsed).ok()) {
      std::printf("    工具 %s 返回的不是 JSON: %s\n", name.c_str(), text.c_str());
      return Json();
    }
    return parsed;
  };

  // ------------------------------------------------------------ (a)(k) 启动
  std::printf("\n[a] createServer(...).listen(0, 127.0.0.1)\n");
  Json state = call_tool("probe_http_state");
  const std::int64_t port = state.get_int64("port", 0);
  const std::string host = state.get_string("host");
  const std::string listen_error = state.get_string("listenError");
  std::printf("    实际端口: %lld，host: %s，listenError: %s\n",
              static_cast<long long>(port), host.c_str(), listen_error.c_str());
  Check(port > 0, "server.address().port > 0（真绑定到 OS 分配的端口）");
  Check(listen_error.empty(), "listen 没有抛错");
  Check(host == "127.0.0.1", "address().address 是 127.0.0.1（实测「" + host + "」）");

  const std::string bind_denied = state.get_string("bindDenied");
  std::printf("\n[k] 绑定 0.0.0.0 被拒\n    原因: %s\n", bind_denied.c_str());
  Check(!bind_denied.empty() && bind_denied.find("没有抛错") == std::string::npos,
        "绑定 0.0.0.0 被拒（抛了错，而不是静默改成 loopback）");
  Check(bind_denied.find("回环") != std::string::npos ||
            bind_denied.find("127.") != std::string::npos,
        "拒绝原因写清了「只允许回环地址」");

  if (port <= 0) {
    std::printf("\n=== failures: %d ===\n", g_failures);
    return g_failures;
  }

  // ------------------------------------------- (b)(c)(d)(e) 真 socket 打进来
  std::printf("\n[b/c/d/e] 真 TCP 打 http://127.0.0.1:%lld/probe\n",
              static_cast<long long>(port));
  {
    std::vector<std::pair<std::string, std::string>> headers;
    headers.emplace_back("X-Probe", "probe-http-header");
    const RawHttpResult res = RawHttpRequest(static_cast<std::uint16_t>(port), "GET",
                                             "/probe?from=cpp", headers, std::string());
    std::printf("    status=%d body=\"%s\" elapsed=%lldms\n", res.status, res.body.c_str(),
                res.elapsed_ms);
    Check(res.connected, "TCP 连上了插件的监听端口");
    Check(res.status == 201, "状态码 201（res.writeHead(201) 生效）");
    Check(res.body == "probe-body",
          "正文正好是 handler 写的内容（end 两次只生效一次，实测「" + res.body + "」）");
    Check(HeadOf(res.headers_text, "content-type") == "text/plain",
          "res.writeHead 里的 content-type 头生效");
    Check(HeadOf(res.headers_text, "x-probe-response") == "yes",
          "res.writeHead 里的自定义响应头生效");
    Check(res.body.find("should-be-ignored") == std::string::npos,
          "第二次 res.end 的内容没有出现（只生效一次）");

    Json after = call_tool("probe_http_state");
    const Json* calls = after.find("calls");
    bool saw = false;
    if (calls != nullptr && calls->is_array()) {
      for (const Json& one : calls->array()) {
        if (one.get_string("url") != "/probe?from=cpp") continue;
        saw = true;
        std::printf("    handler 看到: method=%s url=%s x-probe=%s host=%s remote=%s ver=%s\n",
                    one.get_string("method").c_str(), one.get_string("url").c_str(),
                    one.get_string("probeHeader").c_str(), one.get_string("host").c_str(),
                    one.get_string("remoteAddress").c_str(),
                    one.get_string("httpVersion").c_str());
        Check(one.get_string("method") == "GET", "req.method=GET");
        Check(one.get_string("url") == "/probe?from=cpp",
              "req.url 带原始 query（未被解码改写）");
        Check(one.get_string("probeHeader") == "probe-http-header",
              "req.headers 里能读到自定义头（小写键）");
        Check(one.get_string("host").find("127.0.0.1") != std::string::npos,
              "req.headers.host 是回环地址");
        Check(one.get_string("remoteAddress") == "127.0.0.1",
              "req.socket.remoteAddress 是真对端（127.0.0.1）");
        Check(one.get_string("httpVersion") == "1.1", "req.httpVersion=1.1");
        break;
      }
    }
    Check(saw, "handler 真的被调用过（调用记录里有这一条）");
  }

  // ------------------------------------------------------- (f) Promise handler
  std::printf("\n[f] handler 返回 Promise（await 50ms 再 end）\n");
  {
    const RawHttpResult res =
        RawHttpRequest(static_cast<std::uint16_t>(port), "GET", "/slow", {}, std::string());
    std::printf("    status=%d body=\"%s\" elapsed=%lldms\n", res.status, res.body.c_str(),
                res.elapsed_ms);
    Check(res.status == 200 && res.body == "slow-ok",
          "Promise 型 handler 的响应正文正确（内核等到了 settle）");
    Check(res.elapsed_ms >= 50,
          "响应耗时 >= 50ms（真的等到了 await 的 50ms，实测 " +
              std::to_string(res.elapsed_ms) + "ms）");
  }

  // ----------------------------------------------------- [L] 插件内 fetch 自己
  std::printf("\n[L] 插件在自己的工具执行里 fetch 自己的监听端口（不能死锁）\n");
  {
    const Json inline_result = call_tool("probe_http_inline");
    std::printf("    结果: %s\n", inline_result.dump().c_str());
    Check(inline_result.get_bool("ok", false),
          "插件内 fetch 自己的端口成功（内联直通，没有卡在 plugin_mu_ 上）");
    Check(inline_result.get_int64("status", 0) == 201,
          "内联响应的状态码与真 socket 一致（201）");
    Check(inline_result.get_string("body") == "probe-body",
          "内联响应的正文与真 socket 一致（probe-body）");
    Check(inline_result.get_int64("elapsed", 999999) < 5000,
          "耗时远小于超时（实测 " +
              std::to_string(inline_result.get_int64("elapsed", 0)) + "ms，不是 120s 卡死）");
  }

  // -------------------------------------------------- (h)(i)(j)(M) 模块自检
  std::printf("\n[h/i/j/M] node:net.isIP + node:zlib\n");
  {
    const Json modules = call_tool("probe_http_modules");
    std::printf("    %s\n", modules.dump().c_str());
    Check(modules.get_bool("ok", false), "zlib 四个 API 都成功（没有抛错）");
    Check(modules.get_string("gunzip") == kPlain,
          "gunzipSync 解真 gzip 出正确明文（实测「" + modules.get_string("gunzip") + "」）");
    Check(modules.get_string("inflate") == kPlain, "inflateSync 解真 zlib 流出正确明文");
    Check(modules.get_string("deflateRound") == "round-trip", "deflateSync 往返正确");
    Check(modules.get_string("gzipRound") == "round-trip", "gzipSync 往返正确");
    const Json* zstd = modules.find("zstd");
    const bool zstd_threw = zstd != nullptr && zstd->get_bool("threw", false);
    const std::string zstd_message =
        zstd == nullptr ? std::string() : zstd->get_string("message");
    const std::string zstd_code = zstd == nullptr ? std::string() : zstd->get_string("code");
    std::printf("    zstd: threw=%d code=%s message=%s\n", zstd_threw ? 1 : 0,
                zstd_code.c_str(), zstd_message.c_str());
    Check(zstd_threw, "zstdDecompressSync 抛了错（没有静默返回垃圾）");
    Check(zstd_code == "ERR_UNSUPPORTED",
          "错误带 code=ERR_UNSUPPORTED（插件能 catch 并走回退分支）");
    Check(zstd_message.find("不支持") != std::string::npos ||
              zstd_message.find("libzstd") != std::string::npos,
          "错误文本写清了「本平台不支持 zstd」");

    const Json fresh = call_tool("probe_http_state");
    const Json* is_ip = fresh.find("isIP");
    int v4 = -1, v6 = -1, bad = -1, overflow = -1, five = -1;
    if (is_ip != nullptr && is_ip->is_array() && is_ip->array().size() >= 5) {
      v4 = static_cast<int>(is_ip->array()[0].as_double());
      v6 = static_cast<int>(is_ip->array()[1].as_double());
      bad = static_cast<int>(is_ip->array()[2].as_double());
      overflow = static_cast<int>(is_ip->array()[3].as_double());
      five = static_cast<int>(is_ip->array()[4].as_double());
      std::printf("    isIP: 127.0.0.1=%d ::1=%d abc=%d 256.1.1.1=%d 127.0.0.1.1=%d\n", v4, v6,
                  bad, overflow, five);
    }
    Check(v4 == 4, "isIP(127.0.0.1)=4");
    Check(v6 == 6, "isIP(::1)=6");
    Check(bad == 0, "isIP(abc)=0");
    Check(overflow == 0, "isIP(256.1.1.1)=0（段值越界被拒）");
    Check(five == 0, "isIP(127.0.0.1.1)=0（段数不对被拒）");
  }

  // ------------------------------------------------------ (g) close 后端口
  std::printf("\n[g] server.close() 后端口不再接受连接\n");
  {
    const Json closed = call_tool("probe_http_close");
    std::printf("    %s\n", closed.dump().c_str());
    Check(closed.get_bool("ok", false), "close 回调跑完了（Promise 被等到）");
    Check(closed.get_bool("stillListening", true) == false, "close 后 listening=false");
    const RawHttpResult res = RawHttpRequest(static_cast<std::uint16_t>(port), "GET", "/probe",
                                             {}, std::string(), 3000);
    std::printf("    再连一次: connected=%d error=%s\n", res.connected ? 1 : 0,
                res.error.c_str());
    Check(!res.connected, "端口已关闭：再连接失败（实测 " + res.error + "）");
  }

  // ------------------------------- [O] CommonJS 兄弟文件里的 node:http
  // dsh-lceda 的 lib/bridge-server.cjs 就是这种形态（CJS 文件里 require('node:http')，
  // 并用 EventEmitter 的 removeAllListeners 收尾）。这一段必须先 READ 它监听的端口、
  // 用真 TCP 打进去，再调它自己的 close —— 全在 C++ 侧驱动，与真插件同样的路径。
  std::printf("\n[O] CommonJS 兄弟文件（dsh-lceda 的 bridge-server.cjs 那种形态）\n");
  {
    const Json cjs = call_tool("probe_http_cjs_state");
    const std::int64_t cjs_port = cjs.get_int64("port", 0);
    std::printf("    CJS 服务器端口: %lld，错误: %s\n", static_cast<long long>(cjs_port),
                cjs.get_string("error").c_str());
    Check(cjs.get_string("error").empty(), "CJS 兄弟文件载入且 createCjsServer 返回函数");
    Check(cjs_port > 0, "CJS 文件里的 server.listen(0) 真绑定了端口");
    if (cjs_port > 0) {
      const RawHttpResult res = RawHttpRequest(static_cast<std::uint16_t>(cjs_port), "GET",
                                               "/cjs?ping=1", {}, std::string());
      std::printf("    status=%d body=\"%s\" connected=%d error=\"%s\"\n", res.status, res.body.c_str(), res.connected ? 1 : 0, res.error.c_str());
      Check(res.connected && res.status == 200, "CJS 服务器回 200（真响应）");
      Check(res.body.find("\"cjs\":true") != std::string::npos,
            "正文是 CJS handler 写的内容");
    }
    const Json cjs_closed = call_tool("probe_http_cjs_close");
    Check(cjs_closed.get_bool("booted", false), "CJS 服务器的 close(cb) 回调跑完了");
  }

  // --------------- [P] CJS 链路里的缺模块：错误文本必须可读（dsh-lceda 的真实卡点）
  std::printf("\n[P] CommonJS 兄弟文件顶层 require 一个宿主没有的模块\n");
  {
    const Json fresh = call_tool("probe_http_state");
    const std::string text = fresh.get_string("badCjsError");
    std::printf("    错误原文: %s\n", text.c_str());
    Check(!text.empty() && text.find("没有抛错") == std::string::npos,
          "缺模块的 require 抛了错（不是静默成功）");
    Check(text.find("node:vm") != std::string::npos,
          "错误文本点名了缺的模块（实测里含 node:vm）");
  }

  // --------------------------------- [N] 插件卸载后宿主仍然健康
  std::printf("\n[N] 插件卸载后宿主仍然健康\n");
  {
    const Json unloaded = value_of(rpc("plugin/unload", "{\"id\":\"" + id + "\"}"));
    Check(unloaded.get_bool("unloaded", false), "plugin/unload 成功");
    const Json after = rpc("plugin/list", "{}");
    Check(after.find("result") != nullptr, "卸载后内核 RPC 仍可正常分发（宿主没被拖坏）");
  }

  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
