use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::Value;
use webview2_com::Microsoft::Web::WebView2::Win32::*;
use webview2_com::{
    CoTaskMemPWSTR, ContentLoadingEventHandler, DownloadStartingEventHandler,
    LaunchingExternalUriSchemeEventHandler, NavigationCompletedEventHandler,
    NavigationStartingEventHandler, NewWindowRequestedEventHandler,
    PermissionRequestedEventHandler, ProcessFailedEventHandler, ScreenCaptureStartingEventHandler,
    WebMessageReceivedEventHandler,
};
use windows::Win32::Foundation::E_POINTER;
use windows::core::{BOOL, HSTRING, Interface, PWSTR, Result};

use super::{Document, client, fail};
use crate::{Event, emit};

// A WebView2 string getter returns a NUL-terminated CoTaskMem allocation. Keep
// ownership here, including when a getter fails, and borrow UTF-16 for checks.
unsafe fn wide<T>(
    get: impl FnOnce(*mut PWSTR) -> Result<()>,
    read: impl FnOnce(&[u16]) -> T,
) -> Result<T> {
    let mut ptr = PWSTR::null();
    let result = get(&mut ptr);
    let _allocation = CoTaskMemPWSTR::from(ptr);
    result?;
    if ptr.is_null() {
        return Err(E_POINTER.into());
    }
    Ok(read(unsafe { ptr.as_wide() }))
}

pub(super) fn load(id: u64, controller: &ICoreWebView2Controller) -> Result<()> {
    unsafe {
        controller
            .cast::<ICoreWebView2Controller4>()?
            .SetAllowExternalDrop(false)?;
        let view = controller.CoreWebView2()?;
        restrict(&view)?;
        let html = crate::client_html();
        navigation(id, &view, &html)?;
        let mut token = 0;
        view.add_WebMessageReceived(
            &WebMessageReceivedEventHandler::create(Box::new(move |_, args| {
                if let Some(args) = args {
                    receive(id, &args)?;
                }
                Ok(())
            })),
            &mut token,
        )?;
        view.add_ProcessFailed(
            &ProcessFailedEventHandler::create(Box::new(move |_, args| {
                let mut kind = COREWEBVIEW2_PROCESS_FAILED_KIND::default();
                args.ok_or(E_POINTER)?.ProcessFailedKind(&mut kind)?;
                if matches!(
                    kind,
                    COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED
                        | COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED
                ) {
                    fail(id);
                }
                Ok(())
            })),
            &mut token,
        )?;
        view.NavigateToString(&HSTRING::from(html))
    }
}

// Handlers live for the controller's lifetime. Close releases them all; none
// capture a COM interface. There is no host object or general-purpose URL API.
fn restrict(view: &ICoreWebView2) -> Result<()> {
    unsafe {
        let settings = view.Settings()?.cast::<ICoreWebView2Settings6>()?;
        settings.SetAreHostObjectsAllowed(false)?;
        settings.SetAreDevToolsEnabled(false)?;
        settings.SetAreDefaultContextMenusEnabled(false)?;
        settings.SetAreDefaultScriptDialogsEnabled(false)?;
        settings.SetAreBrowserAcceleratorKeysEnabled(false)?;
        settings.SetIsSwipeNavigationEnabled(false)?;
        settings.SetIsPasswordAutosaveEnabled(false)?;
        settings.SetIsGeneralAutofillEnabled(false)?;
        settings.SetIsStatusBarEnabled(false)?;
        settings.SetIsBuiltInErrorPageEnabled(false)?;
        settings.SetIsWebMessageEnabled(true)?;

        let mut token = 0;
        let view = view.cast::<ICoreWebView2_27>()?;
        view.add_FrameNavigationStarting(
            &NavigationStartingEventHandler::create(Box::new(|_, args| {
                args.ok_or(E_POINTER)?.SetCancel(true)
            })),
            &mut token,
        )?;
        view.add_NewWindowRequested(
            &NewWindowRequestedEventHandler::create(Box::new(|_, args| {
                args.ok_or(E_POINTER)?.SetHandled(true)
            })),
            &mut token,
        )?;
        view.add_PermissionRequested(
            &PermissionRequestedEventHandler::create(Box::new(|_, args| {
                let args = args.ok_or(E_POINTER)?;
                args.SetState(COREWEBVIEW2_PERMISSION_STATE_DENY)?;
                args.cast::<ICoreWebView2PermissionRequestedEventArgs3>()?
                    .SetSavesInProfile(false)
            })),
            &mut token,
        )?;
        view.add_ScreenCaptureStarting(
            &ScreenCaptureStartingEventHandler::create(Box::new(|_, args| {
                let args = args.ok_or(E_POINTER)?;
                args.SetCancel(true)?;
                args.SetHandled(true)
            })),
            &mut token,
        )?;
        view.add_DownloadStarting(
            &DownloadStartingEventHandler::create(Box::new(|_, args| {
                let args = args.ok_or(E_POINTER)?;
                args.SetCancel(true)?;
                args.SetHandled(true)
            })),
            &mut token,
        )?;
        view.add_LaunchingExternalUriScheme(
            &LaunchingExternalUriSchemeEventHandler::create(Box::new(|_, args| {
                args.ok_or(E_POINTER)?.SetCancel(true)
            })),
            &mut token,
        )
    }
}

fn navigation(id: u64, view: &ICoreWebView2, html: &str) -> Result<()> {
    let mut token = 0;
    let payload = std::cell::Cell::new(STANDARD.encode(html));
    unsafe {
        view.add_NavigationStarting(
            &NavigationStartingEventHandler::create(Box::new(move |_, args| {
                let args = args.ok_or(E_POINTER)?;
                if !begin(id, &args, &payload.take()).unwrap_or(false) {
                    if client(id).is_some_and(|c| c.document.get() == Document::Initial) {
                        fail(id);
                    }
                    args.SetCancel(true)?;
                }
                Ok(())
            })),
            &mut token,
        )?;
        view.add_ContentLoading(
            &ContentLoadingEventHandler::create(Box::new(move |_, args| {
                let args = args.ok_or(E_POINTER)?;
                let mut nav = 0;
                let mut error = BOOL::default();
                args.NavigationId(&mut nav)?;
                args.IsErrorPage(&mut error)?;
                if let Some(c) = client(id) {
                    if let Some(local) = c.document.get().commit(nav, error.as_bool()) {
                        c.document.set(local);
                    } else {
                        fail(id);
                    }
                }
                Ok(())
            })),
            &mut token,
        )?;
        view.add_NavigationCompleted(
            &NavigationCompletedEventHandler::create(Box::new(move |_, args| {
                let args = args.ok_or(E_POINTER)?;
                let mut nav = 0;
                let mut success = BOOL::default();
                args.NavigationId(&mut nav)?;
                args.IsSuccess(&mut success)?;
                if client(id)
                    .is_some_and(|c| c.document.get().failed_navigation(nav, success.as_bool()))
                {
                    fail(id);
                }
                Ok(())
            })),
            &mut token,
        )
    }
}

fn begin(id: u64, args: &ICoreWebView2NavigationStartingEventArgs, payload: &str) -> Result<bool> {
    let mut nav = 0;
    let mut redirected = BOOL::default();
    unsafe {
        args.NavigationId(&mut nav)?;
        args.IsRedirected(&mut redirected)?;
        wide(
            |ptr| args.Uri(ptr),
            |uri| {
                if let Some(c) = client(id)
                    && let Some(page) =
                        c.document
                            .get()
                            .begin(nav, uri, redirected.as_bool(), payload)
                {
                    c.document.set(page);
                    true
                } else {
                    false
                }
            },
        )
    }
}

fn trusted(id: u64, source: &[u16]) -> bool {
    client(id).is_some_and(|c| c.document.get().permits(source))
}

fn receive(id: u64, args: &ICoreWebView2WebMessageReceivedEventArgs) -> Result<()> {
    unsafe {
        if wide(|ptr| args.Source(ptr), |source| trusted(id, source))?
            && let Ok(Ok(message)) =
                wide(|ptr| args.TryGetWebMessageAsString(ptr), String::from_utf16)
            && client(id).is_some_and(|c| matches!(c.document.get(), Document::Local(_)))
        {
            emit(Event::Web(id, message));
        }
    }
    Ok(())
}

pub(super) fn send(id: u64, controller: &ICoreWebView2Controller, message: &Value) -> Result<()> {
    unsafe {
        let view = controller.CoreWebView2()?;
        if wide(|ptr| view.Source(ptr), |source| trusted(id, source))? {
            view.PostWebMessageAsJson(&HSTRING::from(message.to_string()))?;
        }
        Ok(())
    }
}
