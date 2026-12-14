// SPDX-License-Identifier: Apache-2.0
// src/ffi/include/dsh/ffi/api.h —— Dart FFI / JNI 的 C ABI 边界。
//
// 设计约束：
//   * ABI 上只有 C 类型：dart:ffi 不认识 C++，异常也绝不能穿过边界；
//   * 所有权显式：所有出参串由 malloc 分配，统一用 dsh_free 释放；
//   * 句柄只在库内注册表里作键使用（调用方不冒充、不解引用），destroy 后的
//     旧句柄只会得到"已销毁"，不会变成悬垂指针。
#ifndef DSH_FFI_API_H_
#define DSH_FFI_API_H_

// 默认导出符号：即使 CMake 目标加了 -fvisibility=hidden 也仍然可见。
// C++ 消费者如果链接导入库，可在包含前定义 DSH_FFI_DLL_IMPORT 切成 dllimport；
// Dart 侧用 DynamicLibrary.open + lookup，不需要任何宏。
#if defined(_WIN32)
#if defined(DSH_FFI_DLL_IMPORT)
#define DSH_FFI_API __declspec(dllimport)
#else
#define DSH_FFI_API __declspec(dllexport)
#endif
#elif defined(__GNUC__) || defined(__clang__)
#define DSH_FFI_API __attribute__((visibility("default")))
#else
#define DSH_FFI_API
#endif

#ifdef __cplusplus
extern "C" {
#endif

/// 引擎句柄（不透明，不可解引用）。
typedef struct dsh_engine dsh_engine;

/// 创建参数。全字段可选：NULL / 0 取默认值。
typedef struct dsh_config {
  const char* home_dir;      ///< $DSH_HOME；NULL → 环境变量 DSH_HOME，再退回 ~/.dsh
  const char* bind_host;     ///< NULL → "127.0.0.1"
  unsigned short bind_port;  ///< 0 → 由 OS 分配（真正 Listen 时才确定）
  const char* launch_token;  ///< NULL → 自动生成 32 位十六进制
} dsh_config;

// dsh_engine_http 的返回码；0 成功，非 0 时 err_out 带可人读原因。
#define DSH_OK 0
#define DSH_ERR_INVALID_ARGUMENT 1
#define DSH_ERR_DESTROYED 2
#define DSH_ERR_INTERNAL 3
#define DSH_ERR_HANDLER 4

/// 创建引擎。
/// @param cfg 可为 NULL（等价于全默认）。
/// @param err_out 失败时写入 malloc 串（可为 NULL）；调用开始时被置 NULL。
/// @returns 失败返回 NULL；C++ 异常在此全部转成 err_out，不向外抛。
DSH_FFI_API dsh_engine* dsh_engine_create(const dsh_config* cfg, char** err_out);

/// 销毁引擎。NULL 与重复调用都是 no-op，可与其他线程的调用并发。
DSH_FFI_API void dsh_engine_destroy(dsh_engine* engine);

/// @returns 监听端口；bind_port=0 且 listener 尚未挂载时为 0。
DSH_FFI_API unsigned short dsh_engine_port(const dsh_engine* engine);

/// @returns launch token；指针归引擎所有，destroy 后失效；未知句柄返回 ""。
DSH_FFI_API const char* dsh_engine_token(const dsh_engine* engine);

/// 同步投递一个 HTTP 请求（Dart 侧应放在 isolate/线程里调用，本函数会阻塞）。
/// @param method NULL → "GET"。
/// @param path 原始 target，可含 query（如 "/?token=..."），原样转交给 router。
/// @param cookie_header 完整的 Cookie 头值，可为 NULL。
/// @param body 可为 NULL；二进制安全，长度以 body_len 为准。
/// @param resp_out 成功时写入 malloc 缓冲：完整 HTTP/1.1 响应字节（状态行+头+体），
///        已补 '\0' 便于当 C 串读，真实长度以 resp_len_out 为准。
/// @param resp_len_out 响应字节数（不含末尾 '\0'）。
/// @param err_out 非 0 返回时写入 malloc 串（可为 NULL）。
/// @returns 见上方 DSH_* 返回码。
/// @note 当前尚未挂载 wire/router，默认回 "HTTP/1.1 501 ..." + {"error":"not mounted"}。
DSH_FFI_API int dsh_engine_http(dsh_engine* engine,
                                const char* method, const char* path,
                                const char* cookie_header,
                                const char* body, int body_len,
                                char** resp_out, int* resp_len_out,
                                char** err_out);

/// 释放本库返回的所有缓冲（resp_out / err_out）。NULL 安全。
DSH_FFI_API void dsh_free(char* p);

/// 真正启动内核：建 Engine 并在 bind_host:bind_port 上 Listen。
/// @param home_dir $DSH_HOME；NULL 用 create 时的值。
/// @param cwd 会话默认工作目录；NULL 用进程 cwd。
/// @param llm_base_url OpenAI 兼容网关地址；NULL 用默认。
/// @param llm_api_key 可为 NULL（本地免 key 网关）。
/// @param llm_model 模型 id；NULL 用默认。
/// @param err_out 失败时 malloc 串。
/// @returns DSH_OK / DSH_ERR_*。重复调用返回 DSH_ERR_INVALID_ARGUMENT。
DSH_FFI_API int dsh_engine_start(dsh_engine* engine,
                                 const char* home_dir,
                                 const char* cwd,
                                 const char* llm_base_url,
                                 const char* llm_api_key,
                                 const char* llm_model,
                                 const char* default_workspace_root,
                                 char** err_out);

/// 停止内核：先停监听再停引擎。幂等。
DSH_FFI_API void dsh_engine_stop(dsh_engine* engine);

#ifdef __cplusplus
}  // extern "C"
#endif

#ifdef __cplusplus
// ---------------------------------------------------------------------------
// C++ 扩展：不属于 C ABI，只给本仓库内的 wire/router 挂载用。
// 放在 extern "C" 之外：std::function 穿 C ABI 是 UB，宁可显式隔离。
// ---------------------------------------------------------------------------
#include <functional>
#include <string>

#include "dsh/core/status.h"

namespace dsh::ffi {

/// 一次进站 HTTP 调用。已从 C ABI 拷贝，生命周期仅限 handler 执行期间。
struct HttpCall {
  std::string method;
  std::string path;           ///< 含 query 的原始 target
  std::string cookie_header;  ///< 可能为空
  std::string body;           ///< 二进制安全
};

/// 返回完整 HTTP/1.1 响应字节；返回失败的 Status 会被转成 dsh_engine_http 的 err_out。
using HttpHandler = std::function<Status(const HttpCall& call, std::string* resp_bytes)>;

/// 安装进站 handler；传空 HttpHandler 表示卸载（回落到 501）。线程安全。
DSH_FFI_API void SetHttpHandler(dsh_engine* engine, HttpHandler handler);

/// 不经 socket、直接把请求交给进程内引擎（安卓主路径用它省一次回环）。
/// @returns 引擎已在运行时 true 并写 resp；未启动返回 false。
DSH_FFI_API bool HandleHttpInProcess(dsh_engine* engine, const HttpCall& call,
                                     std::string* resp);

}  // namespace dsh::ffi
#endif

#endif  // DSH_FFI_API_H_
