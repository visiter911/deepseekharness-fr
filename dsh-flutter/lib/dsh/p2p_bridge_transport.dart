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
///
/// 文件传输走单独的一套帧（同样跑在可靠层上，见 [P2pBridgeTransport.fileRequest]）：
///```
/// 请求: {"t":"file","id":<int>,"op":"putStart",...args}
/// 响应: {"t":"file-res","id":<int>,"ok":true,"value":{...}}
///      {"t":"file-res","id":<int>,"ok":false,"error":{"code":"...","message":"..."}}
///```
/// **外层 id 是 int，与 req/res 分开编号**；内层业务标识（如 `transferId`）是 string，
/// 由调用方（[P2pFileTransfer]）生成。两套 id 空间互不相干，所以 file 帧不会误配到
/// 一元 RPC 的等待者上。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'bridge_transport.dart';
import 'p2p/reliable.dart';
import 'p2p/session.dart';

/// 一个在途等待项：属于一元 rpc（`t:'res'`）还是文件帧（`t:'file-res'`）。
///
/// 可靠层的 `onFailed(msgId)` 只给 msgId，所以这里靠这张表反查应该报哪一类错误。
enum _WaitingKind { rpc, file }

class _Waiting {
  const _Waiting(this.id, this.kind, this.completer);
  final int id;
  final _WaitingKind kind;
  final Completer<Map<String, dynamic>> completer;
}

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

/// 单条文件协议帧的默认超时。
///
/// 比 [kP2pRpcTimeout] 宽：一个 1 MiB 分块要在对端落盘才算完，低速链路上比
/// 一次普通 RPC 慢得多，太短会把正常传输判成失败。
const Duration kP2pFileTimeout = Duration(seconds: 60);

/// [P2PSession] → [DshBridgeTransport] 的适配。
class P2pBridgeTransport implements DshBridgeTransport {
  P2pBridgeTransport(this.session);

  final P2pTransportSession session;

  int _nextRpcId = 1;
  final Map<int, Completer<Map<String, dynamic>>> _pending =
      <int, Completer<Map<String, dynamic>>>{};
  bool _closed = false;

  /// 文件帧的 id 空间（与 [_nextRpcId] **分开**计数）：即使两套编号数字相同，
  /// 也靠帧类型 `t` 分流到各自的等待表，不会串。
  int _nextFileId = 1;
  final Map<int, Completer<Map<String, dynamic>>> _pendingFile =
      <int, Completer<Map<String, dynamic>>>{};

  /// 文件帧 id -> 该帧的业务 `transferId`（L5 复审返工）。
  ///
  /// 为什么需要：取消是按**业务传输**（`transferId` 是 string）发起的，而等待表
  /// 按**帧 id**（int）索引。没有这张反查表，取消只能让上层自己失败，transport
  /// 里那条在途等待项仍旧活着，一直挂到它自己的 60s 超时才被清理。
  final Map<int, String> _pendingFileTransfer = <int, String>{};

  /// 可靠层 msgId -> 对应的等待项（#16 接线）。
  ///
  /// 为什么需要：可靠层在**部分分片被确认、余下分片超过 maxRetries** 时会放弃整条
  /// 消息并回调 `onFailed(msgId)`；不接线的话等待方只能干等到自己的 60s timeout
  /// （而消息早就发不出去了）。这里记下 msgId 与等待项的对应关系，收尾时立刻报错。
  final Map<int, _Waiting> _byMsgId = <int, _Waiting>{};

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
    // #74：这里收到的文本来自对端，形状不可信。`jsonDecode` 除了 FormatException，
    // 还会因为 `[]` / `"str"` / `{"t":123}` 之类的形状在**强制转换**处抛 TypeError；
    // 早先只 catch FormatException，一个坏包就能把整条收包路径打断（异常穿到
    // 可靠层的 onMessage 回调里，后续帧全部收不到）。现在：全部 try 兜住 + 显式
    // 类型判断，坏包直接丢弃。
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final Map<Object?, Object?> raw = decoded;
    final Object? type = raw['t'];
    final String t = type is String ? type : '';
    // 非字符串键的 Map 在这里同步抛，一并兜住（cast() 是延迟抛，会在后续取值时才炸）。
    final Map<String, dynamic> msg;
    try {
      msg = Map<String, dynamic>.from(raw);
    } catch (_) {
      return;
    }
    if (t.isEmpty) return;
    if (t == 'res') {
      final Object? idRaw = msg['id'];
      final int id = idRaw is num ? idRaw.toInt() : 0;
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
    if (t == 'file-res') {
      // 文件帧响应：与一元 res 同形，但走自己的等待表。
      final Object? idRaw = msg['id'];
      final int id = idRaw is num ? idRaw.toInt() : 0;
      final Completer<Map<String, dynamic>>? c = _pendingFile.remove(id);
      _pendingFileTransfer.remove(id);
      if (c == null || c.isCompleted) return;
      if (msg['ok'] == true) {
        final Object? v = msg['value'];
        c.complete(v is Map<String, dynamic> ? v : <String, dynamic>{});
      } else {
        final Object? err = msg['error'];
        c.completeError(BridgeException(
          err is Map ? (err['message']?.toString() ?? 'p2p file error') : 'p2p file error',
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
    // #76：`sendText` 可能**同步**抛（消息超上限 / 通道已关），早先它写在 try 之外，
    // 异常直接穿出去时 `_pending[id]` 已经登记，等待项永久泄漏（下次同 id 复用还会
    // 被它误导）。现在整段（登记 + 发送 + 等待）都在 try 里，finally 一定清理。
    int? msgId;
    try {
      _pending[id] = c;
      msgId = session.reliable!.sendText(jsonEncode(<String, dynamic>{
        't': 'req',
        'id': id,
        'endpoint': endpoint,
        'args': args,
      }));
      // #16：记下 msgId -> 等待项，可靠层放弃重传时立刻报错（而不是等 timeout）。
      _byMsgId[msgId] = _Waiting(id, _WaitingKind.rpc, c);
      return await c.future.timeout(timeout);
    } on TimeoutException {
      throw BridgeException('P2P RPC 超时（$endpoint，${timeout.inSeconds}s）',
          code: 'timeout');
    } finally {
      if (msgId != null) _byMsgId.remove(msgId);
      _pending.remove(id);
    }
  }

  /// 发一条文件协议帧并等它的 `file-res`（可靠层传输，自动分片/重传）。
  ///
  /// 与 [invoke] 的区别只有两处：帧类型是 `t:'file'`、等待表是 [_pendingFile]。
  /// op 与参数由 [P2pFileTransfer] 定义（putStart/putChunk/putEnd/getStart/getChunk/
  /// getEnd/cancel），本层不理解它们，只做「发出去 + 等回包」。
  ///
  /// @param op 操作名（不带 `t`/`id`，本方法自己加）。
  /// @param args 该操作的业务参数（如 `transferId`、`offset`、`data`）。
  /// @return 成功时的 `value`（空对象兜底）。
  /// @throws BridgeException 传输未就绪 / 超时 / 对端回 `ok:false`。
  Future<Map<String, dynamic>> fileRequest(
    String op,
    Map<String, dynamic> args, {
    Duration timeout = kP2pFileTimeout,
  }) async {
    if (_closed) throw BridgeException('transport closed', code: 'closed');
    if (!session.handshakeReady) {
      throw BridgeException('P2P 会话尚未完成握手', code: 'p2p-not-ready');
    }
    final int id = _nextFileId++;
    final Completer<Map<String, dynamic>> c = Completer<Map<String, dynamic>>();
    // 与 invoke 同一条纪律（#76）：登记 + 发送 + 等待全在 try 内，finally 必清理。
    int? msgId;
    final Object? tidRaw = args['transferId'];
    final String? tid = tidRaw is String && tidRaw.isNotEmpty ? tidRaw : null;
    try {
      _pendingFile[id] = c;
      if (tid != null) _pendingFileTransfer[id] = tid;
      msgId = session.reliable!.sendText(jsonEncode(<String, dynamic>{
        't': 'file',
        'id': id,
        'op': op,
        ...args,
      }));
      // #16：稳定层的 msgId 与文件帧等待项一一对应。
      _byMsgId[msgId] = _Waiting(id, _WaitingKind.file, c);
      return await c.future.timeout(timeout);
    } on TimeoutException {
      throw BridgeException('P2P 文件传输超时（$op，${timeout.inSeconds}s）',
          code: 'timeout');
    } finally {
      // 超时/成功后都要摘掉，否则等待表会随大文件的分块请求无限增长。
      if (msgId != null) _byMsgId.remove(msgId);
      _pendingFile.remove(id);
      _pendingFileTransfer.remove(id);
    }
  }

  /// 可靠层放弃某条消息时的回调（#16 接线）：立刻完成对应等待项，别让调用方干等超时。
  ///
  /// 由 `ReliableChannel(onFailed: ...)` 调用（见 `p2p_connect.dart` 的接线）。
  /// `msgId` 是可靠层分配的；到这里的消息已经**放弃重传**（部分分片确认 + 余下超限），
  /// 再等下去什么也不会来。
  void onReliableFailed(int msgId) {
    final _Waiting? w = _byMsgId.remove(msgId);
    if (w == null) return;
    final bool isFile = w.kind == _WaitingKind.file;
    if (isFile) {
      _pendingFile.remove(w.id);
      _pendingFileTransfer.remove(w.id);
    } else {
      _pending.remove(w.id);
    }
    if (w.completer.isCompleted) return;
    w.completer.completeError(BridgeException(
      isFile
          ? 'P2P 文件帧发送失败（可靠层放弃重传，msgId=$msgId）'
          : 'P2P RPC 发送失败（可靠层放弃重传，msgId=$msgId）',
      code: 'reliable-failed',
    ));
  }

  /// 取消某个业务传输（`transferId`）在等的**所有**文件帧（L5 复审返工）。
  ///
  /// 与可靠层/对端无关：它在**本地**把等待项立刻以
  /// `code: 'cancelled'` 失败并摘掉，于是调用方（`P2pFileTransfer.cancel()` 的
  /// `finally` 路径）不必再让这条等待项活到自己的 60s 超时。对端的清理仍由
  /// 上层发出的 `cancel` 帧负责 —— 两件事正交，各管一半。
  ///
  /// 返回被取消的帧数（0 = 没有在途项，可能是它已经自己结束了）。
  int cancelFileTransfer(String transferId) {
    if (transferId.isEmpty) return 0;
    final List<int> ids = <int>[];
    for (final MapEntry<int, String> e in _pendingFileTransfer.entries) {
      if (e.value == transferId) ids.add(e.key);
    }
    for (final int id in ids) {
      _pendingFileTransfer.remove(id);
      final Completer<Map<String, dynamic>>? c = _pendingFile.remove(id);
      if (c == null || c.isCompleted) continue;
      c.completeError(BridgeException(
        'P2P 文件传输已取消（$transferId）',
        code: 'cancelled',
      ));
    }
    return ids.length;
  }

  /// 有在途文件帧在等的业务传输 id（诊断/测试用）。
  ///
  /// 用它验证「取消之后不再有活等待」，而不是只看等待表长度 ——
  /// forge 出来的 pending 项若已 completeError，就不算活等待。
  List<String> get pendingFileTransferIds {
    final List<String> out = <String>[];
    for (final MapEntry<int, String> e in _pendingFileTransfer.entries) {
      if (_pendingFile.containsKey(e.key)) out.add(e.value);
    }
    return out;
  }

  /// 是否有文件帧在等回包（测试/诊断用）。
  int get pendingFileCount => _pendingFile.length;

  /// 一元 RPC 的等待表大小（测试/诊断用）；#76 用它验证同步发送失败不留残项。
  int get pendingCount => _pending.length;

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
    // #75：`_loopWs!` 在 `_startLoopback` 失败后会把 null 断言成非空而崩（TypeError）。
    // 明确抛可诊断的 BridgeException。
    final WebSocket? ws = _loopWs;
    if (ws == null) {
      throw BridgeException('loopback 桥未建立（P2P mux 不可用）',
          code: 'loopback-unavailable');
    }
    return ws;
  }

  /// 建 loopback 桥（严格两端分工，别把同一对象既当返回值又当转发端）：
  ///
  ///   * `client` —— **返回值**给 DshClient（它只在这条 WS 上 `add`/`listen`）；
  ///   * `srv`    —— 服务端 upgrade 出来的另一端，**只做转发**：
  ///        `srv.listen` → 可靠消息 → 电脑端；
  ///        电脑端回来的 mux 帧 → `srv.add` → client 那端收到。
  Future<void> _startLoopback() async {
    if (_loopServer != null && _loopWs != null) return;
    // #75：**任一步失败都必须把已建的服务端资源清干净**。早先 `await HttpServer.bind`
    // 之后如果 WebSocket.connect / srvReady.timeout 抛错，`_loopServer` 会残留非空，
    // 下一次 connectMux 看到 `_loopServer != null` 直接 return，然后 `_loopWs!` 崩。
    try {
      await _startLoopbackUnsafe();
    } catch (error) {
      final HttpServer? server = _loopServer;
      _loopServer = null;
      _loopServerPort = null;
      _loopWs = null;
      _serverSide = null;
      if (server != null) {
        try {
          await server.close(force: true);
        } catch (_) {
          // 关失败不掩盖原始错误。
        }
      }
      if (error is BridgeException) rethrow;
      throw BridgeException('loopback 桥启动失败：$error', code: 'loopback-failed');
    }
  }

  /// [_startLoopback] 的本体；失败清理在调用方（见那里的 #75 说明）。
  Future<void> _startLoopbackUnsafe() async {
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
    for (final Completer<Map<String, dynamic>> c in _pendingFile.values) {
      if (!c.isCompleted) {
        c.completeError(BridgeException('transport closed', code: 'closed'));
      }
    }
    _pendingFile.clear();
    _pendingFileTransfer.clear();
    _byMsgId.clear();
    _wsSub?.cancel();
    _wsSub = null;
    _loopWs?.close();
    _loopWs = null;
    _serverSide?.close();
    _serverSide = null;
    _loopServer?.close(force: true);
    _loopServer = null;
    _loopServerPort = null;
  }

  /// 本机 loopback 端口（测试用；生产路径不需要它）。
  int? get loopbackPort => _loopServerPort;
}