// tools/ed25519_probe.cc —— 探针：手机内核能否独立完成 ed25519 质询签名。
//
// /bridge/auth 要求设备用自己的私钥签桌面侧发的 nonce，桌面侧用 node:crypto
// 验签（公钥 32 字节 raw、签名 64 字节）。这里确定 libcrypto 的真实参数布局，
// 并把向量交给宿主验证——「本机自验通过」不足以证明跨端可用。
#include <dlfcn.h>
#include <cstdio>
#include <cstring>

namespace {
void* g_crypto = nullptr;

template <typename T>
T Sym(const char* name) {
  void* p = g_crypto != nullptr ? ::dlsym(g_crypto, name) : nullptr;
  std::printf("  %-24s %s\n", name, p != nullptr ? "YES" : "NO");
  return reinterpret_cast<T>(p);
}

void PrintHex(const char* label, const unsigned char* data, std::size_t n) {
  std::printf("%s=", label);
  for (std::size_t i = 0; i < n; ++i) std::printf("%02x", data[i]);
  std::printf("\n");
}
}  // namespace

int main() {
  g_crypto = ::dlopen("libcrypto.so", RTLD_NOW | RTLD_GLOBAL);
  std::printf("libcrypto.so: %s\n\n", g_crypto != nullptr ? "loaded" : dlerror());
  if (g_crypto == nullptr) return 1;

  // BoringSSL（Android 系统 libcrypto）导出的这三个符号，真实签名：
  //   void ED25519_keypair(uint8_t out_public[32], uint8_t out_private[64]);
  //   int  ED25519_sign(uint8_t *out_sig, const uint8_t *msg, size_t len,
  //                     const uint8_t private_key[64]);   ← 4 参，没有单独的 pub
  //   int  ED25519_verify(const uint8_t *msg, size_t len, const uint8_t sig[64],
  //                       const uint8_t public_key[32]);
  // private_key[64] = 32 字节 seed + 32 字节 public（后一半是冗余，必须一致）。
  using KeypairFn = void (*)(unsigned char*, unsigned char*);
  using SignFn = int (*)(unsigned char*, const unsigned char*, std::size_t,
                         const unsigned char*);
  using VerifyFn = int (*)(const unsigned char*, std::size_t, const unsigned char*,
                           const unsigned char*);

  std::printf("=== 符号解析 ===\n");
  KeypairFn keypair = Sym<KeypairFn>("ED25519_keypair");
  SignFn sign = Sym<SignFn>("ED25519_sign");
  VerifyFn verify = Sym<VerifyFn>("ED25519_verify");
  if (keypair == nullptr || sign == nullptr || verify == nullptr) {
    std::printf("\n=== RESULT: 缺 ed25519 ===\n");
    return 2;
  }

  unsigned char pub[32] = {0};
  unsigned char priv[64] = {0};
  keypair(pub, priv);
  PrintHex("PUB", pub, 32);
  PrintHex("SEED", priv, 32);

  const char* message = "nonce-for-auth";
  const std::size_t len = std::strlen(message);
  PrintHex("MSG", reinterpret_cast<const unsigned char*>(message), len);

  unsigned char sig[64] = {0};
  const int signRc = sign(sig, reinterpret_cast<const unsigned char*>(message), len, priv);
  std::printf("SIGN_RC=%d\n", signRc);
  PrintHex("SIG", sig, 64);

  const int good = verify(reinterpret_cast<const unsigned char*>(message), len, sig, pub);
  unsigned char badPub[32];
  std::memcpy(badPub, pub, 32);
  badPub[0] ^= 0xff;
  const int bad = verify(reinterpret_cast<const unsigned char*>(message), len, sig, badPub);
  std::printf("SELF_VERIFY=%d WRONG_PUB=%d\n", good, bad);

  std::printf("\n=== RESULT: %s ===\n",
              (signRc == 1 && good == 1 && bad == 0) ? "ed25519 签约与自验都通过" : "行为不符");
  ::dlclose(g_crypto);
  return (signRc == 1 && good == 1 && bad == 0) ? 0 : 3;
}
