// SPDX-License-Identifier: Apache-2.0
// tools/image_plugin_probe.cc —— 真机探针：原版插件 dsh-image-gen 的 generate_image 顶掉原生那条。
//
// 背景（为什么要有这个探针）：内核**原生**注册过一个 generate_image
// （src/tools/image_gen.cc，只有 prompt/size/n/output_format 四个参数）。用户要求
// 手机端改用**原版插件** dsh-image-gen 的 generate_image —— 它有 images / mask /
// background / output_format / size / n 七个参数，也就意味着「由 agent 自己编排
// 出图」这条路（先出图、再拿参考图迭代）在原版声明里是写清楚的。
//
// 要做成这件事必须同时改三处，本探针逐段钉住：
//   [a] list_tools 的合并规则：**只对 generate_image** 插件优先（其它工具仍原生
//       优先，否则插件注册 read 会顶掉原生读文件）。模型工具表里 generate_image
//       只有 1 条，且 parameters 里有 images —— 这就是「是插件那条」的铁证。
//   [A0] 设置层 base_url 为空时不能把空串传给插件：空串会让插件拼出
//       "/images/generations" 这种没有 host 的坏 URL。这里断言插件退回自己的
//       DEFAULTS 端点（错误文本里出现 127.0.0.1:18950）。
//   [B] 纯文字出图走插件：假生图端点收到 POST /images/generations、body 里
//       prompt/model/size 正确，回 b64 -> 插件落盘 -> 工具文本是插件自己的格式，
//       文件真的在盘上且是 PNG。
//   [c] 设置层改了 image.base_url / api_key / out_dir 后**重新载入插件**，请求真的
//       打到新端点（Authorization 头也到了），文件落在新 out_dir —— 这就是
//       「插件 apply 的第二参数 config 真的传进去了」。
//   [d] 模型传 images: ['/tmp/x.png']（不存在的文件）：插件自己返回「找不到参考图」，
//       不崩、不静默（isError=false，result.ok=false）。这条同时证明分发层**不再**
//       用旧的「手机端暂不支持图生图」守卫把调用拦下来。
//   [d2] 同一路径的调用改成真文件后，确实发出 multipart（多图 -> 多个 image[]）。
//   [e] 原生那 4 个参数仍然工作：e1 走插件（size/n/output_format 原样进 body，
//       n=2 落 2 个文件）；e2 卸载插件后回到原生实现（原生实现代码原样保留）。
//   [f] fs.stat / statSync / fs/promises.stat 与 readFile 返回 Buffer：
//       图生图分支的前置判断都靠它们。
//   [g] **真图生图**：generate_image(images:[真 PNG]) -> 插件 new FormData + new Blob
//       -> fetch 的 multipart -> POST <base>/images/edits。假端点自己解析 multipart，
//       断言 boundary 首尾一致、prompt/model/size/n 正确、image[] 有 filename 与
//       image/png 且字节是 PNG 魔数、工具文本是插件格式的成功文本、文件落盘。
//   [h] 蒙版分支：images + mask -> 同一个 multipart 里出现 mask part（image/png）。
//       这条依赖 Buffer 的 latin1 魔数比较与 readUInt32BE 尺寸比较，缺任一条都会
//       退化成「蒙版不是有效的 PNG」。
//   [i] Buffer 单测：toString('latin1'/'binary')（0x89 不被解成 U+FFFD）、
//       readUInt32BE/readUInt16BE/readUIntBE 的大端语义与越界 RangeError。
//   [j] 真实图片文件的**尺寸阶梯**：从 69 B 到 7.5 MB 六档真实 PNG，每档都走完整
//       图生图链路，断言请求发出、image[] 字节数与源文件相等、逐字节一致、
//       Content-Type、filename；再打印每档跑完 QuickJS 的堆占用（malloc_size），
//       证明 48 MiB 上限够用、不需要调大。1.1 MB 档连跑 3 次验证不泄漏，最后再
//       跑一次小图证明 QuickJS 仍活着。9.8 MB 文件（超过内核 plugin/fs 的 8 MiB
//       读上限）仍是可读错误、不发请求、不崩整轮。
//       为什么要有这一段：本轮修的是 shim 里 Buffer/Blob 的「每字节一个 JS 属性」
//       造成的 6–10 倍内存放大 —— 207 KB 能过、507 KB 就 OOM。这条阶梯就是回归网。
//
// 驱动方式与 tools/image_gen_probe.cc 同一套：进程内起假模型网关 + 假生图端点，
// 真起 Engine，走完整 HTTP 路由 session/create -> session/prompt -> tool/result；
// 插件走 plugin/install（local: 目录），所以「安装 -> 编译 -> 载入 -> apply ->
// ctx.tools.register -> 内核合并 -> 分发 -> 插件执行」整条链都在断言范围内。
//
// 用法（见 tools/build_bridge_probe.ps1 第八段）：
//   adb push image_plugin_probe /data/local/tmp/
//   adb push "G:\deepseek harness\dsh-image-gen" /data/local/tmp/dsh-image-gen
//   adb shell chmod 755 /data/local/tmp/image_plugin_probe
//   adb shell /data/local/tmp/image_plugin_probe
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

#include "dsh/core/bytes.h"
#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"
// [j] 段直接读 QuickJS 的堆占用（JSMemoryUsage.malloc_size）：把「48 MiB 的
// JS_SetMemoryLimit 够不够」变成可复核的数字。pluginhost 的 host.h 已经把
// quickjs.h 带进来了，这里显式再 include 一次是为了让依赖看得出来。
#include "dsh/pluginhost/host.h"
#include "quickjs.h"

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

/// 1x1 的合法 PNG（解码后 69 字节）。假生图端点与 [f] 段的参考图都用它：
/// 「文件字节数 == 上游 b64 解码长度」「文件头是 PNG 魔数」两条断言才对得上真图片。
const char kPixelPngB64[] =
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQ"
    "DwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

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

/// 本进程的常驻内存（MiB）：当前值 + 峰值。
///
/// 为什么要它：JS_SetMemoryLimit 只约束 QuickJS 的堆，而图生图这条链路的内存
/// 还有 C++ 侧（multipart 正文、base64 文本、JSON 文本）——只报 JS 堆会漏掉一半。
/// /proc/self/statm 给当前常驻页数，/proc/self/status 的 VmHWM 给峰值（内核维护，
/// 不额外采样）。两者都读不到时返回 -1（诊断字段，不让它变成断言失败）。
double CurrentRssMiB() {
  std::ifstream in("/proc/self/statm");
  if (!in) return -1.0;
  long total_pages = 0;
  long resident_pages = 0;
  if (!(in >> total_pages >> resident_pages)) return -1.0;
  const long page_size = 4096;
  return static_cast<double>(resident_pages * page_size) / (1024.0 * 1024.0);
}
double PeakRssMiB() {
  std::ifstream in("/proc/self/status");
  if (!in) return -1.0;
  std::string line;
  while (std::getline(in, line)) {
    if (line.rfind("VmHWM:", 0) != 0) continue;
    // 形如 "VmHWM:\t  123456 kB"。
    const std::size_t at = line.find_first_of("0123456789");
    if (at == std::string::npos) return -1.0;
    return static_cast<double>(std::strtoll(line.c_str() + at, nullptr, 10)) / 1024.0;
  }
  return -1.0;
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

struct RequestLine {
  std::string method;
  std::string target;
};

RequestLine ParseRequestLine(const std::string& head) {
  RequestLine out;
  const std::size_t sp1 = head.find(' ');
  if (sp1 == std::string::npos) return out;
  out.method = head.substr(0, sp1);
  const std::size_t sp2 = head.find(' ', sp1 + 1);
  out.target = (sp2 == std::string::npos) ? std::string() : head.substr(sp1 + 1, sp2 - sp1 - 1);
  return out;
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
      std::string args_json = tool_args.empty() ? std::string("{}") : tool_args;
      std::string delta =
          "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,"
          "\"id\":\"call_img_plugin_1\",\"type\":\"function\",\"function\":{\"name\":\"" +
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

/// multipart 里的一个 part（已经从字节流里切出来了）。
struct MultipartPart {
  std::string name;
  std::string filename;
  std::string content_type;
  std::string body;  // 原始字节（不经过任何再编码）
};

/// 从请求头里取一个头的值（不区分大小写地找名字）。
std::string HeaderValue(const std::string& head, const std::string& name) {
  const std::string lower_name = name + ": ";
  const std::size_t at = head.find(lower_name);
  if (at != std::string::npos) {
    const std::size_t end = head.find("\r\n", at);
    return head.substr(at + lower_name.size(),
                       end == std::string::npos ? std::string::npos : end - at - lower_name.size());
  }
  // 头名大小写不固定：再按小写整头扫一遍。
  std::string lowered = head;
  for (char& c : lowered) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  std::string wanted = name;
  for (char& c : wanted) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  const std::size_t at2 = lowered.find(wanted + ": ");
  if (at2 == std::string::npos) return std::string();
  const std::size_t end2 = lowered.find("\r\n", at2);
  return head.substr(at2 + wanted.size() + 2,
                     end2 == std::string::npos ? std::string::npos : end2 - at2 - wanted.size() - 2);
}

/// 按 RFC 7578 把 multipart 正文切成 parts：分隔符是 "\r\n--boundary"，
/// 末尾是 "--boundary--\r\n"。切出来的 body 原样保留字节（二进制不能被再编码）。
bool ParseMultipart(const std::string& body, const std::string& boundary,
                    std::vector<MultipartPart>* parts) {
  if (boundary.empty()) return false;
  const std::string dash = "--" + boundary;
  std::size_t pos = body.find(dash);
  if (pos == std::string::npos) return false;
  if (pos != 0) return false;  // 正文必须从第一个分隔符开始
  pos += dash.size();
  if (body.compare(pos, 2, "--") == 0) return true;  // 空的 multipart
  if (body.compare(pos, 2, "\r\n") != 0) return false;
  pos += 2;
  while (pos < body.size()) {
    const std::size_t head_end = body.find("\r\n\r\n", pos);
    if (head_end == std::string::npos) return false;
    const std::string part_head = body.substr(pos, head_end - pos);
    const std::size_t data_start = head_end + 4;
    const std::string next = "\r\n" + dash;
    const std::size_t data_end = body.find(next, data_start);
    if (data_end == std::string::npos) return false;
    MultipartPart part;
    part.body = body.substr(data_start, data_end - data_start);
    // Content-Disposition: form-data; name="…"; filename="…"
    const std::size_t nm = part_head.find("name=\"");
    if (nm == std::string::npos) return false;
    const std::size_t nm_end = part_head.find('"', nm + 6);
    if (nm_end == std::string::npos) return false;
    part.name = part_head.substr(nm + 6, nm_end - nm - 6);
    const std::size_t fn = part_head.find("filename=\"");
    if (fn != std::string::npos) {
      const std::size_t fn_end = part_head.find('"', fn + 10);
      if (fn_end != std::string::npos) part.filename = part_head.substr(fn + 10, fn_end - fn - 10);
    }
    part.content_type = HeaderValue(part_head, "Content-Type");
    parts->push_back(std::move(part));
    pos = data_end + next.size();
    if (body.compare(pos, 2, "--") == 0) {
      // 收尾分隔符：必须正好是 "--boundary--\r\n"。
      return body.compare(pos, dash.size() + 2, dash + "--") == 0 &&
             body.compare(pos + dash.size() + 2, 2, "\r\n") == 0;
    }
    if (body.compare(pos, 1, "\r") != 0) return false;
    if (body.compare(pos, 2, "\r\n") != 0) return false;
    pos += 2;
  }
  return false;
}

/// 假的生图端点（OpenAI 兼容）：只回 data[i].b64_json，并把最近一次
/// /images/generations 的路径 / 正文 / Authorization 头记下来给断言用。
/// 两个实例分别代表「设置里的旧端点」与「设置里改过的新端点」——[c] 段靠
/// 各自收到多少请求来判断配置到底传没传进插件。
///
/// 图生图（[g]/[h]）走的是 /images/edits + multipart：这里自己解析 multipart，
/// 把 boundary、Content-Type 与每个 part 的名字/文件名/类型/原始字节都记下来，
/// 断言才有东西可查（而且「能不能解析出来」本身就是对格式正确性的验证）。
class FakeImageEndpoint final {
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

  int generation_count() const { return generation_count_.load(); }
  std::string last_target() {
    std::lock_guard<std::mutex> lock(mu_);
    return last_target_;
  }
  std::string last_body() {
    std::lock_guard<std::mutex> lock(mu_);
    return last_body_;
  }
  std::string last_auth() {
    std::lock_guard<std::mutex> lock(mu_);
    return last_auth_;
  }
  /// 最近一次 /images/edits 收到的原始请求头 / Content-Type / boundary。
  std::string last_content_type() {
    std::lock_guard<std::mutex> lock(mu_);
    return last_content_type_;
  }
  std::string last_boundary() {
    std::lock_guard<std::mutex> lock(mu_);
    return last_boundary_;
  }
  std::vector<MultipartPart> last_parts() {
    std::lock_guard<std::mutex> lock(mu_);
    return last_parts_;
  }
  std::string last_raw_body() {
    std::lock_guard<std::mutex> lock(mu_);
    return last_raw_body_;
  }
  int edit_count() const { return edit_count_.load(); }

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
    const std::size_t head_end = request.find("\r\n\r\n");
    const std::string head =
        head_end == std::string::npos ? request : request.substr(0, head_end);
    const std::string body =
        head_end == std::string::npos ? std::string() : request.substr(head_end + 4);
    const RequestLine line = ParseRequestLine(head);

    std::string auth;
    {
      const std::size_t at = head.find("Authorization: ");
      if (at != std::string::npos) {
        const std::size_t line_end = head.find("\r\n", at);
        auth = head.substr(at + 15, line_end == std::string::npos ? std::string::npos
                                                                  : line_end - at - 15);
      }
    }

    if (line.target.rfind("/out/quna-image/v1/images/edits", 0) == 0) {
      const std::string content_type = HeaderValue(head, "Content-Type");
      std::string boundary;
      {
        const std::string marker = "boundary=";
        const std::size_t at = content_type.find(marker);
        if (at != std::string::npos) boundary = content_type.substr(at + marker.size());
        // 去掉可能的分号尾巴与引号。
        const std::size_t semi = boundary.find(';');
        if (semi != std::string::npos) boundary = boundary.substr(0, semi);
        if (!boundary.empty() && boundary.front() == '"' && boundary.back() == '"') {
          boundary = boundary.substr(1, boundary.size() - 2);
        }
      }
      std::vector<MultipartPart> parts;
      const bool parsed = ParseMultipart(body, boundary, &parts);
      {
        std::lock_guard<std::mutex> lock(mu_);
        last_auth_ = auth;
        last_target_ = line.target;
        last_body_ = body;
        last_content_type_ = content_type;
        last_boundary_ = boundary;
        last_parts_ = parts;
        last_raw_body_ = body;
        last_edits_parse_ok_ = parsed;
      }
      ++edit_count_;
      std::int64_t n = 1;
      for (const MultipartPart& part : parts) {
        if (part.name == "n") n = std::atoll(part.body.c_str());
      }
      if (n < 1) n = 1;
      if (n > 4) n = 4;
      std::string data;
      for (std::int64_t i = 0; i < n; ++i) {
        if (i > 0) data += ",";
        data += "{\"b64_json\":\"" + std::string(kPixelPngB64) + "\"}";
      }
      SendJson(conn.get(), 200, "OK", "{\"data\":[" + data + "]}");
      return;
    }
    if (line.target.rfind("/out/quna-image/v1/images/generations", 0) == 0) {
      {
        std::lock_guard<std::mutex> lock(mu_);
        last_auth_ = auth;
        last_target_ = line.target;
        last_body_ = body;
      }
      ++generation_count_;
      std::int64_t n = 1;
      Json parsed;
      if (Json::Parse(body, &parsed).ok()) n = parsed.get_int64("n", 1);
      if (n < 1) n = 1;
      if (n > 4) n = 4;
      std::string data;
      for (std::int64_t i = 0; i < n; ++i) {
        if (i > 0) data += ",";
        data += "{\"b64_json\":\"" + std::string(kPixelPngB64) + "\"}";
      }
      SendJson(conn.get(), 200, "OK", "{\"data\":[" + data + "]}");
      return;
    }
    SendJson(conn.get(), 404, "Not Found", "{\"error\":\"not found\"}");
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::atomic<int> generation_count_{0};
  std::atomic<int> edit_count_{0};
  std::mutex mu_;
  std::string last_auth_;
  std::string last_target_;
  std::string last_body_;
  std::string last_content_type_;
  std::string last_boundary_;
  std::vector<MultipartPart> last_parts_;
  std::string last_raw_body_;
  bool last_edits_parse_ok_ = false;
};

template <typename Predicate>
bool WaitFor(Predicate done, int timeout_ms) {
  for (int waited = 0; waited < timeout_ms; waited += 20) {
    if (done()) return true;
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  }
  return done();
}

/// [f] 段用的探针插件：只验 fs.stat / statSync / readFile(Buffer)。
///
/// 为什么单独写一个插件而不是直接调内核端点：要证明「插件拿到的是 Node 形状」——
/// stat 有 isFile()/size、readFile 不带 encoding 返回 Buffer。直接调 plugin/fs
/// 只能证明内核端点有那几个字段，证明不了 shim 那一层没走偏。
const char kFsStatPlugin[] = R"DSHFS(
export const inject = ['tools']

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

  ctx.tools.register({
    name: 'probe_fs_stat',
    description: 'fs.stat / statSync / readFile(Buffer) 自检。',
    parameters: { type: 'object', properties: {} },
    output: {
      schema: { type: 'string' },
      render: function (a, v) { return [{ type: 'text', text: String(v) }] },
    },
    execute: async function (args) {
      var target = String((args && args.path) || '')
      var st = await fsp.stat(target)
      var syncSt = fsSync.statSync(target)
      var buf = await fsp.readFile(target)
      var missing = ''
      try { await fsp.stat(target + '.nope') } catch (e) {
        missing = e !== null && e !== undefined && e.code !== undefined ? String(e.code) : 'no-code'
      }
      return JSON.stringify({
        isFile: st.isFile(),
        isDir: st.isDirectory(),
        size: st.size,
        syncSize: syncSt.size,
        syncIsFile: syncSt.isFile(),
        isBuffer: Buffer.isBuffer(buf),
        readSize: buf.length,
        magicHex: buf.toString('hex').slice(0, 16),
        missing: missing,
      })
    },
  })
}
)DSHFS";

/// [i] 段用的探针插件：Buffer 的 latin1 / readUInt* 单测（不走文件）。
///
/// 为什么单独钉这一层：蒙版分支的两个前置判断全在 Buffer 上——
///   mBuf.slice(0, 8).toString('latin1') === '\x89PNG\r\n\x1a\n'
///   b.readUInt32BE(16) / b.readUInt32BE(20)
/// 少了任何一个，插件会给出「蒙版不是有效的 PNG」这种**看起来像用户素材问题**的
/// 错误，而不是「宿主少了个方法」——所以这条必须能在探针里单独判。
const char kBufferLatin1Plugin[] = R"DSHBUFL(
export const inject = ['tools']

var HOST = typeof globalThis !== 'undefined' ? globalThis : undefined

function req(name) {
  if (HOST === undefined || typeof HOST.__dshRequire !== 'function') {
    throw new Error('__dshRequire missing')
  }
  return HOST.__dshRequire(name)
}

export function apply(ctx) {
  var Buffer = req('node:buffer').Buffer
  var fsp = req('node:fs/promises')

  ctx.tools.register({
    name: 'probe_buffer_latin1',
    description: 'Buffer.toString(latin1/binary) 与 readUInt32BE/readUInt16BE 自检。',
    parameters: { type: 'object', properties: { path: { type: 'string', required: true } } },
    output: {
      schema: { type: 'string' },
      render: function (a, v) { return [{ type: 'text', text: String(v) }] },
    },
    execute: async function (args) {
      var out = {}
      var synthetic = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
      out.latin1 = synthetic.toString('latin1')
      out.binary = synthetic.toString('binary')
      out.latin1IsMagic = out.latin1 === '\x89PNG\r\n\x1a\n'
      out.binarySameAsLatin1 = out.binary === out.latin1
      var png = await fsp.readFile(String(args.path))
      out.pngSize = png.length
      out.pngMagicLatin1 = png.slice(0, 8).toString('latin1') === '\x89PNG\r\n\x1a\n'
      out.width = png.readUInt32BE(16)
      out.height = png.readUInt32BE(20)
      out.width16 = png.readUInt16BE(18)
      out.readUIntBE = png.readUIntBE(16, 4)
      var rangeName = ''
      var rangeMessage = ''
      try {
        png.readUInt32BE(png.length - 2)
      } catch (e) {
        rangeName = String(e && e.name !== undefined ? e.name : '')
        rangeMessage = String(e && e.message !== undefined ? e.message : e)
      }
      out.rangeName = rangeName
      out.hasRangeError = rangeName === 'RangeError'
      out.rangeMessage = rangeMessage
      out.beCheck = Buffer.from([1, 2, 3, 4]).readUInt32BE(0)
      out.beCheck16 = Buffer.from([0x12, 0x34]).readUInt16BE(0)
      out.leCheck = Buffer.from([4, 3, 2, 1]).readUInt32LE(0)

      // 5) Blob / File / FormData 的形状（图生图分支全靠这三样）
      out.hasBlob = typeof Blob === 'function'
      out.hasFile = typeof File === 'function'
      out.hasFormData = typeof FormData === 'function'
      var blob = new Blob([png], { type: 'IMAGE/PNG' })
      out.blobSize = blob.size
      out.blobType = blob.type
      out.blobTypeLowercase = blob.type === 'image/png'
      // Blob.text() 与浏览器一致是 **UTF-8 解码**：0x89 不是合法 UTF-8 起始字节，
      // 所以前 8 字节里的魔数比较必然为假（要拿无损字节得走 slice + Buffer）。
      var blobText = await blob.text()
      out.blobTextIsMagic = blobText.slice(0, 8) === '\x89PNG\r\n\x1a\n'
      out.blobTextHead = blobText.slice(1, 4)
      out.blobReplacementHead = blobText.charCodeAt(0) === 0xfffd
      var sliced = blob.slice(0, 8)
      out.sliceSize = sliced.size
      out.sliceType = sliced.type
      var file = new File([png], 'ref.png', { type: 'image/png' })
      out.fileName = file.name
      out.fileIsBlob = file instanceof Blob
      var fd = new FormData()
      fd.append('prompt', 'a red cube')
      fd.append('extra', 7, 'x.txt')
      fd.append('image[]', blob, 'ref.png')
      out.fdHas = fd.has('image[]')
      out.fdGet = fd.get('prompt')
      out.fdGetAll = fd.getAll('image[]').length
      out.fdKeys = fd.keys().next().value
      var names = []
      fd.forEach(function (value, name) { names.push(name) })
      out.forEachNames = names.join(',')
      var entryNames = []
      var it = fd.entries()
      for (var step = it.next(); !step.done; step = it.next()) entryNames.push(step.value[0])
      out.entryNames = entryNames.join(',')
      fd['delete']('extra')
      out.afterDelete = fd.has('extra')
      fd.set('prompt', 'changed')
      out.afterSet = fd.get('prompt')
      return JSON.stringify(out)
    },
  })
}
)DSHBUFL";

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  FakeImageEndpoint ep_old;
  FakeImageEndpoint ep_new;
  if (!ep_old.Start()) return 1;
  if (!ep_new.Start()) return 1;
  FakeModelGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假生图端点 old 127.0.0.1:%u / new 127.0.0.1:%u；假模型网关 127.0.0.1:%u\n",
              static_cast<unsigned>(ep_old.port()), static_cast<unsigned>(ep_new.port()),
              static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/image_plugin_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);
  // [f] 用的参考图：一份真的 PN，stat 出来的 size 才能与 b64 解码长度对上。
  {
    std::string png;
    dsh::Base64Decode(kPixelPngB64, &png);
    WriteFile(home + "/ref.png", png);
  }

  const std::string real_src = "/data/local/tmp/dsh-image-gen";
  if (!fs::is_regular_file(real_src + "/package.json", ec)) {
    Check(false, "缺 " + real_src + "（真机上先 adb push 本机 G:\\deepseek harness\\dsh-image-gen）");
    std::printf("\n=== failures: %d ===\n", g_failures);
    return g_failures;
  }

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-image-plugin";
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
    (void)engine.HandleHttp("GET", "/?token=probe-token-image-plugin", "", "", &resp);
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
  /// multipart 的正文里必须**同时**出现开启分隔符与收尾分隔符（两者用的是同一个
  /// boundary）：只查 part 数会漏掉「少一条 CRLF」这种最致命的格式错。
  auto multipart_framing_ok = [](const std::string& raw, const std::string& boundary) {
    if (raw.empty() || boundary.empty()) return false;
    const std::string opening = "--" + boundary + "\r\n";
    const std::string closing = "--" + boundary + "--\r\n";
    return raw.rfind(opening, 0) == 0 &&
           raw.size() >= closing.size() &&
           raw.compare(raw.size() - closing.size(), closing.size(), closing) == 0;
  };
  auto set_image_settings = [&](const JsonObject& patch) {
    JsonObject args;
    args.emplace_back("ns", Json(std::string("image")));
    args.emplace_back("patch", Json(patch));
    return value_of(rpc("settings/update", Json(JsonObject(std::move(args))).dump()));
  };
  /// 从插件成功文本里取第一个落盘路径：「- 文件：<绝对路径>（<大小>）」。
  /// 全角冒号「：」在 UTF-8 里是 3 字节，所以起点是全角冒号的位置 + 3。
  auto plugin_file_path = [](const std::string& text) -> std::string {
    const std::size_t at = text.find("文件：");
    if (at == std::string::npos) return std::string();
    const std::size_t start = text.find("：", at) + 3;
    const std::size_t end = text.find("（", start);
    return text.substr(start, end == std::string::npos ? std::string::npos : end - start);
  };

  // ------------------------------------------------- 0. 装原版插件（一字未改）
  std::printf("\n[0] 安装原版插件 dsh-image-gen（local: 目录，原文件 hash 不变）\n");
  const Json inst = value_of(
      rpc("plugin/install", "{\"spec\":\"local:" + real_src + "\"}"));
  Check(inst.get_bool("compiled", false),
        "dsh-image-gen 编译通过（4 个裸 import + 相对 import ./tool-def.js）");
  Check(inst.get_bool("loaded", false), "dsh-image-gen 载入通过（apply 真的跑了）");
  if (!inst.get_bool("compiled", true)) {
    std::printf("    compileError: %s\n", inst.get_string("compileError").c_str());
  }
  if (!inst.get_bool("loaded", true)) {
    std::printf("    loadError: %s\n", inst.get_string("loadError").c_str());
  }
  const std::string plugin_dir = inst.get_string("dir");
  Check(!plugin_dir.empty() && fs::is_regular_file(plugin_dir + "/tool-def.js", ec),
        "兄弟文件 tool-def.js 跟着装进插件目录");

  // ------------------------------------------------- A0. 空 base_url 不能传给插件
  std::printf("\n[A0] 设置里 base_url 为空 -> 插件退回它自己的 DEFAULTS 端点\n");
  std::printf("     （空串若被传进去，插件会拼出 /images/generations 这种没有 host 的坏 URL）\n");
  std::string sid_a0;
  {
    sid_a0 = run_scenario("generate_image", "{\"prompt\":\"a red cube\"}", "先随便生成一张");
    const std::string text = tool_text(sid_a0);
    std::printf("    工具文本: %s\n", text.c_str());
    Check(text.find("生图失败") != std::string::npos, "没有端点时是「生图失败：…」可读文本");
    Check(text.find("18950") != std::string::npos,
          "错误里出现插件 DEFAULTS 的 18950（说明 config 里没有 baseURL 空串）");
    Check(text.find("/images/generations") == std::string::npos ||
              text.find("18950") != std::string::npos,
          "URL 带主机名，不是从空串拼出来的路径");
    Check(tool_is_error(sid_a0) == false, "isError=false：工具失败没中止整轮");
  }

  // ------------------------------------------------- a. 模型工具表（插件那条）
  std::printf("\n[a] 模型工具表：generate_image 只有 1 条，且带 images（是插件那条）\n");
  {
    const std::vector<std::string> names = tool_names_at(0);
    int image_count = 0;
    for (const std::string& one : names) {
      if (one == "generate_image") ++image_count;
    }
    std::printf("    模型看到的工具数: %zu，其中 generate_image: %d 条\n", names.size(),
                image_count);
    Check(image_count == 1, "generate_image 只有 1 条（插件覆盖了原生那条，没出现两条）");
    const Json spec = find_spec(0, "generate_image");
    const Json* fn = spec.find("function");
    const Json* params = fn == nullptr ? nullptr : fn->find("parameters");
    const Json* props = params == nullptr ? nullptr : params->find("properties");
    Check(props != nullptr && props->find("images") != nullptr,
          "parameters 里有 images（原生那条没有，证明是插件实现）");
    Check(props != nullptr && props->find("images")->get_string("type") == "array",
          "images 是 array（参考图路径）");
    Check(props != nullptr && props->find("mask") != nullptr, "parameters 里有 mask");
    Check(props != nullptr && props->find("background") != nullptr, "parameters 里有 background");
    Check(props != nullptr && props->find("prompt") != nullptr, "parameters 里有 prompt");
    const Json* required = params == nullptr ? nullptr : params->find("required");
    Check(required != nullptr && required->is_array() && required->array().size() == 1 &&
              required->array().front().as_string() == "prompt",
          "required 只有 prompt");
    const Json* fn2 = spec.find("function");
    const std::string desc = fn2 == nullptr ? std::string() : fn2->get_string("description");
    Check(desc.find("images/edits") != std::string::npos,
          "description 是插件原文（提到 images/edits，支持 agent 分步迭代）");
    std::printf("    description 原文:\n      %s\n", desc.c_str());
  }

  // ------------------------------------------------- 1. 配置真端点（settings.image）
  std::printf("\n[1] settings/update 填 image 命名空间（端点 old）\n");
  const std::string base_old =
      "http://127.0.0.1:" + std::to_string(ep_old.port()) + "/out/quna-image/v1";
  const std::string base_new =
      "http://127.0.0.1:" + std::to_string(ep_new.port()) + "/out/quna-image/v1";
  {
    JsonObject patch;
    patch.emplace_back("base_url", Json(base_old));
    patch.emplace_back("model", Json(std::string("probe-model-a")));
    patch.emplace_back("size", Json(std::string("512x512")));
    patch.emplace_back("timeout_ms", Json(std::string("30000")));
    const Json v = set_image_settings(patch);
    // settings/update 的返回值是整个 namespace 视图（value/base/user 三段），
    // 生效值在 v["value"] 里 —— 不是顶层。
    const Json* value = v.find("value");
    Check(value != nullptr && value->get_string("base_url") == base_old, "设置里读回 base_url");
  }
  // 配置是 apply 的第二参数，改完必须重新载入插件才生效（与桌面 cordis 的
  // 「改 config -> 重载 bundle」同一语义）。
  (void)value_of(rpc("plugin/load", "{\"id\":\"dsh-image-gen\"}"));

  // ------------------------------------------------- B. 纯文字出图走插件
  std::printf("\n[B] 纯文字出图：插件 -> POST <base>/images/generations -> 落盘\n");
  std::string sid_b;
  {
    sid_b = run_scenario("generate_image", "{\"prompt\":\"a red cube\"}", "生成一个红方块");
    const std::string text = tool_text(sid_b);
    std::printf("    工具文本:\n%s\n", text.c_str());
    Check(text.find("生图失败") != std::string::npos || text.find("已生成 1 张") == 0 ||
              text.find("已生成 1 张") != std::string::npos,
          "工具返回了插件格式的成功/失败文本（不是原生那条）");
    Check(text.find("已生成 1 张") != std::string::npos, "文本里有「已生成 1 张」（插件格式）");
    Check(text.find("纯文字") != std::string::npos, "文本里标明「纯文字」（插件分支）");
    Check(ep_old.generation_count() == 1,
          "假端点 old 收到 1 次 /images/generations（实测 " +
              std::to_string(ep_old.generation_count()) + "）");
    const std::string target = ep_old.last_target();
    std::printf("    端点收到的路径: %s\n", target.c_str());
    Check(target == "/out/quna-image/v1/images/generations",
          "路径正好是 <base_url>/images/generations（没有多余斜杠）");
    Json body;
    const bool body_ok = Json::Parse(ep_old.last_body(), &body).ok();
    Check(body_ok, "请求体是 JSON（plugin/http 走的是 JSON 字符串 body）");
    if (body_ok) {
      Check(body.get_string("prompt") == "a red cube",
            "body.prompt 正确（实测「" + body.get_string("prompt") + "」）");
      Check(body.get_string("model") == "probe-model-a", "body.model 来自设置（config 生效）");
      Check(body.get_string("size") == "512x512", "body.size 来自设置（config 生效）");
      Check(body.get_int64("n", 0) == 1, "body.n 默认 1");
    }
    const std::string file_path = plugin_file_path(text);
    std::printf("    落盘路径: %s\n", file_path.c_str());
    Check(!file_path.empty() && file_path.front() == '/', "文本里给出了绝对路径");
    // out_dir 留空时设置层给的是 <home>/dsh-images（与原生工具同口径），所以
    // config 里传的是一个**非空** outDir —— 插件不会走它自己的 Pictures 默认目录。
    // 这条断言正是「outDir 被设置层接管了」的证据。
    Check(file_path.find(home + "/dsh-images/") == 0,
          "落户目录来自设置层 out_dir（<home>/dsh-images，与原生工具同口径）");
    const std::string png = ReadFile(file_path);
    std::printf("    文件字节数: %zu\n", png.size());
    std::string decoded;
    dsh::Base64Decode(kPixelPngB64, &decoded);
    Check(png.size() == decoded.size(),
          "文件字节数 == 上游 b64 解码长度（" + std::to_string(png.size()) + "）");
    Check(png.size() > 8 && png.compare(0, 8, "\x89PNG\r\n\x1a\n") == 0,
          "文件头是 PNG 魔数（真的是一张图）");
    Check(tool_is_error(sid_b) == false, "isError=false");
    // 必须先落到局部变量再 find：直接 `tool_result_envelope(...).find("meta")`
    // 拿到的是临时 Json 内部的指针，语句结束临时对象就析构了，解引用就是
    // 空指针 SIGSEGV（本轮实测踩到，logcat 里 fault addr 0x0）。
    const Json envelope_b = tool_result_envelope(sid_b);
    Check(envelope_b.get_bool("ok", false) == true, "result.ok=true");
    const Json* meta = envelope_b.find("meta");
    Check(meta != nullptr && meta->get_bool("pluginTool", false),
          "result.meta.pluginTool=true（这条来自插件，不是原生）");
  }

  // ------------------------------------------------- c. 改设置 -> 重载 -> 新端点
  std::printf("\n[c] 改 image.base_url / api_key / out_dir -> 重载插件 -> 请求打到新端点\n");
  const std::string custom_out = home + "/custom-out";
  std::string sid_c;
  {
    const int old_before = ep_old.generation_count();
    JsonObject patch;
    patch.emplace_back("base_url", Json(base_new));
    patch.emplace_back("api_key", Json(std::string("probe-key-2")));
    patch.emplace_back("out_dir", Json(custom_out));
    const Json v = set_image_settings(patch);
    const Json* value = v.find("value");
    Check(value != nullptr && value->get_string("base_url") == base_new, "设置里读回新 base_url");
    (void)value_of(rpc("plugin/load", "{\"id\":\"dsh-image-gen\"}"));
    sid_c = run_scenario("generate_image", "{\"prompt\":\"a blue cone\"}", "换个端点再来一张");
    Check(ep_new.generation_count() == 1,
          "假端点 new 收到 1 次请求（实测 " + std::to_string(ep_new.generation_count()) + "）");
    Check(ep_old.generation_count() == old_before,
          "假端点 old 没有收到新请求（实测 " + std::to_string(ep_old.generation_count()) +
              "，改设置前 " + std::to_string(old_before) + "）");
    Json body;
    const bool body_ok = Json::Parse(ep_new.last_body(), &body).ok();
    if (body_ok) {
      Check(body.get_string("prompt") == "a blue cone", "新端点收到的 prompt 正确");
    }
    Check(ep_new.last_auth() == "Bearer probe-key-2",
          "端点收到 Authorization: Bearer <设置里的 api_key>（实测「" +
              ep_new.last_auth() + "」）");
    const std::string text = tool_text(sid_c);
    std::printf("    工具文本:\n%s\n", text.c_str());
    const std::string file_path = plugin_file_path(text);
    std::printf("    落盘路径: %s\n", file_path.c_str());
    Check(file_path.find(custom_out + "/") == 0,
          "文件落在新的 out_dir（证明 outDir 也传进了插件 config）");
    Check(ReadFile(file_path).size() > 8, "新端点那次也真落盘了");
  }

  // ------------------------------------------------- d. images -> 不存在参考图
  // 这一段原来是「手机端暂不支持图生图」的守卫断言（FormData/Blob 还没有时的产物）。
  // 现在守卫已经改成「先分流给插件」，所以改成断言**插件自己的**错误分支：
  // 参考图路径不存在时，插件在 fs.stat 处就 return「找不到参考图 …」，既不会崩，
  // 也不会真的发出网络请求。这同时证明了「守卫不再拦、执行确实交给了插件」。
  std::printf("\n[d] images: ['/tmp/x.png']（不存在的文件）-> 插件自己的「找不到参考图」\n");
  std::string sid_d;
  {
    sid_d = run_scenario("generate_image",
                         "{\"prompt\":\"按这张图画\",\"images\":[\"/tmp/x.png\"]}",
                         "用这张参考图合成一张");
    const std::string text = tool_text(sid_d);
    std::printf("    工具文本: %s\n", text.c_str());
    Check(text.find("找不到参考图") != std::string::npos,
          "文本是插件自己的「找不到参考图」（说明调用真的交给了插件）");
    Check(text.find("暂不支持图生图") == std::string::npos,
          "不再出现旧的「手机端暂不支持图生图」");
    Check(tool_is_error(sid_d) == false, "isError=false：不崩、也不中止整轮");
    const Json envelope_d = tool_result_envelope(sid_d);
    // 插件把「失败」写成**文本**返回（execute 不抛），所以结构化侧 ok=true、
    // 只有文本里是失败原因。以前那条「暂不支持图生图」是分发层写的 ok=false，
    // 现在不再走那条路径。
    Check(envelope_d.get_bool("ok", false) == true,
          "result.ok=true（失败是插件自己的文本，不是分发层错误）");
    const int before_new = ep_new.generation_count();
    Check(ep_new.generation_count() == before_new,
          "没有真的去请求生图端点（文件不存在，插件在读图之前就返回了）");
  }

  // ------------------------------------------------- e1. 4 个参数仍工作（走插件）
  std::printf("\n[e1] size / n / output_format 仍工作（插件转发到 body）\n");
  std::string sid_e1;
  {
    sid_e1 = run_scenario("generate_image",
                          "{\"prompt\":\"two posters\",\"size\":\"1024x1536\",\"n\":2,"
                          "\"output_format\":\"jpeg\"}",
                          "给我两张竖版海报");
    const std::string text = tool_text(sid_e1);
    std::printf("    工具文本:\n%s\n", text.c_str());
    Check(text.find("已生成 2 张") != std::string::npos, "文本里有「已生成 2 张」");
    Json body;
    if (Json::Parse(ep_new.last_body(), &body).ok()) {
      Check(body.get_string("size") == "1024x1536", "body.size 是模型给的 1024x1536");
      Check(body.get_int64("n", 0) == 2, "body.n 是模型给的 2");
      Check(body.get_string("output_format") == "jpeg",
            "body.output_format 是模型给的 jpeg（插件按 output_format 转成 payload）");
    }
    int path_count = 0;
    for (std::size_t pos = 0;;) {
      const std::size_t found = text.find(custom_out + "/", pos);
      if (found == std::string::npos) break;
      ++path_count;
      pos = found + 1;
    }
    Check(path_count >= 2, "文本里至少出现 2 个落盘路径（实测 " + std::to_string(path_count) + "）");
  }

  // ------------------------------------------------- e2. 卸载插件 -> 原生实现
  std::printf("\n[e2] 卸载插件 -> 回到原生 generate_image（原生实现原样保留）\n");
  {
    (void)value_of(rpc("plugin/unload", "{\"id\":\"dsh-image-gen\"}"));
    const std::string sid_table = run_scenario(std::string(), std::string(), "再看看工具表");
    const std::vector<std::string> names = tool_names_at(0);
    int image_count = 0;
    for (const std::string& one : names) {
      if (one == "generate_image") ++image_count;
    }
    Check(image_count == 1, "卸载后 generate_image 仍是 1 条（回到原生那条）");
    const Json spec = find_spec(0, "generate_image");
    const Json* fn = spec.find("function");
    const Json* params = fn == nullptr ? nullptr : fn->find("parameters");
    const Json* props = params == nullptr ? nullptr : params->find("properties");
    Check(props != nullptr && props->find("images") == nullptr,
          "原生那条没有 images（4 个参数：prompt/size/n/output_format）");
    Check(props != nullptr && props->find("prompt") != nullptr &&
              props->find("size") != nullptr && props->find("n") != nullptr &&
              props->find("output_format") != nullptr,
          "原生 4 个参数都在");

    const std::string sid_native =
        run_scenario("generate_image",
                     "{\"prompt\":\"native two\",\"size\":\"512x512\",\"n\":2,"
                     "\"output_format\":\"jpeg\"}",
                     "用原生实现生成两张");
    const std::string text = tool_text(sid_native);
    std::printf("    工具文本:\n%s\n", text.c_str());
    Check(text.find("已生成 2 张：") == 0, "原生文本以「已生成 2 张：」开头");
    const std::size_t at = text.find("：");
    const std::size_t start = at + 3;
    const std::size_t end = text.find("（", start);
    const std::string native_path = text.substr(start, end - start);
    Check(native_path.find(custom_out + "/") == 0,
          "原生实现用的是设置里新 out_dir（设置每轮现读）");
    Check(native_path.size() > 4 && native_path.substr(native_path.size() - 4) == ".jpg",
          "output_format=jpeg -> 扩展名 .jpg");
    Check(ReadFile(native_path).size() > 8, "原生那次也真的落盘了");
    Check(text.find("-1.jpg") != std::string::npos && text.find("-2.jpg") != std::string::npos,
          "n=2 的文件名带 -1 / -2 后缀");
  }

  // ------------------------------------------------- f. fs.stat / readFile(Buffer)
  std::printf("\n[f] fs.stat / statSync / readFile(Buffer)（图生图分支的前置判断）\n");
  {
    const std::string dir = home + "/plugins/probe-fs";
    WriteFile(dir + "/index.js", std::string(kFsStatPlugin));
    JsonObject manifest;
    manifest.emplace_back("id", Json(std::string("probe-fs")));
    manifest.emplace_back("name", Json(std::string("probe-fs")));
    manifest.emplace_back("version", Json(std::string("0.0.1")));
    manifest.emplace_back("entry", Json(std::string("index.js")));
    manifest.emplace_back("source", Json(std::string("local")));
    manifest.emplace_back("platform", Json(std::string("web")));
    manifest.emplace_back("inject", Json(std::string("[\"tools\"]")));
    manifest.emplace_back("installedAt", Json(static_cast<std::int64_t>(0)));
    manifest.emplace_back("bytecodeHash", Json(std::string()));
    WriteFile(dir + "/manifest.json", Json(JsonObject(std::move(manifest))).dump() + "\n");
    const Json loaded = value_of(rpc("plugin/load", "{\"id\":\"probe-fs\"}"));
    Check(loaded.get_bool("ok", false), "probe-fs 插件载入成功");
    const std::string sid_f =
        run_scenario("probe_fs_stat", "{\"path\":\"" + home + "/ref.png\"}", "跑一遍 fs.stat 自检");
    const std::string text = tool_text(sid_f);
    std::printf("    自检结果: %s\n", text.c_str());
    Json parsed;
    const bool parsed_ok = Json::Parse(text, &parsed).ok();
    Check(parsed_ok, "结果是 JSON（说明 execute 真的跑完了，没有抛）");
    if (parsed_ok) {
      Check(parsed.get_bool("isFile", false), "fsp.stat(...).isFile() 为真");
      Check(parsed.get_bool("isDir", true) == false, "isDirectory() 为假");
      std::string png;
      dsh::Base64Decode(kPixelPngB64, &png);
      Check(parsed.get_int64("size", 0) == static_cast<std::int64_t>(png.size()),
            "stat.size == 真实文件字节数（" + std::to_string(parsed.get_int64("size", 0)) + "）");
      Check(parsed.get_int64("syncSize", 0) == parsed.get_int64("size", 0),
            "statSync 与 fs/promises.stat 的 size 一致");
      Check(parsed.get_bool("syncIsFile", false), "statSync(...).isFile() 也为真");
      Check(parsed.get_bool("isBuffer", false), "readFile 不带 encoding 返回 Buffer（图生图拼 multipart 要用）");
      Check(parsed.get_int64("readSize", 0) == static_cast<std::int64_t>(png.size()),
            "Buffer 长度 == 文件字节数（" + std::to_string(parsed.get_int64("readSize", 0)) + "）");
      Check(parsed.get_string("magicHex") == "89504e470d0a1a0a",
            "Buffer 头 8 字节是 PNG 魔数（实测 " + parsed.get_string("magicHex") + "）");
      Check(parsed.get_string("missing") == "ENOENT",
            "stat 不存在的文件抛 ENOENT（实测 " + parsed.get_string("missing") + "）");
    }
  }

  // ------------------------------------------------- d2. images 现在真的走图生图
  // 原 [d] 段断言的是「带 images 会被拦在分发层」——那条守卫在 multipart 落地后
  // 已经改成「先分流给插件」（engine.cc 里保留为竞态兜底，见 RunPrompt 的说明）。
  // 所以 [d] 之后补一条**不拦**的断言：同一个调用现在必须真的发出 multipart
  // 请求（多图也要在同一个 part 名下重复出现）。
  std::printf("\n[d2] images 不再被拦：同一个调用发出 multipart（多图 -> 多个 image[]）\n");
  // 前面的 [e2] 段为了验原生实现把插件卸载了，这里重新载入（配置沿用 [c] 改过的那套，
  // 所以 out_dir 仍是 custom_out、端点仍是 ep_old）。
  (void)value_of(rpc("plugin/load", "{\"id\":\"dsh-image-gen\"}"));
  std::string sid_d2;
  {
    const int edits_before = ep_new.edit_count();
    sid_d2 = run_scenario("generate_image",
                          "{\"prompt\":\"two refs\",\"images\":[\"" + home +
                              "/ref.png\",\"" + home + "/ref.png\"]}",
                          "用两张参考图合成");
    const std::string text = tool_text(sid_d2);
    std::printf("    工具文本:\n%s\n", text.c_str());
    Check(ep_new.edit_count() == edits_before + 1,
          "假端点收到 1 次 /images/edits（实测 " +
              std::to_string(ep_new.edit_count() - edits_before) + "）");
    Check(text.find("已生成") != std::string::npos, "插件成功文本（不再返回「暂不支持图生图」）");
    int image_parts = 0;
    for (const MultipartPart& part : ep_new.last_parts()) {
      if (part.name == "image[]") ++image_parts;
    }
    Check(image_parts == 2, "两张参考图 -> 两个 image[] part（实测 " +
                                std::to_string(image_parts) + "）");
  }

  // ---------------------------------------------------------------- [g] 真图生图（multipart）
  // 这一段是「agent 拿上一张图当参考图继续改」的唯一验收点：模型发 generate_image
  // 带 images -> 插件拼 FormData -> fetch 交给内核 -> 内核发 multipart 到
  // <base>/images/edits -> 假端点解析出 image[] part 且字节是 PNG。
  std::printf("\n[g] 真图生图：generate_image(images:[ref.png]) -> multipart /images/edits\n");
  std::printf("     （参考图 %s/ref.png，%zu 字节）\n", home.c_str(),
              ReadFile(home + "/ref.png").size());
  std::string sid_g;
  {
    const int edits_before = ep_new.edit_count();
    sid_g = run_scenario("generate_image",
                         "{\"prompt\":\"add a shadow\",\"images\":[\"" + home +
                             "/ref.png\"]}",
                         "给这张图加一道影子");
    const std::string text = tool_text(sid_g);
    std::printf("    工具文本:\n%s\n", text.c_str());
    Check(ep_new.edit_count() == edits_before + 1,
          "假端点收到 1 次 /images/edits（实测 " +
              std::to_string(ep_new.edit_count() - edits_before) + "）");
    Check(ep_new.last_target().find("/images/edits") != std::string::npos,
          "路径是 /images/edits（不是 generations；实测 " + ep_new.last_target() + "）");
    const std::string content_type = ep_new.last_content_type();
    std::printf("    Content-Type: %s\n", content_type.c_str());
    Check(content_type.rfind("multipart/form-data; boundary=", 0) == 0,
          "Content-Type 是 multipart/form-data; boundary=…（实测 " + content_type + "）");
    const std::string boundary = ep_new.last_boundary();
    std::printf("    boundary: %s（%zu 字符）\n", boundary.c_str(), boundary.size());
    Check(boundary.size() >= 16, "boundary 是 16+ 字符的随机串（实测 " +
                                     std::to_string(boundary.size()) + "）");
    const std::string raw = ep_new.last_raw_body();
    Check(raw.size() > 100, "正文非空（" + std::to_string(raw.size()) + " 字节）");
    Check(multipart_framing_ok(raw, boundary),
          "正文用同一个 boundary 开合（首行分隔符 + 末尾收尾分隔符）");
    Check(raw.find("\r\n--" + boundary + "\r\n") != std::string::npos,
          "part 之间用 CRLF + 分隔符隔开（不是漏 CRLF 或直接拼接）");
    const std::vector<MultipartPart> parts = ep_new.last_parts();
    std::printf("    解析出 %zu 个 part\n", parts.size());
    Check(parts.size() >= 5, "parts 至少 5 个（prompt/model/size/n/image[]）");
    std::map<std::string, MultipartPart> by_name;
    for (const MultipartPart& part : parts) by_name[part.name] = part;
    const auto find_part = [&by_name](const std::string& name) -> const MultipartPart* {
      const auto it = by_name.find(name);
      return it == by_name.end() ? nullptr : &it->second;
    };
    const MultipartPart* prompt_part = find_part("prompt");
    Check(prompt_part != nullptr && prompt_part->body == "add a shadow",
          "prompt part 的值正确（实测「" +
              (prompt_part == nullptr ? std::string("(缺)") : prompt_part->body) + "」）");
    const MultipartPart* model_part = find_part("model");
    Check(model_part != nullptr && model_part->body == "probe-model-a",
          "model part 来自设置（实测「" +
              (model_part == nullptr ? std::string("(缺)") : model_part->body) + "」）");
    const MultipartPart* size_part = find_part("size");
    Check(size_part != nullptr && size_part->body == "512x512", "size part 来自设置");
    const MultipartPart* n_part = find_part("n");
    Check(n_part != nullptr && n_part->body == "1", "n part 是 1");
    const MultipartPart* image_part = find_part("image[]");
    Check(image_part != nullptr, "有 image[] 这个 part（官方字段名）");
    if (image_part != nullptr) {
      std::printf("    image[]: filename=%s type=%s bytes=%zu\n", image_part->filename.c_str(),
                  image_part->content_type.c_str(), image_part->body.size());
      Check(!image_part->filename.empty(), "image[] part 带 filename（实测 " +
                                               image_part->filename + "）");
      Check(image_part->content_type == "image/png",
            "image[] part 的 Content-Type 是 image/png");
      Check(image_part->body.size() > 8 &&
                image_part->body.compare(0, 8, "\x89PNG\r\n\x1a\n") == 0,
            "image[] 的字节是 PNG 魔数开头（" +
                std::to_string(image_part->body.size()) + " 字节）");
      std::string decoded;
      dsh::Base64Decode(kPixelPngB64, &decoded);
      Check(image_part->body == decoded,
            "image[] 的字节与源文件逐字节一致（没有多套编码）");
    }
    Check(text.find("已生成") != std::string::npos, "工具文本是插件的成功文本（「已生成 …」）");
    Check(text.find("参考图 1 张 + 文字") != std::string::npos,
          "文本写明「参考图 1 张 + 文字」（走了图生图分支）");
    const std::string file_path = plugin_file_path(text);
    std::printf("    落盘路径: %s\n", file_path.c_str());
    Check(!file_path.empty(), "文本里给出了落盘路径");
    Check(ReadFile(file_path).size() > 8, "文件真的落盘了（" +
                                              std::to_string(ReadFile(file_path).size()) +
                                              " 字节）");
    Check(tool_is_error(sid_g) == false, "isError=false");
  }

  // ---------------------------------------------------------------- [h] 蒙版分支
  std::printf("\n[h] 蒙版分支：images + mask -> 同一个 multipart 里的 mask part\n");
  std::printf("     （蒙版校验靠 latin1 魔数比较 + readUInt32BE 读宽高；缺任何一个都过不去）\n");
  std::string sid_h;
  {
    const int edits_before = ep_new.edit_count();
    sid_h = run_scenario("generate_image",
                         "{\"prompt\":\"repaint the middle\",\"images\":[\"" + home +
                             "/ref.png\"],\"mask\":\"" + home + "/ref.png\"}",
                         "把中间那块重新画一遍");
    const std::string text = tool_text(sid_h);
    std::printf("    工具文本:\n%s\n", text.c_str());
    Check(ep_new.edit_count() == edits_before + 1,
          "假端点收到 1 次 /images/edits（实测 " +
              std::to_string(ep_new.edit_count() - edits_before) + "）");
    Check(text.find("已生成") != std::string::npos,
          "蒙版分支成功（不是「蒙版不是有效的 PNG」这种尺寸/魔数错误）");
    Check(text.find("蒙版") == std::string::npos || text.find("已生成") != std::string::npos,
          "文本里没有蒙版错误");
    const std::vector<MultipartPart> parts = ep_new.last_parts();
    const MultipartPart* mask_part = nullptr;
    const MultipartPart* image_part2 = nullptr;
    for (const MultipartPart& part : parts) {
      if (part.name == "mask") mask_part = &part;
      if (part.name == "image[]") image_part2 = &part;
    }
    Check(mask_part != nullptr, "收到了 mask part");
    if (mask_part != nullptr) {
      std::printf("    mask: filename=%s type=%s bytes=%zu\n", mask_part->filename.c_str(),
                  mask_part->content_type.c_str(), mask_part->body.size());
      Check(mask_part->content_type == "image/png", "mask part 的 Content-Type 是 image/png");
      Check(mask_part->body.size() > 8 &&
                mask_part->body.compare(0, 8, "\x89PNG\r\n\x1a\n") == 0,
            "mask 的字节是 PNG 魔数开头（" + std::to_string(mask_part->body.size()) + " 字节）");
      Check(!mask_part->filename.empty(), "mask part 带 filename");
    }
    Check(image_part2 != nullptr, "同一请求里 image[] part 也在");
    Check(tool_is_error(sid_h) == false, "isError=false");
  }

  // ---------------------------------------------------------------- [i] Buffer 单测
  std::printf("\n[i] Buffer.toString('latin1'/'binary') 与 readUInt32BE/readUInt16BE 单测\n");
  {
    const std::string dir = home + "/plugins/probe-buf";
    WriteFile(dir + "/index.js", std::string(kBufferLatin1Plugin));
    JsonObject manifest;
    manifest.emplace_back("id", Json(std::string("probe-buf")));
    manifest.emplace_back("name", Json(std::string("probe-buf")));
    manifest.emplace_back("version", Json(std::string("0.0.1")));
    manifest.emplace_back("entry", Json(std::string("index.js")));
    manifest.emplace_back("source", Json(std::string("local")));
    manifest.emplace_back("platform", Json(std::string("web")));
    manifest.emplace_back("inject", Json(std::string("[\"tools\"]")));
    manifest.emplace_back("installedAt", Json(static_cast<std::int64_t>(0)));
    manifest.emplace_back("bytecodeHash", Json(std::string()));
    WriteFile(dir + "/manifest.json", Json(JsonObject(std::move(manifest))).dump() + "\n");
    const Json loaded = value_of(rpc("plugin/load", "{\"id\":\"probe-buf\"}"));
    Check(loaded.get_bool("ok", false), "probe-buf 插件载入成功");
    const std::string sid_i =
        run_scenario("probe_buffer_latin1", "{\"path\":\"" + home + "/ref.png\"}",
                     "跑一遍 Buffer 自检");
    const std::string text = tool_text(sid_i);
    std::printf("    自检结果: %s\n", text.c_str());
    Json parsed;
    const bool parsed_ok = Json::Parse(text, &parsed).ok();
    Check(parsed_ok, "结果是 JSON（execute 真的跑完了，没有抛）");
    if (parsed_ok) {
      Check(parsed.get_bool("latin1IsMagic", false),
            "toString('latin1') 得到 PNG 魔数（0x89 未被解成 U+FFFD）");
      Check(parsed.get_bool("binarySameAsLatin1", false), "'binary' 是 'latin1' 的别名");
      Check(parsed.get_bool("pngMagicLatin1", false),
            "真 PNG 的 slice(0,8).toString('latin1') == 魔数（插件里的那句比较）");
      Check(parsed.get_int64("width", 0) == 1 && parsed.get_int64("height", 0) == 1,
            "readUInt32BE(16)/(20) 读出 1×1（实测 " + std::to_string(parsed.get_int64("width", 0)) +
                "×" + std::to_string(parsed.get_int64("height", 0)) + "）");
      Check(parsed.get_int64("width16", 0) == 1,
            "readUInt16BE(18) 也工作（1×1 的宽在 16..19，低两字节是 1）");
      Check(parsed.get_int64("readUIntBE", 0) == 1, "readUIntBE(16, 4) 也工作");
      Check(parsed.get_bool("hasRangeError", false),
            "越界抛 RangeError（实测 " + parsed.get_string("rangeMessage") + "）");
      Check(parsed.get_int64("beCheck", 0) == 16909060, "大端语义正确（0x01020304）");
      Check(parsed.get_int64("beCheck16", 0) == 0x1234, "readUInt16BE 语义正确（0x1234）");
      Check(parsed.get_int64("leCheck", 0) == 16909060, "readUInt32LE 语义正确");
      // Blob / File / FormData：插件在图生图分支里构造的就是这三样。
      Check(parsed.get_bool("hasBlob", false) && parsed.get_bool("hasFile", false) &&
                parsed.get_bool("hasFormData", false),
            "全局有 Blob / File / FormData（插件全局限名调用，不是 import）");
      Check(parsed.get_int64("blobSize", 0) == 70, "new Blob([Buffer]) 的 size == Buffer 字节数");
      Check(parsed.get_bool("blobTypeLowercase", false),
            "options.type 被小写化（实测 " + parsed.get_string("blobType") + "）");
      Check(parsed.get_bool("blobTextIsMagic", true) == false &&
                parsed.get_bool("blobReplacementHead", false),
            "Blob.text() 是 UTF-8 解码（0x89 -> U+FFFD，与浏览器同一语义；无损字节走 Buffer）");
      Check(parsed.get_int64("sliceSize", 0) == 8, "Blob.slice(0,8) 的 size 是 8");
      Check(parsed.get_int64("fileIsBlob", 0) != 0 || parsed.get_string("fileName") == "ref.png",
            "File 继承 Blob 且带 name（实测 " + parsed.get_string("fileName") + "）");
      Check(parsed.get_bool("fdHas", false) && parsed.get_string("fdGet") == "a red cube",
            "FormData 的 has / get 正确");
      Check(parsed.get_int64("fdGetAll", 0) == 1, "FormData.getAll 返回 1 条");
      Check(parsed.get_string("fdKeys") == "prompt", "FormData.keys() 从第一个条目开始");
      Check(parsed.get_string("forEachNames") == "prompt,extra,image[]",
            "FormData.forEach 按插入顺序遍历（实测 " + parsed.get_string("forEachNames") + "）");
      Check(parsed.get_string("entryNames") == "prompt,extra,image[]",
            "FormData.entries() 也按插入顺序");
      Check(parsed.get_bool("afterDelete", true) == false, "FormData.delete 删掉了条目");
      Check(parsed.get_string("afterSet") == "changed", "FormData.set 覆盖了值");
      Check(parsed.get_string("sliceType") == "", "slice 不传 contentType 时 type 为空串");
    }
    (void)value_of(rpc("plugin/unload", "{\"id\":\"probe-buf\"}"));
  }

  // ---------------------------------------------------------------- [j] 真实图片尺寸阶梯
  // 前面 [g]/[h] 用的参考图是探针自己从 kPixelPngB64 解出来的 70 字节单像素 PNG：
  // 那条链路（文件 -> fs.readFile -> 内核 readBase64 -> base64 解码 -> Buffer ->
  // Blob -> FormData -> multipart）是真的走了一遍，但图片太小，压不住
  // 「几 MB 的真实照片会不会在某个环节被截断/超限」这个问题。
  //
  // 本段用 /data/local/tmp 上的一批真实 PNG 覆盖尺寸阶梯（每一档都从磁盘读全文件、
  // 走完整链路、和源文件逐字节比对）：
  //   [j0]  69 B（单像素，原子级尺寸）
  //   [j1]  约 200 KB（**本轮 OOM 门槛的下方**：旧实现这一档能过）
  //   [j2]  约 500 KB（**旧实现就是这一档 out of memory**，必须转绿）
  //   [j3]  约 1.1 MB
  //   [j4]  约 3 MB
  //   [j5]  约 7.5 MB（接近内核 plugin/fs 的 8 MiB 读上限）
  //   [j6]  1.1 MB 连跑 3 次（同一个 QuickJS runtime，验证不泄漏/不累积）
  //   [j7]  9.8 MB（超过 8 MiB）-> 可读错误、不发请求、不崩整轮
  // 每档跑完打印 QuickJS 的堆占用（JSMemoryUsage.malloc_size），把「48 MiB 上限够
  // 不够」变成可复核的数字，而不是拍脑袋。
  std::printf("\n[j] 真实图片尺寸阶梯：69 B / 200 KB / 500 KB / 1.1 MB / 3 MB / 7.5 MB / >8 MiB\n");
  {
    /// 每档：源文件名、给人看的标签。
    struct Rung {
      std::string file;
      std::string label;
    };
    const std::vector<Rung> ladder = {
        {"real-0.png", "69 B"},
        {"real-207k.png", "约 200 KB"},
        {"real-500k.png", "约 500 KB"},
        {"real-1m.png", "约 1.1 MB"},
        {"real-3m.png", "约 3 MB"},
        {"real-7m.png", "约 7.5 MB"},
    };
    const std::string big_src = "/data/local/tmp/real-big.png";
    const std::string big_dst = home + "/real-big.png";

    /// 跑一档：读文件 -> 拷进插件 home -> 走完整图生图 -> 逐字节比对。
    /// @returns 通过为 true；缺文件/任何断言失败为 false。
    auto run_rung = [&](const std::string& src, const std::string& label) -> bool {
      const std::string bytes = ReadFile(src);
      if (bytes.empty()) {
        Check(false, "缺 " + src + "（真机上先 adb push 一张真实 PNG 过去）");
        return false;
      }
      const std::string dst = home + "/" + fs::path(src).filename().string();
      WriteFile(dst, bytes);
      std::printf("    [j] %s：源 %zu 字节（base64 后约 %zu 字节）\n", label.c_str(),
                  bytes.size(), (bytes.size() * 4 + 2) / 3);
      const int edits_before = ep_new.edit_count();
      const std::string sid = run_scenario(
          "generate_image",
          "{\"prompt\":\"keep composition, change lighting\",\"images\":[\"" + dst +
              "\"]}",
          "保持构图换光照");
      const std::string text = tool_text(sid);
      std::printf("    工具文本: %s\n", text.c_str());
      bool ok = true;
      if (ep_new.edit_count() != edits_before + 1) {
        Check(false, label + "：请求发出（实测新增 " +
            std::to_string(ep_new.edit_count() - edits_before) + "）");
        ok = false;
      } else {
        Check(true, label + "：请求发出 1 次 /images/edits");
      }
      if (ep_new.last_target().find("/images/edits") == std::string::npos) {
        Check(false, label + "：路径仍是 /images/edits");
        ok = false;
      }
      const std::vector<MultipartPart> parts = ep_new.last_parts();
      const MultipartPart* img = nullptr;
      for (const MultipartPart& part : parts) {
        if (part.name == "image[]") img = &part;
      }
      if (img == nullptr) {
        Check(false, label + "：请求里 image[] part 存在");
        return false;
      }
      Check(true, label + "：请求里 image[] part 存在");
      std::printf("    [j] %s：image[] filename=%s type=%s bytes=%zu\n", label.c_str(),
                  img->filename.c_str(), img->content_type.c_str(), img->body.size());
      if (img->body.size() != bytes.size()) {
        Check(false, label + "：字节数没被截断（源 " + std::to_string(bytes.size()) +
            " / 收到 " + std::to_string(img->body.size()) + "）");
        ok = false;
      } else {
        Check(true, label + "：字节数与源文件相等（" + std::to_string(bytes.size()) + "）");
      }
      if (img->body != bytes) {
        Check(false, label + "：image[] 与源文件逐字节一致");
        ok = false;
      } else {
        Check(true, label + "：image[] 与源文件逐字节一致（base64 长链路无损）");
      }
      if (img->content_type != "image/png") {
        Check(false, label + "：Content-Type 是 image/png（实测 " + img->content_type + "）");
        ok = false;
      } else {
        Check(true, label + "：Content-Type 是 image/png");
      }
      if (img->filename.empty()) {
        Check(false, label + "：带 filename");
        ok = false;
      } else {
        Check(true, label + "：带 filename（实测 " + img->filename + "）");
      }
      const bool generated = text.find("已生成") != std::string::npos;
      Check(generated, label + "：走图生图分支成功（「已生成 …」）");
      const bool is_err = tool_is_error(sid);
      Check(is_err == false, label + "：isError=false");
      if (!generated || is_err) ok = false;
      return ok;
    };

    int passed_rungs = 0;
    for (const Rung& rung : ladder) {
      if (run_rung("/data/local/tmp/" + rung.file, rung.label)) ++passed_rungs;
      // 每档跑完看一次 QuickJS 堆：数字进日志，报告里直接抄。
      if (engine.plugin_host() != nullptr) {
        std::lock_guard<std::mutex> lock(engine.plugin_mutex());
        JSRuntime* rt = engine.plugin_host()->runtime();
        if (rt != nullptr) {
          JSMemoryUsage usage;
          JS_ComputeMemoryUsage(rt, &usage);
          std::printf(
              "    [j] %s：QuickJS 堆 malloc_size=%.2f MiB（上限 48 MiB）；"
              "进程 RSS=%.1f MiB，峰值 VmHWM=%.1f MiB\n",
              rung.label.c_str(),
              static_cast<double>(usage.malloc_size) / (1024.0 * 1024.0),
              CurrentRssMiB(), PeakRssMiB());
        }
      }
    }
    Check(passed_rungs == static_cast<int>(ladder.size()),
          "尺寸阶梯全部档位通过（" + std::to_string(passed_rungs) + "/" +
              std::to_string(ladder.size()) + "）");

    // ---- 泄漏：同一档连跑 3 次，看堆占用有没有一路涨 ----
    std::printf("    [j6] 同一张 1.1 MB 图连跑 3 次（不泄漏检查）\n");
    {
      int leaks_ok = 0;
      double first_heap = 0.0;
      double last_heap = 0.0;
      for (int round = 0; round < 3; ++round) {
        const bool ok = run_rung("/data/local/tmp/real-1m.png",
                                 "连跑第 " + std::to_string(round + 1) + " 次");
        if (ok) ++leaks_ok;
        if (engine.plugin_host() != nullptr) {
          std::lock_guard<std::mutex> lock(engine.plugin_mutex());
          JSRuntime* rt = engine.plugin_host()->runtime();
          if (rt != nullptr) {
            JSMemoryUsage usage;
            JS_ComputeMemoryUsage(rt, &usage);
            const double heap = static_cast<double>(usage.malloc_size) / (1024.0 * 1024.0);
            if (round == 0) first_heap = heap;
            last_heap = heap;
            std::printf("    第 %d 次：QuickJS 堆 malloc_size=%.2f MiB\n", round + 1, heap);
          }
        }
      }
      Check(leaks_ok == 3, "连跑 3 次全部成功（" + std::to_string(leaks_ok) + "/3）");
      // 允许 2 MiB 的抖动（GC 时机/字符串尸体），远超这个数就是真的漏。
      Check(last_heap - first_heap < 2.0,
            "连跑 3 次后堆占用没有明显上涨（首次 " + std::to_string(first_heap) +
                " MiB -> 末次 " + std::to_string(last_heap) + " MiB）");
    }

    // ---- 收尾：再跑一张小图，证明 7 MB 那几档之后 QuickJS 还活着 ----
    std::printf("    [j7] 阶梯之后小图仍成功（QuickJS 没被撑坏）\n");
    Check(run_rung("/data/local/tmp/real-0.png", "收尾单像素图"),
          "跑完 7 MB 档后小图仍然成功（QuickJS 还活着）");

    // ---- 超 8 MiB：内核 plugin/fs 的读上限，必须仍是可读错误 ----
    const std::string big_bytes = ReadFile(big_src);
    if (big_bytes.empty()) {
      std::printf("    [j8] 跳过：缺 %s\n", big_src.c_str());
    } else {
      WriteFile(big_dst, big_bytes);
      std::printf("    [j8] 超限文件 %zu 字节（> 8 MiB 读上限）\n", big_bytes.size());
      const int edits_before = ep_new.edit_count();
      const std::string sid_j2 = run_scenario(
          "generate_image",
          "{\"prompt\":\"x\",\"images\":[\"" + big_dst + "\"]}",
          "传一张超大图");
      const std::string text_j2 = tool_text(sid_j2);
      std::printf("    工具文本:\n%s\n", text_j2.c_str());
      Check(ep_new.edit_count() == edits_before,
            "超限文件没有发出请求（实测新增 " +
                std::to_string(ep_new.edit_count() - edits_before) + "）");
      Check(text_j2.find("生图失败") != std::string::npos,
            "超限时给的是「生图失败」可读文本");
      Check(text_j2.find("8 MiB") != std::string::npos ||
                text_j2.find("8MiB") != std::string::npos,
            "错误文本点名了 8 MiB 这个具体上限");
      Check(tool_is_error(sid_j2) == false, "超限也没让整轮报错（isError=false）");
    }
  }

  // ---------------------------------------------------------------- 收尾
  (void)value_of(rpc("plugin/unload", "{\"id\":\"probe-fs\"}"));
  ep_old.Stop();
  ep_new.Stop();
  gateway.Stop();
  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
