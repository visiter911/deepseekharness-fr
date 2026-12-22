// SPDX-License-Identifier: Apache-2.0
// include/dsh/core/tls_runtime_compat.h —— TLS 运行库能力判定（可单测）。
//
// 为什么单独抽出来：能力判定决定了「用 SSL_set1_host 还是 SSL_get0_param +
// X509_VERIFY_PARAM_set1_host」以及「宏还是真函数」。这两件事是 HarmonyOS 上
// 出过事的根因，必须能在**不 dlopen 真实库**的情况下断言。
#pragma once

namespace dsh {
namespace core {
namespace tls_compat {

/// 主机名校验的实现路径（两代库各有一条，两条都不可用即视为加载失败）。
enum class HostNamePath {
  kNone = 0,           ///< 没有任何可用路径 —— 不能退化成「只校验链」。
  kSet1Host = 1,       ///< SSL_set1_host（BoringSSL 专有）。
  kVerifyParam = 2,    ///< SSL_get0_param + X509_VERIFY_PARAM_set1_host（两代通用）。
};

/// 只看「哪些符号存在」，不调用它们。
inline HostNamePath ResolveHostNamePath(bool has_set1_host, bool has_get0_param,
                                        bool has_verify_param_set1_host) {
  if (has_set1_host) return HostNamePath::kSet1Host;
  if (has_get0_param && has_verify_param_set1_host) return HostNamePath::kVerifyParam;
  return HostNamePath::kNone;
}

/// OpenSSL 3 把 set_min/max_proto_version 与 set_tlsext_host_name 变成了宏：
/// dlsym 拿不到。只要对应的 ctrl 存在，就能用宏等价实现补上。
inline bool CanEmulateProtoVersionMacros(bool has_ctx_ctrl) { return has_ctx_ctrl; }
inline bool CanEmulateSniMacro(bool has_ssl_ctrl) { return has_ssl_ctrl; }

/// 对端证书：OpenSSL 3 只有 `SSL_get1_peer_certificate`（旧名是宏），
/// BoringSSL 只有旧名。任一存在即可（两者都返回需释放的引用）。
inline bool CanReadPeerCertificate(bool has_get1, bool has_legacy_name) {
  return has_get1 || has_legacy_name;
}

}  // namespace tls_compat
}  // namespace core
}  // namespace dsh
