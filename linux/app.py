"""GTK 3 window and edge widget for X11 desktops."""

import os
import sys
import threading
from pathlib import Path

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, Gio, GLib, Gtk, Pango

from client import AGENTS, GATEWAYS, Api, ClientError, agent_error, run_agent, sign_in
from i18n import tr
from session import AccountSession, SecretStore
from dashboard import Dashboard
from speed_ui import SpeedPanel
import updates
import installer
from hover import Hover
from widget import WidgetSettings

RESOURCES = Path(__file__).resolve().parent
CSS = b"""
window.edge { background-color: transparent; }
.edge button {
    background-image: none; background-color: #202224; color: #f5f6f7;
    border: 1px solid #51565a; border-radius: 8px; box-shadow: none;
    padding: 5px 9px;
}
.edge button:hover { background-color: #313639; border-color: #858d92; }
.edge .brand { font-weight: bold; }
.edge .value { color: #b8e9dc; }
.account .name { font-size: 15pt; font-weight: bold; }
.account .balance { font-size: 15pt; font-weight: bold; }
"""


def label(text="", *, align=0, css=None):
    item = Gtk.Label(label=text, xalign=align)
    if css:
        item.get_style_context().add_class(css)
    return item


def icon_button(icon, tooltip, callback):
    button = Gtk.Button(image=Gtk.Image.new_from_icon_name(icon, Gtk.IconSize.BUTTON), tooltip_text=tooltip)
    button.get_accessible().set_name(tooltip)
    button.connect("clicked", callback)
    return button


def action(text, callback):
    button = Gtk.Button.new_with_label(text)
    button.connect("clicked", callback)
    return button


def row():
    return Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)


class Desktop(Gtk.Application):
    def __init__(self, api=None, store=None, home=None):
        super().__init__(application_id="dev.wikivibe.Desktop", flags=Gio.ApplicationFlags.FLAGS_NONE)
        self.api = api or Api()
        self.account = AccountSession(self.api, store or SecretStore())
        self.home = home or Path.home()
        self.busy = False
        self.restart = None
        self.cancel = None
        self.window = None
        self.keys = []
        self.confirmation_open = False

    def do_activate(self):
        if self.window is not None:
            self.show_account()
            return
        screen = Gdk.Screen.get_default()
        style = Gtk.CssProvider()
        style.load_from_data(CSS)
        Gtk.StyleContext.add_provider_for_screen(screen, style, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
        Gtk.Window.set_default_icon_from_file(str(RESOURCES / "wikivibe.png"))
        self.widget = WidgetSettings(self.home)
        self.build_edge(screen)
        self.build_account()
        self.widget.attach(self)
        self.sync()
        self.start(self.account.restore, tr("Restoring session..."))
        self.poll_timer = None
        self.window.connect('notify::visible', self.schedule_poll)
        self.schedule_poll()

    def build_edge(self, screen):
        self.edge = Gtk.ApplicationWindow(application=self, title="WikiVibe Widget")
        self.edge.get_style_context().add_class("edge")
        rgba = screen.get_rgba_visual()
        if rgba is not None and screen.is_composited():
            self.edge.set_visual(rgba)
        self.edge.set_decorated(False)
        self.edge.set_resizable(False)
        self.edge.set_keep_above(True)
        self.edge.set_skip_taskbar_hint(True)
        self.edge.set_skip_pager_hint(True)
        self.edge.set_accept_focus(False)
        self.edge.set_focus_on_map(False)
        content = row()
        content.add(Gtk.Image.new_from_pixbuf(self.logo(20)))
        self.brand = label("WikiVibe", css="brand")
        content.add(self.brand)
        self.edge_value = label("", align=1, css="value")
        self.edge_value.set_width_chars(13)
        self.edge_value.set_max_width_chars(13)
        self.edge_value.set_ellipsize(Pango.EllipsizeMode.END)
        content.add(self.edge_value)
        tooltip = tr("Open WikiVibe account")
        button = Gtk.Button(tooltip_text=tooltip)
        button.get_accessible().set_name(tooltip)
        button.set_focus_on_click(False)
        button.add(content)
        button.connect("clicked", self.toggle_account)
        self.edge.add(button)
        self.edge_button = button
        self.edge_press = None
        self.edge_dragging = False
        self.edge_position = self.widget.position
        button.add_events(Gdk.EventMask.BUTTON1_MOTION_MASK)
        button.connect('event', self.edge_event)
        self.wayland = 'Wayland' in type(screen.get_display()).__name__
        if self.wayland:
            # Wayland does not allow clients to position normal windows globally.
            self.edge.set_decorated(True)
            self.edge.set_skip_taskbar_hint(False)
            self.edge.set_accept_focus(True)
            self.edge.connect('delete-event', self.close_widget)
            self.edge.show_all()
            return
        self.edge.connect("size-allocate", self.place_edge)
        screen.connect("monitors-changed", self.place_edge)
        screen.connect("size-changed", self.place_edge)
        self.edge.show_all()
        self.place_edge()

    @staticmethod
    def logo(size):
        from gi.repository import GdkPixbuf
        return GdkPixbuf.Pixbuf.new_from_file_at_scale(str(RESOURCES / "wikivibe.png"), size, size, True)

    def edge_event(self, button, event):
        if event.type == Gdk.EventType.BUTTON_PRESS and event.get_button()[1] == 1:
            self.edge_press = (int(event.x_root), int(event.y_root), *self.edge.get_position())
            self.edge_dragging = False
            return True
        if self.edge_press is None:
            return False
        if event.type == Gdk.EventType.BUTTON_RELEASE and event.get_button()[1] == 1:
            self.edge_press = None
            if not self.edge_dragging:
                button.clicked()
            elif not self.wayland:
                self.widget.position = self.edge_position
                self.widget.save()
            return True
        if event.type != Gdk.EventType.MOTION_NOTIFY or not event.state & Gdk.ModifierType.BUTTON1_MASK:
            return False
        x, y, left, top = self.edge_press
        px, py = int(event.x_root), int(event.y_root)
        if not self.edge_dragging and not button.drag_check_threshold(x, y, px, py):
            return True
        self.edge_dragging = True
        if self.wayland:
            self.edge_press = None
            self.edge.begin_move_drag(1, px, py, event.time)
        else:
            self.edge_position = (left + px - x, top + py - y)
            self.place_edge()
        return True

    def place_edge(self, *_args):
        display = self.edge.get_display()
        monitor = (display.get_monitor_at_point(*self.edge_position) if self.edge_position else
                   display.get_primary_monitor() or display.get_monitor(0))
        if monitor is None:
            return
        work = monitor.get_workarea()
        width, height = self.edge.get_size()
        x, y = self.edge_position or (work.x + work.width - width - 12, work.y + 12)
        self.edge.move(max(work.x, min(x, work.x + work.width - width)),
                       max(work.y, min(y, work.y + work.height - height)))

    def build_account(self):
        self.window = Gtk.ApplicationWindow(application=self, title="WikiVibe")
        self.window.get_style_context().add_class("account")
        self.window.set_default_size(780, 640)
        self.window.connect("delete-event", lambda window, _event: window.hide_on_delete())
        self.account_keys = Gtk.EventControllerKey.new(self.window)
        self.account_keys.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
        self.account_keys.connect("key-pressed", self.escape)
        header = Gtk.HeaderBar(title="WikiVibe", subtitle=tr("Account"), show_close_button=True)
        header.pack_start(Gtk.Image.new_from_pixbuf(self.logo(22)))
        self.refresh_button = icon_button("view-refresh-symbolic", tr("Refresh account"), lambda _: self.reload())
        header.pack_end(self.refresh_button)
        self.quit_button = icon_button("application-exit-symbolic", tr("Quit WikiVibe"), lambda _: self.quit_desktop())
        header.pack_end(self.quit_button)
        self.window.set_titlebar(header)

        body = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10, margin=16)
        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        self.window.add(outer)
        pages = Gtk.Notebook(scrollable=True)
        outer.pack_start(pages, True, True, 0)
        pages.append_page(body, label(tr('Account')))
        self.dashboard = Dashboard(self)
        pages.append_page(self.dashboard, label(tr('Statistics')))
        self.hover = Hover(self)
        speeds = SpeedPanel(self.home, self.hover.set_speed)
        pages.append_page(speeds, label(tr('Model speed')))
        appearance = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER)
        appearance.add(self.dashboard.settings)
        pages.append_page(appearance, label(tr('Appearance')))
        updates.install(self, header)
        account_row = row()
        self.name = label(tr("Signed out"), css="name")
        self.name.set_ellipsize(Pango.EllipsizeMode.END)
        account_row.pack_start(self.name, True, True, 0)
        self.auth_button = action(tr("Sign in"), self.auth_action)
        account_row.pack_end(self.auth_button, False, False, 0)
        body.pack_start(account_row, False, False, 0)
        self.balance = label(tr("Balance unavailable"), css="balance")
        body.pack_start(self.balance, False, False, 0)
        self.extra = label()
        body.pack_start(self.extra, False, False, 0)
        body.pack_start(Gtk.Separator(), False, False, 0)

        controls = Gtk.Grid(column_spacing=10, row_spacing=7, column_homogeneous=False)
        self.key = Gtk.ComboBoxText()
        self.key.set_hexpand(True)
        for cell in self.key.get_cells():
            cell.set_property("ellipsize", Pango.EllipsizeMode.END)
        self.gateway = Gtk.ComboBoxText()
        for i, url in enumerate(GATEWAYS):
            self.gateway.append(str(i), url)
        self.gateway.set_active(0)
        for i, (title, combo) in enumerate(((tr("API key"), self.key), (tr("Gateway"), self.gateway))):
            col_label = label(title)
            col_label.set_mnemonic_widget(combo)
            controls.attach(col_label, 0, i, 1, 1)
            controls.attach(combo, 1, i, 1, 1)
            combo.connect("changed", self.selection_changed)
        self.load_keys = action(tr("Load keys"), self.load_account_keys)
        controls.attach(self.load_keys, 2, 0, 1, 1)
        body.pack_start(controls, False, False, 0)

        self.catalog = Gtk.ListStore(str)
        tree = Gtk.TreeView(model=self.catalog, headers_visible=True, search_column=0)
        tree.append_column(Gtk.TreeViewColumn(tr("Available models"), Gtk.CellRendererText(ellipsize=Pango.EllipsizeMode.END), text=0))
        scroll = Gtk.ScrolledWindow(shadow_type=Gtk.ShadowType.IN, min_content_height=90)
        scroll.add(tree)
        body.pack_start(scroll, True, True, 0)

        self.agent_checks = {}
        agents = Gtk.Grid(column_spacing=10, row_spacing=3, column_homogeneous=True)
        for index, (identifier, name) in enumerate(AGENTS.items()):
            check = Gtk.CheckButton.new_with_label(name)
            agents.attach(check, index % 4, index // 4, 1, 1)
            self.agent_checks[identifier] = check
            check.connect("toggled", lambda _: self.sync_controls())
        body.pack_start(agents, False, False, 0)
        buttons = row()
        self.model_button = action(tr("Load models"), self.load_models)
        self.preview_button = action(tr("Preview setup"), lambda _: self.preview_agents(False))
        self.preview_button.get_style_context().add_class("wv-primary")
        self.restore_button = action(tr("Preview restore"), lambda _: self.preview_agents(True))
        for button in (self.model_button, self.preview_button, self.restore_button):
            buttons.pack_start(button, False, False, 0)
        self.install_button = installer.install_controls(self, buttons)
        body.pack_start(buttons, False, False, 0)
        self.compatibility = label()
        self.compatibility.set_line_wrap(True)
        self.compatibility.set_max_width_chars(70)
        self.compatibility.set_no_show_all(True)
        body.pack_start(self.compatibility, False, False, 0)
        self.status = label()
        self.status.set_line_wrap(True)
        self.status.set_max_width_chars(70)
        outer.pack_start(self.status, False, False, 0)

    def toggle_account(self, _button):
        native = self.window.get_window()
        if self.window.get_visible() and native and not (native.get_state() & Gdk.WindowState.ICONIFIED):
            self.window.hide()
        else:
            self.window.deiconify()
            self.show_account()

    def show_account(self, *_args):
        self.window.show_all()
        self.window.present()

    def escape(self, _controller, keyval, _keycode, _state):
        if keyval != Gdk.KEY_Escape:
            return False
        self.window.hide()
        return True

    def close_widget(self, *_):
        self.quit_desktop()
        return True

    def quit_desktop(self):
        if self.cancel is not None:
            self.cancel.set()
        if not self.busy or self.cancel is not None:
            self.quit()

    def start(self, work, status, done=None, cancel=None, quiet=False):
        if self.busy:
            return
        self.busy, self.cancel = True, cancel
        if not quiet:
            self.status.set_text(status)
        self.sync_controls()

        def worker():
            try:
                result, error = work(), None
            except ClientError as exc:
                result, error = None, str(exc)
            except Exception:
                result, error = None, tr("WikiVibe could not complete the operation.")
            GLib.idle_add(self.finished, result, error, done, cancel, quiet)

        threading.Thread(target=worker, daemon=True).start()

    def finished(self, result, error, done, cancel, quiet):
        self.busy, self.cancel = False, None
        self.sync()
        if cancel is not None and cancel.is_set():
            self.status.set_text(tr("Sign-in cancelled."))
        elif error:
            self.status.set_text(error)
        else:
            if not quiet:
                self.status.set_text("")
            if done is not None:
                done(result)
        if not self.busy:
            self.hover.sync()
        return False

    def sync(self):
        account, wallet = self.account.name, self.account.wallet
        self.name.set_text(account or (tr("Session not verified") if self.account.current else tr("Signed out")))
        if wallet is not None:
            amount = wallet.amount(wallet.regular)
            self.balance.set_text(tr("Balance: {amount}", amount=amount))
            details = []
            if wallet.bonus is not None:
                details.append(tr("Bonus: {amount}", amount=wallet.amount(wallet.bonus)))
            if wallet.frozen not in (None, 0):
                details.append(tr("Frozen: {amount}", amount=wallet.amount(wallet.frozen)))
            self.extra.set_text("  |  ".join(details))
            self.edge_value.set_text(amount)
        else:
            self.balance.set_text(tr("Balance unavailable"))
            self.extra.set_text("")
            self.edge_value.set_text(tr("Unavailable") if self.account.current else tr("Signed out"))
        if account is None:
            self.dashboard.clear()
            if self.keys:
                self.fill_keys([])
        self.sync_controls()

    def selected_key(self):
        active = self.key.get_active()
        return self.keys[active] if 0 <= active < len(self.keys) else None

    def selected_agents(self):
        return [agent for agent, check in self.agent_checks.items() if check.get_active()]

    def sync_controls(self):
        ready = not self.busy
        key, agents = self.selected_key(), self.selected_agents()
        self.auth_button.set_label(tr("Cancel") if self.cancel is not None else
                                   (tr("Sign out") if self.account.current else tr("Sign in")))
        self.auth_button.set_sensitive(ready or self.cancel is not None and not self.cancel.is_set())
        self.quit_button.set_sensitive(ready or self.cancel is not None)
        self.refresh_button.set_sensitive(ready)
        self.install_button.set_sensitive(ready)
        self.load_keys.set_sensitive(ready and self.account.name is not None)
        self.dashboard.set_sensitive(ready and self.account.name is not None)
        self.key.set_sensitive(ready and bool(self.keys))
        self.gateway.set_sensitive(ready)
        for check in self.agent_checks.values():
            check.set_sensitive(ready)
        self.model_button.set_sensitive(ready and key is not None)
        unsupported = [AGENTS[a] for a in agents if key is not None and not key.supports(a)]
        if self.keys and key is None:
            self.compatibility.set_text(tr("The previous key is unavailable. Select another key."))
        elif unsupported:
            self.compatibility.set_text(tr("This key does not support: {agents}.", agents=", ".join(unsupported)))
        self.compatibility.set_visible(bool(unsupported) or (bool(self.keys) and key is None))
        self.preview_button.set_sensitive(ready and key is not None and bool(agents) and not unsupported)
        self.restore_button.set_sensitive(ready and bool(agents))

    def reload(self, quiet=False):
        work = self.account.refresh_view if self.account.current else self.account.restore
        self.start(work, tr("Refreshing account..."), done=self.dashboard.schedule, quiet=quiet)

    def schedule_poll(self, *_):
        if self.poll_timer is not None:
            GLib.source_remove(self.poll_timer)
        interval = 15 if self.window.get_visible() else 60
        self.poll_timer = GLib.timeout_add_seconds(interval, self.poll)

    def poll(self):
        if not self.busy and not self.confirmation_open and self.account.current:
            self.reload(quiet=True)
        return True

    @staticmethod
    def open_browser(url):
        try:
            if Gio.AppInfo.launch_default_for_uri(url, None):
                return
        except GLib.Error:
            pass
        raise ClientError(tr("Could not open the default browser."))

    def auth_action(self, _button):
        if self.cancel is not None:
            self.cancel.set()
            self.sync_controls()
        elif self.account.current:
            self.hover.clear()
            self.start(self.account.sign_out, tr("Signing out..."))
        else:
            cancelled = threading.Event()
            self.start(lambda: sign_in(self.api, self.open_browser, cancelled), tr("Waiting for browser sign-in..."),
                       lambda session: self.start(lambda: self.account.accept(session), tr("Saving session...")), cancel=cancelled)

    def selection_changed(self, *_args):
        self.fill_catalog([])
        self.sync_controls()

    def fill_keys(self, keys):
        self.dashboard.fill_keys(keys)
        self.key.remove_all()
        self.keys = keys
        for key in keys:
            scope = tr("Team") if key.scope == "team" else tr("Personal")
            self.key.append(f"{key.scope}:{key.id}", f"{scope} · {key.name}")
        self.sync_controls()

    def load_account_keys(self, _button):
        # Never leave a stale key or its models usable after a failed reload.
        previous = self.key.get_active_id()
        self.fill_keys([])

        def done(result):
            keys, warning = result
            self.fill_keys(keys)
            if not keys:
                self.status.set_text(warning or tr("No usable API keys on this account."))
                return
            if previous is None:
                self.key.set_active(0)
            else:
                # If absent, require a choice rather than switching credentials silently.
                self.key.set_active_id(previous)
            self.status.set_text(warning)

        self.start(self.account.load_keys, tr("Loading API keys..."), done)

    def fill_catalog(self, models):
        self.catalog.clear()
        for model in models:
            self.catalog.append([model["id"]])

    def load_models(self, _button):
        key, gateway = self.selected_key(), GATEWAYS[self.gateway.get_active()]
        self.fill_catalog([])
        self.start(lambda: self.api.models(gateway, key), tr("Loading models..."), self.fill_catalog)

    def preview_agents(self, restore):
        agent_ids = self.selected_agents()
        key, gateway = self.selected_key(), GATEWAYS[self.gateway.get_active()]
        request = {"operation": "previewRestore" if restore else "preview", "agentIds": agent_ids}

        def work():
            models = None
            if not restore:
                models = self.api.models(gateway, key)
                request["value"] = {"apiKey": key.secret, "baseUrl": gateway, "models": models, "protocols": key.protocols}
            return run_agent(RESOURCES, self.home, request), models

        def done(result):
            report, models = result
            if models is not None:
                self.fill_catalog(models)
            self.confirm_agents(request, report, restore)

        self.start(work, tr("Checking agent configurations..."), done)

    def report_lines(self, report):
        for change in report.get("changes") or []:
            title = AGENTS.get(change["agentId"], tr("Agent"))
            target = Path(change["path"])
            path = "~/" + str(target.relative_to(self.home)) if target.is_relative_to(self.home) else target.name
            yield f"{title}: {path}"
            if change.get("secretOnDisk"):
                yield "  " + tr("This file may contain an API key after the change.")
        for catalog in report.get("catalogs") or []:
            agent = AGENTS.get(catalog["agentId"], tr("Agent"))
            for field, title in (("added", tr("Added")), ("removed", tr("Removed")), ("changed", tr("Changed")),
                                 ("staleSelections", tr("Missing selections"))):
                for value in catalog.get(field) or []:
                    yield f"  {agent} / {title}: {value}"
        for failure in report.get("failures") or []:
            yield self.failure_text(failure)

    @staticmethod
    def failure_text(failure):
        agent = AGENTS.get(failure["agentId"], tr("Agent"))
        return f"{agent}: {agent_error(failure['error'])}"

    def confirm_agents(self, request, report, restore):
        dialog = Gtk.Dialog(title=tr("Review configuration changes"), transient_for=self.window, modal=True)
        self.confirmation_open = True
        dialog.connect("destroy", lambda _: setattr(self, "confirmation_open", False))
        dialog.set_default_size(550, 310)
        dialog.add_button(tr("Cancel"), Gtk.ResponseType.CANCEL)
        confirm = dialog.add_button(tr("Restore") if restore else tr("Apply"), Gtk.ResponseType.ACCEPT)
        can_apply = bool(report.get("changes") and report.get("fingerprint"))
        confirm.set_sensitive(can_apply)
        dialog.set_default_response(Gtk.ResponseType.CANCEL)
        text = Gtk.TextView(editable=False, cursor_visible=False, wrap_mode=Gtk.WrapMode.WORD_CHAR,
                            left_margin=12, right_margin=12, top_margin=10, bottom_margin=10)
        text.get_buffer().set_text("\n".join(self.report_lines(report)) or tr("No changes to apply."))
        scroll = Gtk.ScrolledWindow(shadow_type=Gtk.ShadowType.IN)
        scroll.add(text)
        dialog.get_content_area().pack_start(scroll, True, True, 0)

        def respond(widget, response):
            widget.destroy()
            if response != Gtk.ResponseType.ACCEPT or not can_apply:
                return
            updated = dict(request, operation="restore" if restore else "apply", fingerprint=report["fingerprint"])
            self.start(lambda: run_agent(RESOURCES, self.home, updated), tr("Updating agent configurations..."), self.applied)

        dialog.connect("response", respond)
        dialog.show_all()

    def applied(self, report):
        changed, failures = report.get("changes") or [], report.get("failures") or []
        msg = tr("Configuration files updated: {count}.", count=len(changed))
        for failure in failures:
            msg += "\n" + self.failure_text(failure)
        self.status.set_text(msg)


if __name__ == "__main__":
    desktop = Desktop()
    result = desktop.run(sys.argv)
    # Release the single-instance D-Bus name before starting the new build.
    if desktop.restart:
        args = [desktop.restart]
        if os.environ.get('APPIMAGE') and not os.path.ismount(os.environ.get('APPDIR', '')):
            args.append('--appimage-extract-and-run')
        os.execv(desktop.restart, args)
    sys.exit(result)
