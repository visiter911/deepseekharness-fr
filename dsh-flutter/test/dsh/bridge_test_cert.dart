/// 测试用自签证书与配对私钥（CN=dsh-lan-bridge），**运行期生成**。
///
/// 原实现把证书与私钥写死在源码里（私钥材料不应进公开源码）。
/// 这里改为在测试进程启动时用 `openssl` 现生成一对，语义等价：
/// 仍是「CN=dsh-lan-bridge 的自签证书 + 配对私钥」，仍然用 `caFile` 钉扎
/// 来验证证书校验路径，只是材料不再写死。
///
/// * [kTestSecurityContext] —— 假 bridge 服务端用的上下文（证书与私钥成对）。
/// * [kTestCertPem] / [kAltCertPem] —— 分别写入「正确 / 错误」两份 CA 文件；
///   [kAltCertPem] 是**同 CN 的另一把钥匙**，用于「CA 文件对不上 → 握手失败」用例。
///
/// 只用于本地假 bridge；不是任何环境的信任根。
library;

import 'dart:convert';
import 'dart:io';

/// 正确的那对证书的 PEM（供 `caFile` 钉扎）。
String get kTestCertPem => _pair(_TestPair.primary).certPem;

/// 同 CN 的另一张证书的 PEM（供「对不上」的负例）。
String get kAltCertPem => _pair(_TestPair.alternate).certPem;

/// 假 bridge 服务端的 TLS 上下文（证书与私钥由同一对生成，必然匹配）。
SecurityContext kTestSecurityContext() => _pair(_TestPair.primary).context;

enum _TestPair { primary, alternate }

class _GeneratedPair {
  _GeneratedPair(this.certPem, this.keyPath) {
    context = SecurityContext(withTrustedRoots: false)
      ..useCertificateChainBytes(utf8.encode(certPem))
      ..usePrivateKey(keyPath);
  }

  final String certPem;
  final String keyPath;
  late final SecurityContext context;
}

Directory? _pairDir;
final Map<_TestPair, _GeneratedPair> _pairs = <_TestPair, _GeneratedPair>{};
/// 生成一对「CN=dsh-lan-bridge 自签证书 + 配对私钥」。
///
/// 为什么不用 .NET：Windows PowerShell 5.1 上 `ExportCertificatePem`/`ConvertToPem`
/// 都不存在（实测），所以这里用 openssl——Windows 上一般随 Git 一起装好。
/// 依次尝试：PATH 上的 openssl → Git for Windows 自带 → `$FLUTTER_ROOT` 附近。
/// 全部找不到时**直接抛错**（不静默降级成「没有证书」）。
_GeneratedPair _pair(_TestPair which) {
  final cached = _pairs[which];
  if (cached != null) return cached;
  final dir = _pairDir ??= Directory.systemTemp.createTempSync('dsh-test-cert');
  final stem = '${dir.path}/${which.name}';
  final certPath = '$stem.pem';
  final keyPath = '$stem.key';
  final openssl = _findOpenSSL();
  final r = Process.runSync(openssl, <String>[
    'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
    '-keyout', keyPath, '-out', certPath, '-days', '10',
    '-subj', '/CN=dsh-lan-bridge',
  ]);
  if (r.exitCode != 0) {
    throw StateError('openssl failed (${r.exitCode}): ${r.stderr}');
  }
  final pair = _GeneratedPair(File(certPath).readAsStringSync(), keyPath);
  _pairs[which] = pair;
  return pair;
}

/// 找一个可用的 openssl 可执行文件；找不到抛错。
String _findOpenSSL() {
  final candidates = <String>[
    'openssl',
    if (Platform.isWindows) r'C:\Program Files\Git\usr\bin\openssl.exe',
    if (Platform.isWindows) r'C:\Program Files\Git\ucrt64\bin\openssl.exe',
  ];
  for (final c in candidates) {
    try {
      final r = Process.runSync(c, <String>['version'], runInShell: !c.contains(r'\'));
      if (r.exitCode == 0) return c;
    } on ProcessException {
      continue;
    }
  }
  throw StateError('openssl not found (needed to generate the test TLS certificate); '
      'install Git for Windows or put openssl on PATH');
}
