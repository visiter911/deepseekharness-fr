// SPDX-License-Identifier: Apache-2.0
// src/tools/web_markdown.cc —— HTML→Markdown：原版 dsh-tool-web 的 turndown + GFM 等价物。
//
// 为什么要在 C++ 里复刻（设备上跑不了原版链路）：
//   * 原版 fetch.ts:9-10 直接 import 'turndown' 与 '@joplin/turndown-plugin-gfm'；
//     turndown 解析 HTML 靠可选依赖 @mixmark-io/domino（turndown.cjs.js:465-475 的
//     createHTMLParser），设备上的 DSH 运行时没有 DOM，domino 未随包提供。
//   * 内核的插件宿主是 QuickJS（src/pluginhost），只有 node:path / node:url 两个 shim，
//     没有 DOM 也没有 npm 依赖树，所以这一层必须在 C++ 里实现。
//
// 复刻依据（逐条对照，行号即原版行号）：
//   * 转换器选项 fetch.ts:25-29：headingStyle='atx'、codeBlockStyle='fenced'、
//     bulletListMarker='-'。其余选项保持 turndown 默认（turndown.cjs.js:578-600）：
//     hr='* * *'、fence='```'、emDelimiter='_'、strongDelimiter='**'、
//     linkStyle='inlined'、br='  '。
//   * 规则删除集 fetch.ts:31-49（removeNonVisibleContent）：SCRIPT/STYLE/NOSCRIPT/
//     TEMPLATE/IFRAME/OBJECT/EMBED 整棵删；[hidden]、aria-hidden="true"、
//     input[type=hidden]、style 里 display:none / visibility:hidden|collapse 同样删。
//   * 表格规则 fetch.ts:51-95 + joplin gfm（turndown-plugin-gfm.cjs.js:89-229）：
//     单元格不展开 colspan（fetch.ts:76-85），行边框按 THEAD/首行 TH 判定
//     （fetch.ts:58-65），对齐取 align 属性或 style.text-align（fetch.ts:67-74），
//     渲染见 renderTableCell fetch.ts:51-56。
//   * GFM 其余：删除线 del/s/strike → ~~x~~（gfm L31-38）、任务列表复选框
//     [x]/[ ]（gfm L436-457）、高亮代码块 div.highlight-(text|source)-<lang>（gfm L5-29）。
//   * 文本转义表 turndown.cjs.js:53（markdownEscapes）。
//   * 块元素清单 turndown.cjs.js:27、void 元素 L31、meaningfulWhenBlank L38、
//     blankRule L591-593、默认规则 L597-599、合并算法 join L754-763、收尾 L720-728。
//   * 深度守卫 fetch.ts:120/156-223（MAX_CONVERSION_DEPTH=512）：ExceedsConversionDepth
//     与原文逐分支一致（注释、raw-text、引号里的 '>'、只认同名闭合、malformed 只会多算）。
//
// 与原文的**有意偏差**（任务硬要求「绝不让原始 HTML 标签漏进模型结果」）：
//   * gfm 的 tables 规则对「含 code/list/heading/hr/blockquote 的表格」会**保留原始
//     HTML**（turndown-plugin-gfm.cjs.js:117-171 的 tableShouldBeHtml 分支，输出
//     <div class="joplin-table-wrapper">…outerHTML…</div>）。本实现改走
//     tableShouldBeSkipped 语义（单元格按段落顺序输出），绝不输出原始标签。
//   * 原版 turndown 的 keepReplacement（turndown.cjs.js:594-596）会把未匹配规则的节点
//     原样输出 outerHTML；这里默认规则始终只输出内容文本。
//   * 字符集解码不在本文件：调用方给已解码的 UTF-8 文本。

#include "dsh/tools/web_markdown.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace dsh::tools {
namespace {

// ------------------------------------------------------------------ 字符工具

bool IsAsciiDigit(char c) { return c >= '0' && c <= '9'; }

bool IsAsciiAlpha(char c) {
  return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
}

bool IsAsciiAlnum(char c) { return IsAsciiAlpha(c) || IsAsciiDigit(c); }

/// turndown/JS 里的 \s（HTML 常见空白，够覆盖标签边界与文本压缩）。
bool IsSpace(char c) {
  return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v';
}

std::string LowerAscii(std::string_view text) {
  std::string out(text);
  for (char& c : out) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  return out;
}

std::string TrimSpace(std::string_view text) {
  std::size_t begin = 0;
  while (begin < text.size() && IsSpace(text[begin])) ++begin;
  std::size_t end = text.size();
  while (end > begin && IsSpace(text[end - 1])) --end;
  return std::string(text.substr(begin, end - begin));
}

// ------------------------------------------------------------------ 实体解码
//
// domino（真实 DOM）会把 &amp; 之类解成字符；不漏解会把 "&amp;" 原样送给模型。
// 只解 HTML 命名实体子集 + 十进制/十六进制字符引用（覆盖网页正文实际出现的）。

void AppendUtf8(std::uint32_t code, std::string* out) {
  if (code <= 0x7F) {
    out->push_back(static_cast<char>(code));
  } else if (code <= 0x7FF) {
    out->push_back(static_cast<char>(0xC0 | (code >> 6)));
    out->push_back(static_cast<char>(0x80 | (code & 0x3F)));
  } else if (code <= 0xFFFF) {
    out->push_back(static_cast<char>(0xE0 | (code >> 12)));
    out->push_back(static_cast<char>(0x80 | ((code >> 6) & 0x3F)));
    out->push_back(static_cast<char>(0x80 | (code & 0x3F)));
  } else {
    out->push_back(static_cast<char>(0xF0 | (code >> 18)));
    out->push_back(static_cast<char>(0x80 | ((code >> 12) & 0x3F)));
    out->push_back(static_cast<char>(0x80 | ((code >> 6) & 0x3F)));
    out->push_back(static_cast<char>(0x80 | (code & 0x3F)));
  }
}

const char* kEntityNames[] = {
    "amp",    "lt",     "gt",     "quot",   "apos",   "nbsp",   "copy",   "reg",
    "hellip", "mdash",  "ndash",  "lsquo",  "rsquo",  "ldquo",  "rdquo",  "middot",
    "deg",    "times",  "laquo",  "raquo",  "bull",   "trade",  "euro",   "pound",
    "yen",    "sect",   "para",   "dagger", "permil", "prime",  "Prime",  "frac12"};
const std::uint32_t kEntityCodes[] = {
    0x26,   0x3C,   0x3E,   0x22,   0x27,   0xA0,   0xA9,   0xAE,
    0x2026, 0x2014, 0x2013, 0x2018, 0x2019, 0x201C, 0x201D, 0xB7,
    0xB0,   0xD7,   0xAB,   0xBB,   0x2022, 0x2122, 0x20AC, 0xA3,
    0xA5,   0xA7,   0xB6,   0x2020, 0x2030, 0x2032, 0x2033, 0xBD};

std::string DecodeEntities(std::string_view text) {
  std::string out;
  out.reserve(text.size());
  for (std::size_t i = 0; i < text.size();) {
    if (text[i] != '&') {
      out.push_back(text[i]);
      ++i;
      continue;
    }
    const std::size_t semi = text.find(';', i + 1);
    if (semi == std::string_view::npos || semi - i > 12) {
      out.push_back('&');
      ++i;
      continue;
    }
    const std::string body(text.substr(i + 1, semi - i - 1));
    bool handled = false;
    if (!body.empty() && body[0] == '#') {
      std::uint32_t code = 0;
      bool valid = body.size() > 1;
      if (body.size() > 2 && (body[1] == 'x' || body[1] == 'X')) {
        for (std::size_t k = 2; k < body.size() && valid; ++k) {
          const char c = body[k];
          int digit = -1;
          if (c >= '0' && c <= '9') digit = c - '0';
          else if (c >= 'a' && c <= 'f') digit = c - 'a' + 10;
          else if (c >= 'A' && c <= 'F') digit = c - 'A' + 10;
          else valid = false;
          if (valid) code = code * 16 + static_cast<std::uint32_t>(digit);
        }
      } else {
        for (std::size_t k = 1; k < body.size() && valid; ++k) {
          if (!IsAsciiDigit(body[k])) valid = false;
          else code = code * 10 + static_cast<std::uint32_t>(body[k] - '0');
        }
      }
      if (valid && code > 0 && code <= 0x10FFFF) {
        AppendUtf8(code, &out);
        handled = true;
      }
    } else {
      const std::size_t count = sizeof(kEntityNames) / sizeof(kEntityNames[0]);
      for (std::size_t k = 0; k < count; ++k) {
        if (body == kEntityNames[k]) {
          AppendUtf8(kEntityCodes[k], &out);
          handled = true;
          break;
        }
      }
    }
    if (handled) {
      i = semi + 1;
    } else {
      out.push_back('&');
      ++i;
    }
  }
  return out;
}

// ------------------------------------------------------------------ DOM
//
// 只保留转换需要的字段。turndown 规则里的 tag 名统一小写（turndown.cjs.js:310-313），
// 这里解析时就把元素名与属性名转小写。

struct Node;
using NodePtr = std::unique_ptr<Node>;

struct Node {
  bool text = false;
  std::string name;                                       ///< 元素：小写标签名
  std::string value;                                      ///< 文本：已解码内容
  std::vector<std::pair<std::string, std::string>> attrs;  ///< 名小写；值已解码
  std::vector<NodePtr> children;
  Node* parent = nullptr;

  const std::string* Attr(std::string_view key) const {
    for (const auto& kv : attrs) {
      if (kv.first == key) return &kv.second;
    }
    return nullptr;
  }
  std::string AttrOr(std::string_view key, const std::string& fallback) const {
    const std::string* value = Attr(key);
    return value == nullptr ? fallback : *value;
  }
};

bool InList(const std::string& name, const char* const* list, std::size_t size) {
  for (std::size_t i = 0; i < size; ++i) {
    if (name == list[i]) return true;
  }
  return false;
}

// turndown.cjs.js:31 voidElements。
const char* const kVoidElements[] = {
    "area", "base", "br", "col", "command", "embed", "hr", "img", "input",
    "keygen", "link", "meta", "param", "source", "track", "wbr"};
// fetch.ts:129 RAW_TEXT_ELEMENTS + textarea/title（HTML 解析里也是 raw text）。
const char* const kRawTextElements[] = {"script", "style", "noscript", "textarea", "title"};
// turndown.cjs.js:27 blockElements。
const char* const kBlockElements[] = {
    "address", "article", "aside", "audio", "blockquote", "body", "canvas", "center",
    "dd", "dir", "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer",
    "form", "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hgroup", "hr",
    "html", "isindex", "li", "main", "menu", "nav", "noframes", "noscript", "ol",
    "output", "p", "pre", "section", "table", "tbody", "td", "tfoot", "th", "thead",
    "tr", "ul"};
// turndown.cjs.js:38 meaningfulWhenBlankElements。
const char* const kMeaningfulWhenBlank[] = {"a", "table", "thead", "tbody", "tfoot",
                                            "th", "td", "iframe", "script", "audio", "video"};

bool IsVoidElement(const std::string& name) {
  return InList(name, kVoidElements, sizeof(kVoidElements) / sizeof(kVoidElements[0]));
}
bool IsRawTextElement(const std::string& name) {
  return InList(name, kRawTextElements, sizeof(kRawTextElements) / sizeof(kRawTextElements[0]));
}
bool IsBlockElement(const std::string& name) {
  return InList(name, kBlockElements, sizeof(kBlockElements) / sizeof(kBlockElements[0]));
}
bool IsMeaningfulWhenBlank(const std::string& name) {
  return InList(name, kMeaningfulWhenBlank,
                sizeof(kMeaningfulWhenBlank) / sizeof(kMeaningfulWhenBlank[0]));
}

/// 隐式闭合：<p>a<p>b 不能被解析成嵌套（HTML 解析器会先闭合前一个 p）。
bool ClosesOpenParagraph(const std::string& name) {
  static const char* const kBlockish[] = {
      "address", "article", "aside", "blockquote", "details", "div", "dl", "fieldset",
      "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6",
      "header", "hr", "main", "menu", "nav", "ol", "p", "pre", "section", "table", "ul"};
  return InList(name, kBlockish, sizeof(kBlockish) / sizeof(kBlockish[0]));
}

NodePtr MakeElement(const std::string& name) {
  NodePtr node(new Node());
  node->name = name;
  return node;
}

NodePtr MakeText(const std::string& value) {
  NodePtr node(new Node());
  node->text = true;
  node->value = value;
  return node;
}

/// 解析属性串；属性名统一小写（HTML 语义）。
void ParseAttributes(std::string_view source, Node* node) {
  std::size_t i = 0;
  while (i < source.size()) {
    while (i < source.size() && IsSpace(source[i])) ++i;
    if (i >= source.size()) break;
    const std::size_t name_start = i;
    while (i < source.size() && !IsSpace(source[i]) && source[i] != '=' && source[i] != '/' &&
           source[i] != '>') {
      ++i;
    }
    if (i == name_start) {
      ++i;
      continue;
    }
    std::string name = LowerAscii(source.substr(name_start, i - name_start));
    while (i < source.size() && IsSpace(source[i])) ++i;
    std::string value;
    if (i < source.size() && source[i] == '=') {
      ++i;
      while (i < source.size() && IsSpace(source[i])) ++i;
      if (i < source.size() && (source[i] == '"' || source[i] == '\'')) {
        const char quote = source[i++];
        const std::size_t begin = i;
        while (i < source.size() && source[i] != quote) ++i;
        value = DecodeEntities(source.substr(begin, i - begin));
        if (i < source.size()) ++i;
      } else {
        const std::size_t begin = i;
        while (i < source.size() && !IsSpace(source[i]) && source[i] != '>') ++i;
        value = DecodeEntities(source.substr(begin, i - begin));
      }
    }
    node->attrs.emplace_back(std::move(name), std::move(value));
  }
}

/// 容错的 HTML 词法解析：不追求与 parse5 完全一致的树，只保证
///   * 标签名/属性/实体正确；
///   * raw-text 元素的内容不被当成标签；
///   * 未闭合标签按栈收尾（病态嵌套由深度守卫单独拦，见 ExceedsConversionDepth）。
NodePtr ParseHtml(const std::string& html) {
  NodePtr root = MakeElement("x-turndown-root");
  std::vector<Node*> stack{root.get()};
  auto current = [&stack]() -> Node* { return stack.back(); };

  std::size_t i = 0;
  while (i < html.size()) {
    if (html[i] != '<') {
      const std::size_t next = html.find('<', i);
      const std::size_t end = (next == std::string::npos) ? html.size() : next;
      NodePtr text = MakeText(DecodeEntities(std::string_view(html).substr(i, end - i)));
      text->parent = current();
      current()->children.push_back(std::move(text));
      i = end;
      continue;
    }
    if (html.compare(i, 4, "<!--") == 0) {
      const std::size_t end = html.find("-->", i + 4);
      i = (end == std::string::npos) ? html.size() : end + 3;
      continue;
    }
    if (i + 1 < html.size() && (html[i + 1] == '!' || html[i + 1] == '?')) {
      const std::size_t end = html.find('>', i + 2);
      i = (end == std::string::npos) ? html.size() : end + 1;
      continue;
    }
    const bool closing = (i + 1 < html.size() && html[i + 1] == '/');
    std::size_t cursor = i + (closing ? 2 : 1);
    const std::size_t name_start = cursor;
    while (cursor < html.size() &&
           (IsAsciiAlnum(html[cursor]) || html[cursor] == '-' || html[cursor] == ':')) {
      ++cursor;
    }
    if (cursor == name_start || !IsAsciiAlpha(html[name_start])) {
      NodePtr text = MakeText("<");
      text->parent = current();
      current()->children.push_back(std::move(text));
      i += 1;
      continue;
    }
    const std::string name =
        LowerAscii(std::string_view(html).substr(name_start, cursor - name_start));
    char quote = 0;
    bool self_closing = false;
    while (cursor < html.size()) {
      const char c = html[cursor];
      if (quote != 0) {
        if (c == quote) quote = 0;
      } else if (c == '"' || c == '\'') {
        quote = c;
      } else if (c == '>') {
        std::size_t k = cursor;
        while (k > 0 && IsSpace(html[k - 1])) --k;
        self_closing = (k > 0 && html[k - 1] == '/');
        break;
      }
      ++cursor;
    }
    if (cursor >= html.size()) break;  // 没有闭合 '>'：丢掉残尾（浏览器也会截断）
    const std::string attr_text =
        html.substr(name_start + name.size(), cursor - name_start - name.size());
    i = cursor + 1;

    if (closing) {
      for (std::size_t s = stack.size(); s > 1; --s) {
        if (stack[s - 1]->name == name) {
          stack.resize(s - 1);
          break;
        }
      }
      continue;
    }
    if (name == "li" && current()->name == "li") stack.pop_back();
    if ((name == "td" || name == "th") && (current()->name == "td" || current()->name == "th")) {
      stack.pop_back();
    }
    if (name == "tr" && current()->name == "tr") stack.pop_back();
    if (ClosesOpenParagraph(name) && current()->name == "p") stack.pop_back();

    NodePtr element = MakeElement(name);
    ParseAttributes(attr_text, element.get());
    element->parent = current();
    Node* element_raw = element.get();
    current()->children.push_back(std::move(element));
    if (IsVoidElement(name) || self_closing) continue;
    stack.push_back(element_raw);
    if (IsRawTextElement(name)) {
      const std::string close_tag = "</" + name;
      std::size_t end = std::string::npos;
      std::size_t candidate = i;
      for (;;) {
        candidate = html.find(close_tag, candidate);
        if (candidate == std::string::npos) break;
        const std::size_t after = candidate + close_tag.size();
        const bool boundary = after >= html.size() || html[after] == '>' ||
                              html[after] == '/' || IsSpace(html[after]);
        if (boundary) {
          end = candidate;
          break;
        }
        candidate += close_tag.size();
      }
      if (end == std::string::npos) {
        NodePtr text = MakeText(DecodeEntities(std::string_view(html).substr(i)));
        text->parent = element_raw;
        element_raw->children.push_back(std::move(text));
        i = html.size();
        break;
      }
      if (end > i) {
        NodePtr text = MakeText(DecodeEntities(std::string_view(html).substr(i, end - i)));
        text->parent = element_raw;
        element_raw->children.push_back(std::move(text));
      }
      const std::size_t gt = html.find('>', end);
      i = (gt == std::string::npos) ? html.size() : gt + 1;
      stack.pop_back();
    }
  }
  return root;
}

// ------------------------------------------------------------------ 文本工具

std::string TrimLeadingNewlines(const std::string& text) {
  std::size_t begin = 0;
  while (begin < text.size() && text[begin] == '\n') ++begin;
  return text.substr(begin);
}

std::string TrimTrailingNewlines(const std::string& text) {
  std::size_t end = text.size();
  while (end > 0 && text[end - 1] == '\n') --end;
  return text.substr(0, end);
}

std::string TrimNewlines(const std::string& text) {
  return TrimTrailingNewlines(TrimLeadingNewlines(text));
}

/// 递归取 textContent（turndown 的 node.textContent）。
std::string TextContent(const Node& node) {
  if (node.text) return node.value;
  std::string out;
  for (const NodePtr& child : node.children) out += TextContent(*child);
  return out;
}

bool IsWhitespaceOnly(std::string_view text) {
  for (const char c : text) {
    if (!IsSpace(c)) return false;
  }
  return true;
}

/// turndown.cjs.js:348-410 collapseWhitespace 的等价物：文本节点内的空白折叠成单个
/// 空格，丢掉块边界后的前导空格与元素末尾空格（pre 内部不折叠）。
void CollapseWhitespace(Node* element) {
  if (element->text || element->name == "pre") return;
  bool previous_tail_present = false;
  char previous_tail_last = '\0';
  bool previous_is_block = true;
  for (NodePtr& child : element->children) {
    if (child->text) {
      std::string collapsed;
      for (std::size_t i = 0; i < child->value.size();) {
        if (IsSpace(child->value[i])) {
          while (i < child->value.size() && IsSpace(child->value[i])) ++i;
          collapsed.push_back(' ');
          continue;
        }
        collapsed.push_back(child->value[i]);
        ++i;
      }
      if (!collapsed.empty() && collapsed.front() == ' ') {
        const bool drop =
            previous_is_block || (previous_tail_present && previous_tail_last == ' ');
        if (drop) collapsed.erase(collapsed.begin());
      }
      if (!collapsed.empty()) {
        previous_tail_present = true;
        previous_tail_last = collapsed.back();
        child->value = std::move(collapsed);
      } else {
        previous_tail_present = false;
        child->value.clear();
      }
      previous_is_block = false;
      continue;
    }
    CollapseWhitespace(child.get());
    previous_is_block = IsBlockElement(child->name) || child->name == "br";
    previous_tail_present = false;
  }
}

/// turndown.cjs.js:53 的 markdownEscapes，顺序敏感，逐条照抄。
std::string EscapeMarkdown(const std::string& text) {
  std::string out;
  out.reserve(text.size() + 8);
  auto at_line_start = [&text](std::size_t i) { return i == 0 || text[i - 1] == '\n'; };
  for (std::size_t i = 0; i < text.size(); ++i) {
    const char c = text[i];
    if (c == '\\') { out += "\\\\"; continue; }
    if (c == '`') { out += "\\`"; continue; }
    if (c == '*') { out += "\\*"; continue; }
    if (c == '[') { out += "\\["; continue; }
    if (c == ']') { out += "\\]"; continue; }
    if (c == '_') { out += "\\_"; continue; }
    if (c == '-' && at_line_start(i)) { out += "\\-"; continue; }
    if (c == '+' && at_line_start(i) && i + 1 < text.size() && text[i + 1] == ' ') {
      out += "\\+ ";
      ++i;
      continue;
    }
    if (c == '=' && at_line_start(i)) {
      std::size_t run = 0;
      while (i + run < text.size() && text[i + run] == '=') ++run;
      out += "\\";
      out.append(run, '=');
      i += run - 1;
      continue;
    }
    if (c == '#' && at_line_start(i)) {
      std::size_t run = 0;
      while (i + run < text.size() && text[i + run] == '#' && run < 6) ++run;
      if (i + run < text.size() && text[i + run] == ' ') {
        out += "\\";
        out.append(run, '#');
        out += " ";
        i += run;
        continue;
      }
    }
    if (c == '~' && at_line_start(i)) {
      std::size_t run = 0;
      while (i + run < text.size() && text[i + run] == '~') ++run;
      if (run >= 3) {
        out += "\\";
        out.append(run, '~');
        i += run - 1;
        continue;
      }
    }
    if (c == '>' && at_line_start(i)) { out += "\\>"; continue; }
    if (c == '.' && i > 0 && IsAsciiDigit(text[i - 1])) {
      std::size_t begin = i;
      while (begin > 0 && IsAsciiDigit(text[begin - 1])) --begin;
      if ((begin == 0 || text[begin - 1] == '\n') && i + 1 < text.size() && text[i + 1] == ' ') {
        out += "\\.";
        continue;
      }
    }
    out.push_back(c);
  }
  return out;
}

/// turndown.cjs.js:754-763 join：两段之间最多两个换行，且只保留一个分隔符。
void Join(std::vector<std::string>* out, const std::string& replacement) {
  std::string tail;
  if (!out->empty()) {
    tail = out->back();
    out->pop_back();
  }
  const std::string s1 = TrimTrailingNewlines(tail);
  const std::string s2 = TrimLeadingNewlines(replacement);
  const std::size_t nls = std::max(tail.size() - s1.size(), replacement.size() - s2.size());
  const std::size_t take = std::min<std::size_t>(nls, 2);
  const std::string separator = std::string("\n\n").substr(0, take);
  if (!s1.empty()) out->push_back(s1);
  if (!separator.empty()) out->push_back(separator);
  if (!s2.empty()) out->push_back(s2);
}

/// turndown.cjs.js:242-251 cleanAttribute / escapeLinkDestination / escapeLinkTitle。
std::string CleanAttribute(const std::string& value) {
  std::string out;
  bool previous_newline = false;
  for (const char c : value) {
    if (c == '\n') {
      if (!previous_newline) out.push_back('\n');
      previous_newline = true;
    } else {
      previous_newline = false;
      out.push_back(c);
    }
  }
  return out;
}

std::string EscapeLinkDestination(const std::string& destination) {
  std::string escaped;
  for (const char c : destination) {
    if (c == '<' || c == '>' || c == '(' || c == ')') escaped.push_back('\\');
    escaped.push_back(c);
  }
  if (escaped.find(' ') != std::string::npos) return "<" + escaped + ">";
  return escaped;
}

std::string EscapeLinkTitle(const std::string& title) {
  std::string out;
  for (const char c : title) {
    if (c == '"') out.push_back('\\');
    out.push_back(c);
  }
  return out;
}

/// 取一个元素的所有 tr（HTMLTableElement.rows 的文档顺序：thead → tbody → tfoot）。
void CollectRows(const Node& node, std::vector<const Node*>* rows) {
  for (const NodePtr& child : node.children) {
    if (child->text) continue;
    if (child->name == "tr") {
      rows->push_back(child.get());
    } else if (child->name == "thead" || child->name == "tbody" || child->name == "tfoot") {
      CollectRows(*child, rows);
    }
  }
}

/// 行的单元格（th/td，文档顺序）。
std::vector<const Node*> RowCells(const Node& row) {
  std::vector<const Node*> cells;
  for (const NodePtr& child : row.children) {
    if (child->text) continue;
    if (child->name == "td" || child->name == "th") cells.push_back(child.get());
  }
  return cells;
}

/// 子树里是否有 TABLE（gfm L231-240 nodeContainsTable）。
bool ContainsTable(const Node& node) {
  for (const NodePtr& child : node.children) {
    if (child->text) continue;
    if (child->name == "table") return true;
    if (ContainsTable(*child)) return true;
  }
  return false;
}

/// gfm L380-386 tableShouldBeSkipped。
bool TableShouldBeSkipped(const Node& table) {
  std::vector<const Node*> rows;
  CollectRows(table, &rows);
  if (rows.empty()) return true;
  if (rows.size() == 1) {
    const std::vector<const Node*> cells = RowCells(*rows.front());
    if (cells.size() <= 1) return true;
  }
  return ContainsTable(table);
}

/// gfm L414-423 tableColCount。
std::size_t TableColumnCount(const Node& table) {
  std::vector<const Node*> rows;
  CollectRows(table, &rows);
  std::size_t max_columns = 0;
  for (const Node* row : rows) {
    const std::size_t count = RowCells(*row).size();
    if (count > max_columns) max_columns = count;
  }
  return max_columns;
}

/// 一个单元格的 align：align 属性优先，其次 style="text-align:…"（fetch.ts:67-74）。
std::string CellAlignment(const Node& cell) {
  std::string alignment = LowerAscii(cell.AttrOr("align", ""));
  if (!alignment.empty()) return alignment;
  const std::string style = LowerAscii(cell.AttrOr("style", ""));
  const std::size_t at = style.find("text-align");
  if (at == std::string::npos) return std::string();
  const std::size_t colon = style.find(':', at);
  if (colon == std::string::npos) return std::string();
  const std::size_t semi = style.find(';', colon);
  return TrimSpace(style.substr(colon + 1, semi == std::string::npos ? std::string::npos
                                                                    : semi - colon - 1));
}

/// fetch.ts:67-74 tableBorder。
std::string TableBorderForAlignment(const std::string& alignment) {
  if (alignment == "left") return ":---";
  if (alignment == "right") return "---:";
  if (alignment == "center") return ":---:";
  return "---";
}

/// gfm L53-87 getColumnAlignment：逐行按该列单元格的 align 投票，票高者胜
/// （票数相同取先到者；空串是合法选项）。
std::string ColumnAlignment(const Node& table, std::size_t column) {
  const char* const kChoices[4] = {"left", "right", "center", ""};
  int counts[4] = {0, 0, 0, 0};
  std::string winner;
  std::vector<const Node*> rows;
  CollectRows(table, &rows);
  for (const Node* row : rows) {
    const std::vector<const Node*> cells = RowCells(*row);
    if (column >= cells.size()) continue;
    const std::string alignment = CellAlignment(*cells[column]);
    int slot = 3;
    for (int k = 0; k < 3; ++k) {
      if (alignment == kChoices[k]) slot = k;
    }
    ++counts[slot];
    int winner_slot = 3;
    for (int k = 0; k < 3; ++k) {
      if (winner == kChoices[k]) winner_slot = k;
    }
    if (counts[slot] > counts[winner_slot]) winner = kChoices[slot];
  }
  return winner;
}

/// fetch.ts:51-56 renderTableCell（不展开 colspan；见 fetch.ts:76-85 的规则说明）。
std::string RenderTableCell(const std::string& content, std::size_t index) {
  std::string escaped = TrimSpace(content);
  std::string with_breaks;
  for (std::size_t i = 0; i < escaped.size();) {
    if (escaped[i] == '\n' && i + 1 < escaped.size() && escaped[i + 1] == '\r') {
      with_breaks += "<br>";
      i += 2;
      continue;
    }
    if (escaped[i] == '\n') {
      with_breaks += "<br>";
      ++i;
      continue;
    }
    with_breaks.push_back(escaped[i]);
    ++i;
  }
  std::string piped;
  for (std::size_t i = 0; i < with_breaks.size();) {
    if (with_breaks[i] == '|') {
      while (i < with_breaks.size() && with_breaks[i] == '|') ++i;
      piped += "\\|";
      continue;
    }
    piped.push_back(with_breaks[i]);
    ++i;
  }
  while (piped.size() < 3) piped.push_back(' ');
  return (index == 0 ? "| " : " ") + piped + " |";
}

/// fetch.ts:58-65 isTableHeadingRow。
bool IsTableHeadingRow(const Node& row) {
  if (row.parent == nullptr) return false;
  const Node& section = *row.parent;
  bool heading = (section.name == "thead");
  if (!heading && section.name == "table") {
    std::vector<const Node*> rows;
    CollectRows(section, &rows);
    heading = !rows.empty() && rows.front() == &row;
  }
  if (!heading) return false;
  for (const NodePtr& child : row.children) {
    if (child->text) continue;
    if (child->name != "th") return false;
  }
  return true;
}

// ------------------------------------------------------------------ 转换器
//
// 规则优先级严格照 turndown 的 rules.add 语义（unshift，后加的先命中）：
//   tableRowWithoutSpanExpansion > tableCellWithoutSpanExpansion >
//   removeNonVisibleContent > taskListItems > tableSection > tableColgroup >
//   tableCaption > table > tableRow(gfm) > tableCell(gfm) > strikethrough >
//   highlightedCodeBlock > image > code > strong > emphasis > referenceLink >
//   inlineLink > horizontalRule > fencedCodeBlock > indentedCodeBlock > listItem >
//   list > blockquote > heading > lineBreak > paragraph。
class Converter {
 public:
  std::string Convert(const Node& root) { return TrimDocument(RenderChildren(root)); }

 private:
  static std::string TrimDocument(const std::string& text) {
    // turndown.cjs.js:727 postProcess 的收尾：去前导 \t\r\n，去末尾空白。
    std::size_t begin = 0;
    while (begin < text.size() &&
           (text[begin] == '\t' || text[begin] == '\r' || text[begin] == '\n')) {
      ++begin;
    }
    std::size_t end = text.size();
    while (end > begin && IsSpace(text[end - 1])) --end;
    return text.substr(begin, end - begin);
  }

  /// turndown.cjs.js:697-710 process()：对 childNodes 逐个生成 replacement 再 join。
  std::string RenderChildren(const Node& node) {
    std::vector<std::string> out;
    for (const NodePtr& child : node.children) {
      if (child->text) {
        if (child->value.empty()) continue;
        Join(&out, InsideCode(*child) ? child->value : EscapeMarkdown(child->value));
        continue;
      }
      Join(&out, RenderElement(*child));
    }
    std::string joined;
    for (const std::string& piece : out) joined += piece;
    return joined;
  }

  /// turndown.cjs.js:738-744 replacementForNode：内容 + 两侧保留的空白。
  std::string RenderElement(const Node& node) {
    if (IsBlank(node)) {
      // turndown.cjs.js:591-593 blankReplacement。
      return IsBlockElement(node.name) ? "\n\n" : "";
    }
    const std::string content = RenderChildren(node);
    std::string leading;
    std::string trailing;
    FlankingWhitespace(node, &leading, &trailing);
    std::string body = content;
    if (!leading.empty() || !trailing.empty()) body = TrimSpace(body);
    return leading + Replacement(node, content, body) + trailing;
  }

  static bool InsideCode(const Node& node) {
    for (const Node* parent = node.parent; parent != nullptr; parent = parent->parent) {
      if (parent->name == "code" || parent->name == "pre") return true;
    }
    return false;
  }

  static bool IsBlank(const Node& node) {
    if (IsVoidElement(node.name) || IsMeaningfulWhenBlank(node.name)) return false;
    if (!IsWhitespaceOnly(TextContent(node))) return false;
    // hasVoid / hasMeaningfulWhenBlank。
    std::vector<const Node*> pending;
    for (const NodePtr& child : node.children) pending.push_back(child.get());
    while (!pending.empty()) {
      const Node* current = pending.back();
      pending.pop_back();
      if (IsVoidElement(current->name) || IsMeaningfulWhenBlank(current->name)) return false;
      for (const NodePtr& child : current->children) pending.push_back(child.get());
    }
    return true;
  }

  /// turndown.cjs.js:516-573 flankingWhitespace（配 collapseWhitespace 的近似同语义）。
  static void FlankingWhitespace(const Node& node, std::string* leading,
                                 std::string* trailing) {
    if (IsBlockElement(node.name)) return;
    const std::string text = TextContent(node);
    std::size_t head = 0;
    while (head < text.size() && IsSpace(text[head])) ++head;
    std::size_t tail = text.size();
    while (tail > head && IsSpace(text[tail - 1])) --tail;
    std::string lead = text.substr(0, head);
    std::string trail = text.substr(tail);
    if (!lead.empty() && FlankedByWhitespace(true, node)) lead.clear();
    if (!trail.empty() && FlankedByWhitespace(false, node)) trail.clear();
    *leading = std::move(lead);
    *trailing = std::move(trail);
  }

  static bool FlankedByWhitespace(bool left, const Node& node) {
    if (node.parent == nullptr) return false;
    const std::vector<NodePtr>& siblings = node.parent->children;
    std::size_t index = siblings.size();
    for (std::size_t i = 0; i < siblings.size(); ++i) {
      if (siblings[i].get() == &node) { index = i; break; }
    }
    if (index == siblings.size()) return false;
    const Node* sibling = nullptr;
    if (left) {
      if (index == 0) return false;
      sibling = siblings[index - 1].get();
    } else {
      if (index + 1 >= siblings.size()) return false;
      sibling = siblings[index + 1].get();
    }
    if (sibling->text) {
      if (sibling->value.empty()) return false;
      return left ? IsSpace(sibling->value.back()) : IsSpace(sibling->value.front());
    }
    if (IsBlockElement(sibling->name)) return false;
    const std::string text = TextContent(*sibling);
    if (text.empty()) return false;
    return left ? IsSpace(text.back()) : IsSpace(text.front());
  }

  static bool HasAttr(const Node& node, std::string_view key) { return node.Attr(key) != nullptr; }

  /// fetch.ts:31-49 的 removeNonVisibleContent 过滤器。
  static bool RemovedByNonVisibleRule(const Node& node) {
    static const char* const kRemoved[] = {"script", "style", "noscript", "template",
                                           "iframe", "object", "embed"};
    if (InList(node.name, kRemoved, sizeof(kRemoved) / sizeof(kRemoved[0]))) return true;
    if (HasAttr(node, "hidden")) return true;
    if (LowerAscii(node.AttrOr("aria-hidden", "")) == "true") return true;
    if (node.name == "input" && LowerAscii(node.AttrOr("type", "")) == "hidden") return true;
    const std::string style = LowerAscii(node.AttrOr("style", ""));
    std::size_t start = 0;
    for (;;) {
      const std::size_t semi = style.find(';', start);
      const std::string declaration =
          style.substr(start, semi == std::string::npos ? std::string::npos : semi - start);
      const std::size_t colon = declaration.find(':');
      if (colon != std::string::npos) {
        const std::string property = TrimSpace(declaration.substr(0, colon));
        std::string value = TrimSpace(declaration.substr(colon + 1));
        const std::size_t important = value.find("!important");
        if (important != std::string::npos) value = TrimSpace(value.substr(0, important));
        if ((property == "display" && value == "none") ||
            (property == "visibility" && (value == "hidden" || value == "collapse"))) {
          return true;
        }
      }
      if (semi == std::string::npos) break;
      start = semi + 1;
    }
    return false;
  }

  /// gfm L436-457 taskListItems 的过滤器。
  static bool IsTaskCheckbox(const Node& node) {
    const std::string type = LowerAscii(node.AttrOr("type", ""));
    const std::string role = LowerAscii(node.AttrOr("role", ""));
    if (type != "checkbox" && role != "checkbox") return false;
    if (node.parent == nullptr) return false;
    if (node.parent->name == "li") return true;
    const Node* parent = node.parent;
    if ((parent->name == "label" || parent->name == "span") && parent->parent != nullptr) {
      return parent->parent->name == "li";
    }
    return false;
  }

  /// gfm L7-29 highlightedCodeBlock 的过滤器。
  static bool IsHighlightedCodeBlock(const Node& node) {
    const std::string cls = node.AttrOr("class", "");
    if (cls.find("highlight-text-") == std::string::npos &&
        cls.find("highlight-source-") == std::string::npos) {
      return false;
    }
    return !node.children.empty() && !node.children.front()->text &&
           node.children.front()->name == "pre";
  }

  static std::string HighlightLanguage(const std::string& cls) {
    const char* const kPrefixes[2] = {"highlight-text-", "highlight-source-"};
    for (const char* prefix : kPrefixes) {
      const std::size_t at = cls.find(prefix);
      if (at == std::string::npos) continue;
      std::size_t cursor = at + std::string(prefix).size();
      std::string language;
      while (cursor < cls.size() &&
             ((cls[cursor] >= 'a' && cls[cursor] <= 'z') || IsAsciiDigit(cls[cursor]))) {
        language.push_back(cls[cursor]);
        ++cursor;
      }
      return language;
    }
    return std::string();
  }

  static std::size_t CellIndex(const Node& node) {
    if (node.parent == nullptr) return 0;
    std::size_t index = 0;
    for (const NodePtr& sibling : node.parent->children) {
      if (sibling.get() == &node) return index;
      ++index;
    }
    return 0;
  }

  /// fetch.ts:86-95 tableRowWithoutSpanExpansion。
  static std::string TableRow(const Node& row, const std::string& content) {
    std::string border;
    if (IsTableHeadingRow(row)) {
      std::size_t index = 0;
      for (const NodePtr& cell : row.children) {
        if (cell->text) continue;
        border += RenderTableCell(TableBorderForAlignment(CellAlignment(*cell)), index);
        ++index;
      }
    }
    return "\n" + content + (border.empty() ? std::string() : "\n" + border);
  }

  /// gfm L117-171 的 table 规则（只保留 skipped 分支；见文件头的有意偏差）。
  static std::string Table(const Node& table, const std::string& content) {
    if (TableShouldBeSkipped(table)) return content;
    std::string flattened = content;
    for (std::size_t i = 0; i + 1 < flattened.size();) {
      if (flattened[i] == '\n' && flattened[i + 1] == '\n') {
        flattened.erase(i, 1);
        continue;
      }
      ++i;
    }
    std::string second_line;
    {
      const std::string trimmed = TrimSpace(flattened);
      const std::size_t first = trimmed.find('\n');
      if (first != std::string::npos) {
        const std::size_t next = trimmed.find('\n', first + 1);
        second_line = trimmed.substr(first + 1, next == std::string::npos ? std::string::npos
                                                                         : next - first - 1);
      }
    }
    // gfm L153 的 /\| :?---/：第二行是否已经是分隔行。
    bool second_line_is_divider = false;
    for (std::size_t i = 0; i + 3 < second_line.size(); ++i) {
      if (second_line[i] != '|') continue;
      std::size_t cursor = i + 1;
      if (cursor < second_line.size() && second_line[cursor] == ' ') ++cursor;
      if (cursor < second_line.size() && second_line[cursor] == ':') ++cursor;
      if (second_line.compare(cursor, 3, "---") == 0) {
        second_line_is_divider = true;
        break;
      }
    }
    const std::size_t column_count = TableColumnCount(table);
    std::string empty_header;
    if (column_count > 0 && !second_line_is_divider) {
      empty_header = "|";
      for (std::size_t i = 0; i < column_count; ++i) empty_header += "     |";
      empty_header += "\n|";
      for (std::size_t column = 0; column < column_count; ++column) {
        empty_header += " " + TableBorderForAlignment(ColumnAlignment(table, column)) + " |";
      }
    }
    std::string table_content = empty_header + flattened;
    std::size_t begin = 0;
    while (begin < table_content.size() && IsSpace(table_content[begin])) ++begin;
    table_content = table_content.substr(begin);
    // gfm L164-168：caption 文本前置。
    std::string caption;
    for (const NodePtr& child : table.children) {
      if (!child->text && child->name == "caption") {
        caption = TextContent(*child);
        break;
      }
    }
    const std::string caption_prefix = TrimSpace(caption).empty() ? std::string()
                                                                 : TrimSpace(caption) + "\n\n";
    return "\n\n" + caption_prefix + table_content + "\n\n";
  }

  /// turndown.cjs.js:103-118 listItem。
  static std::string ListItem(const Node& node, const std::string& content) {
    std::string prefix = "-   ";
    if (node.parent != nullptr && node.parent->name == "ol") {
      int start_value = 0;
      const std::string* start_attr = node.parent->Attr("start");
      if (start_attr != nullptr && !start_attr->empty()) {
        start_value = std::atoi(start_attr->c_str());
      }
      std::size_t index = 0;
      for (const NodePtr& sibling : node.parent->children) {
        if (sibling.get() == &node) break;
        if (!sibling->text) ++index;
      }
      prefix = std::to_string(start_value > 0 ? start_value + static_cast<int>(index)
                                              : static_cast<int>(index) + 1) +
               ".  ";
    }
    const bool is_paragraph = !content.empty() && content.back() == '\n';
    std::string body = TrimNewlines(content);
    if (is_paragraph) body += "\n";
    std::string indented;
    for (std::size_t i = 0; i < body.size(); ++i) {
      if (i > 0 && body[i - 1] == '\n') indented.append(prefix.size(), ' ');
      indented.push_back(body[i]);
    }
    std::string out = prefix + indented;
    if (HasNextSibling(node)) out += "\n";
    return out;
  }

  static bool HasNextSibling(const Node& node) {
    if (node.parent == nullptr) return false;
    const std::vector<NodePtr>& siblings = node.parent->children;
    for (std::size_t i = 0; i < siblings.size(); ++i) {
      if (siblings[i].get() == &node) return i + 1 < siblings.size();
    }
    return false;
  }

  /// 渲染一个元素的替换文本（规则优先级见类前注释）。
  static std::string Replacement(const Node& node, const std::string& content,
                                 const std::string& trimmed) {
    const std::string& name = node.name;

    if (name == "tr") return TableRow(node, content);
    if (name == "th" || name == "td") return RenderTableCell(trimmed, CellIndex(node));
    if (RemovedByNonVisibleRule(node)) return "";
    if (name == "input" && IsTaskCheckbox(node)) {
      const std::string type = LowerAscii(node.AttrOr("type", ""));
      const bool checked = (type == "checkbox")
                               ? HasAttr(node, "checked")
                               : node.AttrOr("aria-checked", "") == "true";
      return checked ? "[x] " : "[ ] ";
    }
    if (name == "thead" || name == "tbody" || name == "tfoot") return content;
    if (name == "caption" || name == "colgroup" || name == "col") return "";
    if (name == "table") return Table(node, content);
    if (name == "del" || name == "s" || name == "strike") return "~~" + content + "~~";
    if (name == "div" && IsHighlightedCodeBlock(node)) {
      const std::string code = TextContent(*node.children.front());
      return "\n\n" + std::string("```") + HighlightLanguage(node.AttrOr("class", "")) +
             "\n" + code + "\n" + std::string("```") + "\n\n";
    }
    if (name == "p") return "\n\n" + content + "\n\n";
    if (name == "br") return "  \n";  // turndown.cjs.js:69 的 options.br 默认 '  '
    if (name.size() == 2 && name[0] == 'h' && name[1] >= '1' && name[1] <= '6') {
      const int level = name[1] - '0';
      return "\n\n" + std::string(static_cast<std::size_t>(level), '#') + " " + content +
             "\n\n";
    }
    if (name == "blockquote") {
      const std::string inner = TrimNewlines(content);
      std::string prefixed;
      for (std::size_t i = 0; i < inner.size(); ++i) {
        if (i == 0 || inner[i - 1] == '\n') prefixed += "> ";
        prefixed.push_back(inner[i]);
      }
      return "\n\n" + prefixed + "\n\n";
    }
    if (name == "ul" || name == "ol") {
      const bool nested_last =
          node.parent != nullptr && node.parent->name == "li" &&
          !node.parent->children.empty() && node.parent->children.back().get() == &node;
      return nested_last ? "\n" + content : "\n\n" + content + "\n\n";
    }
    if (name == "li") return ListItem(node, content);
    if (name == "pre") {
      const Node* first = node.children.empty() ? nullptr : node.children.front().get();
      if (first != nullptr && !first->text && first->name == "code") {
        const std::string cls = first->AttrOr("class", "");
        std::string language;
        const std::size_t marker = cls.find("language-");
        if (marker != std::string::npos) {
          std::size_t end = marker + 9;
          while (end < cls.size() && !IsSpace(cls[end])) ++end;
          language = cls.substr(marker + 9, end - (marker + 9));
        }
        std::string code = TextContent(*first);
        // fence 长度：代码里已有的围栏串不能把围栏截断（turndown.cjs.js:136-144）。
        std::size_t fence_size = 3;
        for (std::size_t i = 0; i < code.size();) {
          if (code[i] != '`') { ++i; continue; }
          std::size_t run = 0;
          while (i + run < code.size() && code[i + run] == '`') ++run;
          if (run >= fence_size) fence_size = run + 1;
          i += run;
        }
        const std::string fence(static_cast<std::size_t>(fence_size), '`');
        if (!code.empty() && code.back() == '\n') code.pop_back();
        return "\n\n" + fence + language + "\n" + code + "\n" + fence + "\n\n";
      }
      return "\n\n" + content + "\n\n";
    }
    if (name == "code") {
      if (content.empty()) return "";
      std::string text = content;
      for (std::size_t i = 0; i < text.size();) {
        if (text[i] == '\r' || text[i] == '\n') {
          text[i] = ' ';
          ++i;
          continue;
        }
        ++i;
      }
      const bool extra_space = text.front() == '`' || text.back() == '`' ||
                               (text.size() > 1 && text.front() == ' ' && text.back() == ' ');
      std::string delimiter = "`";
      for (;;) {
        if (text.find(delimiter) == std::string::npos) break;
        delimiter += "`";
      }
      const std::string pad = extra_space ? " " : "";
      return delimiter + pad + text + pad + delimiter;
    }
    if (name == "hr") return "\n\n* * *\n\n";
    if (name == "a") {
      const std::string* href = node.Attr("href");
      if (href != nullptr && !href->empty()) {
        const std::string title = EscapeLinkTitle(CleanAttribute(node.AttrOr("title", "")));
        const std::string title_part = title.empty() ? std::string() : " \"" + title + "\"";
        return "[" + content + "](" + EscapeLinkDestination(*href) + title_part + ")";
      }
      return content;
    }
    if (name == "em" || name == "i") {
      if (TrimSpace(content).empty()) return "";
      return "_" + content + "_";
    }
    if (name == "strong" || name == "b") {
      if (TrimSpace(content).empty()) return "";
      return "**" + content + "**";
    }
    if (name == "img") {
      const std::string src = node.AttrOr("src", "");
      if (src.empty()) return "";
      const std::string alt = EscapeMarkdown(CleanAttribute(node.AttrOr("alt", "")));
      const std::string title = CleanAttribute(node.AttrOr("title", ""));
      const std::string title_part =
          title.empty() ? std::string() : " \"" + EscapeLinkTitle(title) + "\"";
      return "![" + alt + "](" + EscapeLinkDestination(src) + title_part + ")";
    }
    // 默认规则（turndown.cjs.js:597-599 defaultReplacement）。
    if (IsBlockElement(name)) return "\n\n" + content + "\n\n";
    return content;
  }
};

}  // namespace

bool ExceedsConversionDepth(const std::string& html) {
  // 与 fetch.ts:156-223 逐分支一致：忽略注释里的闭合标签、跳过 raw-text 正文、
  // 尊重引号里的 '>'、只接受与当前元素同名的闭合标签；病态输入只会多算嵌套。
  const std::string lower = LowerAscii(html);
  std::vector<std::string> open_elements;
  std::size_t offset = 0;
  bool in_comment = false;
  while (offset < html.size()) {
    const std::size_t start = html.find('<', offset);
    if (in_comment) {
      const std::size_t end = html.find("-->", offset);
      if (end != std::string::npos && (start == std::string::npos || end < start)) {
        in_comment = false;
        offset = end + 3;
        continue;
      }
    }
    if (start == std::string::npos) break;
    if (!in_comment && html.compare(start, 4, "<!--") == 0) {
      in_comment = true;
      offset = start + 4;
      continue;
    }
    std::size_t cursor = start + 1;
    const bool closing = (cursor < html.size() && html[cursor] == '/');
    if (closing) ++cursor;
    const std::size_t name_start = cursor;
    while (cursor < html.size() && (IsAsciiAlnum(html[cursor]) || html[cursor] == '-')) ++cursor;
    if (cursor == name_start || !IsAsciiAlpha(html[name_start])) {
      offset = start + 1;
      continue;
    }
    const std::string name = lower.substr(name_start, cursor - name_start);
    char quote = 0;
    while (cursor < html.size()) {
      const char c = html[cursor];
      ++cursor;
      if (quote != 0) {
        if (c == quote) quote = 0;
      } else if (c == '"' || c == '\'') {
        quote = c;
      } else if (c == '>') {
        break;
      }
    }
    if (cursor == 0 || html[cursor - 1] != '>') break;
    if (closing) {
      if (!in_comment && !open_elements.empty() && open_elements.back() == name) {
        open_elements.pop_back();
      }
    } else {
      std::size_t last = cursor - 2;
      while (last > 0 && IsSpace(html[last])) --last;
      if (!IsVoidElement(name) && html[last] != '/') {
        open_elements.push_back(name);
        if (open_elements.size() > kMaxConversionDepth) return true;
        if (!in_comment && IsRawTextElement(name)) {
          const std::string prefix = "</" + name;
          std::size_t candidate = lower.find(prefix, cursor);
          std::size_t end = std::string::npos;
          while (candidate != std::string::npos) {
            const std::size_t after = candidate + prefix.size();
            const bool boundary = after >= lower.size() || lower[after] == '>' ||
                                  lower[after] == '/' || IsSpace(lower[after]);
            if (boundary) { end = candidate; break; }
            candidate = lower.find(prefix, candidate + prefix.size());
          }
          if (end == std::string::npos) break;
          offset = end;
          continue;
        }
      }
    }
    offset = cursor;
  }
  return false;
}

MarkdownResult HtmlToMarkdown(const std::string& html) {
  MarkdownResult result;
  if (ExceedsConversionDepth(html)) {
    result.text = kHtmlOmittedMarker;
    result.omitted = true;
    return result;
  }
  NodePtr root = ParseHtml(html);
  CollapseWhitespace(root.get());
  Converter converter;
  result.text = converter.Convert(*root);
  return result;
}

}  // namespace dsh::tools
