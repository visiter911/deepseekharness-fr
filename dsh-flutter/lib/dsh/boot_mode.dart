/// 启动模式决策（纯函数，便于单测；不依赖任何平台通道）。
///
/// 背景：内置内核（C++ `libdsh_core`）与内置 PowerShell / CPython 都只有 Android 侧
/// 的资产（`android/app/src/main/jniLibs` 与 `assets/pwsh|python`）。iOS 上没有这些
/// 东西，所以 iOS **必须**走远程模式，否则 `DshKernel.create` 会失败、
/// `PwshInstaller/PythonInstaller` 会在不存在的资产路径上空转甚至抛异常。
///
/// 保留显式覆盖：`--dart-define=DSH_REMOTE=1` 在 **Android** 上切远程（调试用）。
/// **iOS 没有`DSH_REMOTE=0` 的退路**：实现上 iOS 一律远程（详见 [resolveBootMode]）。
/// 若将来 iOS 真的打进内置内核，需要改的是 [resolveBootMode] 本身，而不是靠 flag。
library;

/// 远程模式开关的解析结果。
class BootMode {
  const BootMode({required this.useRemoteKernel, required this.reason});

  /// true = 连远程内核（不跑 pwsh/python 安装，不起 C++ 内核）。
  final bool useRemoteKernel;

  /// 为什么是这个结果（写进启动日志，便于排障）。
  final String reason;

  @override
  String toString() =>
      'BootMode(useRemoteKernel=$useRemoteKernel, reason="$reason")';
}

/// 解析启动模式。
///
/// [flag] 是 `String.fromEnvironment('DSH_REMOTE')` 的原始值（未定义时为 ''）。
/// [isIOS] 只由调用方传入（`defaultTargetPlatform == TargetPlatform.iOS`），
/// 这样本函数可以在纯 Dart 单测里跑，不需要真机。
///
/// 规则（顺序即优先级）：
///   1. 显式 `DSH_REMOTE=1/true` → 远程（任何平台）；
///   2. 显式 `DSH_REMOTE=0/false` → **内置**（仅 iOS 之外有意义，见下）；
///   3. iOS → 远程（强制，没有内置内核）；
///   4. 其它 → 内置（Android 默认）。
///
/// 注意第 2 条（与顶部注释一致）：iOS 上写 `DSH_REMOTE=0` 也**不会**去跑安装器/内核——
/// 线上没有资产，跑了只会失败。所以 iOS 的「内置」请求**一律降级为远程**并在日志说明原因，
/// 不存在「iOS 强行内置」的口径。
BootMode resolveBootMode({required String flag, required bool isIOS}) {
  final String v = flag.trim().toLowerCase();
  final bool explicitRemote = v == '1' || v == 'true';
  final bool explicitLocal = v == '0' || v == 'false';

  if (explicitRemote) {
    return const BootMode(
      useRemoteKernel: true,
      reason: 'DSH_REMOTE 显式要求远程',
    );
  }
  if (isIOS) {
    return BootMode(
      useRemoteKernel: true,
      reason: explicitLocal
          ? 'iOS 无内置 C++ 内核/资产，DSH_REMOTE=0 已降级为远程'
          : 'iOS 无内置 C++ 内核，强制远程模式',
    );
  }
  return const BootMode(
    useRemoteKernel: false,
    reason: '默认内置内核（Android）',
  );
}

/// 远程模式的地址/令牌检查。
///
/// 返回 null 表示可用；否则返回给用户看的错误文案。
///
/// 为什么要在启动时就拦：`DshClient` 拿空 baseUrl 会在第一次请求时抛
/// `ArgumentError`/`SocketException`，界面上表现为「转圈后一个问题都没有」，
/// 用户根本不知道该去配什么。
String? validateRemoteEndpoint({required String baseUrl, required String token}) {
  if (baseUrl.trim().isEmpty) {
    // 不写「或在设置里填写」：当前没有 DSH_BASE_URL/TOKEN 的运行时设置页，
    // 这是构建期参数，只能重新构建。指向一个不存在的入口只会让人来回找。
    return '远程模式缺少内核地址：请用 --dart-define=DSH_BASE_URL=http://<电脑>:<端口> 重新构建';
  }
  final Uri? uri = Uri.tryParse(baseUrl.trim());
  if (uri == null || !uri.isScheme('http') && !uri.isScheme('https')) {
    return 'DSH_BASE_URL 不是合法的 http(s) 地址：$baseUrl';
  }
  if (uri.host.isEmpty) {
    return 'DSH_BASE_URL 缺少主机名：$baseUrl';
  }
  if (token.trim().isEmpty) {
    return '远程模式缺少令牌：请用 --dart-define=DSH_TOKEN=<ticket> 重新构建';
  }
  return null;
}