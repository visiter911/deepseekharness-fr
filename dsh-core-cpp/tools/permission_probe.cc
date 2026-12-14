// SPDX-License-Identifier: Apache-2.0
// tools/permission_probe.cc —— 真机探针：权限模式到底有没有拦住工具。
//
// 背景（审计 A6 P4/P5/P6 三条 P0）：本内核曾经把 settings.permission.mode、
// EngineConfig.permission_mode、/权限 命令三件都做成了死配置——改哪个都不影响
// 实际文件/进程访问。本探针钉四件事：
//
//   [1] read-only：write 工具被拒绝，且文件一个字节都没创建（拒绝先于副作用）
//   [2] read-only：read 工具仍然可用（只读不等于不能读）
//   [3] workspace-write：工作区内的 write 放行、工作区外的 write 被拒
//   [4] danger-full-access：工作区外也放行
//   [5] /权限 命令是真写路径：执行后 settings 里的 user 层真的变了，且下一轮工具
//       调用立即按新值判定（不需要重启、不需要重新进会话）
//   [6] 拒绝文案第一行必须是原版的 denial marker（逐字节）
//   [0] 纯函数层单测：模式解析、别名归一化、路径围栏（.. 逃逸）
//
// ---- 原版依据 ----
//   * 模式取值：dsh-sandbox-policy/src/session-mode.ts:42
//   * mode -> 决策：dsh-sandbox-policy/src/index.ts:61-80、:208-220
//   * workspace-write 边界 = 会话 cwd：dsh-sandbox-policy/src/index.ts:222-230
//   * 拒绝先于派发：dsh-user-approval/src/index.ts:296-301、
//     dsh-tool-fs/src/sandbox.ts:89-114
//   * 拒绝文案：dsh-sandbox/src/escalation.ts:108-110
//   * /permission 的真实写路径：dsh-permission-presets/src/index.ts:254-275、:398-418
//
// 用法（见 tools/build_permission_probe.ps1）：
//   adb -s emulator-5554 push permission_probe /data/local/tmp/
//   adb -s emulator-5554 shell chmod 755 /data/local/tmp/permission_probe
//   adb -s emulator-5554 shell /data/local/tmp/permission_probe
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
#include "dsh/core/permission.h"
#include "dsh/settings/store.h"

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

/// 假的 OpenAI 兼容网关：第 1 个请求回一个 tool_call，之后回正文收尾。
/// 与 tools/history_probe.cc 的 FakeModelGateway 同形（那里是工具轮的参照实现）。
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
    requests_ = 0;
  }

  int requests() const { return requests_.load(); }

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
      tool_name = tool_name_;
      tool_args = tool_args_;
    }
    std::string sse;
    if (index == 1 && !tool_name.empty()) {
      const std::string args_json = tool_args.empty() ? std::string("{}") : tool_args;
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
};

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  // ================================================================
  // [0] 纯函数层：不依赖任何 Engine，先把判定逻辑本身钉死
  // ================================================================
  std::printf("[0] 纯函数层（permission.cc）\n");
  {
    using dsh::permission::SandboxMode;
    // 模式名与 wire 值逐字一致（原版 session-mode.ts:42）。
    Check(std::string(dsh::permission::SandboxModeName(SandboxMode::kReadOnly)) == "read-only",
          "SandboxModeName(read-only) == read-only");
    Check(std::string(dsh::permission::SandboxModeName(SandboxMode::kWorkspaceWrite)) ==
              "workspace-write",
          "SandboxModeName(workspace-write)");
    Check(std::string(dsh::permission::SandboxModeName(SandboxMode::kDangerFullAccess)) ==
              "danger-full-access",
          "SandboxModeName(danger-full-access)");
    Check(dsh::permission::ParseSandboxMode("workspace-write", SandboxMode::kReadOnly) ==
              SandboxMode::kWorkspaceWrite,
          "ParseSandboxMode 认识 workspace-write");
    Check(dsh::permission::ParseSandboxMode("nonsense", SandboxMode::kReadOnly) ==
              SandboxMode::kReadOnly,
          "ParseSandboxMode 未知值回落到 fallback");

    // 写/读工具分类：别名必须同判，否则改个下划线就绕过权限。
    Check(dsh::permission::IsWriteTool("write") && dsh::permission::IsWriteTool("write_file") &&
              dsh::permission::IsWriteTool("edit") && dsh::permission::IsWriteTool("shell") &&
              dsh::permission::IsWriteTool("pwsh") &&
              dsh::permission::IsWriteTool("shell_background"),
          "IsWriteTool 认全部写类工具（含 write_file 别名）");
    Check(!dsh::permission::IsWriteTool("read") && !dsh::permission::IsWriteTool("grep") &&
              !dsh::permission::IsWriteTool("glob") && !dsh::permission::IsWriteTool("todo_write"),
          "IsWriteTool 不误伤读类工具");

    // 决策矩阵（纯函数，不碰磁盘）。
    const std::string ws = "/data/local/tmp/permission_probe_home/workspace";
    struct Case {
      SandboxMode mode;
      const char* tool;
      std::string path;
      bool allow;
      const char* why;
    };
    const Case cases[] = {
        {SandboxMode::kReadOnly, "write", "/data/local/tmp/x.txt", false, "read-only 拒 write"},
        {SandboxMode::kReadOnly, "write_file", "/data/local/tmp/x.txt", false,
         "read-only 拒 write_file 别名"},
        {SandboxMode::kReadOnly, "shell", "", false, "read-only 拒 shell"},
        {SandboxMode::kReadOnly, "pwsh", "", false, "read-only 拒 pwsh"},
        {SandboxMode::kReadOnly, "read", "/data/local/tmp/x.txt", true, "read-only 放行 read"},
        {SandboxMode::kReadOnly, "grep", "", true, "read-only 放行 grep"},
        {SandboxMode::kWorkspaceWrite, "write", ws + "/a.txt", true,
         "workspace-write 放行工作区内"},
        {SandboxMode::kWorkspaceWrite, "write", ws + "/sub/../a.txt", true,
         "workspace-write 放行工作区内（.. 归一后仍在里面）"},
        {SandboxMode::kWorkspaceWrite, "write", ws + "/../outside.txt", false,
         "workspace-write 拒工作区外（.. 逃逸）"},
        {SandboxMode::kWorkspaceWrite, "write", "/etc/passwd", false,
         "workspace-write 拒绝对路径工作区外"},
        {SandboxMode::kWorkspaceWrite, "shell", "", true, "workspace-write 放行 shell"},
        {SandboxMode::kDangerFullAccess, "write", "/etc/passwd", true,
         "danger-full-access 放行工作区外"},
        {SandboxMode::kDangerFullAccess, "shell", "", true, "danger-full-access 放行 shell"},
    };
    for (const Case& one : cases) {
      const dsh::permission::Decision d =
          dsh::permission::Evaluate(one.mode, one.tool, one.path, ws);
      const bool ok = d.allowed == one.allow;
      Check(ok, one.why);
      if (!one.allow && ok) {
        // 拒绝文案的第一行必须是原版 marker（dsh-sandbox/src/escalation.ts:108-110）。
        const std::string expected =
            std::string("[sandbox: file access denied under ") +
            dsh::permission::SandboxModeName(one.mode) + " mode]";
        const bool marker_ok = d.message.rfind(expected, 0) == 0;
        Check(marker_ok, std::string("  拒绝文案首行是原版 marker：") + one.why);
        if (!marker_ok) std::printf("    实际首行: %s\n", d.message.substr(0, 90).c_str());
      }
    }
  }

  // ================================================================
  // [1] 端到端：真起 Engine，走完整 HTTP 路由
  // ================================================================
  FakeModelGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("\n[1] 假网关 127.0.0.1:%u\n", static_cast<unsigned>(gateway.port()));

  const std::string home = "/data/local/tmp/permission_probe_home";
  const std::string workspace = home + "/workspace";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(workspace, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = workspace;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-permission";
  cfg.default_workspace_root = workspace;
  cfg.llm_base_url = "http://127.0.0.1:" + std::to_string(gateway.port());
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";
  // 部署缺省故意给 workspace-write：本探针要验证「设置层改一下立刻盖过部署缺省」。
  cfg.permission_mode = "workspace-write";

  dsh::Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-permission", "", "", &resp);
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
  auto set_mode = [&](const std::string& mode) {
    JsonArray ops;
    JsonObject op;
    op.emplace_back("op", Json(std::string("set")));
    JsonArray path;
    path.emplace_back(Json(std::string("mode")));
    op.emplace_back("path", Json(std::move(path)));
    op.emplace_back("value", Json(mode));
    ops.emplace_back(Json(JsonObject(std::move(op))));
    Json args(JsonObject{});
    args["ns"] = Json(std::string("permission"));
    args["ops"] = Json(std::move(ops));
    return rpc("settings/mutate", args.dump());
  };
  auto prompt = [&](const std::string& sid, const char* text) {
    Json block(JsonObject{});
    block["type"] = Json(std::string("text"));
    block["text"] = Json(std::string(text));
    JsonArray content;
    content.push_back(std::move(block));
    Json args(JsonObject{});
    args["request"] = Json(
        JsonObject{{"sessionId", Json(sid)}, {"content", Json(std::move(content))}});
    (void)rpc("session/prompt", args.dump());
  };
  auto wait_requests = [&](int n) {
    for (int i = 0; i < 3000; ++i) {
      if (gateway.requests() >= n) return true;
      std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    return false;
  };
  /// 从会话日志里取某类事件。
  ///
  /// session/messages 的返回形状是 {records:[{type:"event", event:{...}}], cursor}
  /// （见 src/core/endpoints.cc 的 SessionMessages），不是裸事件数组。
  auto events_of = [&](const std::string& sid, const std::string& type) -> std::vector<Json> {
    std::vector<Json> out;
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{"sessionId", Json(sid)}});
    const Json resp = rpc("session/messages", args.dump());
    const Json value = value_of(resp);
    const Json* records = value.find("records");
    if (records == nullptr || !records->is_array()) return out;
    for (const Json& record : records->array()) {
      const Json* event = record.find("event");
      if (event == nullptr) continue;
      if (event->get_string("type") == type) out.push_back(*event);
    }
    return out;
  };
  /// 从一条 tool/result 事件里取给模型看的正文与 isError。
  auto tool_result_text = [](const Json& event, bool* is_error) -> std::string {
    std::string text;
    *is_error = false;
    const Json* data = event.find("data");
    if (data == nullptr) return text;
    const Json* message = data->find("message");
    if (message == nullptr) return text;
    *is_error = message->get_bool("isError", false);
    const Json* content = message->find("content");
    if (content != nullptr && content->is_array() && content->at(0) != nullptr) {
      text = content->at(0)->get_string("text");
    }
    return text;
  };

  const std::string sid =
      value_of(rpc("session/create", "{\"request\":{}}")).get_string("sessionId");
  Check(!sid.empty(), "session/create");
  if (sid.empty()) return 1;

  // ---- [2] read-only：write 必须被拒，且文件没有落盘 ----
  std::printf("\n[2] read-only：write 工具被拒且文件未创建\n");
  {
    const Json mutated = set_mode("read-only");
    Check(mutated.find("result") != nullptr, "settings/mutate permission.mode = read-only");
    const std::string target = workspace + "/must_not_exist.txt";
    fs::remove(target, ec);
    gateway.Reset("write", "{\"path\":" + Json(target).dump() +
                               ",\"content\":\"should never be written\"}");
    prompt(sid, "请把内容写进那个文件");
    Check(wait_requests(1), "read-only 场景模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(800));
    // 副作用检查：文件必须**不存在**。这是本探针最关键的一条断言 —— 拒绝如果
    // 发生在执行之后，文件就已经写出来了。
    const bool exists = fs::exists(fs::path(target));
    Check(!exists, "read-only：目标文件未被创建（拒绝先于副作用）");
    if (exists) std::printf("    文件内容: %s\n", ReadFile(target).substr(0, 120).c_str());
    // 事件侧：tool/result 必须是一条 isError，且文本带原版 marker。
    const std::vector<Json> results = events_of(sid, "tool/result");
    Check(!results.empty(), "read-only：日志里有 tool/result（拒绝也要落盘，供回放）");
    if (!results.empty()) {
      bool is_error = false;
      const std::string text = tool_result_text(results.back(), &is_error);
      Check(is_error, "read-only：tool/result 的 message.isError == true");
      const std::string marker = "[sandbox: file access denied under read-only mode]";
      Check(text.rfind(marker, 0) == 0, "read-only：拒绝文本首行是原版 denial marker");
      if (text.rfind(marker, 0) != 0) {
        std::printf("    实际文本: %s\n", text.substr(0, 160).c_str());
      }
      const Json* data = results.back().find("data");
      const Json* error = data == nullptr ? nullptr : data->find("error");
      Check(error != nullptr, "read-only：tool/result 带 data.error");
      if (error != nullptr) std::printf("    error: %s\n", error->dump().substr(0, 160).c_str());
    }
  }

  // ---- [3] read-only：read 仍然可用 ----
  std::printf("\n[3] read-only：read 工具仍然可用\n");
  {
    const std::string f = workspace + "/readable.txt";
    {
      std::ofstream out(f, std::ios::binary | std::ios::trunc);
      out << "hello from probe";
    }
    Check(fs::exists(fs::path(f)), "准备一个可读文件");
    gateway.Reset("read", "{\"path\":" + Json(f).dump() + "}");
    prompt(sid, "读一下那个文件");
    Check(wait_requests(1), "read 场景模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(800));
    const std::vector<Json> results = events_of(sid, "tool/result");
    bool read_ok = false;
    if (!results.empty()) {
      bool is_error = false;
      const std::string text = tool_result_text(results.back(), &is_error);
      // 文本里应含文件内容：证明工具真的执行了（不是被门禁挡掉的假成功）。
      read_ok = !is_error && text.find("hello from probe") != std::string::npos;
      if (!read_ok) {
        std::printf("    isError=%d text=%s\n", is_error ? 1 : 0, text.substr(0, 120).c_str());
      }
    }
    Check(read_ok, "read-only：read 真的执行并读到了文件内容");
  }

  // ---- [4] workspace-write：工作区内放行、工作区外拒绝 ----
  std::printf("\n[4] workspace-write：工作区内放行 / 工作区外拒绝\n");
  {
    const Json mutated = set_mode("workspace-write");
    Check(mutated.find("result") != nullptr, "settings/mutate permission.mode = workspace-write");

    // 4a 工作区内：必须真的写出来
    const std::string inside = workspace + "/inside.txt";
    fs::remove(inside, ec);
    {
      gateway.Reset("write", "{\"path\":" + Json(inside).dump() +
                                 ",\"content\":\"written inside\"}");
      prompt(sid, "写工作区里的文件");
      Check(wait_requests(1), "4a 模型收到请求");
      std::this_thread::sleep_for(std::chrono::milliseconds(800));
    }
    Check(fs::exists(fs::path(inside)), "4a workspace-write：工作区内文件真的被创建");
    if (fs::exists(fs::path(inside))) {
      Check(ReadFile(inside) == "written inside", "4a 文件内容正确（工具真的执行了）");
    }

    // 4b 工作区外：必须拒绝且不创建
    const std::string outside = home + "/outside.txt";
    fs::remove(outside, ec);
    {
      gateway.Reset("write", "{\"path\":" + Json(outside).dump() +
                                 ",\"content\":\"should not appear\"}");
      prompt(sid, "写工作区外的文件");
      Check(wait_requests(1), "4b 模型收到请求");
      std::this_thread::sleep_for(std::chrono::milliseconds(800));
    }
    Check(!fs::exists(fs::path(outside)), "4b workspace-write：工作区外文件未被创建");
    {
      const std::vector<Json> results = events_of(sid, "tool/result");
      bool is_error = false;
      std::string text;
      if (!results.empty()) text = tool_result_text(results.back(), &is_error);
      Check(is_error, "4b 工作区外写入的 tool/result 是 isError");
      Check(text.rfind("[sandbox: file access denied under workspace-write mode]", 0) == 0,
            "4b 拒绝文本首行是 workspace-write 的 marker");
    }
  }

  // ---- [5] danger-full-access ----
  //
  // 纯函数层已在 [0] 断过 permission::Evaluate 在 danger-full-access 下放行工作区外
  // 写入。端到端这里**不能**断言「文件一定被创建」：本内核的 FsTools 自带一道
  // 工作区边界（src/tools/fs_tools.cc:1160 的 ResolvePath(..., allow_outside=false)，
  // 越界时报「路径越出工作区根」），那道围栏与权限模式无关、始终生效。
  //
  // 这是刻意的实测口径：本探针要证明的是「权限层在 danger-full-access 下不再拦」，
  // 而不是替 fs 工具的行为背书。所以断言改成「拒绝不是权限层发出的」——
  // 文本里不能出现 sandbox marker。fs 工具那道更严格的围栏单列为残余差距
  // （见 notes/permission-sandbox-wiring.md 的「已知差距」第 6 条）。
  std::printf("\n[5] danger-full-access：权限层不再拦（fs 工具自带围栏另行记录）\n");
  {
    (void)set_mode("danger-full-access");
    const std::string outside = home + "/outside_allowed.txt";
    fs::remove(outside, ec);
    gateway.Reset("write", "{\"path\":" + Json(outside).dump() +
                               ",\"content\":\"allowed outside\"}");
    prompt(sid, "写工作区外的文件");
    Check(wait_requests(1), "5 模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(800));
    const std::vector<Json> results = events_of(sid, "tool/result");
    bool is_error = false;
    std::string text;
    if (!results.empty()) text = tool_result_text(results.back(), &is_error);
    const bool permission_denied =
        text.find("[sandbox: file access denied under") != std::string::npos;
    Check(!permission_denied, "danger-full-access：权限层不再拒绝（无 sandbox marker）");
    const bool file_created = fs::exists(fs::path(outside));
    std::printf("    文件被创建=%s（fs 工具自带工作区围栏，见 fs_tools.cc:1160）\n",
                file_created ? "是" : "否");
    if (file_created) {
      Check(ReadFile(outside) == "allowed outside", "danger-full-access：内容正确");
    } else if (is_error) {
      std::printf("    fs 层拒绝文本: %s\n", text.substr(0, 120).c_str());
    }
    // 反证：同一模式下工作区内的写必须成功，证明「放行」不是因为整条链没跑。
    const std::string inside2 = workspace + "/dfff_inside.txt";
    fs::remove(inside2, ec);
    gateway.Reset("write", "{\"path\":" + Json(inside2).dump() +
                               ",\"content\":\"dfff inside\"}");
    prompt(sid, "写工作区里的文件");
    Check(wait_requests(1), "5b 模型收到请求");
    std::this_thread::sleep_for(std::chrono::milliseconds(800));
    Check(fs::exists(fs::path(inside2)),
          "danger-full-access：工作区内写入仍然成功（链路正常）");
  }

  // ---- [6] /权限 命令是真写路径，且下一轮立即生效 ----
  std::printf("\n[6] /权限 命令：真写 settings，下一轮立即生效\n");
  {
    (void)set_mode("danger-full-access");
    Json cmd_args(JsonObject{});
    cmd_args["sessionId"] = Json(sid);
    cmd_args["line"] = Json(std::string("/权限 只读"));
    const Json executed = value_of(rpc("commands/execute", cmd_args.dump()));
    const std::string message = executed.get_string("message");
    std::printf("    命令回话: %s\n", message.c_str());
    Check(executed.get_bool("handled", false), "6a /权限 被命令层处理（handled=true）");
    Check(message.find("read-only") != std::string::npos, "6a 回话里是规范预设名 read-only");
    // 6b 设置层 user 层真的变了（这是「死配置」修没修好的判据）。
    {
      const Json described = value_of(rpc("settings/describe", "{}"));
      const Json* namespaces = described.find("namespaces");
      bool found = false;
      if (namespaces != nullptr && namespaces->is_array()) {
        for (const Json& ns : namespaces->array()) {
          if (ns.get_string("ns") != "permission") continue;
          found = true;
          const Json* user = ns.find("user");
          const Json* value = ns.find("value");
          const std::string user_mode = user != nullptr ? user->get_string("mode") : std::string();
          const std::string eff_mode = value != nullptr ? value->get_string("mode") : std::string();
          std::printf("    user.mode=%s value.mode=%s\n", user_mode.c_str(), eff_mode.c_str());
          Check(user_mode == "read-only", "6b settings user 层 mode 被写成 read-only");
          Check(eff_mode == "read-only", "6b 合并后的生效值也是 read-only");
        }
      }
      Check(found, "6b settings/describe 里有 permission namespace");
    }
    // 6c 下一轮工具调用立即按新值判定（不需要重启、不需要新会话）。
    const std::string target = workspace + "/after_command.txt";
    fs::remove(target, ec);
    {
      gateway.Reset("write", "{\"path\":" + Json(target).dump() +
                                 ",\"content\":\"should not appear\"}");
      prompt(sid, "再写一次");
      Check(wait_requests(1), "6c 模型收到请求");
      std::this_thread::sleep_for(std::chrono::milliseconds(800));
    }
    Check(!fs::exists(fs::path(target)), "6c 切换后下一轮立即按 read-only 拒绝（文件未被创建）");
    // 6d 未知预设必须报错，且不改状态。
    {
      Json bad_args(JsonObject{});
      bad_args["sessionId"] = Json(sid);
      bad_args["line"] = Json(std::string("/权限 随便乱写"));
      const Json bad = value_of(rpc("commands/execute", bad_args.dump()));
      const std::string bad_message = bad.get_string("message");
      Check(bad_message.find("未知的权限预设") != std::string::npos, "6d 未知预设被拒绝并列出候选");
      const Json described = value_of(rpc("settings/describe", "{}"));
      const Json* namespaces = described.find("namespaces");
      std::string user_mode = "(missing)";
      if (namespaces != nullptr && namespaces->is_array()) {
        for (const Json& ns : namespaces->array()) {
          if (ns.get_string("ns") != "permission") continue;
          const Json* user = ns.find("user");
          if (user != nullptr) user_mode = user->get_string("mode");
        }
      }
      Check(user_mode == "read-only", "6d 未知预设不改状态（仍是 read-only）");
      if (user_mode != "read-only") std::printf("    实际 user.mode=%s\n", user_mode.c_str());
    }
    // 6e 无参数查询：回当前值 + 候选表。
    {
      Json q(JsonObject{});
      q["sessionId"] = Json(sid);
      q["line"] = Json(std::string("/权限"));
      const Json queried = value_of(rpc("commands/execute", q.dump()));
      const std::string text = queried.get_string("message");
      std::printf("    查询回话: %s\n", text.c_str());
      Check(text.find("当前权限预设：read-only") != std::string::npos,
            "6e 无参数查询回当前生效值");
      Check(text.find("workspace-write") != std::string::npos &&
                text.find("danger-full-access") != std::string::npos,
            "6e 查询回话里列出候选预设");
    }
  }

  gateway.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}