// SPDX-License-Identifier: Apache-2.0
// include/dsh/net/ed25519.h —— 设备身份密钥（ed25519 生成与签名）。
//
// 手机内核要自己完成 /bridge/pair 与 /bridge/auth，就必须能：
//   * 生成一对长期设备密钥（公钥登记到电脑侧，私钥留在手机上）；
//   * 用私钥签电脑侧发来的 32 字节 nonce（桌面侧用 node:crypto 验签）。
//
// 实现走 dlopen 系统 libcrypto（BoringSSL），**不编译进发行包**，理由与
// src/foundation/net_posix.cc 的 TLS 加载完全一致（NDK sysroot 没有头文件与
// stub 库，而每台 Android 设备的 /system/lib64/libcrypto.so 都在）。这里刻意
// 独立维护一份加载器：net_posix.cc 的 Api 是 file-local 且与 TLS 会话强绑定，
// 复用它等于把「签一次 nonce」和「维持一条 TLS 连接」耦在一起。
//
// 已知的真实符号签名（BoringSSL，实测导出、实测跨端可验）：
//   void ED25519_keypair(uint8_t out_public_key[32], uint8_t out_private_key[64]);
//   int  ED25519_sign(uint8_t *out_sig, const uint8_t *message, size_t message_len,
//                     const uint8_t private_key[64]);          // 只有 4 个参数
//   int  ED25519_verify(const uint8_t *message, size_t message_len,
//                       const uint8_t signature[64], const uint8_t public_key[32]);
// 注意 keypair 返回 void（按 int 判 !=1 会误报失败）；sign 是 4 参、私钥最后，
// 写成 5 参 (sig,msg,len,pub,priv) 会返回 1 但签名是乱码，node:crypto 验签 false。
#pragma once

#include <cstdint>
#include <string>
#include <string_view>

#include "dsh/core/status.h"

namespace dsh {
namespace net {

/// 生成一对新的 ed25519 设备密钥。
/// @param out_public 32 字节 raw 公钥（base64 编码前）。
/// @param out_private 64 字节私钥（seed||pub），调用方负责持久化。
/// @returns libcrypto 不可用或符号行为不符时返回非 ok。
Status GenerateDeviceKey(unsigned char out_public[32], unsigned char out_private[64]);

/// 用设备私钥签名一段原始字节。
/// @param private_key 64 字节私钥（seed||pub，见 GenerateDeviceKey）。
/// @param message 待签的**原始字节**（/bridge/auth 里是 base64 解码后的 nonce，
///        不是 base64 文本本身）。
/// @param out_signature 64 字节签名。
/// @returns 签名后会用同一份私钥里的公钥自验一次：验不过就报错（这能挡住
///          「符号签名写错但返回值仍是 1」那类静默失败）。
Status SignWithDeviceKey(const unsigned char private_key[64], std::string_view message,
                         unsigned char out_signature[64]);

/// 符号是否全部可用（缺任何一个都返回 false，并给出原因）。
/// @param reason_out 失败时写入人读原因（dlopen 的 dlerror 文本或缺失符号名）；
///        可给 nullptr。
bool Ed25519Available(std::string* reason_out);

}  // namespace net
}  // namespace dsh
