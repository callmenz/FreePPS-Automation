use crate::common::FreePPSError;
use anyhow::Result;
use std::fs;

#[cfg(unix)]
use libc::c_int;
#[cfg(unix)]
use std::io;
#[cfg(unix)]
use std::os::raw::c_char;

/// 文件监控器
pub struct FileMonitor {
    #[cfg(unix)]
    pub inotify_fd: c_int,
    #[cfg(unix)]
    epoll_fd: c_int,
}

impl FileMonitor {
    #[cfg(unix)]
    pub fn new() -> Result<Self> {
        // 外部函数声明（仅Unix）
        unsafe extern "C" {
            fn inotify_init1(flags: c_int) -> c_int;
            fn epoll_create1(flags: c_int) -> c_int;
        }

        // 所有 fd 都带 CLOEXEC，避免后续 exec（如 am broadcast）继承监听 fd
        let inotify_fd = unsafe { inotify_init1(libc::IN_CLOEXEC) };
        if inotify_fd == -1 {
            return Err(FreePPSError::InotifyError("无法初始化inotify".to_string()).into());
        }

        // 创建epoll实例
        let epoll_fd = unsafe { epoll_create1(libc::EPOLL_CLOEXEC) };
        if epoll_fd == -1 {
            unsafe {
                libc::close(inotify_fd);
            }
            return Err(FreePPSError::InotifyError("无法初始化epoll".to_string()).into());
        }

        Ok(Self {
            inotify_fd,
            epoll_fd,
        })
    }

    /// 读取文件内容。
    ///
    /// 文件不存在/读取失败返回错误（不再返回空字符串），调用方需显式处理缺失场景，
    /// 避免把“文件不存在”误当成空内容再写回。
    pub fn read_file_content(path: &str) -> Result<String> {
        let content = fs::read_to_string(path)
            .map_err(FreePPSError::FileOperation)?
            .trim()
            .to_string();

        Ok(content)
    }

    /// 写入文件内容
    pub fn write_file_content(path: &str, content: &str) -> Result<()> {
        fs::write(path, content).map_err(FreePPSError::FileOperation)?;
        Ok(())
    }

    /// 添加文件监控
    #[cfg(unix)]
    pub fn add_watch(&self, path: &str, mask: u32) -> Result<i32> {
        use std::ffi::CString;

        // 外部函数声明（仅Unix）
        unsafe extern "C" {
            fn inotify_add_watch(fd: c_int, pathname: *const c_char, mask: u32) -> c_int;
        }

        let path_cstring = CString::new(path)
            .map_err(|e| FreePPSError::InotifyError(format!("路径转换失败: {}", e)))?;

        let wd = unsafe { inotify_add_watch(self.inotify_fd, path_cstring.as_ptr(), mask) };

        if wd == -1 {
            return Err(FreePPSError::InotifyError(format!("无法监控文件: {}", path)).into());
        }

        Ok(wd)
    }

    /// 将任意 fd 添加到 epoll（只应在初始化时调用一次）
    #[cfg(unix)]
    pub fn add_fd_to_epoll(&self, fd: c_int, events: u32, data: u64) -> Result<()> {
        unsafe extern "C" {
            fn epoll_ctl(epfd: c_int, op: c_int, fd: c_int, event: *mut libc::epoll_event)
            -> c_int;
        }

        let mut event = libc::epoll_event { events, u64: data };

        let result = unsafe { epoll_ctl(self.epoll_fd, libc::EPOLL_CTL_ADD, fd, &mut event) };

        if result == -1 {
            return Err(FreePPSError::InotifyError("无法将fd添加到epoll".to_string()).into());
        }

        Ok(())
    }

    /// 将任意 fd 从 epoll 中移除（保留给需要临时退订的调用方）
    #[cfg(unix)]
    #[allow(dead_code)]
    pub fn remove_fd_from_epoll(&self, fd: c_int) -> Result<()> {
        unsafe extern "C" {
            fn epoll_ctl(epfd: c_int, op: c_int, fd: c_int, event: *mut libc::epoll_event)
            -> c_int;
        }

        let result =
            unsafe { epoll_ctl(self.epoll_fd, libc::EPOLL_CTL_DEL, fd, std::ptr::null_mut()) };

        if result == -1 {
            return Err(FreePPSError::InotifyError("无法将fd从epoll移除".to_string()).into());
        }

        Ok(())
    }

    /// 解析一批 inotify 事件（mask + 文件名）。
    /// 文件名来自父目录监听；直接监听文件时为空字符串。
    #[cfg(unix)]
    pub fn parse_inotify_events(buffer: &[u8], bytes_read: usize) -> Vec<(u32, String)> {
        let event_size = std::mem::size_of::<libc::inotify_event>();
        let mut parsed = Vec::new();
        let mut offset = 0usize;
        // 防御异常返回值：绝不能越过缓冲区末尾读取
        let bytes_read = bytes_read.min(buffer.len());

        while offset + event_size <= bytes_read {
            // inotify_event 可能未对齐，必须用 read_unaligned 避免 UB
            let event = unsafe {
                std::ptr::read_unaligned(buffer.as_ptr().add(offset) as *const libc::inotify_event)
            };
            let remaining = bytes_read - offset - event_size;
            let name_len = (event.len as usize).min(remaining);
            let name = if name_len > 0 {
                let name_bytes = unsafe {
                    std::slice::from_raw_parts(buffer.as_ptr().add(offset + event_size), name_len)
                };
                let end = name_bytes
                    .iter()
                    .position(|byte| *byte == 0)
                    .unwrap_or(name_len);
                String::from_utf8_lossy(&name_bytes[..end]).into_owned()
            } else {
                String::new()
            };
            parsed.push((event.mask, name));
            offset += event_size + event.len as usize;
        }

        parsed
    }

    /// 将 inotify_fd 添加到 epoll（只应在初始化时调用一次）
    #[cfg(unix)]
    pub fn add_inotify_to_epoll(&self) -> Result<()> {
        self.add_fd_to_epoll(
            self.inotify_fd,
            libc::EPOLLIN as u32,
            self.inotify_fd as u64,
        )
    }

    /// 等待 epoll 事件
    #[cfg(unix)]
    pub fn wait_events(
        &self,
        events: &mut [libc::epoll_event],
        timeout_ms: c_int,
    ) -> io::Result<c_int> {
        let nfds = unsafe {
            libc::epoll_wait(
                self.epoll_fd,
                events.as_mut_ptr(),
                events.len() as c_int,
                timeout_ms,
            )
        };

        if nfds == -1 {
            Err(io::Error::last_os_error())
        } else {
            Ok(nfds)
        }
    }

    /// 创建uevent监控
    #[cfg(unix)]
    pub fn create_uevent_monitor() -> Result<c_int> {
        use std::mem;

        unsafe {
            // 创建netlink socket用于监听uevent
            let sock = libc::socket(
                libc::PF_NETLINK,
                libc::SOCK_DGRAM | libc::SOCK_CLOEXEC,
                libc::NETLINK_KOBJECT_UEVENT,
            );

            if sock == -1 {
                return Err(FreePPSError::InotifyError("无法创建uevent socket".to_string()).into());
            }

            // 绑定socket
            let mut sa: libc::sockaddr_nl = mem::zeroed();
            sa.nl_family = libc::AF_NETLINK as u16;
            sa.nl_groups = 0x1; // 接收uevent组消息
            sa.nl_pid = 0; // 内核发送给用户空间

            let result = libc::bind(
                sock,
                &sa as *const libc::sockaddr_nl as *const libc::sockaddr,
                mem::size_of::<libc::sockaddr_nl>() as u32,
            );

            if result == -1 {
                libc::close(sock);
                return Err(FreePPSError::InotifyError("无法绑定uevent socket".to_string()).into());
            }

            Ok(sock)
        }
    }
}

impl Drop for FileMonitor {
    fn drop(&mut self) {
        #[cfg(unix)]
        {
            // 外部函数声明（仅Unix）
            unsafe extern "C" {
                fn close(fd: c_int) -> c_int;
            }

            if self.inotify_fd != -1 {
                unsafe {
                    close(self.inotify_fd);
                }
            }

            if self.epoll_fd != -1 {
                unsafe {
                    close(self.epoll_fd);
                }
            }
        }
    }
}
