mod navigation;
mod web;
mod window;

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use serde_json::Value;
use webview2_com::Microsoft::Web::WebView2::Win32::{
    CreateCoreWebView2EnvironmentWithOptions, ICoreWebView2Controller, ICoreWebView2Environment,
};
use webview2_com::{
    CreateCoreWebView2ControllerCompletedHandler, CreateCoreWebView2EnvironmentCompletedHandler,
};
use windows::Win32::Foundation::{E_POINTER, HWND};
use windows::core::{HSTRING, PCWSTR, Result};

use crate::{Event, emit};
use navigation::Document;

// The GUI STA owns the controller. Callbacks retain only the generation, not
// the environment, controller, HWND or a reference back to the client.
thread_local! {
    static CLIENT: RefCell<Option<Rc<Client>>> = const { RefCell::new(None) };
    static NEXT_ID: Cell<u64> = const { Cell::new(1) };
}

struct Client {
    id: u64,
    hwnd: HWND,
    document: Cell<Document>,
    controller: RefCell<Option<Controller>>,
}

// One Close owner even if the STA re-enters the window procedure while a COM
// call is using a temporary Rc. A late completion gets this guard too.
struct Controller(Rc<ICoreWebView2Controller>);

impl Drop for Controller {
    fn drop(&mut self) {
        unsafe {
            let _ = self.0.Close();
        }
    }
}

impl Client {
    fn controller(&self) -> Option<Rc<ICoreWebView2Controller>> {
        self.controller.borrow().as_ref().map(|c| c.0.clone())
    }

    fn attach(&self, controller: Controller) -> Result<()> {
        let handle = controller.0.clone();
        self.controller.replace(Some(controller));
        web::load(self.id, &handle)?;
        window::resize(self.hwnd, &handle)?;
        window::focus(self.hwnd, &handle);
        Ok(())
    }
}

fn active() -> Option<Rc<Client>> {
    CLIENT.with_borrow(Clone::clone)
}

fn client(id: u64) -> Option<Rc<Client>> {
    active().filter(|c| c.id == id)
}

pub fn current() -> Option<u64> {
    CLIENT.with_borrow(|slot| slot.as_ref().map(|c| c.id))
}

pub fn hwnd() -> Option<HWND> {
    CLIENT.with_borrow(|slot| slot.as_ref().map(|c| c.hwnd))
}

pub fn set_theme(theme: &str) {
    if let Some(hwnd) = hwnd() {
        window::set_theme(hwnd, theme);
    }
}

pub fn open(theme: &str) -> Result<()> {
    if let Some(client) = active() {
        window::show(&client);
        return Ok(());
    }

    let (hwnd, work) = window::create()?;
    window::set_theme(hwnd, theme);
    let id = NEXT_ID.get();
    NEXT_ID.set(id + 1);
    let client = Rc::new(Client {
        id,
        hwnd,
        document: Cell::default(),
        controller: RefCell::default(),
    });
    CLIENT.set(Some(client.clone()));
    let result = window::position(hwnd, work).and_then(|()| {
        window::show(&client);
        if current() == Some(id) {
            start(id)?;
        }
        Ok(())
    });
    if result.is_err() && current() == Some(id) {
        close();
    }
    result
}

fn start(id: u64) -> Result<()> {
    let profile = crate::settings::data_dir().join("WebView2");
    let ready =
        CreateCoreWebView2EnvironmentCompletedHandler::create(Box::new(move |status, env| {
            if let Some(client) = client(id) {
                let result =
                    status.and_then(|()| create_controller(&client, env.ok_or(E_POINTER)?));
                if result.is_err() {
                    fail(id);
                }
            }
            Ok(())
        }));
    unsafe {
        CreateCoreWebView2EnvironmentWithOptions(
            PCWSTR::null(),
            &HSTRING::from(profile.as_path()),
            None,
            &ready,
        )
    }
}

fn create_controller(client: &Client, env: ICoreWebView2Environment) -> Result<()> {
    let id = client.id;
    let ready =
        CreateCoreWebView2ControllerCompletedHandler::create(Box::new(move |status, view| {
            let controller = view.map(|view| Controller(Rc::new(view)));
            if let Some(client) = self::client(id) {
                let result = status.and_then(|()| client.attach(controller.ok_or(E_POINTER)?));
                if result.is_err() {
                    fail(id);
                }
            }
            Ok(())
        }));
    unsafe { env.CreateCoreWebView2Controller(client.hwnd, &ready) }
}

// Revoke IPC immediately; unwind the WebView2 callback before destroying its
// host. The private window message carries the generation in case HWND is reused.
fn fail(id: u64) {
    if let Some(client) = client(id)
        && client.document.replace(Document::Failed) != Document::Failed
        && window::post_failure(&client).is_err()
    {
        close();
    }
}

pub fn send(id: u64, message: &Value) -> Result<()> {
    if let Some(client) = client(id)
        && matches!(client.document.get(), Document::Local(_))
        && let Some(controller) = client.controller()
    {
        web::send(id, &controller, message)?;
    }
    Ok(())
}

pub fn close() {
    if let Some(hwnd) = hwnd() {
        window::destroy(hwnd);
    }
}

// WM_DESTROY runs before child windows are destroyed, including when a native
// caller destroys the HWND directly instead of sending WM_CLOSE.
fn destroyed(window: HWND) {
    if hwnd() == Some(window)
        && let Some(client) = CLIENT.take()
    {
        drop(client.controller.take());
        emit(Event::Closed(client.id));
        if client.document.get() == Document::Failed {
            emit(Event::ClientError);
        }
    }
}

#[cfg(test)]
pub fn webview() -> Option<webview2_com::Microsoft::Web::WebView2::Win32::ICoreWebView2> {
    let controller = active()?.controller()?;
    unsafe { controller.CoreWebView2().ok() }
}
