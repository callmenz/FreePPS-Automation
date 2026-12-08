use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::thread;

use anyhow::Result;
use log::{error, info};

#[cfg(unix)]
use crate::common::constants::{DISABLE_FILE, MODULE_BASE_PATH, REMOVE_FILE};
use crate::common::utils;
#[cfg(unix)]
use crate::monitoring::FileMonitor;
use crate::monitoring::ModuleManager;
#[cfg(unix)]
use crate::monitoring::threads::watch_common::{self, MODULE_WATCH_MASK};
#[cfg(unix)]
use std::io;
#[cfg(unix)]
use std::path::Path;
#[cfg(unix)]
use std::sync::atomic::Ordering;

pub fn spawn_disable_file_monitor(
    running: Arc<AtomicBool>,
    module_manager: Arc<ModuleManager>,
    free_enabled: Arc<AtomicBool>,
) -> thread::JoinHandle<()> {
    thread::Builder::new()
        .name("disable-file-monitor".to_string())
        .spawn(move || {
            if let Err(e) = worker(running, module_manager, free_enabled) {
                error!("disable文件监控线程出错: {}", e);
            }
        })
        .expect("创建disable文件监控线程失败")
}

fn worker(
    running: Arc<AtomicBool>,
    module_manager: Arc<ModuleManager>,
    free_enabled: Arc<AtomicBool>,
) -> Result<()> {
    let thread_name = utils::get_current_thread_name();
    info!("[{}] 启动disable文件监控线程...", thread_name);

    #[cfg(unix)]
    {
        run_unix(running, module_manager, free_enabled)?;
    }

    #[cfg(not(unix))]
    {
        let _ = (running, module_manager, free_enabled);
    }

    Ok(())
}

#[cfg(unix)]
fn module_marked(path: &str) -> bool {
    Path::new(path).exists()
}

/// 根据 disable/remove 文件当前状态同步运行标志。
/// 返回 true 表示检测到 remove，调用方应停止进程。
#[cfg(unix)]
fn sync_marks(
    module_manager: &ModuleManager,
    free_enabled: &AtomicBool,
    marked: &mut bool,
) -> bool {
    if module_marked(REMOVE_FILE) {
        info!("检测到remove标记，停止FreePPS进程");
        return true;
    }

    let current = module_marked(DISABLE_FILE);
    if current != *marked {
        if let Err(e) = module_manager.handle_disable_file_change(current, free_enabled) {
            // 单次同步失败不能终止线程：保留旧状态，下个事件/超时再试
            error!("同步disable状态失败（继续运行）: {}", e);
            return false;
        }
        *marked = current;
    }
    false
}

#[cfg(unix)]
fn run_unix(
    running: Arc<AtomicBool>,
    module_manager: Arc<ModuleManager>,
    free_enabled: Arc<AtomicBool>,
) -> Result<()> {
    let file_monitor = FileMonitor::new()?;

    // 监听父目录，覆盖普通创建/删除与 tmp+rename 原子替换。
    // 先加 watch 再读取当前标记，避免两者之间的变化被漏掉。
    file_monitor.add_watch(MODULE_BASE_PATH, MODULE_WATCH_MASK)?;
    file_monitor.add_inotify_to_epoll()?;

    let wake_fd = crate::platform::wake_read_fd();
    if wake_fd >= 0 {
        file_monitor.add_fd_to_epoll(wake_fd, libc::EPOLLIN as u32, wake_fd as u64)?;
    }

    let mut marked = module_marked(DISABLE_FILE);
    // 启动时已禁用：同步共享标志，避免 PD 线程按旧 free=1 继续工作
    if marked && let Err(e) = module_manager.handle_disable_file_change(true, &free_enabled) {
        error!("初始化disable状态失败: {}", e);
    }
    // 已标记移除：尽快退出，不再等待信号
    if module_marked(REMOVE_FILE) {
        info!("检测到remove标记，停止FreePPS进程");
        running.store(false, Ordering::SeqCst);
        crate::platform::wake_blocked_threads();
        return Ok(());
    }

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
            if watch_lost && watch_common::rearm_module_watch(&file_monitor) {
                info!("模块目录watch已恢复");
                watch_lost = false;
                // watch 丢失期间可能已发生变化，恢复后重新同步
                if sync_marks(&module_manager, &free_enabled, &mut marked) {
                    running.store(false, Ordering::SeqCst);
                    crate::platform::wake_blocked_threads();
                    break;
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
            info!("模块目录watch失效，准备重新添加");
        }
        if !flags.overflow && !flags.module_mark_changed {
            continue;
        }

        if sync_marks(&module_manager, &free_enabled, &mut marked) {
            running.store(false, Ordering::SeqCst);
            crate::platform::wake_blocked_threads();
            break;
        }
    }

    Ok(())
}
