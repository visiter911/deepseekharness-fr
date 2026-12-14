// SPDX-License-Identifier: Apache-2.0
// src/net/ed25519.cc —— dlopen 系统 libcrypto 上的 ed25519 生成 / 签名。
//
// 只取三个符号，且**只**取这三个：BoringSSL 的 ED25519_keypair / ED25519_sign /
// ED25519_verify 是 Android 系统库真正导出的那一套（实测 dlsym 全 YES）。不要换
// 成 EVP_* 那套「看起来更通用」的接口：EVP_PKEY_sign 在部分 ROM 上需要额外的
// 上下文初始化，而这三个符号是 lan-bridge 桌面侧实际对齐的语义来源。
//
// 加载路径与 src/foundation/net_posix.cc 的 TLS 加载同源（同一个 linker namespace
// 限制、同一份候选列表思路），但这里是**独立一份**：那份 Api 是 file-local 且
// 与 TLS 会话强绑定，复用它会把「签一次 nonce」拖进「维持一条 TLS 连接」。
#include "dsh/net/ed25519.h"

#include <dlfcn.h>
#include <fcntl.h>
#include <unistd.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>

#include "dsh/core/bytes.h"

namespace dsh {
namespace net {
namespace {

using KeypairFn = void (*)(unsigned char*, unsigned char*);
using SignFn = int (*)(unsigned char*, const unsigned char*, std::size_t,
                       const unsigned char*);
using VerifyFn = int (*)(const unsigned char*, std::size_t, const unsigned char*,
                         const unsigned char*);

// ---- 与 net_posix.cc 完全同源的库准备逻辑（只取 libcrypto）----
//
// 为什么需要私有目录副本：Android 7+ 的 linker namespace 只允许 app 访问
// permitted_paths，/system/lib64 被拒，dlopen 会报
// "is not accessible for the namespace"。宿主（MainActivity.prepareSslAssets）
// 会把 libcrypto 复制到 <homeDir>/ssl/，这里按同样的顺序找。
//
// 与 net_posix.cc 一样**不要** static 缓存路径：首次调用可能早于宿主设好
// DSH_HOME，缓存空串之后就永远找不到了。缓存的是「加载结果」，不是路径。

/// 从 /proc/self/cmdline 读进程名（Android 上就是包名）；读不到返回空串。
std::string CurrentPackageName() {
  static std::string cached;
  static bool tried = false;
  if (!tried) {
    tried = true;
    const int fd = ::open("/proc/self/cmdline", O_RDONLY);
    if (fd >= 0) {
      char buf[256] = {0};
      const ssize_t n = ::read(fd, buf, sizeof(buf) - 1);
      ::close(fd);
      if (n > 0) {
        std::size_t len = 0;
        while (len < static_cast<std::size_t>(n) && buf[len] != '\0') ++len;
        std::string name(buf, len);
        const std::size_t colon = name.find(':');
        if (colon != std::string::npos) name.resize(colon);
        if (!name.empty()) cached = name;
      }
    }
  }
  return cached;
}

/// 应用私有目录里的 libcrypto 副本路径（不存在时返回空串）。
std::string PrivCryptoPath() {
  if (const char* dir = ::getenv("DSH_SSL_DIR"); dir != nullptr && dir[0] != '\0') {
    return std::string(dir) + "/libcrypto.so";
  }
  if (const char* home = ::getenv("DSH_HOME"); home != nullptr && home[0] != '\0') {
    return std::string(home) + "/ssl/libcrypto.so";
  }
  const std::string pkg = CurrentPackageName();
  if (!pkg.empty()) return "/data/data/" + pkg + "/dsh/ssl/libcrypto.so";
  return std::string();
}

struct Api {
  KeypairFn keypair = nullptr;
  SignFn sign = nullptr;
  VerifyFn verify = nullptr;
  void* lib = nullptr;
  /// 失败原因（dlopen 的 dlerror 或被拒的候选路径）。
  std::string detail;
  bool ok() const noexcept {
    return keypair != nullptr && sign != nullptr && verify != nullptr;
  }
};

/// 进程内单例：dlopen 只做一次。首次调用非线程安全也无所谓——dlopen 对同一
/// 路径是引用计数，最坏情况是并发首调各加载一次。
const Api& Get() {
  static Api api = [] {
    Api out{};
    const std::string priv = PrivCryptoPath();
    // 顺序：裸名（APK 自带或系统 public 库）-> 私有目录副本 -> 系统绝对路径。
    // RTLD_GLOBAL 与 net_posix.cc 一致：libcrypto 是 libssl 的依赖，全局可见
    // 才能让后续 dlopen 的其他库按 SONAME 找到它。
    const char* candidates[] = {
        "libcrypto.so",
        priv.c_str(),
        "/system/lib64/libcrypto.so",
        "/apex/com.android.conscrypt/lib64/libcrypto.so",
    };
    for (const char* c : candidates) {
      if (c == nullptr || c[0] == '\0') continue;
      out.lib = ::dlopen(c, RTLD_NOW | RTLD_GLOBAL);
      if (out.lib != nullptr) {
        out.detail = "libcrypto=" + std::string(c);
        break;
      }
      const char* err = ::dlerror();
      out.detail = std::string("libcrypto ") + c + ": " +
                   (err != nullptr ? err : "(no dlerror)");
    }
    if (out.lib == nullptr) return out;
    out.keypair = reinterpret_cast<KeypairFn>(::dlsym(out.lib, "ED25519_keypair"));
    out.sign = reinterpret_cast<SignFn>(::dlsym(out.lib, "ED25519_sign"));
    out.verify = reinterpret_cast<VerifyFn>(::dlsym(out.lib, "ED25519_verify"));
    if (!out.ok()) {
      std::string missing;
      if (out.keypair == nullptr) missing += " ED25519_keypair";
      if (out.sign == nullptr) missing += " ED25519_sign";
      if (out.verify == nullptr) missing += " ED25519_verify";
      out.detail = std::string("libcrypto（") + out.detail + "）缺符号:" + missing;
    }
    return out;
  }();
  return api;
}

}  // namespace

bool Ed25519Available(std::string* reason_out) {
  const Api& api = Get();
  if (api.ok()) {
    if (reason_out != nullptr) *reason_out = api.detail;
    return true;
  }
  if (reason_out != nullptr) *reason_out = api.detail;
  return false;
}

Status GenerateDeviceKey(unsigned char out_public[32], unsigned char out_private[64]) {
  if (out_public == nullptr || out_private == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "ed25519: 输出缓冲为空");
  }
  const Api& api = Get();
  if (!api.ok()) return Status::Error(ErrorCode::kUnsupported, "ed25519: " + api.detail);
  // 返回 void：BoringSSL 的实现只可能成功。判 !=1 会把「成功」误报成失败
  // （踩过：按 int 判返回值导致每次生成都被当成失败）。
  api.keypair(out_public, out_private);
  // private_key[64] = 32 字节 seed + 32 字节 public（后一半是冗余但必须一致）。
  // 宿主是按整串 64 字节存私钥的，这里校验一次可尽早发现符号签名写错。
  if (std::memcmp(out_private + 32, out_public, 32) != 0) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "ed25519: keypair 输出的私钥后半段与公钥不一致（符号签名不对？）");
  }
  return Status();
}

Status SignWithDeviceKey(const unsigned char private_key[64], std::string_view message,
                         unsigned char out_signature[64]) {
  if (private_key == nullptr || out_signature == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "ed25519: 输入/输出缓冲为空");
  }
  const Api& api = Get();
  if (!api.ok()) return Status::Error(ErrorCode::kUnsupported, "ed25519: " + api.detail);
  const unsigned char* msg = reinterpret_cast<const unsigned char*>(message.data());
  // 4 参：私钥在最后、没有单独的 pub 参数。写成 5 参 (sig,msg,len,pub,priv) 会
  // 返回 1 但签名是乱码（node:crypto 验签 false）——所以下面必须自验一次。
  const int rc = api.sign(out_signature, msg, message.size(), private_key);
  if (rc != 1) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "ed25519: ED25519_sign 返回 " + std::to_string(rc));
  }
  // 自验：用私钥里的公钥（后 32 字节）验刚产出的签名。这一步是「参数布局
  // 写错」唯一能当场发现的地方——写错时返回值同样是 1。
  const int verify_rc = api.verify(msg, message.size(), out_signature, private_key + 32);
  if (verify_rc != 1) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "ed25519: 自验失败（签名参数布局可能不是 4 参），verify=" +
                             std::to_string(verify_rc));
  }
  return Status();
}

}  // namespace net
}  // namespace dsh
