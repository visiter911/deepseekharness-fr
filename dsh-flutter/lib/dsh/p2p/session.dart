/// 一个 P2P 会话：**同一个 UDP socket** 上完成 STUN / 打洞 / §7 握手 / §8 帧收发。
///
/// 关键约束：一个 [RawDatagramSocket] 只能 `listen` 一次，所以从建 socket 到收尾只挂
/// 一个订阅，收到的包在 [_onPacket] 里按类型分派：
///   * STUN 响应（Binding Success 且 txid 匹配）→ 交给等待中的 STUN 事务；
///   * `HS1:` 前缀的握手 JSON（hello / auth / ready）；
///   * 明文 `knock` / `ping` / `pong`（打洞与握手前的探活）；
///   * §8 数据帧（`ver|flags|seq(6)` + GCM ct/tag，握手完成后）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'handshake.dart';
import 'reliable.dart';
import 'stun.dart';

/// 握手承载前缀（与电脑端一致：`HS1:` + JSON）。
const String _kHandshakePrefix = 'HS1:';

/// 一个候选（与电脑端 Candidate 字段对齐：ip / port / type）。
class IceCandidate {
  const IceCandidate({required this.type, required this.addr, required this.port});

  /// `host` / `srflx`。`relay` 一律拒绝（本方案不引入中继）。
  final String type;
  final String addr;
  final int port;

  Map<String, dynamic> toJson() =>
      <String, dynamic>{'ip': addr, 'port': port, 'type': type};

  static IceCandidate? fromJson(Map<String, dynamic> j) {
    final String? t = j['type'] as String?;
    final String? ip = (j['ip'] as String?) ?? (j['addr'] as String?);
    final int? p = (j['port'] as num?)?.toInt();
    if (t == null || ip == null || p == null) return null;
    if (t != 'host' && t != 'srflx') return null;
    return IceCandidate(type: t, addr: ip, port: p);
  }
}

/// 一次 P2P 会话的结果。
class P2PResult {
  const P2PResult({
    required this.peer,
    required this.localPort,
    required this.srflx,
    required this.knocks,
  });

  /// 打通后的对端 `ip:port`（数据面地址）。
  final String peer;
  final int localPort;

  /// STUN 反射地址；null = 未配置 STUN 或不可达。
  final String? srflx;
  final int knocks;
}

/// 手机侧 P2P 会话。
class P2PSession {
  P2PSession._(this.sock, this.sub);

  final RawDatagramSocket sock;
  final StreamSubscription<RawSocketEvent> sub;

  /// 32 字节预共享密钥；非空则启用 §7 握手与 §8 加密。
  Uint8List? psk;

  /// 握手角色：`pc` 先发 hello，`phone` 等对端。
  String roleName = 'phone';

  /// 握手状态机。
  Handshake? handshake;

  /// 握手是否完成（完成后才能收发 §8 数据帧）。
  bool handshakeReady = false;

  /// §8 的数据帧序号。
  final SeqState seq = SeqState();

  /// 可靠消息层；非空时 §8 帧明文交给它重组（RPC/大消息走这条）。
  ReliableChannel? reliable;

  /// 最近一条加密 ping 的 RTT（ms）。
  double? encryptedRttMs;

  /// 收到的明文（含解密后的帧内容），供测试与上层读取。
  final List<String> received = <String>[];

  final Map<String, InternetAddress> _targets = <String, InternetAddress>{};
  final Completer<Datagram> _punched = Completer<Datagram>();
  Completer<void>? _pong;
  Completer<double>? _encPing;
  Stopwatch? _encPingSw;
  Datagram? _peer;
  Timer? _knockTimer;
  int knocks = 0;
  final Map<String, Completer<StunResult>> _stunWaits =
      <String, Completer<StunResult>>{};

  /// 建会话并挂上唯一的监听。
  static Future<P2PSession> open() async {
    final RawDatagramSocket sock =
        await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    late P2PSession s;
    final StreamSubscription<RawSocketEvent> sub = sock.listen((RawSocketEvent e) {
      if (e != RawSocketEvent.read) return;
      final Datagram? d = sock.receive();
      if (d != null) s._onPacket(d);
    });
    s = P2PSession._(sock, sub);
    return s;
  }

  int get port => sock.port;

  /// 当前数据面对端（打通并握手后可用）。
  String? get peerAddress {
    final Datagram? p = _peer;
    return p == null ? null : '${p.address.address}:${p.port}';
  }

  // ---------------- STUN（复用同一 socket）----------------

  /// 向 [host]:[port] 发 Binding Request，等**同一个 socket** 上的响应。
  Future<StunResult> stun(String host,
      {int port = 3478, Duration timeout = const Duration(seconds: 3)}) async {
    final StunTx tx = StunTx();
    final String key = _txKey(tx.id);
    final Completer<StunResult> c = Completer<StunResult>();
    _stunWaits[key] = c;
    final InternetAddress addr = (await InternetAddress.lookup(host))
        .firstWhere((InternetAddress a) => a.type == InternetAddressType.IPv4);
    sock.send(tx.request(), addr, port);
    try {
      return await c.future.timeout(timeout);
    } finally {
      _stunWaits.remove(key);
    }
  }

  static String _txKey(List<int> id) =>
      id.map((int b) => b.toRadixString(16).padLeft(2, '0')).join();

  bool _tryStun(Datagram d) {
    if (d.data.length < 20 || d.data[0] != 0x01 || d.data[1] != 0x01) return false;
    final String key = _txKey(d.data.sublist(8, 20));
    final Completer<StunResult>? c = _stunWaits[key];
    if (c == null) return false;
    final StunResult? r = parseMapped(d.data);
    if (r != null && !c.isCompleted) c.complete(r);
    return true;
  }

  // ---------------- 打洞 ----------------

  /// 向对端候选周期性发 `knock`（裸文本，握手前也允许）。
  void startKnocking(List<IceCandidate> theirs) {
    for (final IceCandidate c in theirs) {
      _targets['${c.addr}:${c.port}'] = InternetAddress(c.addr);
    }
    _knockTimer ??= Timer.periodic(const Duration(milliseconds: 200), (Timer t) {
      for (final MapEntry<String, InternetAddress> e in _targets.entries) {
        sock.send(utf8.encode('knock'), e.value, int.parse(e.key.split(':').last));
        knocks++;
      }
    });
  }

  /// 等到收到对端任意回包（打通），停掉 knock 定时器。
  Future<P2PResult> finish({
    String? srflx,
    Duration knockTimeout = const Duration(seconds: 20),
  }) async {
    Datagram peer;
    try {
      peer = await _punched.future.timeout(knockTimeout);
    } on TimeoutException {
      await dispose();
      throw StateError(
          'NAT_SYMMETRIC_UNSUPPORTED: $knockTimeout 内未打通（发了 $knocks 个 knock）');
    }
    _knockTimer?.cancel();
    // 数据面地址钉死在这条活五元组上。
    _peer = peer;
    return P2PResult(
      peer: '${peer.address.address}:${peer.port}',
      localPort: port,
      srflx: srflx,
      knocks: knocks,
    );
  }

  // ---------------- §7 握手 ----------------

  /// 发起（或等待）握手，完成后返回到 `ready`。
  Future<void> startHandshake({Duration timeout = kHandshakeTimeout}) async {
    final Uint8List? p = psk;
    final Datagram? peer = _peer;
    if (p == null || peer == null) {
      throw StateError('startHandshake 需要 psk 与已打通的对端');
    }
    handshake ??= Handshake(role: roleName, psk: p);
    if (handshakeReady) return;
    final Map<String, dynamic>? hello = handshake!.start();
    if (hello != null) {
      _sendPlain(_kHandshakePrefix + Handshake.jsonOf(hello), peer.address, peer.port);
    }
    final Completer<void> c = Completer<void>();
    _hsDone = c;
    try {
      await c.future.timeout(timeout);
    } on TimeoutException {
      throw HandshakeFailure('HANDSHAKE_TIMEOUT', '${timeout.inSeconds}s 内未完成握手');
    } finally {
      _hsDone = null;
    }
  }

  Completer<void>? _hsDone;

  void _sendPlain(String text, InternetAddress addr, int port) {
    sock.send(utf8.encode(text), addr, port);
  }

  void _onHandshakeJson(Handshake hs, String text, InternetAddress addr, int port) {
    final Map<String, dynamic> msg = Handshake.parseJson(text);
    final List<Map<String, dynamic>> out =
        hs.onMessage(msg, onReady: () => _onHandshakeReady(addr, port));
    for (final Map<String, dynamic> m in out) {
      _sendPlain(_kHandshakePrefix + Handshake.jsonOf(m), addr, port);
    }
  }

  void _onHandshakeReady(InternetAddress addr, int port) {
    if (handshakeReady) return;
    handshakeReady = true;
    final Completer<void>? c = _hsDone;
    if (c != null && !c.isCompleted) c.complete();
  }

  // ---------------- §8 数据帧 ----------------

  /// 发一条 §8 加密帧（握手完成后可用）。
  void send(String plain) {
    final Handshake? hs = handshake;
    final Datagram? peer = _peer;
    if (hs == null || !handshakeReady || peer == null) {
      throw StateError('握手未完成，不能发送数据帧');
    }
    sock.send(hs.encodeFrame(plain, seq), peer.address, peer.port);
  }

  /// 握手后发一条加密 ping，等对端的加密 pong，返回 RTT(ms)。
  Future<double> pingEncrypted({Duration timeout = const Duration(seconds: 8)}) async {
    final Handshake? hs = handshake;
    final Datagram? peer = _peer;
    if (hs == null || !handshakeReady || peer == null) {
      throw StateError('pingEncrypted 需要先完成握手');
    }
    final Completer<double> c = Completer<double>();
    _encPing = c;
    final Stopwatch sw = Stopwatch()..start();
    _encPingSw = sw;
    sock.send(hs.encodeFrame('ping dsh', seq), peer.address, peer.port);
    try {
      return await c.future.timeout(timeout);
    } finally {
      _encPing = null;
    }
  }

  // ---------------- 分发器 ----------------

  void _onPacket(Datagram d) {
    if (_tryStun(d)) return;
    final List<int> data = d.data;
    if (data.isEmpty) return;

    // §8 数据帧（握手完成后）：ver=0x01 且长度 >= 8+16。
    if (handshakeReady && data[0] == 0x01 && data.length >= 8 + 16) {
      final String? dec = handshake!.decodeFrame(Uint8List.fromList(data), seq);
      if (dec != null) {
        // 协议内部帧（pong 心跳）不走可靠层；其余交给可靠层重组。
        final ReliableChannel? ch = reliable;
        if (ch != null && !dec.startsWith('pong')) {
          ch.onFrame(dec);
          return;
        }
        received.add(dec);
        if (dec.startsWith('pong')) {
          final Completer<double>? c = _encPing;
          if (c != null && !c.isCompleted) {
            final double rtt = (_encPingSw?.elapsedMicroseconds ?? 0) / 1000.0;
            encryptedRttMs = rtt;
            c.complete(rtt);
          }
        }
      }
      return;
    }

    final String plain = utf8.decode(data, allowMalformed: true);

    // 握手承载（HS1: + JSON）：收到就按需建状态机（对端可能先于我们发起）。
    if (plain.startsWith(_kHandshakePrefix)) {
      final Uint8List? p = psk;
      if (p == null) return;
      handshake ??= Handshake(role: roleName, psk: p);
      _peer = d;
      _onHandshakeJson(handshake!, plain.substring(_kHandshakePrefix.length),
          d.address, d.port);
      return;
    }

    received.add(plain);
    // 打洞阶段的回包：任意来源都要记成数据面地址（最近一次真实来源胜出）。
    if (plain.startsWith('knock')) {
      _peer = d;
      _sendPlain('knock', d.address, d.port);
      if (!_punched.isCompleted) _punched.complete(d);
      return;
    }
    if (plain.startsWith('pong')) {
      _peer = d;
      if (!_punched.isCompleted) _punched.complete(d);
      final Completer<void>? c = _pong;
      if (c != null && !c.isCompleted) c.complete();
      return;
    }
    if (plain.startsWith('ping')) {
      _peer = d;
      final String tail = plain.length > 4 ? plain.substring(4) : '';
      _sendPlain('pong:$tail', d.address, d.port);
      if (!_punched.isCompleted) _punched.complete(d);
    }
  }

  /// 关闭 socket 与订阅。
  Future<void> dispose() async {
    _knockTimer?.cancel();
    await sub.cancel();
    sock.close();
  }
}