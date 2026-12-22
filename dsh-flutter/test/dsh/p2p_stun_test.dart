/// STUN 与打洞**共用同一个 socket**：srflx 端口必须等于本地端口。
///
/// 用 loopback 起一个最小 STUN responder（回 XOR-MAPPED-ADDRESS = 请求来源），
/// 不依赖公网、不监听固定端口（端口由系统分配）。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_flutter/dsh/p2p/index.dart';
import 'package:flutter_test/flutter_test.dart';

const List<int> _magic = <int>[0x21, 0x12, 0xa4, 0x42];

/// 最小 STUN responder：Binding Request → Binding Success + XOR-MAPPED-ADDRESS。
Future<RawDatagramSocket> startLoopbackStun() async {
  final RawDatagramSocket sock =
      await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  sock.listen((RawSocketEvent e) {
    if (e != RawSocketEvent.read) return;
    final Datagram? d = sock.receive();
    if (d == null || d.data.length < 20) return;
    if (d.data[0] != 0x00 || d.data[1] != 0x01) return;
    final Uint8List resp = Uint8List(32);
    resp[0] = 0x01;
    resp[1] = 0x01;
    resp[2] = 0x00;
    resp[3] = 12;
    resp[4] = _magic[0];
    resp[5] = _magic[1];
    resp[6] = _magic[2];
    resp[7] = _magic[3];
    for (int i = 0; i < 12; i++) {
      resp[8 + i] = d.data[8 + i];
    }
    resp[20] = 0x00;
    resp[21] = 0x20;
    resp[22] = 0x00;
    resp[23] = 0x08;
    resp[24] = 0x00;
    resp[25] = 0x01;
    final int xorPort = d.port ^ 0x2112;
    resp[26] = (xorPort >> 8) & 0xFF;
    resp[27] = xorPort & 0xFF;
    final List<int> ip = d.address.address.split('.').map(int.parse).toList();
    for (int i = 0; i < 4; i++) {
      resp[28 + i] = ip[i] ^ _magic[i];
    }
    sock.send(resp, d.address, d.port);
  });
  return sock;
}

void main() {
  test('同一 socket 上 STUN：srflx 端口 == 本地端口', () async {
    final RawDatagramSocket stun = await startLoopbackStun();
    addTearDown(stun.close);
    final P2PSession s = await P2PSession.open();
    addTearDown(s.dispose);

    final StunResult r = await s.stun('127.0.0.1',
        port: stun.port, timeout: const Duration(seconds: 3));
    expect(r.mappedAddress, '127.0.0.1');
    expect(r.mappedPort, s.port,
        reason: 'STUN 必须复用同一个 socket，映射端口才会等于打洞端口');
  });

  test('STUN 不可达时超时（不挂死）', () async {
    final P2PSession s = await P2PSession.open();
    addTearDown(s.dispose);
    expect(
      () => s.stun('127.0.0.1',
          port: 1, timeout: const Duration(milliseconds: 300)),
      throwsA(isA<TimeoutException>()),
    );
  });

  test('XOR-MAPPED-ADDRESS 解析：端口 XOR 0x2112、IP XOR magic', () {
    final Uint8List resp = Uint8List(32);
    resp[0] = 0x01;
    resp[1] = 0x01;
    resp[2] = 0x00;
    resp[3] = 12;
    resp[4] = _magic[0];
    resp[5] = _magic[1];
    resp[6] = _magic[2];
    resp[7] = _magic[3];
    resp[20] = 0x00;
    resp[21] = 0x20;
    resp[22] = 0x00;
    resp[23] = 0x08;
    resp[24] = 0x00;
    resp[25] = 0x01;
    final int p = 50000 ^ 0x2112;
    resp[26] = (p >> 8) & 0xFF;
    resp[27] = p & 0xFF;
    // 用文档保留网段（RFC 5737）示例地址，避免把真实内网 IP 写进测试。
    const List<int> ip = <int>[198, 51, 100, 23];
    for (int i = 0; i < 4; i++) {
      resp[28 + i] = ip[i] ^ _magic[i];
    }
    final StunResult? r = parseMapped(resp);
    expect(r, isNotNull);
    expect(r!.mappedAddress, '198.51.100.23');
    expect(r.mappedPort, 50000);
  });
}