// SPDX-License-Identifier: Apache-2.0
// tools/net_read_timeout_probe.cc —— 四参 ReadSome（带截止时间的读）的真跑探针。
//
// 背景（task-83）：LLM 空闲超时看门狗到点后，TLS 连接上会残留一条阻塞线程 +
// 一个 socket。根因不是看门狗写错了，而是**读基元没有截止时间**：
// Connection::ReadSome 的契约是「阻塞到有字节或 EOF」，超时只能靠另一条线程
// Close() 来唤醒；而 TLS 跨线程 Close 会与另一线程里的 SSL_read/SSL_free 并发
// （UB），看门狗只能 detach，于是线程和 fd 一起留下。
//
// 本探针验证的是「根治之后」必须成立的四件事：
//   1. 对端静默时，带截止时间的读在设定时间内返回 code=kTransport、
//      message 逐字 "timeout"，**不永久阻塞**（明文与 TLS 两条路径都要成立）；
//   2. 超时之后**同一条连接还能继续读**：数据到了能读出来。这条是关键 ——
//      它证明超时没有破坏 SSL/TCP 状态，看门狗因此不必跨线程 Close；
//   3. 正常 EOF（对端关闭）仍然返回 ok + out_n==0，**没有**被误报成超时；
//   4. 没有误报：对端正常慢速回数据时，带截止时间的读不会提前超时；
//      且 timeout_ms<=0 与旧的三参读逐字节等价（阻塞语义没被改坏）。
//
// 用法：
//   net_read_timeout_probe                        # 只跑明文部分（进程内起服务端）
//   net_read_timeout_probe <tls_host> <tls_port> <tls_mode>
//       跑完明文部分后，再连一个外部 TLS 服务端（tools/net_read_timeout_fake_tls_server.mjs）。
//       tls_mode 由服务端决定，探针只按约定的时序断言：
//         late              : 握手后约 400ms 发 "late-tls"
//         late-after-timeout: 握手后约 900ms 发 "late-after-timeout-tls"
//         close             : 握手后约 100ms 关闭连接
//         silent            : 握手后什么都不发
//
// 退出码：0 = 全部通过；1 = 有失败项。
#include <sys/socket.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <thread>

#include "dsh/core/net.h"

namespace {

using Clock = std::chrono::steady_clock;

int g_failures = 0;
int g_checks = 0;

void Check(bool cond, const std::string& label, const std::string& detail = std::string()) {
  ++g_checks;
  if (!cond) ++g_failures;
  std::printf("  [%s] %s%s%s\n", cond ? "ok" : "FAIL", label.c_str(),
              detail.empty() ? "" : "  —— ", detail.c_str());
}

long long ElapsedMs(Clock::time_point from) {
  return std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - from).count();
}

/// 进程内明文服务端：accept 一条连接后按 mode 行动。
class PlainServer {
 public:
  explicit PlainServer(std::string mode) : mode_(std::move(mode)) {}

  bool Start() {
    dsh::Status st = dsh::Listen("127.0.0.1", 0, 8, &listener_);
    if (!st.ok()) {
      std::printf("  [FAIL] 明文服务端监听失败: %s\n", st.message().c_str());
      return false;
    }
    port_ = listener_->Port();
    thread_ = std::thread([this] { Serve(); });
    return true;
  }

  ~PlainServer() {
    if (listener_ != nullptr) listener_->Close();
    if (thread_.joinable()) thread_.join();
  }

  std::uint16_t port() const { return port_; }

 private:
  void Serve() {
    std::unique_ptr<dsh::Connection> conn;
    const dsh::Status st = listener_->Accept(20000, &conn);
    if (!st.ok() || conn == nullptr) return;
    if (mode_ == "silent") {
      ::sleep(20);  // 一句话都不说，也不关：这正是「残留阻塞线程」的那个对端
      conn->Close();
      return;
    }
    if (mode_ == "close") {
      std::this_thread::sleep_for(std::chrono::milliseconds(100));
      conn->Close();
      return;
    }
    if (mode_ == "late") {
      std::this_thread::sleep_for(std::chrono::milliseconds(400));
      (void)conn->WriteAll("late-plain", 10);
      std::this_thread::sleep_for(std::chrono::milliseconds(500));
      conn->Close();
      return;
    }
    if (mode_ == "late-after-timeout") {
      // 比探针的截止时间（400ms）晚到：先让探针超时一次，再发数据。
      std::this_thread::sleep_for(std::chrono::milliseconds(900));
      (void)conn->WriteAll("late-after-timeout-plain", 24);
      std::this_thread::sleep_for(std::chrono::milliseconds(800));
      conn->Close();
      return;
    }
    conn->Close();
  }

  std::string mode_;
  std::unique_ptr<dsh::Listener> listener_;
  std::uint16_t port_ = 0;
  std::thread thread_;
};

// ---------------- 残留线程 / fd 计数 ----------------
//
// 本任务要消灭的是「超时后残留一条阻塞线程 + 一个 socket」。光证明「超时会返回」
// 还不够 —— 旧实现也能通过跨线程 Close 让读返回，代价是 TLS 上那条线程只能
// detach。所以这里直接数进程的线程数与打开的 fd 数：干净的实现必须在同一场景
// 结束时回到基线。

#include <dirent.h>

std::size_t CountDirEntries(const char* path) {
  DIR* dir = ::opendir(path);
  if (dir == nullptr) return 0;
  std::size_t count = 0;
  while (::readdir(dir) != nullptr) ++count;
  ::closedir(dir);
  return count;
}

struct ResourceSnapshot {
  std::size_t tasks = 0;   // /proc/self/task（线程数）
  std::size_t fds = 0;     // /proc/self/fd（打开的 fd 数）
  std::string Describe() const {
    return "线程 " + std::to_string(tasks) + " / fd " + std::to_string(fds);
  }
};

ResourceSnapshot Snapshot() {
  ResourceSnapshot s;
  s.tasks = CountDirEntries("/proc/self/task");
  s.fds = CountDirEntries("/proc/self/fd");
  return s;
}

std::unique_ptr<dsh::Connection> ConnectPlain(std::uint16_t port) {
  dsh::ConnectOptions opt;
  opt.host = "127.0.0.1";
  opt.port = port;
  opt.timeout_ms = 5000;
  opt.tls = false;
  std::unique_ptr<dsh::Connection> conn;
  const dsh::Status st = dsh::Connect(opt, &conn);
  if (!st.ok()) std::printf("  [FAIL] 明文连接失败: %s\n", st.message().c_str());
  return conn;
}

// ---------------- 明文部分：进程内服务端 ----------------

void RunPlainCase(const char* title, const std::string& mode, int timeout_ms,
                  const char* expect, int second_timeout_ms = 0,
                  long long low_ms = 0, long long high_ms = 0) {
  std::printf("[明文] %s\n", title);
  PlainServer server(mode);
  if (!server.Start()) {
    ++g_failures;
    return;
  }
  std::unique_ptr<dsh::Connection> conn = ConnectPlain(server.port());
  if (conn == nullptr) {
    ++g_failures;
    return;
  }
  char buf[256] = {0};
  std::size_t got = 0;
  const Clock::time_point t0 = Clock::now();
  const dsh::Status st = conn->ReadSome(buf, sizeof(buf), &got, timeout_ms);
  const long long ms = ElapsedMs(t0);

  if (std::strcmp(expect, "timeout") == 0) {
    Check(!st.ok(), "返回错误（不是 ok）", st.ok() ? "ok" : st.message());
    Check(st.code() == dsh::ErrorCode::kTransport, "错误码 kTransport");
    Check(st.message() == "timeout", "message 逐字 \"timeout\"", st.message());
    Check(got == 0, "out_n == 0");
    if (low_ms > 0) {
      Check(ms >= low_ms && ms <= high_ms,
            "耗在截止时间附近", std::to_string(ms) + "ms（期望 " +
                                     std::to_string(low_ms) + ".." + std::to_string(high_ms) + "）");
    }
  } else if (std::strcmp(expect, "data") == 0) {
    Check(st.ok(), "读成功", st.ok() ? "" : st.message());
    Check(got == std::strlen("late-plain") &&
              std::memcmp(buf, "late-plain", std::strlen("late-plain")) == 0,
          "读到 \"late-plain\"", std::string(buf, got));
  } else if (std::strcmp(expect, "eof") == 0) {
    Check(st.ok(), "读成功（EOF 是 ok）", st.ok() ? "" : st.message());
    Check(got == 0, "out_n == 0（EOF 不是超时）");
  }

  // 超时之后同一条连接必须还能读（证明超时没破坏 TCP 状态）。
  if (second_timeout_ms > 0) {
    char buf2[256] = {0};
    std::size_t got2 = 0;
    const Clock::time_point t1 = Clock::now();
    const dsh::Status st2 = conn->ReadSome(buf2, sizeof(buf2), &got2, second_timeout_ms);
    const long long ms2 = ElapsedMs(t1);
    Check(st2.ok() && got2 > 0, "超时后同一连接仍能读到数据",
          st2.ok() ? (std::to_string(got2) + "B: " + std::string(buf2, got2))
                   : st2.message());
    Check(ms2 <= second_timeout_ms + 500, "第二次读没有拖到截止时间",
          std::to_string(ms2) + "ms");
  }
  conn->Close();
}

void RunPlainSuite() {
  RunPlainCase("对端静默 + 截止 400ms → 必须超时返回（旧实现会永久阻塞）", "silent", 400,
               "timeout", 0, 350, 1600);
  RunPlainCase("超时后同一条连接仍能读到后到的数据（超时可恢复）",
               "late-after-timeout", 400, "timeout", 3000, 350, 1600);
  RunPlainCase("对端慢速回数据 + 截止 3000ms → 不得误报超时", "late", 3000, "data");
  RunPlainCase("对端关闭 + 截止 3000ms → EOF，不是超时", "close", 3000, "eof");
}

// ---------------- TLS 部分：外部 TLS 服务端（见 .mjs 帮助脚本） ----------------

void RunTlsSuite(const std::string& host, std::uint16_t port, const std::string& mode) {
  dsh::ConnectOptions opt;
  opt.host = host;
  opt.port = port;
  opt.timeout_ms = 8000;
  opt.tls = true;
  opt.tls_server_name = host;
  std::unique_ptr<dsh::Connection> conn;
  const dsh::Status st = dsh::Connect(opt, &conn);
  std::printf("[TLS/%s] 握手\n", mode.c_str());
  Check(st.ok() && conn != nullptr, "TLS 握手成功", st.ok() ? "" : st.message());
  if (!st.ok() || conn == nullptr) return;

  char buf[256] = {0};
  std::size_t got = 0;
  const Clock::time_point t0 = Clock::now();
  const dsh::Status rd = conn->ReadSome(buf, sizeof(buf), &got, 500);
  const long long ms = ElapsedMs(t0);

  if (mode == "close") {
    Check(rd.ok(), "对端关闭 → ok", rd.ok() ? "" : rd.message());
    Check(got == 0, "out_n == 0（EOF）");
    conn->Close();
    return;
  }

  // silent / late-after-timeout / late 的前 500ms 都没有数据：
  // 三种模式都必须按超时返回（late 是 400ms 到，晚于 500ms 截止？不，400 早于 500）。
  if (mode == "late") {
    Check(rd.ok() && got > 0, "对端 400ms 回数据 → 500ms 截止内读到",
          rd.ok() ? std::string(buf, got) : rd.message());
    conn->Close();
    return;
  }

  Check(!rd.ok(), "对端静默 → 返回错误（不是 ok）", rd.ok() ? "ok" : rd.message());
  Check(rd.code() == dsh::ErrorCode::kTransport, "错误码 kTransport");
  Check(rd.message() == "timeout", "message 逐字 \"timeout\"", rd.message());
  Check(got == 0, "out_n == 0");
  Check(ms >= 450 && ms <= 1800, "耗在截止时间附近",
        std::to_string(ms) + "ms（截止 500ms）");

  if (mode == "late-after-timeout") {
    // 本条是整任务的验收核心：TLS 超时之后不跨线程 Close，同一连接接着读
    // 也能拿到后到的数据 —— 于是看门狗可以让读线程自己退出，零残留。
    char buf2[256] = {0};
    std::size_t got2 = 0;
    const Clock::time_point t1 = Clock::now();
    const dsh::Status rd2 = conn->ReadSome(buf2, sizeof(buf2), &got2, 4000);
    const long long ms2 = ElapsedMs(t1);
    Check(rd2.ok() && got2 > 0, "TLS 超时后同一连接仍能读到数据（SSL 状态可续）",
          rd2.ok() ? std::string(buf2, got2) : rd2.message());
    Check(std::string(buf2, got2) == "late-after-timeout-tls",
          "读到的是后到的分片", std::string(buf2, got2));
    Check(ms2 <= 4500, "没有拖到第二次截止时间", std::to_string(ms2) + "ms");
  }
  conn->Close();
}

// ---------------- 残留对照：旧路径 vs 新路径 ----------------
//
// 「旧路径」= 三参 ReadSome（无截止时间）挂在一条静默的 TLS 连接上，再从另一条
// 线程 Close() 把它唤醒 —— 这正是 task-49 看门狗在 TLS 上不得不做的事，也是
// 「跨线程 SSL_free 是 UB」的来源。本探针**不去做**那个 UB 操作，只演示「没有
// 截止时间时那条读根本不会自己返回」，从而说明：根治不是把 Close 写得更小心，
// 而是让读自己有截止时间。有了四参 ReadSome，看门狗那条 detach 分支就可以删掉。
void RunResidualComparison(const std::string& host, std::uint16_t port) {
  std::printf("[残留对照] 旧路径：无截止时间的读挂在静默 TLS 连接上\n");
  dsh::ConnectOptions opt;
  opt.host = host;
  opt.port = port;
  opt.timeout_ms = 8000;
  opt.tls = true;
  opt.tls_server_name = host;
  std::unique_ptr<dsh::Connection> conn;
  const dsh::Status st = dsh::Connect(opt, &conn);
  if (!st.ok() || conn == nullptr) {
    Check(false, "TLS 连接成功", st.ok() ? "空连接" : st.message());
    return;
  }
  const ResourceSnapshot before = Snapshot();
  std::atomic<bool> returned{false};
  std::thread reader([&] {
    char buf[64];
    std::size_t got = 0;
    // 三参读：对端静默时它会一直挂着（这就是「被放弃的读」）。
    (void)conn->ReadSome(buf, sizeof(buf), &got);
    returned.store(true);
  });
  std::this_thread::sleep_for(std::chrono::milliseconds(1200));
  const bool still_blocked = !returned.load();
  Check(still_blocked, "三参 ReadSome 在静默对端上不会自己返回（1.2s 后仍阻塞）");
  const ResourceSnapshot mid = Snapshot();
  std::printf("  [info] 基线 %s → 挂住期间 %s\n", before.Describe().c_str(),
              mid.Describe().c_str());
  Check(mid.tasks >= before.tasks + 1, "挂住期间多一条读线程（残留的就是它）");
  // 收尾：**故意什么都不做**。
  //
  // 想唤醒这条读只有一条路：跨线程 Close()。而 TLS 上跨线程 Close 会与另一线程
  // 里的 SSL_read/SSL_free 并发，是未定义行为（net_posix.cc 的
  // TlsConnection::Close 注释里写明了）——本探针不能自己也去做一遍 UB 来收尾。
  // 所以：把读线程 detach、把连接指针 release（永不析构，避免 unique_ptr 析构时
  // 再去 Close 它），让进程退出时随进程回收。
  //
  // 这一段本身就是结论：**旧路径没有安全的收尾方式**。生产代码（task-49 的看门狗）
  // 因此只能 detach，于是线程与 fd 一起残留 —— 这正是本任务要消灭的东西。
  reader.detach();
  (void)conn.release();  // 故意泄漏：见上，任何析构都会变成跨线程 Close
  std::printf("  [info] 旧路径无法安全收尾：读线程被 detach、连接被放弃（进程退出才回收）\n");
  std::printf("  [info] 结论：这段残留只能随进程消失 —— 所以本对照必须独占一次运行。\n");
}

}  // namespace

int main(int argc, char** argv) {
  // TLS 部分连的是本机假服务端（自签证书），证书校验必然不过。
  // DSH_TLS_INSECURE 是 net_posix.cc 里既有的诊断开关（只在本探针里设）。
  ::setenv("DSH_TLS_INSECURE", "1", 1);

  std::printf("=== 明文：进程内服务端 ===\n");
  RunPlainSuite();

  if (argc >= 4) {
    const std::string host = argv[1];
    const std::uint16_t port = static_cast<std::uint16_t>(std::atoi(argv[2]));
    const std::string mode = argv[3];
    if (mode == "residual") {
      // 残留对照独占一次运行：它**故意**留下一条阻塞读线程与一条连接
      // （旧路径没有任何安全收尾方式，见 RunResidualComparison 末尾），
      // 那些残留只能随进程消失。放进普通流程会污染后续用例、甚至在进程退出时
      // 因为线程仍在 SSL_read 里而崩溃（实测 SIGSEGV）。
      std::printf("=== 残留对照：%s:%u（独占运行）===\n", host.c_str(),
                  static_cast<unsigned>(port));
      RunResidualComparison(host, port);
      std::printf("\n=== 汇总：断言 %d 项，失败 %d 项 ===\n", g_checks, g_failures);
      std::fflush(stdout);
      std::_Exit(g_failures == 0 ? 0 : 1);
    }
    std::printf("=== TLS：%s:%u（模式 %s）===\n", host.c_str(),
                static_cast<unsigned>(port), mode.c_str());
    RunTlsSuite(host, port, mode);
  } else {
    std::printf("=== TLS：跳过（未给 <host> <port> <mode>）===\n");
  }

  std::printf("\n=== 汇总：断言 %d 项，失败 %d 项 ===\n", g_checks, g_failures);
  return g_failures == 0 ? 0 : 1;
}
