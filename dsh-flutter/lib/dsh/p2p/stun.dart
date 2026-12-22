// 最小 STUN（RFC 5389）Binding：**在调用方自己的 socket 上**收发。
//
// 为什么必须共用 socket：srflx 是「这个 socket 的本地端口在 NAT 上映射成谁」。
// 换一个 socket 拿到的映射对打洞毫无用处（NAT 按五元组保存映射）。
// 所以这里只提供「编码请求 / 解析响应」，收发包交给 P2PSession 的分发器。
import 'dart:math';
import 'dart:typed_data';

/// 12 字节事务 id，用来把响应和自己的请求对上。
class StunTx {
  StunTx() : id = List<int>.generate(12, (_) => Random.secure().nextInt(256));
  final List<int> id;
  Uint8List request() {
    final Uint8List b = Uint8List(20);
    b[0] = 0x00;
    b[1] = 0x01; // Binding Request，长度 0
    // magic cookie 0x2112A442（网络字节序）
    b[4] = 0x21;
    b[5] = 0x12;
    b[6] = 0xa4;
    b[7] = 0x42;
    for (int i = 0; i < 12; i++) {
      b[8 + i] = id[i];
    }
    return b;
  }

  /// 是否是这个事务的响应（type=Binding Success 且 magic 与 txid 都对得上）。
  bool matches(List<int> d) {
    if (d.length < 20 || d[0] != 0x01 || d[1] != 0x01) return false;
    if (!(d[4] == 0x21 && d[5] == 0x12 && d[6] == 0xa4 && d[7] == 0x42)) return false;
    for (int i = 0; i < 12; i++) {
      if (d[8 + i] != id[i]) return false;
    }
    return true;
  }
}

/// 解析结果；[mapped] 为 `ip:port`。
class StunResult {
  StunResult({required this.mappedAddress, required this.mappedPort});
  final String mappedAddress;
  final int mappedPort;
  @override
  String toString() => '$mappedAddress:$mappedPort';
}

/// 从 Binding Success 响应里取 XOR-MAPPED-ADDRESS（退回 MAPPED-ADDRESS）。
StunResult? parseMapped(List<int> data) {
  final int attrLen = (data[2] << 8) | data[3];
  final int end = min(20 + attrLen, data.length);
  int pos = 20;
  while (pos + 4 <= end) {
    final int type = (data[pos] << 8) | data[pos + 1];
    final int len = (data[pos + 2] << 8) | data[pos + 3];
    final int v = pos + 4;
    if (v + len > end) break;
    if (type == 0x0020 || type == 0x0001) {
      if (len < 8 || data[v + 1] != 0x01) return null; // 只支持 IPv4
      final int rawPort = (data[v + 2] << 8) | data[v + 3];
      final List<int> ip = data.sublist(v + 4, v + 8);
      if (type == 0x0020) {
        // XOR-MAPPED-ADDRESS（RFC 5389 §15.2）：**端口与 IP 都要异或 magic cookie**
        // （IP 用 cookie 的 4 个字节、端口用其高 16 位 0x2112）。只做端口异或会把
        // 公网地址解成完全不相干的 IP（实测把公网地址解成完全不相干的 IP）。
        const List<int> magic = <int>[0x21, 0x12, 0xa4, 0x42];
        final List<int> decoded = <int>[
          for (int i = 0; i < 4; i++) ip[i] ^ magic[i],
        ];
        return StunResult(
          mappedAddress: decoded.join('.'),
          mappedPort: rawPort ^ 0x2112,
        );
      }
      return StunResult(mappedAddress: ip.join('.'), mappedPort: rawPort);
    }
    pos = v + len + ((4 - (len % 4)) % 4); // 属性按 4 字节对齐
  }
  return null;
}
