// SPDX-License-Identifier: Apache-2.0
// src/tools/include/dsh/tools/cancel_probe.h —— 前台命令的「用户取消」探针。
//
// 为什么要它：Engine::SessionCancel 只把会话的 atomic cancel_requested 置真，
// 而 shell / pwsh 的前台 Run 是在锁步轮询进程的循环里等待的 —— 没有这条探针，
// 按下「停止」后循环完全看不见取消，只能等命令自己结束或超时（用户实测
// `sleep 600` 点了停止还在跑）。
//
// 形状用裸函数指针而不是 std::function：探针在 fork 出来的子进程里没有意义，
// 但父进程的循环 5 ms 就会调一次，函数指针调用没有分配、没有锁，最省事。
#pragma once

namespace dsh {
namespace tools {

/// 返回 true 表示用户已要求取消这次前台命令。
using CancelProbe = bool (*)();

}  // namespace tools
}  // namespace dsh
