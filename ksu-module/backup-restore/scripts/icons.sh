#!/system/bin/sh
# 备份恢复整理 —— 批量取应用图标（一次调用处理多个包，避免逐个桥接往返）
# 用法: sh icons.sh <pkg> [pkg...]
# 输出: 每行 "<pkg>\t<PNG/WEBP 的 base64>"，取不到则只输出 "<pkg>\t"
export PATH=/system/bin:/system/xbin:/vendor/bin

if ! command -v unzip >/dev/null 2>&1; then
  for P in "$@"; do printf '%s\t\n' "$P"; done
  exit 0
fi

for P in "$@"; do
  APK=$(pm path "$P" 2>/dev/null | head -1 | sed 's/^package://')
  if [ -z "$APK" ] || [ ! -f "$APK" ]; then
    printf '%s\t\n' "$P"
    continue
  fi
  # 优先 xxhdpi/xhdpi 的 ic_launcher，排除自适应图标的透明前景层
  ENT=$(unzip -l "$APK" 2>/dev/null \
    | grep -iE 'ic_launcher[^/]*\.(png|webp)$' \
    | grep -viE '_foreground|_monochrome|_background|_round' \
    | awk '{print $1"|"$4}' \
    | sort -t'|' -k1,1n \
    | awk -F'|' '
        { name=$2; sz=$1+0;
          if (name ~ /xxhdpi/ && sz<=80000) pick=name;
          else if (pick=="" && name ~ /xhdpi/ && sz<=80000) pick=name;
          if (sz<=45000) small=name }
        END { if (pick!="") print pick; else if (small!="") print small; else print "" }')
  if [ -z "$ENT" ]; then
    # 兜底：任意 res/mipmap*/ 或 res/drawable*/ 里的最大一张图（排除前景/单色层）
    ENT=$(unzip -l "$APK" 2>/dev/null \
      | grep -iE 'res/(mipmap|drawable)[^ ]*\.(png|webp)$' \
      | grep -viE '_foreground|_monochrome|_background|_round|notification|splash|\.9\.' \
      | awk '{print $1"|"$4}' \
      | sort -t'|' -k1,1nr \
      | awk -F'|' '$1+0<=120000 {print $2; exit}')
  fi
  if [ -z "$ENT" ]; then
    printf '%s\t\n' "$P"
    continue
  fi
  printf '%s\t' "$P"
  unzip -p "$APK" "$ENT" 2>/dev/null | base64 -w0
  printf '\n'
done
