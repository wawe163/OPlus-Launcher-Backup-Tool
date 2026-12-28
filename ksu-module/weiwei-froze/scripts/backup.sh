#!/system/bin/sh
# weiwei牛 应用备份（手机端 root）
# 用法: WF_NODATA=1 / WF_NOCACHE=1 backup.sh <stamp> <pkg...>
#   WF_NODATA=1  只备份 APK，不打包私有数据
#   WF_NOCACHE=1 打包数据时排除 cache/、code_cache/、*.clog
# 落点: /data/adb/wf-backup/<stamp>/<pkg>/  （APK + user/user_de/AndroidData 三类 tar.gz + meta.json）
export PATH=/system/bin:/system/xbin:/vendor/bin

STAMP="$1"; shift
BK="/data/adb/wf-backup/$STAMP"
mkdir -p "$BK"

TU=/data/user/0
TUD=/data/user_de/0
TD=/data/media/0/Android/data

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

  # 三类私有数据（空目录/无文件则跳过；WF_NODATA=1 时整体跳过）
  DUSER=""; DUDE=""; DDATA=""
  if [ "$WF_NODATA" != "1" ]; then
    if [ -d "$TU/$PKG" ] && [ -n "$(find "$TU/$PKG" -type f 2>/dev/null | head -1)" ]; then
      tar -czf "$D/user.tar.gz" $EX -C "$TU" "$PKG" 2>/dev/null && DUSER="user"
    fi
    if [ -d "$TUD/$PKG" ] && [ -n "$(find "$TUD/$PKG" -type f 2>/dev/null | head -1)" ]; then
      tar -czf "$D/user_de.tar.gz" $EX -C "$TUD" "$PKG" 2>/dev/null && DUDE="user_de"
    fi
    if [ -d "$TD/$PKG" ] && [ -n "$(find "$TD/$PKG" -type f 2>/dev/null | head -1)" ]; then
      tar -czf "$D/AndroidData.tar.gz" $EX -C "$TD" "$PKG" 2>/dev/null && DDATA="data"
    fi
  fi

  # 元信息
  PKGINFO=$(dumpsys package "$PKG" 2>/dev/null)
  VC=$(echo "$PKGINFO" | grep -m1 versionCode= | sed 's/.*versionCode=\([0-9]*\).*/\1/')
  VN=$(echo "$PKGINFO" | grep -m1 versionName= | sed 's/.*versionName=\([^ ]*\).*/\1/')
  [ -z "$VC" ] && VC=0
  [ -z "$VN" ] && VN=""
  printf '{"pkg":"%s","versionCode":%s,"versionName":"%s"}\n' "$PKG" "$VC" "$VN" > "$D/meta.json"

  echo "OK $PKG apks=$APKCNT data=$DUSER,$DUDE,$DDATA"
done

echo "BACKUP_DONE $BK"