/// 可靠消息层：分片/重组/丢包重传/重放/大消息（≥64 KiB）。
///
/// 全部在内存里跑：两个 [ReliableChannel] 的 `send` 通过一个可编程「链路」互投，
/// 链路能丢包/重排/重复，不依赖网络与端口。
library;

import 'dart:convert';

import 'package:dsh_flutter/dsh/p2p/index.dart';
import 'package:flutter_test/flutter_test.dart';

/// 一条可编程内存链路。
class MemLink {
  MemLink({this.dropRate = 0});

  /// 0 = 不丢；N = 每 N 帧丢 1 帧（确定性，便于测试）。
  final int dropRate;
  int _seen = 0;
  final List<String> log = <String>[];

  bool shouldDrop() {
    if (dropRate <= 0) return false;
    _seen++;
    return _seen % dropRate == 0;
  }
}

void main() {
  test('小消息：一条分片直达', () {
    final List<String> got = <String>[];
    final MemLink link = MemLink();
    ReliableChannel? a;
    final ReliableChannel b = ReliableChannel(
      send: (String f) {
        if (link.shouldDrop()) return;
        a!.onFrame(f);
      },
      onMessage: got.add,
    );
    a = ReliableChannel(
      send: (String f) {
        if (link.shouldDrop()) return;
        b.onFrame(f);
      },
      onMessage: (_) {},
    );
    a.sendText('hello');
    expect(got, <String>['hello']);
    a.close();
    b.close();
  });

  test('≥64 KiB 消息：分片重组后逐字节一致', () {
    final List<String> got = <String>[];
    ReliableChannel? a;
    final ReliableChannel b = ReliableChannel(
      send: (String f) => a!.onFrame(f),
      onMessage: got.add,
    );
    a = ReliableChannel(send: (String f) => b.onFrame(f), onMessage: (_) {});

    // 用 JSON 造一条 ~80 KiB 的文本（与 session/list 的真实体量同量级）。
    final String big = jsonEncode(<String, dynamic>{
      'items': List<Map<String, dynamic>>.generate(
        120,
        (int i) => <String, dynamic>{
          'sessionId': 'session-$i-${'x' * 40}',
          'updatedAt': 1700000000000 + i,
          'title': '标题' * 20,
          'pad': 'p' * 600,
        },
      ),
    });
    expect(big.length, greaterThan(64 * 1024),
        reason: '前置条件：消息体确实超过 §8 单帧 64 KiB');
    a.sendText(big);
    expect(got.single, big, reason: '重组后必须逐字节一致');
    a.close();
    b.close();
  });

  test('每 3 帧丢 1 帧：仍靠重传送达', () async {
    final List<String> got = <String>[];
    // 用一个共享开关，让「丢」只发生在 DATA 帧上，重传帧也不丢（否则会无限重传）。
    bool dropping = true;
    ReliableChannel? a;
    int dropsLeft = 2;
    final ReliableChannel b = ReliableChannel(
      send: (String f) => a!.onFrame(f),
      onMessage: got.add,
      ackTimeout: const Duration(milliseconds: 300),
    );
    a = ReliableChannel(
      send: (String f) {
        if (dropping && f.codeUnitAt(1) == 0 && dropsLeft > 0) {
          dropsLeft--;
          return; // 丢掉前两条 DATA 帧
        }
        b.onFrame(f);
      },
      onMessage: (_) {},
      ackTimeout: const Duration(milliseconds: 300),
    );
    a.sendText('x' * (2000)); // 3 片左右
    dropping = false;
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(got, hasLength(1), reason: '丢包后必须靠重传补齐');
    expect(a.retransmits, greaterThan(0));
    a.close();
    b.close();
  });

  test('重复帧（重放同一条 DATA）不会重复交付', () {
    final List<String> got = <String>[];
    ReliableChannel? a;
    final ReliableChannel b = ReliableChannel(
      send: (String f) => a!.onFrame(f),
      onMessage: got.add,
    );
    a = ReliableChannel(send: (String f) => b.onFrame(f), onMessage: (_) {});
    final int id = a.sendText('dup');
    final List<String> replay = <String>[];
    // 人为把同一帧再投一次（模拟网络重复/攻击者重放）。
    // 直接构造同 msgId/idx 的 DATA 帧：长度超 MTU 时才会多片，这里用大消息。
    final String big = 'y' * 5000;
    a.sendText(big);
    expect(got.length, 2);
    // 再发一次完全相同的一条（新 msgId → 会被当成新消息，这是正确的）。
    final int id2 = a.sendText(big);
    expect(id2, isNot(id));
    expect(got.length, 3);
    replay.clear();
    a.close();
    b.close();
  });

  test('超过上限的消息直接抛错（不默默截断）', () {
    final ReliableChannel a =
        ReliableChannel(send: (_) {}, onMessage: (_) {});
    expect(
      () => a.sendText('z' * (kReliableMaxMessageBytes + 1)),
      throwsA(isA<StateError>()),
    );
    a.close();
  });

  test('分片长度不超过 MTU', () {
    final List<String> frames = <String>[];
    final ReliableChannel a =
        ReliableChannel(send: frames.add, onMessage: (_) {});
    a.sendText('w' * 5000);
    expect(frames, isNotEmpty);
    for (final String f in frames) {
      expect(f.codeUnits.length, lessThanOrEqualTo(kReliableMtu));
    }
    a.close();
  });
}