import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../dsh/client.dart';
import '../../dsh/models.dart';
import '../../dsh/theme.dart';
import '../model_badge_row.dart' show ModelBadgeView, modelBadgeOf;
import 'model_capabilities_page.dart';
import 'model_catalog_editor.dart';
import 'model_protocols.dart';
import 'provider_catalog.dart';
import 'auxiliary_model_section.dart';
import 'settings_data.dart';
import 'settings_rows.dart';

/// 「模型」section —— 对齐原版 `dsh-client-ui-settings-models` 的 ModelsSection。
///
/// # 原版结构（逐条带 file:line）
///
/// **区块头**（`ui-settings-models/src/client/ModelsSection.tsx:413-418` →
/// `ui-settings-models/src/client/ModelsSection.module.css:1020-1024` 的 `.sectionHeader`
/// 与 `:14-27` 的 `.title`/`.intro`）。
///
/// √ 校正（原引用 `ModelsSection.module.css:6-27` 对应的是 `.section` 与 `.title`/`.intro`：
/// `.section` 在 `:6-12`，`gap: 12px` 在 `:9`、`max-width: 720px` 在 `:10`，
/// 与旧注释「区块 gap 12、max-width 720」一致；`.sectionHeader` 另在 `:1020-1024`，`gap: 4px`）。
///
/// 标题 `.title` 16/24 w500（`:14-20`）、简介 `.intro` 14/22 label-tertiary（`:22-27`）。
/// 文案取原版 `ui-settings-models/src/client/locales.ts` 的 zh 字典
/// （`title` 在 `:187`=「模型」、`intro` 在 `:188`=「填入各提供商的 API 密钥即可使用其模型。」）。
///
/// **provider 卡片**（`ModelsSection.tsx:464-565`）：
/// 卡头一行 = 显示名（14/22 w500，`.rowName`）+「自定义」标签（仅手工声明的路由，
/// `ModelsSection.tsx:471-473`）+ 凭据圆点（8×8，已配置=success / 缺失=error，
/// `ModelsSection.tsx:483-501`）+ 右侧「编辑 / 删除」（28 高 / r8 / 12px，
/// `ModelsSection.module.css:206-214`）；卡片本体 `padding:12px 14px`、r20、
/// 0.5px `settings-card-stroke`（`ModelsSection.module.css:54-62`）。
/// 「删除」只在用户层拥有该 profile 时出现（`row.removable`，
/// `ModelsSection.tsx:526-543`）。
///
/// **删除确认**（`ModelsSection.tsx:721-754` + locale/zh.json:193-197）：
/// 标题「删除 {provider}？」、说明「删除 {provider} 会移除其配置；其使用的凭证
/// （如有）由其他位置管理，将会保留。」、确认「删除 {provider}」。
///
/// **编辑器卡片**（`ProviderEditor.tsx:646-688` → `.editor`，
/// `ModelsSection.module.css:240-247`）：r16、`bg-module-platform`、
/// `padding:14px 16px`、字段 gap 14。字段顺序照 `curatedFields`
/// （`ProviderEditor.tsx:481-641`）：
/// 1. API 密钥（`ProviderEditor.tsx:484-518`；可显隐 —— `ApiKeyInput.tsx:29-66`，
///    已存密钥只显示掩码占位、可整把清除 —— `ApiKeyInput.tsx:41-49`）；
/// 2. 「模型」段（默认展开）：模型目录（`ProviderEditor.tsx:617-639`）；
///    以及「高级设置」段（默认折叠，`ProviderEditor.tsx:519-524`）：
///    显示名称（`ProviderEditor.tsx:528-551`，**仅自定义路由**）、
///    API 地址（`ProviderEditor.tsx:552-570`）、API 协议（`ProviderEditor.tsx:573-595`，
///    **仅自定义路由**）。（rc2 把原来单一折叠区拆成这两段，模型目录已移到上方「模型」段。）
///
/// **添加流程**（`ModelsSection.tsx:568-719`）：一个「添加模型提供商」按钮，卡内
/// 模式切换 `addCatalog`「第三方模型提供商」/ `addCustom`「自定义模型 API」
/// （`ModelsSection.tsx:573-610`）。本内核没有「内置目录」这层 schema，只剩自定义
/// 一条路径，因此直接用 `addCustom` 的文案与字段集（`CustomProviderCard.tsx:230-338`）。
///
/// **默认 provider**：原版没有「点卡片设默认」的交互 —— 默认选择属于
/// `agentDefaultModel`（`dsh-agent-default-model/src/index.ts:24-31` 的
/// provider/model/reasoningEffort），模型行按 account→official→其它 排序
/// （`store.ts:73-76`）。本内核用 `models.default_provider` 表达默认
/// （engine.cc:1422-1431 读取它来覆盖 llm namespace），所以这里只给一颗「默认」
/// 徽标 + 一个「设为默认」文字动作，不发明原版没有的「点整卡设默认」。
///
/// # 数据面
/// `models` namespace（内核 `src/settings/endpoints.cc:393-444` 注册）：
/// `providers` 对象数组，每项 id/name/base_url/protocol/thinking_format/api_key/
/// headers/models[]；`models[]` 每项 id/context_window/max_output/input_types/
/// reasoning/display_name。
class ModelsSection extends StatefulWidget {
  const ModelsSection({super.key, required this.pal, required this.client});

  final DshPalette pal;
  final DshClient client;

  @override
  State<ModelsSection> createState() => _ModelsSectionState();
}

/// 一条 provider 的编辑草稿：字段集 = 原版 `ProviderEditor` 的 draft
/// （baseURL / apiKey / displayName / api / models / retryPolicy 里本内核有的那些）
/// 加路由 id（原版 `CustomProviderCard` 的 `route`，`CustomProviderCard.tsx:114`）。
class _ProviderDraft {
  _ProviderDraft({this.originalIndex});

  /// 被编辑的 provider 在原数组里的下标；null = 新增。
  final int? originalIndex;

  final TextEditingController route = TextEditingController();
  final TextEditingController name = TextEditingController();
  final TextEditingController baseUrl = TextEditingController();
  final TextEditingController apiKey = TextEditingController();
  final TextEditingController headers = TextEditingController();

  String protocol = kModelProtocols.first.id;
  String thinkingFormat = '';

  /// 用户点了「清除密钥」：写回时把 api_key 置空串（原版 `saved.clear`，
  /// `ApiKeyInput.tsx:48-49`）。
  bool clearKey = false;

  List<Map<String, dynamic>> models = <Map<String, dynamic>>[];

  void dispose() {
    route.dispose();
    name.dispose();
    baseUrl.dispose();
    apiKey.dispose();
    headers.dispose();
  }
}

class _ModelsSectionState extends State<ModelsSection> {
  late final SettingsData _data = SettingsData(widget.client);

  /// 当前界面语言（badge 译文按它取，原版 `resolveText` 的语言来源就是
  /// `language.locale`，`dsh-client-locale/src/client/index.ts:215-221`）。
  String get _uiLocale => _data.stringOf('language', 'locale', 'zh');

  /// 该 provider 的模型目录是否已自定义（原版 `props.overridden`，
  /// `ModelListEditor.tsx:316-322`）：取 `models/describe` 的 `user` 层里
  /// 同下标 provider 是否带 `models` 键（存在即覆盖，见 `modelsCatalogOverridden`）。
  bool _catalogOverridden(_ProviderDraft d) {
    final int? index = d.originalIndex;
    if (index == null) return false;
    final Object? user = _data.viewOf('models')['user'];
    if (user is! Map) return false;
    final Object? providers = user['providers'];
    if (providers is! List || index >= providers.length) return false;
    return modelsCatalogOverridden(asMap(providers[index]));
  }

  bool _saving = false;

  /// 正在编辑的 provider 下标；null 表示没在编辑。
  int? _editing;

  /// 服务端返回的 `api_key` 永远拿不到明文（store.h:36-42 的 secret 槽位），
  /// 所以「已配置」只能看 `secrets[]` 或非空值。
  bool _editingKeySet = false;

  _ProviderDraft? _draft;

  bool _fetching = false;

  /// 添加卡片的当前模式（原版 `AddMode = 'catalog' | 'custom'`，
  /// `ModelsSection.tsx:60`，初值 'catalog'）。
  ///
  /// 原版两种方式都可用时由 SegmentedControl 切换（`ModelsSection.tsx:573-598`）；
  /// 只剩一种时模式被 [resolveAddMode] 钉死，切换控件照样画（`bothOffered` 为真）。
  AddProviderMode _addMode = AddProviderMode.catalog;

  /// 草稿对应的目录项 id（原版 `draft.target.provider`）；空串 = 还没选（或用户手填的）。
  String _catalogId = '';

  @override
  void initState() {
    super.initState();
    _data.addListener(_onData);
    unawaited(_data.load());
  }

  @override
  void dispose() {
    _data.removeListener(_onData);
    _draft?.dispose();
    _data.dispose();
    super.dispose();
  }

  void _onData() {
    if (mounted) setState(() {});
  }

  List<Map<String, dynamic>> get _providers {
    final raw = _data.valueOf('models', 'providers');
    if (raw is! List) return const <Map<String, dynamic>>[];
    return raw.map(asMap).toList(growable: false);
  }

  String get _defaultProviderId => _data.stringOf('models', 'default_provider');

  // ------------------------------------------------------------ 只读判定

  /// 该 provider 的 `api_key` 是否已配置。
  ///
  /// 两个来源都查：
  /// 1. `secrets[]` 里 path 前缀命中 `providers[<i>].api_key` 且 `set == true`；
  /// 2. `value.providers[<i>].api_key` 是非空串。
  ///
  /// 为什么两条都要：内核 `models` 里 `api_key` 注册成普通 StringField
  /// （settings/endpoints.cc:405），脱敏只对 `role:'secret'` 生效
  /// （store.cc:154-165 的 ExtractSecretPaths），所以眼下值本身可能就在 value 里；
  /// 一旦内核把它改成 SecretField，值会消失、只剩 secrets 槽位。两条都查，
  /// 两种情况都不会误报成「未配置」。
  bool _keyConfigured(Map<String, dynamic> provider, int index) {
    final direct = provider['api_key'];
    if (direct is String && direct.isNotEmpty) return true;
    for (final slot in (_data.viewOf('models')['secrets'] as List? ??
        const <Object?>[])) {
      final m = asMap(slot);
      final path = (m['path'] as List? ?? const <Object?>[])
          .whereType<String>()
          .toList();
      if (path.length == 3 &&
          path[0] == 'providers' &&
          path[1] == '$index' &&
          path[2] == 'api_key' &&
          m['set'] == true) {
        return true;
      }
    }
    return false;
  }

  bool _isDefault(Map<String, dynamic> p) =>
      (p['id'] as String? ?? '') == _defaultProviderId;

  String _displayName(Map<String, dynamic> p, int i) {
    final name = p['name'] as String? ?? '';
    if (name.isNotEmpty) return name;
    final id = p['id'] as String? ?? '';
    return id.isEmpty ? 'provider-${i + 1}' : id;
  }

  // ------------------------------------------------------------ 写回

  Future<void> _commit(
    List<Map<String, dynamic>> next, {
    String? def,
    String? message,
  }) async {
    setState(() => _saving = true);
    // 审计 #49：providers 与 default_provider 必须在**同一条** settings/update patch 里
    // 一次写入（同一个 expectedRevision）。内核 SettingsStore::Update 对整份 patch 做一次
    // 浅合并 + 一次 Commit —— 不再出现「providers 已落库、default_provider 失败」的半提交
    // （旧实现拆成两次 save，第二次失败就停在一半，重试还会先撞 CAS）。
    final Map<String, Object?> patch = <String, Object?>{
      'providers': next,
      'default_provider': ?def,
    };
    final String? err = await _data.savePatch('models', patch);
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (err == null) _closeEditor();
    });
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (err != null) {
      messenger?.showSnackBar(
        SnackBar(content: Text('保存失败：$err', maxLines: 3)),
      );
      return;
    }
    messenger?.showSnackBar(SnackBar(content: Text(message ?? '已保存')));
  }

  void _closeEditor() {
    _editing = null;
    _draft?.dispose();
    _draft = null;
    _editingKeySet = false;
    _catalogId = '';
  }

  // ------------------------------------------------------------ 打开编辑器

  void _startAdd() {
    _draft?.dispose();
    setState(() {
      _draft = _ProviderDraft();
      _editing = -1;
      _editingKeySet = false;
      // 原版卡片每次打开都落在 `addMode` 的当前值（`ModelsSection.tsx:573-598`），
      // 目录草稿也重新从第一行可添加项算起：
      // `ModelsSection.tsx:399-405` 的 `editing === undefined` 分支。
      _catalogId = _addableOf().isEmpty ? '' : _addableOf().first.id;
    });
  }

  // ------------------------------------------------------------ 目录项 / 添加方式

  /// 卡片上真正显示的添加方式（原版 `mode = bothOffered ? addMode : customOffered ? 'custom' : 'catalog'`，`ModelsSection.tsx:386-391`）。
  AddProviderMode get _shownAddMode => resolveAddMode(
        catalogOffered: true,
        customOffered: true,
        chosen: _addMode,
      );

  /// 仍可添加的目录项（原版 `addable`，`ModelsSection.tsx:370-373` 只排除已配置的行）。
  List<ProviderCatalog> _addableOf() => addableCatalog(<String>[
        for (final Map<String, dynamic> p in _providers) p['id'] as String? ?? '',
      ]);

  /// 选中一个目录项（原版 `picked`，`ModelsSection.tsx:626-631` → `setEditing`）：
  /// 目录行把**地址与协议**填进草稿（原版目录行自己带 baseUrl 与 api，
  /// `ProviderEditor.tsx:552-570` / `:573-595` 显示的就是这两个值），
  /// 然后照原版 ProviderEditor 的同一动作走一遍 `models/fetch` 把该提供商的模型
  /// 并入模型目录——不拉的话用户拿到的是一张没有模型目录的卡片。
  void _selectCatalog(ProviderCatalog c) {
    final d = _draft;
    if (d == null) return;
    setState(() {
      _catalogId = c.id;
      // 地址与标识来自目录行本身（内核 providers[].id / base_url / protocol，
      // settings/endpoints.cc:393-444）；名字留空，保存时按 id 回落显示名。
      if (d.route.text.isEmpty) d.route.text = c.id;
      d.name.text = '';
      d.baseUrl.text = c.baseUrl;
      d.protocol = c.protocol;
    });
    unawaited(_fetchFromUpstream());
  }

  /// 「恢复默认模型」（原版 `ModelListEditor.tsx:324-335` 的 onReset →
  /// `DeepSeekModelsEditor.tsx:162-165` 的 `props.onReset()`）：
  /// 清掉草稿里的模型目录并重新拉一遍适配器默认目录（原版由宿主重读目录）。
  void _resetModels() {
    final d = _draft;
    if (d == null) return;
    setState(() => d.models = <Map<String, dynamic>>[]);
    unawaited(_fetchFromUpstream());
  }

  void _startEdit(int i) {
    final p = _providers[i];
    _draft?.dispose();
    final d = _ProviderDraft(originalIndex: i)
      ..route.text = p['id'] as String? ?? ''
      ..name.text = p['name'] as String? ?? ''
      ..baseUrl.text = p['base_url'] as String? ?? ''
      ..headers.text = p['headers'] as String? ?? ''
      ..protocol = p['protocol'] as String? ?? kModelProtocols.first.id
      ..thinkingFormat = p['thinking_format'] as String? ?? ''
      ..models = _capabilityList(p['models']);
    setState(() {
      _draft = d;
      _editing = i;
      _editingKeySet = _keyConfigured(p, i);
    });
  }

  /// 把 upstream 的 models 数组解析成能力对象列表。
  ///
  /// 上游可能给两种形状：
  ///   * 完整对象 `{id, display_name, context_window, max_output, ...}`
  ///     （内核 `models/fetch` 探测到的，或用户之前存过的）；
  ///   * 裸字符串 `"deepseek-chat"`（provider 的 /v1/models 只回 id 时）。
  ///
  /// **裸字符串必须补默认能力**，不能只留 `{id}`：`_validate` 要求
  /// `context_window` / `max_output` 都是正整数（对齐内核
  /// src/settings/endpoints.cc 的 schema），只留 id 会让保存**永远失败**，
  /// 报「模型 1：上下文窗口必须是正数」——实机点「获取可用模型」后再保存
  /// 就是这个现象（模型卡显示「上下文 0 · 输出 0」）。
  static List<Map<String, dynamic>> _capabilityList(Object? raw) {
    if (raw is! List) return <Map<String, dynamic>>[];
    return raw.map((Object? e) {
      if (e is Map) {
        // 已有对象也要补齐缺失的能力字段（旧配置可能缺）。
        final m = Map<String, dynamic>.from(e);
        final id = (m['id'] as String? ?? '').trim();
        final defaults = _defaultModelRow(id);
        for (final entry in defaults.entries) {
          if (entry.key == 'id') continue;
          if (!m.containsKey(entry.key) || m[entry.key] == null) {
            m[entry.key] = entry.value;
          }
        }
        return m;
      }
      return _defaultModelRow(e.toString());
    }).toList();
  }

  /// 给一条模型行补齐缺失的能力字段（不改已有值）。
  ///
  /// 用途见 [_fetchFromUpstream]：已存在的行要保留用户调过的值，但缺的字段
  /// 必须补上，否则 `_validate` 会挡住保存。
  static Map<String, dynamic> _withDefaults(Map<String, dynamic> m) {
    final id = (m['id'] as String? ?? '').trim();
    final out = Map<String, dynamic>.from(m);
    for (final entry in _defaultModelRow(id).entries) {
      if (entry.key == 'id') continue;
      if (!out.containsKey(entry.key) || out[entry.key] == null) {
        out[entry.key] = entry.value;
      }
    }
    return out;
  }

  /// 新模型行的默认能力，字段名与默认值对齐内核 schema
  /// （`src/settings/endpoints.cc:416-433`）。
  static Map<String, dynamic> _defaultModelRow(String id) => <String, dynamic>{
    'id': id,
    'display_name': '',
    'context_window': 128000,
    'max_output': 8192,
    'input_types': <String>['text'],
    'reasoning': 'none',
  };

  /// 从上游拉模型列表（`models/fetch`，内核 src/core/shell_ops.cc:683-884）。
  ///
  /// 对应原版 `ModelListEditor.tsx:211-238` 的 `fetchModels`：问端点要候选，
  /// 把回复当候选而不是直接写配置。原版弹可搜索/全选的勾选框
  /// （`ModelListEditor.tsx:395-454`）；手机窄屏改成「并入当前列表」，
  /// 已存在的 id 保留其能力字段（原版 `ModelListEditor.tsx:262-267` 同样让
  /// 用户调过的行赢过上游数字），上游没列出的行也留在末尾
  /// （`ModelListEditor.tsx:255-263`）。
  Future<void> _fetchFromUpstream() async {
    final d = _draft;
    if (d == null) return;
    final baseUrl = d.baseUrl.text.trim();
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (baseUrl.isEmpty) {
      // 原版 fetchNeedsBaseUrl（`ui-settings-models/src/client/locales.ts:319`）。
      messenger?.showSnackBar(
        const SnackBar(content: Text('请先填写 API 地址，再获取。')),
      );
      return;
    }
    setState(() => _fetching = true);
    final ids = await widget.client.fetchModels(
      baseUrl,
      apiKey: d.apiKey.text.isEmpty ? null : d.apiKey.text,
      protocol: d.protocol,
    );
    if (!mounted) return;
    setState(() => _fetching = false);
    if (ids == null) {
      messenger?.showSnackBar(
        SnackBar(
          content: Text(widget.client.fetchModelsError ?? '获取失败', maxLines: 3),
        ),
      );
      return;
    }
    if (ids.isEmpty) {
      // 原版 fetchEmpty（`ui-settings-models/src/client/locales.ts:320`）。
      messenger?.showSnackBar(
        const SnackBar(content: Text('该提供商没有列出任何模型，请手动添加。')),
      );
      return;
    }
    final byId = <String, Map<String, dynamic>>{
      for (final m in d.models)
        if (m['id'] is String && (m['id'] as String).isNotEmpty)
          m['id'] as String: m,
    };
    final merged = <Map<String, dynamic>>[];
    var added = 0;
    for (final id in ids) {
      final existing = byId.remove(id);
      if (existing != null) {
        // 已存在的行原样保留（用户调过的能力字段优先，对齐原版
        // ModelListEditor.tsx:262-267），但**缺字段要补齐**：旧配置或
        // 手写配置可能只有 id，缺 context_window/max_output 会让 _validate
        // 判「上下文窗口必须是正数」，保存永远失败。
        merged.add(_withDefaults(existing));
      } else {
        merged.add(_defaultModelRow(id));
        added++;
      }
    }
    merged.addAll(byId.values);
    setState(() => d.models = merged);
    messenger?.showSnackBar(
      SnackBar(content: Text('拉到 ${ids.length} 个模型，新增 $added 个')),
    );
  }

  /// 打开「模型能力」页。
  ///
  /// 原版把这些字段放在 ModelRow 的展开区（`ModelRow.tsx:153-186`：
  /// contextWindow / maxTokens / inputTypes / reasoningEfforts），
  /// 手机窄屏放不下那个 5 列 grid，所以整组字段搬到独立页，
  /// 字段集与校验一并在 [ModelCapabilitiesPage] 里。
  ///
  /// 两条回来的路径（都与原版「展开区改完 → 提交整表单」同一语义）：
  ///   * **返回箭头**：只回传草稿（写回 `d.models`），不落盘 —— 用户仍然
  ///     可以先改多个字段、回到卡片后一次性点外层「保存」；
  ///   * **能力页「保存」**：`onSave` 先把草稿写回 `d.models`，再立刻调
  ///     [_applyEdit] 走外层 `_commit` 落盘；成功后本轮 `_commit` 会
  ///     [_closeEditor] 拆掉整张卡片，能力页随之 pop（[capabilitiesRoute]），
  ///     所以用户不会停在能力页、也不会出现「存了但卡片还是旧值」。
  ///
  /// 为什么在 `then` 里能等到「保存完才 pop」：onSave 返回的 Future 正是
  /// [_applyEdit] 的 Future（一路 await 到 `_commit` 结束），本页 `_save`
  /// `await` 它之后才结束，于是能力页关闭发生在落盘之后。
  void _openCapabilities() {
    final d = _draft;
    if (d == null) return;
    // 能力页自己的 pop 结果单方面决定不了路由的返回值：返回箭头、系统返回、
    // 保存后的兜底 pop 都可能把结果丢掉。这里用 route.popped 兜住——它能拿到
    // 那次 pop 的 result（含本页 Navigator.pop(_models)），保证草稿一定会写回。
    void writeBack(Object? result) {
      if (result is! List || !mounted) return;
      setState(() {
        d.models = result
            .map((Object? e) => Map<String, dynamic>.from(e as Map))
            .toList();
      });
    }

    final _CapabilitiesRoute capabilitiesRoute = _CapabilitiesRoute(
      onPopped: writeBack,
      builder: (_) => ModelCapabilitiesPage(
        pal: widget.pal,
        models: d.models,
        protocol: d.protocol,
        onSave: (List<Map<String, dynamic>> models) async {
          // 1) 能力页先把它的列表交回来，这里写回 provider 草稿 —— 落盘读的就是它。
          if (!mounted) return;
          setState(() {
            d.models = models;
          });
          // 2) 再让外层立刻落盘（_applyEdit → _commit）。
          await _applyEdit();
        },
      ),
    );
    Navigator.of(context)
        .push<Object?>(capabilitiesRoute)
        .then((Object? result) {
          writeBack(result);
        });
  }

  // ------------------------------------------------------------ 校验

  /// 返回第一条校验失败的文案，全部通过返回 null。
  ///
  /// 顺序与文案都照原版 `CustomProviderCard.tsx:134-171` 的门禁：
  /// 路由 id 合法 `ROUTE_PATTERN`（`CustomProviderCard.tsx:55`，文案
  /// `customRouteInvalid` locale/zh.json:330）→ 不与已有路由重名
  /// （`customRouteTaken`）→ API 地址是 http(s)（`isHttpUrl`
  /// `CustomProviderCard.tsx:67-74`，文案 `customBaseUrlInvalid`）→
  /// 至少一个模型（`customNeedsModels`）；模型行本身照
  /// `validateDeepSeekModels`（`DeepSeekModelsEditor.tsx:86-115`）。
  String? _validate({
    required String route,
    required String baseUrl,
    required List<Map<String, dynamic>> models,
    required Set<String> taken,
    required bool requireModels,
  }) {
    if (!RegExp(r'^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$').hasMatch(route)) {
      return '需以小写字母开头，之后可用小写字母、数字和短横线。';
    }
    if (taken.contains(route)) return '已有提供商使用了这个 ID。';
    final uri = Uri.tryParse(baseUrl);
    if (uri == null ||
        !(uri.scheme == 'http' || uri.scheme == 'https') ||
        uri.host.isEmpty) {
      return '请输入有效的 HTTP 或 HTTPS 地址。';
    }
    // 只有新建时要求至少一个模型：原版 CustomProviderCard.tsx:152-153 的 `ready`
    // 把 `models.length > 0` 当门禁，而编辑已有路由时空列表是合法状态
    // —— `ModelListEditor.tsx:5-7`「An empty list means serve this route's
    // built-in catalog」，ProviderEditor 的 applyOnce 也只在有行时才校验
    // （`ProviderEditor.tsx:329-335`）。
    if (requireModels && models.isEmpty) return '自定义模型 API 至少需要一个模型。';
    final seen = <String>{};
    for (var i = 0; i < models.length; i++) {
      final m = models[i];
      final id = (m['id'] as String? ?? '').trim();
      if (id.isEmpty) return '模型 ${i + 1}：模型 ID 不能为空。';
      if (!seen.add(id)) return '模型 ${i + 1}：模型 ID 不能重复。';
      final name = m['display_name'];
      if (name is String && name.isNotEmpty && name.trim().isEmpty) {
        return '模型 ${i + 1}：显示名称不能为空。';
      }
      final cw = m['context_window'];
      if (cw is! int || cw <= 0) {
        return '模型 ${i + 1}：上下文窗口必须是正数，例如 131072。';
      }
      final mo = m['max_output'];
      if (mo is! int || mo <= 0) {
        return '模型 ${i + 1}：最大输出 token 数必须是正数，例如 8192。';
      }
    }
    return null;
  }

  // ------------------------------------------------------------ 应用

  Future<void> _applyEdit() async {
    final d = _draft;
    if (d == null) return;
    final list =
        _providers.map((e) => Map<String, dynamic>.from(e)).toList();
    final index = d.originalIndex;

    final route = d.route.text.trim();
    final baseUrl = d.baseUrl.text.trim();
    final failure = _validate(
      route: route,
      baseUrl: baseUrl,
      models: d.models,
      taken: <String>{
        for (var i = 0; i < list.length; i++)
          if (i != index) list[i]['id'] as String? ?? '',
      },
      requireModels: index == null,
    );
    if (failure != null) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(failure, maxLines: 3)),
      );
      return;
    }

    final models = <Map<String, dynamic>>[
      for (final m in d.models)
        if ((m['id'] as String? ?? '').trim().isNotEmpty)
          <String, dynamic>{
            ...m,
            'id': (m['id'] as String? ?? '').trim(),
          },
    ];

    // 空串字段不写：内核 schema 里 protocol 的默认值就是 openai
    // （settings/endpoints.cc:398），写空串会把「没说」变成「说了空」。
    final entry = <String, dynamic>{
      'id': route,
      'name': d.name.text.trim(),
      'base_url': baseUrl,
      'protocol': d.protocol,
      if (d.thinkingFormat.isNotEmpty) 'thinking_format': d.thinkingFormat,
      if (d.headers.text.trim().isNotEmpty) 'headers': d.headers.text,
      'models': models,
    };

    // 密钥：原版语义是「输入框留空 = 保持已存的那把」（locale `keySaved`
    // 「使用已保存的 API key。」），只有显式清除才真的删。
    final typedKey = d.apiKey.text.trim();
    if (typedKey.isNotEmpty) {
      entry['api_key'] = typedKey;
    } else if (d.clearKey) {
      entry['api_key'] = '';
    } else if (index != null) {
      final previous = list[index]['api_key'];
      if (previous is String && previous.isNotEmpty) entry['api_key'] = previous;
    } else {
      entry['api_key'] = '';
    }

    if (index == null) {
      list.add(entry);
    } else {
      list[index] = entry;
    }
    final shownName = (entry['name'] as String).isNotEmpty
        ? entry['name'] as String
        : route;
    // 原版 savedProvider（`ui-settings-models/src/client/locales.ts:212`）：「已保存 {provider}。」
    await _commit(list, message: '已保存 $shownName。');
  }

  // ------------------------------------------------------------ 删除 / 默认

  Future<void> _confirmDelete(int i) async {
    final p = _providers[i];
    final id = p['id'] as String? ?? '';
    final label = _displayName(p, i);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: Text('删除 $label？'),
        content: Text('删除 $label 会移除其配置；其使用的凭证（如有）由其他位置管理，将会保留。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('删除 $label'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final list = _providers.map((e) => Map<String, dynamic>.from(e)).toList();
    list.removeAt(i);
    // 删掉的正好是默认项时清空默认：engine.cc:1422-1431 会在 default_provider
    // 指向不存在的 provider 时回落到 llm，但留一个悬空 id 不诚实。
    await _commit(list, def: _defaultProviderId == id ? '' : null);
  }

  Future<void> _setDefault(String id) => _commit(
        _providers.map((e) => Map<String, dynamic>.from(e)).toList(),
        def: id,
        message: '默认模型提供商已设为 $id。',
      );

  // ------------------------------------------------------------ 渲染

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    // 首次进入时**先画页头**（标题「模型」+ 简介），正文位置换成一行
    // 「正在读取设置…」+ 小 spinner。整页只剩一个转圈会让用户以为点击没生效，
    // 慢网时尤其明显。加载完成后照旧走下面的完整列表。
    if (_data.loading) {
      return ListView(
        padding: EdgeInsets.zero,
        children: <Widget>[
          _header(pal),
          const SizedBox(height: 12),
          _loadingLine(pal),
        ],
      );
    }
    final providers = _providers;
    return ListView(
      padding: EdgeInsets.zero,
      children: <Widget>[
        _header(pal),
        if (_data.error != null) ...<Widget>[
          const SizedBox(height: 6),
          Text(
            '加载设置失败：${_data.error}',
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: DshColors.error,
            ),
          ),
        ],
        const SizedBox(height: 12),
        for (var i = 0; i < providers.length; i++) ...<Widget>[
          if (_editing == i && _draft != null)
            _editor(pal, _draft!)
          else
            _providerCard(pal, i, providers[i]),
          const SizedBox(height: 8),
        ],
        if (_editing == -1 && _draft != null) ...<Widget>[
          _editor(pal, _draft!),
          const SizedBox(height: 8),
        ] else
          _addButton(pal),
        // 辅助模型（0.4）：共用默认 + 「会话标题」任务。
        //
        // **移动端布局差异**：原版把辅助模型放在模型页的一张卡里、任务行由各自
        // 插件注册（`ui-settings-models/AuxiliaryModels.tsx` +
        // `ui-session-panel` 的 `conversation.session.panel.environment.row`）；
        // 手机没有插件设置页，所以把共用默认与唯一已消费的任务「会话标题」都放在
        // 这一页。三个未实现的实验任务（翻译/时间线报告/自动审查）内核不注册
        // 对应 namespace，本 section 也不会画空行（`hasNs` 为假时整段不出现）。
        const SizedBox(height: 16),
        AuxiliaryModelSection(
          pal: pal,
          data: _data,
          models: widget.client.modelOptions,
          onChanged: () => setState(() {}),
        ),
      ],
    );
  }

  /// 读取中的一行：18×18 转圈 + 「正在读取设置…」（与 SettingsData.loading 同义）。
  Widget _loadingLine(DshPalette pal) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        const SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 1.6),
        ),
        const SizedBox(width: 8),
        Text(
          '正在读取设置…',
          style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
        ),
      ],
    );
  }

  Widget _header(DshPalette pal) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '模型',
          style: TextStyle(
            fontSize: 16,
            height: 24 / 16,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '填入各提供商的 API 密钥即可使用其模型。',
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            color: pal.labelTertiary,
          ),
        ),
      ],
    );
  }

  Widget _providerCard(DshPalette pal, int i, Map<String, dynamic> p) {
    final name = _displayName(p, i);
    final route = p['id'] as String? ?? '';
    final keySet = _keyConfigured(p, i);
    final isDefault = _isDefault(p);
    final models = p['models'] as List? ?? const <Object?>[];
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: pal.bgBase,
        borderRadius: BorderRadius.circular(DshRadius.xl),
        border: Border.all(color: pal.borderL4, width: 0.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // 原版 `.rowHead`（ModelsSection.module.css:64-68）：`.rowIdentity`
          // （inline-flex，名字 + 标签 + 凭据圆点，min-width:0）+ `.rowActions`
          // （按钮组，flex:none）。桌面宽度足够，两者同排。
          //
          // 实机复现（emulator-5554，320 逻辑宽）：provider 名显示成
          // "DeepS..."（最初是 "De..."）。两个原因叠加：
          //   1. 这行原来写成 `Flexible(名字) ... Spacer() ... 按钮`，
          //      Flexible 与 Spacer 都是 flex:1，剩余宽度被两者平分；
          //   2. 去掉 Spacer 后仍不够：320px 屏的卡片内容宽只有 240px，
          //      而「名字 + 默认标签 + 凭据点 + 编辑 + 删除」并排约需 227px
          //      再加上 ellipsis 余量就溢出。
          //
          // 手机窄屏下把按钮组放到名字行**下方右对齐**。这不是自创交互：
          // 原版 .rowActions 本来就是独立块，只是桌面宽度够没折行；按钮
          // 集合与顺序完全一致，只是折行位置随宽度变。名字因此拿到整行
          // 宽度，"DeepSeek" 不再被截。
          Row(
            children: <Widget>[
              Flexible(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    height: 22 / 14,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              if (isDefault) _tag(pal, '默认', DshColors.success),
              const SizedBox(width: 6),
              // 凭据圆点：原版 ModelsSection.tsx:483-501。
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: keySet ? DshColors.success : DshColors.error,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: <Widget>[
              _smallButton(pal, '编辑', () => _startEdit(i)),
              const SizedBox(width: 4),
              _smallButton(
                pal,
                '删除',
                () => unawaited(_confirmDelete(i)),
                danger: true,
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            <String>[
              if (route.isNotEmpty) route,
              if ((p['base_url'] as String? ?? '').isNotEmpty)
                p['base_url'] as String,
              modelProtocolLabel(p['protocol'] as String? ?? ''),
              '${models.length} 个模型',
            ].join(' · '),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: pal.labelTertiary,
            ),
          ),
          if (!isDefault) ...<Widget>[
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerLeft,
              child: GestureDetector(
                onTap: _saving ? null : () => unawaited(_setDefault(route)),
                behavior: HitTestBehavior.opaque,
                child: Text(
                  '设为默认',
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    color: pal.businessPrimary,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _tag(DshPalette pal, String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(DshRadius.xs),
        border: Border.all(color: pal.borderL3, width: 0.5),
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: 11, height: 16 / 11, color: color),
      ),
    );
  }

  Widget _smallButton(
    DshPalette pal,
    String text,
    VoidCallback onTap, {
    bool danger = false,
  }) {
    return GestureDetector(
      onTap: _saving ? null : onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(DshRadius.sm),
          border: danger ? null : Border.all(color: pal.borderL3, width: 0.5),
        ),
        alignment: Alignment.center,
        child: Text(
          text,
          style: TextStyle(
            fontSize: 12,
            height: 18 / 12,
            color: danger ? DshColors.error : pal.labelPrimary,
          ),
        ),
      ),
    );
  }

  Widget _addButton(DshPalette pal) {
    // 原版 .addButton（ModelsSection.module.css:359-370）：flex 1、min-width 180、
    // 高 44、1px 虚线 border-l3、r16、图标与文字 gap 6。
    return GestureDetector(
      onTap: _saving ? null : _startAdd,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 44,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(DshRadius.lg),
          border: Border.all(color: pal.borderL3, width: 1),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Icon(Icons.add, size: 14, color: pal.labelPrimary),
            const SizedBox(width: 6),
            Text(
              '添加模型提供商',
              style: TextStyle(
                fontSize: 14,
                height: 22 / 14,
                color: pal.labelPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _editor(DshPalette pal, _ProviderDraft d) {
    final isNew = d.originalIndex == null;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: pal.modulePlatform,
        borderRadius: BorderRadius.circular(DshRadius.lg),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // 添加方式（原版 `ModelsSection.tsx:572-610` 的 addModes）：
          // 「第三方模型提供商 / 自定义模型 API」两段切换 + 各自的说明句；
          // 选目录时再给一颗「提供商」下拉（`:619-637`）。只在新建卡片上出现
          // ——编辑已有 provider 时原版没有这一段。
          if (isNew) ...<Widget>[
            AddModeSwitch(
              pal: pal,
              value: _shownAddMode,
              onChanged: (AddProviderMode next) => setState(() => _addMode = next),
            ),
            const SizedBox(height: 8),
            Text(
              _shownAddMode == AddProviderMode.catalog
                  ? ProviderCatalogCopy.addCatalogHint
                  : ProviderCatalogCopy.addCustomHint,
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                color: pal.labelTertiary,
              ),
            ),
            if (_shownAddMode == AddProviderMode.catalog) ...<Widget>[
              const SizedBox(height: 12),
              CatalogProviderSelect(
                pal: pal,
                items: _addableOf(),
                selectedId: _catalogId,
                onSelect: _selectCatalog,
              ),
            ],
            const SizedBox(height: 14),
          ],
          // editorHeader：显示名 + route 两段（ProviderEditor.tsx:648-657）。
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: <Widget>[
              Flexible(
                child: Text(
                  d.name.text.isNotEmpty
                      ? d.name.text
                      : (d.route.text.isNotEmpty
                          ? d.route.text
                          : '自定义模型 API'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    height: 22 / 14,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
              if (d.name.text.isNotEmpty && d.route.text.isNotEmpty) ...<Widget>[
                const SizedBox(width: 8),
                Text(
                  d.route.text,
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    color: pal.labelTertiary,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 14),
          _fieldLabel(pal, 'API 密钥'),
          const SizedBox(height: 6),
          _apiKeyField(pal, d),
          const SizedBox(height: 14),
          // 原版 rc2 把编辑器拆成两段可折叠区（`ProviderEditor.tsx` 的
          // `Models` 与 `Advanced settings`，文案见 `locales.ts:276-279`
          // 的 `models`=模型 / `customized`=高级设置）：
          //   * **模型**：位于密钥下方、默认展开，内容是模型目录（「获取可用模型」
          //     与逐行模型、添加模型）；
          //   * **高级设置**：折叠，内容是地址 / 协议 / 关闭思考写法 / 请求头。
          // 两段各自持有开合态，折叠时草稿仍留在 `_draft` 里（本页字段都是
          // `TextEditingController`，不随折叠销毁）。
          _Fold(
            pal: pal,
            summary: '模型',
            initiallyOpen: true,
            children: <Widget>[
              _modelCatalog(pal, d),
            ],
          ),
          const SizedBox(height: 14),
          _Fold(
            pal: pal,
            summary: '高级设置',
            children: <Widget>[
              // 显示名称与 API 协议：原版只在自定义路由上出现
              // （ProviderEditor.tsx:413 的 ownsIdentity，:528-551 / :573-595）。
              // 新建路由一定不属于内置目录，所以两项都显示。
              if (isNew) ...<Widget>[
                _fieldLabel(pal, 'Provider ID'),
                const SizedBox(height: 6),
                SettingsTextField(
                  pal: pal,
                  controller: d.route,
                  hint: 'acme-gateway',
                  onSubmitted: (_) => setState(() {}),
                ),
                const SizedBox(height: 4),
                Text(
                  '以小写字母开头的标识，在请求中唯一标识该提供商，并用于派生凭据名。',
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    color: pal.labelTertiary,
                  ),
                ),
                const SizedBox(height: 12),
                _fieldLabel(pal, '显示名称'),
                const SizedBox(height: 6),
                SettingsTextField(
                  pal: pal,
                  controller: d.name,
                  hint: d.route.text.isEmpty ? '显示名称' : d.route.text,
                  onSubmitted: (_) => setState(() {}),
                ),
                const SizedBox(height: 12),
              ],
              _fieldLabel(pal, 'API 地址'),
              const SizedBox(height: 6),
              SettingsTextField(
                pal: pal,
                controller: d.baseUrl,
                hint: protocolBaseUrlPlaceholder(d.protocol),
              ),
              const SizedBox(height: 12),
              if (isNew) ...<Widget>[
                _fieldLabel(pal, 'API 协议'),
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.centerLeft,
                  child: SettingsSelector<String>(
                    pal: pal,
                    value: d.protocol,
                    label: modelProtocolLabel(d.protocol),
                    options: <(String, String)>[
                      for (final ModelProtocol p in kModelProtocols)
                        (p.id, p.label),
                    ],
                    onChanged: (String v) => setState(() => d.protocol = v),
                  ),
                ),
                const SizedBox(height: 12),
              ],
              _fieldLabel(pal, '关闭思考的写法'),
              const SizedBox(height: 4),
              Text(
                'OpenAI 兼容网关后面挂 DeepSeek V4 这类模型时，不传思考字段等于「开着」。',
                style: TextStyle(
                  fontSize: 12,
                  height: 18 / 12,
                  color: pal.labelTertiary,
                ),
              ),
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerLeft,
                child: SettingsSelector<String>(
                  pal: pal,
                  value: d.thinkingFormat,
                  label: d.thinkingFormat == 'deepseek'
                      ? 'DeepSeek（发 thinking:disabled）'
                      : '默认（不传字段）',
                  options: const <(String, String)>[
                    ('', '默认（不传字段）'),
                    ('deepseek', 'DeepSeek（发 thinking:disabled）'),
                  ],
                  onChanged: (String v) =>
                      setState(() => d.thinkingFormat = v),
                ),
              ),
              const SizedBox(height: 12),
              _fieldLabel(pal, '自定义请求头'),
              const SizedBox(height: 6),
              _multilineField(
                pal: pal,
                controller: d.headers,
                hint: '每行一个，格式 Name: Value',
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: <Widget>[
              _editorButton(
                pal,
                '取消',
                outline: true,
                onTap: _saving ? null : () => setState(_closeEditor),
              ),
              const SizedBox(width: 8),
              _editorButton(
                pal,
                _saving ? '保存中…' : '保存',
                onTap: _saving ? null : () => unawaited(_applyEdit()),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 模型目录（原版 ModelListEditor.tsx:312-394 / DeepSeekModelsEditor.tsx:197-254）。
  ///
  /// 原版是「id + 显示名 + 展开改能力」的完整表格（ModelRow.tsx:58-189），
  /// 手机窄屏放不下那个 5 列 grid（ModelsSection.module.css:524-529），
  /// 所以这里保留**同样的字段集合与同一个「获取可用模型」动作**，
  /// 把逐行能力编辑挪到 [ModelCapabilitiesPage]。
  Widget _modelCatalog(DshPalette pal, _ProviderDraft d) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // 标题条（原版 `ModelListEditor.tsx:312-347` 的 modelListHead）：
        // 左「模型目录 + 正在使用适配器默认模型 / 已自定义模型目录」，「恢复默认模型」
        // 只在已自定义时出现（`:324-335`）。判定口径见 `modelsCatalogOverridden`：
        // 用户层里这个 provider 存在 `models` 键即视为已自定义（存在即覆盖）。
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(
              child: ModelCatalogHeader(
                pal: pal,
                overridden: _catalogOverridden(d),
                enabled: !_saving && !_fetching,
                onReset: _resetModels,
              ),
            ),
            GestureDetector(
              onTap: _fetching ? null : () => unawaited(_fetchFromUpstream()),
              behavior: HitTestBehavior.opaque,
              child: Container(
                height: 28,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(DshRadius.sm),
                  border: Border.all(color: pal.borderL3, width: 0.5),
                ),
                alignment: Alignment.center,
                child: Text(
                  _fetching ? '正在询问提供商…' : '获取可用模型',
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (d.models.isEmpty)
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(DshRadius.lg),
              border: Border.all(color: pal.borderL3, width: 0.5),
            ),
            child: Text(
              '模型选择器中将不显示任何模型；目录外 ID 仍可直接发送。',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                color: pal.labelTertiary,
              ),
            ),
          )
        else
          for (var i = 0; i < d.models.length; i++)
            // 行尾多一颗上下移动控件（原版 ModelRow.tsx:105-130 的排序手柄，
            // 语义是 useModelRows.ts:60-67 的 move(from,to)：越界/原地不动）。
            Container(
              key: ObjectKey(d.models[i]),
              margin: const EdgeInsets.only(bottom: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: _ModelRowEditor(
                      key: ObjectKey(d.models[i]),
                      pal: pal,
                      model: d.models[i],
                      position: i + 1,
                      badgeLocale: _uiLocale,
                      onChanged: (Map<String, dynamic> next) =>
                          setState(() => d.models = <Map<String, dynamic>>[
                                ...d.models.sublist(0, i),
                                next,
                                ...d.models.sublist(i + 1),
                              ]),
                      onRemove: () => setState(() {
                        d.models = <Map<String, dynamic>>[...d.models]
                          ..removeAt(i);
                      }),
                    ),
                  ),
                  const SizedBox(width: 2),
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: ModelRowMoveControl(
                      pal: pal,
                      position: i + 1,
                      total: d.models.length,
                      onMove: (int offset) => setState(() {
                        d.models = moveModelRow<Map<String, dynamic>>(
                          d.models,
                          i,
                          offset,
                        );
                      }),
                    ),
                  ),
                ],
              ),
            ),
        const SizedBox(height: 8),
        Row(
          children: <Widget>[
            _smallButton(
              pal,
              '添加模型',
              () => setState(() {
                d.models = <Map<String, dynamic>>[
                  ...d.models,
                  _defaultModelRow(''),
                ];
              }),
            ),
            const SizedBox(width: 8),
            _smallButton(pal, '模型选项', _openCapabilities),
          ],
        ),
      ],
    );
  }

  Widget _multilineField({
    required DshPalette pal,
    required TextEditingController controller,
    required String hint,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: pal.bgBase,
        borderRadius: BorderRadius.circular(DshRadius.md),
        border: Border.all(color: pal.borderL4, width: 0.5),
      ),
      child: TextField(
        controller: controller,
        maxLines: 3,
        minLines: 2,
        autocorrect: false,
        enableSuggestions: false,
        cursorColor: pal.businessPrimary,
        style: TextStyle(
          fontFamily: DshFonts.code,
          fontSize: 12,
          height: 18 / 12,
          color: pal.labelPrimary,
        ),
        decoration: InputDecoration.collapsed(
          hintText: hint,
          hintStyle: TextStyle(
            fontFamily: DshFonts.code,
            fontSize: 12,
            color: pal.labelCaption,
          ),
        ),
      ),
    );
  }

  /// API 密钥输入（原版 ApiKeyInput.tsx:29-66）：默认遮挡；已保存的密钥
  /// 只显示占位提示、不回填明文，并允许整把清除（ApiKeyInput.tsx:41-49）。
  Widget _apiKeyField(DshPalette pal, _ProviderDraft d) {
    final hasSaved = _editingKeySet && d.originalIndex != null && !d.clearKey;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SettingsTextField(
          pal: pal,
          controller: d.apiKey,
          obscure: true,
          hint: hasSaved ? '留空使用已保存的 API key' : '输入 API 密钥',
        ),
        if (hasSaved) ...<Widget>[
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerLeft,
            child: GestureDetector(
              onTap: () => setState(() => d.clearKey = true),
              behavior: HitTestBehavior.opaque,
              child: Text(
                '清除已保存的 API 密钥',
                style: TextStyle(
                  fontSize: 12,
                  height: 18 / 12,
                  color: DshColors.error,
                ),
              ),
            ),
          ),
        ],
        if (d.clearKey) ...<Widget>[
          const SizedBox(height: 6),
          Text(
            '保存后密钥将被清除，此删除无法撤销。',
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: DshColors.error,
            ),
          ),
        ],
      ],
    );
  }

  Widget _fieldLabel(DshPalette pal, String text) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 12,
        height: 18 / 12,
        fontWeight: FontWeight.w500,
        color: pal.labelSecondary,
      ),
    );
  }

  Widget _editorButton(
    DshPalette pal,
    String text, {
    bool outline = false,
    VoidCallback? onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: outline ? Colors.transparent : pal.buttonInfoFill,
          borderRadius: BorderRadius.circular(DshRadius.md),
          border: outline ? Border.all(color: pal.borderL3, width: 0.5) : null,
        ),
        alignment: Alignment.center,
        child: Text(
          text,
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            color: outline ? pal.labelPrimary : pal.labelOnColor,
          ),
        ),
      ),
    );
  }
}

/// 「模型能力」页的路由：只多一件事 —— 记下这一次 pop 的 result。
///
/// 原版没有这一页（字段在 ModelRow 的展开区里），所以这不是照抄，而是
/// 我方窄屏拆分必须补的接线：能力页可能由返回箭头、系统返回、或保存成功
/// 后外层的兜底 pop 关闭，`Navigator.pop(...)` 的 result 只有一路上会送到
/// 调用方；在路由这层记录，就让「回传草稿」这件事与关闭方式无关。
class _CapabilitiesRoute extends MaterialPageRoute<Object?> {
  _CapabilitiesRoute({required super.builder, required this.onPopped});

  /// 每次 pop 都回调一次 result（系统返回 / 程序 pop 都算）。
  final void Function(Object? result) onPopped;

  @override
  bool didPop(Object? result) {
    // 用 Completer 把回调推迟到这一帧的 pop 流程走完之后：didPop 里直接
    // setState 上游会让 Navigator 在路由栈还在变的时候重建。
    Completer<void>().future.then((_) => onPopped(result));
    return super.didPop(result);
  }
}

/// 一行模型：id + 显示名（原版 ModelRow.tsx:61-81 的两个文本框）+ 删除
/// （ModelRow.tsx:142-151）+ 一行能力摘要（原版在展开区里显示，
/// 手机收成一行只读摘要，点「模型选项」进详情页改）。
class _ModelRowEditor extends StatefulWidget {
  const _ModelRowEditor({
    super.key,
    required this.pal,
    required this.model,
    required this.position,
    required this.onChanged,
    required this.onRemove,
    this.badgeLocale = 'zh',
  });

  final DshPalette pal;
  final Map<String, dynamic> model;
  final int position;
  final ValueChanged<Map<String, dynamic>> onChanged;
  final VoidCallback onRemove;

  /// badge 译文的界面语言（原版 `resolveText` 按 `language.locale` 取字典，
  /// `dsh-client-locale/src/client/index.ts:215-221`）。
  final String badgeLocale;

  @override
  State<_ModelRowEditor> createState() => _ModelRowEditorState();
}

class _ModelRowEditorState extends State<_ModelRowEditor> {
  late final TextEditingController _id = TextEditingController(
    text: widget.model['id'] as String? ?? '',
  );
  late final TextEditingController _name = TextEditingController(
    text: widget.model['display_name'] as String? ?? '',
  );

  /// 是否展开成字段区（原版 `ModelRow.tsx` 的 `props.expanded`，由
  /// `useModelRows.ts` 的 row 状态持有；这里由行自己持有，语义相同）。
  ///
  /// 初始展开的条件：**新增行**（id 还空着）——原版「Add model 加出来的行
  /// 以 unfolded 开始」（README「a row added with Add model starts unfolded」）。
  late bool _expanded = (widget.model['id'] as String? ?? '').trim().isEmpty;

  @override
  void dispose() {
    _id.dispose();
    _name.dispose();
    super.dispose();
  }

  void _write([String key = '', String value = '']) {
    final next = Map<String, dynamic>.from(widget.model);
    if (key == 'id') {
      next['id'] = value;
    } else if (key == 'display_name') {
      next['display_name'] = value;
    }
    widget.onChanged(next);
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    final m = widget.model;
    final ctx = (m['context_window'] as num?)?.toInt() ?? 0;
    final out = (m['max_output'] as num?)?.toInt() ?? 0;
    final inputs = (m['input_types'] as List? ?? const <Object?>['text'])
        .map((Object? e) => e.toString())
        .join(', ');
    final reasoning = m['reasoning'] as String? ?? 'none';
    final String id = _id.text.trim();
    final String nameText = _name.text.trim();
    // 折叠行（原版 `ModelRow.tsx` 的 `modelSummary`）：一行文字，ID + 显示名，
    // 点这一行或右侧的展开钮才露出字段区；行尾的展开钮 aria-label 是
    // 「模型选项 {position}」（`locales.ts` 的 modelAdvanced）。
    final Widget summary = Row(
      children: <Widget>[
        Expanded(
          child: GestureDetector(
            onTap: () => setState(() => _expanded = !_expanded),
            behavior: HitTestBehavior.opaque,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: <Widget>[
                  Flexible(
                    child: Text(
                      id.isEmpty ? '模型 ID' : id,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: DshFonts.code,
                        fontSize: 12,
                        height: 18 / 12,
                        color: id.isEmpty ? pal.labelCaption : pal.labelPrimary,
                      ),
                    ),
                  ),
                  if (nameText.isNotEmpty) ...<Widget>[
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        nameText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          height: 18 / 12,
                          color: pal.labelTertiary,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
        GestureDetector(
          onTap: () => setState(() => _expanded = !_expanded),
          behavior: HitTestBehavior.opaque,
          child: Semantics(
            button: true,
            expanded: _expanded,
            label: '模型选项 ${widget.position}',
            child: SizedBox(
              width: 28,
              height: 28,
              child: Icon(
                _expanded ? Icons.expand_less : Icons.chevron_right,
                size: 16,
                color: pal.labelSecondary,
              ),
            ),
          ),
        ),
      ],
    );
    // 外层的 margin 已由行外那颗移动控件所在的行容器给（见 _modelCatalog），
    // 这里不再重复留底边距。
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 2, 8, 6),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(DshRadius.lg),
        border: Border.all(color: pal.borderL4, width: 0.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          summary,
          if (_expanded) ...<Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: SettingsTextField(
                  pal: pal,
                  controller: _id,
                  hint: '模型 ID',
                  onSubmitted: (String v) => _write('id', v.trim()),
                ),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: SettingsTextField(
                  pal: pal,
                  controller: _name,
                  hint: '显示名称',
                  onSubmitted: (String v) => _write('display_name', v),
                ),
              ),
              const SizedBox(width: 4),
              GestureDetector(
                onTap: widget.onRemove,
                behavior: HitTestBehavior.opaque,
                child: SizedBox(
                  width: 28,
                  height: 28,
                  child: Icon(
                    Icons.delete_outline,
                    size: 16,
                    color: DshColors.error,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '上下文 $ctx · 输出 $out · 输入 $inputs · 推理 ${_reasoningCapLabel(reasoning)}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    height: 17 / 11,
                    color: pal.labelTertiary,
                  ),
                ),
              ),
              // 提供方声明的徽标（原版 `ModelCatalogModel.badge`，
              // `dsh-api-session-controller/src/types.ts:110-118`）：目录条目带 badge 才画，
              // 位置在名字**之后**（`ModelSelect.tsx:420` 的 menu/option 位）。
              // 内核 `session/modelCatalog` 目前不回 badge 字段，所以这颗在实机上不出现；
              // 一旦内核开始下发，这里无需再改。
              if (modelBadgeOf(m) != null) ...<Widget>[
                const SizedBox(width: 4),
                ModelBadgeView(
                  badge: modelBadgeOf(m)!,
                  locale: widget.badgeLocale,
                ),
              ],
            ],
          ),
          ],
        ],
      ),
    );
  }

  /// 推理**能力上限**的显示名。
  ///
  /// 与「当前选择」是两件事，分工见 engine.h:115-120：
  /// `models[*].reasoning` 是能力上限，`ui-chat.reasoning_effort` 是用户此刻的选择；
  /// 发请求时按「选择与上限取小」（engine.cc:1374-1403）。
  static String _reasoningCapLabel(String cap) {
    switch (cap) {
      case 'low':
        return '低';
      case 'medium':
        return '中';
      case 'high':
        return '高';
      default:
        return '无';
    }
  }
}

/// 可展开的折叠区，用于「模型」（`curatedFields.models`，默认展开）与
/// 「高级设置」（原版 `<details class="customized">`，默认折叠；
/// ProviderEditor.tsx:519-524；样式 ModelsSection.module.css:412-471）。
class _Fold extends StatefulWidget {
  const _Fold({
    required this.pal,
    required this.summary,
    required this.children,
    this.initiallyOpen = false,
  });

  final DshPalette pal;
  final String summary;
  final List<Widget> children;

  /// 挂载时是否展开。原版「模型」段默认展开、「高级设置」段默认折叠。
  final bool initiallyOpen;

  @override
  State<_Fold> createState() => _FoldState();
}

class _FoldState extends State<_Fold> {
  late bool _open = widget.initiallyOpen;

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        GestureDetector(
          onTap: () => setState(() => _open = !_open),
          behavior: HitTestBehavior.opaque,
          child: Container(
            padding: const EdgeInsets.only(top: 10),
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(color: pal.borderL2, width: 0.5),
              ),
            ),
            child: Row(
              children: <Widget>[
                Icon(
                  _open ? Icons.expand_more : Icons.chevron_right,
                  size: 16,
                  color: pal.labelSecondary,
                ),
                const SizedBox(width: 2),
                Text(
                  widget.summary,
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    fontWeight: FontWeight.w500,
                    color: pal.labelSecondary,
                  ),
                ),
              ],
            ),
          ),
        ),
        if (_open) ...<Widget>[
          const SizedBox(height: 12),
          ...widget.children,
        ],
      ],
    );
  }
}



