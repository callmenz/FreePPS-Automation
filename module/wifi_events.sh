#!/system/bin/sh
#
# FreePPS WiFi 事件监听 + 时间任务调度
#
# - WiFi：订阅 iw event，事件到达后优先用 `iw dev <iface> link` 读取 SSID/BSSID，
#   仅在 iw 不可用/失败时回退 `cmd wifi status`；无 iw 时周期轮询状态。
# - 定时：睡到下一个 TIME 任务，最长 30 分钟重新核对一次配置；
#   按本地时间补跑当天错过的任务（深度睡眠/Doze），.time_done 持久化去重。
#   App 写完配置后向 .time_loop.pid 发送 SIGUSR1 可立即重算。
# - 输入：动作/触发/时间/星期/BSSID 严格校验，未知值一律不动作。
#

MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR="."
case "$MODDIR" in
    /*) MOD_ABS="$MODDIR" ;;
    *) MOD_ABS=$(cd "$MODDIR" 2>/dev/null && pwd) || MOD_ABS="$MODDIR" ;;
esac
MAIN_PID=$$
. "$MODDIR/store.sh"
umask 077
init_store

CONFIG_DIR="$DATA_DIR"
TASK_FILE="$CONFIG_DIR/task_config"
PLACE_FILE="$CONFIG_DIR/place_config"
SETTINGS_FILE="$CONFIG_DIR/settings_config"
STATE_FILE="$CONFIG_DIR/runtime_state"
MANUAL_TS_FILE="$CONFIG_DIR/.last_manual_ts"
HISTORY_FILE="$CONFIG_DIR/task_history.log"
EVENT_LOG="$CONFIG_DIR/wifi_events.log"
TIME_DONE_FILE="$CONFIG_DIR/.time_done"
FREE_FILE="$CONFIG_DIR/free"
PID_FILE="$MODDIR/wifi_events.pid"
TIME_PID_FILE="$MODDIR/.time_loop.pid"
WATCH_PID_FILE="$MODDIR/.wifi_watch.pid"
LOCK_DIR="$MODDIR/.wifi_events.lock"
DISABLE_FILE="$MODDIR/wifi_events.disabled"
EVENT_FIFO="$CONFIG_DIR/logs/.wifi_events.fifo"
WIFI_FIELDS_FILE="$CONFIG_DIR/logs/.wifi_fields.$$"
IW_BIN="${FREEPPS_IW_BIN:-}"

mkdir -p "$CONFIG_DIR/logs" 2>/dev/null
chmod 700 "$CONFIG_DIR/logs" 2>/dev/null

log_seq=0

# ---- 日志（按字节轮转，避免无限增长）----
rotate_log() {
    file="$1"
    [ -f "$file" ] || return 0
    size=$(wc -c < "$file" 2>/dev/null | tr -d '[:space:]')
    [ -n "$size" ] && [ "$size" -gt 262144 ] && mv -f "$file" "$file.1" 2>/dev/null
}

append_line() {
    file="$1"
    shift
    printf '%s\n' "$*" >> "$file" 2>/dev/null
    log_seq=$((log_seq + 1))
    [ $((log_seq % 100)) -eq 0 ] && rotate_log "$file"
}

log_line() {
    append_line "$CONFIG_DIR/logs/wifi_events_service.log" "$(date '+%Y-%m-%d %H:%M:%S')|$1"
}

now() { date '+%Y-%m-%d %H:%M:%S'; }

# ---- 输入校验（未知/损坏的值一律不动作）----
valid_action() {
    case "$1" in
        LOCK|PAUSE) return 0 ;;
        *) return 1 ;;
    esac
}

valid_time() {
    case "$1" in
        [01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) return 0 ;;
        *) return 1 ;;
    esac
}

is_bssid() {
    printf '%s' "$1" | grep -qE '^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$'
}

# 管理器禁用的模块（KSU/Magisk 会留下 disable；移除流程会留下 remove）
module_disabled() {
    [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ]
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

# 进程是否仍存活；僵尸态视为已退出（否则 TERM 后的等待会白等满超时）
is_alive() {
    [ -n "$1" ] || return 1
    kill -0 "$1" 2>/dev/null || return 1
    state=$(sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -c1)
    [ "$state" = "Z" ] && return 1
    return 0
}

# 有界停止子进程：TERM → 最多 3 秒 → KILL；随后 wait 回收。
# 先 kill 再 wait，wait 只用于回收已结束的进程，避免裸 wait 永久阻塞。
stop_child() {
    pid="$1"
    [ -n "$pid" ] || return 0
    kill "$pid" 2>/dev/null
    i=0
    while is_alive "$pid" && [ "$i" -lt 30 ]; do
        sleep 0.1
        i=$((i + 1))
    done
    if is_alive "$pid"; then
        kill -9 "$pid" 2>/dev/null
    fi
    wait "$pid" 2>/dev/null
    return 0
}

# 退化管线中 iw 是主 shell 的直接子进程：按父进程 + 命令行定位并结束
stop_iw_children() {
    parent="$1"
    [ -n "$IW_BIN" ] || return 0
    [ -n "$parent" ] || return 0
    for d in /proc/[0-9]*; do
        p=${d#/proc/}
        [ "$p" = "$MAIN_PID" ] && continue
        [ -r "$d/cmdline" ] || continue
        ppid=$(sed 's/.*) //' "$d/stat" 2>/dev/null | cut -d' ' -f2)
        [ "$ppid" = "$parent" ] || continue
        cmd=$(tr '\0' ' ' 2>/dev/null < "$d/cmdline")
        case "$cmd" in
            *"$IW_BIN"*event*) kill "$p" 2>/dev/null ;;
        esac
    done
}

# 锁陈旧判定；STALE_PID 记录被判为陈旧的持有者（无 PID 时为空）
STALE_PID=""
lock_is_stale() {
    STALE_PID=""
    p=$(cat "$LOCK_DIR/pid" 2>/dev/null | tr -cd '0-9')
    if [ -n "$p" ]; then
        pid_is_ours "$p" "$MOD_ABS/wifi_events.sh" && return 1
        STALE_PID="$p"
        return 0
    fi
    ts=$(cat "$LOCK_DIR/ts" 2>/dev/null | tr -cd '0-9')
    [ -n "$ts" ] || ts=$(stat -c %Y "$LOCK_DIR" 2>/dev/null | tr -cd '0-9')
    [ -n "$ts" ] || return 1
    now_ts=$(date +%s)
    [ "$now_ts" -ge "$ts" ] && [ $((now_ts - ts)) -gt 3 ] && return 0
    return 1
}

# ---- SSID 编码 ----
# 百分号编码：% -> %25, | -> %7C, CR -> %0D, LF -> %0A。
# 既用于地点配置，也用于内部三/四行状态传输，避免 SSID 内的分隔符破坏行协议。
encode_ssid() {
    printf '%s' "$1" | sed -e 's/%/%25/g' -e 's/|/%7C/g' -e 's/\r/%0D/g' \
        -e ':a' -e '$!N' -e '$!ba' -e 's/\n/%0A/g'
}

decode_ssid() {
    printf '%s' "$1" | sed 's/%0A/\n/g; s/%0D/\r/g; s/%7C/|/g; s/%25/%/g'
}

# 日志字段转义：% | CR LF 全部百分号编码，保证单行协议且 App 仍可读
log_field() {
    printf '%s' "$1" | sed -e 's/%/%25/g' -e 's/|/%7C/g' -e 's/\r/%0D/g' \
        -e ':a' -e '$!N' -e '$!ba' -e 's/\n/%0A/g'
}

# runtime_state 是 key=value 单行格式，CR/LF 压成空格（仅用于展示）
state_field() {
    printf '%s' "$1" | tr '\r\n' '  '
}

# ---- iw SSID 反转义 ----
# iw 的 print_ssid_escaped()：非 ASCII/控制字符与反斜杠输出为 \xNN / \\，
# 首尾空格输出为 \x20。单次扫描还原真实字节，避免 "\\x41" 被二次解码。
hex_digit() {
    case "$1" in
        0) printf '0' ;; 1) printf '1' ;; 2) printf '2' ;; 3) printf '3' ;;
        4) printf '4' ;; 5) printf '5' ;; 6) printf '6' ;; 7) printf '7' ;;
        8) printf '8' ;; 9) printf '9' ;;
        a|A) printf '10' ;; b|B) printf '11' ;; c|C) printf '12' ;;
        d|D) printf '13' ;; e|E) printf '14' ;; f|F) printf '15' ;;
        *) return 1 ;;
    esac
}

# 输出 printf %b 可解释的串：字面反斜杠 -> \\，字节 -> \0NNN（八进制）。
# mksh 的 printf %b 对 \xNN 支持不一致，统一转成 POSIX 八进制转义。
unescape_ssid() {
    in="$1"
    esc=""
    while [ -n "$in" ]; do
        c=${in%"${in#?}"}
        in=${in#?}
        if [ "$c" = "\\" ]; then
            n=${in%"${in#?}"}
            if [ "$n" = "\\" ]; then
                esc="$esc\\\\"
                in=${in#?}
            elif [ "$n" = "x" ]; then
                rest=${in#x}
                pair=${rest%"${rest#??}"}
                case "$pair" in
                    [0-9A-Fa-f][0-9A-Fa-f])
                        hi=$(hex_digit "${pair%"${pair#?}"}")
                        lo=$(hex_digit "${pair#?}")
                        in=${rest#??}
                        if [ -n "$hi" ] && [ -n "$lo" ]; then
                            val=$((hi * 16 + lo))
                            # NUL 无法存入 shell 变量，跳过
                            if [ "$val" -gt 0 ]; then
                                oct=$(printf '%03o' "$val")
                                esc="$esc\\0$oct"
                            fi
                        fi
                        ;;
                    *)
                        # 非法转义按字面反斜杠保留
                        esc="$esc\\\\"
                        ;;
                esac
            else
                esc="$esc\\\\"
            fi
        else
            esc="$esc$c"
        fi
    done
    printf '%b' "$esc"
}

# ---- 设置读取 ----
get_setting() {
    key="$1"
    default="$2"
    value=$(grep -m1 "^$key=" "$SETTINGS_FILE" 2>/dev/null | cut -d= -f2-)
    [ -z "$value" ] && value="$default"
    echo "$value"
}

# ---- 状态读写 ----
read_state() {
    key="$1"
    grep -m1 "^$key=" "$STATE_FILE" 2>/dev/null | cut -d= -f2-
}

# 一次重写整个状态文件，避免多次 sed 与分隔符注入
write_states() {
    tmp="$STATE_FILE.tmp"
    : > "$tmp" 2>/dev/null || return 1
    [ -f "$STATE_FILE" ] || : > "$STATE_FILE" 2>/dev/null

    while IFS='=' read -r key value; do
        [ -z "$key" ] && continue
        replaced=0
        for pair in "$@"; do
            if [ "$key" = "${pair%%=*}" ]; then
                printf '%s=%s\n' "$key" "${pair#*=}"
                replaced=1
                break
            fi
        done
        [ "$replaced" = "1" ] || printf '%s=%s\n' "$key" "$value"
    done < "$STATE_FILE" 2>/dev/null >> "$tmp"

    for pair in "$@"; do
        key="${pair%%=*}"
        grep -q "^$key=" "$tmp" 2>/dev/null || printf '%s=%s\n' "$key" "${pair#*=}" >> "$tmp"
    done

    mv -f "$tmp" "$STATE_FILE" 2>/dev/null
}

write_state() {
    write_states "$1=$2"
}

# ---- WiFi 状态 ----
# 按需解析 iw：boot 早期 /system/bin 可能尚未就绪，不能因此整个 boot 失去监听。
resolve_iw() {
    if [ -n "${FREEPPS_IW_BIN:-}" ] && [ -x "$FREEPPS_IW_BIN" ]; then
        IW_BIN="$FREEPPS_IW_BIN"
        return 0
    fi
    for candidate in /system/bin/iw /vendor/bin/iw /system/xbin/iw; do
        if [ -x "$candidate" ]; then
            IW_BIN="$candidate"
            return 0
        fi
    done
    found=$(command -v iw 2>/dev/null)
    case "$found" in
        /*)
            if [ -x "$found" ]; then
                IW_BIN="$found"
                return 0
            fi
            ;;
    esac
    IW_BIN=""
    return 1
}

get_iface() {
    [ -x "$IW_BIN" ] || return 1
    # Android 会列出 wifi-aware0 / p2p0 等虚拟接口，优先取 wlan*
    iface=$("$IW_BIN" dev 2>/dev/null | sed -n 's/^[[:space:]]*Interface[[:space:]]*//p' | grep '^wlan' | head -n 1)
    if [ -z "$iface" ]; then
        iface=$("$IW_BIN" dev 2>/dev/null | sed -n 's/^[[:space:]]*Interface[[:space:]]*//p' \
            | grep -vE '^(p2p|wifi-aware|wifi-direct)' | head -n 1)
    fi
    printf '%s' "$iface"
}

# 输出四行：SSID（百分号编码）/ BSSID / connected(1/0) / known(1/0)
# 使用多行而不是 | 分隔，SSID 内含 | 也不会破坏解析。
print_wifi() {
    printf '%s\n%s\n%s\n%s\n' "$(encode_ssid "$1")" "$2" "$3" "$4"
}

# 把 get_wifi_info 的输出解析到 ssid/bssid/connected/wifi_known
read_wifi_fields() {
    printf '%s\n' "$1" > "$WIFI_FIELDS_FILE" 2>/dev/null
    ssid_enc=""
    bssid=""
    connected="0"
    wifi_known="0"
    {
        IFS= read -r ssid_enc
        IFS= read -r bssid
        IFS= read -r connected
        IFS= read -r wifi_known
    } < "$WIFI_FIELDS_FILE" 2>/dev/null
    [ -n "$connected" ] || connected=0
    [ -n "$wifi_known" ] || wifi_known=0
    ssid=$(decode_ssid "$ssid_enc"; printf x)
    ssid=${ssid%x}
}

# 输出：ssid|bssid|connected(1/0)|known(1/0)
# iw link 正常时完全不启动 cmd/app_process；iw 不可用或失败才回退。
get_wifi_info() {
    iface="$1"
    [ -z "$iface" ] && iface=$(get_iface)

    if [ -n "$iface" ] && [ -x "$IW_BIN" ]; then
        link=$("$IW_BIN" dev "$iface" link 2>/dev/null)
        rc=$?
        if [ "$rc" -eq 0 ]; then
            case "$link" in
                *"Connected to "*)
                    bssid=${link#*Connected to }
                    bssid=${bssid%% *}
                    bssid=$(printf '%s' "$bssid" | tr -d '\r\n')
                    ssid=$(printf '%s\n' "$link" | sed -n 's/^[[:space:]]*SSID: //p' | head -n 1)
                    ssid=$(printf '%s' "$ssid" | tr -d '\r\n')
                    # iw 对中文/首尾空格/反斜杠做转义；还原后再匹配地点与记录日志
                    ssid=$(unescape_ssid "$ssid"; printf x)
                    ssid=${ssid%x}
                    [ -z "$ssid" ] && ssid="<hidden>"
                    print_wifi "$ssid" "$bssid" 1 1
                    return 0
                    ;;
                *)
                    print_wifi "" "" 0 1
                    return 0
                    ;;
            esac
        fi
    fi

    # 回退：仅在 iw 不可用/失败时执行
    if ! command -v cmd >/dev/null 2>&1; then
        print_wifi "" "" 0 0
        return 1
    fi
    status=$(cmd wifi status 2>/dev/null)
    rc=$?
    if [ "$rc" -ne 0 ] && [ -z "$status" ]; then
        print_wifi "" "" 0 0
        return 1
    fi
    ssid=$(printf '%s\n' "$status" | sed -n 's/.*SSID: *"\([^"]*\)".*/\1/p' | head -n 1)
    [ -z "$ssid" ] && ssid=$(printf '%s\n' "$status" | sed -n 's/.*connected to "\(.*\)".*/\1/p' | head -n 1)
    ssid=$(printf '%s' "$ssid" | tr -d '\r\n')
    # 优先取带 BSSID 标签的值，避免误取输出里的其他 MAC
    bssid=$(printf '%s\n' "$status" | grep -o 'BSSID: [0-9a-fA-F:]*' | head -n 1 | cut -d' ' -f2)
    is_bssid "$bssid" || bssid=$(printf '%s\n' "$status" | grep -oE '([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}' | head -n 1)

    if [ -n "$ssid" ] && [ "$ssid" != "<empty>" ]; then
        print_wifi "$ssid" "$bssid" 1 1
    else
        print_wifi "" "" 0 1
    fi
}

bssid_in_list() {
    [ -n "$1" ] && [ -n "$2" ] && printf '%s' "$1" | tr ',' '\n' | grep -qix "$2"
}

# ---- 地点匹配（返回匹配到的地点 id；必要时自动收集 BSSID）----
match_place() {
    ssid="$1"
    bssid="$2"
    [ -z "$ssid" ] && return 0
    [ ! -f "$PLACE_FILE" ] && return 0

    while IFS='|' read -r id name place_ssid bssids check; do
        [ -z "$id" ] && continue
        # 配置中的 SSID 使用百分号编码保存，比较前解码
        place_ssid=$(decode_ssid "$place_ssid")
        [ "$place_ssid" != "$ssid" ] && continue

        if [ "$check" = "0" ]; then
            # 仅 SSID 匹配；只有合法 BSSID 才自动收集，避免写入空/非法值。
            # 写入通过 control.sh 串行化，避免与 App 的 apply-all 互相覆盖。
            if is_bssid "$bssid" && ! bssid_in_list "$bssids" "$bssid"; then
                receipt=$(sh "$MOD_ABS/control.sh" collect-bssid "$id" "$bssid")
                case "$receipt" in
                    "OK|collect|added") log_line "已收集新的 BSSID（地点 $id）" ;;
                esac
            fi
            echo "$id"
            return 0
        fi

        # check=1 或未知值都按严格匹配；空/非法 BSSID 永不命中
        [ "$check" = "1" ] || log_line "地点 $id 的 bssidCheck 非法（$check），按严格处理"
        [ -z "$bssid" ] && continue
        is_bssid "$bssid" || continue
        if bssid_in_list "$bssids" "$bssid"; then
            echo "$id"
            return 0
        fi
    done < "$PLACE_FILE"
    return 0
}

# 手动保护时间戳由 control.sh 单独维护；兼容旧版 runtime_state 字段。
read_manual_ts() {
    if [ -f "$MANUAL_TS_FILE" ]; then
        v=$(cat "$MANUAL_TS_FILE" 2>/dev/null | tr -cd '0-9')
    else
        v=$(read_state "last_manual_ts" | tr -cd '0-9')
    fi
    printf '%s' "$v"
}

# ---- 检查手动保护 ----
in_manual_protect() {
    protect=$(get_setting "manual_protect" "60")
    case "$protect" in
        ''|*[!0-9]*) protect=60 ;;
    esac
    [ "$protect" = "0" ] && return 1
    last=$(read_manual_ts)
    case "$last" in
        ''|*[!0-9]*) return 1 ;;
    esac
    now_ts=$(date +%s)
    [ "$now_ts" -ge "$last" ] || return 1
    diff=$((now_ts - last))
    [ "$diff" -lt "$protect" ] && return 0
    return 1
}

# ---- 检查出差模式 ----
is_travel_mode() {
    [ "$(get_setting "travel_mode" "0")" = "1" ]
}

# ---- 执行历史（字段内的 | / 换行做百分号转义，保持单行协议）----
history_line() {
    append_line "$HISTORY_FILE" "$(now)|$(log_field "$1")|$2|$3|$4|$(log_field "$5")"
}

# ---- 执行 PPS 动作 ----
EVENT_ACTIONS=""
do_action() {
    action="$1"   # LOCK | PAUSE
    task_name="$2"
    trigger="$3"
    detail="$4"

    if ! valid_action "$action"; then
        history_line "$task_name" "$trigger" "SKIPPED" "unknown" "invalid_action"
        return 0
    fi
    if module_disabled; then
        history_line "$task_name" "$trigger" "SKIPPED" "$action" "module_disabled"
        return 0
    fi
    if is_travel_mode; then
        history_line "$task_name" "$trigger" "SKIPPED" "$action" "travel_mode"
        return 0
    fi
    if in_manual_protect; then
        history_line "$task_name" "$trigger" "SKIPPED" "$action" "manual_protect"
        return 0
    fi

    current=$(cat "$FREE_FILE" 2>/dev/null | tr -d '[:space:]')
    case "$current" in
        0|1) ;;
        *)
            history_line "$task_name" "$trigger" "SKIPPED" "$action" "state_unknown"
            return 0
            ;;
    esac

    target="1"
    [ "$action" = "PAUSE" ] && target="0"
    if [ "$current" = "$target" ]; then
        history_line "$task_name" "$trigger" "SKIPPED" "$action" "already"
        return 0
    fi

    # 所有写入统一走 control.sh，串行化手动操作与自动任务；
    # auto 时 control.sh 会在锁内复查手动保护，避免检查与写入之间的竞态。
    receipt=$(sh "$MOD_ABS/control.sh" action "$action" auto)
    case "$receipt" in
        "OK|$action|$target|changed")
            history_line "$task_name" "$trigger" "EXECUTED" "$action" "$detail"
            EVENT_ACTIONS="${EVENT_ACTIONS:+$EVENT_ACTIONS,}$action:$task_name"
            ;;
        "OK|$action|$target|already")
            history_line "$task_name" "$trigger" "SKIPPED" "$action" "already"
            ;;
        "ERR|disabled")
            history_line "$task_name" "$trigger" "SKIPPED" "$action" "module_disabled"
            ;;
        "ERR|manual_protect")
            history_line "$task_name" "$trigger" "SKIPPED" "$action" "manual_protect"
            ;;
        "ERR|state_unknown")
            history_line "$task_name" "$trigger" "SKIPPED" "$action" "state_unknown"
            ;;
        "ERR|lock_timeout")
            history_line "$task_name" "$trigger" "SKIPPED" "$action" "lock_timeout"
            ;;
        *)
            history_line "$task_name" "$trigger" "SKIPPED" "$action" "write_failed"
            ;;
    esac
}

# ---- 处理 WiFi 事件 ----
handle_wifi_event() {
    event="$1"    # CONNECT | DISCONNECT | ROAM
    iface="${2:-}"
    event_time=$(now)

    read_wifi_fields "$(get_wifi_info "$iface")"

    if [ "$event" = "DISCONNECT" ]; then
        # 断开事件直接按未连接处理，避免 iw link 的瞬时残留
        ssid=""
        bssid=""
        connected=0
    else
        # CONNECT/ROAM 事件早于 iw link 反映新状态：有限次重试后再判定
        tries=0
        while { [ "$connected" != "1" ] || [ -z "$ssid" ]; } && [ "$tries" -lt 10 ]; do
            sleep 0.3
            read_wifi_fields "$(get_wifi_info "$iface")"
            tries=$((tries + 1))
        done
        if [ "$connected" != "1" ] || [ -z "$ssid" ]; then
            log_line "忽略无连接信息的 $event 事件（$iface）"
            return 0
        fi
    fi

    case "$event" in
        CONNECT) event_lc="connect" ;;
        DISCONNECT) event_lc="disconnect" ;;
        ROAM) event_lc="roam" ;;
        *) event_lc="time" ;;
    esac

    old_place=$(read_state "current_place")
    new_place=$(match_place "$ssid" "$bssid")

    EVENT_ACTIONS=""
    if [ -f "$TASK_FILE" ]; then
        today_dow=$(date +%u)
        while IFS='|' read -r id enabled trigger days time place_id action name; do
            [ "$enabled" != "1" ] && continue
            [ -z "$name" ] && name="$id"

            # 星期条件：空=每天；非法值不命中
            if [ -n "$days" ]; then
                case ",$days," in
                    *",$today_dow,"*) ;;
                    *) continue ;;
                esac
            fi

            case "$trigger" in
                WIFI_CONNECT)
                    if [ "$event" = "CONNECT" ] || [ "$event" = "ROAM" ]; then
                        if [ "$place_id" = "$new_place" ] && [ -n "$new_place" ]; then
                            do_action "$action" "$name" "WIFI_CONNECT" "$ssid/$bssid"
                        fi
                    fi
                    ;;
                WIFI_DISCONNECT)
                    if [ "$event" = "DISCONNECT" ]; then
                        if [ "$place_id" = "$old_place" ] && [ -n "$old_place" ]; then
                            do_action "$action" "$name" "WIFI_DISCONNECT" "left $old_place"
                        fi
                    fi
                    ;;
            esac
        done < "$TASK_FILE"
    fi

    append_line "$EVENT_LOG" "$event_time|$event|$(log_field "$ssid")|$bssid|$new_place|$(log_field "$EVENT_ACTIONS")"
    write_states \
        "current_ssid=$(state_field "$ssid")" \
        "current_bssid=$bssid" \
        "last_event=$event_lc" \
        "last_event_time=$event_time"

    # 无论是否有任务，都要更新当前地点，供后续断开事件匹配
    write_state "current_place" "$new_place"
}

# ---- 时间任务 ----
hm_to_min() {
    h=${1%:*}
    m=${1#*:}
    h=${h#0}; [ -z "$h" ] && h=0
    m=${m#0}; [ -z "$m" ] && m=0
    printf '%s' $((h * 60 + m))
}

# 今日已执行标记（持久化，跨深度睡眠/进程重启）
time_done_for() {
    id="$1"
    day="$2"
    [ -f "$TIME_DONE_FILE" ] || return 1
    awk -v id="$id" -v day="$day" '
        {
            p = index($0, "=")
            if (p > 1 && substr($0, 1, p - 1) == id && substr($0, p + 1) == day) found = 1
        }
        END { exit(found ? 0 : 1) }
    ' "$TIME_DONE_FILE" 2>/dev/null
}

mark_time_done() {
    id="$1"
    day="$2"
    tmp="$TIME_DONE_FILE.tmp"
    : > "$tmp" 2>/dev/null || return 1
    if [ -f "$TIME_DONE_FILE" ]; then
        # 只保留当天的其它任务标记，避免文件随日期无限增长
        awk -v id="$id" -v day="$day" '
            {
                p = index($0, "=")
                if (p > 1 && substr($0, p + 1) == day && substr($0, 1, p - 1) != id) print
            }
        ' "$TIME_DONE_FILE" 2>/dev/null >> "$tmp"
    fi
    printf '%s=%s\n' "$id" "$day" >> "$tmp"
    mv -f "$tmp" "$TIME_DONE_FILE" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
    chmod 600 "$TIME_DONE_FILE" 2>/dev/null
    return 0
}

# 到达计划时间即可执行：深度睡眠/Doze 错过 HH:MM 时，当天补跑一次；
# 是否已执行用 .time_done 持久化，避免每次唤醒重复执行。
handle_time_tasks() {
    [ ! -f "$TASK_FILE" ] && return 0
    module_disabled && return 0
    dow=$(date +%u)   # 1=周一..7=周日，与 App 的 days 编码一致
    now_min=$(hm_to_min "$(date '+%H:%M')")
    day=$(date '+%Y%m%d')

    while IFS='|' read -r id enabled trigger days time place_id action name; do
        [ "$enabled" != "1" ] && continue
        [ "$trigger" != "TIME" ] && continue
        [ -z "$name" ] && name="$id"
        valid_time "$time" || continue

        if [ -n "$days" ]; then
            case ",$days," in
                *",$dow,"*) ;;
                *) continue ;;
            esac
        fi

        sched_min=$(hm_to_min "$time")
        [ "$now_min" -ge "$sched_min" ] || continue
        time_done_for "$id" "$day" && continue

        # 地点条件（可选）：TIME 任务执行前实时读取当前 WiFi 并匹配地点。
        # 不依赖 runtime_state，避免 iw event 丢失/沉默时地点判断停留在旧值。
        if [ -n "$place_id" ]; then
            # 时间循环是独立后台进程，执行前重新解析 iw 路径，避免 IW_BIN 未初始化导致读到空 WiFi。
            resolve_iw >/dev/null 2>&1 || true
            live_iface=$(get_iface)
            read_wifi_fields "$(get_wifi_info "$live_iface")"
            current_place=$(match_place "$ssid" "$bssid")
            [ "$place_id" != "$current_place" ] && continue
        fi

        mark_time_done "$id" "$day"
        do_action "$action" "$name" "TIME" "scheduled"
    done < "$TASK_FILE"
}

# 距下一个 TIME 任务还有多少秒；没有则输出 0。
# 不使用"本地日长=86400"的绝对时间戳推算，每次唤醒都按本地时间重新计算，
# 且 time_loop 最长睡 30 分钟，DST/时区切换会在下一次唤醒时纠正。
next_time_target_secs() {
    [ ! -f "$TASK_FILE" ] && { printf '0'; return 0; }

    now_min=$(hm_to_min "$(date '+%H:%M')")
    now_ss=$(date '+%S')
    now_ss=${now_ss#0}; [ -z "$now_ss" ] && now_ss=0
    today_dow=$(date +%u)
    best=0

    while IFS='|' read -r id enabled trigger days time place_id action name; do
        [ "$enabled" != "1" ] && continue
        [ "$trigger" = "TIME" ] || continue
        valid_time "$time" || continue

        sched_min=$(hm_to_min "$time")

        if [ -z "$days" ]; then
            offsets="0 1 2 3 4 5 6"
        else
            offsets=""
            for d in 1 2 3 4 5 6 7; do
                case ",$days," in
                    *",$d,"*) offsets="$offsets $(( (d - today_dow + 7) % 7 ))" ;;
                esac
            done
        fi

        for delta in $offsets; do
            if [ "$delta" -eq 0 ]; then
                if [ "$sched_min" -le "$now_min" ]; then
                    # 今天的计划时间已过：下一次是 7 天后（当天补跑由 handle_time_tasks 负责）
                    secs=$(( 7 * 86400 + (sched_min - now_min) * 60 - now_ss ))
                else
                    secs=$(( (sched_min - now_min) * 60 - now_ss ))
                fi
            else
                secs=$(( delta * 86400 + (sched_min - now_min) * 60 - now_ss ))
            fi
            [ "$secs" -lt 1 ] && secs=1
            if [ "$best" -eq 0 ] || [ "$secs" -lt "$best" ]; then
                best=$secs
            fi
        done
    done < "$TASK_FILE"

    printf '%s' "$best"
}

# 睡到下一个时间任务；有任务时最长 30 分钟复核一次配置，无任务时每小时复核。
# SIGUSR1 会结束当前 sleep，让 wait 返回后立即重算。
time_loop() {
    sleep_pid=""
    on_time_usr1() {
        [ -n "$sleep_pid" ] && kill "$sleep_pid" 2>/dev/null
    }
    trap 'on_time_usr1' USR1
    trap 'if [ -n "${sleep_pid:-}" ]; then kill "$sleep_pid" 2>/dev/null; fi; exit 0' TERM INT HUP
    # POSIX 的 $$ 在子 shell 中仍是主 shell PID；用 exec 让子进程回报真实 PPID。
    # 某些环境（如 MSYS 的 sh 包装器）exec 可能多一层 fork，需校验 PPID 后采用。
    self_pid=$(exec sh -c 'echo $PPID' 2>/dev/null | tr -cd '0-9')
    if [ -n "$self_pid" ] && [ -r "/proc/$self_pid/stat" ]; then
        ppid=$(sed 's/.*) //' "/proc/$self_pid/stat" 2>/dev/null | cut -d' ' -f2)
        [ "$ppid" = "$MAIN_PID" ] || self_pid=""
    else
        self_pid=""
    fi
    [ -n "$self_pid" ] || self_pid="$MAIN_PID"
    # trap 就绪后再写 PID 与 ready 标记，避免启动瞬间的 SIGUSR1 误杀。
    printf '%s\n' "$self_pid" > "$TIME_PID_FILE" 2>/dev/null
    chmod 600 "$TIME_PID_FILE" 2>/dev/null
    : > "$MODDIR/.time_loop.ready" 2>/dev/null

    while :; do
        [ -f "$DISABLE_FILE" ] && break

        handle_time_tasks

        target_secs=$(next_time_target_secs)
        if [ -n "$target_secs" ] && [ "$target_secs" -gt 0 ]; then
            secs=$target_secs
            [ "$secs" -gt 1800 ] && secs=1800
        else
            # 没有启用的 TIME 任务：降低到每小时一次，仍能感知时钟调整
            secs=3600
        fi
        [ "$secs" -lt 1 ] && secs=1

        # 配置写入后的 20 秒兜底窗口：每 10 秒醒一次检查，避免 SIGUSR1 丢失导致临近任务错过。
        # 平时仍按目标时间睡眠，不增加长期轮询。
        changed=$(cat "$DATA_DIR/.config_changed_at" 2>/dev/null | tr -cd '0-9')
        if [ -n "$changed" ]; then
            now_ts=$(date +%s)
            if [ "$now_ts" -ge "$changed" ] && [ "$((now_ts - changed))" -le 20 ]; then
                secs=10
            fi
        fi

        sleep "$secs" &
        sleep_pid=$!
        printf '%s\n' "$sleep_pid" > "$MODDIR/.time_loop.sleep.pid" 2>/dev/null
        chmod 600 "$MODDIR/.time_loop.sleep.pid" 2>/dev/null
        wait "$sleep_pid" 2>/dev/null
        kill "$sleep_pid" 2>/dev/null
        wait "$sleep_pid" 2>/dev/null
        rm -f "$MODDIR/.time_loop.sleep.pid" 2>/dev/null
        sleep_pid=""
    done
}

# ---- 初始化当前状态（仅一次，非轮询）----
init_state() {
    iface=$(get_iface)
    read_wifi_fields "$(get_wifi_info "$iface")"
    place=$(match_place "$ssid" "$bssid")
    write_states \
        "current_ssid=$(state_field "$ssid")" \
        "current_bssid=$bssid" \
        "current_place=$place"
    log_line "初始化完成（connected=$connected, place=$place）"
}

# 启动监听后补一次状态核对：WiFi 可能在 init_state 之后、iw event 订阅之前
# 已经连上，这类连接不会产生可捕获的事件，必须主动比对并补发 CONNECT/ROAM。
reconcile_wifi_state() {
    iface=$(get_iface)
    read_wifi_fields "$(get_wifi_info "$iface")"
    [ "$wifi_known" = "1" ] || return 0

    prev_ssid=$(read_state "current_ssid")
    prev_bssid=$(read_state "current_bssid")
    if [ "$connected" = "1" ] && [ -n "$ssid" ]; then
        if [ "$ssid" != "$prev_ssid" ] || { [ -n "$bssid" ] && [ "$bssid" != "$prev_bssid" ]; }; then
            if [ -n "$prev_ssid" ]; then
                handle_wifi_event "ROAM" ""
            else
                handle_wifi_event "CONNECT" ""
            fi
        fi
    elif [ -n "$prev_ssid" ]; then
        handle_wifi_event "DISCONNECT" ""
    fi
}

# ---- 上一实例被 SIGKILL 后的遗留清理 ----
cleanup_stale_runtime() {
    # 仍指向旧 FIFO 的 iw（主进程已死时会被 init 收养）
    if [ -n "$IW_BIN" ] && [ -e "$EVENT_FIFO" ]; then
        for d in /proc/[0-9]*; do
            p=${d#/proc/}
            [ "$p" = "$MAIN_PID" ] && continue
            [ -L "$d/fd/1" ] || continue
            tgt=$(readlink "$d/fd/1" 2>/dev/null)
            [ "$tgt" = "$EVENT_FIFO" ] || continue
            cmd=$(tr '\0' ' ' 2>/dev/null < "$d/cmdline")
            case "$cmd" in
                *"$IW_BIN"*event*) kill "$p" 2>/dev/null ;;
            esac
        done
    fi
    # 先删旧 FIFO，再 mkfifo，避免 EEXIST 被误判为"环境没有 mkfifo"
    rm -f "$EVENT_FIFO" 2>/dev/null

    # 旧时间循环/看门狗：主进程被 SIGKILL 后会变成孤儿，必须结束避免双调度
    for file in "$TIME_PID_FILE" "$WATCH_PID_FILE"; do
        p=$(cat "$file" 2>/dev/null | tr -cd '0-9')
        [ -n "$p" ] || { rm -f "$file" 2>/dev/null; continue; }
        [ "$p" = "$MAIN_PID" ] && { rm -f "$file" 2>/dev/null; continue; }
        if pid_is_ours "$p" "$MOD_ABS/wifi_events.sh"; then
            stop_child "$p"
        fi
        rm -f "$file" 2>/dev/null
    done
}

# ---- 单实例 ----
TIME_LOOP_PID=""
IW_PID=""
WATCH_PID=""
PIPE_PID=""

if [ -f "$PID_FILE" ]; then
    old_pid=$(cat "$PID_FILE" 2>/dev/null | tr -cd '0-9')
    if pid_is_ours "$old_pid" "$MOD_ABS/wifi_events.sh"; then
        exit 0
    fi
    rm -f "$PID_FILE" 2>/dev/null
fi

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

cleanup() {
    stop_child "$IW_PID" 2>/dev/null
    IW_PID=""
    stop_child "$WATCH_PID" 2>/dev/null
    WATCH_PID=""
    stop_child "$PIPE_PID" 2>/dev/null
    PIPE_PID=""
    stop_iw_children "$MAIN_PID" 2>/dev/null
    stop_child "$TIME_LOOP_PID" 2>/dev/null
    TIME_LOOP_PID=""
    rm -f "$PID_FILE" "$TIME_PID_FILE" "$WATCH_PID_FILE" "$EVENT_FIFO" \
        "$WIFI_FIELDS_FILE" "$MODDIR/.time_loop.ready" 2>/dev/null
    if [ "$LOCK_HELD" = "1" ]; then
        rm -rf "$LOCK_DIR" 2>/dev/null
    fi
}
trap cleanup EXIT
trap 'exit 0' INT TERM HUP
# 主 shell 也兜底忽略 SIGUSR1：陈旧 PID 误发时不至于杀死监听器
trap ':' USR1

[ -f "$DISABLE_FILE" ] && exit 0
module_disabled && exit 0

cleanup_stale_runtime

echo $$ > "$PID_FILE"
chmod 600 "$PID_FILE" 2>/dev/null
for f in "$TASK_FILE" "$PLACE_FILE" "$SETTINGS_FILE" "$STATE_FILE" "$MANUAL_TS_FILE" \
    "$HISTORY_FILE" "$EVENT_LOG" "$TIME_DONE_FILE"; do
    [ -f "$f" ] && chmod 600 "$f" 2>/dev/null
done

init_state

# 启动时间调度：时间循环在 trap 就绪后自己写 PID；父进程兜底一次
start_time_loop() {
    rm -f "$TIME_PID_FILE" "$MODDIR/.time_loop.ready" 2>/dev/null
    time_loop &
    TIME_LOOP_PID=$!
    i=0
    while [ ! -f "$MODDIR/.time_loop.ready" ] && [ "$i" -lt 50 ]; do
        sleep 0.05
        i=$((i + 1))
    done
    # 时间循环已在 trap 就绪后写入自身 PID；父进程用 $! 复核覆盖，
    # 兼容少数 shell/包装器里子 shell 自报 PID 不可靠的情况。
    printf '%s\n' "$TIME_LOOP_PID" > "$TIME_PID_FILE" 2>/dev/null
    chmod 600 "$TIME_PID_FILE" 2>/dev/null
    rm -f "$MODDIR/.time_loop.ready" 2>/dev/null
}

# iw event 输出行示例：
#   1796618392.025624: wlan0 (phy #0): disconnected (local request) reason: 3
#   1796618397.127738: wlan0 (phy #0): connected to 68:dd:b7:d5:72:26
process_event_line() {
    line="$1"
    # 忽略 tdls_oper 等高频噪声
    case "$line" in
        *"tdls_oper"*) return 0 ;;
    esac
    [ -f "$DISABLE_FILE" ] && return 0

    rest=${line#*: }
    iface=${rest%% *}

    # 只处理主 wlan 接口，忽略 p2p0/wifi-aware0 等虚拟接口事件
    case "$iface" in
        wlan*) ;;
        *) return 0 ;;
    esac

    case "$line" in
        *"connected to"*) handle_wifi_event "CONNECT" "$iface" ;;
        *"disconnected"*) handle_wifi_event "DISCONNECT" "$iface" ;;
        *"roam"*) handle_wifi_event "ROAM" "$iface" ;;
    esac
}

start_watchdog() {
    (
        while :; do
            if [ -f "$DISABLE_FILE" ]; then
                kill "$IW_PID" 2>/dev/null
                # 结束 iw 后写一行，唤醒仍阻塞在 FIFO 读的循环；
                # 即使 iw 有子进程暂时持有写端，也能立即退出而不死锁。
                printf '\n' > "$EVENT_FIFO" 2>/dev/null
                break
            fi
            is_alive "$IW_PID" || break
            sleep 2
        done
    ) &
    WATCH_PID=$!
    printf '%s\n' "$WATCH_PID" > "$WATCH_PID_FILE" 2>/dev/null
    chmod 600 "$WATCH_PID_FILE" 2>/dev/null
}

run_fallback_pipeline() {
    # 极少数没有 mkfifo 的环境：退化管线 + 看门狗（按父进程+命令行结束 iw）
    "$IW_BIN" event 2>/dev/null | while IFS= read -r line; do
        [ -f "$DISABLE_FILE" ] && break
        process_event_line "$line"
    done &
    PIPE_PID=$!
    (
        while kill -0 "$PIPE_PID" 2>/dev/null; do
            if [ -f "$DISABLE_FILE" ]; then
                stop_iw_children "$MAIN_PID"
                kill "$PIPE_PID" 2>/dev/null
                break
            fi
            sleep 2
        done
    ) &
    WATCH_PID=$!
    printf '%s\n' "$WATCH_PID" > "$WATCH_PID_FILE" 2>/dev/null
    chmod 600 "$WATCH_PID_FILE" 2>/dev/null

    wait "$PIPE_PID" 2>/dev/null
    stop_iw_children "$MAIN_PID"
    stop_child "$WATCH_PID"
    WATCH_PID=""
    PIPE_PID=""
    rm -f "$WATCH_PID_FILE" 2>/dev/null
}

run_iw_listener() {
    # SIGKILL 遗留的 FIFO 会让 mkfifo 失败并被误判为"没有 mkfifo"
    rm -f "$EVENT_FIFO" 2>/dev/null
    if mkfifo -m 600 "$EVENT_FIFO" 2>/dev/null; then
        # 用 FIFO 拿住 iw 的 PID：停止时可立即结束 iw，不必等下一条事件
        "$IW_BIN" event > "$EVENT_FIFO" 2>/dev/null &
        IW_PID=$!
        start_watchdog

        exec 3< "$EVENT_FIFO"
        # 事件订阅建立后补一次状态核对，避免漏掉启动窗口内的连接
        reconcile_wifi_state
        while IFS= read -r line <&3; do
            [ -f "$DISABLE_FILE" ] && break
            process_event_line "$line"
        done
        exec 3<&-

        # 先结束 iw（关闭 FIFO 写端），再停看门狗；两步都有界，避免停机死锁
        stop_child "$IW_PID"
        IW_PID=""
        stop_child "$WATCH_PID"
        WATCH_PID=""
        rm -f "$WATCH_PID_FILE" "$EVENT_FIFO" 2>/dev/null
    else
        run_fallback_pipeline
    fi
}

# 无 iw 时退化为 cmd wifi status 轮询；iw 恢复后回到事件监听
status_poll_loop() {
    log_line "iw 不可用，退化为 cmd wifi status 轮询"
    prev_ssid=$(read_state "current_ssid")
    prev_bssid=$(read_state "current_bssid")
    while :; do
        [ -f "$DISABLE_FILE" ] && return 0
        if resolve_iw; then
            log_line "iw 已可用，恢复事件监听"
            return 0
        fi

        read_wifi_fields "$(get_wifi_info "")"
        if [ "$wifi_known" = "1" ]; then
            if [ "$connected" = "1" ] && [ -n "$ssid" ]; then
                if [ "$ssid" != "$prev_ssid" ] || { [ -n "$bssid" ] && [ "$bssid" != "$prev_bssid" ]; }; then
                    if [ -n "$prev_ssid" ]; then
                        handle_wifi_event "ROAM" ""
                    else
                        handle_wifi_event "CONNECT" ""
                    fi
                fi
            elif [ -n "$prev_ssid" ]; then
                handle_wifi_event "DISCONNECT" ""
            fi
            prev_ssid=$(read_state "current_ssid")
            prev_bssid=$(read_state "current_bssid")
        fi
        # 轮询间隔内每秒检查停机标记，保证 disabled 后能及时退出
        i=0
        while [ "$i" -lt 30 ]; do
            [ -f "$DISABLE_FILE" ] && return 0
            sleep 1
            i=$((i + 1))
        done
    done
}

start_time_loop

backoff=2
while :; do
    [ -f "$DISABLE_FILE" ] && break

    start_epoch=$(date +%s)

    if resolve_iw; then
        run_iw_listener
    else
        status_poll_loop
    fi

    [ -f "$DISABLE_FILE" ] && break

    elapsed=$(( $(date +%s) - start_epoch ))
    [ "$elapsed" -ge 60 ] && backoff=2
    log_line "WiFi 监听中断，${backoff} 秒后重试"
    sleep "$backoff"
    backoff=$((backoff * 2))
    [ "$backoff" -gt 60 ] && backoff=60
done
