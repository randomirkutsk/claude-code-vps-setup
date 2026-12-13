#!/usr/bin/env bash
#
# harden-server.sh — базовая защита Linux-VPS (Debian / Ubuntu).
#
# Обычно запускается автоматически из secure-server.ps1 / secure-server.sh
# с вашего компьютера. Вручную (на сервере, от root):
#   bash harden-server.sh --plan                               # только показать план
#   bash harden-server.sh --ssh-port 5322 --extra-ports 80,443
#
# Что делает (можно запускать повторно — результат тот же):
#   • SSH: вход только по ключу; пароли и keyboard-interactive выключены
#   • смена SSH-порта без риска потерять доступ: сначала SSH слушает старый И
#     новый порт, старый закрывается отдельным шагом --finalize, который
#     запускается уже через новый порт
#   • файрвол ufw: всё входящее закрыто, кроме SSH (+ --extra-ports)
#   • fail2ban: бан IP за перебор при входе по SSH
#   • автоматические обновления безопасности (unattended-upgrades)
#   • безопасные сетевые параметры ядра; swap 2 ГБ, если RAM < 2 ГБ
#
set -euo pipefail

SSH_PORT=""
EXTRA_PORTS=""
MODE="apply"          # apply | plan | finalize
ASSUME_YES=0
DO_UPGRADE=1
DO_SWAP=1

LOG=/var/log/harden-server.log
SSHD_DIR=/etc/ssh/sshd_config.d
DROPIN="$SSHD_DIR/00-hardening.conf"
BACKUP_DIR=/root/harden-backup
F2B_JAIL=/etc/fail2ban/jail.d/sshd-hardening.local

WARNINGS=()
ROOT_LOGIN=""
FW_STATUS="не настраивался"
F2B_STATUS="не настраивался"
AU_STATUS="не настраивались"
SYSCTL_STATUS="не настраивались"
SWAP_STATUS="не настраивался"

if [ -t 1 ]; then
  c_b='\033[1;34m'; c_y='\033[1;33m'; c_r='\033[1;31m'; c_g='\033[1;32m'; c_0='\033[0m'
else
  c_b=''; c_y=''; c_r=''; c_g=''; c_0=''
fi
log()  { printf "${c_b}[harden]${c_0} %s\n" "$*"; }
ok()   { printf "${c_g}[ok]${c_0} %s\n" "$*"; }
warn() { printf "${c_y}[warn]${c_0} %s\n" "$*"; WARNINGS+=("$*"); }
die()  { printf "${c_r}[error]${c_0} %s\n" "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Использование: bash harden-server.sh [опции]
  --ssh-port N        SSH-порт после настройки (по умолчанию — текущий)
  --extra-ports LIST  открыть дополнительно: 80,443 или 51820/udp
                      или диапазон 60000:61000/udp
  --plan              только показать, что будет сделано, ничего не менять
  --finalize          закрыть старые SSH-порты (второй шаг смены порта;
                      запускать, подключившись по НОВОМУ порту)
  --no-upgrade        не обновлять установленные пакеты
  --no-swap           не создавать swap
  -y, --yes           не спрашивать подтверждение
EOF
}

need_val() { if [ $# -lt 2 ] || [ -z "$2" ]; then die "Опции $1 нужно значение"; fi; }
while [ $# -gt 0 ]; do
  case "$1" in
    --ssh-port)    need_val "$@"; SSH_PORT="$2"; shift 2 ;;
    --extra-ports) need_val "$@"; EXTRA_PORTS="$2"; shift 2 ;;
    --plan)        MODE=plan; shift ;;
    --finalize)    MODE=finalize; shift ;;
    --no-upgrade)  DO_UPGRADE=0; shift ;;
    --no-swap)     DO_SWAP=0; shift ;;
    -y|--yes)      ASSUME_YES=1; shift ;;
    -h|--help)     usage; exit 0 ;;
    *)             usage >&2; die "Неизвестная опция: $1" ;;
  esac
done

# ======================= проверки и текущее состояние =======================
[ "$(id -u)" -eq 0 ] || die "Нужны права root: sudo bash $0 ..."
if [ -r /etc/os-release ]; then . /etc/os-release; fi
case " ${ID:-} ${ID_LIKE:-} " in
  *" debian "*|*" ubuntu "*) ;;
  *) die "Поддерживаются только Debian и Ubuntu (здесь: ${PRETTY_NAME:-неизвестная ОС})" ;;
esac

SSHD="$(command -v sshd 2>/dev/null || true)"
[ -n "$SSHD" ] || SSHD=/usr/sbin/sshd
[ -x "$SSHD" ] || die "OpenSSH-сервер (sshd) не найден"

valid_port() { [[ "$1" =~ ^[0-9]{1,5}$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
in_list()    { case " $2 " in *" $1 "*) return 0 ;; esac; return 1; }

EXTRA_LIST=""
if [ -n "$EXTRA_PORTS" ]; then
  set -f
  for e in ${EXTRA_PORTS//,/ }; do
    if ! [[ "$e" =~ ^([0-9]{1,5})(:([0-9]{1,5}))?(/(tcp|udp))?$ ]]; then
      die "Неверное значение в --extra-ports: $e (примеры: 80, 443/tcp, 51820/udp, 60000:61000/udp)"
    fi
    lo="${BASH_REMATCH[1]}"; hi="${BASH_REMATCH[3]:-}"; pr="${BASH_REMATCH[5]:-}"
    valid_port "$lo" || die "Неверный порт: $e"
    if [ -n "$hi" ]; then
      { valid_port "$hi" && [ "$hi" -gt "$lo" ]; } || die "Неверный диапазон: $e"
      [ -n "$pr" ] || die "Для диапазона укажите протокол: $e/tcp или $e/udp"
    fi
    EXTRA_LIST="$EXTRA_LIST $e"
  done
  set +f
  EXTRA_LIST="${EXTRA_LIST# }"
fi

# Порт VPN (setup-xray.sh) остаётся открытым и при повторной настройке
XRAY_STATE=/usr/local/etc/xray/vps-setup.env
if [ -r "$XRAY_STATE" ]; then
  xp="$(sed -n 's/^X_PORT=//p' "$XRAY_STATE" | tr -dc '0-9')"
  if [ -n "$xp" ] && ! in_list "$xp" "$EXTRA_LIST" && ! in_list "$xp/tcp" "$EXTRA_LIST"; then
    EXTRA_LIST="${EXTRA_LIST:+$EXTRA_LIST }$xp/tcp"
  fi
fi

# /run/sshd удаляет systemd при остановке ssh.service (например, при обновлении openssh),
# а без неё sshd -t / -T падают — создаём перед каждым вызовом
sshd_run() { mkdir -p -m 0755 /run/sshd 2>/dev/null || true; "$SSHD" "$@"; }

if ! SSHD_T="$(sshd_run -T 2>&1)"; then
  die "Не удалось прочитать конфигурацию SSH (sshd -T): $SSHD_T"
fi
CONN_PORT="$(awk '{print $4}' <<<"${SSH_CONNECTION:-}")"
CUR_PORTS="$(awk '$1=="port"{print $2}' <<<"$SSHD_T")"
if [ -n "$CONN_PORT" ]; then CUR_PORTS="$CUR_PORTS $CONN_PORT"; fi
CUR_PORTS="$(printf '%s\n' $CUR_PORTS | sort -un | xargs)"
[ -n "$CUR_PORTS" ] || CUR_PORTS=22

if [ -z "$SSH_PORT" ]; then
  if [ -n "$CONN_PORT" ]; then SSH_PORT="$CONN_PORT"; else SSH_PORT="${CUR_PORTS%% *}"; fi
fi
valid_port "$SSH_PORT" || die "Неверный SSH-порт: $SSH_PORT"

if [ "$MODE" = finalize ]; then
  if [ "$CONN_PORT" != "$SSH_PORT" ]; then
    die "Для --finalize подключитесь к серверу по новому порту $SSH_PORT (сейчас: ${CONN_PORT:-не по SSH}). Так мы убедимся, что он работает, прежде чем закрывать старый."
  fi
  PORTS="$SSH_PORT"
else
  PORTS="$(printf '%s\n' $CUR_PORTS "$SSH_PORT" | sort -un | xargs)"
fi

LOGIN_USER="${SUDO_USER:-root}"
LOGIN_HOME="$(getent passwd "$LOGIN_USER" | cut -d: -f6 || true)"
AUTH_KEYS="${LOGIN_HOME:-/root}/.ssh/authorized_keys"
KEY_RE='(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) AAAA'
HAS_KEY=0
if grep -qE "$KEY_RE" "$AUTH_KEYS" 2>/dev/null; then HAS_KEY=1; fi

VIRT="$(systemd-detect-virt 2>/dev/null || true)"
if [ "$VIRT" = none ]; then VIRT=""; fi

PORT_BUSY=""
if [ "$MODE" != finalize ] && ! in_list "$SSH_PORT" "$CUR_PORTS"; then
  PORT_BUSY="$(ss -H -tlnp "sport = :$SSH_PORT" 2>/dev/null | head -n 1 || true)"
fi

# Разрешён ли входящий порт после настройки
port_allowed() {
  local proto="$1" port="$2" p pr lo hi
  for p in $PORTS; do
    if [ "$proto" = tcp ] && [ "$port" = "$p" ]; then return 0; fi
  done
  for p in $EXTRA_LIST; do
    pr=""
    case "$p" in */*) pr="${p#*/}"; p="${p%/*}" ;; esac
    if [ -n "$pr" ] && [ "$pr" != "$proto" ]; then continue; fi
    lo="${p%%:*}"; hi="${p#*:}"
    if [ "$port" -ge "$lo" ] && [ "$port" -le "$hi" ]; then return 0; fi
  done
  return 1
}

# Службы, которые сейчас доступны снаружи и будут закрыты файрволом
blocked_listeners() {
  local proto state rq sq laddr peer proc addr port name
  ss -H -tulpn 2>/dev/null | while read -r proto state rq sq laddr peer proc; do
    addr="${laddr%:*}"; port="${laddr##*:}"
    case "$addr" in 127.*|"[::1]"|"::1"|"[::ffff:127."*|*%lo) continue ;; esac
    [[ "$port" =~ ^[0-9]+$ ]] || continue
    # DHCP-клиент: ответы пропускает сам ufw
    if [ "$proto" = udp ] && { [ "$port" = 68 ] || [ "$port" = 546 ]; }; then continue; fi
    if port_allowed "$proto" "$port"; then continue; fi
    name="$(sed -nE 's/.*\(\("([^"]+)".*/\1/p' <<<"${proc:-}")"
    printf '%s/%s (%s)\n' "$port" "$proto" "${name:-?}"
  done | sort -u
}

fw_summary() {
  local p s=""
  for p in $PORTS; do s="$s $p/tcp"; done
  for p in $EXTRA_LIST; do s="$s $p"; done
  echo "${s# }"
}

BLOCKED="$(blocked_listeners || true)"
BLOCKED_N="$(grep -c . <<<"$BLOCKED" || true)"

print_plan() {
  echo
  log "Сервер: ${PRETTY_NAME:-?}${VIRT:+, виртуализация: $VIRT}"
  log "SSH сейчас слушает: $CUR_PORTS${CONN_PORT:+ (вы подключены через $CONN_PORT)}"
  if [ "$MODE" = apply ] && [ "$PORTS" != "$SSH_PORT" ]; then
    log "SSH-порт меняется на $SSH_PORT: пока работают оба ($PORTS), старый закроется после проверки нового"
  else
    log "SSH-порт после настройки: $PORTS"
  fi
  log "Открыто снаружи после настройки: $(fw_summary) — всё остальное входящее закрыто"
  log "Вход по паролю будет отключён, вход только по SSH-ключу"
  if [ "$HAS_KEY" -eq 1 ]; then
    ok "SSH-ключ найден в $AUTH_KEYS"
  else
    printf "${c_r}[!!]${c_0} %s\n" "В $AUTH_KEYS нет SSH-ключей — настройка будет прервана, иначе вы потеряете доступ"
  fi
  if [ -n "$PORT_BUSY" ]; then
    printf "${c_r}[!!]${c_0} %s\n" "Порт $SSH_PORT уже занят другой программой: $PORT_BUSY"
  fi
  if [ -n "$BLOCKED" ]; then
    printf "${c_y}[!]${c_0} %s\n" "Эти службы сейчас доступны из интернета и станут НЕДОСТУПНЫ:"
    sed 's/^/      /' <<<"$BLOCKED"
    echo "      (чтобы оставить службу доступной, добавьте её порт в дополнительные порты)"
  else
    ok "Других служб, доступных из интернета, нет"
  fi
  case "$VIRT" in
    lxc*|openvz) printf "${c_y}[!]${c_0} %s\n" "Контейнерная виртуализация ($VIRT): файрвол и параметры ядра могут не примениться" ;;
  esac
  if command -v docker >/dev/null 2>&1; then
    printf "${c_y}[!]${c_0} %s\n" "Установлен Docker: порты, опубликованные контейнерами (-p), обходят ufw"
  fi
  return 0
}

if [ "$MODE" = plan ]; then
  print_plan
  echo "HARDEN_PLAN blocked=$BLOCKED_N keys=$HAS_KEY busy=$([ -n "$PORT_BUSY" ] && echo 1 || echo 0)"
  exit 0
fi

[ "$HAS_KEY" -eq 1 ] || die "В $AUTH_KEYS нет ни одного SSH-ключа. Сначала добавьте ключ — иначе после отключения паролей вы потеряете доступ к серверу."
[ -z "$PORT_BUSY" ] || die "Порт $SSH_PORT уже занят другой программой — выберите другой: $PORT_BUSY"

if [ "$ASSUME_YES" -ne 1 ]; then
  print_plan
  if [ -t 0 ]; then
    read -r -p "Продолжить? [y/N] " answer
    case "$answer" in y|Y|yes|YES|д|Д|да|Да|ДА) ;; *) die "Отменено" ;; esac
  else
    die "Нет терминала для подтверждения — запустите с --yes"
  fi
else
  log "Режим: $MODE; SSH-порт(ы): $PORTS; открыто будет: $(fw_summary)"
fi

: >>"$LOG"
echo "==== $(date -Is) harden-server.sh $MODE ports=[$PORTS] extra=[$EXTRA_LIST] ====" >>"$LOG"

# ================================ шаги ======================================
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1
APT=(apt-get -y -q -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

install_packages() {
  log "Обновляю списки пакетов..."
  if ! "${APT[@]}" update >>"$LOG" 2>&1; then
    warn "apt-get update завершился с ошибкой (подробности: $LOG)"
  fi
  if [ "$DO_UPGRADE" -eq 1 ]; then
    log "Обновляю установленные пакеты — это может занять 2–5 минут..."
    if ! "${APT[@]}" upgrade >>"$LOG" 2>&1; then
      warn "Не все пакеты обновились (подробности: $LOG)"
    fi
  fi
  log "Ставлю ufw, fail2ban, unattended-upgrades..."
  if ! "${APT[@]}" install ufw fail2ban unattended-upgrades python3-systemd >>"$LOG" 2>&1; then
    tail -n 15 "$LOG" >&2 || true
    die "Не удалось установить пакеты (подробности: $LOG)"
  fi
  ok "Пакеты установлены"
}

backup_once() {
  if [ ! -d "$BACKUP_DIR" ]; then
    mkdir -p "$BACKUP_DIR"
    cp -a /etc/ssh/sshd_config "$BACKUP_DIR/" 2>/dev/null || true
    if [ -d "$SSHD_DIR" ]; then cp -a "$SSHD_DIR" "$BACKUP_DIR/" 2>/dev/null || true; fi
    ok "Исходная конфигурация SSH сохранена в $BACKUP_DIR"
  fi
}

# --------------------------------- файрвол ----------------------------------
fw_apply() {
  local p
  ufw --force reset || return 1
  ufw default deny incoming || return 1
  ufw default allow outgoing || return 1
  for p in $PORTS; do ufw allow "$p/tcp" comment 'SSH' || return 1; done
  for p in $EXTRA_LIST; do ufw allow "$p" comment 'extra' || return 1; done
  ufw --force enable || return 1
}

setup_firewall() {
  log "Настраиваю файрвол (ufw)..."
  if ! fw_apply >>"$LOG" 2>&1; then
    ufw --force disable >>"$LOG" 2>&1 || true
    FW_STATUS="НЕ включён (ошибка)"
    warn "Файрвол не удалось настроить${VIRT:+ (виртуализация: $VIRT)} — порты не закрыты. Подробности: $LOG"
    return 0
  fi
  local st p
  st="$(ufw status 2>/dev/null || true)"
  for p in $PORTS; do
    if ! grep -qE "^${p}/tcp[[:space:]]+ALLOW" <<<"$st"; then
      ufw --force disable >>"$LOG" 2>&1 || true
      FW_STATUS="выключен (правило для SSH не применилось)"
      warn "Правило для SSH-порта $p не применилось — файрвол выключен, чтобы не потерять доступ"
      return 0
    fi
  done
  FW_STATUS="включён; открыто: $(fw_summary)"
  ok "Файрвол включён: открыто $(fw_summary), остальное входящее закрыто"
}

# ----------------------------------- SSH ------------------------------------
write_sshd_config() {
  local f p
  if ! grep -qiE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
    sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
  fi
  # Директивы Port из других файлов складываются с нашими — отключаем их
  for f in /etc/ssh/sshd_config "$SSHD_DIR"/*.conf; do
    [ -f "$f" ] || continue
    if [ "$f" = "$DROPIN" ]; then continue; fi
    sed -i -E 's/^([[:space:]]*[Pp][Oo][Rr][Tt][[:space:]]+[0-9].*)$/# \1  # см. 00-hardening.conf/' "$f"
  done
  ROOT_LOGIN=prohibit-password
  if [ "$LOGIN_USER" != root ]; then ROOT_LOGIN=no; fi
  {
    echo "# Управляется harden-server.sh — ручные изменения будут перезаписаны"
    for p in $PORTS; do echo "Port $p"; done
    echo "PermitRootLogin $ROOT_LOGIN"
    cat <<'EOF'
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
MaxAuthTries 4
LoginGraceTime 30
X11Forwarding no
ClientAliveInterval 300
ClientAliveCountMax 2
EOF
  } >"$DROPIN"
  chmod 644 "$DROPIN"
}

restore_sshd() {
  cp -a "$RUN_BAK/sshd_config" /etc/ssh/sshd_config
  rm -rf "$SSHD_DIR"
  cp -a "$RUN_BAK/sshd_config.d" "$SSHD_DIR"
}

is_socket_mode() {
  systemctl is-enabled ssh.socket >/dev/null 2>&1 || systemctl is-active ssh.socket >/dev/null 2>&1
}

restart_sshd() {
  if is_socket_mode; then
    # Ubuntu 22.10+: порты берутся из ssh.socket, генератор пересобирает его из sshd_config
    systemctl daemon-reload >>"$LOG" 2>&1 || true
    if systemctl restart ssh.socket >>"$LOG" 2>&1; then return 0; fi
    # Сокет не перезапускается, пока работает ssh.service. KillMode=process —
    # остановка службы не обрывает уже открытые сессии.
    if [ "$(systemctl show -p KillMode --value ssh.service 2>/dev/null)" = process ]; then
      systemctl stop ssh.service >>"$LOG" 2>&1 || true
      systemctl restart ssh.socket >>"$LOG" 2>&1 && return 0
    fi
    return 1
  fi
  systemctl restart ssh >>"$LOG" 2>&1 || systemctl restart sshd >>"$LOG" 2>&1
}

switch_to_service_mode() {
  log "Перевожу SSH из режима socket activation в обычную службу..."
  systemctl disable --now ssh.socket >>"$LOG" 2>&1 || true
  rm -f /etc/systemd/system/ssh.service.d/00-socket.conf /etc/systemd/system/ssh.socket.d/addresses.conf
  systemctl daemon-reload >>"$LOG" 2>&1 || true
  systemctl enable ssh.service >>"$LOG" 2>&1 || true
  systemctl restart ssh.service >>"$LOG" 2>&1
}

missing_ports() {
  local p miss=""
  for p in $PORTS; do
    if [ -z "$(ss -H -tln "sport = :$p" 2>/dev/null || true)" ]; then miss="$miss $p"; fi
  done
  echo "${miss# }"
}

apply_sshd() {
  log "Настраиваю SSH: вход только по ключу..."
  RUN_BAK="$(mktemp -d)"
  cp -a /etc/ssh/sshd_config "$RUN_BAK/"
  mkdir -p "$SSHD_DIR"
  cp -a "$SSHD_DIR" "$RUN_BAK/"
  write_sshd_config

  local err eff miss
  if ! err="$(sshd_run -t 2>&1)"; then
    restore_sshd
    die "Ошибка в конфигурации SSH — изменения откатаны: $err"
  fi
  eff="$(sshd_run -T 2>/dev/null || true)"
  if ! grep -qx 'passwordauthentication no' <<<"$eff"; then
    restore_sshd
    die "Отключение паролей не применилось (его переопределяет другой файл?) — изменения откатаны"
  fi

  if ! restart_sshd; then
    restore_sshd
    restart_sshd || true
    die "Не удалось перезапустить SSH — изменения откатаны (подробности: $LOG)"
  fi
  sleep 1
  miss="$(missing_ports)"
  if [ -n "$miss" ] && is_socket_mode; then
    warn "ssh.socket не подхватил порт(ы) $miss — SSH переведён в обычный режим службы"
    switch_to_service_mode || true
    sleep 1
    miss="$(missing_ports)"
  fi
  if [ -n "$miss" ]; then
    restore_sshd
    restart_sshd || true
    die "SSH не слушает порт(ы) $miss — изменения откатаны (подробности: $LOG)"
  fi
  ok "SSH перезапущен: порт(ы) $PORTS, вход по паролю отключён"
}

# --------------------------------- fail2ban ---------------------------------
setup_fail2ban() {
  log "Настраиваю fail2ban (защита от перебора)..."
  local ports i
  ports="$(echo $PORTS | tr ' ' ',')"
  mkdir -p "$(dirname "$F2B_JAIL")"
  cat >"$F2B_JAIL" <<EOF
# Управляется harden-server.sh
[DEFAULT]
bantime = 1h
bantime.increment = true
findtime = 10m
maxretry = 5

[sshd]
enabled = true
port = $ports
backend = systemd
EOF
  systemctl enable fail2ban >>"$LOG" 2>&1 || true
  if systemctl restart fail2ban >>"$LOG" 2>&1; then
    for i in 1 2 3 4 5 6 7 8 9 10; do
      if fail2ban-client status sshd >/dev/null 2>&1; then
        F2B_STATUS="работает: бан на 1 час после 5 неудачных попыток (повторно — дольше)"
        ok "fail2ban защищает SSH"
        return 0
      fi
      sleep 1
    done
  fi
  F2B_STATUS="НЕ запустился"
  warn "fail2ban не запустился — проверьте: journalctl -u fail2ban"
}

# ------------------------- автообновления, ядро, swap -----------------------
setup_autoupdates() {
  cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
  systemctl enable unattended-upgrades >>"$LOG" 2>&1 || true
  systemctl start unattended-upgrades >>"$LOG" 2>&1 || true
  AU_STATUS="включены (обновления безопасности ставятся сами, без перезагрузки)"
  ok "Автоматические обновления безопасности включены"
}

setup_sysctl() {
  cat >/etc/sysctl.d/99-hardening.conf <<'EOF'
# Управляется harden-server.sh
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
kernel.dmesg_restrict = 1
kernel.kptr_restrict = 2
EOF
  if sysctl -e -q -p /etc/sysctl.d/99-hardening.conf >>"$LOG" 2>&1; then
    SYSCTL_STATUS="применены"
    ok "Сетевые параметры ядра усилены"
  else
    SYSCTL_STATUS="применены частично"
    warn "Часть параметров ядра не применилась${VIRT:+ (виртуализация: $VIRT)}"
  fi
}

setup_swap() {
  local mem swap free_kb
  mem="$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo)"
  swap="$(awk '/^SwapTotal:/{print int($2/1024)}' /proc/meminfo)"
  if [ "$mem" -ge 2048 ] || [ "$swap" -gt 0 ]; then
    SWAP_STATUS="не нужен (RAM ${mem} МБ, swap ${swap} МБ)"
    return 0
  fi
  if [ -e /swapfile ]; then SWAP_STATUS="/swapfile уже есть"; return 0; fi
  free_kb="$(df -Pk / | awk 'NR==2{print $4}')"
  if [ "$free_kb" -lt 4194304 ]; then
    SWAP_STATUS="пропущен (мало места на диске)"
    warn "Мало места на диске для swap — пропускаю"
    return 0
  fi
  if { fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none; } \
     && chmod 600 /swapfile && mkswap /swapfile >>"$LOG" 2>&1 && swapon /swapfile >>"$LOG" 2>&1; then
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >>/etc/fstab
    SWAP_STATUS="создан 2 ГБ"
    ok "Swap 2 ГБ создан (RAM всего ${mem} МБ)"
  else
    rm -f /swapfile
    SWAP_STATUS="НЕ создан"
    warn "Не удалось создать swap${VIRT:+ (виртуализация: $VIRT)}"
  fi
}

print_summary() {
  local eff pa root_txt w
  eff="$(sshd_run -T 2>/dev/null || true)"
  pa="$(awk '$1=="passwordauthentication"{print $2}' <<<"$eff")"
  case "$ROOT_LOGIN" in
    no) root_txt="запрещён" ;;
    *)  root_txt="только по ключу" ;;
  esac
  echo
  echo "================ ИТОГ ================"
  echo "SSH-порт(ы):      $PORTS"
  if [ "$pa" = no ]; then echo "Вход по паролю:   отключён"; else echo "Вход по паролю:   ВНИМАНИЕ — $pa"; fi
  echo "Вход root:        $root_txt"
  echo "Файрвол (ufw):    $FW_STATUS"
  echo "fail2ban:         $F2B_STATUS"
  if [ "$MODE" = apply ]; then
    echo "Автообновления:   $AU_STATUS"
    echo "Параметры ядра:   $SYSCTL_STATUS"
    echo "Swap:             $SWAP_STATUS"
    echo "Резервная копия:  $BACKUP_DIR (исходный конфиг SSH)"
  fi
  echo "Журнал:           $LOG"
  echo "======================================"
  if [ "${#WARNINGS[@]}" -gt 0 ]; then
    echo
    printf "${c_y}Предупреждения:${c_0}\n"
    for w in "${WARNINGS[@]}"; do echo "  - $w"; done
    exit 10
  fi
  exit 0
}

# ================================= запуск ===================================
if [ "$MODE" = apply ]; then
  install_packages
elif ! command -v ufw >/dev/null 2>&1 || ! command -v fail2ban-client >/dev/null 2>&1; then
  die "Сначала выполните основную настройку (без --finalize)"
fi
backup_once
setup_firewall
apply_sshd
setup_fail2ban
if [ "$MODE" = apply ]; then
  setup_autoupdates
  setup_sysctl
  if [ "$DO_SWAP" -eq 1 ]; then setup_swap; else SWAP_STATUS="пропущен (--no-swap)"; fi
fi
print_summary
