# -*- coding: utf-8 -*-
# OHOME/OnePlus 桌面布局库读写（launcher.db）
# 用法:
#   python launcher_db.py read <db>            # 导出当前布局 JSON
#   python launcher_db.py folders <db>          # 仅列文件夹与归属
import sqlite3, sys, re, json, os, time

# 无控制台/GBK 环境下强制 UTF-8 输出，避免中文/生僻字导致 stdout 编码崩溃、输出为空
try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

INTENT_PKG = re.compile(r'component=([^/;]+)/')

def pkg_of(intent):
    if not intent: return None
    m = INTENT_PKG.search(intent)
    return m.group(1) if m else None

def connect(db):
    con = sqlite3.connect(db)
    con.row_factory = sqlite3.Row
    return con

def read_layout(db):
    con = connect(db)
    cur = con.cursor()
    items = []
    for r in cur.execute("SELECT * FROM singledesktopitems"):
        d = dict(r)
        items.append({
            "id": d["_id"], "title": d["title"], "type": d["itemType"],
            "container": d["container"], "screen": d["screen"],
            "cellX": d["cellX"], "cellY": d["cellY"], "rank": d["rank"],
            "pkg": pkg_of(d["intent"]), "intent": d["intent"],
        })
    folders = []
    for f in [i for i in items if i["type"] == 3]:
        members = [i for i in items if i["container"] == f["id"]]
        folders.append({
            "id": f["id"], "title": (f["title"] or "").strip(),
            "screen": f["screen"], "pkgs": [m["pkg"] for m in members if m["pkg"]],
            "titles": [m["title"] for m in members],
        })
    root = [i for i in items if i["container"] == -100]
    dock = [i for i in items if i["container"] == -101]
    con.close()
    return {
        "db": db,
        "total": len(items),
        "folders": folders,
        "root": [{"pkg": i["pkg"], "title": i["title"], "type": i["type"], "screen": i["screen"]} for i in root],
        "dock": [{"pkg": i["pkg"], "title": i["title"]} for i in dock],
    }

def main():
    if len(sys.argv) < 3:
        print("usage: launcher_db.py read|folders|apply <db> ...", file=sys.stderr); sys.exit(1)
    cmd, db = sys.argv[1], sys.argv[2]
    if cmd == "read":
        print(json.dumps(read_layout(db), ensure_ascii=True, indent=1))
    elif cmd == "folders":
        lay = read_layout(db)
        for f in lay["folders"]:
            print(f"[{f['id']}] {f['title']}  ({len(f['pkgs'])})")
            for p in f["pkgs"]:
                print("    ", p)
        print(f"\n根图标: {len([x for x in lay['root'] if x['type']==0])}  部件/卡片: {len([x for x in lay['root'] if x['type']!=0])}  Dock: {len(lay['dock'])}")
    elif cmd == "apply":
        # apply <src.db> <dst.db> <plan.json>
        plan = json.load(open(sys.argv[4], encoding="utf-8"))
        apply_layout(db, sys.argv[3], plan)
    elif cmd == "stats":
        # stats <db>  现场统计文件夹数 / 已归入文件夹的图标数
        con = connect(db); cur = con.cursor()
        fid_rows = cur.execute("SELECT _id FROM singledesktopitems WHERE itemType=3").fetchall()
        fids = [r[0] for r in fid_rows]
        if fids:
            ph = ",".join("?" for _ in fids)
            moved = cur.execute(
                f"SELECT COUNT(*) FROM singledesktopitems WHERE itemType=0 AND container IN ({ph})",
                fids).fetchone()[0]
        else:
            moved = 0
        con.close()
        print(json.dumps({"folders": len(fids), "moved": moved}, ensure_ascii=True))
    elif cmd == "snapshot":
        # snapshot <db> <out.json>  导出位置/顺序蓝图（跨设备迁移用）
        snap = build_snapshot(db)
        out = sys.argv[3]
        with open(out, "w", encoding="utf-8") as fp:
            json.dump(snap, fp, ensure_ascii=False, indent=1)
        print(json.dumps({"folders": len(snap["folders"]), "root": len(snap["root"]),
                          "dock": len(snap["dock"]), "widgets": snap["widgetCount"], "out": out},
                         ensure_ascii=True))
    elif cmd == "restore-layout":
        # restore-layout <src.db> <dst.db> <snapshot.json>  按蓝图重建位置
        snap = json.load(open(sys.argv[4], encoding="utf-8"))
        stat = apply_snapshot(db, sys.argv[3], snap)
        print(json.dumps(stat, ensure_ascii=True))
    else:
        print(f"未知命令: {cmd}", file=sys.stderr); sys.exit(1)


def apply_layout(src_db, dst_db, plan):
    """按 plan 生成分组后的新库副本。plan: {"categories":[{"name":..,"pkgs":[...]}]}
    保留 Dock(-101)、部件(107)、卡片(100)；其余应用图标按类别归入新建文件夹。"""
    import shutil
    shutil.copyfile(src_db, dst_db)
    con = sqlite3.connect(dst_db); cur = con.cursor()

    # 包名 -> 图标行 _id 列表（同一包名可能有多个入口，如拨号/联系人）
    rows = cur.execute("SELECT _id, itemType, container, intent FROM singledesktopitems").fetchall()
    pkg_row = {}
    row_cont = {}
    icon_ids = []
    folder_ids = []
    for _id, t, cont, intent in rows:
        if t == 0:
            row_cont[_id] = cont
            pkg = pkg_of(intent)
            if pkg: pkg_row.setdefault(pkg, []).append(_id)
            icon_ids.append(_id)
        elif t == 3:
            folder_ids.append(_id)

    # 删除旧文件夹（图标行保留，稍后 UPDATE）
    cur.execute("DELETE FROM singledesktopitems WHERE itemType=3")
    con.commit()

    max_id = max(r[0] for r in rows)
    cats = plan.get("categories", [])
    folder_map = {}
    used = set()

    ROOT_COLS = 4   # 根桌面 4 列网格（cellX 0..3）
    FOLDER_COLS = 3 # 文件夹内部 3 列网格（对齐原始合法库）
    ROOT_ROWS = 6
    ROOT_PER_SCREEN = ROOT_COLS * ROOT_ROWS  # 每个根屏 24 格，分类文件夹可同屏
    now_ms = int(time.time() * 1000)

    for ci, cat in enumerate(cats):
        pkgs = cat.get("pkgs", [])
        if not pkgs: continue
        max_id += 1
        fid = max_id
        folder_map[cat["name"]] = fid
        # 文件夹落在根屏：前 12 个进主屏(screen=1)，其余进第 2 屏(screen=2)
        f_screen = 1 if ci < ROOT_PER_SCREEN else 2
        f_idx = ci if f_screen == 1 else ci - ROOT_PER_SCREEN
        fx = f_idx % ROOT_COLS
        fy = f_idx // ROOT_COLS
        # 新建文件夹行（type=3）；title 对齐合法库带不间断空格前缀，modified 写真实时间戳
        cur.execute("""INSERT INTO singledesktopitems
            (_id,title,intent,container,screen,cellX,cellY,vCellX,vCellY,spanX,spanY,itemType,
             appWidgetId,iconPackage,iconResource,icon,appWidgetProvider,modified,restored,
             profileId,rank,options,appWidgetSource,user_id,iconType,card_type,card_host_id,
             service_id,card_category,editable_attributes,theme_card_identification,recommendId)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
            (fid, "\xa0" + cat["name"], None, -100, f_screen, fx, fy, None, None, 1, 1, 3,
             -1, None, None, None, None, now_ms, 0, 0, ci, 0, -1, 0, None, -1, 1,
             None, -1, 0, 0, -1))
        rank = 0
        for pkg in pkgs:
            if pkg not in pkg_row or pkg in used: continue
            moved_any = False
            for rid in pkg_row[pkg]:
                cont = row_cont.get(rid)
                if cont == -101:  # Dock 入口保持原位，不进文件夹
                    continue
                cx = rank % FOLDER_COLS; cy = rank // FOLDER_COLS
                cur.execute("UPDATE singledesktopitems SET container=?, screen=?, rank=?, cellX=?, cellY=?, modified=? WHERE _id=?",
                            (fid, 0, rank, cx, cy, now_ms, rid))
                rank += 1
                moved_any = True
            if moved_any: used.add(pkg)

    # 未归入任何类别的图标留在根（Dock 行 container=-101 不动）
    cur.execute("UPDATE singledesktopitems SET container=-100 WHERE itemType=0 AND container NOT IN (SELECT _id FROM singledesktopitems WHERE itemType=3) AND container<>-101")

    # 根上残留图标紧凑重排：分类文件夹占前 N 格，图标紧随其后，按 4 列×6 行折屏，压缩桌面页数
    root_icons = cur.execute(
        "SELECT _id FROM singledesktopitems WHERE container=-100 AND itemType=0 ORDER BY screen, cellY, cellX"
    ).fetchall()
    slot = len(folder_map)
    for (_id,) in root_icons:
        cx = slot % ROOT_COLS
        cy = slot // ROOT_COLS
        sc = slot // ROOT_PER_SCREEN
        cur.execute("UPDATE singledesktopitems SET screen=?, cellX=?, cellY=?, modified=? WHERE _id=?",
                    (sc, cx, cy, now_ms, _id))
        slot += 1
    con.commit()

    n_folders = len(folder_map)
    n_moved = len(used)
    con.close()
    print(json.dumps({"folders": n_folders, "moved": n_moved, "dst": dst_db}, ensure_ascii=True))

# ---------------------------------------------------------------------
# 布局快照：导出与设备无关的“位置 + 顺序”蓝图，可迁移到新手机还原
# 蓝图只记录应用图标 / 文件夹 / Dock 的包名、标题、屏号、网格坐标与先后顺序；
# 部件、卡片、小工具依赖 widgetId 与账号，不纳入迁移。
# ---------------------------------------------------------------------

def clean_title(t):
    if not t: return ''
    return t.replace('\xa0', ' ').strip()

def _num(v):
    try: return int(v)
    except (TypeError, ValueError): return None

def build_snapshot(db):
    con = connect(db); cur = con.cursor()
    rows = cur.execute(
        "SELECT _id,title,intent,container,screen,cellX,cellY,rank,itemType FROM singledesktopitems"
    ).fetchall()

    folders = []
    frows = [r for r in rows if r[8] == 3]
    for f in frows:
        fid = f[0]
        members = []
        for m in [x for x in rows if x[3] == fid and x[8] == 0]:
            members.append({
                "pkg": pkg_of(m[2]), "title": clean_title(m[1]),
                "rank": _num(m[7]) or 0,
                "cellX": _num(m[5]), "cellY": _num(m[6]),
            })
        members.sort(key=lambda z: (z["rank"],
                                   z["cellY"] if z["cellY"] is not None else 0,
                                   z["cellX"] if z["cellX"] is not None else 0))
        folders.append({
            "title": clean_title(f[1]), "screen": _num(f[4]) if f[4] is not None else 1,
            "cellX": _num(f[5]), "cellY": _num(f[6]), "rank": _num(f[7]) or 0,
            "members": members,
        })
    folders.sort(key=lambda z: (z["screen"], z["rank"],
                                 z["cellY"] if z["cellY"] is not None else 0,
                                 z["cellX"] if z["cellX"] is not None else 0))

    root, dock, widgets = [], [], 0
    for r in rows:
        if r[8] == 0 and r[3] == -100:
            root.append({
                "pkg": pkg_of(r[2]), "title": clean_title(r[1]),
                "screen": _num(r[4]) if r[4] is not None else 0,
                "cellX": _num(r[5]), "cellY": _num(r[6]), "rank": _num(r[7]) or 0,
            })
        elif r[8] == 0 and r[3] == -101:
            dock.append({"pkg": pkg_of(r[2]), "title": clean_title(r[1])})
        elif r[8] != 0:
            widgets += 1
    root.sort(key=lambda z: (z["screen"], z["rank"],
                             z["cellY"] if z["cellY"] is not None else 0,
                             z["cellX"] if z["cellX"] is not None else 0))
    con.close()
    return {
        "schema": 1, "capturedAt": int(time.time() * 1000),
        "grid": {"rootCols": 4, "rootRows": 6, "folderCols": 3},
        "dock": dock, "root": root, "folders": folders, "widgetCount": widgets,
    }

def apply_snapshot(src_db, dst_db, snap):
    """按蓝图在 src_db 基础上重建位置，输出到 dst_db。
    蓝图有、当前库未安装的包记入 missing；当前库有、蓝图没有的图标留在根末尾。"""
    import shutil
    shutil.copyfile(src_db, dst_db)
    con = sqlite3.connect(dst_db); cur = con.cursor()
    rows = cur.execute("SELECT _id,itemType,container,intent FROM singledesktopitems").fetchall()

    pkg_row = {}
    dock_ids = set()
    for _id, t, cont, intent in rows:
        if t == 0:
            p = pkg_of(intent)
            if p: pkg_row.setdefault(p, []).append(_id)
            if cont == -101: dock_ids.add(_id)

    snap_pkgs = set()
    for d in snap.get("dock", []): snap_pkgs.add(d.get("pkg"))
    for d in snap.get("root", []): snap_pkgs.add(d.get("pkg"))
    for f in snap.get("folders", []):
        for m in f["members"]: snap_pkgs.add(m.get("pkg"))
    missing = sorted([p for p in snap_pkgs if p and p not in pkg_row])

    now_ms = int(time.time() * 1000)
    FOLDER_COLS = 3
    cur.execute("DELETE FROM singledesktopitems WHERE itemType=3")
    max_id = max(r[0] for r in rows)
    placed = set()

    # 1) 文件夹 + 成员（按蓝图位置与顺序）
    for fi, f in enumerate(snap.get("folders", [])):
        max_id += 1; fid = max_id
        f_screen = f.get("screen") or 1
        fx = f.get("cellX"); fy = f.get("cellY")
        if fx is None: fx = fi % 4
        if fy is None: fy = fi // 4
        cur.execute("""INSERT INTO singledesktopitems
            (_id,title,intent,container,screen,cellX,cellY,vCellX,vCellY,spanX,spanY,itemType,
             appWidgetId,iconPackage,iconResource,icon,appWidgetProvider,modified,restored,
             profileId,rank,options,appWidgetSource,user_id,iconType,card_type,card_host_id,
             service_id,card_category,editable_attributes,theme_card_identification,recommendId)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
            (fid, "\xa0" + f["title"], None, -100, f_screen, fx, fy, None, None, 1, 1, 3,
             -1, None, None, None, None, now_ms, 0, 0, fi, 0, -1, 0, None, -1, 1,
             None, -1, 0, 0, -1))
        rank = 0
        for m in f["members"]:
            p = m.get("pkg")
            if not p or p not in pkg_row: continue
            for rid in pkg_row[p]:
                if rid in dock_ids: continue
                cx = rank % FOLDER_COLS; cy = rank // FOLDER_COLS
                cur.execute("UPDATE singledesktopitems SET container=?, screen=?, rank=?, cellX=?, cellY=?, modified=? WHERE _id=?",
                            (fid, 0, rank, cx, cy, now_ms, rid))
                placed.add(rid)
            rank += 1

    # 2) 根图标按蓝图位置摆位
    for r0 in snap.get("root", []):
        p = r0.get("pkg")
        if not p or p not in pkg_row: continue
        for rid in pkg_row[p]:
            if rid in dock_ids: continue
            cur.execute("UPDATE singledesktopitems SET container=-100, screen=?, cellX=?, cellY=?, rank=?, modified=? WHERE _id=?",
                        (r0.get("screen") or 0, r0.get("cellX"), r0.get("cellY"),
                         r0.get("rank") or 0, now_ms, rid))
            placed.add(rid)

    # 3) 当前库有、蓝图未覆盖的图标：根末尾紧凑排（Dock 不动）
    rest = [r[0] for r in rows if r[1] == 0 and r[3] != -101 and r[0] not in dock_ids and r[0] not in placed]
    ROOT_COLS = 4; ROOT_PER_SCREEN = 24
    slot = 0
    for rid in rest:
        sc = slot // ROOT_PER_SCREEN
        cx = slot % ROOT_COLS; cy = slot // ROOT_COLS
        cur.execute("UPDATE singledesktopitems SET screen=?, cellX=?, cellY=?, modified=? WHERE _id=?",
                    (sc, cx, cy, now_ms, rid))
        slot += 1

    con.commit(); con.close()
    return {"folders": len(snap.get("folders", [])), "placed": len(placed),
            "missing": missing, "root": len(snap.get("root", [])), "dst": dst_db}

if __name__ == "__main__":
    main()
