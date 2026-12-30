#!/system/bin/sh
# 备份恢复整理 —— 应用图标（元信息模式 + 分片取图）
# 用法:
#   sh icons.sh <pkg> [pkg...]                     输出 "<pkg>\t<entry>\t<字节数>\t<来源>"
#   sh icons.sh get <pkg> <entry> [start] [len]    输出该 entry 的 base64；带 start/len 时输出切片
# 选图顺序（关键：高德这类只用自适应图标的 App 没有普通 ic_launcher.png，只能退到前景层）：
#   legacy     普通图标（排除 _foreground/_background/_monochrome/_round/anydpi 等图层）
#   foreground 自适应前景层（透明底，只画 logo，聊胜于无）
#   any        包内任意名字像图标的 png/webp（icon/launcher/logo），再不行取任意 png
#   none       实在没有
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

# 打分取最大：密度权重优先，超过 60KB 降权，超过 400KB 直接忽略
SCORE='
{
  sz = $1 + 0; p = $2; w = 1;
  if (p ~ /xxxhdpi/) w = 6; else if (p ~ /xxhdpi/) w = 5; else if (p ~ /xhdpi/) w = 4;
  else if (p ~ /hdpi/) w = 3; else if (p ~ /mdpi/) w = 2;
  if (sz > 400000) next;
  if (sz > 60000) w = w - 3;
  s = w * 1000000 - sz;
  if (best == "" || s > bs) { best = p; bsz = sz; bs = s }
}
END { if (best == "") print ""; else print best "\t" bsz }
'

pick_icon() {
  _apk="$1"
  _l=$(unzip -l "$_apk" 2>/dev/null | awk 'NR > 3 && $1 ~ /^[0-9]+$/ { print $1 "\t" $4 }')
  [ -n "$_l" ] || { printf '\t0\tnone'; return; }

  # 1) legacy
  _r=$(echo "$_l" | grep -iE '\.(png|webp)$' | grep -iE '(mipmap|drawable)' \
       | grep -viE '_foreground|_background|_monochrome|_round|notification|splash|\.9\.png|/anydpi' \
       | awk -F'\t' "$SCORE")
  if [ -n "$(echo "$_r" | cut -f1)" ]; then printf '%s\tlegacy' "$_r"; return; fi

  # 2) foreground（自适应图标的前景层）
  _r=$(echo "$_l" | grep -iE '\.(png|webp)$' | grep -iE 'foreground' | awk -F'\t' "$SCORE")
  if [ -n "$(echo "$_r" | cut -f1)" ]; then printf '%s\tforeground' "$_r"; return; fi

  # 3) 名字像图标的任意图片
  _r=$(echo "$_l" | grep -iE '\.(png|webp)$' | grep -iE '(icon|launcher|logo|app_)' | awk -F'\t' "$SCORE")
  if [ -n "$(echo "$_r" | cut -f1)" ]; then printf '%s\tany' "$_r"; return; fi

  # 4) 兜底：任意 png/webp（排除 raw/ 与超大资源）
  _r=$(echo "$_l" | grep -iE '\.(png|webp)$' | grep -viE '/res/raw/|/assets/' | awk -F'\t' "$SCORE")
  if [ -n "$(echo "$_r" | cut -f1)" ]; then printf '%s\tany' "$_r"; return; fi

  printf '\t0\tnone'
}

for P in "$@"; do
  APK=$(pm path "$P" 2>/dev/null | head -1 | sed 's/^package://')
  if [ -z "$APK" ] || [ ! -f "$APK" ]; then
    printf '%s\t\t0\tnone\n' "$P"
    continue
  fi
  R=$(pick_icon "$APK")
  ENT=$(printf '%s' "$R" | cut -f1)
  SZ=$(printf '%s' "$R" | cut -f2)
  SRC=$(printf '%s' "$R" | cut -f3)
  [ -z "$SZ" ] && SZ=0
  [ -z "$SRC" ] && SRC=none
  printf '%s\t%s\t%s\t%s\n' "$P" "$ENT" "$SZ" "$SRC"
done
