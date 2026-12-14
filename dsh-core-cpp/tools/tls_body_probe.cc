// SPDX-License-Identifier: Apache-2.0
// tools/tls_body_probe.cc —— 验证「同一域名第一次成功、带 toolresult 的大 body 第二次失败」。
//
// 背景（task-29）：用户报 TLS 握手失败 (ssl_err=5(syscall), errno=0)，且「只有带
// toolresult 的请求回不去」。源码里 "TLS 握手失败" 只出现在
// src/foundation/net_posix.cc 的 Handshake 失败返回，所以报错点是握手，不是读写。
// 本探针把两个变量分开：
//   * body 大小：0 / 1KB / 200KB（带 toolresult 的多轮请求体量级）；
//   * 连接次数与并发：顺序 N 次、并发 M 条（每请求新连接，与 openai.cc:497 一致）。
//
// task-129 增补（本文件本轮改动）：原先失败只打印裸 "timeout" 两个字，丢掉全部上下文。
// 现在失败一律打印「阶段 + 完整 Status(code/message/details) + 耗时 + 时刻」，
// 并把阶段拆成 connect / handshake / write / read 四段（见 Stage）。
//
// 为什么要拆 connect 与 handshake：dsh::Connect 把「TCP 建连」和「TLS 握手」打包在
// 同一个返回值里，调用方原本分不清是哪一段挂了，而 task-129 要判的正是前者。
//
// 为什么 connect 超时能被唯一识别：全仓只有三处产生 message 逐字 "timeout" 的
// kTransport 错误 —— net_posix.cc:100 的 ReadTimeoutStatus（带 details）、
// :1475 的 PosixListener::Accept（裸）、:1574 的 Connect poll 等待（裸）。
// 探针不做 accept，而读一旦改成四参（带截止时间）就会走 ReadTimeoutStatus 那条，
// message 仍是 "timeout" 但**带 details**；只要看到「裸 timeout 且无 details」，
// 就只可能是 :1574。本探针把 details 一并打印，正是为了让这条判别在运行时成立，
// 而不是靠读代码断言。
//
// 用法：
//   tls_body_probe <host> [port] [seq] [conc] [body_kb] [--connect-only]
// 例：tls_body_probe amr-link.open-design.ai 443 5 0 200
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <thread>
#include <vector>
#include <atomic>
#include <chrono>

#include "dsh/core/net.h"
#include "dsh/core/status.h"

namespace {

/// 单调时钟毫秒（只用于算耗时）。
std::int64_t MonoMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::steady_clock::now().time_since_epoch())
      .count();
}

/// 失败发生在哪个阶段。用枚举而不是字符串，统计时能按阶段聚合。
enum class Stage {
  kNone = 0,
  kConnect,    ///< TCP 连接本身失败（Connect 里 poll/SO_ERROR/DNS）
  kHandshake,  ///< TCP 已通、TLS 握手失败（Connect 返回的是握手错误）
  kWrite,
  kRead,
};

const char* StageName(Stage s) {
  switch (s) {
    case Stage::kNone: return "none";
    case Stage::kConnect: return "connect";
    case Stage::kHandshake: return "handshake";
    case Stage::kWrite: return "write";
    case Stage::kRead: return "read";
  }
  return "?";
}

/// dsh::Connect 把「TCP 连接」与「TLS 握手」打包在一个返回里，调用方从错误对象
/// 本身看不出是哪一段挂了。但两段的错误文本前缀是互斥的（见 net_posix.cc）：
///   * 握手失败一律以 "TLS 握手失败" / "TLS 握手超时" / "TLS 证书校验失败" 开头；
///   * TCP 段失败以 "timeout" / "connect failed" / "poll failed" / "不能解析主机名"
///     等开头。
/// 所以按前缀判别是可靠的，而不是猜测。这一步很关键：把握手失败算进 connect 会
/// 把「连接层的锅」和「握手层的锅」混在一起，而本任务要判的正是前者。
bool IsHandshakeMessage(const std::string& msg) {
  return msg.rfind("TLS ", 0) == 0;
}

/// 把 Connect 的失败再细分一层。判据只用 message 的前缀，因为 net_posix.cc 里
/// 每种失败都有互不相同的固定前缀（见该文件各 return 点）：
///   "不能解析主机名: ..."        ParseAddress 的 DNS 失败
///   "connect failed (errno N..)" connect(2) 立即返回非 EINPROGRESS
///   "timeout"                    1574 的 WaitOne 到点
///   "poll failed (errno N..)"    WaitOne 返回 -1
///   "getsockopt failed ..."      1578
///   "connect failed (errno N..)" 1581 的 SO_ERROR 非 0（同一前缀，靠 errno 值区分）
///   "socket failed" / "fcntl failed"  更早的建 fd 失败
/// 注意：不在这里「猜」——把 message 原样输出，分类只是给统计用的便利标签。
const char* ClassifyConnect(const std::string& msg) {
  if (msg.rfind("timeout", 0) == 0) return "poll-timeout";
  if (msg.rfind("不能解析主机名", 0) == 0) return "dns";
  if (msg.rfind("poll failed", 0) == 0) return "poll-error";
  if (msg.rfind("getsockopt failed", 0) == 0) return "getsockopt";
  if (msg.rfind("fcntl failed", 0) == 0) return "fcntl";
  if (msg.rfind("socket failed", 0) == 0) return "socket";
  if (msg.rfind("connect failed", 0) == 0) {
    // SO_ERROR 非 0 与 connect(2) 立即失败共用前缀，区分靠 errno 文本：
    // 前者是 SO_ERROR 的值（ECONNREFUSED/ETIMEDOUT/EHOSTUNREACH…），
    // 后者是 connect(2) 自己设的 errno。两者语义相同（连接没建立），
    // 所以合并成一类，不再细分，避免给出假的精度。
    return "connect-error";
  }
  return "other";
}

struct Result {
  bool handshake_ok = false;
  bool write_ok = false;
  std::size_t body_sent = 0;
  std::size_t bytes_read = 0;
  std::string error;
  Stage stage = Stage::kNone;
  /// 失败时的完整 Status 描述：code 名 / message / details（有则打）。
  std::string status_full;
  /// Connect 失败时的细分标签（成功时空）。
  std::string connect_class;
  std::int64_t elapsed_ms = 0;
  /// 失败时刻的墙钟时间（秒.毫秒），用于把多条失败对齐到时间线。
  std::string wall;
};

/// 当前墙钟时间，格式 HH:MM:SS.mmm（本地时区）。失败样本要能对时间线。
std::string WallClock() {
  using namespace std::chrono;
  const auto now = system_clock::now();
  const auto ms = duration_cast<milliseconds>(now.time_since_epoch()) % 1000;
  const std::time_t t = system_clock::to_time_t(now);
  std::tm tm{};
  localtime_r(&t, &tm);
  char buf[32];
  std::snprintf(buf, sizeof(buf), "%02d:%02d:%02d.%03d", tm.tm_hour, tm.tm_min,
                tm.tm_sec, static_cast<int>(ms.count()));
  return buf;
}

/// 把 Status 完整序列化成一行：code=... message="..." details=...
std::string FullStatus(const dsh::Status& st) {
  std::string s = "code=";
  s += dsh::ErrorCodeName(st.code());
  s += " message=\"" + st.message() + "\"";
  if (!st.details().empty()) s += " details=" + st.details();
  return s;
}

/// @param connect_only 只做 TCP 连接就 Close，不发请求。用来把「连接层」与
///        「握手+读写层」彻底分开：如果 connect_only 也失败，就与 HTTP/TLS 无关。
Result OneRun(const std::string& host, int port, std::size_t body_bytes, bool connect_only) {
  Result r;
  const std::int64_t t0 = MonoMs();
  r.wall = WallClock();

  dsh::ConnectOptions opt;
  opt.host = host;
  opt.port = static_cast<std::uint16_t>(port);
  opt.tls = !connect_only;
  opt.timeout_ms = 20000;

  std::unique_ptr<dsh::Connection> conn;
  const dsh::Status st = dsh::Connect(opt, &conn);
  if (!st.ok()) {
    r.error = st.message();
    // Connect 同时覆盖「TCP 连接」与「TLS 握手」两段，按错误文本前缀区分。
    if (IsHandshakeMessage(st.message())) {
      r.stage = Stage::kHandshake;
    } else {
      r.stage = Stage::kConnect;
      r.connect_class = ClassifyConnect(st.message());
    }
    r.status_full = FullStatus(st);
    r.elapsed_ms = MonoMs() - t0;
    return r;
  }
  r.handshake_ok = true;

  if (connect_only) {
    r.write_ok = true;  // 连接建立即算成功；不写不读。
    conn->Close();
    r.elapsed_ms = MonoMs() - t0;
    return r;
  }

  std::string body(body_bytes, 'x');
  const std::string head = "POST /v1/chat/completions HTTP/1.1\r\nHost: " + host +
                           "\r\nUser-Agent: dsh-probe/1.0\r\n"
                           "Content-Type: application/json\r\nAccept: */*\r\n"
                           "Connection: close\r\nContent-Length: " +
                           std::to_string(body.size()) + "\r\n\r\n";
  const dsh::Status w1 = conn->WriteAll(head.data(), head.size());
  if (!w1.ok()) {
    r.error = w1.message();
    r.stage = Stage::kWrite;
    r.status_full = FullStatus(w1);
    r.elapsed_ms = MonoMs() - t0;
    conn->Close();
    return r;
  }
  const dsh::Status w2 = conn->WriteAll(body.data(), body.size());
  if (!w2.ok()) {
    r.error = w2.message();
    r.stage = Stage::kWrite;
    r.status_full = FullStatus(w2);
    r.elapsed_ms = MonoMs() - t0;
    conn->Close();
    return r;
  }
  r.write_ok = true;
  r.body_sent = head.size() + body.size();

  // 读用**带截止时间**的四参 ReadSome，而不是三参。
  //
  // 为什么必须改（task-129 实测发现的第二个缺陷）：三参 ReadSome 在 TLS 路径上
  // 是**无限阻塞**的 —— net_posix.cc 的 TlsConnection::ReadImpl 在 bounded=false
  // 时用 1 秒 poll 无限重试，「没数据」永远不返回。实测跑到第 60 次时对端发完
  // 响应头就不再发数据也不关连接，探针卡在 tcp_recvmsg 里 **6 分钟以上**无法退出
  // （/proc/<pid>/stack 显示 sk_wait_data → tcp_recvmsg_locked，socket 仍是 ESTAB）。
  // 那会让「失败率统计」永远拿不到分子，看起来像探针没跑完。四参 ReadSome 到点
  // 返回 message 逐字 "timeout" 的 kTransport，能把这次读定格成一条可分类的失败。
  char buf[4096];
  for (int i = 0; i < 40; ++i) {
    std::size_t n = 0;
    const dsh::Status rd = conn->ReadSome(buf, sizeof(buf), &n, /*timeout_ms=*/20000);
    if (!rd.ok()) {
      r.error = rd.message();
      r.stage = Stage::kRead;
      r.status_full = FullStatus(rd);
      break;
    }
    if (n == 0) break;
    r.bytes_read += n;
    if (r.bytes_read > 65536) break;
  }
  conn->Close();
  r.elapsed_ms = MonoMs() - t0;
  return r;
}

/// 一次运行的输出行。成功打印关键量，失败打印完整诊断。
void PrintResult(const char* tag, int idx, const Result& r, bool connect_only) {
  if (r.handshake_ok && r.write_ok) {
    if (connect_only) {
      std::printf("  [%s %d] ok 阶段=connect 耗时=%lldms\n", tag, idx,
                  static_cast<long long>(r.elapsed_ms));
    } else {
      std::printf("  [%s %d] ok 握手=成功 写入=%zuB 读回=%zuB 耗时=%lldms\n", tag, idx,
                  r.body_sent, r.bytes_read, static_cast<long long>(r.elapsed_ms));
    }
    return;
  }
  // 失败：阶段 + 完整 Status + 耗时 + 时刻 + Connect 细分。
  std::printf("  [%s %d] FAIL 阶段=%s 耗时=%lldms 时刻=%s %s", tag, idx,
              StageName(r.stage), static_cast<long long>(r.elapsed_ms), r.wall.c_str(),
              r.status_full.c_str());
  if (r.stage == Stage::kConnect) {
    std::printf(" connect分类=%s", r.connect_class.c_str());
  }
  std::printf("\n");
}

/// 设备本机时区（Android）。打印出来，避免「时刻」被误读成宿主时区。
std::string LocalZoneNote() {
  const std::time_t t = std::time(nullptr);
  std::tm tm{};
  localtime_r(&t, &tm);
  char buf[64];
  std::strftime(buf, sizeof(buf), "%Z %z", &tm);
  return buf;
}

}  // namespace

int main(int argc, char** argv) {
  // 行缓冲：本探针的输出经常被重定向到文件（设备端 /data/local/tmp/*.log）后
  // 再 cat 回来。默认全缓冲会让「进程正卡在某次 connect 里」时日志一行都没有，
  // 恰好把最需要看的现场藏起来。改成行缓冲，卡住时也能看到已经跑到第几条。
  std::setvbuf(stdout, nullptr, _IOLBF, 0);
  const std::string host = argc > 1 ? argv[1] : "amr-link.open-design.ai";
  const int port = argc > 2 ? std::atoi(argv[2]) : 443;
  const int seq = argc > 3 ? std::atoi(argv[3]) : 5;
  const int conc = argc > 4 ? std::atoi(argv[4]) : 0;
  const std::size_t body_kb = argc > 5 ? static_cast<std::size_t>(std::atoi(argv[5])) : 0;
  const std::size_t body_bytes = body_kb * 1024;
  bool connect_only = false;
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--connect-only") == 0) connect_only = true;
  }

  std::printf("目标 %s:%d 顺序=%d 并发=%d body=%zuKB 模式=%s 时区=%s\n", host.c_str(), port,
              seq, conc, body_kb, connect_only ? "仅连接" : "TLS+HTTP",
              LocalZoneNote().c_str());

  int ok = 0;
  int fail = 0;
  // 按阶段/分类聚合，最后一次性打出来（100+ 次样本便于核对）。
  int fail_connect = 0, fail_handshake = 0, fail_write = 0, fail_read = 0;
  int cls_poll_timeout = 0, cls_dns = 0, cls_connect_error = 0, cls_other = 0;

  auto account = [&](const Result& r) {
    if (!(r.handshake_ok && r.write_ok)) {
      if (r.stage == Stage::kConnect) {
        ++fail_connect;
        if (r.connect_class == "poll-timeout") ++cls_poll_timeout;
        else if (r.connect_class == "dns") ++cls_dns;
        else if (r.connect_class == "connect-error") ++cls_connect_error;
        else ++cls_other;
      } else if (r.stage == Stage::kHandshake) {
        ++fail_handshake;
      } else if (r.stage == Stage::kWrite) {
        ++fail_write;
      } else if (r.stage == Stage::kRead) {
        ++fail_read;
      }
    }
  };

  for (int i = 1; i <= seq; ++i) {
    const Result r = OneRun(host, port, body_bytes, connect_only);
    account(r);
    if (r.handshake_ok && r.write_ok) {
      ++ok;
    } else {
      ++fail;
    }
    PrintResult("seq", i, r, connect_only);
  }

  if (conc > 0) {
    std::vector<std::thread> threads;
    std::vector<Result> results(static_cast<std::size_t>(conc));
    for (int t = 0; t < conc; ++t) {
      threads.emplace_back([&, t]() {
        results[static_cast<std::size_t>(t)] = OneRun(host, port, body_bytes, connect_only);
      });
    }
    for (auto& th : threads) th.join();
    for (int t = 0; t < conc; ++t) {
      const Result& r = results[static_cast<std::size_t>(t)];
      account(r);
      if (r.handshake_ok && r.write_ok) {
        ++ok;
      } else {
        ++fail;
      }
      PrintResult("conc", t, r, connect_only);
    }
  }

  std::printf("RESULT ok=%d fail=%d\n", ok, fail);
  if (fail > 0) {
    std::printf("FAILCLASS 阶段: connect=%d handshake=%d write=%d read=%d\n", fail_connect,
                fail_handshake, fail_write, fail_read);
  }
  if (fail_connect > 0) {
    std::printf("FAILCLASS connect细分: poll-timeout=%d dns=%d connect-error=%d other=%d\n",
                cls_poll_timeout, cls_dns, cls_connect_error, cls_other);
  }
  return fail == 0 ? 0 : 1;
}