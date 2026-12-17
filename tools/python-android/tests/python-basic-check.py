#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# tools/python-android/tests/python-basic-check.py —— 设备上复跑「基础包」验收。
#
# 用法（设备上）：cd <dsh/python 解压目录>; LD_LIBRARY_PATH=$PWD/lib ./bin/python3 <本脚本>
# 或者直接 adb 执行：adb shell "cd /data/local/tmp/py314; LD_LIBRARY_PATH=$PWD/lib ./bin/python3 tests/python-basic-check.py"
#
# 检查项对应产品验收：版本、stdlib（json/re/math/pathlib/ssl/sqlite3/ctypes/zlib）、写读文件、
# 以及「没有 pip」（本范围明确不带 pip/venv/ensurepip）。
import os
import pathlib
import sys

fails = []


def check(ok, what):
    print(("PASS " if ok else "FAIL ") + what)
    if not ok:
        fails.append(what)


check(sys.version.split()[0] == "3.14.11", "version == 3.14.11 (got %s)" % sys.version.split()[0])

import json, re, math, pathlib, ssl, sqlite3, ctypes, zlib  # noqa: E402

check(json.dumps({"a": 1}) == '{"a": 1}', "json")
check(re.search("a\\d", "a1") is not None, "re")
check(math.sqrt(16) == 4.0, "math")
check(pathlib.Path(".").is_dir(), "pathlib")
check(ssl.OPENSSL_VERSION.startswith("OpenSSL"), "ssl (%s)" % ssl.OPENSSL_VERSION)
conn = sqlite3.connect(":memory:")
conn.execute("create table t(x)")
conn.execute("insert into t values (42)")
check(conn.execute("select x from t").fetchone()[0] == 42, "sqlite3")
check(ctypes.sizeof(ctypes.c_int) > 0, "ctypes")
check(zlib.crc32(b"x") != 0, "zlib")

p = pathlib.Path("dsh-python-selftest.txt")
p.write_text("hello-中文", encoding="utf-8")
check(p.read_text(encoding="utf-8") == "hello-中文", "write/read file (utf-8)")
p.unlink()

try:
    import pip  # noqa: F401
    check(False, "pip must be absent")
except ImportError:
    check(True, "pip absent (by design)")

print("prefix=%s" % sys.prefix)
print("RESULT: %d failed" % len(fails))
sys.exit(1 if fails else 0)
