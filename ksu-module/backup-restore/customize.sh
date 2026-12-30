#!/system/bin/sh
# weiwei牛 手机助手 —— 安装脚本（只做版本提示与权限设置）
MODDIR=${0%/*}
VER=$(grep '^version=' "$MODDIR/module.prop" 2>/dev/null | cut -d= -f2)
[ -z "$VER" ] && VER="v?"

ui_print "****************************************"
ui_print " 备份恢复整理 $VER（weiwei牛）"
ui_print " 用法：管理器 → 模块 → 本模块 → 打开 WebUI"
ui_print " 打开后不会自动读取，点「全量重扫」才开始"
ui_print " 注意：本版是全新模块（id weiwei.backup）"
ui_print " 如装过旧版「备份恢复整理」请先卸载旧模块再重启"
ui_print " 备份数据在 内部存储/backup，卸载不影响"
if [ -x "$MODDIR/bin/sqlite3" ]; then
  ui_print " 内置 sqlite3：已就绪（16KB page 对齐）"
else
  ui_print " 警告：内置 sqlite3 不可执行，桌面整理会提示不可用"
fi
ui_print "****************************************"

set_perm_recursive "$MODDIR" 0 0 0755 0644
set_perm_recursive "$MODDIR/scripts" 0 0 0755 0755
set_perm_recursive "$MODDIR/webroot" 0 0 0755 0644
set_perm_recursive "$MODDIR/bin" 0 0 0755 0755
chmod 755 "$MODDIR/bin/sqlite3" "$MODDIR/bin/sqlite3.4k" 2>/dev/null
chmod 755 "$MODDIR"/scripts/*.sh 2>/dev/null
