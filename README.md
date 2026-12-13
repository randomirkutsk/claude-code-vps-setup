# Claude Code на VPS — автоустановщик

Один идемпотентный скрипт `setup-claude.sh`, который на свежем Linux-VPS:

- ставит **Claude Code без Node.js** (нативный бинарник);
- ставит и настраивает **tmux** — сессия переживает обрыв SSH;
- создаёт команду-обёртку **`cc`**: ты пишешь `cc` → попадаешь в постоянную сессию с Claude Code, отключился/переподключился → снова `cc` и ты там же. Руками tmux дёргать не надо;
- прописывает PATH и (по желанию) API-ключ;
- безопасен для повторного запуска (не дублирует строки, обновляет Claude Code).

---

## Защита нового сервера одной командой (с любого компьютера)

Запускается **на твоём компьютере**, не на сервере. Скрипт спросит IP, порт, имя сервера и
новый SSH-порт; пароль root из письма хостинга вводится **один раз**, когда его попросит ssh.
Дальше всё по ключу.

**Windows** (PowerShell):

```powershell
irm https://raw.githubusercontent.com/randomirkutsk/claude-code-vps-setup/main/secure-server.ps1 | iex
```

**macOS / Linux**:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/randomirkutsk/claude-code-vps-setup/main/secure-server.sh)
```

Что делает:

- создаёт SSH-ключ `~/.ssh/<имя>` и кладёт его на сервер; проверяет, что вход по ключу работает;
- **отключает вход по паролю** (только ключ), root — только по ключу;
- по желанию меняет SSH-порт безопасно: сначала сервер слушает старый и новый порт, старый закрывается, только когда вход через новый проверен;
- **файрвол ufw: всё входящее закрыто, кроме SSH** (и портов, которые ты сам укажешь, например `80,443`);
- fail2ban (бан за перебор паролей), автообновления безопасности, безопасные параметры ядра, swap 2 ГБ при RAM < 2 ГБ;
- добавляет в `~/.ssh/config` запись `Host <имя>` → дальше просто `ssh <имя>` и VS Code Remote-SSH;
- по желанию сразу ставит Claude Code (`setup-claude.sh`);
- по желанию поднимает **VPN (Xray)** и выдаёт ссылки для приложений — см. ниже.

### VPN (Xray): два профиля на порту 443

На вопрос «Поднять VPN?» ответь `y` (или параметр `-Vpn` / `--vpn`). Скрипт `setup-xray.sh`:

- ставит Xray официальным установщиком XTLS и открывает в файрволе только `443/tcp`;
- делает **два профиля на одном порту 443**:
  1. **Reality** (VLESS + TCP + Vision) — основной, самый быстрый;
  2. **XHTTP** (VLESS + XHTTP + Reality) — запасной, если первый блокируют;
- маскировка под `j.sni-644-default.ssl.fastly.net` (изменить: `-VpnSni` / `--vpn-sni`);
- **торренты через VPN заблокированы**, доступ через VPN к локальным адресам сервера закрыт;
- печатает ссылки `vless://…` и QR-коды для телефона, сохраняет ссылки в `~/.ssh/<имя>-vpn.txt`.

Ссылку копируешь и вставляешь в приложение (импорт из буфера): **Hiddify** (все системы),
**v2rayN** (Windows), **v2rayNG** (Android), **Streisand / V2Box / Happ** (iPhone, Mac).

Повторный запуск не меняет ключи — выданные ссылки продолжают работать.
Показать ссылки снова (на сервере): `bash ~/setup-xray.sh`.

### Маршрутизация для INCY: сайты РФ напрямую, остальное через VPN

Скрипт выдаёт ещё одну ссылку (и QR):

```
incy://autorouting/onadd/https://raw.githubusercontent.com/randomirkutsk/claude-code-vps-setup/main/incy-routing.json
```

Открой её на устройстве с INCY (например, отправь себе в Telegram и нажми) или отсканируй QR —
INCY добавит профиль маршрутизации [`incy-routing.json`](incy-routing.json) и включит его:

- **напрямую**: российские сайты и сервисы — базы
  [roscomvpn-geosite](https://github.com/hydraponique/roscomvpn-geosite) (`category-ru`, `whitelist`)
  и зоны `.ru`, `.рф`, `.su`; российские IP — [roscomvpn-geoip](https://github.com/hydraponique/roscomvpn-geoip)
  (`direct`, `whitelist`); локальные сети;
- **через VPN**: всё остальное.

Профиль один для всех серверов и лежит в этом репозитории. INCY сам проверяет обновления
(по умолчанию раз в сутки): чтобы поменять правила у всех клиентов, правишь `incy-routing.json`
и увеличиваешь `LastUpdated` (текущее время в Unix-формате).

Проверка: с включённым VPN [yandex.ru/internet](https://yandex.ru/internet) должен показать твой
обычный IP и провайдера (напрямую), а [ipinfo.io](https://ipinfo.io) — IP сервера (через VPN).
Не проверяй по 2ip.ru и ifconfig.me: 2ip.ru размещён в Германии, а ifconfig.me и api.ipify.org
базы специально пускают напрямую (по ним российские приложения проверяют, включён ли VPN).
Если и Яндекс показывает IP сервера: в INCY открой профиль «RU direct» → «Обновить сейчас»,
проверь, что у профиля нет красного восклицательного знака (базы скачались), что маршрутизация
включена, и переподключи VPN.

Защита от потери доступа: без рабочего ключа пароли не отключаются; ошибка в конфиге SSH —
автоматический откат; перед применением показывается план и список служб, которые станут недоступны.
Поддерживаются Debian и Ubuntu. Аварийный вход — консоль (VNC) в панели хостинга.
Важно: порты, опубликованные Docker (`-p`), обходят ufw.

Без вопросов, всё параметрами (Windows):

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/randomirkutsk/claude-code-vps-setup/main/secure-server.ps1))) -Server 203.0.113.10 -Name client1 -NewPort 5322 -InstallClaude -Vpn -Yes
```

macOS / Linux:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/randomirkutsk/claude-code-vps-setup/main/secure-server.sh) --server 203.0.113.10 --name client1 --new-port 5322 --install-claude --vpn --yes
```

---

## Требования к VPS

Сам Claude Code лёгкий — модель работает на серверах Anthropic, на VPS только CLI + сетевые запросы. Мощность определяется твоим проектом и агентом VSCode Remote-SSH (node-процесс, ~200–500 МБ).

| Сценарий | vCPU | RAM | Диск (SSD) |
|---|---|---|---|
| Минимум (лёгкие проекты, скрипты) | 1 | 1 ГБ + swap | 20 ГБ |
| Рекомендуется (комфортно + VSCode Remote-SSH) | 2 | 4 ГБ | 40–80 ГБ |
| Тяжёлые сборки (большой node_modules, Docker, монорепо) | 4 | 8 ГБ | 80+ ГБ |

- **RAM — главное.** На 1 ГБ обязательно добавь swap (см. ниже), иначе сборка/VSCode-агент словят OOM.
- **Диск** — SSD/NVMe, не HDD. `node_modules` и кэши съедают гигабайты.
- **Архитектура** — x86_64 или ARM (arm64), обе поддерживаются.
- **Сеть** — исходящий HTTPS к `api.anthropic.com` / `claude.ai`.
- ОС: Ubuntu/Debian, также Fedora/CentOS/RHEL, Alpine, Arch (скрипт сам определяет apt/dnf/yum/apk/pacman).

Swap на слабом VPS (разово):

```bash
sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile
sudo mkswap /swapfile && sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
```

---

## Шаг 1. Один раз: залить скрипт на GitHub

Вариант А — репозиторий:

```bash
# локально, в папке со скриптом
git init && git add setup-claude.sh README.md
git commit -m "Claude Code VPS installer"
gh repo create claude-vps --public --source=. --push     # нужен gh CLI, либо создай репо вручную
```

Вариант Б (быстрее) — Gist: https://gist.github.com → вставь `setup-claude.sh` → возьми ссылку **Raw**.

> Ключ `ANTHROPIC_API_KEY` в скрипт НЕ вшивай — он передаётся переменной окружения и в репозиторий не попадает. Если сомневаешься — делай репозиторий приватным.

## Шаг 2. На каждом новом сервере: запуск одной командой

Репозиторий уже создан — команды ниже готовы к запуску as-is.

Безопаснее — скачать, глянуть, запустить:

```bash
curl -fsSL -o setup-claude.sh https://raw.githubusercontent.com/randomirkutsk/claude-code-vps-setup/main/setup-claude.sh
less setup-claude.sh      # по желанию — посмотреть, что внутри
bash setup-claude.sh
```

Одной строкой (через подписку/OAuth, ключ зададим потом):

```bash
curl -fsSL https://raw.githubusercontent.com/randomirkutsk/claude-code-vps-setup/main/setup-claude.sh | bash
```

Сразу с API-ключом:

```bash
export ANTHROPIC_API_KEY=sk-ant-...
curl -fsSL https://raw.githubusercontent.com/randomirkutsk/claude-code-vps-setup/main/setup-claude.sh | bash
```

## Шаг 3. Пользоваться

```bash
source ~/.bashrc   # один раз после установки (или просто переподключись по SSH)
cc                 # зайти в постоянную сессию с Claude Code
```

- Отцепиться, НЕ закрывая сессию: `Ctrl-b`, затем `d`.
- Вернуться (хоть после обрыва SSH, хоть из VSCode-терминала): снова `cc`.
- Сессию запускай из корня нужного проекта — Claude Code работает в текущей папке.

## Авторизация

- **Подписка (OAuth):** при первом `cc` появится ссылка. В связке с VSCode Remote-SSH порт `localhost` пробрасывается на твою машину — открой ссылку в локальном браузере. Если проброс не сработал — используй ручной режим (вставить код обратно в терминал).
- **API-ключ:** `console.anthropic.com` → ключ. Задаётся переменной `ANTHROPIC_API_KEY` (скрипт кладёт её в `~/.config/claude-code/env`, права 600).

## Повторный запуск / обновление

Скрипт идемпотентный — гоняй сколько угодно: Claude Code обновится, строки в `~/.bashrc` не задвоятся. Обновить только Claude Code можно и напрямую: `claude update`.

---

## Возможные проблемы и решения

| Симптом | Причина | Решение |
|---|---|---|
| `claude: command not found` сразу после установки | PATH не подхватился в текущей сессии | `source ~/.bashrc` или переподключись по SSH |
| При `cc` висит ссылка, браузера нет | headless-сервер, OAuth | открой ссылку в локальном браузере (порт пробрасывает VSCode), либо задай `ANTHROPIC_API_KEY` |
| Процесс убивается во время сборки | нехватка RAM (OOM) | добавь swap (см. выше) или возьми VPS с большей RAM |
| `tmux: command not found` / не ставится | нет sudo или непривычный дистрибутив | запусти из-под root, либо поставь tmux вручную |
| `sessions should be nested with care` | запустил `cc` внутри tmux | скрипт это ловит и просто запускает claude в текущем окне — нормально |
| VSCode-терминал закрылся при обрыве | потерян только терминал, сессия жива | переподключись и снова `cc` |
| Не качается установщик / API недоступно | фаервол режет исходящий HTTPS | открой доступ к `api.anthropic.com` и `claude.ai` (443) |
| Ключ «засветился» в истории | `export ANTHROPIC_API_KEY=...` попал в history | смени ключ в консоли Anthropic, храни только в `~/.config/claude-code/env` |
| `npm`/Node ошибки | не тот путь установки | этот скрипт ставит нативный бинарник, Node не нужен вообще |

## Автономный режим (опционально)

Если нужно, чтобы Claude не ждал тебя в интерактиве, а выполнял задачу в фоне — это headless-режим:

```bash
claude -p "твоя задача" --dangerously-skip-permissions   # осторожно с флагом прав
```

Такой запуск можно завернуть в systemd-сервис или cron. Это отдельный сценарий — здесь основной упор на интерактивную работу через `cc` + tmux.
