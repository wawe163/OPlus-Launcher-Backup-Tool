#!/system/bin/sh
# weiwei牛 手机助手 —— 桌面整理（OplusLauncher / launcher.db 读写）
# 用法（全部需 root）：
#   sh launcher.sh check                 环境自检：sqlite3 / 库路径 / 表 / UID / 现有文件夹数与图标数
#   sh launcher.sh read                  导出当前桌面行（制表符分隔：_id itemType container screen cellX cellY rank title intent）
#   sh launcher.sh apply <plan.sql>      备份库 → 停桌面 → 写库 → 校验 → 恢复权限 → 提示回桌面
#   sh launcher.sh rollback [file]       用最近（或指定）备份回滚桌面库
#   sh launcher.sh stats                 现场统计文件夹数 / 已归入文件夹的图标数
#
# 关键点（来自真机验证）：
#   · 库在 /data/user_de/0/<桌面包>/databases/launcher.db，表 singledesktopitems
#   · 写库前必须让桌面进程彻底退出（force-stop 后轮询 pidof 为空，必要时 kill -9），否则内存旧布局会回写覆盖
#   · 覆盖后必须删 -wal/-shm/-journal，否则残留事务重放会把改动冲掉
#   · 覆盖后 chown 桌面包 UID + restorecon + chmod 660

MOD_DIR=$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)
[ -z "$MOD_DIR" ] && MOD_DIR=/data/adb/modules/weiwei.backup
BK_ROOT=/storage/emulated/0/backup
TMP=/data/local/tmp
TABLE=singledesktopitems
PKGS="com.android.launcher com.oplus.launcher com.android.launcher3 com.oppo.launcher com.coloros.launcher"

find_sqlite() {
  # 逐个候选实际跑一次 --version，能跑才算（模块自带的 bin/sqlite3 是静态 aarch64，优先级最高）
  for b in "$MOD_DIR/bin/sqlite3" "$MOD_DIR/bin/sqlite3.4k" /data/adb/ksu/bin/sqlite3 /data/adb/magisk/sqlite3 \
           $(ls /data/adb/modules/*/bin/sqlite3 /data/adb/modules/*/system/bin/sqlite3 2>/dev/null) \
           /system/bin/sqlite3 /system/xbin/sqlite3 /system/bin/toybox-sqlite3; do
    [ -f "$b" ] || continue
    # zip 安装后经常是 0644：先自己补执行位（root 下一定成功）
    [ -x "$b" ] || chmod 755 "$b" 2>/dev/null
    [ -x "$b" ] || continue
    if [ -n "$("$b" --version 2>/dev/null)" ]; then
      echo "$b"; return 0
    fi
  done
  # 系统里的 sqlite3 也可能是 0644
  for b in /system/bin/sqlite3 /system/xbin/sqlite3; do
    [ -f "$b" ] && [ ! -x "$b" ] && chmod 755 "$b" 2>/dev/null
  done
  c=$(command -v sqlite3 2>/dev/null)
  if [ -n "$c" ] && [ -x "$c" ] && [ -n "$("$c" --version 2>/dev/null)" ]; then echo "$c"; return 0; fi
  return 1
}

find_db() {
  for p in $PKGS; do
    for base in /data/user_de/0 /data/user/0 /data/data; do
      d="$base/$p/databases/launcher.db"
      [ -f "$d" ] && { echo "$d"; return 0; }
    done
  done
  return 1
}

# 库路径 → 桌面包名
pkg_of_db() {
  echo "$1" | awk -F/ '{ for (i=1;i<=NF;i++) if ($i=="databases") print $(i-1) }'
}

stop_ui() {
  _pkg="$1"
  [ -z "$_pkg" ] && return 0
  am force-stop "$_pkg" >/dev/null 2>&1
  _i=0
  while [ $_i -lt 40 ]; do
    [ -z "$(pidof "$_pkg" 2>/dev/null)" ] && return 0
    sleep 0.1 2>/dev/null || sleep 1
    _i=$((_i + 1))
  done
  _pid=$(pidof "$_pkg" 2>/dev/null)
  [ -n "$_pid" ] && kill -9 $_pid 2>/dev/null
  _i=0
  while [ $_i -lt 20 ]; do
    [ -z "$(pidof "$_pkg" 2>/dev/null)" ] && return 0
    sleep 0.1 2>/dev/null || sleep 1
    _i=$((_i + 1))
  done
  return 1
}

file_uid() {
  _u=$(stat -c %u "$1" 2>/dev/null)
  if [ -z "$_u" ]; then
    _u=$(ls -ln "$1" 2>/dev/null | awk '{print $3}')
  fi
  echo "$_u"
}

cmd_check() {
  SQ=$(find_sqlite 2>/dev/null)
  echo "SQLITE=$SQ"
  DB=$(find_db) || DB=""
  echo "DB=$DB"
  if [ -z "$DB" ]; then
    echo "ERR=未找到 launcher.db（桌面包不在候选列表里，或本机不是 ColorOS 桌面）"
    return 1
  fi
  PKG=$(pkg_of_db "$DB")
  echo "PKG=$PKG"
  echo "UID=$(file_uid "$DB")"
  if [ -z "$SQ" ]; then
    echo "DIAG_BIN=$(ls -l "$MOD_DIR/bin/sqlite3" 2>/dev/null | awk '{print $1" "$5}')"
    echo "DIAG_RUN=$("$MOD_DIR/bin/sqlite3" --version 2>&1 | head -1)"
    echo "DIAG_RUN4K=$("$MOD_DIR/bin/sqlite3.4k" --version 2>&1 | head -1)"
    echo "ERR=未找到可用的 sqlite3（模块自带执行失败，系统也没有）"
    return 1
  fi
  SQVER=$("$SQ" --version 2>&1 | head -1)
  echo "SQVER=$SQVER"
  if [ -z "$SQVER" ]; then
    echo "ERR=sqlite3 无法运行（$SQ）"
    return 1
  fi
  TB=$("$SQ" "$DB" "SELECT name FROM sqlite_master WHERE type='table' AND name='$TABLE';" 2>/dev/null)
  if [ -z "$TB" ]; then
    echo "ERR=库结构不是单层桌面（没找到 $TABLE 表），暂不支持这种 ROM"
    return 1
  fi
  echo "TABLE=$TB"
  echo "VERSION=$("$SQ" "$DB" 'PRAGMA user_version;' 2>/dev/null)"
  echo "FOLDERS=$("$SQ" "$DB" 'SELECT count(*) FROM singledesktopitems WHERE itemType=3;' 2>/dev/null)"
  echo "ICONS=$("$SQ" "$DB" 'SELECT count(*) FROM singledesktopitems WHERE itemType=0;' 2>/dev/null)"
  echo "DOCK=$("$SQ" "$DB" 'SELECT count(*) FROM singledesktopitems WHERE container=-101;' 2>/dev/null)"
  echo "OK=1"
}

cmd_read() {
  SQ=$(find_sqlite 2>/dev/null) || { echo "ERR=本机没有 sqlite3"; return 1; }
  DB=$(find_db 2>/dev/null) || { echo "ERR=未找到 launcher.db"; return 1; }
  "$SQ" -separator "	" "$DB" \
    "SELECT _id,itemType,ifnull(container,-100),ifnull(screen,0),ifnull(cellX,''),ifnull(cellY,''),ifnull(rank,0),ifnull(title,''),ifnull(intent,'') FROM singledesktopitems;" 2>/dev/null
}

cmd_stats() {
  SQ=$(find_sqlite 2>/dev/null) || return 1
  DB=$(find_db 2>/dev/null) || return 1
  echo "FOLDERS=$("$SQ" "$DB" 'SELECT count(*) FROM singledesktopitems WHERE itemType=3;')"
  echo "MOVED=$("$SQ" "$DB" 'SELECT count(*) FROM singledesktopitems WHERE itemType=0 AND container>0;')"
  echo "ROOT=$("$SQ" "$DB" 'SELECT count(*) FROM singledesktopitems WHERE itemType=0 AND container=-100;')"
}

cmd_apply() {
  plan="$1"
  [ -f "$plan" ] || { echo "ERR 缺少方案文件：$plan"; return 1; }
  SQ=$(find_sqlite) || { echo "ERR 本机没有 sqlite3"; return 1; }
  DB=$(find_db) || { echo "ERR 未找到 launcher.db"; return 1; }
  PKG=$(pkg_of_db "$DB")
  UID_=$(file_uid "$DB")
  mkdir -p "$BK_ROOT" 2>/dev/null
  stamp=$(date +%Y%m%d-%H%M%S)
  bak="$BK_ROOT/launcherdb-$stamp.db"

  echo "STEP 停桌面进程（$PKG）…"
  if ! stop_ui "$PKG"; then echo "ERR 桌面进程杀不掉，已中止（库未改动）"; return 1; fi

  cp "$DB" "$bak" || { echo "ERR 备份失败，已中止（库未改动）"; return 1; }
  echo "BACKUP $bak"

  cp "$DB" "$TMP/wf_l.db" || { echo "ERR 复制工作副本失败"; return 1; }
  "$SQ" "$TMP/wf_l.db" < "$plan" > "$TMP/wf_l.out" 2> "$TMP/wf_l.err"
  if [ $? -ne 0 ]; then
    echo "ERR 执行方案失败：$(cat "$TMP/wf_l.err" 2>/dev/null | head -3)"
    rm -f "$TMP/wf_l.db"
    return 1
  fi
  chk=$("$SQ" "$TMP/wf_l.db" 'PRAGMA integrity_check;' 2>/dev/null | head -1)
  if [ "$chk" != "ok" ]; then
    echo "ERR 新库校验不通过（$chk），已中止，原库未改动"
    rm -f "$TMP/wf_l.db"
    return 1
  fi

  # 覆盖回桌面库
  cp "$TMP/wf_l.db" "$DB" || { echo "ERR 覆盖桌面库失败"; return 1; }
  rm -f "$DB-wal" "$DB-shm" "$DB-journal"
  [ -n "$UID_" ] && chown "$UID_:$UID_" "$DB" 2>/dev/null
  restorecon "$DB" 2>/dev/null
  chmod 660 "$DB" 2>/dev/null
  rm -f "$TMP/wf_l.db"

  F=$("$SQ" "$DB" 'SELECT count(*) FROM singledesktopitems WHERE itemType=3;' 2>/dev/null)
  M=$("$SQ" "$DB" 'SELECT count(*) FROM singledesktopitems WHERE itemType=0 AND container>0;' 2>/dev/null)
  echo "OK folders=$F moved=$M backup=$bak"
  return 0
}

cmd_rollback() {
  SQ=$(find_sqlite) || { echo "ERR 本机没有 sqlite3"; return 1; }
  DB=$(find_db) || { echo "ERR 未找到 launcher.db"; return 1; }
  PKG=$(pkg_of_db "$DB")
  UID_=$(file_uid "$DB")
  src="$1"
  if [ -z "$src" ]; then
    src=$(ls -1t "$BK_ROOT"/launcherdb-*.db 2>/dev/null | head -1)
  fi
  [ -n "$src" ] && [ -f "$src" ] || { echo "ERR 没有可用备份（$BK_ROOT/launcherdb-*.db）"; return 1; }
  echo "STEP 停桌面进程（$PKG）…"
  if ! stop_ui "$PKG"; then echo "ERR 桌面进程杀不掉，已中止（库未改动）"; return 1; fi
  cp "$src" "$DB" || { echo "ERR 回滚覆盖失败"; return 1; }
  rm -f "$DB-wal" "$DB-shm" "$DB-journal"
  [ -n "$UID_" ] && chown "$UID_:$UID_" "$DB" 2>/dev/null
  restorecon "$DB" 2>/dev/null
  chmod 660 "$DB" 2>/dev/null
  echo "OK rollback=$src folders=$("$SQ" "$DB" 'SELECT count(*) FROM singledesktopitems WHERE itemType=3;' 2>/dev/null)"
}

case "$1" in
  check)    cmd_check ;;
  read)     cmd_read ;;
  stats)    cmd_stats ;;
  apply)    cmd_apply "$2" ;;
  rollback) cmd_rollback "$2" ;;
  *) echo "ERR 未知命令: $1"; exit 1 ;;
esac
