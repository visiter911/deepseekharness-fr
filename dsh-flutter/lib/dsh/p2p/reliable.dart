/// §8 帧之上的**可靠消息层**：多路消息复用、按 MTU 分片、重组、重传。
///
/// 两层各管一件事：
///   * §8 管加密与防重放：帧 seq 严格递增，丢一帧就整条断，不能直接承载大消息；
///   * 本层管可靠有序：一条逻辑消息切 N 片、每片一条 §8 帧；接收端按 `(msgId, idx)`
///     重组，缺片发 NACK 让对端重传，全到齐才交付。
///
/// 线上编码（**电脑端必须逐字实现**）：
///```
/// §8 帧明文 = 8B 头 + base64(载荷片段)
///   头: ver(1)=1 | kind(1) | msgId(2) | idx(2) | total(2)   —— 全为大端
///   kind = 0 DATA  （载荷 = 消息片段）
///        1 ACK   （确认某片已收到；载荷空）
///        2 NACK  （请重传某片；载荷空）
///```
/// 载荷用 base64：§8 明文在会话层按 UTF-8 文本走（`codeUnits`/`utf8.decode`），
/// 直接塞原始 UTF-8 字节会被拆坏（实测中文变成 `æ`）。base64 全程 ASCII。
///
/// 可靠语义（v1 的取舍，电脑端要对齐）：
///   * **分片级 ack**：收到一片就回 ACK；ACK 丢失由**发送方定时重发未确认分片**兜底；
///   * **无滑动窗口**：一次把所有分片发出去，靠上行重传补齐（简单，适合 ≤ 数 MB）；
///   * **msgId 2 字节**：一连接内同时活跃的消息很少；回绕时靠 `total`/`idx` 与上层去重；
///   * **接收端去重**：同一 `(msgId, idx)` 只存一次，重复 DATA 只回 ACK 不重复交付。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

/// 一条 §8 帧里允许的本层明文上限（含 8B 头；UDP path MTU 约 1200，安全的保守值）。
const int kReliableMtu = 1200;

/// 单条逻辑消息上限（重组后的字节数）。
const int kReliableMaxMessageBytes = 4 * 1024 * 1024;

const int _kHeaderBytes = 8;
const int _kVer = 1;
const int _kKindData = 0;
const int _kKindAck = 1;
const int _kKindNack = 2;

/// 底层「发一条 §8 明文帧」的能力（由会话层提供，测试可注入假实现）。
typedef ReliableFrameSender = void Function(String plain);

/// 最近**已完整交付**的消息记录：重复 DATA 只回 ACK，不再组包/交付。
///
/// 为什么需要它：发送方在收到部分 ACK 之前会一直重发未确认分片（见 maxRetries
/// 的兜底）。若接收端交付后立刻把 `msgId` 从 pending 表里删掉，重传的 DATA 会
/// 重新建 pending 并**二次交付**（实测：2.5MB 上传时 PC 同一外层 id 的 offset=0
/// 收到两次，严格 offset 校验直接回 bad-offset）。
class _Done {
  _Done(this.total, this.at);
  final int total;
  DateTime at;
}

class _Pending {
  _Pending(this.msgId, this.total);
  final int msgId;
  final int total;
  final Map<int, List<int>> parts = <int, List<int>>{};
  DateTime lastActivity = DateTime.now();
  int get have => parts.length;
}

/// 可靠消息通道。
class ReliableChannel {
  ReliableChannel({
    required this.send,
    required this.onMessage,
    this.mtu = kReliableMtu,
    this.ackTimeout = const Duration(seconds: 2),
    this.maxRetries = 4,
    this.doneRetention = const Duration(seconds: 30),
    this.maxDoneIds = 512,
    this.onFailed,
    this.maxIncoming = 64,
    this.incomingTtl = const Duration(seconds: 60),
  });

  final ReliableFrameSender send;
  final void Function(String text) onMessage;
  final int mtu;
  final Duration ackTimeout;
  final int maxRetries;

  /// 已交付消息的「回执记忆」时限：期内同 msgId 的重传 DATA 只回 ACK。
  ///
  /// 至少要比发送方的重传窗口（maxRetries × ackTimeout）长，否则窗口尾巴上的
  /// 重传又会被当成新消息。默认 30s ≈ 4 × 2s 的 3.75 倍。
  final Duration doneRetention;

  /// 记忆表容量上限（防极端情况下无界增长）；超出按时间淘汰最旧的。
  final int maxDoneIds;

  /// 一条消息超过 [maxRetries] 仍未被完全确认时的回调（#16）。
  ///
  /// 参数是 msgId。默认 null = 静默丢弃（旧行为），接线层应接上以便提前报错。
  final void Function(int msgId)? onFailed;

  /// 接收端同时重组的消息条数上限（#17）。超出时丢弃**最旧**的那条（并发攻击
  /// 只要换 msgId 狂发就能把表灌满，必须有上限）。
  final int maxIncoming;

  /// 接收端单条 pending 的存活时限（#17）：超时仍不完整就放弃（不再无限 NACK）。
  final Duration incomingTtl;

  int _nextMsgId = 1;
  final Map<int, _Pending> _incoming = <int, _Pending>{};

  /// 最近已完整交付的 msgId → 记录（有时间限与容量上限，见 doneRetention）。
  final Map<int, _Done> _done = <int, _Done>{};
  final Map<int, List<List<int>>> _outgoing = <int, List<List<int>>>{};
  final Map<int, DateTime> _outgoingAt = <int, DateTime>{};
  final Map<int, int> _retries = <int, int>{};
  final Map<int, Set<int>> _acked = <int, Set<int>>{};
  Timer? _tick;
  bool _closed = false;

  /// 已完整交付的消息数。
  int delivered = 0;

  /// 重传次数。
  int retransmits = 0;

  bool get isClosed => _closed;

  /// 发一条 UTF-8 文本消息；返回 msgId。
  int sendText(String text) => sendMessage(utf8.encode(text).toList());

  /// 发一条逻辑消息（自动分片）。
  int sendMessage(List<int> payload) {
    if (_closed) throw StateError('channel closed');
    if (payload.length > kReliableMaxMessageBytes) {
      throw StateError('消息 ${payload.length}B 超过上限 $kReliableMaxMessageBytes');
    }
    // base64 膨胀 4/3：每片载荷字节 = (mtu - 头) * 3 / 4，向下取整到 3 的倍数
    // （base64 每 3 字节编成 4 个字符，对齐后不产生额外的 padding 余量）。
    final int bodyChars = mtu - _kHeaderBytes;
    final int perPart = (bodyChars ~/ 4) * 3;
    if (perPart <= 0) throw StateError('mtu 过小');
    final int total = payload.isEmpty ? 1 : (payload.length + perPart - 1) ~/ perPart;
    final int msgId = _allocMsgId();
    final List<List<int>> parts = <List<int>>[];
    for (int i = 0; i < total; i++) {
      final int from = i * perPart;
      int to = from + perPart;
      if (to > payload.length) to = payload.length;
      parts.add(from >= payload.length ? <int>[] : payload.sublist(from, to));
    }
    _outgoing[msgId] = parts;
    _acked[msgId] = <int>{};
    _retries[msgId] = 0;
    _outgoingAt[msgId] = DateTime.now();
    _emitAll(msgId, parts);
    _ensureTick();
    return msgId;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'nextMsgId': _nextMsgId,
        'pending': _incoming.length,
        'done': _done.length,
        'unacked': _outgoing.length,
        'delivered': delivered,
        'retransmits': retransmits,
      };

  /// 在 `msgId` 上做一次「原子占用」：已交付记录（含刚过保的记录）里出现它
  /// 就跳过，避免把一个刚完成、可能还有重传在路上的 id 又分给新消息。
  int _allocMsgId() {
    for (int i = 0; i < 65536; i++) {
      final int id = _nextMsgId;
      _nextMsgId = id >= 0xFFFF ? 1 : id + 1;
      if (!_outgoing.containsKey(id) &&
          !_incoming.containsKey(id) &&
          !_done.containsKey(id)) {
        return id;
      }
    }
    throw StateError('msgId 用尽');
  }

  /// 记录一条已交付消息（有容量上限：超出按时间淘汰最旧的）。
  void _rememberDone(int msgId, int total) {
    _done[msgId] = _Done(total, DateTime.now());
    while (_done.length > maxDoneIds) {
      int oldestId = _done.keys.first;
      DateTime oldestAt = _done[oldestId]!.at;
      for (final MapEntry<int, _Done> e in _done.entries) {
        if (e.value.at.isBefore(oldestAt)) {
          oldestAt = e.value.at;
          oldestId = e.key;
        }
      }
      _done.remove(oldestId);
    }
  }

  void _emitAll(int msgId, List<List<int>> parts) {
    for (int i = 0; i < parts.length; i++) {
      send(_encode(_kKindData, msgId, i, parts.length, parts[i]));
    }
  }

  static String _encode(int kind, int msgId, int idx, int total, List<int> payload) {
    final Uint8List head = Uint8List(_kHeaderBytes);
    head[0] = _kVer;
    head[1] = kind;
    head[2] = (msgId >> 8) & 0xFF;
    head[3] = msgId & 0xFF;
    head[4] = (idx >> 8) & 0xFF;
    head[5] = idx & 0xFF;
    head[6] = (total >> 8) & 0xFF;
    head[7] = total & 0xFF;
    final String body = payload.isEmpty ? '' : base64Encode(payload);
    return String.fromCharCodes(head) + body;
  }

  /// 底层每收到一条 §8 明文帧就调这里。
  void onFrame(String plain) {
    if (_closed || plain.isEmpty) return;
    final List<int> head = plain.codeUnits;
    if (head.length < _kHeaderBytes || head[0] != _kVer) return;
    final int kind = head[1];
    final int msgId = (head[2] << 8) | head[3];
    final int idx = (head[4] << 8) | head[5];
    final int total = (head[6] << 8) | head[7];
    final String body = plain.substring(_kHeaderBytes);

    if (kind == _kKindAck || kind == _kKindNack) {
      final List<List<int>>? parts = _outgoing[msgId];
      if (parts == null) return;
      if (kind == _kKindAck) {
        // #15：ACK 的 idx 必须落在 [0, parts.length) —— 否则伪造者只要发
        // parts.length 个**不同**的越界 idx，`_acked.length >= parts.length`
        // 就会成立，未送达的消息被当作全确认丢弃（数据静默丢失）。
        if (idx < parts.length) {
          _acked[msgId]?.add(idx);
        } else {
          return;
        }
        if ((_acked[msgId]?.length ?? 0) >= parts.length) {
          _outgoing.remove(msgId);
          _outgoingAt.remove(msgId);
          _retries.remove(msgId);
          _acked.remove(msgId);
        }
      } else if (idx < parts.length) {
        retransmits++;
        send(_encode(_kKindData, msgId, idx, parts.length, parts[idx]));
      }
      return;
    }
    if (kind != _kKindData || total == 0 || idx >= total) return;

    // #17：接收端重组必须有界。`total` 是帧里的 2 字节字段（最大 65535），
    // 合法值也能谎报 —— 只要 msgId/idx 合法就会建表并吃内存。这里要求
    // 「total 对应的最大字节数」不超过单条消息上限，并限制并发 pending 条数。
    final int maxPartBytes = mtu > _kHeaderBytes ? mtu - _kHeaderBytes : 0;
    if (maxPartBytes <= 0) return;
    // base64 膨胀 4/3：每片载荷 ≤ floor((mtu-8)/4)*3 字节（与发送端口径一致）。
    final int perPart = (maxPartBytes ~/ 4) * 3;
    if (total * perPart > kReliableMaxMessageBytes) return;

    List<int> payload;
    if (body.isEmpty) {
      payload = const <int>[];
    } else {
      try {
        payload = base64Decode(body);
      } on FormatException {
        return;
      }
    }

    // 收到就回 ACK（分片级确认）。重复 DATA 也回 —— 发送方要靠它清掉 ACK。
    send(_encode(_kKindAck, msgId, idx, total, const <int>[]));

    // 这条消息**已经完整交付过**：只回 ACK，不重建 pending、不二次交付。
    // （重传的 DATA 在发送方清掉 ACK 之前还会陆续到，交付后立刻删记录就会重复）
    final _Done? done = _done[msgId];
    if (done != null) {
      done.at = DateTime.now();
      return;
    }

    final _Pending? existing = _incoming[msgId];
    if (existing != null && existing.total != total) {
      // 同一 msgId 上 total 变了 = 伪造或 msgId 回绕冲突：丢弃重建，别让它撑大表。
      _incoming.remove(msgId);
    } else if (existing == null && _incoming.length >= maxIncoming) {
      // 并发 pending 已达上限：淘汰最久没有进展的那条（#17 有界）。
      int oldestId = _incoming.keys.first;
      DateTime oldestAt = _incoming[oldestId]!.lastActivity;
      for (final MapEntry<int, _Pending> e in _incoming.entries) {
        if (e.value.lastActivity.isBefore(oldestAt)) {
          oldestAt = e.value.lastActivity;
          oldestId = e.key;
        }
      }
      _incoming.remove(oldestId);
    }
    final _Pending pending =
        _incoming.putIfAbsent(msgId, () => _Pending(msgId, total));
    pending.lastActivity = DateTime.now();
    // 去重：同一 (msgId, idx) 只存一次（重放/重复不会重复交付）。
    pending.parts.putIfAbsent(idx, () => payload);
    if (pending.have == pending.total) {
      _incoming.remove(msgId);
      // 记下「已完成」：期内同 msgId 的重传只回 ACK（见守护注释与 _Done）。
      _rememberDone(msgId, pending.total);
      _ensureTick();
      final List<int> all = <int>[];
      for (int i = 0; i < pending.total; i++) {
        all.addAll(pending.parts[i] ?? const <int>[]);
      }
      delivered++;
      onMessage(utf8.decode(all, allowMalformed: true));
    }
  }

  void _ensureTick() {
    if (_tick != null || _closed) return;
    _tick = Timer.periodic(const Duration(milliseconds: 200), (Timer t) {
      if (_closed) {
        t.cancel();
        _tick = null;
        return;
      }
      final DateTime now = DateTime.now();
      for (final int msgId in _outgoing.keys.toList()) {
        if (now.difference(_outgoingAt[msgId]!) < ackTimeout) continue;
        final int n = (_retries[msgId] ?? 0) + 1;
        final List<List<int>> parts = _outgoing[msgId]!;
        final Set<int> acked = _acked[msgId] ?? <int>{};
        // #16：**只要**超过重试上限就放弃 —— 早先是「一片都没确认才放弃」，
        // 只要有一片被 ACK 过，余下分片就会以 ackTimeout 间隔**无限重发**
        // （没有总次数/总时长上限，也从不通知上层）。现在整条消息按次数上限
        // 终止，并通过 onFailed 通知上层（RPC 可以立刻报错而不是等超时）。
        if (n > maxRetries) {
          _outgoing.remove(msgId);
          _outgoingAt.remove(msgId);
          _retries.remove(msgId);
          _acked.remove(msgId);
          onFailed?.call(msgId);
          continue;
        }
        _retries[msgId] = n;
        _outgoingAt[msgId] = now;
        for (int i = 0; i < parts.length; i++) {
          if (acked.contains(i)) continue;
          retransmits++;
          send(_encode(_kKindData, msgId, i, parts.length, parts[i]));
        }
      }
      // 接收端兜底：超时仍缺片就发 NACK；超过 TTL 仍未收齐则**放弃**（#17：
      // 否则一条永远缺片的消息会被无限 NACK，且一直占着 pending 表）。
      for (final int msgId in _incoming.keys.toList()) {
        final _Pending p = _incoming[msgId]!;
        if (now.difference(p.lastActivity) >= incomingTtl) {
          _incoming.remove(msgId);
          continue;
        }
        if (now.difference(p.lastActivity) < ackTimeout) continue;
        for (int i = 0; i < p.total; i++) {
          if (!p.parts.containsKey(i)) {
            send(_encode(_kKindNack, p.msgId, i, p.total, const <int>[]));
          }
        }
        p.lastActivity = now;
      }
      // 已完成记录有时间限：过期就丢，并在记录清空后照常停表。
      if (_done.isNotEmpty) {
        _done.removeWhere((int id, _Done d) =>
            now.difference(d.at) >= doneRetention);
      }
      if (_outgoing.isEmpty && _incoming.isEmpty && _done.isEmpty) {
        t.cancel();
        _tick = null;
      }
    });
  }

  void close() {
    _closed = true;
    _tick?.cancel();
    _tick = null;
    _outgoing.clear();
    _incoming.clear();
    _done.clear();
  }

  /// 诊断：当前记住的「已交付」msgId 数（测试断言用）。
  int get doneRecords => _done.length;
}