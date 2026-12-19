"""Run from the extracted package under Xvfb; no keyring or network access."""
import os
import tempfile
import time
from pathlib import Path
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

from app import Desktop, GLib, Gdk, Gtk
from i18n import tr
import updates
from client import Api, Session, Wallet


class Store:
    def is_blocked(self):
        return False

    def load(self):
        return Session('fixture-access', 'fixture-refresh', time.time() + 3600)


class Panel(Api):
    def account(self, session):
        return 'Fixture'

    def wallet(self, session):
        return Wallet(1, None, None, 'USD', '$')

    def panel(self, path, **kwargs):
        if path.startswith('usage/'):
            return {'total_requests': 17, 'total_actual_cost': 2.5}
        scope = parse_qs(urlsplit(path).query)['scope'][0]
        items = []
        if scope == 'team':
            items.append(dict(id=42, name='Engineering', key='fixture-team', status='active'))
        return dict(pages=1, items=items)


def smoke_update_button(desktop, context, image):
    menu = next(item for item in desktop.window.get_titlebar().get_children()
                if isinstance(item, Gtk.MenuButton) and item.get_label() == tr("Updates"))
    buttons = {item.get_label(): item for item in menu.get_popover().get_child().get_children()
               if isinstance(item, Gtk.Button)}
    check, upgrade = buttons[tr("Check for updates")], buttons[tr("Update and restart")]
    assert not upgrade.get_visible()
    with patch.object(updates, 'latest_linux_release', return_value='99.0.0'), \
            patch.object(updates, '_download') as download:
        check.clicked()
        while not check.get_sensitive():
            context.iteration(True)
        assert upgrade.get_visible()
        download.assert_not_called()
        # A manual install after startup must win over the stale update offer.
        replacement = image.with_name('replacement')
        replacement.write_bytes(b'manual install')
        replacement.replace(image)
        upgrade.clicked()
        while desktop.busy:
            context.iteration(True)
        download.assert_not_called()
        assert image.read_bytes() == b'manual install'
        assert desktop.restart is None and desktop.account.name == 'Fixture'
        assert check.get_sensitive() and upgrade.get_sensitive()
        assert desktop.status.get_text() == tr("The AppImage moved or changed. Reopen WikiVibe from the current file.")


with tempfile.TemporaryDirectory() as home:
    desktop = Desktop(api=Panel(), store=Store(), home=Path(home))
    desktop.register(None)
    image = Path(home) / 'WikiVibe.AppImage'
    image.write_bytes(b'old')
    with patch.dict(os.environ, APPDIR=str(Path(updates.__file__).resolve().parent), APPIMAGE=str(image)):
        desktop.activate()
    desktop.show_account()
    context = GLib.MainContext.default()
    while desktop.busy:
        context.iteration(True)
    smoke_update_button(desktop, context, image)
    assert desktop.load_keys.get_sensitive(), desktop.status.get_text()
    assert desktop.install_button.get_sensitive()
    assert desktop.edge.get_visible()
    desktop.hover.set_speed('Test model · 12 TPS')
    desktop.hover._show()
    # Wait for the compositor to configure and draw the popup before dismissal.
    clock = desktop.hover.card.get_frame_clock()
    frames = []
    handler = clock.connect('after-paint', lambda *_: frames.append(True))
    desktop.hover.card.queue_draw()
    while not frames:
        context.iteration(True)
    clock.disconnect(handler)
    assert desktop.hover.card.get_mapped()
    desktop.hover._hide()
    assert not desktop.hover.card.get_visible()
    desktop.load_keys.clicked()
    while desktop.busy:
        context.iteration(True)
    assert desktop.selected_key() and desktop.selected_key().id == 42, desktop.status.get_text()
    assert 'Engineering' in desktop.key.get_active_text()
    assert 'fixture-team' not in desktop.key.get_active_text()
    assert desktop.model_button.get_sensitive()

    dashboard = desktop.dashboard
    from i18n import preference
    for code in ('ru', 'en', 'zh', 'auto'):
        dashboard.language.set_active_id(code)
        assert preference(desktop.home) == code
    dashboard.get_parent().set_current_page(1)
    def pointer(kind, x):
        event = Gdk.Event.new(kind)
        event.x_root, event.y_root = x, 80
        if kind == Gdk.EventType.MOTION_NOTIFY:
            event.state = Gdk.ModifierType.BUTTON1_MASK
        else:
            event.button = 1
        assert desktop.edge_button.emit('event', event)

    if not desktop.wayland:
        left, top = desktop.edge.get_position()
        pointer(Gdk.EventType.BUTTON_PRESS, 150)
        pointer(Gdk.EventType.MOTION_NOTIFY, 50)
        pointer(Gdk.EventType.BUTTON_RELEASE, 50)
        assert desktop.window.get_visible() and desktop.edge_position == (left - 100, top)
    pointer(Gdk.EventType.BUTTON_PRESS, 50)
    pointer(Gdk.EventType.BUTTON_RELEASE, 50)
    assert not desktop.window.get_visible() and desktop.edge.get_visible()
    desktop.edge_button.clicked()
    assert desktop.window.get_visible() and dashboard.get_parent().get_current_page() == 1
    dashboard.key.set_active_id('42')
    while dashboard.pending or desktop.busy:
        context.iteration(True)
    assert dashboard.values['requests'].get_text() == '17'
    desktop.poll()
    while desktop.busy or dashboard.pending:
        context.iteration(True)
    assert dashboard.values['cost'].get_text() == '$2.50'
    dashboard.period.set_active_id('Custom dates')
    dashboard.fields[0].set_text('invalid')
    dashboard.run.clicked()
    assert 'YYYY' in dashboard.notice.get_text() or 'ГГГГ' in dashboard.notice.get_text()
    def luminance(rgb):
        def linear(c):
            return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4
        return sum(linear(c) * w for c, w in zip((rgb.red, rgb.green, rgb.blue), (0.2126, 0.7152, 0.0722)))

    for theme in ('Gray', 'Black', 'White'):
        dashboard.theme.set_active_id(theme)
        # The primary role is explicit: never promote sign-out or restore by position.
        assert dashboard.run.get_style_context().has_class('wv-primary')
        assert desktop.preview_button.get_style_context().has_class('wv-primary')
        assert not desktop.restore_button.get_style_context().has_class('wv-primary')
        assert not desktop.auth_button.get_style_context().has_class('wv-primary')
        context_style = dashboard.run.get_style_context()
        for role, against, minimum in [('wv_on_brand', 'wv_brand', 4.5),
                                       ('wv_on_brand', 'wv_brand_hover', 4.5),
                                       ('wv_link', None, 3.0)]:
            found, color = context_style.lookup_color(role)
            assert found, role
            if against:
                found, fill = context_style.lookup_color(against)
                assert found, against
            else:
                background = desktop.window.get_style_context()
                fill = background.get_property('background-color', background.get_state())
            dark, light = sorted((luminance(color), luminance(fill)))
            assert (light + .05) / (dark + .05) >= minimum, (theme, role)
        for text, surface in [(desktop.balance, desktop.window), (desktop.edge_value, desktop.edge_button),
                              (dashboard.run.get_child(), dashboard.run), (dashboard.fields[0], dashboard.fields[0])]:
            fg = text.get_style_context()
            bg = surface.get_style_context()
            color = fg.get_color(fg.get_state())
            fill = bg.get_property('background-color', bg.get_state())
            dark, light = sorted((luminance(color), luminance(fill)))
            assert fill.alpha == 1 and (light + .05) / (dark + .05) >= 4.5, (theme, text, color, fill)
    dashboard.compact.set_active(True)
    dashboard.columns.set_active_id('1')
    dashboard.visible_cards['tokens'].set_active(False)
    desktop.show_account()
    assert not desktop.brand.get_visible()
    assert not dashboard.values['tokens'].get_parent().get_parent().get_visible()
    assert dashboard.grid.get_max_children_per_line() == 1
    assert 'fixture-team' not in dashboard.path.read_text()
    dashboard.render({'cost': 1.5, 'requests': 0}, 'start', 'end')
    assert dashboard.values['cost'].get_text() == '$1.50'
    assert dashboard.values['requests'].get_text() == '0'
    assert dashboard.values['tokens'].get_text() == '—'
    desktop.account.name = None
    desktop.account.wallet = None
    desktop.sync()
    assert dashboard.values['cost'].get_text() == '—'
