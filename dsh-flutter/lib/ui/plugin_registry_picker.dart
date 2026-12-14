/// 插件安装对话框里那一行「安装源」选择器（原版 registry toggle + 浮层）。
///
/// 原版依据（路径相对 node_modules/@deepseek-ai/）：
///   * 触发键：可见文字「安装源」+ 当前选中的源名 + chevron ——
///     dsh-client-ui-plugin-manager/src/client/PluginManagerPage.tsx:1222-1237，
///     aria-label 取字典 registryLegend（「从哪个 npm 源下载插件」）—— locales.ts:91-92。
///   * 展开后的浮层：fieldset，逐行单选的 [默认安装源 / npm 官方源 / 中国大陆镜像源]
///     + 最后一行「自定义地址」带输入框 —— PluginManagerPage.tsx:1268-1350，
///     行排版 CSS:1015-1087。
///   * 有哪些可选项由插件管理器给的 registries 决定，顺序是「首个 → 备选 → pnpm 自己的」，
///     各自只出现一次 —— manager-store.ts:177-193（offeredRegistries）；
///     去重键是规范化后的 URL，pnpm 自己的配置代表它指向的那个源 —— manager-store.ts:160-175（registryKey）。
///   * 源名：npm 官方按名字认（registry.npmjs.org），已知镜像按名字认（registry.npmmirror.com），
///     其余显示主机名；名字与主机不同时主机以 tertiary 小字补在后面 ——
///     presentation.ts:29-46（registryText）与 PluginManagerPage.tsx:943-947（registryOption）。
///   * 自定义地址必须是以 http:// 或 https:// 开头的地址，否则输入框下出错误句 ——
///     PluginManagerPage.tsx:1342-1345；文案键 registryCustomPlaceholder/registryCustomInvalid/
///     registryCustomHint —— locales.ts:97-99。
///   * 规范化：小写主机 + 结尾斜杠 —— dsh-plugin-manager/src/registry.ts:28-37（normalizeRegistry）。
///
/// 数据面：选择器**不自己发请求**。选中的源由调用方拼进 plugin/install 的 registry 参数
/// （内核 install_rpc.cc:796-800：`archive registry 允许调用方覆盖（企业内网镜像）；缺省用 npm 官方`），
/// 本机内核只接受**一个**源，所以这里是「单选并返回 URL」，不是原版的多源回退计划。
library;

import 'package:material_ui/material_ui.dart';

import '../dsh/icons.dart';
import '../dsh/theme.dart';
import 'motion.dart';

// ---------------------------------------------------------------------------
// 文案（locales.ts:91-99 的中文，逐字照抄）
// ---------------------------------------------------------------------------

/// 「安装源」那一组的中文文案，键名与原版一致。
class RegistryCopy {
  RegistryCopy._();

  static const String toggle = '安装源';
  static const String legend = '从哪个 npm 源下载插件';
  static const String defaultName = '默认安装源';
  static const String official = 'npm 官方源';
  static const String npmmirror = '中国大陆镜像源';
  static const String custom = '自定义地址';
  static const String customPlaceholder = 'https://npm.example.com/';
  static const String customHint = '填写内网或私有 npm 源地址，以 http:// 或 https:// 开头。若为需要登录的源，请把凭据放在本机的 ~/.npmrc 里。';
  static const String customInvalid = '请输入以 http:// 或 https:// 开头的地址';
  static const String listSeparator = '、';
}

// ---------------------------------------------------------------------------
// 纯逻辑：规范化、名字、去重、有效性（全部可单测）
// ---------------------------------------------------------------------------

/// npm 官方源（registry.ts:14）。
const String kOfficialNpmRegistry = 'https://registry.npmjs.org/';

/// 公开镜像源（registry.ts:17）。
const String kNpmmirrorRegistry = 'https://registry.npmmirror.com/';

/// 一个源地址规范化后的比较键：小写主机、路径结尾带斜杠（registry.ts:28-37）。
///
/// 非法地址**原样返回**（原版在这里抛错；调用方是「宿主校验过的源」，
/// 一个记错了的旧地址不该让整组炸掉 —— presentation.ts:41-45 同口径）。
String normalizeRegistryUrl(String url) {
  final Uri? parsed = Uri.tryParse(url);
  if (parsed == null) return url;
  final String scheme = parsed.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return url;
  if (parsed.host.isEmpty) return url;
  var path = parsed.path;
  if (!path.endsWith('/')) path = '$path/';
  final String port = parsed.hasPort ? ':${parsed.port}' : '';
  final String query = parsed.hasQuery ? '?${parsed.query}' : '';
  return '$scheme://${parsed.host.toLowerCase()}$port$path$query';
}

/// 自定义地址是否合法：http(s) 且带主机（Locales.ts:99 的句子）。
bool isValidRegistryUrl(String url) {
  final Uri? parsed = Uri.tryParse(url.trim());
  if (parsed == null) return false;
  final String scheme = parsed.scheme.toLowerCase();
  return (scheme == 'http' || scheme == 'https') && parsed.host.isNotEmpty;
}

/// 已知镜像按名字认（presentation.ts:13-15 的 REGISTRY_COPY）。
const Map<String, String> _registryNameByHost = <String, String>{
  'registry.npmmirror.com': RegistryCopy.npmmirror,
};

/// npm 官方的 host（presentation.ts:18）。
const String _officialHost = 'registry.npmjs.org';

/// 一个源怎么读：名字 + 它指向的主机（presentation.ts:29-36）。
///
/// [registry] 为 null 表示「pnpm 自己配置指向的那个源」；[resolved] 是它指向的 URL。
/// 两者都空时名字用中性的「默认安装源」，主机显示 npm 官方（同原版 :32）。
({String name, String host}) registryText(String? registry, {String? resolved}) {
  final String? url = registry ?? resolved;
  if (url == null) {
    return (name: RegistryCopy.defaultName, host: _officialHost);
  }
  final String host = _registryHost(url);
  if (host == _officialHost) return (name: RegistryCopy.official, host: host);
  final String? known = _registryNameByHost[host];
  return (name: known ?? host, host: host);
}

/// URL 的主机；解析不了就原样（presentation.ts:39-46）。
String _registryHost(String url) {
  final Uri? parsed = Uri.tryParse(url);
  if (parsed == null || parsed.host.isEmpty) return url;
  return parsed.host;
}

/// 选择器里的一个选项。
///
/// [registry] 为 null 表示「pnpm 自己的配置」；[custom] 为 true 时这行是输入框。
class RegistryOption {
  const RegistryOption({required this.registry, this.custom = false, this.draft = ''});

  final String? registry;
  final bool custom;

  /// 自定义行的当前草稿（原版 customRegistryDraft，TSX:1061）。
  final String draft;

  String get key => custom ? 'custom' : (registry ?? 'own');
}

/// 选中的源：原版 RegistryChoice（manager-store.ts:148-151）。
class RegistryChoice {
  const RegistryChoice.offered(this.registry) : url = null;

  const RegistryChoice.custom(this.url) : registry = null;

  /// offered：pnpm 的风格（null = 它自己的配置指向的源）。
  final String? registry;

  /// custom：用户手打/选中的地址。
  final String? url;

  bool get isCustom => url != null;
}

/// 可选项：宿主给的第一个源、备选源、pnpm 自己的，各一次（manager-store.ts:183-193）。
///
/// [registry] 为 null 时【一个可选项都不给】（宿主还没读到配置），与原版
/// `registries === null ? [] : [...]` 一致。
List<String?> offeredRegistries({
  required List<String?> registries,
}) {
  final List<String?> offered = <String?>[];
  final List<String> keys = <String>[];
  for (final String? registry in registries) {
    final String key = normalizeRegistryUrl(registry ?? '');
    if (keys.contains(key)) continue;
    offered.add(registry);
    keys.add(key);
  }
  return offered;
}

/// 选中的源显示成什么（PluginManagerPage.tsx:1153）。
String registryChoiceTitle(RegistryChoice choice, {String? resolved}) {
  if (choice.isCustom) return RegistryCopy.custom;
  return registryText(choice.registry, resolved: resolved).name;
}

// ---------------------------------------------------------------------------
// 组件
// ---------------------------------------------------------------------------

/// 「安装源」触发键 + 展开后的选项浮层（不下拉成系统菜单，按原版画成一块）。
class RegistryPicker extends StatelessWidget {
  const RegistryPicker({
    super.key,
    required this.registry,
    required this.expanded,
    required this.loading,
    required this.currentTitle,
    this.onToggle,
  });

  /// 当前选中的源（名义 URL）；null = pnpm 自己的配置。
  final String? registry;
  final bool expanded;

  /// 安装进行中：触发键禁用（TSX:1230 的 `disabled={checking}`）。
  final bool loading;

  /// 已拼接好的「当前选中的源名」。
  final String currentTitle;

  final VoidCallback? onToggle;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    return Pressable(
      enableHaptic: false,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: loading ? null : onToggle,
        child: Semantics(
          button: true,
          label: RegistryCopy.legend,
          child: Tooltip(
            message: RegistryCopy.legend,
            child: Opacity(
              opacity: loading ? 0.6 : 1,
              child: Container(
                // CSS:937-950：inline-flex、gap 6、高 28、padding 0 8 0 10、
                // 0.5px border-l4、r-md、bg-layer-2、12.5/18、label-secondary。
                height: 28,
                padding: const EdgeInsets.only(left: 10, right: 8),
                decoration: BoxDecoration(
                  color: expanded
                      ? (pal.dark ? const Color(0xFF2A2A2B) : const Color(0xFFF5F6F7))
                      : pal.bgLayer2,
                  borderRadius: BorderRadius.circular(DshRadius.md),
                  border: Border.all(
                    color: expanded ? pal.borderL3 : pal.borderL4,
                    width: 0.5,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      RegistryCopy.toggle,
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 18 / 12.5,
                        color: pal.labelSecondary,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        currentTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        // CSS:972-975：w500 + label-primary。
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 18 / 12.5,
                          fontWeight: FontWeight.w500,
                          color: pal.labelPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Transform.rotate(
                      // 展开时 chevron 翻转（CSS:968-970）。
                      angle: expanded ? 3.141592653589793 : 0,
                      child: DshIcon(
                        path: DshIcons.chevronDown,
                        viewBox: DshIcons.chevronDownVb,
                        size: 12,
                        color: pal.labelTertiary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
/// 展开后的选项清单：[offered] 是宿主给的源，最后一行恒为「自定义地址」。
///
/// 选择回调 [onChoose]：非自定义行给 `(registry: null|url, custom: false)`；
/// 自定义行的输入框每次都把**当前草稿**交出去（`custom: true`），
/// 抓原版 TSX:1315/1333 的 `onChooseRegistry({kind:'custom', url})`。
class RegistryOptions extends StatefulWidget {
  const RegistryOptions({
    super.key,
    required this.offered,
    required this.choice,
    required this.resolved,
    required this.onChoose,
  });

  /// 宿主可选源（null 表示 pnpm 自己的配置）。
  final List<String?> offered;

  final RegistryChoice choice;

  /// pnpm 自己的配置指向的 URL（读过才有）。
  final String? resolved;

  final void Function(RegistryChoice choice) onChoose;

  @override
  State<RegistryOptions> createState() => _RegistryOptionsState();
}

class _RegistryOptionsState extends State<RegistryOptions> {
  late final TextEditingController _draft = TextEditingController(
    text: widget.choice.url ?? '',
  );

  /// 自定义草稿是否非法（原版 registryError；空串不算错 —— 还没输完）。
  bool get _invalid => _draft.text.trim().isNotEmpty && !isValidRegistryUrl(_draft.text);

  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }

  void _pickCustom([String? text]) {
    widget.onChoose(RegistryChoice.custom(text ?? _draft.text));
  }

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    return Container(
      // CSS:979-1013：宽 min(440, 100vw-24)、padding 8、gap 4、bg-layer-2、r-lg。
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: pal.bgLayer2,
        borderRadius: BorderRadius.circular(DshRadius.lg),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: pal.borderL1,
            spreadRadius: 0.5,
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (final String? registry in widget.offered)
            _radioRow(
              pal,
              checked: !widget.choice.isCustom && widget.choice.registry == registry,
              label: registryText(registry, resolved: widget.resolved),
              onTap: () => widget.onChoose(RegistryChoice.offered(registry)),
            ),
          _customRow(pal),
        ],
      ),
    );
  }

  /// 一行单选：radio 16 + 标题 13/20 + 主机小字（CSS:1032-1061）。
  Widget _radioRow(
    DshPalette pal, {
    required bool checked,
    required ({String name, String host}) label,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            _RadioDot(pal: pal, checked: checked, topGap: 2),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    label.name,
                    style: TextStyle(
                      fontSize: 13,
                      height: 20 / 13,
                      color: pal.labelPrimary,
                    ),
                  ),
                  // 名字与主机不同才补主机（TSX:946）。
                  if (label.name != label.host)
                    Text(
                      label.host,
                      style: TextStyle(
                        fontSize: 12,
                        height: 18 / 12,
                        color: pal.labelTertiary,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 「自定义地址」行：单选 + 输入框 + 非法提示 + 说明（TSX:1303-1346）。
  Widget _customRow(DshPalette pal) {
    final bool checked = widget.choice.isCustom;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _pickCustom,
            child: Row(
              children: <Widget>[
                _RadioDot(pal: pal, checked: checked, topGap: 0),
                const SizedBox(width: 10),
                Text(
                  RegistryCopy.custom,
                  style: TextStyle(
                    fontSize: 13,
                    height: 20 / 13,
                    color: pal.labelPrimary,
                  ),
                ),
              ],
            ),
          ),
          // CSS:1070-1081：高 32、margin-left 26、padding 0 10、0.5px border-l4、r-md。
          Padding(
            padding: const EdgeInsets.only(left: 26, top: 4),
            child: Container(
              height: 32,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: pal.bgBase,
                borderRadius: BorderRadius.circular(DshRadius.md),
                border: Border.all(
                  color: _invalid ? DshColors.error : pal.borderL4,
                  width: 0.5,
                ),
              ),
              child: Center(
                child: TextField(
                  controller: _draft,
                  style: TextStyle(
                    fontSize: 13,
                    height: 20 / 13,
                    color: pal.labelPrimary,
                  ),
                  decoration: InputDecoration.collapsed(
                    hintText: RegistryCopy.customPlaceholder,
                    hintStyle: TextStyle(
                      fontSize: 13,
                      height: 20 / 13,
                      color: pal.labelTertiary,
                    ),
                  ),
                  onTap: _pickCustom,
                  onChanged: (String value) {
                    setState(() {});
                    _pickCustom(value);
                  },
                ),
              ),
            ),
          ),
          if (_invalid)
            Padding(
              padding: const EdgeInsets.only(left: 26, top: 4),
              child: Text(
                RegistryCopy.customInvalid,
                style: TextStyle(fontSize: 12, height: 18 / 12, color: DshColors.error),
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(left: 26, top: 4),
            child: Text(
              RegistryCopy.customHint,
              style: TextStyle(fontSize: 12, height: 18 / 12, color: pal.labelTertiary),
            ),
          ),
        ],
      ),
    );
  }
}

/// 16×16 的单选点：外圈 1px + 选中时的品牌色实心点。
class _RadioDot extends StatelessWidget {
  const _RadioDot({required this.pal, required this.checked, required this.topGap});

  final DshPalette pal;
  final bool checked;
  final double topGap;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: EdgeInsets.only(top: topGap),
      width: 16,
      height: 16,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: pal.labelCaption, width: 1),
        color: pal.bgBase,
      ),
      child: checked
          ? Center(
              child: Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: pal.businessPrimary,
                  shape: BoxShape.circle,
                ),
              ),
            )
          : null,
    );
  }
}
