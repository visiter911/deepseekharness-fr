import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../dsh/client.dart';
import '../../dsh/theme.dart';
import '../../main.dart';
import 'developer_tools_row.dart';
import 'font_settings_group.dart';
import 'settings_rows.dart';
import 'settings_group_card.dart';
import 'session_log_section.dart';
import 'settings_data.dart';

/// 「通用设置」section（原版 `general`，注册 order 0）。
///
/// 行顺序严格按原版 `settings.general.item` 的注册 order 排：
/// -20 权限 / 0 语言 / 10 外观 / 11 字号 / 12 工作步骤展示 /
/// 15 显示代码工作视图 / 20 繁忙时的发送行为 / 30 性能与用量 / 100 当前版本。
///
/// 原版这些行由 5 个不同插件分别注册（ui-permission-presets、locale、
/// ui-theme、ui-chat、ui-conversation、ui-settings-general），
/// 但外观完全一致：`padding: 16px 0` + 0.5px border-l2 分隔线，末行无线。
class GeneralSection extends StatefulWidget {
  const GeneralSection({
    super.key,
    required this.pal,
    required this.client,
    this.versionLoader,
  });

  final DshPalette pal;
  final DshClient client;

  /// 版本号读取口。null = 用 [loadAppVersion]（即 `PackageInfo.fromPlatform()`）。
  /// 注入只是测试抓手（widget 测试里没有 Android 宿主可查），
  /// 生产路径永远走真实来源。
  final Future<String?> Function()? versionLoader;

  /// 供测试直接钉住解析口径（与内核 MaxStepsFromText 同一判据）。
  static int? parseMaxStepsForTest(String raw) => parseMaxSteps(raw);

  @override
  State<GeneralSection> createState() => _GeneralSectionState();
}

/// 校验口径与内核 core/engine.cc 的 MaxStepsFromText 一致：
/// 只认纯十进制、1..1024；其余返回 null（不写回）。
int? parseMaxSteps(String raw) {
  final String t = raw.trim();
  if (t.isEmpty || t.length > 10) return null;
  for (int i = 0; i < t.length; i++) {
    final int c = t.codeUnitAt(i);
    if (c < 0x30 || c > 0x39) return null;
  }
  final int v = int.parse(t);
  if (v < 1 || v > 1024) return null;
  return v;
}
class _GeneralSectionState extends State<GeneralSection> {
  late final SettingsData _data = SettingsData(widget.client);

  /// 真实版本号（`PackageInfo.version` = Android 的 versionName，即 pubspec
  /// `version:` 冒号前半段）。读到之前为 null —— 这时**不画这一行**，
  /// 绝不用任何写死的兜底值（以前写死 `1.9.2` 正是界面与包版本脱节的根源）。
  String? _appVersion;

  /// 本地草稿：`ns.key` -> 选中值。本页自己的选择器（权限/语言/外观/步骤展示/
  /// 繁忙发送行为/性能与用量）改动只进这里，点页脚「保存」才一次写回；
  /// 嵌入的 FontSettingsGroup / DeveloperToolsRow / SessionLogSection 各自
  /// 持有自己的写入逻辑（不在本页草稿范围内）。
  final Map<String, Object?> _draft = <String, Object?>{};

  /// 保存中（按钮显示「保存中…」并禁用）。
  bool _saving = false;

  /// 挂载时读一次真实版本号。读失败（非 Android 宿主、插件缺平台实现）时
  /// 保持 null —— 对应「整行不画」，见 [_appVersion]。
  Future<void> _loadVersion() async {
    final String? v;
    try {
      v = await (widget.versionLoader ?? loadAppVersion)();
    } catch (_) {
      // 读不到就是读不到：不编造版本号。
      if (!mounted) return;
      setState(() => _appVersion = null);
      return;
    }
    if (!mounted) return;
    if (v != _appVersion) setState(() => _appVersion = v);
  }

  /// settings/describe 顶层的 writable（与 ShellSection 同一口径）。
  ///
  /// 原版只读部署下每一颗控件都 disabled（dsh-client-ui-settings-models/src/client/
  /// locales.ts:216 的 readOnly 就是这层语义）。describe 没回该字段时按 true 读——
  /// 内核在 settings/endpoints.cc:193 恒发 true，缺省 false 会把整页误判成只读。
  bool get _writable => _data.viewOf('settings').containsKey('writable')
      ? _data.boolOf('settings', 'writable', true)
      : true;

  @override
  void initState() {
    super.initState();
    _data.addListener(_onData);
    unawaited(_data.load());
    unawaited(_loadVersion());
  }

  @override
  void dispose() {
    _maxSteps?.dispose();
    _data.removeListener(_onData);
    _data.dispose();
    super.dispose();
  }

  void _onData() {
    if (!mounted) return;
    setState(() {});
    // 外观是全局状态：拉回来就推给 MaterialApp。
    final theme = _data.stringOf('general', 'theme');
    if (theme.isNotEmpty) dshThemeMode.value = themeModeOf(theme);
  }

  /// 草稿优先的标量取值：`ns.key` 在 _draft 里就用草稿（尚未保存的本地编辑），
  /// 否则用 settings/describe 的生效值。
  Object? _draftValue(String ns, String key) {
    final String id = '$ns.$key';
    if (_draft.containsKey(id)) return _draft[id];
    return _data.valueOf(ns, key);
  }

  String _draftString(String ns, String key, String fallback) {
    final Object? v = _draftValue(ns, key);
    return v is String ? v : fallback;
  }

  void _stage(String ns, String key, Object? value) {
    setState(() => _draft['$ns.$key'] = value);
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(message, maxLines: 3)),
    );
  }

  /// 页脚「保存」：把草稿里与已保存值不同的项按 namespace 合成 settings/update
  /// patch 一次写回（同一 expectedRevision；每个 namespace 一条 RPC）。
  /// 未修改时点保存不发任何 RPC。
  Future<void> _saveAll() async {
    if (_saving) return;
    final Map<String, Map<String, Object?>> patches = <String, Map<String, Object?>>{};
    void stage(String ns, String key, Object? value) {
      if (_data.valueOf(ns, key) == value) return;
      (patches[ns] ??= <String, Object?>{})[key] = value;
    }

    for (final MapEntry<String, Object?> e in _draft.entries) {
      final int sep = e.key.indexOf('.');
      if (sep <= 0) continue;
      stage(e.key.substring(0, sep), e.key.substring(sep + 1), e.value);
    }
    // 单轮步数上限：只认 1–1024 的整数（与内核 MaxStepsFromText 同口径），
    // 不合法就地报错、不写；合法则并进 general patch。
    final TextEditingController? stepsCtl = _maxSteps;
    int? steps;
    if (stepsCtl != null) {
      steps = parseMaxSteps(stepsCtl.text);
      if (steps == null) {
        setState(() => _maxStepsError = '请输入 1–1024 的整数（默认 32）');
        return;
      }
      if (_maxStepsError != null) setState(() => _maxStepsError = null);
      stage('general', 'max_steps', steps.toString());
    }
    if (patches.isEmpty) {
      _snack('已保存');
      return;
    }
    setState(() => _saving = true);
    String? err;
    try {
      for (final MapEntry<String, Map<String, Object?>> e in patches.entries) {
        err = await _data.savePatch(e.key, e.value);
        if (err != null) break;
        // 已落盘的 namespace 清掉对应草稿；失败/未写的保留。
        _draft.removeWhere((String id, Object? _) => id.startsWith('${e.key}.'));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted) return;
    if (err != null) {
      _snack('保存失败：$err');
      return;
    }
    if (stepsCtl != null && steps != null && stepsCtl.text != steps.toString()) {
      stepsCtl.text = steps.toString();
    }
    _snack('已保存');
  }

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
    if (_data.error != null) {
      return Center(
        child: Text(
          '读取设置失败',
          style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
        ),
      );
    }
    // 原版 rc2 的通用设置 = 分组卡片：`GeneralSection.tsx:28-36` 按
    // `settings.general.group` 的 order 画「组标题 + 卡片」，空组整组不画。
    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 8),
      children: <Widget>[..._groups(pal), _footer(pal)],
    );
  }

  /// 页脚：与 shell_section.dart 的 _footer 同一外形（右对齐「保存」按钮，
  /// 保存中显示「保存中…」并禁用）。点了才把本页草稿一次写回。
  Widget _footer(DshPalette pal) {
    final bool blocked = _saving;
    return Padding(
      padding: const EdgeInsets.only(top: 16, bottom: 8),
      child: Row(
        children: <Widget>[
          const Spacer(),
          Opacity(
            opacity: blocked ? 0.4 : 1,
            child: GestureDetector(
              key: const ValueKey<String>('general-save-button'),
              onTap: blocked ? null : () => unawaited(_saveAll()),
              behavior: HitTestBehavior.opaque,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
                decoration: BoxDecoration(
                  color: pal.labelPrimary,
                  borderRadius: BorderRadius.circular(DshRadius.md),
                  border: Border.all(color: Colors.transparent, width: 1),
                ),
                child: Text(
                  _saving ? '保存中…' : '保存',
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.5,
                    // --dsw-alias-bg-layer-3（亮色白 / 暗色 rgb(53,54,56)）：
                    // 与 shell_section.dart 的保存按钮文字色同值。
                    color: pal.dark ? const Color(0xFF353638) : const Color(0xFFFFFFFF),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 一行的归属组（原版 rc2 的分组注册表，以下几处是本批核过的注册点）：
  ///  `ui-action-cards/src/client/mount.ts:60`   → display / order 13（本移植无该行）
  ///  `ui-chat/src/client/apply.ts:202`          → display / order 30 `performance-usage`
  ///  `ui-chat/src/client/apply.ts:213`          → display / order 12 `transcript-view`
  ///  `ui-settings-general/src/client/index.ts:89` → display / order 15 `developer-tools`
  ///  `packages/client/locale/src/client/index.ts:621` → 旧 `settings.general.item`（默认组）/ order 0
  ///  `ui-conversation/src/client/apply.ts:198`  → interaction / order 0 `composer-enter`
  ///  `ui-chat/src/client/apply.ts:175`          → interaction / order 10 `link-opening`（本移植无该行）
  ///  `ui-shortcuts/src/client/index.ts:42`      → interaction / order 20 `shortcuts`（本移植无该行）
  ///  `ui-settings-session-log/src/client/index.ts:37` → data / order 90
  ///  `ui-settings-general/src/client/index.ts:107` → updates / order 101 `current-version`
  ///
  /// 原版「常规」组渲染的是旧 `settings.general.item` 插槽（rc2 的
  /// `GeneralSection.tsx:14-19` 只有这一个插槽；组/组内插槽体系不在本批的
  /// 核验源里，那份 `settings.general.group*` 声明在本仓 `deepseek-harness`
  /// 里搜不到）。本移植没有 slot 运行时，所以按同一归属把行直接排进对应组。
  List<Widget> _groups(DshPalette pal) {
    final List<Widget> generalRows = _generalRows(pal);
    final List<Widget> displayRows = _displayRows(pal);
    final List<Widget> interactionRows = _interactionRows(pal);
    // 「通知」组在 rc2 里没有任何内置注册者（组仍注册，但没有行），
    // 因此按 `.group:has(…:empty)` 的同一判据整组不画——不补一个空卡。
    final List<Widget> dataRows = _dataRows(pal);
    final List<Widget> updatesRows = _updatesRows(pal);

    final List<Widget> cards = <Widget>[];
    for (final (String title, List<Widget> rows) in <(String, List<Widget>)>[
      (SettingsGeneralCopy.general, generalRows),
      (SettingsGeneralCopy.display, displayRows),
      (SettingsGeneralCopy.interaction, interactionRows),
      (SettingsGeneralCopy.notifications, const <Widget>[]),
      (SettingsGeneralCopy.data, dataRows),
      (SettingsGeneralCopy.updates, updatesRows),
    ]) {
      if (rows.isEmpty) continue;
      if (cards.isNotEmpty) cards.add(const SizedBox(height: 28));
      cards.add(SettingsGroupCard(pal: pal, title: title, children: rows));
    }
    return cards;
  }

  /// 「常规」组（原版 `GeneralGroup` → 旧 `settings.general.item`）。
  List<Widget> _generalRows(DshPalette pal) {
    final rows = <Widget>[];

    // ---- 权限（原版 rc2 的权限行不属于「常规」组：组归属未在本次核验清单里，
    //      按 addendum 记为「常规」组内的首个可选行，排在最前）----
    if (_data.hasNs('permission')) {
      rows.add(SettingsRow(
        pal: pal,
        title: '权限',
        description: '选择新会话的默认权限模式',
        control: SettingsSelector<String>(
          pal: pal,
          value: _draftString('permission', 'mode', 'workspace-write'),
          label: _permLabel(_draftString('permission', 'mode', 'workspace-write')),
          options: const [
            ('read-only', '只读'),
            ('workspace-write', '工作区可写'),
            ('danger-full-access', '完全访问'),
          ],
          onChanged: (v) => _stage('permission', 'mode', v),
        ),
      ));
    }

    // ---- 单轮步数上限（内核 general.max_steps，StringField，默认 "32"）----
    //
    // 内核在 core/engine.cc 的 ReadMaxSteps 里每轮现读这一格；空 / 非数字 /
    // <=0 回默认 32，合法值 clamp 到 1..1024。这里只收 1..1024 的纯整数，
    // 其余一律不写并就地给原因（避免把「32 步」悄悄变成「320 步」再被内核截断）。
    if (_data.hasNs('general')) {
      rows.add(SettingsRow(
        pal: pal,
        title: '单轮步数上限',
        description: '单轮最多跑多少步（1–1024，默认 32）；改完下一轮生效',
        control: _maxStepsField(pal),
      ));
    }

    // ---- 语言行（原版 rc2 里由 packages/client/locale/src/client/index.ts:621
    // 注册进旧 `settings.general.item`，归属默认组「常规」，order 0）。
    // 本内核没有 language namespace 时整行不画（原版 whileServed 同口径）。
    if (_data.hasNs('language')) {
      rows.add(SettingsRow(
        pal: pal,
        title: '语言',
        control: SettingsSelector<String>(
          pal: pal,
          value: _draftString('language', 'locale', 'zh'),
          label: _localeLabel(_draftString('language', 'locale', 'zh')),
          options: const [
            ('zh', '简体中文'),
            ('en', 'English'),
            ('ja', '日本語'),
            ('es', 'Español'),
            ('fr', 'Français'),
            ('de', 'Deutsch'),
            ('ru', 'Русский'),
            ('pt', 'Português'),
          ],
          onChanged: (v) => _stage('language', 'locale', v),
        ),
      ));
    }

    return rows;
  }

  /// 单轮步数上限的输入状态（每个 section 一份；失败原因就地显示）。
  TextEditingController? _maxSteps;
  String? _maxStepsError;

  /// 按服务端的原始文本初始化（原版没有这一行；值从内核 schema 的 value 读）。
  String _maxStepsText() => _data.stringOf('general', 'max_steps', '32');

  /// 校验口径与内核 core/engine.cc 的 MaxStepsFromText 一致：
  /// 只认纯十进制、1..1024；其余返回 null（不写回）。保存时（_saveAll）才校验并写。
  Widget _maxStepsField(DshPalette pal) {
    final String text = _maxStepsText();
    // 只按服务端值初始化一次：之后用户的输入只留在 controller 里（草稿），
    // 不再每次 build 用服务端值把它顶掉；失焦/回车也不写，等页脚「保存」。
    final TextEditingController ctl = _maxSteps ??= TextEditingController(text: text);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        SizedBox(
          width: 96,
          child: SettingsTextField(
            pal: pal,
            controller: ctl,
            hint: '32',
            enabled: !_saving,
          ),
        ),
        if (_maxStepsError != null) ...<Widget>[
          const SizedBox(height: 4),
          Text(
            _maxStepsError!,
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

  /// 「会话偏好」组（原版 `DisplayGroup`，`GeneralGroup.tsx:18`）：
  /// 外观 / 字号 / 工作步骤展示 / 显示代码工作视图，按各插件注册的 order 排。
  List<Widget> _displayRows(DshPalette pal) {
    final rows = <Widget>[];

    // ---- 外观（ui-theme，order 10）：三宫格，撑满整行 ----
    rows.add(SettingsRow(
      pal: pal,
      title: '外观',
      stacked: true,
      control: AppearanceCubes(
        pal: pal,
        value: _draftString('general', 'theme', 'system'),
        onChanged: (v) => _stage('general', 'theme', v),
      ),
    ));

    // ---- 字号大小（order 11）：FontSettingsGroup ----
    //
    // 原版这一行不是「步进器 + 单位」：组件是 FontSettingsGroup
    // (dsh-client-ui-theme/src/client/index.ts:639-653，注册 id 'font-size'、order 11)，
    // 组体在 FontSettingsGroup.tsx:34-56：正文行（带展开按钮）→ 展开后
    // 正文字体 / 代码字体 / 代码字号 / 终端字体 / 终端字号。
    //
    // 为什么不把它再套进 SettingsRow：组件自己就画正文行
    // (FontSizeRow.module.css:5-11 的 padding 16px 0 + 0.5px border-l2)，
    // 外面再包一层会得到两行「字号大小」；而且只有组件内部的展开态存在，
    // 「更多字体设置」按钮才会出现——原来的 SettingsStepper 没有展开按钮，
    // 展开组根本出不来。ui-theme 没被服务时组件整组不画（等价于原版
    // configForms.whileServed 不注册这一行），所以这里不再自己判 hasNs。
    rows.add(FontSettingsGroup(
      pal: pal,
      client: widget.client,
      writable: _writable,
    ));

    // ---- 工作步骤展示（order 12）----
    if (_data.hasNs('ui-chat')) {
      rows.add(SettingsRow(
        pal: pal,
        title: '工作步骤展示',
        description: '选择希望看到多少工具调用细节',
        control: SettingsSelector<String>(
          pal: pal,
          value: _draftString('ui-chat', 'transcript_view', 'compact'),
          label: _draftString('ui-chat', 'transcript_view', 'compact') == 'compact'
              ? '紧凑'
              : '详细',
          options: const [('compact', '紧凑'), ('detailed', '详细')],
          onChanged: (v) => _stage('ui-chat', 'transcript_view', v),
        ),
      ));
    }

    // ---- 显示代码工作视图（order 15）：DeveloperToolsRow ----
    //
    // 原版这一行是 DeveloperToolsRow（dsh-client-ui-settings-general/src/client/
    // DeveloperToolsRow.tsx:19-37），偏好落在 ui-settings.enabled，schema 默认
    // **true**（dsh-client-ui-settings/src/developer-tools-settings.ts:14-16
    // 的注释：New installations and missing values enable the full interface）。
    //
    // 改动前这一行自己读 boolOf('ui-settings','enabled')，而 SettingsData.boolOf
    // 的缺省值是 false（settings_data.dart:58）——namespace 没被服务、或字段缺省
    // 时都落成 false，于是 requiresCodingTools 的两处消费点（新任务胶囊
    // AgentPresetSeat.tsx:105-108、设置页卡片 AgentPresetSection.tsx:106-107）
    // 恒把 PTC / 极简过滤掉。「PTC / 极简未被过滤」的根因就在这一行的缺省值。
    // DeveloperToolsRow 在 namespace 缺席时按 developerToolsDefaultEnabled=true
    // （dsh/developer_tools.dart:41）取值，与原版 schema 默认同一口径。
    rows.add(DeveloperToolsRow(
      pal: pal,
      client: widget.client,
      // 原版偏好一变就收起已打开的菜单（AgentPresetSeat.tsx:110-112）；
      // 本仓菜单没有常驻开态，这里只把「值变了」通知给宿主。
      onChanged: (_) {},
    ));

    // 同属 display 组、order 30 的「性能与用量」在 [_displayTailRows] 里；
    // 两段拼在一起才是原版这一组的完整顺序（12 → 15 → 30）。
    rows.addAll(_displayTailRows(pal));
    return rows;
  }

  /// 「交互与快捷键」组（原版 `InteractionGroup`，`GeneralGroup.tsx:26`）：
  /// 繁忙时的发送行为（ui-conversation order 0；rc2 另有 link-opening 10 与
  /// shortcuts 20 两行，本移植没有对应实现，故本组只有一行）。
  List<Widget> _interactionRows(DshPalette pal) {
    final rows = <Widget>[];

    // ---- 繁忙时的发送行为（ui-conversation order 0）----
    if (_data.hasNs('ui-conversation')) {
      rows.add(SettingsRow(
        pal: pal,
        title: '繁忙时的发送行为',
        description: '智能体运行时 Enter 键和发送按钮的行为',
        control: SettingsSelector<String>(
          pal: pal,
          value: _draftString('ui-conversation', 'composer_enter', 'queue'),
          label: _draftString('ui-conversation', 'composer_enter', 'queue') ==
                  'queue'
              ? '排队发送'
              : '插话发送',
          options: const [('queue', '排队发送'), ('steer', '插话发送')],
          onChanged: (v) => _stage('ui-conversation', 'composer_enter', v),
        ),
      ));
    }

    return rows;
  }

  /// 「会话偏好」组续（order 30 的性能与用量也是 display 组的一行，见
  /// `ui-chat/src/client/apply.ts:202`）——它必须排在 [[_displayRows]] 里，
  /// 不能被拆到别的组，所以这里用一个独立方法把两处拼回去。
  List<Widget> _displayTailRows(DshPalette pal) {
    final rows = <Widget>[];

    // ---- 性能与用量（ui-chat order 30）----
    if (_data.hasNs('ui-chat')) {
      rows.add(SettingsRow(
        pal: pal,
        title: '性能与用量',
        description: '选择性能与用量信息展示的详细程度',
        control: SettingsSelector<String>(
          pal: pal,
          value: _draftString('ui-chat', 'performance_usage', 'detailed'),
          label: _draftString('ui-chat', 'performance_usage', 'detailed') ==
                  'compact'
              ? '简洁'
              : '详细',
          options: const [('compact', '简洁'), ('detailed', '详细')],
          onChanged: (v) => _stage('ui-chat', 'performance_usage', v),
        ),
      ));
    }

    return rows;
  }

  /// 「数据管理」组（原版 `DataGroup`，`GeneralGroup.tsx:28`）：
  /// 只有会话日志上传一行（ui-settings-session-log order 90）。
  List<Widget> _dataRows(DshPalette pal) {
    final rows = <Widget>[];

    // ---- 会话日志上传（原版 data 组 order 90，见 settings-session-log/src/client/index.ts:25-41）----
    //
    // 原版这一行编译在 configForms.whileServed(['session-log-deepseek']) 上：
    // 宿主没服务该 namespace 时**整行不画**（client/index.ts:36）。
    // 本内核确实没有该 namespace（dsh-core-cpp/src 全树无 session-log 端点），
    // 所以 SessionLogSection 内部按 _served 短路返回 SizedBox.shrink() ——
    // 接上后当前不会有视觉变化，这正是原版此刻的形态。
    rows.add(SessionLogSection(
      pal: pal,
      client: widget.client,
      // 原版把结局弹在 shell.overlay 的 Toast 上；本仓没有那层浮层，
      // 用 SnackBar 承接同语义（文案由 sessionLogNoticeText 给，逐字照 locales.ts:13-14）。
      onNotice: (notice) {
        final messenger = ScaffoldMessenger.maybeOf(context);
        if (messenger != null) {
          messenger.showSnackBar(
            SnackBar(content: Text(sessionLogNoticeText(notice))),
          );
        }
      },
    ));

    return rows;
  }

  /// 「版本与更新」组（原版 `UpdatesGroup`，`GeneralGroup.tsx:36`）：
  /// 当前版本一行（ui-settings-general order 101，`client/index.ts:107`；
  /// rc2 另有 order 100 的桌面更新渠道行，仅桌面，本移植不接）。
  List<Widget> _updatesRows(DshPalette pal) {
    final rows = <Widget>[];

    // ---- 当前版本（updates 组 order 101）：纯文本行 ----
    final String? version = _appVersion;
    if (version != null) {
      rows.add(SettingsRow(
        pal: pal,
        title: '当前版本：$version',
        last: true,
      ));
    }

    return rows;
  }

  static String _permLabel(String v) => switch (v) {
        'read-only' => '只读',
        'danger-full-access' => '完全访问',
        _ => '工作区可写',
      };

  static String _localeLabel(String v) => switch (v) {
        'en' => 'English',
        'ja' => '日本語',
        'es' => 'Español',
        'fr' => 'Français',
        'de' => 'Deutsch',
        'ru' => 'Русский',
        'pt' => 'Português',
        _ => '简体中文',
      };
}

/// 版本号的**唯一来源**：运行时从安装包读（`PackageInfo.fromPlatform()`）。
///
/// 为什么不再写死常量：以前这里是 `const String _uiVersion = '1.9.2'`，
/// 与 `pubspec.yaml` 的 `version` 各改各的，界面停在被遗忘的旧值（实际包
/// 是 1.9.11 时设置页还写 1.9.2）。
///
/// Android 侧 `PackageInfoPlugin.kt:50` 把 `info.versionName` 作为 `version`、
/// `:87` 把 `versionCode` 作为 `buildNumber`；`versionName` 正是 pubspec
/// `version: 1.9.12+33` 冒号前半段。所以**只改 pubspec 那一行**，界面自动跟随。
///
/// 返回纯主版本号（不含 `+33` 这种构建号）——用户看到的应当是 1.9.12。
/// 读失败时返回 null，调用方据此整行不画（不编造）。
Future<String?> loadAppVersion() async {
  final PackageInfo info = await PackageInfo.fromPlatform();
  // 防御：个别平台可能把 `+build` 塞进 version，按冒号前截断，与 pubspec 语义对齐。
  final int plus = info.version.indexOf('+');
  final String bare = plus < 0 ? info.version : info.version.substring(0, plus);
  return bare.isEmpty ? null : bare;
}
