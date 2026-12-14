import 'package:material_ui/material_ui.dart';
import 'package:pdfx/pdfx.dart';

import '../dsh/theme.dart';

/// PDF 预览：右侧栏或文件预览页打开 `.pdf` 时用它。
///
/// 原版 `ui-sidebar-documentpreview` 用宿主侧渲染管线；
/// Flutter 侧用 `pdfx` 逐页渲染成图片，`PageView` 横向翻页。
///
/// 取舍：只渲染当前页 + 左右各一页（懒加载），避免一次把整本
/// 渲染进内存——手机上几十页的 PDF 全渲染会直接 OOM。
class PdfPreviewPane extends StatefulWidget {
  const PdfPreviewPane({super.key, required this.pal, required this.path});

  final DshPalette pal;
  final String path;

  @override
  State<PdfPreviewPane> createState() => _PdfPreviewPaneState();
}

class _PdfPreviewPaneState extends State<PdfPreviewPane> {
  PdfDocument? _doc;
  int _pageCount = 0;
  int _current = 0;
  bool _loading = true;
  String? _error;
  final Map<int, Image> _cache = {};

  @override
  void initState() {
    super.initState();
    _open();
  }

  Future<void> _open() async {
    try {
      final doc = await PdfDocument.openFile(widget.path);
      if (!mounted) return;
      setState(() {
        _doc = doc;
        _pageCount = doc.pagesCount;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '无法打开 PDF';
      });
    }
  }

  @override
  void dispose() {
    _doc?.close();
    super.dispose();
  }

  /// 渲染一页；已渲染过的直接取缓存。
  Future<Image?> _render(int index) async {
    final cached = _cache[index];
    if (cached != null) return cached;
    final doc = _doc;
    if (doc == null) return null;
    try {
      final page = await doc.getPage(index + 1);
      // 2 倍缩放：手机上 1x 太糊，3x 又太占内存。
      final image = await page.render(
        width: page.width * 2,
        height: page.height * 2,
        format: PdfPageImageFormat.png,
      );
      await page.close();
      if (image == null) return null;
      final decoded = Image.memory(image.bytes);
      _cache[index] = decoded;
      return decoded;
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final pal = widget.pal;
    if (_loading) {
      return Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 1.6, color: pal.labelTertiary),
        ),
      );
    }
    if (_error != null) {
      return Center(
        child: Text(
          _error!,
          style: TextStyle(fontSize: 13, height: 20 / 13, color: pal.labelTertiary),
        ),
      );
    }
    return Column(
      children: [
        Expanded(
          child: PageView.builder(
            itemCount: _pageCount,
            onPageChanged: (i) => setState(() => _current = i),
            itemBuilder: (context, i) {
              return FutureBuilder<Image?>(
                future: _render(i),
                builder: (context, snap) {
                  if (!snap.hasData) {
                    return Center(
                      child: SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.4,
                          color: pal.labelTertiary,
                        ),
                      ),
                    );
                  }
                  return InteractiveViewer(
                    maxScale: 4,
                    child: Center(child: snap.data),
                  );
                },
              );
            },
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(vertical: 6),
          color: pal.interactiveHover,
          alignment: Alignment.center,
          child: Text(
            '${_current + 1} / $_pageCount',
            style: TextStyle(
              fontSize: 12,
              height: 18 / 12,
              color: pal.labelSecondary,
            ),
          ),
        ),
      ],
    );
  }
}
