function startApp() {
  const $ = id => document.getElementById(id);
  const all = selector => document.querySelectorAll(selector);
  function text(id, value) {
    const node = $(id);
    if (node.textContent !== value) node.textContent = value;
  }
  function make(tag, value, className) {
    const node = document.createElement(tag);
    if (value != null) node.textContent = value;
    if (className) node.className = className;
    return node;
  }
  function option(value, title) {
    const node = make('option', title);
    node.value = value;
    return node;
  }
  function label(node, title) {
    node.setAttribute('aria-label', title);
    node.title = title;
  }

  const dom = { $, all, text, make, option, label };
  const i18n = createI18n(dom, () => state?.account);
  const { languages, agents, t, agentName, keyName, errorText, localize, number, money, timestamp } = i18n;
  const bridge = createBridge({ onState, onRefreshError, syncActions });
  const { send, pending, retire } = bridge;
  const report = createReport(dom, i18n, bridge, {
    active: () => page === 'report' && signedIn(),
    getKeys: () => keys,
    keyWarning
  });
  let state, prefs, page = 'account', authError, notice;
  const signedIn = () => state?.status === 'signedIn' || state?.status === 'stale';
  const signingIn = () => state?.status === 'signingIn' || pending('signIn');
  const signingOut = () => state?.signingOut || pending('signOut');
  const confirming = () => state?.confirming || pending('confirm');
  function notify(code) {
    notice = code;
    text('noticeText', errorText(code));
    $('notice').hidden = !code;
  }
  function onRefreshError(error) {
    // A background failure cannot complete or supersede a manual refresh.
    if (signedIn() && !signingOut() && !pending('refresh')) notify(error);
  }
  function command(op, fields = {}) {
    if (pending(op)) return;
    notify();
    send(op, fields, (_, error) => {
      if (op === 'signIn' || op === 'cancel') authError = error;
      else if (error) notify(error);
    });
  }
  function syncActions() {
    const waiting = signingIn();
    const leaving = signingOut();
    const applying = confirming();
    const opening = !state || state.status === 'restoring' || leaving;
    $('guestLanguage').hidden = opening;
    $('guestTools').hidden = opening || waiting;
    $('auth').hidden = opening;
    $('auth').disabled = opening || signedIn() || pending('cancel');
    $('signOut').disabled = !signedIn() || leaving || applying;
    $('authIcon').toggleAttribute('hidden', waiting);
    text('authText', t(waiting ? 'cancel' : 'signIn'));
    text('welcomeText', t(leaving ? 'signingOut' : opening ? 'opening' : waiting ? 'waiting' : 'welcome'));
    const reason = state?.status === 'expired' ? 'unauthorized' : state?.status === 'storage' ? 'storage' : null;
    text('authError', errorText(authError || (!waiting && reason)));
    $('refresh').disabled = pending('refresh');
    report.syncActions();
    $('refreshCatalog').disabled = pending('catalog');
    for (const node of all('[data-op]')) {
      node.disabled = pending(node.dataset.op) || (node.dataset.op === 'keys' && applying);
    }
    text('saving', pending('settings') ? t('saving') : '');
    syncSetup();
  }
  function show(next, focus = true) {
    report.stop();
    page = next;
    const home = page === 'account' && (!signedIn() || signingOut());
    $('welcome').hidden = !home;
    $('shell').hidden = home;
    for (const section of all('main section')) section.hidden = home || section.id !== page;
    for (const button of all('nav [data-page]')) {
      if (button.dataset.page === page) button.setAttribute('aria-current', 'page');
      else button.removeAttribute('aria-current');
    }
    if (page === 'account' || page === 'speed') {
      $(page === 'account' ? 'homeSpeeds' : 'speedSlot').append($('speedSummary'));
    }
    if ((page === 'report' || page === 'agents') && !keys && !pending('keys')) loadKeys();
    if (page === 'report') report.start();
    if (page === 'speed' && !catalog && !pending('catalog')) loadCatalog();
    $('main').scrollTop = 0;
    if (focus) (home ? $('welcomeTitle') : $(page).querySelector('h1')).focus({ preventScroll: true });
  }
  function resetAccount() {
    // Native publishes SignedOut before replying to signOut.
    for (const op of ['signIn', 'cancel', 'refresh', 'topUp', 'keys', 'report', 'models', 'preview', 'previewRestore', 'confirm', 'agentGuide']) {
      retire(op);
    }
    authError = null;
    keys = null;
    agentKey = null;
    report.reset();
    keyError = null;
    unavailableScope = null;
    $('stale').hidden = true;
    $('gateway').selectedIndex = 0;
    for (const input of all('#agentList input')) input.checked = false;
    $('guides').hidden = true;
    clearModels();
    renderKeys();
    for (const id of ['name', 'updatedAt', 'balance', 'bonus', 'frozen', 'today', 'total']) text(id, '');
  }
  function signOut() {
    if (!signedIn() || signingOut() || confirming()) return;
    notify();
    resetAccount();
    send('signOut', {}, (_, error) => {
      if (!error) return;
      if (signedIn() && !signingOut()) {
        show('account');
        renderAccount();
      }
      notify(error);
    });
    if (signingOut()) show('account', false);
  }
  function onState(next) {
    const previous = state;
    const wasSignedIn = signedIn();
    state = next;
    const switched = wasSignedIn !== signedIn() || (previous?.account?.name && next.account?.name && previous.account.name !== next.account.name);
    if (switched) {
      resetAccount();
      // The final state must not clear an error from the signOut reply.
      if (!previous?.signingOut) notify();
    }
    syncPreferences();
    text('version', state.version || '');
    if (previous && previous.confirming !== next.confirming && !pending('confirm')) renderResult();
    if (!previous || switched || previous.signingOut !== next.signingOut) {
      for (const node of all('[data-private]')) node.hidden = !signedIn();
      homeLabel();
      show('account', false);
    }
    if (signedIn()) {
      renderAccount();
      if (previous?.account?.symbol !== next.account?.symbol || previous?.account?.unit !== next.account?.unit) report.render();
    }
    syncActions();
  }
  function homeLabel() {
    const title = t(signedIn() ? 'account' : 'signIn');
    text('homeLabel', title);
    label($('homeLabel').parentElement, title);
  }
  function renderAccount() {
    if (signingOut()) return;
    const account = state.account;
    $('stale').hidden = state.status !== 'stale';
    text('stale', t('stale'));
    text('name', account?.name || '');
    for (const id of ['balance', 'bonus', 'frozen', 'today', 'total']) text(id, money(account?.[id]));
    const time = Number.isFinite(state.updatedAt) ? timestamp(state.updatedAt * 1000) : '';
    text('updatedAt', time ? `${t('updated')} ${time}` : '');
  }

  // Native serializes writes and pushes state before each successful reply.
  // Overlay unacknowledged edits in submission order, even for the same key.
  const edits = new Set();
  function changeSetting(key, value) {
    const settings = { [key]: value };
    edits.add(settings);
    syncPreferences();
    send('settings', { settings }, (_, error) => {
      edits.delete(settings);
      if (error) {
        notify(error);
        syncPreferences();
      }
    });
  }
  function syncPreferences() {
    const old = prefs;
    prefs = edits.size ? Object.assign({}, state.settings, ...edits) : state.settings;
    const translated = old?.lang !== prefs.lang;
    if (translated) localize(prefs.lang);
    if (old?.theme !== prefs.theme) document.documentElement.dataset.theme = prefs.theme;
    for (const field of all('[data-setting]')) {
      const value = prefs[field.dataset.setting];
      if (field.type === 'checkbox') field.checked = value;
      else if (field.type === 'radio') field.checked = field.value === String(value);
      else if (field.value !== value) field.value = value;
    }
    if (translated) {
      homeLabel();
      for (const guide of all('#guides button')) label(guide, `${t('installation')} ${agents[guide.value]}`);
      notify(notice);
      renderKeys();
      renderResult();
      report.render();
      searchCatalog();
      searchModels();
      if (signedIn()) renderAccount();
      syncActions();
    }
    if (!old || old.models.length !== prefs.models.length || old.models.some((id, i) => id !== prefs.models[i])) syncCatalogChoices();
    renderSpeeds();
  }

  // Key IDs filter reports. Agent credentials additionally require the scope.
  let keys = null, keyError, unavailableScope = null, agentKey = null;
  const keyCode = key => `${key.scope}:${key.id}`;
  const selectedKey = () => keys?.find(key => key.usable && keyCode(key) === agentKey);
  function keyWarning() {
    return unavailableScope ? t(`${unavailableScope}Unavailable`) : errorText(keyError);
  }
  function renderKeyStatus() {
    const status = keyWarning() || (keys && !selectedKey() ? t(agentKey ? 'missingKey' : 'noKeys') : '');
    text('agentKeyStatus', status);
    $('agentKeyStatus').classList.toggle('error', Boolean(status));
  }
  function renderKeys() {
    report.renderKeys();
    const agentOptions = [];
    for (const key of keys || []) {
      if (key.usable) agentOptions.push(option(keyCode(key), keyName(key)));
    }
    const loading = pending('keys');
    $('agentKey').disabled = !agentOptions.length;
    const selected = selectedKey();
    if (!selected) {
      const prompt = option('', t(loading ? 'loading' : 'selectKey'));
      prompt.disabled = true;
      agentOptions.unshift(prompt);
    }
    $('agentKey').replaceChildren(...agentOptions);
    $('agentKey').value = selected ? agentKey : '';
    renderKeyStatus();
  }
  function loadKeys() {
    if (pending('keys')) return;
    keys = null;
    keyError = null;
    unavailableScope = null;
    clearModels();
    report.clear();
    send('keys', {}, (data, error) => {
      keyError = error;
      if (!error) {
        keys = data.items;
        unavailableScope = data.unavailableScope;
        const first = keys.find(key => key.usable);
        if (first && agentKey === null) agentKey = keyCode(first);
      }
      renderKeys();
      report.load();
    });
    renderKeys();
  }

  // Keep the search fields and list nodes alive across state messages. Only a
  // requested catalog load replaces model choices.
  let catalog = null, catalogError, modelError, models = null;
  const selectedModels = new Set();
  function makeChoices(target, entries) {
    const rows = document.createDocumentFragment();
    for (const { id, name, type } of entries) {
      const row = make('label');
      const input = make('input');
      input.type = 'checkbox';
      input.value = id;
      row.append(input, make('span', name || id));
      const detail = name && name !== id ? id : type;
      if (detail) row.append(make('span', detail, 'muted'));
      rows.append(row);
    }
    $(target).replaceChildren(rows);
  }
  function filterChoices(op, search, data, error) {
    const list = $(op);
    const term = $(search).value.trim().toLowerCase();
    let matches = 0;
    for (const row of list.children) {
      const hide = Boolean(term && !row.textContent.toLowerCase().includes(term));
      if (row.hidden !== hide) row.hidden = hide;
      if (!hide) matches++;
    }
    list.hidden = !matches;
    let message = '';
    if (error) message = errorText(error);
    else if (pending(op)) message = t('loading');
    else if (data && !matches) message = t(data.length ? 'noMatch' : 'noModels');
    else if (!data && op === 'models') message = t('modelHint');
    text(`${op}Status`, message);
    $(`${op}Status`).classList.toggle('error', Boolean(error));
  }
  function searchCatalog() {
    filterChoices('catalog', 'speedSearch', catalog, catalogError);
  }
  function searchModels() {
    filterChoices('models', 'modelSearch', models, modelError);
    $('modelTools').hidden = !models?.length;
  }
  function loadCatalog() {
    catalogError = null;
    send('catalog', {}, (data, error) => {
      catalogError = error;
      if (!error) {
        catalog = data;
        makeChoices('catalog', data);
        syncCatalogChoices();
      }
      searchCatalog();
    });
    searchCatalog();
  }
  function syncCatalogChoices() {
    const ids = prefs.models;
    text('speedCount', `${ids.length} / 3`);
    for (const input of all('#catalog input')) {
      input.checked = ids.includes(input.value);
      input.disabled = !input.checked && ids.length >= 3;
    }
  }
  function toggleSpeed(id, checked) {
    const ids = prefs.models;
    changeSetting('models', checked ? [...ids, id] : ids.filter(value => value !== id));
  }
  function speedRow(id) {
    const row = make('tr');
    const title = make('td', id);
    title.append(make('small'));
    const action = make('td');
    const remove = make('button', null, 'ghost icon');
    remove.append($('dismiss').firstElementChild.cloneNode(true));
    remove.onclick = () => {
      toggleSpeed(id, false);
      $('speedSearch').focus();
    };
    action.append(remove);
    row.append(title, make('td'), make('td'), make('td'), action);
    return row;
  }
  const speedRows = new Map();
  function renderSpeeds() {
    const ids = prefs.models;
    $('speedTable').hidden = !ids.length;
    $('noSpeeds').hidden = Boolean(ids.length);
    for (const [id, row] of speedRows) {
      if (ids.includes(id)) continue;
      row.remove();
      speedRows.delete(id);
    }
    ids.forEach((id, i) => {
      if (!speedRows.has(id)) speedRows.set(id, speedRow(id));
      const row = speedRows.get(id);
      const slot = $('speedRows').children[i];
      if (slot !== row) $('speedRows').insertBefore(row, slot || null);
      const metric = state.speeds.find(entry => entry.id === id);
      const values = [timestamp(Date.parse(metric?.end)), number(metric?.tps, 'rate'), number(metric?.ttft, 'seconds'), number(metric?.samples, 'count')];
      values.forEach((value, index) => {
        const cell = index ? row.cells[index] : row.querySelector('small');
        if (cell.textContent !== value) cell.textContent = value;
      });
      label(row.querySelector('button'), t('remove'));
    });
  }

  // A ticket authorizes exactly the reviewed selection. It never survives
  // a selection change, a dismissed dialog, account turnover or submission.
  let ticket = null, outcome = null;
  const agentIds = () => Array.from(all('#agentList input:checked'), input => input.value);
  function dismissReview() {
    ticket = null;
    if ($('review').open) $('review').close();
    $('reviewBody').replaceChildren();
  }
  function invalidatePreview() {
    retire('preview');
    retire('previewRestore');
    dismissReview();
    outcome = null;
    renderResult();
    syncSetup();
  }
  function clearModels() {
    retire('models');
    models = null;
    modelError = null;
    selectedModels.clear();
    $('modelSearch').value = '';
    $('models').replaceChildren();
    invalidatePreview();
    searchModels();
  }
  function connection() {
    const { id, scope } = selectedKey();
    return { keyId: id, scope, gateway: $('gateway').value };
  }
  function loadModels() {
    clearModels();
    send('models', connection(), (data, error) => {
      modelError = error;
      if (!error) {
        models = data;
        makeChoices('models', data);
      }
      searchModels();
    });
    searchModels();
  }
  function syncSetup() {
    const checking = pending('preview') || pending('previewRestore');
    const unavailable = checking || pending('keys') || !document.querySelector('#agentList input:checked');
    const key = selectedKey();
    const applying = confirming();
    $('setup').disabled = applying;
    $('confirm').disabled = !ticket || applying;
    $('loadModels').disabled = !key || pending('models');
    $('clearModels').disabled = !selectedModels.size;
    $('preview').disabled = unavailable || !key || !selectedModels.size;
    $('restore').disabled = unavailable;
    text('modelCount', models?.length ? `(${selectedModels.size} / ${models.length})` : '');
  }
  function failures(node, list) {
    for (const { agentId, error } of list) {
      node.append(make('p', `${agentName(agentId)}: ${errorText(error, 'failed')}`, 'error'));
    }
  }
  function renderResult() {
    const result = $('result');
    result.replaceChildren();
    if (confirming()) result.append(make('p', t('applying')));
    else if (pending('preview') || pending('previewRestore')) result.append(make('p', t('checking')));
    else if (outcome?.error) result.append(make('p', errorText(outcome.error), 'error'));
    else if (outcome) {
      result.append(make('p', `${t('changed')} ${outcome.count}`));
      failures(result, outcome.failures);
    }
    if (page === 'agents' && result.childElementCount) result.scrollIntoView({ block: 'nearest' });
  }
  function preview(restore) {
    invalidatePreview();
    const op = restore ? 'previewRestore' : 'preview';
    const args = { agentIds: agentIds() };
    if (!restore) Object.assign(args, connection(), { models: [...selectedModels] });
    send(op, args, (data, error) => {
      if (error) outcome = { error };
      renderResult();
      if (error || page !== 'agents') return;
      const body = $('reviewBody');
      text('reviewTitle', t(op));
      if (!restore) {
        const summary = make('div');
        summary.append(make('strong', keyName(selectedKey())), make('p', args.gateway), make('p', args.models.join(', ')));
        body.append(summary);
        if (data.changes.length) body.append(make('p', t('manualEdits'), 'warning'));
      }
      for (const { agentId, path, secretOnDisk } of data.changes) {
        const entry = make('div');
        entry.append(make('strong', agentName(agentId)), make('p', path));
        if (secretOnDisk) entry.append(make('p', t('secretOnDisk'), 'warning'));
        body.append(entry);
      }
      failures(body, data.failures);
      if (!data.changes.length) body.append(make('p', t('noChanges')));
      else if (!data.ticket) body.append(make('p', t('noTicket'), 'error'));
      ticket = data.changes.length ? data.ticket : null;
      text('confirm', t(restore ? 'restore' : 'apply'));
      $('review').showModal();
      body.scrollTop = 0;
    });
    renderResult();
  }
  function confirm() {
    if (!ticket || !$('review').open || confirming() || signingOut()) return;
    const request = { ticket };
    dismissReview();
    send('confirm', request, (data, error) => {
      outcome = error ? { error } : data;
      renderResult();
    });
    renderResult();
  }

  // Static controls are wired once. No account data is persisted in the page.
  $('railLogo').src = $('logo').src;
  for (const select of all('[data-setting="lang"]')) {
    for (const [id, title] of Object.entries(languages)) select.append(option(id, title));
  }
  for (const [id, title] of Object.entries(agents)) {
    const row = make('label');
    const input = make('input');
    input.type = 'checkbox';
    input.value = id;
    row.append(input, make('span', title));
    $('agentList').append(row);
    const guide = make('button', null, 'link');
    guide.dataset.op = 'agentGuide';
    guide.value = id;
    guide.append(make('span', title), $('authIcon').cloneNode(true));
    guide.lastElementChild.removeAttribute('id');
    $('guides').append(guide);
  }
  for (const node of all('[data-page]')) node.onclick = () => show(node.dataset.page);
  for (const node of all('[data-op]')) {
    const op = node.dataset.op;
    if (op === 'keys') node.onclick = loadKeys;
    else if (op === 'agentGuide') node.onclick = () => command(op, { agentId: node.value });
    else node.onclick = () => command(op);
  }
  for (const field of all('[data-setting]')) {
    field.onchange = () => {
      const key = field.dataset.setting;
      const value = field.type === 'checkbox' ? field.checked : key === 'scale' ? Number(field.value) : field.value;
      changeSetting(key, value);
    };
  }
  $('dismiss').onclick = () => notify();
  $('auth').onclick = () => {
    authError = null;
    command(signingIn() ? 'cancel' : 'signIn');
  };
  $('signOut').onclick = signOut;
  $('refresh').onclick = () => command('refresh');
  $('refreshCatalog').onclick = loadCatalog;
  $('speedSearch').oninput = searchCatalog;
  $('modelSearch').oninput = searchModels;
  $('catalog').onchange = event => toggleSpeed(event.target.value, event.target.checked);
  $('agentKey').onchange = event => {
    agentKey = event.target.value;
    clearModels();
    renderKeyStatus();
  };
  $('gateway').onchange = clearModels;
  $('agentList').onchange = () => {
    const selected = agentIds();
    $('guides').hidden = !selected.length;
    for (const button of all('#guides button')) button.hidden = !selected.includes(button.value);
    invalidatePreview();
  };
  $('loadModels').onclick = loadModels;
  $('models').onchange = ({ target }) => {
    if (target.checked) selectedModels.add(target.value);
    else selectedModels.delete(target.value);
    invalidatePreview();
  };
  $('clearModels').onclick = () => {
    selectedModels.clear();
    for (const input of all('#models input:checked')) input.checked = false;
    invalidatePreview();
  };
  $('preview').onclick = () => preview(false);
  $('restore').onclick = () => preview(true);
  $('cancelReview').onclick = dismissReview;
  $('review').oncancel = event => { event.preventDefault(); dismissReview(); };
  $('confirm').onclick = confirm;

  function connect() {
    $('retry').hidden = true;
    text('welcomeText', t('opening'));
    if (bridge.start(window.chrome?.webview)) return;
    localize();
    text('welcomeText', errorText('unavailable'));
    $('retry').hidden = false;
  }
  $('retry').onclick = connect;
  connect();
}

startApp();
