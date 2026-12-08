pub mod signal;

pub use signal::{
    install_signal_handlers, wait_for_termination, wake_blocked_threads, wake_read_fd,
};
