// SPDX-License-Identifier: Apache-2.0
#include "dsh/core/bytes.h"

#include <array>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <random>

#if defined(_WIN32)
#include <windows.h>
#include <bcrypt.h>
#elif defined(__linux__) || defined(__ANDROID__)
#include <fcntl.h>
#include <unistd.h>
#if defined(__ANDROID__)
#include <android/api-level.h>
#endif
#endif

namespace dsh {
namespace {

// ---- SHA-256（FIPS 180-4），自包含实现，避免引第三方 ----
constexpr std::uint32_t kK[64] = {
    0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu, 0x59f111f1u,
    0x923f82a4u, 0xab1c5ed5u, 0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u,
    0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u, 0xe49b69c1u, 0xefbe4786u,
    0x0fc19dc6u, 0x240ca1ccu, 0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
    0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u,
    0x06ca6351u, 0x14292967u, 0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u,
    0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u, 0xa2bfe8a1u, 0xa81a664bu,
    0xc24b8b70u, 0xc76c51a3u, 0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
    0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au,
    0x5b9cca4fu, 0x682e6ff3u, 0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
    0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u};

inline std::uint32_t Rotr(std::uint32_t x, int n) {
  return (x >> n) | (x << (32 - n));
}

void Sha256Block(const std::uint8_t* block, std::uint32_t h[8]) {
  std::uint32_t w[64];
  for (int i = 0; i < 16; ++i) {
    w[i] = (static_cast<std::uint32_t>(block[i * 4]) << 24) |
           (static_cast<std::uint32_t>(block[i * 4 + 1]) << 16) |
           (static_cast<std::uint32_t>(block[i * 4 + 2]) << 8) |
           static_cast<std::uint32_t>(block[i * 4 + 3]);
  }
  for (int i = 16; i < 64; ++i) {
    const std::uint32_t s0 = Rotr(w[i - 15], 7) ^ Rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
    const std::uint32_t s1 = Rotr(w[i - 2], 17) ^ Rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
    w[i] = w[i - 16] + s0 + w[i - 7] + s1;
  }
  std::uint32_t a = h[0], b = h[1], c = h[2], d = h[3];
  std::uint32_t e = h[4], f = h[5], g = h[6], hh = h[7];
  for (int i = 0; i < 64; ++i) {
    const std::uint32_t S1 = Rotr(e, 6) ^ Rotr(e, 11) ^ Rotr(e, 25);
    const std::uint32_t ch = (e & f) ^ (~e & g);
    const std::uint32_t t1 = hh + S1 + ch + kK[i] + w[i];
    const std::uint32_t S0 = Rotr(a, 2) ^ Rotr(a, 13) ^ Rotr(a, 22);
    const std::uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
    const std::uint32_t t2 = S0 + maj;
    hh = g; g = f; f = e; e = d + t1;
    d = c; c = b; b = a; a = t1 + t2;
  }
  h[0] += a; h[1] += b; h[2] += c; h[3] += d;
  h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
}

}  // namespace

void Sha256Raw(Bytes input, std::uint8_t out[32]) {
  std::uint32_t h[8] = {0x6a09e667u, 0xbb67ae85u, 0x3c6ef372u, 0xa54ff53au,
                        0x510e527fu, 0x9b05688cu, 0x1f83d9abu, 0x5be0cd19u};
  const std::size_t n = input.size();
  const std::uint8_t* p = input.data();
  std::size_t full = n / 64;
  for (std::size_t i = 0; i < full; ++i) Sha256Block(p + i * 64, h);

  std::uint8_t tail[128] = {0};
  const std::size_t rem = n - full * 64;
  for (std::size_t i = 0; i < rem; ++i) tail[i] = p[full * 64 + i];
  tail[rem] = 0x80;
  const std::size_t tail_len = (rem < 56) ? 64 : 128;
  const std::uint64_t bits = static_cast<std::uint64_t>(n) * 8;
  for (int i = 0; i < 8; ++i) {
    tail[tail_len - 1 - i] = static_cast<std::uint8_t>((bits >> (8 * i)) & 0xff);
  }
  Sha256Block(tail, h);
  if (tail_len == 128) Sha256Block(tail + 64, h);

  for (int i = 0; i < 8; ++i) {
    out[i * 4] = static_cast<std::uint8_t>((h[i] >> 24) & 0xff);
    out[i * 4 + 1] = static_cast<std::uint8_t>((h[i] >> 16) & 0xff);
    out[i * 4 + 2] = static_cast<std::uint8_t>((h[i] >> 8) & 0xff);
    out[i * 4 + 3] = static_cast<std::uint8_t>(h[i] & 0xff);
  }
}

std::string HexEncode(Bytes input) {
  static const char* kHex = "0123456789abcdef";
  std::string out;
  out.resize(input.size() * 2);
  for (std::size_t i = 0; i < input.size(); ++i) {
    out[i * 2] = kHex[input.data()[i] >> 4];
    out[i * 2 + 1] = kHex[input.data()[i] & 0x0f];
  }
  return out;
}

std::string Sha256Hex(Bytes input) {
  std::uint8_t digest[32];
  Sha256Raw(input, digest);
  return HexEncode(Bytes(digest, sizeof(digest)));
}

std::string Base64Encode(Bytes input) {
  static const char* kTbl =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string out;
  const std::size_t n = input.size();
  out.reserve(((n + 2) / 3) * 4);
  for (std::size_t i = 0; i < n; i += 3) {
    const std::uint32_t b0 = input.data()[i];
    const std::uint32_t b1 = (i + 1 < n) ? input.data()[i + 1] : 0;
    const std::uint32_t b2 = (i + 2 < n) ? input.data()[i + 2] : 0;
    const std::uint32_t triple = (b0 << 16) | (b1 << 8) | b2;
    out.push_back(kTbl[(triple >> 18) & 0x3f]);
    out.push_back(kTbl[(triple >> 12) & 0x3f]);
    out.push_back((i + 1 < n) ? kTbl[(triple >> 6) & 0x3f] : '=');
    out.push_back((i + 2 < n) ? kTbl[triple & 0x3f] : '=');
  }
  return out;
}

bool Base64Decode(std::string_view input, std::string* out) {
  auto val = [](char c) -> int {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
  };
  out->clear();
  std::uint32_t acc = 0;
  int bits = 0;
  for (char c : input) {
    if (c == '=' || c == '\n' || c == '\r') continue;
    const int v = val(c);
    if (v < 0) return false;
    acc = (acc << 6) | static_cast<std::uint32_t>(v);
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      out->push_back(static_cast<char>((acc >> bits) & 0xff));
    }
  }
  return true;
}

std::string RandomBytes(std::size_t n) {
  // 必须用密码学安全的源：这块字节同时供给 cookie secret 与 UUID 的变体位，
  // 用 mt19937 播种随机数等于鉴权可被预测（random_device 在部分实现里是确定性的）。
  std::string out;
  out.resize(n);
  if (n == 0) return out;
#if defined(_WIN32)
  // BCryptGenRandom 是用户态可达且无需额外链接（bcrypt.lib）。
  if (BCryptGenRandom(nullptr, reinterpret_cast<PUCHAR>(out.data()),
                      static_cast<ULONG>(n), BCRYPT_USE_SYSTEM_PREFERRED_RNG) == 0) {
    return out;
  }
  // 兜底：不应该走到这里，但绝不静默返回可预测数据。
  std::abort();
#elif defined(__linux__) || defined(__ANDROID__)
  // 统一走 /dev/urandom：Android 上 bionic 直到 API 28 才导出 getrandom()，
  // 而我们要支持 API 24；/dev/urandom 在两者上都是内核 CSPRNG，行为一致。
  const int fd = ::open("/dev/urandom", O_RDONLY | O_CLOEXEC);
  if (fd < 0) std::abort();
  std::size_t filled = 0;
  while (filled < n) {
    const ssize_t got = ::read(fd, out.data() + filled, n - filled);
    if (got > 0) {
      filled += static_cast<std::size_t>(got);
      continue;
    }
    if (got < 0 && errno == EINTR) continue;
    ::close(fd);
    std::abort();  // 拿不到随机数绝不能静默降级
  }
  ::close(fd);
  return out;
#else
  std::random_device rd;
  for (std::size_t i = 0; i < n; ++i) {
    out[i] = static_cast<char>(rd() & 0xff);
  }
  return out;
#endif
}

std::string RandomUuidV4() {
  std::string raw = RandomBytes(16);
  auto* b = reinterpret_cast<std::uint8_t*>(raw.data());
  b[6] = static_cast<std::uint8_t>((b[6] & 0x0f) | 0x40);
  b[8] = static_cast<std::uint8_t>((b[8] & 0x3f) | 0x80);
  const std::string hex = HexEncode(Bytes(b, 16));
  std::string out;
  out.reserve(36);
  for (int i = 0; i < 32; ++i) {
    if (i == 8 || i == 12 || i == 16 || i == 20) out.push_back('-');
    out.push_back(hex[static_cast<std::size_t>(i)]);
  }
  return out;
}

}  // namespace dsh
