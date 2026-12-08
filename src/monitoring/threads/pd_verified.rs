use std::sync::Arc;
use std::sync::atomic::AtomicBool;
#[cfg(unix)]
use std::sync::atomic::AtomicU32;
use std::thread;

use anyhow::Result;
use log::{debug, error, info, warn};

#[cfg(unix)]
use crate::common::constants::{DATA_BASE_PATH, FREE_FILE, MODULE_BASE_PATH, PD_VERIFIED_PATH};
use crate::common::utils;
#[cfg(unix)]
use crate::monitoring::FileMonitor;
#[cfg(unix)]
use crate::monitoring::threads::watch_common::{self, DATA_WATCH_MASK, MODULE_WATCH_MASK};
use crate::pd::PdVerifier;
#[cfg(unix)]
use crate::pd::{BroadcastForger, SessionSignal, spawn_broadcast_forger_worker};
#[cfg(unix)]
use std::sync::atomic::Ordering;
#[cfg(unix)]
use std::time::{Duration, Instant};

pub fn spawn_pd_verified_monitor(
    running: Arc<AtomicBool>,
    pd_verifier: Arc<PdVerifier>,
    free_enabled: Arc<AtomicBool>,
) -> thread::JoinHandle<()> {
    thread::Builder::new()
        .name("qcom".to_string())
        .spawn(move || {
            if let Err(e) = worker(running, pd_verifier, free_enabled) {
                error!("qcom线程出错: {}", e);
            }
        })
        .expect("创建qcom线程失败")
}

fn worker(
    running: Arc<AtomicBool>,
    pd_verifier: Arc<PdVerifier>,
    free_enabled: Arc<AtomicBool>,
) -> Result<()> {
    let thread_name = utils::get_current_thread_name();
    info!("[{}] 启动qcom监控线程...", thread_name);

    #[cfg(unix)]
    run_unix(running, pd_verifier, free_enabled)?;

    #[cfg(not(unix))]
    {
        let _ = (running, pd_verifier, free_enabled);
    }

    Ok(())
}

/// qcom 监控线程的本地状态机状态。
///
/// enabled/paused_pending_restore 以 free/disable 文件为权威来源，
/// 每批事件前重新同步，避免 inotify 事件丢失导致状态陈旧。
#[cfg(unix)]
struct PdState {
    enabled: bool,
    /// 暂停且可能仍插电：需要 30 秒低频复核，拔出后恢复节点为 0
    paused_pending_restore: bool,
    last_pause_recheck: Instant,
    charging_session_active: bool,
}

#[cfg(unix)]
fn run_unix(
    running: Arc<AtomicBool>,
    pd_verifier: Arc<PdVerifier>,
    free_enabled: Arc<AtomicBool>,
) -> Result<()> {
    // 每线程独立创建 inotify（监控 free 与 disable/remove 标记），与 uevent 共用同一 epoll：
    // free=0 时也无限阻塞在 epoll_wait，由文件 inotify 事件唤醒，实现零周期唤醒
    let file_monitor = FileMonitor::new()?;
    // 先加 watch 再读取当前状态：避免“先读状态、后加 watch”之间漏掉 free 变化
    file_monitor.add_watch(DATA_BASE_PATH, DATA_WATCH_MASK)?;
    file_monitor.add_watch(MODULE_BASE_PATH, MODULE_WATCH_MASK)?;
    file_monitor.add_inotify_to_epoll()?;

    let wake_fd = crate::platform::wake_read_fd();
    if wake_fd >= 0 {
        file_monitor.add_fd_to_epoll(wake_fd, libc::EPOLLIN as u32, wake_fd as u64)?;
    }

    let uevent_sock = FileMonitor::create_uevent_monitor()?;
    if let Err(e) = file_monitor.add_fd_to_epoll(
        uevent_sock,
        (libc::EPOLLIN | libc::EPOLLPRI) as u32,
        uevent_sock as u64,
    ) {
        unsafe {
            libc::close(uevent_sock);
        }
        return Err(e);
    }

    info!(
        "[{}] 开始通过uevent监控qcom状态: {}",
        utils::get_current_thread_name(),
        PD_VERIFIED_PATH
    );

    // 共享原子仅作启动提示；watch 建立后以 free 文件读取结果为权威。
    let shared_enabled = free_enabled.load(Ordering::SeqCst);
    let file_enabled = watch_common::read_free_enabled();
    let available = watch_common::module_available();
    let mut state = PdState {
        enabled: available && file_enabled,
        paused_pending_restore: false,
        last_pause_recheck: Instant::now(),
        charging_session_active: false,
    };
    if !state.enabled {
        // 启动时若节点仍为 1（上次异常退出遗留），也武装一次复核将其恢复为 0
        let node_nonzero = FileMonitor::read_file_content(PD_VERIFIED_PATH)
            .map(|content| content != "0")
            .unwrap_or(true);
        state.paused_pending_restore =
            available && (watch_common::paused_restore_needed() || node_nonzero);
    }
    debug!(
        "[qcom] 启动状态: free文件={}, 共享标志={}, 可用={}",
        file_enabled, shared_enabled, available
    );

    // 金标动画广播伪造：会话状态由本线程（qcom）驱动，broadcast-forger 线程负责发送
    let session_gen = Arc::new(AtomicU32::new(0));
    let session_active = Arc::new(AtomicBool::new(false));
    let session_signal = Arc::new(SessionSignal::new());
    let broadcast_forger = Arc::new(BroadcastForger);
    let forger_handle = spawn_broadcast_forger_worker(
        Arc::clone(&running),
        Arc::clone(&session_gen),
        Arc::clone(&session_active),
        Arc::clone(&session_signal),
        Arc::clone(&broadcast_forger),
    );

    // 启动时若已处于充电状态（如开机前已插电）：初始化充电会话并触发金标动画广播伪造
    if state.enabled && watch_common::read_battery_status().as_deref() == Some("Charging") {
        start_charging_session(&mut state, &session_gen, &session_active, &session_signal);
        info!("[qcom] 启动时已处于充电状态，初始化充电会话并触发金标动画广播伪造");
    }

    let mut eintr_count: u64 = 0;
    let mut eagain_count: u64 = 0;
    let mut last_interrupt_report = Instant::now();
    let interrupt_report_interval = Duration::from_secs(60 * 60 * 10);
    let mut watch_lost = false;
    let mut inotify_buffer = [0u8; 1024];

    let mut events = [libc::epoll_event { events: 0, u64: 0 }; 10];

    while running.load(Ordering::SeqCst) {
        // watch 失效或没有退出唤醒管道时使用有限超时，保证能重加 watch/检查 running
        let timeout_ms = if watch_lost || wake_fd < 0 {
            1_000
        } else if !state.enabled && state.paused_pending_restore && watch_common::module_available()
        {
            30_000
        } else {
            -1
        };
        let nfds = match file_monitor.wait_events(&mut events, timeout_ms) {
            Ok(nfds) => nfds,
            Err(err) => {
                match err.raw_os_error() {
                    Some(code) if code == libc::EINTR || code == libc::EAGAIN => {
                        if code == libc::EINTR {
                            eintr_count += 1;
                        } else {
                            eagain_count += 1;
                        }

                        let now = Instant::now();
                        if now.duration_since(last_interrupt_report) >= interrupt_report_interval
                            && (eintr_count > 0 || eagain_count > 0)
                        {
                            debug!(
                                "epoll_wait暂时中断统计(最近{}秒): EINTR={}次, EAGAIN={}次",
                                interrupt_report_interval.as_secs(),
                                eintr_count,
                                eagain_count
                            );
                            eintr_count = 0;
                            eagain_count = 0;
                            last_interrupt_report = now;
                        }
                    }
                    Some(code) => {
                        error!("epoll_wait错误(code={})，5秒后重试：{}", code, err);
                        thread::sleep(Duration::from_millis(5000));
                    }
                    None => {
                        error!("epoll_wait错误(未知code)，5秒后重试：{}", err);
                        thread::sleep(Duration::from_millis(5000));
                    }
                }
                continue;
            }
        };

        if nfds == 0 {
            if watch_lost {
                // 监听的目录被删除/替换：重加 watch 后按文件重新同步状态
                if watch_common::rearm_data_watch(&file_monitor)
                    && watch_common::rearm_module_watch(&file_monitor)
                {
                    info!("[qcom] inotify watch已恢复");
                    watch_lost = false;
                    sync_state(&mut state, &session_gen, &session_active, &session_signal);
                }
                continue;
            }

            // 周期轻量重同步：防止 inotify 事件丢失后状态长期陈旧
            sync_state(&mut state, &session_gen, &session_active, &session_signal);

            // 暂停+充电兜底：定期确认是否已拔出，必要时恢复节点
            if !state.enabled
                && state.paused_pending_restore
                && watch_common::module_available()
                && state.last_pause_recheck.elapsed() >= Duration::from_secs(30)
            {
                state.last_pause_recheck = Instant::now();
                match watch_common::read_battery_status().as_deref() {
                    Some("Discharging") => {
                        if try_restore_paused_node(&pd_verifier) {
                            state.paused_pending_restore = false;
                        }
                    }
                    Some(other) => {
                        debug!("[qcom] 暂停复核：电池状态={}，继续保持30秒复核", other);
                    }
                    None => {
                        // 读取失败不能当作“未拔出”直接放弃：保持武装，下轮重试
                        debug!("[qcom] 暂停复核：电池状态读取失败，保持复核");
                    }
                }
            }
            continue;
        }

        if wake_fd >= 0
            && events
                .iter()
                .take(nfds as usize)
                .any(|ev| ev.u64 == wake_fd as u64)
        {
            break;
        }

        let mut state_synced = false;

        // 优先处理文件 inotify 事件，刷新 enabled 后再处理 uevent，
        // 保证同一批事件中 free=0/disable 时 uevent 不会被误处理
        if events
            .iter()
            .take(nfds as usize)
            .any(|ev| ev.u64 == file_monitor.inotify_fd as u64)
        {
            let bytes_read = unsafe {
                libc::read(
                    file_monitor.inotify_fd,
                    inotify_buffer.as_mut_ptr() as *mut std::os::raw::c_void,
                    inotify_buffer.len(),
                )
            };

            if bytes_read < 0 {
                let err = std::io::Error::last_os_error();
                match err.raw_os_error() {
                    Some(code) if code == libc::EINTR || code == libc::EAGAIN => {}
                    _ => {
                        error!("[qcom] 读取inotify事件失败({})，继续运行", err);
                        thread::sleep(Duration::from_millis(200));
                    }
                }
            } else if bytes_read > 0 {
                let flags = watch_common::parse_watch_flags(&inotify_buffer, bytes_read as usize);
                if flags.watch_lost {
                    watch_lost = true;
                    info!("[qcom] inotify watch失效，准备重新添加");
                }
                if flags.overflow
                    || flags.free_changed
                    || flags.module_mark_changed
                    || flags.watch_lost
                {
                    // watch 失效时也立即按文件重同步：目录被删除时 free 缺失应按暂停处理
                    sync_state(&mut state, &session_gen, &session_active, &session_signal);
                    state_synced = true;
                }
            }
        }

        // 处理 uevent 前再同步一次文件状态（inotify 可能丢失/尚未处理）
        if !state_synced
            && events
                .iter()
                .take(nfds as usize)
                .any(|ev| ev.u64 == uevent_sock as u64)
        {
            sync_state(&mut state, &session_gen, &session_active, &session_signal);
        }

        // 暂停态仍读取 uevent，但只处理拔出以恢复节点；其余事件用于重新武装复核
        for ev in events.iter().take(nfds as usize) {
            if ev.u64 != uevent_sock as u64 {
                continue;
            }
            // 管理器禁用/移除期间不接受新的 PPS 写入。
            // 必须把 socket 里的事件读掉：epoll 是电平触发，只 continue 会立即
            // 再次返回同一可读事件，造成 100% CPU 自旋。
            if !watch_common::module_available() {
                let mut buffer = [0u8; 4096];
                unsafe {
                    libc::recv(
                        uevent_sock,
                        buffer.as_mut_ptr() as *mut std::os::raw::c_void,
                        buffer.len(),
                        libc::MSG_DONTWAIT,
                    );
                }
                continue;
            }

            let mut buffer = [0u8; 4096];
            let bytes_read = unsafe {
                libc::recv(
                    uevent_sock,
                    buffer.as_mut_ptr() as *mut std::os::raw::c_void,
                    buffer.len(),
                    libc::MSG_DONTWAIT,
                )
            };

            if bytes_read <= 0 {
                continue;
            }

            let uevent_data = String::from_utf8_lossy(&buffer[..bytes_read as usize]);

            // 提取POWER_SUPPLY_STATUS
            let fields = uevent_data.split(['\0', '\n']);
            let status = fields
                .clone()
                .find(|field| field.starts_with("POWER_SUPPLY_STATUS="))
                .and_then(|field| field.split_once('=').map(|(_, value)| value));

            if !state.enabled {
                handle_paused_uevent(&mut state, status, &pd_verifier);
                continue;
            }

            let mut should_set_node = false;

            // 充电过程中不强制写入pd_verifed：
            // - 小米原装充电头：内核通过verify_process自行管理pd_verifed
            //   （verify结束后内核自己设pd_verifed=1），反复写入会干扰MIPPS握手
            // - 公版PPS充电头：内核不碰pd_verifed，依赖启动时设置的值
            // 仅在拔出(Discharging)时设置pd_verifed=1，为下次插电准备
            if let Some("Discharging") = status {
                if state.charging_session_active {
                    info!(
                        "[qcom] 检测到Charging→Discharging状态跳变，设置pd_verifed=1为下次插电准备"
                    );
                    should_set_node = true;
                    stop_charging_session(&mut state, &session_active, &session_signal);
                }
            } else if let Some("Charging") = status
                && !state.charging_session_active
            {
                start_charging_session(&mut state, &session_gen, &session_active, &session_signal);
                debug!("[qcom] 检测到充电会话开始");
            }

            if should_set_node {
                match FileMonitor::read_file_content(PD_VERIFIED_PATH) {
                    Ok(pd_content) if pd_content == "0" => {
                        info!("[qcom] 设置pd_verifed=1");
                        if let Err(e) = pd_verifier.set_pd_verified(true) {
                            // 单次写失败不能终止线程，下个拔插周期会再次尝试
                            error!("[qcom] 设置pd_verifed=1失败（继续运行）: {}", e);
                        }
                    }
                    Ok(_) => {}
                    Err(e) => {
                        warn!("[qcom] 读取pd_verifed失败，跳过本次写入: {}", e);
                    }
                }
            }
        }
    }

    if eintr_count > 0 || eagain_count > 0 {
        debug!(
            "epoll_wait暂时中断统计(线程退出前): EINTR={}次, EAGAIN={}次",
            eintr_count, eagain_count
        );
    }

    unsafe {
        libc::close(uevent_sock);
    }

    // 唤醒 forger 线程检查 running 标志，避免关机时等待 30s 超时
    session_signal.notify();
    if let Err(e) = forger_handle.join() {
        error!("[qcom] broadcast-forger线程join失败: {:?}", e);
    }

    Ok(())
}

/// 按 free/disable 文件重新同步本地状态。
///
/// - 禁用或 free=0：停止充电会话，暂停 PPS 写入；free=0 且可能插电时武装拔出复核
/// - 恢复启用：按当前 free 值恢复；若已充电且会话未激活，补触发金标广播
#[cfg(unix)]
fn sync_state(
    state: &mut PdState,
    session_gen: &AtomicU32,
    session_active: &AtomicBool,
    session_signal: &SessionSignal,
) {
    let available = watch_common::module_available();
    let new_enabled = available && watch_common::read_free_enabled();
    let was_enabled = state.enabled;

    if !new_enabled {
        if state.charging_session_active {
            stop_charging_session(state, session_active, session_signal);
            info!("[qcom] 暂停/禁用，停止充电会话");
        }
        if !available {
            // 禁用期间不写 PPS 节点，也不武装拔出恢复
            state.paused_pending_restore = false;
        } else if was_enabled || watch_common::paused_restore_needed() {
            // 已武装时不重置计时；即使电池已报 Discharging 也保留既有武装，
            // 交给复核/拔出事件完成节点恢复后再清除（否则超时分支会漏恢复）。
            if !state.paused_pending_restore {
                state.last_pause_recheck = Instant::now();
                state.paused_pending_restore = true;
            }
        }
        if was_enabled {
            info!("[qcom] free文件为0或模块已禁用，暂停PPS写入（保留拔出恢复）");
        }
        state.enabled = false;
        return;
    }

    state.paused_pending_restore = false;
    if !was_enabled {
        info!("[qcom] free文件恢复为1，恢复PD验证节点监控");
        // 恢复时若已处于充电状态（free=0/禁用期间未跟踪会话），补触发金标动画广播伪造
        if !state.charging_session_active
            && watch_common::read_battery_status().as_deref() == Some("Charging")
        {
            start_charging_session(state, session_gen, session_active, session_signal);
            info!("[qcom] free恢复时已处于充电状态，触发金标动画广播伪造");
        }
    }
    state.enabled = true;
}

/// 暂停态处理 uevent：拔出则恢复节点；充电/状态未知则重新武装 30 秒复核。
#[cfg(unix)]
fn handle_paused_uevent(state: &mut PdState, status: Option<&str>, pd_verifier: &PdVerifier) {
    let battery = watch_common::read_battery_status();
    let unplugged = matches!(status, Some("Discharging"))
        || (status.is_none() && battery.as_deref() == Some("Discharging"));

    if unplugged {
        if try_restore_paused_node(pd_verifier) {
            state.paused_pending_restore = false;
        }
        return;
    }

    // 暂停态收到 Charging/任意非 Discharging 事件时重新武装；
    // 事件不带 POWER_SUPPLY_STATUS（本设备常见）时，若节点值 != 0 也必须武装。
    let arm = match status {
        Some(_) => true,
        None => match FileMonitor::read_file_content(PD_VERIFIED_PATH) {
            Ok(pd_content) => pd_content != "0",
            Err(e) => {
                debug!("[qcom] 暂停态读取节点失败({})，保守武装复核", e);
                true
            }
        },
    };

    if arm {
        // 已经武装时不重置计时，避免充电期间频繁 uevent 让 30 秒复核永不触发
        if !state.paused_pending_restore {
            info!("[qcom] 暂停态检测到插电/状态变化，武装30秒拔出复核");
            state.paused_pending_restore = true;
            state.last_pause_recheck = Instant::now();
        }
    }
}

/// 暂停态把节点恢复为 0。
///
/// 写 0 前重读 free，仅当仍为 "0" 才写，避免与 free=1 的写 1 竞争。
/// 返回 true 表示本次已处理完（无需继续复核）；false 表示应保留复核稍后重试。
#[cfg(unix)]
fn try_restore_paused_node(pd_verifier: &PdVerifier) -> bool {
    match FileMonitor::read_file_content(FREE_FILE) {
        Ok(content) if content == "0" => {}
        Ok(content) => {
            debug!("[qcom] 暂停恢复前发现free={:?}，跳过写0", content);
            return true;
        }
        Err(e) => {
            debug!("[qcom] 暂停恢复前读取free失败({})，暂不写0", e);
            return false;
        }
    }

    match FileMonitor::read_file_content(PD_VERIFIED_PATH) {
        Ok(pd_content) => {
            if pd_content != "0" {
                info!(
                    "[qcom] 暂停态复核发现已拔出（pd_verifed={}），恢复为0",
                    pd_content
                );
                if let Err(e) = pd_verifier.set_pd_verified(false) {
                    error!("[qcom] 恢复pd_verifed=0失败（将继续重试）: {}", e);
                    return false;
                }
            } else {
                debug!("[qcom] 暂停态复核确认pd_verifed已为0");
            }
            true
        }
        Err(e) => {
            warn!("[qcom] 读取pd_verifed失败（将继续重试）: {}", e);
            false
        }
    }
}

/// 开始一次充电会话并触发金标动画广播伪造（幂等：已在会话中时不重复触发）
#[cfg(unix)]
fn start_charging_session(
    state: &mut PdState,
    session_gen: &AtomicU32,
    session_active: &AtomicBool,
    session_signal: &SessionSignal,
) {
    if !state.charging_session_active {
        state.charging_session_active = true;
        // SeqCst：aarch64 上保证 generation 与 active 的先后顺序对 forger 线程可见
        session_gen.fetch_add(1, Ordering::SeqCst);
        session_active.store(true, Ordering::SeqCst);
        session_signal.notify();
    }
}

/// 结束充电会话，停止金标动画广播补发
#[cfg(unix)]
fn stop_charging_session(
    state: &mut PdState,
    session_active: &AtomicBool,
    session_signal: &SessionSignal,
) {
    state.charging_session_active = false;
    session_active.store(false, Ordering::SeqCst);
    session_signal.notify();
}
