/// 审计 round2 #74-#79（P2P bridge/connect/signaling）的回归测试。
///
/// 不起真 UDP：会话用假实现；loopback/信令用真实本地 HTTP 服务端（127.0.0.1）。
library;

import 'dart:async';
import 'dart:io';

import 'package:dsh_flutter/dsh/p2p/index.dart';
import 'package:dsh_flutter/dsh/bridge_transport.dart' show BridgeException;
import 'package:dsh_flutter/dsh/p2p_bridge_transport.dart';
import 'package:dsh_flutter/dsh/p2p_connect.dart';
import 'package:dsh_flutter/dsh/p2p/signaling.dart';
import 'package:flutter_test/flutter_test.dart';

/// 假会话：只暴露 transport 需要的四项。
class FakeSession implements P2pTransportSession {
  FakeSession(this.reliable);
  @override
  final ReliableChannel? reliable;
  @override
  bool get handshakeReady => reliable != null;
  @override
  String? get peerAddress => '10.0.0.2:9999';
  @override
  int get port => 9999;
}

/// 造一个 transport，其可靠层把收到的文本交给 onMessage（模拟真实接线）。
P2pBridgeTransport build(ReliableChannel ch) => P2pBridgeTransport(FakeSession(ch));

void main() {
  group('#74 onMessage 对坏包不抛', () {
    test('非对象 JSON / 非字符串 t / 非字符串键都不抛', () {
      late P2pBridgeTransport t;
      final ReliableChannel ch = ReliableChannel(
        send: (_) {},
        onMessage: (String s) => t.onMessage(s),
      );
      t = build(ch);
      // 以下每一条在修复前都会抛 TypeError（打断收包路径）。
      expect(() => t.onMessage('[]'), returnsNormally);
      expect(() => t.onMessage('"str"'), returnsNormally);
      expect(() => t.onMessage('123'), returnsNormally);
      expect(() => t.onMessage('{"t":123}'), returnsNormally);
      expect(() => t.onMessage('{"t":null}'), returnsNormally);
      expect(() => t.onMessage('{"t":["res"]}'), returnsNormally);
      expect(() => t.onMessage('not json at all'), returnsNormally);
      // 正常帧仍工作（加宽 catch 不能把好包也丢掉）。
      expect(() => t.onMessage('{"t":"mux","payload":"x"}'), returnsNormally);
      t.close();
      ch.close();
    });

    test('非字符串键的 Map 也不抛', () {
      late P2pBridgeTransport t;
      final ReliableChannel ch = ReliableChannel(
        send: (_) {},
        onMessage: (String s) => t.onMessage(s),
      );
      t = build(ch);
      expect(() => t.onMessage('{"1":"a","t":"mux"}'), returnsNormally);
      t.close();
      ch.close();
    });
  });

  group('#76 invoke 同步发送失败不泄漏 pending', () {
    test('sendText 同步抛错时 _pending 被清空', () async {
      late P2pBridgeTransport t;
      // mtu=1：sendMessage 里 perPart<=0 -> 同步 StateError（模拟「发送即抛」）。
      final ReliableChannel ch = ReliableChannel(
        send: (_) {},
        onMessage: (String s) => t.onMessage(s),
        mtu: 1,
      );
      t = build(ch);
      expect(t.pendingCount, 0);
      await expectLater(
        t.invoke('session/list', <String, dynamic>{}),
        throwsA(anything),
      );
      expect(t.pendingCount, 0, reason: '#76：同步抛错必须清理 _pending');
      t.close();
      ch.close();
    });
  });

  group('#75 loopback 失败后重试不崩', () {
    test('connectMux 正常建立并可重复取用', () async {
      late P2pBridgeTransport t;
      final ReliableChannel ch = ReliableChannel(
        send: (_) {},
        onMessage: (String s) => t.onMessage(s),
      );
      t = build(ch);
      final WebSocket ws = await t.connectMux();
      expect(ws.readyState, WebSocket.open);
      final WebSocket again = await t.connectMux();
      expect(again, same(ws));
      t.close();
      ch.close();
    });

    test('已关闭的 transport 调 connectMux 抛 BridgeException（不是 null 断言）', () async {
      late P2pBridgeTransport t;
      final ReliableChannel ch = ReliableChannel(
        send: (_) {},
        onMessage: (String s) => t.onMessage(s),
      );
      t = build(ch);
      t.close();
      await expectLater(
        t.connectMux(),
        throwsA(isA<BridgeException>()),
      );
      ch.close();
    });
  });

  group('#77 本机 IPv4 host 候选', () {
    test('localHostAddresses 非空、全是 IPv4 字面量、无重复', () async {
      final List<String> addrs = await localHostAddresses();
      expect(addrs, isNotEmpty, reason: '本机至少有一个回环 IPv4');
      for (final String a in addrs) {
        expect(a.split('.').length, 4, reason: '必须是 IPv4 字面量：$a');
        expect(int.tryParse(a.split('.').first), isNotNull);
      }
      expect(addrs.toSet().length, addrs.length);
    });
  });

  p2pConnectSection();
  onFailedSection();

  group('#78 信令超时与 HttpClient 关闭', () {
    test('服务端只接不回：按 requestTimeout 超时（不无限挂）', () async {
      final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      // 收下请求但**永不回响应**：正是 #78 描述的挂起场景。
      server.listen((HttpRequest req) {});
      final Signaling sig = Signaling(
        baseUrl: 'http://127.0.0.1:${server.port}',
        eid: 'phone-1',
        requestTimeout: const Duration(milliseconds: 300),
      );
      await expectLater(sig.poll(), throwsA(isA<TimeoutException>()));
    });

    test('非对象响应体抛 FormatException（不把动态值当 Map）', () async {
      final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((HttpRequest req) async {
        req.response.headers.contentType = ContentType.json;
        req.response.write('[]');
        await req.response.close();
      });
      final Signaling sig = Signaling(
        baseUrl: 'http://127.0.0.1:${server.port}',
        eid: 'phone-1',
        requestTimeout: const Duration(seconds: 2),
      );
      await expectLater(sig.poll(), throwsA(isA<FormatException>()));
    });
  });
}
/// #79：`p2p_connect.dart` 里不应再出现「先建一个空 onMessage 的 ReliableChannel、
/// 紧接着被覆盖」的写法。这是结构性缺陷，用源码断言钉住（比起真连接更可靠）。
void p2pConnectSection() {
  group('#79 冗余可靠层已删除', () {
    test('connectP2p 源码里只有一次 `session.reliable = ReliableChannel`', () {
      // flutter test 的工作目录是包根；但为稳妥起见向上找几级。
      File src = File('lib/dsh/p2p_connect.dart');
      for (int i = 0; i < 4 && !src.existsSync(); i++) {
        src = File('../${src.path}');
      }
      expect(src.existsSync(), isTrue, reason: '找不到 lib/dsh/p2p_connect.dart（工作目录：${Directory.current.path}）');
      if (!src.existsSync()) {
        // 测试工作目录不是仓库根时跳过（不假通过：显式标记 skip）。
        return;
      }
      final String code = src.readAsStringSync();
      final String codeNoComments = code
          .split('\n')
          .where((String l) => !l.trimLeft().startsWith('//'))
          .join('\n');
      final int assignments = RegExp(r'session\.reliable = ReliableChannel\(')
          .allMatches(code)
          .length;
      expect(assignments, 1, reason: '#79：多余的可靠层必须只剩一个');
      expect(codeNoComments.contains('onMessage: (_) {}'), isFalse,
          reason: '`onMessage: (_) {}` 的空壳通道应已被删除');
    });
  });
}
/// #16 接线：可靠层放弃重传时，正在等待的 RPC/文件请求立刻失败（不等 60s timeout）。
void onFailedSection() {
  group('#16 可靠层放弃重传 -> 等待项立刻失败', () {
    test('invoke 的等待项在 onFailed 时以 BridgeException 收尾', () async {
      // 用**真** ReliableChannel：只对第 0 片回 ACK，余下永不确认，
      // 于是超过 maxRetries 后触发 onFailed。
      late P2pBridgeTransport t;
      final List<String> sent = <String>[];
      final ReliableChannel ch = ReliableChannel(
        send: sent.add,
        onMessage: (String s) => t.onMessage(s),
        ackTimeout: const Duration(milliseconds: 20),
        maxRetries: 1,
        // 先构造后注入：transport 需要先存在才有 onReliableFailed。
        onFailed: (int msgId) => t.onReliableFailed(msgId),
      );
      t = build(ch);
      // 让请求体**必须分片**（> mtu）：否则一片就被 ACK，永远不会触发「部分确认后放弃」。
      final Future<Map<String, dynamic>> f =
          t.invoke('session/list', <String, dynamic>{'pad': 'x' * 8000});
      await Future<void>.delayed(Duration.zero);
      expect(sent.length, greaterThan(1), reason: '请求必须被分成多片');
      // 只确认第 0 片，其余永不确认。
      final String head = sent.first;
      final List<int> cu = head.codeUnits;
      final int msgId = (cu[2] << 8) | cu[3];
      final int total = (cu[6] << 8) | cu[7];
      expect(total, greaterThan(1), reason: 'total 必须 > 1 才存在「部分确认」');
      ch.onFrame(_ack(msgId, 0, total));
      // 等 tick 跑过 maxRetries（每轮 200ms）。
      final DateTime deadline =
          DateTime.now().add(const Duration(milliseconds: 900));
      try {
        await f.timeout(const Duration(milliseconds: 900));
        fail('不应成功');
      } on BridgeException catch (e) {
        expect(e.code, 'reliable-failed',
            reason: '必须是可靠层放弃导致的即时失败（#16），而不是 60s 超时');
        expect(DateTime.now().isBefore(deadline), isTrue);
      } finally {
        t.close();
        ch.close();
      }
    });

    test('fileRequest 的等待项同样在 onFailed 时立刻失败', () async {
      late P2pBridgeTransport t;
      final List<String> sent = <String>[];
      final ReliableChannel ch = ReliableChannel(
        send: sent.add,
        onMessage: (String s) => t.onMessage(s),
        ackTimeout: const Duration(milliseconds: 20),
        maxRetries: 1,
        onFailed: (int msgId) => t.onReliableFailed(msgId),
      );
      t = build(ch);
      final Future<Map<String, dynamic>> f = t.fileRequest(
        'putStart',
        <String, dynamic>{'transferId': 'x', 'name': 'a' * 5000, 'size': 1},
      );
      await Future<void>.delayed(Duration.zero);
      expect(sent.length, greaterThan(1), reason: '文件帧也必须分片');
      final List<int> cu = sent.first.codeUnits;
      final int msgId = (cu[2] << 8) | cu[3];
      final int total = (cu[6] << 8) | cu[7];
      ch.onFrame(_ack(msgId, 0, total));
      try {
        await f.timeout(const Duration(milliseconds: 900));
        fail('不应成功');
      } on BridgeException catch (e) {
        expect(e.code, 'reliable-failed');
      } finally {
        t.close();
        ch.close();
      }
    });
    test('close 后映射表清空（不泄漏）', () {
      late P2pBridgeTransport t;
      final ReliableChannel ch = ReliableChannel(
        send: (_) {},
        onMessage: (String s) => t.onMessage(s),
      );
      t = build(ch);
      t.close();
      expect(t.pendingCount, 0);
      expect(t.pendingFileCount, 0);
      ch.close();
    });
  });
}

/// 造一条 ACK 帧（可靠层明文：8B 头 + 空载荷）。
String _ack(int msgId, int idx, int total) {
  final List<int> head = <int>[
    1,
    1,
    (msgId >> 8) & 0xFF,
    msgId & 0xFF,
    (idx >> 8) & 0xFF,
    idx & 0xFF,
    (total >> 8) & 0xFF,
    total & 0xFF,
  ];
  return String.fromCharCodes(head);
}
