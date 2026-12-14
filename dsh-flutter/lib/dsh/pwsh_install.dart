// SPDX-License-Identifier: Apache-2.0
// lib/dsh/pwsh_install.dart —— 首启把内置 PowerShell 7 解压到 <home>/pwsh。
//
// 为什么在 Flutter 侧做而不是内核里做：
//   解压需要读 APK 的 flutter_assets（只有 Dart 侧有 rootBundle），
//   内核跑在 App 进程里，拿不到 AssetManager 的路径。
//
// 为什么只在「版本标记不存在」时解：
//   242 个文件、70 MB，每次启动都解一遍会白吃几百毫秒 IO。写一个
//   `<home>/pwsh.installed` 标记（内容 = zip 资源名），标记与资源名对不上时
//   才重解（比如发了带新 pwsh 的 APK 升级）。
//
// 为什么自己解 ZIP 而不是引插件：pubspec 里没有 archive 依赖，为一次解压
// 加一个包不划算。这里只需要读 central directory + inflate，代码量可控。
// 实测 27.5 MB 的 x64 zip 在模拟器上解压约 3-4 秒，只在首启付一次。
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 安装结果。失败时 [reason] 是给日志/诊断页看的一句话。
class PwshInstallResult {
  const PwshInstallResult({
    required this.ok,
    required this.installDir,
    this.reason = '',
    this.installedFiles = 0,
    this.bytes = 0,
  });

  final bool ok;
  final String installDir;
  final String reason;
  final int installedFiles;
  final int bytes;

  @override
  String toString() => ok
      ? 'pwsh 已就绪：$installDir（$installedFiles 文件 / '
          '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB）'
      : 'pwsh 未就绪：$reason';
}

/// 内置 PowerShell 7 的安装器。
///
/// 目标目录固定是 `<home>/pwsh`：内核的 PwshHosted 就按这个路径探测
/// （见 dsh-core-cpp/src/tools/pwsh_hosted.cc 的 Engine::Start）。
class PwshInstaller {
  PwshInstaller({required this.homeDir, AssetBundle? bundle})
      : _bundle = bundle ?? rootBundle;

  /// 内核 home（DshPaths.appSupportDir() 的返回值）。
  final String homeDir;
  final AssetBundle _bundle;

  /// 目标目录。
  String get installDir => '$homeDir/pwsh';

  /// 版本标记文件。放在 home 而不是 pwsh 里：pwsh 目录会被内核写 `.run/`。
  String get _markerPath => '$homeDir/pwsh.installed';

  /// 当前平台对应的 zip 资源名。
  ///
  /// 与 pubspec assets 里声明的两个文件一一对应：
  ///   `assets/pwsh/pwsh-bionic-arm64.zip`（真机 arm64）
  ///   `assets/pwsh/pwsh-bionic-x64.zip`（模拟器 x86_64）
  static String assetNameForAbi(String abi) {
    if (abi.contains('arm64')) return 'assets/pwsh/pwsh-bionic-arm64.zip';
    if (abi.contains('x86_64')) return 'assets/pwsh/pwsh-bionic-x64.zip';
    // 其它 ABI（armv7/x86）没有构建产物：返回空串让调用方走「不可用」分支。
    return '';
  }

  /// 当前设备的 ABI。
  ///
  /// **不能**用 `Platform.version`：Android 上它返回空串（实测 logcat 打出来是
  /// 「当前 ABI（）」），于是两个内置 zip 都选不中、pwsh 永远装不上。
  /// 改用两个可靠来源：
  ///   1. `/proc/self/maps` 里自己已加载的 libflutter.so 路径带 `lib/<abi>/` 段；
  ///   2. `Platform.operatingSystemVersion` 里偶尔带架构串（兜底）。
  static String currentAbi() {
    final fromMaps = _abiFromSelfMaps();
    if (fromMaps.isNotEmpty) return fromMaps;
    final v = '${Platform.version} ${Platform.operatingSystemVersion}';
    if (v.contains('aarch64') || v.contains('arm64')) return 'arm64-v8a';
    if (v.contains('x86_64')) return 'x86_64';
    if (v.contains('armv7') || v.contains('armv8l')) return 'armeabi-v7a';
    if (v.contains('i686') || v.contains('i386')) return 'x86';
    return '';
  }

  /// 从 `/proc/self/maps` 取自己已加载原生库路径里的 ABI 目录名。
  ///
  /// 这条路不依赖任何插件，也绕开 `Platform.version` 在 Android 上为空的问题。
  static String _abiFromSelfMaps() {
    try {
      final maps = File('/proc/self/maps').readAsLinesSync();
      for (final line in maps) {
        for (final abi in _knownAbis) {
          if (line.contains('lib/$abi/')) return abi;
        }
      }
    } catch (_) {
      // 读不到就走上面的兜底判断。
    }
    return '';
  }

  static const List<String> _knownAbis = <String>[
    'arm64-v8a',
    'armeabi-v7a',
    'x86_64',
    'x86',
  ];

  /// 是否已安装（标记存在、与 [assetName] 一致、且版本号与 zip 里的 VERSION 相同）。
  ///
  /// 为什么还要版本号：只比 zip 路径的话，重建了宿主（`_pwsh_host.dll` 变了）
  /// 之后 App 仍按旧标记认定「已安装」，新宿主永远上不了设备。实测踩到过：
  /// 设备上一直是 9 728 字节的旧 dll，换了新宿主也没生效。
  Future<bool> isInstalled(String assetName) async {
    if (assetName.isEmpty) return false;
    final marker = File(_markerPath);
    if (!marker.existsSync()) return false;
    try {
      final text = (await marker.readAsString()).trim();
      if (text != assetName) return false;
      final want = await _assetVersion(assetName);
      // 资产 zip 里没有 VERSION（手工造的包、或测试环境读不到 assets）：
      // 判断退化成「只比标记」，与旧行为一致。
      if (want.isEmpty) return true;
      final have = _installedVersion();
      // 已装目录里没有 VERSION（老版本装的）、或版本对不上：都要重解。
      if (have.isEmpty || want != have) return false;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 读资产 zip 里的 VERSION 条目（不解压整包，只扫目录找条目）。
  Future<String> _assetVersion(String assetName) async {
    try {
      final data = await _bundle.load(assetName);
      final bytes =
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      final text = readZipEntryBytes(bytes, 'VERSION');
      return text == null ? '' : text.trim();
    } catch (_) {
      // 测试环境 / assets 缺失：按「没有版本号」处理，让调用方退回旧判断。
      return '';
    }
  }

  /// 读已装目录里的 VERSION 文件。
  String _installedVersion() {
    try {
      final f = File('$installDir/VERSION');
      if (!f.existsSync()) return '';
      return f.readAsStringSync().trim();
    } catch (_) {
      return '';
    }
  }

  /// 确保已安装。已安装则直接返回成功（不重新解压）。
  ///
  /// [force] 强制重解（设置页「重新安装」用）。
  Future<PwshInstallResult> ensureInstalled({bool force = false}) async {
    final abi = currentAbi();
    final assetName = assetNameForAbi(abi);
    if (assetName.isEmpty) {
      return PwshInstallResult(
        ok: false,
        installDir: installDir,
        reason: '当前 ABI（$abi）没有内置 PowerShell 产物'
            '（只提供 arm64-v8a 与 x86_64）',
      );
    }
    if (!force && await isInstalled(assetName)) {
      return PwshInstallResult(
        ok: true,
        installDir: installDir,
        installedFiles: _countFiles(installDir),
      );
    }
    try {
      final data = await _bundle.load(assetName);
      final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      final stats = extractZipBytes(bytes, installDir);
      // 只有真的解出东西才写标记，否则下次启动会误判「已安装」。
      if (stats.files > 0) {
        await File(_markerPath).writeAsString(assetName);
      }
      return PwshInstallResult(
        ok: stats.files > 0,
        installDir: installDir,
        reason: stats.files > 0 ? '' : 'zip 里没有可解压的文件',
        installedFiles: stats.files,
        bytes: stats.bytes,
      );
    } catch (e) {
      return PwshInstallResult(
        ok: false,
        installDir: installDir,
        reason: '解压失败：$e',
      );
    }
  }

  int _countFiles(String dir) {
    final d = Directory(dir);
    if (!d.existsSync()) return 0;
    return d.listSync(recursive: true).whereType<File>().length;
  }
}

/// 解 ZIP 的统计结果。
class ZipExtractStats {
  int files = 0;
  int bytes = 0;
}

/// 把 zip 字节流解到 [targetDir]（会剥掉统一的第一段目录前缀）。
///
/// 为什么 strip 一层：`Compress-Archive -Path <dir>` 打出来的条目带目录
/// 前缀（`pwsh-bionic-x64/xxx`）。我们要的是 `<home>/pwsh/xxx`，所以剥掉第一段。
ZipExtractStats extractZipBytes(List<int> zip, String targetDir) {
  final reader = ZipReader(zip);
  final stats = ZipExtractStats();
  Directory(targetDir).createSync(recursive: true);
  for (final entry in reader.entries) {
    final stripped = stripFirstSegment(entry.name);
    if (stripped.isEmpty) continue;
    final outPath = '$targetDir/$stripped';
    if (entry.isDirectory) {
      Directory(outPath).createSync(recursive: true);
      continue;
    }
    final parent = File(outPath).parent;
    if (!parent.existsSync()) parent.createSync(recursive: true);
    final content = reader.read(entry);
    File(outPath).writeAsBytesSync(content, flush: false);
    stats.files++;
    stats.bytes += content.length;
  }
  return stats;
}

/// 剥掉路径的第一段。
String stripFirstSegment(String name) {
  final normalized = name.replaceAll('\\', '/');
  final at = normalized.indexOf('/');
  if (at < 0) return '';  // 顶层的单文件条目没有目录前缀，丢掉（不该出现）
  return normalized.substring(at + 1);
}

/// ZIP 条目（central directory 里的一条）。
class ZipEntryItem {
  ZipEntryItem({
    required this.name,
    required this.method,
    required this.compressedSize,
    required this.localHeaderOffset,
    required this.isDirectory,
  });

  final String name;
  final int method;  // 0 = stored, 8 = deflate
  final int compressedSize;
  final int localHeaderOffset;
  final bool isDirectory;
}

/// 最小 ZIP 读取器：只支持单磁盘、无 zip64、无加密（我们的产物满足）。
class ZipReader {
  ZipReader(this._bytes) {
    _entries = _readCentralDirectory();
  }

  final List<int> _bytes;
  late final List<ZipEntryItem> _entries;

  List<ZipEntryItem> get entries => _entries;

  List<ZipEntryItem> _readCentralDirectory() {
    // 从尾部找 EOCD 签名 0x06054b50（最多回看 64 KiB，注释可能很长）。
    final minStart = _bytes.length - 22 - 65536;
    var eocd = -1;
    for (var i = _bytes.length - 22; i >= 0 && i >= minStart; i--) {
      if (_bytes[i] == 0x50 &&
          _bytes[i + 1] == 0x4b &&
          _bytes[i + 2] == 0x05 &&
          _bytes[i + 3] == 0x06) {
        eocd = i;
        break;
      }
    }
    if (eocd < 0) throw const FormatException('不是合法 ZIP（找不到 EOCD）');
    final count = _u16(eocd + 10);
    final cdOffset = _u32(eocd + 16);
    final out = <ZipEntryItem>[];
    var p = cdOffset;
    for (var i = 0; i < count; i++) {
      if (_u32(p) != 0x02014b50) throw const FormatException('central directory 损坏');
      final method = _u16(p + 10);
      final compressed = _u32(p + 20);
      final nameLen = _u16(p + 28);
      final extraLen = _u16(p + 30);
      final commentLen = _u16(p + 32);
      final localOffset = _u32(p + 42);
      final name = _utf8(p + 46, nameLen);
      out.add(ZipEntryItem(
        name: name,
        method: method,
        compressedSize: compressed,
        localHeaderOffset: localOffset,
        isDirectory: name.endsWith('/'),
      ));
      p += 46 + nameLen + extraLen + commentLen;
    }
    return out;
  }

  /// 读出某个条目的未压缩内容。
  List<int> read(ZipEntryItem entry) {
    final local = entry.localHeaderOffset;
    if (_u32(local) != 0x04034b50) {
      throw FormatException('local header 损坏：${entry.name}');
    }
    final nameLen = _u16(local + 26);
    final extraLen = _u16(local + 28);
    final start = local + 30 + nameLen + extraLen;
    final raw = _bytes.sublist(start, start + entry.compressedSize);
    if (entry.method == 0) return raw;
    if (entry.method != 8) {
      throw FormatException('不支持的压缩方式 ${entry.method}：${entry.name}');
    }
    return ZLibDecoder(raw: true).convert(raw);
  }

  int _u16(int at) => _bytes[at] | (_bytes[at + 1] << 8);
  int _u32(int at) =>
      _bytes[at] |
      (_bytes[at + 1] << 8) |
      (_bytes[at + 2] << 16) |
      (_bytes[at + 3] << 24);
  String _utf8(int at, int len) =>
      String.fromCharCodes(_bytes.sublist(at, at + len));
}

/// 读 zip 里某个条目的文本内容（条目名按后缀匹配，忽略目录前缀）。
///
/// 只给安装器的 VERSION 探路用：不需要解压整包，几十字节的事。
/// 找不到或不支持压缩方式时返回 null，调用方按「没有版本号」处理。
String? readZipEntryBytes(List<int> zip, String entrySuffix) {
  try {
    final reader = ZipReader(zip);
    for (final entry in reader.entries) {
      if (entry.isDirectory) continue;
      if (!entry.name.endsWith(entrySuffix)) continue;
      // 末尾是文件名本身，避免 "MYVERSION" 之类误配。
      final base = entry.name.substring(entry.name.lastIndexOf('/') + 1);
      if (base != entrySuffix) continue;
      return String.fromCharCodes(reader.read(entry));
    }
  } catch (_) {
    return null;
  }
  return null;
}

// ---------------------------------------------------------------------------
// 诊断

/// 读已安装的 pwsh 布局（只做文件系统检查，不 dlopen）。
///
/// 真的可用性由内核的 PwshHosted::Available() 回答（那要加载 hostfxr，
/// Flutter 侧不做，也不该做）。
Map<String, Object?> inspectInstalled(String homeDir) {
  final dir = Directory('$homeDir/pwsh');
  if (!dir.existsSync()) {
    return <String, Object?>{
      'installed': false,
      'dir': dir.path,
      'reason': '目录不存在（还没解压）',
    };
  }
  final files = dir.listSync(recursive: true).whereType<File>().toList();
  final size = files.fold<int>(0, (sum, f) => sum + f.lengthSync());
  final required = <String>[
    'libhostfxr.so',
    'libcoreclr.so',
    '_pwsh_host.dll',
    'libssl.so',
    'libpsl-native.so',
    'Modules/Microsoft.PowerShell.Management/Microsoft.PowerShell.Management.psd1',
  ];
  final missing = <String>[];
  for (final name in required) {
    final f = File('${dir.path}/$name');
    if (!f.existsSync()) missing.add(name);
  }
  return <String, Object?>{
    'installed': missing.isEmpty,
    'dir': dir.path,
    'files': files.length,
    'bytes': size,
    'missing': missing,
  };
}

/// 诊断打点（debugPrint 在 release 下也会进 logcat）。
void logPwshInstall(PwshInstallResult result) {
  debugPrint('[pwsh] $result');
}
