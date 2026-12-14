// SPDX-License-Identifier: Apache-2.0
// src/skills/discovery.cc —— 技能目录发现（原版 dsh-skill-filesystem 的等价物）。
//
// 逐段对照 node_modules/@deepseek-ai/dsh-skill-filesystem/src/index.ts：
//   roots()                    :251-271  项目两个根 + 用户两个根（+ 可选内置根）
//   discoverRoot()             :737-765  目录条目 -> <dir>/SKILL.md；散 .md 文件本身
//   listSkillRootEntriesFromNode :791-809  目录不存在不算错误（返回空）
//   parseSkillFile()           :811-854  frontmatter -> name/description/whenToUse/invocation/正文
//   parseFrontmatter()         :931-943
//   findClosingFrontmatter()   :945-957
//   stringField()              :1004-1007
//   optionalString()           :1009-1012
//   parseInvocationPolicy()    :1014-1024
//   rejectLegacyInvocationKey() :1026-1030
//   frontmatterBoolean()       :1032-1051
//   findProjectRoot()          :959-969
//   collectLayer()             :567-582  同名保留 rank 最高者，其余告警丢弃
//   compareIndexedCandidates() :807-811  rank -> providerOrder -> localOrder
//   toSummary()/compareSkillSummary :769-805  最终按 name 的 code-unit 升序
//
// 三条必须写明的取舍：
//   1) **YAML 子集**：内核没有 yaml 依赖，也不引第三方。这里只解析原版 SKILL.md 实际
//      用到的「顶层 key: 标量」形态：name / description / whenToUse /
//      disable-model-invocation / user-invocable（+ 三个必须报错的旧键），支持纯标量、
//      单/双引号标量、布尔与 1/0。嵌套映射（metadata:）、序列、块标量（| >）、
//      多行续写一律**判为解析失败** -> 该技能被忽略并告警，与原版「frontmatter
//      无法解析就忽略这个文件」同一条分支（:817-827）。不假装解析成功。
//   2) 目录条目类型的符号链接跟随（nodeEntryKind :913-929）：原版会 stat 跟随符号
//      链接判定目录/文件，跟随失败就忽略该条目并告警。这里用 filesystem 的
//      is_directory / is_regular_file（对符号链接按目标判定），失败同样忽略。
//   3) 排序：JS 的 localeCompare 在 :740 用于**目录内条目名排序**。内核用字节序
//      std::string 比较（技能名是 kebab ASCII，两者一致；目录名含非 ASCII 时顺序
//      可能不同，但 localOrder 只影响同名去重时的先后，不改变对外结果形状）。
#include "dsh/skills/skills.h"

#include <algorithm>
#include <cctype>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <map>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace dsh {
namespace skills {
namespace {

namespace fs = std::filesystem;

// 原版优先级常量（:35-39）。custom 300 需要设置层的 customSkillDirs，内核没有该项，
// 故不产生该 rank 的根（见头文件差距 4）。
constexpr int kProjectDshRank = 100;
constexpr int kProjectAgentsRank = 200;
constexpr int kUserDshRank = 400;
constexpr int kUserAgentsRank = 500;
constexpr int kBundledSkillRank = 600;  // 原版 dsh-skill/src/index.ts:28

/// 一个技能根（原版 SkillRoot，:90-97）。
struct SkillRoot {
  std::string path;
  std::string source;
  int rank = 0;
  bool skip_system = false;  ///< user-dsh 跳过 .system（原版 :263、:741）
};

bool IsSpace(unsigned char c) {
  return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v';
}

/// 等价 JS String.prototype.trim（ASCII 空白；非 ASCII 空白不处理，见文件头取舍）。
std::string Trim(std::string_view text) {
  std::size_t begin = 0;
  std::size_t end = text.size();
  while (begin < end && IsSpace(static_cast<unsigned char>(text[begin]))) ++begin;
  while (end > begin && IsSpace(static_cast<unsigned char>(text[end - 1]))) --end;
  return std::string(text.substr(begin, end - begin));
}

std::string ToLowerAscii(std::string_view text) {
  std::string out;
  out.reserve(text.size());
  for (char c : text) {
    out.push_back(static_cast<char>(std::tolower(static_cast<unsigned char>(c))));
  }
  return out;
}

/// 读整个文本文件；读不到（不存在/权限/目录）返回 false。
bool ReadTextFile(const fs::path& path, std::string* out) {
  std::ifstream stream(path, std::ios::binary);
  if (!stream) return false;
  out->assign(std::istreambuf_iterator<char>(stream), std::istreambuf_iterator<char>());
  return true;
}

std::string PathText(const fs::path& path) {
  // 原版 readSkillText 用 realpath 解析（:867）：对外暴露的 path 必须是解引用后的
  // 绝对路径。weakly_canonical 在文件存在时等价于 canonical，且不会抛。
  std::error_code ec;
  const fs::path canonical = fs::weakly_canonical(path, ec);
  return (ec ? path : canonical).string();
}

// ---------------------------------------------------------------- YAML 子集
//
// 解析结果里只保留原版 parseSkillFile 会读的键；键名逐字（含连字符）。
struct Frontmatter {
  std::map<std::string, std::string> scalars;  ///< 顶层标量（已去掉引号）
  bool valid = false;
};

/// 去注释：空格后面跟着 '#' 的部分（YAML 里注释前的空白是必需的）。
std::string StripComment(std::string_view text) {
  for (std::size_t i = 0; i < text.size(); ++i) {
    if (text[i] == '#' && i > 0 && (text[i - 1] == ' ' || text[i - 1] == '\t')) {
      return std::string(text.substr(0, i));
    }
  }
  return std::string(text);
}

/// 解析一个标量值。支持：纯标量、单引号（'' 转义）、双引号（反斜杠转义）。
/// 其它形态（块标量、流式集合、anchor）返回 false -> 整份 frontmatter 判失败。
bool ParseScalar(std::string_view raw, std::string* out) {
  const std::string text = Trim(raw);
  if (text.empty()) {
    out->clear();
    return true;  // 空值：等价 YAML null，取 stringField 时视为缺失
  }
  if (text[0] == '\'') {
    if (text.size() < 2 || text.back() != '\'') return false;
    out->assign(text, 1, text.size() - 2);
    // YAML 单引号内的 '' 还原成 '。
    std::string unquoted;
    unquoted.reserve(out->size());
    for (std::size_t i = 0; i < out->size(); ++i) {
      unquoted.push_back((*out)[i]);
      if ((*out)[i] == '\'' && i + 1 < out->size() && (*out)[i + 1] == '\'') ++i;
    }
    *out = std::move(unquoted);
    return true;
  }
  if (text[0] == '"') {
    if (text.size() < 2 || text.back() != '"') return false;
    std::string unquoted;
    unquoted.reserve(text.size());
    for (std::size_t i = 1; i + 1 < text.size(); ++i) {
      const char c = text[i];
      if (c != '\\') {
        unquoted.push_back(c);
        continue;
      }
      if (i + 2 >= text.size()) return false;
      const char esc = text[++i];
      switch (esc) {
        case 'n': unquoted.push_back('\n'); break;
        case 't': unquoted.push_back('\t'); break;
        case 'r': unquoted.push_back('\r'); break;
        case '"': unquoted.push_back('"'); break;
        case '\\': unquoted.push_back('\\'); break;
        case '/': unquoted.push_back('/'); break;
        default: return false;  // 未支持的转义：不猜
      }
    }
    *out = std::move(unquoted);
    return true;
  }
  // 块标量 / 流式集合 / anchor / tag：本实现不支持，明确判失败。
  if (text[0] == '|' || text[0] == '>' || text[0] == '{' || text[0] == '[' ||
      text[0] == '&' || text[0] == '*' || text[0] == '!') {
    return false;
  }
  *out = Trim(StripComment(text));
  return true;
}

/// 找 frontmatter 结束行（原版 findClosingFrontmatter :945-957：单独一行 '---'）。
bool FindClosingFrontmatter(const std::string& raw, std::size_t start,
                            std::size_t* closing_start, std::size_t* body_start) {
  std::size_t line_start = start;
  while (line_start <= raw.size()) {
    const std::size_t next_newline = raw.find('\n', line_start);
    const std::size_t line_end =
        next_newline == std::string::npos ? raw.size() : next_newline;
    std::string line = raw.substr(line_start, line_end - line_start);
    if (!line.empty() && line.back() == '\r') line.pop_back();
    if (line == "---") {
      *closing_start = line_start;
      *body_start = next_newline == std::string::npos ? raw.size() : next_newline + 1;
      return true;
    }
    if (next_newline == std::string::npos) return false;
    line_start = next_newline + 1;
  }
  return false;
}

/// 原版 parseFrontmatter（:931-943）。第二个 '-' 行之前的内容就是 YAML。
bool ParseFrontmatter(const std::string& raw, Frontmatter* out, std::string* body) {
  const std::size_t first_newline = raw.find('\n');
  if (first_newline == std::string::npos) return false;
  std::string first_line = raw.substr(0, first_newline);
  if (!first_line.empty() && first_line.back() == '\r') first_line.pop_back();
  if (first_line != "---") return false;
  const std::size_t start = first_newline + 1;
  std::size_t closing_start = 0;
  std::size_t body_start = 0;
  if (!FindClosingFrontmatter(raw, start, &closing_start, &body_start)) return false;
  const std::string yaml = raw.substr(start, closing_start - start);
  *body = raw.substr(body_start);

  // 逐行解析顶层 key: value。
  std::size_t line_start = 0;
  while (line_start <= yaml.size()) {
    const std::size_t next_newline = yaml.find('\n', line_start);
    const std::size_t line_end =
        next_newline == std::string::npos ? yaml.size() : next_newline;
    std::string line = yaml.substr(line_start, line_end - line_start);
    if (!line.empty() && line.back() == '\r') line.pop_back();
    if (next_newline == std::string::npos) line_start = yaml.size() + 1;
    else line_start = next_newline + 1;

    const std::string trimmed = Trim(line);
    if (trimmed.empty() || trimmed[0] == '#') continue;  // 空行 / 整行注释
    // 缩进行属于上一行键的嵌套块（metadata 之类），本实现不支持 -> 判失败。
    if (line[0] == ' ' || line[0] == '\t') return false;
    const std::size_t colon = trimmed.find(':');
    if (colon == std::string::npos) return false;
    const std::string key = Trim(trimmed.substr(0, colon));
    if (key.empty()) return false;
    std::string value;
    if (!ParseScalar(std::string_view(trimmed).substr(colon + 1), &value)) return false;
    out->scalars[key] = std::move(value);
  }
  out->valid = true;
  return true;
}

/// 原版 stringField（:1004-1007）：必须是非空字符串。
bool StringField(const Frontmatter& data, const std::string& key, std::string* out) {
  const auto it = data.scalars.find(key);
  if (it == data.scalars.end()) return false;
  if (it->second.empty()) return false;
  *out = it->second;
  return true;
}

/// 原版 optionalString（:1009-1012）。
bool OptionalString(const Frontmatter& data, const std::string& key, std::string* out) {
  return StringField(data, key, out);
}

/// 原版 frontmatterBoolean（:1032-1051）。非法值返回 false（原版抛 TypeError）。
bool FrontmatterBoolean(const Frontmatter& data, const std::string& key, bool* present,
                        bool* value) {
  *present = false;
  *value = false;
  const auto it = data.scalars.find(key);
  if (it == data.scalars.end()) return true;
  *present = true;
  const std::string text = it->second;
  if (text == "1") {
    *value = true;
    return true;
  }
  if (text == "0") {
    *value = false;
    return true;
  }
  const std::string lower = ToLowerAscii(text);
  if (lower == "true" || lower == "yes" || lower == "on") {
    *value = true;
    return true;
  }
  if (lower == "false" || lower == "no" || lower == "off") {
    *value = false;
    return true;
  }
  return false;  // 原版 throw TypeError：frontmatter field "<key>" must be a boolean
}

/// 原版 rejectLegacyInvocationKey（:1026-1030）：旧键存在就必须报错（不静默接受）。
bool HasLegacyInvocationKey(const Frontmatter& data, const char* legacy) {
  return data.scalars.find(legacy) != data.scalars.end();
}

/// 原版 parseInvocationPolicy（:1014-1024）。
/// 返回 false = 原版会 throw（旧键存在或布尔值非法），该技能应被忽略。
bool ParseInvocationPolicy(const Frontmatter& data, InvocationPolicy* out) {
  if (HasLegacyInvocationKey(data, "disableModelInvocation") ||
      HasLegacyInvocationKey(data, "modelInvocable") ||
      HasLegacyInvocationKey(data, "userInvocable")) {
    return false;
  }
  bool present = false;
  bool value = false;
  if (!FrontmatterBoolean(data, "disable-model-invocation", &present, &value)) return false;
  const bool disable_model_invocation = present && value;
  if (!FrontmatterBoolean(data, "user-invocable", &present, &value)) return false;
  const bool user_invocable = !(present && !value);
  out->model_invocable = !disable_model_invocation;
  out->user_invocable = user_invocable;
  return true;
}

// ---------------------------------------------------------------- 单文件解析

/// 原版 parseSkillFile（:811-854）。
/// 返回 false 表示解析失败（缺 frontmatter / 缺字段 / 名字非法 / 布尔非法），
/// 按原版口径告警并忽略这个文件。
bool ParseSkillFile(const fs::path& path, SkillCandidate* out, const std::string& source,
                    const std::string& provider, const std::string& directory) {
  std::string raw;
  if (!ReadTextFile(path, &raw)) return false;
  Frontmatter data;
  std::string body;
  if (!ParseFrontmatter(raw, &data, &body)) {
    std::fprintf(stderr,
                 "[skills] skill file %s ignored: missing or unsupported YAML frontmatter\n",
                 path.string().c_str());
    return false;
  }
  std::string name;
  std::string description;
  if (!StringField(data, "name", &name) || !StringField(data, "description", &description)) {
    std::fprintf(stderr,
                 "[skills] skill file %s ignored: frontmatter requires name and description\n",
                 path.string().c_str());
    return false;
  }
  if (!IsSkillName(name)) {
    std::fprintf(stderr, "[skills] skill file %s ignored: invalid skill name \"%s\"\n",
                 path.string().c_str(), name.c_str());
    return false;
  }
  InvocationPolicy invocation;
  if (!ParseInvocationPolicy(data, &invocation)) {
    std::fprintf(stderr, "[skills] skill file %s ignored: invalid invocation frontmatter\n",
                 path.string().c_str());
    return false;
  }
  out->path = PathText(path);
  out->name = std::move(name);
  out->description = std::move(description);
  std::string when_to_use;
  if (OptionalString(data, "whenToUse", &when_to_use)) {
    out->has_when_to_use = true;
    out->when_to_use = std::move(when_to_use);
  }
  out->invocation = invocation;
  out->source = source;
  out->provider = provider;
  out->directory = directory;
  out->content = Trim(body);  // 原版 :852 content: parsed.body.trim()
  return true;
}

// ---------------------------------------------------------------- 根枚举

struct RootEntry {
  std::string name;
  std::string type;  ///< "directory" | "file" | "other"
  std::string path;
};

/// 列一个根目录的直接子项（原版 listSkillRootEntriesFromNode :791-809）。
/// 目录不存在不是错误（返回空 + complete 保持 true）。
bool ListRootEntries(const SkillRoot& root, std::vector<RootEntry>* out) {
  std::error_code ec;
  if (!fs::is_directory(fs::path(root.path), ec)) return true;  // 没有这个根
  std::vector<RootEntry> entries;
  for (fs::directory_iterator it(fs::path(root.path), ec), end; !ec && it != end;
       it.increment(ec)) {
    RootEntry entry;
    entry.name = it->path().filename().string();
    entry.path = it->path().string();
    std::error_code kind_ec;
    if (it->is_directory(kind_ec)) {
      entry.type = "directory";
    } else if (it->is_regular_file(kind_ec)) {
      entry.type = "file";
    } else {
      // 原版 nodeEntryKind 对符号链接 stat 跟随；跟随失败忽略该条目并告警。
      const fs::path resolved = fs::weakly_canonical(it->path(), kind_ec);
      std::error_code inner;
      if (!kind_ec && fs::is_directory(resolved, inner)) {
        entry.type = "directory";
      } else if (!kind_ec && !inner && fs::is_regular_file(resolved, inner)) {
        entry.type = "file";
      } else {
        std::fprintf(stderr,
                     "[skills] skill entry %s ignored: failed to follow symbolic link\n",
                     it->path().string().c_str());
        entry.type = "other";
      }
    }
    entries.push_back(std::move(entry));
  }
  std::sort(entries.begin(), entries.end(), [](const RootEntry& a, const RootEntry& b) {
    return a.name < b.name;  // 原版 :740 localeCompare（见文件头取舍 3）
  });
  *out = std::move(entries);
  return true;
}

/// 原版 discoverRoot（:737-765）。按 rank 与根内顺序产出候选。
bool DiscoverRoot(const SkillRoot& root, const std::string& provider,
                  std::vector<SkillCandidate>* out) {
  std::vector<RootEntry> entries;
  if (!ListRootEntries(root, &entries)) return false;
  for (const RootEntry& entry : entries) {
    if (root.skip_system && entry.name == ".system") continue;  // 原版 :741
    std::string skill_path;
    std::string directory;
    if (entry.type == "directory") {
      skill_path = (fs::path(entry.path) / "SKILL.md").string();  // 原版 :742-743
      directory = entry.path;
    } else if (entry.type == "file" && entry.name.size() > 3 &&
               entry.name.compare(entry.name.size() - 3, 3, ".md") == 0) {
      skill_path = entry.path;  // 原版 :744-745：散 .md 文件，基准目录是根
      directory = root.path;
    } else {
      continue;
    }
    SkillCandidate candidate;
    if (!ParseSkillFile(fs::path(skill_path), &candidate, root.source, provider, directory)) {
      continue;
    }
    out->push_back(std::move(candidate));
  }
  return true;
}

/// 原版 findProjectRoot（:959-969）：向上找 .git，找不到退回 cwd。
std::string FindProjectRoot(const std::string& cwd) {
  if (cwd.empty()) return std::string();
  fs::path current(cwd);
  while (true) {
    std::error_code ec;
    if (fs::exists(current / ".git", ec)) return current.string();
    const fs::path parent = current.parent_path();
    if (parent.empty() || parent == current) return cwd;
    current = parent;
  }
}

/// 环境变量读取（空串/纯空白视为未设置，同原版 resolveRoot :108）。
std::string EnvValue(const char* name) {
  const char* raw = std::getenv(name);
  if (raw == nullptr) return std::string();
  return Trim(raw);
}

/// 用户 home（原版 Node os.homedir()）：HOME，Windows 退回 USERPROFILE。
std::string HomeDirectory() {
  std::string home = EnvValue("HOME");
  if (!home.empty()) return home;
  return EnvValue("USERPROFILE");
}

/// 原版 resolveDshHome（dsh-home-paths/src/index.ts:135-137）：
/// 显式配置 > $DSH_HOME > ~/.dsh。
std::string ResolveDshHome(const std::string& configured) {
  if (!Trim(configured).empty()) return configured;
  const std::string from_env = EnvValue("DSH_HOME");
  if (!from_env.empty()) return from_env;
  const std::string home = HomeDirectory();
  return home.empty() ? std::string() : (fs::path(home) / ".dsh").string();
}

/// 原版 resolveAgentsHome（:151-153）：$DSH_AGENTS_HOME > ~/.agents。
std::string ResolveAgentsHome() {
  const std::string from_env = EnvValue("DSH_AGENTS_HOME");
  if (!from_env.empty()) return from_env;
  const std::string home = HomeDirectory();
  return home.empty() ? std::string() : (fs::path(home) / ".agents").string();
}

/// 原版 roots()（:251-271）。path 为空的根跳过（环境变量没给）。
void CollectRoots(const DiscoveryOptions& options, std::vector<SkillRoot>* out) {
  if (!options.cwd.empty()) {
    const std::string project_root = FindProjectRoot(options.cwd);
    out->push_back({(fs::path(project_root) / ".dsh" / "skills").string(), "project-dsh",
                    kProjectDshRank, false});
    out->push_back({(fs::path(project_root) / ".agents" / "skills").string(),
                    "project-agents", kProjectAgentsRank, false});
  }
  const std::string dsh_home = ResolveDshHome(options.dsh_home);
  if (!dsh_home.empty()) {
    out->push_back({(fs::path(dsh_home) / "skills").string(), "user-dsh", kUserDshRank, true});
  }
  const std::string agents_home = ResolveAgentsHome();
  if (!agents_home.empty()) {
    out->push_back({(fs::path(agents_home) / "skills").string(), "user-agents",
                    kUserAgentsRank, false});
  }
  const std::string bundled = EnvValue("DSH_BUNDLED_SKILL_DIR");
  if (!bundled.empty()) {
    out->push_back({bundled, "bundled", kBundledSkillRank, false});
  }
}

/// 原版 collectLayer（:567-582）：按（rank, providerOrder, localOrder）排序后同名
/// 只保留第一个。本实现的 providerOrder 恒 0（只有一个 filesystem provider），
/// localOrder 就是候选产出顺序（原版 :599-617 的 localOrder）。
std::vector<SkillCandidate> MergeCandidates(std::vector<SkillCandidate> candidates) {
  static const std::map<std::string, int> kRankOfSource = {
      {"project-dsh", kProjectDshRank},      {"project-agents", kProjectAgentsRank},
      {"user-dsh", kUserDshRank},            {"user-agents", kUserAgentsRank},
      {"bundled", kBundledSkillRank},
  };
  struct Indexed {
    SkillCandidate candidate;
    int rank = 0;
    int local_order = 0;
  };
  std::vector<Indexed> indexed;
  indexed.reserve(candidates.size());
  int local_order = 0;
  for (SkillCandidate& candidate : candidates) {
    Indexed entry;
    const auto it = kRankOfSource.find(candidate.source);
    entry.rank = it == kRankOfSource.end() ? 0 : it->second;
    entry.local_order = local_order++;
    entry.candidate = std::move(candidate);
    indexed.push_back(std::move(entry));
  }
  std::sort(indexed.begin(), indexed.end(), [](const Indexed& a, const Indexed& b) {
    if (a.rank != b.rank) return a.rank < b.rank;
    return a.local_order < b.local_order;  // providerOrder 全 0
  });
  std::vector<SkillCandidate> merged;
  std::vector<std::string> seen;
  for (Indexed& entry : indexed) {
    if (std::find(seen.begin(), seen.end(), entry.candidate.name) != seen.end()) {
      // 原版 :575 的告警：同名低优先级技能被忽略。
      std::fprintf(stderr,
                   "[skills] skill \"%s\" from %s ignored because a higher-priority skill "
                   "already exists\n",
                   entry.candidate.name.c_str(), entry.candidate.source.c_str());
      continue;
    }
    seen.push_back(entry.candidate.name);
    merged.push_back(std::move(entry.candidate));
  }
  return merged;
}

}  // namespace

bool IsSkillName(std::string_view name) {
  // 原版 SKILL_NAME = /^[a-z0-9]+(?:-[a-z0-9]+)*$/（dsh-skill/src/index.ts:21）。
  if (name.empty()) return false;
  bool expect_segment_start = true;
  std::size_t segment_length = 0;
  for (char c : name) {
    const bool is_lower = c >= 'a' && c <= 'z';
    const bool is_digit = c >= '0' && c <= '9';
    if (is_lower || is_digit) {
      ++segment_length;
      expect_segment_start = false;
      continue;
    }
    if (c != '-') return false;
    // 连字符不能出现在开头/结尾，也不能连续两个。
    if (expect_segment_start || segment_length == 0) return false;
    segment_length = 0;
    expect_segment_start = true;
  }
  return segment_length > 0;
}

Status DiscoverSkills(const DiscoveryOptions& options, CatalogSnapshot* out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "skill catalog output must not be null");
  }
  std::vector<SkillRoot> roots;
  CollectRoots(options, &roots);
  std::vector<SkillCandidate> candidates;
  for (const SkillRoot& root : roots) {
    std::vector<SkillCandidate> discovered;
    if (!DiscoverRoot(root, "filesystem", &discovered)) {
      // 原版 list() :201-205：某个根失败 -> complete=false 并告警，其它根仍可用。
      out->complete = false;
      std::fprintf(stderr, "[skills] skill root \"%s\" skipped\n", root.path.c_str());
      continue;
    }
    candidates.insert(candidates.end(), std::make_move_iterator(discovered.begin()),
                      std::make_move_iterator(discovered.end()));
  }
  std::vector<SkillCandidate> merged = MergeCandidates(std::move(candidates));
  // 原版 snapshot() :484-487：最终按 name 的 code-unit 升序。
  std::sort(merged.begin(), merged.end(), [](const SkillCandidate& a, const SkillCandidate& b) {
    return a.name < b.name;
  });
  out->skills = std::move(merged);
  return Status();
}

bool GetSkill(const DiscoveryOptions& options, const std::string& name,
              SkillCandidate* out) {
  if (out == nullptr) return false;
  // 原版 get() :501：名字不合文法直接 undefined（不报错）。
  if (!IsSkillName(name)) return false;
  CatalogSnapshot snapshot;
  if (!DiscoverSkills(options, &snapshot).ok()) return false;
  for (const SkillCandidate& candidate : snapshot.skills) {
    if (candidate.name != name) continue;
    // 原版 :511-516：载入后 name 必须与候选一致；这里重新解析同一文件复核。
    SkillCandidate reloaded;
    if (!ParseSkillFile(fs::path(candidate.path), &reloaded, candidate.source,
                        candidate.provider, candidate.directory)) {
      return false;
    }
    if (reloaded.name != candidate.name) return false;
    *out = std::move(reloaded);
    return true;
  }
  return false;
}

}  // namespace skills
}  // namespace dsh
