function createI18n({ all, label }, account) {
  const languages = { ru: 'Русский', en: 'English', 'zh-CN': '简体中文' };
  const agents = {
    codex: 'Codex', omp: 'oh-my-pi', opencode: 'OpenCode', claude: 'Claude Code',
    pi: 'Pi', qwen: 'Qwen Code', droid: 'Droid'
  };
  const strings = {
    opening: ['Открываем WikiVibe…', 'Opening WikiVibe…', '正在打开 WikiVibe…'],
    retry: ['Повторить попытку', 'Try again', '重试'],
    welcome: ['Войдите, чтобы проверить баланс, посмотреть расходы и настроить ИИ-агентов.', 'Sign in to check your balance, review spending and set up AI agents.', '登录后即可查看余额和支出，配置 AI 智能体。'],
    guestSpeedHint: ['Выбрать модели для виджета', 'Choose models for the widget', '选择小组件显示的模型'],
    guestSettingsHint: ['Виджет, тема и язык', 'Widget, theme and language', '小组件、主题和语言'],
    signIn: ['Войти в WikiVibe', 'Sign in to WikiVibe', '登录 WikiVibe'],
    waiting: ['Завершите вход в браузере. Это окно можно оставить открытым.', 'Finish signing in in your browser. You can leave this window open.', '请在浏览器中完成登录。可以保持此窗口打开。'],
    signOut: ['Выйти', 'Sign out', '退出登录'],
    signingOut: ['Выходим из аккаунта…', 'Signing out…', '正在退出登录…'],
    cancel: ['Отмена', 'Cancel', '取消'],
    close: ['Закрыть', 'Close', '关闭'],
    website: ['Сайт WikiVibe', 'WikiVibe website', 'WikiVibe 官网'],
    navigation: ['Разделы', 'Navigation', '导航'],
    account: ['Аккаунт', 'Account', '账户'],
    report: ['Статистика', 'Statistics', '统计'],
    speed: ['Скорость моделей', 'Model speed', '模型速度'],
    agents: ['Агенты', 'Agents', '智能体'],
    settings: ['Настройки', 'Settings', '设置'],
    stale: ['Не удалось обновить аккаунт. Показаны последние доступные данные.', 'Could not refresh the account. Showing the last available data.', '账户刷新失败，显示上次可用的数据。'],
    updated: ['Обновлено', 'Updated', '更新时间'],
    refresh: ['Обновить', 'Refresh', '刷新'],
    loading: ['Загрузка…', 'Loading…', '正在加载…'],
    balance: ['Баланс', 'Balance', '余额'],
    bonus: ['Бонусы', 'Bonus', '奖励余额'],
    frozen: ['Заморожено', 'Frozen', '冻结金额'],
    topUp: ['Пополнить', 'Top up', '充值'],
    expenses: ['Расходы', 'Spending', '支出'],
    today: ['Сегодня', 'Today', '今天'],
    allTime: ['За всё время', 'All time', '累计'],
    period: ['Период', 'Period', '时间范围'],
    week: ['7 дней', '7 days', '7 天'],
    month: ['30 дней', '30 days', '30 天'],
    custom: ['Даты', 'Custom', '自定义'],
    from: ['С', 'From', '从'],
    to: ['По', 'To', '到'],
    invalidDates: ['Выберите до 366 дней включительно. Начало не позже конца, конец не позже сегодня.', 'Select up to 366 days. The end must be on or after the start and no later than today.', '请选择不超过 366 天的日期范围。结束日期不能早于开始日期或晚于今天。'],
    requests: ['Запросы', 'Requests', '请求数'],
    tokens: ['Токены', 'Tokens', '令牌数'],
    forecast: ['Хватит на', 'Balance lasts', '预计可用'],
    balanceForecast: ['Прогноз баланса', 'Balance forecast', '余额预测'],
    forecastHint: ['Прогноз для всего аккаунта по расходам за 7 полных дней.', 'The forecast uses spending across the account over the last 7 full days.', '预测根据整个账户过去 7 个完整日的支出计算。'],
    keyTotals: ['Для одного ключа доступны только итоги. Выберите «Все ключи», чтобы увидеть расходы по дням и моделям.', 'Only totals are available for one key. Select All keys to see spending by day and model.', '单个密钥仅提供汇总数据。选择“所有密钥”可按天和模型查看支出。'],
    daily: ['Расходы по дням', 'Daily spending', '每日支出'],
    chartHint: ['Выбор дня на графике расходов', 'Day in spending chart', '选择支出图中的日期'],
    byModel: ['По моделям', 'By model', '按模型'],
    noData: ['Нет данных за этот период', 'No data for this period', '此期间暂无数据'],
    dataUnavailable: ['Данные недоступны. Обновите отчёт позже.', 'Data unavailable. Refresh the report later.', '数据暂不可用，请稍后刷新报表。'],
    speedHint: ['Выберите до трёх моделей для виджета. Средние значения шлюза за 24 часа: токены в секунду (TPS) и время до первого токена (TTFT). Ключ не нужен.', 'Choose up to three models for the widget. Gateway averages over 24 hours: tokens per second (TPS) and time to first token (TTFT). No API key needed.', '为小组件选择最多三个模型。显示网关过去 24 小时的平均每秒令牌数 (TPS) 和首个令牌延迟 (TTFT)。无需 API 密钥。'],
    speedEmpty: ['Выберите модели, чтобы видеть их скорость при наведении на виджет.', 'Choose models to see their speed when you hover over the widget.', '选择模型后，将鼠标悬停在小组件上即可查看速度。'],
    chooseModels: ['Выбрать модели', 'Choose models', '选择模型'],
    model: ['Модель', 'Model', '模型'],
    samples: ['Замеры', 'Samples', '样本数'],
    remove: ['Убрать модель', 'Remove model', '移除模型'],
    catalog: ['Каталог моделей', 'Model catalog', '模型目录'],
    refreshCatalog: ['Обновить каталог', 'Refresh catalog', '刷新目录'],
    search: ['Поиск моделей', 'Search models', '搜索模型'],
    noMatch: ['Совпадений нет', 'No matches', '没有匹配的模型'],
    noModels: ['Нет доступных моделей', 'No models available', '没有可用模型'],
    clear: ['Снять выбор', 'Clear selection', '取消选择'],
    key: ['Ключ API', 'API key', 'API 密钥'],
    personal: ['Личный', 'Personal', '个人'],
    team: ['Командный', 'Team', '团队'],
    allKeys: ['Все ключи', 'All keys', '所有密钥'],
    refreshKeys: ['Обновить ключи', 'Refresh keys', '刷新密钥'],
    noKeys: ['Нет активных ключей. Создайте ключ на сайте WikiVibe.', 'No usable keys. Create a key on the WikiVibe website.', '没有可用密钥。请在 WikiVibe 网站上创建密钥。'],
    personalUnavailable: ['Личные ключи не удалось загрузить. Обновите список ключей.', 'Could not load personal keys. Refresh the key list.', '无法加载个人密钥，请刷新密钥列表。'],
    teamUnavailable: ['Командные ключи не удалось загрузить. Обновите список ключей.', 'Could not load team keys. Refresh the key list.', '无法加载团队密钥，请刷新密钥列表。'],
    missingKey: ['Ключ недоступен. Выберите другой.', 'Key unavailable. Choose another key.', '该密钥不可用，请选择其他密钥。'],
    selectKey: ['Выберите ключ', 'Select a key', '选择密钥'],
    gateway: ['Шлюз', 'Gateway', '网关'],
    chooseAgents: ['Каких агентов настроить', 'Agents to configure', '选择要配置的智能体'],
    installation: ['Установка:', 'Installation:', '安装指南：'],
    models: ['Модели', 'Models', '模型'],
    loadModels: ['Загрузить модели', 'Load models', '加载模型'],
    modelHint: ['Загрузите модели ключа и отметьте нужные для настройки.', 'Load the models for this key, then select the ones to configure.', '加载此密钥的模型，然后选择要配置的模型。'],
    preview: ['Проверить изменения', 'Review changes', '预览更改'],
    previewRestore: ['Проверить откат', 'Review restore', '预览还原'],
    apply: ['Применить', 'Apply', '应用'],
    restore: ['Восстановить', 'Restore', '还原'],
    checking: ['Проверяем файлы конфигурации…', 'Checking configuration files…', '正在检查配置文件…'],
    applying: ['Ожидаем подтверждения и записи файлов…', 'Waiting for confirmation and file updates…', '正在等待确认并更新文件…'],
    noChanges: ['Нет изменений для применения.', 'No changes to apply.', '没有可应用的更改。'],
    noTicket: ['Изменения не подтверждены. Проверьте конфигурацию заново.', 'Changes cannot be applied. Review the configuration again.', '暂时无法应用更改，请重新预览。'],
    secretOnDisk: ['После изменения файл может содержать ключ API.', 'This file may contain an API key after the change.', '更改后此文件可能包含 API 密钥。'],
    manualEdits: ['Если вы меняли файлы вручную после настройки, сохраните свою копию. Повторное применение не вернёт возможность автоматического отката.', 'If you edited the files after setup, keep a separate copy. Applying again will not re-enable automatic restore.', '如果您在配置后手动修改了文件，请单独备份。重新应用不会恢复自动还原功能。'],
    changed: ['Обновлено файлов:', 'Files updated:', '已更新文件数：'],
    widget: ['Виджет', 'Widget', '小组件'],
    visible: ['Показывать на рабочем столе', 'Show on desktop', '在桌面显示'],
    topmost: ['Поверх всех окон', 'Always on top', '始终置顶'],
    scale: ['Размер', 'Size', '大小'],
    metric: ['При наведении', 'On hover', '悬停时显示'],
    spentToday: ['Расходы сегодня', 'Spending today', '今日支出'],
    spentMonth: ['Расходы с начала месяца', 'Spending this month', '本月支出'],
    dailyRequests: ['Запросы сегодня', 'Requests today', '今日请求数'],
    dailyTokens: ['Токены сегодня', 'Tokens today', '今日令牌数'],
    none: ['Скрыть показатель', 'Hide metric', '隐藏指标'],
    appearance: ['Интерфейс', 'Interface', '界面'],
    about: ['О программе', 'About', '关于'],
    releases: ['Релизы на GitHub', 'GitHub releases', 'GitHub 发布版本'],
    theme: ['Тема', 'Theme', '主题'],
    dark: ['Тёмная', 'Dark', '深色'],
    gray: ['Серая', 'Gray', '灰色'],
    light: ['Светлая', 'Light', '浅色'],
    language: ['Язык', 'Language', '语言'],
    saving: ['Сохранение…', 'Saving…', '正在保存…']
  };
  const errors = {
    offline: ['Нет связи с WikiVibe. Проверьте подключение и повторите попытку.', 'Could not reach WikiVibe. Check your connection and try again.', '无法连接 WikiVibe。请检查网络连接后重试。'],
    unauthorized: ['Сеанс истёк. Войдите снова.', 'Your session expired. Sign in again.', '会话已过期，请重新登录。'],
    invalid: ['Не удалось обработать данные. Проверьте выбор и повторите попытку.', 'Could not process the data. Check your selection and try again.', '无法处理数据，请检查所选内容后重试。'],
    storage: ['Не удалось прочитать или сохранить данные на этом компьютере.', 'Could not read or save data on this computer.', '无法在此计算机上读取或保存数据。'],
    cancelled: ['Действие отменено.', 'Action cancelled.', '操作已取消。'],
    timeout: ['Время ожидания истекло. Повторите попытку.', 'The request timed out. Try again.', '请求超时，请重试。'],
    browser: ['Не удалось открыть браузер. Проверьте браузер по умолчанию.', 'Could not open the browser. Check your default browser.', '无法打开浏览器，请检查默认浏览器设置。'],
    unavailable: ['Сервис недоступен. Повторите попытку позже.', 'Service unavailable. Try again later.', '服务不可用，请稍后重试。'],
    busy: ['Другая операция ещё не завершена. Повторите попытку позже.', 'Another operation is in progress. Try again shortly.', '另一操作正在进行，请稍后重试。'],
    conflict: ['Конфигурация изменилась. Проверьте изменения заново.', 'Configuration changed. Review the changes again.', '配置已更改，请重新预览。'],
    node: ['Для настройки агентов нужен совместимый Node.js в Program Files.', 'Agent setup requires a compatible Node.js installation in Program Files.', '配置智能体需要安装在 Program Files 中的兼容版 Node.js。'],
    noCompatibleModels: ['Нет совместимых моделей.', 'No compatible models.', '没有兼容的模型。'],
    incompatibleProtocol: ['Выбранный ключ не поддерживает протокол этого агента. Выберите другой ключ.', 'The selected key does not support this agent’s protocol. Choose another key.', '所选密钥不支持此智能体的协议，请选择其他密钥。'],
    invalidConfiguration: ['Не удалось прочитать текущую конфигурацию.', 'Could not read the current configuration.', '无法读取当前配置。'],
    unsafePath: ['Небезопасный путь к файлу конфигурации.', 'Unsafe configuration file path.', '配置文件路径不安全。'],
    failed: ['Не удалось настроить агента.', 'Agent setup failed.', '智能体配置失败。']
  };

  let column = 1, format;
  const t = key => strings[key][column];
  const agentName = id => Object.hasOwn(agents, id) ? agents[id] : t('agents');
  function keyName({ scope, name, id }) {
    const code = `#${id}`;
    return `${t(scope)} · ${name && name !== code ? `${name} ${code}` : code}`;
  }
  function errorText(code, fallback = 'unavailable') {
    if (!code && fallback === 'unavailable') return '';
    if (code === 'nodeMissing') code = 'node';
    if (code === 'locked') code = 'busy';
    return errors[Object.hasOwn(errors, code) ? code : fallback][column];
  }
  function localize(lang) {
    // Before ready succeeds there is no native language preference yet.
    if (!lang) {
      const primary = navigator.language.split('-')[0];
      lang = Object.keys(languages).find(id => id.split('-')[0] === primary) || 'en';
    }
    column = Object.keys(languages).indexOf(lang);
    document.documentElement.lang = lang;
    for (const node of all('[data-i18n]')) node.textContent = t(node.dataset.i18n);
    for (const node of all('[data-label]')) label(node, t(node.dataset.label));
    for (const input of all('[data-search]')) {
      input.placeholder = t(input.dataset.search);
      input.setAttribute('aria-label', input.placeholder);
    }
    const number = options => new Intl.NumberFormat(lang, options);
    format = {
      amount: number({ minimumFractionDigits: 2, maximumFractionDigits: 2 }),
      count: number({ maximumFractionDigits: 0 }),
      rate: number({ maximumFractionDigits: 2 }),
      days: number({ style: 'unit', unit: 'day', maximumFractionDigits: 1 }),
      seconds: number({ style: 'unit', unit: 'second', maximumFractionDigits: 3 }),
      date: new Intl.DateTimeFormat(lang, { dateStyle: 'medium', timeZone: 'UTC' }),
      time: new Intl.DateTimeFormat(lang, { dateStyle: 'short', timeStyle: 'short' })
    };
  }
  function number(value, kind) {
    return Number.isFinite(value) ? format[kind].format(value) : '—';
  }
  function money(value) {
    if (!Number.isFinite(value)) return '—';
    const { symbol, unit } = account() || {};
    const amount = number(value, 'amount');
    return symbol ? symbol + amount : unit ? `${amount} ${unit}` : amount;
  }
  function timestamp(ms) {
    return Number.isFinite(ms) ? format.time.format(ms) : '';
  }
  const date = ms => format.date.format(ms);
  return { languages, agents, t, agentName, keyName, errorText, localize, number, money, timestamp, date };
}
