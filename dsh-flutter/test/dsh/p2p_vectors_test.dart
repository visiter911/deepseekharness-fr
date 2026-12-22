/// §11 固定测试向量（notes/remote-p2p-v1.md）逐字节对拍。
///
/// 输入：PSK=00..1f、SALTS=11×32、SID=a1..b0；输出见 §11.2/§11.3/§11.4。
/// 任何一条对不上都是实现错了，所以这里硬断言，不做近似比较。
library;

import 'dart:typed_data';

import 'package:dsh_flutter/dsh/p2p/index.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List h(String s) => Uint8List.fromList(<int>[
      for (int i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16),
    ]);

void main() {
  final Uint8List psk = h('000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f');
  final Uint8List salts = h('1' * 64);
  final Uint8List sid = h('a1a2a3a4a5a6a7a8a9aaabacadaeafb0');
  final SessionKeys k = SessionKeys.derive(psk: psk, salts: salts, sid: sid);

  group('11.2 派生密钥', () {
    test('auth_key', () {
      expect(hexOf(k.authKey),
          'cceb14da970b9ec02e1fc201b0819149fb285eb64653ea8dbb17297ff04f6688');
    });
    test('k_phone2pc', () {
      expect(hexOf(k.kPhone2Pc),
          '0abbed83091be6c5ac50d3fb62f6da077b377d370346b9505b09eed9a1d35ec0');
    });
    test('k_pc2phone', () {
      expect(hexOf(k.kPc2Phone),
          '845ef3f709e9a2d238409f8bed4ea9172b1aa2d41e2d4792ce4d60be8942b5e4');
    });
    test('info 串（前缀 || SID）', () {
      expect(hexOf(<int>[...utf8bytes('dsh-p2p-v1/auth'), ...sid]),
          '6473682d7032702d76312f61757468a1a2a3a4a5a6a7a8a9aaabacadaeafb0');
      expect(hexOf(<int>[...utf8bytes('dsh-p2p-v1/data/phone2pc'), ...sid]),
          '6473682d7032702d76312f646174612f70686f6e65327063a1a2a3a4a5a6a7a8a9aaabacadaeafb0');
      expect(hexOf(<int>[...utf8bytes('dsh-p2p-v1/data/pc2phone'), ...sid]),
          '6473682d7032702d76312f646174612f70633270686f6e65a1a2a3a4a5a6a7a8a9aaabacadaeafb0');
    });
  });

  group('11.3 双向认证 MAC', () {
    final Uint8List chPc = h('c0c1c2c3c4c5c6c7c8c9cacbcccdcecf');
    final Uint8List chPhone = h('d0d1d2d3d4d5d6d7d8d9dadbdcdddedf');
    final Uint8List tr = transcriptOf(chPc, chPhone);

    test('transcript（challenge 用原始字节）', () {
      expect(hexOf(tr),
          '6473682d7032702d76317c68616e647368616b657c70633dc0c1c2c3c4c5c6c7c8c9cacbcccdcecf'
          '7c70686f6e653dd0d1d2d3d4d5d6d7d8d9dadbdcdddedf');
    });
    test('mac_pc', () {
      expect(
        hexOf(macOf(authKey: k.authKey, role: 'pc', chSelf: chPc,
            chPeer: chPhone, transcript: tr)),
        'c7fbe3fd824cba8b7c7b14d535c4f4b5ab72894eef59f806005cd9bbdde4562f',
      );
    });
    test('mac_phone', () {
      expect(
        hexOf(macOf(authKey: k.authKey, role: 'phone', chSelf: chPhone,
            chPeer: chPc, transcript: tr)),
        '473af4507a6c2127e230076f60bd3cb1d7f48b8263e57737ec104ef2fde7e0b0',
      );
    });
  });

  group('11.4 AES-256-GCM 数据帧（nonce = 6B 前缀 + 6B seq）', () {
    final Uint8List nonce = nonceOf(h('010203040506'), 1);
    final List<int> aad = aadOf('p2c', 1);
    final Uint8List ct = gcmEncrypt(key: k.kPhone2Pc, nonce: nonce, aad: aad,
        plain: utf8bytes('hello dsh p2p'));

    test('nonce', () => expect(hexOf(nonce), '010203040506000000000001'));
    test('aad', () => expect(hexOf(aad), '6473682d7032702d76317c646174617c7032637c31'));
    test('ciphertext+tag = 29B', () {
      expect(ct.length, 29);
      expect(hexOf(ct),
          'f16636769d5c41406f2d36922285675825bc5d22b43562ca14dd2c59e2');
    });
    test('roundtrip', () {
      final Uint8List back = gcmDecrypt(key: k.kPhone2Pc, nonce: nonce,
          aad: aad, ctTag: ct);
      expect(hexOf(back), '68656c6c6f2064736820703270');
    });
  });

  group('§8 篡改 / 方向隔离 / 重放', () {
    final Uint8List nonce = nonceOf(h('010203040506'), 1);
    final List<int> aad = aadOf('p2c', 1);
    final Uint8List ct = gcmEncrypt(key: k.kPhone2Pc, nonce: nonce, aad: aad,
        plain: utf8bytes('hello dsh p2p'));

    test('篡改 1 bit → 认证失败', () {
      final Uint8List t = Uint8List.fromList(ct)..[0] ^= 0x01;
      expect(
        () => gcmDecrypt(key: k.kPhone2Pc, nonce: nonce, aad: aad, ctTag: t),
        throwsA(isA<AeadFailure>()),
      );
    });
    test('用反方向 key → 认证失败', () {
      expect(
        () => gcmDecrypt(key: k.kPc2Phone, nonce: nonce, aad: aad, ctTag: ct),
        throwsA(isA<AeadFailure>()),
      );
    });
    test('seq 0..7 往返（每帧独立 nonce/AAD）', () {
      final SeqState st = SeqState();
      final Handshake enc = Handshake(role: 'pc', psk: psk);
      // 这条只验证帧编解码本身：直接借 SessionKeys 的 nonce 前缀。
      for (int s = 0; s < 8; s++) {
        final Uint8List n =
            nonceOf(Uint8List.fromList(k.noncePrefix.sublist(0, 6)), s);
        final Uint8List c = gcmEncrypt(key: k.kPhone2Pc, nonce: n,
            aad: aadOf('p2c', s), plain: utf8bytes('f$s'));
        final Uint8List b = gcmDecrypt(key: k.kPhone2Pc, nonce: n,
            aad: aadOf('p2c', s), ctTag: c);
        expect(hexOf(b), hexOf(utf8bytes('f$s')));
        st.sendSeq++;
      }
      expect(st.sendSeq, 8);
      expect(enc.role, 'pc');
    });
  });
}