use log::error;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

#[cfg(unix)]
use std::sync::atomic::AtomicI32;
#[cfg(unix)]
use std::sync::atomic::AtomicPtr;

#[cfg(unix)]
static RUNNING_FLAG_PTR: AtomicPtr<AtomicBool> = AtomicPtr::new(std::ptr::null_mut());

// 信号处理器只做两件事：置 running=false、向管道写一个字节。
// 主线程阻塞在 read 上，不再需要 1 秒一次的 park_timeout。
#[cfg(unix)]
static WAKE_WRITE_FD: AtomicI32 = AtomicI32::new(-1);
#[cfg(unix)]
static WAKE_READ_FD: AtomicI32 = AtomicI32::new(-1);

#[cfg(unix)]
/// # Safety
/// 该函数作为异步信号处理器调用，需要保证 `RUNNING_FLAG_PTR` 指向的内存有效。
unsafe extern "C" fn termination_signal_handler(_sig: libc::c_int) {
    let ptr = RUNNING_FLAG_PTR.load(std::sync::atomic::Ordering::SeqCst);
    if !ptr.is_null() {
        unsafe {
            (*ptr).store(false, std::sync::atomic::Ordering::SeqCst);
        }
    }

    let fd = WAKE_WRITE_FD.load(std::sync::atomic::Ordering::SeqCst);
    if fd >= 0 {
        let byte = 1u8;
        unsafe {
            libc::write(fd, &byte as *const u8 as *const libc::c_void, 1);
        }
    }
}

#[cfg(unix)]
/// 注册终止信号处理器，返回读端 fd；失败返回 -1。
pub fn install_signal_handlers(running: &Arc<AtomicBool>) -> i32 {
    RUNNING_FLAG_PTR.store(
        Arc::as_ptr(running) as *mut AtomicBool,
        std::sync::atomic::Ordering::SeqCst,
    );

    let mut fds = [0 as libc::c_int; 2];
    // pipe2 + O_CLOEXEC：避免 exec（am broadcast）继承唤醒管道；失败时回退到 1 秒超时轮询
    let wake_read_fd = if unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC) } == -1 {
        error!(
            "创建退出唤醒管道失败: {}，监控线程回退到1秒超时轮询",
            std::io::Error::last_os_error()
        );
        -1
    } else {
        WAKE_WRITE_FD.store(fds[1], std::sync::atomic::Ordering::SeqCst);
        WAKE_READ_FD.store(fds[0], std::sync::atomic::Ordering::SeqCst);
        fds[0]
    };

    unsafe {
        let mut action: libc::sigaction = std::mem::zeroed();
        action.sa_sigaction = termination_signal_handler as *const () as usize;
        libc::sigemptyset(&mut action.sa_mask);
        action.sa_flags = libc::SA_RESTART;

        if libc::sigaction(libc::SIGINT, &action, std::ptr::null_mut()) == -1 {
            error!("注册SIGINT处理器失败: {}", std::io::Error::last_os_error());
        }

        if libc::sigaction(libc::SIGTERM, &action, std::ptr::null_mut()) == -1 {
            error!("注册SIGTERM处理器失败: {}", std::io::Error::last_os_error());
        }
    }

    wake_read_fd
}

#[cfg(unix)]
/// 阻塞等待终止信号；被信号中断时继续等待。
pub fn wait_for_termination(fd: i32) {
    if fd < 0 {
        return;
    }

    let mut byte = [0u8; 1];
    loop {
        let read = unsafe { libc::read(fd, byte.as_mut_ptr() as *mut libc::c_void, 1) };
        if read > 0 {
            break;
        }
        if read == 0 {
            break;
        }
        let err = std::io::Error::last_os_error();
        if err.raw_os_error() == Some(libc::EINTR) {
            continue;
        }
        error!("等待退出信号失败: {}", err);
        break;
    }
}

#[cfg(unix)]
/// 各监控线程把该 fd 加入自己的 epoll；主线程退出前写入数据唤醒它们。
pub fn wake_read_fd() -> i32 {
    WAKE_READ_FD.load(std::sync::atomic::Ordering::SeqCst)
}

#[cfg(unix)]
/// 唤醒所有阻塞在 epoll_wait 的监控线程。
pub fn wake_blocked_threads() {
    let fd = WAKE_WRITE_FD.load(std::sync::atomic::Ordering::SeqCst);
    if fd < 0 {
        return;
    }
    let bytes = [1u8; 8];
    unsafe {
        libc::write(fd, bytes.as_ptr() as *const libc::c_void, bytes.len());
    }
}

#[cfg(not(unix))]
pub fn wake_read_fd() -> i32 {
    -1
}

#[cfg(not(unix))]
pub fn wake_blocked_threads() {}

#[cfg(not(unix))]
pub fn install_signal_handlers(_: &Arc<AtomicBool>) -> i32 {
    -1
}

#[cfg(not(unix))]
pub fn wait_for_termination(_: i32) {}
