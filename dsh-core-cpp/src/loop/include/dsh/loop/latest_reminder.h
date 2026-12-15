// SPDX-License-Identifier: Apache-2.0
// src/loop/include/dsh/loop/latest_reminder.h —— 「最新提醒」行（rc2 latest-reminder）。
//
// 逐字对照原版 rc2 `packages/context/latest-reminder/src/reminder.ts:1-68`：
// 每个「接纳了用户消息」的 step，在该用户消息**之后**追加一条持久 user/message，
// 正文是一行 `<日期>,<星期>,<地点>,<平台>,<语言>`，外层套 <system-reminder>。
//
// 与原版的一处已知差异（有意为之）：原版 `reminder.ts:39-40` 写死
// `const PLATFORM = 'Web'` 并注明「聊天应用对移动客户端写 App，其它客户端写 Web」；
// 本内核是手机端，按该注释的含义写 **App**（见 kReminderPlatform）。
#pragma once

#include <cstdint>
#include <string>

#include "dsh/core/json.h"

namespace dsh {

/// 平台段取值。原版 reminder.ts:39-40 的 PLATFORM 对**移动客户端**是 'App'。
extern const char kReminderPlatform[];

/// 支持的语言（原版 reminder.ts:4 的 REMINDER_LANGUAGES，顺序相同）。
/// 未知值一律回落 'en'（原版 :47-50 的 reminderLanguage）。
bool IsReminderLanguage(const std::string& language);

/// 由 BCP 47 locale 选语言（原版 reminder.ts:47-50）。
/// @param locale 形如 "zh-CN" / "en-US" / "ja"；取首个 language subtag，
///        不在词表里就回落 'en'。
std::string ReminderLanguageOf(const std::string& locale);

/// 渲染一行提醒（原版 reminder.ts:61-68 的 renderReminder）。
///
/// `Intl.DateTimeFormat('en-US', {timeZone, year:'numeric', month:'2-digit',
///  day:'2-digit', weekday:'long'})` 的等价物：年月日按给定 IANA 时区的**日历日**
/// 取两位补零，星期按该日历日的 weekday 取词表里的名字。
/// @param epoch_millis 时刻（epoch ms，原版 Date.now()）。
/// @param timezone IANA 时区名（如 "Asia/Shanghai"）；空串按本地时区。
/// @param language REMINDER_LANGUAGES 之一；其余回落 'en'。
/// @returns 形如 `2026-12-15,星期二,,App,中文` 的一行（地点段留空，原版 :53-54）。
std::string RenderReminder(std::int64_t epoch_millis, const std::string& timezone,
                           const std::string& language);

/// 把一行提醒包成持久 user/message（原版 index.ts:55-62 的 reminderMessage）。
///
/// content = [{type:'text', text:'<system-reminder>\n<line>\n</system-reminder>'}]；
/// source  = {kind:'latest-reminder', form:'snapshot',
///            sections:[{name:'latest-reminder', text:<line>}]}。
/// 正文里的每一段都是数字或固定词表，不可能提前闭合外层标签（原版 :58 注释）。
/// @param line RenderReminder 的输出。
/// @param message_id 写进 message.id 的会话内唯一 id。
/// @returns 可直接作为 user/message 事件 data 的消息对象。
Json LatestReminderMessage(const std::string& line, const std::string& message_id);

}  // namespace dsh
