/// §7 握手：正确 PSK 双方 ready / 错误 PSK → AUTH_FAILED / 重放 → REPLAY_ATTACK。
library;

import 'dart:typed_data';

import 'package:dsh_flutter/dsh/p2p/index.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List pskOf(int seed) =>
    Uint8List.fromList(List<int>.generate(32, (int i) => i + seed));

/// 把一个方向上 A 发出的消息喂给 B，返回 B 要回的消息。
List<Map<String, dynamic>> deliver(
  Handshake from,
  Handshake to,
  List<Map<String, dynamic>> msgs, {
  void Function()? onReady,
}) {
  List<Map<String, dynamic>> back = const <Map<String, dynamic>>[];
  for (final Map<String, dynamic> m in msgs) {
    back = to.onMessage(m, onReady: onReady);
  }
  return back;
}

void main() {
  final Uint8List psk = pskOf(0);

  test('正确 PSK：PC 先发 hello，双向 MAC 后都 ready', () {
    final Handshake pc = Handshake(role: 'pc', psk: psk);
    final Handshake phone = Handshake(role: 'phone', psk: psk);
    bool pcReady = false;
    bool phoneReady = false;

    final List<Map<String, dynamic>> a1 = deliver(
        pc, phone, <Map<String, dynamic>>[pc.start()!],
        onReady: () => phoneReady = true);
    final List<Map<String, dynamic>> a2 =
        deliver(phone, pc, a1, onReady: () => pcReady = true);
    final List<Map<String, dynamic>> a3 =
        deliver(pc, phone, a2, onReady: () => phoneReady = true);
    deliver(phone, pc, a3, onReady: () => pcReady = true);

    expect(phone.sidHex, pc.sidHex, reason: 'SID 由 PC 的 hello 定');
    expect(pcReady && phoneReady, isTrue);
    expect(pc.isReady && phone.isReady, isTrue);
  });

  test('错误 PSK → AUTH_FAILED（不降级、不重试）', () {
    final Handshake pc = Handshake(role: 'pc', psk: psk);
    final Handshake phone = Handshake(role: 'phone', psk: pskOf(7));
    final List<Map<String, dynamic>> a1 =
        deliver(pc, phone, <Map<String, dynamic>>[pc.start()!]);
    expect(
      () => deliver(phone, pc, a1),
      throwsA(isA<HandshakeFailure>()
          .having((HandshakeFailure e) => e.code, 'code', 'AUTH_FAILED')),
    );
  });

  test('握手消息类型不认识 → AUTH_FAILED', () {
    final Handshake pc = Handshake(role: 'pc', psk: psk);
    final Handshake phone = Handshake(role: 'phone', psk: psk);
    deliver(pc, phone, <Map<String, dynamic>>[pc.start()!]);
    expect(
      () => phone.onMessage(<String, dynamic>{'t': 'bogus'}),
      throwsA(isA<HandshakeFailure>()
          .having((HandshakeFailure e) => e.code, 'code', 'AUTH_FAILED')),
    );
  });

  test('§8 帧往返 + 8 次回退 → REPLAY_ATTACK', () {
    final Handshake pc = Handshake(role: 'pc', psk: psk);
    final Handshake phone = Handshake(role: 'phone', psk: psk);
    bool ready = false;
    final List<Map<String, dynamic>> a1 = deliver(
        pc, phone, <Map<String, dynamic>>[pc.start()!]);
    final List<Map<String, dynamic>> a2 =
        deliver(phone, pc, a1, onReady: () => ready = true);
    final List<Map<String, dynamic>> a3 =
        deliver(pc, phone, a2, onReady: () => ready = true);
    deliver(phone, pc, a3);
    expect(ready, isTrue);

    final SeqState send = SeqState();
    final SeqState recv = SeqState();
    final Uint8List f0 = pc.encodeFrame('hello', send);
    expect(phone.decodeFrame(f0, recv), 'hello');
    final Uint8List f1 = pc.encodeFrame('second', send);
    expect(phone.decodeFrame(f1, recv), 'second');

    String? attack;
    for (int i = 0; i < 8; i++) {
      try {
        phone.decodeFrame(f0, recv);
      } on HandshakeFailure catch (e) {
        attack = e.code;
      }
    }
    expect(attack, 'REPLAY_ATTACK');
  });

  test('帧头解析拒绝非法 flags / 版本', () {
    final Uint8List good = FrameHeader(flags: 0, seq: 1).toBytes();
    expect(FrameHeader.parse(good), isNotNull);
    final Uint8List badFlags = Uint8List.fromList(good)..[1] = 0x02;
    expect(FrameHeader.parse(badFlags), isNull);
    final Uint8List badVer = Uint8List.fromList(good)..[0] = 0x02;
    expect(FrameHeader.parse(badVer), isNull);
    expect(FrameHeader.parse(Uint8List(4)), isNull);
  });
}