/// P2P 传文件的 UI 侧抽象。
///
/// 传输实现由 `P2pFileTransfer(conn.transport)` 提供（w10 在写），本文件只定义
/// UI 需要的两个动作与进度回调的形状，让设置页可以在实现落地前先接好界面、
/// 并在测试里用假实现驱动「进度 / 成功 / 失败」三态。
///
/// 契约：
///   * `sendFile({path, name, onProgress})` —— 把本机文件发给电脑；
///   * `receiveFile({remotePath, onProgress})` —— 从电脑取回文件，落盘走
///     `MethodChannel('dsh/files')` 的 `saveFile({name, sourcePath})`，
///     返回值是落盘后的**显示路径**；
///   * `onProgress(发送/接收的字节数, 总字节数?)` —— 总数为 0 或未知时只显示已传量。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart'
    show MethodChannel, MissingPluginException, PlatformException;
import 'package:material_ui/material_ui.dart' show immutable;

import 'bridge_transport.dart';
import 'p2p_bridge_transport.dart';
import 'paths.dart';

/// 一次传输的进度。
@immutable
class P2pTransferProgress {
  const P2pTransferProgress({required this.bytes, this.total = 0});

  final int bytes;

  /// 总字节数；0 表示未知（对端没报）。
  final int total;

  /// 0..1 的完成度；总数未知时为 null（UI 画不确定进度条）。
  double? get fraction =>
      total > 0 ? (bytes / total).clamp(0.0, 1.0) : null;

  String get label => total > 0
      ? '${(fraction! * 100).round()}%（${_size(bytes)} / ${_size(total)}）'
      : _size(bytes);

  static String _size(int bytes) {
    if (bytes < 1024) return '$bytes B';
    final double kb = bytes / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(kb < 10 ? 1 : 0)} KB';
    final double mb = kb / 1024;
    if (mb < 1024) return '${mb.toStringAsFixed(mb < 10 ? 1 : 0)} MB';
    final double gb = mb / 1024;
    return '${gb.toStringAsFixed(1)} GB';
  }
}

/// 进度回调。
typedef P2pProgressCallback = void Function(P2pTransferProgress progress);

/// UI 侧需要的传输能力（生产实现是 `P2pFileTransfer`）。
abstract interface class P2pFileTransporter {
  /// 把本机 [path] 处的文件发给电脑，[name] 是对端看到的文件名。
  Future<void> sendFile({
    required String path,
    required String name,
    required P2pProgressCallback onProgress,
  });

  /// 从电脑取回 [remotePath] 指向的文件，返回落盘后的显示路径。
  Future<String> receiveFile({
    required String remotePath,
    required P2pProgressCallback onProgress,
  });

  /// 取消正在进行的传输（L5）。
  ///
  /// 返回 true 表示**确实有**在途传输被打断；false 表示没有可取消的东西
  /// （UI 可以据此把按钮恢复成普通发送/接收）。
  ///
  /// 默认实现返回 false（老实现/假实现不用动）；[P2pFileTransfer] 会真的取消。
  Future<bool> cancel() async => false;
}

/// 传输被用户取消（`sendFile`/`receiveFile` 抛出它，`code` 为 `cancelled`）。
class P2pFileCancelled extends P2pFileException {
  P2pFileCancelled([super.message = '传输已取消']) : super(code: 'cancelled');
}

/// 默认落盘名：从远端路径取最后一段；空则回退 `dsh-file`。
String p2pReceiveName(String remotePath) {
  final String trimmed = remotePath.trim();
  final int slash = trimmed.lastIndexOf(RegExp(r'[/\\]'));
  final String leaf =
      slash >= 0 ? trimmed.substring(slash + 1) : trimmed;
  return leaf.isEmpty ? 'dsh-file' : leaf;
}

/// 发送前的本地校验：路径非空且文件存在（不存在不该等传输层报错）。
String? p2pSendPathError(String path) {
  if (path.trim().isEmpty) return '文件路径为空';
  if (!File(path).existsSync()) return '文件不存在：$path';
  return null;
}

/// 接收前的远端路径校验。
String? p2pReceivePathError(String remotePath) {
  return remotePath.trim().isEmpty ? '请填电脑上的文件绝对路径' : null;
}

// ====================================================================
// 传输实现（w10）：把上面的 UI 契约落到 P2P 协议上。
//
// 分层：
//   * [P2pFileRpc] —— 可注入的「发一帧、等回包」接口；生产实现是
//     [P2pTransportFileRpc]（包一层 [P2pBridgeTransport.fileRequest]），
//     测试里换成假 RPC 就能把 PC 侧行为完整模拟出来。
//   * [P2pFileTransfer] —— 上传/下载的分块状态机（实现 [P2pFileTransporter]）。
//
// 协议（外层 id 是 int、由 transport 分配；内层 transferId 是 string、由本文件生成）：
//   putStart {transferId,name,size}        -> {}
//   putChunk {transferId,offset,data}      -> {}        data 是 base64
//   putEnd   {transferId,size}              -> {path?}   size 必填（PC 侧校验）
//   getStart {transferId,path}             -> {size,name?}
//   getChunk {transferId,offset,maxBytes}  -> {data,eof}   eof=true 即末块；
//                                            不足一块也是末块
//   getEnd   {transferId}                  -> {}
//   cancel   {transferId}                  -> {}        尽力而为

/// 单块**默认**大小（64 KiB）。
///
/// 为什么不是 1 MiB：可靠层（`p2p/reliable.dart`）**没有滑动窗口**，一条消息
/// 会把所有分片在同一轮里同步发出去。1 MiB 块 → base64 约 1.4 MB → 约 1500 个
/// UDP 分片，真机上主 isolate 被这一轮同步发送卡 10–15 s（伴随系统 ANR），
/// 单帧 60s 超时随之被拖崩。64 KiB 块 → 约 87 块 / 约 90 个分片，单轮开销可控。
const int kP2pFileChunkSize = 64 * 1024;

/// 协议单块**上限**（1 MiB）：PC 侧 FILE_MAX_CHUNK_BYTES 就是它，
/// `getChunk` 的 `maxBytes` 不允许超过此值；调用方可以传更小的 chunkSize，
/// 传更大的一律按此值夹住（不把超限请求发给对端）。
const int kP2pFileMaxChunkBytes = 1024 * 1024;

/// 单个文件的字节上限（256 MiB）。两端同值，避免一端允许一端拒绝、传到一半才失败。
const int kP2pFileMaxBytes = 256 * 1024 * 1024;

/// 实际生效的分块大小：<=0 取 [kP2pFileChunkSize]，超过 [kP2pFileMaxChunkBytes]
/// 一律夹到上限（对端不接受超过 1 MiB 的块，本地拼出来也没意义）。
int p2pEffectiveChunkSize(int chunkSize) {
  if (chunkSize <= 0) return kP2pFileChunkSize;
  return chunkSize > kP2pFileMaxChunkBytes ? kP2pFileMaxChunkBytes : chunkSize;
}

/// 单条文件帧的默认超时（比普通 RPC 宽：一块要在对端落盘、经可靠层重传才算完）。
const Duration kP2pFileRpcTimeout = Duration(seconds: 60);

/// 收尾 `cancel` 的超时（L5）。
///
/// `cancel` 是**尽力而为**的收尾动作：对端已经失联时它注定收不到回包，用 60s 的
/// 默认超时等于把「已经失败的传输」再多挂一分钟。3s 足够让在线对端收下取消，
/// 又不至于让 UI 干等。
const Duration kP2pFileCancelTimeout = Duration(seconds: 3);

/// 传输失败。`code` 与 PC 侧错误码对齐（`too-large`/`not-found`/...），
/// 超时、取消、本地 IO 也各有码，UI 可据此换文案。
class P2pFileException implements Exception {
  P2pFileException(this.message, {this.code});

  final String message;
  final String? code;

  @override
  String toString() => code == null
      ? 'P2pFileException: $message'
      : 'P2pFileException($code): $message';
}

/// 一次「发一帧、等回包」的接口（可注入，便于单测）。
///
/// 取消能力是**可选**的：实现类若 `implements` [P2pFileRpcCancellable]，传输对象
/// 会在取消/收尾时按 `transferId` 摘掉在途项；不实现则退化为「只让等待方失败，
/// 等待项由各自的超时兜底」。这样既有的假 RPC / 第三方实现不用被迫改动。
abstract interface class P2pFileRpc {
  /// @param op 协议操作名（putStart/putChunk/putEnd/getStart/getChunk/getEnd/cancel）。
  /// @param args 业务参数（不含 `t`/`id`/`op`，由实现补）。
  /// @return 对端回包里的 `value`（可为空对象）。
  Future<Map<String, dynamic>> call(
    String op,
    Map<String, dynamic> args, {
    Duration timeout = kP2pFileRpcTimeout,
  });
}

/// 可选能力：RPC 实现能按 `transferId` 摘掉自己的在途等待项（L5 复审返工）。
///
/// 为什么不放进 [P2pFileRpc] 接口：那样所有既有实现（`implements P2pFileRpc`）
/// 都必须加一个成员，而取消对它们是可选的 —— 不实现时本层退回「让等待方失败，
/// 等待项由各自超时兜底」。这里是**结构化的可选能力**，由实现类自己 `implements`。
abstract interface class P2pFileRpcCancellable {
  /// 结束某个业务传输在本层的在途等待；返回被取消的帧数。
  int cancelPending(String transferId);
}

/// 支持就调，不支持就当没这回事。
///
/// 这里用 `dynamic` 而不是 `is` + 直接调用：`is` 的类型提升会把变量擦成两个接口的
/// 交集（`P2pFileRpc & P2pFileRpcCancellable`），而 `P2pFileRpc` 上没有该方法，
/// 分析器会报 `undefined_method`。动态调用前已用 `is` 做过运行时守卫。
int _cancelPendingOn(P2pFileRpc rpc, String transferId) {
  if (rpc is! P2pFileRpcCancellable) return 0;
  try {
    return (rpc as dynamic).cancelPending(transferId) as int;
  } catch (_) {
    // 实现的取消是尽力而为：它自己出错不该把收尾路径带崩。
    return 0;
  }
}
/// 生产实现：把 [P2pBridgeTransport.fileRequest] 包成 [P2pFileRpc]，
/// 并把 [BridgeException] 翻成 [P2pFileException]（UI 只需认一种异常）。
class P2pTransportFileRpc
    implements P2pFileRpc, P2pFileRpcCancellable {
  P2pTransportFileRpc(this.transport);

  final P2pBridgeTransport transport;

  @override
  Future<Map<String, dynamic>> call(
    String op,
    Map<String, dynamic> args, {
    Duration timeout = kP2pFileRpcTimeout,
  }) async {
    try {
      return await transport.fileRequest(op, args, timeout: timeout);
    } on BridgeException catch (e) {
      throw P2pFileException(e.message, code: e.code);
    }
  }

  /// 交给 transport：按 `transferId` 摘掉所有在途文件帧并立刻失败。
  @override
  int cancelPending(String transferId) =>
      transport.cancelFileTransfer(transferId);
}

/// 上传结果。
class P2pFileSendResult {
  const P2pFileSendResult({
    required this.transferId,
    required this.name,
    required this.size,
    this.remotePath,
  });

  final String transferId;
  final String name;
  final int size;

  /// PC 侧最终落盘路径（对端愿意回就带上，便于用户核对）。
  final String? remotePath;
}

/// 下载结果。
class P2pFileReceiveResult {
  const P2pFileReceiveResult({
    required this.transferId,
    required this.name,
    required this.size,
    this.savedPath,
  });

  final String transferId;
  final String name;
  final int size;

  /// 保存回调返回的展示路径（如 `Download/xxx`）；未保存时为 null。
  final String? savedPath;
}

/// 保存回调：把临时文件搬到用户可见位置，返回展示路径。
///
/// 默认走原生 `MethodChannel('dsh/files')` 的 `saveFile({name, sourcePath})`。
typedef P2pFileSave = Future<String?> Function(String name, String sourcePath);

/// 默认保存实现：`dsh/files.saveFile`。
Future<String?> defaultP2pFileSave(String name, String sourcePath) async {
  const MethodChannel channel = MethodChannel('dsh/files');
  try {
    final String? shown =
        await channel.invokeMethod<String>('saveFile', <String, dynamic>{
      'name': name,
      'sourcePath': sourcePath,
    });
    return shown;
  } on PlatformException catch (e) {
    throw P2pFileException(e.message ?? '保存文件失败', code: e.code);
  } on MissingPluginException {
    throw P2pFileException('当前平台不支持保存到系统目录', code: 'save-unavailable');
  }
}

/// 手机端文件传输：把 [P2pFileRpc] 的帧序列编成「上传/下载一次文件」。
///
/// 用法（UI 侧）：`P2pFileTransfer(conn.transport).sendFile(...)` / `.receiveFile(...)`。
/// 两种构造：默认按 transport 建 RPC；[P2pFileTransfer.withRpc] 供单测注入假 RPC。
class P2pFileTransfer implements P2pFileTransporter {
  P2pFileTransfer(
    P2pBridgeTransport transport, {
    P2pFileSave? save,
    Future<String> Function()? receiveDir,
  })  : _rpc = P2pTransportFileRpc(transport),
        _save = save ?? defaultP2pFileSave,
        _receiveDir = receiveDir ?? _defaultReceiveDir;

  P2pFileTransfer.withRpc(
    this._rpc, {
    P2pFileSave? save,
    Future<String> Function()? receiveDir,
  })  : _save = save ?? defaultP2pFileSave,
        _receiveDir = receiveDir ?? _defaultReceiveDir;

  final P2pFileRpc _rpc;
  final P2pFileSave _save;
  final Future<String> Function() _receiveDir;

  // ---- 取消句柄（L5）----

  /// 在途传输的 transferId（同一时刻只允许一个：UI 也是单飞行模式）。
  String? _activeTransferId;

  /// 在途传输的「取消闸门」：取消时先 completeError，让正在 await 的那一步
  /// **立刻**抛 [P2pFileCancelled]，不必等这一块自己的 60s 超时。
  Completer<P2pFileCancelled>? _cancelGate;

  /// 是否真的有在途传输（诊断/UI 用）。
  bool get hasActiveTransfer => _activeTransferId != null;

  /// 取消当前传输（[P2pFileTransporter.cancel] 的实现）。
  ///
  /// 做三件事，缺一不可：
  ///   1) 关掉取消闸门 → 正在 await 的 RPC 立刻以 [P2pFileCancelled] 抛出，
  ///      `sendFile`/`receiveFile` 的 catch 随即清理 `.part`；
  ///   2) 给对端发一条 `cancel`（**短超时**，见 [kP2pFileCancelTimeout]），
  ///      否则对端会继续等下一块/继续写它的半成品；
  ///   3) 报告成功与否，让 UI 立刻把「取消中…」换回普通状态。
  ///
  /// 注意：闸门是「先到先得」——cancel() 先完成它，后续 RPC 的 race 一进就抛，
  /// 所以清理路径不会再有新的等待。
  @override
  Future<bool> cancel() async {
    final String? id = _activeTransferId;
    final Completer<P2pFileCancelled>? gate = _cancelGate;
    if (id == null) return false;
    if (gate != null && !gate.isCompleted) {
      gate.completeError(P2pFileCancelled());
    }
    // 本层收口（L5 复审返工）：被闸门抢先的那条 inner RPC 仍在途，必须**立刻**
    // 从 transport 等待表摘掉并失败，否则它要挂到自己 60s 超时才清。
    // 放在闸门之后：先让传输主体可以继续跑 catch/清理，再收尾在途项。
    _cancelPendingOn(_rpc, id);
    // 对端的清理：尽力而为 + 短超时（对端可能已经失联，别拖住 UI）。
    await _tryCancel(id);
    return true;
  }

  /// 开一次「可取消」的传输会话，返回收尾钩子。
  ///
  /// 同一对象上并发发起两次传输会直接拒绝 —— 单飞行让取消语义没有歧义，
  /// 与 UI 的 `_p2pTransferring` 单飞行一致。
  String _beginTransfer(String transferId) {
    if (_activeTransferId != null) {
      throw P2pFileException('已有传输进行中，请先取消或等待完成', code: 'busy');
    }
    _activeTransferId = transferId;
    _cancelGate = Completer<P2pFileCancelled>();
    return transferId;
  }

  void _endTransfer() {
    // 传输已经收尾（成功/失败/取消都走这里）：**任何**残留在 transport 等待表
    // 里的文件帧都不该继续活着 —— 尤其失败路径（超时/短读/大小不符）里，
    // 异常是从 `Future.any` 抛出来的，inner 那条 RPC 可能还在等。
    final String? id = _activeTransferId;
    _activeTransferId = null;
    _cancelGate = null;
    if (id != null) _cancelPendingOn(_rpc, id);
  }

  /// 包一层「可被 [cancel] 打断」的 RPC。
  ///
  /// 取消时让**这一步**立刻失败（而不是等它自己的 60s 超时）；被判为「输家」的
  /// inner future 由这里**主动吸收错误**（L5 复审返工）：
  ///   * 它若随后以超时/`cancelled` 失败，没人监听就会变成未处理异常；
  ///   * `catchError` 既吸收错误，又让这条链不再是一条「无人等待的活 future」。
  /// transport 侧那条等待项的真正摘除由 [P2pFileRpcCancellable.cancelPending] 负责
  /// （见 [cancel]），这里只保证本层不会留下悬挂。
  Future<Map<String, dynamic>> _callCancelable(
    String op,
    Map<String, dynamic> args, {
    Duration timeout = kP2pFileRpcTimeout,
  }) {
    final Completer<P2pFileCancelled>? gate = _cancelGate;
    final Future<Map<String, dynamic>> inner = _rpc.call(op, args, timeout: timeout);
    if (gate == null) return inner;
    final Map<String, dynamic> fallback = const <String, dynamic>{};
    // 吸收「输家」的错误：取消后它注定失败，不能让它变成未处理异常。
    inner.then<Map<String, dynamic>>(
      (Map<String, dynamic> v) => v,
      onError: (Object _) => fallback,
    );
    return Future.any<Map<String, dynamic>>(<Future<Map<String, dynamic>>>[
      inner,
      gate.future.then<Map<String, dynamic>>(
        (P2pFileCancelled c) => throw c,
      ),
    ]);
  }

  /// 临时接收目录：`<appSupportDir>/p2p-received`（测试可注入）。
  static Future<String> _defaultReceiveDir() async {
    final String base = await DshPaths.appSupportDir();
    return '$base/p2p-received';
  }

  /// 生成一次传输的业务 id（string；与 transport 的 int 外层 id 无关）。
  static String newTransferId([Random? rnd]) {
    final Random r = rnd ?? Random.secure();
    final String tail = List<int>.generate(8, (_) => r.nextInt(256))
        .map((int b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${DateTime.now().microsecondsSinceEpoch}-$tail';
  }

  /// 上传本地文件到 PC（实现 [P2pFileTransporter.sendFile]，另外带回结果）。
  ///
  /// @param chunkSize 分块大小（默认 64 KiB，上限 1 MiB，见 [kP2pFileMaxChunkBytes]）。
  /// @param onResult 可选：拿到 [P2pFileSendResult]（如远端落盘路径）。
  @override
  Future<void> sendFile({
    required String path,
    required String name,
    required P2pProgressCallback onProgress,
    int chunkSize = kP2pFileChunkSize,
    void Function(P2pFileSendResult)? onResult,
  }) async {
    final File file = File(path);
    if (!await file.exists()) {
      throw P2pFileException('文件不存在: $path', code: 'not-found');
    }
    final int size = await file.length();
    if (size > kP2pFileMaxBytes) {
      throw P2pFileException(
        '文件超过上限（${kP2pFileMaxBytes ~/ (1024 * 1024)} MiB）',
        code: 'too-large',
      );
    }
    final int cs = p2pEffectiveChunkSize(chunkSize);
    final String transferId = newTransferId();
    final String displayName = name.trim().isEmpty ? p2pReceiveName(path) : name.trim();

    _beginTransfer(transferId);
    try {
      await _callCancelable('putStart', <String, dynamic>{
        'transferId': transferId,
        'name': displayName,
        'size': size,
      });
      int offset = 0;
      final RandomAccessFile raf = await file.open();
      try {
        while (offset < size) {
          final int want = min(cs, size - offset);
          await raf.setPosition(offset);
          final List<int> bytes = await raf.read(want);
          // L4：读到空 = 文件在传输过程中被截短（或读失败），跳过去发 putEnd 会
          // 让对端以为「上传成功但少了几块」（PC 侧只会报 size 不符，手机端还以为
          // 发完了）。这里直接失败，由 catch 发 cancel 并清掉对端的一半数据。
          if (bytes.isEmpty || bytes.length < want) {
            throw P2pFileException(
              '本地文件在传输中被截短：读到 $offset 字节后无法继续（原长 $size）',
              code: 'short-read',
            );
          }
          await _callCancelable('putChunk', <String, dynamic>{
            'transferId': transferId,
            'offset': offset,
            'data': base64Encode(bytes),
          });
          offset += bytes.length;
          onProgress(P2pTransferProgress(bytes: offset, total: size));
        }
      } finally {
        await raf.close();
      }
      // 空文件也要走到 putEnd：PC 据此确定「零字节」是完整传输而非中断。
      // PC 侧 putEnd **必填 size**（缺了直接回 `size must be non-negative integer`，
      // 整次上传失败）。它与 putStart 的 size 一致，空文件填 0。
      final Map<String, dynamic> end =
          await _callCancelable('putEnd', <String, dynamic>{
        'transferId': transferId,
        'size': size,
      });
      final String? remotePath = _nonEmpty(end['path']);
      onResult?.call(P2pFileSendResult(
        transferId: transferId,
        name: displayName,
        size: size,
        remotePath: remotePath,
      ));
    } catch (e) {
      await _tryCancel(transferId);
      throw _asFileException(e, '上传失败');
    } finally {
      _endTransfer();
    }
  }

  /// 从 PC 下载（实现 [P2pFileTransporter.receiveFile]），返回展示路径。
  ///
  /// @param saveAs false 时不调保存回调，直接把临时文件路径返回给调用方（调试/单测）。
  @override
  Future<String> receiveFile({
    required String remotePath,
    required P2pProgressCallback onProgress,
    int chunkSize = kP2pFileChunkSize,
    bool saveAs = true,
  }) async {
    final P2pFileReceiveResult r = await receiveFileDetailed(
      remotePath: remotePath,
      onProgress: onProgress,
      chunkSize: chunkSize,
      saveAs: saveAs,
    );
    final String? saved = r.savedPath;
    // L4：没有落盘路径就不算成功 —— 早先返回空串，UI 会显示「已保存到：」。
    if (saved == null || saved.trim().isEmpty) {
      throw P2pFileException('文件已接收但没有落盘路径', code: 'save-failed');
    }
    return saved;
  }

  /// 同上，但带回完整结果（传输 id / 名字 / 字节数 / 展示路径）。
  Future<P2pFileReceiveResult> receiveFileDetailed({
    required String remotePath,
    required P2pProgressCallback onProgress,
    int chunkSize = kP2pFileChunkSize,
    bool saveAs = true,
  }) async {
    final int cs = p2pEffectiveChunkSize(chunkSize);
    final String transferId = newTransferId();
    File? temp;
    _beginTransfer(transferId);
    try {
      final Map<String, dynamic> start =
          await _callCancelable('getStart', <String, dynamic>{
        'transferId': transferId,
        'path': remotePath,
      });
      // L4：`size` 来自对端，**不可信**。
      //
      // 协议上 `getStart` 的 `size` 是**必报字段**（PC 侧自己 stat 出来的），
      // 不是可选项 —— 所以这里收紧成「缺省即协议错误」而不是把缺省当 0：
      // 早先 `?? 0` 会把「对端没报」和「文件真的 0 字节」混成同一件事，前者
      // 直接绕过所有「别写爆磁盘」的判断（size>0 的收尾校验也因此被跳过）。
      //
      // 负 size 同样直接按 `bad-data` 拒绝：它既不该出现在协议里，也说明对端在
      // 乱报数，没有任何理由相信后续的块。
      final Object? rawSize = start['size'];
      if (rawSize is! num) {
        throw P2pFileException(
          '对端未报文件大小（getStart 缺 size）',
          code: 'bad-data',
        );
      }
      final int size = rawSize.toInt();
      if (rawSize is double && rawSize != size.toDouble()) {
        // 小数 size 说明对端不是按字节报的，落盘校验无从谈起。
        throw P2pFileException('对端报的文件大小不是整数：$rawSize', code: 'bad-data');
      }
      if (size < 0) {
        throw P2pFileException('对端报的文件大小为负数：$size', code: 'bad-data');
      }
      if (size > kP2pFileMaxBytes) {
        throw P2pFileException(
          '文件超过上限（${kP2pFileMaxBytes ~/ (1024 * 1024)} MiB）',
          code: 'too-large',
        );
      }
      final String displayName = _nonEmpty(start['name']) ?? p2pReceiveName(remotePath);

      final String dir = await _receiveDir();
      await Directory(dir).create(recursive: true);
      // 临时名带 transferId：并发下载同名文件不会互相覆盖。
      temp = File('$dir/$transferId.part');
      final RandomAccessFile raf = await temp.open(mode: FileMode.write);
      int offset = 0;
      try {
        while (true) {
          final Map<String, dynamic> chunk =
              await _callCancelable('getChunk', <String, dynamic>{
            'transferId': transferId,
            'offset': offset,
            'maxBytes': cs,
          });
          final Object? rawData = chunk['data'];
          if (rawData != null && rawData is! String) {
            throw P2pFileException('对端回包里的 data 不是字符串', code: 'bad-data');
          }
          final String data = rawData as String? ?? '';
          if (data.isEmpty) break;
          final List<int> bytes = base64Decode(data);
          // L4：**写盘之前**校验这一块，任一条不满足立刻失败（catch 会清掉 .part）。
          //
          // 1) 单块不得超过我们自己请求的 `maxBytes`；对端不守约定就没有可信度，
          //    且这说明它的块边界与 offset 的语义已经乱了。
          // 2) 累计字节不得超过声明的 `size`：这是「对端谎报 size 后无限吐块、把手机
          //    磁盘写满」的唯一闸门。`size` 已在 getStart 后校验为 >=0 且 <= 上限，
          //    所以这里不需要再区分「size 未知」。
          // 3) base64 解出来的长度必须是与请求对齐的整块语义 —— 由 1) 与 2) 共同覆盖。
          if (bytes.length > cs) {
            throw P2pFileException(
              '对端回块超过请求的大小：请求 $cs 字节，收到 ${bytes.length} 字节',
              code: 'size-mismatch',
            );
          }
          if (offset + bytes.length > size) {
            throw P2pFileException(
              '对端返回的数据超过声明大小：声明 $size 字节，'
              '此时已收 $offset、本块 ${bytes.length} 字节',
              code: 'size-mismatch',
            );
          }
          await raf.writeFrom(bytes);
          offset += bytes.length;
          onProgress(P2pTransferProgress(bytes: offset, total: size));
          // PC 侧 w3 已实现 `eof`：**最后一块正好满一块**时只有它能把循环收住，
          // 否则会多取一次空块。放在「缺块判断」之前 —— 两块判据都成立时以 eof 为准。
          if (chunk['eof'] == true) break;
          // 不足一块即末块：PC 侧按这个约定收尾，省一次空的 getChunk 往返。
          if (bytes.length < cs) break;
        }
      } finally {
        await raf.close();
      }
      await _callCancelable('getEnd', <String, dynamic>{'transferId': transferId});
      // 收尾校验：对端声明了 size>0 时，落盘字节数必须与它一致（否则是
      // 「少一块 / 提前 eof / 多一块」这类静默损坏，宁可失败也不把坏文件交出去）。
      // 放在 getEnd 之后、保存回调之前：失败时 .part 会被 catch 清掉。
      // L4：`size == 0` 也必须零字节才算成功 —— 早先的 `size > 0 && ...` 让
      // 「声明 0 字节却收到 64 KiB 并 eof」一路通过校验、把坏数据交给保存回调。
      if (offset != size) {
        throw P2pFileException(
          '文件大小不一致：声明 $size 字节，实收 $offset 字节',
          code: 'size-mismatch',
        );
      }
      final String tempPath = temp.path;
      String? savedPath;
      if (saveAs) {
        savedPath = await _save(displayName, tempPath);
        // L4：保存回调返回空路径 = 没落进用户可见位置。早先会把空串交给上层，
        // UI 显示「已保存到：」而实际什么也没保存。这里报错并**保留**临时文件，
        // 让用户仍有地方去找（`.part` 删不删由 catch 之外的分支决定，见下）。
        if (_nonEmpty(savedPath) == null) {
          throw P2pFileException(
            '保存文件失败（保存回调未返回落盘路径）',
            code: 'save-failed',
          );
        }
        try {
          await temp.delete();
        } on FileSystemException {
          // 删不掉不影响结果。
        }
      } else {
        savedPath = tempPath;
      }
      return P2pFileReceiveResult(
        transferId: transferId,
        name: displayName,
        size: offset,
        savedPath: savedPath,
      );
    } catch (e) {
      await _tryCancel(transferId);
      if (temp != null) {
        try {
          if (await temp.exists()) await temp.delete();
        } on FileSystemException {
          // 清理尽力而为。
        }
      }
      throw _asFileException(e, '下载失败');
    } finally {
      _endTransfer();
    }
  }

  /// 尽力取消（失败不抛：取消是收尾动作，不该掩盖真正的失败原因）。
  ///
  /// L5：**必须带短超时**。早先走 `kP2pFileRpcTimeout`（60s），而对端失联恰恰是
  /// 最常见的失败原因 —— 每一块的 RPC 先等 60s 超时，进 catch 后的 `cancel` 又
  /// 等满 60s，用户面对卡住的进度条最长 **2 分钟**。
  Future<void> _tryCancel(String transferId) async {
    try {
      await _rpc.call(
        'cancel',
        <String, dynamic>{'transferId': transferId},
        timeout: kP2pFileCancelTimeout,
      );
    } catch (_) {
      // 对端可能已失败/超时，忽略。
    }
  }

  static P2pFileException _asFileException(Object e, String prefix) {
    if (e is P2pFileException) return e;
    if (e is BridgeException) return P2pFileException(e.message, code: e.code);
    if (e is TimeoutException) return P2pFileException('$prefix：超时', code: 'timeout');
    if (e is FormatException) return P2pFileException('$prefix：数据格式错误', code: 'bad-data');
    if (e is FileSystemException) {
      return P2pFileException(
        '$prefix：本地文件读写失败（${e.osError?.message ?? e.message}）',
        code: 'io',
      );
    }
    return P2pFileException('$prefix：$e', code: 'unknown');
  }

  static String? _nonEmpty(Object? v) {
    if (v is! String) return null;
    final String t = v.trim();
    return t.isEmpty ? null : t;
  }
}