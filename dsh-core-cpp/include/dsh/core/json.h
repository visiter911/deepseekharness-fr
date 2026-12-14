// SPDX-License-Identifier: Apache-2.0
// include/dsh/core/json.h —— 全库共用的 JSON 值类型与读写。
//
// 设计约束：
//   * 不用异常：解析失败返回 Status；
//   * 值语义 + 小对象优化，避免每条消息都堆分配；
//   * 序列化保持键的插入顺序（协议里键序无关，但便于对拍）。
#pragma once

#include <cstdint>
#include <map>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

#include "dsh/core/status.h"

namespace dsh {

class Json;

/// JSON 数组 / 对象用 vector 承载；顺序保留。
using JsonArray = std::vector<Json>;
using JsonObject = std::vector<std::pair<std::string, Json>>;

/// 一个 JSON 值。
class Json final {
 public:
  enum class Type { kNull, kBool, kNumber, kString, kArray, kObject };

  Json();
  explicit Json(bool v);
  explicit Json(double v);
  explicit Json(std::int64_t v);
  explicit Json(std::string v);
  explicit Json(JsonArray v);
  explicit Json(JsonObject v);

  Json(const Json&);
  Json(Json&&) noexcept;
  Json& operator=(const Json&);
  Json& operator=(Json&&) noexcept;
  ~Json();

  Type type() const noexcept;
  bool is_null() const noexcept;
  bool is_bool() const noexcept;
  bool is_number() const noexcept;
  bool is_string() const noexcept;
  bool is_array() const noexcept;
  bool is_object() const noexcept;

  // ---- 标量读取（类型不符时返回默认值） ----
  bool as_bool(bool fallback = false) const noexcept;
  double as_double(double fallback = 0) const noexcept;
  std::int64_t as_int64(std::int64_t fallback = 0) const noexcept;
  const std::string& as_string() const noexcept;

  // ---- 容器访问 ----
  const JsonArray& array() const noexcept;
  JsonArray& array();
  const JsonObject& object() const noexcept;
  JsonObject& object();

  /// 取对象成员；不存在返回 nullptr。
  const Json* find(std::string_view key) const noexcept;
  /// 取对象成员；不存在时插入 null 并返回引用。
  Json& operator[](std::string_view key);

  /// 取数组元素；越界返回 nullptr。
  const Json* at(std::size_t index) const noexcept;

  /// 便捷：取对象的字符串成员；缺失或类型不符返回空串。
  std::string get_string(std::string_view key) const;
  /// 便捷：取对象的整型成员；缺失返回 fallback。
  std::int64_t get_int64(std::string_view key, std::int64_t fallback = 0) const;
  /// 便捷：取对象的 bool 成员；缺失返回 fallback。
  bool get_bool(std::string_view key, bool fallback = false) const;

  /// 序列化为紧凑 JSON 文本。
  std::string dump() const;
  /// 追加到已有缓冲，避免中间串。
  void dump_to(std::string& out) const;

  /// 解析 JSON 文本。
  /// @param text 输入。
  /// @param out 成功时写入。
  /// @returns 失败时 code 为 kParse，message 带字节偏移。
  static Status Parse(std::string_view text, Json* out);

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace dsh
