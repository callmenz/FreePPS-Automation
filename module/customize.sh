#!/system/bin/sh

MODDIR=${0%/*}

# App 由发布页独立分发，安装器不再联网下载或安装 APK。
# 模块安装只依赖 ZIP 本身：无网络请求、无 APK 安装、不写共享存储。

# Set permissions
set_perm_recursive $MODPATH 0 0 0755 0644
set_perm $MODPATH/bin/FreePPS 0 0 0755
# 脚本统一保留执行位，兼容直接执行与通过 sh 调用两种方式
for script in customize.sh service.sh action.sh control.sh wifi_events.sh store.sh uninstall.sh; do
    [ -f "$MODPATH/$script" ] && set_perm "$MODPATH/$script" 0 0 0755
done
