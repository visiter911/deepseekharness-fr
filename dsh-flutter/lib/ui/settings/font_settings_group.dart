import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../dsh/client.dart';
import '../../dsh/theme.dart';
import '../../dsh/icons.dart';
import '../motion.dart';
import 'settings_data.dart';

/// 通用设置「字号大小」行与「更多字体设置」展开组。
///
/// 原版是 \\`dsh-client-ui-theme\\` 注册进 \\`settings.general.item\\` 的一行：
/// id 'font-size'（order 11），组件是 FontSettingsGroup
/// （\\`dsh-client-ui-theme/src/client/index.ts:639-653\\`）。
/// 组体（\\`FontSettingsGroup.tsx:34-56\\`）：
///
/// \`\`\`text
/// size('text', { open, controls, onToggle })      // 正文行，带展开按钮
/// open && (
///   family('text')      // 正文字体
///   family('code')      // 代码字体
///   size('code')        // 代码字号
///   family('terminal')  // 终端字体
///   size('terminal')    // 终端字号
/// )
/// \`\`\`
///
/// 每次挂载都从**收起**开始（\\`FontSettingsGroup.tsx:35\\` 的 useState(false)、
/// 文件头注释 :4-5）；原版不持久化这个开合态，所以这里也是 State 字段。
/// 展开区里的行顺序、行外观、分隔线都照原版：正文行与展开行共用
/// \\`FontSizeRow.module.css:5-11\\` 的同一套格子（padding 16px 0、0.5px
/// border-l2 分隔线）；组本身**不加**自己的线（\\`FontSettingsGroup.module.css:1-7\\`）。
///
/// # 数据面（逐字段对齐内核）
///
/// 内核注册了 \\`ui-theme\\` 六个字段（\\`dsh-core-cpp/src/settings/endpoints.cc:320-336\\`）：
/// text_size(14) / text_family('') / code_family('') / code_size(12) /
/// terminal_family('') / terminal_size(12)。
/// 原版 schema 的字段名是 fontSize / codeFontSize / terminalFontSize /
/// textFontFamily / codeFontFamily / terminalFontFamily
/// （\\`theme-settings.ts:57-61\\`、\\`:72-76\\`）—— 内核用的是下划线别名，语义一一对应，
/// 所以六格都能落到真实字段上，没有一格是编的。
///
/// 两处数值口径与内核不同（如实标注，界面不改写内核值）：
///   * 代码字号 / 终端字号的内核默认是 12，原版是 11 / 13
///     （\\`theme-settings.ts:59-60\\`）。取值范围按原版 [kFontSizeSpecs]，
///     显示值以内核视图为准（缺省 12 就显示 12）。
///   * 终端字号在原版改的是侧栏终端；本移植没有侧栏终端，该字段仍可读写，
///     消费方接线见报告「接线需求」。
class FontSettingsGroup extends StatefulWidget {
  const FontSettingsGroup({
    super.key,
    required this.pal,
    required this.client,
    this.writable = true,
  });

  final DshPalette pal;
  final DshClient client;

  /// settings/describe 顶层的 writable（与 ShellSection 同一口径）。
  final bool writable;

  @override
  State<FontSettingsGroup> createState() => _FontSettingsGroupState();
}
/// 原版 FONT_SIZE_SPECS（\\`theme-settings.ts:57-61\\`）的一档。
class FontSizeSpec {
  const FontSizeSpec({
    required this.field,
    required this.min,
    required this.max,
    required this.originalDefault,
  });

  /// 内核里的字段名（\\`settings/endpoints.cc:323-328\\`）。
  final String field;

  /// 原版接受的整数区间（\\`theme-settings.ts:57-61\\` 的 min / max）。
  final int min;
  final int max;

  /// 原版出厂值（同一行的 default），只用于说明与测试；
  /// 界面显示值一律取内核视图。
  final int originalDefault;
}

/// 三档字号规格。正文 10..22（FONT_SIZE_MIN/MAX，\\`theme-settings.ts:24-27\\`）、
/// 代码 10..16、终端 10..20（\\`theme-settings.ts:59-60\\`）。
const Map<String, FontSizeSpec> kFontSizeSpecs = <String, FontSizeSpec>{
  'text': FontSizeSpec(field: 'text_size', min: 10, max: 22, originalDefault: 14),
  'code': FontSizeSpec(field: 'code_size', min: 10, max: 16, originalDefault: 11),
  'terminal':
      FontSizeSpec(field: 'terminal_size', min: 10, max: 20, originalDefault: 13),
};

/// 三档字体族字段（内核 \\`settings/endpoints.cc:324 / 325 / 327\\`）。
const Map<String, String> kFontFamilyFields = <String, String>{
  'text': 'text_family',
  'code': 'code_family',
  'terminal': 'terminal_family',
};
/// 字体族输入框长度上限：原版 maxLength={200}（\\`FontFamilyRow.tsx:57\\`）。
const int kFontFamilyMaxLength = 200;

/// 原版 GENERIC_FAMILIES（\\`theme-settings.ts:150-153\\`）：CSS 通用族与系统族
/// 关键字，归一化时**不加引号**。
const Set<String> kGenericFontFamilies = <String>{
  'serif',
  'sans-serif',
  'monospace',
  'cursive',
  'fantasy',
  'system-ui',
  'ui-serif',
  'ui-sans-serif',
  'ui-monospace',
  'ui-rounded',
  'emoji',
  'math',
  'fangsong',
  '-apple-system',
  'blinkmacsystemfont',
};

/// 原版 normalizeFontFamily（\\`theme-settings.ts:163-169\\`），逐条照抄：
///
/// 1. 按逗号切；
/// 2. 每个名字里删掉双引号、单引号、反斜杠、尖括号与全部 C0 控制字符（含 DEL）；
/// 3. 连续空白压成一个空格并 trim；
/// 4. 空名字丢弃；
/// 5. 非通用名一律加双引号，通用名保持不带引号；
/// 6. 用逗号加空格拼回。
///
/// Dart 的 RegExp 与 JS 同为 ECMAScript 语义，\s+ 在这里等价。
///
/// @param value 用户输入或配置里存的字体列表
/// @returns 归一化后的列表；一个名字都不剩时返回空串（= 用内置字体栈）
String normalizeFontFamily(String value) {
  return value
      .split(',')
      .map((String name) => name
          .replaceAll(RegExp("[\\\"'\\\\<>\\u0000-\\u001f\\u007f]"), '')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim())
      .where((String name) => name != '')
      .map((String name) => kGenericFontFamilies.contains(name.toLowerCase())
          ? name
          : '"$name"')
      .join(', ');
}
/// 原版 isFontSize（\\`theme-settings.ts:133-136\\`）：整数且在 [min, max] 内。
bool isFontSize(String role, int px) {
  final FontSizeSpec spec = kFontSizeSpecs[role]!;
  return px >= spec.min && px <= spec.max;
}

/// 三档字号行 / 字体行的静态文案（原版 \\`client/locales.ts:9-29\\`，zh 字典）。
class FontRowCopy {
  FontRowCopy._();

  static const Map<String, String> title = <String, String>{
    'text': '字号大小',
    'code': '代码字号',
    'terminal': '终端字号',
  };

  static const Map<String, String> description = <String, String>{
    'text': '仅影响会话内容的字号',
    'code': '用于代码块、行内代码与工具输出',
    'terminal': '用于侧栏终端',
  };

  static const Map<String, String> increase = <String, String>{
    'text': '增大字号',
    'code': '增大代码字号',
    'terminal': '增大终端字号',
  };

  static const Map<String, String> decrease = <String, String>{
    'text': '减小字号',
    'code': '减小代码字号',
    'terminal': '减小终端字号',
  };

  static const Map<String, String> familyTitle = <String, String>{
    'text': '正文字体',
    'code': '代码字体',
    'terminal': '终端字体',
  };

  static const Map<String, String> familyDescription = <String, String>{
    'text': '用于界面与会话正文。多个字体用逗号分隔，留空使用默认字体',
    'code': '用于代码块、行内代码与工具输出。多个字体用逗号分隔，留空使用默认字体',
    'terminal': '用于侧栏终端。多个字体用逗号分隔，留空使用默认字体',
  };

  /// \\`fontSize.unit\\`（\\`locales.ts:21\\`）。
  static const String unit = 'px';

  /// \\`fontFamily.placeholder\\`（\\`locales.ts:28\\`）：输入框占位「默认」。
  static const String placeholder = '默认';

  /// \\`fontSize.more\\`（\\`locales.ts:29\\`）：展开按钮的无障碍名。
  static const String more = '更多字体设置';
}
class _FontSettingsGroupState extends State<FontSettingsGroup> {
  static const String _ns = 'ui-theme';

  late final SettingsData _data = SettingsData(widget.client);

  /// 三个字体族输入框的 controller：按 role 长期持有，只在 [dispose] 释放。
  ///
  /// 审计 #28：以前 `_familyRow` 每次 build 都新建 TextEditingController（从不释放），
  /// 既泄漏又让光标/焦点随重建丢失。现在同一个 role 复用同一个 controller + 稳定的
  /// key，重建不再动输入状态；只有服务端值真的变了（[_syncFamilyControllers]）才同步文本。
  final Map<String, TextEditingController> _familyCtl = <String, TextEditingController>{};

  /// role -> 上一次同步进 controller 的服务端值（判「外部值变了」）。
  final Map<String, String> _familySynced = <String, String>{};

  /// 展开区是否显示；每次挂载都从 false 起（\\`FontSettingsGroup.tsx:35\\`）。
  bool _open = false;

  /// 一次只写一条；失败时在组尾补一行提示。
  bool _saving = false;

  String? _saveError;

  @override
  void initState() {
    super.initState();
    _data.addListener(_onData);
    unawaited(_data.load());
  }

  @override
  void dispose() {
    _data.removeListener(_onData);
    for (final TextEditingController ctl in _familyCtl.values) {
      ctl.dispose();
    }
    _familyCtl.clear();
    _familySynced.clear();
    _data.dispose();
    super.dispose();
  }

  void _onData() {
    if (!mounted) return;
    _syncFamilyControllers();
    setState(() {});
  }

  /// 按 role 取长生命周期 controller（首次用到时按当前值建）。
  TextEditingController _familyController(String role) {
    final TextEditingController? existing = _familyCtl[role];
    if (existing != null) return existing;
    final String value = _familyOf(role);
    _familySynced[role] = value;
    final TextEditingController ctl = TextEditingController(text: value);
    _familyCtl[role] = ctl;
    return ctl;
  }

  /// 服务端值变化时把它同步进 controller（原版 defaultValue={value} + key={value}
  /// 的「外部值一变就重建输入」语义）。用户没改、服务端值也没变时不碰 controller ——
  /// 光标与焦点因此不会因为别的 setState/重建而丢。
  void _syncFamilyControllers() {
    for (final MapEntry<String, TextEditingController> e in _familyCtl.entries) {
      final String value = _familyOf(e.key);
      if (_familySynced[e.key] == value) continue;
      _familySynced[e.key] = value;
      if (e.value.text != value) e.value.text = value;
    }
  }

  bool get _available => _data.hasNs(_ns) && !_data.loading && _data.error == null;

  int _sizeOf(String role) =>
      _data.intOf(_ns, kFontSizeSpecs[role]!.field, kFontSizeSpecs[role]!.originalDefault);

  String _familyOf(String role) => _data.stringOf(_ns, kFontFamilyFields[role]!);

  /// 字号改名：直接写回（原版 setFontSize → 设置作用域，
  /// \\`FontSizeRow.tsx:67 / :76\\`）。越界不写，与原版 disabled 按钮同语义。
  Future<void> _writeSize(String role, int px) async {
    if (!widget.writable || !isFontSize(role, px)) return;
    final String? err = await _data.save(_ns, kFontSizeSpecs[role]!.field, px);
    if (!mounted) return;
    setState(() => _saveError = err);
  }

  /// 字体族提交：先归一化再写（\\`FontFamilyRow.tsx:38-41\\` 的 commit）。
  Future<void> _writeFamily(String role, String raw) async {
    if (!widget.writable || _saving) return;
    final String normalized = normalizeFontFamily(raw);
    if (normalized == normalizeFontFamily(_familyOf(role))) return;
    setState(() {
      _saving = true;
      _saveError = null;
    });
    final String? err = await _data.save(_ns, kFontFamilyFields[role]!, normalized);
    if (!mounted) return;
    setState(() {
      _saving = false;
      _saveError = err;
    });
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    if (!_available) {
      // namespace 没被服务时原版这一行不注册（configForms.whileServed），
      // 这里等价于整组不画。
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _sizeRow(pal, 'text', expander: true),
        if (_open) ...<Widget>[
          _familyRow(pal, 'text'),
          _familyRow(pal, 'code'),
          _sizeRow(pal, 'code'),
          _familyRow(pal, 'terminal'),
          _sizeRow(pal, 'terminal'),
        ],
        if (_saveError != null) _errorLine(pal),
      ],
    );
  }

  /// 行骨架（原版 \\`FontSizeRow.module.css:5-11\\`）：flex 居中、gap 8、
  /// padding 16px 0、底边 0.5px border-l2。
  ///
  /// 窄屏（max-width 767px）时 .stacked 把控件换行、rowText 去掉右侧 48px
  /// 留白（\\`:22-36\\`）。字体族输入框固定走 .stacked（\\`FontFamilyRow.tsx:43\\`
  /// 的 rowCss.stacked），所以 stacked 参数对两类行都开放。
  Widget _rowFrame(
    DshPalette pal, {
    required Widget text,
    required Widget control,
    bool stacked = false,
  }) {
    final bool narrow = MediaQuery.sizeOf(context).width < 768;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 16),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: pal.borderL2, width: 0.5)),
      ),
      child: stacked || narrow
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                text,
                const SizedBox(height: 8),
                Align(alignment: Alignment.centerLeft, child: control),
              ],
            )
          : Row(
              children: <Widget>[
                Expanded(
                  // .rowText { flex:1; padding-right:48px }（\\`:13-20\\`）。
                  child: Padding(padding: const EdgeInsets.only(right: 48), child: text),
                ),
                control,
              ],
            ),
    );
  }

  /// 标题 + 描述（\\`FontSizeRow.module.css:39-51\\`：14/22 w400 label-primary、
  /// 12/18 label-tertiary，列内 gap 4）。
  Widget _rowText(DshPalette pal, {required String title, required String desc}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(title, style: TextStyle(fontSize: 14, height: 22 / 14, color: pal.labelPrimary)),
        const SizedBox(height: 4),
        Text(desc, style: TextStyle(fontSize: 12, height: 18 / 12, color: pal.labelTertiary)),
      ],
    );
  }

  /// 字号行（\\`FontSizeRow.tsx:49-98\\`）：胶囊（数值居中、右缘锚定上下箭头）
  /// + 胶囊外的 px 单位 + 可选展开按钮。
  Widget _sizeRow(DshPalette pal, String role, {bool expander = false}) {
    final FontSizeSpec spec = kFontSizeSpecs[role]!;
    final int px = _sizeOf(role);
    return _rowFrame(
      pal,
      text: _rowText(
        pal,
        title: FontRowCopy.title[role]!,
        desc: FontRowCopy.description[role]!,
      ),
      control: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _stepper(pal, role, spec, px),
          const SizedBox(width: 8),
          // .unit：14/22 label-secondary（\\`FontSizeRow.module.css:80-84\\`）。
          Text(
            FontRowCopy.unit,
            style: TextStyle(fontSize: 14, height: 22 / 14, color: pal.labelSecondary),
          ),
          if (expander) ...<Widget>[
            const SizedBox(width: 8),
            _expanderButton(pal),
          ],
        ],
      ),
    );
  }

  /// 步进胶囊：min-width 72、高 36、r12、bg-module-platform，数值 14/22
  /// tabular-nums；箭头列绝对定位在 right 8
  /// （\\`FontSizeRow.module.css:60-78\\`、\\`:90-97\\`）。
  ///
  /// 原版靠 hover/focus 才露出箭头（\\`:99-107\\`），pointer: coarse 恒露
  /// （\\`:109-111\\`）；手机永远是 coarse，所以这里恒露。
  Widget _stepper(DshPalette pal, String role, FontSizeSpec spec, int px) {
    return Container(
      constraints: const BoxConstraints(minWidth: 72),
      height: 36,
      decoration: BoxDecoration(
        color: pal.modulePlatform,
        borderRadius: BorderRadius.circular(DshRadius.md),
      ),
      child: Stack(
        alignment: Alignment.center,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(
              '$px',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 14,
                height: 22 / 14,
                color: pal.labelPrimary,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ),
          Positioned(
            right: 8,
            top: 0,
            bottom: 0,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                _arrow(pal, role: role, up: true, enabled: px < spec.max),
                const SizedBox(height: 2),
                _arrow(pal, role: role, up: false, enabled: px > spec.min),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 箭头小片：17x12、r4、底色是 layer-1 的 75%（color-mix 的等价写法），
  /// 颜色 label-primary，禁用时 label-caption
  /// （\\`FontSizeRow.module.css:116-139\\`）。
  Widget _arrow(DshPalette pal, {required String role, required bool up, required bool enabled}) {
    final String label = up ? FontRowCopy.increase[role]! : FontRowCopy.decrease[role]!;
    return Semantics(
      button: true,
      enabled: enabled,
      label: label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled
            ? () => unawaited(_writeSize(role, _sizeOf(role) + (up ? 1 : -1)))
            : null,
        child: Container(
          width: 17,
          height: 12,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: enabled ? pal.bgBase.withValues(alpha: 0.75) : Colors.transparent,
            borderRadius: BorderRadius.circular(DshRadius.xs),
          ),
          child: DshIcon(
            path: up ? DshIcons.chevronUp : DshIcons.chevronDown,
            viewBox: up ? DshIcons.chevronUpVb : DshIcons.chevronDownVb,
            size: 9,
            color: enabled ? pal.labelPrimary : pal.labelCaption,
          ),
        ),
      ),
    );
  }

  /// 展开按钮：24x24、r4、透明底、label-tertiary、chevron 12；
  /// aria-expanded 时图标旋转 180 度（\\`FontSizeRow.module.css:141-168\\`）。
  Widget _expanderButton(DshPalette pal) {
    final bool reduce = reduceMotionOf(context);
    return Semantics(
      button: true,
      label: FontRowCopy.more,
      child: Pressable(
        scale: 0.96,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => setState(() => _open = !_open),
          child: SizedBox(
            width: 24,
            height: 24,
            child: AnimatedRotation(
              turns: _open ? 0.5 : 0.0,
              duration: reduce ? Duration.zero : const Duration(milliseconds: 120),
              child: Center(
                child: DshIcon(
                  path: DshIcons.chevronDown,
                  viewBox: DshIcons.chevronDownVb,
                  size: 12,
                  color: pal.labelTertiary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 字体族行（\\`FontFamilyRow.tsx:35-65\\`）：标题 + 描述 + 逗号分隔的文本输入；
  /// 失焦提交，空串 = 回内置字体栈。
  ///
  /// 原版 defaultValue={value} + key={value} 表示「外部值一变就重建输入」。这里
  /// 改为 State 持有的长生命周期 controller（见 [_familyController]）：key 只按 role
  /// 固定，外部值变化由 [_syncFamilyControllers] 同步文本 —— 光标/焦点不随重建丢失。
  Widget _familyRow(DshPalette pal, String role) {
    final TextEditingController ctl = _familyController(role);
    return _rowFrame(
      pal,
      stacked: true,
      text: _rowText(
        pal,
        title: FontRowCopy.familyTitle[role]!,
        desc: FontRowCopy.familyDescription[role]!,
      ),
      control: SizedBox(
        width: double.infinity,
        child: Container(
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: pal.bgBase,
            borderRadius: BorderRadius.circular(DshRadius.md),
            border: Border.all(color: pal.borderL4, width: 0.5),
          ),
          alignment: Alignment.centerLeft,
          child: Focus(
            onFocusChange: (bool has) {
              if (has) return;
              unawaited(_writeFamily(role, ctl.text));
            },
            child: TextField(
              key: ValueKey<String>('family-$role'),
              controller: ctl,
              readOnly: !widget.writable,
              autocorrect: false,
              enableSuggestions: false,
              maxLength: kFontFamilyMaxLength,
              cursorColor: pal.businessPrimary,
              // @media (pointer: coarse) { input { font-size: 16px } }（\\`:14-18\\`）：
              // 手机恒 coarse，输入框字号 16，避免聚焦时被系统放大。
              style: TextStyle(
                fontSize: 16,
                height: 22 / 16,
                color: widget.writable ? pal.labelPrimary : pal.labelTertiary,
              ),
              decoration: InputDecoration.collapsed(
                hintText: FontRowCopy.placeholder,
                hintStyle: TextStyle(fontSize: 16, height: 22 / 16, color: pal.labelCaption),
              ),
              textInputAction: TextInputAction.done,
              onSubmitted: (String text) => unawaited(_writeFamily(role, text)),
            ),
          ),
        ),
      ),
    );
  }

  Widget _errorLine(DshPalette pal) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Text(
        '保存失败：$_saveError',
        style: TextStyle(
          fontSize: 12,
          height: 18 / 12,
          // --dsw-alias-state-error-primary：亮色 red-600 rgb(236,19,19)，
          // 暗色 red-400 rgb(242,90,90)（design-platform.css L288 / L440）。
          color: pal.dark ? const Color(0xFFF25A5A) : const Color(0xFFEC1313),
        ),
      ),
    );
  }
}