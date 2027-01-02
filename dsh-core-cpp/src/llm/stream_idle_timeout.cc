// SPDX-License-Identifier: Apache-2.0
// src/llm/stream_idle_timeout.cc —— 空闲超时看门狗的实现（语义见头文件顶部注释）。
//
// 关键不变式（逐条对应原版 dsh-timeout/src/index.ts 的 idleWatchdog）：
//   1. 定时器只在「一次读仍未完成」期间计时，收到数据即重新计时
//      ↔ index.ts:123-128、154-159、184-187（本实现的「一次读」= State::demand_*，
//      没有 demand 时读线程停在条件变量上，调用方思考时间不计入空闲）；
//   2. 到点立即把超时交回调用方，不等被放弃的读返回 ↔ index.ts:145-149、171-183
//      （读线程按剩余预算做带截止时间的读，到点自己返回 —— 不存在「被放弃的读」）；
//   3. 超时映射成 LLM 失败码 TIMEOUT ↔ dsh-llm-pi-ai/src/adapter.ts:504-506
//      与 dsh-llm/src/error.ts:63。
//
// task-110 的改动（相对 task-49 的第一版）：
//   * ReadLoop 用 net.h:29-65 的四参 ReadSome（带截止时间），不再用三参阻塞读；
//   * Stop() 删除 cross_thread_close_ 的 detach 分支：TLS 也能 join，残留消失；
//   * 超时不再 Close 连接（net.h:52-53 承诺超时后同一连接仍可继续读）。
#include "dsh/llm/stream_idle_timeout.h"

#include <algorithm>
#include <cstring>

namespace dsh {

struct StreamIdleTimeout::State {
  std::mutex mu;
  std::condition_variable cv;
  /// 已预读到、调用方尚未取走的字节。
  std::string buf;
  /// 后台线程遇到的第一个错误；ok 表示没有错误。
  Status error;
  bool eof = false;
  /// 后台线程已退出（EOF 或出错）。
  bool done = false;
  /// 调用方要求停止（析构/Stop）：此后到达的字节一律丢弃，避免无人消费时缓冲增长。
  bool stop = false;
  /// 一次「未完成的读」是否仍在计时 —— 原版 idleWatchdog 的 outstanding next()。
  /// 只有它为 true 时后台线程才去读；没有它就停在 cv 上，所以调用方思考时间
  /// 不计入空闲（index.ts:123-128）。
  bool demand_active = false;
  /// 本次 demand 的绝对截止时间（单调毫秒）。收到数据时前移（index.ts:184-187 pulse）。
  std::int64_t demand_deadline_ms = 0;
  /// 最近一次「收到数据」的单调时钟毫秒数（诊断用）。
  std::int64_t last_activity_ms = 0;
  /// 连接：后台读线程独占读写；调用方只在「平台不支持带截止时间的读」的退路上
  /// 跨线程 Close（见文件头「平台能力」）。
  std::unique_ptr<Connection> conn;
};

namespace {

std::int64_t NowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::steady_clock::now().time_since_epoch())
      .count();
}

/// 后台线程读到的「本次调用到点」。
///
/// net.h:29-31 的契约把超时钉死成 code=kTransport + message 逐字 "timeout"，
/// 所以这里按这两个字段判别；它是**正常控制流**（继续/交还调用方），不是错误。
bool IsReadTimeout(const Status& st) {
  return !st.ok() && st.code() == ErrorCode::kTransport && st.message() == "timeout";
}

/// 本平台的 Connection 是否真支持带截止时间的读。
///
/// 判据是 NetCapabilities() 里的 "read-timeout=deadline"（task-83 专门为这件事
/// 加的能力标记，net_posix.cc 的 NetCapabilities 末尾）：POSIX 两个实现都 override
/// 了四参 ReadSome，所以报它；net_win.cc 继承 net.h:62 的默认实现（忽略
/// timeout_ms），能力串里没有这一段。
///
/// 用函数内 static 缓存：NetCapabilities() 首次调用会 dlopen 系统 libssl
/// （tls::Get 的单例），不能每次起看门狗都问一遍。
bool ReadDeadlineSupported() {
  static const bool supported =
      NetCapabilities().find("read-timeout=deadline") != std::string::npos;
  return supported;
}

}  // namespace

void StreamIdleTimeout::Start(std::unique_ptr<Connection> conn, int idle_timeout_ms) {
  if (conn == nullptr) return;
  // 原版 config.ts:460-467 只接受正有限数，没有「0 = 关闭」的哨兵；
  // 这里把 <=0 归一成默认 300000ms（config.ts:47）。
  timeout_ms_ = idle_timeout_ms > 0 ? idle_timeout_ms : kDefaultTimeoutMs;
  // 平台能力：POSIX 两个实现都真做了带截止时间的读，NetCapabilities() 会报
  // "read-timeout=deadline"（net_posix.cc 的 NetCapabilities 末尾）；net_win.cc
  // 继承 net.h:62 的默认实现（忽略 timeout_ms）。这决定收尾方式，见头文件。
  deadline_supported_ = ReadDeadlineSupported();
  state_ = std::make_shared<State>();
  state_->conn = std::move(conn);
  state_->last_activity_ms = NowMs();
  std::shared_ptr<State> state = state_;
  const int timeout_ms = timeout_ms_;
  const bool deadline_supported = deadline_supported_;
  worker_ = std::thread([state, timeout_ms, deadline_supported]() {
    ReadLoop(state, timeout_ms, deadline_supported);
  });
}

/// 后台预读循环：进程里只有这条线程碰 socket 的读。
void StreamIdleTimeout::ReadLoop(std::shared_ptr<State> state, int timeout_ms,
                                 bool deadline_supported) {
  std::string chunk(kPrefetchBytes, '\0');

  if (!deadline_supported) {
    // ---- 退路：平台没有带截止时间的读（只有 Windows，且它不支持 TLS）----
    //
    // 与 task-49 的第一版逐字节等价：阻塞读 + 调用方跨线程 Close 唤醒。
    // 保留它是因为 Windows 的 Connection 真的是「阻塞到有字节或 EOF」，
    // 没有截止时间可用；这里不假装能超时，收尾仍靠 Close（明文 TCP 上安全）。
    for (;;) {
      std::size_t got = 0;
      const Status st = state->conn->ReadSome(chunk.data(), chunk.size(), &got);
      std::lock_guard<std::mutex> lock(state->mu);
      state->last_activity_ms = NowMs();
      if (!st.ok()) {
        if (!state->stop) state->error = st;
        state->done = true;
        state->demand_active = false;
        state->cv.notify_all();
        break;
      }
      if (got == 0) {
        state->eof = true;
        state->done = true;
        state->demand_active = false;
        state->cv.notify_all();
        break;
      }
      if (state->stop) continue;  // 调用方已放弃这条流：丢弃，不占内存
      state->buf.append(chunk.data(), got);
      state->cv.notify_all();
    }
    state->conn->Close();
    return;
  }

  // ---- 主路径：带截止时间的读 ----
  //
  // 只有存在 demand 时才读（原版「timer 只覆盖 outstanding next」），每次阻塞
  // 最多 kReadSliceMs：Stop() 的 join 因此有上界，超时也不会把线程挂在 recv 里。
  for (;;) {
    int slice_ms = 0;
    {
      std::unique_lock<std::mutex> lock(state->mu);
      state->cv.wait(lock, [&state] {
        return state->stop || state->demand_active;
      });
      if (state->stop) break;
      const std::int64_t left = state->demand_deadline_ms - NowMs();
      if (left <= 0) {
        // 本次 demand 到点：把控制权交还调用方，**不碰连接**
        // （net.h:52-53：超时不表示连接坏了，同一连接可以继续读）。
        state->demand_active = false;
        state->cv.notify_all();
        continue;
      }
      slice_ms = static_cast<int>(left < kReadSliceMs ? left : kReadSliceMs);
    }
    std::size_t got = 0;
    const Status st = state->conn->ReadSome(chunk.data(), chunk.size(), &got, slice_ms);
    std::unique_lock<std::mutex> lock(state->mu);
    if (!st.ok() && !IsReadTimeout(st)) {
      if (!state->stop) state->error = st;
      state->done = true;
      state->demand_active = false;
      state->cv.notify_all();
      break;
    }
    if (st.ok() && got == 0) {
      state->eof = true;
      state->done = true;
      state->demand_active = false;
      state->cv.notify_all();
      break;
    }
    if (st.ok() && got > 0) {
      // 收到任何字节都刷新空闲锚点：原版「有进展就重新计时」（index.ts:184-187）。
      state->last_activity_ms = NowMs();
      if (state->demand_active) {
        state->demand_deadline_ms = state->last_activity_ms + timeout_ms;
      }
      if (state->stop) continue;  // 停止后到达的字节一律丢弃
      state->buf.append(chunk.data(), got);
      state->cv.notify_all();
    }
    // 本次切片到点（st 是 "timeout"）：回到循环顶部按剩余预算继续等，
    // 不是错误、也不会关连接。
  }
  state->conn->Close();
}

Status StreamIdleTimeout::ReadSome(void* buf, std::size_t n, std::size_t* out_n) {
  if (out_n != nullptr) *out_n = 0;
  if (buf == nullptr || n == 0 || out_n == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "StreamIdleTimeout: ReadSome 参数非法");
  }
  if (state_ == nullptr) {
    return Status::Error(ErrorCode::kLlmTransport,
                         "llm: 读失败（看门狗尚未接管连接）");
  }
  std::unique_lock<std::mutex> lock(state_->mu);
  // 已经没有在读的 demand：先把缓冲/收尾状态直接交出去，不为一次「立刻能满足」
  // 的读去启动定时器（原版 next() 也是在 iterator.next() 返回后才 pulse）。
  auto take_buffered = [&]() -> bool {
    if (state_->buf.empty()) return false;
    const std::size_t take = n < state_->buf.size() ? n : state_->buf.size();
    std::memcpy(buf, state_->buf.data(), take);
    state_->buf.erase(0, take);
    *out_n = take;
    return true;
  };
  if (take_buffered()) return Status();
  if (!state_->error.ok()) return state_->error;
  if (state_->eof || state_->done) return Status();  // EOF：ok + *out_n==0
  if (state_->stop) {
    return Status::Error(ErrorCode::kLlmAborted, "llm: 读已被调用方停止");
  }

  // 定时器从**这次读开始**计时，只有新数据到达才重新计时（原版 arm/pulse）。
  const std::int64_t deadline_ms = NowMs() + timeout_ms_;
  state_->demand_deadline_ms = deadline_ms;
  state_->demand_active = true;
  state_->cv.notify_all();

  for (;;) {
    if (take_buffered()) {
      state_->demand_active = false;
      return Status();
    }
    if (!state_->error.ok()) {
      state_->demand_active = false;
      return state_->error;
    }
    if (state_->eof || state_->done) {
      state_->demand_active = false;
      return Status();  // EOF：ok + *out_n==0
    }
    if (state_->stop) {
      state_->demand_active = false;
      return Status::Error(ErrorCode::kLlmAborted, "llm: 读已被调用方停止");
    }
    if (NowMs() >= deadline_ms) {
      // 到点：标记超时、结束本次 demand，然后**立刻**返回
      // （原版 index.ts:145-149：不能让调用方等过自己的截止时间）。
      timed_out_ = true;
      state_->demand_active = false;
      if (!deadline_supported_) {
        // 退路（Windows 明文）：读线程没有截止时间，只能跨线程 Close 唤醒它。
        // 同时置 stop：Close 唤醒的那次读会返回「closed」错误，不能让上层把它
        // 当成真的读错误（旧实现在这里也是先 stop 再 Close，行为保持一致）。
        state_->stop = true;
        lock.unlock();
        state_->conn->Close();
        lock.lock();
      }
      return Status::Error(
          ErrorCode::kLlmTimeout,
          "llm: 流式读空闲超时：连续 " + std::to_string(timeout_ms_) +
              "ms 未收到任何数据（相邻两个分片之间的空闲上限）");
    }
    // 取消探针：模型停顿/长思考时对端可能很久不发一个字节。只靠 on_delta 里的
    // cancelled() 要等下一个 chunk 才看得到；这里把等待切成 <=kCancelPollMs 的片，
    // 每片查一次探针，命中就立刻放弃本次读（不关连接、不置 timed_out_）。
    // 返回 kLlmAborted：读循环原样上抛 → call_model 非 ok → agent loop 的
    // cancelled() 分支以 turn/end{kind:"cancelled"} 收尾。
    if (cancel_probe_ && cancel_probe_()) {
      state_->demand_active = false;
      return Status::Error(ErrorCode::kLlmAborted,
                           "llm: 已按用户取消中止流式读（stream cancelled）");
    }
    const std::int64_t wake_ms = std::min(deadline_ms, NowMs() + kCancelPollMs);
    state_->cv.wait_until(lock, std::chrono::steady_clock::time_point(
                                    std::chrono::milliseconds(wake_ms)));
  }
}

/// 停止预读并回收线程（析构时也会走到这里）。
///
/// 主路径（POSIX/Android）：读线程的每次阻塞都有上界（kReadSliceMs），所以
/// **只置停止位 + join**，不跨线程 Close —— TLS 上跨线程 Close 会与另一线程里的
/// SSL_read/SSL_free 并发（net_posix.cc:1308-1326 的 TlsConnection::Close 注释），
/// 这也是 task-49 只能 detach、残留一条阻塞线程的根因。现在没有那个分支了。
///
/// 退路（Windows 明文）：读线程阻塞在无截止时间的 recv 上，必须先 Close 唤醒
/// （net_win.cc:271-274 的 WinConnection::Close 关句柄，recv 立刻返回
/// WSAENOTSOCK）。这条路上没有 TLS（NetCapabilities 报 tls=unsupported），
/// 跨线程 Close 不会踩 SSL 的并发问题。
void StreamIdleTimeout::Stop() {
  if (state_ == nullptr) return;
  {
    std::lock_guard<std::mutex> lock(state_->mu);
    state_->stop = true;
    state_->demand_active = false;
    state_->cv.notify_all();
  }
  if (worker_.joinable()) {
    if (!deadline_supported_) state_->conn->Close();
    worker_.join();
  }
  state_.reset();
}

StreamIdleTimeout::~StreamIdleTimeout() { Stop(); }

Status WriteAllCancellable(Connection* conn, const void* data, std::size_t n,
                           const std::function<bool()>& cancel_probe) {
  if (conn == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "WriteAllCancellable: conn is null");
  }
  const auto* bytes = static_cast<const char*>(data);
  // 16 KiB 一块：与预读块同量级，块间检查取消探针；每块的写等待最多 2s
  // （POSIX 真实现带截止时间；其它平台退化为阻塞写，只在块间检查探针）。
  constexpr std::size_t kWriteChunk = 16u * 1024u;
  constexpr int kWriteSliceMs = 2000;
  std::size_t sent = 0;
  while (sent < n) {
    if (cancel_probe && cancel_probe()) {
      return Status::Error(ErrorCode::kLlmAborted,
                           "llm: 已按用户取消中止请求写入（stream cancelled）");
    }
    const std::size_t take = std::min(kWriteChunk, n - sent);
    const Status st = conn->WriteAllWithTimeout(bytes + sent, take, kWriteSliceMs);
    if (!st.ok()) {
      // 写超时：这一块可能已经写出去了一部分（WriteAllWithTimeout 不回报进度），
      // 不能再重发同一块（会把请求流写坏）。先看是不是用户取消；不是就按写超时
      // 失败（可重试的传输错误，由上层重试策略决定）。
      if (st.code() == ErrorCode::kDisconnected && st.message() == "write timeout") {
        if (cancel_probe && cancel_probe()) {
          return Status::Error(ErrorCode::kLlmAborted,
                               "llm: 已按用户取消中止请求写入（stream cancelled）");
        }
        return Status::Error(ErrorCode::kTransport,
                             "llm: 写请求超时（对端 " + std::to_string(kWriteSliceMs) +
                                 "ms 内没有接收，请求已中止）");
      }
      return st;
    }
    sent += take;
  }
  return Status();
}

}  // namespace dsh
