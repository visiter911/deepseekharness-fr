/// r3v 问题 C 的回归：切到「轨迹/统计」再切回对话，列表不该被拉到顶部。
///
/// 原版的会话进入行为是贴在底部（`use-chat-scroll` 的 stickToBottom）；
/// 切换视图时对话列表会被卸载，`ListView` 的 controller 失去 client，
/// 切回来 offset 归零 —— 用户看到「被拉到顶部」。
library;

import 'package:dsh_flutter/ui/chat_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('对话视图的贴底/离开阈值保持原值（24 / 8）', () {
    // 这两个常量决定「切回对话时是否停在底部」，取值变动会影响体验，钉死。
    expect(ChatPage.kConversationDetachPx, 24.0);
    expect(ChatPage.kConversationAttachPx, 8.0);
  });

  test('恢复规则：距底 ≤ 8px 视为贴底（切回停底部），否则恢复原 offset', () {
    // 与 chat_page._rememberConversationScroll 同一条判据。
    bool restoreToBottom(double max, double pixels) =>
        max - pixels <= ChatPage.kConversationAttachPx;
    expect(restoreToBottom(1000, 1000), isTrue, reason: '本来就在底');
    expect(restoreToBottom(1000, 993), isTrue, reason: '距底 7px 仍算贴底（≤8）');
    expect(restoreToBottom(1000, 900), isFalse, reason: '用户上翻过 → 恢复原位置');
  });
}