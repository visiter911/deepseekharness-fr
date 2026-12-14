// SPDX-License-Identifier: Apache-2.0
// src/actioncards/runtime.cc —— 装配层端口的进程级单例（线程安全的值交换）。
//
// 为什么用互斥 + 值拷贝而不是裸指针：act 端点跑在 WS 线程上，Engine::Stop 在另一个
// 线程摘端口；裸指针会让读侧拿到被析构的 this（与 questions 的
// SetReplyDispatcher 同一条纪律，那里用的是 std::function 的原子交换）。
#include "dsh/actioncards/runtime.h"

#include <chrono>
#include <mutex>

namespace dsh {
namespace actioncards {

std::int64_t NowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

namespace {

std::mutex& RuntimeMutex() {
  static std::mutex mutex;
  return mutex;
}

Runtime& RuntimeSlot() {
  static Runtime runtime;
  return runtime;
}

}  // namespace

void SetRuntime(Runtime runtime) {
  std::lock_guard<std::mutex> lock(RuntimeMutex());
  RuntimeSlot() = std::move(runtime);
}

Runtime GetRuntime() {
  std::lock_guard<std::mutex> lock(RuntimeMutex());
  return RuntimeSlot();
}

}  // namespace actioncards
}  // namespace dsh
