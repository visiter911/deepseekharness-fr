// SPDX-License-Identifier: Apache-2.0
// tools/r2d_latest_reminder_probe.cc —— 批次 2 的 rc2 latest-reminder 探针。
//
// 对拍目标：原版 rc2 `packages/context/latest-reminder/src/reminder.ts:25-68`
// 与 `src/index.ts:55-62`。只跑纯函数（不碰时钟之外的 IO 也不联网）。
#include <cstdint>
#include <cstdio>
#include <string>

#include "dsh/loop/latest_reminder.h"

namespace {

int g_failed = 0;

void Check(bool ok, const char* what) {
  if (!ok) {
    ++g_failed;
    std::printf("FAIL %s\n", what);
  } else {
    std::printf("ok   %s\n", what);
  }
}

/// 2026-12-15 00:00:00 UTC 的 epoch ms（星期二，用 .NET DateTimeOffset 核算过）。
constexpr std::int64_t kTuesdayUtc = 1797292800000LL;

}  // namespace

int main() {
  using dsh::LatestReminderMessage;
  using dsh::ReminderLanguageOf;
  using dsh::RenderReminder;

  std::printf("== rc2 latest-reminder 对拍 ==\n");

  // reminder.ts:67 的模板 `${year}-${month}-${day},${weekday},,${PLATFORM},${name}`。
  // 平台段按 :39-40 的注释对**移动客户端**写 App（不是 Web）。
  const std::string zh = RenderReminder(kTuesdayUtc, "Asia/Shanghai", "zh");
  Check(zh == "2026-12-15,星期二,,App,中文", "zh 行逐字");
  std::printf("     zh = %s\n", zh.c_str());

  const std::string en = RenderReminder(kTuesdayUtc, "UTC", "en");
  Check(en == "2026-12-15,Tuesday,,App,English", "en 行逐字");
  std::printf("     en = %s\n", en.c_str());

  // 时区：UTC 时刻在东八区已经跨日（00:00Z = 08:00 +08，同一天）。
  // 用 16:00Z 那天验证「跨日」：2026-12-15T16:00Z = 2026-12-16 00:00 +08（星期三）。
  const std::string crossed = RenderReminder(kTuesdayUtc + 16LL * 3600 * 1000, "Asia/Shanghai", "zh");
  Check(crossed == "2026-12-16,星期三,,App,中文", "+08 跨日与星期");
  std::printf("     跨日 = %s\n", crossed.c_str());

  // reminderLanguage（reminder.ts:47-50）：取首个 subtag，缺省 en。
  Check(ReminderLanguageOf("zh-CN") == "zh", "zh-CN -> zh");
  Check(ReminderLanguageOf("ja-JP") == "ja", "ja-JP -> ja");
  Check(ReminderLanguageOf("de-DE") == "de", "de-DE -> de");
  Check(ReminderLanguageOf("ko-KR") == "en", "词表外 -> en");
  Check(ReminderLanguageOf("") == "en", "空 locale -> en");

  // index.ts:55-62 的消息形状。
  const dsh::Json message = LatestReminderMessage(zh, "latest-reminder-1");
  Check(message.get_string("role") == "user", "role=user");
  Check(message.get_string("id") == "latest-reminder-1", "id 透传");
  const dsh::Json* content = message.find("content");
  Check(content != nullptr && content->is_array() && content->array().size() == 1,
        "content 单块");
  Check(content != nullptr &&
            content->array()[0].get_string("text") ==
                "<system-reminder>\n" + zh + "\n</system-reminder>",
        "正文外层套 system-reminder");
  const dsh::Json* source = message.find("source");
  Check(source != nullptr && source->get_string("kind") == "latest-reminder",
        "source.kind=latest-reminder");
  Check(source != nullptr && source->get_string("form") == "snapshot",
        "source.form=snapshot");
  const dsh::Json* sections = source != nullptr ? source->find("sections") : nullptr;
  Check(sections != nullptr && sections->is_array() && sections->array().size() == 1,
        "sections 一条");
  Check(sections != nullptr && sections->array()[0].get_string("name") == "latest-reminder",
        "section name=latest-reminder");
  Check(sections != nullptr && sections->array()[0].get_string("text") == zh,
        "section text=行本身");

  std::printf("\n%s: failed=%d\n", g_failed == 0 ? "PASS" : "FAIL", g_failed);
  return g_failed == 0 ? 0 : 1;
}
