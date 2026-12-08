#!/system/bin/sh

MODDIR=${0%/*}
. "$MODDIR/store.sh"
init_store

if [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ]; then
    echo "模块已被管理器禁用/移除"
    exit 0
fi

# KSU 动作按钮属于用户手动操作，传 manual 以写入手动保护时间戳
receipt=$(sh "$MODDIR/control.sh" action TOGGLE manual)
case "$receipt" in
    "OK|TOGGLE|1|"*)
        echo "✅锁定PPS支持⚡"
        ;;
    "OK|TOGGLE|0|"*)
        echo "⏸️PPS已暂停💤"
        ;;
    "ERR|disabled")
        echo "模块已被管理器禁用/移除"
        ;;
    *)
        echo "$receipt"
        exit 1
        ;;
esac
