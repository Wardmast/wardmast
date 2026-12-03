//! Lifecycle core of the Arbiter desktop shell prototype (bd-aisgkf, PKG 8).
//!
//! See `docs/desktop-shell.md` for the decisions this encodes.

pub mod active_release;
pub mod backoff;
pub mod crash_reporting;
pub mod credentials;
pub mod data_home;
pub mod http;
pub mod install_kind;
pub mod login_item;
pub mod port;
pub mod quit;
pub mod release_lock;
pub mod shell;
pub mod single_instance;
pub mod status_page;
pub mod supervisor;
pub mod systemd;
pub mod tray_icon;
pub mod update_hold;
