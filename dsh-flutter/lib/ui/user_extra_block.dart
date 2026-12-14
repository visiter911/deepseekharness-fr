/// 用户消息的附加内容块卡 + 引用会话摘要行（批次 W1Chat）。
///
/// 对应原版：
///   * `dsh-client-ui-chat/src/client/chat/UserContent.tsx:49-51` ——
///     气泡内的每个附加块是一个 `JsonBlock`，标题 `t('message.extraBlock')`；
///   * `UserContent.tsx:53-57` —— 气泡下方的引用摘要行，`message.referenceSummary`；
///   * `MessageItem.module.css:22-26` —— `.referenceSummary`：
///     `color: label-tertiary`、13px、行高 18px（`--dsh-content-font-size-secondary`）；
///   * `UserContent.tsx:20` —— `showBubble` 只看 text 与 extraBlocks（无正文、只有附加块
///     时气泡照样要画）。
///
/// JsonBlock 的尺寸口径见 `unknown_surface_card.dart` 顶部注释（同一份
/// `JsonBlock.module.css`），区别只在标题文案。
library;

import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import '../dsh/user_content.dart';
import 'secret_mask.dart' show SecretMaskedText;

/// 用户气泡里的附加内容块（原版 `JsonBlock label={t('message.extraBlock')}`）。
class UserExtraBlockView extends StatefulWidget {
  const UserExtraBlockView({super.key, required this.block});

  final UserExtraBlock block;

  @override
  State<UserExtraBlockView> createState() => _UserExtraBlockViewState();
}

class _UserExtraBlockViewState extends State<UserExtraBlockView> {
  /// 原版 `JsonBlock` 的 `MAX_CHARS = 2e4`。
  static const int _kMaxChars = 20000;

  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        const SizedBox(height: 4),
        Semantics(
          button: true,
          expanded: _open,
          label: '${_open ? '▾' : '▸'} $kMessageExtraBlock',
          child: GestureDetector(
            onTap: () => setState(() => _open = !_open),
            behavior: HitTestBehavior.opaque,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              child: Text(
                '${_open ? '▾' : '▸'} $kMessageExtraBlock',
                style: TextStyle(color: pal.labelSecondary, fontSize: 12, height: 18 / 12),
              ),
            ),
          ),
        ),
        if (_open)
          Container(
            constraints: const BoxConstraints(maxHeight: 200),
            margin: const EdgeInsets.only(top: 4, bottom: 4),
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: pal.dark ? DshColors.nb900 : DshColors.nb50,
              borderRadius: BorderRadius.circular(DshRadius.lg),
              border: Border.all(color: pal.borderL1, width: 0.5),
            ),
            child: SingleChildScrollView(
              child: SecretMaskedText(
                text: _body(),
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
    );
  }

  /// 原版 `JSON.stringify(payload, null, 2) ?? String(payload)` + 20000 截断。
  String _body() {
    String text;
    try {
      text = const JsonEncoder.withIndent('  ').convert(widget.block);
    } catch (_) {
      text = widget.block.toString();
    }
    if (text.length <= _kMaxChars) return text;
    return '${text.substring(0, _kMaxChars)}\n$kJsonTruncatedPrefix${text.length} 字符';
  }
}

/// `json.truncated` 前缀（`locale.ts:212` 的「… 已截断，共 {total} 字符」）。
const String kJsonTruncatedPrefix = '… 已截断，共 ';

/// 引用会话摘要行（原版 `UserContent.tsx:53-57` + `MessageItem.module.css:22-26`）。
///
/// 只在 `referenceLabels.length > 0` 时画（`UserContent.tsx:53`）；
/// 行内文案见 [referenceSummaryText]。
class UserReferenceSummary extends StatelessWidget {
  const UserReferenceSummary({super.key, required this.labels});

  final List<String> labels;

  @override
  Widget build(BuildContext context) {
    final String? text = referenceSummaryText(labels);
    if (text == null) return const SizedBox.shrink();
    final DshPalette pal = DshPalette.of(context);
    return Text(
      text,
      style: TextStyle(color: pal.labelTertiary, fontSize: 13, height: 18 / 13),
      textAlign: TextAlign.end,
    );
  }
}
