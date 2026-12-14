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
        final msg = errOut.value == nullptr ? 'unknown' : errOut.value.toDartString();
        throw StateError('dsh_engine_create failed: $msg');
      }
      return DshKernel._(lib, handle);
    } finally {
      for (final p in scratch) {
        malloc.free(p);
      }
      calloc.free(cfg);
      calloc.free(errOut);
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
        final msg = errOut.value == nullptr ? 'rc=$rc' : errOut.value.toDartString();
        return 'dsh_engine_start failed: $msg';
      }
      return null;
    } finally {
      for (final p in scratch) {
        malloc.free(p);
      }
      calloc.free(errOut);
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
