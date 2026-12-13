#!/usr/bin/env bash
#
# secure-server.sh — защита нового VPS с macOS / Linux (то же, что secure-server.ps1).
#
# Запуск одной командой (скрипт задаст вопросы):
#   bash <(curl -fsSL https://raw.githubusercontent.com/randomirkutsk/claude-code-vps-setup/main/secure-server.sh)
#
# Без вопросов:
#   bash <(curl -fsSL https://raw.githubusercontent.com/randomirkutsk/claude-code-vps-setup/main/secure-server.sh) \
#     --server 203.0.113.10 --name client1 --new-port 5322 --extra-ports 80,443 --install-claude --vpn --yes
#
# --vpn: VPN Xray с двумя профилями (Reality и XHTTP) на порту 443 и ссылки для приложений
#        (--vpn-port N, --vpn-sni ДОМЕН — изменить порт и сайт для маскировки).
# Пароль от хостинга вводится ОДИН раз — когда его попросит ssh; он нигде не сохраняется.
# Совместим с bash 3.2 (macOS).

REPO_RAW="https://raw.githubusercontent.com/randomirkutsk/claude-code-vps-setup/main"

if [ -t 1 ]; then
  C_B=$'\033[1;36m'; C_G=$'\033[1;32m'; C_Y=$'\033[1;33m'; C_R=$'\033[1;31m'; C_0=$'\033[0m'
else
  C_B=''; C_G=''; C_Y=''; C_R=''; C_0=''
fi
step() { printf '%s[setup]%s %s\n' "$C_B" "$C_0" "$*"; }
ok()   { printf '%s[ok]%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '%s[warn]%s %s\n' "$C_Y" "$C_0" "$*"; }
die()  { printf '%s[error]%s %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }
trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }

RE_SERVER='^[A-Za-z0-9][A-Za-z0-9.:-]*$'
RE_NAME='^[A-Za-z0-9][A-Za-z0-9._-]*$'
RE_USER='^[a-z_][a-z0-9_.-]*$'
RE_EXTRA='^([0-9]{1,5})(:([0-9]{1,5}))?(/(tcp|udp))?$'

chk_server() { [[ "$1" =~ $RE_SERVER ]]; }
chk_user()   { [[ "$1" =~ $RE_USER ]]; }
chk_port()   { [[ "$1" =~ ^[0-9]{1,5}$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
chk_name()   { [[ "$1" =~ $RE_NAME ]] && ! foreign_host "$1"; }
chk_extra() {
  local e lo hi
  for e in $(printf '%s' "$1" | tr ',;' '  '); do
    [[ "$e" =~ $RE_EXTRA ]] || return 1
    lo="${BASH_REMATCH[1]}"; hi="${BASH_REMATCH[3]:-}"
    chk_port "$lo" || return 1
    if [ -n "$hi" ]; then
      chk_port "$hi" && [ "$hi" -gt "$lo" ] && [ -n "${BASH_REMATCH[5]:-}" ] || return 1
    fi
  done
  return 0
}

# ask VAR "вопрос" "по умолчанию" функция-проверки "подсказка" [разрешить_пустое]
ask() {
  local var="$1" prompt="$2" def="$3" check="$4" hint="$5" allow="${6:-0}" v i
  for i in 1 2 3 4 5; do
    if [ -n "$def" ]; then read -r -p "$prompt [$def]: " v || v=""; else read -r -p "$prompt: " v || v=""; fi
    v="$(trim "$v")"
    [ -n "$v" ] || v="$def"
    if [ -z "$v" ]; then
      if [ "$allow" = 1 ]; then printf -v "$var" '%s' ""; return 0; fi
      warn "Значение обязательно"; continue
    fi
    if [ -z "$check" ] || "$check" "$v"; then printf -v "$var" '%s' "$v"; return 0; fi
    warn "$hint"
  done
  die "Не получено корректное значение: $prompt"
}

confirm() {
  local q="$1" def="$2" a suffix
  if [ "$def" = y ]; then suffix="[Y/n]"; else suffix="[y/N]"; fi
  read -r -p "$q $suffix " a || a=""
  a="$(trim "$a")"
  [ -n "$a" ] || a="$def"
  case "$a" in y|Y|yes|YES|д|Д|да|Да|ДА) return 0 ;; *) return 1 ;; esac
}

# Есть ли в ~/.ssh/config чужая (не наша) запись Host с таким именем
foreign_host() {
  local cfg="$SSH_DIR/config"
  [ -f "$cfg" ] || return 1
  grep -qF "# >>> $1 (secure-server) >>>" "$cfg" && return 1
  grep -qiE "^[[:space:]]*Host[[:space:]]+(.*[[:space:]])?$1([[:space:]]|\$)" "$cfg"
}

# SSH_ARGS для порта $1; режим key (по ключу, без вопросов) или pass (по паролю)
ssh_args() {
  SSH_ARGS=(-n -F /dev/null -p "$1" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15
            -o ServerAliveInterval=30 -o LogLevel=ERROR)
  if [ -n "$KH_OPT" ]; then SSH_ARGS+=(-o "$KH_OPT"); fi
  if [ "${2:-key}" = pass ]; then
    SSH_ARGS+=(-o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive
               -o NumberOfPasswordPrompts=3)
  else
    SSH_ARGS+=(-i "$KEY_PATH" -o IdentitiesOnly=yes -o BatchMode=yes)
  fi
}

key_login_ok() {
  local out
  ssh_args "$1" key
  out="$(ssh "${SSH_ARGS[@]}" "$TARGET" 'echo VPS_KEY_OK' 2>/dev/null || true)"
  case "$out" in *VPS_KEY_OK*) return 0 ;; esac
  return 1
}

# Отвечает ли SSH на порту (без входа): печатает ok | hostkey (ключ сервера изменился) | down
ssh_state() {
  local out
  ssh_args "$1" key
  if out="$(ssh "${SSH_ARGS[@]}" -o PreferredAuthentications=none "$TARGET" true 2>&1)"; then echo ok; return; fi
  case "$out" in
    *"REMOTE HOST IDENTIFICATION HAS CHANGED"*|*"Host key verification failed"*) echo hostkey ;;
    *"Permission denied"*|*"No more authentication"*) echo ok ;;
    *) echo down; printf '%s\n' "$out" >&2 ;;
  esac
}

update_ssh_config() {
  local cfg="$SSH_DIR/config" begin="# >>> $NAME (secure-server) >>>" end="# <<< $NAME <<<" id tmp block
  if [ "$(dirname "$KEY_PATH")" = "$HOME/.ssh" ]; then id="~/.ssh/$(basename "$KEY_PATH")"; else id="$KEY_PATH"; fi
  case "$id" in *" "*) id="\"$id\"" ;; esac
  block="$begin
Host $NAME
    HostName $SERVER
    User $USER_NAME
    Port $FINAL_PORT
    IdentityFile $id
    IdentitiesOnly yes
    ServerAliveInterval 60
$end"
  touch "$cfg"; chmod 600 "$cfg" 2>/dev/null || true
  if grep -qF "$begin" "$cfg"; then
    tmp="$(mktemp)"
    BLOCK="$block" B="$begin" E="$end" awk '
      $0 == ENVIRON["B"] { skip = 1; print ENVIRON["BLOCK"]; next }
      skip && $0 == ENVIRON["E"] { skip = 0; next }
      !skip { print }' "$cfg" >"$tmp"
    cat "$tmp" >"$cfg"; rm -f "$tmp"
    CFG_STATE="обновлена"
  elif foreign_host "$NAME"; then
    warn "В $cfg уже есть Host $NAME (не от этого скрипта) — не трогаю."
    CFG_STATE=""
  else
    if [ -s "$cfg" ] && [ -n "$(tail -c 1 "$cfg")" ]; then echo >>"$cfg"; fi
    if [ -s "$cfg" ]; then echo >>"$cfg"; fi
    printf '%s\n' "$block" >>"$cfg"
    CFG_STATE="добавлена"
  fi
}

main() {
  set -euo pipefail

  SERVER=""; PORT=22; USER_NAME=root; NAME=""; NEW_PORT=""; EXTRA=""
  CLAUDE=""; YES=0; KEY_PATH=""; SSH_DIR=""; SCRIPT_DIR=""
  VPN=""; VPN_PORT=443; VPN_SNI=j.sni-644-default.ssl.fastly.net
  ASK_SERVER=1; ASK_PORT=1; ASK_USER=1; ASK_NAME=1; ASK_NEWPORT=1; ASK_EXTRA=1; ASK_CLAUDE=1; ASK_VPN=1

  while [ $# -gt 0 ]; do
    case "$1" in
      --server)        SERVER="${2:-}"; ASK_SERVER=0; shift 2 ;;
      --port)          PORT="${2:-}"; ASK_PORT=0; shift 2 ;;
      --user)          USER_NAME="${2:-}"; ASK_USER=0; shift 2 ;;
      --name)          NAME="${2:-}"; ASK_NAME=0; shift 2 ;;
      --new-port)      NEW_PORT="${2:-}"; ASK_NEWPORT=0; shift 2 ;;
      --extra-ports)   EXTRA="${2:-}"; ASK_EXTRA=0; shift 2 ;;
      --install-claude) CLAUDE=1; ASK_CLAUDE=0; shift ;;
      --no-claude)     CLAUDE=0; ASK_CLAUDE=0; shift ;;
      --key)           KEY_PATH="${2:-}"; shift 2 ;;
      --ssh-dir)       SSH_DIR="${2:-}"; shift 2 ;;
      --vpn)           VPN=1; ASK_VPN=0; shift ;;
      --no-vpn)        VPN=0; ASK_VPN=0; shift ;;
      --vpn-port)      VPN_PORT="${2:-}"; shift 2 ;;
      --vpn-sni)       VPN_SNI="${2:-}"; shift 2 ;;
      --script-dir)    SCRIPT_DIR="${2:-}"; shift 2 ;;
      -y|--yes)        YES=1; shift ;;
      -h|--help)       sed -n '2,16p' "${BASH_SOURCE[0]:-/dev/null}" 2>/dev/null || true; exit 0 ;;
      *)               die "Неизвестная опция: $1" ;;
    esac
  done
  if [ "$YES" = 1 ]; then
    ASK_SERVER=0; ASK_PORT=0; ASK_USER=0; ASK_NAME=0; ASK_NEWPORT=0; ASK_EXTRA=0; ASK_CLAUDE=0; ASK_VPN=0
  else
    # при запуске через "curl | bash" вопросы читаем с терминала
    if [ ! -t 0 ] && (: </dev/tty) 2>/dev/null; then exec </dev/tty; fi
  fi

  for t in ssh ssh-keygen; do
    command -v "$t" >/dev/null 2>&1 || die "Не найден $t — установите OpenSSH-клиент"
  done

  [ -n "$SSH_DIR" ] || SSH_DIR="$HOME/.ssh"
  KH_OPT=""
  if [ "$SSH_DIR" != "$HOME/.ssh" ]; then KH_OPT="UserKnownHostsFile=$SSH_DIR/known_hosts"; fi
  mkdir -p "$SSH_DIR"; chmod 700 "$SSH_DIR" 2>/dev/null || true

  echo
  printf '%s=== Защита сервера: SSH-ключ, вход только по ключу, файрвол ===%s\n' "$C_B" "$C_0"
  echo "Понадобятся IP сервера и пароль root из письма хостинга."
  echo

  # ---------- данные для подключения ----------
  if [ "$ASK_SERVER" = 1 ]; then ask SERVER "IP или домен сервера" "" chk_server "Пример: 203.0.113.10"; fi
  chk_server "$SERVER" || die "Не указан или неверный адрес сервера (--server)"
  if [ "$ASK_PORT" = 1 ]; then ask PORT "SSH-порт" "$PORT" chk_port "Порт — число от 1 до 65535"; fi
  chk_port "$PORT" || die "Неверный порт: $PORT"
  if [ "$ASK_USER" = 1 ]; then ask USER_NAME "Пользователь" "$USER_NAME" chk_user "Например: root"; fi
  chk_user "$USER_NAME" || die "Неверное имя пользователя: $USER_NAME"
  if [ -z "$NAME" ]; then NAME="vps-$(printf '%s' "$SERVER" | tr -c 'A-Za-z0-9' '-' | sed -e 's/--*/-/g' -e 's/^-//' -e 's/-$//')"; fi
  if [ "$ASK_NAME" = 1 ]; then
    ask NAME "Короткое имя сервера (потом: ssh ИМЯ)" "$NAME" chk_name "Латиница, цифры, точка, дефис; имя не должно быть занято в ~/.ssh/config"
  fi
  [[ "$NAME" =~ $RE_NAME ]] || die "Неверное имя: $NAME"
  if [ "$ASK_NEWPORT" = 1 ]; then
    ask NEW_PORT "SSH-порт после настройки (Enter — оставить $PORT, или другой, например 5322)" "$PORT" chk_port "Порт — число от 1 до 65535"
  fi
  TARGET_PORT="${NEW_PORT:-$PORT}"
  chk_port "$TARGET_PORT" || die "Неверный порт: $TARGET_PORT"
  if [ "$ASK_EXTRA" = 1 ]; then
    ask EXTRA "Открыть ещё порты? Через запятую, например 80,443 (Enter — только SSH)" "" chk_extra "Примеры: 80,443 или 51820/udp" 1
  fi
  EXTRA="$(printf '%s' "$EXTRA" | tr ';[:space:]' ',,' | sed -e 's/,,*/,/g' -e 's/^,//' -e 's/,$//')"
  if [ -n "$EXTRA" ]; then chk_extra "$EXTRA" || die "Неверные дополнительные порты: $EXTRA"; fi
  if [ "$ASK_CLAUDE" = 1 ]; then
    if confirm "Установить Claude Code на сервер?" y; then CLAUDE=1; else CLAUDE=0; fi
  fi
  [ -n "$CLAUDE" ] || CLAUDE=0
  if [ "$ASK_VPN" = 1 ]; then
    if confirm "Поднять VPN (Xray: Reality + XHTTP) и выдать ссылки для приложения?" y; then VPN=1; else VPN=0; fi
  fi
  [ -n "$VPN" ] || VPN=0
  if [ "$VPN" = 1 ]; then
    chk_port "$VPN_PORT" || die "Неверный порт VPN: $VPN_PORT"
    [[ "$VPN_SNI" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "Неверный SNI: $VPN_SNI"
    [ "$VPN_PORT" != "$TARGET_PORT" ] || die "SSH и VPN не могут работать на одном порту ($VPN_PORT) — выберите другой SSH-порт."
    case ",$EXTRA," in
      *",$VPN_PORT,"*|*",$VPN_PORT/tcp,"*) ;;
      *) EXTRA="${EXTRA:+$EXTRA,}$VPN_PORT/tcp" ;;
    esac
  fi

  [ -n "$KEY_PATH" ] || KEY_PATH="$SSH_DIR/$NAME"
  TARGET="$USER_NAME@$SERVER"

  echo
  echo "Сервер:          $TARGET, порт $PORT"
  echo "Имя:             $NAME   (подключение потом: ssh $NAME)"
  if [ -f "$KEY_PATH" ]; then echo "Ключ:            $KEY_PATH (уже есть)"; else echo "Ключ:            $KEY_PATH (будет создан)"; fi
  if [ "$TARGET_PORT" != "$PORT" ]; then echo "SSH-порт:        $PORT → $TARGET_PORT"; else echo "SSH-порт:        $PORT (без изменений)"; fi
  if [ -n "$EXTRA" ]; then echo "Открыто снаружи: только SSH + $EXTRA"; else echo "Открыто снаружи: только SSH"; fi
  echo "Вход по паролю:  будет отключён"
  if [ "$CLAUDE" = 1 ]; then echo "Claude Code:     установить"; else echo "Claude Code:     не ставить"; fi
  if [ "$VPN" = 1 ]; then echo "VPN (Xray):      Reality + XHTTP, порт $VPN_PORT/tcp, маскировка под $VPN_SNI"; else echo "VPN (Xray):      не ставить"; fi
  echo
  if [ "$YES" != 1 ] && ! confirm "Начать?" y; then warn "Отменено."; exit 0; fi

  # ---------- серверные скрипты: берём рядом или скачиваем, на сервер — через scp ----------
  command -v scp >/dev/null 2>&1 || die "Не найден scp — установите OpenSSH-клиент"
  FILES="harden-server.sh"
  if [ "$VPN" = 1 ]; then FILES="$FILES setup-xray.sh"; fi
  if [ -z "$SCRIPT_DIR" ]; then
    src="${BASH_SOURCE[0]:-}"
    case "$src" in
      */secure-server.sh|secure-server.sh)
        if [ -f "$(dirname "$src")/harden-server.sh" ]; then SCRIPT_DIR="$(dirname "$src")"; fi ;;
    esac
  fi
  if [ -z "$SCRIPT_DIR" ]; then
    step "Скачиваю серверные скрипты с GitHub..."
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vps-setup.XXXXXX")"
    trap 'rm -rf "$TMP_DIR"' EXIT
    for f in $FILES; do
      if command -v curl >/dev/null 2>&1; then
        curl -fsSL "$REPO_RAW/$f" -o "$TMP_DIR/$f" || die "Не удалось скачать $REPO_RAW/$f"
      else
        wget -qO "$TMP_DIR/$f" "$REPO_RAW/$f" || die "Не удалось скачать $REPO_RAW/$f"
      fi
    done
    SCRIPT_DIR="$TMP_DIR"
  fi
  LOCAL_FILES=(); REMOTE_FILES=""
  for f in $FILES; do
    [ -f "$SCRIPT_DIR/$f" ] || die "Нет файла $SCRIPT_DIR/$f"
    LOCAL_FILES+=("$SCRIPT_DIR/$f"); REMOTE_FILES="$REMOTE_FILES ~/$f"
  done

  # ---------- доступность ----------
  step "Подключаюсь к $SERVER..."
  st="$(ssh_state "$PORT")"
  if [ "$st" = down ] && [ "$TARGET_PORT" != "$PORT" ]; then
    st2="$(ssh_state "$TARGET_PORT" 2>/dev/null)"
    if [ "$st2" != down ]; then
      warn "Порт $PORT не отвечает, а $TARGET_PORT отвечает — похоже, порт уже сменён. Продолжаю через $TARGET_PORT."
      PORT="$TARGET_PORT"; st="$st2"
    fi
  fi
  [ "$st" != down ] || die "SSH на $SERVER:$PORT не отвечает. Проверьте IP, порт и что сервер запущен."
  if [ "$st" = hostkey ]; then
    if [ "$PORT" = 22 ]; then hk="$SERVER"; else hk="[$SERVER]:$PORT"; fi
    warn "Ключ сервера $hk отличается от сохранённого ранее. Так бывает после переустановки сервера — или если соединение кто-то перехватывает."
    if [ "$YES" = 1 ] || ! confirm "Сервер переустанавливали? Удалить старый ключ сервера и продолжить?" n; then
      die "Остановлено. Если сервер переустанавливали, удалите старый ключ: ssh-keygen -R \"$hk\""
    fi
    ssh-keygen -R "$hk" -f "$SSH_DIR/known_hosts" >/dev/null 2>&1 || true
    [ "$(ssh_state "$PORT")" = ok ] || die "Не удалось подключиться и после удаления старого ключа сервера."
    ok "Старый ключ сервера удалён"
  fi

  # ---------- ключ ----------
  if [ -f "$KEY_PATH" ]; then
    ok "Использую существующий ключ $KEY_PATH"
  else
    step "Создаю SSH-ключ $KEY_PATH"
    if [ -f "$KEY_PATH.pub" ]; then mv -f "$KEY_PATH.pub" "$KEY_PATH.pub.old"; fi
    ssh-keygen -q -t ed25519 -N "" -C "$NAME" -f "$KEY_PATH" || die "Не удалось создать ключ"
    chmod 600 "$KEY_PATH" 2>/dev/null || true
    ok "Ключ создан"
  fi
  if [ ! -f "$KEY_PATH.pub" ]; then
    ssh-keygen -y -f "$KEY_PATH" >"$KEY_PATH.pub" || die "Не удалось получить публичный ключ"
  fi
  read -r KEY_TYPE KEY_B64 _rest <"$KEY_PATH.pub" || true
  [[ "${KEY_B64:-}" =~ ^AAAA[A-Za-z0-9+/=]+$ ]] || die "Не похоже на публичный SSH-ключ: $KEY_PATH.pub"
  [[ "${KEY_TYPE:-}" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+|sk-[A-Za-z0-9@.-]+)$ ]] || die "Неизвестный тип ключа: ${KEY_TYPE:-?}"
  KEY_LINE="$KEY_TYPE $KEY_B64 $NAME"

  # ---------- ключ на сервер (пароль — один раз) ----------
  step "Проверяю вход по ключу на $TARGET..."
  if key_login_ok "$PORT"; then
    ok "Ключ уже работает — пароль не нужен"
  else
    step "Добавляю ключ на сервер."
    printf '%s  Введите пароль %s из письма хостинга (при вводе символы не видны — это нормально):%s\n' "$C_Y" "$USER_NAME" "$C_0"
    install_cmd="umask 077; mkdir -p ~/.ssh; touch ~/.ssh/authorized_keys; grep -qF '$KEY_B64' ~/.ssh/authorized_keys || echo '$KEY_LINE' >> ~/.ssh/authorized_keys; chmod 700 ~/.ssh; chmod 600 ~/.ssh/authorized_keys; echo VPS_KEY_INSTALLED"
    ssh_args "$PORT" pass
    out="$(ssh "${SSH_ARGS[@]}" "$TARGET" "$install_cmd" || true)"
    case "$out" in
      *VPS_KEY_INSTALLED*) ;;
      *) die "Не удалось добавить ключ. Возможные причины:
  • неверный пароль;
  • хостинг требует сменить пароль при первом входе — зайдите один раз вручную (ssh -p $PORT $TARGET), смените пароль и запустите скрипт снова;
  • хостинг запретил вход по паролю — добавьте ключ через панель хостинга, содержимое файла: $KEY_PATH.pub" ;;
    esac
    key_login_ok "$PORT" || die "Ключ добавлен, но вход по нему не работает. Проверьте права на ~/.ssh на сервере."
    ok "Ключ добавлен, вход по ключу работает"
  fi

  # ---------- скрипт защиты на сервер ----------
  # не root: нужен sudo без пароля; SSH_CONNECTION передаём, чтобы скрипт видел порт подключения
  SUDO=""
  if [ "$USER_NAME" != root ]; then SUDO="sudo -n --preserve-env=SSH_CONNECTION "; fi
  case "$SERVER" in *:*) dest="$USER_NAME@[$SERVER]:" ;; *) dest="$TARGET:" ;; esac
  scp_args=(-q -F /dev/null -P "$PORT" -i "$KEY_PATH" -o IdentitiesOnly=yes -o BatchMode=yes
            -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR)
  if [ -n "$KH_OPT" ]; then scp_args+=(-o "$KH_OPT"); fi
  scp "${scp_args[@]}" "${LOCAL_FILES[@]}" "$dest" >/dev/null || die "Не удалось загрузить скрипты на сервер"
  H_ARGS="--ssh-port $TARGET_PORT"
  if [ -n "$EXTRA" ]; then H_ARGS="$H_ARGS --extra-ports $EXTRA"; fi

  step "Проверяю сервер и составляю план..."
  ssh_args "$PORT" key
  plan_code=0
  plan="$(ssh "${SSH_ARGS[@]}" "$TARGET" "sed -i 's/\r\$//'$REMOTE_FILES && ${SUDO}bash ~/harden-server.sh --plan $H_ARGS" 2>&1)" || plan_code=$?
  printf '%s\n' "$plan" | grep -v '^HARDEN_PLAN ' | sed '/^[[:space:]]*$/d; s/^/  /' || true
  marker="$(printf '%s\n' "$plan" | grep '^HARDEN_PLAN ' | tail -n 1 || true)"
  case "$plan" in *"sudo: "*password*) die "Пользователю $USER_NAME нужен sudo без пароля. Проще всего запустить скрипт от root." ;; esac
  if [ "$plan_code" != 0 ] || [ -z "$marker" ]; then die "Проверка на сервере не прошла (код $plan_code) — подробности выше."; fi
  case "$marker" in *keys=0*) die "На сервере не найден SSH-ключ — защита не применена." ;; esac
  case "$marker" in *busy=1*) die "Порт $TARGET_PORT на сервере занят другой программой — выберите другой SSH-порт." ;; esac
  blocked="$(printf '%s' "$marker" | sed -nE 's/.*blocked=([0-9]+).*/\1/p')"
  if [ "${blocked:-0}" -gt 0 ] && [ "$YES" != 1 ]; then
    if ! confirm "Службы из списка выше станут недоступны из интернета. Продолжить?" n; then
      warn "Отменено. Ключ на сервер добавлен, остальное не менялось."; exit 0
    fi
  fi

  # ---------- защита ----------
  step "Применяю защиту (обновление пакетов может занять несколько минут)..."
  WARNED=0
  ssh_args "$PORT" key
  code=0
  ssh "${SSH_ARGS[@]}" "$TARGET" "${SUDO}bash ~/harden-server.sh --yes $H_ARGS" 2>&1 | sed 's/^/  /' || code="${PIPESTATUS[0]}"
  if [ "$code" != 0 ] && [ "$code" != 10 ]; then die "Настройка на сервере завершилась с ошибкой (код $code) — подробности выше."; fi
  if [ "$code" = 10 ]; then WARNED=1; fi

  # ---------- смена порта: проверяем новый, потом закрываем старый ----------
  FINAL_PORT="$PORT"
  if [ "$TARGET_PORT" != "$PORT" ]; then
    step "Проверяю вход через новый порт $TARGET_PORT..."
    if key_login_ok "$TARGET_PORT"; then
      ssh_args "$TARGET_PORT" key
      code2=0
      ssh "${SSH_ARGS[@]}" "$TARGET" "${SUDO}bash ~/harden-server.sh --yes --finalize $H_ARGS" 2>&1 | sed 's/^/  /' || code2="${PIPESTATUS[0]}"
      if [ "$code2" != 0 ] && [ "$code2" != 10 ]; then die "Не удалось закрыть старый порт (код $code2). Сервер доступен по портам $PORT и $TARGET_PORT."; fi
      if [ "$code2" = 10 ]; then WARNED=1; fi
      FINAL_PORT="$TARGET_PORT"
      ok "SSH переехал на порт $TARGET_PORT, порт $PORT закрыт"
    else
      WARNED=1
      warn "Новый порт $TARGET_PORT недоступен снаружи — скорее всего, его блокирует файрвол в панели хостинга. Порт $PORT оставлен открытым. Откройте $TARGET_PORT в панели и запустите скрипт ещё раз с теми же ответами."
    fi
  fi

  # ---------- проверка: пароль больше не принимается ----------
  step "Проверяю, что вход по паролю отключён..."
  ssh_args "$FINAL_PORT" pass
  pw="$(ssh "${SSH_ARGS[@]}" -o BatchMode=yes "$TARGET" true 2>&1 || true)"
  methods="$(printf '%s' "$pw" | sed -nE 's/.*Permission denied \(([^)]*)\).*/\1/p' | head -n 1)"
  if [ -z "$methods" ]; then
    WARNED=1; warn "Не удалось проверить отключение паролей: $pw"
  else
    case "$methods" in
      *password*|*keyboard-interactive*) WARNED=1; warn "Сервер всё ещё предлагает вход по паролю ($methods)!" ;;
      *) ok "Вход по паролю отключён (сервер принимает только: $methods)" ;;
    esac
  fi

  # ---------- VPN ----------
  LINK1=""; LINK2=""; VPN_FILE=""; INCY_LINK=""
  if [ "$VPN" = 1 ]; then
    step "Поднимаю VPN (Xray: Reality + XHTTP)..."
    ssh_args "$FINAL_PORT" key
    xcode=0
    xout="$(ssh "${SSH_ARGS[@]}" "$TARGET" "${SUDO}bash ~/setup-xray.sh --port $VPN_PORT --sni $VPN_SNI --name $NAME --host $SERVER" 2>&1)" || xcode=$?
    printf '%s\n' "$xout" | sed 's/^/  /'
    LINK1="$(printf '%s\n' "$xout" | grep '^vless://' | sed -n 1p | tr -d '\r')"
    LINK2="$(printf '%s\n' "$xout" | grep '^vless://' | sed -n 2p | tr -d '\r')"
    INCY_LINK="$(printf '%s\n' "$xout" | grep '^incy://' | sed -n 1p | tr -d '\r')"
    if [ "$xcode" != 0 ] || [ -z "$LINK1" ] || [ -z "$LINK2" ]; then
      WARNED=1; warn "VPN настроить не удалось (код $xcode) — подробности выше."
      LINK1=""; LINK2=""
    else
      VPN_FILE="$SSH_DIR/$NAME-vpn.txt"
      printf 'VPN %s (%s)\n\nПрофиль 1 — Reality (основной):\n%s\n\nПрофиль 2 — XHTTP (запасной):\n%s\n' \
        "$NAME" "$SERVER" "$LINK1" "$LINK2" >"$VPN_FILE"
      if [ -n "$INCY_LINK" ]; then
        printf '\nМаршрутизация для INCY (сайты РФ напрямую, остальное через VPN):\n%s\n' "$INCY_LINK" >>"$VPN_FILE"
      fi
      chmod 600 "$VPN_FILE" 2>/dev/null || true
      ok "Ссылки VPN сохранены в $VPN_FILE"
    fi
  fi

  # ---------- запись в ~/.ssh/config ----------
  CFG_STATE=""
  update_ssh_config
  if [ -n "$CFG_STATE" ]; then
    ok "Запись Host $NAME $CFG_STATE в $SSH_DIR/config"
    CONNECT="ssh $NAME"
  else
    CONNECT="ssh -p $FINAL_PORT -i $KEY_PATH $TARGET"
  fi

  # ---------- Claude Code ----------
  if [ "$CLAUDE" = 1 ]; then
    step "Устанавливаю Claude Code на сервер..."
    ssh_args "$FINAL_PORT" key
    c3=0
    ssh "${SSH_ARGS[@]}" "$TARGET" "curl -fsSL $REPO_RAW/setup-claude.sh | bash" 2>&1 | sed 's/^/  /' || c3="${PIPESTATUS[0]}"
    if [ "$c3" != 0 ]; then WARNED=1; warn "Установка Claude Code завершилась с ошибкой (код $c3)"; fi
  fi

  echo
  printf '%s=================== ГОТОВО ===================%s\n' "$C_G" "$C_0"
  echo "Подключение:  $CONNECT"
  if [ -n "$CFG_STATE" ]; then echo "VS Code:      F1 → Remote-SSH: Connect to Host → $NAME"; fi
  echo "Ключ:         $KEY_PATH"
  echo "              Сохраните копию ключа: без него войти можно только через консоль в панели хостинга."
  if [ "$CLAUDE" = 1 ]; then echo "Claude Code:  после входа на сервер выполните  cc  (первый раз — вход в аккаунт Claude)"; fi
  if [ -n "$LINK1" ]; then
    echo
    printf '%sVPN — скопируйте ссылку и вставьте в приложение (Hiddify, v2rayN, v2rayNG, Streisand, V2Box, Happ):%s\n' "$C_G" "$C_0"
    echo "Профиль 1 — Reality (основной):"
    echo "$LINK1"
    echo "Профиль 2 — XHTTP (запасной, если первый не подключается):"
    echo "$LINK2"
    if [ -n "$INCY_LINK" ]; then
      echo "Маршрутизация для INCY — сайты РФ напрямую, остальное через VPN (открыть на устройстве с INCY или отсканировать QR выше):"
      echo "$INCY_LINK"
    fi
    echo "Ссылки сохранены: $VPN_FILE"
  fi
  if [ "$WARNED" = 1 ]; then warn "Были предупреждения — посмотрите вывод выше."; fi
}

main "$@"
