"""GTK reporting page; account data stays in memory."""
import json
from datetime import date, timedelta
from gi.repository import Gtk, Gdk, GLib, Pango
from i18n import preference, tr
from usage import report


THEMES = {
    'Black': ('#101114', '#24262a', '#f4f5f7'),
    'Gray': ('#34373c', '#484c54', '#ffffff'),
    'White': ('#f4f5f7', '#ffffff', '#181a20'),
}
CARDS = {'cost': 'Expenses', 'requests': 'Requests', 'tokens': 'Tokens',
         'forecast': 'Balance forecast', 'trend': 'Daily expenses', 'models': 'By model'}


def account_css(theme):
    # Native GTK adapter: keep the user's window theme; only actions use the brand fill.
    background, surface, ink = THEMES[theme]
    link = '#2848dc' if theme == 'White' else '#9dafff'
    return f'''
        @define-color wv_brand #2948ea;
        @define-color wv_brand_hover #203bc9;
        @define-color wv_on_brand #ffffff;
        @define-color wv_link {link};
        window.hover-card {{ border: 1px solid mix({surface}, {ink}, 0.28); }}
        .hover-card .metric {{ font-size: 11pt; font-weight: bold; }}
        window.account, .account *, .edge * {{ transition: none; }}
        window.account, .account notebook, .account viewport, .account flowbox,
        .account notebook header, .account notebook stack, .account headerbar,
        .account tab, .account checkbutton, .account scrolledwindow,
        .account flowboxchild {{ background: {background}; color: {ink}; }}
        .account tab:checked {{ background: {surface}; box-shadow: inset 0 -3px @wv_link; }}
        .account button, .account entry, .account treeview, .account .tile,
        .account treeview.view, .account combobox, .account cellview,
        .edge button {{ background: {surface}; color: {ink}; border-radius: 9px; }}
        menu, menuitem, popover {{ background: {surface}; color: {ink}; }}
        menuitem:hover, .account treeview.view:selected, .account entry selection,
        .account label selection {{ background: @wv_brand; color: @wv_on_brand; }}
        menuitem label, menuitem cellview {{ color: inherit; }}
        .account button:hover, .edge button:hover {{ background: mix({surface}, {ink}, 0.12); }}
        .account label, .account image, .account arrow, .edge label {{
            color: {ink}; text-shadow: none;
        }}
        .account button.wv-primary:not(:disabled) {{ background: @wv_brand; border-color: @wv_brand; }}
        .account button.wv-primary:not(:disabled) label {{ color: @wv_on_brand; }}
        .account button.wv-primary:hover:not(:disabled), .account button.wv-primary:active:not(:disabled) {{
            background: @wv_brand_hover; border-color: @wv_brand_hover;
        }}
        .account button:disabled {{ opacity: 0.8; }}
        .account button:focus, .edge button:focus, .account entry:focus,
        .account checkbutton:focus, .account treeview.view:focus,
        .account notebook:focus > header > tabs > tab:checked {{
            outline: 2px solid @wv_link; outline-offset: -3px;
        }}
        .account button.wv-primary:focus {{ outline-color: @wv_on_brand; }}
    '''.encode()


def choices(names):
    combo = Gtk.ComboBoxText()
    for name in names:
        combo.append(name, tr(name))
    combo.set_active(0)
    return combo


class Dashboard(Gtk.Box):
    def __init__(self, desktop):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin=14)
        self.desktop = desktop
        self.path = desktop.home / '.config/wikivibe/dashboard.json'
        self.css = Gtk.CssProvider()
        Gtk.StyleContext.add_provider_for_screen(Gdk.Screen.get_default(), self.css,
                                                 Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 1)
        filters = Gtk.Box(spacing=8)
        self.period = choices(['Today', '7 days', '30 days', 'Custom dates'])
        self.key = Gtk.ComboBoxText(hexpand=True)
        for cell in self.key.get_cells():
            cell.set_property('ellipsize', Pango.EllipsizeMode.END)
        self.fill_keys([])
        self.run = Gtk.Button(label=tr('Show report'))
        self.run.get_style_context().add_class('wv-primary')
        self.run.connect('clicked', self.load)
        for widget in (self.period, self.key, self.run):
            filters.add(widget)
        self.pack_start(filters, False, False, 0)
        self.dates = Gtk.Box(spacing=8, no_show_all=True)
        self.fields = []
        for title in ('From', 'To'):
            entry = Gtk.Entry(text=date.today().isoformat(), width_chars=11, max_length=10)
            self.fields.append(entry)
            self.dates.add(Gtk.Label(label=tr(title)))
            self.dates.add(entry)
            entry.connect('changed', self.clear)
        self.dates.foreach(lambda child: child.show())
        self.pack_start(self.dates, False, False, 0)
        self.period.connect('changed', self.clear)
        self.key.connect('changed', self.clear)
        self.notice = Gtk.Label(xalign=0, wrap=True)
        self.pack_start(self.notice, False, False, 0)
        self.grid = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, homogeneous=False,
                                column_spacing=8, row_spacing=8, min_children_per_line=1,
                                max_children_per_line=5, valign=Gtk.Align.START)
        scroll = Gtk.ScrolledWindow()
        scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        scroll.add(self.grid)
        self.pack_start(scroll, True, True, 0)
        self.values = {}
        self.visible_cards = {}
        self.theme = choices(THEMES)
        self.columns = choices(['1', '2', '3', '4', '5'])
        self.columns.set_active(4)
        self.compact = Gtk.CheckButton(label=tr('Compact widget'))
        self.hover_metric = Gtk.ComboBoxText()
        for key, title in [('today', 'Expenses today'), ('month', 'Expenses this month'),
                           ('requests', 'Requests today'), ('tokens', 'Tokens today'),
                           ('forecast', 'Balance forecast'), ('hide', 'Hide')]:
            self.hover_metric.append(key, tr(title))
        self.hover_metric.set_active(0)
        self.settings = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, margin=16, spacing=8)
        self.language = Gtk.ComboBoxText()
        for code, name in [('auto', tr('System')), ('ru', 'Русский'), ('en', 'English'), ('zh', '简体中文')]:
            self.language.append(code, name)
        self.language.set_active_id(preference(desktop.home))
        self.language.connect('changed', self.save_language)
        for caption, widget in [('Language', self.language), ('Theme', self.theme),
                                ('Maximum columns', self.columns), ('On hover', self.hover_metric)]:
            line = Gtk.Box(spacing=10)
            line.add(Gtk.Label(label=tr(caption)))
            line.add(widget)
            self.settings.pack_start(line, False, False, 0)
        self.settings.pack_start(self.compact, False, False, 0)
        self.settings.pack_start(Gtk.Label(label=tr('Report cards'), xalign=0), False, False, 0)
        for field, title in CARDS.items():
            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6, margin=10, width_request=172)
            box.add(Gtk.Label(label=tr(title), xalign=0))
            value = Gtk.Label(xalign=0, yalign=0, selectable=True, max_width_chars=24,
                              ellipsize=Pango.EllipsizeMode.END)
            box.add(value)
            self.values[field] = value
            self.grid.add(box)
            tile = box.get_parent()
            tile.get_style_context().add_class('tile')
            box.show_all()
            tile.set_no_show_all(True)
            toggle = Gtk.CheckButton(label=tr(title), active=True)
            self.visible_cards[field] = toggle
            self.settings.pack_start(toggle, False, False, 0)
        try:
            prefs = json.loads(self.path.read_text())
        except (OSError, ValueError):
            prefs = {}
        if isinstance(prefs, dict):
            for combo, name in [(self.theme, 'theme'), (self.columns, 'columns'), (self.hover_metric, 'hover_metric')]:
                if isinstance(prefs.get(name), str):
                    combo.set_active_id(prefs[name])
            self.compact.set_active(prefs.get('compact') is True)
            if isinstance(prefs.get('hidden'), list):
                for name, toggle in self.visible_cards.items():
                    toggle.set_active(name not in prefs['hidden'])
        for combo in (self.theme, self.columns, self.hover_metric):
            combo.connect('changed', self.configure)
        for toggle in [self.compact, *self.visible_cards.values()]:
            toggle.connect('toggled', self.configure)
        self.clear()
        self.configure()
        self.pending = None
        self.connect('map', self.schedule)

    def schedule(self, *_):
        if self.pending is None and self.get_mapped():
            self.pending = GLib.timeout_add(450, self.refresh_visible)

    def refresh_visible(self):
        if self.get_mapped() and self.desktop.account.current:
            if self.desktop.busy or self.desktop.confirmation_open:
                return True
            if self.desktop.account.name is not None:
                self.load(None)
        self.pending = None
        return False

    def save_language(self, combo):
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            self.path.with_name('language').write_text(combo.get_active_id())
            self.desktop.status.set_text(tr('Restart WikiVibe to change the language.'))
        except OSError:
            self.desktop.status.set_text(tr('Could not save settings.'))

    def configure(self, sender=None):
        theme = self.theme.get_active_id()
        # Native GTK popups and dialogs live outside the account window.
        Gtk.Settings.get_default().set_property('gtk-application-prefer-dark-theme', theme != 'White')
        self.css.load_from_data(account_css(theme))
        self.grid.set_max_children_per_line(int(self.columns.get_active_id()))
        hidden = []
        for field, toggle in self.visible_cards.items():
            visible = toggle.get_active()
            self.values[field].get_parent().get_parent().set_visible(visible)
            if not visible:
                hidden.append(field)
        compact = self.compact.get_active()
        self.desktop.brand.set_visible(not compact)
        self.desktop.edge_value.set_width_chars(8 if compact else 13)
        if sender is not None:
            try:
                self.path.parent.mkdir(parents=True, exist_ok=True)
                self.path.write_text(json.dumps(dict(theme=theme, columns=self.columns.get_active_id(),
                                                     compact=compact, hidden=hidden,
                                                     hover_metric=self.hover_metric.get_active_id())))
            except OSError:
                self.desktop.status.set_text(tr('Could not save settings.'))

    def fill_keys(self, keys):
        self.key.remove_all()
        self.key.append('all', tr('All keys'))
        for key in keys:
            scope = tr('Team') if key.scope == 'team' else tr('Personal')
            self.key.append(str(key.id), f'{scope} · {key.name}')
        self.key.set_active(0)

    def clear(self, *_):
        if _:
            self.schedule()
        self.dates.set_visible(self.period.get_active() == 3)
        for value in self.values.values():
            value.set_text('—')
        self.notice.set_text(tr('Select a period and show the report.'))

    def load(self, button):
        if button and self.pending is not None:
            GLib.source_remove(self.pending)
            self.pending = None
        end = date.today()
        if self.period.get_active() == 3:
            try:
                start, end = [date.fromisoformat(field.get_text()) for field in self.fields]
                if not start <= end <= date.today() or (end - start).days >= 366:
                    raise ValueError()
            except ValueError:
                self.notice.set_text(tr('Use YYYY-MM-DD, up to 366 days through today.'))
                return
        else:
            start = end - timedelta(days=(0, 6, 29)[self.period.get_active()])
        key = self.key.get_active_id()
        key_id = None if key == 'all' else int(key)
        self.desktop.start(lambda: report(self.desktop.account, start, end, key_id),
                           tr('Loading report…'), lambda result: self.render(result, start, end))

    def render(self, result, start, end):
        wallet = self.desktop.account.wallet

        def money(amount):
            if amount is None:
                return '—'
            return wallet.amount(amount) if wallet else f'{amount:.2f}'

        suffix = '' if self.key.get_active_id() == 'all' else tr(' · Forecast is account-wide')
        self.notice.set_text(f'{start} — {end}{suffix}')
        for field, value in self.values.items():
            metric = result.get(field)
            text = '—'
            if metric is not None:
                if field in ('trend', 'models'):
                    text = '\n'.join(f'{name}   {money(cost)}' for name, cost in metric) or '—'
                elif field == 'cost':
                    text = money(metric)
                elif field == 'forecast':
                    text = tr('{days} days', days=f'{metric:.1f}')
                else:
                    text = f'{metric:,}'
            value.set_text(text)
