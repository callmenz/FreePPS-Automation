#!/system/bin/sh
#
# 共享数据目录：配置与用户状态放在模块目录之外，KSU 升级/降级不会覆盖。
# 由 service.sh / wifi_events.sh / control.sh 以 `. "$MODDIR/store.sh"` 方式引用。

DATA_DIR="${FREEPPS_DATA_DIR:-/data/adb/freepps}"

init_store() {
    mkdir -p "$DATA_DIR" "$DATA_DIR/logs" 2>/dev/null
    chmod 700 "$DATA_DIR" "$DATA_DIR/logs" 2>/dev/null

    # 从旧版模块目录一次性迁移；已有数据优先，绝不覆盖。
    # 先写临时文件再 mv，迁移成功后删除模块目录内的旧副本。
    for name in free task_config place_config settings_config runtime_state \
        .last_manual_ts task_history.log wifi_events.log config_version; do
        [ -f "$DATA_DIR/$name" ] && continue
        [ -f "$MODDIR/$name" ] || continue
        tmp="$DATA_DIR/.migrate.$$"
        if cp -f "$MODDIR/$name" "$tmp" 2>/dev/null \
            && mv -f "$tmp" "$DATA_DIR/$name" 2>/dev/null; then
            rm -f "$MODDIR/$name" 2>/dev/null
        fi
        rm -f "$tmp" 2>/dev/null
    done

    # 首次运行默认暂停
    [ -f "$DATA_DIR/free" ] || printf 0 > "$DATA_DIR/free" 2>/dev/null

    for name in free task_config place_config settings_config runtime_state \
        .last_manual_ts task_history.log wifi_events.log config_version .time_done; do
        [ -f "$DATA_DIR/$name" ] && chmod 600 "$DATA_DIR/$name" 2>/dev/null
    done
}
