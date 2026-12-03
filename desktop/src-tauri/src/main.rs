//! The window and tray over `arbiter-shell-core`. All lifecycle decisions
//! (supervision, ports, quit/drain, single instance) live in the core and are
//! tested there; this file only maps them onto a window, a tray and a dialog.
//!
//! The window is one webview that is in one of two places:
//!
//!  * the bundled page (`ui/index.html`, origin `tauri://`), into which the
//!    shell writes `status_page::render(state)` for every non-running state
//!    (starting, restarting, boot failure with the release output). Only this
//!    origin has the Tauri IPC, which is what the page's "Try again" button
//!    (`invoke('retry')`) needs;
//!  * the dashboard on `http://127.0.0.1:<port>/`, while the release is running.
//!    The dashboard is a remote origin and deliberately gets no IPC.
//!
//! `sync_window` moves it to wherever the current supervisor state says. It
//! runs on every state change and after every page load, so a state that
//! changes while a navigation is in flight is never lost.

use arbiter_shell_core::credentials;
use arbiter_shell_core::login_item::LoginItem;
use arbiter_shell_core::quit::{self, LiveWork, QuitPrompt};
use arbiter_shell_core::shell::{CloseAction, ExitAction, QuitOutcome, Shell};
use arbiter_shell_core::single_instance::{self, Acquired};
use arbiter_shell_core::status_page;
use arbiter_shell_core::supervisor::{Config, CredentialCheck, ReleaseSpec, State};
use arbiter_shell_core::tray_icon;
use std::sync::{Arc, Mutex};
use tauri::image::Image;
use tauri::menu::{CheckMenuItem, Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::TrayIconBuilder;
use tauri::webview::PageLoadEvent;
use tauri::{AppHandle, Manager, RunEvent, Url, WindowEvent};
use tauri_plugin_dialog::{DialogExt, MessageDialogButtons};

/// Where the bundled status page lives; captured once the window exists.
struct Home(Mutex<Option<Url>>);

/// Called by the boot-failure page's "Try again" button.
#[tauri::command]
fn retry(shell: tauri::State<'_, Arc<Shell>>) {
    shell.supervisor().retry();
}

struct DialogPrompt(AppHandle);

impl QuitPrompt for DialogPrompt {
    fn confirm_quit(&self, live: &LiveWork) -> bool {
        let msg = match live {
            LiveWork::Busy(n) => format!(
                "{n} worker(s) are still running. Quitting stops them; they resume the next time Arbiter starts."
            ),
            LiveWork::Unknown(why) => {
                format!("Could not check for running workers ({why}). Quit anyway?")
            }
            LiveWork::Idle => return true,
        };
        // Unattended runs (the CI smoke test) answer without a click.
        if let Some(answer) =
            quit::scripted_answer(std::env::var("SHELL_QUIT_ANSWER").ok().as_deref())
        {
            return answer;
        }
        self.0
            .dialog()
            .message(msg)
            .buttons(MessageDialogButtons::OkCancelCustom(
                "Quit".into(),
                "Keep running".into(),
            ))
            .blocking_show()
    }
}

fn show_main(app: &AppHandle) {
    if let Some(w) = app.get_webview_window("main") {
        let _ = w.show();
        let _ = w.unminimize();
        let _ = w.set_focus();
    }
}

fn same_origin(a: &Url, b: &Url) -> bool {
    a.host_str() == b.host_str() && a.port_or_known_default() == b.port_or_known_default()
}

/// Put the window where the supervisor state says it should be.
fn sync_window(app: &AppHandle, shell: &Shell) {
    let Some(w) = app.get_webview_window("main") else {
        return;
    };
    let current = w.url().ok();
    match shell.supervisor().state() {
        State::Running { .. } => {
            let Some(dash) = shell.dashboard_url().and_then(|u| Url::parse(&u).ok()) else {
                return;
            };
            if !current.as_ref().is_some_and(|c| same_origin(c, &dash)) {
                let _ = w.navigate(dash);
            }
        }
        other => {
            let home = app.state::<Home>().0.lock().unwrap().clone();
            match (current, home) {
                // Not on the bundled page (the dashboard, after a crash): go
                // back to it. Its page-load event re-enters here and renders.
                (Some(c), Some(h)) if !same_origin(&c, &h) => {
                    let _ = w.navigate(h);
                }
                _ => {
                    let _ = w.eval(status_page::eval_script(&other));
                }
            }
        }
    }
}

/// Every way of quitting (tray "Quit", the single-instance `quit` command, an
/// OS-level exit request) ends up here, so none can skip the drain prompt.
/// The dialog blocks, so it runs off the event-loop thread; on confirmation the
/// release is already stopped and `app.exit` re-enters `RunEvent::ExitRequested`,
/// which `Shell::on_exit_requested` now lets through.
fn begin_quit(app: &AppHandle, shell: &Arc<Shell>) {
    let (app, shell) = (app.clone(), Arc::clone(shell));
    std::thread::spawn(move || {
        if let QuitOutcome::Quit(_) = shell.request_quit(&DialogPrompt(app.clone())) {
            app.exit(0);
        }
    });
}

/// `--quit`: ask the running instance to quit (its normal path, prompt and all)
/// instead of starting a second one. Used by the CI smoke test.
fn quit_requested_by_argv() -> bool {
    std::env::args().skip(1).any(|a| a == "--quit")
}

/// Where the bundled release lives: `ARBITER_RELEASE_DIR` (development and
/// the smoke test) or the app's `release/` resource directory.
fn release_dir(context: &tauri::Context) -> std::path::PathBuf {
    if let Some(dir) = std::env::var_os("ARBITER_RELEASE_DIR").filter(|v| !v.is_empty()) {
        return dir.into();
    }
    tauri::utils::platform::resource_dir(context.package_info(), &tauri::Env::default())
        .expect("app resource dir")
        .join("release")
}

/// The "Start at login" entry (macOS launchd plist or Linux XDG autostart).
fn login_item() -> Option<LoginItem> {
    let home = std::env::var_os("HOME").filter(|h| !h.is_empty())?;
    if cfg!(target_os = "macos") {
        let program = std::env::current_exe().ok()?;
        Some(LoginItem::new(
            LoginItem::agents_dir(std::path::Path::new(&home)),
            program,
        ))
    } else if cfg!(target_os = "linux") {
        let program = arbiter_shell_core::login_item::linux_program(
            std::env::var_os("APPIMAGE").as_deref(),
            std::env::current_exe().ok(),
        )?;
        let xdg = std::env::var_os("XDG_CONFIG_HOME").map(std::path::PathBuf::from);
        Some(LoginItem::xdg(
            LoginItem::autostart_dir(xdg.as_deref(), std::path::Path::new(&home)),
            program,
        ))
    } else {
        None
    }
}

fn main() {
    arbiter_shell_core::crash_reporting::install_panic_hook(
        arbiter_shell_core::release_lock::resolve_data_home(),
        None,
    );
    let socket = single_instance::default_socket_path();
    if quit_requested_by_argv() {
        match single_instance::request_quit(&socket) {
            Ok(()) => return,
            Err(e) => {
                eprintln!("no running instance to quit ({}): {e}", socket.display());
                std::process::exit(1);
            }
        }
    }
    let handle_slot: Arc<Mutex<Option<AppHandle>>> = Arc::default();
    let shell_slot: Arc<Mutex<Option<Arc<Shell>>>> = Arc::default();
    let (focus_slot, quit_slot, quit_shell_slot) = (
        Arc::clone(&handle_slot),
        Arc::clone(&handle_slot),
        Arc::clone(&shell_slot),
    );
    let _guard = match single_instance::acquire_with(
        &socket,
        move || {
            if let Some(app) = focus_slot.lock().unwrap().as_ref() {
                show_main(app);
            }
        },
        move || {
            let app = quit_slot.lock().unwrap().clone();
            let shell = quit_shell_slot.lock().unwrap().clone();
            if let (Some(app), Some(shell)) = (app, shell) {
                begin_quit(&app, &shell);
            }
        },
    ) {
        Ok(Acquired::Primary(g)) => g,
        Ok(Acquired::Secondary) => return, // the running instance was asked to focus
        Err(e) => panic!("single-instance: {e}"),
    };

    let context = tauri::generate_context!();
    let release_dir = release_dir(&context);
    // PKG 9: first run generates the Cloak key and SECRET_KEY_BASE into the OS
    // keychain; the release gets refs (`keychain:<service>#<account>`), never
    // values. An unreachable or locked keychain surfaces BootFailed immediately
    // instead of boot-looping, and "Try again" re-runs the check.
    let release = ReleaseSpec::for_release_dir(&release_dir);
    let mut config = Config::new(release);
    // Pin the port the shell tries first (the smoke test picks a free one).
    if let Some(port) = std::env::var("SHELL_PREFERRED_PORT")
        .ok()
        .and_then(|v| v.parse().ok())
    {
        config.preferred_port = port;
    }
    // Adopt-or-refuse an orphaned release instead of starting a second server
    // on the same database (docs/desktop-shell.md, "Orphaned release").
    config.data_home = arbiter_shell_core::release_lock::resolve_data_home();
    // The release that will actually run: an in-app update's `<data home>/current`
    // when it is at least as new as the bundle, else the bundle itself.
    let active_dir =
        arbiter_shell_core::active_release::pick(&release_dir, config.data_home.as_deref());
    config.expected_version = arbiter_shell_core::release_lock::bundled_version(&active_dir);
    // Tell the in-app updater how this app was installed (it only updates an
    // AppImage or macOS app in place; a .deb is apt's).
    if let Some(home) = config.data_home.as_deref() {
        let exe = std::env::current_exe().ok();
        let kind = arbiter_shell_core::install_kind::detect(
            cfg!(target_os = "macos"),
            std::env::var_os("APPIMAGE").as_deref(),
            exe.as_deref(),
        );
        if let Err(e) =
            arbiter_shell_core::install_kind::write(home, kind, exe.as_deref(), &release_dir)
        {
            eprintln!("arbiter-shell: could not record the install kind: {e}");
        }
    }
    let cred_data_dir = config
        .data_home
        .clone()
        .unwrap_or_else(credentials::default_data_dir);
    config.prepare_credentials = Some(CredentialCheck(Arc::new(move || {
        credentials::prepare_checked(
            &credentials::OsStore::new(),
            &cred_data_dir,
            &credentials::os_random,
        )
        .map_err(|e| {
            eprintln!("arbiter-shell: {e}");
            e.to_string()
        })
    })));
    let shell = Arc::new(Shell::start(config, None));
    *shell_slot.lock().unwrap() = Some(Arc::clone(&shell));

    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .manage(Arc::clone(&shell))
        .manage(Home(Mutex::new(None)))
        .invoke_handler(tauri::generate_handler![retry])
        .on_page_load({
            let shell = Arc::clone(&shell);
            move |webview, payload| {
                if payload.event() == PageLoadEvent::Finished {
                    // A stable, greppable line: the CI smoke test waits for the
                    // dashboard URL here to know the webview really loaded it.
                    eprintln!("arbiter-desktop: page loaded {}", payload.url());
                    sync_window(webview.app_handle(), &shell);
                }
            }
        })
        .setup({
            let shell = Arc::clone(&shell);
            move |app| {
                *handle_slot.lock().unwrap() = Some(app.handle().clone());
                if let Some(w) = app.get_webview_window("main") {
                    *app.state::<Home>().0.lock().unwrap() = w.url().ok();
                }

                let open = MenuItem::with_id(app, "open", "Open dashboard", true, None::<&str>)?;
                let quit = MenuItem::with_id(app, "quit", "Quit Arbiter", true, None::<&str>)?;
                let sep = PredefinedMenuItem::separator(app)?;

                // Login-item toggle (macOS launchd / Linux XDG autostart). A moved
                // or updated app/AppImage repoints the entry on every launch
                // while the toggle is on.
                let login = login_item();
                let login_check = match &login {
                    Some(item) => {
                        if let Err(e) = item.refresh() {
                            eprintln!("arbiter-desktop: login item refresh failed: {e}");
                        }
                        Some(CheckMenuItem::with_id(
                            app,
                            "login",
                            "Start at login",
                            true,
                            item.is_enabled(),
                            None::<&str>,
                        )?)
                    }
                    None => None,
                };

                let mut items = vec![&open as &dyn tauri::menu::IsMenuItem<tauri::Wry>];
                if let Some(check) = &login_check {
                    items.push(check);
                }
                items.push(&sep);
                items.push(&quit);
                let menu = Menu::with_items(app, &items)?;

                let tray_shell = Arc::clone(&shell);
                let mut tray = TrayIconBuilder::new().menu(&menu);
                if cfg!(target_os = "macos") {
                    // A template image: macOS tints it for light/dark mode.
                    tray = tray
                        .icon(Image::new_owned(
                            tray_icon::template_rgba(tray_icon::SIZE),
                            tray_icon::SIZE,
                            tray_icon::SIZE,
                        ))
                        .icon_as_template(true);
                } else if let Some(icon) = app.default_window_icon() {
                    tray = tray.icon(icon.clone());
                }
                tray.on_menu_event(move |app, ev| match ev.id().as_ref() {
                    "open" => show_main(app),
                    "quit" => begin_quit(app, &tray_shell),
                    "login" => {
                        if let (Some(item), Some(check)) = (&login, &login_check) {
                            let result = if item.is_enabled() {
                                item.disable()
                            } else {
                                item.enable()
                            };
                            if let Err(e) = result {
                                eprintln!("arbiter-desktop: login item toggle failed: {e}");
                            }
                            // Show what is on disk, whatever the click did.
                            let _ = check.set_checked(item.is_enabled());
                        }
                    }
                    _ => {}
                })
                .build(app)?;

                // Follow the supervisor: status page until the release is ready,
                // then the dashboard on the port it was given.
                let events = shell.supervisor().subscribe();
                let handle = app.handle().clone();
                let state_shell = Arc::clone(&shell);
                std::thread::spawn(move || {
                    for _state in events {
                        sync_window(&handle, &state_shell);
                    }
                });
                Ok(())
            }
        })
        .on_window_event({
            let shell = Arc::clone(&shell);
            move |window, event| {
                if let WindowEvent::CloseRequested { api, .. } = event {
                    let CloseAction::HideToTray = shell.window_closed();
                    api.prevent_close();
                    let _ = window.hide();
                }
            }
        })
        .build(context)
        .expect("error while building the Arbiter desktop shell")
        .run({
            let shell = Arc::clone(&shell);
            move |app, event| {
                // OS-level quit (Cmd+Q, the dock menu, logout, last window
                // closed): never let the event loop tear down on its own, that
                // would skip the drain prompt and leave the release running
                // detached. Route it through `request_quit` instead.
                if let RunEvent::ExitRequested { api, .. } = event {
                    if let ExitAction::PreventAndRequestQuit = shell.on_exit_requested() {
                        api.prevent_exit();
                        begin_quit(app, &shell);
                    }
                }
            }
        });
}
