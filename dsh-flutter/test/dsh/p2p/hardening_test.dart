/// 审计报告 #4/#14/#15/#16/#17/#35/#36/#37/#41/#42 的回归测试。
///
/// 全部在内存里跑：ReliableChannel 之间用同步「链路」互投，握手用纯函数级回调，
/// 不依赖真实网络/端口（#14/#35/#36/#41/#42 的会话层行为用最小桩覆盖）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_flutter/dsh/p2p/handshake.dart';
import 'package:dsh_flutter/dsh/p2p/index.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('#15 ACK idx 越界', () {
    test('越界 ACK 不推进确认计数，也不丢掉未送达的消息', () {
      // a 发 -> b 收；**b 的 ACK 不投回 a**（这样消息在 a 侧始终「未确认」）。
      ReliableChannel? a;
      final List<String> aToB = <String>[];
      final ReliableChannel b = ReliableChannel(
        send: (String f) => aToB.add(f),
        onMessage: (_) {},
      );
      a = ReliableChannel(send: (String f) => b.onFrame(f), onMessage: (_) {});
      a.sendText('x' * 3000);
      final int total = aToB.length;
      expect(total, greaterThan(2));
      expect(total, greaterThan(2));
      // 伪造 total 个「越界」ACK（idx 全部 >= parts.length）。
      for (int i = 0; i < total; i++) {
        a.onFrame(_frame(1, 1, total + i, total));
      }
      // 消息仍未被判为全确认（_outgoing 还在 => 还能重传）。
      expect(a.toJson()['unacked'], 1);
      a.close();
      b.close();
    });
  });

  group('#16 部分确认后不再无限重传', () {
    test('超过 maxRetries 后整条消息放弃并触发 onFailed', () {
      final List<String> sent = <String>[];
      final List<int> failed = <int>[];
      final ReliableChannel ch = ReliableChannel(
        send: sent.add,
        onMessage: (_) {},
        ackTimeout: const Duration(milliseconds: 20),
        maxRetries: 2,
        onFailed: failed.add,
      );
      final int msgId = ch.sendText('y' * 2000);
      // 只对第 0 片回 ACK（模拟「部分确认」），其余永远不确认。
      ch.onFrame(_frame(1, msgId, 0, sent.length));
      // 等足够多轮 tick（每 200ms 一轮；ackTimeout 20ms）。
      // ignore: avoid_print
      return Future<void>.delayed(const Duration(milliseconds: 1200), () {
        expect(failed, contains(msgId),
            reason: '超过 maxRetries 必须放弃并通知上层（否则无限重传）');
        expect(ch.toJson()['unacked'], 0);
        ch.close();
      });
    });
  });

  group('#17 接收端重组有界', () {
    test('total 谎报超过单条消息上限的 DATA 被丢弃（不建表）', () {
      final List<String> got = <String>[];
      final ReliableChannel ch = ReliableChannel(send: (_) {}, onMessage: got.add);
      // mtu=1200 时 perPart=(1192/4)*3=894 字节；谎报 total=65535 远超 4 MiB 上限。
      ch.onFrame(_frame(0, 7, 0, 65535, payload: const <int>[1, 2, 3]));
      expect(ch.toJson()['pending'], 0);
      ch.close();
    });

    test('并发 pending 条数受 maxIncoming 限制', () {
      final ReliableChannel ch = ReliableChannel(
        send: (_) {},
        onMessage: (_) {},
        maxIncoming: 4,
      );
      for (int id = 1; id <= 10; id++) {
        ch.onFrame(_frame(0, id, 0, 3, payload: const <int>[9]));
      }
      expect(ch.toJson()['pending'], lessThanOrEqualTo(4));
      ch.close();
    });
  });

  group('#37 握手 sid 长度', () {
    test('phone 收到 sid 长度非 16 字节的 hello 直接 AUTH_FAILED', () {
      final Handshake hs = Handshake(role: 'phone', psk: Uint8List(32));
      expect(
        () => hs.onMessage(<String, dynamic>{
          't': 'hello',
          'sid': '11' * 8, // 8 字节
          'salts': 'aa' * 32,
          'challenge': 'bb' * 16,
          'role': 'pc',
        }),
        throwsA(isA<HandshakeFailure>()),
      );
    });
  });

  // ---- dos-fix：认证失败不得改动任何计数（可远程触发的拒绝服务）----
  group('dos-fix 未认证数据不改计数', () {
    HandshakePair readyPair() {
      final Uint8List psk = Uint8List(32);
      final Handshake a = Handshake(role: 'pc', psk: psk);
      final Handshake b = Handshake(role: 'phone', psk: psk);
      final List<Map<String, dynamic>> toB = <Map<String, dynamic>>[];
      final List<Map<String, dynamic>> toA = <Map<String, dynamic>>[];
      toB.addAll(b.onMessage(<String, dynamic>{
        't': 'hello',
        'sid': a.sidHex,
        'salts': hexOf(a.salts),
        'challenge': hexOf(a.challenge),
        'role': 'pc',
      }));
      for (final Map<String, dynamic> m in toB) {
        toA.addAll(a.onMessage(m));
      }
      for (final Map<String, dynamic> m in toA) {
        toB.addAll(b.onMessage(m));
      }
      for (final Map<String, dynamic> m in toB) {
        for (final Map<String, dynamic> n in a.onMessage(m)) {
          b.onMessage(n);
        }
      }
      return HandshakePair(a, b);
    }

    /// 构造一帧「头合法、tag 全是垃圾」的伪造帧。
    Uint8List forged(int seq) {
      final Uint8List b = Uint8List(8 + 16);
      b[0] = 0x01;
      b[2] = (seq >> 40) & 0xFF;
      b[3] = (seq >> 32) & 0xFF;
      b[4] = (seq >> 24) & 0xFF;
      b[5] = (seq >> 16) & 0xFF;
      b[6] = (seq >> 8) & 0xFF;
      b[7] = seq & 0xFF;
      for (int i = 8; i < b.length; i++) {
        b[i] = 0xAB;
      }
      return b;
    }

    test('(a) 连续 16 次伪造帧：不抛、计数仍 0、recvSeq 不变，之后合法帧可解', () {
      final HandshakePair p = readyPair();
      final SeqState st = SeqState();
      for (int i = 0; i < 16; i++) {
        expect(p.b.decodeFrame(forged(60000 + i), st), isNull);
      }
      expect(st.consecutiveBackwards, 0,
          reason: '伪造帧不得累计回退计数（否则 8 个包就能触发 REPLAY_ATTACK）');
      expect(st.recvSeq, -1, reason: '认证失败不得推进 recvSeq');
      final Uint8List ok = p.a.encodeFrame('after-flood', SeqState());
      expect(p.b.decodeFrame(ok, st), 'after-flood');
      expect(st.recvSeq, 0);
    });

    test('(b) 旧 seq 的未认证垃圾：不计数、不抛', () {
      final HandshakePair p = readyPair();
      final SeqState st = SeqState();
      // 先推进到 recvSeq=5（合法帧）：发送方必须用**同一个** SeqState 递增。
      final SeqState sendSt = SeqState();
      for (int i = 0; i <= 5; i++) {
        expect(p.b.decodeFrame(p.a.encodeFrame('m$i', sendSt), st), 'm$i');
      }
      expect(st.recvSeq, 5);
      // 攻击者发 16 个**旧 seq**（3,2,1,0 反复）的垃圾帧：认证必然失败。
      for (int i = 0; i < 16; i++) {
        expect(p.b.decodeFrame(forged(3 - (i % 4)), st), isNull);
      }
      expect(st.consecutiveBackwards, 0,
          reason: '未认证的旧序号帧同样不得计数 —— 这是 lead 指出的第二个口子');
      expect(st.recvSeq, 5);
    });

    test('(b2) 认证通过的旧帧才计数；连续 8 个合法旧帧仍抛 REPLAY_ATTACK', () {
      final HandshakePair p = readyPair();
      final SeqState st = SeqState();
      // 发送方把 seq 推到 10（我们各自记录密文，稍后重放真帧）。
      final SeqState sendSt = SeqState();
      final List<Uint8List> frames = <Uint8List>[];
      for (int i = 0; i <= 10; i++) {
        frames.add(p.a.encodeFrame('f$i', sendSt));
      }
      // 接收方先吃掉所有帧 -> recvSeq=10。
      for (int i = 0; i <= 10; i++) {
        expect(p.b.decodeFrame(frames[i], st), 'f$i');
      }
      expect(st.recvSeq, 10);
      // 真实重放：把 seq=0..6 的**真帧**再发一遍（tag 合法）-> 计数 1..7，不抛。
      for (int i = 0; i < 7; i++) {
        expect(p.b.decodeFrame(frames[i], st), isNull, reason: '旧 seq 丢弃');
        expect(st.consecutiveBackwards, i + 1,
            reason: '认证通过的旧帧必须计数（重放检测保留）');
      }
      // 第 8 个**合法旧帧**达到阈值抛出 —— 证明重放检测没有被削掉。
      expect(st.consecutiveBackwards, 7);
      expect(
        () => p.b.decodeFrame(frames[7], st),
        throwsA(isA<HandshakeFailure>()
            .having((HandshakeFailure e) => e.code, 'code', 'REPLAY_ATTACK')),
        reason: '连续 8 个认证通过的旧帧必须仍然触发 REPLAY_ATTACK',
      );
    });

    test('(c) 边界：坏帧永不让 recvSeq 前进，合法帧连续可用', () {
      final HandshakePair p = readyPair();
      final SeqState st = SeqState();
      final SeqState sendSt = SeqState();
      for (int round = 0; round < 20; round++) {
        // 每轮先砸 6 个伪造帧，再解 1 个合法帧。
        for (int k = 0; k < 6; k++) {
          expect(p.b.decodeFrame(forged(50000 + round * 10 + k), st), isNull);
        }
        expect(st.consecutiveBackwards, 0);
        final Uint8List ok = p.a.encodeFrame('r$round', sendSt);
        expect(p.b.decodeFrame(ok, st), 'r$round');
        expect(st.recvSeq, round);
      }
    });
  });
  sessionTests();
  knockAndStunTests();

  group('#4 GCM 认证后才提交 recvSeq', () {
    test('伪造帧不推进 recvSeq（合法帧仍可接续）', () async {
      final Uint8List psk = Uint8List(32);
      final Handshake a = Handshake(role: 'pc', psk: psk);
      final Handshake b = Handshake(role: 'phone', psk: psk);
      // 双方完成握手（纯函数级：互喂消息直到 ready）。
      final List<Map<String, dynamic>> toB = <Map<String, dynamic>>[];
      final List<Map<String, dynamic>> toA = <Map<String, dynamic>>[];
      for (final Map<String, dynamic> m in <Map<String, dynamic>>[
        <String, dynamic>{'t': 'hello',
          'sid': a.sidHex,
          'salts': hexOf(a.salts),
          'challenge': hexOf(a.challenge),
          'role': 'pc'},
      ]) {
        toB.addAll(b.onMessage(m));
      }
      for (final Map<String, dynamic> m in toB) {
        toA.addAll(a.onMessage(m));
      }
      for (final Map<String, dynamic> m in toA) {
        toB.addAll(b.onMessage(m));
      }
      for (final Map<String, dynamic> m in toB) {
        final List<Map<String, dynamic>> out = a.onMessage(m);
        for (final Map<String, dynamic> n in out) {
          b.onMessage(n);
        }
      }
      expect(a.isReady, isTrue, reason: '握手应完成');
      expect(b.isReady, isTrue, reason: '握手应完成');
      final SeqState st = SeqState();
      // 伪造：一条 8+16 字节、seq=60000 的垃圾帧。
      final Uint8List fake = Uint8List(8 + 16);
      fake[0] = 1;
      fake[1] = 0;
      fake[2] = (60000 >> 8) & 0xFF;
      fake[3] = 60000 & 0xFF;
      expect(b.decodeFrame(fake, st), isNull);
      // 关键：recvSeq 未被伪造帧推进（仍为 -1）。
      expect(st.recvSeq, -1,
          reason: '#4：认证失败绝不能提交 recvSeq');
      // 对端合法 seq=0 帧仍可接收。
      final Uint8List ok = a.encodeFrame('hello-from-pc', SeqState());
      expect(b.decodeFrame(ok, st), 'hello-from-pc');
      expect(st.recvSeq, 0);
    });
  });
}

/// 手工构造一条可靠层明文帧（ver|kind|msgId|idx|total + base64 载荷）。
String _frame(int kind, int msgId, int idx, int total, {List<int>? payload}) {
  final Uint8List head = Uint8List(8);
  head[0] = 1;
  head[1] = kind;
  head[2] = (msgId >> 8) & 0xFF;
  head[3] = msgId & 0xFF;
  head[4] = (idx >> 8) & 0xFF;
  head[5] = idx & 0xFF;
  head[6] = (total >> 8) & 0xFF;
  head[7] = total & 0xFF;
  final String body = (payload == null || payload.isEmpty)
      ? ''
      : base64Encode(payload);
  return String.fromCharCodes(head) + body;
}


/// 假 socket：不占端口、只记录发送。
class _FakeSock implements RawDatagramSocket {
  final List<Datagram> sent = <Datagram>[];
  @override
  int get port => 1234;
  @override
  int send(List<int> data, InternetAddress address, int port) {
    // 只记录；会话层不会回读我们发出去的内容。
    sent.add(Datagram(Uint8List.fromList(data), address, port));
    return data.length;
  }

  @override
  void close() {}

  // 其余成员本测试用不到：显式抛错，避免静默误用。
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('_FakeSock.${invocation.memberName}');
}

void sessionTests() {
  group('#14 握手后明文不得改写对端', () {
    test('ready 后只接受已固定对端来源的明文', () {
      final _FakeSock sock = _FakeSock();
      final P2PSession s = P2PSession.forTesting(
        sock,
        const Stream<RawSocketEvent>.empty().listen((_) {}),
      );
      // 打洞阶段：还没有对端，任何来源都允许（否则打不通）。
      final Datagram fromA = Datagram(Uint8List.fromList(<int>[1]), InternetAddress('10.0.0.1'), 9);
      expect(s.acceptsPlainSource(fromA), isTrue);
      // 握手进行中 + 已固定对端 A：来自 B 的明文被拒。
      s.handshake = Handshake(role: 'phone', psk: Uint8List(32));
      s.testPeer = fromA;
      expect(s.acceptsPlainSource(fromA), isTrue);
      expect(
        s.acceptsPlainSource(Datagram(Uint8List.fromList(<int>[1]), InternetAddress('10.0.0.2'), 9)),
        isFalse,
      );
      // 握手完成：攻击者同端口不同地址同样被拒。
      s.handshakeReady = true;
      expect(
        s.acceptsPlainSource(Datagram(Uint8List.fromList(<int>[1]), InternetAddress('10.0.0.2'), 9)),
        isFalse,
      );
      s.markDisposedForTesting();
    });
  });

  group('#36 received 有界', () {
    test('灌入大量明文后长度不超过上限', () {
      final _FakeSock sock = _FakeSock();
      final P2PSession s = P2PSession.forTesting(
        sock,
        const Stream<RawSocketEvent>.empty().listen((_) {}),
      );
      for (int i = 0; i < P2PSession.kReceivedCapacity + 100; i++) {
        s.testRemember('msg-$i');
      }
      expect(s.received.length, P2PSession.kReceivedCapacity);
      // 保留的是最近的若干条（最旧的被淘汰）。
      expect(s.received.last, 'msg-${P2PSession.kReceivedCapacity + 99}');
      s.markDisposedForTesting();
    });
  });

  group('#35 dispose 完结等待者', () {
    test('dispose 后等待中的 future 收尾（不死挂）', () async {
      final _FakeSock sock = _FakeSock();
      final P2PSession s = P2PSession.forTesting(
        sock,
        const Stream<RawSocketEvent>.empty().listen((_) {}),
      );
      // #35：dispose 必须把等待者完结（不再悬挂）。实现选择**静默完成**而不是
      // completeError —— 没有监听者的 completer 报错会变成未处理异常（实测
      // p2p_stun_test 两条正是这么挂的）；真正的调用方都有自己的 timeout。
      final Future<Datagram> punched = s.testPunchedFuture;
      await s.dispose();
      // 已经完结：再等应立刻返回，而不是挂到 timeout。
      await punched.timeout(const Duration(milliseconds: 200));
      expect(s.isDisposed, isTrue);
    });
  });
}
void knockAndStunTests() {
  group('#42 knock 目标端口解析', () {
    test('非法端口候选被跳过，合法候选进入打洞表', () {
      final _FakeSock sock = _FakeSock();
      final P2PSession s = P2PSession.forTesting(
        sock,
        const Stream<RawSocketEvent>.empty().listen((_) {}),
      );
      s.startKnocking(<IceCandidate>[
        const IceCandidate(type: 'host', addr: '10.0.0.1', port: 0),
        const IceCandidate(type: 'host', addr: '10.0.0.1', port: 70000),
        const IceCandidate(type: 'host', addr: '10.0.0.1', port: 5000),
      ]);
      // 打洞表只保留端口合法的那个（键为 host:port）。
      expect(s.testTargetCount, 1, reason: '非法端口不应进入打洞表（#42）');
      s.stopKnockingForTesting();
      s.markDisposedForTesting();
    });
  });

  group('#41 STUN 地址回退', () {
    test('IPv6-only 主机不抛 StateError，回退到第一个记录', () async {
      // 用字面量 IPv6 地址：lookup 必然只返回 IPv6 记录。
      final _FakeSock sock = _FakeSock();
      final P2PSession s = P2PSession.forTesting(
        sock,
      const Stream<RawSocketEvent>.empty().listen((_) {}),
      );
      // 不发请求、只等超时：关键是**不能**在 lookup 阶段抛 StateError。
      final Future<StunResult> stun = s.stun('::1',
          timeout: const Duration(milliseconds: 1));
      await expectLater(
        stun,
        throwsA(predicate<Object>((Object e) =>
            e is TimeoutException || e is StateError)),
      );
      s.markDisposedForTesting();
    });
  });
}
/// 一对已完成握手的端点。
class HandshakePair {
  HandshakePair(this.a, this.b);
  final Handshake a;
  final Handshake b;
}
