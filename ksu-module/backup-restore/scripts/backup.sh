#!/system/bin/sh
# weiwei牛 应用备份（手机端 root）
# 用法: WF_NODATA=1 / WF_NOCACHE=1 backup.sh <stamp> <pkg...>
#   WF_NODATA=1  只备份 APK，不打包私有数据
#   WF_NOCACHE=1 打包数据时排除 cache/、code_cache/、*.clog
# 落点: /storage/emulated/0/backup/<stamp>/<pkg>/  （APK + user/user_de/AndroidData 三类 tar.gz + meta.json）
# 压缩：tar 流 | gzip -1（实测 121MB 数据 5s -> 2s，体积 +6%；tar 失败时因 pipefail 不会生成半截包）
export PATH=/system/bin:/system/xbin:/vendor/bin
set -o pipefail 2>/dev/null || true

STAMP="$1"; shift
BKROOT="/storage/emulated/0/backup"
BK="$BKROOT/$STAMP"
mkdir -p "$BK" || { echo "FAIL cannot create $BK"; exit 1; }
TU=/data/user/0
TUD=/data/user_de/0
TD=/data/media/0/Android/data

# 打包一个数据目录：$1=输出文件 $2=父目录 $3=包名；成功返回 0，失败/空包清理并返回非 0
pack_dir() {
  _out="$1"; _parent="$2"; _pkg="$3"
  if tar -cf - $EX -C "$_parent" "$_pkg" 2>/dev/null | gzip -1 > "$_out" && [ -s "$_out" ]; then
    return 0
  fi
  rm -f "$_out"
  return 1
}

for PKG in "$@"; do
  [ -z "$PKG" ] && continue
  D="$BK/$PKG"
  mkdir -p "$D"
  # 注意：toybox tar 的 --exclude 必须带包名前缀（成员名形如 <pkg>/cache/...），且用目录本身 "pkg/cache" 才能整棵剪掉
  EX=""
  [ "$WF_NOCACHE" = "1" ] && EX="--exclude $PKG/cache --exclude $PKG/code_cache --exclude *.clog"

  # APK（base + splits）
  APKCNT=0
  for line in $(pm path "$PKG" 2>/dev/null); do
    apk="${line#package:}"
    if [ -n "$apk" ] && [ -f "$apk" ]; then
      cp "$apk" "$D/" && APKCNT=$((APKCNT+1))
    fi
  done

  # 打包前先停应用：运行中打包会把 sqlite/SharedPreferences 拷贝成半状态，恢复后一开就闪退
  am force-stop "$PKG" 2>/dev/null

  # 三类私有数据（空目录/无文件则跳过；WF_NODATA=1 时整体跳过）
  DUSER=""; DUDE=""; DDATA=""
  if [ "$WF_NODATA" != "1" ]; then
    if [ -d "$TU/$PKG" ] && [ -n "$(find "$TU/$PKG" -type f 2>/dev/null | head -1)" ]; then
      pack_dir "$D/user.tar.gz" "$TU" "$PKG" && DUSER="user"
    fi
    if [ -d "$TUD/$PKG" ] && [ -n "$(find "$TUD/$PKG" -type f 2>/dev/null | head -1)" ]; then
      pack_dir "$D/user_de.tar.gz" "$TUD" "$PKG" && DUDE="user_de"
    fi
    if [ -d "$TD/$PKG" ] && [ -n "$(find "$TD/$PKG" -type f 2>/dev/null | head -1)" ]; then
      pack_dir "$D/AndroidData.tar.gz" "$TD" "$PKG" && DDATA="data"
    fi
  fi

  # 元信息
  PKGINFO=$(dumpsys package "$PKG" 2>/dev/null)
  # 运行时/安装权限（重装后系统会回落到默认拒绝，恢复时要补回，否则很多应用启动即崩）
  PERMS=$(echo "$PKGINFO" | grep -oE '[a-zA-Z0-9_.]+\.permission\.[A-Z0-9_]+: granted=true' | sed 's/: granted=true//' | sort -u)
  if [ -n "$PERMS" ]; then
    echo "$PERMS" > "$D/perms.txt"
    PN=$(echo "$PERMS" | wc -l)
  else
    rm -f "$D/perms.txt"
    PN=0
  fi
  VC=$(echo "$PKGINFO" | grep -m1 versionCode= | sed 's/.*versionCode=\([0-9]*\).*/\1/')
  VN=$(echo "$PKGINFO" | grep -m1 versionName= | sed 's/.*versionName=\([^ ]*\).*/\1/')
  [ -z "$VC" ] && VC=0
  [ -z "$VN" ] && VN=""
  PERMS_JSON=$(echo "$PERMS" | awk 'NF{printf "%s\"%s\"", sep, $1; sep=","}')
  printf '{"pkg":"%s","versionCode":%s,"versionName":"%s","perms":[%s]}\n' "$PKG" "$VC" "$VN" "$PERMS_JSON" > "$D/meta.json"

  echo "OK $PKG apks=$APKCNT data=$DUSER,$DUDE,$DDATA perms=$PN"
done

echo "BACKUP_DONE $BK"