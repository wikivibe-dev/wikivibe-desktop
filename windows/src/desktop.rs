//! Message routing, window lifetime and user-initiated actions on the STA thread.
use crate::{
    Event,
    api::{self, Error, Result},
    client,
    display::Display,
    ipc::{Op, Reply, Request},
    settings::{Settings, tr},
    widget,
    worker::Worker,
};
use serde_json::Value;
use windows::{
    Win32::UI::WindowsAndMessaging::{
        IDYES, MB_DEFBUTTON2, MB_ICONWARNING, MB_OK, MB_YESNO, MessageBoxW,
    },
    core::{HSTRING, w},
};

pub struct Desktop {
    worker: Worker,
    view: Display,
    settings: Settings,
    // Confirm and sign-out are mutually exclusive, even across a window reopen.
    exclusive: Option<Op>,
}

impl Desktop {
    pub fn new() -> Self {
        let settings = Settings::load();
        let desktop = Self {
            worker: Worker::start(settings.clone()),
            view: Display::default(),
            settings,
            exclusive: None,
        };
        desktop.render();
        desktop
    }

    fn tr<'a>(&self, ru: &'a str, en: &'a str, zh: &'a str) -> &'a str {
        tr(&self.settings.lang, ru, en, zh)
    }

    fn warn(&self, message: &str) {
        unsafe {
            MessageBoxW(
                client::hwnd(),
                &HSTRING::from(message),
                w!("WikiVibe"),
                MB_ICONWARNING | MB_OK,
            );
        }
    }

    fn render(&self) {
        let (value, lines) = self.view.widget(&self.settings);
        widget::update(&self.settings, value, lines);
        if let Some(id) = client::current() {
            self.send_state(id);
        }
    }

    fn show_latest(&mut self) {
        let next = crate::data::expire_speeds(&mut self.view.speeds, chrono::Utc::now());
        widget::expire_after(next);
        self.render();
    }

    fn send_state(&self, id: u64) {
        let mut message = self.view.web(&self.settings);
        message["data"]["signingOut"] = (self.exclusive == Some(Op::SignOut)).into();
        message["data"]["confirming"] = (self.exclusive == Some(Op::Confirm)).into();
        let _ = client::send(id, &message);
    }

    fn change(&mut self, next: Settings) -> Result<Value> {
        if self.settings != next {
            next.save().map_err(|_| Error::Storage)?;
            if self.settings.metric != next.metric || self.settings.models != next.models {
                self.worker.settings(&next);
            }
            let theme_changed = self.settings.theme != next.theme;
            self.settings = next;
            if theme_changed {
                client::set_theme(&self.settings.theme);
            }
            self.render();
        }
        Ok(Value::Null)
    }

    fn native_settings(&mut self, next: Settings) {
        if self.change(next).is_err() {
            self.warn(self.tr(
                "Не удалось сохранить настройки.",
                "Could not save your settings.",
                "无法保存设置。",
            ));
            self.render();
        }
    }

    fn confirm(&self) -> bool {
        let Some(hwnd) = client::hwnd() else {
            return false;
        };
        let text=self.tr(
            "Применить показанные изменения к файлам агентов? Ключи в файлах и резервных копиях могут храниться открытым текстом.",
            "Apply the reviewed changes to agent files? Configuration files and backups may contain plain-text API keys.",
            "要将预览的更改应用到代理文件吗？配置和备份可能包含明文 API 密钥。"
        );
        unsafe {
            MessageBoxW(
                Some(hwnd),
                &HSTRING::from(text),
                w!("WikiVibe"),
                MB_ICONWARNING | MB_YESNO | MB_DEFBUTTON2,
            ) == IDYES
        }
    }

    fn send_reply(&self, reply: Reply) {
        if client::current() == Some(reply.id) {
            let _ = client::send(
                reply.id,
                &reply.into_message(self.exclusive == Some(Op::SignOut)),
            );
        }
    }

    fn web(&mut self, id: u64, message: &str) {
        if client::current() != Some(id) {
            return;
        }
        let Some(req) = Request::parse(id, message) else {
            return;
        };
        let result = match req.op {
            op if self.exclusive == Some(Op::SignOut) && op.uses_session() => Err(Error::Cancelled),
            Op::Confirm | Op::SignOut if self.exclusive.is_some() => Err(Error::Conflict),
            Op::Ready => {
                self.send_state(id);
                return;
            }
            Op::Cancel => {
                self.worker.cancel();
                Ok(Value::Null)
            }
            Op::SignOut => {
                self.exclusive = Some(Op::SignOut);
                self.worker.cancel();
                self.view.reset(crate::display::Status::SignedOut);
                self.render();
                self.worker.submit(req);
                return;
            }
            Op::Settings => self
                .settings
                .patched(&req.body["settings"])
                .and_then(|next| self.change(next)),
            Op::Website => api::open_browser("https://api.wikivibe.dev/").map(|_| Value::Null),
            Op::Releases => api::open_browser(api::RELEASES).map(|_| Value::Null),
            Op::AgentGuide => api::AGENT_GUIDES
                .iter()
                .find(|(agent, _)| req.body["agentId"].as_str() == Some(*agent))
                .ok_or(Error::Invalid)
                .and_then(|(_, url)| api::open_browser(url))
                .map(|_| Value::Null),
            Op::TopUp => {
                api::open_browser("https://api.wikivibe.dev/purchase").map(|_| Value::Null)
            }
            Op::Confirm => {
                if !self.confirm() || client::current() != Some(id) {
                    return self.send_reply(req.reply(Err(Error::Cancelled)));
                }
                self.exclusive = Some(Op::Confirm);
                self.send_state(id);
                self.worker.submit(req);
                return;
            }
            _ => {
                self.worker.submit(req);
                return;
            }
        };
        self.send_reply(req.reply(result));
    }

    pub fn handle(&mut self, event: Event) -> bool {
        match event {
            Event::Quit => return false,
            Event::Open => {
                let before = client::current();
                if client::open(&self.settings.theme).is_err() {
                    self.client_error();
                } else if let Some(id) = client::current().filter(|id| Some(*id) != before) {
                    self.worker.window(id);
                }
            }
            Event::Closed(_id) => {
                if client::current().is_none() {
                    self.worker.window(0);
                }
            }
            Event::ClientError => self.client_error(),
            Event::WidgetFailed => {
                self.warn(self.tr(
                    "Не удалось показать виджет и значок в трее. Запусти WikiVibe заново.",
                    "Neither the widget nor the tray icon could be displayed. Restart WikiVibe.",
                    "无法显示小组件或托盘图标，请重新启动 WikiVibe。",
                ));
                return false;
            }
            Event::WorkerFailed => {
                self.view.reset(crate::display::Status::SignedOut);
                self.render();
                self.warn(self.tr(
                    "Не удалось запустить сетевой клиент.",
                    "Could not start networking.",
                    "无法启动网络客户端。",
                ));
            }
            Event::ToggleVisible => self.native_settings(Settings {
                visible: !self.settings.visible,
                ..self.settings.clone()
            }),
            Event::ToggleTopmost => self.native_settings(Settings {
                topmost: !self.settings.topmost,
                ..self.settings.clone()
            }),
            Event::Moved(pos) => self.native_settings(Settings {
                position: Some(pos),
                ..self.settings.clone()
            }),
            Event::ExpireSpeeds => self.show_latest(),
            Event::Display(view) => {
                if self.exclusive != Some(Op::SignOut)
                    || matches!(
                        view.status,
                        crate::display::Status::SignedOut | crate::display::Status::Storage
                    )
                {
                    self.view = view;
                    self.show_latest();
                }
            }
            Event::Reply(reply) => {
                let completed = self.exclusive == Some(reply.op);
                if completed {
                    self.exclusive = None;
                }
                self.send_reply(reply);
                if completed && let Some(id) = client::current() {
                    self.send_state(id);
                }
            }
            Event::Web(id, message) => self.web(id, &message),
        }
        true
    }

    fn client_error(&self) {
        self.warn(self.tr(
            "Окно не открылось. Проверь установку Microsoft Edge WebView2 Runtime. Виджет продолжает работать.",
            "The window could not open. Check Microsoft Edge WebView2 Runtime. The widget is still running.",
            "无法打开窗口。请检查 Microsoft Edge WebView2 运行时。小组件仍在运行。"
        ));
    }
}
