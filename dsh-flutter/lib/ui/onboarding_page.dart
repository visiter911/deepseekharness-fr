import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/theme.dart';
import 'motion.dart';

/// 首次启动引导：选一个模型服务商，填密钥，落库，进聊天。
///
/// 为什么需要它：以前的构建把 `http://127.0.0.1:18080` 写死进 APK，
/// 那是开发机的地址；别人装上去只会看到「连接失败」。
/// 现在出厂配置全空，第一次打开必须自己选一个。
///
/// 预设有两种形态：
///   * 官方/第三方厂商：只需 API Key，base_url 与模型 id 有默认值；
///   * 自定义：自己填 base_url + 模型 id（接中转站、自部署）。
class OnboardingPage extends StatefulWidget {
  const OnboardingPage({super.key, required this.client, required this.onDone});

  final DshClient client;

  /// 配置完成回调：外层据此切到聊天页。
  final VoidCallback onDone;

  @override
  State<OnboardingPage> createState() => _OnboardingPageState();
}

/// 一个内置厂商预设。
class _Preset {
  const _Preset({
    required this.id,
    required this.name,
    required this.baseUrl,
    required this.models,
    required this.protocol,
    this.hint = '',
  });

  final String id;
  final String name;
  final String baseUrl;

  /// 该厂商常用模型；用户也可以手填。
  final List<String> models;
  final String protocol;
  final String hint;
}

/// 预设表。
///
/// 顺序即展示顺序；「自定义」放最后。base_url 用的是各家公开文档里的地址。
/// 模型 id 只列常见几个，用户可在下一步改。
const List<_Preset> _presets = [
  _Preset(
    id: 'deepseek',
    name: 'DeepSeek',
    baseUrl: 'https://api.deepseek.com',
    models: ['deepseek-chat', 'deepseek-reasoner'],
    protocol: 'openai-chat',
    hint: '官方 API，按量计费',
  ),
  _Preset(
    id: 'openai',
    name: 'OpenAI',
    baseUrl: 'https://api.openai.com',
    models: ['gpt-4o', 'gpt-4o-mini', 'o3-mini'],
    protocol: 'openai-chat',
    hint: '需要 OpenAI 账号',
  ),
  _Preset(
    id: 'anthropic',
    name: 'Anthropic',
    baseUrl: 'https://api.anthropic.com',
    models: ['claude-sonnet-4-5', 'claude-opus-4-1', 'claude-haiku-4-5'],
    protocol: 'anthropic-messages',
    hint: 'Claude 系列',
  ),
  _Preset(
    id: 'moonshot',
    name: 'Moonshot / Kimi',
    baseUrl: 'https://api.moonshot.cn/v1',
    models: ['moonshot-v1-8k', 'moonshot-v1-32k', 'kimi-k2-0711-preview'],
    protocol: 'openai-chat',
    hint: '国内直连',
  ),
  _Preset(
    id: 'zhipu',
    name: '智谱 GLM',
    baseUrl: 'https://open.bigmodel.cn/api/paas/v4',
    models: ['glm-4-plus', 'glm-4-flash'],
    protocol: 'openai-chat',
    hint: '国内直连',
  ),
  _Preset(
    id: 'dashscope',
    name: '阿里通义千问',
    baseUrl: 'https://dashscope.aliyuncs.com/compatible-mode/v1',
    models: ['qwen-max', 'qwen-plus', 'qwen-turbo'],
    protocol: 'openai-chat',
    hint: 'DashScope 兼容模式',
  ),
  _Preset(
    id: 'custom',
    name: '自定义',
    baseUrl: '',
    models: [],
    protocol: 'openai-chat',
    hint: '中转站 / 自部署 / 其它兼容服务',
  ),
];

class _OnboardingPageState extends State<OnboardingPage> {
  int _step = 0; // 0 = 选厂商，1 = 填密钥
  _Preset _preset = _presets.first;
  final _apiKey = TextEditingController();
  final _baseUrl = TextEditingController();
  final _model = TextEditingController();
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _apiKey.dispose();
    _baseUrl.dispose();
    _model.dispose();
    super.dispose();
  }

  void _pick(_Preset p) {
    setState(() {
      _preset = p;
      _baseUrl.text = p.baseUrl;
      _model.text = p.models.isEmpty ? '' : p.models.first;
      _step = 1;
      _error = null;
    });
  }

  /// 落库：写 llm（网关/密钥/模型）+ models.providers[0]（供设置页展示）。
  Future<void> _finish() async {
    final baseUrl = _baseUrl.text.trim();
    final model = _model.text.trim();
    if (baseUrl.isEmpty) {
      setState(() => _error = '请填写 Base URL');
      return;
    }
    // 密钥必填：缺了它「开始使用」会把用户送进主界面，而第一条消息必然
    // 401 失败 —— 那时用户已经离开配置页，很难联想到是密钥没填。
    // 原版 onboarding 也是必填项（空值不放行）。
    if (_apiKey.text.trim().isEmpty) {
      setState(() => _error = '请填写 API 密钥');
      return;
    }
    if (model.isEmpty) {
      setState(() => _error = '请填写模型 id');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      // 先写 llm：运行时 CurrentLlm() 优先读它。
      await _saveNs('llm', {
        'base_url': baseUrl,
        'model': model,
        if (_apiKey.text.isNotEmpty) 'api_key': _apiKey.text,
      });
      // 再写 models：让设置页能显示成一个 provider，并带上协议。
      await _saveNs('models', {
        'default_provider': _preset.id,
        'providers': [
          {
            'id': _preset.id,
            'name': _preset.name,
            'base_url': baseUrl,
            'protocol': _preset.protocol,
            'api_key': _apiKey.text,
            'models': [
              {
                'id': model,
                'display_name': model,
              },
            ],
          },
        ],
      });
      if (!mounted) return;
      widget.onDone();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '保存失败：$e';
      });
    }
  }

  /// 写一个 namespace；revision 取当前值（引导阶段不会有并发）。
  Future<void> _saveNs(String ns, Map<String, Object?> patch) async {
    final v = await widget.client.rpc('settings/describe', const {});
    var rev = 0;
    for (final item in (v['namespaces'] as List? ?? const [])) {
      final m = item as Map;
      if (m['ns'] == ns) rev = (m['revision'] as num?)?.toInt() ?? 0;
    }
    await widget.client.rpc('settings/update', {
      'ns': ns,
      'patch': patch,
      'expectedRevision': rev,
    });
  }

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    return Scaffold(
      backgroundColor: pal.bgBase,
      body: SafeArea(
        child: _step == 0 ? _presetList(pal) : _configForm(pal),
      ),
    );
  }

  Widget _presetList(DshPalette pal) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 32, 20, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '先选一个模型服务商',
                style: TextStyle(
                  fontSize: 22,
                  height: 30 / 22,
                  fontWeight: FontWeight.w600,
                  color: pal.labelPrimary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'DSH 用你自己的 API 密钥调用模型，不经过任何中转。',
                style: TextStyle(
                  fontSize: 13,
                  height: 20 / 13,
                  color: pal.labelTertiary,
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
            itemCount: _presets.length,
            separatorBuilder: (_, _) => const SizedBox(height: 8),
            itemBuilder: (context, i) => _presetTile(pal, _presets[i]),
          ),
        ),
      ],
    );
  }

  Widget _presetTile(DshPalette pal, _Preset p) {
    return Pressable(
      scale: 0.98,
      child: GestureDetector(
        onTap: () => _pick(p),
        behavior: HitTestBehavior.opaque,
        child: Container(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          decoration: BoxDecoration(
            color: pal.bgBase,
            borderRadius: BorderRadius.circular(DshRadius.lg),
            border: Border.all(color: pal.borderL4, width: 0.5),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      p.name,
                      style: TextStyle(
                        fontSize: 15,
                        height: 22 / 15,
                        fontWeight: FontWeight.w500,
                        color: pal.labelPrimary,
                      ),
                    ),
                    if (p.hint.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        p.hint,
                        style: TextStyle(
                          fontSize: 12,
                          height: 18 / 12,
                          color: pal.labelTertiary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              Icon(Icons.chevron_right, size: 18, color: pal.labelCaption),
            ],
          ),
        ),
      ),
    );
  }

  Widget _configForm(DshPalette pal) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 20, 0),
          child: Row(
            children: [
              GestureDetector(
                onTap: () => setState(() {
                  _step = 0;
                  _error = null;
                }),
                behavior: HitTestBehavior.opaque,
                child: SizedBox(
                  width: 40,
                  height: 40,
                  child: Icon(Icons.arrow_back, size: 20, color: pal.labelPrimary),
                ),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  _preset.name,
                  style: TextStyle(
                    fontSize: 17,
                    height: 24 / 17,
                    fontWeight: FontWeight.w600,
                    color: pal.labelPrimary,
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
            children: [
              _label(pal, 'API 密钥'),
              const SizedBox(height: 6),
              _field(pal, _apiKey, hint: 'sk-…', obscure: true),
              const SizedBox(height: 16),
              _label(pal, 'Base URL'),
              const SizedBox(height: 6),
              _field(pal, _baseUrl, hint: 'https://…'),
              const SizedBox(height: 16),
              _label(pal, '模型 id'),
              const SizedBox(height: 6),
              _field(pal, _model, hint: 'model-name'),
              if (_preset.models.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  children: [
                    for (final m in _preset.models)
                      GestureDetector(
                        onTap: () => setState(() => _model.text = m),
                        behavior: HitTestBehavior.opaque,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: m == _model.text
                                ? pal.navItemActive
                                : Colors.transparent,
                            borderRadius:
                                BorderRadius.circular(DshRadius.pill),
                            border: Border.all(
                              color: pal.borderL3,
                              width: 0.5,
                            ),
                          ),
                          child: Text(
                            m,
                            style: TextStyle(
                              fontFamily: DshFonts.code,
                              fontSize: 11,
                              height: 16 / 11,
                              color: pal.labelPrimary,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 14),
                Text(
                  _error!,
                  style: TextStyle(
                    fontSize: 12,
                    height: 18 / 12,
                    color: DshColors.error,
                  ),
                ),
              ],
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
          child: GestureDetector(
            onTap: _saving ? null : () => unawaited(_finish()),
            behavior: HitTestBehavior.opaque,
            child: Container(
              height: 44,
              decoration: BoxDecoration(
                color: _saving
                    ? pal.buttonInfoFill.withValues(alpha: 0.4)
                    : pal.buttonInfoFill,
                borderRadius: BorderRadius.circular(DshRadius.md),
              ),
              alignment: Alignment.center,
              child: Text(
                _saving ? '保存中…' : '开始使用',
                style: TextStyle(
                  fontSize: 15,
                  height: 22 / 15,
                  fontWeight: FontWeight.w500,
                  color: pal.labelOnColor,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _label(DshPalette pal, String text) {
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

  Widget _field(
    DshPalette pal,
    TextEditingController controller, {
    required String hint,
    bool obscure = false,
  }) {
    return Container(
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: pal.bgBase,
        borderRadius: BorderRadius.circular(DshRadius.md),
        border: Border.all(color: pal.borderL4, width: 0.5),
      ),
      alignment: Alignment.centerLeft,
      child: TextField(
        controller: controller,
        obscureText: obscure,
        autocorrect: false,
        enableSuggestions: false,
        cursorColor: pal.businessPrimary,
        style: TextStyle(
          fontSize: 14,
          height: 22 / 14,
          color: pal.labelPrimary,
        ),
        decoration: InputDecoration.collapsed(
          hintText: hint,
          hintStyle: TextStyle(
            fontSize: 14,
            height: 22 / 14,
            color: pal.labelCaption,
          ),
        ),
      ),
    );
  }
}