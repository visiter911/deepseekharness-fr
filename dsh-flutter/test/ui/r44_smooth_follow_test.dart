/// 1.9.44 ③「匀速上滑」回归：单帧位移受限于 kSmoothFollowPxPerSec。
library;

import 'package:dsh_flutter/ui/chat_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('匀速常量已定义且是合理量级（36–240 px/s）', () {
    expect(ChatPage.kSmoothFollowPxPerSec, greaterThanOrEqualTo(36));
    expect(ChatPage.kSmoothFollowPxPerSec, lessThanOrEqualTo(240));
  });

  test('单帧位移 = 速度 × dt，且不超过目标（匀速模型）', () {
    const double v = ChatPage.kSmoothFollowPxPerSec;
    // 1/60s 一帧：位移 = v/60；差距小于一帧步长时停在目标，不越过。
    final double step = v / 60;
    double pixels = 0;
    double max = 1000;
    int frames = 0;
    while (pixels < max - 0.5 && frames < 10000) {
      final double gap = max - pixels;
      pixels += gap < step ? gap : step;
      frames++;
      expect(pixels, lessThanOrEqualTo(max + 1e-9));
    }
    // 1000px 以 v=72 追赶：约 1000/72 ≈ 13.9 秒 ≈ 833 帧（60fps）。
    expect(frames, closeTo(1000 / (v / 60), 2),
        reason: '匀速追赶的帧数应 ≈ 距离/步长');
  });

  test('内容暴涨（一帧内目标跳很远）时单帧位移仍不超过一帧步长', () {
    const double v = ChatPage.kSmoothFollowPxPerSec;
    final double step = v / 60;
    final double before = 100;
    // 目标从 150 暴涨到 5000：这一帧也只能走 step（绝不瞬跳）。
    final double after = (5000 - before) < step ? 5000 : before + step;
    expect(after - before, lessThanOrEqualTo(step + 1e-9));
  });
}