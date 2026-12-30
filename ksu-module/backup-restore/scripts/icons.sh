#!/system/bin/sh
# 备份恢复整理 —— 应用图标（元信息模式 + 分片取图）
# 用法:
#   sh icons.sh <pkg> [pkg...]                     只输出 "<pkg>\t<entry>\t<字节数>"（无图则空 entry）
#   sh icons.sh get <pkg> <entry> [start] [len]    输出该 entry 的 base64；带 start/len 时输出切片
# 设计: 元信息很小，一次可查十几个；base64 单独按需取，大图分片，避免一次回传过大被管理器截断。
export PATH=/system/bin:/system/xbin:/vendor/bin

if [ "$1" = "get" ]; then
  P="$2"; ENT="$3"; START="$4"; LEN="$5"
  [ -n "$ENT" ] || exit 0
  APK=$(pm path "$P" 2>/dev/null | head -1 | sed 's/^package://')
  [ -n "$APK" ] && [ -f "$APK" ] || exit 0
  if [ -n "$START" ] && [ -n "$LEN" ]; then
    unzip -p "$APK" "$ENT" 2>/dev/null | base64 -w0 2>/dev/null | cut -c"$START-$((START + LEN - 1))"
  else
    unzip -p "$APK" "$ENT" 2>/dev/null | base64 -w0 2>/dev/null
  fi
  exit 0
fi

pick_icon() {
  _apk="$1"
  unzip -l "$_apk" 2>/dev/null \
    | grep -iE '\.(png|webp)$' \
    | grep -iE '(mipmap|drawable)' \
    | grep -viE '_foreground|_monochrome|_background|_round|notification|splash|\.9\.png|/anydpi' \
    | awk '{sz=$1+0; p=$4;
        w=1;
        if (p ~ /xxhdpi/) w=5; else if (p ~ /xhdpi/) w=4; else if (p ~ /hdpi/) w=3; else if (p ~ /mdpi/) w=2;
        if (sz > 400000) next;
        if (sz > 60000) w=w-3;
        score=w*1000000-sz;
        if (best=="" || score>bestscore) { best=p; bestsz=sz; bestscore=score }
      } END { print best"\t"bestsz }'
}

for P in "$@"; do
  APK=$(pm path "$P" 2>/dev/null | head -1 | sed 's/^package://')
  if [ -z "$APK" ] || [ ! -f "$APK" ]; then
    printf '%s\t\t0\n' "$P"
    continue
  fi
  R=$(pick_icon "$APK")
  ENT=$(echo "$R" | cut -f1)
  SZ=$(echo "$R" | cut -f2)
  [ -z "$SZ" ] && SZ=0
  printf '%s\t%s\t%s\n' "$P" "$ENT" "$SZ"
done
