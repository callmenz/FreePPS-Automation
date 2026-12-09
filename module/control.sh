#!/system/bin/sh
#
# 模块唯一写入入口：App、磁贴、action.sh 与 wifi_events.sh 都通过它修改配置/状态。
# 回执格式：
#   state 输出三行 key=value；
#   其它命令输出单行：
#     OK|<verb>|<value>[|changed|already]
#     ERR|<code>[|<detail>]
#
# 用法：
#   control.sh state
#   control.sh action <LOCK|PAUSE|TOGGLE> [manual|auto|空]
#   control.sh set-manual <unix秒>
#   control.sh apply-all            # stdin 每行 kind:base64
#

MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR="."
case "$MODDIR" in
    /*) MOD_ABS="$MODDIR" ;;
    *) MOD_ABS=$(cd "$MODDIR" 2>/dev/null && pwd) || MOD_ABS="$MODDIR" ;;
esac
. "$MODDIR/store.sh"
init_store

LOCK_DIR="$DATA_DIR/.control.lock"
MANUAL_TS_FILE="$DATA_DIR/.last_manual_ts"
APPLY_TMP=""
umask 077

valid_time() {
    case "$1" in
        [01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) return 0 ;;
        *) return 1 ;;
    esac
}

is_bssid() {
    printf '%s' "$1" | grep -qE '^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$'
}

module_disabled() {
    [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ]
}

# 进程命令行是否以指定模块脚本/二进制运行（完整路径锚定，避免 tail/编辑器误判）。
# /proc 不可读时退回 kill -0，保持旧行为。
pid_is_ours() {
    pid="$1"
    target="$2"
    [ -n "$pid" ] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    [ -r "/proc/$pid/cmdline" ] || return 0
    first=$(tr '\0' '\n' 2>/dev/null < "/proc/$pid/cmdline" | sed -n '1p')
    second=$(tr '\0' '\n' 2>/dev/null < "/proc/$pid/cmdline" | sed -n '2p')
    [ "$first" = "$target" ] && return 0
    case "$first" in
        sh|*/sh|mksh|*/mksh|ash|*/ash|busybox|*/busybox)
            [ "$second" = "$target" ] && return 0
            ;;
    esac
    return 1
}

# 锁目录陈旧判定；STALE_PID 记录被判为陈旧的持有者（无 PID 时为空）。
lock_is_stale() {
    STALE_PID=""
    old_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null | tr -cd '0-9')
    if [ -n "$old_pid" ]; then
        pid_is_ours "$old_pid" "$MOD_ABS/control.sh" && return 1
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

acquire_lock() {
    i=0
    while ! mkdir "$LOCK_DIR" 2>/dev/null; do
        if lock_is_stale; then
            cur=$(cat "$LOCK_DIR/pid" 2>/dev/null | tr -cd '0-9')
            # 仅删除仍是我们判定为陈旧的那把锁，避免删掉等待者刚创建的新锁
            if [ "$cur" = "$STALE_PID" ]; then
                rm -rf "$LOCK_DIR" 2>/dev/null
            fi
            i=$((i + 1))
            [ "$i" -ge 10 ] && return 1
            sleep 0.2
            continue
        fi
        i=$((i + 1))
        if [ "$i" -ge 50 ]; then
            return 1
        fi
        sleep 0.1
    done

    echo $$ > "$LOCK_DIR/pid"
    date +%s > "$LOCK_DIR/ts"
    owner=$(cat "$LOCK_DIR/pid" 2>/dev/null | tr -cd '0-9')
    if [ "$owner" != "$$" ]; then
        # 锁在写入前被他人接管；不要清理别人的锁
        return 1
    fi
    trap 'rm -rf "$LOCK_DIR" 2>/dev/null; if [ -n "${APPLY_TMP:-}" ]; then rm -rf "$APPLY_TMP" 2>/dev/null; fi' EXIT
    trap 'exit 0' INT TERM HUP
    return 0
}

# 只向确实是时间循环的进程发 SIGUSR1：
# 排除 wifi_events.pid 里的主 PID，并校验目标 PPID 等于主 PID（时间循环是其子进程）。
notify_time_loop() {
    pid=$(cat "$MODDIR/.time_loop.pid" 2>/dev/null | tr -cd '0-9')
    [ -n "$pid" ] || return 0
    main_pid=$(cat "$MODDIR/wifi_events.pid" 2>/dev/null | tr -cd '0-9')
    # 无法确认主进程时宁可不发：时间循环最长 30 分钟也会自行重算
    [ -n "$main_pid" ] || return 0
    [ "$pid" = "$main_pid" ] && return 0
    pid_is_ours "$pid" "$MOD_ABS/wifi_events.sh" || return 0
    if [ -r "/proc/$pid/stat" ]; then
        ppid=$(sed 's/.*) //' "/proc/$pid/stat" 2>/dev/null | cut -d' ' -f2)
        [ "$ppid" = "$main_pid" ] || return 0
    fi
    kill -USR1 "$pid" 2>/dev/null || true
    # 直接结束时间循环当前 sleep，确保 wait 返回后立即重算；只操作本模块时间循环的子进程。
    sleep_pid=$(cat "$MODDIR/.time_loop.sleep.pid" 2>/dev/null | tr -cd '0-9')
    [ -n "$sleep_pid" ] || return 0
    [ "$sleep_pid" = "$pid" ] && return 0
    if [ -r "/proc/$sleep_pid/stat" ]; then
        ppid=$(sed 's/.*) //' "/proc/$sleep_pid/stat" 2>/dev/null | cut -d' ' -f2)
        [ "$ppid" = "$pid" ] || return 0
    fi
    first=$(tr '\0' '\n' 2>/dev/null < "/proc/$sleep_pid/cmdline" | sed -n '1p')
    case "$first" in
        sleep|*/sleep) kill "$sleep_pid" 2>/dev/null || true ;;
    esac
}

# 手动保护是否生效（auto 动作在锁内复查，避免检查与写入之间的竞态）
in_manual_protect() {
    protect=$(grep -m1 '^manual_protect=' "$DATA_DIR/settings_config" 2>/dev/null | cut -d= -f2-)
    case "$protect" in
        ''|*[!0-9]*) protect=60 ;;
    esac
    [ "$protect" = "0" ] && return 1
    last=$(cat "$MANUAL_TS_FILE" 2>/dev/null | tr -cd '0-9')
    case "$last" in
        ''|*[!0-9]*) return 1 ;;
    esac
    now_ts=$(date +%s)
    [ "$now_ts" -ge "$last" ] || return 1
    [ $((now_ts - last)) -lt "$protect" ] && return 0
    return 1
}

# config_version 原子写：tmp + mv
write_config_version() {
    ts=$(date +%s)
    tmp="$DATA_DIR/.config_version.$$"
    printf '%s\n' "$ts" > "$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
    mv -f "$tmp" "$DATA_DIR/config_version" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
    chmod 600 "$DATA_DIR/config_version" 2>/dev/null
    return 0
}

# ---- 配置校验 ----
validate_tasks() {
    file="$1"
    count=0
    while IFS= read -r line || [ -n "$line" ]; do
        [ -z "$line" ] && continue
        count=$((count + 1))
        [ "$count" -le 500 ] || return 1

        pipes=$(printf '%s' "$line" | tr -cd '|' | wc -c | tr -d '[:space:]')
        [ "$pipes" -eq 7 ] || return 1

        IFS='|' read -r id enabled trigger days time place_id action name <<EOF
$line
EOF
        [ -n "$id" ] || return 1
        case "$enabled" in 0|1) ;; *) return 1 ;; esac
        case "$trigger" in TIME|WIFI_CONNECT|WIFI_DISCONNECT) ;; *) return 1 ;; esac
        case "$action" in LOCK|PAUSE) ;; *) return 1 ;; esac

        if [ -n "$days" ]; then
            old_ifs="$IFS"
            IFS=','
            for day in $days; do
                case "$day" in 1|2|3|4|5|6|7) ;; *) IFS="$old_ifs"; return 1 ;; esac
            done
            IFS="$old_ifs"
        fi

        if [ "$trigger" = "TIME" ]; then
            valid_time "$time" || return 1
            # TIME 任务的 placeId 可选；非空时由字段分隔符保证不含 |
        else
            [ -z "$time" ] || return 1
            # 仅启用的 WiFi 任务要求 placeId；禁用且无 placeId 的任务必须接受
            # （App 导出时会跳过这类任务，避免删除地点后同步被永久拒绝）
            if [ "$enabled" = "1" ]; then
                [ -n "$place_id" ] || return 1
            fi
        fi
    done < "$file"
    return 0
}

validate_places() {
    file="$1"
    count=0
    while IFS= read -r line || [ -n "$line" ]; do
        [ -z "$line" ] && continue
        count=$((count + 1))
        [ "$count" -le 500 ] || return 1

        pipes=$(printf '%s' "$line" | tr -cd '|' | wc -c | tr -d '[:space:]')
        [ "$pipes" -eq 4 ] || return 1

        IFS='|' read -r id name ssid bssids check <<EOF
$line
EOF
        [ -n "$id" ] || return 1
        [ -n "$ssid" ] || return 1
        case "$check" in 0|1) ;; *) return 1 ;; esac

        if [ -n "$bssids" ]; then
            old_ifs="$IFS"
            IFS=','
            for bssid in $bssids; do
                is_bssid "$bssid" || { IFS="$old_ifs"; return 1; }
            done
            IFS="$old_ifs"
        fi
    done < "$file"
    return 0
}

validate_settings() {
    file="$1"
    count=0
    while IFS= read -r line || [ -n "$line" ]; do
        [ -z "$line" ] && continue
        count=$((count + 1))
        [ "$count" -le 10 ] || return 1

        key=${line%%=*}
        value=${line#*=}
        case "$key" in
            travel_mode)
                case "$value" in 0|1) ;; *) return 1 ;; esac
                ;;
            manual_protect)
                case "$value" in
                    ''|*[!0-9]*) return 1 ;;
                esac
                [ "$value" -le 86400 ] || return 1
                ;;
            *)
                return 1
                ;;
        esac
    done < "$file"
    return 0
}

# 手动保护时间戳单独保存，避免与 wifi_events 写 runtime_state 产生读改写竞争。
write_manual_ts() {
    ts="$1"
    tmp="$MANUAL_TS_FILE.tmp"
    printf '%s\n' "$ts" > "$tmp" 2>/dev/null || return 1
    mv -f "$tmp" "$MANUAL_TS_FILE" 2>/dev/null || return 1
    chmod 600 "$MANUAL_TS_FILE" 2>/dev/null
    return 0
}

# ---- 命令 ----
cmd_state() {
    free_value=$(cat "$DATA_DIR/free" 2>/dev/null | tr -d '[:space:]')
    case "$free_value" in 0|1) ;; *) free_value="unknown" ;; esac
    disabled=0
    module_disabled && disabled=1
    version=$(cat "$DATA_DIR/config_version" 2>/dev/null | tr -cd '0-9')
    printf 'free=%s\ndisabled=%s\nconfig_version=%s\n' "$free_value" "$disabled" "${version:-0}"
}

cmd_action() {
    action="$1"
    manual="$2"

    case "$manual" in
        ''|manual|auto) ;;
        *) echo "ERR|invalid_manual"; return 1 ;;
    esac
    case "$action" in
        TOGGLE|LOCK|PAUSE) ;;
        *) echo "ERR|invalid_action"; return 1 ;;
    esac

    acquire_lock || { echo "ERR|lock_timeout"; return 1; }
    if module_disabled; then
        echo "ERR|disabled"
        return 1
    fi
    # 自动任务在锁内复查手动保护：保护期内不得翻转，也不得清除 .last_manual_ts
    if [ "$manual" = "auto" ] && in_manual_protect; then
        echo "ERR|manual_protect"
        return 1
    fi

    current=$(cat "$DATA_DIR/free" 2>/dev/null | tr -d '[:space:]')
    case "$current" in
        0|1) ;;
        *) echo "ERR|state_unknown"; return 1 ;;
    esac

    case "$action" in
        TOGGLE) [ "$current" = "1" ] && target=0 || target=1 ;;
        LOCK) target=1 ;;
        PAUSE) target=0 ;;
    esac

    if [ "$target" = "$current" ]; then
        case "$manual" in
            manual) write_manual_ts "$(date +%s)" ;;
            auto) write_manual_ts 0 ;;
        esac
        echo "OK|$action|$target|already"
        return 0
    fi

    if printf '%s' "$target" > "$DATA_DIR/.free.tmp" 2>/dev/null \
        && mv -f "$DATA_DIR/.free.tmp" "$DATA_DIR/free" 2>/dev/null; then
        chmod 600 "$DATA_DIR/free" 2>/dev/null
        case "$manual" in
            manual) write_manual_ts "$(date +%s)" ;;
            auto) write_manual_ts 0 ;;
        esac
        echo "OK|$action|$target|changed"
        return 0
    fi

    rm -f "$DATA_DIR/.free.tmp" 2>/dev/null
    echo "ERR|write_failed"
    return 1
}

cmd_set_manual() {
    ts="$1"
    case "$ts" in
        ''|*[!0-9]*) echo "ERR|invalid_timestamp"; return 1 ;;
    esac
    acquire_lock || { echo "ERR|lock_timeout"; return 1; }
    write_manual_ts "$ts" || { echo "ERR|write_failed"; return 1; }
    echo "OK|set-manual|$ts"
}

cmd_apply_all() {
    # 先拿锁再创建临时文件：并发 apply 不会互相截断/覆盖，校验也只会读到自己的内容
    acquire_lock || { echo "ERR|lock_timeout"; return 1; }

    APPLY_TMP=$(mktemp -d "$DATA_DIR/.apply.XXXXXX" 2>/dev/null)
    if [ -z "$APPLY_TMP" ] || [ ! -d "$APPLY_TMP" ]; then
        APPLY_TMP="$DATA_DIR/.apply.$$"
        mkdir "$APPLY_TMP" 2>/dev/null || { APPLY_TMP=""; echo "ERR|write_failed"; return 1; }
    fi
    tmp_tasks="$APPLY_TMP/tasks"
    tmp_places="$APPLY_TMP/places"
    tmp_settings="$APPLY_TMP/settings"
    have_tasks=0
    have_places=0
    have_settings=0

    while IFS=: read -r kind payload || [ -n "$kind" ]; do
        [ -z "$kind" ] && continue
        [ "${#payload}" -le 400000 ] || { echo "ERR|payload_too_large"; return 1; }
        case "$kind" in
            tasks) target="$tmp_tasks"; have_tasks=1 ;;
            places) target="$tmp_places"; have_places=1 ;;
            settings) target="$tmp_settings"; have_settings=1 ;;
            *) echo "ERR|unknown_kind"; return 1 ;;
        esac
        printf '%s' "$payload" | base64 -d > "$target" 2>/dev/null || {
            echo "ERR|base64_invalid"
            return 1
        }
    done

    if [ "$have_tasks" -ne 1 ] || [ "$have_places" -ne 1 ] || [ "$have_settings" -ne 1 ]; then
        echo "ERR|missing_kind"
        return 1
    fi

    if ! validate_tasks "$tmp_tasks"; then
        echo "ERR|config_invalid|tasks"
        return 1
    fi
    if ! validate_places "$tmp_places"; then
        echo "ERR|config_invalid|places"
        return 1
    fi
    if ! validate_settings "$tmp_settings"; then
        echo "ERR|config_invalid|settings"
        return 1
    fi

    # 备份现有配置；三份全部切换成功才算生效，中途失败回滚，避免半套配置
    backup_tasks="$APPLY_TMP/old_tasks"
    backup_places="$APPLY_TMP/old_places"
    backup_settings="$APPLY_TMP/old_settings"
    if [ -f "$DATA_DIR/task_config" ]; then
        cp -f "$DATA_DIR/task_config" "$backup_tasks" 2>/dev/null || { echo "ERR|write_failed"; return 1; }
    fi
    if [ -f "$DATA_DIR/place_config" ]; then
        cp -f "$DATA_DIR/place_config" "$backup_places" 2>/dev/null || { echo "ERR|write_failed"; return 1; }
    fi
    if [ -f "$DATA_DIR/settings_config" ]; then
        cp -f "$DATA_DIR/settings_config" "$backup_settings" 2>/dev/null || { echo "ERR|write_failed"; return 1; }
    fi

    switched=0
    if mv -f "$tmp_tasks" "$DATA_DIR/task_config" 2>/dev/null; then
        switched=1
        if mv -f "$tmp_places" "$DATA_DIR/place_config" 2>/dev/null; then
            if mv -f "$tmp_settings" "$DATA_DIR/settings_config" 2>/dev/null; then
                switched=2
            fi
        fi
    fi

    if [ "$switched" -ne 2 ]; then
        # 回滚：有备份的恢复，原先不存在的删除
        if [ -f "$backup_tasks" ]; then
            mv -f "$backup_tasks" "$DATA_DIR/task_config" 2>/dev/null
        else
            rm -f "$DATA_DIR/task_config" 2>/dev/null
        fi
        if [ -f "$backup_places" ]; then
            mv -f "$backup_places" "$DATA_DIR/place_config" 2>/dev/null
        else
            rm -f "$DATA_DIR/place_config" 2>/dev/null
        fi
        if [ -f "$backup_settings" ]; then
            mv -f "$backup_settings" "$DATA_DIR/settings_config" 2>/dev/null
        else
            rm -f "$DATA_DIR/settings_config" 2>/dev/null
        fi
        echo "ERR|write_failed"
        return 1
    fi

    chmod 600 "$DATA_DIR/task_config" "$DATA_DIR/place_config" "$DATA_DIR/settings_config" 2>/dev/null
    write_config_version
    # 记录配置变更时间：时间循环据此在短窗口内兜底重算，避免 SIGUSR1 丢失后错过临近任务
    date +%s > "$DATA_DIR/.config_changed_at" 2>/dev/null
    chmod 600 "$DATA_DIR/.config_changed_at" 2>/dev/null

    # 通知时间调度立即重算
    notify_time_loop

    tasks_count=$(grep -c . "$DATA_DIR/task_config" 2>/dev/null || true)
    places_count=$(grep -c . "$DATA_DIR/place_config" 2>/dev/null || true)
    echo "OK|apply|tasks=${tasks_count:-0},places=${places_count:-0}"
}

# 自动收集 BSSID：与 apply-all/自动任务共用同一把锁，避免互相覆盖地点配置。
cmd_collect_bssid() {
    place_id="$1"
    bssid="$2"
    [ -n "$place_id" ] || { echo "ERR|invalid_place"; return 1; }
    is_bssid "$bssid" || { echo "ERR|invalid_bssid"; return 1; }

    acquire_lock || { echo "ERR|lock_timeout"; return 1; }
    [ -f "$DATA_DIR/place_config" ] || { echo "ERR|no_places"; return 1; }

    tmp="$DATA_DIR/.place.tmp"
    : > "$tmp" 2>/dev/null || { echo "ERR|write_failed"; return 1; }
    found=0
    changed=0

    while IFS='|' read -r rid rname rssid rbssids rcheck; do
        [ -z "$rid" ] && continue
        if [ "$rid" = "$place_id" ] && [ "$rcheck" = "0" ]; then
            found=1
            # BSSID 大小写不敏感去重
            bssid_lc=$(printf '%s' "$bssid" | tr 'A-F' 'a-f')
            list_lc=$(printf '%s' "$rbssids" | tr 'A-F' 'a-f')
            case ",$list_lc," in
                *,"$bssid_lc",*) ;;
                *)
                    if [ -n "$rbssids" ]; then
                        rbssids="$rbssids,$bssid"
                    else
                        rbssids="$bssid"
                    fi
                    changed=1
                    ;;
            esac
        fi
        printf '%s|%s|%s|%s|%s\n' "$rid" "$rname" "$rssid" "$rbssids" "$rcheck" >> "$tmp"
    done < "$DATA_DIR/place_config"

    if [ "$found" = "0" ]; then
        rm -f "$tmp" 2>/dev/null
        echo "ERR|no_places"
        return 1
    fi

    if [ "$changed" = "1" ]; then
        mv -f "$tmp" "$DATA_DIR/place_config" 2>/dev/null || {
            rm -f "$tmp" 2>/dev/null
            echo "ERR|write_failed"
            return 1
        }
        chmod 600 "$DATA_DIR/place_config" 2>/dev/null
        write_config_version
        echo "OK|collect|added"
        return 0
    fi

    rm -f "$tmp" 2>/dev/null
    echo "OK|collect|exists"
}

command="$1"
[ $# -gt 0 ] && shift

case "$command" in
    state) cmd_state ;;
    action) cmd_action "$1" "${2:-}" ;;
    set-manual) cmd_set_manual "$1" ;;
    collect-bssid) cmd_collect_bssid "$1" "$2" ;;
    apply-all) cmd_apply_all ;;
    *)
        echo "ERR|unknown_command"
        exit 1
        ;;
esac
