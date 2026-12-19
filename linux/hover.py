"""Non-modal, pointer-accessible details for the balance widget."""

from gi.repository import Gdk, GLib, Gtk, Pango

from client import ClientError
from i18n import tr
from usage import hover_metric


PURCHASE = 'https://api.wikivibe.dev/purchase'


class Hover:
    def __init__(self, desktop):
        self.desktop = desktop
        self.choice = desktop.dashboard.hover_metric
        self.choice.connect('changed', self.sync)
        self._wallet = None
        self._timer = None
        button = desktop.edge_button
        button.set_tooltip_text(None)
        self.card = Gtk.Window(type=Gtk.WindowType.POPUP, transient_for=desktop.edge,
                               destroy_with_parent=True, resizable=False, accept_focus=False,
                               focus_on_map=False)
        self.card.get_style_context().add_class('account')
        self.card.get_style_context().add_class('hover-card')
        body = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10, margin=12)
        self.card.add(body)
        self.metric = Gtk.Label(xalign=0, wrap=True, wrap_mode=Pango.WrapMode.WORD_CHAR,
                                max_width_chars=40, no_show_all=True)
        self.metric.get_style_context().add_class('metric')
        body.add(self.metric)
        self.scroll = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER,
                                         vscrollbar_policy=Gtk.PolicyType.AUTOMATIC,
                                         propagate_natural_height=True, max_content_height=220,
                                         min_content_width=340, no_show_all=True)
        self.speed = Gtk.Label(xalign=0, yalign=0, wrap=True, wrap_mode=Pango.WrapMode.WORD_CHAR,
                               max_width_chars=44, margin_end=12)
        self.scroll.add(self.speed)
        self.scroll.get_child().show_all()
        body.add(self.scroll)
        actions = Gtk.Box(spacing=8, homogeneous=True)
        for title, callback in [('Statistics', self._statistics), ('Top up', self._purchase)]:
            action = Gtk.Button(label=tr(title))
            action.connect('clicked', callback)
            actions.add(action)
        body.add(actions)
        body.show_all()

        for widget in (button, self.card):
            widget.add_events(Gdk.EventMask.ENTER_NOTIFY_MASK | Gdk.EventMask.LEAVE_NOTIFY_MASK)
            widget.connect('enter-notify-event', self._enter)
            widget.connect('leave-notify-event', self._leave)
        self.press = Gtk.GestureMultiPress.new(button)
        self.press.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
        self.press.connect('pressed', self._hide)
        button.connect('unmap', self._hide)
        self.card.connect('map', self._position)
        self.card.connect('size-allocate', self._position)

    def set_speed(self, text):
        self.speed.set_text(text)
        self.scroll.set_visible(bool(text))

    def clear(self):
        self._wallet = None
        self.metric.set_text('')
        self.metric.hide()

    def sync(self, sender=None):
        # Each successful balance refresh supplies a new wallet. Other operations
        # (including finishing this request) also call sync, but need no new GET.
        account = self.desktop.account
        wallet = account.wallet
        if account.current is None or account.name is None or wallet is None:
            self.clear()
            return
        if sender is None and self._wallet is wallet:
            return
        self.clear()
        metric = self.choice.get_active_id()
        if self.desktop.busy or metric == 'hide':
            return
        self._wallet = wallet

        def render(value):
            if (value is None or account.current is None or account.wallet is not wallet
                    or self._wallet is not wallet or self.choice.get_active_id() != metric):
                return
            if metric in ('today', 'month'):
                text = wallet.amount(value)
            elif metric == 'forecast':
                text = tr('{days} days', days=f'{value:.1f}')
            else:
                text = f'{value:,}'
            self.metric.set_text(f'{self.choice.get_active_text()}: {text}')
            self.metric.show()

        self.desktop.start(lambda: hover_metric(account, metric), '', render, quiet=True)

    def _position(self, card, *_):
        if card.get_mapped() and not self.desktop.wayland:
            self._anchor(card)

    def _anchor(self, card):
        # Anchor in the transient parent's coordinates so the compositor can
        # flip the card above the widget or slide it away from a screen edge.
        rect = self.desktop.edge_button.get_allocation()
        card.get_window().move_to_rect(rect, Gdk.Gravity.SOUTH, Gdk.Gravity.NORTH,
                                       Gdk.AnchorHints.FLIP_Y | Gdk.AnchorHints.SLIDE_X, 0, 0)

    def _cancel(self):
        if self._timer is not None:
            GLib.source_remove(self._timer)
            self._timer = None

    def _enter(self, widget, event):
        self._cancel()
        if not self.card.get_visible() and not event.state & Gdk.ModifierType.BUTTON1_MASK:
            self._timer = GLib.timeout_add(180, self._show)

    def _show(self):
        self._timer = None
        if self.desktop.edge_press is None:
            if self.desktop.wayland:
                self.card.realize()
                self._anchor(self.card)
            self.card.show()
        return GLib.SOURCE_REMOVE

    def _leave(self, widget, event):
        if event.detail == Gdk.NotifyType.INFERIOR:
            return
        self._cancel()
        if self.card.get_visible():
            # Allow crossing between windows, including the native popup border.
            self._timer = GLib.timeout_add(320, self._dismiss)

    def _dismiss(self):
        self._timer = None
        self.card.hide()
        return GLib.SOURCE_REMOVE

    def _hide(self, *_):
        self._cancel()
        self.card.hide()

    def _statistics(self, _button):
        self._hide()
        self.desktop.show_account()
        dashboard = self.desktop.dashboard
        pages = dashboard.get_parent()
        pages.set_current_page(pages.page_num(dashboard))

    def _purchase(self, _button):
        self._hide()
        try:
            self.desktop.open_browser(PURCHASE)
        except ClientError as error:
            self.desktop.show_account()
            self.desktop.status.set_text(f'{error} {PURCHASE}')
