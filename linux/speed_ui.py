"""GTK 3 public model selection and compact balance-widget hover summary."""

import threading
import time
from pathlib import Path
from typing import Callable

import gi

gi.require_version("Gtk", "3.0")
from gi.repository import GLib, Gtk, Pango

from client import ClientError
from i18n import tr
from speed import SpeedStore


class SpeedPanel(Gtk.Box):
    def __init__(self, home: Path, on_summary: Callable[[str], None]):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        self.on_summary = on_summary
        self.store = SpeedStore(home, self._submit, self._render)
        self._closed = False
        self._timers = []
        self._summary = ""
        self.connect("destroy", self._stop)

        header = Gtk.Box(spacing=8)
        self.toggle = Gtk.CheckButton.new_with_label(tr("Show public model speed on hover"))
        self.toggle.set_active(self.store.enabled)
        self.toggle.connect("toggled", self._toggle)
        header.pack_start(self.toggle, True, True, 0)
        self.refresh = Gtk.Button.new_with_label(tr("Refresh catalog"))
        self.refresh.connect("clicked", lambda _: self.store.refresh(force_catalog=True))
        header.pack_end(self.refresh, False, False, 0)
        self.pack_start(header, False, False, 0)

        info = Gtk.Label(xalign=0, wrap=True, max_width_chars=65)
        info.set_text(tr("24-hour gateway averages, not your requests. Speed includes the wait for the first token (TTFT). Only selected models are checked every 5 minutes. No API key is used."))
        info.get_style_context().add_class("dim-label")
        self.pack_start(info, False, False, 0)
        self.rows = Gtk.ListStore(bool, str, str, str, str)
        tree = Gtk.TreeView(model=self.rows, headers_visible=False, search_column=2, tooltip_column=4)
        check = Gtk.CellRendererToggle()
        check.connect("toggled", self._select)
        tree.append_column(Gtk.TreeViewColumn("", check, active=0))
        name = Gtk.TreeViewColumn(tr("Public model"), Gtk.CellRendererText(ellipsize=Pango.EllipsizeMode.END), text=2)
        name.set_expand(True)
        tree.append_column(name)
        tree.append_column(Gtk.TreeViewColumn(tr("Model speed"), Gtk.CellRendererText(xalign=1), text=3))
        self.scroll = Gtk.ScrolledWindow(shadow_type=Gtk.ShadowType.IN, min_content_height=120, no_show_all=True)
        self.scroll.add(tree)
        tree.show()
        self.pack_start(self.scroll, True, True, 0)
        self.status = Gtk.Label(xalign=0, wrap=True, max_width_chars=65, no_show_all=True)
        self.pack_start(self.status, False, False, 0)
        self._schedule()
        self.store.refresh()

    def _toggle(self, button):
        self.store.set_enabled(button.get_active())
        self._schedule()

    def _select(self, _cell, path):
        row = self.rows[path]
        self.store.set_selected(row[1], not row[0])

    def _schedule(self):
        self._cancel_timers()
        if self.store.enabled:
            self._timers.append(GLib.timeout_add_seconds(300, self._poll))
            self._timers.append(GLib.timeout_add_seconds(60, self._age))

    def _poll(self):
        self.store.refresh()
        return GLib.SOURCE_CONTINUE

    def _age(self):
        self._render()
        return GLib.SOURCE_CONTINUE

    def _stop(self, _widget):
        self._closed = True
        self._cancel_timers()

    def _cancel_timers(self):
        for timer in self._timers:
            GLib.source_remove(timer)
        self._timers.clear()

    def _submit(self, operation, done):
        def finish(result):
            if not self._closed:
                done(result)
            return GLib.SOURCE_REMOVE

        def run():
            try:
                result = operation()
            except ClientError:
                result = None
            GLib.idle_add(finish, result)

        threading.Thread(target=run, daemon=True).start()

    def _render(self):
        store = self.store
        now = time.time()
        self.refresh.set_sensitive(store.enabled and not store.busy)
        self.scroll.set_visible(store.enabled)
        messages = []
        if store.save_failed:
            messages.append(tr("Could not save model speed settings. Changes apply only until restart."))
        if store.enabled:
            if store.catalog_failed:
                messages.append(tr("Could not load the public model catalog."))
            elif store.busy:
                messages.append(tr("Updating model speed…"))
            elif not store.models:
                messages.append(tr("The public model catalog is empty."))
            elif not store.selected:
                messages.append(tr("Select models to show on hover."))
            self._render_rows(now)
        self.status.set_text("\n".join(messages))
        self.status.set_visible(bool(messages))
        summary = store.summary(now)
        if self._summary != summary:
            self._summary = summary
            self.on_summary(summary)

    def _render_rows(self, now):
        store = self.store
        keys = list(store.models)
        if not store.catalog_failed and (store.models or not store.busy):
            keys.extend(key for key in store.selected if key not in store.models)
        if keys != [row[1] for row in self.rows]:
            self.rows.clear()
            for key in keys:
                self.rows.append((False, key, "", "", GLib.markup_escape_text(key)))
        for row in self.rows:
            key = row[1]
            selected = key in store.selected
            if key not in store.models:
                value = tr("Not in catalog · uncheck to remove")
            else:
                value = store.measurement(key, now) if selected else ""
            name = store.models.get(key, key)
            if row[0] != selected or row[2] != name or row[3] != value:
                self.rows.set(row.iter, 0, selected, 2, name, 3, value)
