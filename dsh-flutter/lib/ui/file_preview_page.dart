import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../dsh/client.dart';
import '../dsh/models.dart';
import '../dsh/theme.dart';
import '../dsh/w4_document_preview.dart';
import 'markdown_preview.dart';
import 'pdf_preview.dart';
import 'w4_widgets.dart';

/// Markdown 查看器在本页的注册 id。
///
/// 原版每个查看器都用 `@deepseek-ai/<包>/<实现>` 作稳定 id
/// （`text/index.ts:8` 的 `PLAIN_BODY_ID` 就是这个形状）。本仓没有 Markdown 查看器的
/// 包级注册（`markdown_preview.dart` 是既有实现），这里按同一命名法给出一个
/// **本页内部**的 id，仅供「打开方式」菜单与候选排序使用，不进任何持久层。
const String kW4MarkdownViewerId = '@deepseek-ai/dsh-client-ui-settings-models/markdown';

/// 文件预览页：点右侧栏的文件后打开。
///
/// 原版 `ui-sidebar-documentpreview` 的行为：
///   * 文本按扩展名分流——`.md` 走 Markdown 渲染，其余按等宽文本；
///   * 二进制文件提示「无法预览」而不是乱码；
///   * 超大文件截断并提示。
///
/// 本实现直接调内核的 `fs/readFile`，不经过模型。
class FilePreviewPage extends StatefulWidget {
  const FilePreviewPage({
    super.key,
    required this.pal,
    required this.client,
    required this.path,
    required this.name,
    this.line,
  });

  final DshPalette pal;
  final DshClient client;
  final String path;
  final String name;

  /// 要落到哪一行：**1 起算**，缺席 = 文件开头。
  ///
  /// 逐字对应原版契约：`OpenFileOptions.line`（`ui-chat/src/client/contract/slots.ts:54-57`，
  /// 「1-based line to reveal; absent = the file's beginning.」），由
  /// `openFile(path, {line})` 一路带进侧栏 tab 的导航参数
  /// （`ui-chat/src/client/apply.ts:274-281` 的 `openResource(url, {params: {line}})`）。
  /// 只有纯文本正文消费它：原版 `sourceLines` 只在纯文本/代码渲染器上声明，
  /// Markdown 不声明——不声明就「直接应答导航、不动正文」
  /// （`ui-sidebar-documentpreview/README.md:128`、`TextPreview.tsx:160-183`）。
  final int? line;

  @override
  State<FilePreviewPage> createState() => _FilePreviewPageState();
}

class _FilePreviewPageState extends State<FilePreviewPage> {
  FileContent? _file;
  bool _loading = true;
  String? _error;

  /// 用户在「打开方式」里手选过的实现 id（原版 `state.rendererId`，
  /// `TextPreview.tsx:88` 的 `candidates.find(c => c.id === state.rendererId)`）；
  /// null = 还没手选过，取候选里的第一个。
  String? _rendererId;

  /// 当前视图是否持有旧内容（原版 `TextPreview.tsx:188-191` 的 changed）。
  ///
  /// 判据要三样：已加载内容的版本 `state.version`、本次读取开始时看到的元数据版本
  /// `observedVersion`、以及渲染器依赖是否脏（[w4TextChanged]）。本仓 `fs/readFile`
  /// 一次就把当前内容读回来，**没有版本号可读**，也就没有「手里是旧的」这种状态，
  /// 所以这里恒为 false：不编一个永远亮着的「文件已更新」条。
  /// 一旦内核下发文件版本，把这两样接上即可，界面不用改（见报告「后续接线需求」）。
  bool get _changed => false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final f = await widget.client.readFile(widget.path);
    if (!mounted) return;
    setState(() {
      _loading = false;
      _file = f;
      if (f == null) _error = '读取失败';
    });
  }

  bool get _isMarkdown {
    final lower = widget.name.toLowerCase();
    return lower.endsWith('.md') || lower.endsWith('.markdown');
  }

  // ---------------------------------------------------------- 查看器候选

  /// 本页注册的查看器实现（原版 `documentPreviews` 快照的等价物，
  /// `TextPreview.tsx:81-88`）。本仓只有两个实现：
  ///   * Markdown（`.md` / `.markdown`，非 builtin，按 `priority: 'extension'` 计）；
  ///   * 纯文本兜底（原版 `text/index.ts:16` 的 `extensions: []` + `priority: 'builtin'`）。
  /// 图片 / PDF 不走查看器选择：它们各自的渲染器是专用的，原版也各自有实现。
  static final List<W4ViewerDef> _viewers = <W4ViewerDef>[
    const W4ViewerDef(id: kW4MarkdownViewerId, extensions: <String>[
      'md',
      'markdown',
    ], title: 'Markdown'),
    kW4PlainTextViewer,
    // 纯文本兜底的 extensions 是空的，`w4MatchingPreviews` 会把长度 0 的行滤掉；
    // 但 `w4PreviewChoice` 会按 id 再补回来（原版同一分支，`:85-86`）。
  ];

  /// 当前文件的候选与选中项（逐行对应 `TextPreview.tsx:81-88` 的算法，
  /// 实现见 `w4_document_preview.dart:210-248`）。
  W4PreviewChoice get _choice => w4PreviewChoice(
        _viewers,
        widget.path,
        rendererId: _rendererId,
      );

  /// 在「打开方式」里换一个查看器（原版 `actions.selected(tab.id, id)`，
  /// `TextPreview.tsx:311`），换完按同一实现重读一次内容。
  void _selectViewer(String id) {
    if (_rendererId == id) return;
    setState(() => _rendererId = id);
    unawaited(_load());
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    return Scaffold(
      backgroundColor: pal.bgBase,
      appBar: PreferredSize(
        preferredSize: const Size.fromHeight(48),
        child: Container(
          height: 48,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(color: pal.borderL3, width: 0.5),
            ),
          ),
          child: Row(
            children: [
              GestureDetector(
                onTap: () => Navigator.of(context).pop(),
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
                  widget.name,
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
              // 工具条右端两颗：打开方式（候选多于一个时）+ 重新读取文件
              // （原版 `TextPreview.tsx:298-317` 的 viewerTool 与 :352-363 的 reload）。
              // 「打开方式」只在候选多于一个时出现（`:300` 的 `candidates.length > 1`），
              // 这条判据在 `W4PreviewTools` 里由 `choice.offerOpenWith` 表达。
              W4PreviewTools(
                pal: pal,
                choice: _choice,
                onSelectViewer: _selectViewer,
                onReload: () => unawaited(_load()),
              ),
            ],
          ),
        ),
      ),
      body: SafeArea(child: _body(pal)),
    );
  }

  Widget _body(DshPalette pal) {
    if (_loading) {
      return Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 1.6, color: pal.labelTertiary),
        ),
      );
    }
    final f = _file;
    if (f == null) {
      return Center(
        child: Text(
          _error ?? '无法预览',
          style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
        ),
      );
    }
    // 图片走 Image.file，不走文本预览。
    final lower = widget.name.toLowerCase();
    final isImage = lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.webp');
    if (isImage) {
      return Center(
        child: InteractiveViewer(
          maxScale: 4,
          child: Image.file(
            File(widget.path),
            errorBuilder: (_, _, _) => Text(
              '无法读取图片',
              style: TextStyle(fontSize: 13, color: pal.labelTertiary),
            ),
          ),
        ),
      );
    }
    // PDF 走专用渲染器（二进制，读文本没有意义）。
    if (lower.endsWith('.pdf')) {
      return PdfPreviewPane(pal: pal, path: widget.path);
    }
    if (f.binary) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.insert_drive_file_outlined, size: 32, color: pal.labelCaption),
            const SizedBox(height: 8),
            Text(
              '二进制文件（${f.size} 字节），无法预览',
              style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
            ),
          ],
        ),
      );
    }
    final content = f.content;
    // 按「打开方式」选中的查看器分流（原版 `TextPreview.tsx:88` 的 selected →
    // `:202-217` 的 content 分派：`mode === 'renderer'` 走渲染器，其余走纯文本页）。
    // 候选与选中项的计算在 [w4PreviewChoice]（`w4_document_preview.dart:210-248`，
    // 逐行对应 `TextPreview.tsx:81-88`）。
    final W4PreviewChoice choice = _choice;
    final String? unsupported = w4UnsupportedLine(choice);
    if (unsupported != null) {
      // 已知二进制容器且无人认领：只给「该格式文件暂时无法预览」
      // （`TextPreview.tsx:230-243`）。
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.insert_drive_file_outlined, size: 32, color: pal.labelCaption),
            const SizedBox(height: 8),
            Text(
              unsupported,
              style: TextStyle(
                fontSize: 13,
                height: 20 / 13,
                color: pal.labelTertiary,
              ),
            ),
          ],
        ),
      );
    }
    // 纯文本正文：分成 [_PlainTextBody] 只是为了把它自己的滚动控制器 +
    // 导航落点高亮带收在一处，渲染仍是「一个 SingleChildScrollView 套一个
    // SelectableText」——原版纯文本 body 也是单个滚动区
    // （`TextPreview.module.css:71-90` 的 .body + :115-120 的 .textDocument），
    // 不能拆成分行容器，否则「跨行选整段」就没了。
    //
    // 选中项是纯文本兜底、或根本没有候选（不在不可预览名单里）时都给纯文本；
    // 只有选中 Markdown 实现时才渲染 Markdown。
    final bool markdownSelected =
        choice.selected?.id == kW4MarkdownViewerId && _isMarkdown;
    final Widget body = markdownSelected
        ? MarkdownPreview(pal: pal, data: content)
        : _PlainTextBody(pal: pal, text: content, line: widget.line);
    // 「文件已更新，当前显示为旧内容」条（`TextPreview.tsx:285-297`）。
    // 本页一次 `fs/readFile` 拿到的就是当前内容，没有「版本号」可比，
    // 只有当前视图持有旧内容时才该出现这条；`_changed` 恒为假，
    // 所以这里只在它为真时套 [W4ChangedBanner]（机制保留，接线见报告）。
    final Widget framed = _changed
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              W4ChangedBanner(pal: pal, onReload: () => unawaited(_load())),
              Expanded(child: body),
            ],
          )
        : body;
    if (!f.truncated) return framed;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: framed),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          color: pal.interactiveHover,
          child: Text(
            '文件较大（${f.size} 字节），已截断显示',
            style: TextStyle(fontSize: 12, height: 18 / 12, color: pal.labelTertiary),
          ),
        ),
      ],
    );
  }
}

/// 纯文本正文 + 导航落点。
///
/// 对应原版这一整套：
///   * 正文：`TextBody.tsx:8-34` 把一页的行画成 `data-textpreview-line` 的 div 列表，
///     包在 `TextPreview.module.css:71-90` 的 `.body`（`overflow:auto`、
///     `white-space:pre`、13/1.6 等宽、`padding:0`）里，行本身只有 `padding: 0 10px`
///     （`:130-132`）。本工程把它合成一个 [SelectableText]、内边距 12 落在滚动
///     视图上（与原版 `.textDocument` 的 8px inset 同一处，`padding` 归属不同、
///     总量同量级），这是既有实现，本次不动——拆成分行容器会丢掉跨行选整段。
///   * 定位：`lines.ts:46-54` 的 `scrollToLine` —— 找到目标行元素后
///     `body.scrollTop = Math.max(0, row.offsetTop)`，即**把目标行的顶边滚到
///     滚动区顶边**，不是「滚进可视区就好」。这里用同样的口径：目标行的
///     offsetTop 减去内容的顶边内边距，直接 `jumpTo`。
///   * 高亮带：`lines.ts:65-86` 的 `markLine` —— 一条**绝对定位**在滚动区里、
///     盖住该行（`top`/`height` 取行的 offsetTop/offsetHeight、`width` 取
///     `body.scrollWidth`）的带子，底色 `--dsw-alias-interactive-bg-hover-accent`
///     （亮 `rgba(38,49,72,0.14)` / 暗 `rgba(255,255,255,0.24)`，
///     `design-platform.css:239` / `:391`），动画 `line-mark-fade 2s ease-in`：
///     0%–30% 不透明度 1，100% 淡到 0 并自毁（`TextPreview.module.css:138-155`）。
///     它是**滚动区的子元素**而不是行的子元素，所以重排/重绘行时不会掉。
///   * 没有 `sourceLines` 的渲染器（Markdown）不消费行号：
///     `TextPreview.tsx:163-166` 直接应答、不动正文。本页的 Markdown 分支同样
///     不接 `line`。
class _PlainTextBody extends StatefulWidget {
  const _PlainTextBody({required this.pal, required this.text, this.line});

  final DshPalette pal;
  final String text;

  /// 1 起算的目标行；null = 落在文件开头。
  final int? line;

  @override
  State<_PlainTextBody> createState() => _PlainTextBodyState();
}

class _PlainTextBodyState extends State<_PlainTextBody>
    with SingleTickerProviderStateMixin {
  /// 正文内边距（沿用既有实现的 12）。
  static const double _inset = 12;

  /// 正文样式档：12px 字号、18px 行高（既有 `18 / 12` 的等宽档）。
  static const double _fontSize = 12;
  static const double _lineHeight = 18;

  final ScrollController _scroll = ScrollController();

  /// 高亮带的淡出：原版 `line-mark-fade 2s ease-in forwards`，1 前 30% 不透明、
  /// 之后线性淡到 0（`TextPreview.module.css:146-155`）。
  late final AnimationController _fade = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 2),
  );

  /// 落点行在**正文坐标系**里的顶边与高度；null = 不在画
  /// （没给行号 / 行号超出正文 / 还没量出来）。
  double? _markTop;
  double? _markHeight;

  /// 量 [_markTop] 时用的正文宽度；宽度一变（换行 / 旋转 / 分屏）就把带子丢掉，
  /// 因为行会被上面的内容重新折行顶偏 —— 原版为此挂了 ResizeObserver
  /// （`lines.ts:73-78`：「a resize can reflow the lines above it」）。
  double? _markWidth;

  /// 是否还有一次待执行的导航。原版导航是**一次性**的：
  /// `actions.navigated(tab.id, navigation.revision)` 之后同一个 revision
  /// 不再重放（`TextPreview.tsx:160-183`），重挂载只恢复滚动位置、不再画带。
  bool _pendingReveal = true;

  /// 正文每一行首个字符的下标（1 起算的行号 → 下标 `_lineStarts[line - 1]`）。
  /// 原版 `linesOf(page)` 就是把一页按 `\n` 拆成行（`lines.ts:12-14`）。
  late final List<int> _lineStarts = _lineStartOffsets(widget.text);

  /// 每一行在正文里的起始下标；行号 1 起算。
  /// 末尾换行不额外算一行（原版 `linesOf` 同样是 `text.split("\n")`）。
  static List<int> _lineStartOffsets(String text) {
    final List<int> starts = <int>[0];
    for (int i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) == 0x0A && i + 1 < text.length) starts.add(i + 1);
    }
    return starts;
  }

  @override
  void initState() {
    super.initState();
    // 原版一次导航里「滚动 + 画带」同时发生；这里要等首帧布局完成才有确切的
    // 可用宽度（软换行会改变行的 y），改在 build 量到几何后的下一帧执行。
  }

  /// 把目标行滚到滚动区顶边并画上淡出的高亮带。
  ///
  /// 原版 `scrollToLine`（`lines.ts:46-54`）：找到该行元素后
  /// `body.scrollTop = Math.max(0, row.offsetTop)` —— **把行顶滚到滚动区顶边**，
  /// 不是「滚进可视区就好」；找不到元素（渲染器还没画出该行）就不动正文
  /// （`TextPreview.tsx:173-176`）。
  ///
  /// 本工程一次 `fs/readFile` 就把整份文件读回来（内核默认 256 KB 上限，超限
  /// truncated、见 `dsh-core-cpp/src/core/shell_ops.cc:305-339`），没有分页，
  /// 所以「没画出该行」的等价情形只有：行号非法、行号超出正文行数 —— 两者都按
  /// 原版「不动正文」处理（不滚、不画带）。
  void _reveal() {
    if (!mounted || !_pendingReveal) return;
    final int? line = widget.line;
    if (line == null || line < 1 || line > _lineStarts.length) {
      _pendingReveal = false;
      return;
    }
    final double? top = _markTop;
    if (top == null || !_scroll.hasClients) return; // 还没量到，等下一帧
    _pendingReveal = false;
    final double max = _scroll.position.maxScrollExtent;
    // 原版 `Math.max(0, offsetTop)`：负值夹到 0，并且不越过可滚范围。
    _scroll.jumpTo(top < 0 ? 0 : (top > max ? max : top));
    // `forwards` 语义：播完停在 0 并自毁（原版 animationend 里 mark.remove()）。
    _fade.forward(from: 0).whenComplete(() {
      if (mounted) setState(() => _markTop = null);
    });
  }

  /// 量出目标行在**正文坐标系**里的顶边与行高。
  ///
  /// 用 [TextPainter] 按真实可用宽度、同一份样式把文本排一遍，再取该行首字符的
  /// 插入符位置：软换行（原版 `.wrap` 的 `pre-wrap`）和用户字号缩放
  /// （`--dsh-code-font-size` 轴在手机端即系统字体缩放）因此都不会让带子跑偏。
  /// 行高取段落的 `preferredLineHeight`：同一段内每行等高（原版 `line-height:1.6`
  /// 也是同一口径，`TextPreview.module.css:88`）。
  ({double top, double height})? _measureLine(
    BuildContext context,
    double width,
    TextStyle style,
  ) {
    final int? line = widget.line;
    if (line == null || line < 1 || line > _lineStarts.length) return null;
    final TextPainter painter = TextPainter(
      text: TextSpan(text: widget.text, style: style),
      textDirection: TextDirection.ltr,
      // SelectableText 与 TextPainter 必须用同一个缩放器，否则量出来的 y 与
      // 画出来的行对不上。
      textScaler: MediaQuery.textScalerOf(context),
    )..layout(maxWidth: width);
    final Offset caret = painter.getOffsetForCaret(
      TextPosition(offset: _lineStarts[line - 1]),
      Rect.zero,
    );
    final double height = painter.preferredLineHeight;
    painter.dispose();
    return (top: caret.dy, height: height);
  }

  @override
  void dispose() {
    _fade.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    final TextStyle style = TextStyle(
      fontFamily: DshFonts.code,
      fontSize: _fontSize,
      height: _lineHeight / _fontSize,
      color: pal.labelPrimary,
    );
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // 正文可用宽度 = 滚动区宽减去左右内边距（SelectableText 就排这么宽）。
        final double width = constraints.maxWidth - _inset * 2;
        if (width > 0 && _markWidth == null) {
          final ({double top, double height})? rect =
              _measureLine(context, width, style);
          if (rect == null) {
            // 行号不在正文里：与原版一样「不动正文」，也不画带。
            _pendingReveal = false;
          } else {
            _markTop = rect.top;
            _markHeight = rect.height;
            _markWidth = width;
           if (_pendingReveal) {
              WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
            }
          }
        }
        // 宽度变了（换行 / 旋转 / 分屏）：上面的行会重新折行，带子作废
        // （原版同样在 resize 时移除它，`lines.ts:73-78`）。
        final bool bandValid = _markTop != null && _markWidth == width;
        // 带子是**滚动内容**里的一层，不是滚动区上的浮层：原版的 mark 是滚动区
        // （`.body`，`position: relative`）的绝对定位子元素，坐标取该行的
        // `offsetTop`（内容坐标），所以它跟着正文一起滚（`lines.ts:70-72`）；
        // 宽度取 `body.scrollWidth` 的整条（同文件 :72），即整行到底。
        return SingleChildScrollView(
          controller: _scroll,
          child: Padding(
            padding: const EdgeInsets.all(_inset),
            child: Stack(
              children: [
                // `.line` 的 `padding: 0 10px`（TextPreview.module.css:130-132）
                // 落在每一行上；这里行宽 = 整条，与带子同宽，左对齐。
                SizedBox(
                  width: double.infinity,
                  child: SelectableText(widget.text, style: style),
                ),
                if (bandValid && _markHeight != null)
                  Positioned(
                    left: 0,
                    right: 0,
                    top: _markTop,
                    height: _markHeight,
                    child: IgnorePointer(
                      // 原版 `pointer-events: none`（`TextPreview.module.css:142`）。
                      child: FadeTransition(
                        opacity: _fade.drive(_markCurve),
                        child: Container(
                          // `--dsw-alias-interactive-bg-hover-accent`：亮
                          // `rgba(38,49,72,0.14)`（design-platform.css:239）、暗
                          // `rgba(255,255,255,0.24)`（同文件 :391）。它**不是**
                          // interactiveHover 那档（0.06 / 0.08，淡得多）。
                          color: pal.dark
                              ? const Color(0x3DFFFFFF)
                              : const Color(0x24263148),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// `line-mark-fade` 的曲线：0%–30% 恒为 1，30%→100% 线性降到 0。
  ///
  /// `CurveTween` 不是 const 构造，所以这里只能 final（每个 State 实例一份，
  /// 量级可忽略）。
  static final Animatable<double> _markCurve =
      CurveTween(curve: const _LineMarkFade());
}

/// 原版 `line-mark-fade` 的关键帧曲线（`TextPreview.module.css:146-155`）。
///
/// 前 30% 保持 1，后 70% 线性降到 0 —— 不是常见的 ease-in，前段是**平台期**：
/// 带子先「亮住」0.6 秒（2s × 30%）再在 1.4 秒里淡掉
/// （`ui-sidebar-documentpreview/README.md:128`：「停留 0.6 秒后在 1.4 秒内渐隐」）。
class _LineMarkFade extends Curve {
  const _LineMarkFade();

  /// 平台期结束的位置（0%,30% 两个关键帧里的 30%）。
  static const double _hold = 0.3;

  @override
  double transformInternal(double t) {
    if (t <= _hold) return 1;
    return 1 - (t - _hold) / (1 - _hold);
  }
}
