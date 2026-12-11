#!/usr/bin/env bash
#
# setup-claude.sh — ставит Claude Code на Linux-VPS БЕЗ Node.js,
# настраивает устойчивую к обрывам SSH сессию (tmux) и команду-обёртку `cc`.
# Скрипт идемпотентный: можно гонять повторно и на разных серверах.
#
# Запуск (см. README):
#   curl -fsSL -o setup-claude.sh https://raw.githubusercontent.com/<USER>/<REPO>/main/setup-claude.sh
#   bash setup-claude.sh
#
set -euo pipefail

# ----- настройки (можно переопределить переменными окружения) -----
TMUX_SESSION="${CC_SESSION:-claude}"   # имя постоянной tmux-сессии
WRAPPER_NAME="${CC_WRAPPER:-cc}"       # имя команды-обёртки
BIN_DIR="$HOME/.local/bin"
ENV_FILE="$HOME/.config/claude-code/env"
MARKER="# >>> claude-code setup >>>"
MARKER_END="# <<< claude-code setup <<<"

# ----- вывод -----
c_blue='\033[1;34m'; c_yellow='\033[1;33m'; c_red='\033[1;31m'; c_green='\033[1;32m'; c_off='\033[0m'
log()  { printf "${c_blue}[setup]${c_off} %s\n" "$*"; }
ok()   { printf "${c_green}[ok]${c_off} %s\n" "$*"; }
warn() { printf "${c_yellow}[warn]${c_off} %s\n" "$*"; }
err()  { printf "${c_red}[error]${c_off} %s\n" "$*" >&2; }

# ----- sudo (на свежем VPS часто работаешь из-под root — тогда sudo не нужен) -----
if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
elif command -v sudo >/dev/null 2>&1; then
  SUDO="sudo"
else
  SUDO=""
fi

# ----- менеджер пакетов (apt/dnf/yum/apk/pacman) -----
pkg_install() {
  local pkg="$1"
  if command -v apt-get >/dev/null 2>&1; then
    $SUDO apt-get update -y && $SUDO apt-get install -y "$pkg"
  elif command -v dnf >/dev/null 2>&1; then
    $SUDO dnf install -y "$pkg"
  elif command -v yum >/dev/null 2>&1; then
    $SUDO yum install -y "$pkg"
  elif command -v apk >/dev/null 2>&1; then
    $SUDO apk add --no-cache "$pkg"
  elif command -v pacman >/dev/null 2>&1; then
    $SUDO pacman -Sy --noconfirm "$pkg"
  else
    warn "Не распознал пакетный менеджер — поставь '$pkg' вручную."
    return 1
  fi
}

ensure_cmd() {
  local cmd="$1" pkg="${2:-$1}"
  if command -v "$cmd" >/dev/null 2>&1; then
    ok "$cmd уже есть"
  else
    log "Ставлю $pkg ..."
    pkg_install "$pkg" || { err "Не смог поставить $pkg"; exit 1; }
  fi
}

# ============ 1. базовые зависимости ============
ensure_cmd curl
ensure_cmd tmux

# ============ 2. Claude Code (нативный бинарник, без Node.js) ============
mkdir -p "$BIN_DIR"
export PATH="$BIN_DIR:$PATH"
if command -v claude >/dev/null 2>&1; then
  log "Claude Code уже стоит — пробую обновить ..."
  claude update 2>/dev/null || curl -fsSL https://claude.ai/install.sh | bash
else
  log "Ставлю Claude Code (нативный установщик) ..."
  curl -fsSL https://claude.ai/install.sh | bash
fi

if ! command -v claude >/dev/null 2>&1 && [ ! -x "$BIN_DIR/claude" ]; then
  err "claude не найден после установки. Проверь вывод установщика выше."
  exit 1
fi
ok "Claude Code установлен ($(claude --version 2>/dev/null || echo 'версию уточни через: claude --version'))"

# ============ 3. PATH в rc-файл (bash/zsh) ============
case "${SHELL:-}" in
  *zsh) RC="$HOME/.zshrc" ;;
  *)    RC="$HOME/.bashrc" ;;
esac
touch "$RC"
if ! grep -qF "$MARKER" "$RC"; then
  log "Прописываю PATH в $RC"
  {
    echo ""
    echo "$MARKER"
    echo 'export PATH="$HOME/.local/bin:$PATH"'
    echo "[ -f \"$ENV_FILE\" ] && source \"$ENV_FILE\""
    echo "$MARKER_END"
  } >> "$RC"
else
  ok "Блок настроек в $RC уже есть — не дублирую"
fi

# ============ 4. API-ключ (необязательно; можно войти и через подписку/OAuth) ============
mkdir -p "$(dirname "$ENV_FILE")"
if [ -n "${ANTHROPIC_API_KEY:-}" ]; then
  log "Сохраняю ANTHROPIC_API_KEY в $ENV_FILE (права 600, в репозиторий НЕ попадает)"
  printf 'export ANTHROPIC_API_KEY=%q\n' "$ANTHROPIC_API_KEY" > "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  AUTH_NOTE="ключ сохранён — Claude будет готов сразу"
else
  AUTH_NOTE="ключ не задан. При первом запуске 'cc' войди через подписку (OAuth), либо перезапусти скрипт с ANTHROPIC_API_KEY=..."
fi

# ============ 5. команда-обёртка `cc` (постоянная tmux-сессия) ============
WRAPPER="$BIN_DIR/$WRAPPER_NAME"
log "Создаю команду '$WRAPPER_NAME' -> $WRAPPER"
cat > "$WRAPPER" <<EOF
#!/usr/bin/env bash
# Открывает (или создаёт) постоянную tmux-сессию с Claude Code.
# Сессия переживает обрыв SSH: переподключился -> снова '$WRAPPER_NAME' -> ты там же.
set -euo pipefail
SESSION="\${CC_SESSION:-$TMUX_SESSION}"
export PATH="\$HOME/.local/bin:\$PATH"
[ -f "$ENV_FILE" ] && source "$ENV_FILE"

# нет tmux или уже внутри tmux — просто запускаем claude здесь (без вложенности)
if ! command -v tmux >/dev/null 2>&1 || [ -n "\${TMUX:-}" ]; then
  exec claude "\$@"
fi

# сессия уже живёт — подцепляемся
if tmux has-session -t "\$SESSION" 2>/dev/null; then
  exec tmux attach -t "\$SESSION"
fi

# создаём новую, запускаем в ней claude и подцепляемся
tmux new-session -d -s "\$SESSION" -c "\$PWD"
if [ "\$#" -gt 0 ]; then
  tmux send-keys -t "\$SESSION" "claude \$*" C-m
else
  tmux send-keys -t "\$SESSION" "claude" C-m
fi
exec tmux attach -t "\$SESSION"
EOF
chmod +x "$WRAPPER"

# ============ готово ============
echo ""
ok "Готово."
echo "Дальше:"
echo "  1) Обнови текущую сессию:   source \"$RC\"    (или просто переподключись по SSH)"
echo "  2) Запусти Claude Code:     $WRAPPER_NAME"
echo "  3) Отцепиться, не закрывая:  Ctrl-b, затем d     |  вернуться: $WRAPPER_NAME"
echo ""
echo "Авторизация: $AUTH_NOTE"
echo "Постоянная сессия tmux: '$TMUX_SESSION' (переживает обрыв SSH)."
