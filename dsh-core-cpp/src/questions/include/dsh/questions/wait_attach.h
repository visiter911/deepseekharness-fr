// SPDX-License-Identifier: Apache-2.0
// src/questions/include/dsh/questions/wait_attach.h —— userQuestions/attachWait 的宿主侧挂接表。
//
// ============================ 原版依据（逐条 file:line）============================
// 1) 端点是 **stream**，不是一元 RPC：
//      @deepseek-ai/dsh-user-questions/src/index.ts:220-225
//        @Remote({ mode: 'stream' })
//        async *attachWait(agent: Agent, callId: ToolCallId, signal: AbortSignal):
//            AsyncIterable<{ remainingMs: number }> {
//          this.assertLiveRoot(agent)
//          const wait = this.waits.get(agent)?.get(callId)
//          if (wait !== undefined) yield* wait.attach(signal)
//        }
//    —— 参数只有两个（agent / callId），第三个 signal 是取消通道，不上 wire（见 4）。
//    —— **没有登记中的等待时一个帧也不发**（那个 if），流直接结束。
//
// 2) 首帧与结束条件：
//      @deepseek-ai/dsh-user-questions/src/timed-wait.ts:45-69（TimedQuestionWait.attach）
//        async *attach(signal) {
//          if (signal.aborted || this.signal.aborted) return
//          if (this.claims.size === 0 && Date.now() >= this.deadline) {
//            this.close(this.timeout); return
//          }
//          ... yield { remainingMs: Math.max(0, this.deadline - Date.now()) }
//          await ended.promise        // 等「答案到达 / 超时 / 取消」三件事之一
//        }
//    —— 首帧只有一帧：{remainingMs}，是 **Host 现算的剩余毫秒**（不是每秒一滴）；
//       之后不再下发任何帧，等到等待被结算（答案/超时/取消）后流结束。
//    —— 若流开起来时已经过了 deadline 且没有其它 claim，原版先 close(timeout) 再返回：
//       一个帧都不发。
//
// 3) 下行的帧形状（帧里 value 就是上面的对象，不加信封）：
//      @deepseek-ai/dsh-api-gateway/src/stream-protocol.ts:254-257
//        RemoteStreamServerMessage = { type:'item'; streamId; value? }
//                                  | { type:'error'; streamId; error }
//                                  | { type:'end'; streamId }
//      @deepseek-ai/dsh-api-gateway/src/stream-server.ts:275-298
//        for await (const value of source) await this.send({ type:'item', streamId, value })
//        ... 生成器正常返回 -> await this.send({ type:'end', streamId })
//    —— 所以 wire 上逐字是：{"type":"item","streamId":"<id>","value":{"remainingMs":<number>}}
//       然后 {"type":"end","streamId":"<id>"}。
//      result 的 JSON Schema（Host 生成的描述符，可对拍）：
//        node_modules/@deepseek-ai/dsh-user-questions/lib/typert.host.js:170-174
//        {"type":"object","properties":{"remainingMs":{"type":"number"}},
//         "required":["remainingMs"],"additionalProperties":true}
//
// 4) 取消语义：
//      stream-server.ts:227-230 —— 客户端发 {"type":"cancel","streamId"} 时
//        stream.stop(new Error('Remote stream cancelled'))：中止逻辑流，迭代器收尾。
//      对 timed-wait 而言，claim 的释放就是 release()（timed-wait.ts:52-58）：
//        摘掉 claim、重新 schedule 宿主计时器 —— 关闭流只释放 claim，
//        **不会**结算这次提问，提问继续等（客户端可以再开一条流挂回来）。
//
// 5) claim 对宿主计时器的影响（**本内核未照抄，见下方偏差说明**）：
//      timed-wait.ts:33-38 —— schedule() 里若 this.signal.aborted || this.claims.size > 0 就直接 return：
//        有客户端挂着时宿主计时器**被摘掉**，倒计时完全由客户端负责
//        （客户端到点用 UserQuestionError('ASK_TIMED_OUT') 收口，index.ts:265-266
//        把 ASK_TIMED_OUT 映射成 {pending:true, callId}）。
//
// ============================ 本内核的对应关系 ============================
//   * 现有实现里「一次提问」= WaterfallBroker::AskQuestions 的阻塞等待
//     （src/questions/waterfall.cc:109-230），它自己用 wait_for(timeout_ms) 兜底 10 分钟。
//   * 本文件只补**挂接表**：ask_question 开始等之前登记 (agentId, callId, deadline)，
//     结算后注销；attachWait 流打开时把 sink 挂到这条等待上，下发一帧 remainingMs，
//     结算时补一帧 end。没有线程、没有轮询：帧只在「打开」与「结算」两个时刻发生，
//     与原版「一帧 + 结束」的帧序列一致。
//   * 偏差（明确登记）：宿主侧计时器**不因 claim 而抑制**（原版 timed-wait.ts:33-38）。
//     本内核的 ask_question 仍是 10 分钟宿主兜底；客户端倒计时归零后由它自己收起面板，
//     真正的 pending 结果仍由宿主超时产生。理由：UserQuestionError/ASK_TIMED_OUT 的
//     客户端回执路径属于 waterfall 结论词表改动（task-70），不在本任务里。
#pragma once

#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <unordered_map>

#include "dsh/core/status.h"

namespace dsh {
namespace questions {

/// userQuestions/attachWait 的进程级挂接表。
///
/// 线程模型：Register / Unregister 由跑 ask_question 的模型线程调用；
/// Open / Close / DropConnection / DropAll 由 WS 读线程（或 Stop）调用。
/// 所有入口都持同一把内部锁；发帧也在这把锁内（帧很小，且 sink 自己还有写锁）。
class WaitAttachHub final {
 public:
  /// @returns 进程内唯一实例（避免往 Engine 上加成员，减少与并行改动的冲突面）。
  static WaitAttachHub& Instance();

  WaitAttachHub(const WaitAttachHub&) = delete;
  WaitAttachHub& operator=(const WaitAttachHub&) = delete;

  /// 登记一条前台计时等待（ask_question 开跑前调用）。
  /// @param agent_id 会话 id（wire 上的 agentId）。
  /// @param call_id 写进 request.wait.callId 的那一个；必须与 attachWait 的入参一致。
  /// @param deadline_ms 宿主时钟的绝对截止时刻（unix 毫秒）。
  /// @returns 登记号，交给 Unregister。
  std::uint64_t Register(const std::string& agent_id, const std::string& call_id,
                         std::int64_t deadline_ms);

  /// 注销这条等待并唤醒所有挂接的流：每个流补一帧 end 后断开。
  /// 幂等：重复注销或已注销是空操作。
  void Unregister(std::uint64_t id);

  /// 打开一条 attachWait 流：
  ///   * 有登记中的等待 -> 立刻发一帧 {remainingMs}，把 sink 挂上，等 Unregister 时补 end；
  ///     此时 *attached_out = true。
  ///   * 没有登记中的等待（或已过 deadline）-> **一个 item 帧都不发**，*attached_out = false；
  ///     调用方必须按原版 stream-server.ts:297-298 补一帧 end
  ///     （原版生成器立刻返回 -> gateway 发 end）。
  /// @param send_text 往该流的物理连接写一个文本帧（由 Engine 适配 StreamSink）。
  /// @returns kOk 表示按原版语义处理完；kArgumentsInvalid 表示参数缺失。
  Status Open(const std::string& connection_key, const std::string& stream_id,
              const std::string& agent_id, const std::string& call_id,
              std::function<void(const std::string&)> send_text, bool* attached_out);

  /// 客户端 cancel / 连接断开：只摘掉这条流的挂接，**不结算**提问（原版 timed-wait.ts:52-58）。
  void Close(const std::string& connection_key, const std::string& stream_id);

  /// 一条连接断开：摘掉该连接上的全部挂接（避免悬垂 sink）。
  void DropConnection(const std::string& connection_key);

  /// 引擎 Stop：清空全部登记与挂接（不再发任何帧）。
  void DropAll();

  /// 诊断：当前登记中的等待数 / 挂接中的流数。
  std::size_t PendingWaitCount() const;
  std::size_t AttachedStreamCount() const;

 private:
  WaitAttachHub() = default;

  struct Attachment {
    std::string connection_key;
    std::string stream_id;
    std::function<void(const std::string&)> send_text;
  };
  struct Wait {
    std::string agent_id;
    std::string call_id;
    std::int64_t deadline_ms = 0;
    std::unordered_map<std::string, Attachment> attachments;  ///< key = connection_key + '\n' + stream_id
  };

  static std::string KeyOf(const std::string& agent_id, const std::string& call_id);
  static std::string AttachmentKey(const std::string& connection_key, const std::string& stream_id);

  mutable std::mutex mutex_;
  std::unordered_map<std::uint64_t, Wait> waits_;
  std::unordered_map<std::string, std::uint64_t> by_key_;
  std::uint64_t next_id_ = 1;
};

}  // namespace questions
}  // namespace dsh
