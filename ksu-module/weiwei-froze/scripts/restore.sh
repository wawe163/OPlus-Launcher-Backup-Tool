#!/system/bin/sh
# weiwei牛 应用恢复（手机端 root）
# 用法: restore.sh <stamp> <pkg...>
# 从 /storage/emulated/0/backup/<stamp>/<pkg>/ 装回 APK 并回写三类私有数据。
export PATH=/system/bin:/system/xbin:/vendor/bin

STAMP="$1"; shift
BK="/storage/emulated/0/backup/$STAMP"
FLAGS="-r -t -d -i com.android.vending --bypass-low-target-sdk-block"

for PKG in "$@"; do
  [ -z "$PKG" ] && continue
  D="$BK/$PKG"
  if [ ! -d "$D" ]; then echo "SKIP $PKG 无备份"; continue; fi

  # ---- 安装 APK ----
  # 备份在 /storage/emulated/0（FUSE）里，system_server 读不了，先拷到 /data/local/tmp 再装
  TMPA="/data/local/tmp/wf_restore_apk/$PKG"
  rm -rf "$TMPA"; mkdir -p "$TMPA"
  set -- "$D"/*.apk
  if [ -f "$1" ]; then
    cp "$D"/*.apk "$TMPA/" 2>/dev/null
    chmod 644 "$TMPA"/*.apk 2>/dev/null
    CNT=$(ls "$TMPA"/*.apk 2>/dev/null | wc -l)
    if [ "$CNT" -eq 1 ]; then
      echo "APK $PKG: $(pm install $FLAGS "$TMPA"/*.apk 2>&1 | tr '\n' ' ')"
    else
      SID=$(pm install-create $FLAGS 2>/dev/null | grep -o '\[[0-9]*\]' | tr -d '[]')
      if [ -n "$SID" ]; then
        for a in "$TMPA"/*.apk; do
          pm install-write "$SID" "$(basename "$a")" "$a" >/dev/null 2>&1
        done
        echo "APK $PKG: $(pm install-commit "$SID" 2>&1 | tr '\n' ' ')"
      else
        echo "APK $PKG: 会话创建失败"
      fi
    fi
    rm -rf "$TMPA"
  else
    echo "APK $PKG: 备份内无 APK"
  fi

  # ---- 回写私有数据（应用已安装才有 uid） ----
  UID=$(stat -c %u /data/data/"$PKG" 2>/dev/null)
  if [ -z "$UID" ]; then
    echo "DATA $PKG: 取不到 uid（应用未安装），跳过数据"
    continue
  fi

  am force-stop "$PKG" 2>/dev/null

  if [ -f "$D/user.tar.gz" ]; then
    rm -rf /data/user/0/"$PKG"
    tar -xzf "$D/user.tar.gz" -C /data/user/0 2>/dev/null
    chown -R "$UID:$UID" /data/user/0/"$PKG" 2>/dev/null
    restorecon -RF /data/user/0/"$PKG" 2>/dev/null
    echo "DATA $PKG: user 已回写"
  fi
  if [ -f "$D/user_de.tar.gz" ]; then
    rm -rf /data/user_de/0/"$PKG"
    tar -xzf "$D/user_de.tar.gz" -C /data/user_de/0 2>/dev/null
    chown -R "$UID:$UID" /data/user_de/0/"$PKG" 2>/dev/null
    restorecon -RF /data/user_de/0/"$PKG" 2>/dev/null
    echo "DATA $PKG: user_de 已回写"
  fi
  if [ -f "$D/AndroidData.tar.gz" ]; then
    tar -xzf "$D/AndroidData.tar.gz" -C /data/media/0/Android/data 2>/dev/null
    echo "DATA $PKG: Android/data 已回写"
  fi
  echo "RESTORED $PKG"
done

echo "RESTORE_DONE $BK"
