#!/system/bin/sh
# 备份恢复整理 —— 批量取应用图标（一次调用处理多个包，减少桥接往返）
# 用法: sh icons.sh <pkg> [pkg...]
# 输出: 每行 "<pkg>\t<PNG/WEBP 的 base64>"，取不到则只输出 "<pkg>\t"
# 说明: 只挑"能看清且不太大"的一张（优先 xxhdpi/xhdpi，单张 ≤45KB），
#       避免一次回传几十 KB 被管理器截断；自适应图标的前景/单色/背景层全部排除。
export PATH=/system/bin:/system/xbin:/vendor/bin

if ! command -v unzip >/dev/null 2>&1; then
  for P in "$@"; do printf '%s\t\n' "$P"; done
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
        if (sz > 120000) next;
        if (sz > 45000) w=w-3;
        score=w*1000000-sz;
        if (best=="" || score>bestscore) { best=p; bestscore=score }
      } END { print best }'
}

for P in "$@"; do
  APK=$(pm path "$P" 2>/dev/null | head -1 | sed 's/^package://')
  if [ -z "$APK" ] || [ ! -f "$APK" ]; then
    printf '%s\t\n' "$P"
    continue
  fi
  ENT=$(pick_icon "$APK")
  if [ -z "$ENT" ]; then
    printf '%s\t\n' "$P"
    continue
  fi
  printf '%s\t' "$P"
  unzip -p "$APK" "$ENT" 2>/dev/null | base64 -w0
  printf '\n'
done
