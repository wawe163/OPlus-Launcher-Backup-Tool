#!/system/bin/sh
# weiwei牛 应用恢复（手机端 root）
# 用法: [WF_RMODE=all|apk|data] restore.sh <stamp> <pkg...>
#   WF_RMODE=all  （默认）装 APK、补权限、回写数据
#   WF_RMODE=apk  只装 APK，不动数据
#   WF_RMODE=data 只回写数据，要求应用已安装（保留现装 APK）
# 数据落点: /data/user/0/<pkg>、/data/user_de/0/<pkg>、/data/media/0/Android/data/<pkg>
# 关键点（否则恢复后一开就闪退）：
#   1) 回写后必须恢复目录原有 SELinux 上下文（含每应用 category），restorecon 默认会把 category 抹掉；
#   2) 属主改成当前 uid，顶层目录 700；
#   3) 按备份里的 perms.txt 重新授予运行时权限（重装后权限会丢）。
export PATH=/system/bin:/system/xbin:/vendor/bin

STAMP="$1"; shift
BK="/storage/emulated/0/backup/$STAMP"
FLAGS="-r -t -d -i com.android.vending --bypass-low-target-sdk-block"
RMODE="${WF_RMODE:-all}"
[ "$RMODE" = "apk" ] || [ "$RMODE" = "data" ] || RMODE="all"

ctx_of() { ls -Zd "$1" 2>/dev/null | awk 'NR==1{print $1}'; }

apply_owner_ctx() {   # $1=目录 $2=uid $3=原上下文
  _d="$1"; _u="$2"; _c="$3"
  [ -d "$_d" ] || return 1
  chown -R "$_u:$_u" "$_d" 2>/dev/null
  chmod 700 "$_d" 2>/dev/null
  if [ -n "$_c" ]; then
    chcon -R "$_c" "$_d" 2>/dev/null || restorecon -RF "$_d" 2>/dev/null
  else
    restorecon -RF "$_d" 2>/dev/null
  fi
  return 0
}

for PKG in "$@"; do
  [ -z "$PKG" ] && continue
  D="$BK/$PKG"
  if [ ! -d "$D" ]; then echo "SKIP $PKG 无备份"; continue; fi

  # ---- 安装 APK（方式=数据 时跳过） ----
  if [ "$RMODE" != "data" ]; then
    # 备份在 /storage/emulated/0（FUSE）里，system_server 读不了，先拷到 /data/local/tmp 再装
    TMPA="/data/local/tmp/wf_restore_apk/$PKG"
    rm -rf "$TMPA"; mkdir -p "$TMPA"
    FIRST=$(ls "$D"/*.apk 2>/dev/null | head -1)
    if [ -n "$FIRST" ]; then
      cp "$D"/*.apk "$TMPA/" 2>/dev/null
      chmod 644 "$TMPA"/*.apk 2>/dev/null
      CNT=$(ls "$TMPA"/*.apk 2>/dev/null | wc -l)
      if [ "$CNT" -eq 1 ]; then
        INS=$(pm install $FLAGS "$TMPA"/*.apk 2>&1 | tr '\n' ' ')
      else
        SID=$(pm install-create $FLAGS 2>/dev/null | grep -o '\[[0-9]*\]' | tr -d '[]')
        if [ -n "$SID" ]; then
          for a in "$TMPA"/*.apk; do
            pm install-write "$SID" "$(basename "$a")" "$a" >/dev/null 2>&1
          done
          INS=$(pm install-commit "$SID" 2>&1 | tr '\n' ' ')
        else
          INS="会话创建失败"
        fi
      fi
      rm -rf "$TMPA"
      echo "APK $PKG: $INS"
      case "$INS" in
        *Success*) ;;
        *) echo "FAIL $PKG 安装失败：$INS"; continue ;;
      esac
    else
      echo "APK $PKG: 备份内无 APK，仅回写数据"
    fi

    # 重装后运行时权限会回落到默认拒绝，按备份补回
    if [ -f "$D/perms.txt" ]; then
      N=0
      while read -r pm1; do
        [ -z "$pm1" ] && continue
        if pm grant --user 0 "$PKG" "$pm1" >/dev/null 2>&1; then N=$((N + 1)); fi
      done < "$D/perms.txt"
      echo "PERM $PKG: 已补回 $N 项权限"
    fi
  fi

  # 只要 APK 到此为止
  if [ "$RMODE" = "apk" ]; then
    echo "RESTORED $PKG"
    continue
  fi

  # ---- 回写私有数据（应用已安装才有 uid） ----
  UID=$(stat -c %u /data/data/"$PKG" 2>/dev/null)
  if [ -z "$UID" ]; then
    if [ "$RMODE" = "data" ]; then
      echo "FAIL $PKG 未安装：只恢复数据需先装 APK"
    else
      echo "DATA $PKG: 取不到 uid（应用未安装），跳过数据"
      echo "RESTORED $PKG"
    fi
    continue
  fi

  # 方式=数据时也补一次权限（应用可能在备份后被重装过）
  if [ "$RMODE" = "data" ] && [ -f "$D/perms.txt" ]; then
    while read -r pm1; do
      [ -z "$pm1" ] && continue
      pm grant --user 0 "$PKG" "$pm1" >/dev/null 2>&1
    done < "$D/perms.txt"
  fi

  am force-stop "$PKG" 2>/dev/null
  GOT=""

  for kind in user user_de; do
    case "$kind" in
      user) parent=/data/user/0 ;;
      user_de) parent=/data/user_de/0 ;;
    esac
    f="$D/$kind.tar.gz"
    [ -f "$f" ] || continue
    tgt="$parent/$PKG"
    CTX=$(ctx_of "$tgt")
    rm -rf "$tgt"
    if ! tar -xzf "$f" -C "$parent" 2>/dev/null; then
      echo "FAIL $PKG $kind 解包失败"
      continue
    fi
    apply_owner_ctx "$tgt" "$UID" "$CTX"
    echo "DATA $PKG: $kind 已回写"
    GOT="$GOT $kind"
  done

  if [ -f "$D/AndroidData.tar.gz" ]; then
    TD=/data/media/0/Android/data
    CTXD=$(ctx_of "$TD/$PKG")
    rm -rf "$TD/$PKG"
    if tar -xzf "$D/AndroidData.tar.gz" -C "$TD" 2>/dev/null; then
      chown -R media_rw:media_rw "$TD/$PKG" 2>/dev/null || chown -R 1023:1023 "$TD/$PKG" 2>/dev/null
      if [ -n "$CTXD" ]; then
        chcon -R "$CTXD" "$TD/$PKG" 2>/dev/null || restorecon -RF "$TD/$PKG" 2>/dev/null
      else
        restorecon -RF "$TD/$PKG" 2>/dev/null
      fi
      echo "DATA $PKG: Android/data 已回写"
      GOT="$GOT android_data"
    else
      echo "FAIL $PKG Android/data 解包失败"
    fi
  fi

  am force-stop "$PKG" 2>/dev/null

  if [ -z "$GOT" ]; then
    if [ "$RMODE" = "data" ]; then
      echo "FAIL $PKG 备份内没有数据（当时只备份了 APK）"
      continue
    fi
    echo "DATA $PKG: 备份内无数据"
  fi
  echo "RESTORED $PKG"
done

echo "RESTORE_DONE $BK mode=$RMODE"
