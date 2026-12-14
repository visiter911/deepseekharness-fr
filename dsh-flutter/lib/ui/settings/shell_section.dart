import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../dsh/client.dart';
import '../../dsh/models.dart';
import '../../dsh/theme.dart';
import 'settings_data.dart';

/// 「命令执行（终端）」section，对应原版 @deepseek-ai/dsh-client-ui-settings-shell。
///
/// 原版形状（逐条核对过原文）：
///   * 一个挂在 Plugins 页 plugins.item slot 的页：id 'shell'、order 40、
///     label 取 t('title')（client/index.ts:50-52）；Windows 上绑 pwsh-sandbox
///     那一份 executor config，别的平台绑 bash-sandbox（client/index.ts:46-48）。
///   * 页体是 SettingsForm 包两个 SettingsValueField（ShellCard.tsx:26-53）：
///     字段集是 executor config 的有意子集（shell-card-controller.ts:14-20）：
///     timeoutMs、maxOutputBytes。
///   * 页标题与一句话说明由外层页面画（SettingsForm.tsx:5-6），summary 视图时
///     直接回 t('description')（ShellCard.tsx:23）。所以这里自己画标题
///     「终端」+ 那句说明，页体照抄表单。
///
/// 内核对应物：设置层 pwsh namespace（settings/endpoints.cc:621-637）只注册了
/// enabled / timeout_ms / script_dir，读侧在 engine.cc:594-638。
/// 因此本移植只把「命令超时」落到真实存在的 pwsh.timeout_ms：
/// 它是 StringField（空串 = 用默认），语义与原版 timeoutMs 一致
/// （缺省 120000、上限 600000，engine.cc:603-614）。
///
/// maxOutputBytes 在内核没有对应字段：单流输出上限是编译期常量 1 MiB
/// （dsh-core-cpp/src/tools/shell.cc:44-45，注释写明与原版 64 KiB 不同是任务约定）。
/// 按铁律「原版没有的东西绝不要加」「宿主能力缺失不许编造」，这一格不渲染、
/// 也不写一个没人读的键 —— 缺口写进报告的「阻塞」。
class ShellSection extends StatefulWidget {
  const ShellSection({
    super.key,
    required this.pal,
    required this.client,
    this.writable = true,
  });

  final DshPalette pal;
  final DshClient client;

  /// settings/describe 顶层的 writable（内核恒为 true，settings/endpoints.cc:193）。
  ///
  /// 保留原版的只读分支（SettingsForm.tsx:59 的 readOnly 提示 + 控件禁用），
  /// 但本内核没有只读后端，所以默认恒真；等 settings_data.dart 透出 describe
  /// 顶层字段后改为读它（报告「接线需求」第 1 条）。
  final bool writable;

  @override
  State<ShellSection> createState() => _ShellSectionState();
}

/// 表单里单个字段的一条写入（原版 SettingsFieldWrite，form-model.ts:59-61）。
enum _WriteKind { set, clear }

class _Write {
  const _Write(this.kind, [this.value]);

  final _WriteKind kind;
  final Object? value;
}

/// 一个字段的取值与文案转换（原版 SettingsFieldSpec，form-model.ts:63-74）。
class _FieldSpec {
  const _FieldSpec(this.field, this.format, this.parse);

  final String field;

  /// 存值转输入框文本；没有值时回空串（form-model.ts:161）。
  final String Function(Object? value) format;

  /// 输入框文本转一次写入；返回 null 表示这不是本字段接受的值（挡保存）。
  final _Write? Function(String text) parse;
}

/// 暂存的一条编辑（原版 StagedEdit，form-model.ts:130-136）。
class _StagedEdit {
  const _StagedEdit(this.text, {this.clear = false});

  final String text;
  final bool clear;
}

class _ShellSectionState extends State<ShellSection> {
  /// 内核里承载 shell executor 超时的 namespace（settings/endpoints.cc:621-637）。
  static const String _ns = 'pwsh';

  /// 唯一落在真实字段上的那一格（engine.cc:594-638 的 timeout_ms）。
  static const String _timeoutField = 'timeout_ms';

  late final SettingsData _data = SettingsData(widget.client);

  /// 字段到输入框控制器。原版输入框渲染的是暂存文本（fields.tsx:95-106），
  /// 这里同样以暂存文本为唯一真相，控制器只是它的显示载体。
  final Map<String, TextEditingController> _ctl = <String, TextEditingController>{};

  /// 字段到暂存编辑（form-model.ts:198）。
  final Map<String, _StagedEdit> _staged = <String, _StagedEdit>{};

  /// 暂存开始时的 revision：保存时用它做 CAS 栅栏（form-model.ts:309）。
  int? _baselineRevision;

  bool _saving = false;
  bool _failed = false;

  /// 字段集合：本移植只有超时一格（见类注释里 maxOutputBytes 的缺口）。
  static final List<_FieldSpec> _fields = <_FieldSpec>[
    _FieldSpec(
      _timeoutField,
      // 内核是 StringField：值本身就是文本。空 = 用默认（engine.cc:605-614）。
      (Object? value) => value is String ? value : '',
      // 只接受正整数文本：内核 PwshTimeoutFromText 只认纯数字，
      // 其余一律回默认（engine.cc:605-614）。填别的字等于静默无效，
      // 所以按原版 invalidNumber 分支挡住保存（fields.tsx:107-109）。
      (String text) {
        final String trimmed = text.trim();
        if (trimmed.isEmpty) return const _Write(_WriteKind.clear);
        if (!_digits.hasMatch(trimmed)) return null;
        return _Write(_WriteKind.set, trimmed);
      },
    ),
  ];

  /// 纯数字判据（与 engine.cc:605-614 的 PwshTimeoutFromText 同口径：
  /// 逐字符只认 0-9，出现任何别的字符就整条回默认）。
  static final RegExp _digits = RegExp(r'^[0-9]+$');

  @override
  void initState() {
    super.initState();
    for (final _FieldSpec spec in _fields) {
      _ctl[spec.field] =
          TextEditingController(text: spec.format(_sectionValue(spec.field)));
    }
    _data.addListener(_onData);
    unawaited(_data.load());
  }

  @override
  void dispose() {
    _discard();
    for (final TextEditingController c in _ctl.values) {
      c.dispose();
    }
    _data.removeListener(_onData);
    _data.dispose();
    super.dispose();
  }

  void _onData() {
    if (!mounted) return;
    setState(() {});
  }

  // ------------------------------------------------------------ 表单读取

  /// 生效值：user 层盖在 base 层上（原版 sectionValue，form-model.ts:373-375）。
  Object? _sectionValue(String field) =>
      asMap(_data.viewOf(_ns)['value'])[field];

  /// 合成层（本内核 base 即 defaults，settings/store.h:49-51）。
  Object? _baseValue(String field) =>
      asMap(_data.viewOf(_ns)['base'])[field];

  /// user 层是否有这个键 —— 「已覆盖」按存在性判定，不比数值
  /// （form-model.ts:10-13、385-388）。
  bool _stored(String field) {
    final Object? user = _data.viewOf(_ns)['user'];
    if (user is! Map) return false;
    return user.containsKey(field);
  }

  /// 一格的渲染状态（原版 SettingsFieldState，form-model.ts:88-100）。
  ({String text, bool overridden, bool invalid}) _fieldState(String field) {
    final _FieldSpec spec = _specOf(field);
    final _StagedEdit? staged = _staged[field];
    if (staged == null) {
      return (
        text: spec.format(_sectionValue(field)),
        overridden: _stored(field),
        invalid: false,
      );
    }
    final _Write? write =
        staged.clear ? const _Write(_WriteKind.clear) : spec.parse(staged.text);
    return (
      text: staged.text,
      overridden: write?.kind == _WriteKind.set,
      invalid: write == null,
    );
  }

  _FieldSpec _specOf(String field) =>
      _fields.firstWhere((_FieldSpec spec) => spec.field == field);

  /// 表单级状态（原版 SettingsFormShell，form-model.ts:102-116）。
  bool get _available => !_data.loading && _data.error == null && _data.hasNs(_ns);
  bool get _writable => widget.writable;
  bool get _invalid =>
      _fields.any((_FieldSpec s) => _fieldState(s.field).invalid);
  bool get _dirty => _plan().isNotEmpty;

  // ------------------------------------------------------------ 表单动作

  void _edit(String field, String text) {
    // 第一次编辑时记下 revision，保存用它做栅栏（form-model.ts:354-358）。
    _baselineRevision ??= asInt(_data.viewOf(_ns)['revision']);
    setState(() {
      _staged[field] = _StagedEdit(text);
      _failed = false;
    });
  }

  /// 恢复默认：暂存一次 clear，文本回合成层（form-model.ts:277-279）。
  void _resetField(String field) {
    _baselineRevision ??= asInt(_data.viewOf(_ns)['revision']);
    final _FieldSpec spec = _specOf(field);
    setState(() {
      _staged[field] = _StagedEdit(spec.format(_baseValue(field)), clear: true);
      _failed = false;
    });
  }

  /// 离开本页即丢弃全部暂存（SettingsForm.tsx:54 的 unmount discard；
  /// 原版刻意不提供「丢弃」控件）。
  void _discard() {
    _staged.clear();
    _baselineRevision = null;
    _failed = false;
  }

  /// 保存本页全部暂存编辑（form-model.ts:331-352 的 plan、300-320 的 save）。
  ///
  /// 与原版一致：一次 settings/mutate 写全部 ops，带暂存起点的 revision；
  /// 内核拒绝（CAS 冲突）时不吞掉草稿，让用户改而不是重打。
  Future<void> _save() async {
    final List<Map<String, dynamic>> ops = _plan();
    if (ops.isEmpty || _saving || !_writable || _invalid) return;
    setState(() {
      _saving = true;
      _failed = false;
    });
    bool landed = false;
    try {
      await widget.client.rpc('settings/mutate', <String, dynamic>{
        'ns': _ns,
        'ops': ops,
        'expectedRevision':
            _baselineRevision ?? asInt(_data.viewOf(_ns)['revision']),
      });
      landed = true;
    } catch (_) {
      // 原版把「宿主没接受」原样报给用户（SettingsForm.tsx:62 的 saveFailed）。
      landed = false;
    }
    if (!mounted) return;
    setState(() {
      _saving = false;
      _failed = !landed;
      if (landed) {
        _staged.clear();
        _baselineRevision = null;
      }
    });
    if (landed) await _data.load();
  }

  /// 一次保存会写的全部 ops；空表示不脏（form-model.ts:331-352）。
  List<Map<String, dynamic>> _plan() {
    final List<Map<String, dynamic>> ops = <Map<String, dynamic>>[];
    final _FieldSpec spec = _specOf(_fields.first.field);
    for (final MapEntry<String, _StagedEdit> entry in _staged.entries) {
      final _StagedEdit staged = entry.value;
      if (staged.clear) {
        // 显式恢复默认：只有真的存过覆盖才需要 unset（form-model.ts:341-344）。
        if (_stored(entry.key)) {
          ops.add(<String, dynamic>{'op': 'unset', 'path': <String>[entry.key]});
        }
        continue;
      }
      if (staged.text == spec.format(_sectionValue(entry.key))) continue;
      final _Write? write = spec.parse(staged.text);
      if (write == null) continue; // 非法草稿：保存已被 _invalid 挡住
      if (write.kind == _WriteKind.clear) {
        ops.add(<String, dynamic>{'op': 'unset', 'path': <String>[entry.key]});
      } else {
        ops.add(<String, dynamic>{
          'op': 'set',
          'path': <String>[entry.key],
          'value': write.value,
        });
      }
    }
    return ops;
  }

  // ---------------------------------------------------------------- 渲染

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = widget.pal;
    final Widget body = _available ? _form(pal) : _notice(pal);
    return ListView(
      padding: EdgeInsets.zero,
      children: <Widget>[_header(pal), const SizedBox(height: 12), body],
    );
  }

  /// 页标题与一句话说明（原版由 Plugins 页画，ShellCard.tsx:23 的 desc 即这句）。
  Widget _header(DshPalette pal) {
    final String? error = _data.error;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '终端',
          style: TextStyle(
            fontSize: 16,
            height: 24 / 16,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '限制每条命令最多能跑多久、最多输出多少内容。',
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            color: pal.labelTertiary,
          ),
        ),
        if (error != null) ...<Widget>[
          const SizedBox(height: 6),
          Text(
            '读取设置失败：$error',
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: stateErrorPrimary(pal),
            ),
          ),
        ],
      ],
    );
  }

  /// 原版 SettingsForm 的骨架（SettingsForm.tsx:55-73）。
  Widget _form(DshPalette pal) {
    final bool blocked = !_dirty || _invalid || _saving;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // 只读提示：margin 0 0 12px、12px/1.5、labelTertiary
        // （SettingsForm.module.css:8-14）。
        if (!_writable) ...<Widget>[
          Text(
            '本部署的设置为只读。',
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: pal.labelTertiary,
            ),
          ),
          const SizedBox(height: 12),
        ],
        for (int i = 0; i < _fields.length; i++)
          _valueField(pal, _fields[i], first: i == 0),
        _footer(pal, blocked: blocked),
      ],
    );
  }

  /// 命名空间没在服务（或还在读）时的整块替换文案（SettingsForm.tsx:55）。
  Widget _notice(DshPalette pal) {
    return Text(
      '该插件当前未加载，暂时无法配置。',
      style: TextStyle(
        fontSize: 12,
        height: 18 / 12,
        color: pal.labelTertiary,
      ),
    );
  }

  /// 一格值输入（原版 SettingsValueField，fields.tsx:49-115）：
  /// 标签行（含「已覆盖」标签与「恢复默认」按钮）、输入框、hint 或 invalid 提示。
  Widget _valueField(DshPalette pal, _FieldSpec spec, {required bool first}) {
    final ({String text, bool overridden, bool invalid}) state =
        _fieldState(spec.field);
    final TextEditingController ctl = _ctl[spec.field]!;
    if (ctl.text != state.text) ctl.text = state.text;
    final bool disabled = !_writable;
    return Container(
      // .field：column、gap 6、padding 12 0；.field + .field 上边 0.5px 线。
      padding: const EdgeInsets.symmetric(vertical: 12),
      decoration: first
          ? null
          : BoxDecoration(
              border: Border(top: BorderSide(color: pal.borderL2, width: 0.5)),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '命令超时（毫秒）',
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.5,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
              if (state.overridden) ...<Widget>[
                const SizedBox(width: 8),
                _NeutralTag(pal: pal, text: '已覆盖'),
                const SizedBox(width: 8),
                GestureDetector(
                  onTap: disabled ? null : () => _resetField(spec.field),
                  behavior: HitTestBehavior.opaque,
                  child: Text(
                    '恢复默认',
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.5,
                      color: pal.labelSecondary,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 6),
          Container(
            // .input：34 高、padding 0 12、0.5px border-l4、r12、bg-layer-3。
            height: 34,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: bgLayer3(pal),
              borderRadius: BorderRadius.circular(DshRadius.md),
              border: Border.all(
                color: state.invalid ? stateErrorPrimary(pal) : pal.borderL4,
                width: 0.5,
              ),
            ),
            alignment: Alignment.centerLeft,
            child: TextField(
              controller: ctl,
              readOnly: disabled,
              keyboardType: TextInputType.number,
              autocorrect: false,
              enableSuggestions: false,
              cursorColor: pal.businessPrimary,
              style: TextStyle(
                fontSize: 13,
                height: 1.5,
                color: disabled ? pal.labelTertiary : pal.labelPrimary,
              ),
              decoration: InputDecoration.collapsed(
                hintText: '',
                hintStyle: TextStyle(fontSize: 13, color: pal.labelCaption),
              ),
              onChanged: (String value) => _edit(spec.field, value),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            state.invalid
                ? '请填数字；留空表示使用默认值。'
                : '单条命令允许运行多久，超时即终止。',
            style: TextStyle(
              fontSize: 12,
              height: 1.5,
              color: state.invalid ? stateErrorPrimary(pal) : pal.labelTertiary,
            ),
          ),
        ],
      ),
    );
  }

  /// 页脚：失败提示与保存按钮（SettingsForm.tsx:61-71、
  /// SettingsForm.module.css:16-48）。
  Widget _footer(DshPalette pal, {required bool blocked}) {
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Row(
        children: <Widget>[
          if (_failed) ...<Widget>[
            Expanded(
              child: Text(
                '本部署没有接受这些值，已保留供你修改。',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  color: stateErrorPrimary(pal),
                ),
              ),
            ),
            const SizedBox(width: 8),
          ] else
            const Spacer(),
          Opacity(
            opacity: blocked ? 0.4 : 1,
            child: GestureDetector(
              onTap: blocked ? null : () => unawaited(_save()),
              behavior: HitTestBehavior.opaque,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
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
                    color: bgLayer3(pal),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

}

/// 中性标签（原版 Tag tone="neutral"，Tag.module.css:26-29）。
class _NeutralTag extends StatelessWidget {
  const _NeutralTag({required this.pal, required this.text});

  final DshPalette pal;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      decoration: BoxDecoration(
        color: pal.modulePlatform,
        borderRadius: BorderRadius.circular(DshRadius.pill),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          height: 17 / 11,
          fontWeight: FontWeight.w500,
          color: pal.labelSecondary,
        ),
      ),
    );
  }
}

/// --dsw-alias-state-error-primary：亮色 red-600 rgb(236,19,19)、暗色 red-400
/// rgb(242,90,90)（design-platform.css L288 与 L440）。
Color stateErrorPrimary(DshPalette pal) =>
    pal.dark ? const Color(0xFFF25A5A) : const Color(0xFFEC1313);

/// --dsw-alias-bg-layer-3：亮色 bluish-00 白、暗色 bluish-800 rgb(53,54,56)
/// （design-platform.css L183 与 L335）。输入框底色与保存按钮文字色都用它。
Color bgLayer3(DshPalette pal) =>
    pal.dark ? const Color(0xFF353638) : const Color(0xFFFFFFFF);
