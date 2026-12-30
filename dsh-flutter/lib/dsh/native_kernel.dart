// Dart 侧的 FFI 绑定：只覆盖 C ABI 里的少数几个函数。
//
// 为什么用 FFI 而不是 JNI：内核不碰 JVM，走 FFI 少一层转发，
// 且同一份 .so 能被 Windows/Linux/macOS 的 flutter 复用。
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// [dsh_config] 的 FFI 镜像。字段顺序必须与 C 头一致。
final class DshConfig extends Struct {
  external Pointer<Utf8> homeDir;
  external Pointer<Utf8> bindHost;
  @Uint16()
  external int bindPort;
  external Pointer<Utf8> launchToken;
}

typedef _CreateNative = Pointer<Void> Function(
    Pointer<DshConfig>, Pointer<Pointer<Utf8>>);
typedef _CreateDart = Pointer<Void> Function(
    Pointer<DshConfig>, Pointer<Pointer<Utf8>>);

typedef _StartNative = Int32 Function(Pointer<Void>, Pointer<Utf8>,
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
    Pointer<Utf8>, Pointer<Pointer<Utf8>>);
typedef _StartDart = int Function(Pointer<Void>, Pointer<Utf8>,
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
    Pointer<Utf8>, Pointer<Pointer<Utf8>>);

typedef _StopNative = Void Function(Pointer<Void>);
typedef _StopDart = void Function(Pointer<Void>);

typedef _DestroyNative = Void Function(Pointer<Void>);
typedef _DestroyDart = void Function(Pointer<Void>);

typedef _PortNative = Uint16 Function(Pointer<Void>);
typedef _PortDart = int Function(Pointer<Void>);

typedef _TokenNative = Pointer<Utf8> Function(Pointer<Void>);
typedef _TokenDart = Pointer<Utf8> Function(Pointer<Void>);
typedef _FreeNative = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);

/// 错误串释放器：入参必须是 C 侧分配的字符串指针。抽成 typedef 只为可测——
/// 单测注入一个假释放器，断言「读完才放、放且只放一次」。
typedef NativeStringFree = void Function(Pointer<Utf8> s);

/// 内核用 std::malloc 分配、由 `dsh_free` 释放。
///
/// 1.9.21 审计低 #18：`errOut` 是 `char**`，C 侧在里头 `malloc` 了一个错误串；
/// 原先只 `calloc.free(errOut)` 释放了 Dart 自己分配的指针容器，字符串本体泄漏。
NativeStringFree _dshFreeOf(DynamicLibrary lib) {
  final free = lib.lookupFunction<_FreeNative, _FreeDart>('dsh_free');
  return (Pointer<Utf8> s) => free(s);
}

/// 取 [lib] 的 `dsh_free`；符号缺失时退回 Dart 分配器，保证错误路径上不抛异常。
NativeStringFree _errorFreeOf(DynamicLibrary lib) {
  try {
    return _dshFreeOf(lib);
  } catch (_) {
    // 库已卸载 / 无该符号：本仓 C 侧就是 std::malloc，退回 Dart 的 malloc.free
    // 等价且不会泄漏；不在错误路径上再抛异常打断调用方。
    return (Pointer<Utf8> s) => malloc.free(s);
  }
}

/// 把 C 侧 `malloc` 的错误串拷成 Dart 字符串并按 [free] 释放。
///
/// 顺序是「拷贝 → 释放」：先 `toDartString()` 拷出全部字节，再释放原指针，
/// 之后不再触碰该指针，因此不会读到已释放内存。
String takeNativeString(Pointer<Utf8> s, NativeStringFree free) {
  final String copy = s.toDartString();
  free(s);
  return copy;
}

/// 从 `char**` 单元格里取走错误串并**立刻清空 `*cell`**。
///
/// 这是 `errOut` 唯一的正确取法：先拷成 Dart 字符串、再释放 C 字符串、最后把
/// `*cell` 置 nullptr。调用方之后再调 [releaseErrOut] 只会释放容器本身，不会
/// 二次 free —— 单元测试 #1（P0 双重 free，堆损坏）就是漏掉了这一步置空。
/// @param cell `dsh_engine_create/start` 收到的 `char**`；nullptr 时返回 null。
/// @returns 错误串；C 侧没写错误（`*cell == nullptr`）时返回 null。
String? takeErrOut(Pointer<Pointer<Utf8>> cell, NativeStringFree free) {
  if (cell == nullptr) return null;
  final Pointer<Utf8> s = cell.value;
  if (s == nullptr) return null;
  // 先清空再释放：即使 free 内部抛异常（假释放器在测试里可能抛），cell 也已经
  // 不再指向那块内存，后续 releaseErrOut 绝不会二次 free。
  cell.value = nullptr;
  return takeNativeString(s, free);
}

/// 释放 `char**` 容器本身（Dart 分配的 `Pointer<Pointer<Utf8>>`），
/// 并保证容器里可能还挂着的 C 字符串一并释放。
///
/// 两个调用点都在读完值之后立刻清空 `*cell`：
///   * 成功路径 C 侧从不写 err_out（api.cc 的 dsh_engine_start / _create 都先置 null）；
///   * 失败路径在 try 里已 `takeNativeString` 释放过并把值读走，
///     这里再把 `*cell` 置空，nullptr 走的是空操作。
/// 这样即使将来新增的 C 函数在成功时也写错误串，也不会漏释放。
void releaseErrOut(Pointer<Pointer<Utf8>> cell, NativeStringFree free) {
  if (cell == nullptr) return;
  final Pointer<Utf8> remaining = cell.value;
  cell.value = nullptr;
  if (remaining != nullptr) free(remaining);
  calloc.free(cell);
}

/// 内核句柄。调用方负责 [dispose]。
class DshKernel {
  DshKernel._(this._lib, this._handle);

  final DynamicLibrary _lib;
  Pointer<Void> _handle;

  bool _disposed = false;

  /// 加载 .so 并创建引擎句柄（还没 Listen）。
  ///
  /// 加载失败（比如非 Android 平台的桌面调试）返回 null，调用方回退到远程模式。
  static DshKernel? create({
    String? homeDir,
    String? bindHost,
    int bindPort = 0,
    String? launchToken,
  }) {
    final lib = _openLibrary();
    if (lib == null) return null;

    final create = lib.lookupFunction<_CreateNative, _CreateDart>('dsh_engine_create');
    final cfg = calloc<DshConfig>();
    final errOut = calloc<Pointer<Utf8>>();
    final scratch = <Pointer<Utf8>>[];
    Pointer<Utf8> utf8Of(String? s) {
      if (s == null || s.isEmpty) return nullptr;
      final p = s.toNativeUtf8();
      scratch.add(p);
      return p;
    }

    try {
      cfg.ref.homeDir = utf8Of(homeDir);
      cfg.ref.bindHost = utf8Of(bindHost);
      cfg.ref.bindPort = bindPort;
      cfg.ref.launchToken = utf8Of(launchToken);
      final handle = create(cfg, errOut);
      if (handle == nullptr) {
        // takeNativeString 先把 C 字符串整段拷成 Dart 字符串、再调 dsh_free（1.9.21
        // 审计低 #18 之前这里只 free 了指针容器，字符串本体泄漏）。
        final msg = takeErrOut(errOut, _dshFreeOf(lib)) ?? 'unknown';
        throw StateError('dsh_engine_create failed: $msg');
      }
      return DshKernel._(lib, handle);
    } finally {
      for (final p in scratch) {
        malloc.free(p);
      }
      calloc.free(cfg);
      releaseErrOut(errOut, _errorFreeOf(lib));
    }
  }

  /// 打开动态库。Android 上是打进 APK 的 libdsh_core.so。
  static DynamicLibrary? _openLibrary() {
    const candidates = <String>['libdsh_core.so'];
    for (final name in candidates) {
      try {
        return DynamicLibrary.open(name);
      } catch (_) {
        continue;
      }
    }
    // 桌面调试时允许从构建目录加载（仅开发用）。
    if (!Platform.isAndroid && !Platform.isIOS) {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      for (final rel in <String>[
        'libdsh_core.dll',
        'libdsh_core.so',
        'libdsh_core.dylib',
      ]) {
        final p = File('$exeDir/$rel');
        if (p.existsSync()) {
          try {
            return DynamicLibrary.open(p.path);
          } catch (_) {
            continue;
          }
        }
      }
    }
    return null;
  }

  /// 真正启动内核（Listen 127.0.0.1）。
  ///
  /// @returns 失败时的错误文本；成功返回 null。
  String? start({
    String? homeDir,
    String? cwd,
    String? llmBaseUrl,
    String? llmApiKey,
    String? llmModel,
    String? defaultWorkspaceRoot,
  }) {
    if (_disposed) return 'kernel disposed';
    final start = _lib.lookupFunction<_StartNative, _StartDart>('dsh_engine_start');
    final errOut = calloc<Pointer<Utf8>>();
    final scratch = <Pointer<Utf8>>[];
    Pointer<Utf8> utf8Of(String? s) {
      if (s == null || s.isEmpty) return nullptr;
      final p = s.toNativeUtf8();
      scratch.add(p);
      return p;
    }

    try {
      final rc = start(_handle, utf8Of(homeDir), utf8Of(cwd),
          utf8Of(llmBaseUrl), utf8Of(llmApiKey), utf8Of(llmModel),
          utf8Of(defaultWorkspaceRoot), errOut);
      if (rc != 0) {
        // 同 create：读成 Dart 字符串、释放 C 字符串（容器在 finally 里释放）。
        final msg = takeErrOut(errOut, _dshFreeOf(_lib)) ?? 'rc=$rc';
        return 'dsh_engine_start failed: $msg';
      }
      return null;
    } finally {
      for (final p in scratch) {
        malloc.free(p);
      }
      releaseErrOut(errOut, _errorFreeOf(_lib));
    }
  }

  /// 实际监听端口（start 之后有效）。
  int get port {
    if (_disposed) return 0;
    final fn = _lib.lookupFunction<_PortNative, _PortDart>('dsh_engine_port');
    return fn(_handle);
  }

  /// launch token（每次进程启动都不同）。
  String get token {
    if (_disposed) return '';
    final fn = _lib.lookupFunction<_TokenNative, _TokenDart>('dsh_engine_token');
    final p = fn(_handle);
    return p == nullptr ? '' : p.toDartString();
  }

  /// 停止并释放句柄。幂等。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    try {
      _lib.lookupFunction<_StopNative, _StopDart>('dsh_engine_stop')(_handle);
      _lib.lookupFunction<_DestroyNative, _DestroyDart>('dsh_engine_destroy')(_handle);
    } catch (_) {
      // 停止失败不能阻塞 App 退出。
    }
    _handle = nullptr;
  }
}