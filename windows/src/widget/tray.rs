use windows::{
    Win32::{
        Foundation::{HWND, LPARAM, POINT, WPARAM},
        UI::{Shell::*, WindowsAndMessaging::*},
    },
    core::{HSTRING, PCWSTR, Result},
};

use super::geometry::{point, unpack};
use crate::{Event, app_icon, settings::tr};

pub(super) const CALLBACK: u32 = WM_APP + 17;
const ICON_ID: u32 = 1;
// The SDK declares this as a macro, not a separate notification constant.
const NIN_KEYSELECT: u32 = NIN_SELECT | 1;

#[derive(Clone, Copy, PartialEq)]
pub(super) enum Tray {
    Missing,
    Classic,
    Modern,
}

pub(super) enum Action {
    Open,
    Menu(POINT),
}

fn icon(hwnd: HWND) -> NOTIFYICONDATAW {
    NOTIFYICONDATAW {
        cbSize: size_of::<NOTIFYICONDATAW>() as u32,
        hWnd: hwnd,
        uID: ICON_ID,
        ..Default::default()
    }
}

impl Tray {
    pub fn install(hwnd: HWND) -> Self {
        let mut data = icon(hwnd);
        data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP;
        data.uCallbackMessage = CALLBACK;
        data.hIcon = app_icon();
        for (out, ch) in data.szTip.iter_mut().zip("WikiVibe".encode_utf16()) {
            *out = ch;
        }
        unsafe {
            // TaskbarCreated is also broadcast for some DPI changes, when the
            // old icon can still be present. Never hide on an unconfirmed add.
            if !Shell_NotifyIconW(NIM_ADD, &data).as_bool()
                && !Shell_NotifyIconW(NIM_MODIFY, &data).as_bool()
            {
                return Self::Missing;
            }
            data.Anonymous.uVersion = NOTIFYICON_VERSION_4;
            if Shell_NotifyIconW(NIM_SETVERSION, &data).as_bool() {
                Self::Modern
            } else {
                Self::Classic
            }
        }
    }

    pub fn remove(self, hwnd: HWND) {
        if self != Self::Missing {
            unsafe {
                let _ = Shell_NotifyIconW(NIM_DELETE, &icon(hwnd));
            }
        }
    }

    pub fn action(self, hwnd: HWND, w: WPARAM, l: LPARAM) -> Option<Action> {
        let msg = l.0 as u16 as u32;
        match (self, msg) {
            (Self::Modern, NIN_SELECT | NIN_KEYSELECT) | (Self::Classic, WM_LBUTTONUP) => {
                Some(Action::Open)
            }
            (Self::Modern, WM_CONTEXTMENU) => {
                let mut anchor = unpack(w.0 as isize);
                if anchor == point(-1, -1) {
                    let id = NOTIFYICONIDENTIFIER {
                        cbSize: size_of::<NOTIFYICONIDENTIFIER>() as u32,
                        hWnd: hwnd,
                        uID: ICON_ID,
                        ..Default::default()
                    };
                    if let Ok(bounds) = unsafe { Shell_NotifyIconGetRect(&id) } {
                        anchor = point(bounds.left, bounds.top);
                    } else {
                        unsafe {
                            GetCursorPos(&mut anchor).ok()?;
                        }
                    }
                }
                Some(Action::Menu(anchor))
            }
            (Self::Classic, WM_RBUTTONUP) => {
                let mut anchor = POINT::default();
                unsafe {
                    GetCursorPos(&mut anchor).ok()?;
                }
                Some(Action::Menu(anchor))
            }
            _ => None,
        }
    }
}

struct Menu(HMENU);

impl Drop for Menu {
    fn drop(&mut self) {
        unsafe {
            let _ = DestroyMenu(self.0);
        }
    }
}

impl Menu {
    fn item(&self, id: usize, flags: MENU_ITEM_FLAGS, text: &str) -> Result<()> {
        unsafe { AppendMenuW(self.0, MF_STRING | flags, id, &HSTRING::from(text)) }
    }
}

pub(super) fn menu(
    hwnd: HWND,
    at: POINT,
    lang: &str,
    visible: bool,
    pinned: bool,
    tray: Tray,
) -> Result<Option<Event>> {
    const OPEN: usize = 1;
    const VISIBILITY: usize = 2;
    const PIN: usize = 3;
    const QUIT: usize = 4;
    let menu = Menu(unsafe { CreatePopupMenu()? });
    menu.item(
        OPEN,
        MF_ENABLED,
        tr(lang, "Открыть WikiVibe", "Open WikiVibe", "打开 WikiVibe"),
    )?;
    menu.item(
        VISIBILITY,
        if tray == Tray::Missing {
            MF_GRAYED
        } else {
            MF_ENABLED
        },
        if visible {
            tr(lang, "Скрыть виджет", "Hide widget", "隐藏小组件")
        } else {
            tr(lang, "Показать виджет", "Show widget", "显示小组件")
        },
    )?;
    menu.item(
        PIN,
        if pinned { MF_CHECKED } else { MF_UNCHECKED },
        tr(lang, "Поверх всех окон", "Always on top", "始终置顶"),
    )?;
    unsafe {
        AppendMenuW(menu.0, MF_SEPARATOR, 0, PCWSTR::null())?;
    }
    menu.item(
        QUIT,
        MF_ENABLED,
        tr(lang, "Выйти из WikiVibe", "Quit WikiVibe", "退出 WikiVibe"),
    )?;
    let command = unsafe {
        SetMenuDefaultItem(menu.0, OPEN as u32, 0)?;
        // Only an explicit context-menu request uses the foreground: the
        // Shell requires this for correct outside-click dismissal.
        let previous = GetForegroundWindow();
        let _ = SetForegroundWindow(hwnd);
        let command = TrackPopupMenu(
            menu.0,
            TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON | TPM_WORKAREA,
            at.x,
            at.y,
            None,
            hwnd,
            None,
        );
        let _ = PostMessageW(Some(hwnd), WM_NULL, WPARAM(0), LPARAM(0));
        if GetForegroundWindow() == hwnd && !previous.is_invalid() && previous != hwnd {
            let _ = SetForegroundWindow(previous);
        }
        command.0 as usize
    };
    Ok(match command {
        OPEN => Some(Event::Open),
        VISIBILITY if tray != Tray::Missing => Some(Event::ToggleVisible),
        PIN => Some(Event::ToggleTopmost),
        QUIT => Some(Event::Quit),
        _ => None,
    })
}
