#!/usr/bin/env bash
#
# deploy_lampa.sh — разворачивает на чистом сервере связку:
#   • TorrServer            — стрим торрентов в веб (systemd, :8090)
#   • Lampa-плагин torrents — авто-настройка парсера + TorrServer в Lampa
#                             (раздаётся python http.server, systemd, :80)
#
# Спрашивает при разворачивании, нужны ли пароли (http-auth на TorrServer).
# Идемпотентен: можно перезапускать, перетирает конфиги начисто.
#
# Запуск:  sudo bash deploy_lampa.sh
#
set -euo pipefail

# ───────────────────────── дефолты (можно переопределить env) ─────────────────────────
PARSER_URL_DEF="${PARSER_URL:-jr.maxvol.pro}"   # JacRed: rutor/rutracker/nnmclub/kinozal...
TS_PORT_DEF="${TS_PORT:-8090}"                  # порт TorrServer
PLUGIN_PORT_DEF="${PLUGIN_PORT:-80}"            # порт раздачи плагина
TS_LOGIN_DEF="${TS_LOGIN:-torr}"
PLUGIN_NAME_DEF="${PLUGIN_NAME:-t}"             # имя файла плагина в URL (коротко — для пульта)
TS_VERSION="${TS_VERSION:-latest}"              # версия TorrServer (тег github или latest)

TORR_DIR=/opt/torrserver
TORR_BIN="$TORR_DIR/TorrServer"
TORR_DATA=/var/lib/torrserver
PLUGIN_DIR=/opt/lampa-plugins

c()   { printf '\033[1;36m%s\033[0m\n' "$*"; }   # инфо
ok()  { printf '\033[1;32m✓ %s\033[0m\n' "$*"; }
warn(){ printf '\033[1;33m! %s\033[0m\n' "$*"; }
die() { printf '\033[1;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "запускать от root (sudo bash $0)"

# ───────────────────────── 0. опрос ─────────────────────────
c "=== Настройка разворачивания Lampa + TorrServer ==="

# Внешний адрес берём у самого сервера, на котором разворачиваемся (без вопроса).
# Можно переопределить через env: HOST=1.2.3.4 bash deploy_lampa.sh
HOST="${HOST:-$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)}"
[ -n "$HOST" ] || HOST="$(hostname -I | awk '{print $1}')"   # фолбэк — локальный IP
[ -n "$HOST" ] || die "не смог определить IP сервера (задай вручную: HOST=1.2.3.4 bash $0)"
c "IP этого сервера: $HOST"

read -rp "Адрес парсера торрентов (JacRed) [$PARSER_URL_DEF]: " PARSER_URL
PARSER_URL="${PARSER_URL:-$PARSER_URL_DEF}"

read -rp "Порт TorrServer [$TS_PORT_DEF]: " TS_PORT
TS_PORT="${TS_PORT:-$TS_PORT_DEF}"
read -rp "Порт раздачи плагина [$PLUGIN_PORT_DEF]: " PLUGIN_PORT
PLUGIN_PORT="${PLUGIN_PORT:-$PLUGIN_PORT_DEF}"

# Имя плагина = путь в URL. В Lampa его вводят с пульта — чем короче, тем лучше.
warn "Совет: имя плагина придётся вводить с пульта в Lampa — делай короткое (1-2 буквы, напр. 't')."
read -rp "Имя плагина [$PLUGIN_NAME_DEF]: " PLUGIN_NAME
PLUGIN_NAME="${PLUGIN_NAME:-$PLUGIN_NAME_DEF}"
# чистим: без .js, без слешей/пробелов, нижний регистр
PLUGIN_NAME="$(printf '%s' "$PLUGIN_NAME" | tr 'A-Z' 'a-z' | sed 's/\.js$//; s#[^a-z0-9._-]##g')"
[ -n "$PLUGIN_NAME" ] || PLUGIN_NAME="$PLUGIN_NAME_DEF"
[ "${#PLUGIN_NAME}" -gt 4 ] && warn "имя '$PLUGIN_NAME' длинновато для пульта — но ок, оставляю"
PLUGIN_FILE="$PLUGIN_NAME.js"

# --- Главный вопрос: нужны ли пароли ---
NEED_AUTH=0
read -rp "Защитить TorrServer паролем (http-auth)? [Y/n]: " a
case "${a:-Y}" in
  [Nn]*) NEED_AUTH=0; warn "TorrServer будет открыт без пароля";;
  *)     NEED_AUTH=1;;
esac

if [ "$NEED_AUTH" = 1 ]; then
  read -rp "  Логин TorrServer [$TS_LOGIN_DEF]: " TS_LOGIN
  TS_LOGIN="${TS_LOGIN:-$TS_LOGIN_DEF}"
  while :; do
    read -rsp "  Пароль TorrServer: " TS_PASSWORD; echo
    [ -n "$TS_PASSWORD" ] || { warn "пустой пароль — повтори"; continue; }
    read -rsp "  Повтори пароль:    " TS_PASSWORD2; echo
    [ "$TS_PASSWORD" = "$TS_PASSWORD2" ] && break
    warn "пароли не совпали — заново"
  done
else
  TS_LOGIN=""; TS_PASSWORD=""
fi

TS_URL="http://$HOST:$TS_PORT"
echo
c "Итог: TorrServer=$TS_URL  парсер=$PARSER_URL  плагин=http://$HOST:$PLUGIN_PORT/$PLUGIN_FILE  пароль=$([ $NEED_AUTH = 1 ] && echo да || echo нет)"
read -rp "Поехали? [Y/n]: " go; case "${go:-Y}" in [Nn]*) die "отмена";; esac

# ───────────────────────── 1. зависимости ─────────────────────────
c "[1/6] Зависимости (python3, curl)…"
if command -v apt-get >/dev/null; then
  apt-get update -qq && apt-get install -y -qq python3 curl ca-certificates >/dev/null
elif command -v dnf >/dev/null; then
  dnf install -y -q python3 curl ca-certificates >/dev/null
fi
command -v python3 >/dev/null || die "нет python3"
ok "зависимости на месте"

# ───────────────────────── 2. системные пользователи ─────────────────────────
c "[2/6] Сервисные пользователи…"
id torrserver >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin torrserver
id lampaplug  >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin lampaplug
ok "torrserver, lampaplug"

# ───────────────────────── 3. бинарь TorrServer ─────────────────────────
c "[3/6] TorrServer…"
mkdir -p "$TORR_DIR" "$TORR_DATA"
if [ ! -x "$TORR_BIN" ]; then
  case "$(uname -m)" in
    x86_64|amd64) AR=amd64;;
    aarch64|arm64) AR=arm64;;
    armv7l) AR=arm7;;
    *) die "неизвестная архитектура $(uname -m)";;
  esac
  if [ "$TS_VERSION" = latest ]; then
    DL="https://github.com/YouROK/TorrServer/releases/latest/download/TorrServer-linux-$AR"
  else
    DL="https://github.com/YouROK/TorrServer/releases/download/$TS_VERSION/TorrServer-linux-$AR"
  fi
  c "  качаю $DL"
  curl -fL --retry 3 -o "$TORR_BIN" "$DL" || die "не скачал TorrServer"
  chmod +x "$TORR_BIN"
else
  ok "  бинарь уже есть, оставляю"
fi

# http-auth: accs.db — JSON-карта логин→пароль
if [ "$NEED_AUTH" = 1 ]; then
  python3 - "$TS_LOGIN" "$TS_PASSWORD" >"$TORR_DATA/accs.db" <<'PY'
import json,sys; print(json.dumps({sys.argv[1]: sys.argv[2]}))
PY
  chmod 600 "$TORR_DATA/accs.db"
  AUTH_FLAG=" --httpauth"
else
  rm -f "$TORR_DATA/accs.db"
  AUTH_FLAG=""
fi
chown -R torrserver:torrserver "$TORR_DIR" "$TORR_DATA"

cat >/etc/systemd/system/torrserver.service <<EOF
[Unit]
Description=TorrServer - stream torrent to web
After=network-online.target
Wants=network-online.target

[Service]
User=torrserver
Group=torrserver
Type=simple
WorkingDirectory=$TORR_DATA
ExecStart=$TORR_BIN --port $TS_PORT$AUTH_FLAG
Restart=always
RestartSec=5

# Hardening (safe for TorrServer)
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=$TORR_DATA

[Install]
WantedBy=multi-user.target
EOF
ok "TorrServer на :$TS_PORT$([ $NEED_AUTH = 1 ] && echo ' (с паролем)')"

# ───────────────────────── 4. сборка Lampa-плагина ─────────────────────────
c "[4/6] Сборка плагина $PLUGIN_FILE…"
mkdir -p "$PLUGIN_DIR"
if [ "$NEED_AUTH" = 1 ]; then
  TS_AUTH_JS=true; TS_LOGIN_JS="$TS_LOGIN"; TS_PASS_JS="$TS_PASSWORD"
else
  TS_AUTH_JS=false; TS_LOGIN_JS=""; TS_PASS_JS=""
fi

cat >"$PLUGIN_DIR/$PLUGIN_FILE" <<EOF
(function () {
    'use strict';

    // --- Конфиг сгенерирован deploy_lampa.sh ---
    var PARSER_URL    = '$PARSER_URL';        // JacRed (rutor/rutracker/nnmclub/kinozal...)
    var PARSER_KEY    = '';                    // ключ не требуется
    var TORRSERVER    = '$TS_URL';            // твой TorrServer
    var TS_AUTH       = $TS_AUTH_JS;
    var TS_LOGIN      = '$TS_LOGIN_JS';
    var TS_PASSWORD   = '$TS_PASS_JS';
    // -------------------------------------------

    function apply() {
        if (!window.Lampa || !Lampa.Storage) {
            return setTimeout(apply, 500);
        }
        var S = Lampa.Storage;

        // Парсер торрентов (JacRed совместим с интерфейсом jackett)
        S.set('parser_use', true);
        S.set('parser_torrent_type', 'jackett');
        S.set('jackett_url', PARSER_URL);
        S.set('jackett_key', PARSER_KEY);

        // TorrServer
        S.set('torrserver_url', TORRSERVER);
        S.set('torrserver_use_link', '1');
        S.set('torrserver_auth', TS_AUTH);
        S.set('torrserver_login', TS_LOGIN);
        S.set('torrserver_password', TS_PASSWORD);

        if (Lampa.Noty) {
            Lampa.Noty.show('Торренты настроены: парсер ' + PARSER_URL + ' + TorrServer. Перезапустите Lampa.');
        }
        console.log('[torrents-setup] applied:', { parser: PARSER_URL, torrserver: TORRSERVER });
    }
    apply();
})();
EOF
# torrents.js — алиас (привычное длинное имя), сам файл — короткий для пульта
[ "$PLUGIN_FILE" = torrents.js ] || ln -sfn "$PLUGIN_FILE" "$PLUGIN_DIR/torrents.js"
chown -R lampaplug:lampaplug "$PLUGIN_DIR"
ok "плагин собран: $PLUGIN_FILE (+ алиас torrents.js)"

cat >/etc/systemd/system/lampa-plugins.service <<EOF
[Unit]
Description=Static server for Lampa plugins
After=network-online.target
Wants=network-online.target

[Service]
User=lampaplug
Group=lampaplug
Type=simple
WorkingDirectory=$PLUGIN_DIR
ExecStart=/usr/bin/python3 -m http.server $PLUGIN_PORT --bind 0.0.0.0 --directory $PLUGIN_DIR
Restart=always
RestartSec=5

# Привязка к привилегированному порту без root
AmbientCapabilities=CAP_NET_BIND_SERVICE
# Hardening
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

# ───────────────────────── 5. firewall ─────────────────────────
c "[5/6] Firewall…"
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q active; then
  ufw allow "$TS_PORT"/tcp     >/dev/null 2>&1 || true
  ufw allow "$PLUGIN_PORT"/tcp >/dev/null 2>&1 || true
  ok "ufw: открыты $TS_PORT, $PLUGIN_PORT"
else
  warn "ufw неактивен — пропускаю (проверь облачный firewall провайдера)"
fi

# ───────────────────────── 6. запуск ─────────────────────────
c "[6/6] Запуск сервисов…"
systemctl daemon-reload
systemctl enable --now torrserver.service   >/dev/null 2>&1
systemctl enable --now lampa-plugins.service >/dev/null 2>&1
sleep 2
systemctl is-active --quiet torrserver.service    || { journalctl -u torrserver -n 20 --no-pager; die "TorrServer не поднялся"; }
systemctl is-active --quiet lampa-plugins.service || { journalctl -u lampa-plugins -n 20 --no-pager; die "сервер плагина не поднялся"; }

echo
ok "Готово!"
cat <<EOF

  ┌──────────────────────────────────────────────────────────┐
  Плагин для Lampa  (Настройки → Расширения → добавить URL):
      http://$HOST:$PLUGIN_PORT/$PLUGIN_FILE$([ "$PLUGIN_PORT" = 80 ] && printf '\n      (порт 80 — можно вводить без :80, короче для пульта)')

  TorrServer:
      $TS_URL
EOF
if [ "$NEED_AUTH" = 1 ]; then
  printf '      логин: %s   пароль: %s\n' "$TS_LOGIN" "$TS_PASSWORD"
else
  printf '      без пароля\n'
fi
cat <<EOF
  └──────────────────────────────────────────────────────────┘

  Статус:  systemctl status torrserver lampa-plugins
  Логи:    journalctl -u torrserver -f
EOF
