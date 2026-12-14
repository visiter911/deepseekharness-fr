/// 拖放落点的视觉反馈层（原版 DropOverlay），以及安卓上「附件入口」的等价判定。
///
/// ## 原版事实（先读完再动手，别凭感觉造交互）
///
/// 原版的「文件拖放」由两个包组成，职责分开：
///
/// ### 1. 落点视觉反馈 —— 可复用的那一层
/// packages/client/ui-attachment/src/DropOverlay.tsx（L24-40）
/// + DropOverlay.module.css（L1-52）
/// 全屏邀请遮罩：115×84 插画、标题 --dsw-font-l-20（500 20/28）、
/// 说明 --dsw-font-s-14（14/22 label-tertiary）、margin-top -3%、padding 0 40px、
/// 底色 --dsw-alias-bg-mask-drop、backdrop blur 10px、160ms ease-out fade-in、
/// pointer-events:none（装饰层，不抢拖放目标）。
/// 文案由 ui-conversation/src/client/locales.ts:37-39 提供：
/// attachment.dropTitle / attachment.dropDesc / attachment.dropBlocked。
/// 触发条件在 ComposerAttachments.tsx:56-61：dragActive 时画 DropOverlay，
/// disabled = !canAcceptDrop；disabled 分支只画灰色禁用插画并**丢掉 desc 行**
/// （DropOverlay.tsx:35）。
///
/// ### 2. 拖放协议本身 —— 安卓不适用
/// packages/client/ui-attachment/src/client/drop-events.ts（L32-93）
/// 装 document 级 dragenter/dragover/dragleave/drop 四个监听器，
/// 靠 DataTransfer.types 判定、dragDepth 计数、dropEffect=copy/none；
/// packages/client/ui-file-drag/src/client（index.ts / transfers.ts / feedback.tsx，
/// 全包 248 行）负责把原始 File 在应用内保留、生成 application/x-dsh-file 令牌、
/// 以及桌面桥（DesktopFileDrag）的原生拖出。
///
/// **安卓没有 HTML5 DataTransfer，也没有可拖拽的指针**：上述整套协议
/// （dragenter/over/leave/drop、dragDepth、DataTransfer.types、dropEffect、
/// DownloadURL、DesktopFileDrag）在 Android 上**没有对应能力**。
/// 按铁律：不发明「长按拖动」这类新交互，这里只保留第 1 层（落点视觉反馈），
/// 并在 [FileDropTarget] 里把「什么时候该显示」交给宿主判定（见报告「接线需求」）。
///
/// ### 3. 上传入口在安卓上的等价物 —— 原版已有，不是新交互
/// 原版加文件有两条入口，都不是拖放：
/// - 输入卡的 + 按钮：InputBar.tsx:506-519 是 input.commands 文案的按钮，
///   它打开的是**斜杠/命令菜单**（onToggleCommandMenu），不是文件选择器；
/// - 文件选择器是同一张卡上的一个隐藏 input[type=file][multiple]
///   （InputBar.tsx:520-527），由 keyboard.bindFilePicker（view-binding.ts:109-118）
///   绑定，再由命令面板里的 file 命令（apply.ts:306-315，label input.file，
///   图标 IconPaperclipOutlineRegular）调用 commandUi 触发 pickFiles()。
///
/// 所以安卓等价物 = **系统文件选择器**（Android 的 ACTION_OPEN_DOCUMENT），
/// 入口挂在原版同一个「文件」命令上；**不是**新造一个附件按钮。
/// 本文件只提供两件与呈现相关、可复用的东西：
/// [DropOverlay]（原版整块视觉）与 [FileDropTarget]（反馈层的触发外壳）。
library;

import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';

/// 原版 DropOverlayLabels（DropOverlay.tsx:5-10）。
///
/// 默认值取原版 zh 字典（ui-conversation/src/client/locales.ts:37-39）。
@immutable
class DropOverlayLabels {
  const DropOverlayLabels({
    this.title = '文件或图片拖动到此处即可添加',
    this.descTemplate = '图片限制：最多 {count} 张，每张 {size}',
    this.blockedTitle = '当前无法添加文件或图片',
  });

  /// attachment.dropTitle
  final String title;

  /// attachment.dropDesc（占位 {count} 与 {size}）
  final String descTemplate;

  /// attachment.dropBlocked
  final String blockedTitle;

  /// 标题：原版 dropOverlayLabels(t, accepting, limits)（labels.ts:40-50）
  /// —— 不接受时换 attachment.dropBlocked。
  String titleFor({required bool accepting}) => accepting ? title : blockedTitle;

  /// 说明行：原版只在 !disabled && labels.desc !== undefined 时渲染
  /// （DropOverlay.tsx:35）。不接受、或没有 limits
  /// （InputBar.tsx:479-482 的 imageLimits === undefined）时为 null，**整行不画**。
  String? descText({required bool accepting, (int, String)? limits}) {
    if (!accepting || limits == null) return null;
    return descTemplate
        .replaceAll('{count}', '${limits.$1}')
        .replaceAll('{size}', limits.$2);
  }
}

/// 全屏落点邀请遮罩。原版 DropOverlay（DropOverlay.tsx:24-40）。
///
/// 逐条照抄 DropOverlay.module.css：
/// - mask：fixed inset 0、z-index 1000、flex 居中、
///   **pointer-events:none**（装饰层，不抢事件，L3-14）；
///   background --dsw-alias-bg-mask-drop（亮 rgba(255,255,255,0.7)、
///   暗 rgba(39,39,48,0.7)，design-platform.css:188/340）；
///   backdrop-filter blur(10px)（L12）；animation fade-in 160ms ease-out（L13）。
/// - wrap：纵向、居中、margin-top -3%、padding 0 40px、
///   color label-primary、text-align center（L27-35）。
/// - illustration：115×84（L37-40）。
/// - title：margin-top 16px、font --dsw-font-l-20（500 20px/28px，L42-45）。
/// - desc：margin-top 16px、font --dsw-font-s-14（14px/22px）、
///   color label-tertiary、white-space pre-wrap（L47-52）。
///
/// 安卓侧 pointer-events:none 的等价物：本组件**不注册任何手势**，
/// 外层 [IgnorePointer] 保证它不吃点击，与 CSS 语义一致。
class DropOverlay extends StatelessWidget {
  const DropOverlay({
    super.key,
    required this.disabled,
    this.labels = const DropOverlayLabels(),
    this.limits,
  });

  /// 当前是否拒绝投放（原版 disabled，DropOverlay.tsx:25）。
  final bool disabled;

  final DropOverlayLabels labels;

  /// 图片数量/单张大小上限（原版 dropLimits，slots.ts:102）。
  final (int, String)? limits;

  @override
  Widget build(BuildContext context) {
    final pal = DshPalette.of(context);
    final accepting = !disabled;
    final title = labels.titleFor(accepting: accepting);
    final desc = labels.descText(accepting: accepting, limits: limits);
    return IgnorePointer(
      child: Semantics(
        // 原版 role=status（DropOverlay.tsx:29）。
        liveRegion: true,
        label: title,
        child: ColoredBox(
          // --dsw-alias-bg-mask-drop：亮 rgba(255,255,255,0.7)、
          // 暗 rgba(39,39,48,0.7)（design-platform.css:188 / 340）。
          color: pal.dark ? const Color(0xB3272730) : const Color(0xB3FFFFFF),
          child: BackdropFilter(
            // backdrop-filter: blur(10px)（DropOverlay.module.css:12）。
            filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
            child: Center(
              child: Padding(
                // .wrap { padding: 0 40px; margin-top: -3% }（L27-35）。
                // 负向 -3% 是相对视口高度的微调，用 FractionalTranslation 表达。
                padding: const EdgeInsets.symmetric(horizontal: 40),
                child: FractionalTranslation(
                  translation: const Offset(0, -0.03),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      SizedBox(
                        // .illustration { width:115px; height:84px }（L37-40）。
                        width: 115,
                        height: 84,
                        child: disabled
                            ? const UploadDisabledIllustration()
                            : const UploadIllustration(),
                      ),
                      Padding(
                        // .title { margin-top: 16px }（L42-45）。
                        padding: const EdgeInsets.only(top: 16),
                        child: Text(
                          title,
                          textAlign: TextAlign.center,
                          // font: var(--dsw-font-l-20) = 500 20px/28px
                          // （gradient-shadow-text.css:192-197）。
                          style: TextStyle(
                            fontSize: 20,
                            height: 28 / 20,
                            fontWeight: FontWeight.w500,
                            color: pal.labelPrimary,
                          ),
                        ),
                      ),
                      if (desc != null)
                        Padding(
                          // .desc { margin-top: 16px }（L47-52）。
                          padding: const EdgeInsets.only(top: 16),
                          child: Text(
                            desc,
                            textAlign: TextAlign.center,
                            // font: var(--dsw-font-s-14) = 400 14px/22px，
                            // color label-tertiary，white-space pre-wrap。
                            style: TextStyle(
                              fontSize: 14,
                              height: 22 / 14,
                              color: pal.labelTertiary,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 拖放反馈层的触发外壳：宿主给一个布尔值，这里负责「显示 / 不显示」与淡入淡出。
///
/// 对应原版两段逻辑拼起来的呈现层：
/// - 显隐开关来自 ComposerAttachments.tsx:56-61 的 dragActive 状态
///   （drop-events.ts 在 dragenter 置 true、dragleave 归零 / drop / dragend 置 false）；
/// - 淡入动画 .mask 的 fade-in 160ms ease-out
///   （DropOverlay.module.css:13, 16-19），减少动效时关掉（L21-25）。
///
/// 安卓上 dragActive 的来源不存在（见文件头「不适用」一节），所以这里
/// **不自己造触发器**：只暴露 active 布尔参数，由宿主按平台能力决定传什么。
/// 当宿主明确判定「不可能有拖放」时传 false，这块就永远不画 —— 这正是
/// 原版「没有数据时整块不画」的做法（dragActive 为假时不渲染 DropOverlay）。
class FileDropTarget extends StatelessWidget {
  const FileDropTarget({
    super.key,
    required this.active,
    required this.child,
    this.canAccept = true,
    this.labels = const DropOverlayLabels(),
    this.limits,
  });

  /// 是否正在拖放（原版 dragActive）。
  final bool active;

  /// 底下的内容（原版 DropOverlay 之下的页面）。
  final Widget child;

  /// 是否接受投放（原版 canAcceptDrop）；false 时画禁用插画、
  /// 且不显示限制说明行（DropOverlay.tsx:35）。
  final bool canAccept;

  final DropOverlayLabels labels;

  /// 原版 dropLimits（slots.ts:102）。
  final (int, String)? limits;

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: <Widget>[
        child,
        if (active)
          Positioned.fill(
            child: _DropFadeIn(
              child: DropOverlay(
                disabled: !canAccept,
                labels: labels,
                limits: limits,
              ),
            ),
          ),
      ],
    );
  }
}

/// 160ms ease-out 淡入（原版 .mask 的 fade-in 160ms ease-out，
/// DropOverlay.module.css:13/16-19；prefers-reduced-motion 时不动，L21-25）。
///
/// Flutter 侧读 MediaQuery.disableAnimations 承担 reduced-motion 语义：
/// 关闭动效时直接显示最终态（时长 0）。
class _DropFadeIn extends StatelessWidget {
  const _DropFadeIn({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final duration =
        reduced ? Duration.zero : const Duration(milliseconds: 160);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: 1),
      duration: duration,
      curve: Curves.easeOut,
      builder: (context, value, inner) => Opacity(opacity: value, child: inner),
      child: child,
    );
  }
}


/// 原版插画：UploadIllustration（DropOverlay.tsx:43-62）。
///
/// 原版是 svg width=115 height=84 viewBox="0 0 115 84"，内含
/// 两张倾斜卡片（浅青 #9CE5ED / 蓝 #679EFE / 深蓝 #3964FE）、白色内容线与一个白点。
/// Flutter 侧没有 SVG 渲染依赖，这里把每个元素按原样用 Canvas 重画：
/// 圆角矩形用 RRect、旋转用 canvas.rotate、路径用下面那个 mini path 解析器
/// （与 lib/ui/running_status.dart:235 的写法同源）。
class UploadIllustration extends StatelessWidget {
  const UploadIllustration({super.key});

  @override
  Widget build(BuildContext context) => SizedBox(
        width: 115,
        height: 84,
        child: CustomPaint(painter: const _UploadPainter()),
      );
}

/// 原版插画：UploadDisabledIllustration（DropOverlay.tsx:65-77）。
/// 同尺寸，换灰色卡片与琥珀色禁用徽章。
class UploadDisabledIllustration extends StatelessWidget {
  const UploadDisabledIllustration({super.key});

  @override
  Widget build(BuildContext context) => SizedBox(
        width: 115,
        height: 84,
        child: CustomPaint(painter: const _UploadDisabledPainter()),
      );
}

/// SVG 元素（只保留原版这两个插画实际用到的四种）。
sealed class _SvgEl {
  const _SvgEl();
}

class _SvgRect extends _SvgEl {
  const _SvgRect({
    required this.x,
    required this.y,
    required this.w,
    required this.h,
    required this.rx,
    required this.fill,
    this.rotateDeg = 0,
    this.rotateCx = 0,
    this.rotateCy = 0,
  });

  final double x;
  final double y;
  final double w;
  final double h;

  /// 原版 rect 的 rx（圆角半径）。
  final double rx;

  final Color fill;

  /// 原版 transform="rotate(角度 cx cy)"；0 表示无旋转。
  final double rotateDeg;
  final double rotateCx;
  final double rotateCy;
}

class _SvgPath extends _SvgEl {
  const _SvgPath({required this.d, this.fill, this.stroke, this.strokeWidth = 1});

  final String d;
  final Color? fill;
  final Color? stroke;
  final double strokeWidth;
}

class _SvgCircle extends _SvgEl {
  const _SvgCircle({
    required this.cx,
    required this.cy,
    required this.r,
    required this.fill,
  });

  final double cx;
  final double cy;
  final double r;
  final Color fill;
}

/// 原版 viewBox 尺寸（两个插画相同）。
const double _vbWidth = 115;
const double _vbHeight = 84;

const List<_SvgEl> _uploadElements = <_SvgEl>[
  _SvgRect(
    x: 0,
    y: 17.0742,
    w: 44.1832,
    h: 43.6431,
    rx: 12,
    fill: Color(0xFF9CE5ED),
    rotateDeg: -22.7338,
    rotateCx: 0,
    rotateCy: 17.0742,
  ),
  _SvgRect(
    x: 73.4043,
    y: 8.54297,
    w: 43.7267,
    h: 50.5284,
    rx: 8,
    fill: Color(0xFF679EFE),
    rotateDeg: 17.403,
    rotateCx: 73.4043,
    rotateCy: 8.54297,
  ),
  _SvgPath(
    d: 'M30.4917 28.1369L40.8865 33.4564L37.2232 34.9524L29.5302 31.0159'
        'L26.7919 39.2122L23.1285 40.7082L26.8287 29.6338L16.8967 24.5516'
        'L20.5601 23.0556L27.7902 26.7549L30.3639 19.052L34.0273 17.556'
        'L30.4917 28.1369Z',
    fill: Color(0xFFFFFFFF),
  ),
  _SvgPath(
    d: 'M77.5088 26.3047L101.057 33.7966',
    stroke: Color(0xFFFFFFFF),
    strokeWidth: 3,
  ),
  _SvgPath(
    d: 'M72.2646 42.7871L86.3938 47.2823',
    stroke: Color(0xFFFFFFFF),
    strokeWidth: 3,
  ),
  _SvgPath(
    d: 'M74.8867 34.5469L98.4353 42.0388',
    stroke: Color(0xFFFFFFFF),
    strokeWidth: 3,
  ),
  _SvgRect(
    x: 31.583,
    y: 38.6641,
    w: 44.9157,
    h: 44.3666,
    rx: 12,
    fill: Color(0xFF3964FE),
    rotateDeg: -0.134233,
    rotateCx: 31.583,
    rotateCy: 38.6641,
  ),
  _SvgPath(
    d: 'M38.9521 73.0337C39.6129 71.7086 41.7113 66.0937 43.5113 61.1663'
        'C44.1607 59.3885 46.7484 59.3923 47.4591 61.1465'
        'C48.9728 64.8828 50.7969 68.6922 51.9988 69.1925'
        'C54.2946 70.1482 57.9854 59.3573 68.0064 70.1801',
    stroke: Color(0xFFFFFFFF),
    strokeWidth: 3,
  ),
  _SvgCircle(cx: 60.6157, cy: 52.247, r: 4.38794, fill: Color(0xFFFFFFFF)),
];

const List<_SvgEl> _uploadDisabledElements = <_SvgEl>[
  _SvgPath(
    d: 'M29.6829 4.63701L11.0677 12.4368C4.95519 14.998 2.07624 22.0294 '
        '4.6374 28.1419L12.2285 46.259C14.7896 52.3715 21.8211 55.2505 '
        '27.9336 52.6893L46.5488 44.8895C52.6613 42.3283 55.5403 35.2969 '
        '52.9791 29.1844L45.388 11.0673C42.8269 4.9548 35.7954 2.07585 '
        '29.6829 4.63701Z',
    fill: Color(0xFF979DA6),
  ),
  _SvgPath(
    d: 'M30.4915 28.1375L40.8863 33.4569L37.223 34.9529L29.53 31.0165'
        'L26.7917 39.2128L23.1283 40.7088L26.8285 29.6344L16.8965 24.5522'
        'L20.5599 23.0562L27.79 26.7555L30.3637 19.0526L34.0271 17.5566'
        'L30.4915 28.1375Z',
    fill: Color(0xFFFFFFFF),
  ),
  _SvgPath(
    d: 'M107.496 19.2285L81.0381 10.9357C76.8221 9.61423 72.333 11.9607 '
        '71.0116 16.1768L60.6844 49.1246C59.363 53.3406 61.7095 57.8297 '
        '65.9255 59.1511L92.383 67.4439C96.599 68.7654 101.088 66.4189 '
        '102.41 62.2029L112.737 29.255C114.058 25.039 111.712 20.55 '
        '107.496 19.2285Z',
    fill: Color(0xFF979DA6),
  ),
  _SvgPath(
    d: 'M77.5088 26.3047L101.057 33.7967',
    stroke: Color(0xFFFFFFFF),
    strokeWidth: 3,
  ),
  _SvgPath(
    d: 'M72.2646 42.7871L86.3938 47.2823',
    stroke: Color(0xFFFFFFFF),
    strokeWidth: 3,
  ),
  _SvgPath(
    d: 'M74.8867 34.5469L98.4353 42.0388',
    stroke: Color(0xFFFFFFFF),
    strokeWidth: 3,
  ),
  _SvgPath(
    d: 'M66.5798 30.1418L41.481 30.2006C33.5281 30.2193 27.0962 36.6815 '
        '27.1148 44.6343L27.172 69.0742C27.1907 77.0271 33.6529 83.459 '
        '41.6057 83.4404L66.7045 83.3816C74.6574 83.363 81.0894 76.9008 '
        '81.0707 68.9479L81.0135 44.5081C80.9949 36.5552 74.5327 30.1232 '
        '66.5798 30.1418Z',
    fill: Color(0xFFF59E0B),
  ),
  _SvgPath(
    d: 'M54 70.7969C61.732 70.7969 68 64.5289 68 56.7969C68 49.0649 '
        '61.732 42.7969 54 42.7969C46.268 42.7969 40 49.0649 40 56.7969'
        'C40 64.5289 46.268 70.7969 54 70.7969Z',
    stroke: Color(0xFFFFFFFF),
    strokeWidth: 3.5,
  ),
  _SvgPath(
    d: 'M44 46.7969L64 66.7969',
    stroke: Color(0xFFFFFFFF),
    strokeWidth: 3.5,
  ),
];

/// 把一组 SVG 元素按 viewBox 等比铺满盒子画出来。
void _paintSvgElements(Canvas canvas, Size size, List<_SvgEl> elements) {
  if (size.isEmpty) return;
  canvas.save();
  canvas.scale(size.width / _vbWidth, size.height / _vbHeight);
  for (final el in elements) {
    switch (el) {
      case _SvgRect():
        canvas.save();
        if (el.rotateDeg != 0) {
          canvas.translate(el.rotateCx, el.rotateCy);
          canvas.rotate(el.rotateDeg * math.pi / 180);
          canvas.translate(-el.rotateCx, -el.rotateCy);
        }
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(el.x, el.y, el.w, el.h),
            Radius.circular(el.rx),
          ),
          Paint()
            ..style = PaintingStyle.fill
            ..color = el.fill,
        );
        canvas.restore();
      case _SvgPath():
        final path = parseSvgPath(el.d);
        final fill = el.fill;
        if (fill != null) {
          canvas.drawPath(
            path,
            Paint()
              ..style = PaintingStyle.fill
              ..color = fill,
          );
        }
        final stroke = el.stroke;
        if (stroke != null) {
          canvas.drawPath(
            path,
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = el.strokeWidth
              ..strokeCap = StrokeCap.round
              ..strokeJoin = StrokeJoin.round
              ..color = stroke,
          );
        }
      case _SvgCircle():
        canvas.drawCircle(
          Offset(el.cx, el.cy),
          el.r,
          Paint()
            ..style = PaintingStyle.fill
            ..color = el.fill,
        );
    }
  }
  canvas.restore();
}

class _UploadPainter extends CustomPainter {
  const _UploadPainter();

  @override
  void paint(Canvas canvas, Size size) =>
      _paintSvgElements(canvas, size, _uploadElements);

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _UploadDisabledPainter extends CustomPainter {
  const _UploadDisabledPainter();

  @override
  void paint(Canvas canvas, Size size) =>
      _paintSvgElements(canvas, size, _uploadDisabledElements);

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// 极简 SVG path 解析：支持 M / L / C / Z 与绝对坐标
/// （这两个插画只用到这四种命令）。
///
/// 与 lib/ui/running_status.dart:235 同一套写法，不引第三方库。
/// 解析失败时返回空 path（画出来就是缺一块），不会崩。
Path parseSvgPath(String d) {
  final path = Path();
  for (final match in RegExp(r'([MLCZ])([^MLCZ]*)').allMatches(d)) {
    final cmd = match.group(1)!;
    final nums = <double>[];
    for (final n in RegExp(r'-?\d+\.?\d*').allMatches(match.group(2)!)) {
      nums.add(double.parse(n.group(0)!));
    }
    switch (cmd) {
      case 'M':
        if (nums.length < 2) return path;
        path.moveTo(nums[0], nums[1]);
      case 'L':
        if (nums.length < 2) return path;
        path.lineTo(nums[0], nums[1]);
      case 'C':
        if (nums.length < 6) return path;
        path.cubicTo(nums[0], nums[1], nums[2], nums[3], nums[4], nums[5]);
      case 'Z':
        path.close();
    }
  }
  return path;
}


/// 安卓的可拖放入口判定：**结论是「不适用」**。
///
/// 原版拖放的三根支柱在 Android 上都不存在：
/// 1. dragenter/dragover/dragleave/drop 与 DataTransfer.types
///    （drop-events.ts:39-81）—— Android 无 HTML5 拖放事件模型；
/// 2. application/x-dsh-file 应用内令牌与 DownloadURL
///    （transfers.ts:120-155）—— Android 无浏览器 DataTransfer；
/// 3. 桌面原生拖出（DesktopFileDrag，index.ts:32-33 只在 protocolVersion 1
///    的桌面桥下启用）—— Android 没有桌面窗口管理器。
///
/// 所以这个助手永远返回 false：调用方据此传 FileDropTarget.active=false，
/// 反馈层整块不画（等价原版 dragActive 为假时不渲染 DropOverlay）。
/// **不做任何替代交互**：原版没有「长按拖动添加附件」，就不加。
///
/// 附件入口应走原版已有的那条路（见文件头第 3 节）：系统文件选择器 +
/// 命令面板里的 file 命令，而不是拖放。
abstract final class FileDragAvailability {
  /// Android 上恒为 false（依据见类注释三条）。
  static bool get supported => false;
}
