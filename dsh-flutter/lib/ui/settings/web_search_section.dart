import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../dsh/client.dart';
import '../../dsh/models.dart';
import '../../dsh/theme.dart';
import '../menu.dart';
import 'settings_data.dart';
import 'settings_rows.dart';

/// 「网页搜索与获取」section。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
/// - 页面注册：dsh-client-ui-settings-web-search/src/client/index.ts:72-74 —— 挂在
///   Plugins 页的 `plugins.item` slot，id 'web-search'，order 20，且只在 Host
///   服务 `web` 命名空间时注册。
/// - 三个 namespace：同包 web-search-card-controller.ts:44-48
///   （WEB_SEARCH_NS='web-search-deepseek'、WEB_API_NS='web-deepseek-api'、
///   WEB_NS='web'）。
/// - provider id 常量：web-search-card-controller.ts:51-56
///   （apiSearch='deepseek-search-api'、legacySearch='deepseek-official'、
///   localFetch='http'、apiFetch='deepseek-fetch-api'）。
/// - 菜单顺序：web-search-card-controller.ts:62-65（search 先 apiSearch 再
///   legacySearch；fetch 先 localFetch 再 apiFetch），其余按 Host 注册顺序。
/// - 计费枚举：web-search-card-controller.ts:101 / :225
///   （'auto' | 'account' | 'api-key'）。
/// - count 1–50、空串=清除：web-search-card-controller.ts:292-303。
/// - maxUses 正整数、空串=清除：web-search-card-controller.ts:304-311。
/// - kind 判定（选中 provider 决定下方显示哪组控件）：同文件 :380-394。
/// - 自动选择项只在部署未组成 provider 时出现：同文件 :455/459 与
///   WebSearchCard.tsx:283。
/// - 布局尺寸：WebSearchCard.module.css:11-149（区块间距 32、标题 14/20 w500、
///   selector 34 高 r12、panel 灰底 + 左右 16、panelField 12/0、hint 12/1.5、
///   notice 错误色）；结构 WebSearchCard.tsx:70-133。
/// - 文案：locales.ts:69-114 的 zh 字典（逐字照抄）；包元信息 locale/zh.json
///   的 meta.title/description 用于本页标题与简介。
///
/// 与原版的差异（每条都有原因，报告里也列了）：
/// 1. 菜单条目来源：原版只列 web/listProviders（controller:357-373）。本内核尚无
///    该远程方法（dsh-core-cpp/src 里 grep listProviders 0 命中），读失败按原版
///    notice 文案提示 + 重试，并退回四个官方 provider 常量（即原版 PROVIDER_IDS
///    的四个 id）以便仍能选中；原版没有这条回退分支。
/// 2. 原版是 staged 表单（SettingsForm + 保存/丢弃，WebSearchCard.tsx:71）；
///    本页沿用本仓其它 section 的即时写回口径
///    （image_section.dart:157-166、bridge_section.dart:56-62）。
/// 3. legacy 密钥控件：原版经 credentials 域写入（controller:655-661，引用来自
///    apiKeyEnv，缺省 DEEPSEEK_API_KEY 见 :68）。本内核没有 credentials/* 端点
///    （dsh-core-cpp/src 里 grep credentials/ 0 命中），因此只有在
///    web-search-deepseek schema 自己声明 role=secret 字段时才可写；否则控件
///    禁用——不伪造存储，也不谎报「已配置/未配置」。
/// 4. 只读端点字段：原版只在计费标签旁用 tag 列出字段名
///    （WebSearchCard.tsx:226-231）；任务要求「只读展示」，这里在 tag 之外再列
///    一行「字段名 = 值」，字段名照原版原样（searchBaseURL 等）。
class WebSearchSection extends StatefulWidget {
  const WebSearchSection({super.key, required this.pal, required this.client});

  final DshPalette pal;
  final DshClient client;

  @override
  State<WebSearchSection> createState() => _WebSearchSectionState();
}

// ---- 原版常量（web-search-card-controller.ts:44-101、locales.ts:69-114）----

/// 网页服务自身的 provider 选择（controller:48）。
const String _webNs = 'web';

/// DeepSeek Search / Fetch API 的命名空间（controller:46）。
const String _webApiNs = 'web-deepseek-api';

/// 旧版 Messages 搜索的命名空间（controller:44）。
const String _webSearchNs = 'web-search-deepseek';

/// 官方 provider id（controller:51-56）。
const String _apiSearchId = 'deepseek-search-api';
const String _legacySearchId = 'deepseek-official';
const String _localFetchId = 'http';
const String _apiFetchId = 'deepseek-fetch-api';

/// 菜单里官方 provider 的固定顺序（controller:62-65）。
const List<String> _searchMenuOrder = <String>[_apiSearchId, _legacySearchId];
const List<String> _fetchMenuOrder = <String>[_localFetchId, _apiFetchId];

/// 旧版密钥控件缺省引用的凭据名（controller:68）。
const String _defaultApiKeyRef = 'DEEPSEEK_API_KEY';

/// 自动选择项的 id（WebSearchCard.tsx:136，const AUTO_ID = ''）。
const String _autoId = '';

/// 计费取值与菜单顺序（controller:225、WebSearchCard.tsx:198）。
const List<String> _billings = <String>['auto', 'account', 'api-key'];

/// provider 的字典名（WebSearchCard.tsx:32-37）。
const Map<String, String> _providerLabels = <String, String>{
  _apiSearchId: 'DeepSeek Search API',
  _legacySearchId: 'DeepSeek 服务端搜索',
  _localFetchId: '本机直接获取',
  _apiFetchId: 'DeepSeek Fetch API',
};

/// provider 自带简介。原版由 provider 注册时携带、页面经 locale 解析
/// （WebSearchCard.tsx:64-67）；主机不报时用 provider 源码里的 zh 原文兜底：
/// deepseek-search-api -> dsh-web-deepseek-api/src/search.ts:77；
/// deepseek-fetch-api -> dsh-web-deepseek-api/src/fetch.ts:33；
/// http -> dsh-web-fetch-http/src/provider.ts:38；
/// deepseek-official -> dsh-web-search-deepseek/src/provider.ts:209。
const Map<String, String> _providerDescriptions = <String, String>{
  _apiSearchId: '会产生费用，由「计费方式」选定的账号或 API Key 支付。',
  _legacySearchId: '搜索不按次收费，每次搜索都会额外消耗模型 token。需要 DeepSeek 账号或 API Key。',
  _localFetchId: '免费，可访问内网和本机。不支持需要 JavaScript 或登录的页面，也不支持 PDF。',
  _apiFetchId: '无法访问内网和本机。会产生费用，由「计费方式」选定的账号或 API Key 支付。',
};

/// 计费项名称与说明（locales.ts:106-113）。
const Map<String, String> _billingLabels = <String, String>{
  'auto': '自动',
  'account': '已登录的 DeepSeek 账号',
  'api-key': 'DeepSeek API Key',
};
const Map<String, String> _billingHints = <String, String>{
  'auto': '跟随当前会话的 DeepSeek 账号或 API Key；会话用其他模型时，优先用 API Key，没有则用已登录账号。',
  'account': '需要先登录 DeepSeek 账号。',
  'api-key': '使用「模型」页配置的 API Key，需要先配置。',
};

// ---- 文案（locales.ts:69-114 的 zh 字典，逐字照抄）----

const String _title = '网页搜索与获取'; // locales.ts:70 title
const String _description = '选择网页搜索与网页获取使用的提供方。'; // :71 description
const String _searchSection = '网页搜索提供方'; // :72
const String _fetchSection = '网页获取提供方'; // :73
const String _providerAuto = '自动选择'; // :83
const String _searchAutoHint =
    '跟随当前会话的模型：DeepSeek 模型使用 DeepSeek 服务端搜索，搜索不按次收费；其他模型使用 DeepSeek Search API。'; // :84
const String _providersFailedLabel = '无法读取提供方列表，此菜单可能不完整'; // :85
const String _retry = '重试'; // :86
const String _pluginProviderHint = '请在该插件自己的设置中配置'; // :87
const String _searchGuide = '网页搜索与获取指南'; // :92
const String _searchGuideUrl = 'https://api-docs.deepseek.com/zh-cn/guides/search'; // :93
const String _countLabel = '每次搜索结果数'; // :95
const String _countHint = '每次搜索返回的结果条数，1–50，默认 10。'; // :96
const String _overridden = '已覆盖'; // :97
const String _reset = '恢复默认'; // :98
const String _unavailable = '该插件当前未加载，暂时无法配置。'; // :100
const String _invalidCount = '请填 1–50 的整数；留空表示使用默认值。'; // :105
const String _billing = '计费方式'; // :106
const String _credential = 'API Key'; // :88
const String _baseUrlLabel = 'Base URL'; // :89
const String _baseUrlHint = '填写含 API 前缀的地址；留空时使用官方地址；程序追加 /messages'; // :90
const String _maxUsesLabel = '单次请求最多搜索次数'; // :77
const String _maxUsesHint = '每次 Messages 请求允许的服务端搜索次数上限，须为正整数，默认 5'; // :78
const String _invalidMaxUses = '请填正整数；留空表示使用默认值'; // :79
const String _apiKeySet = '已配置密钥。'; // :94
const String _apiKeyUnsetApi = '未配置密钥。'; // :91
const String _legacyKeyHint =
    '账号模型发起的请求使用已登录账号；其他请求使用此 API Key（{ref}），默认与「模型」页共用'; // :76

/// 选中 provider 后下方显示哪组控件（controller:380-394 的 kind）。
enum _SearchKind { deepseek, legacy, plugin, none }

enum _FetchKind { local, deepseek, plugin, none }

class _WebSearchSectionState extends State<WebSearchSection> {
  late final SettingsData _data = SettingsData(widget.client);

  /// 服务端值只往控制器灌一次，之后用户输入优先。
  bool _syncedFromServer = false;

  final TextEditingController _count = TextEditingController();
  final TextEditingController _maxUses = TextEditingController();
  final TextEditingController _baseUrl = TextEditingController();
  final TextEditingController _legacyKey = TextEditingController();

  /// 哪几个数字控件当前是非法输入（校验规则见 controller:292-311）。
  final Set<String> _invalid = <String>{};

  /// web/listProviders 是否读失败（原版 providersFailed，controller:181-182）。
  bool _providersFailed = false;

  /// Host 报的已注册 provider（原版 provider 列表，controller:357-373）。
  List<String> _searchProviders = const <String>[];
  List<String> _fetchProviders = const <String>[];

  /// 旧版密钥控件是否可写、Host 是否报「配过」（controller:151-159）。
  bool _legacyKeyWritable = false;
  bool _legacyKeyConfigured = false;

  @override
  void initState() {
    super.initState();
    _data.addListener(_onData);
    unawaited(_load());
  }

  Future<void> _load() async {
    await _data.load();
    await _readProviders();
    await _readLegacyCredential();
  }

  @override
  void dispose() {
    _data.removeListener(_onData);
    _data.dispose();
    _count.dispose();
    _maxUses.dispose();
    _baseUrl.dispose();
    _legacyKey.dispose();
    super.dispose();
  }

  void _onData() {
    if (!mounted) return;
    _syncControllers();
    setState(() {});
  }

  void _syncControllers() {
    if (_syncedFromServer || _data.loading) return;
    _syncedFromServer = true;
    if (_count.text.isEmpty) {
      final v = _data.valueOf(_webApiNs, 'count');
      if (v is num) _count.text = v.toInt().toString();
    }
    if (_maxUses.text.isEmpty) {
      final v = _data.valueOf(_webSearchNs, 'maxUses');
      if (v is num) _maxUses.text = v.toInt().toString();
    }
    if (_baseUrl.text.isEmpty) {
      _baseUrl.text = _data.stringOf(_webSearchNs, 'baseURL');
    }
  }

  /// 读已注册 provider：原版 ctx.remote.web.listProviders()
  /// （controller:490-499；远程面见 dsh-web/src/index.ts:173-179）。
  ///
  /// 本内核还没有该远程方法（dsh-core-cpp/src 里 grep listProviders 0 命中），
  /// 失败时按原版 providersFailed 提示并退回四个官方常量，页面仍可操作。
  Future<void> _readProviders() async {
    try {
      final v = await widget.client.rpc(
        'web/listProviders',
        const <String, dynamic>{},
      );
      final search = <String>[];
      final fetch = <String>[];
      for (final row in (v['search'] as List? ?? const <Object?>[])) {
        final id = asMap(row)['id'];
        if (id is String && id.isNotEmpty) search.add(id);
      }
      for (final row in (v['fetch'] as List? ?? const <Object?>[])) {
        final id = asMap(row)['id'];
        if (id is String && id.isNotEmpty) fetch.add(id);
      }
      if (!mounted) return;
      setState(() {
        _searchProviders = search;
        _fetchProviders = fetch;
        _providersFailed = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _providersFailed = true;
        // 回退：只用官方四个 id（原版 PROVIDER_IDS），顺序照 MENU_ORDER。
        _searchProviders = const <String>[_apiSearchId, _legacySearchId];
        _fetchProviders = const <String>[_localFetchId, _apiFetchId];
      });
    }
  }

  /// 旧版搜索的密钥状态。
  ///
  /// 原版经 credentials 域：credentials/describe（controller:526-556）、
  /// credentials/set（controller:655-661）。本内核无该域（dsh-core-cpp/src 里
  /// grep credentials/ 0 命中），退回「schema 自己声明 role=secret 字段」
  /// （本内核约定见 dsh-core-cpp/src/settings/store.cc:154-165）；两条都没有就
  /// 禁用控件——不伪造存储，也不谎报配置状态。
  Future<void> _readLegacyCredential() async {
    final secretKey = _secretFieldOf(_data.dictOf(_webSearchNs));
    if (secretKey != null) {
      final secrets = _data.viewOf(_webSearchNs)['secrets'];
      var configured = false;
      for (final slot in (secrets as List? ?? const <Object?>[])) {
        final m = asMap(slot);
        final path = m['path'];
        if (path is List && path.length == 1 && path.first == secretKey) {
          configured = m['set'] == true;
        }
      }
      if (!mounted) return;
      setState(() {
        _legacyKeyWritable = true;
        _legacyKeyConfigured = configured;
      });
      return;
    }
    final ref = _legacyKeyRef;
    try {
      final v = await widget.client.rpc(
        'credentials/describe',
        <String, dynamic>{'ref': ref},
      );
      final info = asMap(v);
      if (!mounted) return;
      setState(() {
        _legacyKeyWritable = info['writable'] != false;
        _legacyKeyConfigured = info['configured'] == true;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _legacyKeyWritable = false;
        _legacyKeyConfigured = false;
      });
    }
  }

  /// schema 里 role=secret 的单层字段名（store.cc:154-165）。
  static String? _secretFieldOf(Map<String, dynamic> dict) {
    for (final entry in dict.entries) {
      final f = asMap(entry.value);
      if (f['role'] == 'secret') return entry.key;
    }
    return null;
  }

  /// 旧版密钥控件引用的凭据名（controller:397-399）。
  String get _legacyKeyRef {
    final v = _data.stringOf(_webSearchNs, 'apiKeyEnv');
    return v.isEmpty ? _defaultApiKeyRef : v;
  }

  /// 部署实际组成的 provider（原版看 base 层，controller:455/459；本内核
  /// base 即 defaults，见 store.cc:256-267）。
  String _composed(String ns, String field) => _data.stringOf(ns, field);

  // ---------------------------------------------------------------- 写回

  Future<void> _set(String ns, String key, Object? value) async {
    final err = await _data.save(ns, key, value);
    if (!mounted || err == null) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text('保存失败：$err', maxLines: 3)),
    );
  }

  /// 清除某一字段的用户层覆盖（原版 resetField 的等价物）。
  ///
  /// settings/update 只能写值，清除必须走 settings/mutate 的 unset
  /// （dsh-core-cpp/src/settings/endpoints.cc:241-257 与 store.cc:427-433）。
  Future<void> _unset(String ns, String key) async {
    try {
      await widget.client.rpc('settings/mutate', <String, dynamic>{
        'ns': ns,
        'ops': <Object?>[
          <String, dynamic>{
            'op': 'unset',
            'path': <Object?>[key],
          },
        ],
        'expectedRevision': asInt(_data.viewOf(ns)['revision']),
      });
      await _data.load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('保存失败：${e.toString()}', maxLines: 3)),
      );
    }
  }

  // ------------------------------------------------------------ provider

  bool get _webServed => _data.hasNs(_webNs);
  bool get _apiServed => _data.hasNs(_webApiNs);
  bool get _legacyServed => _data.hasNs(_webSearchNs);

  /// 菜单条目：官方 provider 按原版 MENU_ORDER 先列，其余按 Host 顺序，最后补
  /// 一个 Host 已不注册的选中项（controller:357-373）。
  List<_ProviderOption> _options(
    List<String> registered,
    String selected,
    bool fetch,
  ) {
    final order = fetch
        ? <String>[..._fetchMenuOrder, ..._searchMenuOrder]
        : <String>[..._searchMenuOrder, ..._fetchMenuOrder];
    final first = <String>[
      for (final id in order)
        if (registered.contains(id)) id,
    ];
    final rest = <String>[
      for (final id in registered)
        if (!first.contains(id)) id,
    ];
    return <_ProviderOption>[
      for (final id in first) _ProviderOption(id: id, missing: false),
      for (final id in rest) _ProviderOption(id: id, missing: false),
      if (selected.isNotEmpty && !registered.contains(selected))
        _ProviderOption(id: selected, missing: true),
    ];
  }

  _SearchKind get _searchKind {
    final id = _data.stringOf(_webNs, 'searchProvider');
    if (id.isEmpty || !_searchProviders.contains(id)) return _SearchKind.none;
    if (id == _apiSearchId) {
      return _apiServed ? _SearchKind.deepseek : _SearchKind.none;
    }
    if (id == _legacySearchId) {
      return _legacyServed ? _SearchKind.legacy : _SearchKind.none;
    }
    return _SearchKind.plugin;
  }

  _FetchKind get _fetchKind {
    final id = _data.stringOf(_webNs, 'fetchProvider');
    if (id.isEmpty || !_fetchProviders.contains(id)) return _FetchKind.none;
    if (id == _localFetchId) return _FetchKind.local;
    if (id == _apiFetchId) {
      return _apiServed ? _FetchKind.deepseek : _FetchKind.none;
    }
    return _FetchKind.plugin;
  }

  /// 选中 provider：自动选择（空 id）或与部署组成值相同的，清除覆盖而不是存
  /// 一份副本（controller:600-612）。
  Future<void> _selectProvider(String field, String id) async {
    final composed = _composed(_webNs, field);
    if (id == _autoId || composed == id) {
      await _unset(_webNs, field);
    } else {
      await _set(_webNs, field, id);
    }
  }

  /// 选中计费：与部署组成值相同的清除覆盖（controller:614-625）。
  Future<void> _selectBilling(String capability, String billing) async {
    final field = '${capability}Billing';
    final composed = _data.stringOf(_webApiNs, field);
    final effective = composed.isEmpty ? 'auto' : composed;
    if (effective == billing) {
      await _unset(_webApiNs, field);
    } else {
      await _set(_webApiNs, field, billing);
    }
  }

  // -------------------------------------------------------------- 数字/文本

  Future<void> _commitCount(String raw) async {
    final text = raw.trim();
    if (text.isEmpty) {
      setState(() => _invalid.remove('count'));
      if (_data.overridden(_webApiNs, 'count')) await _unset(_webApiNs, 'count');
      return;
    }
    final value = int.tryParse(text);
    if (value == null || value < 1 || value > 50) {
      setState(() => _invalid.add('count'));
      return;
    }
    setState(() => _invalid.remove('count'));
    if (_data.valueOf(_webApiNs, 'count') == value) return;
    await _set(_webApiNs, 'count', value);
  }

  Future<void> _commitMaxUses(String raw) async {
    final text = raw.trim();
    if (text.isEmpty) {
      setState(() => _invalid.remove('maxUses'));
      if (_data.overridden(_webSearchNs, 'maxUses')) {
        await _unset(_webSearchNs, 'maxUses');
      }
      return;
    }
    final value = int.tryParse(text);
    if (value == null || value < 1) {
      setState(() => _invalid.add('maxUses'));
      return;
    }
    setState(() => _invalid.remove('maxUses'));
    if (_data.valueOf(_webSearchNs, 'maxUses') == value) return;
    await _set(_webSearchNs, 'maxUses', value);
  }

  Future<void> _commitBaseUrl(String raw) async {
    final text = raw.trim();
    if (text == _data.stringOf(_webSearchNs, 'baseURL')) return;
    if (text.isEmpty) {
      await _unset(_webSearchNs, 'baseURL');
      return;
    }
    await _set(_webSearchNs, 'baseURL', text);
  }

  Future<void> _commitLegacyKey(String raw) async {
    if (!_legacyKeyWritable || raw.isEmpty) return;
    final secretKey = _secretFieldOf(_data.dictOf(_webSearchNs));
    if (secretKey != null) {
      await _set(_webSearchNs, secretKey, raw);
      return;
    }
    try {
      await widget.client.rpc('credentials/set', <String, dynamic>{
        'ref': _legacyKeyRef,
        'value': raw,
      });
      await _readLegacyCredential();
      if (mounted) _legacyKey.clear();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('保存失败：${e.toString()}', maxLines: 3)),
      );
    }
  }

  // ---------------------------------------------------------------- 视图

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    if (_data.loading) {
      return const Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 1.6),
        ),
      );
    }
    final rows = <Widget>[_header(pal)];
    if (_data.error != null) {
      rows.add(const SizedBox(height: 6));
      rows.add(
        Text(
          '读取设置失败：${_data.error!}',
          style: TextStyle(fontSize: 12, height: 18 / 12, color: DshColors.error),
        ),
      );
    }
    if (!_webServed) {
      // 原版整页只在 Host 服务 web 时注册（index.ts:72），否则这一页不存在。
      rows.add(const SizedBox(height: 16));
      rows.add(
        Text(
          _unavailable,
          style: TextStyle(
            fontSize: 12,
            height: 18 / 12,
            color: pal.labelTertiary,
          ),
        ),
      );
    } else {
      rows.addAll(_searchRows(pal));
      // .section + .section { margin-top: 32px }（WebSearchCard.module.css:16-18）。
      rows.add(const SizedBox(height: 32));
      rows.addAll(_fetchRows(pal));
    }
    return ListView(padding: EdgeInsets.zero, children: rows);
  }

  Widget _header(DshPalette pal) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _title,
          style: TextStyle(
            fontSize: 16,
            height: 24 / 16,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          _description,
          style: TextStyle(fontSize: 14, height: 22 / 14, color: pal.labelTertiary),
        ),
      ],
    );
  }

  /// 区块标题：14/20 w500（css:20-26 .sectionTitle）。
  Widget _sectionTitle(DshPalette pal, String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 14,
          height: 20 / 14,
          fontWeight: FontWeight.w500,
          color: pal.labelPrimary,
        ),
      ),
    );
  }

  List<Widget> _searchRows(DshPalette pal) {
    final selected = _data.stringOf(_webNs, 'searchProvider');
    final kind = _searchKind;
    final auto = _composed(_webNs, 'searchProvider').isEmpty;
    final rows = <Widget>[
      _sectionTitle(pal, _searchSection),
      _providerDropdown(
        pal,
        field: 'searchProvider',
        selected: selected,
        options: _options(_searchProviders, selected, false),
        auto: auto,
      ),
    ];
    if (auto && selected.isEmpty) {
      rows.add(_hint(pal, _searchAutoHint)); // WebSearchCard.tsx:77
    } else if (_providerDescriptions[selected] != null) {
      rows.add(_hint(pal, _providerDescriptions[selected]!));
    }
    if (kind == _SearchKind.plugin) rows.add(_hint(pal, _pluginProviderHint));
    // 指南链接：DeepSeek Search API 选中或自动选择时显示
    // （WebSearchCard.tsx:78-80）。
    if (kind == _SearchKind.deepseek || (auto && selected.isEmpty)) {
      rows.add(_guideLink(pal));
    }
    if (_providersFailed) rows.add(_readFailure(pal));
    if (kind == _SearchKind.deepseek) rows.add(_deepseekSearchPanel(pal));
    if (kind == _SearchKind.legacy) rows.add(_legacyPanel(pal));
    return rows;
  }

  List<Widget> _fetchRows(DshPalette pal) {
    final selected = _data.stringOf(_webNs, 'fetchProvider');
    final kind = _fetchKind;
    final auto = _composed(_webNs, 'fetchProvider').isEmpty;
    final rows = <Widget>[
      _sectionTitle(pal, _fetchSection),
      _providerDropdown(
        pal,
        field: 'fetchProvider',
        selected: selected,
        options: _options(_fetchProviders, selected, true),
        auto: auto,
      ),
    ];
    if (_providerDescriptions[selected] != null) {
      rows.add(_hint(pal, _providerDescriptions[selected]!));
    }
    if (kind == _FetchKind.plugin) rows.add(_hint(pal, _pluginProviderHint));
    if (_providersFailed) rows.add(_readFailure(pal));
    if (kind == _FetchKind.deepseek) rows.add(_deepseekFetchPanel(pal));
    return rows;
  }

  /// provider 菜单（WebSearchCard.tsx:263-296 的 ProviderSelect）。
  Widget _providerDropdown(
    DshPalette pal, {
    required String field,
    required String selected,
    required List<_ProviderOption> options,
    required bool auto,
  }) {
    final items = <DshMenuEntry>[
      // 自动选择项只在部署未组成 provider 时出现（WebSearchCard.tsx:283）。
      if (auto)
        DshMenuEntry(
          label: _providerAuto,
          selected: selected.isEmpty,
          onTap: () => unawaited(_selectProvider(field, _autoId)),
        ),
      for (final option in options)
        DshMenuEntry(
          label: option.missing
              // providerMissing 文案：locales.ts:82 是 '{id}（未加载）'。
              ? '${_providerLabels[option.id] ?? option.id}（未加载）'
              : (_providerLabels[option.id] ?? option.id),
          selected: option.id == selected,
          onTap: () => unawaited(_selectProvider(field, option.id)),
        ),
    ];
    DshMenuEntry? current;
    for (final item in items) {
      if (item.selected) current = item;
    }
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 4),
      child: _Dropdown(
        pal: pal,
        items: items,
        // valueLabel：选中项的名字，未选中时是「自动选择」
        // （WebSearchCard.tsx:289）。
        valueLabel: current?.label ?? _providerAuto,
        enabled: true,
      ),
    );
  }

  /// Search 区灰面板：count + 计费（WebSearchCard.tsx:81-92）。
  Widget _deepseekSearchPanel(DshPalette pal) {
    return _panel(pal, <Widget>[
      _field(
        pal,
        label: _countLabel,
        hint: _countHint,
        invalidLabel: _invalid.contains('count') ? _invalidCount : null,
        overridden: _data.overridden(_webApiNs, 'count'),
        onReset: () => unawaited(_unset(_webApiNs, 'count')),
        control: _textField(
          pal,
          controller: _count,
          hint: '10',
          enabled: _apiServed,
          onCommit: _commitCount,
        ),
      ),
      _billingField(pal, 'search'),
      ..._advancedOverrideRows(pal, 'search'),
    ]);
  }

  /// Fetch 区灰面板：计费（WebSearchCard.tsx:124-129）。
  Widget _deepseekFetchPanel(DshPalette pal) {
    return _panel(pal, <Widget>[
      _billingField(pal, 'fetch'),
      ..._advancedOverrideRows(pal, 'fetch'),
    ]);
  }

  /// legacy Messages 搜索面板：密钥 / Base URL / 搜索次数上限
  /// （WebSearchCard.tsx:93-116）。
  Widget _legacyPanel(DshPalette pal) {
    return _panel(pal, <Widget>[
      _field(
        pal,
        label: _credential,
        // 原版 hint 带凭据引用（WebSearchCard.tsx:96）。
        hint: _legacyKeyHint.replaceAll('{ref}', _legacyKeyRef),
        state: _legacyKeyWritable
            ? (_legacyKeyConfigured ? _apiKeySet : _apiKeyUnsetApi)
            : null,
        control: _textField(
          pal,
          controller: _legacyKey,
          hint: 'sk-…',
          obscure: true, // 密钥必须遮挡（models_section.dart:564-569 同一做法）
          enabled: _legacyKeyWritable,
          onCommit: _commitLegacyKey,
        ),
      ),
      _field(
        pal,
        label: _baseUrlLabel,
        hint: _baseUrlHint,
        overridden: _data.overridden(_webSearchNs, 'baseURL'),
        onReset: () => unawaited(_unset(_webSearchNs, 'baseURL')),
        control: _textField(
          pal,
          controller: _baseUrl,
          hint: 'https://api.deepseek.com/anthropic/v1',
          enabled: _legacyServed,
          onCommit: _commitBaseUrl,
        ),
      ),
      _field(
        pal,
        label: _maxUsesLabel,
        hint: _maxUsesHint,
        invalidLabel: _invalid.contains('maxUses') ? _invalidMaxUses : null,
        overridden: _data.overridden(_webSearchNs, 'maxUses'),
        onReset: () => unawaited(_unset(_webSearchNs, 'maxUses')),
        control: _textField(
          pal,
          controller: _maxUses,
          hint: '5',
          enabled: _legacyServed,
          onCommit: _commitMaxUses,
        ),
      ),
    ]);
  }

  /// 回车/失焦才写回：每敲一个字都发 settings/update 会把 CAS revision 推高
  /// （image_section.dart:204-215 同一套做法）。
  Widget _textField(
    DshPalette pal, {
    required TextEditingController controller,
    required String hint,
    required Future<void> Function(String) onCommit,
    bool obscure = false,
    bool enabled = true,
  }) {
    return Focus(
      onFocusChange: (focused) {
        if (!focused) unawaited(onCommit(controller.text));
      },
      child: SettingsTextField(
        pal: pal,
        controller: controller,
        hint: hint,
        obscure: obscure,
        enabled: enabled,
        onSubmitted: (v) => unawaited(onCommit(v)),
      ),
    );
  }

  /// 一个能力自己的端点字段（YAML-only，页面只读）改写了该能力的计费来源：
  /// 非空即标签旁给出「已被 {fields} 覆盖」并把菜单锁住
  /// （WebSearchCard.tsx:203-241 的 BillingField、controller:472-479）。
  List<Widget> _advancedOverrideRows(DshPalette pal, String capability) {
    final names = <String>[
      for (final field in <String>[
        '${capability}BaseURL',
        '${capability}ApiKeyEnv',
      ])
        if (_data.stringOf(_webApiNs, field).isNotEmpty) field,
    ];
    if (names.isEmpty) return const <Widget>[];
    // 任务要求「端点字段只读展示」：原版只用 tag 列出字段名，这里再摊一行值。
    return <Widget>[
      for (final name in names)
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text(
            '$name = ${_data.stringOf(_webApiNs, name)}',
            style: TextStyle(
              fontFamily: DshFonts.code,
              fontSize: 12,
              height: 18 / 12,
              color: pal.labelTertiary,
            ),
          ),
        ),
    ];
  }

  Widget _billingField(DshPalette pal, String capability) {
    final field = '${capability}Billing';
    final composed = _data.stringOf(_webApiNs, field);
    final value = _billings.contains(composed) ? composed : 'auto';
    final overrideNames = <String>[
      for (final name in <String>[
        '${capability}BaseURL',
        '${capability}ApiKeyEnv',
      ])
        if (_data.stringOf(_webApiNs, name).isNotEmpty) name,
    ];
    final locked = overrideNames.isNotEmpty;
    final items = <DshMenuEntry>[
      for (final mode in _billings)
        DshMenuEntry(
          label: _billingLabels[mode]!,
          selected: mode == value,
          onTap: () => unawaited(_selectBilling(capability, mode)),
        ),
    ];
    return _field(
      pal,
      label: _billing,
      // billingAdvancedOverride：locales.ts:113 / WebSearchCard.tsx:226-231，
      // 中文分隔符是「、」（WebSearchCard.tsx:201 的 FIELD_SEPARATOR）。
      trailing: locked
          ? Text(
              '已被 ${overrideNames.join('、')} 覆盖',
              style: TextStyle(
                fontSize: 11,
                height: 16 / 11,
                color: pal.labelTertiary,
              ),
            )
          : null,
      hint: _billingHints[value], // 选中计费的说明（WebSearchCard.tsx:238）
      control: _Dropdown(
        pal: pal,
        items: items,
        valueLabel: _billingLabels[value]!,
        enabled: !locked, // 端点字段覆盖时锁住菜单（WebSearchCard.tsx:234）
      ),
    );
  }

  /// 面板：bg-module-platform、左右 16、r12，字段间 0.5 分隔线
  /// （WebSearchCard.module.css:82-102）。
  Widget _panel(DshPalette pal, List<Widget> fields) {
    final children = <Widget>[];
    for (var i = 0; i < fields.length; i++) {
      if (i > 0) children.add(Container(height: 0.5, color: pal.borderL2));
      children.add(fields[i]);
    }
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: pal.modulePlatform,
        borderRadius: BorderRadius.circular(DshRadius.md),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }

  /// 面板里的一个字段：标签行（+ 已覆盖/恢复默认/tag）+ 控件 + 说明
  /// （css:91-122；WebSearchCard.tsx:83-114）。
  Widget _field(
    DshPalette pal, {
    required String label,
    required Widget control,
    String? hint,
    String? invalidLabel,
    String? state,
    Widget? trailing,
    bool overridden = false,
    VoidCallback? onReset,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.5,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
              if (overridden) ...[
                Text(
                  _overridden,
                  style: TextStyle(
                    fontSize: 11,
                    height: 16 / 11,
                    color: pal.labelTertiary,
                  ),
                ),
                if (onReset != null) ...[
                  const SizedBox(width: 8),
                  GestureDetector(
                    onTap: onReset,
                    behavior: HitTestBehavior.opaque,
                    child: Text(
                      _reset,
                      style: TextStyle(
                        fontSize: 11,
                        height: 16 / 11,
                        color: pal.businessPrimary,
                      ),
                    ),
                  ),
                ],
              ],
              if (trailing != null) ...[const SizedBox(width: 8), trailing],
            ],
          ),
          const SizedBox(height: 6),
          control,
          if (state != null) ...[
            const SizedBox(height: 4),
            Text(
              state,
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: pal.labelTertiary,
              ),
            ),
          ],
          if (invalidLabel != null) ...[
            const SizedBox(height: 4),
            Text(
              invalidLabel,
              style: TextStyle(fontSize: 12, height: 1.5, color: DshColors.error),
            ),
          ],
          if (hint != null) ...[
            const SizedBox(height: 4),
            Text(
              hint,
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: pal.labelTertiary,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _hint(DshPalette pal, String text) {
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Text(
        text,
        style: TextStyle(fontSize: 12, height: 1.5, color: pal.labelTertiary),
      ),
    );
  }

  /// 「网页搜索与获取指南」链接（WebSearchCard.tsx:79）。
  ///
  /// 手机端没有 url_launcher（dsh-flutter/pubspec.yaml:14-31 的依赖里没有它），
  /// 所以把链接文字与 URL 一起摊出来，点一下复制；不假装能跳转。
  Widget _guideLink(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: GestureDetector(
        onTap: () async {
          await Clipboard.setData(const ClipboardData(text: _searchGuideUrl));
          if (!mounted) return;
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            const SnackBar(
              content: Text('已复制链接：$_searchGuideUrl', maxLines: 2),
            ),
          );
        },
        behavior: HitTestBehavior.opaque,
        child: Text(
          '$_searchGuide（$_searchGuideUrl）',
          style: TextStyle(fontSize: 12, height: 1.5, color: pal.businessPrimary),
        ),
      ),
    );
  }

  /// provider 列表读取失败：错误色提示 + 重试（WebSearchCard.tsx:248-255、293）。
  Widget _readFailure(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              _providersFailedLabel,
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: DshColors.error,
              ),
            ),
          ),
          GestureDetector(
            onTap: () => unawaited(_readProviders()),
            behavior: HitTestBehavior.opaque,
            child: Container(
              height: 26,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(DshRadius.sm),
                border: Border.all(color: pal.borderL3, width: 0.5),
              ),
              alignment: Alignment.center,
              child: Text(
                _retry,
                style: TextStyle(
                  fontSize: 11,
                  height: 16 / 11,
                  color: pal.labelPrimary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 菜单里的一行 provider（controller:134-144 的 WebProviderOption）。
class _ProviderOption {
  const _ProviderOption({required this.id, required this.missing});

  final String id;

  /// 选中的 id 已不被 Host 注册（controller:142-143）。
  final bool missing;
}

/// 全宽下拉：34 高、r12、0.5 描边、13 号字
/// （WebSearchCard.module.css:35-75 的 .selector）。
///
/// 不复用 SettingsSelector（settings_rows.dart:121-188）：那是 36 高、宽度随内容，
/// 与原版这一页的 34 高全宽 selector 不同源。
class _Dropdown extends StatelessWidget {
  const _Dropdown({
    required this.pal,
    required this.items,
    required this.valueLabel,
    required this.enabled,
  });

  final DshPalette pal;
  final List<DshMenuEntry> items;
  final String valueLabel;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final pill = Container(
      height: 34,
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        // 原版 background 是 --dsw-alias-bg-layer-3（css:45）；DshPalette 没有
        // 这个 token，取最接近的组合平台底色，不新造颜色。
        color: pal.modulePlatform,
        borderRadius: BorderRadius.circular(DshRadius.md),
        border: Border.all(color: pal.borderL4, width: 0.5),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              valueLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                height: 1.5,
                color: pal.labelPrimary,
              ),
            ),
          ),
          Icon(Icons.keyboard_arrow_down, size: 14, color: pal.labelTertiary),
        ],
      ),
    );
    if (!enabled) return Opacity(opacity: 0.4, child: pill);
    return DshMenuAnchor(pal: pal, minWidth: 180, items: items, child: pill);
  }
}
