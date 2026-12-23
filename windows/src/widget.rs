//! A pair of no-activate layered windows. Only the edge owns a shell icon;
//! its owned popup can be crossed to, clicked, or dismissed without activation.
mod draw;
mod geometry;
#[cfg(test)]
mod tests;
mod tray;

use std::{
    cell::{Cell, RefCell},
    rc::Rc,
};
use windows::{
    Win32::{
        Foundation::{
            D2DERR_RECREATE_TARGET, HINSTANCE, HWND, LPARAM, LRESULT, POINT, RECT, SIZE, WPARAM,
        },
        Graphics::Gdi::{ClientToScreen, PtInRect},
        System::LibraryLoader::GetModuleHandleW,
        UI::{
            Controls::{WM_MOUSEHOVER, WM_MOUSELEAVE},
            HiDpi::{GetDpiForWindow, GetSystemMetricsForDpi},
            Input::KeyboardAndMouse::*,
            WindowsAndMessaging::*,
        },
    },
    core::{Error, PCWSTR, Result, w},
};

use crate::{
    Event, app_icon,
    display::{WidgetDetails, WidgetValue},
    emit,
    settings::Settings,
};
use draw::{Painter, Palette};
use geometry::{Display, Frame, Press, point, unpack};
use tray::{Action, Tray};

const EDGE_NAME: PCWSTR = w!("WikiVibe Widget");
const OPEN_EXISTING: u32 = WM_APP + 18;
const REFRESH: u32 = WM_APP + 19;
const DISMISS: usize = 1;
const DRAG: usize = 2;
const EXPIRE_SPEEDS: usize = 3;
const MK_LBUTTON: usize = 1;

struct Windows {
    instance: HINSTANCE,
    edge: HWND,
    popup: HWND,
}

impl Windows {
    fn new() -> Result<Self> {
        unsafe {
            let instance = GetModuleHandleW(None)?.into();
            let class = WNDCLASSW {
                style: CS_DBLCLKS,
                hInstance: instance,
                hIcon: app_icon(),
                hCursor: LoadCursorW(None, IDC_HAND)?,
                lpszClassName: PCWSTR(crate::INSTANCE.as_ptr()),
                lpfnWndProc: Some(wndproc),
                ..Default::default()
            };
            if RegisterClassW(&class) == 0 {
                return Err(Error::from_thread());
            }
            let mut windows = Self {
                instance,
                edge: HWND::default(),
                popup: HWND::default(),
            };
            let make = |name: PCWSTR, owner| {
                CreateWindowExW(
                    WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED,
                    class.lpszClassName,
                    name,
                    WS_POPUP,
                    0,
                    0,
                    0,
                    0,
                    owner,
                    None,
                    Some(instance),
                    None,
                )
            };
            windows.edge = make(EDGE_NAME, None)?;
            windows.popup = make(w!("WikiVibe Details"), Some(windows.edge))?;
            Ok(windows)
        }
    }
}

impl Drop for Windows {
    fn drop(&mut self) {
        unsafe {
            if !self.edge.is_invalid() {
                // DestroyWindow also destroys owned popups.
                let _ = DestroyWindow(self.edge);
            }
            let _ = UnregisterClassW(&*crate::INSTANCE, Some(self.instance));
        }
    }
}

struct View {
    lang: String,
    palette: Palette,
    zoom: u32,
    topmost: bool,
    visible: bool,
    value: WidgetValue,
    details: WidgetDetails,
}

struct Widget {
    windows: Windows,
    taskbar_created: u32,
    tray: Cell<Tray>,
    installing: Cell<bool>,
    view: RefCell<Option<Rc<View>>>,
    painter: Cell<Option<Painter>>,
    position: Cell<Option<POINT>>,
    frame: Cell<Option<Frame>>,
    press: Cell<Option<(HWND, Press)>>,
    tracking: Cell<Option<HWND>>,
    expanded: Cell<bool>,
    in_menu: Cell<bool>,
    closed: Cell<bool>,
    pending: Cell<bool>,
}

// Win32 and the shell may call wndproc synchronously, including inside the
// menu's nested message loop. Clone only the Rc, never carry a borrow into them.
thread_local! {
    static WIDGET: RefCell<Option<Rc<Widget>>> = const { RefCell::new(None) };
}

fn current() -> Option<Rc<Widget>> {
    WIDGET.try_with(|slot| slot.borrow().clone()).ok().flatten()
}

pub fn open_existing() -> Result<()> {
    unsafe {
        let edge = FindWindowW(&*crate::INSTANCE, EDGE_NAME)?;
        PostMessageW(Some(edge), OPEN_EXISTING, WPARAM(0), LPARAM(0))
    }
}

pub fn create() -> Result<()> {
    if current().is_some() {
        return Ok(());
    }
    let taskbar_created = unsafe { RegisterWindowMessageW(w!("TaskbarCreated")) };
    if taskbar_created == 0 {
        return Err(Error::from_thread());
    }
    let widget = Rc::new(Widget {
        windows: Windows::new()?,
        taskbar_created,
        tray: Cell::new(Tray::Missing),
        installing: Cell::new(false),
        view: RefCell::default(),
        painter: Cell::new(Some(Painter::new()?)),
        position: Cell::new(None),
        frame: Cell::new(None),
        press: Cell::new(None),
        tracking: Cell::new(None),
        expanded: Cell::new(false),
        in_menu: Cell::new(false),
        closed: Cell::new(false),
        pending: Cell::new(false),
    });
    WIDGET.set(Some(widget.clone()));
    widget.install_tray();
    Ok(())
}

#[cfg(test)]
pub fn hwnd() -> HWND {
    current().map(|w| w.windows.edge).unwrap_or_default()
}

pub fn update(settings: &Settings, value: WidgetValue, details: WidgetDetails) {
    let Some(widget) = current() else { return };
    let position = settings.position.map(|[x, y]| point(x, y));
    let palette = Palette::for_theme(&settings.theme);
    let previous = widget.view.borrow().clone();
    let reposition = widget.press.get().is_none() && widget.position.replace(position) != position;
    if previous.as_ref().is_some_and(|v| {
        v.visible == settings.visible
            && v.topmost == settings.topmost
            && v.lang == settings.lang
            && v.palette == palette
            && v.zoom == settings.scale
            && v.value == value
            && v.details == details
    }) {
        let needs_frame = settings.visible || widget.tray.get() == Tray::Missing;
        if reposition || (needs_frame && widget.frame.get().is_none()) {
            widget.refresh();
        }
        return;
    }
    widget.view.replace(Some(Rc::new(View {
        lang: settings.lang.clone(),
        palette,
        zoom: settings.scale,
        visible: settings.visible,
        topmost: settings.topmost,
        value,
        details,
    })));
    if !settings.visible && previous.as_ref().is_some_and(|v| v.visible) {
        widget.install_tray();
    }
    widget.refresh();
}

pub fn expire_after(milliseconds: Option<u32>) {
    if let Some(widget) = current() {
        let edge = Some(widget.windows.edge);
        unsafe {
            if let Some(ms) = milliseconds {
                SetTimer(edge, EXPIRE_SPEEDS, ms, None);
            } else {
                let _ = KillTimer(edge, EXPIRE_SPEEDS);
            }
        }
    }
}

pub fn destroy() {
    if let Some(widget) = WIDGET.take() {
        widget.closed.set(true);
        if widget.in_menu.get() {
            unsafe {
                let _ = EndMenu();
            }
        }
        widget.cancel_press();
        widget.tray.get().remove(widget.windows.edge);
    }
}

impl Widget {
    fn install_tray(&self) {
        if self.installing.replace(true) {
            return;
        }
        let tray = Tray::install(self.windows.edge);
        if self.closed.get() {
            tray.remove(self.windows.edge);
        } else {
            self.tray.set(tray);
        }
        self.installing.set(false);
    }

    fn dismiss(&self) {
        if self.expanded.replace(false) {
            unsafe {
                let _ = KillTimer(Some(self.windows.edge), DISMISS);
                let _ = ShowWindow(self.windows.popup, SW_HIDE);
            }
        }
    }

    fn hide(&self) {
        self.cancel_press();
        self.dismiss();
        self.tracking.set(None);
        self.frame.set(None);
        unsafe {
            let _ = ShowWindow(self.windows.edge, SW_HIDE);
        }
    }

    fn schedule(&self) {
        if !self.pending.replace(true) {
            unsafe {
                if PostMessageW(Some(self.windows.edge), REFRESH, WPARAM(0), LPARAM(0)).is_err() {
                    self.pending.set(false);
                }
            }
        }
    }

    fn refresh(&self) {
        if self.closed.get() {
            return;
        }
        let view = self.view.borrow().clone();
        let Some(view) = view else { return };
        let Some(mut painter) = self.painter.take() else {
            self.schedule();
            return;
        };
        let mut result = self.render(&painter, &view);
        if result
            .as_ref()
            .is_err_and(|e| e.code() == D2DERR_RECREATE_TARGET)
            && let Ok(new) = Painter::new()
        {
            painter = new;
            result = self.render(&painter, &view);
        }
        if result.is_err() && !self.closed.get() {
            // Never leave an old account's pixels visible or launch a browser for recovery.
            self.hide();
            if self.tray.get() == Tray::Missing {
                self.install_tray();
                if self.tray.get() == Tray::Missing {
                    emit(Event::WidgetFailed);
                }
            }
        }
        self.painter.set(Some(painter));
    }

    fn render(&self, painter: &Painter, view: &View) -> Result<()> {
        if !view.visible && self.tray.get() != Tray::Missing {
            self.hide();
            return Ok(());
        }
        let anchor = self.position.get();
        let display = Display::at(anchor.unwrap_or_default())?;
        let frame = display.edge(anchor, view.zoom);
        let edge = self.windows.edge;
        painter.paint_edge(edge, frame, view)?;
        let z = if view.topmost {
            HWND_TOPMOST
        } else {
            HWND_NOTOPMOST
        };
        let flags = SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW | SWP_NOOWNERZORDER;
        let pinned = unsafe { GetWindowLongPtrW(edge, GWL_EXSTYLE) } as u32 & WS_EX_TOPMOST.0 != 0;
        if self.frame.get().is_none() || pinned != view.topmost {
            unsafe {
                SetWindowPos(edge, Some(z), 0, 0, 0, 0, flags)?;
            }
        }
        self.frame.set(Some(frame));
        if self.expanded.get() {
            let popup = self.windows.popup;
            let hot = self.tracking.get() == Some(popup);
            if painter
                .paint_popup(popup, display, frame, view, hot)
                .is_err()
                || unsafe { SetWindowPos(popup, Some(HWND_TOP), 0, 0, 0, 0, flags) }.is_err()
            {
                self.dismiss();
            }
        }
        Ok(())
    }

    fn enter(&self, hwnd: HWND) {
        if self.in_menu.get() || self.tracking.get() == Some(hwnd) {
            return;
        }
        let mut flags = TME_LEAVE;
        if self.expanded.get() {
            unsafe {
                let _ = KillTimer(Some(self.windows.edge), DISMISS);
            }
        } else if hwnd == self.windows.edge {
            flags |= TME_HOVER;
        }
        let mut event = TRACKMOUSEEVENT {
            cbSize: size_of::<TRACKMOUSEEVENT>() as u32,
            dwFlags: flags,
            hwndTrack: hwnd,
            dwHoverTime: 180,
        };
        if unsafe { TrackMouseEvent(&mut event) }.is_ok() {
            self.tracking.set(Some(hwnd));
            if hwnd == self.windows.popup {
                self.schedule();
            }
        }
    }

    fn leave(&self, hwnd: HWND) {
        if self.tracking.get() != Some(hwnd) {
            return;
        }
        self.tracking.set(None);
        if hwnd == self.windows.popup && self.expanded.get() {
            self.schedule();
        }
        if self.expanded.get()
            && self.press.get().is_none()
            && unsafe { SetTimer(Some(self.windows.edge), DISMISS, 320, None) } == 0
        {
            self.dismiss();
        }
    }

    fn cancel_press(&self) {
        if let Some((source, _)) = self.press.take() {
            unsafe {
                let _ = KillTimer(Some(source), DRAG);
                if GetCapture() == source {
                    let _ = ReleaseCapture();
                }
            }
        }
    }

    fn down(&self, hwnd: HWND, local: POINT) {
        if self.in_menu.get() {
            return;
        }
        self.cancel_press();
        if hwnd == self.windows.edge {
            self.dismiss();
        }
        unsafe {
            let mut start = local;
            if !ClientToScreen(hwnd, &mut start).as_bool() {
                return;
            }
            let dpi = GetDpiForWindow(hwnd).max(1);
            let threshold = SIZE {
                cx: GetSystemMetricsForDpi(SM_CXDRAG, dpi).max(1),
                cy: GetSystemMetricsForDpi(SM_CYDRAG, dpi).max(1),
            };
            self.press
                .set(Some((hwnd, Press::new(start, local, dpi, threshold))));
            SetCapture(hwnd);
            // Background mouse capture is restricted to the visible part of
            // our window. Sample only during a press, never activate to drag.
            if GetForegroundWindow() != hwnd {
                SetTimer(Some(hwnd), DRAG, 16, None);
            }
        }
    }

    fn sample_drag(&self, hwnd: HWND) {
        let Some((source, mut press)) = self.press.get() else {
            return;
        };
        if source != hwnd {
            return;
        }
        let mut screen = POINT::default();
        if unsafe { GetCursorPos(&mut screen) }.is_err() {
            self.cancel_press();
            return;
        }
        let button = if unsafe { GetSystemMetrics(SM_SWAPBUTTON) } != 0 {
            VK_RBUTTON
        } else {
            VK_LBUTTON
        };
        let released = unsafe { GetAsyncKeyState(button.0.into()) } >= 0;
        // A timer can observe the physical release before the queue delivers
        // WM_LBUTTONUP. Preserve the click and its own coordinates in that case.
        if released
            && unsafe { GetKeyState(VK_LBUTTON.0.into()) } < 0
            && unsafe { WindowFromPoint(screen) } == source
        {
            return;
        }
        if !press.dragged(screen) {
            if released {
                self.cancel_press();
            }
            return;
        }
        self.press.set(Some((source, press)));
        self.motion(source, press, screen, released);
    }

    fn drag(&self, press: Press, cursor: POINT) -> Result<()> {
        let display = Display::at(cursor)?;
        let anchor = press.origin(cursor, display.dpi);
        let zoom = self.view.borrow().as_ref().map_or(100, |view| view.zoom);
        let frame = display.edge(Some(anchor), zoom);
        self.position.set(Some(frame.origin));
        if let Some(old) = self.frame.get()
            && old.scale == frame.scale
        {
            if old.origin != frame.origin {
                unsafe {
                    SetWindowPos(
                        self.windows.edge,
                        None,
                        frame.origin.x,
                        frame.origin.y,
                        0,
                        0,
                        SWP_NOACTIVATE | SWP_NOSIZE | SWP_NOZORDER,
                    )?;
                }
                self.frame.set(Some(frame));
            }
        } else {
            self.refresh();
        }
        Ok(())
    }

    fn pointer(&self, hwnd: HWND, local: POINT, released: bool) {
        let Some((source, mut press)) = self.press.get() else {
            if !released {
                self.enter(hwnd);
            }
            return;
        };
        if source != hwnd {
            return;
        }
        let mut screen = local;
        if !unsafe { ClientToScreen(hwnd, &mut screen) }.as_bool() {
            self.cancel_press();
            return;
        }
        if press.dragged(screen) {
            self.press.set(Some((source, press)));
            self.motion(source, press, screen, released);
        } else if released {
            self.cancel_press(); // clear before ReleaseCapture sends WM_CAPTURECHANGED
            self.dismiss();
            let mut bounds = RECT::default();
            if unsafe {
                GetClientRect(hwnd, &mut bounds).is_ok() && PtInRect(&bounds, local).as_bool()
            } {
                emit(Event::Open);
            }
        }
    }

    fn motion(&self, source: HWND, press: Press, screen: POINT, released: bool) {
        if source == self.windows.edge && self.drag(press, screen).is_err() {
            self.cancel_press();
            self.refresh();
            return;
        }
        if !released || self.press.get().is_none() {
            return;
        }
        self.cancel_press();
        self.dismiss();
        if source == self.windows.edge
            && let Some(frame) = self.frame.get()
        {
            // TME_HOVER fires once. Dragging the edge with the pointer still
            // inside it does not produce a leave/enter pair to arm it again.
            self.tracking.set(None);
            if unsafe { WindowFromPoint(screen) } == source {
                self.enter(source);
            }
            emit(Event::Moved([frame.origin.x, frame.origin.y]));
        }
    }

    fn action(&self, action: Action) {
        self.cancel_press();
        self.dismiss();
        match action {
            Action::Open => emit(Event::Open),
            Action::Menu(at) => {
                let view = self.view.borrow().clone();
                let Some(view) = view else { return };
                if self.in_menu.replace(true) {
                    return;
                }
                let tray = self.tray.get();
                let result = tray::menu(
                    self.windows.edge,
                    at,
                    &view.lang,
                    view.visible || tray == Tray::Missing,
                    view.topmost,
                    tray,
                );
                self.in_menu.set(false);
                if !self.closed.get()
                    && let Ok(Some(event)) = result
                {
                    emit(event);
                }
            }
        }
    }
}

unsafe extern "system" fn wndproc(hwnd: HWND, msg: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    let default = || unsafe { DefWindowProcW(hwnd, msg, w, l) };
    let Some(widget) = current() else {
        return default();
    };
    let edge = hwnd == widget.windows.edge;
    if !edge && hwnd != widget.windows.popup {
        return default();
    }
    match msg {
        WM_MOUSEACTIVATE => return LRESULT(MA_NOACTIVATE as isize),
        WM_LBUTTONDOWN => widget.down(hwnd, unpack(l.0)),
        // CS_DBLCLKS replaces only the second down: its up has no pending press.
        WM_LBUTTONDBLCLK => (),
        WM_MOUSEMOVE if widget.press.get().is_some() && w.0 & MK_LBUTTON == 0 => {
            widget.sample_drag(hwnd)
        }
        WM_LBUTTONUP | WM_MOUSEMOVE => widget.pointer(hwnd, unpack(l.0), msg == WM_LBUTTONUP),
        WM_CAPTURECHANGED | WM_CANCELMODE => widget.cancel_press(),
        WM_MOUSELEAVE => widget.leave(hwnd),
        WM_MOUSEHOVER
            if edge
                && widget.tracking.get() == Some(hwnd)
                && widget.press.get().is_none()
                && !widget.in_menu.get()
                && unsafe { GetKeyState(VK_LBUTTON.0.into()) } >= 0 =>
        {
            widget.expanded.set(true);
            widget.refresh();
        }
        WM_TIMER if w.0 == DRAG => widget.sample_drag(hwnd),
        WM_TIMER if edge && w.0 == EXPIRE_SPEEDS => emit(Event::ExpireSpeeds),
        WM_TIMECHANGE | WM_POWERBROADCAST if edge => {
            emit(Event::ExpireSpeeds);
            return default();
        }
        WM_TIMER if w.0 == DISMISS => {
            if widget.tracking.get().is_none() {
                widget.dismiss();
            }
        }
        WM_CONTEXTMENU => {
            let mut at = unpack(l.0);
            if l.0 == -1
                && let Some(frame) = widget.frame.get()
            {
                at = point(frame.origin.x, frame.origin.y + frame.size.cy);
            }
            widget.action(Action::Menu(at));
        }
        tray::CALLBACK if edge => {
            if let Some(action) = widget.tray.get().action(hwnd, w, l) {
                widget.action(action);
            }
        }
        OPEN_EXISTING if edge => widget.action(Action::Open),
        WM_CLOSE if edge => emit(Event::Quit),
        WM_CLOSE => widget.dismiss(),
        WM_DPICHANGED | WM_DISPLAYCHANGE | WM_SETTINGCHANGE if edge => widget.schedule(),
        REFRESH if edge => {
            widget.pending.set(false);
            widget.refresh();
        }
        _ if edge && msg == widget.taskbar_created => {
            widget.install_tray();
            widget.refresh();
        }
        _ => return default(),
    }
    LRESULT(0)
}
