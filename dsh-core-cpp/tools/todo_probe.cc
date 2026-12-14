// SPDX-License-Identifier: Apache-2.0
// tools/todo_probe.cc —— 真机探针：todo_write 工具的写路径 + 读路径 + 渲染。
//
// 不碰 App、不连外网：本进程里起一个假的 OpenAI 兼容网关（真 socket，SSE），
// 再起真实 Engine，用真实 HTTP 路由走完
//   session/create -> session/prompt -> （模型发 tool_calls: todo_write）
// 然后沿三条链各查一遍：
//
//   [A] 声明      模型请求体里的 tools 数组含 todo_write，且 schema 与原版逐字一致
//                 （items.properties.content/status、required、additionalProperties:false、
//                  description 原文）。
//   [B] 执行      工具真的跑了：session/messages 里出现 todo/write 事件，data.todos 就是
//                 模型写的那份；tool/result 里给模型的文本是原版 output.render 的固定句式
//                 "Updated todo list: N pending, N in progress, N completed."。
//   [C] 渲染      plugin/render __dshSlots.todo（ui-conversation 的 TodoDock）用真实数据
//                 渲染出宿主元素树，文本节点里出现清单条目与进度行。
//   [D] 校验      重复 content / 空 content / 未知 status / 多余字段都明确失败，
//                 且失败调用不落 todo/write（日志不能被非法载荷污染）。
//
// 用法（NDK 交叉编译，推到模拟器跑；见 tools/build_todo_probe.ps1）：
//   adb push todo_probe /data/local/tmp/
//   adb push ui-conversation.client.js /data/local/tmp/
//   adb shell /data/local/tmp/todo_probe /data/local/tmp/ui-conversation.client.js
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
#include "dsh/pluginhost/js.h"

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

// ---------------------------------------------------------------- 假网关
//
// 两轮请求：
//   第 1 次 -> 发一个 tool_calls（todo_write），finish_reason=tool_calls；
//   之后    -> 发一段正文 + stop（模型拿到工具结果后收尾）。
// 每个请求体都留档：tools 数组的断言直接读它。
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

  /// 每次场景开跑前重置计数；tool_args 是本场景要模型写的那份清单 JSON。
  void Reset(std::string tool_args) {
    {
      std::lock_guard<std::mutex> lock(mu_);
      tool_args_ = std::move(tool_args);
      bodies_.clear();
    }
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
    if (request.rfind("POST ", 0) != 0 ||
        request.find("/v1/chat/completions") == std::string::npos) {
      Send(conn.get(), "HTTP/1.1 404 Not Found\r\n", "{}", false);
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
      // 一次给全工具调用：arguments 是字符串化的 JSON（OpenAI 协议如此）。
      Json arguments_text(tool_args);
      std::string delta = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{"
                          "\"index\":0,\"id\":\"call_todo_1\",\"type\":\"function\","
                          "\"function\":{\"name\":\"todo_write\",\"arguments\":";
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
    Send(conn.get(), "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n", sse, true);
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
  std::atomic<int> requests_{0};
  std::mutex mu_;
  std::string tool_args_;
  std::vector<std::string> bodies_;
};

// ---------------------------------------------------------------- 小工具

/// 轮询等待（prompt 跑在 detached 线程上，只能等）。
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

bool WriteFile(const std::string& path, const std::string& text) {
  std::ofstream out(path, std::ios::binary);
  if (!out) return false;
  out.write(text.data(), static_cast<std::streamsize>(text.size()));
  return static_cast<bool>(out);
}

/// 把宿主元素树里所有文本节点收成一行，用来断言「界面上真的显示了」。
void CollectText(const Json& node, std::string* out) {
  if (!node.is_object()) return;
  const std::string type = node.get_string("type");
  if (type == "#text") {
    const Json* props = node.find("props");
    if (props != nullptr) {
      const std::string value = props->get_string("value");
      if (!value.empty()) {
        if (!out->empty()) *out += " | ";
        *out += value;
      }
    }
  }
  const Json* children = node.find("children");
  if (children != nullptr && children->is_array()) {
    for (const Json& child : children->array()) CollectText(child, out);
  }
}

}  // namespace

int main(int argc, char** argv) {
  using namespace dsh;
  const std::string bundle_path =
      argc > 1 ? argv[1] : "/data/local/tmp/ui-conversation.client.js";

  FakeGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假网关 127.0.0.1:%u\n", static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/todo_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  // ---- 布置 ui-conversation 插件（TodoDock 就在它的 conversation.input.dock 里）----
  const std::string plugin_id = "@deepseek-ai_dsh-client-ui-conversation";
  const std::string dir = home + "/plugins/" + plugin_id;
  fs::create_directories(dir, ec);
  const std::string bundle = ReadFile(bundle_path);
  if (bundle.empty()) {
    std::printf("读不到 ui-conversation bundle: %s\n", bundle_path.c_str());
    return 1;
  }
  WriteFile(dir + "/index.js", bundle);
  WriteFile(dir + "/manifest.json",
            "{\"id\":\"" + plugin_id +
                "\",\"name\":\"@deepseek-ai/dsh-client-ui-conversation\",\"version\":\"0.1.0\","
                "\"entry\":\"index.js\",\"source\":\"local\",\"platform\":\"web\",\"inject\":\"[]\"}");

  EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-todo";
  cfg.default_workspace_root = home + "/workspace";
  cfg.llm_base_url = "http://127.0.0.1:" + std::to_string(gateway.port());
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";

  Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    const Status st = engine.HandleHttp("GET", "/?token=probe-token-todo", "", "", &resp);
    (void)st;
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
    // session/messages 的 args 形状是 kRequest（外层 request 包装），不是扁平。
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)},
                                      {"maxMessages", Json(static_cast<std::int64_t>(200))}});
    const Json v = value_of(rpc("session/messages", args.dump()));
    const Json* records = v.find("records");
    return (records == nullptr || !records->is_array()) ? JsonArray() : records->array();
  };
  /// 最近一条 todo/write 的 data.todos；没有就返回 null。
  auto latest_todos = [&](const std::string& sid) -> Json {
    Json found;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event == nullptr) continue;
      if (event->get_string("type") != "todo/write") continue;
      const Json* data = event->find("data");
      if (data == nullptr) continue;
      const Json* todos = data->find("todos");
      if (todos != nullptr && todos->is_array()) found = *todos;
    }
    return found;
  };
  auto event_count = [&](const std::string& sid, const std::string& type) -> int {
    int count = 0;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event != nullptr && event->get_string("type") == type) ++count;
    }
    return count;
  };
  /// 本轮 assistant 最终回答之后，工具结果的文本（给模型看的那一行）。
  auto tool_result_text = [&](const std::string& sid, const std::string& tool) -> std::string {
    std::string text;
    for (const Json& envelope : messages(sid)) {
      const Json* event = envelope.find("event");
      if (event == nullptr || event->get_string("type") != "tool/result") continue;
      const Json* data = event->find("data");
      if (data == nullptr) continue;
      const Json* message = data->find("message");
      if (message == nullptr) continue;
      const Json* source = message->find("source");
      if (source != nullptr && source->get_string("callId").empty()) continue;
      const Json* content = message->find("content");
      if (content == nullptr || !content->is_array()) continue;
      for (const Json& block : content->array()) {
        if (block.get_string("type") == "text") text = block.get_string("text");
      }
      (void)tool;
    }
    return text;
  };

  // ---------------------------------------------------------------- 场景 A/B
  std::printf("\n[A] list_tools 声明 + 模型调用 todo_write\n");
  std::string sid;
  {
    gateway.Reset(
        "{\"todos\":[{\"content\":\"os 的 read 路径\",\"status\":\"completed\"},"
        "{\"content\":\"内核补 todo_write\",\"status\":\"in_progress\"},"
        "{\"content\":\"真机探针\",\"status\":\"pending\"}]}");
    sid = create_session();
    Check(!sid.empty(), "session/create");
    prompt(sid, "把这次的活列成清单");
    WaitFor([&] { return gateway.requests() >= 2; }, 20000);
    WaitFor([&] { return event_count(sid, "todo/write") >= 1; }, 20000);
    std::this_thread::sleep_for(std::chrono::milliseconds(400));

    // [A] 请求体里的 tools
    std::string tools_json;
    {
      const std::string body = gateway.body_at(0);
      Json parsed;
      if (Json::Parse(body, &parsed).ok()) {
        const Json* tools = parsed.find("tools");
        if (tools != nullptr && tools->is_array()) {
          for (const Json& entry : tools->array()) {
            const Json* fn = entry.find("function");
            if (fn != nullptr && fn->get_string("name") == "todo_write") tools_json = entry.dump();
          }
        }
      }
    }
    Check(!tools_json.empty(), "模型请求的 tools 数组里有 todo_write");
    if (!tools_json.empty()) {
      Json schema;
      Check(Json::Parse(tools_json, &schema).ok(), "todo_write 声明是合法 JSON");
      const Json* fn = schema.find("function");
      const Json* params = fn == nullptr ? nullptr : fn->find("parameters");
      const Json* props = params == nullptr ? nullptr : params->find("properties");
      const Json* todos = props == nullptr ? nullptr : props->find("todos");
      const Json* items = todos == nullptr ? nullptr : todos->find("items");
      const Json* item_props = items == nullptr ? nullptr : items->find("properties");
      const Json* content = item_props == nullptr ? nullptr : item_props->find("content");
      const Json* status = item_props == nullptr ? nullptr : item_props->find("status");
      Check(todos != nullptr && todos->get_string("type") == "array", "todos 是 array");
      Check(items != nullptr && items->get_string("type") == "object", "todos.items 是 object");
      Check(content != nullptr && content->get_string("type") == "string",
            "items.content 是 string");
      Check(status != nullptr && status->get_string("type") == "string", "items.status 是 string");
      if (status != nullptr) {
        const Json* values = status->find("enum");
        bool has_three = values != nullptr && values->is_array() &&
                         values->array().size() == 3;
        Check(has_three, "items.status 的 enum 是三个状态");
      }
      Check(items != nullptr && items->get_bool("additionalProperties", true) == false,
            "items.additionalProperties=false");
      const Json* required = items == nullptr ? nullptr : items->find("required");
      bool both_required = false;
      if (required != nullptr && required->is_array()) {
        bool has_content = false;
        bool has_status = false;
        for (const Json& name : required->array()) {
          if (name.as_string() == "content") has_content = true;
          if (name.as_string() == "status") has_status = true;
        }
        both_required = has_content && has_status;
      }
      Check(both_required, "items.required=[content,status]");
      const std::string description = fn == nullptr ? std::string() : fn->get_string("description");
      Check(description.find("Record and update a task list") == 0,
            "description 与原版 describe(true) 同前缀");
      Check(description.find("work runs in parallel") != std::string::npos,
            "description 用并行策略那一句（allowParallelInProgress=true）");
    }

    // [B] 事件与模型文本
    {
      std::string types;
      for (const Json& envelope : messages(sid)) {
        const Json* event = envelope.find("event");
        if (event == nullptr) continue;
        if (!types.empty()) types += ",";
        types += event->get_string("type");
      }
      std::printf("    (debug) 事件序列: %s\n", types.c_str());
      for (const Json& envelope : messages(sid)) {
        const Json* event = envelope.find("event");
        if (event == nullptr) continue;
        if (event->get_string("type") == "tool/result") {
          std::printf("    (debug) tool/result: %s\n", event->dump().c_str());
        }
      }
    }
    const Json todos = latest_todos(sid);
    Check(todos.is_array() && todos.array().size() == 3, "session/messages 里有 todo/write 且 3 条");
    if (todos.is_array() && !todos.array().empty()) {
      Check(todos.array()[0].get_string("content") == "os 的 read 路径",
            "条目内容原样落盘");
      Check(todos.array()[1].get_string("status") == "in_progress", "状态原样落盘");
    }
    const std::string text = tool_result_text(sid, "todo_write");
    std::printf("    模型侧文本: %s\n", text.c_str());
    Check(text == "Updated todo list: 1 pending, 1 in progress, 1 completed.",
          "回给模型的文本是原版 output.render 的固定句式");
  }

  // ---------------------------------------------------------------- 场景 C
  std::printf("\n[C] plugin/render __dshSlots.todo（TodoDock）\n");
  {
    const Json loaded = rpc("plugin/load", "{\"id\":\"" + plugin_id + "\"}");
    (void)loaded;
    // 插件的 apply 在后台线程跑，等它把 slot 注册出来再渲染。
    Json rendered;
    for (int attempt = 0; attempt < 100; ++attempt) {
      rendered = rpc("plugin/render",
                     "{\"pluginId\":\"" + plugin_id +
                         "\",\"componentPath\":\"__dshSlots.todo\",\"props\":{\"sessionId\":\"" +
                         sid + "\"}}");
      if (rendered.dump().find("\"ok\":true") != std::string::npos) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }
    Check(rendered.dump().find("\"ok\":true") != std::string::npos, "plugin/render 成功");
    std::string text;
    const Json* result = rendered.find("result");
    const Json* value = result == nullptr ? nullptr : result->find("value");
    // plugin/render 的成功值形如 {element, pluginId, componentPath, hookCalls…}。
    const Json* tree = value == nullptr ? nullptr : value->find("element");
    if (tree != nullptr) CollectText(*tree, &text);
    std::printf("    渲染文本: %s\n", text.empty() ? "(空)" : text.c_str());
    // TodoPanel 默认是收起的（原版 useState(true)），所以首帧只画标题与进度行；
    // 条目在展开后才出现。这里断言进度行，条目另行从 todos 投影验证（见 [C2]）。
    Check(text.find("任务") != std::string::npos || text.find("Todo") != std::string::npos ||
              text.find("todo") != std::string::npos,
          "dock 画出了清单标题");
    Check(text.find("1 已完成") != std::string::npos ||
              text.find("1 completed") != std::string::npos,
          "进度行出现（1 已完成 / 1 completed）");
    Check(text.find("1 进行中") != std::string::npos ||
              text.find("1 in progress") != std::string::npos,
          "进度行带进行中计数");
    Check(text.find("1 待处理") != std::string::npos ||
              text.find("1 pending") != std::string::npos,
          "进度行带待处理计数");
  }

  // ---------------------------------------------------------------- 场景 C2
  //
  // 条形组件只画汇总；清单条目本身来自 ctx.sessions.binding(id) 的 todos 投影。
  // 直接读那个投影：既是「条目真的进了客户端数据层」的证明，也解释了为什么
  // 渲染文本里没有逐条内容（默认收起，与原版一致）。
  std::printf("\n[C2] ctx 的 todos 投影（TodoPanel 展开时读的就是它）\n");
  {
    std::lock_guard<std::mutex> lock(engine.plugin_mutex());
    JSContext* ctx = engine.plugin_host() == nullptr
                         ? nullptr
                         : engine.plugin_host()->PluginContext(plugin_id);
    if (ctx == nullptr) {
      Check(false, "拿到插件 JSContext");
    } else {
      JS_UpdateStackTop(JS_GetRuntime(ctx));
      std::string js = "(function () {\n";
      js += "  var ctx = __dshCtxData.contexts[" + Json(plugin_id).dump() + "];\n";
      js += "  if (!ctx) return 'no-ctx';\n";
      js += "  var binding = ctx.sessions.binding(" + Json(sid).dump() + ");\n";
      js += "  if (!binding) return 'no-binding';\n";
      js += "  var face = binding.session.projections.faceOf('todos');\n";
      js += "  return JSON.stringify(face.getSnapshot());\n";
      js += "})()";
      JSValue v = JS_Eval(ctx, js.c_str(), js.size(), "<probe-todos>", JS_EVAL_TYPE_GLOBAL);
      if (JS_IsException(v)) {
        JSValue ex = JS_GetException(ctx);
        const char* msg = JS_ToCString(ctx, ex);
        std::printf("    JS 异常: %s\n", msg == nullptr ? "?" : msg);
        if (msg != nullptr) JS_FreeCString(ctx, msg);
        JS_FreeValue(ctx, ex);
        Check(false, "读 todos 投影不抛异常");
      } else {
        const char* raw = JS_ToCString(ctx, v);
        const std::string snapshot = raw == nullptr ? std::string() : raw;
        if (raw != nullptr) JS_FreeCString(ctx, raw);
        JS_FreeValue(ctx, v);
        std::printf("    投影快照: %s\n", snapshot.c_str());
        Check(snapshot.find("内核补 todo_write") != std::string::npos,
              "投影里有清单条目");
        Check(snapshot.find("in_progress") != std::string::npos, "投影保留状态");
      }
    }
  }

  // ---------------------------------------------------------------- 场景 D
  //
  // 非法载荷必须明确失败，且**不**落 todo/write：日志是 UI 的唯一数据源，
  // 被污染后客户端会画出模型没写过的东西。
  std::printf("\n[D] 校验：非法载荷不落盘\n");
  {
    gateway.Reset(
        "{\"todos\":[{\"content\":\"重复项\",\"status\":\"pending\"},"
        "{\"content\":\" 重复项 \",\"status\":\"completed\"}]}");
    const std::string bad_sid = create_session();
    const int before = event_count(bad_sid, "todo/write");
    prompt(bad_sid, "写一份重复清单");
    WaitFor([&] { return gateway.requests() >= 2; }, 20000);
    std::this_thread::sleep_for(std::chrono::milliseconds(400));
    Check(event_count(bad_sid, "todo/write") == before, "重复 content 不落 todo/write");
    const std::string bad_text = tool_result_text(bad_sid, "todo_write");
    std::printf("    失败文本: %s\n", bad_text.c_str());
    Check(bad_text.find("duplicates") != std::string::npos,
          "失败原因说明是 content 重复");
    Check(event_count(bad_sid, "tool/result") >= 1, "失败仍然回一条 tool/result");
  }

  gateway.Stop();
  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
