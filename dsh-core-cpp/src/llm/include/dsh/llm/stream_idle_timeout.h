// SPDX-License-Identifier: Apache-2.0
// src/llm/include/dsh/llm/stream_idle_timeout.h —— LLM 流式读的**空闲**超时看门狗。
//
// 原版依据（逐条对照；第一条给出行为出处，其余给出数字与语义出处）：
//   * dsh-llm-pi-ai/src/adapter.ts:441-442
//       const streamIdleTimeoutMs = profile.streamIdleTimeoutMs
//       using watchdog = idleWatchdog(upstream, streamIdleTimeoutMs, 'LLM_STREAM_IDLE_TIMEOUT')
//   * dsh-timeout/src/index.ts:135-195 idleWatchdog 的语义：
//       - 定时器只在**一次读未完成**期间存在（index.ts:123-128 的注释：
//         “The timer exists only while next() is outstanding, so consumer think
//          time does not count as provider idle time”）——是**空闲**超时，不是总超时；
//       - 每次读到进展就重新计时（index.ts:154-159 arm()、:184-187 pulse()）；
//       - 到点由 TimeoutReason 结算这次读（index.ts:161-183）。
//   * dsh-timeout/src/index.ts:145-149：到点必须**立即**把超时交回调用方，
//       不等被放弃的读返回（“waiting for the iterator to observe the signal would
//       leave the caller waiting past its own deadline”）。
//   * dsh-llm-pi-ai/src/adapter.ts:504-506：超时映射成 LLM 失败码 TIMEOUT
//       （dsh-llm/src/error.ts:63），message 形如
//       “pi-ai stream idle timeout after ${streamIdleTimeoutMs}ms”。
//   * dsh-llm-pi-ai/src/config.ts:46-47
//       export const DEFAULT_STREAM_IDLE_TIMEOUT_MS = 300_000
//   * dsh-llm-pi-ai/src/config.ts:460-467：该值必须是正有限数，原版**没有**
//       “0 = 关闭” 的哨兵（同一段注释：zero 不是 disable sentinel）。因此本实现
//       把 <=0 当作「用默认值」，不提供关闭开关。
//
// 实现形状（task-110 重写；task-49 的第一版在 TLS 上只能 detach，见下）：
//   * 后台预读线程是**唯一**碰 socket 读的线程，调用方只在缓冲/条件变量上等，
//     不会有两个线程同时进 SSL_read。
//   * 调用方每次 ReadSome 登记一次「未完成的读」（State::demand_active，等价原版
//     的一次 next()），并把截止时间定为 now + 空闲上限；后台线程按**剩余空闲
//     预算**做带截止时间的读（net.h:29-65 的四参 ReadSome），到点由读线程自己
//     返回，再把「到点」交给调用方。这样「被放弃的读」不再存在。
//   * 超时**不关连接**：net.h:52-53 承诺「超时后同一连接仍可继续读」，所以超时只
//     结束本次 demand；连接由读线程在 Stop() 时才 Close()。
//   * 因此 TLS 与明文一视同仁：Stop() 永远 join，不再 detach、不再跨线程 Close
//     （跨线程 Close 会在另一线程正在 SSL_read 时 SSL_shutdown/SSL_free，
//     net_posix.cc:1308-1326 的 TlsConnection::Close 里写明了为什么不能这么干）。
//
// 平台能力：带截止时间的读只有 POSIX 实现真做了（net_posix.cc:1152 的
// TlsConnection::ReadSome、:1357 的 PosixConnection::ReadSome）；net_win.cc 继承
// net.h:62 的默认实现，忽略 timeout_ms（Windows 侧 tls=unsupported，本来就没有
// TLS 并发问题）。所以 Start() 读一次 NetCapabilities() 的
// “read-timeout=deadline” 标记：支持 → 超时只清 demand、Stop 只 join；
// 不支持 → 保留既有退路（超时/停止时跨线程 Close 唤醒读线程）。
//
// 调用方形状（两个 LLM 客户端都是这样接的）：
//   StreamIdleTimeout watchdog;
//   watchdog.Start(std::move(conn), req.idle_timeout_ms);
//   watchdog.ReadSome(buf, n, &got)                // 与 Connection::ReadSome 同形
#pragma once

#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>

#include "dsh/core/net.h"
#include "dsh/core/status.h"

namespace dsh {

/// 空闲超时看门狗：把阻塞读挪到后台线程，调用方按「距上次数据的时间」等待。
///
/// ReadSome 与 Connection::ReadSome（net.h:23-27）**同签名同语义**，所以两个
/// LLM 客户端（openai.cc 的 ExchangeJson 读循环、anthropic.cc 的
/// SocketReader::Fill）只要把原来持有的 Connection* 换成这个对象，读循环一行
/// 都不用改 —— 不新增抽象层、也不复制第二份读循环。
class StreamIdleTimeout final {
 public:
  /// 原版默认值 300000ms（dsh-llm-pi-ai/src/config.ts:47 DEFAULT_STREAM_IDLE_TIMEOUT_MS）。
  static constexpr int kDefaultTimeoutMs = 300000;

  /// 后台预读的单块大小；与 openai.cc 的 kReadChunk(16KiB) 同量级。
  static constexpr std::size_t kPrefetchBytes = 16u * 1024u;

  /// 后台线程单次阻塞读的上限（毫秒）。
  ///
  /// 读线程要能在 Stop() 时被 join 回收，而它阻塞在「带截止时间的读」里最长就是
  /// 这一次的预算（默认空闲上限 300s）。把每次阻塞切成 <=100ms 的片，Stop 的
  /// join 延迟才有上界（<=100ms + 调度抖动），同时不是忙等：空闲时线程停在
  /// 条件变量上，每秒最多 10 次 poll 唤醒。
  static constexpr int kReadSliceMs = 100;

  /// 取消探针的最长检查间隔（毫秒）。
  ///
  /// ReadSome 的等待最多等这么久就醒一次检查探针：对端长时间不发字节（模型停顿 /
  /// 长思考）时，用户按「停止」也要在 ~100ms 内被看到，而不是等下一个 chunk
  /// （on_delta 里的 cancelled() 只在收到数据时才有机会跑）或等满空闲超时。
  static constexpr int kCancelPollMs = 100;

  StreamIdleTimeout() = default;
  ~StreamIdleTimeout();

  StreamIdleTimeout(const StreamIdleTimeout&) = delete;
  StreamIdleTimeout& operator=(const StreamIdleTimeout&) = delete;

  /// 接管连接并起后台预读线程（写请求必须已经完成：看门狗只管读）。
  /// @param conn 已建立且请求已写完的连接，所有权转移进来。
  /// @param idle_timeout_ms 相邻两次收到数据之间的上限；<=0 用 kDefaultTimeoutMs
  ///        （原版 config.ts:460-467 不接受 0 值，不提供关闭语义）。
  void Start(std::unique_ptr<Connection> conn, int idle_timeout_ms);

  /// 兼容重载（过渡期，**参数已无意义**）：task-110 之前调用方要传
  /// cross_thread_close（TLS 传 false 让看门狗 detach）。现在收尾方式由平台能力
  /// 决定（见文件头「平台能力」），不再由调用方选。保留这个重载只是因为
  /// openai.cc / anthropic.cc 两个调用点不在本任务写入范围（正被 task-114 改）；
  /// 那两处改成两参调用后，这个重载即可删除。
  void Start(std::unique_ptr<Connection> conn, int idle_timeout_ms,
             bool /*cross_thread_close*/) {
    Start(std::move(conn), idle_timeout_ms);
  }

  /// 安装取消探针（可为空 = 不检查）。ReadSome 等待期间每 <=kCancelPollMs 调一次；
  /// 返回 true 时立即结束本次读：demand_active 清掉、返回 code=kLlmAborted 的 Status
  /// （不置 timed_out_、不关连接）。上层（openai.cc / anthropic.cc 的读循环）
  /// 把这个 Status 原样上抛 → call_model 非 ok → agent loop 的 cancelled() 分支
  /// 以 turn/end{kind:"cancelled"} 收尾。
  /// 探针在调用 ReadSome 的线程上执行（不是后台预读线程），所以可以安全读
  /// 会话的原子取消位。
  void SetCancelProbe(std::function<bool()> probe) { cancel_probe_ = std::move(probe); }

  /// 读至多 n 字节；ok 且 *out_n==0 表示对端关闭（与 net.h:23-27 的约定一致）。
  /// 相邻两次数据之间的间隔超过超时值时返回 code=kLlmTimeout 的 Status
  /// （原版 dsh-llm-pi-ai/src/adapter.ts:504-506 映射成 TIMEOUT）。
  /// 取消探针命中时返回 code=kLlmAborted（见 SetCancelProbe）。
  /// 超时/取消都**不关闭连接**（net.h:52-53）：同一对象可以继续读，直到析构/Stop。
  Status ReadSome(void* buf, std::size_t n, std::size_t* out_n);

  /// @returns 是否因空闲超时结束（连接仍可用，见 ReadSome 注释）。
  bool timed_out() const noexcept { return timed_out_; }

  /// @returns 生效的空闲上限（毫秒），诊断/测试用。
  int timeout_ms() const noexcept { return timeout_ms_; }

 private:
  struct State;
  static void ReadLoop(std::shared_ptr<State> state, int timeout_ms,
                       bool deadline_supported);
  void Stop();

  std::shared_ptr<State> state_;
  std::thread worker_;
  std::function<bool()> cancel_probe_;
  int timeout_ms_ = kDefaultTimeoutMs;
  /// 本平台的 Connection 是否真的支持带截止时间的读（NetCapabilities() 的
  /// “read-timeout=deadline”）。决定超时/停止时走「清 demand + join」还是
  /// 「跨线程 Close 唤醒 + join」。Android/POSIX 恒为 true。
  bool deadline_supported_ = true;
  bool timed_out_ = false;
};

/// 可取消的整段写（LLM 的请求头 + 请求体）。
///
/// 为什么需要它：`Connection::WriteAll` 在对端不读（TCP 接收窗口满）时会无限期
/// 阻塞在 send 上，且不看任何取消位 —— 用户按「停止」在这个阶段完全没反应。
/// 这里按 16 KiB 分块，每块用 `WriteAllWithTimeout(2000ms)`（POSIX 真实现；
/// 其它平台继承默认实现、退化为阻塞写），块前/块间检查取消探针；命中返回
/// code=kLlmAborted（调用方把它当读中断同一条路：call_model 非 ok → agent loop
/// 的 cancelled() 分支）。块写超时（kDisconnected + "write timeout"）时先再查一次
/// 探针（命中 → kLlmAborted），否则返回 kTransport：这一块可能已部分写出，不能
/// 重发（重发会把请求流写坏），由上层重试策略决定是否重试整个请求。
/// @param cancel_probe 可为空 = 不检查（退化成普通 WriteAll 的语义）。
Status WriteAllCancellable(Connection* conn, const void* data, std::size_t n,
                           const std::function<bool()>& cancel_probe);

}  // namespace dsh
