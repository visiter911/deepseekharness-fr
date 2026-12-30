// 最小 rendezvous 信令：只做「信箱式转发」，按 eid 投递、读一次即焚。
//
// 字段名按 notes/remote-p2p-v1.md §5；这里**只发/收数据面所需的最小集合**
// （register / candidates / sdp 三项），不做 rev 校验与 TLS（由正式实现补）。
import 'dart:convert';
import 'dart:io';

import 'session.dart' show IceCandidate;

/// 单次信令请求的总超时（连接 + 收发）。
///
/// #78：`HttpClient.connectionTimeout` **只约束建连**，服务端接受连接却不回包时
/// `res.transform(...).join()` 会无限挂起 —— 调用方的 `iceTimeout` 截止时间因此
/// 形同虚设（实测卡在 poll 就再也不看 deadline）。这里给**整次请求**（含读响应体）
/// 加一个总超时，`onTimeout` 里 abort 请求。
const Duration kSignalingRequestTimeout = Duration(seconds: 8);

/// 极简 rendezvous 客户端（HTTP JSON，一读即焚）。
class Signaling {
  Signaling({required this.baseUrl, required this.eid, this.requestTimeout = kSignalingRequestTimeout});

  final String baseUrl;
  final String eid;

  /// 单次请求总超时（含读响应体），见 [kSignalingRequestTimeout]。
  final Duration requestTimeout;

  Future<Map<String, dynamic>> _post(String path, Map<String, dynamic> body) async {
    // #78：`HttpClient` 必须在**所有**路径上关闭（早先异常路径直接泄漏，进程里会
    // 累积 keep-alive 连接与 socket）。用 finally 保证；`force: true` 立刻回收。
    final HttpClient c = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    HttpClientRequest? req;
    try {
      req = await c.postUrl(Uri.parse('$baseUrl$path')).timeout(requestTimeout);
      req.headers.set('content-type', 'application/json');
      req.add(utf8.encode(jsonEncode(body)));
      final HttpClientResponse res = await req.close().timeout(requestTimeout);
      final String text = await res.transform(utf8.decoder).join().timeout(requestTimeout);
      final Object? decoded = jsonDecode(text);
      if (decoded is! Map) {
        throw const FormatException('signaling: response is not an object');
      }
      return Map<String, dynamic>.from(decoded);
    } finally {
      try {
        req?.abort();
      } catch (_) {
        // 已完成的请求 abort 会抛，忽略。
      }
      c.close(force: true);
    }
  }

  /// 长期注册（信箱租约）。
  Future<void> register({required String role}) => _post('/signal/register', <String, dynamic>{
    't': 'register',
    'eid': eid,
    'role': role,
    'ttl': 120,
  });

  /// 发候选给对方。
  Future<void> sendCandidates(String to, String sid, List<IceCandidate> cands) =>
      _post('/signal/send', <String, dynamic>{
        't': 'candidates',
        'from': eid,
        'to': to,
        'sid': sid,
        'ice': cands.map((IceCandidate x) => x.toJson()).toList(),
      });

  /// 收自己的信箱（一读即焚）。
  Future<List<Map<String, dynamic>>> poll() async {
    final r = await _post('/signal/poll', <String, dynamic>{'eid': eid});
    final items = r['items'];
    if (items is! List) return const <Map<String, dynamic>>[];
    return items.whereType<Map>().map((Map e) => e.cast<String, dynamic>()).toList();
  }
}