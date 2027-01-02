// SPDX-License-Identifier: Apache-2.0
// src/core/server.h —— 监听驱动：accept 循环 → HTTP 解析 → WS 升级 → Engine。
//
// 单独一个类而不是塞进 Engine，因为：
//   * Engine 只管业务，不知道 socket 存在，便于在测试里直接喂 HTTP 字节；
//   * 线程归属清晰：每个连接一条读线程，Engine 的 mu_ 是唯一共享点。
#pragma once

#include <atomic>
#include <cstdint>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/net.h"

namespace dsh {

class Server final {
 public:
  Server(Engine* engine, std::string host, std::uint16_t port);
  ~Server();

  Server(const Server&) = delete;
  Server& operator=(const Server&) = delete;

  /// 绑定并开始 accept。
  Status Start();

  /// 停止 accept 并断开所有连接；阻塞到所有读线程退出。
  void Stop();

  /// @returns 实际监听端口（port 传 0 时由 OS 分配）。
  std::uint16_t port() const noexcept { return port_; }

 private:
  /// 一条连接的读循环；跑在独立线程上。
  void ServeConnection(std::unique_ptr<Connection> conn, std::string key);

  Engine* engine_;
  std::string host_;
  std::uint16_t port_ = 0;
  std::unique_ptr<Listener> listener_;
  std::thread accept_thread_;
  std::atomic<bool> stopping_{false};
  std::atomic<std::uint64_t> next_key_{1};

  std::mutex mu_;
  /// 活跃连接：key → 连接（Stop 时需要能强制关闭）。
  /// shared_ptr：ConnectionSink 也持一份，锁外发送时连接对象不会悬垂。
  std::map<std::string, std::shared_ptr<Connection>> connections_;
  std::vector<std::thread> readers_;
};

}  // namespace dsh
