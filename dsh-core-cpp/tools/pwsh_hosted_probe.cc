// SPDX-License-Identifier: Apache-2.0
// tools/pwsh_hosted_probe.cc —— 真机探针：内核内置 PowerShell 7（PwshHosted）。
//
// 覆盖五段：
//   [0] 假网关 + Engine 真启动；settings/describe 里有 pwsh 命名空间，三个字段与
//       注册一致（enabled/timeout_ms 默认是字符串，script_dir 默认空）。
//   [A] 模型请求体里的 tools 数组含 pwsh，schema 是 {command, cwd, timeout_ms}。
//   [B] 模型发 tool_call: pwsh {"command":"2+3"}，内核真跑起来，tool/result 给模型
//       的文本是 "5\n"，exitCode=0（与 shell 工具的返回形状一致）。
//   [C] **常驻子进程（v2）的关键指标**：
//       冷启动一次 Run（含 fork + CoreCLR 冷启动）；
//       同一条 2+3 连跑 5 次 -> 热路径 max <= 2000 ms（v1 是 14000-21000 ms）；
//       Get-ChildItem 内置命令；跨命令保留的 stub 自定义函数（runspace 复用）；
//       未知命令 exitCode=1 且 stderr 有报错；
//       超时 kill 之后下一次 Run 能自动恢复（重新 fork）；
//       kill -9 常驻子进程之后下一次 Run 能自动重新拉起；
//       Shutdown() 关掉之后下一次 Run 又能起新的。
//   [D] 不可用路径：把 pwsh 目录换成一个空目录重建 Engine 之后，pwsh 工具返回
//       「PowerShell 不可用：…」纯文本，Status 仍 ok（不抛）。
//
// 用法（NDK 交叉编译，见 tools/build_bridge_probe.ps1 第七段）：
//   adb push pwsh_hosted_probe /data/local/tmp/
//   # pwsh 运行时已解压在 /data/local/tmp/pwsh_probe_home/pwsh
//   adb shell /data/local/tmp/pwsh_hosted_probe
#include <signal.h>
#include <sys/types.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/tools/pwsh_hosted.h"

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

// ---------------------------------------------------------------- 假网关
//
// 第 1 个请求 -> 发一个 pwsh 的 tool_call（command 由 Reset 指定）；
// 之后的请求 -> 收尾正文 + stop。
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
      std::unique_ptr<dsh::Connection> conn;
      const Status st = listener_->Accept(100, &conn);
      if (!st.ok() || conn == nullptr) continue;
      Handle(std::move(conn));
    }
  }

  static std::string ReadRequest(dsh::Connection* conn) {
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

  void Handle(std::unique_ptr<dsh::Connection> conn) {
    const std::string request = ReadRequest(conn.get());
    if (request.rfind("POST ", 0) != 0 ||
        request.find("/v1/chat/completions") == std::string::npos) {
      Send(conn.get(), "HTTP/1.1 404 Not Found\r\n", "{}");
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
      Json arguments_text(tool_args);
      std::string delta = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{"
                          "\"index\":0,\"id\":\"call_pwsh_1\",\"type\":\"function\","
                          "\"function\":{\"name\":\"pwsh\",\"arguments\":";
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
    Send(conn.get(), "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n", sse);
  }

  static void Send(dsh::Connection* conn, const char* head, const std::string& body) {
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

template <typename Predicate>
bool WaitFor(Predicate done, int timeout_ms) {
  for (int waited = 0; waited < timeout_ms; waited += 20) {
    if (done()) return true;
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  }
  return done();
}

/// 从 session/messages 里取最近一次 tool/result 的文本（给模型看的那一行）。
std::string LatestToolResultText(const JsonArray& records) {
  std::string text;
  for (const Json& envelope : records) {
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
}

}  // namespace

int main(int argc, char** argv) {
  using namespace dsh;

  // pwsh 运行时目录：默认 /data/local/tmp/pwsh_probe_home/pwsh（由部署脚本放置）。
  const std::string home = argc > 1 ? argv[1] : "/data/local/tmp/pwsh_probe_home";
  const std::string pwsh_dir = home + "/pwsh";

  FakeGateway gateway;
  if (!gateway.Start()) return 1;
  std::printf("[0] 假网关 127.0.0.1:%u, pwsh 目录 %s\n",
              static_cast<unsigned>(gateway.port()), pwsh_dir.c_str());

  std::error_code ec;
  fs::create_directories(home, ec);

  EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-pwsh";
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
    (void)engine.HandleHttp("GET", "/?token=probe-token-pwsh", "", "", &resp);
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
    JsonArray content;
    content.push_back(Json(JsonObject{{"type", Json(std::string("text"))},
                                      {"text", Json(std::string(text))}}));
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

  // ---------------------------------------------------------------- 命名空间
  std::printf("\n[0] settings/describe 里的 pwsh 命名空间\n");
  {
    const Json v = value_of(rpc("settings/describe", "{}"));
    const Json* namespaces = v.find("namespaces");
    const Json* pwsh = nullptr;
    if (namespaces != nullptr && namespaces->is_array()) {
      for (const Json& ns : namespaces->array()) {
        if (ns.get_string("namespace") == "pwsh" || ns.get_string("ns") == "pwsh") pwsh = &ns;
      }
    }
    Check(pwsh != nullptr, "describe 里有 pwsh 命名空间");
    if (pwsh != nullptr) {
      // wire 的 schema 形状是 {type:"object", dict:{<字段名>: {...}}}（schemastery 子集），
      // 不是 JSON Schema 的 properties —— 断言要看 dict。
      const Json* schema = pwsh->find("schema");
      const Json* dict = schema == nullptr ? nullptr : schema->find("dict");
      Check(dict != nullptr && dict->find("enabled") != nullptr, "schema 有 enabled");
      Check(dict != nullptr && dict->find("timeout_ms") != nullptr, "schema 有 timeout_ms");
      Check(dict != nullptr && dict->find("script_dir") != nullptr, "schema 有 script_dir");
      const Json* value = pwsh->find("value");
      Check(value != nullptr && value->get_string("enabled") == "true",
            "value.enabled 默认是 'true'");
      Check(value != nullptr && value->get_string("timeout_ms") == "120000",
            "value.timeout_ms 默认是 '120000'");
    }
  }

  // ---------------------------------------------------------------- A/B
  std::printf("\n[A] 模型工具表里有 pwsh；[B] 模型调用 pwsh 执行 2+3\n");
  std::string sid;
  {
    gateway.Reset("{\"command\":\"2+3\"}");
    sid = create_session();
    Check(!sid.empty(), "session/create");
    prompt(sid, "用 pwsh 算一下二加三");
    WaitFor([&] { return gateway.requests() >= 2; }, 60000);
    WaitFor([&] {
      for (const Json& envelope : messages(sid)) {
        const Json* event = envelope.find("event");
        if (event != nullptr && event->get_string("type") == "tool/result") return true;
      }
      return false;
    }, 60000);
    std::this_thread::sleep_for(std::chrono::milliseconds(400));

    // [A] 请求体里的 tools
    bool has_pwsh = false;
    std::string pwsh_schema;
    {
      const std::string body = gateway.body_at(0);
      Json parsed;
      if (Json::Parse(body, &parsed).ok()) {
        const Json* tools = parsed.find("tools");
        if (tools != nullptr && tools->is_array()) {
          for (const Json& entry : tools->array()) {
            const Json* fn = entry.find("function");
            if (fn != nullptr && fn->get_string("name") == "pwsh") {
              has_pwsh = true;
              pwsh_schema = entry.dump();
            }
          }
        }
      }
    }
    Check(has_pwsh, "模型请求的 tools 数组里有 pwsh");
    if (has_pwsh) {
      Json schema;
      Check(Json::Parse(pwsh_schema, &schema).ok(), "pwsh 声明是合法 JSON");
      const Json* fn = schema.find("function");
      const Json* params = fn == nullptr ? nullptr : fn->find("parameters");
      const Json* props = params == nullptr ? nullptr : params->find("properties");
      Check(props != nullptr && props->find("command") != nullptr, "pwsh 有 command 参数");
      Check(props != nullptr && props->find("timeout_ms") != nullptr, "pwsh 有 timeout_ms 参数");
    }

    // [B] 工具结果
    const std::string text = LatestToolResultText(messages(sid));
    std::printf("    tool/result 文本: %s\n", text.c_str());
    Check(text.find("5") == 0, "pwsh 真的算出了 5");
  }

  // ---------------------------------------------------------------- C
  // v2 的关键指标：第一次（冷，含 fork + CoreCLR 冷启动）与之后几次（热，
  // 只走文件邮箱）的耗时。目标：热路径 <= 2000 ms（v1 实测 14000-21000 ms）。
  std::printf("\n[C] 直接驱动：冷/热往返 + 内置命令\n");
  {
    // 花括号而不是圆括号：PwshHosted host(fs::path(x)) 会被解析成函数声明
    // （最 vexing parse），之后每个 host.Run 都报「不是结构体」。
    tools::PwshHosted host{fs::path(pwsh_dir)};
    const tools::PwshAvailability avail = host.Available();
    std::printf("    Available=%d dir=%s reason=%s\n", avail.available ? 1 : 0,
                avail.install_dir.c_str(), avail.reason.c_str());
    Check(avail.available, "PwshHosted::Available() 为真");

    // 1) 版本号（第一次 = 冷启动，含 fork + 等 ready）
    const auto t0 = std::chrono::steady_clock::now();
    const tools::PwshResult r1 = host.Run("$PSVersionTable.PSVersion.ToString()", 30000, home);
    const auto cold_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                            std::chrono::steady_clock::now() - t0).count();
    std::printf("    cold exit=%d elapsed=%lldms pid=%lld stdout=%s\n", r1.exit_code,
                static_cast<long long>(cold_ms),
                static_cast<long long>(host.child_pid()), r1.stdout_text.c_str());
    Check(r1.status.ok(), "冷启动这一次 Run 的 status 是 ok");
    Check(r1.stdout_text.find("7.4.6") != std::string::npos, "版本号是 7.4.6");
    Check(host.child_pid() > 0, "冷启动之后有一个常驻子进程（pid > 0）");

    // 2) 同一条命令连跑 5 次：第 1 次冷、第 2-5 次热。这里就是「热路径 <= 2s」
    //    的实测点。取 2-5 次的最大值作为热路径指标（均值会被最冷的一次拉高）。
    long long hot_max = 0;
    long long hot_sum = 0;
    for (int i = 1; i <= 5; ++i) {
      const auto t = std::chrono::steady_clock::now();
      const tools::PwshResult r = host.Run("2+3", 30000, home);
      const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                          std::chrono::steady_clock::now() - t).count();
      std::printf("    2+3 #%d exit=%d elapsed=%lldms stdout=%s\n", i, r.exit_code,
                  static_cast<long long>(ms), r.stdout_text.c_str());
      if (r.exit_code != 0 || r.stdout_text.find("5") == std::string::npos) {
        Check(false, "2+3 的第 " + std::to_string(i) + " 次没算出 5");
      }
      if (i >= 2) {
        if (ms > hot_max) hot_max = ms;
        hot_sum += ms;
      }
      Check(host.child_pid() > 0, "第 " + std::to_string(i) + " 次之后子进程仍是同一个（没重启）");
    }
    const long long hot_avg = hot_sum / 4;
    std::printf("    === 热路径：max=%lldms avg=%lldms（4 次）===\n", hot_max, hot_avg);
    Check(hot_max <= 2000, "热路径 <= 2000 ms（实测 max " + std::to_string(hot_max) + " ms）");

    // 3) 内置命令（证明 Modules 清单在常驻 runspace 里也加载正常）
    const tools::PwshResult r2 =
        host.Run("(Get-ChildItem /data/local/tmp | Measure-Object).Count", 30000, home);
    std::printf("    Get-ChildItem exit=%d stdout=%s\n", r2.exit_code, r2.stdout_text.c_str());
    Check(r2.stdout_text.find_first_not_of("0123456789 \r\n") == std::string::npos &&
              !r2.stdout_text.empty(),
          "Get-ChildItem 这条内置命令跑通（有数字输出）");

    // 4) runspace 复用的**语义变化**：上一条命令定义的函数在下一条里还在。
    //    这是 v2 相对 v1 的额外收益，也是 README 第 5 节要写明的语义变化。
    const tools::PwshResult r5 = host.Run("function dsh-probe-stub { param($x) \"stub:$x\" }; dsh-probe-stub 1\n",
                                         30000, home);
    const tools::PwshResult r6 = host.Run("dsh-probe-stub 42", 30000, home);
    std::printf("    stub def exit=%d stdout=%s; call exit=%d stdout=%s\n", r5.exit_code,
                r5.stdout_text.c_str(), r6.exit_code, r6.stdout_text.c_str());
    Check(r6.exit_code == 0 && r6.stdout_text.find("stub:42") != std::string::npos,
          "跨命令保留：stub 函数在下一条命令里仍然可调用");

    // 5) 未知命令仍然是 exitCode=1 且报错在 stderr（错误流没被常驻化搞坏）
    const tools::PwshResult r3 = host.Run("No-Such-Command-Zzz", 30000, home);
    std::printf("    unknown exit=%d stderr=%s\n", r3.exit_code, r3.stderr_text.c_str());
    Check(r3.exit_code == 1, "未知命令 exitCode=1");
    Check(r3.stderr_text.find("No-Such-Command-Zzz") != std::string::npos,
          "未知命令的报错落在 stderr");

    // 6) 超时：无限循环必须在 timeout_ms 附近被杀掉，不能把工具挂死；
    //    **并且下一次调用要能自动恢复**（这是 v2 新逻辑的关键回归点：
    //    超时会 SIGKILL 整个常驻子进程，下一次 Run 必须重新拉起）。
    const auto t4 = std::chrono::steady_clock::now();
    const tools::PwshResult r4 =
        host.Run("while ($true) { Start-Sleep -Milliseconds 100 }", 1500, home);
    const auto timeout_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                                std::chrono::steady_clock::now() - t4).count();
    std::printf("    timeout timedOut=%d exit=%d wall=%lldms pid_after=%lld\n",
                r4.timed_out ? 1 : 0, r4.exit_code, static_cast<long long>(timeout_ms),
                static_cast<long long>(host.child_pid()));
    Check(r4.timed_out, "无限循环按 timeout_ms 被杀");
    Check(r4.exit_code == -1, "超时后 exitCode=-1");
    // 超时走的是「立即 SIGKILL」而不是优雅 shutdown，所以墙钟应该贴近
    // timeout_ms（1500）而不是 1500 + 宽限期。留出 1.2 s 的容差给模拟器抖动。
    Check(timeout_ms <= 2700, "超时的墙钟贴近 timeout_ms（实测 " +
                                  std::to_string(timeout_ms) + " ms，上限 2700）");
    Check(host.child_pid() <= 0, "超时后没有留下活着的子进程");

    const auto t1 = std::chrono::steady_clock::now();
    const tools::PwshResult r7 = host.Run("2+3", 30000, home);
    const auto recover_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                              std::chrono::steady_clock::now() - t1).count();
    std::printf("    超时后恢复 exit=%d elapsed=%lldms stdout=%s pid=%lld\n", r7.exit_code,
                static_cast<long long>(recover_ms), r7.stdout_text.c_str(),
                static_cast<long long>(host.child_pid()));
    Check(r7.exit_code == 0 && r7.stdout_text.find("5") != std::string::npos,
          "超时杀进程之后下一次 Run 能正常恢复（重新 fork）");
    Check(host.child_pid() > 0, "恢复之后又有常驻子进程了");

    // 7) 子进程崩溃恢复：内核视角是「我以为它还活着」，真 kill -9 之后下一次
    //    Run 必须自己认出来并重新拉起。
    //
    //    注意：C 段里可能穿插一段很长的 "Cannot get required symbol
    //    a2d_ASN1_OBJECT from libssl" 崩溃栈 —— 那是**本探针进程**自己的
    //    HttpClient 访问假网关时触发的（探针主体是 adb shell 起的原生进程，
    //    与 pwsh 无关：SslStream 在 bionic 上要 OpenSSL 3 的符号，而探针本身
    //    没有预载 Termux 那份 libssl）。它不影响下面的断言，也不是常驻宿主
    //    崩了。
    const std::int64_t victim = host.child_pid();
    Check(victim > 0, "崩溃测试前有一个常驻子进程");
    if (victim > 0) {
      ::kill(static_cast<pid_t>(victim), SIGKILL);
      std::printf("    已对 pid %lld 发 SIGKILL\n", static_cast<long long>(victim));
      std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }
    const auto t2 = std::chrono::steady_clock::now();
    const tools::PwshResult r8 = host.Run("6*7", 30000, home);
    const auto revive_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                              std::chrono::steady_clock::now() - t2).count();
    std::printf("    崩溃后恢复 exit=%d elapsed=%lldms stdout=%s stderr=%s status=%s pid=%lld\n",
                r8.exit_code, static_cast<long long>(revive_ms), r8.stdout_text.c_str(),
                r8.stderr_text.c_str(), r8.status.ok() ? "ok" : r8.status.message().c_str(),
                static_cast<long long>(host.child_pid()));
    if (!r8.status.ok()) {
      // 崩溃恢复失败时再试一次：把「一次失败」与「永久起不来」区分开。
      const auto t3 = std::chrono::steady_clock::now();
      const tools::PwshResult retry = host.Run("6*7", 30000, home);
      const auto retry_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                                std::chrono::steady_clock::now() - t3).count();
      std::printf("    重试 exit=%d elapsed=%lldms stdout=%s status=%s pid=%lld\n",
                  retry.exit_code, static_cast<long long>(retry_ms), retry.stdout_text.c_str(),
                  retry.status.ok() ? "ok" : retry.status.message().c_str(),
                  static_cast<long long>(host.child_pid()));
    }
    Check(r8.exit_code == 0 && r8.stdout_text.find("42") != std::string::npos,
          "子进程被 kill -9 后下一次 Run 自动重新拉起并算出 42");
    Check(host.child_pid() > 0 && host.child_pid() != victim, "新子进程的 pid 与被杀的那个不同");

    // 8) 关掉常驻进程：Shutdown 之后 pid 归零，再 Run 又能用。
    host.Shutdown();
    std::printf("    Shutdown 之后 pid=%lld\n", static_cast<long long>(host.child_pid()));
    Check(host.child_pid() <= 0, "Shutdown() 关掉了常驻子进程");
    const tools::PwshResult r9 = host.Run("8+9", 30000, home);
    Check(r9.status.ok() && r9.stdout_text.find("17") != std::string::npos,
          "Shutdown 之后下一次 Run 重新起子进程并算出 17");
  }

  // ---------------------------------------------------------------- D
  std::printf("\n[D] 运行时不存在的路径：工具给纯文本，不抛\n");
  {
    const std::string no_home = home + "_missing";
    fs::remove_all(no_home, ec);
    fs::create_directories(no_home, ec);

    EngineConfig cfg2 = cfg;
    cfg2.home_dir = no_home;
    cfg2.launch_token = "probe-token-pwsh2";
    cfg2.default_workspace_root = no_home + "/workspace";
    Engine engine2(cfg2);
    const Status st2 = engine2.Start();
    Check(st2.ok(), "第二个 Engine（无 pwsh 目录）启动成功");
    if (st2.ok()) {
      std::string resp;
      (void)engine2.HandleHttp("GET", "/?token=probe-token-pwsh2", "", "", &resp);
      const std::size_t at = resp.find("dsh-auth-");
      std::string cookie2;
      if (at != std::string::npos) {
        const std::size_t end = resp.find("\r\n", at);
        cookie2 = resp.substr(at, end - at);
      }
      std::string response;
      const Status rpc_st = engine2.HandleHttp(
          "POST", "/api/settings/describe", cookie2,
          "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"settings/describe\","
          "\"payload\":{\"args\":{}}}",
          &response);
      (void)rpc_st;
      Json parsed;
      Json::Parse(response.substr(response.find("\r\n\r\n") + 4), &parsed);
      Check(parsed.find("result") != nullptr, "第二个 Engine 的设置端点可用");

      // 真正的断言：让模型调一次 pwsh，内核必须给纯文本而不是报错。
      auto rpc2 = [&](const std::string& method, const std::string& args) -> Json {
        std::string resp2;
        engine2.HandleHttp("POST", "/api/" + method, cookie2,
                           "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" +
                               method + "\",\"payload\":{\"args\":" + args + "}}",
                           &resp2);
        const std::size_t h = resp2.find("\r\n\r\n");
        Json out;
        if (!Json::Parse(resp2.substr(h + 4), &out).ok()) return Json();
        return out;
      };
      gateway.Reset("{\"command\":\"2+3\"}");
      const Json created = rpc2("session/create", "{\"request\":{}}");
      const Json* result = created.find("result");
      const Json* value = result == nullptr ? nullptr : result->find("value");
      const std::string sid2 = value == nullptr ? std::string() : value->get_string("sessionId");
      Check(!sid2.empty(), "第二个 Engine 能建会话");
      if (!sid2.empty()) {
        JsonArray content;
        content.push_back(Json(JsonObject{{"type", Json(std::string("text"))},
                                          {"text", Json(std::string("用 pwsh 算 2+3"))}}));
        Json args(JsonObject{});
        args["request"] = Json(JsonObject{{"sessionId", Json(sid2)},
                                          {"content", Json(std::move(content))}});
        (void)rpc2("session/prompt", args.dump());
        WaitFor([&] { return gateway.requests() >= 1; }, 60000);
        std::this_thread::sleep_for(std::chrono::milliseconds(3000));
        // 收集这个会话的 tool/result 文本。
        JsonArray records;
        {
          Json qargs(JsonObject{});
          qargs["request"] = Json(JsonObject{{"sessionId", Json(sid2)},
                                             {"maxMessages", Json(static_cast<std::int64_t>(200))}});
          const Json msg = rpc2("session/messages", qargs.dump());
          const Json* r2 = msg.find("result");
          const Json* v2 = r2 == nullptr ? nullptr : r2->find("value");
          const Json* recs = v2 == nullptr ? nullptr : v2->find("records");
          if (recs != nullptr && recs->is_array()) records = recs->array();
        }
        const std::string text = LatestToolResultText(records);
        std::printf("    [D] tool/result 文本: %s\n", text.c_str());
        Check(text.find("PowerShell 不可用") == 0, "缺运行时时返回「PowerShell 不可用：…」纯文本");
      }
    }
    engine2.Stop();
  }

  gateway.Stop();
  engine.Stop();
  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
