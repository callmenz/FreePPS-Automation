#!/system/bin/sh
#
# 开机启动：等待系统就绪 → 单实例 → 启动 PPS 后端与 WiFi/时间调度。
# 不再探测 /sdcard 可写性，也不依赖用户解锁。

MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR="."
case "$MODDIR" in
    /*) MOD_ABS="$MODDIR" ;;
    *) MOD_ABS=$(cd "$MODDIR" 2>/dev/null && pwd) || MOD_ABS="$MODDIR" ;;
esac
. "$MODDIR/store.sh"
umask 077
init_store

LOG="$DATA_DIR/logs/service.log"
NATIVE_PID_FILE="$MODDIR/FreePPS.pid"
LOCK_DIR="$MODDIR/.service.lock"

mkdir -p "$DATA_DIR/logs" 2>/dev/null
chmod 700 "$DATA_DIR/logs" 2>/dev/null

# service.log 超过 256 KiB 时轮转，避免长期运行无限增长
log() {
    if [ -f "$LOG" ]; then
        size=$(wc -c < "$LOG" 2>/dev/null | tr -d '[:space:]')
        [ -n "$size" ] && [ "$size" -gt 262144 ] && mv -f "$LOG" "$LOG.1" 2>/dev/null
    fi
    printf '%s|%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG" 2>/dev/null
}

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

# 锁目录陈旧判定；STALE_PID 记录被判为陈旧的持有者（无 PID 时为空）。
STALE_PID=""
lock_is_stale() {
    STALE_PID=""
    old_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null | tr -cd '0-9')
    if [ -n "$old_pid" ]; then
        pid_is_ours "$old_pid" "$MOD_ABS/service.sh" && return 1
        STALE_PID="$old_pid"
        return 0
    fi
    old_ts=$(cat "$LOCK_DIR/ts" 2>/dev/null | tr -cd '0-9')
    [ -n "$old_ts" ] || old_ts=$(stat -c %Y "$LOCK_DIR" 2>/dev/null | tr -cd '0-9')
    [ -n "$old_ts" ] || return 1
    now=$(date +%s)
    [ "$now" -ge "$old_ts" ] && [ $((now - old_ts)) -gt 3 ] && return 0
    return 1
}

# 等待 boot_completed：先等 120 秒，之后每 5 秒复查，最多 10 分钟。
# 超时仍继续启动，避免慢启动设备整个开机周期都没有后端。
i=0
while [ "$(getprop sys.boot_completed)" != "1" ]; do
    if [ "$i" -lt 120 ]; then
        sleep 1
        i=$((i + 1))
    elif [ "$i" -lt 600 ]; then
        [ $((i % 30)) -eq 0 ] && log "仍在等待 boot_completed（${i}s）"
        sleep 5
        i=$((i + 5))
    else
        log "等待开机超时，继续启动（节点可能稍后可用）"
        break
    fi
done

# 单实例：目录锁 + 持有者 PID 校验；陈旧锁（进程已退出/PID 被复用）直接接管。
LOCK_HELD=0
i=0
while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    if lock_is_stale; then
        cur=$(cat "$LOCK_DIR/pid" 2>/dev/null | tr -cd '0-9')
        # 仅删除仍是我们判定为陈旧的那把锁，避免删掉等待者刚创建的新锁
        if [ "$cur" = "$STALE_PID" ]; then
            rm -rf "$LOCK_DIR" 2>/dev/null
        fi
        i=$((i + 1))
        [ "$i" -ge 10 ] && exit 0
        sleep 0.2
        continue
    fi
    # 刚创建、尚未写 PID 的锁给 3 秒宽限，避免两个启动脚本互相抢锁
    old_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null | tr -cd '0-9')
    if [ -z "$old_pid" ]; then
        mtime=$(stat -c %Y "$LOCK_DIR" 2>/dev/null | tr -cd '0-9')
        now=$(date +%s)
        [ -n "$mtime" ] && [ "$now" -ge "$mtime" ] && [ $((now - mtime)) -lt 3 ] && exit 0
    fi
    i=$((i + 1))
    [ "$i" -ge 50 ] && exit 0
    sleep 0.1
done
echo $$ > "$LOCK_DIR/pid"
date +%s > "$LOCK_DIR/ts"
owner=$(cat "$LOCK_DIR/pid" 2>/dev/null | tr -cd '0-9')
if [ "$owner" != "$$" ]; then
    # 锁在写入前被他人接管；不要清理别人的锁
    exit 0
fi
LOCK_HELD=1
trap 'if [ "$LOCK_HELD" = "1" ]; then rm -rf "$LOCK_DIR" 2>/dev/null; fi' EXIT
trap 'exit 0' INT TERM HUP

# 管理器禁用/移除时不启动任何东西
if [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ]; then
    log "模块已被管理器禁用/移除，跳过启动"
    exit 0
fi

# PPS 后端：记录真实 PID，卸载时可停止（本脚本退出后进程继续运行）
NATIVE_RUNNING=0
if [ -f "$NATIVE_PID_FILE" ]; then
    old_native=$(cat "$NATIVE_PID_FILE" 2>/dev/null | tr -cd '0-9')
    pid_is_ours "$old_native" "$MOD_ABS/bin/FreePPS" && NATIVE_RUNNING=1
fi
if [ "$NATIVE_RUNNING" = "1" ]; then
    log "PPS 后端已在运行，跳过重复启动"
elif [ -x "$MOD_ABS/bin/FreePPS" ]; then
    if [ -f "$MODDIR/debug" ]; then
        nohup "$MOD_ABS/bin/FreePPS" >/dev/null 2>&1 &
        FREEPPS_PID=$!
        echo "$FREEPPS_PID" > "$NATIVE_PID_FILE"
        chmod 600 "$NATIVE_PID_FILE" 2>/dev/null
        sleep 0.2
        nohup nice -n 10 logcat -b main --pid="$FREEPPS_PID" -s FreePPS:V > "$MODDIR/FreePPS.log" 2>&1 &
    else
        nohup "$MOD_ABS/bin/FreePPS" >/dev/null 2>&1 &
        FREEPPS_PID=$!
        echo "$FREEPPS_PID" > "$NATIVE_PID_FILE"
        chmod 600 "$NATIVE_PID_FILE" 2>/dev/null
    fi
else
    log "缺少 bin/FreePPS，跳过后端启动"
fi

# WiFi 事件 + 时间任务。监听器自身也有单实例锁；
# 停止：touch "$MODDIR/wifi_events.disabled"（看门狗数秒内生效，PID/FIFO/锁会清理）
if [ ! -f "$MODDIR/wifi_events.disabled" ]; then
    nohup sh "$MOD_ABS/wifi_events.sh" >/dev/null 2>&1 &
else
    log "wifi_events.disabled 存在，跳过事件监听"
fi
