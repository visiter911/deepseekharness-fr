// SPDX-License-Identifier: Apache-2.0
#include "dsh/tools/fs_tools.h"

#include <algorithm>
#include <cstdint>
#include <fstream>
#include <functional>
#include <system_error>
#include <utility>
#include <vector>

namespace dsh::tools {
namespace {

// ---- 通用小工具 ----

// Windows 的 std::filesystem::path(std::string) 按本地代码页（本机 936）解释，
// 而工具入参是 UTF-8，直接用会撕坏中文路径；统一走 u8string 转换。
std::filesystem::path PathFromUtf8(std::string_view utf8) {
  return std::filesystem::path(
      std::u8string(reinterpret_cast<const char8_t*>(utf8.data()), utf8.size()));
}

std::string Utf8FromPath(const std::filesystem::path& p) {
  const std::u8string s = p.u8string();
  return std::string(reinterpret_cast<const char*>(s.data()), s.size());
}

std::string ToForwardSlashes(std::string s) {
  std::replace(s.begin(), s.end(), '\\', '/');
  return s;
}

bool IsSeparator(char c) { return c == '/' || c == '\\'; }

// 路径分量比较：Windows 上卷与目录名都不区分大小写，POSIX 上区分。
bool SameComponent(const std::filesystem::path& a, const std::filesystem::path& b) {
#if defined(_WIN32)
  const std::wstring x = a.wstring();
  const std::wstring y = b.wstring();
  if (x.size() != y.size()) return false;
  for (std::size_t i = 0; i < x.size(); ++i) {
    wchar_t cx = x[i], cy = y[i];
    if (cx >= L'A' && cx <= L'Z') cx = static_cast<wchar_t>(cx - L'A' + L'a');
    if (cy >= L'A' && cy <= L'Z') cy = static_cast<wchar_t>(cy - L'A' + L'a');
    if (cx != cy) return false;
  }
  return true;
#else
  return a == b;
#endif
}

// p 是否落在 root 之内（含 root 本身）。两侧都必须是已解析的绝对路径。
bool IsWithin(const std::filesystem::path& root, const std::filesystem::path& p) {
  auto rit = root.begin();
  auto pit = p.begin();
  for (; rit != root.end(); ++rit, ++pit) {
    if (pit == p.end()) return false;
    if (!SameComponent(*rit, *pit)) return false;
  }
  return true;
}

Json MakeObject(std::initializer_list<std::pair<std::string, Json>> items) {
  return Json(JsonObject(items));
}

std::string CodeName(ErrorCode code) { return std::string(ErrorCodeName(code)); }

ToolResult Fail(ErrorCode code, std::string message) {
  ToolResult r;
  r.ok = false;
  r.text = std::move(message);
  r.meta = MakeObject({{"code", Json(CodeName(code))}});
  return r;
}

ToolResult Fail(ErrorCode code, std::string message, ToolResult meta_base) {
  meta_base.ok = false;
  meta_base.text = std::move(message);
  Json& m = meta_base.meta;
  m["code"] = Json(CodeName(code));
  return meta_base;
}

// ---- 极简正则：回溯匹配（不支持反向引用，见下） ----
//
// 为什么不支持反向引用：反向引用要求编译器在匹配时保存每个分组的捕获区间，
// 匹配器要额外带一份「捕获槽」并参与回溯回滚；而工具侧真正的用途是搜内容，
// 反向引用几乎用不到。省掉它能保持匹配器无状态、可重入，实现量也小一个量级。
// 也不支持 {m,n}、非贪婪、环视——同样按字面量处理，避免「看起来支持实则行为不同」。

struct RegexNode;

using RegexList = std::vector<RegexNode>;

struct RegexNode {
  enum class Kind {
    kChar,   // 字面字符
    kAny,    // .
    kClass,  // [...]
    kGroup,  // (...) 子表达式
    kAlt,    // a|b 分支集合
    kBegin,  // ^
    kEnd,    // $
    kRepeat  // 带量词的单节点
  };

  Kind kind = Kind::kChar;
  char ch = 0;
  bool negate = false;
  std::vector<std::pair<char, char>> ranges;  // kClass 的字符区间
  RegexList sub;                              // kGroup 的子表达式
  std::vector<RegexList> branches;            // kAlt 的各分支
  RegexList repeat_body;                      // kRepeat 的被重复项
  int min = 1;
  int max = 1;  // -1 表示无上限
};

// 字符类里的单个元素：一个闭区间；预定义类（\d \w \s）会展开成多段。
using ClassItem = std::pair<char, char>;

class RegexParser final {
 public:
  explicit RegexParser(std::string_view pattern) : pattern_(pattern) {}

  bool Parse(RegexList* out) {
    if (!ParseAlternation(out)) return false;
    if (pos_ != pattern_.size()) {
      // 只有多余的 ')' 会走到这里。
      SetError("unexpected ')'");
      return false;
    }
    return true;
  }

  const std::string& error() const { return error_; }

 private:
  void SetError(std::string what) {
    if (!error_.empty()) return;
    error_ = std::move(what) + "（位置 " + std::to_string(pos_) + "）";
  }

  bool Eof() const { return pos_ >= pattern_.size(); }
  char Peek() const { return pattern_[pos_]; }

  bool ParseAlternation(RegexList* out) {
    RegexList first;
    if (!ParseSequence(&first)) return false;
    if (Eof() || Peek() != '|') {
      *out = std::move(first);
      return true;
    }
    RegexNode alt;
    alt.kind = RegexNode::Kind::kAlt;
    alt.branches.push_back(std::move(first));
    while (!Eof() && Peek() == '|') {
      ++pos_;
      RegexList branch;
      if (!ParseSequence(&branch)) return false;
      alt.branches.push_back(std::move(branch));
    }
    out->clear();
    out->push_back(std::move(alt));
    return true;
  }

  bool ParseSequence(RegexList* out) {
    while (!Eof() && Peek() != '|' && Peek() != ')') {
      if (!ParseItem(out)) return false;
    }
    return true;
  }

  bool ParseItem(RegexList* out) {
    RegexNode node;
    if (!ParseAtom(&node)) return false;
    if (!Eof()) {
      const char q = Peek();
      if (q == '*' || q == '+' || q == '?') {
        ++pos_;
        RegexNode rep;
        rep.kind = RegexNode::Kind::kRepeat;
        rep.repeat_body.push_back(std::move(node));
        if (q == '*') {
          rep.min = 0;
          rep.max = -1;
        } else if (q == '+') {
          rep.min = 1;
          rep.max = -1;
        } else {
          rep.min = 0;
          rep.max = 1;
        }
        out->push_back(std::move(rep));
        return true;
      }
    }
    out->push_back(std::move(node));
    return true;
  }

  bool ParseAtom(RegexNode* node) {
    const char c = Peek();
    switch (c) {
      case '.':
        ++pos_;
        node->kind = RegexNode::Kind::kAny;
        return true;
      case '^':
        ++pos_;
        node->kind = RegexNode::Kind::kBegin;
        return true;
      case '$':
        ++pos_;
        node->kind = RegexNode::Kind::kEnd;
        return true;
      case '(': {
        ++pos_;
        node->kind = RegexNode::Kind::kGroup;
        if (!ParseAlternation(&node->sub)) return false;
        if (Eof() || Peek() != ')') {
          SetError("unterminated group");
          return false;
        }
        ++pos_;
        return true;
      }
      case '[':
        return ParseClass(node);
      case '\\':
        return ParseEscape(node);
      case ')':
        SetError("empty group or stray ')'");
        return false;
      default:
        ++pos_;
        node->kind = RegexNode::Kind::kChar;
        node->ch = c;
        return true;
    }
  }

  bool AddPredicate(RegexNode* node, const std::vector<ClassItem>& items, bool negate) {
    node->kind = RegexNode::Kind::kClass;
    node->negate = negate;
    for (const ClassItem& item : items) node->ranges.push_back(item);
    return true;
  }

  // \d \w \s 及其取反；其余转义按字面量。
  //
  // \s 的成员只有这一处定义：字符类内的 [\s] 与类外的 \s、\S 都调它，
  // 否则同一模式换个位置就变义（1.9.21 审查低 #15：旧实现类内认
  // 空格/\t/\n/\r，类外只认 空格/\t）。成员取 ECMAScript 的
  // WhiteSpace + LineTerminator：空格、\t、\n、\r、\f、\v。
  static void PushWhitespaceRanges(std::vector<ClassItem>* items) {
    items->push_back({' ', ' '});
    items->push_back({'\t', '\t'});
    items->push_back({'\n', '\n'});
    items->push_back({'\r', '\r'});
    items->push_back({'\f', '\f'});
    items->push_back({'\v', '\v'});
  }

  bool ParseClassEscape(std::vector<ClassItem>* items, bool* ok) {
    *ok = true;
    if (Eof()) {
      SetError("trailing '\\'");
      *ok = false;
      return false;
    }
    const char e = Peek();
    ++pos_;
    switch (e) {
      case 'd':
        items->push_back({'0', '9'});
        return true;
      case 'w':
        items->push_back({'0', '9'});
        items->push_back({'A', 'Z'});
        items->push_back({'a', 'z'});
        items->push_back({'_', '_'});
        return true;
      case 's':
        PushWhitespaceRanges(items);  // 与类外的 \s、\S 同一套集合
        return true;
        return true;
      case 'n':
        items->push_back({'\n', '\n'});
        return true;
      case 't':
        items->push_back({'\t', '\t'});
        return true;
      case 'r':
        items->push_back({'\r', '\r'});
        return true;
      default:
        items->push_back({e, e});
        return true;
    }
  }

  bool ParseClass(RegexNode* node) {
    ++pos_;  // '['
    bool negate = false;
    if (!Eof() && Peek() == '^') {
      negate = true;
      ++pos_;
    }
    std::vector<ClassItem> items;
    bool first = true;
    while (true) {
      if (Eof()) {
        SetError("unterminated character class");
        return false;
      }
      char c = Peek();
      if (c == ']' && !first) {
        ++pos_;
        break;
      }
      first = false;
      if (c == '\\') {
        ++pos_;
        bool ok = false;
        std::vector<ClassItem> esc;
        ParseClassEscape(&esc, &ok);
        if (!ok) return false;
        for (const ClassItem& item : esc) items.push_back(item);
        continue;
      }
      ++pos_;
      // 形如 a-z 的区间；'-' 在末尾时按字面量。
      if (!Eof() && Peek() == '-' && pos_ + 1 < pattern_.size() && pattern_[pos_ + 1] != ']') {
        ++pos_;
        char hi = Peek();
        if (hi == '\\') {
          SetError("escape not allowed as range end");
          return false;
        }
        ++pos_;
        if (hi < c) {
          SetError("invalid character range");
          return false;
        }
        items.push_back({c, hi});
        continue;
      }
      items.push_back({c, c});
    }
    return AddPredicate(node, items, negate);
  }

  bool ParseEscape(RegexNode* node) {
    ++pos_;  // '\\'
    if (Eof()) {
      SetError("trailing '\\'");
      return false;
    }
    const char e = Peek();
    ++pos_;
    std::vector<ClassItem> items;
    switch (e) {
      case 'd':
        items.push_back({'0', '9'});
        return AddPredicate(node, items, false);
      case 'D':
        items.push_back({'0', '9'});
        return AddPredicate(node, items, true);
      case 'w':
        items.push_back({'0', '9'});
        items.push_back({'A', 'Z'});
        items.push_back({'a', 'z'});
        items.push_back({'_', '_'});
        return AddPredicate(node, items, false);
      case 'W':
        items.push_back({'0', '9'});
        items.push_back({'A', 'Z'});
        items.push_back({'a', 'z'});
        items.push_back({'_', '_'});
        return AddPredicate(node, items, true);
      case 's':
        // 类外 \s 过去只认空格与 \t，与类内不一致；改为同一套集合（低 #15）。
        PushWhitespaceRanges(&items);
        return AddPredicate(node, items, false);
      case 'S':
        PushWhitespaceRanges(&items);
        return AddPredicate(node, items, true);
      default:
        node->kind = RegexNode::Kind::kChar;
        node->ch = (e == 'n') ? '\n' : (e == 't') ? '\t' : (e == 'r') ? '\r' : e;
        return true;
    }
  }

  std::string_view pattern_;
  std::size_t pos_ = 0;
  std::string error_;
};

// 回溯匹配器：cont 表示「这一段匹配完后，剩下部分怎么匹配」。
// 这样量词与分组都能自然嵌套，不需要先编译成自动机。
// 回溯预算。整次搜索共享一份，否则 "x*" 这类模式会在每个起始位置上
// 各自跑满预算，退化成 O(len × budget)。
// 深度上限单独设：回溯是递归的，长行上的 "a+" 会把栈打穿（Windows 默认 1 MiB）；
// 单字符量词已改成迭代消费，深度只随模式嵌套增长，1024 足够且安全。
struct MatchBudget {
  std::size_t limit = 2000000;
  std::size_t steps = 0;
  std::size_t depth_limit = 1024;
  std::size_t depth = 0;
  bool aborted = false;
  std::string reason;

  void Abort(std::string why) {
    if (aborted) return;
    aborted = true;
    reason = std::move(why);
  }
};

// 递归进出配对的深度守卫，避免溢出时靠栈保护收场。
class DepthGuard final {
 public:
  explicit DepthGuard(MatchBudget* budget) : budget_(budget) {
    if (budget_->depth >= budget_->depth_limit) {
      budget_->Abort("正则嵌套/回溯太深，已中止该行匹配");
      return;
    }
    ++budget_->depth;
    entered_ = true;
  }
  ~DepthGuard() {
    if (entered_) --budget_->depth;
  }
  DepthGuard(const DepthGuard&) = delete;
  DepthGuard& operator=(const DepthGuard&) = delete;

  bool ok() const { return entered_; }

 private:
  MatchBudget* budget_ = nullptr;
  bool entered_ = false;
};

class RegexMatcher final {
 public:
  using Cont = std::function<bool(std::size_t)>;

  RegexMatcher(std::string_view text, MatchBudget* budget)
      : text_(text), budget_(budget) {}

  bool MatchList(const RegexList& list, std::size_t index, std::size_t pos,
                 const Cont& cont) {
    if (Exhausted()) return false;
    if (index == list.size()) return cont(pos);
    DepthGuard guard(budget_);
    if (!guard.ok()) return false;
    const RegexNode& node = list[index];
    switch (node.kind) {
      case RegexNode::Kind::kChar:
        if (pos < text_.size() && text_[pos] == node.ch) {
          return MatchList(list, index + 1, pos + 1, cont);
        }
        return false;
      case RegexNode::Kind::kAny:
        return (pos < text_.size()) && MatchList(list, index + 1, pos + 1, cont);
      case RegexNode::Kind::kBegin:
        return (pos == 0) && MatchList(list, index + 1, pos, cont);
      case RegexNode::Kind::kEnd:
        return (pos == text_.size()) && MatchList(list, index + 1, pos, cont);
      case RegexNode::Kind::kClass:
        if (pos < text_.size() && InClass(node, text_[pos])) {
          return MatchList(list, index + 1, pos + 1, cont);
        }
        return false;
      case RegexNode::Kind::kGroup:
        return MatchList(node.sub, 0, pos,
                         [&](std::size_t next) {
                           return MatchList(list, index + 1, next, cont);
                         });
      case RegexNode::Kind::kAlt:
        for (const RegexList& branch : node.branches) {
          if (MatchList(branch, 0, pos, cont)) return true;
        }
        return false;
      case RegexNode::Kind::kRepeat:
        return MatchRepeat(node, pos,
                           [&](std::size_t next) {
                             return MatchList(list, index + 1, next, cont);
                           });
    }
    return false;
  }

 private:
  bool Exhausted() {
    if (budget_ == nullptr) return false;
    if (budget_->aborted) return true;
    if (budget_->steps < budget_->limit) {
      ++budget_->steps;
      return false;
    }
    budget_->Abort("正则回溯超出预算，部分行未完成匹配");
    return true;
  }

  static bool InClass(const RegexNode& node, char c) {
    bool hit = false;
    for (const std::pair<char, char>& r : node.ranges) {
      if (c >= r.first && c <= r.second) {
        hit = true;
        break;
      }
    }
    return node.negate ? !hit : hit;
  }

  // 单字符被重复项（如 a* / [0-9]+ / .?）走迭代，深度不随文本长度增长；
  // 只有分组重复才递归。
  bool MatchesSingleChar(const RegexNode& node, std::size_t pos) const {
    if (pos >= text_.size()) return false;
    const char c = text_[pos];
    switch (node.kind) {
      case RegexNode::Kind::kChar:
        return c == node.ch;
      case RegexNode::Kind::kAny:
        return true;
      case RegexNode::Kind::kClass:
        return InClass(node, c);
      default:
        return false;
    }
  }

  bool MatchRepeat(const RegexNode& node, std::size_t pos, const Cont& cont) {
    if (node.repeat_body.size() == 1) {
      const RegexNode& unit = node.repeat_body.front();
      const bool single = unit.kind == RegexNode::Kind::kChar ||
                          unit.kind == RegexNode::Kind::kAny ||
                          unit.kind == RegexNode::Kind::kClass;
      if (single) {
        std::vector<std::size_t> stops;
        stops.push_back(pos);
        std::size_t cursor = pos;
        while ((node.max < 0 || static_cast<int>(stops.size()) - 1 < node.max) &&
               MatchesSingleChar(unit, cursor)) {
          if (Exhausted()) return false;
          ++cursor;
          stops.push_back(cursor);
        }
        // 贪婪：先试最长，再逐级回退。
        for (std::size_t k = stops.size(); k-- > 0;) {
          if (static_cast<int>(k) < node.min) break;
          if (cont(stops[k])) return true;
        }
        return false;
      }
    }
    return MatchRepeatComplex(node, 0, pos, cont);
  }

  bool MatchRepeatComplex(const RegexNode& node, int count, std::size_t pos,
                          const Cont& cont) {
    if (Exhausted()) return false;
    DepthGuard guard(budget_);
    if (!guard.ok()) return false;
    const bool can_more = (node.max < 0) || (count < node.max);
    if (can_more) {
      const bool matched = MatchList(node.repeat_body, 0, pos,
                                     [&](std::size_t next) {
                                       // 空匹配会让 * / + 无限循环，直接放弃这条路径。
                                       if (next == pos) return false;
                                       return MatchRepeatComplex(node, count + 1, next, cont);
                                     });
      if (matched) return true;
    }
    return count >= node.min && cont(pos);
  }

  std::string_view text_;
  MatchBudget* budget_ = nullptr;
};

class Regex final {
 public:
  bool Compile(std::string_view pattern, std::string* error) {
    RegexParser parser(pattern);
    if (!parser.Parse(&program_)) {
      *error = parser.error();
      return false;
    }
    return true;
  }

  // 在一行文本里做非锚定搜索：任一位置匹配即算命中。
  bool Search(std::string_view text, MatchBudget* budget) const {
    for (std::size_t start = 0; start <= text.size(); ++start) {
      RegexMatcher matcher(text, budget);
      if (matcher.MatchList(program_, 0, start, [](std::size_t) { return true; })) {
        return true;
      }
      if (budget->aborted) return false;
    }
    return false;
  }

 private:
  RegexList program_;
};

// ---- 路径解析 ----

struct ResolvedPath {
  bool ok = false;
  std::filesystem::path path;
  std::string error;
};

// allow_outside=true 时只做归一化，不检查边界（只读工具）。
ResolvedPath ResolvePath(const std::filesystem::path& root, std::string_view raw,
                         bool allow_outside) {
  ResolvedPath out;
  if (raw.empty()) {
    out.error = "path 不能为空";
    return out;
  }
  std::filesystem::path p = PathFromUtf8(raw);
  std::error_code ec;
  if (p.is_relative()) p = root / p;
  // weakly_canonical 会解析已存在的前缀并消掉 ".." 与符号链接；
  // 目标还不存在（Write 新建）时也能返回稳定的绝对路径。
  std::filesystem::path canonical = std::filesystem::weakly_canonical(p, ec);
  if (ec) {
    // 某些损坏/超长路径上 weakly_canonical 会失败，退化成词法归一化。
    canonical = p.lexically_normal();
  }
  if (!canonical.is_absolute()) canonical = std::filesystem::absolute(canonical, ec);
  if (!allow_outside && !IsWithin(root, canonical)) {
    out.error = "路径越出工作区根：" + Utf8FromPath(canonical);
    return out;
  }
  out.ok = true;
  out.path = std::move(canonical);
  return out;
}

// 读前 8 KiB 判断是否二进制（含 NUL 即认为二进制）。
bool LooksBinary(const std::string& data) {
  const std::size_t n = std::min<std::size_t>(data.size(), 8192);
  for (std::size_t i = 0; i < n; ++i) {
    if (data[i] == '\0') return true;
  }
  return false;
}

enum class ReadFileStatus { kOk, kNotFound, kIsDirectory, kTooLarge, kIoError };

ReadFileStatus ReadWholeFile(const std::filesystem::path& p, std::size_t max_bytes,
                             std::string* out, std::string* error) {
  std::error_code ec;
  const std::filesystem::file_status st = std::filesystem::status(p, ec);
  if (ec || !std::filesystem::exists(st)) {
    *error = "文件不存在：" + Utf8FromPath(p);
    return ReadFileStatus::kNotFound;
  }
  if (std::filesystem::is_directory(st)) {
    *error = "这是一个目录，不是文件：" + Utf8FromPath(p);
    return ReadFileStatus::kIsDirectory;
  }
  if (!std::filesystem::is_regular_file(st)) {
    *error = "不是普通文件（设备/管道等）：" + Utf8FromPath(p);
    return ReadFileStatus::kIoError;
  }
  const std::uintmax_t size = std::filesystem::file_size(p, ec);
  if (!ec && max_bytes > 0 && size > max_bytes) {
    *error = "文件过大（" + std::to_string(static_cast<unsigned long long>(size)) +
             " 字节，上限 " + std::to_string(max_bytes) + "）：" + Utf8FromPath(p);
    return ReadFileStatus::kTooLarge;
  }
  std::ifstream in(p, std::ios::binary);
  if (!in) {
    *error = "打开文件失败：" + Utf8FromPath(p);
    return ReadFileStatus::kIoError;
  }
  out->assign(std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>());
  if (in.bad()) {
    *error = "读取文件失败：" + Utf8FromPath(p);
    return ReadFileStatus::kIoError;
  }
  return ReadFileStatus::kOk;
}

// 按 '\n' 切行，去掉行尾 '\r'。空文件返回 0 行（而不是 1 个空行）。
std::vector<std::string_view> SplitLines(std::string_view text) {
  std::vector<std::string_view> lines;
  std::size_t begin = 0;
  while (begin < text.size()) {
    const std::size_t nl = text.find('\n', begin);
    const std::size_t end = (nl == std::string_view::npos) ? text.size() : nl;
    std::string_view line = text.substr(begin, end - begin);
    if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
    lines.push_back(line);
    if (nl == std::string_view::npos) break;
    begin = nl + 1;
  }
  return lines;
}

// 单个 UTF-8 字符的字节宽度（首字节判定；非法序列按 1 字节前进，不会卡死）。
std::size_t Utf8CharWidth(unsigned char b) {
  if ((b & 0x80) == 0x00) return 1;
  if ((b & 0xE0) == 0xC0) return 2;
  if ((b & 0xF0) == 0xE0) return 3;
  if ((b & 0xF8) == 0xF0) return 4;
  return 1;
}

// 按「字符」而非字节截断，避免把中文/emoji 切成半个码点。
// 行号视图里的 2000 是字符数：按字节算会让中文行只显示 1/3 长度。
std::string TruncateUtf8Chars(std::string_view s, std::size_t max_chars,
                             bool* truncated) {
  std::size_t i = 0;
  std::size_t chars = 0;
  while (i < s.size() && chars < max_chars) {
    i += Utf8CharWidth(static_cast<unsigned char>(s[i]));
    ++chars;
  }
  if (truncated != nullptr && i < s.size()) *truncated = true;
  return std::string(s.substr(0, std::min(i, s.size())));
}

std::string DisplayPath(const std::filesystem::path& root,
                        const std::filesystem::path& p) {
  if (IsWithin(root, p)) {
    std::error_code ec;
    const std::filesystem::path rel = std::filesystem::relative(p, root, ec);
    if (!ec && !rel.empty()) return ToForwardSlashes(Utf8FromPath(rel));
  }
  return ToForwardSlashes(Utf8FromPath(p));
}

// ---- 编辑用的行尾与字面替换 ----
//
// 逐条照原版 dsh-fs-local/src/fsio.ts：
//   * normalizeLineEndings  fsio.ts:717-719 —— 只把 "\r\n" 折成 "\n"，孤立 '\r' 保留；
//   * detectLineEndings     fsio.ts:721-726 —— 看前 4096 字节里 CRLF 与裸 LF 谁多；
//   * restoreLineEndings    fsio.ts:736-738 —— 写回时 CRLF 文件还原成 CRLF；
//   * countOccurrences      fsio.ts:740-749 —— 非重叠计数（index 前进 needle.length）。
// 原版这三步是「编辑基准统一 LF、写回保留原风格」（index.ts:270-273），
// 少了它们改一个 CRLF 文件会整文件变成 LF，diff 卡显示成每行都改了。

std::string NormalizeLineEndings(std::string_view text) {
  std::string out;
  out.reserve(text.size());
  for (std::size_t i = 0; i < text.size(); ++i) {
    if (text[i] == '\r' && i + 1 < text.size() && text[i + 1] == '\n') continue;
    out.push_back(text[i]);
  }
  return out;
}

enum class LineEndings { kLf, kCrlf };

LineEndings DetectLineEndings(std::string_view raw) {
  const std::size_t sample_size = std::min<std::size_t>(raw.size(), 4096);
  const std::string_view sample = raw.substr(0, sample_size);
  std::size_t crlf = 0;
  for (std::size_t i = 0; i + 1 < sample.size(); ++i) {
    if (sample[i] == '\r' && sample[i + 1] == '\n') ++crlf;
  }
  std::size_t lf = 0;
  for (char c : sample) {
    if (c == '\n') ++lf;
  }
  lf -= std::min(lf, crlf);
  return crlf > lf ? LineEndings::kCrlf : LineEndings::kLf;
}

std::string RestoreLineEndings(std::string_view content, LineEndings style) {
  if (style == LineEndings::kLf) return std::string(content);
  const std::string normalized = NormalizeLineEndings(content);
  std::string out;
  out.reserve(normalized.size() + normalized.size() / 16);
  for (char c : normalized) {
    if (c == '\n') out.push_back('\r');
    out.push_back(c);
  }
  return out;
}

// 非重叠计数：命中后 index 直接前进 needle.length，与 fsio.ts:740-749 一致。
std::size_t CountOccurrences(std::string_view content, std::string_view needle) {
  if (needle.empty()) return 0;
  std::size_t count = 0;
  std::size_t index = 0;
  while (true) {
    const std::size_t found = content.find(needle, index);
    if (found == std::string_view::npos) return count;
    ++count;
    index = found + needle.size();
  }
}

// 原子写：先写 <path>.tmp 再 rename，避免中途失败把原文件截断。
// 与 src/pluginhost/store.cc:71-101 的 WriteFileAtomic 同一做法（本文件不依赖
// pluginhost，故就地实现一份最小版）。
bool WriteFileAtomic(const std::filesystem::path& path, std::string_view bytes,
                     std::string* error) {
  std::error_code ec;
  std::filesystem::path tmp = path;
  tmp += ".tmp";
  {
    std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
    if (!out) {
      *error = "打开临时文件写入失败：" + Utf8FromPath(tmp);
      return false;
    }
    out.write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
    out.flush();
    if (!out) {
      out.close();
      std::filesystem::remove(tmp, ec);
      *error = "写入临时文件失败：" + Utf8FromPath(tmp);
      return false;
    }
  }
  std::filesystem::rename(tmp, path, ec);
  if (ec) {
    std::error_code ignored;
    std::filesystem::remove(tmp, ignored);
    *error = "替换文件失败：" + Utf8FromPath(path) + "（" + ec.message() + "）";
    return false;
  }
  return true;
}

// ==== 原版 read 窗口 / 信封 / write 信封 / hunk diff ======================
//
// 本段全部是「照原版抄」的纯函数，不放业务判断。原版出处（逐条）：
//   * 参数名 file_path（不是在别处自定义的 path）
//       read  : @deepseek-ai/dsh-tool-fs/src/read.ts:81
//       write : @deepseek-ai/dsh-tool-fs/src/write.ts:77-82
//   * READ_LIMIT = 2000，同时是默认值与上限（超上限直接报错）
//       read.ts:15、read.ts:55-61
//   * READ_MAX_LINE_LENGTH = 2000（单行按 JS 字符截断）
//       read-render.ts:11、read-render.ts:69-71
//   * READ_MAX_BYTES = 50 * 1024（整窗字节预算）
//       read-render.ts:14、read-render.ts:77-89
//   * 窗口扫描（先扫全文件得精确 totalLines，再按 offset/limit/字节预算收行）
//       read-render.ts:111-144
//   * offset 越界抛 FS_NOT_FOUND（不是返回一段提示文本）
//       read-render.ts:95-100
//   * 模型可见信封 + 三种 footer
//       read-render.ts:152-170
//   * read 的 output schema 与 presentationMeta
//       read.ts:85-133
//   * write 信封（Created/Updated file，不回显文件内容）
//       write.ts:36-43
//   * write 的 output schema 与 presentationMeta
//       write.ts:85-110
//   * computeHunkDiffs：before/after 做 structuredPatch，每 hunk 取
//     「改动行 + 两侧各 DIFF_CONTEXT=3 行上下文」
//       diff.ts:11、diff.ts:35-59
//   * structuredPatch 的 Myers 分支选择与 hunk 合并口径
//       diff@9.0.0 libesm/patch/create.js:93-217、libesm/diff/base.js:20-138
//   * 写前 diff 基准（before）的三条放弃条件：非普通文件 / 二进制 / 非 UTF-8 /
//     任一侧达到 diffBasisMaxBytes(10 MiB) —— 放弃时 before 为 null
//       dsh-fs-local/src/index.ts:62、:230-234；fsio.ts:773-819

constexpr std::size_t kReadLimit = 2000;          // read.ts:15 READ_LIMIT
constexpr std::size_t kReadMaxLineLength = 2000;  // read-render.ts:11
constexpr std::size_t kReadMaxBytes = 50 * 1024;  // read-render.ts:14
constexpr std::size_t kDiffContext = 3;           // diff.ts:11 DIFF_CONTEXT
constexpr std::size_t kDiffBasisMaxBytes = 10u * 1024u * 1024u;  // fs-local/index.ts:62

// JS 的 string.length 是 UTF-16 code unit 数，read-render.ts:70 的 substring
// 按它切；BMP 内 1 个码点算 1，4 字节码点（emoji 等）算 2。
// 这里按同一口径计数，但截断点只落在码点边界上（不会产出半个 UTF-8 序列，
// 这是本移植与原版唯一的差别：JS 允许切出孤立代理项，C++ 侧不允许非法 UTF-8）。
std::size_t Utf16Units(std::string_view s) {
  std::size_t units = 0;
  for (std::size_t i = 0; i < s.size();) {
    const std::size_t w = Utf8CharWidth(static_cast<unsigned char>(s[i]));
    const std::size_t step = std::min(w, s.size() - i);
    units += (step == 4) ? 2 : 1;
    i += step;
  }
  return units;
}

// 返回「UTF-16 code unit 数不超过 max_units」的最长码点前缀字节数。
std::size_t Utf16PrefixBytes(std::string_view s, std::size_t max_units) {
  std::size_t units = 0;
  std::size_t i = 0;
  while (i < s.size()) {
    const std::size_t w = Utf8CharWidth(static_cast<unsigned char>(s[i]));
    const std::size_t step = std::min(w, s.size() - i);
    const std::size_t add = (step == 4) ? 2 : 1;
    if (units + add > max_units) break;
    units += add;
    i += step;
  }
  return i;
}

// 严格 UTF-8 校验（对应 fs-local 的 TextDecoder('utf-8', {fatal:true})，
// fsio.ts:351-359）：非法序列、过长编码、代理项区间、超出 U+10FFFF 全部判非法。
// write 的 before 基准在这上面放弃（fsio.ts:773-819）。
bool IsValidUtf8(std::string_view s) {
  std::size_t i = 0;
  while (i < s.size()) {
    const unsigned char lead = static_cast<unsigned char>(s[i]);
    std::size_t width = 0;
    std::uint32_t code_point = 0;
    if (lead < 0x80) {
      width = 1;
      code_point = lead;
    } else if ((lead & 0xE0) == 0xC0) {
      width = 2;
      code_point = lead & 0x1Fu;
    } else if ((lead & 0xF0) == 0xE0) {
      width = 3;
      code_point = lead & 0x0Fu;
    } else if ((lead & 0xF8) == 0xF0) {
      width = 4;
      code_point = lead & 0x07u;
    } else {
      return false;
    }
    if (i + width > s.size()) return false;
    for (std::size_t k = 1; k < width; ++k) {
      const unsigned char next = static_cast<unsigned char>(s[i + k]);
      if ((next & 0xC0) != 0x80) return false;
      code_point = (code_point << 6) | (next & 0x3Fu);
    }
    // 过长编码（overlong）、代理项、超出 Unicode 范围一律拒绝。
    if (width == 2 && code_point < 0x80) return false;
    if (width == 3 && code_point < 0x800) return false;
    if (width == 4 && code_point < 0x10000) return false;
    if (code_point >= 0xD800 && code_point <= 0xDFFF) return false;
    if (code_point > 0x10FFFF) return false;
    i += width;
  }
  return true;
}

// read-render.ts:69-71 truncateLine：超长才截，且带一句英文后缀。
std::string TruncateReadLine(std::string_view line) {
  if (Utf16Units(line) <= kReadMaxLineLength) return std::string(line);
  std::string out(line.substr(0, Utf16PrefixBytes(line, kReadMaxLineLength)));
  out += "... (line truncated to ";
  out += std::to_string(kReadMaxLineLength);
  out += " chars)";
  return out;
}

// read-render.ts:73-75 lineByteSize：UTF-8 字节数 + 非首行的一字节换行。
// 注意判据是「已收行数」而不是窗口内的行序号，首行不加换行。
std::size_t ReadLineByteSize(std::string_view text, std::size_t collected) {
  std::size_t bytes = text.size();
  if (collected > 0) ++bytes;
  return bytes;
}

// ---- read 的 lang 提示 ----------------------------------------------------
//
// 原版 dsh-util-code-language/src/index.ts：
//   * :30-92  LANGUAGE_EXTENSIONS（扩展名 -> 语言 id）
//   * :114-120 READ_LANG_BY_EXTENSION（少数后缀自身就是更好的标签）
//   * :131-193 SHORT_BY_LANGUAGE（语言 id -> 持久化的 lang 短名）
//   * :195-200 extensionForPath（最后一个路径段里最后一个 '.' 之后，转小写）
//   * :228-233 readLangHintForPath（override 优先，其次语言的短名）
// 下表是上述四张表合并后的最终值（115 条，逐条对应原版）。
struct ReadLangEntry {
  const char* extension;
  const char* lang;
};
constexpr ReadLangEntry kReadLangTable[] = {
    {"ts", "ts"},         {"tsx", "tsx"},       {"mts", "ts"},
    {"cts", "ts"},        {"js", "js"},         {"jsx", "jsx"},
    {"mjs", "js"},        {"cjs", "js"},        {"sh", "sh"},
    {"bash", "sh"},       {"zsh", "sh"},        {"fish", "fish"},
    {"json", "json"},     {"jsonc", "json"},    {"jsonl", "json"},
    {"ndjson", "json"},   {"ipynb", "json"},    {"csv", "csv"},
    {"py", "py"},         {"pyw", "py"},        {"pyi", "py"},
    {"rb", "rb"},         {"rake", "rb"},       {"gemspec", "rb"},
    {"go", "go"},         {"rs", "rs"},         {"java", "java"},
    {"c", "c"},           {"h", "c"},           {"cc", "cpp"},
    {"cpp", "cpp"},       {"cxx", "cpp"},       {"hh", "cpp"},
    {"hpp", "cpp"},       {"hxx", "cpp"},       {"cs", "cs"},
    {"kt", "kotlin"},     {"kts", "kotlin"},    {"swift", "swift"},
    {"php", "php"},       {"yaml", "yaml"},     {"yml", "yaml"},
    {"toml", "toml"},     {"ini", "ini"},       {"conf", "ini"},
    {"cfg", "ini"},       {"properties", "ini"},{"env", "env"},
    {"log", "log"},       {"diff", "diff"},     {"patch", "diff"},
    {"http", "http"},     {"md", "md"},         {"markdown", "md"},
    {"mdx", "mdx"},       {"rst", "rst"},       {"tex", "tex"},
    {"sty", "tex"},       {"cls", "tex"},       {"bib", "bib"},
    {"adoc", "adoc"},     {"html", "html"},     {"htm", "html"},
    {"xhtml", "html"},    {"css", "css"},       {"scss", "scss"},
    {"less", "less"},     {"sql", "sql"},       {"xml", "xml"},
    {"xsd", "xml"},       {"xsl", "xml"},       {"xslt", "xml"},
    {"plist", "xml"},     {"svg", "xml"},       {"lua", "lua"},
    {"bat", "bat"},       {"cmd", "bat"},       {"ps1", "ps1"},
    {"psm1", "ps1"},      {"psd1", "ps1"},      {"r", "r"},
    {"jl", "jl"},         {"dart", "dart"},     {"scala", "scala"},
    {"clj", "clj"},       {"cljs", "clj"},      {"edn", "clj"},
    {"erl", "erl"},       {"hrl", "erl"},       {"ex", "ex"},
    {"exs", "ex"},        {"hs", "hs"},         {"fs", "fs"},
    {"fsi", "fs"},        {"fsx", "fs"},        {"vb", "vb"},
    {"pl", "pl"},         {"pm", "pl"},         {"v", "v"},
    {"sv", "sv"},         {"svh", "sv"},        {"graphql", "graphql"},
    {"gql", "graphql"},   {"proto", "proto"},   {"tf", "tf"},
    {"tfvars", "tfvars"}, {"hcl", "hcl"},       {"nix", "nix"},
    {"vue", "vue"},       {"svelte", "svelte"}, {"makefile", "make"},
    {"mk", "make"},       {"cmake", "cmake"},   {"gradle", "gradle"},
    {"groovy", "groovy"},
};

// read-render.ts:182 / util-code-language:195-200：扩展名取最后一个路径段里
// 最后一个 '.' 之后的部分并转小写；两个路径分隔符都认；无扩展名返回空串。
std::string ReadExtensionOf(std::string_view path) {
  std::size_t slash = std::string_view::npos;
  for (std::size_t i = 0; i < path.size(); ++i) {
    if (path[i] == '/' || path[i] == '\\') slash = i;
  }
  const std::string_view base =
      (slash == std::string_view::npos) ? path : path.substr(slash + 1);
  const std::size_t dot = base.rfind('.');
  if (dot == std::string_view::npos) return std::string();
  std::string extension(base.substr(dot + 1));
  for (char& c : extension) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  return extension;
}

// 返回空串表示「原版 undefined」（不写 lang 键）。
std::string ReadLangFromPath(std::string_view path) {
  const std::string extension = ReadExtensionOf(path);
  if (extension.empty()) return std::string();
  for (const ReadLangEntry& entry : kReadLangTable) {
    if (extension == entry.extension) return std::string(entry.lang);
  }
  return std::string();
}

// ---- 行级 diff（jsdiff structuredPatch 的等价实现） ----------------------
//
// 为什么自己实现：原版依赖 npm 包 diff@9 的 structuredPatch（diff.ts:7、:36）。
// 内核不引第三方 JS 依赖，但 write 的 meta.diffs 必须与桌面端**同形同值**，
// 否则手机端 diff 卡与桌面端显示不一致。下面是 diff@9.0.0 的逐项移植：
//   * tokenize        libesm/diff/line.js:44-65（行连同行尾换行符作为一个 token）
//   * Myers 主循环     libesm/diff/base.js:20-138（含 min/max diagonal 剪枝）
//   * addToPath       libesm/diff/base.js:139-153（连续同类型合并）
//   * extractCommon   libesm/diff/base.js:154-170
//   * buildValues     libesm/diff/base.js:212-252
//   * 结果转 hunk     libesm/patch/create.js:126-216（含 3 行上下文合并规则）
//   * 行尾换行剥离与 "\ No newline at end of file" 标记
//                     libesm/patch/create.js:198-210
struct LineTokenDiff {
  std::string value;
  bool added = false;
  bool removed = false;
};

// libesm/diff/line.js:44-65：按 "\n" / "\r\n" 切分，并把分隔符并回前一行。
std::vector<std::string> TokenizeLineTokens(std::string_view value) {
  std::vector<std::string> tokens;
  std::string current;
  bool has_current = false;
  for (std::size_t i = 0; i < value.size();) {
    if (value[i] == '\n') {
      current.push_back('\n');
      tokens.push_back(std::move(current));
      current.clear();
      has_current = false;
      ++i;
      continue;
    }
    if (value[i] == '\r' && i + 1 < value.size() && value[i + 1] == '\n') {
      current += "\r\n";
      tokens.push_back(std::move(current));
      current.clear();
      has_current = false;
      i += 2;
      continue;
    }
    current.push_back(value[i]);
    has_current = true;
    ++i;
  }
  // 末尾无换行的残段是一个 token（对应 split 后非空的最后一项）。
  if (has_current) tokens.push_back(std::move(current));
  // removeEmpty（base.js:180-188）：空 token 不参与 diff。
  std::vector<std::string> out;
  out.reserve(tokens.size());
  for (std::string& token : tokens) {
    if (!token.empty()) out.push_back(std::move(token));
  }
  return out;
}

struct MyersComponent {
  int count = 0;
  bool added = false;
  bool removed = false;
  int previous = -1;  // components 下标，-1 表示链表头
};

struct MyersPath {
  bool valid = false;
  long old_pos = 0;
  int last_component = -1;
};

// libesm/diff/base.js:20-138：Myers O(ND) 最短编辑脚本，分支选择逐条照抄
// （同一对本/新文本可能有多个等长最优解，只有分支一致才能与桌面端 hunk 逐字相同）。
std::vector<LineTokenDiff> DiffLineTokens(const std::vector<std::string>& old_tokens,
                                          const std::vector<std::string>& new_tokens) {
  std::vector<MyersComponent> components;
  std::map<long, MyersPath> best_path;

  const long old_len = static_cast<long>(old_tokens.size());
  const long new_len = static_cast<long>(new_tokens.size());

  // base.js:139-153 addToPath：**不可变链表**。同类型连续时新建一个 count+1 的
  // 组件并复用 last.previousComponent（旧组件被这条路径丢弃，但别的路径可能还
  // 持有它，所以绝不能原地 ++count）。
  auto add_to_path = [&](const MyersPath& path, bool added, bool removed,
                         long old_pos_inc) -> MyersPath {
    MyersPath out;
    out.valid = true;
    out.old_pos = path.old_pos + old_pos_inc;
    const int last = path.last_component;
    if (last >= 0 && components[static_cast<std::size_t>(last)].added == added &&
        components[static_cast<std::size_t>(last)].removed == removed) {
      MyersComponent component;
      component.count = components[static_cast<std::size_t>(last)].count + 1;
      component.added = added;
      component.removed = removed;
      component.previous = components[static_cast<std::size_t>(last)].previous;
      components.push_back(component);
      out.last_component = static_cast<int>(components.size()) - 1;
    } else {
      MyersComponent component;
      component.count = 1;
      component.added = added;
      component.removed = removed;
      component.previous = last;
      components.push_back(component);
      out.last_component = static_cast<int>(components.size()) - 1;
    }
    return out;
  };

  auto extract_common = [&](MyersPath* path, long diagonal_path) -> long {
    long old_pos = path->old_pos;
    long new_pos = old_pos - diagonal_path;
    long common_count = 0;
    while (new_pos + 1 < new_len && old_pos + 1 < old_len &&
           old_tokens[static_cast<std::size_t>(old_pos + 1)] ==
               new_tokens[static_cast<std::size_t>(new_pos + 1)]) {
      ++new_pos;
      ++old_pos;
      ++common_count;
    }
    if (common_count > 0) {
      MyersComponent component;
      component.count = static_cast<int>(common_count);
      component.added = false;
      component.removed = false;
      component.previous = path->last_component;
      components.push_back(component);
      path->last_component = static_cast<int>(components.size()) - 1;
    }
    path->old_pos = old_pos;
    return new_pos;
  };

  // 同 base.js:40-46：先吃掉开头相同的行。
  {
    MyersPath seed;
    seed.valid = true;
    seed.old_pos = -1;
    seed.last_component = -1;
    const long new_pos = extract_common(&seed, 0);
    if (seed.old_pos + 1 >= old_len && new_pos + 1 >= new_len) {
      // 完全相同：无组件可输出。
      return {};
    }
    best_path[0] = seed;
  }

  long edit_length = 1;
  const long max_edit_length = old_len + new_len;
  double min_diagonal = -1e300;  // 原版 -Infinity
  double max_diagonal = 1e300;   // 原版 Infinity
  int completed_last_component = -1;

  long new_pos = 0;
  bool done = false;
  while (edit_length <= max_edit_length) {
    for (long diagonal_path = static_cast<long>(
             std::max<double>(min_diagonal, static_cast<double>(-edit_length)));
         diagonal_path <= static_cast<long>(
             std::min<double>(max_diagonal, static_cast<double>(edit_length)));
         diagonal_path += 2) {
      MyersPath base_path;
      auto remove_it = best_path.find(diagonal_path - 1);
      const bool has_remove = remove_it != best_path.end() && remove_it->second.valid;
      MyersPath remove_path;
      if (has_remove) {
        remove_path = remove_it->second;
        // base.js:70-74：这个值不会再被别人使用，先清掉。
        best_path.erase(remove_it);
      }
      auto add_it = best_path.find(diagonal_path + 1);
      const bool has_add = add_it != best_path.end() && add_it->second.valid;
      MyersPath add_path;
      if (has_add) add_path = add_it->second;

      bool can_add = false;
      if (has_add) {
        const long add_path_new_pos = add_path.old_pos - diagonal_path;
        can_add = add_path_new_pos >= 0 && add_path_new_pos < new_len;
      }
      const bool can_remove = has_remove && remove_path.old_pos + 1 < old_len;
      if (!can_add && !can_remove) {
        auto existing = best_path.find(diagonal_path);
        if (existing != best_path.end()) best_path.erase(existing);
        continue;
      }
      if (!can_remove || (can_add && remove_path.old_pos < add_path.old_pos)) {
        base_path = add_to_path(add_path, /*added=*/true, /*removed=*/false, 0);
      } else {
        base_path = add_to_path(remove_path, /*added=*/false, /*removed=*/true, 1);
      }
      new_pos = extract_common(&base_path, diagonal_path);
      if (base_path.old_pos + 1 >= old_len && new_pos + 1 >= new_len) {
        completed_last_component = base_path.last_component;
        done = true;
        break;
      }
      best_path[diagonal_path] = base_path;
      if (base_path.old_pos + 1 >= old_len) {
        max_diagonal = std::min<double>(max_diagonal, static_cast<double>(diagonal_path - 1));
      }
      if (new_pos + 1 >= new_len) {
        min_diagonal = std::max<double>(min_diagonal, static_cast<double>(diagonal_path + 1));
      }
    }
    if (done) break;
    ++edit_length;
  }

  // buildValues（base.js:212-252）：链表反向收集后倒序，再按新旧 token 切片。
  std::vector<int> order;
  for (int index = completed_last_component; index >= 0;
       index = components[static_cast<std::size_t>(index)].previous) {
    order.push_back(index);
  }
  std::reverse(order.begin(), order.end());

  std::vector<LineTokenDiff> parts;
  parts.reserve(order.size());
  long new_index = 0;
  long old_index = 0;
  for (const int index : order) {
    const MyersComponent& component = components[static_cast<std::size_t>(index)];
    LineTokenDiff part;
    part.added = component.added;
    part.removed = component.removed;
    if (!component.removed) {
      for (int k = 0; k < component.count; ++k) {
        part.value += new_tokens[static_cast<std::size_t>(new_index + k)];
      }
      new_index += component.count;
      if (!component.added) old_index += component.count;
    } else {
      for (int k = 0; k < component.count; ++k) {
        part.value += old_tokens[static_cast<std::size_t>(old_index + k)];
      }
      old_index += component.count;
    }
    parts.push_back(std::move(part));
  }
  return parts;
}

// libesm/patch/create.js:347-357 splitLines：切行时保留行尾换行符。
std::vector<std::string> SplitLinesKeepEol(std::string_view text) {
  std::vector<std::string> lines;
  const bool trailing = !text.empty() && text.back() == '\n';
  std::string current;
  for (std::size_t i = 0; i < text.size(); ++i) {
    current.push_back(text[i]);
    if (text[i] == '\n') {
      lines.push_back(std::move(current));
      current.clear();
    }
  }
  const bool has_rest = !current.empty();
  if (trailing) {
    // split 后最后一项是空串，已被 pop 掉。
  } else if (has_rest) {
    lines.push_back(std::move(current));
  } else if (text.empty()) {
    // split('') 得到 ['']：无换行时只有一项空串，原版 push 一个空串后
    // slice(0,-1) 得空串。这里保持「无行」即可，不参与 hunk。
  } else {
    lines.push_back(std::string());
  }
  return lines;
}

// libesm/patch/create.js:93-217 的 diffLinesResultToPatch + diff.ts:35-59 的
// computeHunkDiffs：把 before/after 变成「每个 hunk 的 oldText/newText」。
// oldText 为 null 表示该 hunk 没有旧行（纯插入，diff.ts:56）。
JsonArray ComputeHunkDiffs(const std::string& display, std::string_view before,
                           std::string_view after) {
  JsonArray diffs;
  const std::vector<std::string> old_tokens = TokenizeLineTokens(before);
  const std::vector<std::string> new_tokens = TokenizeLineTokens(after);
  std::vector<LineTokenDiff> parts = DiffLineTokens(old_tokens, new_tokens);

  // 原版追加一个空 part 作为「收尾哨兵」（create.js:132）。
  parts.push_back(LineTokenDiff{});

  struct PatchHunk {
    std::vector<std::string> lines;
  };
  std::vector<PatchHunk> hunks;
  std::vector<std::string> cur_range;
  long old_range_start = 0;
  long new_range_start = 0;
  long old_line = 1;
  long new_line = 1;

  auto to_lines = [](const LineTokenDiff& part) {
    return SplitLinesKeepEol(part.value);
  };

  for (std::size_t i = 0; i < parts.size(); ++i) {
    const LineTokenDiff& current = parts[i];
    const std::vector<std::string> lines = to_lines(current);
    if (current.added || current.removed) {
      if (old_range_start == 0) {
        const LineTokenDiff* prev = i > 0 ? &parts[i - 1] : nullptr;
        old_range_start = old_line;
        new_range_start = new_line;
        if (prev != nullptr) {
          cur_range.clear();
          if (kDiffContext > 0) {
            const std::vector<std::string> prev_lines = to_lines(*prev);
            const std::size_t take =
                std::min<std::size_t>(kDiffContext, prev_lines.size());
            for (std::size_t k = prev_lines.size() - take; k < prev_lines.size(); ++k) {
              cur_range.push_back(" " + prev_lines[k]);
            }
          }
          old_range_start -= static_cast<long>(cur_range.size());
          new_range_start -= static_cast<long>(cur_range.size());
        }
      }
      for (const std::string& line : lines) {
        cur_range.push_back((current.added ? "+" : "-") + line);
      }
      if (current.added) {
        new_line += static_cast<long>(lines.size());
      } else {
        old_line += static_cast<long>(lines.size());
      }
      continue;
    }

    if (old_range_start != 0) {
      // 原版 create.js:169 的「末尾两个 part 不再吸收上下文」判据
      //（i < diff.length - 2 的补集）；用加法避开无符号下溢。
      const bool is_tail = i + 2 >= parts.size();
      if (lines.size() <= kDiffContext * 2 && !is_tail) {
        for (const std::string& line : lines) cur_range.push_back(" " + line);
      } else {
        const std::size_t context_size =
            std::min<std::size_t>(lines.size(), kDiffContext);
        for (std::size_t k = 0; k < context_size; ++k) {
          cur_range.push_back(" " + lines[k]);
        }
        PatchHunk hunk;
        hunk.lines = std::move(cur_range);
        cur_range.clear();
        hunks.push_back(std::move(hunk));
        old_range_start = 0;
        new_range_start = 0;
      }
    }
    old_line += static_cast<long>(lines.size());
    new_line += static_cast<long>(lines.size());
  }
  (void)new_range_start;

  // create.js:198-210：hunk.lines 去掉行尾 \n；某行没有行尾换行时补一条
  // "\ No newline at end of file" 标记。diff.ts:44 会跳过 '\' 开头的行。
  for (PatchHunk& hunk : hunks) {
    for (std::size_t i = 0; i < hunk.lines.size(); ++i) {
      std::string& line = hunk.lines[i];
      if (!line.empty() && line.back() == '\n') {
        line.pop_back();
      } else {
        hunk.lines.insert(hunk.lines.begin() + static_cast<std::ptrdiff_t>(i) + 1,
                          "\\ No newline at end of file");
        ++i;
      }
    }
  }

  // diff.ts:38-57：逐 hunk 取旧/新行，跳过 '\' 标记行。
  for (const PatchHunk& hunk : hunks) {
    std::vector<std::string> old_lines;
    std::vector<std::string> new_lines;
    for (const std::string& line : hunk.lines) {
      if (!line.empty() && line[0] == '\\') continue;
      if (line.empty()) continue;
      const std::string text = line.substr(1);
      const char marker = line[0];
      if (marker == '-') {
        old_lines.push_back(text);
      } else if (marker == '+') {
        new_lines.push_back(text);
      } else {
        old_lines.push_back(text);
        new_lines.push_back(text);
      }
    }
    std::string old_joined;
    for (std::size_t i = 0; i < old_lines.size(); ++i) {
      if (i > 0) old_joined.push_back('\n');
      old_joined += old_lines[i];
    }
    std::string new_joined;
    for (std::size_t i = 0; i < new_lines.size(); ++i) {
      if (i > 0) new_joined.push_back('\n');
      new_joined += new_lines[i];
    }
    Json hunk_json(JsonObject{});
    hunk_json["path"] = Json(display);
    hunk_json["oldText"] =
        old_lines.empty() ? Json() : Json(old_joined);
    hunk_json["newText"] = Json(new_joined);
    diffs.push_back(std::move(hunk_json));
  }
  return diffs;
}

// ---- 参数解析（read.ts:55-61、write.ts:25-28） -----------------------------
//
// 参数名：原版 read 的唯一路径参数是 file_path（read.ts:81），write 也是
// （write.ts:77-82）。本内核历史版本声明过 path，模型历史里可能还留着
// {"path": ...} 的调用，所以**两个键都接受**，但工具声明里只写 file_path
// （声明决定模型看到什么；宽容接受不改 wire 形状）。
// 两个都给时以 file_path 为准（原版语义优先于历史兼容）。
std::string ReadPathArg(const Json& args) {
  const std::string from_file_path = args.get_string("file_path");
  if (!from_file_path.empty()) return from_file_path;
  return args.get_string("path");
}

// 原版 parseReadArgs（read.ts:55-61）：
//   * file_path 去空白后为空 -> "file_path must be a non-empty string"
//   * offset / limit 必须是正整数，否则 "<name> must be a positive integer"
//   * limit 缺省 2000，且**不得超过** 2000（超了报错，不是夹紧）
bool ParseReadWindow(const Json& args, std::int64_t* offset, std::int64_t* limit,
                     std::string* error) {
  const std::string raw_path = ReadPathArg(args);
  if (raw_path.find_first_not_of(" \t\r\n") == std::string::npos) {
    *error = "file_path must be a non-empty string";
    return false;
  }
  std::int64_t parsed_offset = 1;
  if (const Json* value = args.find("offset"); value != nullptr) {
    if (!value->is_number() || value->as_int64(0) < 1) {
      *error = "offset must be a positive integer";
      return false;
    }
    parsed_offset = value->as_int64(0);
  }
  std::int64_t parsed_limit = static_cast<std::int64_t>(kReadLimit);
  if (const Json* value = args.find("limit"); value != nullptr) {
    if (!value->is_number() || value->as_int64(0) < 1) {
      *error = "limit must be a positive integer";
      return false;
    }
    parsed_limit = value->as_int64(0);
  }
  if (parsed_limit > static_cast<std::int64_t>(kReadLimit)) {
    *error = "limit must be less than or equal to " + std::to_string(kReadLimit);
    return false;
  }
  *offset = parsed_offset;
  *limit = parsed_limit;
  return true;
}

// ---- 模型可见信封（read-render.ts:152-170、write.ts:36-43） ----------------
std::string FormatReadEnvelope(const std::string& display_path, std::int64_t offset,
                               const std::vector<std::pair<std::int64_t, std::string>>& lines,
                               std::int64_t total_lines, bool truncated_by_bytes) {
  const std::int64_t end_line =
      lines.empty() ? std::max<std::int64_t>(0, offset - 1) : lines.back().first;
  std::string footer;
  if (truncated_by_bytes) {
    footer = "(Output capped. Showing lines " + std::to_string(offset) + "-" +
             std::to_string(end_line) + ". Use offset=" + std::to_string(end_line + 1) +
             " to continue.)";
  } else if (end_line < total_lines) {
    footer = "(Showing lines " + std::to_string(offset) + "-" + std::to_string(end_line) +
             " of " + std::to_string(total_lines) + ". Use offset=" +
             std::to_string(end_line + 1) + " to continue.)";
  } else {
    footer = "(End of file - total " + std::to_string(total_lines) + " lines)";
  }
  std::string body;
  if (!lines.empty()) {
    for (std::size_t i = 0; i < lines.size(); ++i) {
      if (i > 0) body.push_back('\n');
      body += std::to_string(lines[i].first);
      body += ": ";
      body += lines[i].second;
    }
    body += "\n\n";
  }
  body += footer;
  std::string out;
  out += "<path>" + display_path + "</path>\n";
  out += "<type>file</type>\n";
  out += "<content>\n";
  out += body;
  out += "\n</content>";
  return out;
}

std::string FormatWriteEnvelope(const std::string& display_path, bool created) {
  std::string out;
  out += "<path>" + display_path + "</path>\n";
  out += "<type>file</type>\n";
  out += "<content>\n";
  out += created ? "Created file" : "Updated file";
  out += "\n</content>";
  return out;
}

// ---- glob 匹配 ----

bool MatchSegment(std::string_view pattern, std::string_view name) {
  std::size_t pi = 0;
  std::size_t ni = 0;
  std::size_t star_pi = std::string_view::npos;
  std::size_t star_ni = 0;
  while (ni < name.size()) {
    if (pi < pattern.size() && (pattern[pi] == '?' || pattern[pi] == name[ni])) {
      ++pi;
      ++ni;
    } else if (pi < pattern.size() && pattern[pi] == '*') {
      star_pi = pi++;
      star_ni = ni;
    } else if (star_pi != std::string_view::npos) {
      pi = star_pi + 1;
      ni = ++star_ni;
    } else {
      return false;
    }
  }
  while (pi < pattern.size() && pattern[pi] == '*') ++pi;
  return pi == pattern.size();
}

std::vector<std::string> SplitSegments(std::string_view path) {
  std::vector<std::string> segs;
  std::size_t begin = 0;
  while (begin <= path.size()) {
    const std::size_t slash = path.find('/', begin);
    const std::size_t end = (slash == std::string_view::npos) ? path.size() : slash;
    if (end > begin) segs.emplace_back(path.substr(begin, end - begin));
    if (slash == std::string_view::npos) break;
    begin = slash + 1;
  }
  return segs;
}

bool MatchSegments(const std::vector<std::string>& pat, std::size_t pi,
                   const std::vector<std::string>& segs, std::size_t si) {
  while (pi < pat.size()) {
    if (pat[pi] == "**") {
      // "**" 吃掉 0..n 段；逐个长度试，剩下的交给后面的模式。
      for (std::size_t k = si; k <= segs.size(); ++k) {
        if (MatchSegments(pat, pi + 1, segs, k)) return true;
      }
      return false;
    }
    if (si >= segs.size()) return false;
    if (!MatchSegment(pat[pi], segs[si])) return false;
    ++pi;
    ++si;
  }
  return si == segs.size();
}

struct GlobHit {
  std::filesystem::path path;
  std::filesystem::file_time_type mtime;
};

constexpr std::size_t kMaxGlobResults = 100;
constexpr std::size_t kMaxGlobScanned = 20000;
constexpr std::size_t kGrepMaxMatches = 250;
constexpr std::size_t kGrepMaxFileBytes = 8u * 1024u * 1024u;

bool HasWildcard(std::string_view s) {
  return s.find_first_of("*?[") != std::string_view::npos;
}

}  // namespace

FsTools::FsTools(std::filesystem::path workspace_root) {
  std::error_code ec;
  if (workspace_root.empty()) {
    root_ = std::filesystem::current_path(ec);
  } else {
    root_ = std::filesystem::weakly_canonical(workspace_root, ec);
    if (ec) root_ = workspace_root.lexically_normal();
  }
  if (!root_.is_absolute()) {
    std::error_code ec2;
    root_ = std::filesystem::absolute(root_, ec2).lexically_normal();
  }
}

// ---------------------------------------------------------------------------
// Read
// ---------------------------------------------------------------------------
ToolResult FsTools::Read(const Json& args) {
  if (!args.is_object()) return Fail(ErrorCode::kArgumentsInvalid, "args 必须是对象");
  const std::string raw_path = ReadPathArg(args);
  std::int64_t offset = 1;
  std::int64_t limit = static_cast<std::int64_t>(kReadLimit);
  std::string args_error;
  if (!ParseReadWindow(args, &offset, &limit, &args_error)) {
    return Fail(ErrorCode::kArgumentsInvalid, args_error);
  }

  const ResolvedPath rp = ResolvePath(root_, raw_path, /*allow_outside=*/true);
  if (!rp.ok) return Fail(ErrorCode::kArgumentsInvalid, rp.error);

  const std::string display_for_errors = ToForwardSlashes(Utf8FromPath(rp.path));

  // ---- 一次 stat：类型 + 大小（read-target.ts:19-34 的语义） ----
  // 原版先 stat 再决定整读还是流式（read.ts:139-147）；这里整读 + 上限，
  // 只在「超过流式阈值且读不动」时给出与 fs-local 同义的错误。
  std::string data;
  std::string err;
  // 原版只在 size 已知且 >= streamMinSize(10 MiB) 时才流式（read.ts:21、:145），
  // 逻辑上等价于「整文件读入」，差别只在于内存峰值。手机端按整读实现，
  // 上限沿用 fs-local 的 FS_TOO_LARGE 语义（readWholeBytes 的 maxBytes）。
  constexpr std::size_t kReadFileMaxBytes = 64u * 1024u * 1024u;
  switch (ReadWholeFile(rp.path, kReadFileMaxBytes, &data, &err)) {
    case ReadFileStatus::kOk:
      break;
    case ReadFileStatus::kNotFound:
      return Fail(ErrorCode::kNotFound, err);
    case ReadFileStatus::kIsDirectory:
      return Fail(ErrorCode::kArgumentsInvalid, err);
    case ReadFileStatus::kTooLarge:
    case ReadFileStatus::kIoError:
      return Fail(ErrorCode::kIo, err);
  }

  // fsio.ts:395-403 readWholeText：二进制判据是**前 8192 字节**里的 NUL
  // （BINARY_SAMPLE_BYTES，fsio.ts:18），不是「前 8 KiB 含 NUL 就整文件拒绝」
  // 之外的任何口径；文案照 fsio.ts:400 原文。
  if (LooksBinary(data)) {
    return Fail(ErrorCode::kIo, "cannot read \"" +
                                    ToForwardSlashes(Utf8FromPath(rp.path)) +
                                    "\": binary file");
  }

  // ---- buildWindow（read-render.ts:111-144）----
  // 一遍扫描读完整个文件拿到**精确** totalLines，同时按 offset/limit/字节预算收行：
  //   * 逐行；行尾 CRLF 的 CR 去掉（read-render.ts:91-93）；
  //   * 单行超 2000 字符截断并加英文后缀（read-render.ts:69-71）；
  //   * 已收行字节数 + 本行 + （非首行 1 字节换行）> 50 KiB 时停止收行并置
  //     truncatedByBytes（read-render.ts:73-89）。注意：**停止收行后仍然继续扫**，
  //     否则 totalLines 会错。
  std::vector<std::pair<std::int64_t, std::string>> window_lines;
  std::int64_t total_lines = 0;
  std::size_t output_bytes = 0;
  bool truncated_by_bytes = false;

  std::size_t line_begin = 0;
  // read-render.ts:132-143：逐块扫 '\n' 时每次命中就 flush 一行，循环结束后
  // 只在缓冲区**非空**时（read-render.ts:142）再 flush 一次。因此：
  //   * 以 '\n' 结尾的文件不多算一个空行；
  //   * 空文件是 0 行（不是 1 个空行）；
  //   * 无末尾换行的最后一段仍算一行。
  while (line_begin < data.size()) {
    const std::size_t newline = data.find('\n', line_begin);
    const std::size_t line_end = (newline == std::string::npos) ? data.size() : newline;
    std::string_view raw_line(data.data() + line_begin, line_end - line_begin);
    if (!raw_line.empty() && raw_line.back() == '\r') raw_line.remove_suffix(1);
    ++total_lines;
    if (!truncated_by_bytes && total_lines >= offset &&
        window_lines.size() < static_cast<std::size_t>(limit)) {
      std::string text = TruncateReadLine(raw_line);
      const std::size_t bytes = ReadLineByteSize(text, window_lines.size());
      if (output_bytes + bytes > kReadMaxBytes) {
        truncated_by_bytes = true;
      } else {
        output_bytes += bytes;
        window_lines.emplace_back(total_lines, std::move(text));
      }
    }
    if (newline == std::string::npos) break;
    line_begin = newline + 1;
  }

  // read-render.ts:95-100 finish：offset 越过末尾（且不是「空文件 + offset 1」）
  // 是 FS_NOT_FOUND，原文照抄。视图里 offset 超界不是「读到了空窗口」。
  if (!truncated_by_bytes && offset > total_lines &&
      !(total_lines == 0 && offset == 1)) {
    return Fail(ErrorCode::kNotFound,
                "offset " + std::to_string(offset) + " is out of range for \"" +
                    display_for_errors + "\" (" +
                    std::to_string(total_lines) + " lines)");
  }

  // ---- 模型可见信封（read-render.ts:152-170）----
  // 路径口径照原版：read.ts:151 把 target.displayPath 交给 buildWindow（错误文案用），
  // read.ts:155 把 ctx.fs.processPath(target) 写进结构化输出的 path。本地后端这两个
  // 值都是**绝对路径**（dsh-fs-local/src/fsio.ts:162-168 localDisplayPath、
  // index.ts:154-156 processPath = realpath），不是工作区相对路径。
  const std::string display = ToForwardSlashes(Utf8FromPath(rp.path));
  ToolResult result;
  result.ok = true;
  result.text = FormatReadEnvelope(display, offset, window_lines, total_lines,
                                   truncated_by_bytes);

  // ---- 结构化输出 + presentationMeta（read.ts:85-133、read-render.ts:192-203）----
  // path 用绝对路径（原版 ctx.fs.processPath，fs-local/index.ts:154-156）；
  // 桌面 read 卡回放读的是 {path, offset, lines[{number,text}], totalLines, lang}。
  JsonArray meta_lines;
  for (const auto& line : window_lines) {
    Json entry(JsonObject{});
    entry["number"] = Json(line.first);
    entry["text"] = Json(line.second);
    meta_lines.push_back(std::move(entry));
  }
  Json meta = MakeObject({{"path", Json(ToForwardSlashes(Utf8FromPath(rp.path)))},
                          {"offset", Json(offset)},
                          {"lines", Json(std::move(meta_lines))},
                          {"totalLines", Json(total_lines)}});
  const std::string lang = ReadLangFromPath(display);
  if (!lang.empty()) meta["lang"] = Json(lang);
  if (truncated_by_bytes) meta["truncatedByBytes"] = Json(true);
  result.meta = std::move(meta);
  return result;
}

// ---------------------------------------------------------------------------
// Write
// ---------------------------------------------------------------------------
//
// 逐条照原版 dsh-tool-fs/src/write.ts：
//   * 参数名 file_path + content（write.ts:77-82）；同样接受历史的 path 键
//       （见 ReadPathArg 上方的说明）；
//   * 校验只看「file_path 去空白后非空」，content 允许空串（write.ts:25-28）：
//       "file_path must be a non-empty string"（write.ts:26）
//   * 成功正文是信封，不回显内容（write.ts:36-43）：
//       <path>…</path>\n<type>file</type>\n<content>\nCreated file|Updated file\n</content>
//   * output schema：{path, operation:'create'|'update', before:string|null, after:string}
//       （write.ts:85-101）
//   * presentationMeta：{operation, path, diffs}
//       （write.ts:103-110；diffs 由 computeHunkDiffs 出，diff.ts:35-59）
//   * before 的放弃条件（write.ts:103-110 的注释 + fs-local/index.ts:230-234、
//     fsio.ts:773-819）：文件原本不存在 -> null；二进制 / 非 UTF-8 / 任一侧达到
//     diffBasisMaxBytes(10 MiB) -> null（此时退回整文件 diff，write.ts:146-150）。
//   * 写盘走原子写并可建父目录（fsio.ts:604-616 writeFileAtomic 先 mkdir -p）。
//   * 写入文本不做行尾改写：writeText 原样落盘，after 是 LF 归一化后的文本
//     （fs-local/index.ts:242-245），diff 基准两侧统一 LF，避免 CRLF 覆写被
//     判成「每一行都改了」。
ToolResult FsTools::Write(const Json& args) {
  if (!args.is_object()) return Fail(ErrorCode::kArgumentsInvalid, "args 必须是对象");
  const std::string raw_path = ReadPathArg(args);
  if (raw_path.find_first_not_of(" \t\r\n") == std::string::npos) {
    return Fail(ErrorCode::kArgumentsInvalid, "file_path must be a non-empty string");
  }
  const Json* content_value = args.find("content");
  if (content_value == nullptr || !content_value->is_string()) {
    return Fail(ErrorCode::kArgumentsInvalid, "content 必须是字符串");
  }
  const std::string& content = content_value->as_string();

  const ResolvedPath rp = ResolvePath(root_, raw_path, /*allow_outside=*/false);
  if (!rp.ok) return Fail(ErrorCode::kForbidden, rp.error);
  // 原版 ctx.fs.processPath(target) 给的是绝对路径（fs-local/index.ts:154-156），
  // 信封与 meta 都用它；客户端打开文件也按它。
  const std::string display = ToForwardSlashes(Utf8FromPath(rp.path));

  std::error_code ec;
  if (std::filesystem::is_directory(rp.path, ec)) {
    // fs-local/index.ts:351：cannot write "<path>": not a regular file
    return Fail(ErrorCode::kArgumentsInvalid,
                "cannot write \"" + display + "\": not a regular file");
  }

  // ---- 写前基准（before）：只有「原本存在 + 是普通文件 + 干净 UTF-8 +
  // 两侧都小于 diffBasisMaxBytes」才提供，否则 null（fs-local/index.ts:230-234）。
  bool existed = false;
  bool before_available = false;
  std::string before;
  {
    std::error_code status_ec;
    const std::filesystem::file_status status =
        std::filesystem::status(rp.path, status_ec);
    if (!status_ec && std::filesystem::exists(status) &&
        std::filesystem::is_regular_file(status)) {
      existed = true;
      std::uintmax_t size = 0;
      std::error_code size_ec;
      size = std::filesystem::file_size(rp.path, size_ec);
      if (!size_ec && size < kDiffBasisMaxBytes &&
          content.size() < kDiffBasisMaxBytes) {
        std::string raw;
        std::string read_error;
        if (ReadWholeFile(rp.path, kDiffBasisMaxBytes, &raw, &read_error) ==
            ReadFileStatus::kOk) {
          // 二进制（含 NUL）与非 UTF-8 都放弃基准（fsio.ts:773-819）。
          bool binary = false;
          for (char c : raw) {
            if (c == '\0') {
              binary = true;
              break;
            }
          }
          if (!binary && IsValidUtf8(raw)) {
            before = NormalizeLineEndings(raw);
            before_available = true;
          }
        }
      }
    }
  }

  // ---- 落盘（writeFileAtomic：先建父目录，再临时文件 + rename）----
  const std::filesystem::path parent = rp.path.parent_path();
  if (!parent.empty()) {
    std::filesystem::create_directories(parent, ec);
    if (ec) {
      return Fail(ErrorCode::kIo,
                  "cannot write \"" + display + "\": " + ec.message());
    }
  }
  std::string write_error;
  if (!WriteFileAtomic(rp.path, content, &write_error)) {
    return Fail(ErrorCode::kIo, write_error);
  }

  const bool created = !existed;
  ToolResult result;
  result.ok = true;
  result.text = FormatWriteEnvelope(display, created);

  // operation / before / after 是原版 output.schema 的字段（write.ts:88-100）。
  Json meta_before = before_available ? Json(before) : Json();
  // diffs：有基准就按 hunk 出（diff.ts:35-59），没有基准退回整文件一条
  // （write.ts:146-150 的 presentResult fallback：oldText 为 null）。
  JsonArray diffs;
  if (before_available) {
    diffs = ComputeHunkDiffs(display, before, NormalizeLineEndings(content));
  }
  if (diffs.empty()) {
    Json whole(JsonObject{});
    whole["path"] = Json(display);
    whole["oldText"] = Json();
    whole["newText"] = Json(content);
    diffs.push_back(std::move(whole));
  }
  result.meta = MakeObject({{"path", Json(display)},
                            {"operation", Json(std::string(created ? "create" : "update"))},
                            {"before", std::move(meta_before)},
                            {"after", Json(NormalizeLineEndings(content))},
                            {"diffs", Json(std::move(diffs))}});
  return result;
}

// ---------------------------------------------------------------------------
// Edit
// ---------------------------------------------------------------------------
//
// 文案与语义的原版出处（逐条，不许改写）：
//   * 参数名 / 校验文本：dsh-tool-fs/src/edit.ts:47-57（parseEditArgs）
//       file_path 空白           -> "file_path must be a non-empty string"
//       old_string 为空           -> "old_string must be a non-empty string"
//       old_string == new_string  -> "old_string and new_string must differ"
//   * 工具名 / 描述 / 参数说明：edit.ts:86-96
//   * 成功文案：edit.ts:65-69（formatEditOutput）
//   * 替换算法与错误文案：dsh-fs-local/src/fsio.ts:848-868（applyLiteralEdit）
//       0 次命中 -> old_string was not found in "<path>"
//       多次命中 -> old_string matched N times in "<path>"; provide a more
//                   specific old_string or set replace_all to true
//   * 行尾处理：fsio.ts:717-719 / :721-726 / :736-738，落在 index.ts:270-273
//   * 二进制拒绝：fsio.ts:767（cannot edit "<path>": binary file）
//   * 非普通文件：index.ts:262（cannot edit "<path>": not a regular file）
//
// 与内核既有工具的差异（有意）：
//   1) 参数名用原版的 file_path / old_string / new_string / replace_all，而不是
//      本内核 read/write 的 path —— 模型按原版方式传参必须一次成功；
//   2) 失败文案保留原版英文原文，不翻成中文：客户端与模型对这几句话有既定认知；
//   3) 成功正文用原版整句（The file ... has been updated ...），路径按原版
//      processPath 口径给**绝对路径**（dsh-fs-local/src/index.ts:154-156）。
ToolResult FsTools::Edit(const Json& args) {
  if (!args.is_object()) return Fail(ErrorCode::kArgumentsInvalid, "args 必须是对象");

  // ---- parseEditArgs（edit.ts:47-57）----
  const std::string file_path = args.get_string("file_path");
  if (file_path.find_first_not_of(" \t\r\n") == std::string::npos) {
    return Fail(ErrorCode::kArgumentsInvalid, "file_path must be a non-empty string");
  }
  // 原版 schema 里 old_string / new_string 都是 required（edit.ts:94-95）；内核没有
  // 参数 DSL 校验层，这里自己判：new_string **缺失**一律拒（原版会以 required
  // 违规拒掉），但**显式空串**是合法语义 —— "Use an empty string to delete the
  // match"（edit.ts:95）。
  const std::string old_string = args.get_string("old_string");
  if (old_string.empty()) {
    return Fail(ErrorCode::kArgumentsInvalid, "old_string must be a non-empty string");
  }
  // new_string 允许**显式空串**（= 删除匹配，edit.ts:95），但不接受缺失或 null：
  // 原版 schema 把它标为 required 且类型 string，null/缺失都会在校验层被拒。
  const Json* new_string_value = args.find("new_string");
  if (new_string_value == nullptr || !new_string_value->is_string()) {
    return Fail(ErrorCode::kArgumentsInvalid, "new_string must be a string");
  }
  const std::string new_string = new_string_value->as_string();
  if (old_string == new_string) {
    return Fail(ErrorCode::kArgumentsInvalid, "old_string and new_string must differ");
  }
  const bool replace_all = args.get_bool("replace_all", false);

  // 写类工具只允许落在工作区根内（与 Write 同一条边界，见 fs_tools.h）。
  const ResolvedPath rp = ResolvePath(root_, file_path, /*allow_outside=*/false);
  if (!rp.ok) return Fail(ErrorCode::kForbidden, rp.error);
  // 原版用的是 processPath(target) = realpath，成功与失败文案里都是绝对路径。
  const std::string display = Utf8FromPath(rp.path);

  std::string raw;
  std::string err;
  switch (ReadWholeFile(rp.path, 64u * 1024u * 1024u, &raw, &err)) {
    case ReadFileStatus::kOk:
      break;
    case ReadFileStatus::kNotFound:
      // 原版对「目标不存在」走 requireFile 的 FS_STALE_VERSION 分支
      // （dsh-fs-local/src/index.ts:261），文案就是这个；内核没有版本护栏，
      // 这里保留原文字串，语义靠 code（gateway/not-found）区分。
      return Fail(ErrorCode::kNotFound,
                  "cannot edit \"" + display + "\": file changed since it was read");
    case ReadFileStatus::kIsDirectory:
      return Fail(ErrorCode::kArgumentsInvalid,
                  "cannot edit \"" + display + "\": not a regular file");
    case ReadFileStatus::kTooLarge:
    case ReadFileStatus::kIoError:
      return Fail(ErrorCode::kIo, err);
  }
  // 原版按**整个缓冲**里有没有 NUL 判二进制（fsio.ts:767），不是只看前 8 KiB。
  for (char c : raw) {
    if (c == '\0') {
      return Fail(ErrorCode::kIo,
                  "cannot edit \"" + display + "\": binary file");
    }
  }

  // ---- readForEdit（fsio.ts:759-770）：编辑基准统一成 LF，写回再还原风格 ----
  const LineEndings line_endings = DetectLineEndings(raw);
  const std::string before = NormalizeLineEndings(raw);

  // ---- applyLiteralEdit（fsio.ts:848-868）----
  const std::string old_norm = NormalizeLineEndings(old_string);
  const std::string new_norm = NormalizeLineEndings(new_string);
  if (old_norm.empty()) {
    return Fail(ErrorCode::kArgumentsInvalid, "old_string must be a non-empty string");
  }
  const std::size_t replacements = CountOccurrences(before, old_norm);
  if (replacements == 0) {
    return Fail(ErrorCode::kArgumentsInvalid,
                "old_string was not found in \"" + display + "\"");
  }
  if (!replace_all && replacements > 1) {
    return Fail(ErrorCode::kArgumentsInvalid,
                "old_string matched " + std::to_string(replacements) + " times in \"" +
                    display +
                    "\"; provide a more specific old_string or set replace_all to true");
  }

  // 逐处替换。原版就是 content.split(old).join(new)（fsio.ts:867），这里手写一份
  // 是为了不依赖 std::string::split（C++ 没有）且保留「非重叠」语义。
  std::string after;
  after.reserve(before.size() + 64);
  std::size_t cursor = 0;
  for (;;) {
    const std::size_t hit = before.find(old_norm, cursor);
    if (hit == std::string::npos) break;
    after.append(before, cursor, hit - cursor);
    after += new_norm;
    cursor = hit + old_norm.size();
    if (!replace_all) break;
  }
  after.append(before, cursor, before.size() - cursor);

  const std::string written = RestoreLineEndings(after, line_endings);
  std::string write_error;
  if (!WriteFileAtomic(rp.path, written, &write_error)) {
    return Fail(ErrorCode::kIo, write_error);
  }

  ToolResult result;
  result.ok = true;
  // 成功正文逐字照 edit.ts:65-69；replaceAll 取 args 的原值（edit.ts:111 同口径）。
  result.text = replace_all
                    ? "The file " + display +
                          " has been updated. All occurrences were successfully replaced."
                    : "The file " + display + " has been updated successfully.";

  // meta 分两部分：
  //   * path / before / after —— 原版 output.schema 的字段（edit.ts:99-108），
  //     值就是 editText 返回的 LF 基准全文（dsh-fs-local/src/index.ts:280-281）；
  //   * diffs —— 原版 presentationMeta 的 hunk 列表（edit.ts:113-117 调
  //     computeHunkDiffs，DIFF_CONTEXT=3 见 diff.ts:11），客户端 diff 卡的数据源
  //     （dsh-client-ui-tool/src/client/tool/models/diff-card-model.ts:77-79）。
  // diff 走与 write 同一份 ComputeHunkDiffs（jsdiff structuredPatch 的等价实现），
  // 保证 edit / write 两张卡在客户端用同一条渲染路径、同一种 hunk 合并口径。
  JsonArray diffs = ComputeHunkDiffs(display, before, after);
  result.meta = MakeObject({{"path", Json(display)},
                            {"before", Json(before)},
                            {"after", Json(after)},
                            {"diffs", Json(std::move(diffs))}});
  return result;
}

// ---------------------------------------------------------------------------
// Glob
// ---------------------------------------------------------------------------
ToolResult FsTools::Glob(const Json& args) {
  if (!args.is_object()) return Fail(ErrorCode::kArgumentsInvalid, "args 必须是对象");
  const std::string raw_pattern = args.get_string("pattern");
  if (raw_pattern.empty()) return Fail(ErrorCode::kArgumentsInvalid, "缺少 pattern");

  std::string pattern = ToForwardSlashes(raw_pattern);
  const std::string base_arg = args.get_string("path");

  std::filesystem::path base;
  std::error_code ec;
  if (base_arg.empty()) {
    base = root_;
  } else {
    const ResolvedPath rp = ResolvePath(root_, base_arg, /*allow_outside=*/false);
    if (!rp.ok) return Fail(ErrorCode::kForbidden, rp.error);
    base = rp.path;
  }
  // 绝对 pattern（"G:/x/**/*.h"）从自身最长的字面前缀起算，path 参数仅作兜底。
  if (PathFromUtf8(pattern).is_absolute()) {
    const std::size_t wild = pattern.find_first_of("*?[");
    const std::size_t cut = pattern.find_last_of('/', wild == std::string::npos ? pattern.size() : wild);
    std::string prefix = (cut == std::string::npos) ? std::string() : pattern.substr(0, cut);
    std::string rest = (cut == std::string::npos) ? pattern : pattern.substr(cut + 1);
    if (prefix.empty() && !pattern.empty() && pattern[0] == '/') {
      prefix = "/";
      rest = pattern.substr(1);
    }
    if (prefix.empty()) {
      return Fail(ErrorCode::kArgumentsInvalid, "无法从绝对 pattern 推导基准目录：" + raw_pattern);
    }
    std::filesystem::path prefix_path = PathFromUtf8(prefix);
    prefix_path = std::filesystem::weakly_canonical(prefix_path, ec);
    if (ec) prefix_path = prefix_path.lexically_normal();
    if (!IsWithin(root_, prefix_path)) {
      return Fail(ErrorCode::kForbidden,
                  "glob 基准目录越出工作区根：" + Utf8FromPath(prefix_path));
    }
    base = prefix_path;
    pattern = rest;
  }

  const std::filesystem::file_status base_status = std::filesystem::status(base, ec);
  if (ec || !std::filesystem::exists(base_status)) {
    return Fail(ErrorCode::kNotFound, "目录不存在：" + Utf8FromPath(base));
  }
  if (!std::filesystem::is_directory(base_status)) {
    return Fail(ErrorCode::kArgumentsInvalid,
                "path 必须是目录：" + Utf8FromPath(base));
  }

  const std::vector<std::string> pat_segments = SplitSegments(pattern);
  std::vector<GlobHit> hits;
  std::size_t total = 0;
  bool scanned_limit = false;

  auto consider = [&](const std::filesystem::path& file) {
    const std::string rel = ToForwardSlashes(
        Utf8FromPath(std::filesystem::relative(file, base, ec)));
    if (ec) return;
    const std::vector<std::string> segs = SplitSegments(rel);
    if (!MatchSegments(pat_segments, 0, segs, 0)) return;
    ++total;
    // 收集上限只约束内存，不改变 total 的统计口径。
    if (hits.size() >= kMaxGlobScanned) {
      scanned_limit = true;
      return;
    }
    std::error_code tec;
    const std::filesystem::file_time_type mt = std::filesystem::last_write_time(file, tec);
    hits.push_back(GlobHit{file, tec ? std::filesystem::file_time_type::min() : mt});
  };

  if (!HasWildcard(pattern)) {
    // 无通配符：当作单个相对路径。
    const std::filesystem::path file = base / PathFromUtf8(pattern);
    std::error_code fec;
    if (std::filesystem::is_regular_file(file, fec)) {
      consider(file);
    }
    if (total == 0) {
      return Fail(ErrorCode::kNotFound,
                  "没有匹配的文件：" + raw_pattern + "（基准 " + Utf8FromPath(base) + "）");
    }
  } else {
    std::filesystem::recursive_directory_iterator it(
        base, std::filesystem::directory_options::skip_permission_denied, ec);
    const std::filesystem::recursive_directory_iterator end;
    for (; !ec && it != end; it.increment(ec)) {
      std::error_code fec;
      if (!it->is_regular_file(fec)) continue;
      consider(it->path());
      if (scanned_limit) break;
    }
  }

  std::sort(hits.begin(), hits.end(), [](const GlobHit& a, const GlobHit& b) {
    if (a.mtime != b.mtime) return a.mtime > b.mtime;
    return a.path < b.path;
  });
  const std::size_t shown = std::min(hits.size(), kMaxGlobResults);

  std::string text;
  for (std::size_t i = 0; i < shown; ++i) {
    text += DisplayPath(root_, hits[i].path);
    text += "\n";
  }
  if (total == 0) {
    text = "没有匹配的文件：" + raw_pattern + "\n";
  } else if (total > shown) {
    text += "…（共 " + std::to_string(total) + " 个匹配，仅显示前 " +
            std::to_string(shown) + " 个）\n";
  }

  ToolResult result;
  result.ok = total > 0;
  result.text = std::move(text);
  result.meta = MakeObject({{"pattern", Json(raw_pattern)},
                            {"path", Json(Utf8FromPath(base))},
                            {"count", Json(static_cast<std::int64_t>(shown))},
                            {"total", Json(static_cast<std::int64_t>(total))},
                            {"truncated", Json(total > shown)},
                            {"scanLimitHit", Json(scanned_limit)}});
  if (!result.ok) {
    result.meta["code"] = Json(CodeName(ErrorCode::kNotFound));
  }
  return result;
}

// ---------------------------------------------------------------------------
// Grep
// ---------------------------------------------------------------------------
ToolResult FsTools::Grep(const Json& args) {
  if (!args.is_object()) return Fail(ErrorCode::kArgumentsInvalid, "args 必须是对象");
  const std::string pattern = args.get_string("pattern");
  if (pattern.empty()) return Fail(ErrorCode::kArgumentsInvalid, "缺少 pattern");
  const std::string include = args.get_string("include");

  Regex regex;
  std::string regex_error;
  if (!regex.Compile(pattern, &regex_error)) {
    return Fail(ErrorCode::kArgumentsInvalid, "正则无效：" + regex_error);
  }

  const std::string path_arg = args.get_string("path");
  const ResolvedPath rp =
      ResolvePath(root_, path_arg.empty() ? std::string_view(".") : std::string_view(path_arg),
                  /*allow_outside=*/true);
  if (!rp.ok) return Fail(ErrorCode::kArgumentsInvalid, rp.error);

  std::error_code ec;
  const std::filesystem::file_status st = std::filesystem::status(rp.path, ec);
  if (ec || !std::filesystem::exists(st)) {
    return Fail(ErrorCode::kNotFound, "路径不存在：" + Utf8FromPath(rp.path));
  }
  const bool single_file = std::filesystem::is_regular_file(st);
  if (!single_file && !std::filesystem::is_directory(st)) {
    return Fail(ErrorCode::kArgumentsInvalid,
                "path 必须是文件或目录：" + Utf8FromPath(rp.path));
  }

  // include 只按文件名匹配；带 '/' 时按相对路径匹配，便于 "src/*.h"。
  const bool include_has_slash = include.find('/') != std::string::npos;
  auto include_ok = [&](const std::filesystem::path& file) {
    if (include.empty()) return true;
    std::string subject;
    if (include_has_slash) {
      std::error_code rec;
      const std::filesystem::path rel = std::filesystem::relative(file, root_, rec);
      if (!rec) subject = ToForwardSlashes(Utf8FromPath(rel));
    }
    if (subject.empty()) subject = Utf8FromPath(file.filename());
    return MatchSegments(SplitSegments(ToForwardSlashes(include)), 0,
                         SplitSegments(subject), 0);
  };

  std::string text;
  std::size_t matches = 0;
  std::size_t files_scanned = 0;
  std::size_t skipped_binary = 0;
  std::size_t skipped_large = 0;
  bool truncated = false;
  MatchBudget budget;

  auto scan_file = [&](const std::filesystem::path& file) {
    if (truncated) return;
    if (!include_ok(file)) return;
    std::string data;
    std::string err;
    if (ReadWholeFile(file, kGrepMaxFileBytes, &data, &err) != ReadFileStatus::kOk) {
      if (err.find("文件过大") != std::string::npos) ++skipped_large;
      return;
    }
    ++files_scanned;
    if (LooksBinary(data)) {
      ++skipped_binary;
      return;
    }
    const std::string display = DisplayPath(root_, file);
    const std::vector<std::string_view> lines = SplitLines(data);
    for (std::size_t i = 0; i < lines.size(); ++i) {
      if (regex.Search(lines[i], &budget)) {
        std::string line = std::string(lines[i]);
        if (line.size() > 2000) {
          bool cut = false;
          line = TruncateUtf8Chars(line, 2000, &cut) + " …";
        }
        text += display;
        text += ":";
        text += std::to_string(i + 1);
        text += ": ";
        text += line;
        text += "\n";
        ++matches;
        if (matches >= kGrepMaxMatches) {
          truncated = true;
          return;
        }
      }
      if (budget.aborted) return;
    }
  };

  if (single_file) {
    scan_file(rp.path);
  } else {
    std::filesystem::recursive_directory_iterator it(
        rp.path, std::filesystem::directory_options::skip_permission_denied, ec);
    const std::filesystem::recursive_directory_iterator end;
    for (; !ec && it != end; it.increment(ec)) {
      if (truncated || budget.aborted) break;
      std::error_code fec;
      if (!it->is_regular_file(fec)) continue;
      scan_file(it->path());
    }
  }

  if (matches == 0) {
    text = "没有匹配：" + pattern + "\n";
  } else if (truncated) {
    text += "…（已达上限 " + std::to_string(kGrepMaxMatches) + " 条，结果被截断）\n";
  }
  if (budget.aborted) {
    text += "…（" + budget.reason + "；请收窄 pattern）\n";
  }

  ToolResult result;
  result.ok = true;
  result.text = std::move(text);
  result.meta = MakeObject({{"pattern", Json(pattern)},
                            {"path", Json(Utf8FromPath(rp.path))},
                            {"matches", Json(static_cast<std::int64_t>(matches))},
                            {"filesScanned", Json(static_cast<std::int64_t>(files_scanned))},
                            {"skippedBinary", Json(static_cast<std::int64_t>(skipped_binary))},
                            {"skippedLarge", Json(static_cast<std::int64_t>(skipped_large))},
                            {"truncated", Json(truncated)},
                            {"aborted", Json(budget.aborted)}});
  return result;
}

}  // namespace dsh::tools
