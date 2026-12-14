import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/models.dart';
import '../dsh/theme.dart';
import 'motion.dart';
import 'plugin_diagnostics_page.dart';
import 'plugin_registry_picker.dart';

/// 插件安装页：从 npm 或 GitHub 拉一个插件，解包到 `<home>/plugins`。
///
/// 数据面（内核 src/pluginhost/install_rpc.cc）：
///   * plugin/list      扁平空参数
///       -> {plugins:[{id,name,version,entry,source,installedAt,dir}], dir}
///   * plugin/install   扁平 {spec, registry?}
///       -> {id, dir, version, entry, spec}
///   * plugin/uninstall 扁平 {id}
///       -> {id, removed:true}
///
/// 失败分类（内核 Status.code 决定，客户端只负责翻成人话）：
///   gateway/not-found          包不存在（npm 404 / 版本不存在 / github 404）
///   transport/error            网络失败（连接 / TLS / 超时 / 非 404 的 HTTP）
///   parse/error                解包失败（不是 gzip、tar 坏、CRC 不对）
///   gateway/forbidden          路径逃逸被拦截 / id 不能做目录名
///   io/error                   落盘失败
///   gateway/arguments-invalid  spec 写法不对
///
/// 注意「下载 + 解包」不等于「插件可用」：编译成字节码由内核
/// PluginHost::Compile 负责，本页只保证目录与 manifest.json 已就位。
class PluginsInstallPage extends StatefulWidget {
  const PluginsInstallPage({super.key, required this.client});

  final DshClient client;

  @override
  State<PluginsInstallPage> createState() => _PluginsInstallPageState();
}

/// 一处失败：分类标签 + 原文。
///
/// 分类来自内核的 error code，不是靠猜 message 里的关键字——文案会变，code 不会。
class _InstallFailure {
  const _InstallFailure({required this.label, required this.detail});

  final String label;
  final String detail;

  /// 从 DshClient.rpc 抛出的 StateError 里解出 code 与 message。
  ///
  /// client.dart 的格式是 `Bad state: rpc 端点: code message`；
  /// 这里按第一个冒号后的 code 切分，切不出来就整段当 detail。
  factory _InstallFailure.from(Object error) {
    var text = error.toString();
    const statePrefix = 'Bad state: ';
    if (text.startsWith(statePrefix)) text = text.substring(statePrefix.length);
    final rpc = text.indexOf('rpc ');
    if (rpc >= 0) {
      final after = text.indexOf(': ', rpc);
      if (after >= 0) text = text.substring(after + 2);
    }
    const labels = <String, String>{
      'gateway/not-found': '包不存在',
      'transport/error': '网络失败',
      'transport/disconnected': '网络中断',
      'parse/error': '解包失败',
      'gateway/forbidden': '路径逃逸被拦截',
      'io/error': '落盘失败',
      'gateway/arguments-invalid': '参数写法不对',
      'gateway/unsupported': '内核不支持该能力',
      'gateway/internal': '内核内部错误',
    };
    // code 是第一个空格前的 token。
    final space = text.indexOf(' ');
    final code = space < 0 ? text : text.substring(0, space);
    final label = labels[code];
    if (label == null) {
      return _InstallFailure(label: '安装失败', detail: text);
    }
    var detail = space < 0 ? '' : text.substring(space + 1);
    // 内核在 message 前又加了一层中文前缀（「包不存在：」），去重避免重复。
    final colon = detail.indexOf('：');
    if (colon >= 0 && colon <= 12) detail = detail.substring(colon + 1);
    return _InstallFailure(label: label, detail: detail);
  }
}

/// 解析 manifest.inject。
///
/// 内核存的是 JSON 文本（fetch.cc 把 dsh.client.inject 数组 dump 成字符串），
/// 这里也接受直接给数组的形态。解析失败就当「没有依赖」，不抛异常——
/// 诊断字段坏掉不应该让整页崩。
List<String> _parseInject(Object? raw) {
  Object? value = raw;
  if (raw is String) {
    if (raw.trim().isEmpty) return const <String>[];
    try {
      value = jsonDecode(raw);
    } catch (_) {
      return const <String>[];
    }
  }
  if (value is! List) return const <String>[];
  return value
      .map((e) => e.toString())
      .where((e) => e.isNotEmpty)
      .toList(growable: false);
}

/// 取一段错误文本的第一行，用于行上的摘要。
String _firstLine(String text) {
  final i = text.indexOf('\n');
  final line = i < 0 ? text : text.substring(0, i);
  return line.trim().isEmpty ? text.trim() : line.trim();
}

/// 已安装插件的一行。
class _InstalledPlugin {
  const _InstalledPlugin({
    required this.id,
    required this.name,
    required this.version,
    required this.entry,
    required this.source,
    required this.dir,
    required this.installedAt,
    required this.platform,
    required this.inject,
  });

  final String id;
  final String name;
  final String version;
  final String entry;
  final String source;
  final String dir;
  final int installedAt;

  /// package.json 的 dsh.client.platform（原版浏览器插件是 "web"）。可为空。
  final String platform;

  /// dsh.client.inject 声明的注入依赖（原版插件才有）。可为空。
  final List<String> inject;

  /// 原版客户端插件：platform == "web"。
  bool get isStock => platform.toLowerCase() == 'web';

  /// 标题的两段显示：scope 与包名。
  ///
  /// 内核把 npm 名的 '/' 换成 '_'（@scope/name -> @scope_name）。整串在
  /// 320 宽的屏上只能露出十来个字符，标题全是 "@deepseek-ai_dsh-c…"。
  /// 这里**不删 scope**（用户在 npm 上看到的就是完整名），只是把它拆到
  /// 第一行的小灰字里：第一行 "@deepseek-ai/"、第二行 "dsh-client-ui-goal"。
  /// 不是 scoped 包时 scope 为空，标题只有一段。
  String get scopePrefix {
    if (!id.startsWith('@')) return '';
    final cut = id.indexOf('_');
    if (cut <= 1 || cut >= id.length - 1) return '';
    return '${id.substring(0, cut)}/';
  }

  /// 去掉 scope 之后的包名部分（拼接回 scopePrefix 就是完整 id）。
  String get packageName {
    if (!id.startsWith('@')) return id;
    final cut = id.indexOf('_');
    if (cut <= 1 || cut >= id.length - 1) return id;
    return id.substring(cut + 1);
  }

  factory _InstalledPlugin.fromJson(Map<String, dynamic> m) => _InstalledPlugin(
    id: m['id'] as String? ?? '',
    name: m['name'] as String? ?? '',
    version: m['version'] as String? ?? '',
    entry: m['entry'] as String? ?? 'index.js',
    source: m['source'] as String? ?? '',
    dir: m['dir'] as String? ?? '',
    installedAt: (m['installedAt'] as num?)?.toInt() ?? 0,
    platform: m['platform'] as String? ?? '',
    inject: _parseInject(m['inject']),
  );
}

/// 一个插件在当前进程里的运行期状态。
///
/// 数据来自两个只读诊断端点（install_rpc.cc）：
///   * plugin/slots     只列出「有 JSContext」的插件 —— 即已载入的；
///                      每行还带 error（ctx-compat 没登记东西时的原因）。
///   * plugin/endpoints 已注册的端点路径，约定以 "<插件 id>/" 开头，
///                      能证明 apply(ctx) 真的跑过。
/// 两者都不代表「编译成功」，只代表「现在跑着」。
class _RuntimeState {
  const _RuntimeState({
    this.loaded = false,
    this.endpoints = const <String>[],
    this.slotError,
  });

  final bool loaded;
  final List<String> endpoints;
  final String? slotError;
}

class _PluginsInstallPageState extends State<PluginsInstallPage> {
  final TextEditingController _spec = TextEditingController();

  /// 已安装清单（plugin/list 的结果）。
  List<_InstalledPlugin> _installed = const [];
  bool _loading = true;
  String? _loadError;

  /// 插件 id -> 运行期状态（绿点/灰点的依据）。
  Map<String, _RuntimeState> _runtime = const {};

  /// 两个诊断端点都没答上来：此时灰点只表示「未知」，tooltip 要说清楚。
  bool _runtimeUnknown = false;

  /// 插件 id -> 最近一次失败原文（plugin/load 的 error，或安装时的
  /// compileError / loadError）。行上显示摘要，点开看全文。
  final Map<String, String> _loadErrors = <String, String>{};

  /// 展开状态：注入依赖列表 / 错误全文。
  final Set<String> _expandedInject = <String>{};
  final Set<String> _expandedError = <String>{};

  /// 正在等待 plugin/load 回包的插件 id。
  final Set<String> _loadingPlugin = <String>{};

  /// 正在安装：按钮换成 spinner，输入框禁用，避免并发两次安装。
  bool _installing = false;

  // ------------------------------------------------------ 安装源（W8 接线）

  /// 当前选中的安装源（原版 RegistryChoice，manager-store.ts:149-151）。
  ///
  /// 本内核 plugin/install 只接受一个 registry 覆盖（install_rpc.cc:796-800），
  /// 所以这里就是单选：offered(null) = 让内核用 npm 官方源。
  RegistryChoice _registry = const RegistryChoice.offered(null);

  /// 「安装源」浮层是否展开（原版 registryOpen，PluginManagerPage.tsx:1068）。
  bool _registryOpen = false;

  /// 自定义地址草稿非法（原版 registryError，manager-store.ts:1241-1244）。
  bool _registryError = false;

  /// 最近一次安装结果（成功或失败都显示）。
  _InstalledPlugin? _lastInstalled;
  _InstallFailure? _failure;

  /// 正在等待 uninstall 回包的插件 id。
  final Set<String> _removing = <String>{};

  @override
  void initState() {
    super.initState();
    unawaited(_reload());
  }

  @override
  void dispose() {
    _spec.dispose();
    super.dispose();
  }

  /// 选中的源换算成下发的 registry（原版 manager-store.ts:1259-1260 的 selected）。
  ///
  /// offered(null) 表示「不覆盖」，内核按缺省走 npm 官方源（install_rpc.cc:797）；
  /// 其余按规范化后的 URL 下发；自定义档必须是 http(s) 地址。
  _RegistryPick get _registryPick {
    if (_registry.isCustom) {
      return _RegistryPick(custom: true, url: _registry.url!.trim());
    }
    final String? offered = _registry.registry;
    return _RegistryPick(
      registry: offered == null ? null : normalizeRegistryUrl(offered),
    );
  }

  Future<void> _reload() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final v = await widget.client.rpc(
        'plugin/list',
        const <String, dynamic>{},
      );
      final list = v['plugins'] as List? ?? const [];
      final parsed = list
          .map(asMap)
          .where((e) => e.isNotEmpty)
          .map(_InstalledPlugin.fromJson)
          .where((e) => e.id.isNotEmpty)
          .toList();
      if (!mounted) return;
      setState(() {
        _installed = parsed;
        _loading = false;
      });
      // 清单到位后再问运行期状态：两个调用互不依赖，但一个失败不该
      // 把清单一起弄脏，所以分开走、分别兜底。
      await _reloadRuntime();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        // 老内核没有 plugin/list：把失败说清楚，但别把页面搞成错误屏。
        _loadError = _InstallFailure.from(e).detail;
      });
    }
  }

  /// 拉运行期状态：plugin/slots（谁载入了）+ plugin/endpoints（谁注册了端点）。
  ///
  /// 任何一步失败都只是「状态未知」，不写 _loadError——那是清单的错误位，
  /// 混进来会让用户以为插件列表坏了。两个端点都失败才置 _runtimeUnknown。
  Future<void> _reloadRuntime() async {
    bool slotsOk = false;
    bool endpointsOk = false;
    // 先给每个已安装插件放一个「未载入」的初值：这样行上总能查到一条状态
    // （灰点 + 「载入」按钮），而不是靠 Map 里有没有键来推断。
    final byId = <String, _RuntimeState>{
      for (final plugin in _installed) plugin.id: const _RuntimeState(),
    };

    void put(
      String id, {
      bool? loaded,
      List<String>? endpoints,
      String? error,
    }) {
      final prev = byId[id] ?? const _RuntimeState();
      byId[id] = _RuntimeState(
        loaded: loaded ?? prev.loaded,
        endpoints: endpoints ?? prev.endpoints,
        slotError: error ?? prev.slotError,
      );
    }

    try {
      final v = await widget.client.rpc(
        'plugin/slots',
        const <String, dynamic>{},
      );
      final rows = v['plugins'] as List? ?? const [];
      for (final raw in rows) {
        final m = asMap(raw);
        final id = m['id'] as String? ?? '';
        if (id.isEmpty) continue;
        // 出现在 plugin/slots 里 = 宿主里有它的 JSContext = 已载入。
        final err = m['error'] as String?;
        put(id, loaded: true, error: (err == null || err.isEmpty) ? null : err);
      }
      slotsOk = true;
    } catch (_) {
      // 老内核没有这个端点。
    }

    try {
      final v = await widget.client.rpc(
        'plugin/endpoints',
        const <String, dynamic>{},
      );
      final paths = (v['endpoints'] as List? ?? const [])
          .map((e) => e.toString())
          .where((e) => e.isNotEmpty)
          .toList();
      // 端点路径约定 "<插件 id>/..."。只按已知插件 id 归组，避免把内核
      // 自己的端点算到某个插件头上。
      for (final plugin in _installed) {
        final prefix = '${plugin.id}/';
        final owned = paths.where((p) => p.startsWith(prefix)).toList();
        if (owned.isEmpty) continue;
        // 有端点必然载入了：slots 没列出（ctx-compat 未装）也算绿。
        put(plugin.id, loaded: true, endpoints: owned);
      }
      endpointsOk = true;
    } catch (_) {
      // 同上：端点缺失不影响页面。
    }

    if (!mounted) return;
    setState(() {
      _runtime = byId;
      _runtimeUnknown = !slotsOk && !endpointsOk;
    });
  }

  /// 对一个已安装但没跑起来的插件手动 plugin/load，失败原文落到行上。
  Future<void> _loadPlugin(_InstalledPlugin plugin) async {
    if (_loadingPlugin.contains(plugin.id)) return;
    setState(() => _loadingPlugin.add(plugin.id));
    try {
      final v = await widget.client.rpc('plugin/load', <String, dynamic>{
        'id': plugin.id,
      });
      final ok = v['ok'] == true;
      final error = v['error']?.toString() ?? '';
      if (!mounted) return;
      setState(() {
        _loadingPlugin.remove(plugin.id);
        if (!ok) {
          _loadErrors[plugin.id] = error.isEmpty ? '未知错误' : error;
        } else {
          _loadErrors.remove(plugin.id);
          _expandedError.remove(plugin.id);
        }
      });
      await _reloadRuntime();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingPlugin.remove(plugin.id);
        final f = _InstallFailure.from(e);
        _loadErrors[plugin.id] = '${f.label}：${f.detail}';
      });
    }
  }

  Future<void> _install() async {
    final spec = _spec.text.trim();
    if (spec.isEmpty || _installing) return;
    // 自定义地址必须以 http:// 或 https:// 开头，否则先不装（原版 registryError，
    // manager-store.ts:1240-1245）：只把浮层展开并标红，输入保留。
    final _RegistryPick pick = _registryPick;
    if (pick.custom && !isValidRegistryUrl(pick.url ?? '')) {
      setState(() {
        _registryError = true;
        _registryOpen = true;
      });
      return;
    }
    setState(() {
      _installing = true;
      _failure = null;
      _lastInstalled = null;
    });
    try {
      final v = await widget.client.rpc('plugin/install', <String, dynamic>{
        'spec': spec,
        // 内核 install_rpc.cc:796-800：registry 允许调用方覆盖；
        // 缺省（null）时用 npm 官方源，所以不带这个键就是原版的「默认安装源」。
        if (pick.registry != null) 'registry': pick.registry,
      });
      final plugin = _InstalledPlugin.fromJson(<String, dynamic>{
        ...v,
        'source': spec.startsWith('github:') ? 'github' : 'npm',
        'installedAt': DateTime.now().millisecondsSinceEpoch,
      });
      // 安装端点会顺手编译 + 热载入；这两步失败时文件已在盘上，安装本身
      // 算成功，但必须让失败可见，否则用户看到一行「装好了」却什么都不发生。
      final compileError = v['compileError']?.toString() ?? '';
      final loadError = v['loadError']?.toString() ?? '';
      if (!mounted) return;
      setState(() {
        _installing = false;
        _lastInstalled = plugin;
        if (compileError.isNotEmpty || loadError.isNotEmpty) {
          _loadErrors[plugin.id] = loadError.isNotEmpty
              ? loadError
              : compileError;
        } else {
          _loadErrors.remove(plugin.id);
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已安装 ${plugin.id}${plugin.version}')),
      );
      // 装完重拉清单：manifest.json 是权威来源，别用本地拼的行糊弄列表。
      await _reload();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _installing = false;
        _failure = _InstallFailure.from(e);
      });
    }
  }

  Future<void> _uninstall(_InstalledPlugin plugin) async {
    if (_removing.contains(plugin.id)) return;
    setState(() => _removing.add(plugin.id));
    try {
      await widget.client.rpc('plugin/uninstall', <String, dynamic>{
        'id': plugin.id,
      });
      if (!mounted) return;
      setState(() {
        _removing.remove(plugin.id);
        _installed = _installed.where((e) => e.id != plugin.id).toList();
        // 卸载后运行期状态与错误都作废，别留在内存里下次装同名时串台。
        _runtime = Map<String, _RuntimeState>.of(_runtime)..remove(plugin.id);
        _loadErrors.remove(plugin.id);
        _expandedInject.remove(plugin.id);
        _expandedError.remove(plugin.id);
      });
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('已删除 ${plugin.id}')));
    } catch (e) {
      if (!mounted) return;
      setState(() => _removing.remove(plugin.id));
      final failure = _InstallFailure.from(e);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '删除 ${plugin.id} 失败：${failure.label} ${failure.detail}',
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    return Scaffold(
      backgroundColor: pal.bgBase,
      body: SafeArea(
        child: RefreshIndicator(
          color: pal.businessPrimary,
          backgroundColor: pal.bgBase,
          onRefresh: _reload,
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 48),
            children: [
              _pageHead(pal),
              _installCard(pal),
              if (_failure != null) _failureBlock(pal, _failure!),
              if (_lastInstalled != null) _successBlock(pal, _lastInstalled!),
              const SizedBox(height: 8),
              _installedHeader(pal),
              if (_loading)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Center(
                    child: SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: pal.businessPrimary,
                      ),
                    ),
                  ),
                )
              else if (_installed.isEmpty)
                _emptyBlock(pal)
              else
                ..._installed.map((p) => _installedRow(pal, p)),
            ],
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 页头

  Widget _pageHead(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.only(top: 28, bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _iconButton(
            icon: Icons.arrow_back,
            color: pal.labelSecondary,
            tooltip: '返回',
            onTap: () => Navigator.of(context).maybePop(),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '安装插件',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 20,
                    height: 28 / 20,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '粘包名、GitHub 网址或本地路径即可安装。',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    height: 20 / 13,
                    color: pal.labelSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          // 诊断入口：内核日志与 loader 的 stubbed 清单只在内存里，
          // 手机上除了这个页面没有别的入口能看到它们。
          _iconButton(
            icon: Icons.bug_report_outlined,
            color: pal.labelSecondary,
            tooltip: '插件诊断',
            onTap: () => unawaited(
              Navigator.of(context).push<void>(
                MaterialPageRoute<void>(
                  builder: (_) => PluginDiagnosticsPage(client: widget.client),
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          _iconButton(
            icon: Icons.refresh,
            color: pal.labelSecondary,
            tooltip: '刷新',
            onTap: _loading ? null : () => unawaited(_reload()),
          ),
        ],
      ),
    );
  }

  Widget _iconButton({
    required IconData icon,
    required Color color,
    required String tooltip,
    required VoidCallback? onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: Pressable(
        enableHaptic: false,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: SizedBox(
            width: 28,
            height: 28,
            child: Center(child: Icon(icon, size: 18, color: color)),
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 安装卡

  Widget _installCard(DshPalette pal) {
    final canInstall = !_installing && _spec.text.trim().isNotEmpty;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
      decoration: BoxDecoration(
        color: pal.bgBase,
        borderRadius: BorderRadius.circular(DshRadius.xl),
        border: Border.all(color: pal.borderL4, width: 0.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '插件来源',
            style: TextStyle(
              fontSize: 13,
              height: 18 / 13,
              fontWeight: FontWeight.w500,
              color: pal.labelSecondary,
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _spec,
            enabled: !_installing,
            autocorrect: false,
            enableSuggestions: false,
            textInputAction: TextInputAction.done,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => unawaited(_install()),
            style: TextStyle(fontSize: 14, color: pal.labelPrimary),
            decoration: InputDecoration(
              isDense: true,
              hintText: '包名、GitHub 网址或 local:/zip: 路径',
              hintStyle: TextStyle(fontSize: 14, color: pal.labelCaption),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 10,
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(DshRadius.md),
                borderSide: BorderSide(color: pal.borderL3, width: 0.5),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(DshRadius.md),
                borderSide: BorderSide(color: pal.businessPrimary, width: 1),
              ),
            ),
          ),
          const SizedBox(height: 8),
          // 原版 optionsRow 里的「安装源」触发键（PluginManagerPage.tsx:1211-1238）：
          // 高 28、触发键禁用条件同 checking（本端是 _installing）。
          RegistryPicker(
            registry: _registry.isCustom ? null : _registry.registry,
            expanded: _registryOpen,
            loading: _installing,
            currentTitle: registryChoiceTitle(_registry),
            onToggle: () {
              if (_installing) return;
              setState(() => _registryOpen = !_registryOpen);
            },
          ),
          // 展开后的选项浮层（原版 registry fieldset，TSX:1268-1350）：
          // 「默认安装源」（null = 内核自己的缺省）+ npm 官方源两档，本端没有
          // 「pnpm 自己的配置」这一档（安卓上不跑 pnpm，resolved 恒 null）。
          if (_registryOpen)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: RegistryOptions(
                offered: offeredRegistries(
                  registries: <String?>[null, kOfficialNpmRegistry],
                ),
                choice: _registry,
                resolved: null,
                onChoose: (RegistryChoice choice) {
                  setState(() {
                    _registry = choice;
                    // 自定义地址非法只在真正提交时判（原版在 runInstall 里判，:1240-1245）。
                    _registryError = false;
                  });
                },
              ),
            ),
          if (_registryError)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                RegistryCopy.customInvalid,
                style: TextStyle(
                  fontSize: 12,
                  height: 18 / 12,
                  color: DshColors.error,
                ),
              ),
            ),
          const SizedBox(height: 8),
          Text(
            '直接粘网址即可：https://github.com/owner/repo\n'
            'npm：包名、@scope/name、name@1.2.3，或 npmjs.com 页面网址\n'
            '本地：local:目录路径（须在 App 可读位置，'
            '如 /sdcard/Android/data/com.deepseek.dsh_flutter/files/…）\n'
            '压缩包：zip:文件路径',
            style: TextStyle(
              fontSize: 11,
              height: 16 / 11,
              color: pal.labelTertiary,
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              if (_installing)
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: pal.businessPrimary,
                  ),
                ),
              if (_installing) const SizedBox(width: 8),
              if (_installing)
                Text(
                  '正在下载并解包…',
                  style: TextStyle(
                    fontSize: 13,
                    height: 18 / 13,
                    color: pal.labelSecondary,
                  ),
                ),
              const Spacer(),
              FilledButton(
                onPressed: canInstall ? () => unawaited(_install()) : null,
                style: FilledButton.styleFrom(
                  backgroundColor: pal.businessPrimary,
                  foregroundColor: pal.labelOnColor,
                  minimumSize: const Size(88, 36),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(DshRadius.pill),
                  ),
                ),
                child: Text(
                  _installing ? '安装中' : '安装',
                  style: const TextStyle(fontSize: 13),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- 结果块

  Widget _failureBlock(DshPalette pal, _InstallFailure failure) {
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      decoration: BoxDecoration(
        color: DshColors.error.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(DshRadius.lg),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            failure.label,
            style: TextStyle(
              fontSize: 13,
              height: 18 / 13,
              fontWeight: FontWeight.w500,
              color: DshColors.error,
            ),
          ),
          if (failure.detail.isNotEmpty) ...[
            const SizedBox(height: 4),
            SelectableText(
              failure.detail,
              maxLines: 6,
              style: TextStyle(
                fontSize: 11,
                height: 16 / 11,
                fontFamily: DshFonts.code,
                color: DshColors.error,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _successBlock(DshPalette pal, _InstalledPlugin plugin) {
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      decoration: BoxDecoration(
        color: DshColors.success.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(DshRadius.lg),
      ),
      child: Text(
        '已安装 ${plugin.id}${plugin.version}，入口 ${plugin.entry}',
        style: TextStyle(
          fontSize: 12,
          height: 18 / 12,
          color: DshColors.success,
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 已安装

  Widget _installedHeader(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.only(top: 24, bottom: 8),
      child: Row(
        children: [
          Text(
            '已安装',
            style: TextStyle(
              fontSize: 14,
              height: 22 / 14,
              fontWeight: FontWeight.w500,
              color: pal.labelPrimary,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            _installed.length.toString(),
            style: TextStyle(
              fontSize: 12,
              height: 22 / 12,
              color: pal.labelTertiary,
            ),
          ),
          if (_loadError != null) ...[
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _loadError!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  height: 16 / 11,
                  color: DshColors.error,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _installedRow(DshPalette pal, _InstalledPlugin plugin) {
    final removing = _removing.contains(plugin.id);
    final source = plugin.source.isEmpty ? 'unknown' : plugin.source;
    final runtime = _runtime[plugin.id];
    final error = _loadErrors[plugin.id];
    final injectOpen = _expandedInject.contains(plugin.id);
    final errorOpen = _expandedError.contains(plugin.id);
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Container(
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(DshRadius.xl),
          boxShadow: [BoxShadow(color: pal.borderL3, spreadRadius: 0.5)],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(DshRadius.lg),
                    border: Border.all(color: pal.borderL3, width: 0.5),
                  ),
                  child: Center(
                    child: Icon(
                      plugin.source == 'github' ? Icons.code : Icons.extension,
                      size: 18,
                      color: pal.labelSecondary,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // 标题行只放状态点 + id：320 宽的屏上右侧还有两个按钮，
                      // 标签挪到下面的 chips 行，免得 id 被挤成几个字符。
                      Row(
                        children: [
                          _statusDot(pal, plugin, runtime),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Tooltip(
                              message: plugin.id,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  // scope 单独一行小灰字：完整 id 仍可读出来，
                                  // 包名不再被 scope 挤掉。
                                  if (plugin.scopePrefix.isNotEmpty)
                                    Text(
                                      plugin.scopePrefix,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 10,
                                        height: 14 / 10,
                                        color: pal.labelTertiary,
                                      ),
                                    ),
                                  Text(
                                    plugin.packageName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 14,
                                      height: 20 / 14,
                                      fontWeight: FontWeight.w500,
                                      color: pal.labelPrimary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      // 版本 + 来源 + 入口挤在一行：三者都是次要诊断信息。
                      Text(
                        [
                          if (plugin.version.isNotEmpty) plugin.version,
                          source,
                          '入口 ${plugin.entry}',
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          height: 16 / 11,
                          fontFamily: DshFonts.code,
                          color: pal.labelCaption,
                        ),
                      ),
                      // 原版标记 + 注入依赖数量。两者都只有"原版/Dsh 客户端"
                      // 插件才有；普通 Node 插件这一行不出现。
                      if (plugin.isStock || plugin.inject.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            if (plugin.isStock) _stockTag(pal, plugin.platform),
                            if (plugin.isStock && plugin.inject.isNotEmpty)
                              const SizedBox(width: 6),
                            if (plugin.inject.isNotEmpty)
                              _injectChip(pal, plugin, injectOpen),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                // 未载入的插件给一个「载入」按钮：plugin/load 的 error 就落在行上。
                if (runtime != null && !runtime.loaded && !removing)
                  _rowAction(
                    icon: Icons.play_arrow_outlined,
                    tooltip: '载入',
                    color: pal.labelTertiary,
                    busy: _loadingPlugin.contains(plugin.id),
                    onTap: () => unawaited(_loadPlugin(plugin)),
                  ),
                if (removing)
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: pal.labelSecondary,
                    ),
                  )
                else
                  _rowAction(
                    icon: Icons.delete_outline,
                    tooltip: '删除',
                    color: pal.labelTertiary,
                    onTap: () => unawaited(_uninstall(plugin)),
                  ),
              ],
            ),
            // 注入依赖清单（点「依赖 N」展开）。
            if (injectOpen && plugin.inject.isNotEmpty)
              _injectList(pal, plugin),
            // 载入/编译失败：摘要常显，点开看全文。
            if (error != null) _errorLine(pal, plugin, error, errorOpen),
            // 载入成功且有端点时，把端点摊开当「它真的跑起来了」的证据。
            if (error == null &&
                runtime != null &&
                runtime.endpoints.isNotEmpty)
              _endpointLine(pal, runtime.endpoints),
          ],
        ),
      ),
    );
  }

  /// 运行期状态点：绿 = 已载入，灰 = 未载入。
  ///
  /// 用 Tooltip 说清依据，因为「未知」（诊断端点缺失）和「没载入」都是灰点，
  /// 但含义不同，点上去要能分辨。
  Widget _statusDot(
    DshPalette pal,
    _InstalledPlugin plugin,
    _RuntimeState? runtime,
  ) {
    final loaded = runtime?.loaded ?? false;
    final String tip;
    if (loaded) {
      tip = runtime!.endpoints.isEmpty
          ? '已载入（未注册端点）'
          : '已载入（端点 ${runtime.endpoints.length} 个）';
    } else if (_runtimeUnknown) {
      tip = '状态未知（内核不支持 plugin/slots、plugin/endpoints）';
    } else {
      tip = '未载入';
    }
    return Tooltip(
      message: tip,
      child: Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: loaded ? DshColors.success : pal.labelTertiary,
        ),
      ),
    );
  }

  /// 「原版」标签：platform == web 才出现。
  Widget _stockTag(DshPalette pal, String platform) {
    return Tooltip(
      message: '原版客户端插件（platform=$platform）',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
          color: pal.businessPrimary.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(DshRadius.pill),
        ),
        child: Text(
          '原版',
          style: TextStyle(
            fontSize: 10,
            height: 15 / 10,
            fontWeight: FontWeight.w500,
            color: pal.businessPrimary,
          ),
        ),
      ),
    );
  }

  /// 「依赖 N」：点一下展开注入依赖清单。
  Widget _injectChip(DshPalette pal, _InstalledPlugin plugin, bool open) {
    return Pressable(
      enableHaptic: false,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          setState(() {
            if (open) {
              _expandedInject.remove(plugin.id);
            } else {
              _expandedInject.add(plugin.id);
            }
          });
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
          decoration: BoxDecoration(
            color: pal.labelTertiary.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(DshRadius.pill),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '依赖 ${plugin.inject.length}',
                style: TextStyle(
                  fontSize: 10,
                  height: 15 / 10,
                  color: pal.labelSecondary,
                ),
              ),
              Icon(
                open ? Icons.expand_less : Icons.expand_more,
                size: 12,
                color: pal.labelTertiary,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 注入依赖清单：等宽小字，一行一个，最多 8 行。
  Widget _injectList(DshPalette pal, _InstalledPlugin plugin) {
    return Padding(
      padding: const EdgeInsets.only(top: 6, left: 52, right: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final dep in plugin.inject.take(8))
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: SelectableText(
                dep,
                maxLines: 1,
                style: TextStyle(
                  fontSize: 11,
                  height: 16 / 11,
                  fontFamily: DshFonts.code,
                  color: pal.labelCaption,
                ),
              ),
            ),
          if (plugin.inject.length > 8)
            Text(
              '还有 ${plugin.inject.length - 8} 项…',
              style: TextStyle(
                fontSize: 11,
                height: 16 / 11,
                color: pal.labelTertiary,
              ),
            ),
        ],
      ),
    );
  }

  /// 失败行：摘要一行，点开显示全文（可选中复制）。
  Widget _errorLine(
    DshPalette pal,
    _InstalledPlugin plugin,
    String error,
    bool open,
  ) {
    return Padding(
      padding: const EdgeInsets.only(top: 6, left: 52, right: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              setState(() {
                if (open) {
                  _expandedError.remove(plugin.id);
                } else {
                  _expandedError.add(plugin.id);
                }
              });
            },
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  open ? Icons.expand_less : Icons.expand_more,
                  size: 14,
                  color: DshColors.error,
                ),
                const SizedBox(width: 2),
                Expanded(
                  child: Text(
                    open ? '加载失败' : '加载失败：${_firstLine(error)}',
                    maxLines: open ? 1 : 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      height: 16 / 11,
                      color: DshColors.error,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (open)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: SelectableText(
                error,
                style: TextStyle(
                  fontSize: 11,
                  height: 16 / 11,
                  fontFamily: DshFonts.code,
                  color: DshColors.error,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 端点行：低调说明「apply(ctx) 真的注册了这些路径」。
  Widget _endpointLine(DshPalette pal, List<String> endpoints) {
    return Padding(
      padding: const EdgeInsets.only(top: 4, left: 52, right: 8),
      child: Text(
        '端点 ${endpoints.length}：${endpoints.take(3).join('、')}'
        '${endpoints.length > 3 ? '…' : ''}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 11,
          height: 16 / 11,
          fontFamily: DshFonts.code,
          color: pal.labelCaption,
        ),
      ),
    );
  }

  /// 行尾的 28x28 图标按钮（载入/删除共用）。
  Widget _rowAction({
    required IconData icon,
    required String tooltip,
    required Color color,
    required VoidCallback onTap,
    bool busy = false,
  }) {
    return Tooltip(
      message: tooltip,
      child: Pressable(
        enableHaptic: false,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: SizedBox(
            width: 28,
            height: 28,
            child: Center(
              child: busy
                  ? SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: color,
                      ),
                    )
                  : Icon(icon, size: 18, color: color),
            ),
          ),
        ),
      ),
    );
  }

  Widget _emptyBlock(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.only(top: 32, bottom: 16),
      child: Center(
        child: Text(
          '还没有安装插件',
          style: TextStyle(
            fontSize: 13,
            height: 20 / 13,
            color: pal.labelTertiary,
          ),
        ),
      ),
    );
  }
}

/// 一次安装要下发的 registry 决定。
@immutable
class _RegistryPick {
  const _RegistryPick({this.registry, this.custom = false, this.url});

  /// 下发的 registry；null = 不覆盖（内核用 npm 官方源）。
  final String? registry;

  /// 是否来自「自定义地址」这一档（合法性要在提交时判）。
  final bool custom;
  final String? url;
}