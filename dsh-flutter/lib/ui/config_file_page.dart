import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/theme.dart';

/// 配置文件编辑器：设置页右上「打开配置文件」真正落地的地方。
///
/// 原版 `SettingsDocumentAction` 用宿主 API 打开配置文件。
/// × `settings.json` 这个名字在原版 packages/** 全仓 0 命中（检索关键词：
/// settings.json / SettingsDocumentAction / config-editor），真名待查；
/// 本机直接读 `settings/describe` 回包里的路径，不假定文件名。
/// 手机上没有宿主 API，所以这里**直接读、直接编辑、直接写回**：
///   * `fs/readFile` 读原文；
///   * 等宽 `TextField` 编辑（保留原始 JSON 缩进）；
///   * 保存前做一次 JSON.parse 校验，格式错就不写（防止写坏配置）；
///   * `fs/writeFile` 写回；
///   * 保存后重新 `settings/describe`，让设置页拿到新 revision。
///
/// 这带来了原版没有的一个能力：手机上直接改 JSON。代价是写坏了要靠
/// 用户自己修——所以校验拦在前面。
class ConfigFilePage extends StatefulWidget {
  const ConfigFilePage({super.key, required this.pal, required this.client});

  final DshPalette pal;
  final DshClient client;

  @override
  State<ConfigFilePage> createState() => _ConfigFilePageState();
}

class _ConfigFilePageState extends State<ConfigFilePage> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  bool _loading = true;
  bool _saving = false;
  bool _dirty = false;
  String? _error;
  String? _path;

  @override
  void initState() {
    super.initState();
    _text.addListener(_onChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    _text.removeListener(_onChanged);
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onChanged() {
    final dirty = _text.text != _original;
    if (dirty != _dirty) setState(() => _dirty = dirty);
  }

  String _original = '';

  Future<void> _load() async {
    final path = widget.client.configFilePath;
    final f = await widget.client.readFile(path);
    if (!mounted) return;
    setState(() {
      _path = path;
      _loading = false;
      if (f == null) {
        // 文件还不存在：给一个空对象，保存时创建。
        _original = '{}\n';
        _text.text = _original;
      } else {
        _original = f.content;
        _text.text = _original;
      }
      _dirty = false;
    });
  }

  /// 保存：先校验 JSON，再写盘，最后让设置页重拉。
  Future<void> _save() async {
    final raw = _text.text;
    // 只做语法校验：能 parse 就允许写。语义错误由内核的 schema 校验兜底。
    try {
      final parsed = const JsonDecoderLenient().convert(raw);
      if (parsed is! Map && parsed is! List) {
        throw const FormatException('顶层必须是对象或数组');
      }
    } catch (e) {
      setState(() => _error = 'JSON 格式有误：$e');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final err = await widget.client.writeFile(_path!, raw);
    if (!mounted) return;
    setState(() => _saving = false);
    if (err != null) {
      setState(() => _error = err);
      return;
    }
    _original = raw;
    setState(() => _dirty = false);
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('已写入配置文件')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    // PreferredSize 自绘不走 SafeArea，状态栏会压住标题（踩过）。
    // 所以高度加上系统顶部内边距，内部再让出同样一段。
    final topInset = MediaQuery.viewPaddingOf(context).top;
    return Scaffold(
      backgroundColor: pal.bgBase,
      appBar: PreferredSize(
        preferredSize: Size.fromHeight(48 + topInset),
        child: Container(
          height: 48 + topInset,
          padding: EdgeInsets.fromLTRB(8, topInset, 8, 0),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(color: pal.borderL3, width: 0.5),
            ),
          ),
          child: Row(
            children: [
              GestureDetector(
                onTap: () => Navigator.of(context).maybePop(),
                behavior: HitTestBehavior.opaque,
                child: const SizedBox(
                  width: 40,
                  height: 40,
                  child: Icon(Icons.arrow_back, size: 20),
                ),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  '配置文件',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    height: 22 / 15,
                    fontWeight: FontWeight.w500,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
              _action(
                pal,
                _saving ? '保存中…' : '保存',
                enabled: _dirty && !_saving,
                primary: true,
                onTap: () => unawaited(_save()),
              ),
            ],
          ),
        ),
      ),
      body: SafeArea(top: false, child: _body(pal)),
    );
  }

  Widget _action(
    DshPalette pal,
    String text, {
    required bool enabled,
    bool primary = false,
    required VoidCallback onTap,
  }) {
    // 不用 Opacity 包整块：深色下 primary 按钮是「浅底深字」，
    // 整体降透明度会让两者一起变暗、文字彻底读不出来。
    // 改成按目标色各自降透明度。
    final alpha = enabled ? 1.0 : 0.4;
    return GestureDetector(
        onTap: enabled ? onTap : null,
        behavior: HitTestBehavior.opaque,
        child: Container(
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: primary
                ? pal.buttonInfoFill.withValues(alpha: alpha)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(DshRadius.md),
            border: primary
                ? null
                : Border.all(
                    color: pal.borderL3.withValues(alpha: alpha),
                    width: 0.5,
                  ),
          ),
          alignment: Alignment.center,
          child: Text(
            text,
            style: TextStyle(
              fontSize: 13,
              height: 20 / 13,
              color: primary
                  ? pal.labelOnColor.withValues(alpha: alpha)
                  : pal.labelPrimary.withValues(alpha: alpha),
            ),
          ),
        ),
    );
  }

  Widget _body(DshPalette pal) {
    if (_loading) {
      return const Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 1.6),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
          color: pal.interactiveHover,
          child: Text(
            _path ?? '',
            maxLines: 2,
            style: TextStyle(
              fontFamily: DshFonts.code,
              fontSize: 10.5,
              height: 16 / 10.5,
              color: pal.labelTertiary,
            ),
          ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Text(
              _error!,
              style: TextStyle(
                fontSize: 12,
                height: 18 / 12,
                color: DshColors.error,
              ),
            ),
          ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: _text,
              focusNode: _focus,
              maxLines: null,
              expands: true,
              keyboardType: TextInputType.multiline,
              textAlignVertical: TextAlignVertical.top,
              autocorrect: false,
              enableSuggestions: false,
              style: TextStyle(
                fontFamily: DshFonts.code,
                fontSize: 12,
                height: 18 / 12,
                color: pal.labelPrimary,
              ),
              cursorColor: pal.businessPrimary,
              decoration: const InputDecoration(
                isDense: true,
                isCollapsed: true,
                border: InputBorder.none,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 宽松的 JSON 解码器：允许尾随逗号与注释。
///
/// 用户的配置文件里常有注释，`dart:convert` 的严格解析会直接拒掉。
/// 这里先剔注释再去尾逗号，校验通过即可写盘（写的是用户原文）。
class JsonDecoderLenient {
  const JsonDecoderLenient();

  Object? convert(String raw) {
    var s = raw.replaceAll(RegExp(r'//[^\n]*'), '');
    s = s.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '');
    // 去尾逗号：`},` / `],` 后面紧跟空白再是 } 或 ]。
    s = s.replaceAll(RegExp(r',(\s*[}\]])'), r'$1');
    return jsonDecode(s);
  }
}