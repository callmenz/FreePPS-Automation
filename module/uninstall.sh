#!/system/bin/sh
#
# 卸载：有界停止进程，清理模块目录内的运行时文件。
# 用户配置保留在 /data/adb/freepps，重装模块后自动沿用。

MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR="."
case "$MODDIR" in
    /*) MOD_ABS="$MODDIR" ;;
    *) MOD_ABS=$(cd "$MODDIR" 2>/dev/null && pwd) || MOD_ABS="$MODDIR" ;;
esac
umask 077

# 只取 DATA_DIR；不调用 init_store，避免卸载时重建数据目录/默认 free
if [ -f "$MODDIR/store.sh" ]; then
    . "$MODDIR/store.sh"
else
    DATA_DIR="${FREEPPS_DATA_DIR:-/data/adb/freepps}"
fi

PID_LIST="$DATA_DIR/.uninstall.pids"

# 进程命令行是否以指定模块脚本/二进制运行（完整路径锚定，避免 tail/编辑器误判）。
# /proc 不可读时退回 kill -0，保持旧行为。
pid_is_ours() {
    p="$1"
    target="$2"
    [ -n "$p" ] || return 1
    kill -0 "$p" 2>/dev/null || return 1
    [ -r "/proc/$p/cmdline" ] || return 0
    first=$(tr '\0' '\n' 2>/dev/null < "/proc/$p/cmdline" | sed -n '1p')
    second=$(tr '\0' '\n' 2>/dev/null < "/proc/$p/cmdline" | sed -n '2p')
    [ "$first" = "$target" ] && return 0
    case "$first" in
        sh|*/sh|mksh|*/mksh|ash|*/ash|busybox|*/busybox)
            [ "$second" = "$target" ] && return 0
            ;;
    esac
    return 1
}

# 输出命令行属于本模块的所有进程 PID（完整路径锚定，补 PID 文件缺失/被复用的漏洞）
scan_module_pids() {
    for d in /proc/[0-9]*; do
        p=${d#/proc/}
        [ "$p" = "$$" ] && continue
        if pid_is_ours "$p" "$MOD_ABS/bin/FreePPS" \
            || pid_is_ours "$p" "$MOD_ABS/wifi_events.sh" \
            || pid_is_ours "$p" "$MOD_ABS/service.sh"; then
            printf '%s\n' "$p"
        fi
    done
}

# PID 文件方式：只停止命令行匹配的进程，避免陈旧 PID 文件误杀
stop_pid_file() {
    file="$1"
    target="$2"
    p=$(cat "$file" 2>/dev/null | tr -cd '0-9')
    [ -n "$p" ] || return 0
    [ "$p" = "$$" ] && return 0
    pid_is_ours "$p" "$target" && kill "$p" 2>/dev/null
}

mkdir -p "$DATA_DIR" 2>/dev/null

stop_pid_file "$MODDIR/FreePPS.pid" "$MOD_ABS/bin/FreePPS"
stop_pid_file "$MODDIR/wifi_events.pid" "$MOD_ABS/wifi_events.sh"
stop_pid_file "$MODDIR/.time_loop.pid" "$MOD_ABS/wifi_events.sh"
stop_pid_file "$MODDIR/.wifi_watch.pid" "$MOD_ABS/wifi_events.sh"

# 再按 /proc 命令行扫描补杀（PID 文件缺失/被复用/进程被手动重启时）
scan_module_pids > "$PID_LIST" 2>/dev/null
while IFS= read -r p; do
    [ -n "$p" ] && kill "$p" 2>/dev/null
done < "$PID_LIST"

# 最多等 3 秒；仍未退出则强制结束
i=0
while [ "$i" -lt 15 ]; do
    scan_module_pids | grep -q . || break
    sleep 0.2
    i=$((i + 1))
done
scan_module_pids > "$PID_LIST" 2>/dev/null
while IFS= read -r p; do
    [ -n "$p" ] && kill -9 "$p" 2>/dev/null
done < "$PID_LIST"
rm -f "$PID_LIST" 2>/dev/null

# 模块目录内的 PID / 锁 / 运行时文件
rm -f "$MODDIR/FreePPS.pid" "$MODDIR/wifi_events.pid" "$MODDIR/.time_loop.pid" \
    "$MODDIR/.time_loop.sleep.pid" "$MODDIR/.wifi_watch.pid" \
    "$MODDIR/.time_loop.ready" "$MODDIR/service.pid" 2>/dev/null
rm -rf "$MODDIR/.service.lock" "$MODDIR/.wifi_events.lock" "$MODDIR/.control.lock" 2>/dev/null
# 用户手动留下的停机标记与调试开关不应跨卸载保留
rm -f "$MODDIR/wifi_events.disabled" "$MODDIR/debug" "$MODDIR/FreePPS.log" 2>/dev/null
rm -f "$MODDIR/free" "$MODDIR/task_config" "$MODDIR/place_config" "$MODDIR/settings_config" \
    "$MODDIR/runtime_state" "$MODDIR/.last_manual_ts" "$MODDIR/task_history.log" \
    "$MODDIR/wifi_events.log" "$MODDIR/config_version" 2>/dev/null
rm -f "$MODDIR/.in.task_config" "$MODDIR/.in.place_config" "$MODDIR/.in.settings_config" \
    "$MODDIR/.state.tmp" "$MODDIR/.free.tmp" "$MODDIR/.place.tmp" "$MODDIR/runtime_state.tmp" 2>/dev/null

# 数据目录内的临时/运行时文件（保留用户配置与历史）
rm -f "$DATA_DIR/logs/.wifi_events.fifo" "$DATA_DIR"/logs/.wifi_fields.* 2>/dev/null
rm -rf "$DATA_DIR/.control.lock" 2>/dev/null
rm -f "$DATA_DIR"/.in.task_config "$DATA_DIR"/.in.place_config \
    "$DATA_DIR"/.in.settings_config "$DATA_DIR"/.free.tmp \
    "$DATA_DIR"/.state.tmp "$DATA_DIR"/.place.tmp \
    "$DATA_DIR"/runtime_state.tmp "$DATA_DIR"/.time_done \
    "$DATA_DIR"/.last_manual_ts "$DATA_DIR"/runtime_state \
    "$DATA_DIR"/config_version "$DATA_DIR"/.config_version.* \
    "$DATA_DIR"/.migrate.* 2>/dev/null
rm -rf "$DATA_DIR"/.apply.* 2>/dev/null

echo "FreePPS 已停止；用户配置保留在 $DATA_DIR"
