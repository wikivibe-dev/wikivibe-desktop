use webview2_com::Microsoft::Web::WebView2::Win32::{
    COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC, ICoreWebView2Controller,
};
use windows::Win32::Foundation::{HINSTANCE, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Dwm::{DWMWA_USE_IMMERSIVE_DARK_MODE, DwmSetWindowAttribute};
use windows::Win32::Graphics::Gdi::{
    COLOR_WINDOW, GetMonitorInfoW, GetSysColorBrush, HMONITOR, MONITOR_DEFAULTTONEAREST,
    MONITORINFO, MonitorFromPoint, MonitorFromWindow,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::HiDpi::{AdjustWindowRectExForDpi, GetDpiForWindow};
use windows::Win32::UI::Input::KeyboardAndMouse::GetActiveWindow;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{Error, PCWSTR, Result, w};

use super::{Client, active, destroyed, fail};

const CLASS: PCWSTR = w!("WikiVibeDesktopClient");
const WM_CLIENT_FAILED: u32 = WM_APP + 1;
const INITIAL: (i32, i32) = (1000, 720);
const MINIMUM: (i32, i32) = (700, 500);

fn style() -> WINDOW_STYLE {
    WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN
}

fn register() -> Result<HINSTANCE> {
    unsafe {
        let instance = GetModuleHandleW(None)?.into();
        let mut class = WNDCLASSEXW {
            cbSize: size_of::<WNDCLASSEXW>() as u32,
            ..Default::default()
        };
        if GetClassInfoExW(Some(instance), CLASS, &mut class).is_err() {
            let icon = crate::app_icon();
            class = WNDCLASSEXW {
                cbSize: size_of::<WNDCLASSEXW>() as u32,
                hInstance: instance,
                lpszClassName: CLASS,
                lpfnWndProc: Some(wndproc),
                hCursor: LoadCursorW(None, IDC_ARROW)?,
                hbrBackground: GetSysColorBrush(COLOR_WINDOW),
                hIcon: icon,
                hIconSm: icon,
                ..Default::default()
            };
            if RegisterClassExW(&class) == 0 {
                return Err(Error::from_thread());
            }
        }
        Ok(instance)
    }
}

fn work_area(monitor: HMONITOR) -> Result<RECT> {
    let mut info = MONITORINFO {
        cbSize: size_of::<MONITORINFO>() as u32,
        ..Default::default()
    };
    unsafe {
        GetMonitorInfoW(monitor, &mut info).ok()?;
    }
    Ok(info.rcWork)
}

pub(super) fn create() -> Result<(HWND, RECT)> {
    let instance = register()?;
    unsafe {
        let mut cursor = POINT::default();
        GetCursorPos(&mut cursor)?;
        let monitor = MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST);
        let work = work_area(monitor)?;
        // Create hidden on the target monitor so GetDpiForWindow sees its DPI.
        let hwnd = CreateWindowExW(
            WINDOW_EX_STYLE::default(),
            CLASS,
            w!("WikiVibe Desktop"),
            style(),
            work.left,
            work.top,
            work.right - work.left,
            work.bottom - work.top,
            None,
            None,
            Some(instance),
            None,
        )?;
        Ok((hwnd, work))
    }
}

fn outer_size(hwnd: HWND, (width, height): (i32, i32)) -> Result<POINT> {
    unsafe {
        let dpi = GetDpiForWindow(hwnd);
        let base = USER_DEFAULT_SCREEN_DPI as i32;
        let pixels = |dip: i32| (dip * dpi as i32 + base / 2) / base;
        let mut rect = RECT {
            right: pixels(width),
            bottom: pixels(height),
            ..Default::default()
        };
        AdjustWindowRectExForDpi(&mut rect, style(), false, WINDOW_EX_STYLE::default(), dpi)?;
        Ok(POINT {
            x: rect.right - rect.left,
            y: rect.bottom - rect.top,
        })
    }
}

fn fit(work: RECT, size: POINT) -> POINT {
    POINT {
        x: size.x.min(work.right - work.left),
        y: size.y.min(work.bottom - work.top),
    }
}

fn centered(work: RECT, size: POINT) -> RECT {
    let width = work.right - work.left;
    let height = work.bottom - work.top;
    let POINT { x, y } = fit(work, size);
    let left = work.left + (width - x) / 2;
    let top = work.top + (height - y) / 2;
    RECT {
        left,
        top,
        right: left + x,
        bottom: top + y,
    }
}

fn set_rect(hwnd: HWND, rect: RECT) -> Result<()> {
    unsafe {
        SetWindowPos(
            hwnd,
            None,
            rect.left,
            rect.top,
            rect.right - rect.left,
            rect.bottom - rect.top,
            SWP_NOZORDER | SWP_NOACTIVATE,
        )
    }
}

pub(super) fn position(hwnd: HWND, work: RECT) -> Result<()> {
    set_rect(hwnd, centered(work, outer_size(hwnd, INITIAL)?))
}

pub(super) fn set_theme(hwnd: HWND, theme: &str) {
    let dark = windows::core::BOOL::from(theme != "light");
    // The title bar is optional decoration. Windows owns high-contrast mode.
    unsafe {
        let _ = DwmSetWindowAttribute(
            hwnd,
            DWMWA_USE_IMMERSIVE_DARK_MODE,
            std::ptr::from_ref(&dark).cast(),
            size_of_val(&dark) as u32,
        );
    }
}

pub(super) fn show(client: &Client) {
    let hwnd = client.hwnd;
    unsafe {
        let cmd = if IsIconic(hwnd).as_bool() {
            SW_RESTORE
        } else {
            SW_SHOW
        };
        let _ = ShowWindow(hwnd, cmd);
        let _ = SetForegroundWindow(hwnd);
    }
    if let Some(controller) = client.controller() {
        focus(hwnd, &controller);
    }
}

pub(super) fn focus(hwnd: HWND, controller: &ICoreWebView2Controller) {
    unsafe {
        if GetActiveWindow() == hwnd && !IsIconic(hwnd).as_bool() {
            let _ = controller.MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
        }
    }
}

pub(super) fn resize(hwnd: HWND, controller: &ICoreWebView2Controller) -> Result<()> {
    unsafe {
        if IsIconic(hwnd).as_bool() {
            return controller.SetIsVisible(false);
        }
        let mut bounds = RECT::default();
        GetClientRect(hwnd, &mut bounds)?;
        controller.SetBounds(bounds)?;
        controller.SetIsVisible(true)
    }
}

pub(super) fn post_failure(client: &Client) -> Result<()> {
    unsafe {
        PostMessageW(
            Some(client.hwnd),
            WM_CLIENT_FAILED,
            WPARAM(client.id as usize),
            LPARAM(0),
        )
    }
}

pub(super) fn destroy(hwnd: HWND) {
    unsafe {
        let _ = DestroyWindow(hwnd);
    }
}

unsafe extern "system" fn wndproc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    match msg {
        WM_GETMINMAXINFO => {
            let monitor = unsafe { MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST) };
            if let (Ok(size), Ok(work)) = (outer_size(hwnd, MINIMUM), work_area(monitor)) {
                unsafe { (*(lp.0 as *mut MINMAXINFO)).ptMinTrackSize = fit(work, size) };
            }
        }
        WM_DPICHANGED => {
            let suggested = unsafe { *(lp.0 as *const RECT) };
            let _ = set_rect(hwnd, suggested);
        }
        WM_SIZE | WM_MOVE | WM_SETFOCUS => {
            if let Some(client) = active().filter(|c| c.hwnd == hwnd)
                && let Some(controller) = client.controller()
            {
                match msg {
                    WM_SETFOCUS => focus(hwnd, &controller),
                    WM_MOVE => unsafe {
                        let _ = controller.NotifyParentWindowPositionChanged();
                    },
                    _ => {
                        if resize(hwnd, &controller).is_err() {
                            fail(client.id);
                        }
                    }
                }
            }
        }
        WM_CLIENT_FAILED => {
            if let Some(client) = super::client(wp.0 as u64)
                && client.hwnd == hwnd
                && client.document.get() == super::Document::Failed
            {
                destroy(hwnd);
            }
        }
        WM_CLOSE => destroy(hwnd),
        WM_DESTROY => destroyed(hwnd),
        _ => return unsafe { DefWindowProcW(hwnd, msg, wp, lp) },
    }
    LRESULT(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn centers_on_the_selected_monitor_even_left_of_primary() {
        let work = RECT {
            left: -1920,
            top: 40,
            right: 0,
            bottom: 1080,
        };
        let rect = centered(work, POINT { x: 1200, y: 900 });
        assert_eq!((rect.left, rect.top), (-1560, 110));
        assert_eq!((rect.right, rect.bottom), (-360, 1010));
    }

    #[test]
    fn fits_a_dpi_scaled_window_below_the_taskbar() {
        let work = RECT {
            left: 0,
            top: 48,
            right: 1366,
            bottom: 768,
        };
        assert_eq!(
            fit(work, POINT { x: 1080, y: 800 }),
            POINT { x: 1080, y: 720 }
        );
        let rect = centered(work, POINT { x: 1500, y: 1080 });
        assert_eq!((rect.left, rect.top), (0, 48));
        assert_eq!((rect.right, rect.bottom), (1366, 768));
    }
}
