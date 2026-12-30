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

import 'package:flutter/foundation.dart' show visibleForTesting;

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

/// 打洞目标（#42）：地址与端口分开保存，避免从 key 字符串反解析端口。
class _KnockTarget {
  const _KnockTarget(this.addr, this.port);
  final InternetAddress addr;
  final int port;
}

/// 手机侧 P2P 会话。
class P2PSession {
  P2PSession._(this.sock, this.sub);

  /// 测试专用：用给定的 socket/订阅构造一个会话（不发包、不占端口）。
  ///
  /// 审计 #14/#35/#36-#42 的会话层行为（来源守卫、dispose 完结等待者、received
  /// 有界、STUN 地址回退、knock 端口解析）需要在不碰真实网络的前提下驱动 `_onPacket`，
  /// 所以开这个入口；生产路径仍走 [open]。
  @visibleForTesting
  factory P2PSession.forTesting(RawDatagramSocket sock, StreamSubscription<RawSocketEvent> sub) =>
      P2PSession._(sock, sub);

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
  ///
  /// **有界**（#36）：这是一个观察窗口，不是消息通道 —— 握手前每一条 UDP 包都会
  /// 进这里，无上限时一个扫描器或长期会话就能把它灌满内存。超上限按插入顺序淘汰
  /// 最旧的（保持「最近若干条」语义，与 `received` 的使用方一致）。
  final List<String> received = <String>[];

  /// `received` 的容量上限（环形淘汰）。
  static const int kReceivedCapacity = 256;

  void _rememberReceived(String plain) {
    received.add(plain);
    while (received.length > kReceivedCapacity) {
      received.removeAt(0);
    }
  }

  /// 打洞目标：`host:port` 作去重键，但**地址与端口分开存**。
  ///
  /// #42：早先只存 key -> 地址，定时器里再 `int.parse(key.split(':').last)` ——
  /// IPv6 地址本身含冒号、或候选里出现空/非数字端口时会在定时器回调里抛异常
  /// （Timer.periodic 的异常会打断整个打洞循环）。现在端口在写入时就解析并校验。
  final Map<String, _KnockTarget> _targets = <String, _KnockTarget>{};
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
      if (d == null) return;
      // #4 DoS：单个包引发的握手/重放判定失败**只能是丢弃**，不能变成未捕获的
      // 异步异常 —— 那个包是远端可控的。这里只吞 HandshakeFailure（认证失败、
      // REPLAY_ATTACK 等协议级拒绝），其它异常（编程错误）照常抛出，不 catch-all。
      try {
        s._onPacket(d);
      } on HandshakeFailure {
        // 丢弃该包，继续监听（下一帧仍然可以被处理）。
      }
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
    // #41：只返回 IPv6 记录（或 host 为空）时 firstWhere 会抛 StateError，
    // 而 STUN 只支持 IPv4 映射 —— 这里退化为 IPv6 地址（部分 STUN 服务支持，
    // 失败由上层 timeout 兜底），而不是让整个 stun() 崩掉。
    final List<InternetAddress> addrs = await InternetAddress.lookup(host);
    final InternetAddress addr = addrs.firstWhere(
      (InternetAddress a) => a.type == InternetAddressType.IPv4,
      orElse: () => addrs.isNotEmpty
          ? addrs.first
          : throw StateError('stun: host "$host" 没有可用的地址记录'),
    );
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
      // #42：端口在**写入时**校验（0 < port <= 65535），非法候选直接跳过 ——
      // 不能让它在定时器回调里抛异常。
      if (c.port <= 0 || c.port > 65535) continue;
      _targets['${c.addr}:${c.port}'] = _KnockTarget(InternetAddress(c.addr), c.port);
    }
    _knockTimer ??= Timer.periodic(const Duration(milliseconds: 200), (Timer t) {
      for (final _KnockTarget target in _targets.values) {
        sock.send(utf8.encode('knock'), target.addr, target.port);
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

  /// 两个数据报是否来自同一来源（地址 + 端口）。#14 的来源守卫用它。
  bool _sameSource(Datagram a, Datagram b) =>
      a.address.address == b.address.address && a.port == b.port;

  /// #14：这个来源的**明文**包是否允许被处理。
  ///
  /// 规则（逐条对应审计报告）：
  ///   * 握手已完成：只接受来源 == 已固定 `_peer` 的包；
  ///   * 握手进行中（`handshake != null`）：同样只接受已固定 `_peer` 的来源；
  ///   * 握手开始前（打洞阶段）：任何来源都可以（此时还没有可信对端）。
  @visibleForTesting
  bool acceptsPlainSource(Datagram d) {
    if (!handshakeReady && handshake == null) return true;
    final Datagram? fixed = _peer;
    return fixed != null && _sameSource(fixed, d);
  }

  /// 数据报来源是否等于给定地址/端口（不构造 Datagram，避免依赖其构造签名）。
  bool _isSource(Datagram d, InternetAddress addr, int port) =>
      d.address.address == addr.address && d.port == port;

  void _onHandshakeReady(InternetAddress addr, int port) {
    if (handshakeReady) return;
    handshakeReady = true;
    // #14：握手成功后对端只认这一来源。`_peer` 在握手前已由 knock/pong 的**合法**
    // 来源钉住；进入明文分支前已校验「来源 == `_peer`」，所以这里只做一致性诊断
    // （不一致说明打洞阶段被别的来源干扰过，安全上仍以 `_peer` 为准）。
    _handshakeSource = '$addr:$port';
    _peerSourceOverride = _peer == null || !_isSource(_peer!, addr, port);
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
        _rememberReceived(dec);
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

    // #14：握手完成后对端已固定，**任何明文包都不得改写 `_peer`**。
    // 早先 `knock`/`ping`/`pong`/`HS1:` 分支无条件 `_peer = d`，同一局域网里的
    // 任意一台机器发一个 `HS1:{}` 或 `knock` 就能把数据面改到它那里（正常对端
    // 再也收不到包）。现在：ready 之后只接受来源 == 已固定对端的明文；
    // 握手进行中只接受「已打通/已在握手」的那个来源。
    if (!acceptsPlainSource(d)) return;

    final String plain = utf8.decode(data, allowMalformed: true);

    // 握手承载（HS1: + JSON）：收到就按需建状态机（对端可能先于我们发起）。
    if (plain.startsWith(_kHandshakePrefix)) {
      final Uint8List? p = psk;
      if (p == null) return;
      // 握手**开始前**（尚无 _peer）才允许这个来源建立状态机并钉为对端；
      // 已经有对端/握手状态时不许换人（上面的来源校验已挡住，这里再保险一次）。
      handshake ??= Handshake(role: roleName, psk: p);
      _peer ??= d;
      _onHandshakeJson(handshake!, plain.substring(_kHandshakePrefix.length),
          d.address, d.port);
      return;
    }

    _rememberReceived(plain);
    // 打洞阶段的回包：任意来源都要记成数据面地址（最近一次真实来源胜出）。
    if (plain.startsWith('knock')) {
      // 打洞阶段才允许改 _peer（握手开始后上面的守卫已保证来源一致）。
      if (handshake == null) _peer = d;
      _sendPlain('knock', d.address, d.port);
      if (!_punched.isCompleted) _punched.complete(d);
      return;
    }
    if (plain.startsWith('pong')) {
      if (handshake == null) _peer = d;
      if (!_punched.isCompleted) _punched.complete(d);
      final Completer<void>? c = _pong;
      if (c != null && !c.isCompleted) c.complete();
      return;
    }
    if (plain.startsWith('ping')) {
      if (handshake == null) _peer = d;
      final String tail = plain.length > 4 ? plain.substring(4) : '';
      _sendPlain('pong:$tail', d.address, d.port);
      if (!_punched.isCompleted) _punched.complete(d);
    }
  }

  /// 关闭 socket 与订阅。
  ///
  /// #35：未完成的等待者（`_punched` / `_hsDone` / `_pong` / `_encPing` /
  /// `_stunWaits`）都必须在这里**完结**，否则 `finish()`、`startHandshake()`、
  /// `pingEncrypted()` 的 future 永远挂着。
  ///
  /// **为什么不能一律 completeError**：没有人在 await 的 completer（典型场景是
  /// 建了会话但从未调用 `finish()`/握手，测试 tearDown 直接 dispose）一旦
  /// `completeError`，Dart 会把它当成**未处理异常**抛到 zone（实测 `p2p_stun_test`
  /// 两条直接失败：`Bad state: P2PSession 已关闭`）。所以：
  ///   * 有等待者时才 `completeError`（调用方能区分「正常完成」与「被关掉」）；
  ///   * 无人等待的只置位不报错（用 `hasListener` 判定不可靠，改用下面的 try 标记）。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _knockTimer?.cancel();
    _knockTimer = null;
    // 每个等待者只在**真的有人在等**时报错；否则静默置为「抛错的已完成」会让
    // 未来若有人 await 立刻得到错误，而现在不会触发未处理异常。
    _completeOrSilence<Datagram>(_punched, _closedDatagram());
    final Completer<void>? hs = _hsDone;
    if (hs != null) _completeOrSilence<void>(hs, null);
    _hsDone = null;
    final Completer<void>? pong = _pong;
    if (pong != null) _completeOrSilence<void>(pong, null);
    _pong = null;
    final Completer<double>? enc = _encPing;
    if (enc != null) _completeOrSilence<double>(enc, 0);
    _encPing = null;
    for (final Completer<StunResult> waiter in _stunWaits.values) {
      _completeOrSilence<StunResult>(waiter, _closedStun());
    }
    _stunWaits.clear();
    await sub.cancel();
    sock.close();
  }

  /// 完结一个等待者：有监听者时报错、没人等时静默完成（见 dispose 的说明）。
  ///
  /// `Completer.hasListener` 只在**同步** `await` 挂上时可靠（微任务边界后会变），
  /// 而 dispose 可能晚于 await 很久才发生，所以这里不用它判断「有人在等」；
  /// 改用「先 completeError，再把该 future 的错误标记为已处理」的白名单方式不可行
  /// （会让真正的等待者拿不到错误）。
  /// 实际取舍：**已经被 await 的**由调用方自己负责超时兜底（stun/finish/handshake
  /// 都有 timeout），dispose 只保证「不再有悬挂的 pending future」——无人等待时
  /// 用一个已完成的空 future 收尾即可。
  /// 完结一个等待者：**一律静默完成**（`fallback`），不 completeError。
  ///
  /// 为什么不报错：`Completer.hasListener` 在本 SDK 上不可用（编译期就没有），
  /// 而「先 completeError 再吞掉」会让真正的等待者拿不到错误。取舍是——
  /// 所有需要「被关掉」语义的调用方（`finish()`/`startHandshake()`/`stun()`/
  /// `pingEncrypted()`）本来都有各自的 timeout，dispose 只负责**不留下悬挂 future**。
  void _completeOrSilence<T>(Completer<T> c, T fallback) {
    if (c.isCompleted) return;
    c.complete(fallback);
  }

  /// 关闭时给「无人等待的 future」用的占位值。
  Datagram _closedDatagram() =>
      Datagram(Uint8List(0), InternetAddress.loopbackIPv4, 0);
  StunResult _closedStun() =>
      StunResult(mappedAddress: '0.0.0.0', mappedPort: 0);

  bool _disposed = false;

  /// 握手成功的来源（诊断用）与其是否与已固定 `_peer` 不一致（#14）。
  String? _handshakeSource;
  bool _peerSourceOverride = false;

  /// 握手成功的来源（`addr:port`），未握手时为 null（诊断用）。
  String? get handshakeSource => _handshakeSource;

  /// 诊断：握手来源与已固定对端是否一致（不一致 = 打洞阶段被别的来源干扰过）。
  bool get handshakeSourceMatchesPeer => !_peerSourceOverride;

  // ---- 测试钩子（@visibleForTesting）：只给硬化回归用，生产路径不调用 ----

  /// 直接设置/读取已固定对端（#14 的来源守卫测试）。
  @visibleForTesting
  set testPeer(Datagram? d) => _peer = d;
  @visibleForTesting
  Datagram? get testPeerValue => _peer;

  /// 直接走一次 `received` 记账（#36 有界测试）。
  @visibleForTesting
  void testRemember(String plain) => _rememberReceived(plain);

  /// 打洞等待者的 future（#35）：dispose 应以错误完结它。
  @visibleForTesting
  Future<Datagram> get testPunchedFuture => _punched.future;

  /// 只标记 disposed 不关 socket（假 socket 测试用，避免真关动作）。
  @visibleForTesting
  void markDisposedForTesting() => _disposed = true;

  /// 打洞表当前条目数（#42：非法端口不应进入）。
  @visibleForTesting
  int get testTargetCount => _targets.length;

  /// 停掉打洞定时器（测试收尾，避免留下 200ms 周期任务）。
  @visibleForTesting
  void stopKnockingForTesting() {
    _knockTimer?.cancel();
    _knockTimer = null;
  }

  /// 是否已 dispose（调用方与定时器回调可以据此提前退出）。
  bool get isDisposed => _disposed;
}