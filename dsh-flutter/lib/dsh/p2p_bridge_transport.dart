/// 把 [P2PSession] 适配成 [DshBridgeTransport]：`invoke` 走可靠 req/res，
/// `connectMux` 走**本机 loopback WebSocket**。
///
/// 为什么 mux 用 loopback WS 而不是改 `DshClient`：`DshClient._openEventStream` 直接
/// 用 `WebSocket`，返回类型是 `WebSocket?`。要不动 `client.dart`，最小做法就是在本机
/// `127.0.0.1:0` 起一个只接受我们自己的 WS 服务端，把它的帧转成 §8 可靠消息发出去、
/// 把收到的消息写回 WS。**只绑 loopback、随机端口、URL 里带一次性 token**，
/// 端口与 token 都不外泄（只有本进程持有）。
///
/// req/res 线上格式（**电脑端必须逐字实现**）：
///```
/// 请求: {"t":"req","id":<int>,"endpoint":"session/list","args":{...}}
/// 响应: {"t":"res","id":<int>,"ok":true,"value":{...}}
///      {"t":"res","id":<int>,"ok":false,"error":{"code":"...","message":"..."}}
///```
/// 这两条都是**可靠层消息**（自动分片、自动 ack/重传），所以 `session/list` 那种
/// 几十上百 KiB 的响应可以整条过。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'bridge_transport.dart';
import 'p2p/reliable.dart';
import 'p2p/session.dart';

/// transport 真正需要的最小会话面（生产用 [P2PSession]，测试可注入假实现）。
abstract interface class P2pTransportSession {
  /// 会话是否已完成 §7 握手（只有完成后才能收发 §8 帧）。
  bool get handshakeReady;

  /// 完成的可靠层消息通道（握手后非空）。
  ReliableChannel? get reliable;

  /// 对端 `ip:port`（仅诊断）。
  String? get peerAddress;

  /// 本地端口（仅诊断）。
  int get port;
}

/// [P2PSession] 满足 [P2pTransportSession]。
class SessionAdapter implements P2pTransportSession {
  SessionAdapter(this._s);
  final P2PSession _s;
  @override
  bool get handshakeReady => _s.handshakeReady;
  @override
  ReliableChannel? get reliable => _s.reliable;
  @override
  String? get peerAddress => _s.peerAddress;
  @override
  int get port => _s.port;
}

/// 一次 RPC 的默认超时。
const Duration kP2pRpcTimeout = Duration(seconds: 20);

/// [P2PSession] → [DshBridgeTransport] 的适配。
class P2pBridgeTransport implements DshBridgeTransport {
  P2pBridgeTransport(this.session);

  final P2pTransportSession session;

  int _nextRpcId = 1;
  final Map<int, Completer<Map<String, dynamic>>> _pending =
      <int, Completer<Map<String, dynamic>>>{};
  bool _closed = false;

  WebSocket? _loopWs;
  HttpServer? _loopServer;


  /// 用来把 mux 的 WS 文本帧送进来的出口（由 [connectMux] 建立）。
  StreamSubscription<Object?>? _wsSub;

  // ---- DshBridgeTransport 的表面（本实现不依赖 TLS/票，给默认值）----
  @override
  String get host => session.peerAddress ?? '';
  @override
  int get port => session.port;
  @override
  String get serverName => 'dsh-p2p';
  @override
  String get caFile => '';
  @override
  String get deviceId => 'p2p';
  @override
  String get authority => host;
  @override
  int get ticketLength => 0;
  @override
  BridgeTicketRefresh get refreshTicket => () async => <String, dynamic>{};

  /// 把可靠层收下的消息交给 RPC 等待者（或 mux 出站）。
  void onMessage(String text) {
    if (_closed) return;
    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(text) as Map<String, dynamic>;
    } on FormatException {
      return;
    }
    final String t = msg['t'] as String? ?? '';
    if (t == 'res') {
      final int id = (msg['id'] as num?)?.toInt() ?? 0;
      final Completer<Map<String, dynamic>>? c = _pending.remove(id);
      if (c == null || c.isCompleted) return;
      if (msg['ok'] == true) {
        final Object? v = msg['value'];
        c.complete(v is Map<String, dynamic> ? v : <String, dynamic>{});
      } else {
        final Object? err = msg['error'];
        c.completeError(BridgeException(
          err is Map ? (err['message']?.toString() ?? 'p2p rpc error') : 'p2p rpc error',
          code: err is Map ? err['code']?.toString() : null,
        ));
      }
      return;
    }
    if (t == 'mux') {
      // 电脑端把 mux 帧作为可靠消息发过来：从**服务端端**写回，客户端那端（= 返回值）才收得到。
      final WebSocket? srv = _serverSide;
      if (srv != null) {
        final Object? payload = msg['payload'];
        srv.add(payload is String ? payload : jsonEncode(payload));
      }
    }
  }

  @override
  Future<void> ensureReady() async {
    if (!session.handshakeReady) {
      throw BridgeException('P2P 会话尚未完成握手', code: 'p2p-not-ready');
    }
  }

  @override
  Future<Map<String, dynamic>> invoke(
    String endpoint,
    Map<String, dynamic> args, {
    Duration timeout = kP2pRpcTimeout,
  }) async {
    if (_closed) throw BridgeException('transport closed', code: 'closed');
    if (!session.handshakeReady) {
      throw BridgeException('P2P 会话尚未完成握手', code: 'p2p-not-ready');
    }
    final int id = _nextRpcId++;
    final Completer<Map<String, dynamic>> c = Completer<Map<String, dynamic>>();
    _pending[id] = c;
    session.reliable!.sendText(jsonEncode(<String, dynamic>{
      't': 'req',
      'id': id,
      'endpoint': endpoint,
      'args': args,
    }));
    try {
      return await c.future.timeout(timeout);
    } on TimeoutException {
      throw BridgeException('P2P RPC 超时（$endpoint，${timeout.inSeconds}s）',
          code: 'timeout');
    } finally {
      _pending.remove(id);
    }
  }

  /// 起本机 loopback WS（只绑 127.0.0.1:0），返回**给 DshClient 用的**那端。
  ///
  /// URL 带一次性 token（32 字节随机），服务端只认这个 token；端口随机且只在本进程
  /// 内存里，不暴露给外部。
  @override
  Future<WebSocket> connectMux({int? retries}) async {
    if (_closed || !session.handshakeReady) {
      throw BridgeException('P2P 会话尚未完成握手', code: 'p2p-not-ready');
    }
    final WebSocket? existing = _loopWs;
    if (existing != null) return existing;
    await _startLoopback();
    return _loopWs!;
  }

  /// 建 loopback 桥（严格两端分工，别把同一对象既当返回值又当转发端）：
  ///
  ///   * `client` —— **返回值**给 DshClient（它只在这条 WS 上 `add`/`listen`）；
  ///   * `srv`    —— 服务端 upgrade 出来的另一端，**只做转发**：
  ///        `srv.listen` → 可靠消息 → 电脑端；
  ///        电脑端回来的 mux 帧 → `srv.add` → client 那端收到。
  Future<void> _startLoopback() async {
    if (_loopServer != null) return;
    final Random rnd = Random.secure();
    final String token =
        List<int>.generate(32, (int _) => rnd.nextInt(256))
            .map((int b) => b.toRadixString(16).padLeft(2, '0'))
            .join();
    final HttpServer server =
        await HttpServer.bind(InternetAddress.loopbackIPv4, 0, shared: false);
    _loopServer = server;
    _loopServerPort = server.port;
    final Completer<WebSocket> srvReady = Completer<WebSocket>();
    server.listen((HttpRequest req) async {
      if (req.uri.path != '/mux' || req.uri.queryParameters['token'] != token) {
        req.response.statusCode = 403;
        await req.response.close();
        return;
      }
      final WebSocket srv = await WebSocketTransformer.upgrade(req);
      _serverSide = srv;
      _wsSub?.cancel();
      _wsSub = srv.listen((Object? data) {
        if (_closed) return;
        final String payload = data is String ? data : data.toString();
        session.reliable!.sendText(jsonEncode(<String, dynamic>{
          't': 'mux',
          'payload': payload,
        }));
      });
      if (!srvReady.isCompleted) srvReady.complete(srv);
    });
    // 自己连自己（只走 loopback）：这里 echo 出来的是**客户端**那端，交给 DshClient。
    _loopWs = await WebSocket.connect(
      'ws://127.0.0.1:${server.port}/mux?token=$token',
    );
    await srvReady.future.timeout(const Duration(seconds: 5));
  }
  int? _loopServerPort;
  WebSocket? _serverSide;
  @override
  void close() {
    _closed = true;
    for (final Completer<Map<String, dynamic>> c in _pending.values) {
      if (!c.isCompleted) {
        c.completeError(BridgeException('transport closed', code: 'closed'));
      }
    }
    _pending.clear();
    _wsSub?.cancel();
    _wsSub = null;
    _loopWs?.close();
    _loopWs = null;
    _serverSide?.close();
    _serverSide = null;
    _loopServer?.close(force: true);
    _loopServer = null;
  }

  /// 本机 loopback 端口（测试用；生产路径不需要它）。
  int? get loopbackPort => _loopServerPort;
}