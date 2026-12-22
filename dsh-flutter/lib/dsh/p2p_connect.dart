/// P2P 连接流程：配置 → 同 socket STUN → 候选注册/取对端 → 打洞 → §7 握手 →
/// [P2pBridgeTransport]。给 ChatPage / DshClient 用。
///
/// 失败语义：所有失败都抛 [P2pConnectException]（带稳定 `code`），UI 直接展示
/// `code: message`，不做隐式重试（v1 的 NAT 边界见 notes/remote-p2p-v1.md §3）。
library;

import 'dart:async';
import 'dart:typed_data';

import 'p2p/index.dart';
import 'p2p_bridge_transport.dart';

/// P2P 连接配置（字段全为字符串，便于直接落在设置层 `bridge` 命名空间）。
class P2pConfig {
  const P2pConfig({
    required this.rendezvousUrl,
    required this.stunHost,
    this.stunPort = 3478,
    required this.localPeerId,
    required this.peerId,
    required this.pskHex,
    this.iceTimeout = const Duration(seconds: 20),
    this.handshakeTimeout = const Duration(seconds: 8),
  });

  /// rendezvous（broker）基址，如 `http://203.0.113.10:7443`。
  final String rendezvousUrl;

  /// STUN 服务器；空串表示不取 srflx（同网段可用）。
  final String stunHost;
  final int stunPort;

  /// 本机在 rendezvous 上的登记 id。
  final String localPeerId;

  /// 对端（电脑）id。
  final String peerId;

  /// 32 字节 PSK 的 hex（64 个字符）。
  final String pskHex;

  final Duration iceTimeout;
  final Duration handshakeTimeout;

  /// 校验必填项；返回 null 表示可连接，否则返回错误码。
  String? validate() {
    if (rendezvousUrl.trim().isEmpty) return 'RENDEZVOUS_MISSING';
    if (localPeerId.trim().isEmpty) return 'LOCAL_PEER_ID_MISSING';
    if (peerId.trim().isEmpty) return 'PEER_ID_MISSING';
    final String psk = pskHex.trim();
    if (psk.isEmpty) return 'PSK_MISSING';
    if (psk.length != 64) return 'PSK_BAD_LENGTH';
    for (int i = 0; i < 64; i++) {
      final int c = psk.codeUnitAt(i);
      final bool hex = (c >= 0x30 && c <= 0x39) ||
          (c >= 0x61 && c <= 0x66) ||
          (c >= 0x41 && c <= 0x46);
      if (!hex) return 'PSK_NOT_HEX';
    }
    return null;
  }

  @override
  String toString() => 'P2pConfig(rv=$rendezvousUrl, stun=$stunHost:$stunPort, '
      'local=$localPeerId, peer=$peerId, psk=<${pskHex.length} chars>)';
}

/// P2P 连接失败（带稳定错误码）。
class P2pConnectException implements Exception {
  P2pConnectException(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() => '$code: $message';
}

/// 已建立的 P2P 连接：transport + 底层会话（关闭时要一起收）。
class P2pConnection {
  P2pConnection({required this.transport, required this.session, this.srflx});

  final P2pBridgeTransport transport;
  final P2PSession session;
  final String? srflx;

  /// 关闭：先关 transport（会结束 loopback WS），再关 UDP 会话。
  Future<void> close() async {
    transport.close();
    await session.dispose();
  }
}

/// 连接器：把「配置 → 可用 transport」这段流程集中在一处，便于测试替换会话层。
class P2pConnector {
  P2pConnector({this.openSession, this.clock});

  /// 注入点：默认 [P2PSession.open]；测试里换成假实现即可不碰公网。
  final Future<P2PSession> Function()? openSession;

  /// 注入点：时间源（测试用固定时钟）。
  final DateTime Function()? clock;

  /// 连接；成功后返回 [P2pConnection]，失败抛 [P2pConnectException]。
  Future<P2pConnection> connect(P2pConfig config) async {
    final String? invalid = config.validate();
    if (invalid != null) {
      throw P2pConnectException(invalid, _invalidMessage(invalid));
    }

    final P2PSession session =
        await (openSession ?? P2PSession.open)();
    String? srflx;
    try {
      // 1) 同一 socket 上取 srflx（失败不致命：同网段用 host 候选即可）。
      if (config.stunHost.trim().isNotEmpty) {
        try {
          final StunResult r = await session.stun(
            config.stunHost.trim(),
            port: config.stunPort,
            timeout: const Duration(seconds: 3),
          );
          srflx = r.toString();
        } catch (_) {
          srflx = null; // STUN 不可达 → 只用 host 候选（NAT 该报错时报在打洞阶段）
        }
      }

      // 2) 候选：host（多网卡）+ srflx。
      final List<IceCandidate> mine = <IceCandidate>[
        IceCandidate(type: 'host', addr: '127.0.0.1', port: session.port),
        IceCandidate(type: 'host', addr: '10.0.2.2', port: session.port),
      ];
      if (srflx != null) {
        final int c = srflx.lastIndexOf(':');
        mine.add(IceCandidate(
          type: 'srflx',
          addr: srflx.substring(0, c),
          port: int.parse(srflx.substring(c + 1)),
        ));
      }

      // 3) 注册 + 取对端候选 → 双向打洞。
      final Signaling sig = Signaling(
        baseUrl: config.rendezvousUrl.trim(),
        eid: config.localPeerId.trim(),
      );
      await sig.register(role: 'phone');
      await sig.sendCandidates(config.peerId.trim(), '', mine);

      final DateTime deadline = DateTime.now().add(config.iceTimeout);
      final List<IceCandidate> theirs = <IceCandidate>[];
      while (theirs.isEmpty && DateTime.now().isBefore(deadline)) {
        for (final Map<String, dynamic> m in await sig.poll()) {
          if (m['t'] != 'candidates') continue;
          final Object? ice = m['ice'];
          if (ice is! List) continue;
          for (final Object? e in ice) {
            if (e is Map) {
              final IceCandidate? c =
                  IceCandidate.fromJson(e.cast<String, dynamic>());
              if (c != null) theirs.add(c);
            }
          }
        }
        if (theirs.isEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
      if (theirs.isEmpty) {
        throw P2pConnectException('ICE_TIMEOUT', '${config.iceTimeout.inSeconds}s 内没拿到对端候选');
      }

      session.roleName = 'phone';
      session.psk = _pskBytes(config.pskHex.trim());
      session.startKnocking(theirs);
      final P2PResult res = await session.finish(
        srflx: srflx,
        knockTimeout: config.iceTimeout,
      );

      // 4) §7 握手 → ready。
      await session.startHandshake(timeout: config.handshakeTimeout);
      session.reliable = ReliableChannel(
        send: session.send,
        onMessage: (_) {}, // 由 transport 接管：见下面 transport.onMessage 的桥接
      );

      final P2pBridgeTransport transport =
          P2pBridgeTransport(SessionAdapter(session));
      // 可靠层收到的消息交给 transport（RPC 应答 / mux 帧）。
      session.reliable = ReliableChannel(
        send: session.send,
        onMessage: transport.onMessage,
      );
      return P2pConnection(
        transport: transport,
        session: session,
        srflx: res.srflx ?? srflx,
      );
    } catch (e) {
      await session.dispose();
      if (e is P2pConnectException) rethrow;
      if (e is HandshakeFailure) {
        throw P2pConnectException(e.code, e.detail);
      }
      throw P2pConnectException('P2P_FAILED', e.toString());
    }
  }

  /// 校骊错误砈的用戸可鲁文案（UI 直接显示）。
  static String messageFor(String code) => _invalidMessage(code);

  static String _invalidMessage(String code) {
    switch (code) {
      case 'RENDEZVOUS_MISSING':
        return '请填写 rendezvous 地址（如 http://203.0.113.10:7443）';
      case 'LOCAL_PEER_ID_MISSING':
        return '请填写本机 peer id';
      case 'PEER_ID_MISSING':
        return '请填写电脑的 peer id';
      case 'PSK_MISSING':
        return '请填写预共享密钥（32 字节 hex）';
      case 'PSK_BAD_LENGTH':
        return '预共享密钥必须是 64 个十六进制字符（32 字节）';
      case 'PSK_NOT_HEX':
        return '预共享密钥含有非十六进制字符';
      default:
        return code;
    }
  }

  static Uint8List _pskBytes(String hex) => Uint8List.fromList(<int>[
        for (int i = 0; i < hex.length; i += 2)
          int.parse(hex.substring(i, i + 2), radix: 16),
      ]);
}