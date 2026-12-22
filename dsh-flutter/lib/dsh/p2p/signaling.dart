// 最小 rendezvous 信令：只做「信箱式转发」，按 eid 投递、读一次即焚。
//
// 字段名按 notes/remote-p2p-v1.md §5；这里**只发/收数据面所需的最小集合**
// （register / candidates / sdp 三项），不做 rev 校验与 TLS（由正式实现补）。
import 'dart:convert';
import 'dart:io';

import 'session.dart' show IceCandidate;

/// 极简 rendezvous 客户端（HTTP JSON，一读即焚）。
class Signaling {
  Signaling({required this.baseUrl, required this.eid});

  final String baseUrl;
  final String eid;

  Future<Map<String, dynamic>> _post(String path, Map<String, dynamic> body) async {
    final HttpClient c = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    final req = await c.postUrl(Uri.parse('$baseUrl$path'));
    req.headers.set('content-type', 'application/json');
    req.add(utf8.encode(jsonEncode(body)));
    final res = await req.close();
    final text = await res.transform(utf8.decoder).join();
    c.close();
    return jsonDecode(text) as Map<String, dynamic>;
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