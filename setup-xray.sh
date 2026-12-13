#!/usr/bin/env bash
#
# setup-xray.sh — VPN-сервер Xray с двумя профилями на одном порту (по умолчанию 443):
#   1) VLESS + TCP + REALITY (Vision) — основной, самый быстрый
#   2) VLESS + XHTTP + REALITY        — запасной, лучше проходит строгие фильтры
# Печатает ссылки vless:// для приложений (Hiddify, v2rayN, v2rayNG, Streisand, V2Box, Happ)
# и QR-коды для телефона. Торренты через VPN заблокированы, доступ к локальным
# адресам сервера (127.0.0.1, внутренние сети) через VPN закрыт.
# Плюс ссылка-профиль маршрутизации для INCY: сайты РФ — напрямую, остальное — через VPN
# (профиль incy-routing.json в репозитории, INCY обновляет его сам).
#
# Обычно запускается из secure-server.ps1 / secure-server.sh. Вручную на сервере (root):
#   bash setup-xray.sh                                  # поставить или снова показать ссылки
#   bash setup-xray.sh --port 443 --sni j.sni-644-default.ssl.fastly.net --name client1
# Повторный запуск не меняет ключи — выданные ссылки продолжают работать.
#
set -euo pipefail

DEFAULT_PORT=443
DEFAULT_SNI=j.sni-644-default.ssl.fastly.net
PORT=""; SNI=""; NAME=""; HOST=""; QR=1

XRAY_DIR=/usr/local/etc/xray
STATE="$XRAY_DIR/vps-setup.env"
CONF="$XRAY_DIR/config.json"
CONF_NEW="$XRAY_DIR/config.new.json"
XRAY=/usr/local/bin/xray
LOG=/var/log/setup-xray.log
XHTTP_SOCK=@xray-xhttp
INSTALLER=https://github.com/XTLS/Xray-install/raw/main/install-release.sh
INCY_ROUTING="incy://autorouting/onadd/https://raw.githubusercontent.com/randomirkutsk/claude-code-vps-setup/main/incy-routing.json"

if [ -t 1 ]; then
  c_b='\033[1;34m'; c_y='\033[1;33m'; c_r='\033[1;31m'; c_g='\033[1;32m'; c_0='\033[0m'
else
  c_b=''; c_y=''; c_r=''; c_g=''; c_0=''
fi
log()  { printf "${c_b}[xray]${c_0} %s\n" "$*"; }
ok()   { printf "${c_g}[ok]${c_0} %s\n" "$*"; }
warn() { printf "${c_y}[warn]${c_0} %s\n" "$*"; }
die()  { printf "${c_r}[error]${c_0} %s\n" "$*" >&2; exit 1; }

need_val() { if [ $# -lt 2 ] || [ -z "$2" ]; then die "Опции $1 нужно значение"; fi; }
while [ $# -gt 0 ]; do
  case "$1" in
    --port)  need_val "$@"; PORT="$2"; shift 2 ;;
    --sni)   need_val "$@"; SNI="$2"; shift 2 ;;
    --name)  need_val "$@"; NAME="$2"; shift 2 ;;
    --host)  need_val "$@"; HOST="$2"; shift 2 ;;
    --no-qr) QR=0; shift ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    *) die "Неизвестная опция: $1" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "Нужны права root: sudo bash $0"
command -v apt-get >/dev/null 2>&1 || die "Поддерживаются только Debian и Ubuntu"

# --------------------- сохранённые ключи (не меняются между запусками) ---------------------
X_UUID=""; X_PRIV=""; X_PUB=""; X_SID=""; X_PATH=""; X_PORT=""; X_SNI=""
if [ -r "$STATE" ]; then
  while IFS='=' read -r k v; do
    case "$k" in X_UUID|X_PRIV|X_PUB|X_SID|X_PATH|X_PORT|X_SNI) printf -v "$k" '%s' "$v" ;; esac
  done <"$STATE"
fi
PORT="${PORT:-${X_PORT:-$DEFAULT_PORT}}"
SNI="${SNI:-${X_SNI:-$DEFAULT_SNI}}"
[[ "$PORT" =~ ^[0-9]{1,5}$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || die "Неверный порт: $PORT"
[[ "$SNI" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "Неверный SNI: $SNI"
NAME="$(printf '%s' "${NAME:-$(hostname)}" | tr -c 'A-Za-z0-9._-' '-')"

if [ -z "$HOST" ]; then
  HOST="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
  [ -n "$HOST" ] || HOST="$(hostname -I 2>/dev/null | awk '{print $1}')"
fi
[[ "$HOST" =~ ^[A-Za-z0-9.:-]+$ ]] || die "Не удалось определить адрес сервера — укажите --host"
case "$HOST" in *:*) HOST_URL="[$HOST]" ;; *) HOST_URL="$HOST" ;; esac

# Порт не должен быть занят чем-то, кроме самого xray
busy="$(ss -H -tlnp "sport = :$PORT" 2>/dev/null | grep -v '"xray"' || true)"
[ -z "$busy" ] || die "Порт $PORT уже занят другой программой — выберите другой (--port 8443): $busy"

# ------------------------------- установка -------------------------------
: >>"$LOG"
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1
missing=""
for p in curl:curl unzip:unzip qrencode:qrencode openssl:openssl; do
  command -v "${p%%:*}" >/dev/null 2>&1 || missing="$missing ${p#*:}"
done
if [ -n "$missing" ]; then
  log "Ставлю:$missing"
  apt-get -y -q -o DPkg::Lock::Timeout=600 update >>"$LOG" 2>&1 || true
  apt-get -y -q -o DPkg::Lock::Timeout=600 install ca-certificates $missing >>"$LOG" 2>&1 \
    || die "Не удалось установить пакеты (подробности: $LOG)"
fi

if [ ! -x "$XRAY" ]; then
  log "Устанавливаю Xray (официальный установщик XTLS)..."
  tmp="$(mktemp)"
  curl -fsSL "$INSTALLER" -o "$tmp" || die "Не удалось скачать установщик Xray с GitHub"
  bash "$tmp" install >>"$LOG" 2>&1 || { rm -f "$tmp"; tail -n 15 "$LOG" >&2; die "Установка Xray не удалась (подробности: $LOG)"; }
  rm -f "$tmp"
fi
[ -x "$XRAY" ] || die "Xray не найден после установки"
XVER="$("$XRAY" version 2>/dev/null | awk 'NR==1{print $2}')"

# ------------------------------- ключи -------------------------------
if [ -z "$X_UUID" ]; then X_UUID="$("$XRAY" uuid)"; fi
if [ -z "$X_PRIV" ] || [ -z "$X_PUB" ]; then
  out="$("$XRAY" x25519)"
  # форматы разных версий: "Private key:"/"Public key:", "PrivateKey:"/"Password:",
  # "PrivateKey:"/"Password (PublicKey):"
  X_PRIV="$(awk -F': *' 'tolower($1) ~ /^private ?key/ {print $2; exit}' <<<"$out")"
  X_PUB="$(awk -F': *' 'tolower($1) ~ /^(public ?key|password)/ {print $2; exit}' <<<"$out")"
  [ -n "$X_PRIV" ] && [ -n "$X_PUB" ] || die "Не удалось сгенерировать ключи Reality: $out"
fi
if [ -z "$X_SID" ]; then X_SID="$(openssl rand -hex 8)"; fi
if [ -z "$X_PATH" ]; then X_PATH="$(openssl rand -hex 6)"; fi
X_PORT="$PORT"; X_SNI="$SNI"

for v in X_UUID X_PRIV X_PUB X_SID X_PATH; do
  [[ "${!v}" =~ ^[A-Za-z0-9_-]+$ ]] || die "Неожиданное значение $v: ${!v}"
done

mkdir -p "$XRAY_DIR"
umask 077
cat >"$STATE" <<EOF
X_UUID=$X_UUID
X_PRIV=$X_PRIV
X_PUB=$X_PUB
X_SID=$X_SID
X_PATH=$X_PATH
X_PORT=$X_PORT
X_SNI=$X_SNI
EOF
umask 022

# ------------------------------- конфиг -------------------------------
SNIFF='"sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }'
cat >"$CONF_NEW" <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "reality-vision",
      "port": $X_PORT,
      "protocol": "vless",
      "settings": {
        "clients": [ { "id": "$X_UUID", "flow": "xtls-rprx-vision" } ],
        "decryption": "none",
        "fallbacks": [ { "dest": "$XHTTP_SOCK" } ]
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "dest": "$X_SNI:443",
          "serverNames": [ "$X_SNI" ],
          "privateKey": "$X_PRIV",
          "shortIds": [ "$X_SID" ]
        }
      },
      $SNIFF
    },
    {
      "tag": "reality-xhttp",
      "listen": "$XHTTP_SOCK",
      "protocol": "vless",
      "settings": {
        "clients": [ { "id": "$X_UUID" } ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "xhttpSettings": { "path": "/$X_PATH" }
      },
      $SNIFF
    }
  ],
  "outbounds": [
    { "tag": "direct", "protocol": "freedom" },
    { "tag": "block", "protocol": "blackhole" }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      { "type": "field", "ip": [ "geoip:private" ], "outboundTag": "block" },
      { "type": "field", "protocol": [ "bittorrent" ], "outboundTag": "block" }
    ]
  }
}
EOF

if ! err="$("$XRAY" run -test -c "$CONF_NEW" 2>&1)"; then
  rm -f "$CONF_NEW"
  die "Xray отклонил конфигурацию: $err"
fi
mv -f "$CONF_NEW" "$CONF"
svc_user="$(systemctl show -p User --value xray 2>/dev/null || true)"
grp="$(id -gn "${svc_user:-nobody}" 2>/dev/null || echo root)"
chgrp "$grp" "$CONF" 2>/dev/null || true
chmod 640 "$CONF"

systemctl enable xray >>"$LOG" 2>&1 || true
systemctl restart xray >>"$LOG" 2>&1 || { journalctl -u xray -n 20 --no-pager >&2 || true; die "Xray не запустился"; }
for i in 1 2 3 4 5 6 7 8 9 10; do
  if ss -H -tln "sport = :$X_PORT" 2>/dev/null | grep -q .; then break; fi
  sleep 1
done
systemctl is-active --quiet xray || { journalctl -u xray -n 20 --no-pager >&2 || true; die "Xray не запустился"; }
ss -H -tln "sport = :$X_PORT" 2>/dev/null | grep -q . || die "Xray запущен, но не слушает порт $X_PORT"

# Порт в файрволе (если ufw включён)
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
  ufw allow "$X_PORT/tcp" comment 'xray' >>"$LOG" 2>&1 || warn "Не удалось открыть порт $X_PORT в ufw"
fi

# Сайт для маскировки должен отвечать по TLS 1.3, иначе Reality не заработает
if ! curl -sk -o /dev/null -m 10 --tlsv1.3 "https://$X_SNI/" 2>/dev/null; then
  warn "Сайт для маскировки $X_SNI не отвечает по TLS 1.3 с этого сервера — VPN может не работать. Попробуйте другой: --sni www.microsoft.com"
fi

# ------------------------------- ссылки -------------------------------
COMMON="encryption=none&security=reality&sni=$X_SNI&fp=chrome&pbk=$X_PUB&sid=$X_SID"
LINK_REALITY="vless://$X_UUID@$HOST_URL:$X_PORT?$COMMON&flow=xtls-rprx-vision&type=tcp&headerType=none#$NAME-reality"
LINK_XHTTP="vless://$X_UUID@$HOST_URL:$X_PORT?$COMMON&type=xhttp&path=%2F$X_PATH&mode=auto#$NAME-xhttp"

show_qr() { if [ "$QR" -eq 1 ] && command -v qrencode >/dev/null 2>&1; then qrencode -t ANSIUTF8 -m 1 "$1"; fi; }

echo
ok "VPN работает: Xray ${XVER:-?}, порт $X_PORT/tcp, маскировка под $X_SNI"
echo
echo "Профиль 1 — Reality (основной, самый быстрый):"
echo "$LINK_REALITY"
show_qr "$LINK_REALITY"
echo
echo "Профиль 2 — XHTTP (запасной, если первый не подключается):"
echo "$LINK_XHTTP"
show_qr "$LINK_XHTTP"
echo
echo "Маршрутизация для INCY — сайты РФ напрямую, остальное через VPN (открыть ссылку на устройстве с INCY или отсканировать QR):"
echo "$INCY_ROUTING"
show_qr "$INCY_ROUTING"
echo
echo "Показать ссылки снова: bash $0"
