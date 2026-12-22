// SPDX-License-Identifier: Apache-2.0
// tests/tls_runtime_compat_tests.cc —— 两代 TLS 运行库的能力判定回归。
//
// 背景（HarmonyOS 4.2 平板实测）：
//   * 系统 BoringSSL 没有 SSL_set1_host -> 旧实现报 symbols incomplete 直接不可用；
//   * 换成 OpenSSL 3.5.5 后 min/max_proto_version、set_tlsext_host_name、
//     get_peer_certificate 都只是**宏**，dlsym 一个都拿不到。
// 这里把判定抽成纯函数，用「哪些符号存在」的组合逐格钉死。
#include <sstream>
#include <string>

#include "dsh/core/tls_runtime_compat.h"

namespace dsh_test {
template <typename T>
inline std::string Str(const T& v) {
  std::ostringstream os;
  os << v;
  return os.str();
}
inline std::string Str(bool v) { return v ? "true" : "false"; }
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}  // namespace dsh_test

#define EXPECT_TRUE(expr)                                                    \
  do {                                                                       \
    const bool dsh_ok_ = static_cast<bool>(expr);                            \
    ::dsh_test::Expect(dsh_ok_, __FILE__, __LINE__, #expr, "true",           \
                       dsh_ok_ ? "true" : "false");                          \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

using dsh::core::tls_compat::HostNamePath;
using dsh::core::tls_compat::ResolveHostNamePath;

RUN_TEST(BoringSslWithSet1HostUsesIt) {
  // 老 BoringSSL：有 set1_host -> 直接用它（不需要 verify_param 回落）。
  EXPECT_TRUE(ResolveHostNamePath(true, false, false) == HostNamePath::kSet1Host);
  EXPECT_TRUE(ResolveHostNamePath(true, true, true) == HostNamePath::kSet1Host);
}

RUN_TEST(OpenSsl3FallsBackToVerifyParam) {
  // 现场复现：没有 SSL_set1_host，但有 get0_param + VERIFY_PARAM_set1_host。
  EXPECT_TRUE(ResolveHostNamePath(false, true, true) == HostNamePath::kVerifyParam);
  // 缺一半也不能用：宁可拒绝加载，也不退化成「只校验链」。
  EXPECT_TRUE(ResolveHostNamePath(false, true, false) == HostNamePath::kNone);
  EXPECT_TRUE(ResolveHostNamePath(false, false, true) == HostNamePath::kNone);
  EXPECT_TRUE(ResolveHostNamePath(false, false, false) == HostNamePath::kNone);
}

RUN_TEST(MacroEquivalentsNeedCtrlFunctions) {
  using dsh::core::tls_compat::CanEmulateProtoVersionMacros;
  using dsh::core::tls_compat::CanEmulateSniMacro;
  EXPECT_TRUE(CanEmulateProtoVersionMacros(true));
  EXPECT_TRUE(!CanEmulateProtoVersionMacros(false));
  EXPECT_TRUE(CanEmulateSniMacro(true));
  EXPECT_TRUE(!CanEmulateSniMacro(false));
}

RUN_TEST(PeerCertificateEitherNameWorks) {
  using dsh::core::tls_compat::CanReadPeerCertificate;
  // OpenSSL 3：只有 get1；BoringSSL：只有旧名；两者都在也可用。
  EXPECT_TRUE(CanReadPeerCertificate(true, false));
  EXPECT_TRUE(CanReadPeerCertificate(false, true));
  EXPECT_TRUE(CanReadPeerCertificate(true, true));
  EXPECT_TRUE(!CanReadPeerCertificate(false, false));
}

