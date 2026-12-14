// SPDX-License-Identifier: Apache-2.0
// test/dsh/pwsh_install_test.dart —— 内置 pwsh 解压安装的单测。
//
// 打的不是真实 27 MB 产物（测试里不该有 27 MB 的 fixture），而是当场构造
// 一个**同样形状**的小 zip：条目带 pwsh-bionic-x64/ 前缀，内容是几个假
// .so/.dll，专门用来验证四件事：
//   [1] 剥前缀：解出来的路径是 <target>/libhostfxr.so，不是 <target>/pwsh-bionic-x64/...
//   [2] 目录条目会建成目录，嵌套路径（Modules/...）会建父目录
//   [3] 版本标记：标记存在且内容一致时 isInstalled=true（不重解）
//   [4] inspectInstalled 能识别缺文件（缺关键件时 installed=false 并列出缺哪个）
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_flutter/dsh/pwsh_install.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 内存里的 AssetBundle：给「读 zip 里的 VERSION」这类测试用。
///
/// 真机走 rootBundle，测试里没有 assets 目录，所以必须注入一个假的。
class _MemoryBundle extends AssetBundle {
  _MemoryBundle(this._files);

  final Map<String, Uint8List> _files;

  @override
  Future<ByteData> load(String key) async {
    final bytes = _files[key];
    if (bytes == null) throw StateError('asset not found: $key');
    return ByteData.view(Uint8List.fromList(bytes).buffer);
  }

  @override
  Future<String> loadString(String key, {bool cache = true}) async =>
      String.fromCharCodes(_files[key] ?? const <int>[]);

  @override
  Future<T> loadStructuredData<T>(
    String key,
    Future<T> Function(String value) parser, {
    bool cache = true,
  }) async =>
      parser(await loadString(key, cache: cache));
}

/// 手搓一个最小 ZIP（stored 方式）。
///
/// 为什么不用 deflate：Dart 侧的 inflate 由 ZLibDecoder 负责，已经由内核侧
/// 的产物验证过（解压后 251 个文件全在）。这里要验证的是**目录遍历与剥前缀**，
/// 用 stored 让 fixture 一目了然。
Uint8List buildStoredZip(List<(String, String)> entries) {
  final out = BytesBuilder();
  final central = BytesBuilder();
  var offset = 0;
  for (final entry in entries) {
    final name = entry.$1;
    final data = Uint8List.fromList(entry.$2.codeUnits);
    final isDir = name.endsWith('/');
    final payload = isDir ? Uint8List(0) : data;
    // ---- local file header ----
    final local = BytesBuilder();
    local.add(_u32(0x04034b50));
    local.add(_u16(20)); // version needed
    local.add(_u16(0)); // flags
    local.add(_u16(0)); // method = stored
    local.add(_u16(0)); // time
    local.add(_u16(0)); // date
    local.add(_u32(payload.length)); // crc（本测试不校验）
    local.add(_u32(payload.length)); // compressed
    local.add(_u32(payload.length)); // uncompressed
    local.add(_u16(name.length));
    local.add(_u16(0)); // extra len
    local.add(name.codeUnits);
    local.add(payload);
    final localBytes = local.toBytes();
    out.add(localBytes);
    // ---- central directory entry ----
    central.add(_u32(0x02014b50));
    central.add(_u16(20));
    central.add(_u16(20));
    central.add(_u16(0));
    central.add(_u16(0));
    central.add(_u16(0));
    central.add(_u16(0));
    central.add(_u32(payload.length));
    central.add(_u32(payload.length));
    central.add(_u32(payload.length));
    central.add(_u16(name.length));
    central.add(_u16(0));
    central.add(_u16(0));
    central.add(_u16(0));
    central.add(_u16(0));
    central.add(_u32(isDir ? 0x10 : 0)); // external attrs：dir 位
    central.add(_u32(offset));
    central.add(name.codeUnits);
    offset += localBytes.length;
  }
  final centralBytes = central.toBytes();
  final cdStart = out.length;
  out.add(centralBytes);
  // ---- EOCD ----
  out.add(_u32(0x06054b50));
  out.add(_u16(0));
  out.add(_u16(0));
  out.add(_u16(entries.length));
  out.add(_u16(entries.length));
  out.add(_u32(centralBytes.length));
  out.add(_u32(cdStart));
  out.add(_u16(0));
  return out.toBytes();
}

Uint8List _u16(int v) => Uint8List.fromList(<int>[v & 0xFF, (v >> 8) & 0xFF]);

Uint8List _u32(int v) => Uint8List.fromList(<int>[
      v & 0xFF,
      (v >> 8) & 0xFF,
      (v >> 16) & 0xFF,
      (v >> 24) & 0xFF,
    ]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('剥掉 zip 的目录前缀，嵌套路径自动建父目录', () {
    final zip = buildStoredZip(<(String, String)>[
      ('pwsh-bionic-x64/', ''),
      ('pwsh-bionic-x64/libhostfxr.so', 'elf-hostfxr'),
      ('pwsh-bionic-x64/libcoreclr.so', 'elf-coreclr'),
      ('pwsh-bionic-x64/_pwsh_host.dll', 'mz-managed'),
      ('pwsh-bionic-x64/Modules/Microsoft.PowerShell.Management/'
          'Microsoft.PowerShell.Management.psd1', '@{}'),
    ]);

    final dir = Directory.systemTemp.createTempSync('pwsh_install_test_');
    try {
      final target = '${dir.path}/pwsh';
      final stats = extractZipBytes(zip, target);
      // 5 条条目里第一条是目录（pwsh-bionic-x64/），所以文件数是 4。
      expect(stats.files, 4);
      expect(stats.bytes, greaterThan(0));
      // 剥前缀后顶层就是 libhostfxr.so。
      expect(File('$target/libhostfxr.so').existsSync(), isTrue);
      expect(File('$target/_pwsh_host.dll').existsSync(), isTrue);
      // 前缀目录本身**不该**留下（strip 后条目名是空的，直接跳过）。
      expect(Directory('$target/pwsh-bionic-x64').existsSync(), isFalse);
      // 嵌套路径的父目录被自动创建。
      expect(
          Directory('$target/Modules/Microsoft.PowerShell.Management')
              .existsSync(),
          isTrue);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  test('buildStoredZip 产出的字节是合法 ZIP（能被 ZipReader 读回）', () {
    final zip = buildStoredZip(<(String, String)>[
      ('pwsh-bionic-x64/a.txt', 'hello'),
      ('pwsh-bionic-x64/b/c.txt', 'world'),
    ]);
    final reader = ZipReader(zip);
    expect(reader.entries.length, 2);
    expect(reader.entries[0].name, 'pwsh-bionic-x64/a.txt');
    expect(reader.read(reader.entries[1]).length, 5);
  });

  test('inspectInstalled：缺关键文件时 installed=false 并列出缺哪个', () {
    final dir = Directory.systemTemp.createTempSync('pwsh_inspect_test_');
    try {
      final target = '${dir.path}/pwsh';
      Directory(target).createSync(recursive: true);
      File('$target/libhostfxr.so').writeAsStringSync('x');
      final info = inspectInstalled(dir.path);
      expect(info['installed'], isFalse);
      final missing = info['missing']! as List<String>;
      expect(missing.contains('libcoreclr.so'), isTrue);
      // 补齐其余必备件后应当变成 installed=true。
      for (final name in <String>[
        'libcoreclr.so',
        '_pwsh_host.dll',
        'libssl.so',
        'libpsl-native.so',
        'Modules/Microsoft.PowerShell.Management/'
            'Microsoft.PowerShell.Management.psd1',
      ]) {
        final f = File('$target/$name');
        f.parent.createSync(recursive: true);
        f.writeAsStringSync('x');
      }
      final info2 = inspectInstalled(dir.path);
      expect(info2['installed'], isTrue);
      expect(info2['files'], 6);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  test('ABI -> 资源名映射：只有 arm64/x86_64 有产物', () {
    expect(PwshInstaller.assetNameForAbi('arm64-v8a'),
        'assets/pwsh/pwsh-bionic-arm64.zip');
    expect(PwshInstaller.assetNameForAbi('x86_64'),
        'assets/pwsh/pwsh-bionic-x64.zip');
    expect(PwshInstaller.assetNameForAbi('armeabi-v7a'), isEmpty);
    expect(PwshInstaller.assetNameForAbi('x86'), isEmpty);
  });

  test('版本标记：内容一致才算已安装（模拟 APK 升级换 zip）', () async {
    final dir = Directory.systemTemp.createTempSync('pwsh_marker_test_');
    try {
      const versionInZip = 'v-test-1';
      final zipWithVersion = buildStoredZip(<(String, String)>[
        ('pwsh-bionic-x64/', ''),
        ('pwsh-bionic-x64/_pwsh_host.dll', 'dll'),
        ('pwsh-bionic-x64/VERSION', versionInZip),
      ]);
      final withVersionedBundle = PwshInstaller(
        homeDir: dir.path,
        bundle: _MemoryBundle(<String, Uint8List>{
          'assets/pwsh/pwsh-bionic-x64.zip': zipWithVersion,
        }),
      );
      final installer = withVersionedBundle;
      final marker = File('${dir.path}/pwsh.installed');
      expect(marker.existsSync(), isFalse);
      expect(
          await installer.isInstalled('assets/pwsh/pwsh-bionic-x64.zip'), isFalse);
      marker.writeAsStringSync('assets/pwsh/pwsh-bionic-arm64.zip');
      expect(
          await installer.isInstalled('assets/pwsh/pwsh-bionic-x64.zip'), isFalse);
      marker.writeAsStringSync('assets/pwsh/pwsh-bionic-x64.zip');
      // 标记对上了，但装好的目录里没有 VERSION 文件 —— 这是「老版本装的」
      // 那种状态，必须重解（否则换了宿主也永远用不上新的）。
      expect(
          await installer.isInstalled('assets/pwsh/pwsh-bionic-x64.zip'), isFalse);
      // 补上 VERSION 且与 zip 里的一致，才算真的已安装。
      Directory('${dir.path}/pwsh').createSync(recursive: true);
      File('${dir.path}/pwsh/VERSION').writeAsStringSync(versionInZip);
      expect(
          await installer.isInstalled('assets/pwsh/pwsh-bionic-x64.zip'), isTrue);
      // 版本变了（相当于重建了宿主）：又要重解。
      File('${dir.path}/pwsh/VERSION').writeAsStringSync('old-version');
      expect(
          await installer.isInstalled('assets/pwsh/pwsh-bionic-x64.zip'), isFalse);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });
}
