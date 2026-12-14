import 'dart:io';

import 'package:flutter/services.dart';

/// Android 侧提供的真实可写路径。
///
/// 为什么不用 Dart 的 `Directory.systemTemp`：它映射到 `code_cache`，
/// 系统清理缓存时会把会话历史删掉。这里走原生 MethodChannel 拿
/// `getExternalFilesDir()` / 内部 `filesDir` 的父目录，两者都持久。
class DshPaths {
  DshPaths._();

  static const _channel = MethodChannel('dsh/paths');

  /// 内部私有目录下的 `dsh`（`/data/user/0/<pkg>/dsh`）。
  static Future<String> appSupportDir() async {
    try {
      final v = await _channel.invokeMethod<String>('appSupportDir');
      if (v != null && v.isNotEmpty) return v;
    } catch (_) {
      // 非 Android（桌面调试）或 channel 未注册时落到下面的兜底。
    }
    return '${Directory.systemTemp.path}/dsh';
  }

  /// 外部私有目录下的 `dsh`（`/sdcard/Android/data/<pkg>/files/dsh`）。
  /// 文件管理器可见，用户能把文件放进去。
  static Future<String?> externalFilesDir() async {
    try {
      final v = await _channel.invokeMethod<String>('externalFilesDir');
      if (v != null && v.isNotEmpty) return v;
    } catch (_) {
      // 忽略：外部存储可能不可用。
    }
    return null;
  }

  /// 共享存储根（/storage/emulated/0）。
  static Future<String?> sharedStorageRoot() async {
    try {
      return await _channel.invokeMethod<String>('sharedStorageRoot');
    } catch (_) {
      return null;
    }
  }

  /// 是否拿到了「所有文件访问」特殊权限（API 30+ 需要）。
  static Future<bool> hasAllFilesAccess() async {
    try {
      final v = await _channel.invokeMethod<bool>('hasAllFilesAccess');
      return v ?? false;
    } catch (_) {
      return false;
    }
  }
}
