// SPDX-License-Identifier: Apache-2.0
// lib/dsh/python_install.dart —— 首启把内置 CPython 3.14 基础包解压到 <home>/python。
//
// 与 pwsh_install.dart 同一套思路（复用它的 ZIP 读取器与解压器），差别有三点：
//   1) 版本标记写成**清单指纹**：assets/python/manifest.json 里给了 sha256 与字节数，
//      zip 里还有一条 VERSION 条目（= "3.14.11"）。任一变化都要重解，
//      这样「重建资产但版本号没动」也能触发升级（pwsh 那边踩过这个坑）。
//   2) 解压后**修可执行位**：zip 里的 bin/python3 需要 0755，Dart 的 writeAsBytes
//      不保留权限位，Android 也不能在应用里 chmod（没有系统 chmod 命令），
//      所以 python3 由 wrapper 脚本（/system/bin/sh）解释执行，wrapper 本身只需 readable。
//   3) 额外写一个 **稳定 bin 目录** `<home>/bin`：python3 / python 的 wrapper 放在那里，
//      不在 <home>/pwsh/home/bin（那个目录会被 PowerShell 宿主重启/重装时改写）。
//      内核（pwsh_hosted.cc）会把这个目录前置进 PATH，pwsh 与 shell 工具都能找到 python3。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'pwsh_install.dart' show PwshInstaller, ZipExtractStats, ZipReader;

/// 一次安装尝试的结果（给人看的一句话 + 结构化字段）。
class PythonInstallResult {
  const PythonInstallResult({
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
      ? 'python 已就绪：$installedFiles 个文件（'
          '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB）'
      : 'python 未就绪：$reason';
}

/// 内置 CPython 的安装器。
///
/// 目标目录 `<home>/python`（与 App 私有目录同根，不写共享存储）。
class PythonInstaller {
  PythonInstaller({required this.homeDir, AssetBundle? bundle, this.abiOverride})
      : _bundle = bundle ?? rootBundle;

  final String homeDir;
  final AssetBundle _bundle;

  /// 测试用：覆盖 ABI 探测（桌面测试环境没有 `lib/<abi>/` 也需能选资产）。
  final String? abiOverride;

  /// 解压目标（prefix）：`<home>/python`，里面有 bin/、lib/。
  String get installDir => '$homeDir/python';

  /// 稳定 bin 目录：wrapper 放这里（不随 pwsh 重装丢失）。
  String get binDir => '$homeDir/bin';

  /// 安装标记：`<home>/python.installed`（内容 = 资产指纹）。
  String get _markerPath => '$homeDir/python.installed';

  static const String manifestAsset = 'assets/python/manifest.json';

  /// 按 ABI 选资产（与 pubspec 声明一致）。
  static String assetNameForAbi(String abi) {
    if (abi.contains('arm64')) return 'assets/python/python-3.14.11-arm64.zip';
    if (abi.contains('x86_64')) return 'assets/python/python-3.14.11-x64.zip';
    return '';
  }

  /// 当前设备 ABI（复用 pwsh 安装器的实现：Platform.version 在 Android 上为空）。
  static String currentAbi() => PwshInstaller.currentAbi();

  /// 已安装？标记内容必须与**当前资产指纹**一致。
  Future<bool> isInstalled(String assetName) async {
    if (assetName.isEmpty) return false;
    final marker = File(_markerPath);
    if (!marker.existsSync()) return false;
    if (!File('$installDir/bin/python3').existsSync()) return false;
    try {
      if ((await marker.readAsString()).trim() != await fingerprint(assetName)) {
        return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 资产指纹：sha256 + 字节数（来自 manifest）；读不到时退化成资产名。
  Future<String> fingerprint(String assetName) async {
    try {
      final raw = await _loadString(_bundle, manifestAsset);
      final m = _parseManifest(raw);
      final abi = assetName.contains('arm64') ? 'arm64' : 'x64';
      final entry = m[abi];
      if (entry == null) return assetName;
      return '$assetName#${entry.sha256}#${entry.bytes}';
    } catch (_) {
      return assetName;
    }
  }

  /// 读 zip 里的 VERSION（只扫目录，不解压整包）。
  Future<String> assetVersion(String assetName) async {
    try {
      // 版本变了要重解：先清掉旧 prefix，避免「旧版残留文件 + 新版文件」混在一起
      // （Python 按目录加载 .py，残留的旧模块会悄悄生效）。
      final old = Directory(installDir);
      if (old.existsSync()) {
        try {
          old.deleteSync(recursive: true);
        } catch (_) {
          // 删不干净就覆盖解压：Grep 里不会因为这里而让启动失败。
        }
      }
      final data = await _bundle.load(assetName);
      final bytes =
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      final reader = ZipReader(bytes);
      for (final e in reader.entries) {
        if (e.name == 'VERSION' && !e.isDirectory) {
          return SystemEncoding().decode(reader.read(e)).trim();
        }
      }
    } catch (_) {
      // 资产缺失 / 测试环境：调用方按「没有版本号」处理。
    }
    return '';
  }

  /// 确保已安装。
  ///
  /// 失败**不抛**：返回 ok=false 并给出原因，调用方（main.dart）只记日志，
  /// 绝不影响 App 启动。
  Future<PythonInstallResult> ensureInstalled({bool force = false}) async {
    final abi = abiOverride ?? currentAbi();
    final assetName = assetNameForAbi(abi);
    if (assetName.isEmpty) {
      return PythonInstallResult(
        ok: false,
        installDir: installDir,
        reason: '当前 ABI（$abi）没有内置 Python 产物（只提供 arm64-v8a 与 x86_64）',
      );
    }
    if (!force && await isInstalled(assetName)) {
      // 已装但 wrapper 缺失（例如 App 升级后新增）：补一次，不起眼但省事。
      final wrote = _writeWrappers();
      _makeExecutableEverywhere();
      return PythonInstallResult(
        ok: true,
        installDir: installDir,
        reason: wrote > 0 ? '补写了 $wrote 个 wrapper' : '',
        installedFiles: _countFiles(installDir),
      );
    }
    try {
      final data = await _bundle.load(assetName);
      final bytes = data.buffer.asUint8List(
          data.offsetInBytes, data.lengthInBytes);
      final stats = extractPythonZipBytes(bytes, installDir);
      if (stats.files > 0) {
        await File(_markerPath).writeAsString(await fingerprint(assetName));
        _writeWrappers();
        _makeExecutableEverywhere();
      }
      return PythonInstallResult(
        ok: stats.files > 0,
        installDir: installDir,
        reason: stats.files > 0 ? '' : 'zip 里没有可解压的文件',
        installedFiles: stats.files,
        bytes: stats.bytes,
      );
    } catch (e) {
      return PythonInstallResult(
        ok: false,
        installDir: installDir,
        reason: '解压失败：$e',
      );
    }
  }

  /// 在 [binDir] 写 python3 / python 两个 wrapper，并返回写入个数。
  ///
  /// 形态与 pwsh 的 PATH shim 一致：
  ///   #!/system/bin/sh
  ///   export LD_LIBRARY_PATH=`<python>/lib`
  ///   exec `<python>/bin/python3` "$@"
  /// 为什么不用符号链接指向 python3：Dart 解压不保留 0755，链接过去也没法执行；
  /// 由 /system/bin/sh 解释 wrapper 就不需要可执行位在 Python 侧，只需 readable。
  int _writeWrappers() {
    var wrote = 0;
    try {
      final dir = Directory(binDir);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      // wrapper 三行：解释器、库搜索路径、经 **linker64** 加载真正的解释器。
      //
      // 为什么不能直接 `exec <python>/bin/python3`：Android untrusted_app 禁止 execve
      // App 私有目录里的文件（1.9.30 实测 avc: denied { execute_no_trans } path=".../dsh/bin/python3"）。
      // 而 /system/bin/linker64 在系统目录（允许 exec），它是 ELF 解释器，
      // `linker64 <app>/python/bin/python3 reps` 会直接跳进 Python 入口 —— 这条路径在
      // App 域里实测可跑；同样由 /system/bin/sh 解释 wrapper 本身。
      final script = '#!/system/bin/sh\n'
          'export LD_LIBRARY_PATH="$installDir/lib"\n'
          'exec /system/bin/linker64 "$installDir/bin/python3" "\$@"\n';
      for (final name in const ['python3', 'python']) {
        final f = File('$binDir/$name');
        // 已存在且内容一致就不重写（避免每次启动都碰磁盘）。
        if (f.existsSync() && f.readAsStringSync() == script) continue;
        f.writeAsStringSync(script);
        wrote++;
      }
    } catch (_) {
      // wrapper 写不进去不影响解压结果；PATH 上没有 python 而已。
    }
    return wrote;
  }

  /// 给需要执行的文件补 0755：`<python>/bin/python3`、所有 `.so`（linker 打开共享库不要求可执行位，
  /// 但官方包保留执行位更贴近上游），以及 `<bin>/python3`、`<bin>/python` 两个 wrapper。
  ///
  /// **旧注释说的「Android 里不能 chmod」是错的**：1.9.30 实测 `/system/bin/chmod 755` 对 App
  /// 私有目录里的文件有效。Dart 没有公开的 chmod API，所以这里调用系统的 chmod
  /// （绝对路径，不走 PATH —— App 域的 PATH 解析不可靠）；失败只影响「能否直接执行」，
  /// 不影响解压本身，也不会让启动失败。
  ///
  /// 真要直接 exec 私有 ELF 仍会被 SELinux 拒（见 wrapper 注释），可执行位是为了：
  ///   1) linker64 加载时不因权限位报错；
  ///   2) 用户在 adb/root 侧手工排查时工具链行为正常。
  void _makeExecutableEverywhere() {
    try {
      final py = '$installDir/bin/python3';
      if (File(py).existsSync()) _chmod755(py);
      for (final name in const ['python3', 'python']) {
        final w = '$binDir/$name';
        if (File(w).existsSync()) _chmod755(w);
      }
    } catch (_) {
      // 尽力而为。
    }
  }

  /// 用系统 chmod 设置 0755；进程启动失败（如非 Android）时静默忽略。
  static void _chmod755(String path) {
    try {
      final r = Process.runSync('/system/bin/chmod', ['755', path]);
      if (r.exitCode != 0) {
        debugPrint('[python] chmod 755 $path 失败（exit ${r.exitCode}）');
      }
    } catch (e) {
      debugPrint('[python] chmod 不可用（$e），跳过 $path');
    }
  }
  int _countFiles(String dir) {
    final d = Directory(dir);
    if (!d.existsSync()) return 0;
    return d.listSync(recursive: true).whereType<File>().length;
  }

  /// 解析 manifest.json 里每个 ABI 的 {file, bytes, sha256}。
  static Map<String, ManifestEntry> _parseManifest(String raw) {
    final out = <String, ManifestEntry>{};
    try {
      final obj = jsonDecode(raw);
      final assets = obj is Map ? obj['assets'] : null;
      if (assets is Map) {
        for (final k in assets.keys) {
          final v = assets[k];
          if (v is Map) {
            out['$k'] = ManifestEntry(
              file: '${v['file'] ?? ''}',
              bytes: v['bytes'] is int ? v['bytes'] as int : 0,
              sha256: '${v['sha256'] ?? ''}',
            );
          }
        }
      }
    } catch (_) {
      // 坏 manifest 当作没有：退回「只比资产名」。
    }
    return out;
  }
}

/// manifest 里的一条资产记录。
class ManifestEntry {
  const ManifestEntry({required this.file, required this.bytes, required this.sha256});
  final String file;
  final int bytes;
  final String sha256;
}

/// 解 Python 包：条目不剥目录前缀（我们的 zip 直接把 bin/、lib/ 放在根上）。
///
/// 与 pwsh 的 [extractZipBytes] 唯一的区别就是不做 stripFirstSegment，
/// 所以复用同一个 [ZipReader]，只在这里重写一遍循环。
ZipExtractStats extractPythonZipBytes(List<int> zip, String targetDir) {
  final reader = ZipReader(zip);
  final stats = ZipExtractStats();
  Directory(targetDir).createSync(recursive: true);
  for (final entry in reader.entries) {
    final name = entry.name;
    if (name.isEmpty || name == 'VERSION') continue;
    final outPath = '$targetDir/$name';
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

/// 用 load + utf8 解码读文本资产：`AssetBundle.loadString` 不是所有 SDK 版本的
/// 稳定 API（1.9.29 的 Flutter 上 CachingAssetBundle 里没有同名成员），
/// 而 `load()` 一直是核心接口。
Future<String> _loadString(AssetBundle bundle, String key) async {
  final data = await bundle.load(key);
  return utf8.decode(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
}

/// 把安装结果打一行日志（main.dart 用；与 logPwshInstall 同形）。
void logPythonInstall(PythonInstallResult r) {
  debugPrint('[python] $r');
}
