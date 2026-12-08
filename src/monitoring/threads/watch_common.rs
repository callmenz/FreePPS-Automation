//! 监控线程共用的状态读取与 inotify 事件处理辅助。
//!
//! 目标：
//! - 事件循环内的单次 IO 失败只记录日志，不向上返回错误（避免线程退出）；
//! - 读取失败按“暂停/保守”处理，不把未知状态当成“已拔出”；
//! - 统一 free/disable/remove 相关 inotify 掩码与重加 watch 逻辑。

use crate::common::constants::{
    BATTERY_STATUS_PATH, DATA_BASE_PATH, FREE_FILE, IN_CLOSE_WRITE, IN_CREATE, IN_DELETE,
    IN_MOVED_FROM, IN_MOVED_TO, MODULE_BASE_PATH,
};
use crate::common::utils;
use crate::monitoring::FileMonitor;
use log::{debug, warn};

/// free 文件所在目录的监控掩码。
/// IN_DELETE/IN_MOVED_FROM 用于发现 free 被删除或 rename 走；IN_MOVED_TO 覆盖原子替换。
pub const DATA_WATCH_MASK: u32 = IN_CLOSE_WRITE | IN_MOVED_TO | IN_DELETE | IN_MOVED_FROM;

/// 模块目录的监控掩码（disable/remove 标记）。
pub const MODULE_WATCH_MASK: u32 = IN_CREATE | IN_DELETE | IN_MOVED_TO | IN_MOVED_FROM;

/// 一批 inotify 事件中与监控线程相关的变化。
#[derive(Debug, Default)]
pub struct WatchFlags {
    /// free 文件内容可能变化（含被删除/移走）
    pub free_changed: bool,
    /// disable/remove 标记可能变化
    pub module_mark_changed: bool,
    /// 内核事件队列溢出，需要以重读文件为准
    pub overflow: bool,
    /// 监听的目录本身被删除/替换，watch 已失效，需要重加
    pub watch_lost: bool,
}

/// 解析 inotify 事件并归类。单次 read 的字节数在入口处夹紧到缓冲区长度。
pub fn parse_watch_flags(buffer: &[u8], bytes_read: usize) -> WatchFlags {
    let mut flags = WatchFlags::default();

    for (mask, name) in FileMonitor::parse_inotify_events(buffer, bytes_read) {
        if (mask & libc::IN_Q_OVERFLOW) != 0 {
            flags.overflow = true;
        }
        if (mask & (libc::IN_IGNORED | libc::IN_DELETE_SELF)) != 0 {
            flags.watch_lost = true;
        }
        if name == "free"
            && (mask & (IN_CLOSE_WRITE | IN_MOVED_TO | IN_DELETE | IN_MOVED_FROM)) != 0
        {
            flags.free_changed = true;
        }
        if (name == "disable" || name == "remove")
            && (mask & (IN_CREATE | IN_DELETE | IN_MOVED_TO | IN_MOVED_FROM | IN_CLOSE_WRITE)) != 0
        {
            flags.module_mark_changed = true;
        }
    }

    flags
}

/// 读取电池状态。
///
/// 读取失败返回 None 并记录日志；调用方必须按“未知/保守”处理，
/// 不能把 None 当成“未拔出”直接跳过恢复。
pub fn read_battery_status() -> Option<String> {
    match FileMonitor::read_file_content(BATTERY_STATUS_PATH) {
        Ok(content) => Some(content),
        Err(e) => {
            warn!("读取电池状态失败({}): {}", BATTERY_STATUS_PATH, e);
            None
        }
    }
}

/// 读取 free 文件并按“启用”语义返回。
///
/// 文件缺失、读取失败或内容非法时一律返回 false（暂停），
/// 避免在状态未知时继续写 PPS 节点。读取错误用 debug 级别，避免事件循环刷屏。
pub fn read_free_enabled() -> bool {
    match FileMonitor::read_file_content(FREE_FILE) {
        Ok(content) if content == "1" => true,
        Ok(content) if content == "0" => false,
        Ok(content) => {
            warn!("free文件内容非法({:?})，按暂停处理", content);
            false
        }
        Err(e) => {
            debug!("读取free文件失败({}): {}，按暂停处理", FREE_FILE, e);
            false
        }
    }
}

/// 暂停态是否需要武装拔出复核：只有明确 Discharging 才认为已拔出。
/// 读取失败（None）按“仍可能插电”保守处理。
pub fn paused_restore_needed() -> bool {
    !matches!(read_battery_status().as_deref(), Some("Discharging"))
}

/// 当前是否未禁用/未标记移除。
pub fn module_available() -> bool {
    !utils::module_disabled()
}

/// 重新添加 free 目录 watch（幂等：watch 已存在时返回已有 wd）。
pub fn rearm_data_watch(file_monitor: &FileMonitor) -> bool {
    match file_monitor.add_watch(DATA_BASE_PATH, DATA_WATCH_MASK) {
        Ok(_) => true,
        Err(e) => {
            debug!("重新添加free目录监控失败: {}", e);
            false
        }
    }
}

/// 重新添加模块目录 watch（幂等）。
pub fn rearm_module_watch(file_monitor: &FileMonitor) -> bool {
    match file_monitor.add_watch(MODULE_BASE_PATH, MODULE_WATCH_MASK) {
        Ok(_) => true,
        Err(e) => {
            debug!("重新添加模块目录监控失败: {}", e);
            false
        }
    }
}
