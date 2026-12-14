// SPDX-License-Identifier: Apache-2.0
#include "dsh/core/json.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>

namespace dsh {

struct Json::Impl {
  Type type = Type::kNull;
  bool b = false;
  double num = 0;
  std::string str;
  JsonArray arr;
  JsonObject obj;
};

Json::Json() : impl_(std::make_unique<Impl>()) {}
Json::Json(bool v) : impl_(std::make_unique<Impl>()) { impl_->type = Type::kBool; impl_->b = v; }
Json::Json(double v) : impl_(std::make_unique<Impl>()) { impl_->type = Type::kNumber; impl_->num = v; }
Json::Json(std::int64_t v) : Json(static_cast<double>(v)) {}
Json::Json(std::string v) : impl_(std::make_unique<Impl>()) { impl_->type = Type::kString; impl_->str = std::move(v); }
Json::Json(JsonArray v) : impl_(std::make_unique<Impl>()) { impl_->type = Type::kArray; impl_->arr = std::move(v); }
Json::Json(JsonObject v) : impl_(std::make_unique<Impl>()) { impl_->type = Type::kObject; impl_->obj = std::move(v); }

Json::Json(const Json& other) : impl_(std::make_unique<Impl>(*other.impl_)) {}
Json::Json(Json&& other) noexcept : impl_(std::move(other.impl_)) {
  if (!impl_) impl_ = std::make_unique<Impl>();
}
Json& Json::operator=(const Json& other) {
  if (this != &other) impl_ = std::make_unique<Impl>(*other.impl_);
  return *this;
}
Json& Json::operator=(Json&& other) noexcept {
  if (this != &other) {
    impl_ = std::move(other.impl_);
    if (!impl_) impl_ = std::make_unique<Impl>();
  }
  return *this;
}
Json::~Json() = default;

Json::Type Json::type() const noexcept { return impl_->type; }
bool Json::is_null() const noexcept { return impl_->type == Type::kNull; }
bool Json::is_bool() const noexcept { return impl_->type == Type::kBool; }
bool Json::is_number() const noexcept { return impl_->type == Type::kNumber; }
bool Json::is_string() const noexcept { return impl_->type == Type::kString; }
bool Json::is_array() const noexcept { return impl_->type == Type::kArray; }
bool Json::is_object() const noexcept { return impl_->type == Type::kObject; }

bool Json::as_bool(bool fallback) const noexcept {
  return impl_->type == Type::kBool ? impl_->b : fallback;
}
double Json::as_double(double fallback) const noexcept {
  return impl_->type == Type::kNumber ? impl_->num : fallback;
}
std::int64_t Json::as_int64(std::int64_t fallback) const noexcept {
  return impl_->type == Type::kNumber ? static_cast<std::int64_t>(impl_->num) : fallback;
}
const std::string& Json::as_string() const noexcept { return impl_->str; }

const JsonArray& Json::array() const noexcept { return impl_->arr; }
JsonArray& Json::array() { return impl_->arr; }
const JsonObject& Json::object() const noexcept { return impl_->obj; }
JsonObject& Json::object() { return impl_->obj; }

const Json* Json::find(std::string_view key) const noexcept {
  if (impl_->type != Type::kObject) return nullptr;
  for (const auto& kv : impl_->obj) {
    if (kv.first == key) return &kv.second;
  }
  return nullptr;
}

Json& Json::operator[](std::string_view key) {
  if (impl_->type != Type::kObject) {
    impl_->type = Type::kObject;
    impl_->obj.clear();
  }
  for (auto& kv : impl_->obj) {
    if (kv.first == key) return kv.second;
  }
  impl_->obj.emplace_back(std::string(key), Json());
  return impl_->obj.back().second;
}

const Json* Json::at(std::size_t index) const noexcept {
  if (impl_->type != Type::kArray || index >= impl_->arr.size()) return nullptr;
  return &impl_->arr[index];
}

std::string Json::get_string(std::string_view key) const {
  const Json* v = find(key);
  return (v && v->is_string()) ? v->as_string() : std::string();
}
std::int64_t Json::get_int64(std::string_view key, std::int64_t fallback) const {
  const Json* v = find(key);
  return v ? v->as_int64(fallback) : fallback;
}
bool Json::get_bool(std::string_view key, bool fallback) const {
  const Json* v = find(key);
  return v ? v->as_bool(fallback) : fallback;
}

namespace {

void AppendEscaped(std::string& out, const std::string& s) {
  out.push_back('"');
  for (unsigned char c : s) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\b': out += "\\b"; break;
      case '\f': out += "\\f"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (c < 0x20) {
          char buf[7];
          std::snprintf(buf, sizeof(buf), "\\u%04x", c);
          out += buf;
        } else {
          out.push_back(static_cast<char>(c));
        }
    }
  }
  out.push_back('"');
}

void AppendNumber(std::string& out, double v) {
  if (v == static_cast<double>(static_cast<std::int64_t>(v)) &&
      std::abs(v) < 1e15) {
    out += std::to_string(static_cast<std::int64_t>(v));
    return;
  }
  char buf[40];
  std::snprintf(buf, sizeof(buf), "%.17g", v);
  out += buf;
}

}  // namespace

void Json::dump_to(std::string& out) const {
  switch (impl_->type) {
    case Type::kNull: out += "null"; break;
    case Type::kBool: out += impl_->b ? "true" : "false"; break;
    case Type::kNumber: AppendNumber(out, impl_->num); break;
    case Type::kString: AppendEscaped(out, impl_->str); break;
    case Type::kArray: {
      out.push_back('[');
      for (std::size_t i = 0; i < impl_->arr.size(); ++i) {
        if (i) out.push_back(',');
        impl_->arr[i].dump_to(out);
      }
      out.push_back(']');
      break;
    }
    case Type::kObject: {
      out.push_back('{');
      for (std::size_t i = 0; i < impl_->obj.size(); ++i) {
        if (i) out.push_back(',');
        AppendEscaped(out, impl_->obj[i].first);
        out.push_back(':');
        impl_->obj[i].second.dump_to(out);
      }
      out.push_back('}');
      break;
    }
  }
}

std::string Json::dump() const {
  std::string out;
  dump_to(out);
  return out;
}

namespace {

class Parser final {
 public:
  explicit Parser(std::string_view t) : t_(t) {}

  /// 解析完一个值后，除空白外不应再有内容。
  Status Finish() {
    SkipWs();
    if (pos_ != t_.size()) {
      return Status::Error(ErrorCode::kParse,
                           "json: trailing content at " + std::to_string(pos_));
    }
    return Status();
  }

  Status ParseValue(Json* out) {
    SkipWs();
    if (pos_ >= t_.size()) return Fail("unexpected end");
    const char c = t_[pos_];
    switch (c) {
      case 'n': return Literal("null", Json(), out);
      case 't': return Literal("true", Json(true), out);
      case 'f': return Literal("false", Json(false), out);
      case '"': return ParseString(out);
      case '[': return ParseArray(out);
      case '{': return ParseObject(out);
      default: return ParseNumber(out);
    }
  }

 private:
  Status Fail(const char* what) {
    return Status::Error(ErrorCode::kParse,
                         std::string("json: ") + what + " at " + std::to_string(pos_));
  }

  void SkipWs() {
    while (pos_ < t_.size()) {
      const char c = t_[pos_];
      if (c == ' ' || c == '\t' || c == '\n' || c == '\r') { ++pos_; } else { break; }
    }
  }

  Status Literal(const char* lit, Json val, Json* out) {
    const std::string_view l(lit);
    if (t_.substr(pos_, l.size()) != l) return Fail("bad literal");
    pos_ += l.size();
    *out = std::move(val);
    return Status();
  }

  Status ParseString(Json* out) {
    if (t_[pos_] != '"') return Fail("expected quote");
    ++pos_;
    std::string s;
    while (pos_ < t_.size()) {
      const char c = t_[pos_++];
      if (c == '"') { *out = Json(std::move(s)); return Status(); }
      if (c != '\\') { s.push_back(c); continue; }
      if (pos_ >= t_.size()) return Fail("bad escape");
      const char e = t_[pos_++];
      switch (e) {
        case '"': s.push_back('"'); break;
        case '\\': s.push_back('\\'); break;
        case '/': s.push_back('/'); break;
        case 'b': s.push_back('\b'); break;
        case 'f': s.push_back('\f'); break;
        case 'n': s.push_back('\n'); break;
        case 'r': s.push_back('\r'); break;
        case 't': s.push_back('\t'); break;
        case 'u': {
          if (pos_ + 4 > t_.size()) return Fail("bad \\u");
          unsigned cp = 0;
          for (int i = 0; i < 4; ++i) {
            const char h = t_[pos_++];
            cp <<= 4;
            if (h >= '0' && h <= '9') cp |= static_cast<unsigned>(h - '0');
            else if (h >= 'a' && h <= 'f') cp |= static_cast<unsigned>(h - 'a' + 10);
            else if (h >= 'A' && h <= 'F') cp |= static_cast<unsigned>(h - 'A' + 10);
            else return Fail("bad hex");
          }
          // 代理对必须合并成一个 4 字节码点。
          // 不合并会产出 CESU-8 的孤立代理字节，WebSocket 文本帧按 RFC 6455
          // 必须 UTF-8 合法，严格客户端会直接判协议错断连——emoji 标题就会踩到。
          if (cp >= 0xd800 && cp <= 0xdbff &&
              pos_ + 6 <= t_.size() && t_[pos_] == '\\' && t_[pos_ + 1] == 'u') {
            unsigned lo = 0;
            bool ok = true;
            for (int k = 0; k < 4; ++k) {
              const char h = t_[pos_ + 2 + k];
              lo <<= 4;
              if (h >= '0' && h <= '9') lo |= static_cast<unsigned>(h - '0');
              else if (h >= 'a' && h <= 'f') lo |= static_cast<unsigned>(h - 'a' + 10);
              else if (h >= 'A' && h <= 'F') lo |= static_cast<unsigned>(h - 'A' + 10);
              else { ok = false; break; }
            }
            if (ok && lo >= 0xdc00 && lo <= 0xdfff) {
              pos_ += 6;
              cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
            }
          }
          if (cp >= 0x10000) {
            s.push_back(static_cast<char>(0xf0 | (cp >> 18)));
            s.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3f)));
            s.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3f)));
            s.push_back(static_cast<char>(0x80 | (cp & 0x3f)));
          } else if (cp >= 0x80) {
            if (cp < 0x800) {
              s.push_back(static_cast<char>(0xc0 | (cp >> 6)));
              s.push_back(static_cast<char>(0x80 | (cp & 0x3f)));
            } else {
              s.push_back(static_cast<char>(0xe0 | (cp >> 12)));
              s.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3f)));
              s.push_back(static_cast<char>(0x80 | (cp & 0x3f)));
            }
          } else {
            s.push_back(static_cast<char>(cp));
          }
          break;
        }
        default: return Fail("bad escape char");
      }
    }
    return Fail("unterminated string");
  }

  Status ParseNumber(Json* out) {
    const std::size_t start = pos_;
    if (pos_ < t_.size() && (t_[pos_] == '-' || t_[pos_] == '+')) ++pos_;
    while (pos_ < t_.size()) {
      const char c = t_[pos_];
      if ((c >= '0' && c <= '9') || c == '.' || c == 'e' || c == 'E' || c == '-' || c == '+') { ++pos_; }
      else break;
    }
    if (pos_ == start) return Fail("bad number");
    const std::string buf(t_.substr(start, pos_ - start));
    char* end = nullptr;
    const double v = std::strtod(buf.c_str(), &end);
    if (end == buf.c_str()) return Fail("bad number");
    *out = Json(v);
    return Status();
  }

  Status ParseArray(Json* out) {
    ++pos_;
    JsonArray arr;
    SkipWs();
    if (pos_ < t_.size() && t_[pos_] == ']') { ++pos_; *out = Json(std::move(arr)); return Status(); }
    for (;;) {
      Json item;
      Status st = ParseValue(&item);
      if (!st) return st;
      arr.push_back(std::move(item));
      SkipWs();
      if (pos_ >= t_.size()) return Fail("unterminated array");
      const char c = t_[pos_++];
      if (c == ']') break;
      if (c != ',') return Fail("expected , or ]");
    }
    *out = Json(std::move(arr));
    return Status();
  }

  Status ParseObject(Json* out) {
    ++pos_;
    JsonObject obj;
    SkipWs();
    if (pos_ < t_.size() && t_[pos_] == '}') { ++pos_; *out = Json(std::move(obj)); return Status(); }
    for (;;) {
      SkipWs();
      Json key;
      Status st = ParseString(&key);
      if (!st) return st;
      SkipWs();
      if (pos_ >= t_.size() || t_[pos_] != ':') return Fail("expected :");
      ++pos_;
      Json val;
      st = ParseValue(&val);
      if (!st) return st;
      obj.emplace_back(key.as_string(), std::move(val));
      SkipWs();
      if (pos_ >= t_.size()) return Fail("unterminated object");
      const char c = t_[pos_++];
      if (c == '}') break;
      if (c != ',') return Fail("expected , or }");
    }
    *out = Json(std::move(obj));
    return Status();
  }

  std::string_view t_;
  std::size_t pos_ = 0;
};

}  // namespace

Status Json::Parse(std::string_view text, Json* out) {
  Parser p(text);
  Status st = p.ParseValue(out);
  if (!st) return st;
  // 必须吃掉整个缓冲。原实现允许尾部垃圾（`{"a":1}garbage`），
  // 那会把截断或拼接的包当成功包，在 RPC 入口是隐患。
  st = p.Finish();
  if (!st) return st;
  return Status();
}

}  // namespace dsh
