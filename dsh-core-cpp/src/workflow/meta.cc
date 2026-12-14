// SPDX-License-Identifier: Apache-2.0
// src/workflow/meta.cc —— meta 形状校验（原版 dsh-workflow-ptc/src/meta.ts:13-82 逐行）。
//
// 一处刻意保留的怪癖（照抄，不改）：原版 :44 的 `if (violations.length === 0)` 在
// phases 的 forEach **内部**，所以前面只要有任何一条违规（哪怕来自其他阶段或
// meta 的必填项），这一项的 phases 就**不会**被推进结果数组 —— 而一旦有违规，
// 整份 meta 本来也会被判非法（:55），所以这个行为对外不可见。照抄它的理由是：
// 校验顺序决定违规清单的**顺序**，而模型看到的就是那份清单（META_INVALID 的
// message 是 violations.join('; ')）。
#include "dsh/workflow/meta.h"

#include <string>
#include <vector>

namespace dsh::workflow {
namespace {

// 原版 meta.ts:19 的已知键集合：name / description / whenToUse / phases。
bool IsKnownMetaKey(const std::string& key) {
  return key == "name" || key == "description" || key == "whenToUse" || key == "phases";
}

// 原版 meta.ts:38 的已知键集合：title / detail / provider / model。
bool IsKnownPhaseKey(const std::string& key) {
  return key == "title" || key == "detail" || key == "provider" || key == "model";
}

}  // namespace

ValidateMetaResult ValidateMetaShape(const Json& value) {
  ValidateMetaResult result;

  // 原版 :15-17 —— typeof meta !== 'object' || null || Array.isArray
  if (!value.is_object()) {
    result.violations.push_back("meta must be an object");  // :16
    return result;
  }

  const JsonObject& record = value.object();

  // 原版 :20-22 —— 未知键逐条报出（键序即对象里的插入顺序）。
  for (const auto& kv : record) {
    if (!IsKnownMetaKey(kv.first)) {
      result.violations.push_back("meta." + kv.first +
                                  " is not a recognized field (name/description/whenToUse/phases)");
    }
  }

  // 原版 :23-25 —— name / description 必须是非空字符串；whenToUse 若存在必须是字符串。
  const Json* name = value.find("name");
  if (name == nullptr || !name->is_string() || name->as_string().empty()) {
    result.violations.push_back("meta.name must be a non-empty string");
  }
  const Json* description = value.find("description");
  if (description == nullptr || !description->is_string() || description->as_string().empty()) {
    result.violations.push_back("meta.description must be a non-empty string");
  }
  const Json* when_to_use = value.find("whenToUse");
  if (when_to_use != nullptr && !when_to_use->is_string()) {
    result.violations.push_back("meta.whenToUse must be a string");
  }

  // 原版 :26-54 —— phases。
  std::vector<WorkflowPhase> phases;
  const Json* phases_value = value.find("phases");
  if (phases_value != nullptr) {
    if (!phases_value->is_array()) {
      result.violations.push_back("meta.phases must be an array");  // :29
    } else {
      const JsonArray& entries = phases_value->array();
      for (std::size_t index = 0; index < entries.size(); ++index) {
        const std::string at = "meta.phases[" + std::to_string(index) + "]";
        const Json& phase = entries[index];
        // 原版 :32-35 —— 非对象项报错并 continue。
        if (!phase.is_object()) {
          result.violations.push_back(at + " must be an object");  // :33
          continue;
        }
        const JsonObject& entry = phase.object();
        // 原版 :37-39 —— 未知键。
        for (const auto& kv : entry) {
          if (!IsKnownPhaseKey(kv.first)) {
            result.violations.push_back(at + "." + kv.first + " is not a recognized field");
          }
        }
        // 原版 :40-43 —— 逐字段类型。
        const Json* title = phase.find("title");
        if (title == nullptr || !title->is_string() || title->as_string().empty()) {
          result.violations.push_back(at + ".title must be a non-empty string");
        }
        const Json* detail = phase.find("detail");
        if (detail != nullptr && !detail->is_string()) {
          result.violations.push_back(at + ".detail must be a string");
        }
        const Json* provider = phase.find("provider");
        if (provider != nullptr && !provider->is_string()) {
          result.violations.push_back(at + ".provider must be a string");
        }
        const Json* model = phase.find("model");
        if (model != nullptr && !model->is_string()) {
          result.violations.push_back(at + ".model must be a string");
        }
        // 原版 :44 —— 注意这个条件在原版是 violations.length === 0（全局而非本项），
        // 见文件头「刻意保留的怪癖」。
        if (result.violations.empty()) {
          WorkflowPhase parsed;
          parsed.title = title->as_string();  // 走到这里 title 一定合法
          if (detail != nullptr) {
            parsed.has_detail = true;
            parsed.detail = detail->as_string();
          }
          if (provider != nullptr) {
            parsed.has_provider = true;
            parsed.provider = provider->as_string();
          }
          if (model != nullptr) {
            parsed.has_model = true;
            parsed.model = model->as_string();
          }
          phases.push_back(std::move(parsed));
        }
      }
    }
  }

  // 原版 :55 —— 有违规就只返回违规，不产出规格化 meta。
  if (!result.violations.empty()) return result;

  // 原版 :56-64 —— 规格化副本：只有校验过的字段，optional 用展开表达式省略。
  result.meta.name = name->as_string();
  result.meta.description = description->as_string();
  if (when_to_use != nullptr) {
    result.meta.has_when_to_use = true;
    result.meta.when_to_use = when_to_use->as_string();
  }
  if (phases_value != nullptr) {
    result.meta.has_phases = true;
    result.meta.phases = std::move(phases);
  }
  result.has_meta = true;
  return result;
}

bool ValidateMeta(const Json& value, WorkflowMeta* out, std::string* error) {
  ValidateMetaResult result = ValidateMetaShape(value);
  // 原版 :77-80 —— meta === undefined 就 throw `invalid meta: ${violations.join('; ')}`。
  if (!result.has_meta) {
    if (error != nullptr) {
      std::string joined;
      for (std::size_t i = 0; i < result.violations.size(); ++i) {
        if (i != 0) joined += "; ";
        joined += result.violations[i];
      }
      *error = "invalid meta: " + joined;
    }
    return false;
  }
  if (out != nullptr) *out = std::move(result.meta);
  return true;
}

}  // namespace dsh::workflow
