// SPDX-License-Identifier: Apache-2.0
// include/dsh/core/bytes.h —— 字节视图与哈希/编码。
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>

namespace dsh {

/// 只读字节视图；不持有内存。
class Bytes final {
 public:
  Bytes() = default;
  Bytes(const std::uint8_t* data, std::size_t size) : data_(data), size_(size) {}
  explicit Bytes(std::string_view s)
      : data_(reinterpret_cast<const std::uint8_t*>(s.data())), size_(s.size()) {}

  const std::uint8_t* data() const noexcept { return data_; }
  std::size_t size() const noexcept { return size_; }
  bool empty() const noexcept { return size_ == 0; }

  std::string_view as_string_view() const noexcept {
    return std::string_view(reinterpret_cast<const char*>(data_), size_);
  }

 private:
  const std::uint8_t* data_ = nullptr;
  std::size_t size_ = 0;
};

/// @returns 小写十六进制 SHA-256（64 字符）。
std::string Sha256Hex(Bytes input);

/// @returns 原始 32 字节 SHA-256。
void Sha256Raw(Bytes input, std::uint8_t out[32]);

/// @returns 标准 Base64（含 padding）。
std::string Base64Encode(Bytes input);

/// @returns 解码是否成功。
bool Base64Decode(std::string_view input, std::string* out);

/// @returns 十六进制编码（小写）。
std::string HexEncode(Bytes input);

/// 生成随机 UUIDv4 文本（36 字符）。
std::string RandomUuidV4();

/// 生成 n 字节随机数据（用于 cookie secret）。
std::string RandomBytes(std::size_t n);

}  // namespace dsh
