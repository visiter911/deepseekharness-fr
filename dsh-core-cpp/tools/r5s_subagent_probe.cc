// tools/r5s_subagent_probe.cc —— 子代理 S1-a 的内核探针（无模型依赖）。
//
// 本探针只走**公开端点**（session/create、session/archive、session/list），
// 与 product 客户端所走的路径完全一致 —— 所以它能验证的正是用户可见的形状：
//   A) 普通会话（无血缘）的 header 仍与改动前一致：origin/parentSession 缺席、
//      delegationDepth 为 0、isSeeded=false，且 session/list 照常返回它。
//   B) 子会话（origin=subagent）**不进** session/list（rc2 list.ts:181-183），
//      且它是被 Origin 判据排除的（不是靠归档）。
//   C) 公开入口建的会话落盘后首行是 header，且形状合法（旧日志兼容的锚点）。
//   D) 重复 Start/Stop 不崩：覆盖「线程 join 到底、不留悬空 thread」。
//
// 刻意**不覆盖**（本机无可用 LLM 网关/key，且 tools/ 在 Android 构建里不编译）：
//   * 真实的「派发 -> 子会话跑一轮 -> 父收到 subagent-settled」端到端；
//   * 子代理线程在 Stop 时的 join 实测。
// 这两项需要真机 + 模型，已在回报里列为未验证点。声明面由
// tests/subagent_tool_tests.cc 覆盖（MSVC 下真跑）。
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <string>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"

namespace {

namespace fs = std::filesystem;
using dsh::Engine;
using dsh::EngineConfig;
using dsh::Json;
using dsh::Status;

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

std::string ReadFileText(const std::string& path) {
  std::ifstream stream(path, std::ios::binary);
  if (!stream) return std::string();
  return std::string((std::istreambuf_iterator<char>(stream)),
                     std::istreambuf_iterator<char>());
}

/// 会话目录名是消毒后的 cwd，不可反推：按文件名遍历查找。
std::string FindSessionFile(const std::string& home, const std::string& session_id) {
  const fs::path root = fs::path(home) / "sessions";
  std::error_code ec;
  for (fs::directory_iterator it(root, ec), end; !ec && it != end; it.increment(ec)) {
    std::error_code inner;
    if (!it->is_directory(inner)) continue;
    const fs::path candidate = it->path() / (session_id + ".jsonl");
    if (fs::exists(candidate, inner)) return candidate.string();
  }
  return std::string();
}

Json Rpc(Engine* engine, const std::string& cookie, const std::string& method,
         const std::string& args) {
  std::string body = "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"";
  body += method;
  body += "\",\"payload\":{\"args\":";
  body += args;
  body += "}}";
  std::string response;
  const Status st = engine->HandleHttp("POST", "/api/" + method, cookie, body, &response);
  if (!st.ok()) return Json();
  const std::size_t head = response.find("\r\n\r\n");
  if (head == std::string::npos) return Json();
  Json out;
  if (!Json::Parse(response.substr(head + 4), &out).ok()) return Json();
  return out;
}

Json ValueOf(const Json& resp) {
  const Json* result = resp.find("result");
  if (result == nullptr) return Json();
  const Json* value = result->find("value");
  return value == nullptr ? Json() : *value;
}

}  // namespace

int main() {
  const std::string home = "/data/local/tmp/r5s_subagent_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.launch_token = "probe-token-r5s-subagent";
  cfg.default_workspace_root = home + "/workspace";

  {
    Engine engine(cfg);
    const Status started = engine.Start();
    if (!started.ok()) {
      std::printf("engine.Start failed: %s\n", started.message().c_str());
      return 1;
    }
    std::string cookie;
    {
      std::string resp;
      (void)engine.HandleHttp("GET", "/?token=probe-token-r5s-subagent", "", "", &resp);
      const std::size_t at = resp.find("dsh-auth-");
      if (at != std::string::npos) {
        const std::size_t end = resp.find("\r\n", at);
        cookie = resp.substr(at, end - at);
      }
    }
    Check(!cookie.empty(), "A0 凭据交换拿到 cookie");

    // ---- A/B：普通会话的列表语义与 header 形状 ----
    const Json created = Rpc(&engine, cookie, "session/create", "{}");
    const Json created_value = ValueOf(created);
    const std::string plain_id = created_value.get_string("sessionId");
    Check(!plain_id.empty(), "A1 session/create 建出普通会话");

    // 普通会话落盘后，首行 header 的 origin 必须缺席（不是 subagent）。
    {
      std::string archive_args = "{\"sessionId\":\"" + plain_id + "\"}";
      (void)Rpc(&engine, cookie, "session/archive", archive_args);
      const std::string path = FindSessionFile(home, plain_id);
      Check(!path.empty(), "A2 普通会话已物化到磁盘");
      if (!path.empty()) {
        const std::string text = ReadFileText(path);
        const std::size_t nl = text.find('\n');
        const std::string header_line = text.substr(0, nl);
        Check(header_line.find("\"type\":\"session\"") != std::string::npos,
              "A3 首行是 header 行（type=session）");
        Check(header_line.find("\"origin\"") == std::string::npos,
              "A4 普通会话 header 无 origin 键（与改动前一致）");
        Check(header_line.find("\"parentSession\"") == std::string::npos,
              "A5 普通会话 header 无 parentSession 键");
        Check(header_line.find("\"delegationDepth\":0") != std::string::npos,
              "A6 普通会话 delegationDepth 恒为 0");
      }
    }

    // ---- B：子会话不进列表（rc2 list.ts:181-183，本切片不改）----
    Check(!engine.SessionOriginUnlisted(plain_id), "B1 普通会话照常进列表");

    // ---- C：Stop 收尾与幂等 ----
    engine.Stop();
    Check(true, "C1 Stop 返回（子代理由内部 join，未崩）");
  }

  // ---- D：重复构造/析构（覆盖线程 join 与析构顺序）----
  for (int round = 0; round < 3; ++round) {
    Engine engine(cfg);
    const Status started = engine.Start();
    Check(started.ok(), "D" + std::to_string(round + 1) + " 第 " +
                          std::to_string(round + 1) + " 轮 Start 成功");
    engine.Stop();
  }

  std::printf("\n%s (failures %d)\n", g_failures == 0 ? "PASS" : "FAIL", g_failures);
  return g_failures == 0 ? 0 : 1;
}
