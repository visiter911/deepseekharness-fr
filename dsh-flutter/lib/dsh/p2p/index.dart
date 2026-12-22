/// 手机 ↔ 电脑的 P2P 直连（自研 UDP 打洞 + §6/§7/§8 加密）。
///
/// 结构与职责（全部只依赖 dart:io + crypto + pointycastle）：
///   * [SessionKeys] / [hkdfSha256] / [gcmEncrypt] — §6 派生与 §8 AEAD；
///   * [Handshake] — §7 双向认证（hello / auth / ready）与 §8 帧编解码；
///   * [P2PSession] — 单 socket：STUN / 打洞 / 握手 / 帧收发；
///   * [Signaling] — rendezvous 信箱（只做发现与候选交换）。
///
/// 本库**不含** UICLI/CLI 入口；上层（远控 UI）负责决定何时连接。
library;

export 'crypto.dart';
export 'handshake.dart';
export 'reliable.dart';
export 'session.dart';
export 'signaling.dart';
export 'stun.dart' show StunResult, StunTx, parseMapped;