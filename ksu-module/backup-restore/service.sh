#!/system/bin/sh
# 开机脚本：不需要常驻后台服务，只补一次执行权限（zip 安装后常变成 0644）
MODDIR=${0%/*}
chmod 755 "$MODDIR/bin/sqlite3" "$MODDIR/bin/sqlite3.4k" 2>/dev/null
chmod 755 "$MODDIR"/scripts/*.sh 2>/dev/null
chmod 644 "$MODDIR"/webroot/* 2>/dev/null
# 所有操作均在 WebUI 打开时通过 root shell 即时执行。
