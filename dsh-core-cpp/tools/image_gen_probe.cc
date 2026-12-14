// SPDX-License-Identifier: Apache-2.0
// tools/image_gen_probe.cc —— 真机探针：原生 generate_image 工具 + image 设置命名空间。
//
// 为什么要在模拟器上跑而不是桌面：生图工具走的是内核自己的 net.h 出站通道
// （Android 上是 dlopen BoringSSL 的 TLS、明文则是 POSIX socket），桌面 MSVC 的
// net_win.cc 只做明文；这里要验证的正是「内核能自己发这次请求」。
//
// 覆盖六段断言：
//   [0] settings/describe 里有 image 命名空间，且字段/默认值与注册一致
//       （model/size/timeout_ms 有默认，base_url/api_key/out_dir 默认空）。
//   [A] 未配置 base_url：工具返回可读的一句话（「还没有配置端点」），且不抛——
//       从事件链看 isError=false（工具失败不该中止整轮）。
//   [B] 配置后成功一次：返回「已生成 1 张：<绝对路径>」，文件真的存在，字节数等于
//       b64 解码后的长度、文件头是 PNG 魔数；落盘目录是 <home>/dsh-images。
//   [B2] 上游只回 url：内核自己 GET 下载再落盘，字节数与 PNG 头都对得上。
//   [C] 上游 500：文本里带状态码与上游正文片段。
//   [D] n=2：落 2 个文件（文件名带 -1 / -2 后缀）。
//   [E] 有 api_key：假端点确实收到 Authorization: Bearer <key>。
//
// 驱动方式与 tools/todo_probe.cc 同一套：本进程里起两个假服务（一个 OpenAI 兼容
// 网关发 tool_calls、一个生图端点），真起 Engine，走完整 HTTP 路由
//   session/create -> session/prompt -> （模型发 tool_calls: generate_image）
//   -> tool/result
// 这样断言的是「模型看到的声明 + 内核真的执行 + 回给模型的文本」整条链，而不是
// 直接调 ImageGenTool 绕开装配层。
//
// 用法（NDK 交叉编译，推到模拟器跑；见 tools/build_bridge_probe.ps1 的第五段）：
//   adb push image_gen_probe /data/local/tmp/
//   adb shell chmod 755 /data/local/tmp/image_gen_probe
//   adb shell /data/local/tmp/image_gen_probe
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

#include "dsh/core/bytes.h"
#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"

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

/// 1x1 的合法 PNG（解码后 69 字节）。探针用它当上游返回值：
/// 「字节数与 PNG 头一致」这条断言才能对上真实图片，而不是随便一段 base64。
const char kPixelPngB64[] =
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQ"
    "DwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

std::string ReadFile(const std::string& path) {
  std::ifstream in(path, std::ios::binary);
  if (!in) return std::string();
  return std::string((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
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

/// 请求行里的 {method, target}；解析不出时两者都空。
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

/// 假的 OpenAI 兼容网关：第 1 个请求回 generate_image 的 tool_call，之后回正文收尾
/// （与 todo_probe 的假网关同一节奏）。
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

  /// 每个场景开跑前调一次：tool_args 是本场景要模型写给 generate_image 的参数 JSON。
  void Reset(std::string tool_args) {
    std::lock_guard<std::mutex> lock(mu_);
    tool_args_ = std::move(tool_args);
    bodies_.clear();
    requests_ = 0;
  }

  int requests() const { return requests_.load(); }

  /// 第 index 个请求体（0 基）。[A2] 检查 tools 声明就从这里读。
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
    std::string tool_args;
    {
      std::lock_guard<std::mutex> lock(mu_);
      bodies_.push_back(body);
      tool_args = tool_args_;
    }
    std::string sse;
    if (index == 1) {
      // arguments 必须是**字符串化的 JSON**（OpenAI 协议如此）。
      Json arguments_text(tool_args);
      std::string delta =
          "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,"
          "\"id\":\"call_img_1\",\"type\":\"function\",\"function\":{\"name\":"
          "\"generate_image\",\"arguments\":";
      delta += arguments_text.dump();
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
  std::string tool_args_;
  std::vector<std::string> bodies_;
};

/// 假的生图端点。三模式：200+b64、500、200+url（走下载分支）。
class FakeImageEndpoint final {
 public:
  enum Mode { kOk, kHttp500, kUrl };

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

  void SetMode(Mode mode) {
    std::lock_guard<std::mutex> lock(mu_);
    mode_ = mode;
  }

  /// 最近一次 /images/generations 请求里的 Authorization 头原文；没有则空串。
  std::string last_auth() {
    std::lock_guard<std::mutex> lock(mu_);
    return last_auth_;
  }

  std::string last_target() {
    std::lock_guard<std::mutex> lock(mu_);
    return last_target_;
  }

  std::string last_body() {
    std::lock_guard<std::mutex> lock(mu_);
    return last_body_;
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
    const std::size_t head_end = request.find("\r\n\r\n");
    const std::string head =
        head_end == std::string::npos ? request : request.substr(0, head_end);
    const std::string body =
        head_end == std::string::npos ? std::string() : request.substr(head_end + 4);
    const RequestLine line = ParseRequestLine(head);

    // 取 Authorization 头（注意大小写：内核发的是 "Authorization: "）。
    std::string auth;
    {
      const std::size_t at = head.find("Authorization: ");
      if (at != std::string::npos) {
        const std::size_t line_end = head.find("\r\n", at);
        auth = "Authorization: " + head.substr(at + 15, line_end == std::string::npos
                                                          ? std::string::npos
                                                          : line_end - at - 15);
      }
    }

    Mode mode = kOk;
    {
      std::lock_guard<std::mutex> lock(mu_);
      mode = mode_;
      last_auth_ = auth;
      last_target_ = line.target;
      last_body_ = body;
    }

    if (line.target.rfind("/out/quna-image/v1/images/generations", 0) == 0) {
      if (mode == kHttp500) {
        SendJson(conn.get(), 500, "Internal Server Error",
                 "{\"error\":{\"message\":\"upstream exploded\"}}");
        return;
      }
      if (mode == kUrl) {
        SendJson(conn.get(), 200, "OK",
                 "{\"data\":[{\"url\":\"http://127.0.0.1:" + std::to_string(port_) +
                     "/files/pixel.png\"}]}");
        return;
      }
      // kOk：按请求体里的 n 给 n 条 b64_json。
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
    if (line.target.rfind("/files/pixel.png", 0) == 0) {
      std::string png;
      dsh::Base64Decode(kPixelPngB64, &png);
      std::string resp("HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n");
      resp += "Content-Length: " + std::to_string(png.size()) + "\r\n";
      resp += "Connection: close\r\n\r\n";
      resp += png;
      conn->WriteAll(resp.data(), resp.size());
      conn->Close();
      return;
    }
    SendJson(conn.get(), 404, "Not Found", "{\"error\":\"not found\"}");
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::mutex mu_;
  Mode mode_ = kOk;
  std::string last_auth_;
  std::string last_target_;
  std::string last_body_;
};

/// 轮询等待（session/prompt 跑在 detached 线程上，只能等）。
template <typename Predicate>
bool WaitFor(Predicate done, int timeout_ms) {
  for (int waited = 0; waited < timeout_ms; waited += 20) {
    if (done()) return true;
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  }
  return done();
}

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  FakeImageEndpoint images;
  if (!images.Start()) return 1;
  FakeModelGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假生图端点 127.0.0.1:%u；假模型网关 127.0.0.1:%u\n",
              static_cast<unsigned>(images.port()), static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/image_gen_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-image";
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
    (void)engine.HandleHttp("GET", "/?token=probe-token-image", "", "", &resp);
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
  /// tool/result 里给模型看的那段文本（generate_image 的返回）。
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
  /// tool/result 的 isError（false 表示「工具自己处理了失败，没中止整轮」）。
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
  /// tool/result 的 result 信封（{text, ok, meta}）。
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
  /// 跑一次场景：填 tool_args、建会话、提问，等工具结果落地，回 sessionId。
  auto run_scenario = [&](const std::string& tool_args, const char* user_text) -> std::string {
    gateway.Reset(tool_args);
    const std::string sid = create_session();
    prompt(sid, user_text);
    WaitFor([&] { return gateway.requests() >= 2; }, 30000);
    WaitFor([&] { return event_count(sid, "tool/result") >= 1; }, 30000);
    std::this_thread::sleep_for(std::chrono::milliseconds(300));
    return sid;
  };
  /// 从成功文本的第一行里取绝对路径：「已生成 N 张：<path>（大小）」。
  auto first_path = [](const std::string& text) -> std::string {
    const std::size_t at = text.find("：");
    if (at == std::string::npos) return std::string();
    const std::size_t end = text.find("（", at);
    return text.substr(at + 3, end == std::string::npos ? std::string::npos : end - at - 3);
  };

  // ---------------------------------------------------------------- 0. 设置命名空间
  std::printf("\n[0] settings/describe 里的 image 命名空间\n");
  {
    const Json v = value_of(rpc("settings/describe", "{}"));
    const Json* namespaces = v.find("namespaces");
    Json image;
    if (namespaces != nullptr && namespaces->is_array()) {
      for (const Json& ns : namespaces->array()) {
        if (ns.get_string("ns") == "image") image = ns;
      }
    }
    Check(!image.is_null(), "describe 里有 image 命名空间");
    if (!image.is_null()) {
      const Json* value = image.find("value");
      const Json* schema = image.find("schema");
      Check(value != nullptr && value->get_string("model") == "gpt-image-2.6-sunburst",
            "默认 model = gpt-image-2.6-sunburst");
      Check(value != nullptr && value->get_string("size") == "1024x1024",
            "默认 size = 1024x1024");
      Check(value != nullptr && value->get_string("timeout_ms") == "180000",
            "默认 timeout_ms = 180000");
      Check(value != nullptr && value->get_string("base_url").empty(),
            "默认 base_url 为空（出厂不假设任何端点）");
      Check(value != nullptr && value->get_string("api_key").empty(), "默认 api_key 为空");
      Check(value != nullptr && value->get_string("out_dir").empty(),
            "默认 out_dir 为空（= <home>/dsh-images）");
      if (schema != nullptr) {
        const Json* dict = schema->find("dict");
        Check(dict != nullptr && dict->find("base_url") != nullptr,
              "schema.dict 里有 base_url");
        if (dict != nullptr) {
          const Json* field = dict->find("base_url");
          if (field != nullptr) {
            const std::string desc = field->get_string("description");
            Check(desc.find("不要带尾斜杠") != std::string::npos,
                  "base_url 的描述里写明「不要带尾斜杠」");
          }
        }
      }
    }
  }

  // ---------------------------------------------------------------- A. 未配置端点
  std::printf("\n[A] 未配置 base_url -> 可读提示且不抛\n");
  {
    const std::string sid = run_scenario("{\"prompt\":\"一只赛博朋克风格的猫\"}", "帮我生成一张图");
    const std::string text = tool_text(sid);
    std::printf("    工具文本: %s\n", text.c_str());
    Check(!text.empty(), "模型收到了 generate_image 的结果文本");
    Check(text.find("还没有配置端点") != std::string::npos,
          "文本里是能照着做的一句话（不是空串/英文码）");
    Check(text.find("设置") != std::string::npos && text.find("base_url") != std::string::npos,
          "提示指明了去设置里填 base_url");
    Check(tool_is_error(sid) == false, "isError=false：失败没让整轮报错（工具没抛）");
    Check(tool_result_envelope(sid).get_bool("ok", true) == false,
          "result.ok=false（结构化侧也标了失败）");
  }

  // ---------------------------------------------------------------- A2. tools 声明
  std::printf("\n[A2] 模型请求体里的 tools 声明含 generate_image\n");
  {
    Json parsed;
    const Json* tools = nullptr;
    if (Json::Parse(gateway.body_at(0), &parsed).ok()) tools = parsed.find("tools");
    Json spec;
    if (tools != nullptr && tools->is_array()) {
      for (const Json& entry : tools->array()) {
        const Json* fn = entry.find("function");
        if (fn != nullptr && fn->get_string("name") == "generate_image") spec = entry;
      }
    }
    Check(!spec.is_null(), "tools 数组里有 generate_image");
    if (!spec.is_null()) {
      const Json* fn = spec.find("function");
      const Json* params = fn == nullptr ? nullptr : fn->find("parameters");
      const Json* props = params == nullptr ? nullptr : params->find("properties");
      Check(props != nullptr && props->find("prompt") != nullptr &&
                props->find("prompt")->get_string("type") == "string",
            "prompt 是 string");
      Check(props != nullptr && props->find("n") != nullptr &&
                props->find("n")->get_string("type") == "integer",
            "n 是 integer");
      const Json* fmt = props == nullptr ? nullptr : props->find("output_format");
      const Json* values = fmt == nullptr ? nullptr : fmt->find("enum");
      Check(values != nullptr && values->is_array() && values->array().size() == 3,
            "output_format 的 enum 有三个值");
      if (values != nullptr && values->is_array()) {
        bool has_png = false;
        for (const Json& value : values->array()) {
          if (value.as_string() == "png") has_png = true;
        }
        Check(has_png, "enum 里含 png");
      }
      const Json* required = params == nullptr ? nullptr : params->find("required");
      Check(required != nullptr && required->is_array() && required->array().size() == 1 &&
                required->array().front().as_string() == "prompt",
            "required 只有 prompt");
    }
  }

  // ---------------------------------------------------------------- 1. 配置端点
  std::printf("\n[1] settings/update 填 image namespace\n");
  const std::string base_url =
      "http://127.0.0.1:" + std::to_string(images.port()) + "/out/quna-image/v1";
  {
    JsonObject patch;
    patch.emplace_back("base_url", Json(base_url));
    patch.emplace_back("model", Json(std::string("probe-model")));
    patch.emplace_back("size", Json(std::string("512x512")));
    patch.emplace_back("timeout_ms", Json(std::string("30000")));
    JsonObject args;
    args.emplace_back("ns", Json(std::string("image")));
    args.emplace_back("patch", Json(JsonObject(std::move(patch))));
    const Json v = value_of(rpc("settings/update", Json(JsonObject(std::move(args))).dump()));
    Check(v.get_string("ns") == "image", "settings/update 命中 image namespace");
    const Json* value = v.find("value");
    Check(value != nullptr && value->get_string("base_url") == base_url, "设置里读回 base_url");
    Check(value != nullptr && value->get_string("size") == "512x512", "设置里读回 size");
  }

  // ---------------------------------------------------------------- B. 成功一次
  std::printf("\n[B] 配置后成功生成 1 张\n");
  {
    images.SetMode(FakeImageEndpoint::kOk);
    const std::string sid =
        run_scenario("{\"prompt\":\"一只赛博朋克风格的猫\",\"size\":\"512x512\"}", "配置好了，生成一张");
    const std::string text = tool_text(sid);
    std::printf("    工具文本: %s\n", text.c_str());
    Check(text.find("已生成 1 张：") == 0, "文本以「已生成 1 张：」开头");
    Check(tool_is_error(sid) == false, "isError=false（成功路径）");
    const Json envelope = tool_result_envelope(sid);
    Check(envelope.get_bool("ok", false) == true, "result.ok=true");
    Check(images.last_target() == "/out/quna-image/v1/images/generations",
          "请求路径是 <base_url>/images/generations（没有多余斜杠）");

    const std::string path = first_path(text);
    std::printf("    落盘路径: %s\n", path.c_str());
    Check(!path.empty() && path.front() == '/', "路径是绝对路径");
    Check(path.find(home + "/dsh-images/") == 0, "落盘目录是 <home>/dsh-images（out_dir 留空时）");
    Check(path.size() > 4 && path.substr(path.size() - 4) == ".png", "扩展名是 .png");
    const std::string file = ReadFile(path);
    Check(!file.empty(), "文件真的存在");
    std::string decoded;
    dsh::Base64Decode(kPixelPngB64, &decoded);
    Check(file.size() == decoded.size(),
          "文件字节数 == 上游 b64 解码后的长度（" + std::to_string(file.size()) + " 字节）");
    Check(file.size() > 8 && file.compare(0, 8, "\x89PNG\r\n\x1a\n") == 0,
          "文件头是 PNG 魔数（真的是一张图，不是一段文本）");
    const Json* meta = envelope.find("meta");
    Check(meta != nullptr && meta->get_int64("count", -1) == 1, "meta.count=1");
  }

  // ---------------------------------------------------------------- B2. data[i].url
  std::printf("\n[B2] 上游只回 url -> 内核自己 GET 下载再落盘\n");
  {
    images.SetMode(FakeImageEndpoint::kUrl);
    const std::string sid = run_scenario("{\"prompt\":\"只给个链接\"}", "回 url 的那种也试试");
    const std::string text = tool_text(sid);
    std::printf("    工具文本: %s\n", text.c_str());
    Check(text.find("已生成 1 张：") == 0, "url 分支也成功（返回「已生成 1 张」）");
    const std::string path = first_path(text);
    const std::string file = ReadFile(path);
    std::string decoded;
    dsh::Base64Decode(kPixelPngB64, &decoded);
    Check(file.size() == decoded.size(),
          "下载下来的字节数与假端点给的 PNG 一致（" + std::to_string(file.size()) + " 字节）");
    Check(file.size() > 8 && file.compare(0, 8, "\x89PNG\r\n\x1a\n") == 0,
          "下载到的文件头是 PNG 魔数");
  }

  // ---------------------------------------------------------------- C. 上游 500
  std::printf("\n[C] 上游 500 -> 文本里带状态码\n");
  {
    images.SetMode(FakeImageEndpoint::kHttp500);
    const std::string sid = run_scenario("{\"prompt\":\"随便画点什么\"}", "生成一张看看");
    const std::string text = tool_text(sid);
    std::printf("    工具文本: %s\n", text.c_str());
    Check(text.find("生图失败") != std::string::npos, "文本是「生图失败：…」");
    Check(text.find("500") != std::string::npos, "文本里带上游 HTTP 状态码 500");
    Check(text.find("upstream exploded") != std::string::npos,
          "文本里带上游正文片段（不是只有状态码）");
    Check(tool_is_error(sid) == false, "isError=false：上游 500 也没让整轮报错");
    Check(tool_result_envelope(sid).get_bool("ok", true) == false, "result.ok=false");
  }

  // ---------------------------------------------------------------- D. n=2
  std::printf("\n[D] n=2 -> 落 2 个文件\n");
  {
    images.SetMode(FakeImageEndpoint::kOk);
    const std::string sid = run_scenario("{\"prompt\":\"两张海报\",\"n\":2}", "给我两张");
    const std::string text = tool_text(sid);
    std::printf("    工具文本: %s\n", text.c_str());
    Check(text.find("已生成 2 张") == 0, "文本以「已生成 2 张」开头");
    int paths = 0;
    for (std::size_t pos = 0;;) {
      const std::size_t found = text.find(home + "/dsh-images/", pos);
      if (found == std::string::npos) break;
      ++paths;
      pos = found + 1;
    }
    Check(paths == 2, "文本里出现 2 个绝对路径（实测 " + std::to_string(paths) + "）");
    Check(text.find("-1.png") != std::string::npos, "第一张的文件名带 -1 后缀");
    Check(text.find("-2.png") != std::string::npos, "第二张的文件名带 -2 后缀");
    const Json envelope = tool_result_envelope(sid);
    const Json* meta = envelope.find("meta");
    const Json* files = meta == nullptr ? nullptr : meta->find("files");
    Check(files != nullptr && files->is_array() && files->array().size() == 2,
          "meta.files 里有两个条目");
    if (files != nullptr && files->is_array()) {
      bool both_exist = true;
      for (const Json& one : files->array()) {
        if (ReadFile(one.get_string("path")).empty()) both_exist = false;
      }
      Check(both_exist, "两个文件都真的落到盘上");
    }
  }

  // ---------------------------------------------------------------- E. api_key
  std::printf("\n[E] 有 api_key -> 端点收到 Authorization: Bearer\n");
  {
    images.SetMode(FakeImageEndpoint::kOk);
    {
      JsonObject patch;
      patch.emplace_back("api_key", Json(std::string("probe-key")));
      JsonObject args;
      args.emplace_back("ns", Json(std::string("image")));
      args.emplace_back("patch", Json(JsonObject(std::move(patch))));
      (void)value_of(rpc("settings/update", Json(JsonObject(std::move(args))).dump()));
    }
    const std::string sid = run_scenario("{\"prompt\":\"带密钥的一次\"}", "带密钥试试");
    const std::string text = tool_text(sid);
    Check(text.find("已生成 1 张") == 0, "带 key 时仍然成功");
    const std::string auth = images.last_auth();
    std::printf("    端点收到的头: %s\n", auth.empty() ? "(空)" : auth.c_str());
    Check(auth == "Authorization: Bearer probe-key", "端点收到的正是 Bearer <key>");
  }

  // ---------------------------------------------------------------- 收尾
  images.Stop();
  gateway.Stop();
  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
