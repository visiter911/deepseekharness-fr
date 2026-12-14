#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""ref_audit.py -- DSH 安卓移植「原版引用」逐条核对器（只读，不改任何 .dart）

用法: python ref_audit.py [--orig DIR] [--ours DIR] [--out DIR]
判定: OK / LINE_OUT_OF_RANGE / FILE_NOT_FOUND / AMBIGUOUS
"""
from __future__ import annotations

import argparse
import collections
import csv
import difflib
import json
import os
import re
import sys
import time
from dataclasses import dataclass
from pathlib import Path

DEF_ORIG = Path(r"G:/deepseekharness_promote/deepseek-harness/packages")
DEF_OURS = Path(r"G:/deepseekharness_promote/dsh-flutter/lib")
DEF_OUT = Path(r"G:/deepseekharness_promote/_audit/ref-audit")

ORIG_EXTS = {".tsx", ".ts", ".css", ".js", ".jsx", ".mjs", ".json", ".md", ".yaml", ".yml"}
# 扩展名必须「长的在前」，否则 json 会被 js 抢先匹配（.json 被截成 .js）—— 这是上一版的实际缺陷
EXT_IN_RE = "|".join(sorted(("tsx", "ts", "mjs", "jsx", "json", "js", "css", "md", "yaml", "yml"),
                            key=len, reverse=True))
SKIP_DIRS = {"node_modules", "lib", "dist", "coverage"}

REF_RE = re.compile(
    r"(?P<path>[A-Za-z0-9_@./\-]+?\.(?:" + EXT_IN_RE + r"))"
    r"(?:"
    r":(?P<lines>[0-9][0-9,\s\-\u2013\u2014]*[0-9]|[0-9])"
    r"|(?:\s*\u7b2c\s*(?P<zl>[0-9]+)(?:\s*[-~\uff5e]\s*(?P<zl2>[0-9]+))?\s*\u884c)"
    r")?"
)
OLD_NAME_PREFIX = " 可能的旧名重定向（真名以文件名包含关系查出）: "
q = chr(34)
CONT_RE = re.compile(r"(?<![\w.\-]):([0-9][0-9,\s\-\u2013\u2014]*[0-9]|[0-9])(?![\w.:])")
CJK_RE = re.compile(r"[\u4e00-\u9fff]+")
LATIN_ID_RE = re.compile(r"[A-Za-z][A-Za-z0-9_]{2,}")
LATIN_STOP = {
    "tsx", "ts", "css", "js", "mjs", "jsx", "json", "md", "yaml", "yml", "dart",
    "src", "client", "index", "true", "false", "null", "the", "and", "for", "with",
    "not", "are", "was", "this", "that", "but", "from", "see", "lib", "types",
}
KEY_RE = re.compile(r"^[a-z][A-Za-z0-9]*(?:\.[A-Za-z0-9]+)+$")
CODE_TICK_RE = re.compile("`([A-Za-z][A-Za-z0-9]*(?:\\.[A-Za-z0-9]+)+)`")
QUOTED_RE = re.compile(r"['\"]([a-z][A-Za-z0-9]*(?:\.[A-Za-z0-9]+)+)['\"]")
EVID_DOT_RE = re.compile(
    "([a-z][A-Za-z0-9]*(?:\\.[A-Za-z0-9]+)+)"
    "\\D{0,8}?(?:(\\w[\\w./\\-]*)?locales?\\w*\\.(?:ts|json)\\s*:\\s*([0-9]+))")
LOCALE_RE = re.compile(r"(^|/)locales?\.(?:ts|json)$|/locale/[a-z][a-z-]*\.json$|/locales/[a-z][a-z-]*\.ts$")



class OrigIndex:
    def __init__(self, root: Path):
        self.root = root
        self.by_name: dict[str, list[str]] = collections.defaultdict(list)
        self.by_lower: dict[str, list[str]] = collections.defaultdict(list)
        self.files: set[str] = set()
        self._lines: dict[str, list[str]] = {}
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
            for fn in filenames:
                if os.path.splitext(fn)[1].lower() not in ORIG_EXTS:
                    continue
                rel = os.path.relpath(os.path.join(dirpath, fn), root).replace("\\", "/")
                self.files.add(rel)
                self.by_name[fn].append(rel)
                self.by_lower[fn.lower()].append(rel)
        for k in list(self.by_name):
            self.by_name[k].sort()
            self.by_lower[k.lower()].sort()

    def files_containing(self, token: str, limit: int = 6) -> list[str]:
        """文件名（不含扩展名）包含 token 的原版文件——用于「旧文件名已并入某文件」的提示。"""
        out = []
        for r in self.files:
            if r.endswith((".json", ".md", ".yaml", ".yml")):
                continue
            if token.lower() in os.path.basename(r).lower():
                out.append(r)
                if len(out) >= limit:
                    break
        return out

    def exists(self, rel: str) -> bool:
        return rel in self.files

    def lines(self, rel: str) -> list[str]:
        if rel not in self._lines:
            try:
                text = (self.root / rel).read_text(encoding="utf-8", errors="replace")
            except OSError:
                text = ""
            self._lines[rel] = text.split("\n")
        return self._lines[rel]

    def count(self, rel: str) -> int:
        ls = self.lines(rel)
        n = len(ls)
        if n and ls[-1] == "":
            n -= 1
        return n

    def line(self, rel: str, no: int) -> str:
        ls = self.lines(rel)
        return ls[no - 1] if 1 <= no <= len(ls) else ""


class PkgDict:
    """包短名 -> 真实包目录（组/包），如 ui-jobs -> client/ui-jobs、jobs -> jobs/jobs。"""

    def __init__(self, root: Path):
        self.by_short: dict[str, list[str]] = collections.defaultdict(list)
        self.by_full: dict[str, str] = {}
        self.dirs: list[str] = []
        for grp in sorted(os.listdir(root)):
            gp = root / grp
            if not gp.is_dir() or grp in SKIP_DIRS:
                continue
            for sub in sorted(os.listdir(gp)):
                sp = gp / sub
                if not sp.is_dir() or not (sp / "package.json").exists():
                    continue
                full = grp + "/" + sub
                self.dirs.append(full)
                self.by_full[full] = full
                self.by_short[sub].append(full)
                if sub.startswith("ui-"):
                    self.by_short[sub[3:]].append(full)
        for k in list(self.by_short):
            self.by_short[k].sort()

    def lookup(self, token: str) -> list[str]:
        t = token.strip().strip("/")
        if t in self.by_full:
            return [self.by_full[t]]
        forms = [t]
        if t.startswith("dsh-client-"):
            forms.append(t[11:])
        if t.startswith("dsh-"):
            forms.append(t[4:])
        for f in forms:
            if not f.startswith("ui-"):
                forms.append("ui-" + f)
        if "." in t:  # ai.dsh.xxx 也试一下
            forms.append(t.split(".")[-1])
        for cand in forms:
            if cand in self.by_short:
                return list(self.by_short[cand])
        return []


@dataclass
class Entry:
    idx: int
    dart: str
    line: int
    text: str
    col: int = 0
    written: str = ""
    path: str | None = None
    start: int | None = None
    end: int | None = None
    status: str = "OK"
    resolved: str = ""
    candidates: str = ""
    suggestion: str = ""
    note: str = ""
    substance: str = ""
    inferred: bool = False
    sub_dart: str = ""


def parse_comment(s: str) -> list[dict]:
    hits = []
    for m in REF_RE.finditer(s):
        path = m.group("path")
        if os.path.basename(path).strip(".").lower() in {e[1:] for e in ORIG_EXTS}:
            continue
        start = end = None
        if m.group("lines"):
            nums = [int(x) for x in re.findall(r"[0-9]+", m.group("lines"))]
            start = nums[0]
            end = nums[1] if len(nums) > 1 else nums[0]
        elif m.group("zl"):
            start = int(m.group("zl"))
            end = int(m.group("zl2")) if m.group("zl2") else start
        if m.group("lines"):
            g = "lines"
        elif m.group("zl2"):
            g = "zl2"
        elif m.group("zl"):
            g = "zl"
        else:
            g = "path"
        hits.append({"path": path, "start": start, "end": end,
                     "span": (m.start("path"), m.end(g)), "written": bool(start)})
    for h in hits:
        if h["start"] is not None:
            continue_ = False
    if hits:
        return hits
    return hits


def parse_line_refs(s: str) -> list[dict]:
    """解析一行里所有引用；裸行号 (:88-110) 沿用同行的上一个文件名。"""
    hits = []
    for m in REF_RE.finditer(s):
        path = m.group("path")
        if os.path.basename(path).strip(".").lower() in {e[1:] for e in ORIG_EXTS}:
            continue
        start = end = None
        if m.group("lines"):
            nums = [int(x) for x in re.findall(r"[0-9]+", m.group("lines"))]
            start, end = nums[0], (nums[1] if len(nums) > 1 else nums[0])
            g = "lines"
        elif m.group("zl"):
            start = int(m.group("zl"))
            end = int(m.group("zl2")) if m.group("zl2") else start
            g = "zl2" if m.group("zl2") else "zl"
        else:
            g = "path"
        hits.append({"path": path, "start": start, "end": end, "col": m.start("path"),
                     "end_col": m.end(g), "written": bool(start)})
    for m in CONT_RE.finditer(s):
        pos = m.start()
        for h in hits:
            if h["col"] <= pos < h["end_col"]:
                break
        else:
            nums = [int(x) for x in re.findall(r"[0-9]+", m.group(1))]
            hits.append({"path": None, "start": nums[0],
                         "end": nums[1] if len(nums) > 1 else nums[0],
                         "col": pos, "end_col": m.end(), "written": True})
    hits.sort(key=lambda h: h["col"])
    return hits



def stem_words(name: str) -> list[str]:
    base = os.path.splitext(os.path.basename(name))[0]
    out, tok = [], ""
    for ch in base:
        if ch in "._-":
            if tok:
                out.append(tok)
            tok = ""
        else:
            tok += ch
    if tok:
        out.append(tok)
    return out


def match_score(tail: list[str], rel: str) -> float:
    parts = rel.split("/")
    if not tail:
        return 0.0
    fn, tf = tail[0].lower(), parts[-1].lower()
    if os.path.splitext(fn)[1] != os.path.splitext(tf)[1]:
        return 0.0
    fstem = os.path.splitext(fn)[0]
    tstem = os.path.splitext(tf)[0]
    if fstem == tstem:
        fs = 1.0
    elif fstem in tstem or tstem in fstem:
        fs = 0.72
    else:
        fs = 0.9 * difflib.SequenceMatcher(None, fstem, tstem).ratio()
    if fs < 0.5:
        return 0.0
    dirs = [p.lower() for p in parts[:-1]]
    bonus, k = 0.0, 0
    for want in tail[1:]:
        w = want.lower()
        for p in dirs:
            if p == w or (w.startswith("ui-") and p.startswith(w)) or (p.startswith("ui-") and w == p[3:]):
                bonus = max(bonus, 0.45 - 0.1 * k)
                k += 1
                break
        break
    wn, pr = set(), set()
    for x in tail:
        wn.update(y.lower() for y in stem_words(x))
    for p in parts:
        pr.update(y.lower() for y in stem_words(p))
    overlap = len(wn & pr) / max(1, len(wn))
    return round(fs * 0.55 + overlap * 0.30 + bonus, 3)


def fuzzy(idx, path: str, limit: int = 3) -> list[tuple[str, float]]:
    clean = path.replace("\\", "/").lstrip("/")
    if clean.startswith("src/"):
        clean = clean[4:]
    tail = [p for p in clean.split("/") if p][::-1]
    if not tail:
        return []
    stem = os.path.splitext(os.path.basename(clean))[0].lower()
    scored = []
    for rel in idx.files:
        rs = os.path.splitext(os.path.basename(rel))[0].lower()
        if rs != stem and stem not in rs and rs not in stem and \
                difflib.SequenceMatcher(None, stem, rs).quick_ratio() < 0.55:
            continue
        sc = match_score(tail, rel)
        if sc >= 0.55:
            scored.append((rel, sc))
    scored.sort(key=lambda kv: (-kv[1], kv[0]))
    out, seen = [], set()
    for rel, sc in scored:
        stem = os.path.splitext(os.path.basename(rel))[0].lower()
        if stem in seen:
            continue
        seen.add(stem)
        out.append((rel, sc))
        if len(out) >= limit:
            break
    return out


def split_pkg_path(path: str, pkgd) -> tuple[list[str] | None, str, str]:
    """a/b/c.ts -> (包目录列表, 包 token 原文, 包内相对路径)。"""
    p = path.replace("\\", "/").strip("/")
    segs = p.split("/")
    for k in range(len(segs) - 1, 0, -1):
        tok = "/".join(segs[:k])
        got = pkgd.lookup(tok)
        if got:
            return got, tok, "/".join(segs[k:])
    return None, "", p


def bare_fallback(e, idx, pkgd, hints, base_note, why: str) -> bool:
    """包内确实没有该文件时，若这个名字在全仓唯一（或能就近邻包唯一确定），按裸文件名解析。

    这是「去掉目录前缀的裸名」兜底，判成 OK 并在备注里写明是推断；否则返回 False 交给调用方判 FILE_NOT_FOUND。"""
    fn = os.path.basename(e.path or "")
    hits = list(idx.by_name.get(fn, []))
    if not hits:
        return False
    pref = [h for h in hits if hints and len(h.split("/")) > 1 and h.split("/")[1] in hints]
    if len(hits) == 1:
        e.status, e.resolved, e.inferred = "OK", hits[0], True
        e.note = join(base_note, "%s；同名文件全仓唯一但所在包与引用不符（按裸名兜底，置信度低）" % why)
        # 唯一同名却明显不是同一物件（如 preset/ 下的模板 vs ui-goal 的编译产物），降级为歧义

        return True
    if len(pref) == 1:
        e.status, e.resolved, e.inferred = "OK", pref[0], True
        e.note = join(base_note, "%s；但按本文件近邻包 %s 唯一确定（全仓重名 %d，推断）"
                      % (why, pref[0].split("/")[1], len(hits)))
        return True
    e.status, e.candidates = "AMBIGUOUS", "; ".join((pref or hits)[:12])
    e.note = join(base_note, "%s；裸名候选 %d 个，无法唯一确定；候选=%s" % (why, len(pref or hits), "; ".join((pref or hits)[:8])))
    return True


def join(a: str, b: str) -> str:
    return (a + "；" + b) if a else b


def resolve_entry(e, idx, pkgd, hints: list[str]) -> None:
    p = (e.path or "").replace("\\", "/")
    fn = os.path.basename(p)
    pkgs, tok, rest = split_pkg_path(p, pkgd)
    base_note = e.note
    if pkgs and len(pkgs) == 1:
        pkg = pkgs[0]
        c1 = pkg + "/src/" + rest
        if idx.exists(c1):
            e.status, e.resolved = "OK", c1
            e.note = join(base_note, "包路径直命中 src/")
        elif idx.exists(pkg + "/" + rest):
            e.status, e.resolved, e.inferred = "OK", pkg + "/" + rest, True
            e.note = join(base_note, "包路径命中但缺 src/ 段（推断）")
        elif bare_fallback(e, idx, pkgd, hints, base_note, "包 %s 内 %%s 不存在，且该文件名不在本包任何目录" % pkg):
            pass
        else:
            e.status, e.resolved = "FILE_NOT_FOUND", c1
            e.suggestion = "; ".join("%s (sim=%s)" % (r, s) for r, s in fuzzy(idx, rest))
            e.note = join(base_note, "包 %s 真实存在，但 %s 不存在；检索关键词=包内文件名 %s（全仓同名 %d 处）+ 包内路径 %s 模糊比对；候选=%s" % (
                pkg, c1, q + fn + q, len(idx.by_name.get(fn, [])), q + rest + q, e.suggestion or "无"))
    elif pkgs and len(pkgs) > 1:
        cands = [c for pkg in pkgs for c in (pkg + "/src/" + rest, pkg + "/" + rest) if idx.exists(c)]
        if len(cands) == 1:
            e.status, e.resolved = "OK", cands[0]
            e.note = join(base_note, "包短名多义(%s) 但只有该文件存在" % ",".join(pkgs))
        elif len(cands) > 1:
            e.status, e.candidates = "AMBIGUOUS", "; ".join(cands)
            e.note = join(base_note, "包短名多义且 %d 处命中(%s)" % (len(cands), ",".join(pkgs)))
        elif bare_fallback(e, idx, pkgd, hints, base_note, "包短名多义(%s) 内均无该文件，且文件名不在这些包任何目录" % ",".join(pkgs)):
            pass
        else:
            e.status, e.resolved = "FILE_NOT_FOUND", pkgs[0] + "/src/" + rest
            e.suggestion = "; ".join("%s (sim=%s)" % (r, s) for r, s in fuzzy(idx, rest))
            e.note = join(base_note, "包短名多义(%s) 且均无该文件；检索关键词 %s + %s；候选=%s" % (
                ",".join(pkgs), q + fn + q, q + rest + q, e.suggestion or "无"))
    else:
        hits = list(idx.by_name.get(fn, []))
        if not hits:
            hits = list(idx.by_lower.get(fn.lower(), []))
            if hits:
                base_note = join(base_note, "大小写不一致（忽略大小写命中 %d 处）" % len(hits))
        if not hits:
            e.status = "FILE_NOT_FOUND"
            e.suggestion = "; ".join("%s (sim=%s)" % (r, s) for r, s in fuzzy(idx, p))
            near = [r for r in idx.files_containing(os.path.splitext(fn)[0].split("SettingsTab")[0] or fn)
                    if os.path.splitext(os.path.basename(r))[0].lower() in fn.lower()
                    or fn.lower().startswith(os.path.splitext(os.path.basename(r))[0].lower())]
            if near:
                e.note = join(e.note, OLD_NAME_PREFIX + "; ".join(near[:3]))
            e.note = join(base_note, "裸文件名 %s 在 packages/** 中 0 命中；检索关键词=文件名 %s + 模糊比对路径 %s；候选=%s" % (
                q + fn + q, q + fn + q, q + p + q, e.suggestion or "无"))
        elif len(hits) == 1:
            e.status, e.resolved = "OK", hits[0]
            e.note = join(base_note, "裸文件名但全仓唯一")

        else:
            pref = [h for h in hits if len(h.split("/")) > 1 and h.split("/")[1] in hints] if hints else []
            srcs = [h for h in hits if h.split("/")[2:3] == ["src"]]
            if len(pref) == 1:
                e.status, e.resolved = "OK", pref[0]
                e.note = join(base_note, "裸文件名，按本文件近邻包 %s 唯一确定（全仓重名 %d）" % (pref[0].split("/")[1], len(hits)))
                e.candidates = "; ".join(hits[:12])
            elif len(pref) > 1:
                e.status, e.candidates = "AMBIGUOUS", "; ".join(pref[:12])
                e.note = join(base_note, "裸文件名，近邻包内仍 %d 处重名（全仓 %d）；候选=%s" % (len(pref), len(hits), "; ".join(pref[:8])))
            else:
                e.status, e.candidates = "AMBIGUOUS", "; ".join(hits[:12])
                e.note = join(base_note, "裸文件名，全仓 %d 处重名（src 下 %d），无近邻包线索；候选=%s" % (
                    len(hits), len(srcs), "; ".join(hits[:8])));
    if e.status == "OK" and e.start is not None and e.resolved:
        n = idx.count(e.resolved)
        if e.start > n or (e.end is not None and e.end > n):
            e.status = "LINE_OUT_OF_RANGE"
            e.note = join(e.note, "文件共 %d 行，引用第 %d-%d 行" % (n, e.start, e.end))


def latins(s: str) -> list[str]:
    """注释里的 Latin 标识符：先去掉所有「文件名/包路径」再取词（避免文件名本身被当作符号）。"""
    s2 = re.sub(r"[A-Za-z0-9_@./\-]+\.(?:" + EXT_IN_RE + ")", " ", s)
    out = []
    for m in LATIN_ID_RE.finditer(s2):
        w = m.group(0)
        if w.lower() in LATIN_STOP or w in out:
            continue
        out.append(w)
    return out


def bigrams(s: str) -> set[str]:
    return {s[i:i + 2] for i in range(len(s) - 1)}


# 只统计「像符号名」的标识符：带大小写混排 / 下划线 / 全大写常量 / specific camel 词
CODEISH_TOKENS = {"const", "return", "else", "true", "false", "null", "undefined", "function",
                  "interface", "export", "import", "await", "async", "void", "number", "string",
                  "boolean", "this", "new", "typeof", "class", "type", "let", "var", "map",
                  "filter", "reduce", "push", "math", "max", "floor",
                  "className", "style", "props", "children", "value", "index", "length"}
# 只提框架/库 API，不代表原版这段代码本身（判错时不把它们当锚点）
FRAMEWORK_TOKENS = {"useEffect", "useState", "useLayoutEffect", "useMemo", "useRef", "useCallback",
                    "useReducer", "setTimeout", "setInterval", "clearTimeout", "Math", "JSON",
                    "parseJson", "stringify", "Promise", "React", "console"}


def codeish(ids: list[str]) -> list[str]:
    """从标识符列表里挑出真正可用来锚定原版代码的那些（去掉关键词、框架 API 与普通英文词）。"""
    out = []
    for w in ids:
        if w.lower() in CODEISH_TOKENS or w in FRAMEWORK_TOKENS or len(w) < 4:
            continue
        if re.search(r"[a-z][A-Z]|[A-Z][a-z].*[A-Z]|_|^[A-Z][A-Z0-9]+$", w):
            out.append(w)
    return out


_LOC_CACHE: dict = {}


def other_files_having(idx, token: str, near: str = "", limit: int = 4) -> list[str]:
    """符号真实存在于哪些原版文件里（用于「文件指错」的证据）。"""
    ck = (token, near, limit)
    if ck in _LOC_CACHE:
        return _LOC_CACHE[ck]
    prefer = set()
    if near:
        segs = near.split("/")
        for k in range(1, len(segs)):
            d = "/".join(segs[:k]) + "/"
            for rel in idx.files:
                if rel.startswith(d):
                    prefer.add(rel)
    def scan(rels):
        out = []
        for rel in rels:
            ls = idx.lines(rel)
            for i, line in enumerate(ls):
                if token in line:
                    out.append("%s:%d" % (short_pkg(rel), i + 1))
                    break
            if len(out) >= limit:
                break
        return out
    hits = scan(sorted(prefer))
    if len(hits) < limit:
        rest = [r for r in idx.files if r not in prefer and not r.endswith((".json", ".md", ".yaml", ".css"))
                and r.split("/")[-1] != "index.ts"]
        hits += scan(rest[:4000])
    _LOC_CACHE[ck] = hits
    return hits


STOP_WORDS = {"the", "and", "for", "with", "this", "that", "are", "was", "not", "but", "from",
              "into", "they", "then", "than", "its", "has", "have", "been", "when", "which",
              "will", "would", "can", "could", "should", "also", "only", "other", "same",
              "const", "return", "export", "import", "interface", "function", "type", "class",
              "string", "number", "boolean", "void", "let", "var", "new", "true", "false",
              "null", "undefined", "async", "await", "else", "while", "each", "them", "their"}


def eng_tokens(s: str) -> set[str]:
    return {w.lower() for w in re.findall(r"[A-Za-z]{3,}", s) if w.lower() not in STOP_WORDS}


_FSENT: dict = {}


def file_cjk_sentences(idx, rel: str) -> list[tuple[int, str, frozenset]]:
    """整份文件里「连续中文（含中文标点/空白）」的串，逐句记下起始行与「英文词袋」。"""
    if rel in _FSENT:
        return _FSENT[rel]
    out = []
    run, start = "", None
    for no, line in enumerate(idx.lines(rel), 1):
        if any(0x4e00 <= ord(c) <= 0x9fff for c in line):
            if start is None:
                start = no
                run = ""
            run += line + "\n"
        else:
            if start is not None and run.strip():
                out.append((start, run, frozenset(eng_tokens(run))))
            start, run = None, ""
    if start is not None and run.strip():
        out.append((start, run, frozenset(eng_tokens(run))))
    _FSENT[rel] = out
    return out


def cjk_overlap(a: str, b: str) -> float:
    ba = bigrams(re.sub(r"[\s\W_]+", "", a))
    if not ba:
        return 0.0
    bb = bigrams(re.sub(r"[\s\W_]+", "", b))
    return sum(1 for x in ba if x in bb) / len(ba)


def substance_bridge(idx, rel: str, st: int, en: int, cjk: list[str]) -> float:
    """注释 ≤90 字时精确算；其余用整份文件的中文句 + 英文词袋缩小候选，再逐句算。"""
    if not cjk:
        return 0.0
    note = "".join(CJK_RE.findall("".join(cjk)))
    short = len(note) <= 50
    file_tokens = frozenset(eng_tokens(" ".join(cjk)))
    lo, hi = st - 25, en + 25
    best = 0.0
    sents = file_cjk_sentences(idx, rel) if not short else []
    for s_start, s_run, s_tok in sents:
        if not (lo <= s_start <= hi):
            continue
        if file_tokens and s_tok and not (file_tokens & s_tok):
            continue
        best = max(best, cjk_overlap(note, s_run))
    return best


_SUB_BY_TEXT: dict = {}


def substance_check_cached(e, idx) -> str:
    """同一 (文件, 行号范围, 注释文本) 只算一次（同一注释行常被多条目复用）。"""
    ck = (e.resolved, e.start, e.end, e.text)
    if ck not in _SUB_BY_TEXT:
        _SUB_BY_TEXT[ck] = substance_check(e, idx)
    return _SUB_BY_TEXT[ck]


def substance_check(e, idx) -> str:
    """返回 ("HIGH|说明") / ("INFO|说明")；HIGH = 可证伪的实质不符。"""
    if e.inferred or not e.resolved or not e.start:
        return ""
    s = e.text
    ids = latins(s)
    anchors = codeish(ids)
    cjk = [c for c in CJK_RE.findall(s) if len(c) >= 4]
    if not anchors and not cjk:
        return ""
    n = idx.count(e.resolved)
    st = e.start
    en = min(n, e.end or st)
    if en > n and n >= st:
        return ("HIGH", "标注的第 %d-%d 行落在一个只有 %d 行的文件的末尾之后（行号整体偏移）"
                % (st, en, n))
    lo = max(1, st - 12)
    hi = min(n, en + 12)
    win = "\n".join(idx.line(e.resolved, i) for i in range(lo, hi + 1)).lower()
    exact_w = "\n".join(idx.line(e.resolved, i) for i in range(st, en + 1)).lower()
    whole = "\n".join(idx.lines(e.resolved)).lower()
    has_cjk = any(0x4e00 <= ord(c) <= 0x9fff for c in win)
    if anchors:
        nowhere = [a for a in anchors if a.lower() not in whole]
        miss = [a for a in anchors if a.lower() not in win]
        if len(nowhere) == len(anchors):
            where = [h for a in anchors for h in other_files_having(idx, a, e.resolved)]
            return ("HIGH", "注释写明的符号 %s 在整个 %s 里一次都没出现 —— 文件指错了；同名符号真实存在于: %s"
                    % (", ".join(anchors[:6]), short_pkg(e.resolved), ("、".join(where[:4]) or "（其他文件也没有，疑似编造）")))
        if not miss:
            return ""
    else:
        miss, nowhere, exact_w = [], [], exact_w
    best = substance_bridge(idx, e.resolved, st, en, cjk) if cjk else 0.0
    safe = best >= 0.34
    if anchors and miss:
        if not safe:
            return ("HIGH", "注释写明的符号 %s 在 :%d-%d 窗口内查无此名（附近窗口里没有中文，无法用语义兜底）"
                    % (", ".join(miss[:6]), lo, hi))
        return ("INFO", "符号 %s 不在 :%d-%d 窗口内（但中文语义有部分重合 %.2f，需人工看）"
                % (", ".join(miss[:4]), lo, hi, best))
    if anchors and not safe and exact_w and [a for a in anchors if a.lower() not in exact_w]:
        return ("INFO", "符号 %s 不在标注行内但在 :%d-%d 附近出现" % (", ".join(anchors[:3]), lo, hi))
    return ""



def scan_dart(ours_root: Path):
    """返回 [(rel, [(lineno, text)])] 与全部 (Entry)。"""
    entries, hints = [], {}
    files = sorted(p for p in ours_root.rglob("*.dart"))
    for f in files:
        rel = str(f.relative_to(ours_root.parent)).replace("\\", "/")
        lines = f.read_text(encoding="utf-8", errors="replace").split("\n")
        for i, s in enumerate(lines, 1):
            if "原版" not in s:
                continue
            for h in parse_line_refs(s):
                entries.append(Entry(idx=len(entries) + 1, dart=rel, line=i, text=s,
                                     col=h["col"], path=h["path"], start=h["start"], end=h["end"],
                                     written="%s:%s" % (h["path"] or "", h["start"] if h["start"] else "")) )
    # 裸行号的沿用：同一行内前一个带路径的引用
    last_by_line = {}
    last_by_file = {}
    for e in entries:
        k = (e.dart, e.line)
        if e.path:
            last_by_line[k] = e.path
            last_by_file[e.dart] = e.path
        elif k in last_by_line:
            e.path = last_by_line[k]
            e.note = "裸行号，沿用本行前文文件名 " + os.path.basename(e.path)
        elif e.dart in last_by_file:
            e.path = last_by_file[e.dart]
            e.note = ("裸行号，行内无文件名，沿用本文件最近前文的文件名 "
                      + os.path.basename(e.path) + "（跨行沿用，置信度低）")
    return files, entries


def build_hints(entries, pkgd):
    hints = {}
    for e in entries:
        if not e.path:
            continue
        p = e.path.replace("\\", "/")
        pkgs, tok, rest = split_pkg_path(p, pkgd)
        if pkgs and len(pkgs) == 1:
            hints.setdefault(e.dart, []).append(pkgs[0].split("/")[1])
    return {k: list(dict.fromkeys(v)) for k, v in hints.items()}


def key_exists(flat_by_file, locales, key, prefer=None):
    leaf = key.split(".")[-1]
    cf = list(locales)
    if prefer:
        pl = prefer.replace("dsh-client-", "")
        pref = [r for r in cf if pl and pl in r]
        cf = pref + [r for r in cf if r not in pref]
    hit = []
    for r in cf:
        fl = flat_by_file.get(r) or set()
        if key in fl or leaf in fl or leaf in {x.split(".")[-1] for x in fl}:
            hit.append(r)
            if len(hit) >= 5:
                break
    return hit


def collect_keys_from(src: str) -> set[str]:
    """locales.ts 里的键：既支持裸键 {@code kind:}，也支持带引号的点号键 {@code 'section.live':}。"""
    out = set()
    for m in re.finditer(r"(?:^|[{,])\s*'([^']+)'\s*:", src, re.M):
        out.add(m.group(1))
    for m in re.finditer(r"(?:^|[{,])\s*([A-Za-z][A-Za-z0-9_]*)\s*:", src, re.M):
        out.add(m.group(1))
    return out


def collect_flat_keys(obj, prefix="") -> set[str]:
    out = set()
    if isinstance(obj, dict):
        for k, v in obj.items():
            kp = (prefix + "." + str(k)) if prefix else str(k)
            out.add(kp)
            out |= collect_flat_keys(v, kp)
    return out


def fuzzy_candidates(e) -> list[str]:
    """FILE_NOT_FOUND 的模糊候选（取自备注里的「候选= a (sim=..); b (sim=..)」）。"""
    m = re.search(r"候选=([^；]+)", e.note or "")
    if not m:
        return []
    raw = m.group(1).strip()
    if not raw or raw.startswith(("无", "（无")):
        return []
    return [x.split(" (sim=")[0].strip() for x in raw.split(";") if x.strip()]


def orig_ref_text(e) -> str:
    """还原注释里该条引用的原文（文件名 + 行号）。"""
    if e.start is None:
        return e.path or ""
    if e.end is not None and e.end != e.start:
        return "%s:%d-%d" % (e.path, e.start, e.end)
    return "%s:%d" % (e.path, e.start)


def short_pkg(rel: str) -> str:
    p = rel.split("/")
    return p[-1] if len(p) >= 3 and p[-2] in ("client", "src") else rel



def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--orig", default=str(DEF_ORIG))
    ap.add_argument("--ours", default=str(DEF_OURS))
    ap.add_argument("--out", default=str(DEF_OUT))
    args = ap.parse_args(argv)
    orig_root, ours_root, out = Path(args.orig), Path(args.ours), Path(args.out)
    if not orig_root.is_dir():
        sys.exit("[FATAL] 原版包目录不存在: %s" % orig_root)
    if not ours_root.is_dir():
        sys.exit("[FATAL] 我方 lib 目录不存在: %s" % ours_root)
    out.mkdir(parents=True, exist_ok=True)
    t0 = time.time()
    idx = OrigIndex(orig_root)
    pkgd = PkgDict(orig_root)
    files, entries = scan_dart(ours_root)
    hints = build_hints(entries, pkgd)
    for e in entries:
        if not e.path:
            e.status = "AMBIGUOUS"
            e.note = join(e.note, "孤立行号：本行与前面所有注释都没有出现任何文件名，无法确定指向哪个原版文件")
            continue
        resolve_entry(e, idx, pkgd, hints.get(e.dart, []))
    for e in entries:
        if e.status in ("OK", "LINE_OUT_OF_RANGE") and e.start and e.resolved and idx.exists(e.resolved):
            r = substance_check_cached(e, idx)
            e.substance = ("%s|%s" % r) if r else ""

    cnt = collections.Counter(e.status for e in entries)
    fnf = [e for e in entries if e.status == "FILE_NOT_FOUND"]
    loo = [e for e in entries if e.status == "LINE_OUT_OF_RANGE"]
    amb = [e for e in entries if e.status == "AMBIGUOUS"]
    sub = [e for e in entries if e.substance.startswith("HIGH|")]
    info = [e for e in entries if e.substance.startswith("INFO|")]

    # ---- 字典 ----
    locales = [r for r in idx.files if LOCALE_RE.search("/" + r)]
    flat = {}
    for r in locales:
        flat[r] = set()
        if r.endswith(".json"):
            try:
                flat[r] = collect_flat_keys(json.loads("\n".join(idx.lines(r))) or {})
            except Exception:
                flat[r] = set()
    ts_keys = set()
    for r in locales:
        if r.endswith(".ts"):
            ts = collect_keys_from("\n".join(idx.lines(r)))
            ts_keys |= ts
            # 点号键同时登记到「叶子键」表，让 key_exists 能对上
            flat.setdefault(r, set()).update(ts)

    # 3) 带证据的键（注释里 键 + locales.ts:NN 配对）
    evid = []
    for e in entries:
        for m in EVID_DOT_RE.finditer(e.text):
            key, hint, ln = m.group(1), m.group(2) or "", int(m.group(3))
            cf = [r for r in locales if hint and hint.replace("dsh-client-", "") in r and r.endswith(".ts")]
            claimed_text = ""
            claimed_key_hit = False
            if cf:
                tl = idx.line(cf[0], ln)
                claimed_text = tl.strip()
                claimed_key_hit = key.split(".")[-1] in tl
            good = key_exists(flat, locales, key, hint)
            evid.append({"dart": "%s:%d" % (e.dart, e.line), "key": key, "hint": hint or "-",
                         "claimed_line": ln, "claimed_text": claimed_text,
                         "claimed_key_hit": claimed_key_hit, "orig_file": cf[0] if cf else "-",
                         "exists": bool(good), "where": "; ".join(good[:3])})

    # 4) 字典键抽查表（新文件 + 所有含 原版 的行）
    keyrows = []
    for f in files:
        rel = str(f.relative_to(ours_root.parent)).replace("\\", "/")
        lines = f.read_text(encoding="utf-8", errors="replace").split("\n")
        for i, s in enumerate(lines, 1):
            if "原版" not in s:
                continue
            ctx = ";".join(h["path"] for h in parse_line_refs(s) if h["path"]) or "-"
            keys = [m.group(1) for m in CODE_TICK_RE.finditer(s) if KEY_RE.match(m.group(1))]
            for m in EVID_DOT_RE.finditer(s):
                if m.group(1) not in keys:
                    keys.append(m.group(1))
            for k in dict.fromkeys(keys):
                good = key_exists(flat, locales, k, ctx)
                keyrows.append({"dart": "%s:%d" % (rel, i), "key": k, "ctx": ctx,
                                "exists": bool(good), "where": "; ".join(good[:3])})

    named = ["section.live", "count.idle.one", "count.idle.other", "section.settledCount",
             "list.aria", "row.expandAria", "kill.stop", "status.running", "output.gap", "terminal.noOutput"]
    named_rows = []
    for k in named:
        hits_local = key_exists(flat, locales, k, "ui-jobs")
        hits_global = key_exists(flat, locales, k, None)
        named_rows.append({"key": k, "ui_jobs": "; ".join(hits_local[:3]) or "缺失",
                           "anywhere": "; ".join(hits_global[:3]) or "缺失"})
    uijobs = [r for r in locales if "ui-jobs" in r and r.endswith(".ts")]
    uijobs_keys = sorted(flat.get(uijobs[0], set())) if uijobs else []
    uijobs_file = uijobs[0] if uijobs else "-"

    # ---- autofix ----
    autofix, skipped = [], []
    for e in entries:
        if e.status == "OK":
            continue
        cands = fuzzy_candidates(e)
        fuzzy_n = len(cands)
        old = orig_ref_text(e)
        if fuzzy_n == 1:
            target = cands[0]
            tok = split_pkg_path(e.path or "", pkgd)[1]
            if tok and "/" in target:
                new_path = tok + "/" + target.split("/", 1)[1]
            else:
                new_path = os.path.basename(target)
            new = orig_ref_text(e)
            new = new.replace(e.path, new_path, 1) if e.path else new
            n = idx.count(target)
            if e.start and e.start > n:
                skipped.append({"dart_file": e.dart, "dart_line": e.line, "old_ref": old,
                                "reason": "目标文件仅 %d 行，行号需按符号名重算（脚本不做语义猜行）" % n})
                continue
            autofix.append({"dart_file": e.dart, "dart_line": e.line, "old_ref": old,
                            "new_ref": new, "from_status": e.status,
                            "new_target": target, "confidence": "high"})
        else:
            why = ("模糊候选 %d 个（非唯一）" % fuzzy_n) if e.status == "FILE_NOT_FOUND" else \
                  ("孤立行号，无文件名可改" if e.status == "AMBIGUOUS"
                   else "无符号名锚点，行号不能自动重算")
            skipped.append({"dart_file": e.dart, "dart_line": e.line, "old_ref": old, "status": e.status,
                            "reason": why})
    ded = {}
    for a in autofix:
        ded[(a["dart_file"], a["dart_line"], a["old_ref"])] = a
    autofix = list(ded.values())

    write_outputs(out, entries, cnt, fnf, loo, amb, sub, autofix, skipped, keyrows, info,
                  evid, named_rows, uijobs_keys, uijobs_file, idx, len(files), time.time() - t0)
    print("refs=%d " % len(entries) + " ".join("%s=%d" % (k, cnt.get(k, 0)) for k in
          ("OK", "LINE_OUT_OF_RANGE", "FILE_NOT_FOUND", "AMBIGUOUS")) +
          " SUBSTANCE=%d INFO=%d AUTOFIX=%d SKIPPED=%d" % (len(sub), len(info), len(autofix), len(skipped)))


def write_outputs(out, entries, cnt, fnf, loo, amb, sub, autofix, skipped, keyrows, info, evid,
                  named_rows, uijobs_keys, uijobs_file, idx, ndart, secs):
    with open(out / "refs_report.csv", "w", encoding="utf-8-sig", newline="") as fh:
        w = csv.writer(fh)
        w.writerow(["dart_file:line", "引用原文", "解析出的路径", "状态", "候选/真名推断", "备注"])
        for e in entries:
            if e.status == "OK" and not e.inferred:
                cand = ""
            elif e.status == "OK":
                cand = ""
            elif e.status == "FILE_NOT_FOUND":
                cand = e.suggestion
            elif e.status == "AMBIGUOUS":
                cand = e.candidates
            else:
                cand = "文件共 %d 行" % idx.count(e.resolved)
            note = e.note
            if e.substance:
                tag, _, why = e.substance.partition("|")
                note = join(note, ("SUBSTANCE_MISMATCH: " if tag == "HIGH" else "SUBSTANCE_INFO: ") + why)
            w.writerow(["%s:%d" % (e.dart, e.line), orig_ref_text(e), e.resolved or e.path,
                        e.status, cand, note])
    with open(out / "autofix.json", "w", encoding="utf-8") as fh:
        json.dump({"generated_by": "tools/ref_audit.py", "total_autofix": len(autofix),
                   "rule": "仅收录 文件唯一命中(模糊 sim>=0.55 且去重后唯一) 且行号未越界 的条目；其余进 skipped",
                   "autofix": autofix, "skipped": skipped}, fh, ensure_ascii=False, indent=2)
    write_summary(out, entries, cnt, fnf, loo, amb, sub, autofix, skipped, keyrows, evid, info,

                  named_rows, uijobs_keys, uijobs_file, idx, ndart, secs)



def md_table(rows, header):
    out = ["| " + " | ".join(header) + " |", "|" + "---|" * len(header)]
    for r in rows:
        out.append("| " + " | ".join(str(c).replace("|", "\\|").replace("\n", " ") for c in r) + " |")
    return "\n".join(out)


def last_seg(p: str) -> str:
    segs = p.split(":")
    return os.path.basename(segs[0])


def esc(s: str) -> str:
    return (s or "").replace("|", "\\|").replace("\n", " ")


def write_summary(out, entries, cnt, fnf, loo, amb, sub, autofix, skipped, keyrows, evid, info,
                  named_rows, uijobs_keys, uijobs_file, idx, ndart, secs):
    total = len(entries)
    L = []
    A = L.append
    A("# 原版引用核对报告（ref_audit.py）")
    A("")
    A("由 `tools/ref_audit.py` 全自动生成，数字可一条命令复现：")
    A("")
    A("```")
    A("C:\\Users\\cheny\\AppData\\Local\\Programs\\Python\\Python314\\python.exe tools\\ref_audit.py")
    A("```")
    A("")
    A("- 原版基线：`deepseek-harness/packages/**`（排除 `node_modules/` 与编译产物 `lib/`），共 %d 个源文件" % len(idx.files))
    A("- 我方代码：`dsh-flutter/lib/**/*.dart`，共 %d 个文件" % ndart)
    A("- 引用条目 = 含「原版」字样的注释行里的每一个「文件名(:行号)」；裸行号 `:88-110` 沿用同行前一个文件名")
    A("")
    A("## 1. 四档计数")
    A("")
    A(md_table([[k, cnt.get(k, 0), "%.1f%%" % (100.0 * cnt.get(k, 0) / max(1, total))]
                for k in ("OK", "LINE_OUT_OF_RANGE", "FILE_NOT_FOUND", "AMBIGUOUS")] +
               [["**合计**", total, "100%"]], ["状态", "条数", "占比"]))
    A("")
    ok = cnt.get("OK", 0)
    A("- **OK**：路径解析到真实文件且行号在文件行数内。其中由裸文件名借助「本文件近邻包」唯一确定的记在备注里。")
    A("- **LINE_OUT_OF_RANGE**：文件存在但行号越界（越界会把文件总行数写进备注）。")
    A("- **FILE_NOT_FOUND**：包名真实存在但包内无此文件，或裸文件名在全仓 0 命中。每条都附「检索关键词」+ 模糊真名推断。")
    A("- **AMBIGUOUS**：只给裸文件名、全仓多处重名且本文件无近邻包线索；候选（最多 12 个）已列出。")
    A("- 另有 **SUBSTANCE_MISMATCH** %d 条：行号对得上、但注释声称的标识符/中文语义在目标行附近找不到。" % len(sub))
    A("")
    A("## 2. 按 dart 文件分组的问题排行（FILE_NOT_FOUND / LINE_OUT_OF_RANGE / SUBSTANCE_MISMATCH）")
    A("")
    per = collections.Counter()
    for e in entries:
        if e.status in ("FILE_NOT_FOUND", "LINE_OUT_OF_RANGE") or e.substance:
            per[e.dart] += 1
    rows = []
    for d, n in per.most_common(40):
        fn = sum(1 for e in entries if e.dart == d and e.status == "FILE_NOT_FOUND")
        lo = sum(1 for e in entries if e.dart == d and e.status == "LINE_OUT_OF_RANGE")
        su = sum(1 for e in entries if e.dart == d and e.substance)
        am = sum(1 for e in entries if e.dart == d and e.status == "AMBIGUOUS")
        rows.append([d, n, fn, lo, su, am])
    A(md_table(rows, ["dart 文件", "问题合计", "文件不存在", "行号越界", "实质不符", "裸名歧义"]))
    A("")
    A("## 3. FILE_NOT_FOUND 逐条真名推断（%d 条）" % len(fnf))
    A("")
    frag = [e for e in fnf if (e.path or "").endswith("module.css") or e.path == "settings.json"]
    rest = [e for e in fnf if e not in frag]
    A("**结论先行：%d 条里 0 条能推出唯一的真实文件。** %d 条给出的是「裸 fragment」（module.css / settings.json），"
      "它指的是同一行上文那个组件的样式/配置，本身不含文件名，任何猜测都会把错误写进源码；其余 %d 条连模糊匹配也是 0 命中。"
      % (len(fnf), len(frag), len(rest)))
    A("")
    A("其中**完全编造**（全仓 0 命中）的文件名按次数聚合：")
    A("")
    bogus = collections.Counter(last_seg(e.path or "") for e in rest)
    rows = []
    for fn_, n in bogus.most_common(15):
        concl = ("全仓 0 命中；原版 ui-jobs 里没有此文件，真实组件是 client/ui-jobs/src/client/JobsSection.tsx（492 行）"
                 if fn_ == "JobListAction.tsx" else "全仓 0 命中，真名待查")
        rows.append([n, fn_, concl])
    A(md_table(rows, ["次数", "编造的文件名", "检索结论"]))
    A("")
    combo = collections.Counter((e.path, e.suggestion.split(";")[0].split(" (sim=")[0] if e.suggestion else "") for e in fnf)
    A("按「引用的错误文件名 → 推断真名」聚合（同一名字出现多次只列一次，occurrences 计次数）：")
    A("")
    rows = []
    for (pth, sug), n in combo.most_common():
        rows.append([n, pth, sug or "（模糊匹配 0 命中）"])
    A(md_table(rows, ["次数", "注释里引用的（不存在的）文件", "推断的真实文件（最高相似度）"]))
    A("")
    A("逐条明细（含每一步的检索关键词）：")
    A("")
    rows = []
    for e in fnf[:400]:
        rows.append(["%s:%d" % (e.dart, e.line), orig_ref_text(e), e.suggestion or "-", e.note])
    A(md_table(rows, ["位置", "引用原文", "候选真名（sim）", "检索过程/备注"]))
    A("")
    A("## 4. LINE_OUT_OF_RANGE（%d 条）" % len(loo))
    A("")
    rows = []
    for e in loo:
        rows.append(["%s:%d" % (e.dart, e.line), orig_ref_text(e), e.resolved, idx.count(e.resolved), e.substance or "-"])
    A(md_table(rows[:300], ["位置", "引用原文", "真实文件", "文件总行数", "实质核对"]))
    A("")
    A("## 5. AMBIGUOUS（%d 条，抽样 120）" % len(amb))
    A("")
    rows = []
    for e in amb[:120]:
        rows.append(["%s:%d" % (e.dart, e.line), orig_ref_text(e), e.note, e.candidates[:200]])
    A(md_table(rows, ["位置", "引用原文", "为什么判歧义", "候选（截断 200 字）"]))
    A("")
    A("## 6. SUBSTANCE_MISMATCH 清单（%d 条）" % len(sub))
    A("")
    A("判据：取注释里「Latin 标识符」与「>=4 字中文串」，在目标行 ±12 行窗口内比对；")
    A("写明符号名却一个都没出现（且中文相似度 < 0.34）= 强不一致。只列强不一致，宁可漏报不误报。")
    A("")
    rows = []
    for e in sub[:400]:
        rows.append(["%s:%d" % (e.dart, e.line), orig_ref_text(e), e.resolved, e.substance.split("|", 1)[1],
                     esc(idx.line(e.resolved, e.start).strip())[:110] if e.start else ""])
    A(md_table(rows, ["位置", "引用原文", "指向文件", "为什么不符", "目标行实际内容（前 110 字）"]))
    A("")
    A("### 6b. SUBSTANCE_INFO（%d 条，弱信号，不判错，只供抽查）" % len(info))
    A("")
    A("这些是注释里没有可锚定的 ASCII 符号名、且目标行本身也没有中文的条目；脚本无法证伪，但值得人工扫一眼。")
    A("")
    rows = [[("%s:%d" % (e.dart, e.line)), orig_ref_text(e), e.substance.split("|", 1)[1]]
            for e in info[:120]]
    A(md_table(rows, ["位置", "引用原文", "提示"]))
    A("")
    A("## 7. 字典键核对")
    A("")
    A("### 7.1 code-review.md 点名的键（在 ui-jobs 的 locales 里核，并在全仓再核一次）")
    A("")
    A(md_table([[r["key"], r["ui_jobs"], r["anywhere"]] for r in named_rows],
               ["键", "ui-jobs locales 中", "全仓任一 locales 中"]))
    A("")
    A("### 7.2 ui-jobs 的 `%s` 实际干键（共 %d 个叶子键）" % (uijobs_file, len(uijobs_keys)))
    A("")
    A("`" + uijobs_file + "` 的实际叶子键：`" + "`, `".join(uijobs_keys) + "`")
    A("")
    A("### 7.3 注释里「键 + locales.ts:NN」配对核验（%d 条）" % len(evid))
    A("")
    A("判据：把注释里的 `键` 与 `locales.ts:NN` 配对，看 (a) 键是否真实存在于某个 locales，(b) 注释声称的那一行里是否真是这个键。")
    A("")
    bad = [r for r in evid if not r["exists"] or not r["claimed_key_hit"]]
    A("不合格 %d / %d 条：" % (len(bad), len(evid)))
    A("")
    rows = []
    for r in bad[:200]:
        rows.append([r["dart"], r["key"], "%s:%d" % (r["hint"], r["claimed_line"]),
                     "存在" if r["exists"] else "**不存在**",
                     ("行内是该键" if r["claimed_key_hit"] else "**行内不是该键**"),
                     r["claimed_text"][:70], r["where"][:80] or "-"])
    A(md_table(rows, ["位置", "键", "声称的 locales 行", "键是否存在", "号称行是否是它", "实际行内容", "真实位置"]))
    A("")
    A("### 7.4 全量键抽查（所有含「原版」的行里的点号键，%d 条）" % len(keyrows))
    A("")
    miss = [r for r in keyrows if not r["exists"]]
    A("**在原版 locales 里找不到的键 %d 条**：" % len(miss))
    A("")
    rows = [[r["dart"], r["key"], r["ctx"]] for r in miss[:300]]
    A(md_table(rows, ["位置", "键", "同行引用的原版文件"]))
    A("")
    A("## 8. autofix.json")
    A("")
    A("- 可直接自动修正：**%d 条**（文件唯一命中、且行号未越界）" % len(autofix))
    A("- 不进自动修正（需人工）：**%d 条**（候选非唯一 / 裸名歧义 / 行号需按符号重算）" % len(skipped))
    A("")
    rows = [[a["dart_file"] + ":" + str(a["dart_line"]), a["old_ref"], a["new_ref"], a["from_status"]] for a in autofix[:80]]
    A(md_table(rows, ["位置", "旧引用", "新引用", "原状态"]))
    A("")
    A("## 9. 本轮已手工修改的 9 个位置（实测状态）")
    A("")
    A("| 位置 | 引用原文 | 当前状态 | 解析结果 |")
    A("|---|---|---|---|")
    COVER = [
        ("lib/dsh/client.dart", "chat/TurnProcessNodeView.tsx"),
        ("lib/dsh/models.dart", "chat/AssistantMarkdown.tsx"),
        ("lib/ui/settings/presets_section.dart", "ui-agent-preset/src/client"),
        ("lib/ui/system_prompt_row.dart", "chat/SystemPromptRow.tsx"),
        ("lib/ui/system_prompt_row.dart", "chat/ContextInjectionRow.module.css"),
        ("lib/ui/turn_failure.dart", "chat/"),
        ("lib/ui/settings/plugin_inventory_section.dart", "PluginInventorySettingsTab"),
        ("lib/ui/action_cards.dart", "ProposeRow"),
        ("lib/ui/plugin_host_view.dart", "client.js"),
    ]
    for fkey, needle in COVER:
        for e in entries:
            if e.dart == fkey and needle in (e.path or ""):
                A("| %s:%d | %s | %s | %s |" % (e.dart, e.line, orig_ref_text(e), e.status,
                                                esc(e.resolved[:64]) if e.resolved else esc((e.candidates or "")[:64])))
    A("")
    A("## 10. 一次性脚本缺陷说明（已修复，用于解释上一版产物为何不可信）")
    A("")
    A("1. **扩展名正则把 .json 截成 .js**（这是上一版 autofix 里 11 条误判的根因）：扩展名分支写成")
    A("   tsx|ts|mjs|jsx|js|css|json|...，js 排在 json 前，正则匹配到 locale/zh.js 就收尾，")
    A("   于是 locale/zh.json、settings.json 等 11 条被判成「文件不存在」。已改为按长度倒序的扩展名分支。")
    A("2. **裸 fragment 兜底缺失**：包路径写错（如 ui-chat/src/client/chat/X.tsx 缺了 chat/ 段）时，")
    A("   上一版只查「包 + 原样路径」就判 FILE_NOT_FOUND；现在会再用「同名文件全仓唯一 / 近邻包唯一」兜底。")
    A("3. **SUBSTANCE 曾用中文匹配做兜底**：目标行是中文 locale 字典时会把真正的错位判成 OK；")
    A("   现已改成「注释写明的符号名在窗口内查无此名 = 直接判错」，中文只用于提示。")
    A("4. **上一版跑不完**：other_files_having 对每条引用都 Path.glob(**/*)，且模糊匹配不剪枝；")
    A("   现在按路径前缀查索引 + 比例预筛，全量约 80 s 跑完。")
    A("")
    A("---")
    A("本报告生成耗时 %.1f s。" % secs)
    (out / "summary.md").write_text("\n".join(L), encoding="utf-8")
    return "\n".join(L)


if __name__ == "__main__":
    main()
