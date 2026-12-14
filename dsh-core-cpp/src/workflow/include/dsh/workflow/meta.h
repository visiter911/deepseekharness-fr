// SPDX-License-Identifier: Apache-2.0
// src/workflow/include/dsh/workflow/meta.h —— 脚本 meta 块的形状校验。
//
// 原版位置：node_modules/@deepseek-ai/dsh-workflow-ptc/src/meta.ts:1-82
//   validateMetaShape :13-65  逐条收集违规并按名字报出
//   validateMeta      :76-82  有违规就 throw WorkflowError(`invalid meta: <违规清单>`, 'META_INVALID')
//                             返回的是**规格化副本**（绝不别名调用方对象，注释 :71-72）
//
// 为什么这块能照抄：它只校验**调用方给的数据**（元数据是明文 JSON，从不是被求值的
// 代码，见 :3-5），不需要 JS 运行时或子代理 seam —— 与「脚本执行」不是一件事。
//
// 违规文案逐字照抄（客户端/模型看到的是同一句话）：
//   'meta must be an object'                                             :16
//   'meta.<key> is not a recognized field (name/description/whenToUse/phases)'  :21
//   'meta.name must be a non-empty string'                               :23
//   'meta.description must be a non-empty string'                        :24
//   'meta.whenToUse must be a string'                                    :25
//   'meta.phases must be an array'                                       :29
//   'meta.phases[i] must be an object'                                   :33
//   'meta.phases[i].<key> is not a recognized field'                     :38
//   'meta.phases[i].title must be a non-empty string'                    :40
//   'meta.phases[i].detail must be a string'                             :41
//   'meta.phases[i].provider must be a string'                           :42
//   'meta.phases[i].model must be a string'                              :43
#pragma once

#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/workflow/types.h"

namespace dsh::workflow {

/// 原版 validateMetaShape（meta.ts:13-65）的返回：违规清单 + 规格化 meta。
struct ValidateMetaResult {
  /// 违规条目，按原版收集顺序（未知键先、必填后、再 phases 逐项）。
  std::vector<std::string> violations;
  /// 只有 violations 为空时才有意义（原版 :55 的 if (violations.length > 0) return）。
  bool has_meta = false;
  WorkflowMeta meta;
};

/// 校验并规格化一个 meta 值（原版 validateMetaShape）。
/// @param value 调用方给的 meta（按 seam 契约是明文 JSON 数据）
ValidateMetaResult ValidateMetaShape(const Json& value);

/// 原版 validateMeta（meta.ts:76-82）。
/// @param value 调用方给的 meta
/// @param out 成功时写入**规格化副本**
/// @param error 失败时写入原版 WorkflowError 的 message：
///              `invalid meta: <violations joined by '; '>`
/// @returns 合法为 true。
bool ValidateMeta(const Json& value, WorkflowMeta* out, std::string* error);

}  // namespace dsh::workflow
