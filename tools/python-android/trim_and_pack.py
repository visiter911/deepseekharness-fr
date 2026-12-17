#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# tools/python-android/trim_and_pack.py —— 从官方 Android 包裁出「基础包」并打 zip。
#
# 输入：python.org 的 python-<ver>-<triplet>-linux-android.tar.gz（解包后的 prefix/）
# 输出：dsh-flutter/assets/python/python-<ver>-<abi>.zip（只含 prefix 内容），
#       以及构建摘要（版本/文件数/未压缩与压缩后大小/sha256）。
#
# 裁剪原则（「基础包」而不是完整大包）：
#   * 去掉 test/（约 32 MB，占整包四成多）、tis 测试数据；
#   * 去掉 idlelib（IDLE）、tkinter（没有 Tk 原生库，import 必然失败）、turtledemo；
#   * 去掉 ensurepip 与 venv —— 本次范围明确不引入 pip；
#   * 去掉 include/（C 头文件）、pkgconfig、config-*、OpenSSL engines/ossl-modules；
#   * **保留** lib-dynload 全部原生扩展（ssl/sqlite3/ctypes/zlib/bz2/lzma/hashlib 都在这里），
#     以及 libpython/libssl/libcrypto/libsqlite3（官方自带 .so，不需要另找库）。
#
# 为什么用 zip：App 私有目录里直接 ZipInputStream 解压，单文件资产 + 完整性校验；
# 也避开 tar 的符号链接语义。
import argparse
import hashlib
import json
import os
import sys
import zipfile
from pathlib import Path

DEFAULT_VERSION = "3.14.11"

DROP_TOP = (
    "include",
    "lib/pkgconfig",
    "lib/engines-3",
    "lib/ossl-modules",
)

DROP_STDLIB = (
    "test",
    "tests",
    "idlelib",
    "tkinter",
    "turtledemo",
    "ensurepip",
    "site-packages",
    "venv",
    "__phello__",
    "pydoc_data",
)

DROP_DYNLOAD_PREFIXES = ("_ctypes_test",)


def dropped(rel):
    joined = rel.as_posix()
    for top in DROP_TOP:
        if joined == top or joined.startswith(top + "/"):
            return True
    parts = joined.split("/")
    if len(parts) >= 3 and parts[0] == "lib" and parts[1].startswith("python3"):
        if parts[2] in DROP_STDLIB:
            return True
        if parts[2].startswith("config-"):
            return True
        if parts[2] == "lib-dynload" and len(parts) >= 4:
            if Path(parts[3]).name.startswith(DROP_DYNLOAD_PREFIXES):
                return True
    return False


def collect(prefix):
    out = []
    for root, dirs, files in os.walk(prefix):
        rel_root = Path(root).relative_to(prefix)
        dirs[:] = [d for d in dirs if not dropped(rel_root / d)]
        for f in files:
            rel = rel_root / f
            if dropped(rel):
                continue
            out.append(rel)
    return sorted(out)


def sha256_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--prefix", required=True, help="官方包解包后的 prefix/ 目录")
    ap.add_argument("--abi", required=True, choices=["arm64", "x64"])
    ap.add_argument("--launcher", help="python3 launcher 可执行文件（包进 bin/python3）")
    ap.add_argument("--version", default=DEFAULT_VERSION)
    ap.add_argument("--out", required=True, help="输出 zip 路径")
    args = ap.parse_args()

    prefix = Path(args.prefix)
    if not (prefix / "lib").is_dir():
        print("不是官方包的 prefix 目录：%s" % prefix, file=sys.stderr)
        return 2
    files = collect(prefix)
    if not files:
        print("裁剪后没有任何文件，参数不对？", file=sys.stderr)
        return 2

    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    total = 0
    count = 0
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        # VERSION 条目：Flutter 安装器按它判断「版本变了要重解」（与 pwsh 的 VERSION 机制同形）。
        zi_ver = zipfile.ZipInfo("VERSION")
        zi_ver.external_attr = 0o644 << 16
        zi_ver.date_time = (1980, 1, 1, 0, 0, 0)
        zi_ver.compress_type = zipfile.ZIP_DEFLATED
        zf.writestr(zi_ver, args.version + "\n")
        count += 1
        for rel in files:
            src = prefix / rel
            if src.is_symlink():
                continue
            zf.write(src, rel.as_posix())
            total += src.stat().st_size
            count += 1
        if args.launcher:
            launcher = Path(args.launcher)
            zi = zipfile.ZipInfo("bin/python3")
            zi.external_attr = 0o755 << 16
            zi.date_time = (1980, 1, 1, 0, 0, 0)
            zi.compress_type = zipfile.ZIP_DEFLATED
            data = launcher.read_bytes()
            zf.writestr(zi, data)
            total += len(data)
            count += 1

    size = out.stat().st_size
    print(json.dumps({
        "abi": args.abi,
        "version": args.version,
        "files": count,
        "raw_bytes": total,
        "zip_bytes": size,
        "sha256": sha256_file(out),
    }, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
