FreePPS 模块与 App 共享数据格式（v1）
=====================================

所有配置与运行数据位于 /data/adb/freepps/ 下，权限 0600，属主 root:root。
模块目录 /data/adb/modules/FreePPS/ 只保留脚本、native、管理器标记、PID 与运行时锁。
旧版放在模块目录内的配置会在首次运行时迁移到 /data/adb/freepps，迁移成功后删除旧副本。

1. 自动任务配置：task_config
-------------------------------------
每行一条任务，字段用 | 分隔：

  id|enabled|trigger|days|time|placeId|action|name

  id       : 任务唯一标识（字符串，不含 |）
  enabled  : 1/0
  trigger  : TIME | WIFI_CONNECT | WIFI_DISCONNECT
  days     : 1,2,3,4,5,6,7（1=周一,7=周日；空=每天）
  time     : HH:MM（仅 TIME 使用；非 TIME 必须为空）
  placeId  : 地点 id
             - TIME：可选（空=不限制地点）
             - 非 TIME 且 enabled=1：必填
             - 非 TIME 且 enabled=0：可为空（App 导出时会跳过这类任务）
  action   : LOCK（写 free=1）| PAUSE（写 free=0）
  name     : 任务显示名（用于执行历史，可为空）

  校验：字段数、枚举、时间格式、星期、动作；placeId 非空时由 | 分隔保证不含 |。

2. 地点配置：place_config
-------------------------------------
每行一条地点，字段用 | 分隔：

  id|name|ssid|bssids|bssidCheck

  id         : 地点唯一标识
  name       : 地点名称（不含 |）
  ssid       : WiFi 名称，使用百分号编码保存：
               % -> %25, | -> %7C, CR -> %0D, LF -> %0A
               模块比较前解码，因此 SSID 可含任意字符（含中文、首尾空格、|、换行）
  bssids     : 逗号分隔的 BSSID 列表（可为空）
  bssidCheck : 1=校验 BSSID（SSID+BSSID 匹配）| 0=仅 SSID 匹配并自动收集新 BSSID

  iw 对中文/控制字符/反斜杠输出为 \xNN / \\，首尾空格输出为 \x20；
  模块读取 iw link 后单次扫描反转义为真实 UTF-8 再比较，
  事件日志与 current_ssid 记录真实 SSID。

3. 设置：settings_config
-------------------------------------
每行 key=value（固定两行，App 导出顺序如下）：
  travel_mode=1|0        （出差模式，1 时暂停所有自动任务）
  manual_protect=60      （手动操作保护期，秒；0=关闭；缺失/非法时按 60 处理）

4. 当前状态：runtime_state（由 wifi_events 单写，App 只读）
-------------------------------------
每行 key=value：
  current_place=<地点id或空>
  current_ssid=<SSID>（真实 UTF-8；CR/LF 以空格代替，保证单行）
  current_bssid=<BSSID>
  last_event=connect|disconnect|roam
  last_event_time=<yyyy-MM-dd HH:mm:ss>

  手动保护时间戳单独保存在 .last_manual_ts（unix 秒，由 control.sh 写）。

5. 执行历史：task_history.log（由模块追加，App 只读）
-------------------------------------
每行一条：
  yyyy-MM-dd HH:mm:ss|任务名|触发原因|结果|目标状态|详情

  触发原因：TIME | WIFI_CONNECT | WIFI_DISCONNECT
  结果：EXECUTED | SKIPPED
  目标状态：LOCK | PAUSE（无效动作时为 unknown）
  详情：
    EXECUTED：scheduled（TIME）
              <SSID>/<BSSID>（WIFI_CONNECT）
              left <地点id>（WIFI_DISCONNECT）
    SKIPPED ：already | travel_mode | manual_protect | module_disabled
              | state_unknown | write_failed | lock_timeout | invalid_action

  任务名与详情中的 % | CR LF 分别转义为 %25 %7C %0D %0A，保证单行协议。

6. 事件日志：wifi_events.log（由模块追加，App 只读）
-------------------------------------
  yyyy-MM-dd HH:mm:ss|事件类型|SSID|BSSID|匹配地点|执行动作
  事件类型：CONNECT | DISCONNECT | ROAM
  执行动作：本次事件实际执行的动作，逗号分隔的 <LOCK|PAUSE>:<任务名>；
            没有执行时为空白。SSID 与执行动作字段按第 5 节规则转义。
  只记录主 wlan* 接口事件，p2p0/wifi-aware0 等虚拟接口被忽略。

7. 运行状态、默认值与信号
-------------------------------------
  free            : 1=锁定 PPS，0=暂停；首次安装默认 0。
  .time_loop.pid  : 时间调度线程 PID。时间循环在 SIGUSR1 trap 就绪后写入自身 PID；
                    App 写完配置后由 control.sh 校验完整路径、排除
                    wifi_events.pid 的主 PID、确认目标 PPID 等于主 PID 后
                    发送 SIGUSR1，并在必要时结束 .time_loop.sleep.pid 指向的
                    当前 sleep 子进程，让调度立即重算。
  .time_loop.sleep.pid : 时间循环当前 sleep 子进程 PID，仅用于配置更新唤醒，
                    退出/卸载时清理。
  FreePPS.pid     : native 后端 PID，卸载时用于停止进程。
  wifi_events.pid : 事件监听 PID；PID 会结合 /proc 命令行完整路径校验。
  .time_done      : 当天已执行的 TIME 任务（id=YYYYMMDD），跨深度睡眠/重启去重。
  disable / remove: 管理器禁用/移除标记。存在时不接受新的 PPS 写入，
                    也不改写 free（用户选择独立保留）；remove 出现时
                    native 进程主动退出。
  文件权限        : 配置、状态与日志 0600；目录 0700。
  日志轮转        : wifi_events.log / task_history.log /
                    logs/wifi_events_service.log / logs/service.log
                    超过 256 KiB 时轮转为 *.1。
  卸载            : uninstall.sh 先按 PID 文件、再按 /proc 命令行完整路径
                    扫描并停止 native/监听/时间循环（有界 TERM→KILL），
                    清理 PID/锁/FIFO/disabled/debug/.time_done 等运行时文件；
                    /data/adb/freepps 下的用户配置与历史默认保留。

8. 唯一写入入口：control.sh
-------------------------------------
  control.sh state
      输出三行 key=value：free=<0|1|unknown>、disabled=<0|1>、
      config_version=<epoch>。

  control.sh action <LOCK|PAUSE|TOGGLE> [manual|auto|空]
      第二参数只接受 manual / auto / 空，非法值返回 ERR|invalid_manual。
      加锁后原子替换 free。
        manual：同时写入 .last_manual_ts=当前时间（手动操作保护）
        auto  ：锁内复查 .last_manual_ts 与 settings 的 manual_protect；
                保护期内返回 ERR|manual_protect 且不清除时间戳；
                否则写入 .last_manual_ts=0（自动任务清除保护）
        空    ：不写时间戳（兼容旧调用）
      回执：OK|动作|目标值|changed 或 OK|动作|目标值|already；
            ERR|disabled | ERR|manual_protect | ERR|state_unknown
            | ERR|invalid_action | ERR|invalid_manual | ERR|lock_timeout
            | ERR|write_failed。

  control.sh set-manual <unix秒>
      只更新 .last_manual_ts。

  control.sh collect-bssid <placeId> <BSSID>
      仅对 bssidCheck=0 的地点生效，追加新 BSSID 并原子更新 config_version。
      回执：OK|collect|added 或 OK|collect|exists；
            ERR|invalid_place | ERR|invalid_bssid | ERR|no_places
            | ERR|lock_timeout | ERR|write_failed。

  control.sh apply-all
      stdin 每行 kind:base64（tasks/places/settings 各一次，单行载荷上限 400000 字节）。
      先加锁，再在数据目录下创建唯一临时目录（mktemp -d，失败退回 .apply.$$），
      三份配置全部解码、校验通过并备份现有配置后才依次切换；
      任一 mv 失败会回滚三份配置，不会留下"新任务+旧地点/设置"的半套配置。
      成功后原子写 config_version，并向时间循环发送 SIGUSR1。
      回执：OK|apply|tasks=N,places=M 或 ERR|config_invalid|<kind>；
            ERR|payload_too_large | ERR|unknown_kind | ERR|base64_invalid
            | ERR|missing_kind | ERR|lock_timeout | ERR|write_failed。

9. WiFi 监听行为
-------------------------------------
  - 优先 iw event + iw dev <iface> link；iw 不可用/失败时回退 cmd wifi status。
  - boot 早期 iw 不可执行时按需重新解析；无 iw 期间每 30 秒用 cmd wifi status
    轮询并在连接状态变化时合成 CONNECT/ROAM/DISCONNECT，iw 恢复后自动切回事件监听。
  - 事件订阅建立后会补一次状态核对，补发启动窗口内错过的
    CONNECT/ROAM/DISCONNECT。
  - touch wifi_events.disabled：看门狗在数秒内结束 iw，读循环退出后清理
    PID/FIFO/锁；删除该文件后重启模块或等待下一次启动恢复监听。
  - 深度睡眠/Doze 错过的 TIME 任务在当天到达计划时间后补跑一次，
    .time_done 记录 id=YYYYMMDD 防止重复；调度每次唤醒按本地时间重算，
    不使用"本地日长=86400"推算绝对时间。
  - 带地点条件的 TIME 任务在执行前实时读取 `iw dev <iface> link` 并匹配地点，
    不依赖可能滞后的 runtime_state.current_place。
  - 配置写入后 20 秒内，时间调度每 10 秒兜底重算一次；窗口过后恢复原睡眠节奏，
    避免 SIGUSR1 丢失时错过临近任务。
