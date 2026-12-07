# Security policy / Политика безопасности

## Supported versions / Поддерживаемые версии

Only the latest published Preview build from
[Releases](https://github.com/wikivibe-dev/wikivibe-desktop/releases) is supported.
Older previews are not patched; install the current build before reporting a defect.

Поддерживается только последняя опубликованная Preview-сборка из
[Releases](https://github.com/wikivibe-dev/wikivibe-desktop/releases).
Старые превью не обновляются; перед сообщением об ошибке установите актуальную сборку.

## Reporting a vulnerability / Как сообщить об уязвимости

Use GitHub's private reporting: **Security → Report a vulnerability**
(<https://github.com/wikivibe-dev/wikivibe-desktop/security/advisories/new>).
Do not open a public issue for a security problem.

Используйте приватный отчёт GitHub: **Security → Report a vulnerability**
(<https://github.com/wikivibe-dev/wikivibe-desktop/security/advisories/new>).
Не открывайте публичный issue для проблемы безопасности.

Include the affected build, macOS version, reproduction steps and impact.
Never include account tokens, API keys, cookies, keychain contents or personal data;
redact logs before attaching them. The maintainers do not need access to your account,
working API keys or production backend to investigate a report.

Укажите затронутую сборку, версию macOS, шаги воспроизведения и последствия.
Не прикладывайте токены сессии, API-ключи, cookies, содержимое Keychain и персональные
данные; вычищайте логи. Для разбора не нужен доступ к вашему аккаунту, рабочим ключам
или production-бэкенду.

## Scope / Область

In scope: the macOS app in this repository, its sign-in flow (PKCE + loopback callback),
keychain storage, agent configuration writes and the signed update feed.
Out of scope: the WikiVibe backend, the website and third-party agent clients;
report those to their own owners.

В области: macOS-приложение из этого репозитория, вход (PKCE + loopback callback),
хранение сессии в Keychain, запись настроек агентов и подписанный канал обновлений.
Вне области: бэкенд WikiVibe, сайт и сторонние клиенты агентов — сообщайте их владельцам.