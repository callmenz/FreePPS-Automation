#[cfg(unix)]
use crate::common::FreePPSError;
#[cfg(unix)]
use crate::common::constants::BATTERY_STATUS_PATH;
#[cfg(unix)]
use crate::common::constants::MODULE_PROP;
#[cfg(unix)]
use crate::common::constants::PD_ADAPTER_VERIFIED_PATH;
use crate::common::constants::{FREE_FILE, PD_VERIFIED_PATH};
use crate::monitoring::FileMonitor;
#[cfg(unix)]
use crate::pd::PdAdapterVerifier;
use crate::pd::PdVerifier;
use anyhow::Result;
use log::{info, warn};
#[cfg(unix)]
use std::fs;
use std::path::Path;
use std::sync::Mutex;
#[cfg(unix)]
use std::sync::atomic::AtomicU64;
use std::sync::atomic::{AtomicBool, Ordering};

/// module.prop 临时文件序号：并发写时使用不同临时文件，避免互相截断
#[cfg(unix)]
static PROP_TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// 模块状态管理器
pub struct ModuleManager {
    // 缓存最后一次成功处理的状态
    last_state: Mutex<String>,
}

impl ModuleManager {
    pub fn new() -> Result<Self> {
        Ok(Self {
            last_state: Mutex::new(String::new()),
        })
    }

    /// 初始化模块状态
    pub fn initialize_module(&self) -> Result<()> {
        info!("开始模块初始化...");

        // free 文件由模块脚本（store/control）统一初始化；native 不在缺失时创建，
        // 缺失/读取失败一律按暂停处理，等待脚本创建后由 inotify 唤醒。
        let free_content = match FileMonitor::read_file_content(FREE_FILE) {
            Ok(content) => content,
            Err(e) => {
                warn!("读取free文件失败({})，按暂停处理", e);
                "0".to_string()
            }
        };

        // 管理器禁用状态由用户/管理器维护，进程不删除 disable/remove，也不改写 free。
        // 若用户选择暂停（free=0），仍做一次只读安全恢复，避免遗留节点=1。
        if crate::common::utils::module_disabled() {
            info!("检测到disable/remove标记，模块处于禁用状态，跳过PD初始化");
            #[cfg(unix)]
            if free_content == "0" {
                self.restore_pd_when_idle();
            }
            return Ok(());
        }

        // 读取当前free文件状态并主动更新描述
        info!("当前free文件内容: {}", free_content);

        if free_content == "1" {
            info!("模块启用 - 锁定PPS支持模式");
            // 节点写优先；module.prop 描述更新失败不阻断初始化
            if Path::new(PD_VERIFIED_PATH).exists() {
                info!("初始化：设置qcom节点为1");
                match PdVerifier::new() {
                    Ok(pd_verifier) => match pd_verifier.set_pd_verified(true) {
                        Ok(_) => info!("qcom节点初始化成功"),
                        Err(e) => warn!("设置qcom节点失败: {}", e),
                    },
                    Err(e) => warn!("创建PD验证器失败: {}", e),
                }
            }

            #[cfg(unix)]
            {
                if Path::new(PD_ADAPTER_VERIFIED_PATH).exists() {
                    info!("初始化：设置mtk节点为1");
                    match PdAdapterVerifier::new() {
                        Ok(pd_adapter_verifier) => {
                            match pd_adapter_verifier.set_pd_adapter_verified(true) {
                                Ok(_) => info!("mtk节点初始化成功"),
                                Err(e) => warn!("设置mtk节点失败: {}", e),
                            }
                        }
                        Err(e) => warn!("创建PD适配器验证器失败: {}", e),
                    }
                }
            }

            #[cfg(unix)]
            if let Err(e) = self.update_module_description(true) {
                warn!("更新module.prop描述失败（继续初始化）: {}", e);
            }
        } else {
            info!("模块已暂停（free=0）");
            #[cfg(unix)]
            self.restore_pd_when_idle();
            #[cfg(unix)]
            if let Err(e) = self.update_module_description(false) {
                warn!("更新module.prop描述失败（继续初始化）: {}", e);
            }
        }

        info!("模块初始化完成");
        Ok(())
    }

    /// 更新module.prop描述（best-effort：失败只返回错误，由调用方记录并继续）
    #[cfg(unix)]
    pub fn update_module_description(&self, enabled: bool) -> Result<()> {
        // module.prop 缺失时不要读成空内容再写回空文件
        if !Path::new(MODULE_PROP).exists() {
            warn!("module.prop不存在，跳过描述更新: {}", MODULE_PROP);
            return Ok(());
        }

        let prop_content = FileMonitor::read_file_content(MODULE_PROP)?;
        // 空内容/读取到空文件时不要写回空 module.prop（避免把模块信息清空）
        if prop_content.is_empty() {
            warn!("module.prop内容为空，跳过描述更新: {}", MODULE_PROP);
            return Ok(());
        }

        let status_prefix = if !enabled {
            "[⏸️PPS已暂停💤] "
        } else {
            "[✅锁定PPS支持⚡] "
        };

        let updated_content = prop_content
            .lines()
            .map(|line| {
                if line.starts_with("description=") {
                    let original_description = line.strip_prefix("description=").unwrap_or("");
                    let clean_description =
                        if original_description.starts_with("[✅锁定PPS支持⚡] ") {
                            original_description
                                .strip_prefix("[✅锁定PPS支持⚡] ")
                                .unwrap_or(original_description)
                        } else if original_description.starts_with("[⏸️PPS已暂停💤] ") {
                            original_description
                                .strip_prefix("[⏸️PPS已暂停💤] ")
                                .unwrap_or(original_description)
                        } else {
                            original_description
                        };
                    format!("description={}{}", status_prefix, clean_description)
                } else {
                    line.to_string()
                }
            })
            .collect::<Vec<_>>()
            .join("\n");

        // 原子写入：临时文件名带 pid+序号，free/disable 线程并发写时互不覆盖
        let seq = PROP_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let temp_path = format!("{}.tmp.{}.{}", MODULE_PROP, std::process::id(), seq);
        FileMonitor::write_file_content(&temp_path, &updated_content)?;
        if let Err(e) = fs::rename(&temp_path, MODULE_PROP) {
            let _ = fs::remove_file(&temp_path);
            return Err(FreePPSError::FileOperation(e).into());
        }
        info!(
            "更新module.prop描述，添加状态前缀: {}",
            status_prefix.trim()
        );
        Ok(())
    }

    /// free=0 且未插电时，将pd节点还原为0，确保下次插电前为0、不误解锁高功率PPS；
    /// 已插电(充电中)则不动pd，让内核/MIPPS自然握手，避免写入0干扰协议协商
    #[cfg(unix)]
    fn restore_pd_when_idle(&self) {
        let battery_status =
            FileMonitor::read_file_content(BATTERY_STATUS_PATH).unwrap_or_default();
        if battery_status != "Discharging" {
            info!(
                "当前电池状态={}，free=0不动pd，交由内核/MIPPS自然握手",
                battery_status
            );
            return;
        }

        if Path::new(PD_VERIFIED_PATH).exists() {
            match PdVerifier::new() {
                Ok(pd_verifier) => match pd_verifier.set_pd_verified(false) {
                    Ok(_) => {}
                    Err(e) => warn!("设置PD验证状态失败: {}，跳过此步骤", e),
                },
                Err(e) => warn!("创建PD验证器失败: {}，跳过此步骤", e),
            }
        } else {
            warn!("PD验证文件不存在，跳过恢复");
        }

        if Path::new(PD_ADAPTER_VERIFIED_PATH).exists() {
            match PdAdapterVerifier::new() {
                Ok(pd_adapter_verifier) => {
                    match pd_adapter_verifier.set_pd_adapter_verified(false) {
                        Ok(_) => {}
                        Err(e) => warn!("设置PD适配器验证状态失败: {}，跳过此步骤", e),
                    }
                }
                Err(e) => warn!("创建PD适配器验证器失败: {}，跳过此步骤", e),
            }
        } else {
            warn!("PD适配器验证文件不存在，跳过恢复");
        }
    }

    /// 处理free文件变化
    #[cfg(unix)]
    pub fn handle_free_file_change(&self, content: &str) -> Result<()> {
        // 禁用/移除期间不响应 free 变化；重新启用时按 free 的当前值恢复
        if crate::common::utils::module_disabled() {
            info!("模块已禁用或标记移除，忽略free文件变化");
            return Ok(());
        }
        if content != "0" && content != "1" {
            warn!("free文件内容非法({:?})，忽略本次变化", content);
            return Ok(());
        }

        let current_state = content.to_string();

        // 获取上次状态并检查是否相同
        {
            let last_state = self.last_state.lock().unwrap_or_else(|e| e.into_inner());
            if *last_state == current_state {
                // 状态未变化，跳过处理
                return Ok(());
            }
        }
        // 注意：这里不提前写入 last_state。只有本次处理成功后才更新，
        // 避免 module.prop 写失败后，后续相同内容的事件被“状态未变化”跳过。

        info!("free文件内容: {}", content);

        if content == "1" {
            info!("free文件为1，启用锁定PPS支持模式");

            // free=1 时设置pd_verifed=1（与initialize_module一致），解锁高功率PPS；
            // 否则free置1后pd保持旧值，下次插电可能无法解锁
            if Path::new(PD_VERIFIED_PATH).exists() {
                match PdVerifier::new() {
                    Ok(pd_verifier) => match pd_verifier.set_pd_verified(true) {
                        Ok(_) => {}
                        Err(e) => warn!("设置PD验证状态失败: {}，跳过此步骤", e),
                    },
                    Err(e) => warn!("创建PD验证器失败: {}，跳过此步骤", e),
                }
            }
            #[cfg(unix)]
            {
                if Path::new(PD_ADAPTER_VERIFIED_PATH).exists() {
                    match PdAdapterVerifier::new() {
                        Ok(pd_adapter_verifier) => {
                            match pd_adapter_verifier.set_pd_adapter_verified(true) {
                                Ok(_) => {}
                                Err(e) => warn!("设置PD适配器验证状态失败: {}，跳过此步骤", e),
                            }
                        }
                        Err(e) => warn!("创建PD适配器验证器失败: {}，跳过此步骤", e),
                    }
                }
            }

            // 节点写优先；描述更新失败不阻断 PD 恢复
            let desc_ok = match self.update_module_description(true) {
                Ok(()) => true,
                Err(e) => {
                    warn!("更新module.prop描述失败（不阻断节点写入）: {}", e);
                    false
                }
            };
            self.finish_state_update(&current_state, desc_ok);
        } else {
            info!("free文件为0，暂停模块");
            // free=0 时：未插电还原pd为0，已插电不动pd（交由内核/MIPPS自然握手）
            self.restore_pd_when_idle();

            let desc_ok = match self.update_module_description(false) {
                Ok(()) => true,
                Err(e) => {
                    warn!("更新module.prop描述失败（不阻断暂停恢复）: {}", e);
                    false
                }
            };
            self.finish_state_update(&current_state, desc_ok);
        }
        Ok(())
    }

    /// 记录最后一次成功处理的状态。
    ///
    /// - 描述更新失败或处理期间 free 又发生变化时清空缓存，便于下次事件重试；
    /// - 不在持锁期间做 IO。
    #[cfg(unix)]
    fn finish_state_update(&self, current_state: &str, desc_ok: bool) {
        let still_current = FileMonitor::read_file_content(FREE_FILE)
            .map(|content| content == current_state)
            .unwrap_or(false);

        let mut last_state = self.last_state.lock().unwrap_or_else(|e| e.into_inner());
        if desc_ok && still_current {
            *last_state = current_state.to_string();
        } else {
            last_state.clear();
        }
    }

    /// 处理disable文件变化：只切换运行开关，不改写 free（保留用户选择）
    #[cfg(unix)]
    pub fn handle_disable_file_change(
        &self,
        exists: bool,
        free_enabled: &AtomicBool,
    ) -> Result<()> {
        if exists {
            info!("检测到disable/remove标记，暂停PPS写入");
            free_enabled.store(false, Ordering::SeqCst);
            return Ok(());
        }

        let content = match FileMonitor::read_file_content(FREE_FILE) {
            Ok(content) => content,
            Err(e) => {
                warn!("重新启用时读取free文件失败({})，按暂停处理", e);
                "0".to_string()
            }
        };
        if content != "0" && content != "1" {
            warn!("重新启用时free内容非法({:?})，按暂停处理", content);
        }
        let effective = if content == "1" { "1" } else { "0" };
        let enabled = effective == "1" && !crate::common::utils::module_disabled();
        free_enabled.store(enabled, Ordering::SeqCst);
        info!("模块重新启用，按free={}恢复运行状态", effective);

        // 禁用期间可能被外部重置过节点；强制按 free 当前值重新应用一次。
        self.last_state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
        if let Err(e) = self.handle_free_file_change(effective) {
            warn!("重新启用后恢复状态失败: {}", e);
        }
        Ok(())
    }
}
