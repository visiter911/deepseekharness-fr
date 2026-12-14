// SPDX-License-Identifier: Apache-2.0
// tools/web_tools_probe.cc - 真机探针：web_search / web_fetch 真的被分发到内核实现。
//
// 验证点（全部实测，不靠读源码推断）：
//   [A] 声明   模型请求体的 tools 数组里同时有 web_search 与 web_fetch，
//              且是**一层** {type:'function',function:{name,description,parameters}}
//              （不是被 spec() 再包一层）。字段逐字对齐原版：
//                web_search search.ts:365-375 -> queries: array of string, required
//                web_fetch  fetch.ts:458-463  -> url: string, required
//   [B] 分发   模型发 web_search tool_call -> 分发链真的走到 tools::WebTools::RunSearch，
//              不是返回 kUnsupported（历史遗留：engine.cc:5460 的
//              "本内核没有 web_search 工具"）。
//              证明方式：本探针起一个本地 http 网关同时扮演 (1) LLM 网关
//              (2) DeepSeek Search API（/v1/tools/search）。把
//              web-deepseek-api.searchBaseURL 指到它，于是 web_search 的真实现
//              会打到这个假 Search API；网关记下请求体并回一个合法结果。
//              最后断言：假 Search API 收到 POST、body.query 是模型给的查询、
//              并且模型侧 tool/result 文本里有 EXTERNAL_WEB_CONTENT_NOTICE 与 Sources。
//   [C] meta   tool/result 的 data.result.meta 含原版 WebSearchMeta
//              （sources[]/truncated；answer 可选），sources 项有 url 等字段。
//   [D] 抓取   web_fetch 同理：走 DeepSeek Fetch API（/v1/tools/fetch），
//              meta 含 WebFetchMeta（url/statusCode/truncated）。
//   [E] 未知工具 仍然报 kUnsupported 的 "unknown tool: ..."（兜底没被改坏）。
//
// 用法（Android x86_64 模拟器）：
//   1) 起本地假网关不需要额外进程，本程序自带。
//   2) adb push web_tools_probe /data/local/tmp/
//      adb shell chmod 755 /data/local/tmp/web_tools_probe
//      adb shell /data/local/tmp/web_tools_probe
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

/// 一次被假网关记下的请求。
struct Recorded {
  std::string method;
  std::string path;
  std::string body;
};

/// 假网关：同一个 HTTP 端口上同时扮演三个角色
///   * POST /v1/chat/completions  -> LLM 网关（SSE）
///   * POST /v1/tools/search      -> DeepSeek Search API
///   * POST /v1/tools/fetch       -> DeepSeek Fetch API
class FakeGateway final {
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

  /// 每个场景开跑前重置；tool_name/tool_args 是这一轮模型要发的工具调用。
  void Reset(std::string tool_name, std::string tool_args) {
    {
      std::lock_guard<std::mutex> lock(mu_);
      tool_name_ = std::move(tool_name);
      tool_args_ = std::move(tool_args);
      requests_.clear();
    }
    llm_requests_ = 0;
    search_requests_ = 0;
    fetch_requests_ = 0;
  }

  int llm_requests() const { return llm_requests_.load(); }
  int search_requests() const { return search_requests_.load(); }
  int fetch_requests() const { return fetch_requests_.load(); }

  std::string last_body(const std::string& path) {
    std::lock_guard<std::mutex> lock(mu_);
    for (auto it = requests_.rbegin(); it != requests_.rend(); ++it) {
      if (it->path == path) return it->body;
    }
    return std::string();
  }

  std::string first_body(const std::string& path) {
    std::lock_guard<std::mutex> lock(mu_);
    for (const Recorded& r : requests_) {
      if (r.path == path) return r.body;
    }
    return std::string();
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

  static std::string ReadRequest(Connection* conn) {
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

  void Handle(std::unique_ptr<Connection> conn) {
    const std::string request = ReadRequest(conn.get());
    if (request.rfind("POST ", 0) != 0) {
      Send(conn.get(), "HTTP/1.1 404 Not Found\r\n", "{}", false);
      return;
    }
    const std::size_t path_end = request.find(' ', 5);
    const std::string path = request.substr(5, path_end == std::string::npos ? std::string::npos
                                                                            : path_end - 5);
    const std::size_t head = request.find("\r\n\r\n");
    const std::string body = head == std::string::npos ? std::string() : request.substr(head + 4);
    {
      std::lock_guard<std::mutex> lock(mu_);
      requests_.push_back(Recorded{"POST", path, body});
    }
    if (path == "/v1/chat/completions") {
      HandleLlm(conn.get(), body);
    } else if (path.find("/search") != std::string::npos) {
      ++search_requests_;
      HandleSearch(conn.get());
    } else if (path.find("/fetch") != std::string::npos) {
      ++fetch_requests_;
      HandleFetch(conn.get(), body);
    } else {
      Send(conn.get(), "HTTP/1.1 404 Not Found\r\n", "{}", false);
    }
  }

  void HandleLlm(Connection* conn, const std::string&) {
    const int index = ++llm_requests_;
    std::string tool_name;
    std::string tool_args;
    {
      std::lock_guard<std::mutex> lock(mu_);
      tool_name = tool_name_;
      tool_args = tool_args_;
    }
    std::string sse;
    if (index == 1 && !tool_name.empty()) {
      Json arguments_text(tool_args);
      std::string delta = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{"
                          "\"index\":0,\"id\":\"call_web_1\",\"type\":\"function\","
                          "\"function\":{\"name\":";
      delta += Json(tool_name).dump();
      delta += ",\"arguments\":";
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
    Send(conn, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n", sse, true);
  }

  /// DeepSeek Search API 的合法响应（dsh-web-deepseek-api/src/search.ts:48-64）。
  void HandleSearch(Connection* conn) {
    JsonArray results;
    {
      JsonObject item;
      item.emplace_back("url", Json(std::string("https://example.com/a")));
      item.emplace_back("title", Json(std::string("示例标题 A")));
      item.emplace_back("snippet", Json(std::string("示例摘要 A")));
      item.emplace_back("summary", Json(std::string("这是 A 的摘要文本")));
      item.emplace_back("date", Json(std::string("2026-12-01")));
      results.emplace_back(Json(JsonObject(std::move(item))));
    }
    {
      JsonObject item;
      item.emplace_back("url", Json(std::string("https://example.com/b")));
      item.emplace_back("title", Json(std::string("示例标题 B")));
      item.emplace_back("snippet", Json(std::string("示例摘要 B")));
      results.emplace_back(Json(JsonObject(std::move(item))));
    }
    JsonObject payload;
    payload.emplace_back("results", Json(std::move(results)));
    Send(conn, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n",
         Json(JsonObject(std::move(payload))).dump(), false);
  }

  /// DeepSeek Fetch API 的合法响应：{content: "<markdown>"}。
  void HandleFetch(Connection* conn, const std::string& request_body) {
    std::string url = "https://example.com/page";
    Json parsed;
    if (Json::Parse(request_body, &parsed).ok()) {
      const Json* value = parsed.find("url");
      if (value != nullptr && value->is_string()) url = value->as_string();
    }
    JsonObject payload;
    payload.emplace_back("content",
                         Json(std::string("# 抓到的正文\n\n出处: ") + url));
    Send(conn, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n",
         Json(JsonObject(std::move(payload))).dump(), false);
  }

  static void Send(Connection* conn, const char* head, const std::string& body, bool) {
    std::string resp(head);
    resp += "Content-Length: " + std::to_string(body.size()) + "\r\nConnection: close\r\n\r\n";
    resp += body;
    conn->WriteAll(resp.data(), resp.size());
    conn->Close();
  }

  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
  std::atomic<bool> stopping_{false};
  std::atomic<int> llm_requests_{0};
  std::atomic<int> search_requests_{0};
  std::atomic<int> fetch_requests_{0};
  std::mutex mu_;
  std::string tool_name_;
  std::string tool_args_;
  std::vector<Recorded> requests_;
};

template <typename Predicate>
bool WaitFor(Predicate done, int timeout_ms) {
  for (int waited = 0; waited < timeout_ms; waited += 20) {
    if (done()) return true;
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  }
  return done();
}

std::string ReadFile(const std::string& path) {
  std::ifstream in(path, std::ios::binary);
  if (!in) return std::string();
  return std::string((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
}

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  using namespace dsh;

  FakeGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假网关 127.0.0.1:%u\n", static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/web_tools_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-web";
  cfg.default_workspace_root = home + "/workspace";
  const std::string origin = "http://127.0.0.1:" + std::to_string(gateway.port());
  cfg.llm_base_url = origin;
  cfg.llm_api_key = "probe-web-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";
  // 权限给到完全访问，免得 read-only 的派发前拒绝挡住工具（本条与 web 无关）。
  cfg.permission_mode = "danger-full-access";

  Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-web", "", "", &resp);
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
    const Status st = engine.HandleHttp("POST", "/api/" + method, cookie,
                                        "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" +
                                            method + "\",\"payload\":{\"args\":" + args + "}}",
                                        &response);
    if (!st.ok()) return Json();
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

  // ---- [1] 把 Search/Fetch API 的基址指到假网关（真实现会真去请求它）----
  std::printf("\n[1] settings/update 填 web-deepseek-api 基址\n");
  {
    JsonObject patch;
    // 两个 provider 都用 DeepSeek API（原版默认就是 deepseek-fetch-api 优先）。
    patch.emplace_back("searchBaseURL", Json(origin + "/v1/tools"));
    patch.emplace_back("fetchBaseURL", Json(origin + "/v1/tools"));
    JsonObject args;
    args.emplace_back("ns", Json(std::string("web-deepseek-api")));
    args.emplace_back("patch", Json(JsonObject(std::move(patch))));
    args.emplace_back("expectedRevision", Json(static_cast<std::int64_t>(-1)));
    const Json v = value_of(rpc("settings/update", Json(JsonObject(std::move(args))).dump()));
    Check(v.get_string("ns") == "web-deepseek-api", "settings/update 命中 web-deepseek-api");
  }
  {
    JsonObject patch;
    patch.emplace_back("searchProvider", Json(std::string("deepseek-search-api")));
    patch.emplace_back("fetchProvider", Json(std::string("deepseek-fetch-api")));
    JsonObject args;
    args.emplace_back("ns", Json(std::string("web")));
    args.emplace_back("patch", Json(JsonObject(std::move(patch))));
    args.emplace_back("expectedRevision", Json(static_cast<std::int64_t>(-1)));
    const Json v = value_of(rpc("settings/update", Json(JsonObject(std::move(args))).dump()));
    Check(v.get_string("ns") == "web", "settings/update 命中 web");
  }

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
    rpc("session/prompt", args.dump());
  };
  auto messages = [&](const std::string& sid) -> JsonArray {
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)},
                                      {"maxMessages", Json(static_cast<std::int64_t>(200))}});
    const Json v = value_of(rpc("session/messages", args.dump()));
    const Json* records = v.find("records");
    return (records == nullptr || !records->is_array()) ? JsonArray() : records->array();
  };
  /// 最近一条 tool/result 的 data（message.content 的文本 + data.result）。
  auto last_tool_result = [&](const std::string& sid, Json* text, Json* raw) {
    bool found = false;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event == nullptr || event->get_string("type") != "tool/result") continue;
      const Json* data = event->find("data");
      if (data == nullptr) continue;
      const Json* message = data->find("message");
      if (message == nullptr) continue;
      const Json* content = message->find("content");
      if (content != nullptr && content->is_array()) {
        for (const Json& block : content->array()) {
          if (block.get_string("type") == "text") *text = Json(block.get_string("text"));
        }
      }
      const Json* result = data->find("result");
      if (result != nullptr) *raw = *result;
      found = true;
    }
    return found;
  };
  auto request_tools = [&](const std::string& body) -> Json {
    Json parsed;
    if (!Json::Parse(body, &parsed).ok()) return Json();
    const Json* tools = parsed.find("tools");
    return tools == nullptr ? Json() : *tools;
  };
  auto find_tool_decl = [&](const Json& tools, const std::string& name) -> Json {
    if (!tools.is_array()) return Json();
    for (const Json& entry : tools.array()) {
      const Json* fn = entry.find("function");
      if (fn != nullptr && fn->get_string("name") == name) return entry;
    }
    return Json();
  };

  // ---------------------------------------------------------------- [A]-[C] web_search
  std::printf("\n[A] 声明 + web_search 真的被分发（打到假 Search API）\n");
  std::string search_sid;
  {
    gateway.Reset("web_search", "{\"queries\":[\"DeepSeek 最新模型\"]}");
    search_sid = create_session();
    Check(!search_sid.empty(), "session/create");
    prompt(search_sid, "帮我搜一下 DeepSeek 最新模型");
    WaitFor([&] { return gateway.llm_requests() >= 2; }, 30000);
    WaitFor([&] { return gateway.search_requests() >= 1; }, 30000);
    std::this_thread::sleep_for(std::chrono::milliseconds(400));

    // [A] 声明
    const Json tools = request_tools(gateway.first_body("/v1/chat/completions"));
    Check(tools.is_array(), "请求体里有 tools 数组");
    const Json search_decl = find_tool_decl(tools, "web_search");
    const Json fetch_decl = find_tool_decl(tools, "web_fetch");
    Check(!search_decl.is_null(), "声明里有 web_search");
    Check(!fetch_decl.is_null(), "声明里有 web_fetch");
    // 一层信封：entry.type=="function" 且 entry.function 是对象（不是被 spec() 再包一层）
    Check(search_decl.get_string("type") == "function", "web_search 是 function 信封");
    const Json* sfn = search_decl.find("function");
    Check(sfn != nullptr && sfn->is_object(), "web_search.function 是对象（没被重复包一层）");
    if (sfn != nullptr) {
      Check(sfn->get_string("name") == "web_search", "web_search.function.name");
      Check(sfn->get_string("description").find("Search the web") == 0,
            "web_search.description 与原版同前缀");
      const Json* params = sfn->find("parameters");
      const Json* props = params == nullptr ? nullptr : params->find("properties");
      const Json* queries = props == nullptr ? nullptr : props->find("queries");
      Check(queries != nullptr && queries->get_string("type") == "array",
            "web_search.parameters.queries 是 array");
      const Json* items = queries == nullptr ? nullptr : queries->find("items");
      Check(items != nullptr && items->get_string("type") == "string",
            "queries.items 是 string");
      const Json* required = params == nullptr ? nullptr : params->find("required");
      bool required_queries = false;
      if (required != nullptr && required->is_array()) {
        for (const Json& name : required->array()) {
          if (name.as_string() == "queries") required_queries = true;
        }
      }
      Check(required_queries, "web_search required=[queries]");
      const std::string qdesc = queries == nullptr ? std::string() : queries->get_string("description");
      Check(qdesc.find("1") == 0 && qdesc.find("search queries; their results are merged.") !=
                                         std::string::npos,
            "queries.description 是原版那句（1-10 search queries; their results are merged.）");
    }
    if (const Json* ffn = fetch_decl.find("function"); ffn != nullptr) {
      const Json* params = ffn->find("parameters");
      const Json* props = params == nullptr ? nullptr : params->find("properties");
      const Json* url = props == nullptr ? nullptr : props->find("url");
      Check(url != nullptr && url->get_string("type") == "string",
            "web_fetch.parameters.url 是 string");
      Check(url != nullptr &&
                url->get_string("description") == "The HTTP(S) URL to fetch.",
            "web_fetch.url.description 逐字原版");
    }

    // [B] 分发：假 Search API 真的被调用
    Check(gateway.search_requests() >= 1, "web_search 打到 Search API（不是 kUnsupported）");
    {
      const std::string query_body = gateway.first_body("/v1/tools/search");
      Json parsed;
      bool parsed_ok = Json::Parse(query_body, &parsed).ok();
      Check(parsed_ok, "Search API 收到的 body 是合法 JSON");
      Check(parsed_ok && parsed.get_string("query") == "DeepSeek 最新模型",
            "Search API 收到模型给的 query");
      Check(parsed_ok && parsed.get_int64("count", 0) > 0, "body.count 是正数");
      Check(parsed_ok && parsed.find("ori_question") != nullptr,
            "body.ori_question 带上了本轮用户问题");
    }

    // 模型侧文本与 meta
    Json text;
    Json raw;
    Check(last_tool_result(search_sid, &text, &raw), "有一条 tool/result");
    const std::string text_value = text.is_string() ? text.as_string() : std::string();
    std::printf("    模型侧文本首行: %.80s\n", text_value.c_str());
    Check(text_value.find("External web content follows") != std::string::npos,
          "渲染文本含 EXTERNAL_WEB_CONTENT_NOTICE（原版 search.ts:85-107）");
    Check(text_value.find("https://example.com/a") != std::string::npos,
          "渲染文本含来源 URL");
    Check(text_value.find("Cite the relevant URLs above as markdown links") != std::string::npos,
          "渲染文本含引用要求那一句");
    const Json* meta = raw.find("meta");
    Check(meta != nullptr && meta->is_object(), "tool/result 有 data.result.meta");
    if (meta != nullptr) {
      const Json* sources = meta->find("sources");
      Check(sources != nullptr && sources->is_array() && sources->array().size() == 2,
            "meta.sources 是 2 条（原版 WebSearchMeta.sources）");
      if (sources != nullptr && sources->is_array() && !sources->array().empty()) {
        const Json& first = sources->array()[0];
        Check(first.get_string("url") == "https://example.com/a", "meta.sources[0].url");
        Check(first.get_string("snippet") == "示例摘要 A", "meta.sources[0].snippet");
        Check(first.find("summary") == nullptr,
              "meta.sources 不含 summary（原版 projectSource 不投影 summary）");
      }
      const Json* truncated = meta->find("truncated");
      Check(truncated != nullptr && truncated->is_bool(), "meta.truncated 是 bool");
    }
    const Json* ok_field = raw.find("ok");
    Check(ok_field != nullptr && ok_field->as_bool(false), "data.result.ok == true");
  }

  // ---------------------------------------------------------------- [D] web_fetch
  std::printf("\n[D] web_fetch 真的被分发（打到假 Fetch API）\n");
  {
    gateway.Reset("web_fetch", "{\"url\":\"https://example.com/page\"}");
    const std::string sid = create_session();
    prompt(sid, "抓一下这个页面");
    WaitFor([&] { return gateway.llm_requests() >= 2; }, 30000);
    WaitFor([&] { return gateway.fetch_requests() >= 1; }, 30000);
    std::this_thread::sleep_for(std::chrono::milliseconds(400));

    Check(gateway.fetch_requests() >= 1, "web_fetch 打到 Fetch API（不是 kUnsupported）");
    {
      Json parsed;
      const bool parsed_ok = Json::Parse(gateway.first_body("/v1/tools/fetch"), &parsed).ok();
      Check(parsed_ok && parsed.get_string("url") == "https://example.com/page",
            "Fetch API 收到模型给的 url");
    }
    Json text;
    Json raw;
    Check(last_tool_result(sid, &text, &raw), "有一条 tool/result");
    const std::string text_value = text.is_string() ? text.as_string() : std::string();
    std::printf("    模型侧文本首行: %.100s\n", text_value.c_str());
    Check(text_value.find("Fetched https://example.com/page (HTTP 200)") != std::string::npos,
          "渲染文本含原版 fetch 头行（fetch.ts:329）");
    Check(text_value.find("External web content follows") != std::string::npos,
          "抓取结果也带 EXTERNAL_WEB_CONTENT_NOTICE");
    Check(text_value.find("# 抓到的正文") != std::string::npos, "渲染文本含抓到的正文");
    const Json* meta = raw.find("meta");
    Check(meta != nullptr && meta->is_object(), "与搜索同形的 data.result.meta");
    if (meta != nullptr) {
      Check(meta->get_string("url") == "https://example.com/page", "meta.url");
      Check(meta->get_int64("statusCode", 0) == 200, "meta.statusCode == 200");
      const Json* truncated = meta->find("truncated");
      Check(truncated != nullptr && truncated->is_bool() && !truncated->as_bool(true),
            "meta.truncated == false");
    }
  }

  // ---------------------------------------------------------------- [E] 未知工具
  std::printf("\n[E] 未知工具仍报 unknown tool（兜底没改坏）\n");
  {
    gateway.Reset("no_such_tool_xyz", "{}");
    const std::string sid = create_session();
    prompt(sid, "调一个不存在的工具");
    WaitFor([&] { return gateway.llm_requests() >= 2; }, 30000);
    std::this_thread::sleep_for(std::chrono::milliseconds(400));
    Json text;
    Json raw;
    (void)last_tool_result(sid, &text, &raw);
    const std::string text_value = text.is_string() ? text.as_string() : std::string();
    std::printf("    失败文本: %s\n", text_value.c_str());
    Check(text_value.find("unknown tool: no_such_tool_xyz") != std::string::npos,
          "报 unknown tool: <name>");
    // 确认不是被 "本内核没有 ... 工具" 那句拦下（那句已收窄掉）
    Check(text_value.find("本内核没有") == std::string::npos,
          "不再出现「本内核没有 ... 工具」（历史遗留已删）");
  }

  // ---------------------------------------------------------------- [F] todo_write
  //
  // task-66 附带要求：查清 todo_write 明明已实现（engine.cc 的 todo_write 分支），
  // 为什么和未实现的 web_* 一起被报 Unsupported。本场景给出实测结论：
  // 它根本走不到那一行 —— 模型发 todo_write 会正常落 todo/write 事件并回原版固定句式。
  std::printf("\n[F] todo_write 真的走自己的分支（不是 Unsupported）\n");
  {
    gateway.Reset("todo_write",
                  "{\"todos\":[{\"content\":\"接线 web_search\",\"status\":\"completed\"},"
                  "{\"content\":\"查清 todo_write\",\"status\":\"in_progress\"}]}");
    const std::string sid = create_session();
    prompt(sid, "把这次的任务列成清单");
    WaitFor([&] { return gateway.llm_requests() >= 2; }, 30000);
    std::this_thread::sleep_for(std::chrono::milliseconds(400));
    int todo_events = 0;
    std::string todo_error;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event == nullptr) continue;
      if (event->get_string("type") == "todo/write") ++todo_events;
      if (event->get_string("type") != "tool/result") continue;
      const Json* data = event->find("data");
      const Json* message = data == nullptr ? nullptr : data->find("message");
      const Json* is_error = message == nullptr ? nullptr : message->find("isError");
      if (is_error != nullptr && is_error->as_bool(false)) {
        const Json* content = message->find("content");
        if (content != nullptr && content->is_array()) {
          for (const Json& block : content->array()) {
            if (block.get_string("type") == "text") todo_error = block.get_string("text");
          }
        }
      }
    }
    Check(todo_events == 1, "todo_write 落了 1 条 todo/write 事件");
    Check(todo_error.find("本内核没有") == std::string::npos,
          "todo_write 没被那句「本内核没有 … 工具」拦下");
    Check(todo_error.empty(), "todo_write 的 tool/result 不是 isError");
    Json text;
    Json raw;
    (void)last_tool_result(sid, &text, &raw);
    const std::string text_value = text.is_string() ? text.as_string() : std::string();
    std::printf("    模型侧文本: %s\n", text_value.c_str());
    Check(text_value == "Updated todo list: 1 pending, 0 in progress, 1 completed." ||
              text_value == "Updated todo list: 0 pending, 1 in progress, 1 completed.",
          "回给模型的是原版 output.render 固定句式");
  }

  // ---------------------------------------------------------------- [G] web/listProviders
  //
  // task-66 附带要求：确认 WebListProviders 有没有注册进端点表。实测走真实 HTTP 路由
  // 调一次，形状必须是原版 dsh-web/src/index.ts:173-179 的
  // {search:[{id,description}], fetch:[{id,description}]}，且 id 四个都与原版一致。
  std::printf("\n[G] web/listProviders 端点已注册且形状正确\n");
  {
    const Json v = value_of(rpc("web/listProviders", "{}"));
    Check(!v.is_null(), "web/listProviders 有返回值（端点已注册）");
    const Json* search = v.find("search");
    const Json* fetch = v.find("fetch");
    Check(search != nullptr && search->is_array(), "返回 search 数组");
    Check(fetch != nullptr && fetch->is_array(), "返回 fetch 数组");
    auto ids = [](const Json* list) {
      std::vector<std::string> out;
      if (list == nullptr || !list->is_array()) return out;
      for (const Json& item : list->array()) out.push_back(item.get_string("id"));
      return out;
    };
    const std::vector<std::string> search_ids = ids(search);
    const std::vector<std::string> fetch_ids = ids(fetch);
    auto has = [](const std::vector<std::string>& list, const std::string& want) {
      for (const std::string& id : list) if (id == want) return true;
      return false;
    };
    Check(has(search_ids, "deepseek-search-api"), "search 含 deepseek-search-api");
    Check(has(search_ids, "deepseek-official"), "search 含 deepseek-official");
    Check(has(fetch_ids, "deepseek-fetch-api"), "fetch 含 deepseek-fetch-api");
    Check(has(fetch_ids, "http"), "fetch 含 http");
    // description 是八语言映射对象（原版 LocalizedText），必须含 en 与 zh。
    if (search != nullptr && search->is_array() && !search->array().empty()) {
      const Json* desc = search->array()[0].find("description");
      Check(desc != nullptr && desc->is_object(), "description 是对象（LocalizedText）");
      Check(desc != nullptr && desc->find("en") != nullptr && desc->find("zh") != nullptr,
            "description 含 en 与 zh");
    }
  }

  gateway.Stop();
  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
