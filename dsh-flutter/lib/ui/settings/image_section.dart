import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../dsh/client.dart';
import '../../dsh/models.dart';
import '../../dsh/theme.dart';
import 'settings_data.dart';
import 'settings_rows.dart';

/// 「图像生成」section。
///
/// 内核新增了原生 `generate_image` 工具（`src/tools/image_gen.cc`），它的运行时
/// 参数全部落在设置层 `image` namespace（`src/settings/endpoints.cc` 里的
/// `store->Register("image", ...)`）：六个字段都是 StringField，空串一律表示
/// 「还没配」，读取侧（`src/core/engine.cc` 的 LoadImageSettings）再补默认值。
///
/// 所以这里**不做任何网络请求**：一次生图要 20–40 秒、还会真的花钱，
/// 不该在打开设置页时顺手探活。界面只做两件事：按 schema 读写这六个字段，
/// 再用一行只读状态告诉用户「端点填了没有」。
///
/// 视觉沿用 [SettingsRow] + [SettingsTextField]，不新造样式；写回时机与
/// 桥接 section 一致（回车 / 失焦，且值没变就不写，避免把 CAS revision 推高）。
class ImageSection extends StatefulWidget {
  const ImageSection({super.key, required this.pal, required this.client});

  final DshPalette pal;
  final DshClient client;

  @override
  State<ImageSection> createState() => _ImageSectionState();
}

/// 一个生图字段的静态描述（key 与内核 `image` schema 的 dict 同名）。
class _ImageField {
  const _ImageField(
    this.key,
    this.title,
    this.hint,
    this.fallbackDescription, {
    this.obscure = false,
  });

  final String key;
  final String title;
  final String hint;

  /// `settings/describe` 里读不到 description 时的兜底文案。
  final String fallbackDescription;

  /// 密钥类字段必须遮挡显示。
  ///
  /// 与桥接 section 的 ticket 刻意不同：ticket 不遮挡是为了让用户核对（而且 15
  /// 分钟就过期）；api_key 是长期密钥，摊在屏幕上等于往外泄漏，所以遮挡。
  final bool obscure;
}

/// 顺序与内核 `settings/endpoints.cc` 的 image dict 一致。
const List<_ImageField> _fields = <_ImageField>[
  _ImageField(
    'base_url',
    '端点基址',
    // 通用占位：不带任何内网地址/私有路径（旧版本这里写死了某台调试机）。
    'https://api.example.com/v1',
    '生图端点基址；不要带尾斜杠，内核会自己拼 /images/generations。'
        '留空则 generate_image 会报「还没有配置端点」',
  ),
  _ImageField(
    'model',
    '模型',
    'gpt-image-2.6-sunburst',
    '生图模型 id；留空时内核用默认 gpt-image-2.6-sunburst',
  ),
  _ImageField(
    'api_key',
    'API 密钥',
    '留空则不发送 Authorization',
    '生图端点 API 密钥；可空，空则请求里不带 Authorization 头',
    obscure: true,
  ),
  _ImageField(
    'size',
    '出图尺寸',
    '1024x1024',
    '默认出图尺寸（如 1024x1024）',
  ),
  _ImageField(
    'out_dir',
    '落盘目录',
    '<home>/dsh-images',
    '图片落盘目录；空表示默认 <home>/dsh-images',
  ),
  _ImageField(
    'timeout_ms',
    '超时（毫秒）',
    '180000',
    '单次生图超时毫秒；默认 180000（生图常要 20–40 秒）',
  ),
];

class _ImageSectionState extends State<ImageSection> {
  late final SettingsData _data = SettingsData(widget.client);

  /// key -> 输入框控制器；输入只留在草稿里，点页脚「保存」才一次写回。
  final Map<String, TextEditingController> _ctl =
      <String, TextEditingController>{};

  /// 服务端值只补一次（describe 回来后），之后用户输入优先。
  bool _syncedFromServer = false;

  /// 保存中（按钮显示「保存中…」并禁用）。
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    // 用当前值初始化：此刻 describe 还没回来，拿到的是空默认值；
    // 真正的服务端值在 [_onData] 里补一次（见 [_syncControllers]）。
    for (final f in _fields) {
      _ctl[f.key] =
          TextEditingController(text: _data.stringOf('image', f.key));
    }
    _data.addListener(_onData);
    unawaited(_data.load());
  }

  @override
  void dispose() {
    for (final c in _ctl.values) {
      c.dispose();
    }
    _data.removeListener(_onData);
    _data.dispose();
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
    for (final f in _fields) {
      final c = _ctl[f.key];
      final v = _data.stringOf('image', f.key);
      // 用户已经改过的框不覆盖：否则慢网下一次 describe 会把输入吞掉。
      if (c != null && c.text.isEmpty && v.isNotEmpty) c.text = v;
    }
  }

  /// 字段描述：优先读 schema 里的 description，读不到用本文件的兜底文案。
  String _descriptionOf(_ImageField f) {
    final desc = asMap(_data.dictOf('image')[f.key])['description'];
    if (desc is String && desc.trim().isNotEmpty) return desc;
    return f.fallbackDescription;
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(message, maxLines: 3)),
    );
  }

  /// 页脚「保存」：把六个字段里与已保存值不同的项合成一条 settings/update patch
  /// 一次写回（同一 expectedRevision，内核一次 Commit）。没有改动就不发 RPC。
  Future<void> _save() async {
    if (_saving) return;
    final Map<String, Object?> patch = <String, Object?>{};
    for (final _ImageField f in _fields) {
      final String value = _ctl[f.key]!.text.trim();
      if (value != _data.stringOf('image', f.key)) patch[f.key] = value;
    }
    if (patch.isEmpty) {
      _snack('已保存');
      return;
    }
    setState(() => _saving = true);
    final String? err = await _data.savePatch('image', patch);
    if (!mounted) return;
    setState(() => _saving = false);
    if (err != null) {
      _snack('保存失败：$err');
      return;
    }
    // 写回的是 trim 后的值：把输入框归一成已保存值（避免「看起来还是脏的」）。
    for (final MapEntry<String, Object?> e in patch.entries) {
      final TextEditingController c = _ctl[e.key]!;
      final String saved = e.value as String;
      if (c.text != saved) c.text = saved;
    }
    _snack('已保存');
  }

  /// 是否正在向上游拉模型列表（按钮转圈 + 防连点）。
  bool _fetching = false;

  /// 「获取可用模型」：用**输入框当前值**（不等失焦保存）问上游要候选 id。
  ///
  /// 与普通模型页同一个内核动作 `models/fetch`，但传 `appendV1:false`：
  /// 生图的 base_url 通常已经带自己的版本段（`…/quna-image/v1`），
  /// 内核默认的「补 /v1」会把地址拼成 `/v1/v1/models` 直接 404。
  Future<void> _fetchAvailableModels() async {
    if (_fetching) return;
    final String baseUrl = _ctl['base_url']!.text.trim();
    final String apiKey = _ctl['api_key']!.text.trim();
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (baseUrl.isEmpty) {
      messenger?.showSnackBar(
        const SnackBar(content: Text('请先填写端点基址，再获取模型列表。')),
      );
      return;
    }
    setState(() => _fetching = true);
    final List<String>? ids = await widget.client.fetchModels(
      baseUrl,
      apiKey: apiKey.isEmpty ? null : apiKey,
      appendV1: false,
    );
    if (!mounted) return;
    setState(() => _fetching = false);
    if (ids == null) {
      messenger?.showSnackBar(SnackBar(
        content: Text(
          widget.client.fetchModelsError ?? '获取模型列表失败',
          maxLines: 3,
        ),
      ));
      return;
    }
    if (ids.isEmpty) {
      messenger?.showSnackBar(
        const SnackBar(content: Text('该端点没有列出任何模型，请手动填写模型 id。')),
      );
      return;
    }
    final String? picked = await _showModelSheet(ids);
    if (picked == null || !mounted) return;
    // 只挑到一个也照常弹层并说明，不做「自动选」的静默路径。选中只填入草稿，
    // 真正落盘等页脚「保存」。
    _ctl['model']!.text = picked;
    if (!mounted) return;
    setState(() {});
    messenger?.showSnackBar(SnackBar(
      content: Text(
        ids.length == 1
            ? '端点只列出 1 个模型，已选为「$picked」'
            : '已选模型「$picked」',
      ),
    ));
  }

  /// 候选模型列表（模态底部弹层）；返回用户点中的 id，取消返回 null。
  ///
  /// `isScrollControlled: true` 是必须的：默认模式下弹层高度被限制在屏幕 9/16
  /// 以内，再叠一层 0.6 倍上限会让内容算出超过可得约束，列表被画到屏幕外。
  Future<String?> _showModelSheet(List<String> ids) {
    final pal = widget.pal;
    return showModalBottomSheet<String>(
      context: context,
      backgroundColor: pal.bgBase,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (BuildContext ctx) => ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(ctx).height * 0.6,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Text(
                '可用生图模型（${ids.length}）',
                style: TextStyle(
                  fontSize: 15,
                  height: 22 / 15,
                  fontWeight: FontWeight.w500,
                  color: pal.labelPrimary,
                ),
              ),
            ),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                padding: const EdgeInsets.only(bottom: 8),
                itemCount: ids.length,
                itemBuilder: (BuildContext _, int i) => ListTile(
                  key: ValueKey<String>('image-model-${ids[i]}'),
                  dense: true,
                  title: Text(
                    ids[i],
                    style: TextStyle(
                      fontSize: 14,
                      height: 22 / 14,
                      color: pal.labelPrimary,
                    ),
                  ),
                  onTap: () => Navigator.of(ctx).pop(ids[i]),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// `base_url` 填了没有：只读展示，不做任何网络请求。
  ///
  /// 「已配置」只代表这一格非空，不代表端点真的连得上——真正的失败会在
  /// 调用 generate_image 时以内核原文报出来，这里不假装知道。
  bool get _endpointConfigured =>
      _data.stringOf('image', 'base_url').trim().isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    // 首次进入时**先画标题与说明**，只有正文位置换成一行「正在读取设置…」+
    // 小 spinner：整页只剩转圈会让用户以为点错了页面（慢网时尤其明显）。
    // 加载完成后照旧画完整表单（下面这一支一行都不变）。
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
    return ListView(padding: EdgeInsets.zero, children: _rows(pal));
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

  List<Widget> _rows(DshPalette pal) {
    final rows = <Widget>[_header(pal)];
    for (final f in _fields) {
      rows.add(SettingsRow(
        pal: pal,
        title: f.title,
        description: _descriptionOf(f),
        // 手机宽度下「标题 + 右侧输入框」会把输入框挤到几十像素，
        // 所以与桥接行一样换成 stacked：输入框独占下一行整宽。
        stacked: true,
        // 输入只改本地草稿：不再失焦/回车即存，统一由页脚「保存」落盘。
        control: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SettingsTextField(
              pal: pal,
              controller: _ctl[f.key]!,
              hint: f.hint,
              obscure: f.obscure,
              enabled: !_saving,
            ),
            // 「模型」那一行多一个「获取可用模型」按钮：用上面两个输入框的
            // **当前值**问上游要候选 id，点选后填进模型字段草稿（保存由页脚按钮做）。
            if (f.key == 'model') ...[
              const SizedBox(height: 8),
              _fetchModelsButton(pal),
            ],
          ],
        ),
      ));
    }
    rows.add(_statusRow(pal));
    rows.add(_footer(pal));
    return rows;
  }

  /// 页脚：与 shell_section.dart 的 _footer 同一外形（右对齐「保存」按钮，
  /// 保存中显示「保存中…」并禁用）。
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
              key: const ValueKey<String>('image-save-button'),
              onTap: blocked ? null : () => unawaited(_save()),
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

  /// 「获取可用模型」按钮：与普通模型页同类的动作，样式沿用设置页的次要按钮。
  Widget _fetchModelsButton(DshPalette pal) {
    return SizedBox(
      height: 32,
      child: OutlinedButton(
        key: const ValueKey<String>('image-fetch-models-button'),
        onPressed: _fetching ? null : () => unawaited(_fetchAvailableModels()),
        style: OutlinedButton.styleFrom(
          foregroundColor: pal.labelSecondary,
          side: BorderSide(color: pal.borderL4, width: 0.5),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(DshRadius.md),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (_fetching) ...[
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 1.4),
              ),
              const SizedBox(width: 6),
            ],
            Text(
              _fetching ? '正在询问端点…' : '获取可用模型',
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                color: pal.labelSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _header(DshPalette pal) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '图像生成',
          style: TextStyle(
            fontSize: 16,
            height: 24 / 16,
            fontWeight: FontWeight.w500,
            color: pal.labelPrimary,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '内核 generate_image 工具的端点与落盘参数；改完点「保存」生效，不用重启内核。',
          style: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            color: pal.labelTertiary,
          ),
        ),
        if (_data.error != null) ...[
          const SizedBox(height: 6),
          Text(
            '读取设置失败：${_data.error}',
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

  /// 「状态」：base_url 是否已填。只读，不发请求。
  Widget _statusRow(DshPalette pal) {
    final bool configured = _endpointConfigured;
    return SettingsRow(
      pal: pal,
      title: '状态',
      description: '端点是否已填写（只读；这里不发任何请求）',
      last: true,
      control: Text(
        configured ? '已配置' : '未配置（点上面填端点）',
        style: TextStyle(
          fontSize: 14,
          height: 22 / 14,
          color: configured ? pal.labelPrimary : pal.labelTertiary,
        ),
      ),
    );
  }
}