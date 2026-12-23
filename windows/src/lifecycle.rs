//! Real controller, local page and widget. Run alone on a Windows desktop;
//! no account, HTTP server or simulated WebView is involved.
use super::*;
use std::time::{Duration, Instant};
use webview2_com::{ExecuteScriptCompletedHandler, Microsoft::Web::WebView2::Win32::ICoreWebView2};
use windows::Win32::{
    Foundation::CloseHandle,
    System::Threading::{OpenProcess, PROCESS_SYNCHRONIZE},
    UI::Controls::{WM_MOUSEHOVER, WM_MOUSELEAVE},
};
use windows::core::HSTRING;

fn pump_until(mut ready: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(15);
    unsafe {
        let mut msg = MSG::default();
        while !ready() {
            assert!(
                Instant::now() < deadline,
                "no expected WebView2 or widget event within 15 seconds"
            );
            if PeekMessageW(&mut msg, None, 0, 0, PM_REMOVE).as_bool() {
                assert_ne!(
                    msg.message, WM_QUIT,
                    "closing the client quit the widget loop"
                );
                let _ = TranslateMessage(&msg);
                DispatchMessageW(&msg);
            } else {
                MsgWaitForMultipleObjectsEx(None, 50, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
            }
        }
    }
}

fn deliver_until(
    events: &Receiver<Event>,
    desktop: &mut desktop::Desktop,
    match_event: impl Fn(&Event) -> bool,
) {
    pump_until(|| {
        events.try_iter().any(|event| {
            let found = match_event(&event);
            assert!(
                !matches!(event, Event::ClientError),
                "WebView2 initialization or navigation failed"
            );
            assert!(
                !matches!(event, Event::WorkerFailed),
                "network worker failed"
            );
            assert!(
                !matches!(event, Event::WidgetFailed),
                "widget and tray failed"
            );
            assert!(desktop.handle(event));
            found
        })
    });
}

fn web_event(event: &Event, id: u64, op: ipc::Op) -> bool {
    matches!(event, Event::Web(window, raw) if *window == id
        && ipc::Request::parse(*window, raw).is_some_and(|r| r.op == op))
}

// Query the actual embedded document, not a second copy of the page or a test bridge.
fn evaluate(view: &ICoreWebView2, script: &str) -> serde_json::Value {
    let (tx, rx) = mpsc::channel();
    let callback = ExecuteScriptCompletedHandler::create(Box::new(move |status, text| {
        let _ = tx.send(status.map(|()| text));
        Ok(())
    }));
    unsafe {
        view.ExecuteScript(&HSTRING::from(script), &callback)
            .unwrap();
    }
    let mut result = None;
    pump_until(|| {
        result = rx.try_recv().ok();
        result.is_some()
    });
    serde_json::from_str(&result.unwrap().unwrap()).unwrap()
}

fn check_language(
    view: &ICoreWebView2,
    events: &Receiver<Event>,
    desktop: &mut desktop::Desktop,
    id: u64,
) {
    // Use the real selector and let its IPC write finish before changing it again.
    let mut titles = std::collections::HashSet::new();
    for language in ["ru", "en", "zh-CN"] {
        let title = evaluate(
            view,
            &format!(
                r#"(() => {{
            const select = document.querySelector('#settings select[data-setting=lang]');
            select.value = '{language}';
            select.dispatchEvent(new Event('change'));
            if (document.documentElement.lang !== '{language}') return null;
            return document.querySelector('#settings h1').innerText;
        }})()"#
            ),
        );
        assert!(
            title
                .as_str()
                .is_some_and(|s| !s.is_empty() && titles.insert(s.to_owned()))
        );
        deliver_until(events, desktop, |e| web_event(e, id, ipc::Op::Settings));
        assert_eq!(settings::Settings::load().lang, language);
        pump_until(|| {
            evaluate(view, "document.querySelector('#saving').textContent === ''") == true
        });
    }
}

fn check_themes(
    view: &ICoreWebView2,
    events: &Receiver<Event>,
    desktop: &mut desktop::Desktop,
    id: u64,
) {
    for (theme, scheme) in [("light", "light"), ("gray", "dark"), ("dark", "dark")] {
        let actual = evaluate(
            view,
            &format!(
                r#"(() => {{
                document.querySelector('input[name=theme][value={theme}]').click();
                return getComputedStyle(document.documentElement).colorScheme;
            }})()"#
            ),
        );
        assert_eq!(actual, scheme);
        deliver_until(events, desktop, |e| web_event(e, id, ipc::Op::Settings));
        assert_eq!(settings::Settings::load().theme, theme);
        pump_until(|| {
            evaluate(view, "document.querySelector('#saving').textContent === ''") == true
        });
    }
}

fn exercise_settings(view: &ICoreWebView2, first: bool) {
    // PostWebMessageAsJson schedules a separate task in the document.
    let deadline = Instant::now() + Duration::from_secs(5);
    while evaluate(
        view,
        "document.querySelector('#auth').getClientRects().length > 0",
    ) != true
    {
        assert!(
            Instant::now() < deadline,
            "the sign-in screen never became interactive"
        );
    }
    assert_eq!(
        evaluate(
            view,
            r#"(() => {
        document.querySelector('#guestTools [data-page=settings]').click();
        const page = document.querySelector('#settings');
        if (!page.getClientRects().length || !page.querySelector('h1').innerText) return null;
        return Number(page.querySelector('[name=scale]:checked').value);
    })()"#
        ),
        if first { 100 } else { 125 }
    );
    if first {
        assert_eq!(
            evaluate(
                view,
                r#"(() => {
            // Both changes must reach the host without waiting for a round trip.
            document.querySelector('input[name=scale][value="125"]').click();
            document.querySelector('input[name=theme][value=gray]').click();
            return document.querySelector('input[name=scale]:checked').value;
        })()"#
            ),
            "125"
        );
    }
}

#[test]
#[ignore = "needs an interactive Windows desktop with WebView2 Runtime"]
fn widget_survives_client_close() {
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok().unwrap();
        let events = queue();
        widget::create().unwrap();
        let widget = widget::hwnd();
        let mut desktop = desktop::Desktop::new();
        assert!(IsWindowVisible(widget).as_bool());
        assert!(client::current().is_none());
        deliver_until(
            &events,
            &mut desktop,
            |e| matches!(e,Event::Display(view) if view.status==display::Status::SignedOut),
        );
        // Closing before async environment completion must not resurrect the HWND.
        assert!(desktop.handle(Event::Open));
        let mut last = client::current().unwrap();
        client::close();
        assert!(client::current().is_none());
        for turn in 0..2 {
            let center = LPARAM((12 << 16) | 12);
            let target = if turn == 0 {
                widget
            } else {
                // Move across the inter-window gap and open from the owned popup.
                SendMessageW(widget, WM_MOUSEMOVE, None, Some(center));
                SendMessageW(widget, WM_MOUSEHOVER, None, Some(center));
                let details = GetWindow(widget, GW_ENABLEDPOPUP).unwrap();
                assert_ne!(details, widget);
                assert!(IsWindowVisible(details).as_bool());
                SendMessageW(widget, WM_MOUSELEAVE, None, None);
                SendMessageW(details, WM_MOUSEMOVE, None, Some(center));
                details
            };
            SendMessageW(target, WM_LBUTTONDOWN, Some(WPARAM(1)), Some(center));
            SendMessageW(target, WM_LBUTTONUP, Some(WPARAM(0)), Some(center));
            if target != widget {
                assert!(!IsWindowVisible(target).as_bool());
            }
            deliver_until(&events, &mut desktop, |e| matches!(e, Event::Open));
            let id = client::current().unwrap();
            assert_ne!(id, last);
            last = id;
            widget::open_existing().unwrap();
            deliver_until(&events, &mut desktop, |e| matches!(e, Event::Open));
            assert_eq!(client::current(), Some(id));
            deliver_until(&events, &mut desktop, |e| web_event(e, id, ipc::Op::Ready));
            let hwnd = client::hwnd().unwrap();
            assert!(IsWindowVisible(hwnd).as_bool());
            let view = client::webview().unwrap();
            let mut pid = 0;
            view.BrowserProcessId(&mut pid).unwrap();
            let browser = OpenProcess(PROCESS_SYNCHRONIZE, false, pid).unwrap();
            exercise_settings(&view, turn == 0);
            if turn == 0 {
                deliver_until(&events, &mut desktop, |e| {
                    web_event(e, id, ipc::Op::Settings)
                });
                assert_eq!(settings::Settings::load().scale, 125);
                deliver_until(&events, &mut desktop, |e| {
                    web_event(e, id, ipc::Op::Settings)
                });
                let saved = settings::Settings::load();
                assert_eq!(saved.scale, 125);
                assert_eq!(saved.theme, "gray");
                pump_until(|| {
                    evaluate(
                        &view,
                        "document.querySelector('#saving').textContent === ''",
                    ) == true
                });
                check_language(&view, &events, &mut desktop, id);
                check_themes(&view, &events, &mut desktop, id);
            } else {
                assert_eq!(evaluate(&view, "document.documentElement.lang"), "zh-CN");
                assert_eq!(
                    evaluate(&view, "document.documentElement.dataset.theme"),
                    "dark"
                );
            }
            drop(view);
            SendMessageW(hwnd, WM_CLOSE, None, None);
            deliver_until(
                &events,
                &mut desktop,
                |e| matches!(e,Event::Closed(window) if *window==id),
            );
            assert!(client::current().is_none() && !IsWindow(Some(hwnd)).as_bool());
            pump_until(|| WaitForSingleObject(browser, 0) == WAIT_OBJECT_0);
            CloseHandle(browser).unwrap();
            assert!(IsWindowVisible(widget).as_bool());
        }
        drop(desktop);
        widget::destroy();
        let _ = DestroyIcon(app_icon());
        CoUninitialize();
    }
    // Test profile path is per-process, never the active user's WebView2 profile.
    std::fs::remove_dir_all(settings::data_dir()).unwrap();
}
