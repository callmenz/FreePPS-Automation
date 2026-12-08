use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use std::thread;

use anyhow::Result;
use log::{error, info, warn};

#[cfg(unix)]
use crate::common::constants::DATA_BASE_PATH;
use crate::common::constants::FREE_FILE;
use crate::common::utils;
#[cfg(unix)]
use crate::monitoring::threads::watch_common::{self, DATA_WATCH_MASK};
use crate::monitoring::{FileMonitor, ModuleManager};
#[cfg(unix)]
use std::io;
#[cfg(unix)]
use std::path::Path;

pub fn spawn_free_file_monitor(
    running: Arc<AtomicBool>,
    module_manager: Arc<ModuleManager>,
    free_enabled: Arc<AtomicBool>,
) -> thread::JoinHandle<()> {
    thread::Builder::new()
        .name("free-file-monitor".to_string())
        .spawn(move || {
            if let Err(e) = worker(running, module_manager, free_enabled) {
                error!("free文件监控线程出错: {}", e);
            }
        })
        .expect("创建free文件监控线程失败")
}

fn worker(
    running: Arc<AtomicBool>,
    module_manager: Arc<ModuleManager>,
    free_enabled: Arc<AtomicBool>,
) -> Result<()> {
    let thread_name = utils::get_current_thread_name();
    info!("[{}] 启动free文件监控线程...", thread_name);

    // 不在 native 创建 free 文件：由模块脚本（store/control）统一初始化。
    // 文件缺失时按暂停处理，等待脚本/用户创建后再由 inotify 唤醒。
    #[cfg(unix)]
    {
        run_unix(running, module_manager, free_enabled)?;
    }

    #[cfg(not(unix))]
    {
        let initial = !utils::module_disabled()
            && FileMonitor::read_file_content(FREE_FILE)
                .map(|content| content == "1")
                .unwrap_or(false);
        free_enabled.store(initial, Ordering::SeqCst);
        let _ = (running, module_manager, free_enabled);
    }

    Ok(())
}

/// 应用 free 文件内容：更新共享标志并通知 ModuleManager。
/// 单次失败只记录日志，不向上返回（避免监控线程退出）。
#[cfg(unix)]
fn apply_free_content(content: &str, module_manager: &ModuleManager, free_enabled: &AtomicBool) {
    let enabled = content == "1" && !utils::module_disabled();
    free_enabled.store(enabled, Ordering::SeqCst);
    if let Err(e) = module_manager.handle_free_file_change(content) {
        error!("处理free文件变化失败（继续运行）: {}", e);
    }
}

/// 读取当前 free 文件并应用；缺失时按暂停处理（不创建文件）。
#[cfg(unix)]
fn sync_from_free_file(module_manager: &ModuleManager, free_enabled: &AtomicBool) {
    match FileMonitor::read_file_content(FREE_FILE) {
        Ok(content) if content == "0" || content == "1" => {
            apply_free_content(&content, module_manager, free_enabled);
        }
        Ok(content) => {
            error!("free文件内容非法({:?})，保持当前状态", content);
        }
        Err(e) => {
            free_enabled.store(false, Ordering::SeqCst);
            if !Path::new(FREE_FILE).exists() {
                warn!("free文件不存在({})，按暂停处理", e);
                if let Err(e2) = module_manager.handle_free_file_change("0") {
                    error!("处理free文件缺失失败（继续运行）: {}", e2);
                }
            } else {
                error!("读取free文件失败({})，保持暂停并等待下次事件", e);
            }
        }
    }
}

#[cfg(unix)]
fn run_unix(
    running: Arc<AtomicBool>,
    module_manager: Arc<ModuleManager>,
    free_enabled: Arc<AtomicBool>,
) -> Result<()> {
    let file_monitor = FileMonitor::new()?;

    // 监听父目录而不是文件本身：脚本/App 用 tmp + rename 原子替换时也能收到事件。
    // 先 add_watch 再读取当前状态，避免两者之间的 free 变化被漏掉。
    file_monitor.add_watch(DATA_BASE_PATH, DATA_WATCH_MASK)?;
    file_monitor.add_inotify_to_epoll()?;

    // 退出唤醒：主线程收到信号后向管道写入，epoll 立即返回
    let wake_fd = crate::platform::wake_read_fd();
    if wake_fd >= 0 {
        file_monitor.add_fd_to_epoll(wake_fd, libc::EPOLLIN as u32, wake_fd as u64)?;
    }

    let initial_content = FileMonitor::read_file_content(FREE_FILE).unwrap_or_else(|e| {
        warn!("读取free文件失败({})，按暂停处理", e);
        String::new()
    });
    let initial = !utils::module_disabled() && initial_content == "1";
    free_enabled.store(initial, Ordering::SeqCst);

    let mut buffer = [0u8; 1024];
    let mut events = [libc::epoll_event { events: 0, u64: 0 }; 8];
    let mut watch_lost = false;
    while running.load(Ordering::SeqCst) {
        // watch 失效或没有退出唤醒管道时使用有限超时，保证能重加 watch/检查 running
        let timeout_ms = if watch_lost || wake_fd < 0 { 1_000 } else { -1 };
        let nfds = match file_monitor.wait_events(&mut events, timeout_ms) {
            Ok(nfds) => nfds,
            Err(err) => match err.raw_os_error() {
                Some(code) if code == libc::EINTR || code == libc::EAGAIN => continue,
                _ => {
                    error!("等待inotify事件失败，将在1秒后重试：{}", err);
                    thread::sleep(std::time::Duration::from_millis(1000));
                    continue;
                }
            },
        };

        if nfds <= 0 {
            if watch_lost && watch_common::rearm_data_watch(&file_monitor) {
                info!("free文件目录watch已恢复");
                watch_lost = false;
                // watch 丢失期间可能已发生变化，恢复后以文件为准重同步一次
                sync_from_free_file(&module_manager, &free_enabled);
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

        let bytes_read = unsafe {
            libc::read(
                file_monitor.inotify_fd,
                buffer.as_mut_ptr() as *mut std::os::raw::c_void,
                buffer.len(),
            )
        };

        if bytes_read < 0 {
            let err = io::Error::last_os_error();
            match err.raw_os_error() {
                Some(code) if code == libc::EINTR || code == libc::EAGAIN => {}
                _ => {
                    error!("读取inotify事件失败({})，1秒后重试", err);
                    thread::sleep(std::time::Duration::from_millis(1000));
                }
            }
            continue;
        }

        if bytes_read == 0 {
            continue;
        }

        let flags = watch_common::parse_watch_flags(&buffer, bytes_read as usize);
        if flags.watch_lost {
            watch_lost = true;
            info!("free文件目录watch失效，准备重新添加");
        }
        if flags.overflow || flags.free_changed || flags.watch_lost {
            // 队列溢出/目录丢失：以复读文件内容为准（free 缺失按暂停处理）
            sync_from_free_file(&module_manager, &free_enabled);
        }
    }

    Ok(())
}
