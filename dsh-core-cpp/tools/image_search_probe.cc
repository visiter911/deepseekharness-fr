// SPDX-License-Identifier: Apache-2.0
// tools/image_search_probe.cc -- 真机探针：image_search 的请求体与响应映射。
//
// 官方文档 https://api-docs.deepseek.com/zh-cn/guides/search 的搜图章节逐条核对：
//   text_to_image : type(必) query(必) count ori_question localization need_content;
//                   **不接受 image**（传了服务端回 400）
//   image_to_image: image(必, url|base64 二选一) query(可选) region(可选)
//   响应 results[].image{originurl?, image_alt, url?, thumbnail_url?}
//
// 假网关同时扮演 LLM 网关与 DeepSeek Search API，按请求体里的 type 分别回文本/图片结果，
// 并把收到的 body 原样记下来给断言用。
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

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

struct Recorded {
  std::string path;
  std::string body;
};

/// 假网关：LLM + DeepSeek Search API。
class Gateway {
 public:
  bool Start() {
    Status st = dsh::Listen("127.0.0.1", 0, 16, &listener_);
    if (!st.ok()) return false;
    port_ = listener_->Port();
    thread_ = std::thread([this]() { Run(); });
    return true;
  }
  void Stop() {
    stopping_.store(true);
    if (listener_ != nullptr) listener_->Close();
    if (thread_.joinable()) thread_.join();
  }
  std::uint16_t port() const { return port_; }

  std::string first_body(const std::string& path_contains) {
    std::lock_guard<std::mutex> lock(mu_);
    for (const Recorded& r : requests_) {
      if (r.path.find(path_contains) != std::string::npos) return r.body;
    }
    return std::string();
  }
  int count_of(const std::string& path_contains) {
    std::lock_guard<std::mutex> lock(mu_);
    int n = 0;
    for (const Recorded& r : requests_) {
      if (r.path.find(path_contains) != std::string::npos) ++n;
    }
    return n;
  }
  std::string all_paths() {
    std::lock_guard<std::mutex> lock(mu_);
    std::string out;
    for (const Recorded& r : requests_) { if (!out.empty()) out += " | "; out += r.path; }
    return out;
  }
  int llm_requests() const { return llm_requests_.load(); }

  void reset(const std::string& tool_args) {
    {
      std::lock_guard<std::mutex> lock(mu_);
      tool_args_ = tool_args;
      requests_.clear();
    }
    llm_requests_ = 0;
    tool_emitted_.store(false);
  }

  void set_tools(const Json& tools) {
    std::lock_guard<std::mutex> lock(mu_);
    tools_ = tools;
  }
  Json tools() {
    std::lock_guard<std::mutex> lock(mu_);
    return tools_;
  }

 private:
  void Run() {
    while (!stopping_.load()) {
      std::unique_ptr<Connection> conn;
      const Status st = listener_->Accept(100, &conn);
      if (!st.ok() || conn == nullptr) continue;
      Handle(std::move(conn));
    }
  }
  static void Send(Connection* conn, const char* head, const std::string& body, bool) {
    std::string resp(head);
    resp += "Content-Length: " + std::to_string(body.size()) +
            "\r\nConnection: close\r\n\r\n";
    resp += body;
    conn->WriteAll(resp.data(), resp.size());
    conn->Close();
  }

  void Handle(std::unique_ptr<Connection> conn) {
    std::string req;
    char buf[4096];
    std::size_t content_length = 0;
    bool have_head = false;
    for (;;) {
      std::size_t n = 0;
      if (!conn->ReadSome(buf, sizeof buf, &n).ok() || n == 0) break;
      req.append(buf, n);
      if (!have_head) {
        const std::size_t at = req.find("\r\n\r\n");
        if (at == std::string::npos) continue;
        have_head = true;
        const std::size_t cl = req.find("Content-Length: ");
        if (cl != std::string::npos && cl < at) content_length = std::strtoul(req.c_str() + cl + 16, nullptr, 10);
      }
      if (have_head && req.size() >= req.find("\r\n\r\n") + 4 + content_length) break;
    }
    const std::size_t path_end = req.find(' ', 5);
    const std::string path = req.substr(5, path_end == std::string::npos ? std::string::npos
                                                                        : path_end - 5);
    const std::size_t color = req.find("\r\n\r\n");
    const std::string body = color == std::string::npos ? std::string() : req.substr(color + 4);
    {
      std::lock_guard<std::mutex> lock(mu_);
      requests_.push_back(Recorded{path, body});
    }
    if (path.find("/chat/completions") != std::string::npos) {
      HandleLlm(&*conn, body);
    } else if (path.find("/search") != std::string::npos) {
      HandleSearch(&*conn, body);
    } else {
      Send(&*conn, "HTTP/1.1 404 Not Found\r\n", "{}", false);
    }
  }

  /// LLM：第一次调用把 tool_args_ 当成 image_search 的实参发 tool_call，之后回 done。
  void HandleLlm(Connection* conn, const std::string& body) {
    const int index = ++llm_requests_;
    // 把第一次请求里的 tools 记下来（用于断言声明面）。
    if (index == 1) {
      Json parsed;
      if (Json::Parse(body, &parsed).ok()) {
        if (const Json* tools = parsed.find("tools"); tools != nullptr) set_tools(*tools);
      }
    }

     // 只在「还没出现过 tool 消息」的请求上发 tool_call：标题线程的请求没有 tools 上下文，
    // 而主回合拿到 tool 结果后消息里会出现 role=tool，那时就不再重复。
    bool emit_tool = false;
    bool saw_tool_msg = false;
    {
      Json parsed;
      if (Json::Parse(body, &parsed).ok()) {
        const Json* msgs = parsed.find("messages");
        if (msgs != nullptr && msgs->is_array()) {
          for (const Json& m : msgs->array()) {
            if (m.get_string("role") == "tool") { saw_tool_msg = true; break; }
          }
        }
      }
    }
    std::string args_local;
    { std::lock_guard<std::mutex> lock(mu_); args_local = tool_args_; }
    if (!saw_tool_msg && !args_local.empty()) emit_tool = true;
    std::string sse;
    if (emit_tool) {
       std::string delta = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{";
       delta += "\"index\":0,\"id\":\"call_img_1\",\"type\":\"function\",";
       delta += "\"function\":{\"name\":\"image_search\",\"arguments\":";
       delta += Json(args_local).dump();
       delta += "}}]},\"finish_reason\":null}]}";
       sse += "data: " + delta + "\n\n";
      sse += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n";
    } else {
      sse += "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"done\"},";
      sse += "\"finish_reason\":null}]}\n\n";
      sse += "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
    }
    sse += "data: [DONE]\n\n";
    Send(conn, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n", sse, true);
  }

  /// Search API：按请求体 type 回文本结果或图片结果。
  void HandleSearch(Connection* conn, const std::string& body) {
    Json parsed;
    const bool ok = Json::Parse(body, &parsed).ok();
    const std::string type = ok ? parsed.get_string("type") : std::string();
    JsonArray results;
    if (type == "text_to_image" || type == "image_to_image") {
      {
        JsonObject image;
        image.emplace_back("originurl", Json(std::string("https://img.example.com/orig.png")));
        image.emplace_back("image_alt", Json(std::string("示例海报 A")));
        image.emplace_back("url", Json(std::string("https://example.com/image/tok-a")));
        image.emplace_back("thumbnail_url", Json(std::string("https://example.com/thumb-a")));
        JsonObject item;
        item.emplace_back("image", Json(JsonObject(std::move(image))));
        item.emplace_back("url", Json(std::string("https://example.com/post/a")));
        item.emplace_back("title", Json(std::string("海报 A")));
        item.emplace_back("snippet", Json(std::string("摘要 A")));
        results.emplace_back(Json(JsonObject(std::move(item))));
      }
      {   // 第二、三条：用于验证 searchMaxResults 截断（truncated）。
        for (int k = 1; k <= 2; ++k) {
          JsonObject item;
          JsonObject image;
          image.emplace_back("image_alt", Json(std::string("示例海报 ") + std::to_string(k)));
          image.emplace_back("url", Json(std::string("https://example.com/image/tok-") + std::to_string(k)));
          item.emplace_back("image", Json(JsonObject(std::move(image))));
          item.emplace_back("url", Json(std::string("https://example.com/post/") + std::to_string(k)));
          item.emplace_back("title", Json(std::string("海报 ") + std::to_string(k)));
          item.emplace_back("snippet", Json(std::string("摘要 ") + std::to_string(k)));
          results.emplace_back(Json(JsonObject(std::move(item))));
        }
      }
    } else {
      JsonObject item;
      item.emplace_back("url", Json(std::string("https://example.com/text")));
      item.emplace_back("title", Json(std::string("文本结果")));
      item.emplace_back("snippet", Json(std::string("文本摘要")));
      results.emplace_back(Json(JsonObject(std::move(item))));
    }
    JsonObject payload;
    payload.emplace_back("type", Json(type));
    payload.emplace_back("results", Json(std::move(results)));
    Send(conn, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n",
         Json(JsonObject(std::move(payload))).dump(), false);
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::atomic<int> llm_requests_{0};
  std::atomic<bool> tool_emitted_{false};
  std::mutex mu_;
  std::string tool_args_;
  Json tools_;
  std::vector<Recorded> requests_;
};

}  // namespace
int main(int argc, char** argv) {
  const std::string home = argc > 1 ? argv[1] : "/data/local/tmp/image-search-probe";
  fs::remove_all(home);
  fs::create_directories(home);

  Gateway gateway;
  if (!gateway.Start()) { std::printf("[img] gateway start failed\n"); return 2; }
  const std::string origin = "http://127.0.0.1:" + std::to_string(gateway.port());
  std::printf("[img] gateway on %s\n", origin.c_str());

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.llm_base_url = origin + "/v1";
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  dsh::Engine engine(cfg);
  Status st = engine.Start();
  Check(st.ok(), "engine started");
  if (!st.ok()) { std::printf("[img] %s\n", st.message().c_str()); return 2; }

  std::string cookie;
  {
    std::string resp;
    engine.HandleHttp("GET", "/?token=" + std::string(engine.launch_token()), "", "", &resp);
    const std::size_t at = resp.find("et-Cookie: ");
    if (at != std::string::npos) {
      const std::size_t s = at + 10;
      const std::size_t e = resp.find("\r\n", s);
      cookie = resp.substr(s, e - s);
    }
  }
  Check(!cookie.empty(), "cookie issued");

  auto rpc = [&](const std::string& method, const std::string& args) -> Json {
    std::string response;
    engine.HandleHttp("POST", "/api/" + method, cookie,
                      "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" +
                          method + "\",\"payload\":{\"args\":" + args + "}}",
                      &response);
    const std::size_t head = response.find("\r\n\r\n");
    Json out;
    if (!Json::Parse(response.substr(head + 4), &out).ok()) return Json();
    return out;
  };
  auto value_of = [](const Json& resp) -> Json {
    const Json* result = resp.find("result");
    if (result == nullptr) return Json();
    const Json* value = result->find("value");
    return value == nullptr ? Json() : *value;
  };

  // 让 Search API 与 LLM 都落在假网关。
  {
    JsonObject patch;
    patch.emplace_back("searchBaseURL", Json(origin + "/v1/tools"));
    JsonObject args;
    args.emplace_back("ns", Json(std::string("web-deepseek-api")));
    args.emplace_back("patch", Json(JsonObject(std::move(patch))));
    args.emplace_back("expectedRevision", Json(static_cast<std::int64_t>(-1)));
    const Json v = value_of(rpc("settings/update", Json(JsonObject(std::move(args))).dump()));
    Check(v.get_string("ns") == "web-deepseek-api", "searchBaseURL 指到假网关");
  }
  {
    JsonObject patch;
    patch.emplace_back("searchProvider", Json(std::string("deepseek-search-api")));
    JsonObject args;
    args.emplace_back("ns", Json(std::string("web")));
    args.emplace_back("patch", Json(JsonObject(std::move(patch))));
    args.emplace_back("expectedRevision", Json(static_cast<std::int64_t>(-1)));
    const Json v = value_of(rpc("settings/update", Json(JsonObject(std::move(args))).dump()));
    Check(v.get_string("ns") == "web", "searchProvider=deepseek-search-api");
  }

  auto run_scenario = [&](const std::string& name, const std::string& tool_args) -> Json {
    std::printf("\n== %s ==\n", name.c_str());
    gateway.reset(tool_args);
    const std::string sid = value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
    Check(!sid.empty(), "session created");

    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string("找一些 DeepSeek 的海报"));
    JsonArray content;
    content.push_back(std::move(block));
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)}, {"content", Json(std::move(content))}});
    rpc("session/prompt", args.dump());
    // 等 tool/result 落盘（唯一可靠信号；不要再等别的，避免竞态）。
    for (int i = 0; i < 600; ++i) {
      std::this_thread::sleep_for(std::chrono::milliseconds(100));
      Json m_args(JsonObject{});
      m_args["request"] = Json(JsonObject{{"sessionId", Json(sid)},
                                            {"maxMessages", Json(static_cast<std::int64_t>(200))}});
      const Json v = value_of(rpc("session/messages", m_args.dump()));
      const Json* records = v.find("records");
      if (records != nullptr && records->is_array()) {
        for (const Json& env : records->array()) {
          const Json* event = env.find("event");
          if (event == nullptr || event->get_string("type") != "tool/result") continue;
          const Json* data = event->find("data");
          if (data != nullptr) {
            const Json* r = data->find("result");
            return (r != nullptr) ? *r : *data;
          }
        }
      }
    }

    return Json();
  };

  // ---- [A] text_to_image：请求体逐字段 ----
  {
    const Json result = run_scenario("text_to_image",
        "{\"type\":\"text_to_image\",\"query\":\"DeepSeek 发布海报\"}");


    Check(gateway.count_of("/search") == 1, "text_to_image 打到 Search API");
    Json body;
    const bool ok = Json::Parse(gateway.first_body("/search"), &body).ok();
    Check(ok, "请求体是合法 JSON");
    Check(body.get_string("type") == "text_to_image", "body.type == text_to_image");
    Check(body.get_string("query") == "DeepSeek 发布海报", "body.query 是模型给的");
    Check(body.find("image") == nullptr, "text_to_image **不带** image（官方: 传了回 400）");
    Check(body.get_int64("count", 0) > 0 && body.get_int64("count", 0) <= 50, "count 1..50");
    Check(body.find("need_content") != nullptr, "body 带 need_content");
    const Json* meta = result.find("meta");
    Check(meta != nullptr && meta->get_string("searchType") == "text_to_image",
          "meta.searchType == text_to_image");
    const Json* sources = (meta == nullptr) ? nullptr : meta->find("sources");
    Check(sources != nullptr && sources->is_array() && sources->array().size() == 3, "meta.sources 3 条（网关回 3 条）");
    if (sources != nullptr && sources->is_array() && !sources->array().empty()) {
      const Json* image = sources->array()[0].find("image");
      Check(image != nullptr, "meta.sources[0].image 存在");
      if (image != nullptr) {
        Check(image->get_string("url") == "https://example.com/image/tok-a", "image.url");
        Check(image->get_string("thumbnailUrl") == "https://example.com/thumb-a", "image.thumbnailUrl");
        Check(image->get_string("originUrl") == "https://img.example.com/orig.png", "image.originUrl");
        Check(image->get_string("alt") == "示例海报 A", "image.alt（官方字段名 image_alt）");
      }
    }
    const Json* text = result.find("text");
    const std::string tv = (text != nullptr && text->is_string()) ? text->as_string() : std::string();
    Check(tv.find("External web content follows") != std::string::npos, "模型文本含外部内容提示");
    Check(tv.find("https://example.com/image/tok-a") != std::string::npos, "模型文本含图片 URL");
  }

  // ---- [B] image_to_image（url + region，query 可选）----
  {
    const Json result = run_scenario("image_to_image",
        "{\"type\":\"image_to_image\",\"image\":{\"url\":\"https://api-docs.deepseek.com/x.webp\","
        "\"region\":{\"x_min\":0.15,\"y_min\":0.1,\"x_max\":0.85,\"y_max\":0.9}}}");
    Json body;
    const bool ok = Json::Parse(gateway.first_body("/search"), &body).ok();
    Check(ok, "请求体是合法 JSON");
    Check(body.get_string("type") == "image_to_image", "body.type == image_to_image");
    const Json* image = body.find("image");
    Check(image != nullptr && image->is_object(), "body.image 存在");
    if (image != nullptr) {
      Check(image->get_string("url") == "https://api-docs.deepseek.com/x.webp", "image.url");
      Check(image->find("base64") == nullptr, "url 与 base64 不同时出现");
      const Json* region = image->find("region");
      Check(region != nullptr, "image.region 存在");
      if (region != nullptr) {
        Check(region->find("x_min") != nullptr && region->find("y_max") != nullptr, "region 四字段");
      }
    }
    Check(body.find("query") == nullptr, "image_to_image 的 query 可省略（本次未给）");
    const Json* meta = result.find("meta");
    Check(meta != nullptr && meta->get_string("searchType") == "image_to_image",
          "meta.searchType == image_to_image");
  }

  // ---- [C] 截断：searchMaxResults=1 时 meta.truncated 是否如实 ----
  {
    JsonObject patch;
    patch.emplace_back("searchMaxResults", Json(static_cast<std::int64_t>(1)));
    JsonObject args;
    args.emplace_back("ns", Json(std::string("tool-web")));
    args.emplace_back("patch", Json(JsonObject(std::move(patch))));
    args.emplace_back("expectedRevision", Json(static_cast<std::int64_t>(-1)));
    const Json v = value_of(rpc("settings/update", Json(JsonObject(std::move(args))).dump()));
    Check(v.get_string("ns") == "tool-web", "searchMaxResults=1 已设置");
  }
  {
    const Json result = run_scenario("truncated",
        "{\"type\":\"text_to_image\",\"query\":\"海报\"}");
    const Json* meta = result.find("meta");
    const Json* sources = (meta == nullptr) ? nullptr : meta->find("sources");
    Check(sources != nullptr && sources->is_array() && sources->array().size() == 1,
          "sources 被截到 1 条（searchMaxResults=1）");
    const Json* truncated = (meta == nullptr) ? nullptr : meta->find("truncated");
    const bool reported = (truncated != nullptr && truncated->is_bool() && truncated->as_bool());
    std::printf("    [cut] meta.truncated=%s（应为 true：网关回了 3 条、只留 1 条）\n",
                reported ? "true" : (truncated == nullptr ? "缺失" : "false"));
    Check(reported, "meta.truncated 如实反映截断（web_search 用 bounded.truncated，搜图写死 false）");
    const Json* text = result.find("text");
    const std::string tv = (text != nullptr && text->is_string()) ? text->as_string() : std::string();
    Check(tv.find("Showing the first") != std::string::npos,
          "模型文本已告知截断（与 meta.truncated=false 自相矛盾）");
  }

  gateway.Stop();
  std::printf("\n[img] failures=%d\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}