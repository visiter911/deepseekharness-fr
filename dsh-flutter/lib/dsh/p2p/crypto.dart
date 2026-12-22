// §6/§7/§8：HKDF-SHA256 派生、双向 HMAC 认证、AES-256-GCM 数据帧。
//
// 全部按 notes/remote-p2p-v1.md 的口径；§11 的固定向量逐字节对齐（见 vectors.dart）。
// 依赖：crypto（HMAC/SHA256，已是 dsh_flutter 传递依赖）+ pointycastle（AES-GCM，+64KB）。
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:pointycastle/export.dart' show AESEngine, AEADParameters, GCMBlockCipher, KeyParameter;

/// 单帧明文上限（§8）。
const int kMaxFramePlainBytes = 64 * 1024;

/// HKDF-SHA256（RFC 5869），目标长度 32（单个 T(1) 块，§6）。
///
/// `PRK = HMAC-SHA256(salt, ikm)`，`OKM = HMAC-SHA256(PRK, info || 0x01)`。
Uint8List hkdfSha256(List<int> ikm, List<int> salt, List<int> info) {
  final Hmac prkHmac = Hmac(sha256, salt);
  final List<int> prk = prkHmac.convert(ikm).bytes;
  final Hmac okmHmac = Hmac(sha256, prk);
  final List<int> block = <int>[...info, 0x01];
  return Uint8List.fromList(okmHmac.convert(block).bytes);
}

/// 一次连接的全部密钥（§6）。
class SessionKeys {
  SessionKeys({required this.authKey, required this.kPhone2Pc,
      required this.kPc2Phone, required this.noncePrefix});

  final Uint8List authKey;
  final Uint8List kPhone2Pc;
  final Uint8List kPc2Phone;

  /// 8 字节 random 前缀，nonce = prefix || seq(6B)（§8）。
  final Uint8List noncePrefix;

  /// 按 §6 从 PSK + SALTS + SID 派生全部密钥与 nonce 前缀。
  factory SessionKeys.derive({
    required Uint8List psk,
    required Uint8List salts,
    required Uint8List sid,
  }) {
    Uint8List info(String use) =>
        Uint8List.fromList(<int>[...utf8.encode('dsh-p2p-v1/$use'), ...sid]);
    return SessionKeys(
      authKey: hkdfSha256(psk, salts, info('auth')),
      kPhone2Pc: hkdfSha256(psk, salts, info('data/phone2pc')),
      kPc2Phone: hkdfSha256(psk, salts, info('data/pc2phone')),
      noncePrefix: hkdfSha256(psk, salts, info('nonce')),
    );
  }
}

/// UTF-8 编码成字节列表（测试与调用方共用）。
List<int> utf8bytes(String s) => utf8.encode(s);

/// 字节列表按 UTF-8 解码。
String utf8text(List<int> b) => utf8.decode(b);

/// challenge / mac 的 ASCII hex 表示（§7：`challenge` 为 ASCII hex，`|` 分隔）。
String hexOf(List<int> bytes) =>
    bytes.map((int b) => b.toRadixString(16).padLeft(2, '0')).join();

/// §7 的 transcript：`"dsh-p2p-v1|handshake|pc=" || ch_pc || "|phone=" || ch_phone`。
///
/// 注意：challenge 直接以**原始字节**参与（§11.3 的期望 transcript 里，
/// `pc=` 后面跟的是 16 字节 c0..cf 本身，不是它的 ASCII hex）。
Uint8List transcriptOf(Uint8List chPc, Uint8List chPhone) => Uint8List.fromList(<int>[
      ...utf8.encode('dsh-p2p-v1|handshake|pc='),
      ...chPc,
      ...utf8.encode('|phone='),
      ...chPhone,
    ]);

/// §7 的 mac：角色前缀 + 两个 challenge + transcript，全部用 `|` 分隔。
///
/// `mac_pc    = HMAC(auth_key, "pc|"    || ch_pc    || "|" || ch_phone || "|" || transcript)`
/// `mac_phone = HMAC(auth_key, "phone|" || ch_phone || "|" || ch_pc    || "|" || transcript)`
Uint8List macOf({
  required Uint8List authKey,
  required String role,
  required Uint8List chSelf,
  required Uint8List chPeer,
  required Uint8List transcript,
}) {
  final List<int> input = <int>[
    ...utf8.encode('$role|'),
    ...chSelf,
    ...utf8.encode('|'),
    ...chPeer,
    ...utf8.encode('|'),
    ...transcript,
  ];
  return Uint8List.fromList(Hmac(sha256, authKey).convert(input).bytes);
}

/// 等时比较（§7.4：`hmac.compare`）。
bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  int diff = 0;
  for (int i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// §8：nonce = **6 字节前缀** || 6 字节 seq（大端）。
///
/// 规格正文写的是「8 字节前缀 + 6 字节 seq」，但 §11.4 的期望 nonce 是 12 字节：
/// `0102030405060708 || 000000000001` 只对「6+6」成立（8+6=14 与 AES-GCM 的 12 字节
/// nonce 矛盾）。这里按**可验证的固定向量**实现，并在 README 标注需与文档统一。
Uint8List nonceOf(Uint8List prefix, int seq) {
  final Uint8List n = Uint8List(12);
  final int plen = prefix.length < 6 ? prefix.length : 6;
  for (int i = 0; i < plen; i++) {
    n[i] = prefix[i];
  }
  n[6] = (seq >> 40) & 0xFF;
  n[7] = (seq >> 32) & 0xFF;
  n[8] = (seq >> 24) & 0xFF;
  n[9] = (seq >> 16) & 0xFF;
  n[10] = (seq >> 8) & 0xFF;
  n[11] = seq & 0xFF;
  return n;
}
/// §8：AAD = ASCII `"dsh-p2p-v1|data|<dir>|<seq>"`。
List<int> aadOf(String direction, int seq) =>
    utf8.encode('dsh-p2p-v1|data|$direction|$seq');

/// §8：加密。返回 `ct || tag`（PointyCastle 的 `process` 已包含 tag）。
Uint8List gcmEncrypt({
  required Uint8List key,
  required Uint8List nonce,
  required List<int> aad,
  required List<int> plain,
}) {
  final GCMBlockCipher c = GCMBlockCipher(AESEngine())
    ..init(true, AEADParameters(KeyParameter(key), 128, nonce, Uint8List.fromList(aad)));
  return c.process(Uint8List.fromList(plain));
}

/// §8：解密。`ctTag` = `ct || tag`；认证失败抛 [AeadFailure]。
Uint8List gcmDecrypt({
  required Uint8List key,
  required Uint8List nonce,
  required List<int> aad,
  required List<int> ctTag,
}) {
  final GCMBlockCipher c = GCMBlockCipher(AESEngine())
    ..init(false, AEADParameters(KeyParameter(key), 128, nonce, Uint8List.fromList(aad)));
  try {
    return c.process(Uint8List.fromList(ctTag));
  } catch (_) {
    throw AeadFailure();
  }
}

/// 认证失败（篡改 / 错 key / 错 AAD）。
class AeadFailure implements Exception {
  @override
  String toString() => 'AEAD_FAILED';
}

/// §8 的帧头：`ver(1) flags(1) seq(6)`。
class FrameHeader {
  FrameHeader({required this.flags, required this.seq});
  final int flags;
  final int seq;
  Uint8List toBytes() {
    final Uint8List b = Uint8List(8);
    b[0] = 0x01;
    b[1] = flags;
    b[2] = (seq >> 40) & 0xFF;
    b[3] = (seq >> 32) & 0xFF;
    b[4] = (seq >> 24) & 0xFF;
    b[5] = (seq >> 16) & 0xFF;
    b[6] = (seq >> 8) & 0xFF;
    b[7] = seq & 0xFF;
    return b;
  }

  static FrameHeader? parse(List<int> data) {
    if (data.length < 8 || data[0] != 0x01) return null;
    final int flags = data[1];
    if ((flags & ~0x01) != 0) return null; // 保留位必须为 0
    final int hi = (data[2] << 16) | (data[3] << 8) | data[4];
    final int lo = (data[5] << 16) | (data[6] << 8) | data[7];
    return FrameHeader(flags: flags, seq: (hi << 24) | lo);
  }
}
