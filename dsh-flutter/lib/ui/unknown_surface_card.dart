import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../dsh/theme.dart';
import '../dsh/unknown_surface.dart';
import 'secret_mask.dart' show SecretMaskedText;

/// 未知 surface 事件的 JSON 卡（原版 `UnknownNodeView`，`MessageItem.tsx:399-410`）。
///
/// 逐条照抄原版：
///   * 外框 `MessageItem.module.css:27-29` 的 `.contextRow { padding: 2px 0 }`（`:402`）；
///   * 内层是 `JsonBlock`（`ui-primitives` 的 `JsonBlock.tsx:15-27`），标题
///     `t('message.unknownSurface', {type})`（`locale.ts:162`）；
///   * `JsonBlock` 本体尺寸（`JsonBlock.module.css`）：
///     `root margin: 4px 0`；`toggle font-size 12px / line-height 18px，padding 2px 6px，
///     color label-secondary，radius-sm`；`body margin 4px 0 0，padding 8px，
///     max-height 200px，overflow auto，底色 markdown-code-block，`0.5px` border-l1，
///     radius-lg，等宽 11px / 16px，label-primary`；
///   * `defaultOpen = false`（`JsonBlock` 的默认值）；超过 20000 字符截断并追加
///     `json.truncated`（`MAX_CHARS = 2e4`）。
///
/// 与 `chat_row.dart` 的 `JsonPayloadBlock` 的差别：那个组件把标题写死成
/// 「未知内容块」（`message.unknownBlock`，用于**内容块**兜底）；这里是**事件层**
/// 兜底，标题必须是「未知 surface 事件：{type}」。两者共用的部分是 body 的排版。
class UnknownSurfaceCard extends StatefulWidget {
  const UnknownSurfaceCard({super.key, required this.node});

  final UnknownSurface node;

  @override
  State<UnknownSurfaceCard> createState() => _UnknownSurfaceCardState();
}

class _UnknownSurfaceCardState extends State<UnknownSurfaceCard> {
  /// 原版 `JsonBlock.tsx` 的 `MAX_CHARS = 2e4`。
  static const int _kMaxChars = 20000;

  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final DshPalette pal = DshPalette.of(context);
    return Padding(
      // `.contextRow { padding: 2px 0 }`
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // `.root { margin: 4px 0 }`
          const SizedBox(height: 4),
          Semantics(
            button: true,
            expanded: _open,
            label: '${_open ? '▾' : '▸'} ${widget.node.label}',
            child: GestureDetector(
              onTap: () => setState(() => _open = !_open),
              behavior: HitTestBehavior.opaque,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                child: Text(
                  '${_open ? '▾' : '▸'} ${widget.node.label}',
                  style: TextStyle(
                    color: pal.labelSecondary,
                    fontSize: 12,
                    height: 18 / 12,
                  ),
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
      ),
    );
  }

  /// 原版 `JsonBlock` 的 body：`JSON.stringify(payload, null, 2) ?? String(payload)`，
  /// 超过 20000 字符截断并追加 `json.truncated`。
  String _body() {
    String text;
    try {
      text = const JsonEncoder.withIndent('  ').convert(widget.node.payload);
    } catch (_) {
      text = widget.node.payload.toString();
    }
    if (text.length <= _kMaxChars) return text;
    return '${text.substring(0, _kMaxChars)}\n${messageJsonTruncated(text.length)}';
  }
}

/// `json.truncated`（`locale.ts:212`）中文值：`'… 已截断，共 {total} 字符'`。
String messageJsonTruncated(int total) => '… 已截断，共 $total 字符';
