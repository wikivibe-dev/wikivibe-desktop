"""Edge preferences and optional GTK 3 notification area integration."""
import json
from pathlib import Path
from tempfile import NamedTemporaryFile

from i18n import tr


class WidgetSettings:
    sizes = (85, 100, 125, 150)

    def __init__(self, home):
        self.path = home / '.config/wikivibe/widget.json'
        try:
            data = json.loads(self.path.read_text(encoding='utf-8'))
        except (OSError, ValueError):
            data = {}
        if not isinstance(data, dict):
            data = {}
        self.visible = data.get('visible') is not False
        self.size = data.get('size') if data.get('size') in self.sizes else 100
        point = data.get('position')
        self.position = None
        if isinstance(point, list) and len(point) == 2 and all(type(v) is int and abs(v) < 2**30 for v in point):
            self.position = tuple(point)

    def save(self):
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            with NamedTemporaryFile('w', dir=self.path.parent, delete=False) as out:
                json.dump(dict(position=self.position, visible=self.visible, size=self.size), out)
            Path(out.name).replace(self.path)
        except OSError:
            self.desktop.status.set_text(tr('Could not save settings.'))

    def attach(self, desktop):
        from gi.repository import Gtk
        self.desktop = desktop
        line = Gtk.Box(spacing=8)
        desktop.dashboard.settings.pack_start(line, False, False, 0)
        self.toggle = Gtk.CheckButton.new_with_label(tr('Show widget'))
        line.add(self.toggle)
        line.add(Gtk.Label(label=tr('Widget size')))
        sizes = Gtk.ComboBoxText()
        for size in self.sizes:
            sizes.append_text(f'{size}%')
        sizes.set_active(self.sizes.index(self.size))
        sizes.connect('changed', self.resize)
        line.add(sizes)
        self.style = Gtk.CssProvider()
        desktop.edge_button.get_style_context().add_provider(self.style, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 1)
        self.apply_size()
        self.menu = Gtk.Menu()
        for title, callback in [('Open WikiVibe account', desktop.show_account),
                                ('Show widget', lambda _: self.toggle.set_active(True)),
                                ('Quit WikiVibe', lambda _: desktop.quit_desktop())]:
            item = Gtk.MenuItem.new_with_label(tr(title))
            item.connect('activate', callback)
            self.menu.append(item)
        self.menu.show_all()
        self.tray = Gtk.StatusIcon.new_from_pixbuf(desktop.logo(24))
        self.tray.set_title('WikiVibe')
        self.tray.connect('activate', desktop.show_account)
        self.tray.connect('popup-menu', lambda icon, button, time: self.menu.popup(
            None, None, Gtk.StatusIcon.position_menu, icon, button, time))
        self.tray.connect('notify::embedded', self.apply_visibility)
        self.toggle.connect('toggled', self.change_visibility)
        self.apply_visibility()

    def apply_visibility(self, *_):
        available = self.tray.is_embedded()
        self.toggle.set_sensitive(available)
        self.toggle.set_tooltip_text(None if available else tr('Requires a system tray'))
        show = self.visible or not available
        self.toggle.set_active(show)
        self.desktop.edge.set_visible(show)

    def change_visibility(self, toggle):
        if toggle.get_sensitive() and self.visible != toggle.get_active():
            self.visible = toggle.get_active()
            self.desktop.edge.set_visible(self.visible)
            self.save()

    def resize(self, combo):
        self.size = self.sizes[combo.get_active()]
        self.apply_size()
        self.save()

    def apply_size(self):
        self.style.load_from_data(f'button {{ font-size: {self.size}%; padding: {round(self.size / 20)}px 9px; }}'.encode())
