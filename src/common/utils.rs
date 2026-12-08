use std::thread;

/// 获取当前线程的名称
pub fn get_current_thread_name() -> String {
    thread::current()
        .name()
        .map(|s| s.to_string())
        .unwrap_or_else(|| format!("unnamed-thread-{:?}", thread::current().id()))
}

/// 管理器是否已禁用或标记移除模块。
#[cfg(unix)]
pub fn module_disabled() -> bool {
    use std::path::Path;
    Path::new(crate::common::constants::DISABLE_FILE).exists()
        || Path::new(crate::common::constants::REMOVE_FILE).exists()
}

/// 非 unix 平台没有管理器标记文件，恒为可用。
#[cfg(not(unix))]
pub fn module_disabled() -> bool {
    false
}
