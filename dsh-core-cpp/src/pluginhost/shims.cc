// SPDX-License-Identifier: Apache-2.0
// src/pluginhost/shims.cc —— 把 JS 侧的 React 运行时装进一个 QuickJS context。
//
// 为什么最终选了"生成头文件 + 原始字符串字面量"而不是"手写 C 字符串常量数组"：
//   1. shim 是 60 KB 的可读 JS（带中文注释）。手写成 "\n" 拼接的字符串常量，
//      改一行就要手工同步转义，既不可维护也无法 review；
//   2. 字节数组（{0x2f,...}）实测把 65 KB 源码膨胀成 448 KB 头文件，编译期
//      常量解析和可读性都更差；
//   3. C++11 原始字符串 R"DSHSHIM(...)DSHSHIM" 不转义、不需要转义表，体积
//      只比源码多一点点，且能在编译期就是 constexpr（没有运行时解析）。
//      唯一的坑是源码里不能出现 )DSHSHIM"——embed_shims.cmake 在生成前会用
//      正则检查，命中就直接 FATAL_ERROR，不会静默产出截断的字符串。
//   4. 生成物放构建目录（不签入仓库），源码与内嵌内容天然同步。
//
// 本文件只做两件事：
//   * 提供非内联的 InstallReactShims(JSContext*)，给 PluginHost 在 PrepareContext
//     之后调用；
//   * 提供 ShimsSelfCheck()，返回内嵌 shim 的清单（诊断用）。
// 真正的求值逻辑在 install_shims.h 里（inline），这样探针与宿主共用同一份实现。
#include "shims/install_shims.h"

#include <string>
#include <vector>

namespace dsh::pluginhost {

bool InstallReactShims(JSContext* ctx, std::string* error) {
  const shims::InstallResult result = shims::InstallShims(ctx);
  if (!result.ok) {
    if (error != nullptr) *error = result.error;
    return false;
  }
  return true;
}

std::vector<std::string> EmbeddedShimNames() {
  std::vector<std::string> names;
  names.reserve(shims::embedded::kShimSourceCount);
  for (unsigned int i = 0; i < shims::embedded::kShimSourceCount; ++i) {
    names.emplace_back(shims::embedded::kShimSources[i].name);
  }
  return names;
}

unsigned int EmbeddedShimBytes() {
  unsigned int total = 0;
  for (unsigned int i = 0; i < shims::embedded::kShimSourceCount; ++i) {
    total += shims::embedded::kShimSources[i].size;
  }
  return total;
}

}  // namespace dsh::pluginhost
