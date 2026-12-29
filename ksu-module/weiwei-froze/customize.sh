#!/system/bin/sh
# weiwei牛 手机助手 —— 安装脚本（只做版本提示与权限设置）
MODDIR=${0%/*}
VER=$(grep '^version=' "$MODDIR/module.prop" 2>/dev/null | cut -d= -f2)
[ -z "$VER" ] && VER="v?"

ui_print "****************************************"
ui_print " 备份恢复整理 $VER（weiwei牛）"
ui_print " 用法：管理器 → 模块 → 本模块 → 打开 WebUI"
ui_print " 打开后不会自动读取，点「刷新列表」才开始"
ui_print "****************************************"

set_perm_recursive "$MODDIR" 0 0 0755 0644
set_perm_recursive "$MODDIR/scripts" 0 0 0755 0755
set_perm_recursive "$MODDIR/webroot" 0 0 0755 0644
set_perm_recursive "$MODDIR/bin" 0 0 0755 0755
