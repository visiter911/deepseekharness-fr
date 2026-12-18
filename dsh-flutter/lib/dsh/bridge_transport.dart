/// 运行期「电脑桥接」传输层（路线甲：手机直连 lan-bridge，不走回环代理）。
///
/// 只替换**载体**，不改协议语义：
///   * 一元：`POST https://host:port/bridge/rpc {endpoint,args,rpcId}` → `{ok,value}`；
///   * 流：`wss://host:port/bridge/mux`，帧形状与 `/api/remote.mux` 同构；
///   * 认证：`x-bridge-ticket` + `x-bridge-device` 两个头（没有 cookie）。
///
/// 安全：lan-bridge 用自签证书。这里**不做**盲信（`badCertificateCallback => true`
/// 是整条链的安全洞）：给了 [caFile] 就把 PEM 里第一张证书钉死（DER 逐字节相等），
/// 证书换了就握手失败，中间人顶不了位。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 桥接票据失效时的刷新回调（手机侧内核 `bridge/ticket` 包一层）。
typedef BridgeTicketRefresh = Future<Map<String, dynamic>> Function();

/// 一次桥接调用失败。与 [DshRpcError] 同形（code/details），上层不必区分本地/远端。
class BridgeException implements Exception {
  BridgeException(this.message, {this.code, this.details, this.status});

  final String message;
  final String? code;
  final Object? details;

  /// HTTP 状态码（网络层失败时为 null）。
  final int? status;

  bool get isUnauthorized => status == 401 || status == 403;

  @override
  String toString() => 'BridgeException($code): $message';
}

/// 手机 → 电脑 lan-bridge 的传输层。
class DshBridgeTransport {
  DshBridgeTransport({
    required this.host,
    required this.port,
    required this.serverName,
    required this.caFile,
    required this.deviceId,
    required String ticket,
    required this.refreshTicket,
  }) : _ticket = ticket;  // ignore: prefer_initializing_formals

  final String host;
  final int port;

  /// TLS 校验名（证书 CN，通常是 `dsh-lan-bridge`）。host 是 IP 时必填。
  final String serverName;

  /// 钉住的 CA 文件（PEM 路径）。空串 = 不钉扎（仅限本机调试）。
  final String caFile;

  final String deviceId;

  /// 票据过期/401 时调用，返回 `{ticket, expiresAt, ...}`。
  final BridgeTicketRefresh refreshTicket;

  String _ticket;
  HttpClient? _client;

  /// pinned 叶子证书 DER 的 base64（来自 caFile 第一张证书）。null = 没给 caFile。
  String? _pinnedDerBase64;

  /// 当前票的**长度**（诊断用；绝不暴露票本身）。
  int get ticketLength => _ticket.length;

  String get authority => '$host:$port';

  /// 建 HttpClient（按需一次）。钉扎在 [SecurityContext] 里；主机名不符的例外
  /// 由 [badCertificateCallback] 精确放行（见下）。
  Future<HttpClient> _httpClient() async {
    final cached = _client;
    if (cached != null) return cached;
    final ctx = SecurityContext(withTrustedRoots: false);
    if (caFile.isNotEmpty) {
      final pem = await File(caFile).readAsString();
      ctx.setTrustedCertificatesBytes(utf8.encode(pem));
      _pinnedDerBase64 = _firstPemBody(pem);
    }
    final c = HttpClient(context: ctx)
      ..connectionTimeout = const Duration(seconds: 10)
      ..idleTimeout = const Duration(seconds: 5);
    // dart:io 用 URI 的 host 做 SNI/主机名校验；真机上 host 是局域网 IP 而证书
    // CN 是 DNS 名，必然报 handshake 主机名不符。只对这一种情况放行，且要求
    // 证书与 pinned 文件里的那张 DER **逐字节**相同 —— 别的证书（哪怕同名）拒绝。
    if (serverName.isNotEmpty && serverName != host) {
      c.badCertificateCallback = (X509Certificate cert, String h, int p) {
        if (h != host) return false;
        final pinned = _pinnedDerBase64;
        if (pinned == null) return false;
        if (base64Encode(cert.der) != pinned) return false;
        return cert.subject.contains('CN=$serverName');
      };
    }
    _client = c;
    return c;
  }

  Map<String, String> get _authHeaders => <String, String>{
    'x-bridge-ticket': _ticket,
    'x-bridge-device': deviceId,
  };

  /// 预热：读一次证书文件，拿到客户端。不发起网络请求。
  Future<void> ensureReady() async {
    await _httpClient();
  }

  /// 刷新票：回调返回的 `ticket` 非空才替换（不打印票）。
  Future<bool> _renewTicket() async {
    try {
      final v = await refreshTicket();
      final String? next = v['ticket'] as String?;
      if (next == null || next.isEmpty) return false;
      _ticket = next;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 这个错误是否真的指向“票失效”。
  ///
  /// 关键区别（实测踩过）：lan-bridge 对**策略拒绝**的端点回 `403 forbidden`
  /// （`plugin/*` 是硬拒），那不是票的问题 —— 把 403 一律当票失效去刷票，
  /// 只会造成刷票风暴 + 把业务错说成 `ticket-invalid`（用户看到的是红字
  /// “桥接票据刷新后仍被拒绝”，而票其实好好的）。
  ///
  /// 只有这三种才刷新重试：
  ///   * HTTP 401（未认证）；
  ///   * error.code == `unauthenticated`；
  ///   * error.code == `ticket-invalid`。
  static bool _looksLikeAuthFailure(int status, String? code) {
    if (status == 401) return true;
    return code == 'unauthenticated' || code == 'ticket-invalid';
  }

  /// 一元调用。只有**确实像票失效**（见 [_looksLikeAuthFailure]）才刷新一次重试一次；
  /// 业务错（含 `403 forbidden`、`bridge-down`、上游报错）原样抛出。
  Future<Map<String, dynamic>> invoke(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    final _BridgeAttempt first = await _invokeOnce(endpoint, args);
    final Map<String, dynamic>? value = first.value;
    if (value != null) return value;
    if (!first.worthRefreshing) throw first.failure!;
    final renewed = await _renewTicket();
    final _BridgeAttempt second = await _invokeOnce(endpoint, args);
    if (renewed && second.value != null) return second.value!;
    // 刷新后仍失败：仍然优先报**真实**的错误码（不要一律改写成 ticket-invalid，
    // 否则上游的业务错会被盖掉）。
    throw second.failure ?? BridgeException('桥接票据无效，且刷新失败',
        code: 'ticket-invalid', status: 401);
  }

  /// 单次调用的结果：要么拿到 value，要么拿到应抛出的错误及“是否值得刷票重试”。
  Future<_BridgeAttempt> _invokeOnce(
    String endpoint,
    Map<String, dynamic> args,
  ) async {
    final HttpClient client = await _httpClient();
    final uri = Uri(
      scheme: 'https',
      host: host,
      port: port,
      path: '/bridge/rpc',
    );
    HttpClientRequest req;
    try {
      req = await client.postUrl(uri);
    } on HandshakeException catch (e) {
      throw BridgeException('电脑证书校验失败（可能换了证书或被中间人顶替）：${e.message}',
          code: 'tls-rejected');
    } catch (e) {
      throw BridgeException('连接电脑失败：$e', code: 'connect-failed');
    }
    req.headers.set('content-type', 'application/json');
    _authHeaders.forEach(req.headers.set);
    req.add(utf8.encode(jsonEncode(<String, dynamic>{
      'endpoint': endpoint,
      'args': args,
      'rpcId': 'b${DateTime.now().microsecondsSinceEpoch}',
    })));
    HttpClientResponse res;
    try {
      res = await req.close();
    } on HandshakeException catch (e) {
      throw BridgeException('电脑证书校验失败（可能换了证书或被中间人顶替）：${e.message}',
          code: 'tls-rejected');
    }
    final int status = res.statusCode;
    final String text = await res.transform(utf8.decoder).join();
    Map<String, dynamic> body;
    try {
      body = jsonDecode(text) as Map<String, dynamic>;
    } catch (_) {
      // 401/403 但没有 JSON 体：只能按状态码判（可能是网关层回的空体）。
      if (status == 401 || status == 403) {
        return _BridgeAttempt.failure(
          BridgeException('桥接返回 $status（无响应体）',
              code: 'http-$status', status: status),
          worthRefreshing: status == 401,
        );
      }
      return _BridgeAttempt.failure(
        BridgeException('桥接返回不是 JSON', code: 'bad-json', status: status),
      );
    }
    if (body['ok'] == true) {
      final Object? value = body['value'];
      return _BridgeAttempt.value(
          value is Map<String, dynamic> ? value : <String, dynamic>{});
    }
    final Object? err = body['error'];
    final String? code = err is Map ? err['code']?.toString() : null;
    return _BridgeAttempt.failure(
      BridgeException(
        err is Map ? (err['message']?.toString() ?? 'bridge error') : 'bridge error',
        code: code,
        status: status,
      ),
      worthRefreshing: _looksLikeAuthFailure(status, code),
    );
  }

  /// 打开 `/bridge/mux`（与 `/api/remote.mux` 帧同构，只换载体与头）。
  Future<WebSocket> connectMux({int? retries}) async {
    final HttpClient client = await _httpClient();
    final uri = Uri(
      scheme: 'wss',
      host: host,
      port: port,
      path: '/bridge/mux',
    );
    return _openMux(client, uri, retries ?? 1);
  }

  Future<WebSocket> _openMux(HttpClient client, Uri uri, int attempts) async {
    if (attempts < 0) {
      throw BridgeException('mux 打开失败：票据被拒且刷新无效', code: 'mux-rejected');
    }
    try {
      return await WebSocket.connect(
        uri.toString(),
        headers: _authHeaders,
        customClient: client,
      );
    } on HandshakeException catch (e) {
      throw BridgeException('电脑证书校验失败（可能换了证书或被中间人顶替）：${e.message}',
          code: 'tls-rejected');
    } on WebSocketException {
      // 401/403 时服务端拒绝升级：刷新票后重试（只一次）。
      final renewed = await _renewTicket();
      if (!renewed) rethrow;
      return _openMux(client, uri, attempts - 1);
    }
  }

  /// 从 PEM 里抽第一张证书的正文（去掉头尾与换行），即 DER 的 base64。
  static String? _firstPemBody(String pem) {
    const begin = '-----BEGIN CERTIFICATE-----';
    const end = '-----END CERTIFICATE-----';
    final b = pem.indexOf(begin);
    if (b < 0) return null;
    final e = pem.indexOf(end, b);
    if (e < 0) return null;
    return pem.substring(b + begin.length, e).replaceAll(RegExp(r'\s'), '');
  }

  /// 释放连接池（切回本地或断开时调用）。
  void close() {
    _client?.close(force: true);
    _client = null;
  }
}
/// `_invokeOnce` 的两种结局：拿到 value，或拿到“该抛什么 + 值不值得刷票重试”。
class _BridgeAttempt {
  const _BridgeAttempt._({this.value, this.failure, this.worthRefreshing = false});

  factory _BridgeAttempt.value(Map<String, dynamic> v) =>
      _BridgeAttempt._(value: v);

  factory _BridgeAttempt.failure(BridgeException e, {bool worthRefreshing = false}) =>
      _BridgeAttempt._(failure: e, worthRefreshing: worthRefreshing);

  final Map<String, dynamic>? value;
  final BridgeException? failure;

  /// 只有“票看起来失效”才为 true（见 [DshBridgeTransport._looksLikeAuthFailure]）。
  final bool worthRefreshing;
}