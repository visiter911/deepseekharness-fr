import 'package:material_ui/material_ui.dart';

/// DSH 设计 token，逐条对齐内核的 `--dsw-*` CSS 变量。
///
/// 来源：`packages/client/ui-theme/src/styles/design-platform.css`（原始值直接抄，不做换算）。
/// 只搬界面实际用到的那些——全量有 600 多个 token。
///
/// 注意**字体**：原版正文用系统 sans 栈
/// （`-apple-system, 'Segoe UI', 'PingFang SC', 'Microsoft YaHei', ...`），
/// Montserrat 只用在 onboarding 的品牌标题上（`--dsw-font-family-brand`）。
/// 早先版本把 Montserrat 套到全站，观感与原版差得最远的就是这一条。
class DshColors {
  DshColors._();

  // ---- 静态色阶（neutral-bluish / deepseek），与原版 token 一一对应 ----
  static const nb00 = Color(0xFFFFFFFF);
  static const nb50 = Color(0xFFF9FAFB);
  static const nb60 = Color(0xFFF5F6F7);
  static const nb75 = Color(0xFFF1F3F5);
  static const nb100 = Color(0xFFEBEEF2);
  static const nb200 = Color(0xFFE1E5EE);
  static const nb300 = Color(0xFFCFD3D6);
  static const nb400 = Color(0xFFADB2B8);
  static const nb500 = Color(0xFF979DA6);
  static const nb600 = Color(0xFF81858C);
  static const nb700 = Color(0xFF61666B);
  static const nb800 = Color(0xFF353638);
  static const nb850 = Color(0xFF2C2C2E);
  static const nb875 = Color(0xFF232324);
  static const nb900 = Color(0xFF1B1B1C);
  static const nb950 = Color(0xFF151517);
  static const nb1000 = Color(0xFF0F1115);

  static const ds50 = Color(0xFFEDF3FE);
  static const ds100 = Color(0xFFE4EDFD);
  static const ds200 = Color(0xFFD3E2FF);
  static const ds300 = Color(0xFFB7C8FE);
  static const ds400 = Color(0xFF7AAAFF);
  static const ds450 = Color(0xFF5686FE);
  static const ds500 = Color(0xFF4176E6);
  static const ds600 = Color(0xFF4868B2);
  static const ds800 = Color(0xFF34415B);
  static const ds900 = Color(0xFF283142);

  static const error = Color(0xFFD93036);

  /// 轨迹页用的三档状态色。原版取自 `--dsw-alias-state-*`：
  /// warn 偏琥珀、success 偏绿、purple 是 message 行专用的品牌紫。
  static const warn = Color(0xFFC77700);
  static const success = Color(0xFF2E9E5B);
  static const purple = Color(0xFF7B5CD6);
}

/// 圆角。值与 `--dsw-radius-*` 完全一致。
class DshRadius {
  DshRadius._();
  static const xs = 4.0;
  static const sm = 8.0;
  static const md = 12.0;
  static const lg = 16.0;
  static const xl = 20.0;

  /// 输入卡专用：原版 `--dsw-radius-panel: 28px`。
  static const panel = 28.0;
  static const pill = 999.0;
}

/// 间距。原版没有统一的间距 token，这里是按各组件实测值归纳的常用档。
class DshSpace {
  DshSpace._();
  static const xxs = 2.0;
  static const xs = 4.0;
  static const s6 = 6.0;
  static const sm = 8.0;
  static const s10 = 10.0;
  static const md = 12.0;
  static const lg = 16.0;
  static const xl = 20.0;
  static const xxl = 24.0;
}

/// 字体族。
class DshFonts {
  DshFonts._();

  /// 正文：原版 `--dsh-font-family-text-default`。
  ///
  /// Flutter 不能直接吃 CSS 字体栈，Android 上这个栈最终落到 Roboto / 系统中文字体，
  /// 所以这里留空表示「用平台默认 sans」——刻意不指定字体名，交给系统解析。
  static const text = '';

  /// 品牌字：原版只在 onboarding 用 `--dsw-font-family-brand`。
  static const brand = 'Montserrat';

  /// 代码：原版 `--dsh-font-family-code-default`，Android 上即 monospace。
  static const code = 'monospace';
}

/// 排版。
///
/// 字号/行高原版用 CSS 变量表达（`--dsh-content-font-size: 14px`、
/// 行高 `calc(24px + delta)`），默认档即 14/24。
class DshText {
  DshText._();

  /// 首屏标题：原版 `figma 34:10411` 26/32 **wt500**（不是 600，也不是 28px）。
  ///
  /// 刻意不指定字体：`HeroShell.module.css` 的 `.headline` 只写了
  /// font-size/line-height/weight，没有 font-family，所以它跟随正文系统字体。
  /// Montserrat 是 onboarding 专用的，套到这里就与原版不同源。
  static const hero = TextStyle(
    fontSize: 26,
    height: 32 / 26,
    fontWeight: FontWeight.w500,
  );

  /// 正文：14/24。
  static const body = TextStyle(
    fontSize: 14,
    height: 24 / 14,
    fontWeight: FontWeight.w400,
  );

  /// 次级正文：13/20，用于思考标题、工具行、摘要。
  static const secondary = TextStyle(
    fontSize: 13,
    height: 20 / 13,
    fontWeight: FontWeight.w400,
  );

  /// 说明文字：12/18。
  static const caption = TextStyle(
    fontSize: 12,
    height: 18 / 12,
    fontWeight: FontWeight.w400,
  );

  /// 思考正文：13/20（原版 Think 文字用 secondary 档）。
  static const reasoning = TextStyle(
    fontSize: 13,
    height: 20 / 13,
    fontWeight: FontWeight.w400,
  );

  /// 代码。
  static const code = TextStyle(
    fontFamily: DshFonts.code,
    fontSize: 13,
    height: 20 / 13,
  );
}

/// 语义配色。
///
/// 原版把静态色阶包一层语义别名（`--dsw-alias-label-primary` 等），
/// 亮/暗两套各自绑定不同色阶。这里照搬这个结构：组件只读语义名，
/// 不再到处写 `dark ? xxx : yyy` 三元。
class DshPalette {
  const DshPalette({
    required this.dark,
    required this.bgBase,
    required this.inputMajor,
    required this.bubble,
    required this.selector,
    required this.interactiveHover,
    required this.borderL1,
    required this.borderL2,
    required this.borderL3,
    required this.borderL4,
    required this.labelPrimary,
    required this.labelSecondary,
    required this.labelTertiary,
    required this.labelCaption,
    required this.labelOnColor,
    required this.businessPrimary,
    required this.businessTertiary,
    required this.buttonInfoFill,
    required this.buttonInfoHover,
    required this.buttonFloatingFill,
    required this.sidebarFill,
    required this.menuSurface,
    required this.modulePlatform,
    required this.borderSelected,
    required this.navItemActive,
    required this.bgLayer2,
  });

  final bool dark;

  /// `--dsw-alias-bg-base`
  final Color bgBase;

  /// `--dsw-specific-input-major`（输入卡底色）
  final Color inputMajor;

  /// `--dsw-specific-bubble`（用户气泡底色，亮色是浅蓝而非灰）
  final Color bubble;

  /// `--dsw-specific-selector`（圆形次级按钮底色）
  final Color selector;

  /// `--dsw-alias-interactive-bg-hover`
  final Color interactiveHover;

  final Color borderL1;
  final Color borderL2;
  final Color borderL3;
  final Color borderL4;

  final Color labelPrimary;
  final Color labelSecondary;
  final Color labelTertiary;
  final Color labelCaption;
  final Color labelOnColor;

  /// --dsw-alias-label-primary-foreground：以 [labelPrimary] 为底时的前景色。
  ///
  /// 亮色 labelPrimary 是近黑 → 白字；暗色是近白 → 深字。暗色下不能沿用
  /// [labelOnColor]（恒白），否则就是白底白字。
  Color get labelPrimaryForeground =>
      dark ? DshColors.nb1000 : DshColors.nb00;

  /// --dsw-alias-label-primary-inverted：以 [labelPrimary] 为底时的反色字
  /// （构建版本角标、附件移除键）。亮色 nb00，暗色 nb800。
  Color get labelPrimaryInverted => dark ? DshColors.nb800 : DshColors.nb00;

  /// --dsw-alias-switch-thumb：开关关态 thumb。亮色 nb00，暗色 nb400。
  Color get switchThumb => dark ? DshColors.nb400 : DshColors.nb00;

  /// `--dsw-alias-state-business-primary`（选中态、光标、品牌蓝）
  final Color businessPrimary;

  /// `--dsw-alias-state-business-tertiary`（Preview 胶囊底色）
  final Color businessTertiary;

  /// `--dsw-alias-button-info-fill` / hover
  final Color buttonInfoFill;
  final Color buttonInfoHover;

  /// `--dsw-alias-button-floating-fill`（回到底部的浮动按钮）
  final Color buttonFloatingFill;

  /// `--dsw-specific-sidebar-fill`（左侧 rail 底色，比正文底色暗一档）
  final Color sidebarFill;

  /// `--dsw-specific-menu`（下拉面板底色，亮/暗都是半透明）
  final Color menuSurface;

  /// `--dsw-alias-bg-module-platform`：设置页卡片/选中态的平台底色。
  final Color modulePlatform;

  /// `--dsw-alias-border-selected`：选中态描边。
  final Color borderSelected;

  /// `--dsw-specific-sidebar-nav-item-active`：导航选中底色。
  final Color navItemActive;

  /// `--dsw-alias-bg-layer-2`：抬升面板底色（设置面板本身就用它）。
  final Color bgLayer2;

  static const _light = DshPalette(
    dark: false,
    bgBase: DshColors.nb00,
    inputMajor: DshColors.nb00,
    bubble: DshColors.ds50,
    selector: DshColors.nb60,
    interactiveHover: Color(0x0F263148),
    borderL1: Color(0x0A000000),
    borderL2: Color(0x1A000000),
    borderL3: Color(0x1F000000),
    borderL4: Color(0x29000000),
    labelPrimary: DshColors.nb1000,
    labelSecondary: DshColors.nb700,
    labelTertiary: DshColors.nb600,
    labelCaption: DshColors.nb400,
    labelOnColor: DshColors.nb00,
    businessPrimary: DshColors.ds500,
    businessTertiary: DshColors.ds100,
    buttonInfoFill: DshColors.ds500,
    // 亮色 hover **变亮**到 400（`--dsw-alias-button-info-hover`）。
    buttonInfoHover: DshColors.ds400,
    buttonFloatingFill: DshColors.nb00,
    sidebarFill: DshColors.nb50,
    // `rgba(252,253,254,0.7)`。
    menuSurface: Color(0xB3FCFDFE),
    // rgb(245,246,247)
    modulePlatform: DshColors.nb60,
    borderSelected: Color(0xFF263148),
    // neutral-bluish-100
    navItemActive: DshColors.nb100,
    bgLayer2: DshColors.nb00,
  );

  // 暗色值逐条对照 `design-platform.css` 的 `body[data-ds-dark-theme]` 块
  // （L328–L475）。几个容易搞错的点已在字段注释里标明。
  static const _dark = DshPalette(
    dark: true,
    // bg-base 暗色是 rgb(21,21,23)，不是纯黑。
    bgBase: DshColors.nb950,
    // input-major 与 bubble 暗色**同值** rgb(44,44,46)。
    inputMajor: DshColors.nb850,
    bubble: DshColors.nb850,
    selector: DshColors.nb800,
    // `rgba(255,255,255,0.08)`
    interactiveHover: Color(0x14FFFFFF),
    borderL1: Color(0x0FFFFFFF),
    borderL2: Color(0x1FFFFFFF),
    borderL3: Color(0x29FFFFFF),
    borderL4: Color(0x33FFFFFF),
    labelPrimary: DshColors.nb50,
    labelSecondary: DshColors.nb300,
    // 注意：暗色下 tertiary(173,178,184) 比 caption(129,133,140) **浅**——
    // 与亮色相反，不是「caption 永远最浅」。
    labelTertiary: DshColors.nb400,
    labelCaption: DshColors.nb600,
    labelOnColor: DshColors.nb00,
    businessPrimary: DshColors.ds400,
    businessTertiary: DshColors.ds800,
    // 暗色 fill=400，hover 反而变**暗**到 500（亮色是反过来）。
    buttonInfoFill: DshColors.ds400,
    buttonInfoHover: DshColors.ds500,
    buttonFloatingFill: DshColors.nb850,
    sidebarFill: DshColors.nb900,
    // `rgba(48,49,54,0.64)`。
    menuSurface: Color(0xA3303136),
    // rgb(53,54,56)
    modulePlatform: Color(0xFF353638),
    borderSelected: DshColors.nb300,
    // neutral-bluish-750 = rgb(67,69,74)
    navItemActive: Color(0xFF43454A),
    // rgb(44,44,46)
    bgLayer2: DshColors.nb850,
  );

  static DshPalette of(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark ? _dark : _light;

  static DshPalette byBrightness(Brightness b) =>
      b == Brightness.dark ? _dark : _light;
}

/// 设置值 -> Flutter 的 ThemeMode（原版取值 system/light/dark）。
///
/// 放在这里而不是设置页里：设置页与启动引导都要用它，
/// 两处各写一份迟早会不一致。
ThemeMode themeModeOf(String value) {
  switch (value) {
    case 'light':
      return ThemeMode.light;
    case 'dark':
      return ThemeMode.dark;
    default:
      return ThemeMode.system;
  }
}

/// 全站主题：把上面的 token 组装成 ThemeData。
ThemeData buildDshTheme(Brightness brightness) {
  final pal = DshPalette.byBrightness(brightness);
  final scheme = ColorScheme(
    brightness: brightness,
    primary: pal.businessPrimary,
    onPrimary: pal.labelOnColor,
    secondary: pal.labelSecondary,
    onSecondary: pal.labelOnColor,
    surface: pal.bgBase,
    onSurface: pal.labelPrimary,
    error: DshColors.error,
    onError: DshColors.nb00,
  );

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: pal.bgBase,
    // 不设 fontFamily：原版正文走系统 sans 栈，交给平台解析。
    splashFactory: NoSplash.splashFactory,
    highlightColor: Colors.transparent,
    dividerColor: pal.borderL2,
    inputDecorationTheme: const InputDecorationTheme(
      isDense: true,
      border: InputBorder.none,
      focusedBorder: InputBorder.none,
      enabledBorder: InputBorder.none,
      contentPadding: EdgeInsets.zero,
    ),
    textTheme: TextTheme(
      bodyMedium: DshText.body.copyWith(color: pal.labelPrimary),
      bodySmall: DshText.caption.copyWith(color: pal.labelSecondary),
    ),
  );
}
