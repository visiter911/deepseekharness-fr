import 'package:material_ui/material_ui.dart';

import '../../dsh/theme.dart';
import '../menu.dart';
import '../motion.dart';


/// 「第三方模型提供商」内置目录：从目录里选一家，一键把它的**地址与协议**
/// 填进新 provider 草稿，用户只需补 API 密钥。
///
/// # 原版依据
///
/// * 添加卡片的两种方式由 \\`ModelsSection.tsx:573-593\\` 的 SegmentedControl
///   给出，标签是 \\`addCatalog\\`「第三方模型提供商」/ \\`addCustom\\`「自定义模型 API」
///   （\\`client/locales.ts:200-201\\`）。
/// * catalog 面板是一颗「提供商」下拉（\\`ModelsSection.tsx:619-631\\`：
///   \\`t('provider')\\` 标签 + \\`select\\`，列出所有还能添加的目录行），
///   旁边一句 \\`addCatalogHint\\`「从内置目录中选择 OpenAI、Anthropic、Kimi 等
///   提供商，填入其 API 密钥即可使用。」（\\`locales.ts:202\\`）。
///   目录行全部已添加时该选项禁用，并用 \\`addCatalogExhausted\\`
///   「目录中的提供商都已添加。」当 title（\\`ModelsSection.tsx:582-586\\`）。
/// * 选中一行的效果是「用目录里的默认地址建一张 provider 草稿」：
///   地址来自 \\`ProviderEditor\\` 对哪张路由显示 \\`baseUrlDefault\\` /
///   \\`baseUrlConfigured\\`（\\`ProviderEditor.tsx:552-570\\`），协议来自目录行自己的
///   \\`api\\`。所以这里选中的动作就是往草稿里填 base_url 与 protocol。
///
/// # 与内核的对齐（哪些字段是真的）
///
/// 本内核的 provider 形状是 \\`id / name / base_url / protocol / thinking_format /
/// api_key / headers / models\\`（\\`dsh-core-cpp/src/settings/endpoints.cc:393-444\\`），
/// 而 \\`protocol\\` 的合法值就是 \\`kModelProtocols\\`（\\`ui/settings/model_protocols.dart\\`
/// 里那几条 wire 协议，原版 \\`protocol-rules.ts\\` 的同一枚举）。所以每个目录项
/// 只能填**这两个字段**；任何目录项都只提供 base_url 与 protocol，
/// 不编造 provider 之外的新字段。
///
/// ⚠ 目录本身是本移植的常量表，**不是**内核数据：内核没有「内置目录」这层
/// schema（原版的目录在 Host 侧跑，客户端拿的是 \\`settings.models‑directory\\` 行）。
/// 表里每条都写明出处与协议口径，并且仅供用户在添加时选择，写入的仍是被
/// 内核校验的 \\`models.providers[]\\`。谁需要真数据面，见报告「阻塞」。
class ProviderCatalog {
  const ProviderCatalog({
    required this.id,
    required this.displayName,
    required this.baseUrl,
    required this.protocol,
  });

  /// 草稿里的 provider id（写进 providers[i].id）。
  final String id;

  /// 目录里显示的名字（原版 \\`row.entry.displayName\\`）。
  final String displayName;

  /// 目录行的默认 API 地址。
  final String baseUrl;

  /// wire 协议 id，取值必须是 \\`kModelProtocols\\` 里的一条。
  final String protocol;
}

/// 内置目录（原版 \\`addCatalogHint\\` 点名的那几家 + 常见兼容端点）。
///
/// 地址与协议口径：
///   * OpenAI：\\`https://api.openai.com/v1\\`，openai-chat；
///   * Anthropic：\\`https://api.anthropic.com\\`，anthropic-messages；
///   * Kimi（月之暗面）：\\`https://api.moonshot.cn/v1\\`，openai-chat；
///   * DeepSeek：\\`https://api.deepseek.com\\`，openai-chat；
///   * Gemini：\\`https://generativelanguage.googleapis.com/v1beta/openai\\`，
///     openai-chat（本内核没实现 Gemini 原生协议，只走 OpenAI 兼容层）。
/// 用户选中后仍可在编辑器里改地址与协议（原版 \\`ProviderEditor\\` 也允许改）。
const List<ProviderCatalog> kProviderCatalog = <ProviderCatalog>[
  ProviderCatalog(
    id: 'openai',
    displayName: 'OpenAI',
    baseUrl: 'https://api.openai.com/v1',
    protocol: 'openai-chat',
  ),
  ProviderCatalog(
    id: 'anthropic',
    displayName: 'Anthropic',
    baseUrl: 'https://api.anthropic.com',
    protocol: 'anthropic-messages',
  ),
  ProviderCatalog(
    id: 'moonshot',
    displayName: 'Kimi',
    baseUrl: 'https://api.moonshot.cn/v1',
    protocol: 'openai-chat',
  ),
  ProviderCatalog(
    id: 'deepseek',
    displayName: 'DeepSeek',
    baseUrl: 'https://api.deepseek.com',
    protocol: 'openai-chat',
  ),
  ProviderCatalog(
    id: 'gemini',
    displayName: 'Gemini',
    baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
    protocol: 'openai-chat',
  ),
];

/// 目录项能不能再加：原版 \\`addable\\`（\\`ModelsSection.tsx:370-373\\`）
/// 排除「已经配置过」的行（\\`row.configured\\`）。
///
/// 本内核里「已配置」= \\`models.providers[]\\` 里已有同 id 的 provider
/// （provider id 在内核里就是身份，\\`settings/endpoints.cc:393-444\\`）。
///
/// @param configuredIds 现有 provider 的 id 列表
/// @returns 仍可添加的目录项（保持目录顺序）
List<ProviderCatalog> addableCatalog(List<String> configuredIds) {
  return kProviderCatalog
      .where((ProviderCatalog c) => !configuredIds.contains(c.id))
      .toList(growable: false);
}

/// 目录下拉的三条文案（\\`client/locales.ts:200-205\\`，zh 字典）。
class ProviderCatalogCopy {
  ProviderCatalogCopy._();

  /// add（locales.ts:198）。
  static const String add = '添加模型提供商';

  /// addMode（locales.ts:199）：两种方式的切换标签。
  static const String addMode = '添加方式';

  /// addCatalog（locales.ts:200）。
  static const String addCatalog = '第三方模型提供商';

  /// addCustom（locales.ts:201）。
  static const String addCustom = '自定义模型 API';

  /// addCatalogHint（locales.ts:202）。
  static const String addCatalogHint = '从内置目录中选择 OpenAI、Anthropic、Kimi 等提供商，填入其 API 密钥即可使用。';

  /// addCustomHint（locales.ts:203）。
  static const String addCustomHint = '连接中转站、自部署服务或其他兼容 OpenAI / Anthropic / Gemini 协议的接口，需填写 API 地址、协议和模型。';

  /// addCatalogExhausted（locales.ts:204）。
  static const String addCatalogExhausted = '目录中的提供商都已添加。';

  /// provider（locales.ts:206）：下拉的字段标签。
  static const String provider = '提供商';

  /// keyInput（locales.ts:219）：目录选中后唯一还要填的字段。
  static const String keyInput = 'API 密钥';
}

/// 「添加方式」的两种模式（原版 \\`AddMode = 'catalog' | 'custom'\\`，
/// \\`ModelsSection.tsx:60\\`）。
enum AddProviderMode { catalog, custom }

/// 决定添加卡片上要显示哪个模式、哪些模式可选。
///
/// 原版（\\`ModelsSection.tsx:386-391\\`）：
///   * catalogOffered = 有可配置的目录行（本内核恒 true：目录是常量表）；
///   * customOffered = pi-ai namespace 挂上了（本内核恒 true：\\`models\\` 就是
///     自定义 provider 的命名空间）；
///   * bothOffered = 两者都有；两者都没有时不可能（调用方不会打开卡片）；
///   * mode = bothOffered ? addMode : customOffered ? 'custom' : 'catalog'。
///
/// 本内核两种都可用，所以恒为 bothOffered，切换控件一定显示；但函数仍按
/// 原版三分支实现，便于测试覆盖边界。
///
/// @param catalogOffered 目录这一侧是否可用
/// @param customOffered 自定义这一侧是否可用
/// @param chosen 用户当前选中的模式
AddProviderMode resolveAddMode({
  required bool catalogOffered,
  required bool customOffered,
  required AddProviderMode chosen,
}) {
  final bool both = catalogOffered && customOffered;
  if (both) return chosen;
  if (customOffered) return AddProviderMode.custom;
  return AddProviderMode.catalog;
}

/// 添加卡片顶部的模式切换（原版 \\`SegmentedControl\\`，\\`ModelsSection.tsx:573-598\\`）。
///
/// 外观规格：\\`SegmentedControl\\` 是圆角胶囊、选中段底色 module-platform，
/// 段高 28、字号 12/18（与 \\`.linkButton\\` 同档，\\`ModelsSection.module.css:206-214\\`）。
/// 两段不可用时各自置灰并带 title 原因（原版 \\`:584-586\\` 的 title）。
class AddModeSwitch extends StatelessWidget {
  const AddModeSwitch({
    super.key,
    required this.pal,
    required this.value,
    required this.onChanged,
    this.catalogEnabled = true,
    this.customEnabled = true,
  });

  final DshPalette pal;
  final AddProviderMode value;
  final ValueChanged<AddProviderMode> onChanged;
  final bool catalogEnabled;
  final bool customEnabled;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: ProviderCatalogCopy.addMode,
      child: Container(
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(
          color: pal.modulePlatform,
          borderRadius: BorderRadius.circular(DshRadius.sm),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            _segment(AddProviderMode.catalog, ProviderCatalogCopy.addCatalog, catalogEnabled,
                ProviderCatalogCopy.addCatalogExhausted),
            _segment(AddProviderMode.custom, ProviderCatalogCopy.addCustom, customEnabled,
                '没有可用的 API 协议。'),
          ],
        ),
      ),
    );
  }

  Widget _segment(AddProviderMode mode, String label, bool enabled, String disabledReason) {
    final bool selected = mode == value;
    return Semantics(
      button: true,
      selected: selected,
      enabled: enabled,
      label: label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? () => onChanged(mode) : null,
        child: Container(
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? pal.bgBase : Colors.transparent,
            borderRadius: BorderRadius.circular(DshRadius.sm),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: enabled ? pal.labelPrimary : pal.labelCaption,
            ),
          ),
        ),
      ),
    );
  }
}

/// 目录下拉（原版 \\`ModelsSection.tsx:619-631\\`）：字段标签 + 一个列出
/// 可添加目录项的下拉，空表时整块换成 \\`addCatalogExhausted\\` 文案。
///
/// 下拉本身走设置页同一套 [DshMenuAnchor] 外观（\\`ui/menu.dart\\`），
/// 保证与「语言 / 工作步骤展示」这些下拉同一个视觉。
class CatalogProviderSelect extends StatelessWidget {
  const CatalogProviderSelect({
    super.key,
    required this.pal,
    required this.items,
    required this.selectedId,
    required this.onSelect,
  });

  final DshPalette pal;

  /// 仍可添加的目录项（[addableCatalog] 的结果，可为空）。
  final List<ProviderCatalog> items;

  /// 当前草稿对应的目录 id；不在表里时下拉显示「提供商」。
  final String selectedId;

  final ValueChanged<ProviderCatalog> onSelect;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) {
      return Text(
        ProviderCatalogCopy.addCatalogExhausted,
        style: TextStyle(fontSize: 12, height: 18 / 12, color: pal.labelTertiary),
      );
    }
    final ProviderCatalog? current = items.cast<ProviderCatalog?>().firstWhere(
          (ProviderCatalog? c) => c!.id == selectedId,
          orElse: () => null,
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          ProviderCatalogCopy.provider,
          style: TextStyle(fontSize: 12, height: 18 / 12, color: pal.labelTertiary),
        ),
        const SizedBox(height: 6),
        Pressable(
          scale: 0.98,
          child: DshMenuAnchor(
            pal: pal,
            minWidth: 180,
            items: <DshMenuEntry>[
              for (final ProviderCatalog c in items)
                DshMenuEntry(
                  label: c.displayName,
                  selected: c.id == selectedId,
                  onTap: () => onSelect(c),
                ),
            ],
            child: Container(
              height: 34,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color: pal.modulePlatform,
                borderRadius: BorderRadius.circular(DshRadius.md),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    current?.displayName ?? ProviderCatalogCopy.provider,
                    style: TextStyle(fontSize: 13, height: 22 / 13, color: pal.labelPrimary),
                  ),
                  const SizedBox(width: 8),
                  Icon(Icons.keyboard_arrow_down, size: 14, color: pal.labelSecondary),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}