//! Single owner of the desktop session, report requests and preview tickets.
//! No WebView/COM objects on the worker. A closed window invalidates its requests.
use chrono::Utc;
use serde_json::Value;
use std::{
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicU64, Ordering},
        mpsc::{self, Receiver, RecvTimeoutError, Sender},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

use crate::{
    Event,
    account::Account,
    agents::Agents,
    api::{Api, Error, Result},
    data,
    display::{Display, Status},
    emit,
    ipc::{Op, Reply, Request},
    market::Market,
    settings::Settings,
};

enum Job {
    Window,
    Settings(Settings),
    Request(Request, Option<Arc<AtomicBool>>),
    Stop,
}

#[derive(Default)]
struct Control {
    window: AtomicU64,
    stop: AtomicBool,
}

impl Control {
    fn current(&self) -> u64 {
        self.window.load(Ordering::Acquire)
    }
}

pub struct Worker {
    jobs: Sender<Job>,
    control: Arc<Control>,
    login: Option<Arc<AtomicBool>>,
    handle: Option<JoinHandle<()>>,
}

impl Worker {
    pub fn start(settings: Settings) -> Self {
        let (jobs, rx) = mpsc::channel();
        let control = Arc::new(Control::default());
        let signals = control.clone();
        let handle = thread::spawn(move || {
            let Ok(api) = Api::new() else {
                emit(Event::WorkerFailed);
                return;
            };
            Service::new(api, settings, signals).run(rx);
        });
        Worker {
            jobs,
            control,
            login: None,
            handle: Some(handle),
        }
    }

    pub fn window(&mut self, id: u64) {
        self.cancel();
        self.control.window.store(id, Ordering::Release);
        let _ = self.jobs.send(Job::Window);
    }

    pub fn settings(&self, settings: &Settings) {
        let _ = self.jobs.send(Job::Settings(settings.clone()));
    }

    pub fn cancel(&mut self) {
        if let Some(login) = self.login.take() {
            login.store(true, Ordering::Release);
        }
    }

    pub fn submit(&mut self, request: Request) {
        let login = if request.op == Op::SignIn {
            self.cancel();
            let token = Arc::new(AtomicBool::new(false));
            self.login = Some(token.clone());
            Some(token)
        } else {
            None
        };
        if let Err(mpsc::SendError(Job::Request(req, _))) =
            self.jobs.send(Job::Request(request, login))
        {
            emit(Event::Reply(req.reply(Err(Error::Unavailable))));
        }
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        self.cancel();
        self.control.stop.store(true, Ordering::Release);
        let _ = self.jobs.send(Job::Stop);
        // Never tear down the process during a token rotation or confirmed write.
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

struct Service {
    api: Api,
    control: Arc<Control>,
    account: Account,
    display: Display,
    settings: Settings,
    agents: Agents,
    market: Market,
    last_attempt: Option<Instant>,
    needs_dashboard: bool,
    poll: Option<Instant>,
}

impl Service {
    fn new(api: Api, settings: Settings, control: Arc<Control>) -> Self {
        let mut market = Market::default();
        market.select(&settings.models);
        let mut display = Display::default();
        let account = match Account::restore() {
            Ok(account) => {
                if !account.is_signed_in() {
                    display.reset(Status::SignedOut);
                }
                account
            }
            Err(_) => {
                display.reset(Status::Storage);
                Account::signed_out()
            }
        };
        let poll = account.is_signed_in().then(Instant::now);
        Self {
            api,
            control,
            account,
            display,
            settings,
            agents: Agents::default(),
            market,
            last_attempt: None,
            needs_dashboard: false,
            poll,
        }
    }

    fn publish(&self) {
        emit(Event::Display(self.display.clone()));
    }

    fn schedule(&mut self) {
        let open = self.control.current() != 0;
        let seconds = if open { 15 } else { 60 };
        self.poll = self.account.is_signed_in().then(|| {
            self.last_attempt
                .filter(|_| !(open && self.needs_dashboard))
                .map_or_else(Instant::now, |last| last + Duration::from_secs(seconds))
        });
    }

    fn run(mut self, rx: Receiver<Job>) {
        self.publish();
        loop {
            let due = self.poll.into_iter().chain(self.market.due()).min();
            let job = match due {
                Some(t) => rx.recv_timeout(t.saturating_duration_since(Instant::now())),
                None => rx.recv().map_err(|_| RecvTimeoutError::Disconnected),
            };
            match job {
                Ok(Job::Stop) | Err(RecvTimeoutError::Disconnected) => return,
                Ok(Job::Window) => {
                    self.agents = Agents::default();
                    self.schedule();
                }
                Ok(Job::Settings(next)) => {
                    if self.settings.models != next.models {
                        self.market.select(&next.models);
                        self.display
                            .speeds
                            .retain(|row| next.models.iter().any(|id| row["id"] == *id));
                        self.publish();
                    }
                    if self.settings.metric != next.metric && self.account.is_signed_in() {
                        self.poll = Some(Instant::now());
                    }
                    self.settings = next;
                }
                Ok(Job::Request(req, cancel)) => {
                    // A logout explicitly requested before X must still remove the local session.
                    if req.op != Op::SignOut
                        && (req.id != self.control.current()
                            || self.control.stop.load(Ordering::Acquire))
                    {
                        // Release the native confirmation guard even if the initiating
                        // window closed while another job was running.
                        if req.op == Op::Confirm {
                            emit(Event::Reply(req.reply(Err(Error::Cancelled))));
                        }
                        continue;
                    }
                    let result = self.request(&req, cancel.as_deref());
                    if self.account.is_signed_in() && self.poll.is_none() {
                        self.schedule();
                    }
                    if !self.account.is_signed_in()
                        && matches!(self.display.status, Status::SignedIn | Status::Stale)
                    {
                        self.forget(if matches!(result, Err(Error::Storage)) {
                            Status::Storage
                        } else {
                            Status::Expired
                        });
                    }
                    emit(Event::Reply(req.reply(result)));
                }
                Err(RecvTimeoutError::Timeout) => {
                    if self.control.stop.load(Ordering::Acquire) {
                        continue;
                    }
                    if self.poll.is_some_and(|t| t <= Instant::now()) {
                        // A window opened during the refresh must not inherit its error.
                        let id = self.control.current();
                        if let Err(e) = self.refresh() {
                            emit(Event::Reply(Reply::refresh_error(id, e)));
                        }
                    } else {
                        self.market.refresh(
                            &self.api,
                            &self.settings.models,
                            &mut self.display.speeds,
                        );
                        self.publish();
                    }
                }
            }
        }
    }

    fn forget(&mut self, status: Status) {
        self.agents = Agents::default();
        self.display.reset(status);
        self.last_attempt = None;
        self.poll = None;
        self.publish();
    }

    fn refresh(&mut self) -> Result<Value> {
        if !self.account.is_signed_in() {
            return Err(Error::Unauthorized);
        }
        let open = self.control.current() != 0;
        let result = self.account.authorized(&self.api, |token| {
            data::snapshot(&self.api, token, &self.settings.metric, open)
        });
        self.needs_dashboard = !open && self.settings.metric != "today" && result.is_ok();
        self.last_attempt = Some(Instant::now());
        self.schedule();
        match result {
            Ok(snapshot) => {
                self.display.status = Status::SignedIn;
                self.display.account = snapshot;
                self.display.updated_at = Some(Utc::now().timestamp());
                self.display.metric.clone_from(&self.settings.metric);
                self.publish();
                Ok(Value::Null)
            }
            Err(e) => {
                if !self.account.is_signed_in() {
                    self.forget(if e == Error::Storage {
                        Status::Storage
                    } else {
                        Status::Expired
                    });
                } else {
                    self.display.status = Status::Stale;
                    self.publish();
                }
                Err(e)
            }
        }
    }

    fn request(&mut self, req: &Request, cancel: Option<&AtomicBool>) -> Result<Value> {
        let body = &req.body;
        match req.op {
            Op::Catalog => self.market.catalog(&self.api).cloned(),
            Op::Refresh => self.refresh(),
            Op::SignIn => {
                let cancel = cancel.ok_or(Error::Invalid)?;
                if self.account.is_signed_in() || cancel.load(Ordering::Acquire) {
                    return Err(Error::Cancelled);
                }
                self.display.reset(Status::SigningIn);
                self.publish();
                if let Err(e) = self.account.sign_in(&self.api, cancel) {
                    self.forget(if e == Error::Storage {
                        Status::Storage
                    } else {
                        Status::SignedOut
                    });
                    return Err(e);
                }
                // The exchange is committed. End the cancellable phase now; the
                // normal poll loop fetches the first snapshot independently.
                self.display.reset(Status::SignedIn);
                self.publish();
                Ok(Value::Null)
            }
            Op::SignOut => {
                self.forget(Status::SignedOut);
                let result = self.account.sign_out(&self.api);
                if matches!(result, Err(Error::Storage)) {
                    self.forget(Status::Storage);
                }
                result.map(|_| Value::Null)
            }
            Op::Report => {
                let from = body["from"].as_str().ok_or(Error::Invalid)?;
                let to = body["to"].as_str().ok_or(Error::Invalid)?;
                let key = match &body["keyId"] {
                    Value::Null => None,
                    x => Some(x.as_i64().ok_or(Error::Invalid)?),
                };
                self.account.authorized(&self.api, |token| {
                    data::report(&self.api, token, from, to, key)
                })
            }
            Op::Keys | Op::Models | Op::Preview | Op::PreviewRestore | Op::Confirm => {
                self.account.authorized(&self.api, |token| {
                    if req.id != self.control.current() {
                        return Err(Error::Cancelled);
                    }
                    self.agents.handle(&self.api, token, body)
                })
            }
            _ => Err(Error::Invalid),
        }
    }
}
