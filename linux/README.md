# WikiVibe для Linux

**Preview 1** рассчитан на MX Linux 25.3 / Debian 13, `amd64`, Xfce и X11. Виджет закрепляется у правого верхнего края основного экрана, показывает баланс, а по клику открывает окно аккаунта. Раскладка виджета на Wayland не проверена. Интерфейс Linux-сборки пока англоязычный.

## Установка

В [GitHub Actions](https://github.com/AlexMi64/wikivibe-api/actions/workflows/linux.yml?query=branch%3Alinux-port) откройте последний успешный запуск и скачайте артефакт `WikiVibe-Linux-amd64`. После распаковки выполните в его каталоге:

```sh
sha256sum -c wikivibe-linux_0.1.0~preview.1_amd64.deb.sha256
sudo apt install ./wikivibe-linux_0.1.0~preview.1_amd64.deb
```

Откройте **WikiVibe** из меню приложений или запустите `wikivibe-linux`. Отдельно устанавливать Node.js не нужно. Для входа требуется разблокируемое системное хранилище Secret Service (например, GNOME Keyring).

1. Нажмите **Sign in** и войдите в браузере. Сессия приложения хранится в Secret Service; баланс обновляется автоматически.
2. Нажмите кнопку обновления рядом с **API key**, выберите ключ и шлюз. **Load models** загружает каталог, доступный этому ключу.
3. Отметьте установленных агентов, нажмите **Preview setup** и просмотрите изменения. До нажатия **Apply** конфиги не записываются. Для отката есть **Preview restore**. Поддерживаются Codex, oh-my-pi, OpenCode, Claude Code, Pi, Qwen Code и Droid; клиент их не устанавливает.

Закрытие окна аккаунта сохраняет виджет; кнопка выхода из приложения в шапке закрывает оба окна. Для новых версий устанавливайте новый `.deb`. Канал Sparkle обслуживает только macOS.

## Сборка

На `amd64` Linux с `curl`, `xz-utils`, `dpkg-dev` и Python 3:

```sh
python3 -B -m unittest discover -s linux -p 'test_*.py'
sh linux/build-deb.sh
```

Пакет и SHA-256 создаются в `build/linux/`. Сборка скачивает закреплённый Node.js 22 и проверяет SHA-256 до распаковки. AgentSetup берётся из тех же исходников, что и в приложении macOS.
