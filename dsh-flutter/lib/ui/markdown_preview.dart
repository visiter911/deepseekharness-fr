import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import 'markdown_math.dart';

/// Markdown 预览：右侧栏打开 `.md` 文件时用它。
///
/// 与聊天里的 `_markdownStyle` 是两套：聊天按原版 `MarkdownText` 的
/// 14/24 正文，预览更密（12/18），因为预览是「看文件」不是「读对话」。
class MarkdownPreview extends StatelessWidget {
  const MarkdownPreview({super.key, required this.pal, required this.data});

  final DshPalette pal;
  final String data;

  @override
  Widget build(BuildContext context) {
    final body = TextStyle(
      fontSize: 13,
      height: 20 / 13,
      color: pal.labelPrimary,
    );
    return SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: MarkdownBody(
        data: data,
        selectable: true,
        // rc2 数学公式（原版 math.ts + katex.tsx）。
        inlineSyntaxes: const MarkdownMathSyntax().inlineSyntaxes,
        blockSyntaxes: const MarkdownMathSyntax().blockSyntaxes,
        builders: mathBuilders(
          DshMathTheme(color: pal.labelPrimary, inlineFontSize: 13, displayFontSize: 15),
        ),
        styleSheet: MarkdownStyleSheet(
          p: body,
          h1: body.copyWith(fontSize: 20, height: 28 / 20, fontWeight: FontWeight.w700),
          h2: body.copyWith(fontSize: 18, height: 26 / 18, fontWeight: FontWeight.w700),
          h3: body.copyWith(fontSize: 16, height: 24 / 16, fontWeight: FontWeight.w700),
          blockSpacing: 12,
          listIndent: 18,
          code: TextStyle(
            fontFamily: DshFonts.code,
            fontSize: 12,
            height: 18 / 12,
            color: pal.labelPrimary,
            backgroundColor: pal.dark ? DshColors.nb850 : const Color(0xFFFAFAFA),
          ),
          codeblockDecoration: BoxDecoration(
            color: pal.dark ? DshColors.nb900 : DshColors.nb50,
            borderRadius: BorderRadius.circular(DshRadius.md),
          ),
          codeblockPadding: const EdgeInsets.all(12),
          blockquoteDecoration: BoxDecoration(
            border: Border(
              left: BorderSide(color: pal.labelCaption, width: 2),
            ),
          ),
          blockquotePadding: const EdgeInsets.only(left: 12),
          a: body.copyWith(color: pal.businessPrimary),
          horizontalRuleDecoration: BoxDecoration(
            border: Border(top: BorderSide(color: pal.borderL2, width: 0.5)),
          ),
        ),
      ),
    );
  }
}
