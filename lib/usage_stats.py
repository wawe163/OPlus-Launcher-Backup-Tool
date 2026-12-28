# -*- coding: utf-8 -*-
# 读取 Android 使用统计（UsageStats），输出 包名 -> {launches, lastUsed} 的 JSON
# 兼容：SQLite 库（usagestats-*.db）、按日期目录聚合的 XML、单个 XML
# 用法:
#   python usage_stats.py <db文件 | 目录 | xml文件>
# 失败/无数据时输出 {}，调用方回退到内置流行度排序。
#
# Copyright (C) 2026 weiwei牛
# Licensed under GPL-3.0-or-later. See LICENSE for details.
import sqlite3, sys, os, re, json, glob

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

# 包名 / launchCount / lastTimeUsed / totalTimeForeground 属性（XML 宽松匹配）
RE_PKG = re.compile(r'package(?:Name)?="([^"]+)"')
RE_LAUNCH = re.compile(r'launch(?:Count|count)="(\d+)"')
RE_LAST = re.compile(r'last(?:TimeUsed|TimeActive|timeUsed)="(\d+)"')
RE_TOTAL = re.compile(r'total(?:TimeForeground|TimeInForeground|timeTotal)="(\d+)"')


def _norm(out, pkg, launches, last, total):
    if not pkg:
        return
    prev = out.get(pkg)
    l = launches or 0
    t = last or 0
    tot = total or 0
    if prev:
        prev["launches"] += l
        prev["lastUsed"] = max(prev["lastUsed"], t)
        prev["totalTime"] += tot
    else:
        out[pkg] = {"launches": l, "lastUsed": t, "totalTime": tot}


def parse_xml_text(text, out):
    # 按 <package .../> 或 <package ...> 片段逐段匹配，避免跨标签串味
    for tag in re.findall(r'<package\b[^>]*?/>|<package\b[^>]*?>', text):
        m_p = RE_PKG.search(tag)
        m_l = RE_LAUNCH.search(tag)
        m_t = RE_LAST.search(tag)
        m_o = RE_TOTAL.search(tag)
        if m_p:
            _norm(out, m_p.group(1),
                  int(m_l.group(1)) if m_l else 0,
                  int(m_t.group(1)) if m_t else 0,
                  int(m_o.group(1)) if m_o else 0)


def parse_db(path, out):
    con = sqlite3.connect(path)
    cur = con.cursor()
    tables = [r[0] for r in cur.execute(
        "SELECT name FROM sqlite_master WHERE type='table'").fetchall()]
    target = None
    for cand in ("usage_stats", "usagestats", "events", "stats"):
        if cand in tables:
            target = cand
            break
    if not target:
        con.close()
        return
    cols = [c[1] for c in cur.execute(f"PRAGMA table_info({target})").fetchall()]
    def pick(names):
        for n in names:
            if n in cols:
                return n
        return None
    c_pkg = pick(["package_name", "package", "pkg"])
    c_launch = pick(["launch_count", "launchCount", "launches"])
    c_last = pick(["last_time_active", "lastTimeUsed", "last_time_used", "lastUsed"])
    c_total = pick(["total_time_used", "totalTimeForeground", "total_time_foreground"])
    if not c_pkg:
        con.close()
        return
    sel = [c_pkg]
    for c in (c_launch, c_last, c_total):
        if c:
            sel.append(c)
    rows = cur.execute(f"SELECT {','.join(sel)} FROM {target}").fetchall()
    idx = {c: i for i, c in enumerate(sel)}
    for row in rows:
        pkg = row[idx[c_pkg]]
        launches = row[idx[c_launch]] if c_launch else 0
        last = row[idx[c_last]] if c_last else 0
        total = row[idx[c_total]] if c_total else 0
        _norm(out, pkg, launches or 0, last or 0, total or 0)
    con.close()


def parse_usage_list(path, out):
    # /data/system/package-usage.list 文本持久化：首行版本号，后续 `pkg 数值列...`
    # 列含义随 ROM 略有差异，这里保守取：包名 + 行内最大时间戳作为 lastUsed，启动次数记 0。
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("PACKAGE_USAGE"):
                    continue
                parts = line.split()
                if len(parts) < 2:
                    continue
                pkg = parts[0]
                last = 0
                for cell in parts[1:]:
                    try:
                        v = int(cell)
                    except ValueError:
                        continue
                    if v > 1_000_000_000_000:  # 毫秒时间戳量级
                        last = max(last, v)
                _norm(out, pkg, 0, last, 0)
    except Exception:
        pass


def main():
    if len(sys.argv) < 2:
        print("usage: usage_stats.py <db|dir|xml|list>", file=sys.stderr)
        sys.exit(1)
    path = sys.argv[1]
    out = {}
    try:
        if os.path.isdir(path):
            files = glob.glob(os.path.join(path, "**", "*.xml"), recursive=True)
            dbs = glob.glob(os.path.join(path, "**", "*.db"), recursive=True)
            lists = glob.glob(os.path.join(path, "**", "*.list"), recursive=True)
            for f in files:
                try:
                    parse_xml_text(open(f, encoding="utf-8", errors="replace").read(), out)
                except Exception:
                    pass
            for d in dbs:
                try:
                    parse_db(d, out)
                except Exception:
                    pass
            for l in lists:
                parse_usage_list(l, out)
        elif path.lower().endswith(".db"):
            parse_db(path, out)
        elif path.lower().endswith(".list"):
            parse_usage_list(path, out)
        else:
            parse_xml_text(open(path, encoding="utf-8", errors="replace").read(), out)
    except Exception as e:
        sys.stderr.write(f"usage parse failed: {e}\n")
    print(json.dumps(out, ensure_ascii=True))


if __name__ == "__main__":
    main()
