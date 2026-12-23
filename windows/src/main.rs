#![windows_subsystem = "windows"]

mod account;
mod agents;
mod api;
mod client;
mod data;
mod desktop;
mod display;
mod ipc;
mod market;
mod resources;
mod settings;
mod widget;
mod worker;

#[cfg(test)]
mod lifecycle;

use resources::{ICON_PNG, client_html};
use sha2::{Digest, Sha256};
use std::sync::{
    LazyLock, OnceLock,
    mpsc::{self, Receiver, Sender},
};
use windows::{
    Win32::{
        Foundation::{E_FAIL, ERROR_ALREADY_EXISTS, GetLastError, LPARAM, WAIT_OBJECT_0, WPARAM},
        System::{
            Com::{COINIT_APARTMENTTHREADED, CoInitializeEx, CoUninitialize},
            Threading::{CreateEventW, GetCurrentThreadId, SetEvent, WaitForSingleObject},
        },
        UI::{
            HiDpi::{DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext},
            WindowsAndMessaging::*,
        },
    },
    core::{HSTRING, Owned, Result, w},
};

// The queue owns every message. No raw Rust pointers travel in WPARAM/LPARAM.
enum Event {
    Open,
    Quit,
    ToggleVisible,
    ToggleTopmost,
    Moved([i32; 2]),
    Web(u64, String),
    Closed(u64),
    ClientError,
    Display(display::Display),
    ExpireSpeeds,
    Reply(ipc::Reply),
    WorkerFailed,
    WidgetFailed,
}

const WAKE: u32 = WM_APP + 17;
static QUEUE: OnceLock<(u32, Sender<Event>)> = OnceLock::new();

fn emit(event: Event) {
    if let Some((id, tx)) = QUEUE.get() {
        if tx.send(event).is_ok() {
            unsafe {
                let _ = PostThreadMessageW(*id, WAKE, WPARAM(0), LPARAM(0));
            }
        }
    }
}

fn queue() -> Receiver<Event> {
    let (tx, rx) = mpsc::channel();
    unsafe {
        let _ = PeekMessageW(&mut MSG::default(), None, 0, 0, PM_NOREMOVE);
        assert!(QUEUE.set((GetCurrentThreadId(), tx)).is_ok());
    }
    rx
}

fn app_icon() -> HICON {
    thread_local! {
        static ICON:HICON = unsafe {
            CreateIconFromResourceEx(ICON_PNG,true,0x00030000,32,32,LR_DEFAULTCOLOR).unwrap_or_default()
        };
    }
    ICON.with(|icon| *icon)
}

fn message_loop(rx: Receiver<Event>, desktop: &mut desktop::Desktop) -> Result<()> {
    let mut msg = MSG::default();
    loop {
        let status = unsafe { GetMessageW(&mut msg, None, 0, 0) }.0;
        if status < 0 {
            return Err(windows::core::Error::from_thread());
        }
        if status == 0 {
            break;
        }
        if msg.message != WAKE || !msg.hwnd.0.is_null() {
            unsafe {
                let _ = TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        }
        // A modal Win32 loop may consume a wake-up while dispatching a menu.
        for event in rx.try_iter() {
            if !desktop.handle(event) {
                return Ok(());
            }
        }
    }
    Ok(())
}

// A review build running with a temporary LOCALAPPDATA must never activate the
// user's signed-in window. Name the event and the window class by profile, not PID.
static INSTANCE: LazyLock<HSTRING> = LazyLock::new(|| {
    let profile = settings::data_dir();
    let digest = Sha256::digest(profile.as_os_str().as_encoded_bytes());
    HSTRING::from(format!("WikiVibe.Edge.{digest:x}"))
});

fn run() -> Result<()> {
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        // The first process owns initialization. Concurrent launches cannot post
        // Open until the window class has been registered and the edge exists.
        let ready = Owned::new(CreateEventW(None, true, false, &*INSTANCE)?);
        if GetLastError() == ERROR_ALREADY_EXISTS {
            if WaitForSingleObject(*ready, 5000) != WAIT_OBJECT_0 {
                return Err(E_FAIL.into());
            }
            return widget::open_existing();
        }
        CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok()?;
        let rx = queue();
        let result = widget::create().and_then(|_| {
            let mut desktop = desktop::Desktop::new();
            let result = SetEvent(*ready).and_then(|_| message_loop(rx, &mut desktop));
            client::close();
            widget::destroy();
            result
        });
        let _ = DestroyIcon(app_icon());
        CoUninitialize();
        result
    }
}

fn main() {
    if run().is_err() {
        unsafe {
            MessageBoxW(
                None,
                w!("WikiVibe Desktop could not start."),
                w!("WikiVibe"),
                MB_ICONERROR | MB_OK,
            );
        }
    }
}
