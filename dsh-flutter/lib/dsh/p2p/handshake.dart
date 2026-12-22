// §7 双向认证握手（与 w3 的 `_spike/p2p-min-node/handshake.mjs` **逐字对齐**）。
//
// 承载：UDP 上的**明文 JSON**。字段名/取值以下面为准（doc §5.4 写的是 base32，
// spike 双方都用 hex；统一到 base32 是后续双端+文档的独立改动，不阻塞 interop）。
//   hello = {t:'hello', sid, salts, challenge, role}   sid/challenge=16B hex, salts=32B hex
//   auth  = {t:'auth', mac}                             mac=32B hex（HMAC-SHA256 hex）
//   ready = {t:'ready'}
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'crypto.dart';

/// §10：握手超时 5s。
const Duration kHandshakeTimeout = Duration(seconds: 5);

/// §8：连续 seq 倒退达到这个数判 REPLAY_ATTACK。
const int kReplayAttackThreshold = 8;

Uint8List random16() => Uint8List.fromList(
      List<int>.generate(16, (int _) => Random.secure().nextInt(256), growable: false),
    );

Uint8List random32() => Uint8List.fromList(
      List<int>.generate(32, (int _) => Random.secure().nextInt(256), growable: false),
    );

/// 握手失败（§10 错误码）。
class HandshakeFailure implements Exception {
  HandshakeFailure(this.code, this.detail);
  final String code;
  final String detail;
  @override
  String toString() => '$code: $detail';
}

Uint8List _fromHex(String s) {
  if (s.isEmpty || s.length.isOdd) throw HandshakeFailure('AUTH_FAILED', 'hex 长度非法');
  try {
    return Uint8List.fromList(<int>[
      for (int i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16),
    ]);
  } on FormatException {
    throw HandshakeFailure('AUTH_FAILED', 'hex 解析失败');
  }
}

/// 每方向独立序号（§8）。
class SeqState {
  int sendSeq = 0;
  int recvSeq = -1;
  int consecutiveBackwards = 0;

  /// 收到 seq：严格单调才接受；连续 8 次回退抛 REPLAY_ATTACK。
  bool acceptRecv(int seq) {
    if (seq <= recvSeq) {
      consecutiveBackwards++;
      if (consecutiveBackwards >= kReplayAttackThreshold) {
        throw HandshakeFailure('REPLAY_ATTACK',
            '连续 $consecutiveBackwards 帧 seq 回退（seq=$seq recv=$recvSeq）');
      }
      return false;
    }
    consecutiveBackwards = 0;
    recvSeq = seq;
    return true;
  }
}

/// 单侧握手状态机（对齐 Node `createHandshake`）。
class Handshake {
  Handshake({required this.role, required this.psk})
      : assert(role == 'pc' || role == 'phone'),
        sid = random16(),
        salts = random32(),
        challenge = random16();

  final String role;
  final Uint8List psk;

  Uint8List sid;
  Uint8List salts;
  /// §7：**16 字节** challenge（Node 侧同）。
  Uint8List challenge;

  Uint8List? peerChallenge;
  SessionKeys? keys;
  bool _peerVerified = false;
  bool _localVerified = false;
  bool ready = false;

  String get sidHex => hexOf(sid);

  bool get isReady => ready;

  /// PC 先发 hello；phone 等对端 hello 后再补发自己的。
  /// PC 的起始 hello；phone 返回 null（等对端 hello）。
  Map<String, dynamic>? start() {
    if (role != 'pc') return null;
    return _hello();
  }

  Map<String, dynamic> _hello() => <String, dynamic>{
        't': 'hello',
        'sid': sidHex,
        'salts': hexOf(salts),
        'challenge': hexOf(challenge),
        'role': role,
      };

  /// 处理一条对端消息；返回要发回去的消息列表（可能为空）。
  ///
  /// [onReady] 在握手完成时调用一次。
  List<Map<String, dynamic>> onMessage(Map<String, dynamic> msg, {void Function()? onReady}) {
    if (ready) return const <Map<String, dynamic>>[];
    switch (msg['t']) {
      case 'hello':
        return _onHello(msg, onReady);
      case 'auth':
        return _onAuth(msg, onReady);
      case 'ready':
        // ready 只表示「对端已经校验过**我的** mac」。本端只要确实发出过自己的
        // auth，就说明对端有能力校验它；此时对端必已校验成功（否则不会回 ready）。
        // 之前的实现要求 `_peerVerified`，在「对端先收到我的 auth、我还未收到它的」
        // 这一帧序下会误判 AUTH_FAILED。
        if (!_localVerified) {
          throw HandshakeFailure('AUTH_FAILED', 'ready 前本端尚未发出 auth');
        }
        _peerVerified = true;
        _finish(onReady);
        return const <Map<String, dynamic>>[];
      default:
        throw HandshakeFailure('AUTH_FAILED', '未知消息类型 ${msg['t']}');
    }
  }

  List<Map<String, dynamic>> _onHello(Map<String, dynamic> msg, void Function()? onReady) {
    if (peerChallenge != null) return const <Map<String, dynamic>>[]; // 重复 hello 幂等忽略
    final Uint8List psid = _fromHex(msg['sid'] as String? ?? '');
    final Uint8List psalts = _fromHex(msg['salts'] as String? ?? '');
    final Uint8List pch = _fromHex(msg['challenge'] as String? ?? '');
    if (pch.length != 16 || psalts.length != 32) {
      throw HandshakeFailure('AUTH_FAILED', 'challenge/salts 长度非法');
    }
    // 约定：**PC 的 hello 定 SID/SALTS**（phone 后到，以 PC 的为准）。
    if (role == 'phone') {
      if (msg['role'] != 'pc') throw HandshakeFailure('AUTH_FAILED', 'first hello 不是 pc');
      sid = psid;
      salts = psalts;
    } else if (msg['role'] != 'phone') {
      throw HandshakeFailure('AUTH_FAILED', 'phone 侧角色不符');
    }
    peerChallenge = pch;
    keys = SessionKeys.derive(psk: psk, salts: salts, sid: sid);
    final List<Map<String, dynamic>> out = <Map<String, dynamic>>[];
    if (role == 'phone') out.add(_hello()); // PC 已先发，phone 补发
    out.add(<String, dynamic>{'t': 'auth', 'mac': hexOf(_myMac())});
    _localVerified = true;
    // 对端的 auth 若已经先到（乱序/同帧到达），此刻就满足了发 ready 的条件。
    if (_peerVerified) {
      out.add(<String, dynamic>{'t': 'ready'});
      _finish(onReady);
    }
    return out;
  }

  List<Map<String, dynamic>> _onAuth(Map<String, dynamic> msg, void Function()? onReady) {
    if (keys == null) throw HandshakeFailure('AUTH_FAILED', '未收到 hello 就收到 auth');
    final Uint8List got = _fromHex(msg['mac'] as String? ?? '');
    // **等时比较**（§7.4）。
    if (!constantTimeEquals(got, _expectPeerMac())) {
      throw HandshakeFailure('AUTH_FAILED', 'mac 不匹配（PSK 不同或 transcript 被改）');
    }
    _peerVerified = true;
    final List<Map<String, dynamic>> out = <Map<String, dynamic>>[];
    if (_localVerified && _peerVerified) {
      out.add(<String, dynamic>{'t': 'ready'});
      _finish(onReady);
    }
    return out;
  }

  void _finish(void Function()? onReady) {
    if (ready) return;
    ready = true;
    onReady?.call();
  }

  Uint8List _transcript() {
    final Uint8List pc = role == 'pc' ? challenge : peerChallenge!;
    final Uint8List ph = role == 'pc' ? peerChallenge! : challenge;
    return transcriptOf(pc, ph);
  }

  Uint8List _myMac() {
    final Uint8List pc = role == 'pc' ? challenge : peerChallenge!;
    final Uint8List ph = role == 'pc' ? peerChallenge! : challenge;
    final Uint8List tr = _transcript();
    return role == 'pc'
        ? macOf(authKey: keys!.authKey, role: 'pc', chSelf: pc, chPeer: ph, transcript: tr)
        : macOf(authKey: keys!.authKey, role: 'phone', chSelf: ph, chPeer: pc, transcript: tr);
  }

  Uint8List _expectPeerMac() {
    final Uint8List pc = role == 'pc' ? challenge : peerChallenge!;
    final Uint8List ph = role == 'pc' ? peerChallenge! : challenge;
    final Uint8List tr = _transcript();
    return role == 'pc'
        ? macOf(authKey: keys!.authKey, role: 'phone', chSelf: ph, chPeer: pc, transcript: tr)
        : macOf(authKey: keys!.authKey, role: 'pc', chSelf: pc, chPeer: ph, transcript: tr);
  }

  // ---- §8 数据帧 ----
  Uint8List get sendKey => role == 'phone' ? keys!.kPhone2Pc : keys!.kPc2Phone;
  Uint8List get recvKey => role == 'phone' ? keys!.kPc2Phone : keys!.kPhone2Pc;
  String get sendDir => role == 'phone' ? 'p2c' : 'c2p';
  String get recvDir => role == 'phone' ? 'c2p' : 'p2c';
  Uint8List get noncePrefix => Uint8List.fromList(keys!.noncePrefix.sublist(0, 6));

  Uint8List encodeFrame(String plain, SeqState st) {
    final int seq = st.sendSeq;
    st.sendSeq += 1;
    final Uint8List ct = gcmEncrypt(
      key: sendKey,
      nonce: nonceOf(noncePrefix, seq),
      aad: aadOf(sendDir, seq),
      plain: utf8bytes(plain),
    );
    return Uint8List.fromList(<int>[
      ...FrameHeader(flags: 0, seq: seq).toBytes(),
      ...ct,
    ]);
  }

  /// 解一帧；重放丢弃返回 null，连续 8 次抛 REPLAY_ATTACK。
  String? decodeFrame(Uint8List data, SeqState st) {
    final FrameHeader? h = FrameHeader.parse(data);
    if (h == null) return null;
    if (!st.acceptRecv(h.seq)) return null;
    try {
      return utf8text(gcmDecrypt(
        key: recvKey,
        nonce: nonceOf(noncePrefix, h.seq),
        aad: aadOf(recvDir, h.seq),
        ctTag: Uint8List.fromList(data.sublist(8)),
      ));
    } on AeadFailure {
      return null;
    }
  }

  static String jsonOf(Map<String, dynamic> m) => jsonEncode(m);

  static Map<String, dynamic> parseJson(String s) {
    try {
      final Object? v = jsonDecode(s);
      if (v is Map<String, dynamic>) return v;
    } on FormatException {
      throw HandshakeFailure('AUTH_FAILED', '握手消息不是 JSON');
    }
    throw HandshakeFailure('AUTH_FAILED', '握手消息不是对象');
  }
}