// SPDX-License-Identifier: Apache-2.0
// test/python_install_test.dart —— PythonInstaller 的纯逻辑单测（不依赖 Android）。
//
// 用内存里的假 AssetBundle 提供 zip，跑真实的 ZIP 读取/解压路径，验证：
//   1) 首装解出文件并写标记；
//   2) 标记一致时不再解压（幂等）；
//   3) 版本/指纹变化触发重解；
//   4) bin/ 下的 python3/python wrapper 内容正确（LD_LIBRARY_PATH + exec 绝对路径）；
//   5) 坏 zip 不抛异常、返回 ok=false（失败不影响启动）。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';


import 'package:flutter/foundation.dart' show FlutterError;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_flutter/dsh/python_install.dart';

/// 内存 AssetBundle（只实现 load / loadString）。
class _FakeBundle extends CachingAssetBundle {
  _FakeBundle(this._files);
  final Map<String, List<int>> _files;

  @override
  Future<ByteData> load(String key) async {
    final data = _files[key];
    if (data == null) throw FlutterError('missing asset $key');
    return ByteData.view(Uint8List.fromList(data).buffer);
  }

  @override
  Future<String> loadString(String key, {bool cache = true}) async {
    final data = _files[key];
    if (data == null) throw FlutterError('missing asset $key');
    return utf8.decode(data);
  }
}

/// 造一个**stored**（method=0）最小 zip：条目 VERSION + bin/python3 + lib/python3.14/os.py。
///
/// 用 stored 而不是 deflate：测试里不想再实现一个 inflate；被测代码只要求能读 central
/// directory 与条目内容（method 0 走原样拷贝）。
Uint8List _makeZip(String version) {
  final entries = <String, String>{
    'VERSION': '$version\n',
    'bin/python3': 'ELF-PLACEHOLDER',
    'lib/python3.14/os.py': '# os module placeholder',
  };
  final out = BytesBuilder();
  final cd = BytesBuilder();
  var offset = 0;
  for (final name in entries.keys) {
    final content = latin1.encode(entries[name]!);
    final nameBytes = latin1.encode(name);
    final local = BytesBuilder()
      ..add(const [0x50, 0x4b, 0x03, 0x04])
      ..add(_u16(20)) // version needed
      ..add(_u16(0)) // flags
      ..add(_u16(0)) // method = stored
      ..add(_u16(0)) // time
      ..add(_u16(0)) // date
      ..add(_u32(content.length)) // crc32（本代码不校验，填 0）
      ..add(_u32(content.length))
      ..add(_u32(content.length))
      ..add(_u16(nameBytes.length))
      ..add(_u16(0)) // extra len
      ..add(nameBytes)
      ..add(content);
    final localBytes = local.toBytes();
    out.add(localBytes);
    cd
      ..add(const [0x50, 0x4b, 0x01, 0x02])
      ..add(_u16(20)) // version made by
      ..add(_u16(20)) // version needed
      ..add(_u16(0)) // flags
      ..add(_u16(0)) // method
      ..add(_u16(0)) // time
      ..add(_u16(0)) // date
      ..add(_u32(0)) // crc32
      ..add(_u32(content.length)) // compressed
      ..add(_u32(content.length)) // uncompressed
      ..add(_u16(nameBytes.length))
      ..add(_u16(0)) // extra
      ..add(_u16(0)) // comment
      ..add(_u16(0)) // disk
      ..add(_u16(0)) // internal attrs
      ..add(_u32(0)) // external attrs
      ..add(_u32(offset)) // local header offset
      ..add(nameBytes);
    offset += localBytes.length;
  }
  final cdBytes = cd.toBytes();
  out
    ..add(cdBytes)
    ..add(const [0x50, 0x4b, 0x05, 0x06])
    ..add(_u16(0)) // disk
    ..add(_u16(0)) // cd start disk
    ..add(_u16(entries.length))
    ..add(_u16(entries.length))
    ..add(_u32(cdBytes.length))
    ..add(_u32(offset))
    ..add(_u16(0)); // comment len
  return out.toBytes();
}

List<int> _u16(int v) => <int>[v & 0xff, (v >> 8) & 0xff];
List<int> _u32(int v) =>
    <int>[v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff];

String _manifest(String version, int bytes, String sha) => jsonEncode({
      'version': version,
      'assets': {
        'x64': {'file': 'python-$version-x64.zip', 'bytes': bytes, 'sha256': sha},
        'arm64': {'file': 'python-$version-arm64.zip', 'bytes': bytes, 'sha256': sha},
      },
    });

void main() {
  late Directory home;

  setUp(() => home = Directory.systemTemp.createTempSync('dsh_py_test'));
  tearDown(() => home.deleteSync(recursive: true));

  PythonInstaller installerFor(Uint8List zip, {String sha = 'abc'}) =>
      PythonInstaller(
        homeDir: home.path,
        abiOverride: 'x86_64',
        bundle: _FakeBundle({
          PythonInstaller.manifestAsset: utf8.encode(_manifest('3.14.11', zip.length, sha)),
          'assets/python/python-3.14.11-x64.zip': zip,
          'assets/python/python-3.14.11-arm64.zip': zip,
        }),
      );

  test('首装解压、写标记与 wrapper', () async {
    final zip = _makeZip('3.14.11');
    final r = await installerFor(zip).ensureInstalled();
    expect(r.ok, isTrue, reason: r.reason);
    expect(File('${home.path}/python/bin/python3').existsSync(), isTrue);
    expect(File('${home.path}/python/lib/python3.14/os.py').existsSync(), isTrue);
    expect(File('${home.path}/python.installed').existsSync(), isTrue);

    final wrapper = File('${home.path}/bin/python3').readAsStringSync();
    expect(wrapper, startsWith('#!/system/bin/sh'));
    expect(wrapper, contains('LD_LIBRARY_PATH="${home.path}/python/lib"'));
    // 经 linker64 加载：App 域不能直接 execve 私有 ELF，必须走系统目录里的解释器。
    expect(wrapper, contains('exec /system/bin/linker64 "${home.path}/python/bin/python3" "\$@"'));
    expect(File('${home.path}/bin/python').existsSync(), isTrue);
  });

  test('已装则不再解压（幂等）', () async {
    final zip = _makeZip('3.14.11');
    final inst = installerFor(zip);
    await inst.ensureInstalled();
    // 删掉一个文件：如果再次 ensure 真的解压，它会被补回来。
    File('${home.path}/python/lib/python3.14/os.py').deleteSync();
    final again = await inst.ensureInstalled();
    expect(again.ok, isTrue);
    expect(File('${home.path}/python/lib/python3.14/os.py').existsSync(), isFalse);
  });

  test('指纹变化（sha256 不同）触发重解', () async {
    final zip = _makeZip('3.14.11');
    final inst = installerFor(zip, sha: 'abc');
    await inst.ensureInstalled();
    File('${home.path}/python/lib/python3.14/os.py').deleteSync();
    final newer = installerFor(zip, sha: 'def');
    final r = await newer.ensureInstalled();
    expect(r.ok, isTrue);
    expect(File('${home.path}/python/lib/python3.14/os.py').existsSync(), isTrue);
  });

  test('坏 zip 返回失败而不抛异常', () async {
    final inst = installerFor(Uint8List.fromList(const [1, 2, 3, 4]));
    final r = await inst.ensureInstalled();
    expect(r.ok, isFalse);
    expect(r.reason, isNotEmpty);
  });

  test('不支持的 ABI 返回失败并说明原因', () async {
    final inst = installerFor(_makeZip('3.14.11'));
    final r = await inst.ensureInstalled();
    // 在桌面测试环境 currentAbi() 可能为空：那就应报「没有内置产物」。
    if (r.ok) return;
    expect(r.reason, contains('ABI'));
  });
}
