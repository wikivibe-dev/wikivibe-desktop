function createReport({ $, text, make, option }, i18n, { send, pending }, { active, getKeys, keyWarning }) {
  const { t, keyName, errorText, number, money, date: formatDate } = i18n;
  let report = null, reportKey = '', reportTimer, dateTimer, points = [], selectedPoint = -1;

  function stop() {
    clearInterval(reportTimer);
    clearTimeout(dateTimer);
    dateTimer = null;
  }
  function start() {
    load();
    reportTimer = setInterval(load, 60000);
  }
  function reset() {
    reportKey = '';
    $('from').value = $('to').value = '';
    $('dates').hidden = true;
    document.querySelector('#period input[value="7"]').checked = true;
    clear();
  }
  function syncActions() {
    $('refreshReport').disabled = pending('report') || pending('keys');
  }

  // Reports aggregate matching IDs across scopes, unlike agent credentials.
  function renderKeyStatus() {
    const keys = getKeys();
    const missing = reportKey && keys && !keys.some(key => String(key.id) === reportKey);
    text('reportKeyError', keyWarning() || (missing ? t('missingKey') : ''));
  }
  function renderKeys() {
    const options = [option('', t('allKeys'))];
    const ids = new Map();
    for (const key of getKeys() || []) {
      const id = String(key.id);
      if (!ids.has(id)) ids.set(id, key);
      else if (ids.get(id)?.scope !== key.scope) ids.set(id, null);
    }
    for (const [id, key] of ids) {
      const title = key ? keyName(key) : `#${id} · ${t('personal')} / ${t('team')}`;
      options.push(option(id, title));
    }
    const loading = pending('keys');
    if (loading) {
      $('reportStatus').classList.remove('error');
      text('reportStatus', t('loading'));
    }
    if (reportKey && !ids.has(reportKey)) {
      const lost = option(reportKey, t(loading ? 'loading' : 'missingKey'));
      lost.disabled = true;
      options.push(lost);
    }
    $('reportKey').replaceChildren(...options);
    $('reportKey').value = reportKey;
    $('reportKey').disabled = loading || (!reportKey && !ids.size);
    renderKeyStatus();
  }

  // Presets use the local calendar. ISO date-only strings are UTC for arithmetic
  // and display, so daylight-saving transitions never shorten a selected day.
  const day = 86400000;
  function iso(date) {
    return `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, '0')}-${String(date.getDate()).padStart(2, '0')}`;
  }
  function queryPeriod() {
    const now = new Date();
    const today = iso(now);
    const period = document.querySelector('#period input:checked').value;
    if (period !== 'custom') {
      now.setDate(now.getDate() - Number(period) + 1);
      return { from: iso(now), to: today };
    }
    $('from').max = $('to').max = today;
    const from = $('from'), to = $('to');
    if (!from.validity.valid || !to.validity.valid) return null;
    const span = to.valueAsNumber - from.valueAsNumber;
    if (span < 0 || span >= 366 * day) return null;
    return { from: from.value, to: to.value };
  }
  function clear() {
    report = null;
    points = [];
    selectedPoint = -1;
    $('reportBody').hidden = true;
    $('bars').replaceChildren();
    $('modelCosts').replaceChildren();
    for (const attr of ['aria-valuetext', 'aria-valuenow', 'aria-valuemax']) $('trend').removeAttribute(attr);
    for (const id of ['reportStatus', 'cost', 'tokens', 'requests', 'forecast', 'point', 'firstDay', 'lastDay']) text(id, '');
  }
  function load() {
    if (!active() || pending('keys') || dateTimer) return;
    const range = queryPeriod();
    if (!range || (reportKey && !getKeys()?.some(key => String(key.id) === reportKey))) {
      clear();
      if (!range) {
        text('reportStatus', t('invalidDates'));
        $('reportStatus').classList.add('error');
      }
      return;
    }
    const keyId = reportKey ? Number(reportKey) : null;
    if (!report || report.from !== range.from || report.to !== range.to || report.keyId !== keyId) {
      clear();
      report = { ...range, keyId };
    }
    $('reportStatus').classList.remove('error');
    text('reportStatus', t('loading'));
    if (pending('report')) return;
    const requested = report;
    requested.error = null;
    send('report', requested, (data, error) => {
      if (report !== requested) {
        load();
        return;
      }
      requested.error = error;
      if (!error) requested.data = data;
      render();
    });
  }
  function render() {
    if (!report) return;
    const { from, to, keyId, data, error } = report;
    const start = formatDate(Date.parse(from));
    const range = from === to ? start : `${start} — ${formatDate(Date.parse(to))}`;
    text('reportStatus', error ? `${range}. ${errorText(error)}` : pending('report') ? t('loading') : range);
    $('reportStatus').classList.toggle('error', Boolean(error));
    if (!data) return;
    $('reportBody').hidden = false;
    text('cost', money(data.cost));
    text('requests', number(data.requests, 'count'));
    text('tokens', number(data.tokens, 'count'));
    text('forecast', number(data.forecast, 'days'));
    $('filtered').hidden = keyId === null;
    $('charts').hidden = keyId !== null;
    if (keyId !== null) return;
    drawTrend(data.trend, Date.parse(from), Date.parse(to));
    const costs = data.models;
    if (!costs?.length) {
      $('modelCosts').replaceChildren(make('p', emptySeriesText(costs), 'empty'));
      return;
    }
    const max = costs.reduce((value, row) => Number.isFinite(row.cost) ? Math.max(value, row.cost) : value, 0);
    const rows = document.createDocumentFragment();
    for (const { model, cost } of costs) {
      const row = make('div', null, 'costRow');
      const gauge = make(Number.isFinite(cost) ? 'progress' : 'span');
      if (Number.isFinite(cost)) {
        gauge.setAttribute('aria-hidden', 'true');
        gauge.max = max || 1;
        gauge.value = Math.max(0, cost);
      }
      row.append(make('span', model), gauge, make('strong', money(cost)));
      rows.append(row);
    }
    $('modelCosts').replaceChildren(rows);
  }
  function emptySeriesText(rows) {
    return t(rows?.length === 0 ? 'noData' : 'dataUnavailable');
  }
  function drawTrend(trend, start, end) {
    const values = new Map(trend?.map(item => [Date.parse(item.date), item.cost]));
    const columns = document.createDocumentFragment();
    points = [];
    let min = 0, max = 0;
    for (let date = start; date <= end; date += day) {
      const cost = values.get(date);
      points.push({ date, cost });
      if (Number.isFinite(cost)) {
        max = Math.max(max, cost);
        min = Math.min(min, cost);
      }
    }
    const width = Math.max(points.length, 7) * 10;
    const scale = 100 / (max - min || 1);
    points.forEach((point, index) => {
      if (!Number.isFinite(point.cost)) return;
      const bar = document.createElementNS('http://www.w3.org/2000/svg', 'rect');
      bar.setAttribute('x', (index + 0.5) * width / points.length - 3.5);
      bar.setAttribute('width', 7);
      bar.setAttribute('y', (max - Math.max(point.cost, 0)) * scale);
      bar.setAttribute('height', Math.abs(point.cost) * scale);
      point.bar = bar;
      columns.append(bar);
    });
    const empty = !columns.childElementCount;
    $('noTrend').hidden = !empty;
    $('trend').hidden = empty;
    $('bars').setAttribute('viewBox', `0 0 ${width} 100`);
    $('bars').replaceChildren(columns);
    $('trend').setAttribute('aria-valuemax', points.length);
    text('firstDay', formatDate(start));
    text('lastDay', start === end ? '' : formatDate(end));
    if (empty) {
      text('noTrend', emptySeriesText(trend));
      text('point', '');
    } else inspectPoint(selectedPoint < 0 ? points.length - 1 : selectedPoint);
  }
  function inspectPoint(index) {
    points[selectedPoint]?.bar?.classList.remove('selected');
    selectedPoint = Math.max(0, Math.min(points.length - 1, index));
    const point = points[selectedPoint];
    point.bar?.classList.add('selected');
    const title = `${formatDate(point.date)}: ${money(point.cost)}`;
    text('point', title);
    $('trend').setAttribute('aria-valuenow', selectedPoint + 1);
    $('trend').setAttribute('aria-valuetext', title);
  }

  $('refreshReport').onclick = load;
  $('period').onchange = ({ target }) => {
    clearTimeout(dateTimer);
    dateTimer = null;
    const custom = target.value === 'custom';
    $('dates').hidden = !custom;
    if (custom && !$('from').value && !$('to').value) $('from').value = $('to').value = iso(new Date());
    load();
  };
  $('dates').oninput = () => {
    clear();
    clearTimeout(dateTimer);
    dateTimer = setTimeout(() => { dateTimer = null; load(); }, 350);
  };
  $('reportKey').onchange = event => {
    reportKey = event.target.value;
    renderKeyStatus();
    load();
  };
  $('trend').onkeydown = event => {
    const keys = { ArrowLeft: -1, ArrowDown: -1, ArrowRight: 1, ArrowUp: 1, Home: -points.length, End: points.length };
    if (!Object.hasOwn(keys, event.key)) return;
    event.preventDefault();
    inspectPoint(selectedPoint + keys[event.key]);
  };
  $('trend').onpointermove = $('trend').onpointerdown = event => {
    const bounds = $('bars').getBoundingClientRect();
    const index = Math.floor((event.clientX - bounds.left) * points.length / bounds.width);
    if (index !== selectedPoint) inspectPoint(index);
  };

  return { start, stop, reset, clear, load, render, renderKeys, syncActions };
}
