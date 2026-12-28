#!/system/bin/sh
# weiwei牛 应用冻结/备份/恢复 —— 安装脚本
# 本模块不修改 system 分区、不注入 Zygisk，仅提供 WebUI 管理界面。
MODID="weiwei.froze"
ui_print "=================================="
ui_print "  weiwei牛 应用冻结/备份/恢复 v1.1.5"
ui_print "=================================="
ui_print "· 在 KernelSU 管理器中打开本模块的 WebUI 即可使用"
ui_print "· 冻结=停用应用（不卸载，可随时解冻）"
ui_print "· 勿冻项（红）已禁止勾选，避免影响通话/桌面/系统"
ui_print "· 备份/恢复数据存放于 /storage/emulated/0/backup（内部存储/backup）"
ui_print "=================================="
