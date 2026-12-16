// SPDX-License-Identifier: Apache-2.0
#include "dsh/ffi/api.h"

#include <atomic>
#include <climits>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <cstdlib>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <utility>

#include "dsh/core/bytes.h"
#include "dsh/core/engine.h"
#include "dsh/core/server.h"

// ---------------------------------------------------------------------------
// 线程安全模型
//
// 裸句柄 dsh_engine* 只被当作 map 的键使用（比较地址，从不解引用），
// 真正的状态挂在 shared_ptr 里。于是"调用中途 destroy"最坏只是拿到
// DSH_ERR_DESTROYED，不会出现悬垂解引用；最后一个在途调用释放引用后
// 状态自然析构，不需要引用计数手写回收。
// ---------------------------------------------------------------------------

/// 真正跑起来的引擎（Engine + Server）。未 start 时为空。
struct EngineImpl {
  std::unique_ptr<dsh::Engine> engine;
  std::unique_ptr<dsh::Server> server;
};

/// 引擎实现体。句柄销毁后由 shared_ptr 保活到最后一个在途调用结束。
struct EngineState {
  mutable std::mutex mu;
  std::string home_dir;
  std::string bind_host;
  std::string token;
  unsigned short bind_port = 0;
  dsh::ffi::HttpHandler handler;  ///< 空 = wire/router 尚未挂载，http 回落 501
  /// start 之后非空；stop / destroy 时先置空再析构，避免在途调用看到半销毁状态。
  std::unique_ptr<EngineImpl> impl;
};

/// 不透明句柄的实际布局：对外不可见（头文件里只有前置声明）。
struct dsh_engine {
  mutable std::mutex mu;
  std::shared_ptr<EngineState> state;
  std::atomic<bool> destroyed{false};
};

namespace {

// 全局注册表：句柄地址 -> 句柄所有权。只在这里做句柄的创建与注销。
std::mutex g_registry_mu;
std::unordered_map<const dsh_engine*, std::shared_ptr<dsh_engine>> g_registry;

/// 取句柄所有权；未知/已销毁返回空。
std::shared_ptr<dsh_engine> AcquireHandle(const dsh_engine* raw) {
  if (raw == nullptr) return nullptr;
  std::lock_guard<std::mutex> lock(g_registry_mu);
  const auto it = g_registry.find(raw);
  if (it == g_registry.end()) return nullptr;
  return it->second;
}

/// 取引擎状态；句柄未知或已销毁时 state 为空。
struct Acquired {
  std::shared_ptr<dsh_engine> handle;
  std::shared_ptr<EngineState> state;
};

Acquired AcquireEngine(const dsh_engine* raw) {
  Acquired out;
  out.handle = AcquireHandle(raw);
  if (!out.handle) return out;
  // 与 destroy 同一把锁：要么在 destroy 之前拿到 state，要么看到 destroyed。
  std::lock_guard<std::mutex> lock(out.handle->mu);
  if (!out.handle->destroyed.load(std::memory_order_acquire)) {
    out.state = out.handle->state;
  }
  return out;
}

/// malloc 一份可被 dsh_free 释放的 C 串；失败返回 nullptr。
char* MallocCopy(const char* data, std::size_t size) {
  char* buf = static_cast<char*>(std::malloc(size + 1));
  if (buf == nullptr) return nullptr;
  if (size != 0) std::memcpy(buf, data, size);
  buf[size] = '\0';
  return buf;
}

/// 写 err_out（可为 NULL）。长度截断到 INT_MAX 以下没有意义，这里不截断。
///
/// 所有权：错误串用 std::malloc 分配，调用方读完必须用 dsh_free 释放
/// （Dart 侧 native_kernel.dart 的 freeResult 就是这么做的——1.9.21 审计低 #18
/// 之前那里只释放了指针容器、没释放字符串本体）。
/// err_out 未预先置空时也先把旧值置空，避免把分配失败的 nullptr 留给调用方误按
/// 「有错误」解读；所有错误路径要么写成功、要么保持 nullptr。
void SetError(char** err_out, const char* message) {
  if (err_out == nullptr) return;
  if (message == nullptr) {
    *err_out = nullptr;
    return;
  }
  // 先分配再把结果写回：分配失败时调用方看到 nullptr，而不是半句话。
  char* const copy = MallocCopy(message, std::strlen(message));
  *err_out = copy;
}

/// 未挂载 wire/router 时的兜底响应：完整的 HTTP/1.1 字节，客户端可直接喂给
/// 它现有的 HTTP 解析路径，不需要为"错误也是一个 C 结构体"再开一条分支。
std::string NotMountedResponse() {
  static constexpr char kBody[] = "{\"error\":\"not mounted\"}";
  std::string out;
  out.reserve(160);
  out += "HTTP/1.1 501 Not Implemented\r\n";
  out += "content-type: application/json; charset=utf-8\r\n";
  out += "content-length: ";
  out += std::to_string(sizeof(kBody) - 1);
  out += "\r\n";
  out += "connection: keep-alive\r\n";
  out += "\r\n";
  out += kBody;
  return out;
}

/// 读环境变量；MSVC 的 getenv 会报 C4996，用 _dupenv_s 走同一语义。
std::string GetEnv(const char* name) {
#if defined(_MSC_VER)
  char* value = nullptr;
  std::size_t len = 0;
  if (_dupenv_s(&value, &len, name) != 0 || value == nullptr) return std::string();
  std::string out(value);
  std::free(value);
  return out;
#else
  const char* value = std::getenv(name);
  return value != nullptr ? std::string(value) : std::string();
#endif
}

/// $DSH_HOME 的默认值：环境变量 DSH_HOME，其次 ~/.dsh。
std::string DefaultHomeDir() {
  std::string env = GetEnv("DSH_HOME");
  if (!env.empty()) return env;
  std::string home = GetEnv("USERPROFILE");
  if (home.empty()) home = GetEnv("HOME");
  if (home.empty()) return std::string(".dsh");
  home += "/.dsh";
  return home;
}

}  // namespace

extern "C" {

dsh_engine* dsh_engine_create(const dsh_config* cfg, char** err_out) {
  if (err_out != nullptr) *err_out = nullptr;
  // C ABI 边界不能抛：任何 C++ 异常都必须在这里变成 err_out。
  try {
    auto handle = std::make_shared<dsh_engine>();
    auto state = std::make_shared<EngineState>();

    state->home_dir = (cfg != nullptr && cfg->home_dir != nullptr)
                          ? std::string(cfg->home_dir)
                          : DefaultHomeDir();
    // 把 home 目录导出成环境变量，让底层（net_posix 的 TLS 加载器）
    // 能定位宿主复制过来的 <homeDir>/ssl/libssl.so。
    // 为什么用环境变量而不是参数：TLS 加载器是 getter 式的自由函数，
    // 没有上下文参数可传；而这里恰好是进程内单实例的启动点。
    if (!state->home_dir.empty()) {
      ::setenv("DSH_HOME", state->home_dir.c_str(), 1);
    }
    state->bind_host = (cfg != nullptr && cfg->bind_host != nullptr)
                           ? std::string(cfg->bind_host)
                           : std::string("127.0.0.1");
    state->bind_port = (cfg != nullptr) ? cfg->bind_port : 0;
    if (cfg != nullptr && cfg->launch_token != nullptr && cfg->launch_token[0] != '\0') {
      state->token = cfg->launch_token;
    } else {
      // 32 位十六进制与 Node 版 launch token 形状一致；缺省值绝不可是常量，
      // 否则同机两个实例会互相通过凭据校验。
      state->token = dsh::HexEncode(dsh::Bytes(dsh::RandomBytes(16)));
    }
    handle->state = std::move(state);

    {
      std::lock_guard<std::mutex> lock(g_registry_mu);
      g_registry.emplace(handle.get(), handle);
    }
    return handle.get();
  } catch (const std::exception& e) {
    SetError(err_out, e.what());
    return nullptr;
  } catch (...) {
    SetError(err_out, "unknown C++ exception while creating engine");
    return nullptr;
  }
}

void dsh_engine_destroy(dsh_engine* engine) {
  if (engine == nullptr) return;
  std::shared_ptr<dsh_engine> handle;
  try {
    std::lock_guard<std::mutex> lock(g_registry_mu);
    const auto it = g_registry.find(engine);
    if (it == g_registry.end()) return;  // 重复销毁 / 未知句柄
    handle = std::move(it->second);
    g_registry.erase(it);
  } catch (...) {
    return;  // 注销失败时宁可泄漏也不抛过 C ABI
  }
  // 先立标志再丢状态：在途调用要么完整跑完，要么拿到 DSH_ERR_DESTROYED。
  {
    std::lock_guard<std::mutex> lock(handle->mu);
    handle->destroyed.store(true, std::memory_order_release);
    handle->state.reset();
  }
}

unsigned short dsh_engine_port(const dsh_engine* engine) {
  try {
    const Acquired acquired = AcquireEngine(engine);
    return acquired.state ? acquired.state->bind_port : 0;
  } catch (...) {
    return 0;
  }
}

const char* dsh_engine_token(const dsh_engine* engine) {
  try {
    const Acquired acquired = AcquireEngine(engine);
    // 指针归引擎所有：注册表持有 state 直到 destroy，所以 destroy 前一直有效。
    return acquired.state ? acquired.state->token.c_str() : "";
  } catch (...) {
    return "";
  }
}

int dsh_engine_http(dsh_engine* engine, const char* method, const char* path,
                    const char* cookie_header, const char* body, int body_len,
                    char** resp_out, int* resp_len_out, char** err_out) {
  if (err_out != nullptr) *err_out = nullptr;
  if (resp_out != nullptr) *resp_out = nullptr;
  if (resp_len_out != nullptr) *resp_len_out = 0;

  if (resp_out == nullptr || resp_len_out == nullptr) {
    SetError(err_out, "resp_out and resp_len_out must not be NULL");
    return DSH_ERR_INVALID_ARGUMENT;
  }
  if (path == nullptr || path[0] == '\0') {
    SetError(err_out, "path must not be NULL or empty");
    return DSH_ERR_INVALID_ARGUMENT;
  }
  if (body_len < 0) {
    SetError(err_out, "body_len must be >= 0");
    return DSH_ERR_INVALID_ARGUMENT;
  }
  if (body == nullptr && body_len > 0) {
    SetError(err_out, "body is NULL but body_len > 0");
    return DSH_ERR_INVALID_ARGUMENT;
  }

  try {
    const Acquired acquired = AcquireEngine(engine);
    if (!acquired.state) {
      SetError(err_out, "engine is NULL, unknown or already destroyed");
      return DSH_ERR_DESTROYED;
    }

    dsh::ffi::HttpCall call;
    call.method = (method != nullptr && method[0] != '\0') ? method : "GET";
    call.path = path;
    if (cookie_header != nullptr) call.cookie_header = cookie_header;
    if (body != nullptr && body_len > 0) {
      call.body.assign(body, static_cast<std::size_t>(body_len));
    }

    // handler 拷出来再调：调用期间不持锁，避免业务代码在 handler 里回调本库时自锁。
    dsh::ffi::HttpHandler handler;
    {
      std::lock_guard<std::mutex> lock(acquired.state->mu);
      handler = acquired.state->handler;
    }

    std::string resp;
    if (handler) {
      const dsh::Status status = handler(call, &resp);
      if (!status.ok()) {
        const std::string& message = status.message();
        SetError(err_out, message.empty() ? "http handler failed" : message.c_str());
        return DSH_ERR_HANDLER;
      }
    } else {
      resp = NotMountedResponse();
    }

    const std::size_t size = resp.size();
    if (size > static_cast<std::size_t>(INT_MAX)) {
      SetError(err_out, "response exceeds INT_MAX bytes");
      return DSH_ERR_INTERNAL;
    }
    char* buf = MallocCopy(resp.data(), size);
    if (buf == nullptr) {
      SetError(err_out, "out of memory while allocating response buffer");
      return DSH_ERR_INTERNAL;
    }
    *resp_out = buf;
    *resp_len_out = static_cast<int>(size);
    return DSH_OK;
  } catch (const std::exception& e) {
    SetError(err_out, e.what());
    return DSH_ERR_INTERNAL;
  } catch (...) {
    SetError(err_out, "unknown C++ exception while handling http request");
    return DSH_ERR_INTERNAL;
  }
}

void dsh_free(char* p) { std::free(p); }

}  // extern "C"

namespace dsh::ffi {

void SetHttpHandler(dsh_engine* engine, HttpHandler handler) {
  // void 签名没有 err_out 通道，因此这里只能吞掉异常：挂载失败等价于保持未挂载。
  try {
    const Acquired acquired = AcquireEngine(engine);
    if (!acquired.state) return;
    std::lock_guard<std::mutex> lock(acquired.state->mu);
    acquired.state->handler = std::move(handler);
  } catch (...) {
    return;
  }
}

extern "C" {

int dsh_engine_start(dsh_engine* engine,
                     const char* home_dir,
                     const char* cwd,
                     const char* llm_base_url,
                     const char* llm_api_key,
                     const char* llm_model,
                     const char* default_workspace_root,
                     char** err_out) {
  if (err_out != nullptr) *err_out = nullptr;
  try {
    const Acquired acquired = AcquireEngine(engine);
    if (!acquired.state) {
      SetError(err_out, "engine is NULL, unknown or already destroyed");
      return DSH_ERR_DESTROYED;
    }
    std::lock_guard<std::mutex> lock(acquired.state->mu);
    if (acquired.state->impl != nullptr) {
      SetError(err_out, "engine already started");
      return DSH_ERR_INVALID_ARGUMENT;
    }

    dsh::EngineConfig cfg;
    cfg.home_dir = (home_dir != nullptr && home_dir[0] != '\0')
                       ? std::string(home_dir)
                       : acquired.state->home_dir;
    cfg.cwd = (cwd != nullptr && cwd[0] != '\0') ? std::string(cwd) : std::string();
    cfg.bind_host = acquired.state->bind_host;
    cfg.bind_port = acquired.state->bind_port;
    cfg.launch_token = acquired.state->token;
    if (llm_base_url != nullptr && llm_base_url[0] != '\0') {
      cfg.llm_base_url = llm_base_url;
    }
    if (llm_api_key != nullptr) cfg.llm_api_key = llm_api_key;
    if (llm_model != nullptr && llm_model[0] != '\0') cfg.llm_model = llm_model;
    if (default_workspace_root != nullptr && default_workspace_root[0] != '\0') {
      cfg.default_workspace_root = default_workspace_root;
    }

    auto impl = std::make_unique<EngineImpl>();
    impl->engine = std::make_unique<dsh::Engine>(cfg);
    const dsh::Status started = impl->engine->Start();
    if (!started.ok()) {
      SetError(err_out, started.message().c_str());
      return DSH_ERR_INTERNAL;
    }
    impl->server = std::make_unique<dsh::Server>(impl->engine.get(),
                                                 cfg.bind_host, cfg.bind_port);
    const dsh::Status listening = impl->server->Start();
    if (!listening.ok()) {
      impl->engine->Stop();
      SetError(err_out, listening.message().c_str());
      return DSH_ERR_INTERNAL;
    }
    acquired.state->bind_port = impl->server->port();
    acquired.state->impl = std::move(impl);
    return DSH_OK;
  } catch (const std::exception& e) {
    SetError(err_out, e.what());
    return DSH_ERR_INTERNAL;
  } catch (...) {
    SetError(err_out, "unknown C++ exception while starting engine");
    return DSH_ERR_INTERNAL;
  }
}

void dsh_engine_stop(dsh_engine* engine) {
  try {
    const Acquired acquired = AcquireEngine(engine);
    if (!acquired.state) return;
    std::unique_ptr<EngineImpl> impl;
    {
      std::lock_guard<std::mutex> lock(acquired.state->mu);
      impl = std::move(acquired.state->impl);
    }
    if (impl == nullptr) return;
    // 先停监听（拒新连接），再停引擎（清理流），顺序不能反。
    if (impl->server != nullptr) impl->server->Stop();
    if (impl->engine != nullptr) impl->engine->Stop();
  } catch (...) {
    return;
  }
}

}  // extern "C"

// 这里**不能**再写 `namespace dsh::ffi {`：本文件外层已经是 `namespace dsh::ffi`
// （:316 打开），重复打开会把 HandleHttpInProcess 定义进 `dsh::ffi::dsh::ffi`，
// 与 api.h:137 的声明不是同一符号（1.9.21 审计中 #9）。
bool HandleHttpInProcess(dsh_engine* engine, const HttpCall& call, std::string* resp) {
  try {
    const Acquired acquired = AcquireEngine(engine);
    if (!acquired.state) return false;
    ::dsh::Engine* impl = nullptr;
    {
      std::lock_guard<std::mutex> lock(acquired.state->mu);
      if (acquired.state->impl != nullptr) impl = acquired.state->impl->engine.get();
    }
    if (impl == nullptr) return false;
    return impl->HandleHttp(call.method, call.path, call.cookie_header, call.body, resp).ok();
  } catch (...) {
    return false;
  }
}

}  // namespace dsh::ffi