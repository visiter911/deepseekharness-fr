import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/scheduler.dart';

import 'dsh/boot_mode.dart';
import 'dsh/native_kernel.dart';
import 'dsh/paths.dart';
import 'dsh/python_install.dart';
import 'dsh/pwsh_install.dart';
import 'dsh/theme.dart';
import 'ui/chat_page.dart';

/// 应用入口。
///
/// 启动参数通过 `--dart-define` 传入（见 README）：
///   flutter run --dart-define=DSH_BASE_URL=http://127.0.0.1:18099 --dart-define=DSH_TOKEN=xxx
///
/// 也可以直接在 Run 配置里改 [_defaultBaseUrl] 与 [_defaultToken] 的默认值。
const String _envBaseUrl = String.fromEnvironment('DSH_BASE_URL');
const String _envToken = String.fromEnvironment('DSH_TOKEN');

/// 远程内核模式的默认地址（仅在 `--dart-define=DSH_REMOTE=1` 时才用得上）。
///
/// 内置内核模式（默认）完全不读它：真正的地址来自内核 Start 返回的端口。
/// 这里留空表示「远程模式也必须显式给地址」，避免把调试用的回环地址
/// 打进正式包（aapt 里能看到 DSH_BASE_URL 这类字面量）。
const String _defaultBaseUrl = '';

/// 帧耗时采样开关：`--dart-define=DSH_FRAME_PROBE=1`。
/// 默认关闭，不影响正式包。
///
/// 注意用 `isNotEmpty` 而不是 `bool.fromEnvironment`：后者只认 "true"/"false"，
/// 传 "1" 会静默返回 false（已经踩过一次，采样器根本没装上）。
const String _frameProbeFlag = String.fromEnvironment('DSH_FRAME_PROBE');
const bool _frameProbe = _frameProbeFlag == '1' || _frameProbeFlag == 'true';

/// 是否使用「内置内核」模式。
///
/// 默认开启：C++ 内核在本进程里 Listen 127.0.0.1，Dart 直连回环。
/// 传 `--dart-define=DSH_REMOTE=1` 可以切回「连远程内核」模式（调试用）。
const String _remoteFlag = String.fromEnvironment('DSH_REMOTE');

/// 内置内核的模型网关**不设默认值**。
///
/// 之前这里写了 `http://127.0.0.1:18080` 与一个具体模型 id，那是本机调试环境；
/// 打进 APK 后别人装上去，网关指向他自己手机上的 18080，什么也没有。
/// 现在一律留空，由首次启动的引导页（或设置 → 模型）填写。
///
/// 调试时仍可用 `--dart-define` 临时指定，但那只是开发便利，
/// 正式构建不许带。
const String _llmBaseUrl = String.fromEnvironment('DSH_LLM_BASE_URL');
const String _llmModel = String.fromEnvironment('DSH_LLM_MODEL');

/// 进程内内核句柄；null 表示没起来（回退远程模式）。
///
/// 必须持有到进程结束：一旦释放，C 侧 server 会被停掉，界面立刻断线。
/// ignore: unused_element -- 只为持有生命周期，不做其它引用。
DshKernel? _kernel;

void main() async {
  // SchedulerBinding.instance 在 runApp 之前是 null，
  // 必须先把 binding 建起来，否则采样器直接抛 Null check。
  WidgetsFlutterBinding.ensureInitialized();
  if (_frameProbe) _installFrameProbe();

  String baseUrl = _envBaseUrl.isEmpty ? _defaultBaseUrl : _envBaseUrl;
  String token = _envToken;

  // iOS 上没有内置 C++ 内核与 pwsh/python 资产：强制远程模式（见 boot_mode.dart）。
  final BootMode mode = resolveBootMode(
    flag: _remoteFlag,
    isIOS: defaultTargetPlatform == TargetPlatform.iOS,
  );
  debugPrint('[boot] ${mode.reason} (remote=${mode.useRemoteKernel})');

  if (!mode.useRemoteKernel) {
    // 内核数据放内部私有目录（卸载才删）；默认工作区放外部私有目录
    // （/sdcard/Android/data/<pkg>/files/dsh/workspace，文件管理器可见、
    // 免运行时权限）。外部存储不可用时回落到内部目录。
    final root = await DshPaths.appSupportDir();
    // 内置 PowerShell 7：把 assets/pwsh/pwsh-bionic-<abi>.zip 解压到 <home>/pwsh。
    // 放在起内核**之前**：内核的 PwshHosted 会在第一次调用时探测这个目录，
    // 先解压就能让第一条 pwsh 命令直接可用，不必等一次失败再重试。
    // 失败不阻塞启动（日志里留一句，用户可以在 设置 → PowerShell 里看到原因）。
    try {
      final installer = PwshInstaller(homeDir: root);
      final installed = await installer.ensureInstalled();
      logPwshInstall(installed);
    } catch (e) {
      debugPrint('[pwsh] install exception: $e');
    }
    // 内置 CPython 3.14 基础包：解压到 <home>/python，并在 <home>/bin 写 python3/python
    // wrapper（内核 pwsh_hosted.cc 会把 <home>/bin 前置进 PATH，pwsh 与 shell 工具都能用）。
    // 与 pwsh 同一条原则：失败只记日志，绝不影响启动。
    try {
      final py = PythonInstaller(homeDir: root);
      final pyInstalled = await py.ensureInstalled();
      logPythonInstall(pyInstalled);
    } catch (e) {
      debugPrint('[python] install exception: $e');
    }
    final external = await DshPaths.externalFilesDir();
    final workspaceRoot = external != null
        ? '$external/workspace'
        : '$root/workspace';
    final started = _startNativeKernel(root, workspaceRoot);
    if (started != null) {
      baseUrl = started.$1;
      token = started.$2;
    } else {
      debugPrint('[kernel] native kernel unavailable, falling back to remote');
    }
  }

  // 远程模式必须显式给地址与令牌：空 baseUrl 会让 DshClient 在第一次请求时抛出
  // SocketException，界面停在「正在连接」且没有任何提示。这里提前拦下并显示说明页。
  final String? endpointProblem = mode.useRemoteKernel
      ? validateRemoteEndpoint(baseUrl: baseUrl, token: token)
      : null;
  if (endpointProblem != null) {
    debugPrint('[boot] $endpointProblem');
    runApp(DshApp(baseUrl: baseUrl, token: token, startupError: endpointProblem));
    return;
  }

  runApp(DshApp(baseUrl: baseUrl, token: token));
}

/// 起内置内核，返回 (baseUrl, token)；失败返回 null。
(String, String)? _startNativeKernel(String root, String workspaceRoot) {
  try {
    final kernel = DshKernel.create(
      homeDir: root,
      bindHost: '127.0.0.1',
      bindPort: 0, // 由 OS 分配，避免与其它进程冲突
    );
    if (kernel == null) return null;
    final err = kernel.start(
      homeDir: root,
      // 会话默认 cwd 与默认工作区用同一个目录。
      cwd: workspaceRoot,
      llmBaseUrl: _llmBaseUrl,
      llmModel: _llmModel,
      defaultWorkspaceRoot: workspaceRoot,
    );
    if (err != null) {
      debugPrint('[kernel] start failed: $err');
      kernel.dispose();
      return null;
    }
    final port = kernel.port;
    final token = kernel.token;
    if (port == 0 || token.isEmpty) {
      debugPrint('[kernel] started but port/token invalid (port=$port)');
      kernel.dispose();
      return null;
    }
    // 只赋值不读取：这是有意为之的生命周期锚点。
    // ignore: unused_local_variable
    _kernel = kernel;
    debugPrint('[kernel] listening on 127.0.0.1:$port');
    return ('http://127.0.0.1:$port', token);
  } catch (e) {
    debugPrint('[kernel] exception: $e');
    return null;
  }
}

/// 每 120 帧打一行 build/raster 的分位数到 logcat。
///
/// 用途：卡顿是「感觉」还是「事实」需要数字。Flutter 自己渲染，
/// `dumpsys gfxinfo` 抓不到它的帧（实测 Total frames rendered 恒为 0），
/// 所以只能用 SchedulerBinding 的帧回调自己统计。
void _installFrameProbe() {
  debugPrint('[frame] probe installed');
  final builds = <double>[];
  final rasters = <double>[];
  SchedulerBinding.instance.addTimingsCallback((timings) {
    for (final t in timings) {
      builds.add(t.buildDuration.inMicroseconds / 1000.0);
      rasters.add(t.rasterDuration.inMicroseconds / 1000.0);
    }
    if (builds.length < 60) return;
    double pct(List<double> v, double q) {
      final s = [...v]..sort();
      return s[((s.length - 1) * q).round()];
    }

    final over = rasters.where((r) => r > 16.7).length;
    debugPrint('[frame] n=${builds.length} '
        'build p50=${pct(builds, 0.5).toStringAsFixed(2)} '
        'p95=${pct(builds, 0.95).toStringAsFixed(2)} '
        'raster p50=${pct(rasters, 0.5).toStringAsFixed(2)} '
        'p95=${pct(rasters, 0.95).toStringAsFixed(2)} '
        'over16.7=${(100 * over / rasters.length).toStringAsFixed(1)}%');
    builds.clear();
    rasters.clear();
  });
}

/// 全局外观模式。设置页改 `general.theme` 时通过它即时生效。
///
/// 原版把外观放在 `ui-theme` 的设置项里（`ui-theme/src/theme-settings.ts:9`），
/// 改了立刻重绘，不需要重启。早期版本写死 `ThemeMode.system`，
/// 设置页能改但界面不动（踩过）。
final ValueNotifier<ThemeMode> dshThemeMode =
    ValueNotifier<ThemeMode>(ThemeMode.system);

class DshApp extends StatelessWidget {
  const DshApp({
    super.key,
    required this.baseUrl,
    required this.token,
    this.startupError,
  });

  final String baseUrl;
  final String token;

  /// 非空 = 启动配置有问题（例如远程模式缺 baseUrl/token）：显示说明页而不是建客户端。
  final String? startupError;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: dshThemeMode,
      builder: (context, mode, _) {
        return MaterialApp(
          title: 'DSH',
          debugShowCheckedModeBanner: false,
          theme: buildDshTheme(Brightness.light),
          darkTheme: buildDshTheme(Brightness.dark),
          themeMode: mode,
          home: startupError == null
              ? ChatPage(baseUrl: baseUrl, token: token)
              : _StartupErrorPage(message: startupError!),
        );
      },
    );
  }
}

/// 启动配置错误页（纯展示，不建网络客户端）。
///
/// 不用对话框：启动阶段还没有 Navigator，关掉对话框后 App 就是空壳。
class _StartupErrorPage extends StatelessWidget {
  const _StartupErrorPage({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text('无法启动远程模式', style: theme.textTheme.titleLarge),
              const SizedBox(height: 12),
              SelectableText(message, style: theme.textTheme.bodyMedium),
              const SizedBox(height: 12),
              Text(
                '示例：flutter run --dart-define=DSH_BASE_URL=http://<电脑IP>:<端口> --dart-define=DSH_TOKEN=<ticket>',
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
