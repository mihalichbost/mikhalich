#!/usr/bin/env bash
# =====================================================================
#  mikhalich — меню настройки ноды Remnawave (self-steal + Remnanode)
#  Ubuntu 22.04 / 24.04
#
#  Первый запуск:  bash mikhalich.sh
#  Дальше:         mikhalich
#  Быстрая проверка без меню:  mikhalich check
# =====================================================================

VERSION="1.5.0"

# Если выложишь скрипт на GitHub (raw-ссылка) — впиши её сюда.
# Тогда заработает пункт «Обновить скрипт» и установка одной командой.
SCRIPT_URL="https://raw.githubusercontent.com/mihalichbost/mikhalich/main/mikhalich.sh"

CONF="/etc/mikhalich.conf"
BIN="/usr/local/bin/mikhalich"
SELFSTEAL_DIR="/opt/selfsteal"
NODE_DIR="/opt/remnanode"
CADDY_NAME="caddy-selfsteal"
MASK_NAME="caddy-mask"
NODE_NAME="remnanode"

# Значения по умолчанию (меняются в процессе и сохраняются в $CONF)
PANEL_IP="178.105.101.138"
DOMAIN=""
SITE_TEMPLATE=""   # mirror / footage / meteo / custom

[[ -f "$CONF" ]] && source "$CONF"

# Порт ноды (Node Port из панели) — всегда один и тот же
NODE_PORT="51030"

# Образ ноды. По умолчанию — latest.
# ВНИМАНИЕ: в 3.4.5 (9.11.2026, xray 26.11.9) есть баг Reality+Fragment:
# при включённой в панели опции Fragment ядро падает в цикле (panic fragmentConn)
# и нода лежит. Если такое повторится — запинь образ, прописав в /etc/mikhalich.conf:
#   NODE_IMAGE_PIN="remnawave/node:3.4.4"
NODE_IMAGE_PIN="${NODE_IMAGE_PIN:-remnawave/node:latest}"

set -o pipefail
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

# ---------------------------------------------------------------------
#  Оформление
# ---------------------------------------------------------------------
C_RED="\e[31m"; C_GRN="\e[32m"; C_YEL="\e[33m"; C_CYN="\e[36m"; C_B="\e[1m"; C_0="\e[0m"

ok()    { echo -e "${C_GRN}✔ $*${C_0}"; }
err()   { echo -e "${C_RED}✘ $*${C_0}"; }
warn()  { echo -e "${C_YEL}! $*${C_0}"; }
info()  { echo -e "  $*"; }
step()  { echo; echo -e "${C_CYN}${C_B}==> $*${C_0}"; }
pause() { echo; read -rp "Нажми Enter, чтобы вернуться в меню..." _; }
ask_yes() { local a; read -rp "$1 [y/N] " a; [[ "$a" =~ ^[YyДд]$ ]]; }

save_conf() {
  printf 'DOMAIN=%q\nNODE_PORT=%q\nPANEL_IP=%q\nSITE_TEMPLATE=%q\nNODE_IMAGE_PIN=%q\n' \
    "$DOMAIN" "$NODE_PORT" "$PANEL_IP" "$SITE_TEMPLATE" "$NODE_IMAGE_PIN" > "$CONF"
}

# ---------------------------------------------------------------------
#  Служебное
# ---------------------------------------------------------------------
need_root() {
  if [[ $EUID -ne 0 ]]; then
    err "Запусти от root: sudo bash $0"
    exit 1
  fi
}

install_self() {
  local me
  me="$(readlink -f "$0" 2>/dev/null)"
  [[ "$me" == "$BIN" ]] && return 0
  if [[ -f "$0" ]]; then
    cp "$0" "$BIN"
  elif [[ -n "$SCRIPT_URL" ]]; then
    curl -fsSL "$SCRIPT_URL" -o "$BIN" || return 0
  else
    return 0
  fi
  chmod +x "$BIN"
  ok "Команда установлена. Дальше просто пиши: mikhalich"
  sleep 1
}

base_packages() {
  local missing=0 c
  for c in curl nano ufw dig openssl ss; do
    command -v "$c" >/dev/null 2>&1 || missing=1
  done
  [[ $missing -eq 0 ]] && return 0
  step "Установка нужных пакетов"
  apt-get update -y && apt-get install -y curl nano ufw dnsutils openssl ca-certificates iproute2
}

public_ip() {
  curl -4 -s --max-time 8 https://api.ipify.org 2>/dev/null \
    || curl -4 -s --max-time 8 https://ifconfig.me 2>/dev/null
}

container_state() {
  # печатает: работает / остановлен / не установлен
  local st
  st=$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)
  case "$st" in
    true)  echo -e "${C_GRN}работает${C_0}" ;;
    false) echo -e "${C_RED}остановлен${C_0}" ;;
    *)     echo -e "${C_YEL}не установлен${C_0}" ;;
  esac
}

is_running() { [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == "true" ]]; }

ssh_port() {
  local p
  p=$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}')
  echo "${p:-22}"
}

# ---------------------------------------------------------------------
#  Домен и DNS
# ---------------------------------------------------------------------
ask_domain() {
  local d
  echo
  echo "Домен ноды — поддомен, у которого A-запись указывает на этот сервер."
  echo "Например: example.com"
  read -rp "Домен${DOMAIN:+ [Enter = $DOMAIN]}: " d
  d="${d:-$DOMAIN}"
  d="${d,,}"; d="${d// /}"; d="${d#http://}"; d="${d#https://}"; d="${d%%/*}"
  if [[ ! "$d" =~ ^[a-z0-9.-]+\.[a-z]{2,}$ ]]; then
    err "Это не похоже на домен: '$d'"
    return 1
  fi
  DOMAIN="$d"
  save_conf
}

dns_check() {
  local ip ips
  step "Проверка DNS для $DOMAIN"
  ip=$(public_ip)
  ips=$(dig +short A "$DOMAIN" @8.8.8.8 2>/dev/null | grep -E '^[0-9.]+$')
  info "IP этого сервера:  ${ip:-не удалось определить}"
  info "A-запись домена:   ${ips:-нет}"
  if [[ -z "$ips" ]]; then
    err "У домена нет A-записи."
    info "Создай в DNS запись типа A: $DOMAIN → ${ip:-IP сервера}"
    info "Подожди 5–15 минут и запусти снова."
    return 1
  fi
  if [[ -z "$ip" ]] || ! grep -qx "$ip" <<<"$ips"; then
    warn "A-запись не совпадает с IP сервера."
    info "Это нормально, только если у сервера несколько IP и домен смотрит на один из них."
    ask_yes "Продолжить?" || return 1
  fi
  ok "DNS в порядке"
}

# ---------------------------------------------------------------------
#  Docker
# ---------------------------------------------------------------------
docker_install() {
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    systemctl enable --now docker >/dev/null 2>&1
    ok "Docker уже установлен"
    return 0
  fi
  step "Установка Docker (пара минут)"
  if curl -fsSL https://get.docker.com | sh; then
    systemctl enable --now docker >/dev/null 2>&1
    ok "Docker установлен"
  else
    err "Не удалось установить Docker"
    return 1
  fi
}

# Установить Docker, а если он уже есть — обновить до последней версии
docker_update() {
  if ! command -v docker >/dev/null 2>&1; then
    docker_install
    return
  fi

  step "Проверка версии Docker"
  if ! dpkg -s docker-ce >/dev/null 2>&1; then
    warn "Docker установлен не из официального репозитория (пакет docker.io из Ubuntu)."
    info "Автообновление для него не работает, используем как есть."
    if ! docker compose version >/dev/null 2>&1; then
      err "Нет команды 'docker compose'. Поставь: apt install docker-compose-v2"
      return 1
    fi
    return 0
  fi

  apt-get update -y >/dev/null 2>&1
  local inst cand
  inst=$(dpkg-query -W -f='${Version}' docker-ce 2>/dev/null)
  cand=$(apt-cache policy docker-ce 2>/dev/null | awk '/Candidate:/{print $2}')
  info "Установлена: $(docker --version 2>/dev/null)"

  if [[ -z "$cand" || "$cand" == "(none)" || "$inst" == "$cand" ]]; then
    ok "Docker последней версии"
  else
    step "Обновление Docker"
    if apt-get install -y --only-upgrade docker-ce docker-ce-cli containerd.io \
         docker-buildx-plugin docker-compose-plugin; then
      ok "Docker обновлён: $(docker --version 2>/dev/null)"
    else
      err "Не удалось обновить Docker"
      return 1
    fi
  fi
  systemctl enable --now docker >/dev/null 2>&1
}

# ---------------------------------------------------------------------
#  Нода Remnawave
# ---------------------------------------------------------------------
node_install() {
  base_packages
  docker_update || return 1

  step "Папка ноды $NODE_DIR"
  mkdir -p "$NODE_DIR" && cd "$NODE_DIR" || { err "Не удалось создать $NODE_DIR"; return 1; }
  local f="$NODE_DIR/docker-compose.yml" port

  if [[ -s "$f" ]] && ! ask_yes "Нода уже настроена. Заменить docker-compose на новый из панели? (n = оставить текущий)"; then
    info "Оставляем текущий docker-compose.yml"
  else
    echo
    info "1. В панели: Ноды → Управление → «+», заполни форму"
    info "   Node Port: ${C_B}${NODE_PORT}${C_0}"
    info "2. Нажми «Copy docker-compose.yml»"
    info "3. Сейчас откроется редактор. Вставь туда скопированное:"
    info "   правая кнопка мыши  или  Ctrl+Shift+V"
    info "4. Сохрани: ${C_B}Ctrl+O${C_0}, затем ${C_B}Enter${C_0}. Выйди: ${C_B}Ctrl+X${C_0}"
    echo
    read -rp "Нажми Enter, чтобы открыть редактор..." _
    [[ -f "$f" ]] && cp "$f" "$f.bak"
    : > "$f"
    nano "$f"

    if ! grep -q "remnawave/node" "$f"; then
      err "В файле нет конфигурации ноды — похоже, вставка не сработала."
      [[ -f "$f.bak" ]] && mv "$f.bak" "$f" && info "Вернул прежний docker-compose.yml"
      return 1
    fi
    ok "docker-compose.yml сохранён"
  fi

  # Если задан пин образа (не latest) — подставляем его вместо latest из панели.
  if [[ "$NODE_IMAGE_PIN" != "remnawave/node:latest" ]]; then
    if grep -q "remnawave/node:latest" "$f"; then
      sed -i "s|image: remnawave/node:latest|image: ${NODE_IMAGE_PIN}|" "$f"
      ok "Образ ноды запинен: ${NODE_IMAGE_PIN} (вместо latest)"
    elif ! grep -q "image: ${NODE_IMAGE_PIN}" "$f"; then
      warn "Образ ноды отличается от ${NODE_IMAGE_PIN} — проверь вручную"
    fi
  fi

  port=$(grep -oE 'NODE_PORT"?[[:space:]]*[=:][[:space:]]*"?[0-9]+' "$f" | grep -oE '[0-9]+$' | head -1)
  if [[ -n "$port" && "$port" != "$NODE_PORT" ]]; then
    warn "В docker-compose порт ноды $port, а в скрипте $NODE_PORT."
    warn "Файрвол откроет $NODE_PORT — исправь Node Port в панели или в скрипте."
  fi

  firewall_setup

  step "Запуск ноды"
  if ! docker compose up -d; then
    err "Нода не запустилась"
    return 1
  fi
  echo
  ok "Нода запущена. Теперь в панели нажми «Далее», выбери профиль и «Создать»."
  echo -e "${C_YEL}Ниже логи ноды. Выход из логов — Ctrl+C (нода продолжит работать).${C_0}"
  sleep 2
  docker compose logs -f -t
}

# ---------------------------------------------------------------------
#  Файрвол
# ---------------------------------------------------------------------
firewall_setup() {
  step "Настройка файрвола"
  local sp
  sp=$(ssh_port)
  ufw allow "$sp"/tcp >/dev/null
  ufw allow 80/tcp >/dev/null
  ufw allow 443/tcp >/dev/null
  ufw allow from "$PANEL_IP" to any port "$NODE_PORT" proto tcp >/dev/null
  # если порт ноды раньше был открыт всем — закрываем
  ufw delete allow "$NODE_PORT"/tcp >/dev/null 2>&1
  ufw delete allow "$NODE_PORT" >/dev/null 2>&1
  ufw --force enable >/dev/null
  ok "Открыто: SSH ($sp), 80, 443. Порт ноды $NODE_PORT — только для панели $PANEL_IP"
  echo
  ufw status
}

# ---------------------------------------------------------------------
#  Self-steal (Caddy)
# ---------------------------------------------------------------------
free_ports() {
  local svc busy
  # Свой контейнер останавливаем, чтобы проверить порты честно
  # (сертификаты в томе caddy_data при этом сохраняются)
  if [[ -f "$SELFSTEAL_DIR/docker-compose.yml" ]]; then
    (cd "$SELFSTEAL_DIR" && docker compose down >/dev/null 2>&1)
  fi
  for svc in nginx apache2 caddy; do
    if systemctl is-active --quiet "$svc" 2>/dev/null; then
      warn "Работает служба $svc (установлена не этим скриптом) — она мешает self-steal."
      warn "Если Reality сейчас смотрит на неё, VPN на этой ноде прервётся,"
      warn "пока в inbound не будет target 127.0.0.1:9443."
      if ask_yes "Остановить и отключить $svc?"; then
        systemctl disable --now "$svc"
      else
        return 1
      fi
    fi
  done
  # 80 — HTTP, 9443 — маска Reality, 9444 — сайт+ACME, 2019 — админка Caddy
  busy=$(ss -tlnpH '( sport = :80 or sport = :9443 or sport = :9444 or sport = :2019 )' 2>/dev/null)
  if [[ -n "$busy" ]]; then
    err "Порты 80 / 9443 / 9444 / 2019 заняты другой программой:"
    echo "$busy"
    info "Если это другой Caddy в Docker, найди его: docker ps -a | grep -i caddy"
    info "и останови: docker stop ИМЯ && docker update --restart=no ИМЯ"
    return 1
  fi
}

write_caddy_files() {
  mkdir -p "$SELFSTEAL_DIR/html"

  # Основной Caddy: сайт домена на 9444 — держит ACME-сертификат и его автопродление.
  cat > "$SELFSTEAL_DIR/Caddyfile" <<EOF
{
    https_port 9444
    http_port 80
    auto_https disable_redirects
    default_sni ${DOMAIN}
}

http://${DOMAIN} {
    redir https://${DOMAIN}{uri} permanent
}

https://${DOMAIN} {
    bind 127.0.0.1
    log {
        output stdout
        format json
    }
    header Strict-Transport-Security "max-age=31536000; includeSubDomains"
    root * /var/www/html
    try_files {path} {path}.html {path}/index.html
    file_server
    handle_errors {
        rewrite * /404.html
        file_server
    }
}
EOF

  # Маска Reality (отдельный контейнер, порт 9443 — туда смотрит inbound target).
  # Статический сертификат домена отдаётся на ЛЮБОЙ SNI. Без этого Caddy отвечает
  # TLS-алертом на чужой SNI (default_sni работает только для пустого SNI),
  # и по алерту детекторы распознают Reality-сервер.
  # Путь к файлам — хранилище Caddy от Let's Encrypt; если issuer другой
  # (ZeroSSL и т.п.), поправь имя каталога acme-...
  cat > "$SELFSTEAL_DIR/Caddyfile-mask" <<EOF
{
    https_port 9443
    http_port 8080
    auto_https off
    admin off
}

:9443 {
    bind 127.0.0.1
    tls /data/caddy/certificates/acme-v02.api.letsencrypt.org-directory/${DOMAIN}/${DOMAIN}.crt /data/caddy/certificates/acme-v02.api.letsencrypt.org-directory/${DOMAIN}/${DOMAIN}.key
    log {
        output stdout
        format json
    }
    header Strict-Transport-Security "max-age=31536000; includeSubDomains"
    root * /var/www/html
    try_files {path} {path}.html {path}/index.html
    file_server
    handle_errors {
        rewrite * /404.html
        file_server
    }
}
EOF

  # Сайт-маскировка: ставится, если сайта нет или там старая заглушка
  site_ensure

  cat > "$SELFSTEAL_DIR/docker-compose.yml" <<EOF
services:
  caddy:
    image: caddy:2
    container_name: ${CADDY_NAME}
    restart: always
    network_mode: host
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile
      - ./html:/var/www/html
      - caddy_data:/data
      - caddy_config:/config

  mask:
    image: caddy:2
    container_name: ${MASK_NAME}
    restart: always
    network_mode: host
    volumes:
      - ./Caddyfile-mask:/etc/caddy/Caddyfile
      - ./html:/var/www/html
      - caddy_data:/data
      - caddy_mask_config:/config

volumes:
  caddy_data:
  caddy_config:
  caddy_mask_config:
EOF

  # Страховка: ACME раз в ~90 дней перезаписывает файлы сертификата, маска
  # перечитывает их сама (Caddy следит за файлами), но раз в сутки мы её
  # тихо перезапускаем. На 9443 ходят только «чужие» подключения, поэтому
  # VPN-клиенты этого не замечают.
  cat > /etc/cron.d/mikhalich-mask <<EOF
17 4 * * * root docker restart ${MASK_NAME} >/dev/null 2>&1
EOF
}

# ---------------------------------------------------------------------
#  Сайты-маскировки (на каждую ноду ставится случайный)
# ---------------------------------------------------------------------
decoy_mirror() {
  local d="$1" host="${2:-example.com}"
  mkdir -p "$d/assets" "$d/assets/css" "$d/assets/img" "$d/assets/js" "$d/manifests"
  cat > "$d/404.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>404 — Страница не найдена — Северный Узел</title>
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Перейти к основному содержимому</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">SU</span>
        <span>
          Северный Узел
          <span class="brand-sub">Open-Source Mirror · 10 Gbps</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Меню</button>
      <nav id="primary-nav" class="site-nav" aria-label="Основная навигация">
        <a href="/">Обзор</a>
        <a href="/catalog.html">Каталог зеркал</a>
        <a href="/topology.html">Сеть и трафик</a>
        <a href="/guides.html">Инструкции</a>
        <a href="/status.html">Статус</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="panel" style="max-width:680px; margin:24px auto;">
      <span class="eyebrow">HTTP 404</span>
      <h1>Запрошенный файл или раздел не найден</h1>
      <p class="lead">Возможно, старый выпуск дистрибутива был перемещён в архив или указан неверный путь. Проверьте актуальный список разделов в каталоге зеркал.</p>
      <div class="btn-row">
        <a class="btn btn-primary" href="/">На главную</a>
        <a class="btn btn-secondary" href="/catalog.html">Открыть каталог</a>
      </div>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 Северный Узел · Публичное некоммерческое зеркало свободного ПО</div>
      <div class="footer-links">
        <a href="/">Обзор</a>
        <a href="/catalog.html">Каталог</a>
        <a href="/status.html">Статус</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
  cat > "$d/assets/css/style.css" <<'DECOY_EOF'
:root {
  --bg: #f5f7f9;
  --surface: #ffffff;
  --surface-alt: #eef2f6;
  --ink: #111827;
  --ink-muted: #4b5563;
  --border: #d5dde6;
  --accent: #0f766e;
  --accent-hover: #0b5c56;
  --accent-soft: #e6f4f1;
  --warn-bg: #fef3c7;
  --warn-ink: #78350f;
  --ok-bg: #dcfce7;
  --ok-ink: #14532d;
  --code-bg: #111827;
  --code-ink: #e5edf5;
  --radius: 10px;
  --shadow: 0 2px 10px rgba(17, 24, 39, 0.06);
  --font-sans: system-ui, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
  --font-mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
}

*, *::before, *::after { box-sizing: border-box; }

html { font-size: 16px; scroll-behavior: smooth; }
@media (prefers-reduced-motion: reduce) {
  html { scroll-behavior: auto; }
  *, *::before, *::after { transition-duration: 0.01ms !important; animation-duration: 0.01ms !important; }
}

body {
  margin: 0;
  font-family: var(--font-sans);
  background: var(--bg);
  color: var(--ink);
  line-height: 1.6;
  min-height: 100vh;
  display: flex;
  flex-direction: column;
}

img { max-width: 100%; height: auto; display: block; }
a { color: var(--accent); text-underline-offset: 3px; }
a:hover { color: var(--accent-hover); }

:focus-visible {
  outline: 3px solid var(--accent);
  outline-offset: 2px;
  border-radius: 4px;
}

.skip-link {
  position: absolute;
  left: -9999px;
  top: 0;
  background: var(--ink);
  color: #fff;
  padding: 10px 16px;
  z-index: 1000;
  text-decoration: none;
  font-weight: 600;
}
.skip-link:focus { left: 12px; top: 12px; }

.container {
  width: 100%;
  max-width: 1120px;
  margin: 0 auto;
  padding: 0 20px;
}

/* Header & Navigation */
.site-header {
  background: var(--surface);
  border-bottom: 1px solid var(--border);
  position: sticky;
  top: 0;
  z-index: 100;
}
.header-inner {
  display: flex;
  align-items: center;
  justify-content: space-between;
  min-height: 68px;
  gap: 16px;
}
.brand {
  display: inline-flex;
  align-items: center;
  gap: 10px;
  text-decoration: none;
  color: var(--ink);
  font-weight: 700;
  font-size: 1.05rem;
  letter-spacing: -0.01em;
}
.brand-mark {
  width: 32px;
  height: 32px;
  border-radius: 7px;
  background: var(--accent);
  color: #fff;
  display: grid;
  place-items: center;
  font-family: var(--font-mono);
  font-size: 0.85rem;
  font-weight: 700;
  flex-shrink: 0;
}
.brand-sub {
  display: block;
  font-size: 0.72rem;
  font-weight: 500;
  color: var(--ink-muted);
  letter-spacing: 0.02em;
}

.nav-toggle {
  display: none;
  background: var(--surface-alt);
  border: 1px solid var(--border);
  color: var(--ink);
  border-radius: 8px;
  padding: 8px 12px;
  font-size: 0.9rem;
  font-weight: 600;
  cursor: pointer;
  align-items: center;
  gap: 8px;
}
.nav-toggle:hover { background: var(--border); }

.site-nav {
  display: flex;
  align-items: center;
  gap: 6px;
}
.site-nav a {
  text-decoration: none;
  color: var(--ink-muted);
  font-weight: 500;
  font-size: 0.94rem;
  padding: 8px 12px;
  border-radius: 7px;
  transition: background 0.15s ease, color 0.15s ease;
}
.site-nav a:hover {
  background: var(--surface-alt);
  color: var(--ink);
}
.site-nav a[aria-current="page"] {
  background: var(--accent-soft);
  color: var(--accent-hover);
  font-weight: 600;
}

/* Main Layout */
main { flex: 1; padding: 32px 0 60px; }

.hero {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 36px;
  box-shadow: var(--shadow);
  display: grid;
  grid-template-columns: 1.3fr 0.9fr;
  gap: 32px;
  align-items: center;
  margin-bottom: 28px;
}
.eyebrow {
  display: inline-block;
  font-family: var(--font-mono);
  font-size: 0.78rem;
  font-weight: 600;
  text-transform: uppercase;
  letter-spacing: 0.06em;
  color: var(--accent-hover);
  background: var(--accent-soft);
  padding: 4px 10px;
  border-radius: 999px;
  margin-bottom: 14px;
}
h1 {
  margin: 0 0 12px;
  font-size: clamp(1.7rem, 3vw, 2.35rem);
  line-height: 1.2;
  letter-spacing: -0.02em;
}
h2 {
  margin: 0 0 14px;
  font-size: 1.35rem;
  line-height: 1.3;
  letter-spacing: -0.01em;
}
h3 {
  margin: 0 0 8px;
  font-size: 1.06rem;
  line-height: 1.35;
}
.lead {
  font-size: 1.04rem;
  color: var(--ink-muted);
  margin: 0 0 22px;
}
.btn-row { display: flex; flex-wrap: wrap; gap: 12px; }
.btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 8px;
  padding: 10px 18px;
  border-radius: 8px;
  font-weight: 600;
  font-size: 0.94rem;
  text-decoration: none;
  border: 1px solid transparent;
  cursor: pointer;
  font-family: inherit;
  transition: background 0.15s ease, border-color 0.15s ease;
}
.btn-primary {
  background: var(--accent);
  color: #fff;
}
.btn-primary:hover { background: var(--accent-hover); color: #fff; }
.btn-secondary {
  background: var(--surface-alt);
  color: var(--ink);
  border-color: var(--border);
}
.btn-secondary:hover { background: var(--border); color: var(--ink); }
.btn-sm { padding: 6px 12px; font-size: 0.84rem; }

.hero-art {
  background: var(--surface-alt);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 16px;
}

/* Metrics grid */
.metrics {
  display: grid;
  grid-template-columns: repeat(4, 1fr);
  gap: 16px;
  margin-bottom: 28px;
}
.metric-card {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 18px 20px;
  box-shadow: var(--shadow);
}
.metric-label {
  font-size: 0.82rem;
  color: var(--ink-muted);
  margin-bottom: 6px;
}
.metric-value {
  font-family: var(--font-mono);
  font-size: 1.45rem;
  font-weight: 700;
  color: var(--ink);
}
.metric-note {
  font-size: 0.78rem;
  color: var(--accent-hover);
  margin-top: 4px;
}

/* Sections & Cards */
.panel {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 26px;
  box-shadow: var(--shadow);
  margin-bottom: 24px;
}
.panel-head {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  margin-bottom: 18px;
}

.grid-2 { display: grid; grid-template-columns: repeat(2, 1fr); gap: 20px; }
.grid-3 { display: grid; grid-template-columns: repeat(3, 1fr); gap: 18px; }

.card {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 20px;
  display: flex;
  flex-direction: column;
  gap: 10px;
}
.card-meta {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
  font-family: var(--font-mono);
  font-size: 0.78rem;
  color: var(--ink-muted);
}

.badge {
  display: inline-block;
  font-family: var(--font-mono);
  font-size: 0.76rem;
  font-weight: 600;
  padding: 2px 8px;
  border-radius: 6px;
  background: var(--surface-alt);
  color: var(--ink);
}
.badge-ok { background: var(--ok-bg); color: var(--ok-ink); }
.badge-warn { background: var(--warn-bg); color: var(--warn-ink); }

/* Controls, Search, Filters */
.toolbar {
  display: flex;
  flex-wrap: wrap;
  gap: 12px;
  align-items: center;
  margin-bottom: 18px;
}
.search-input {
  flex: 1 1 240px;
  padding: 10px 14px;
  border: 1px solid var(--border);
  border-radius: 8px;
  font-size: 0.95rem;
  font-family: inherit;
  color: var(--ink);
  background: var(--surface);
}
.filter-group {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
}
.chip {
  padding: 7px 13px;
  border-radius: 999px;
  border: 1px solid var(--border);
  background: var(--surface);
  color: var(--ink-muted);
  font-family: inherit;
  font-size: 0.85rem;
  font-weight: 600;
  cursor: pointer;
}
.chip:hover { background: var(--surface-alt); color: var(--ink); }
.chip[aria-pressed="true"] {
  background: var(--accent);
  border-color: var(--accent);
  color: #fff;
}

/* Tables */
.table-wrap { overflow-x: auto; -webkit-overflow-scrolling: touch; }
table {
  width: 100%;
  border-collapse: collapse;
  font-size: 0.92rem;
}
th, td {
  padding: 11px 12px;
  text-align: left;
  border-bottom: 1px solid var(--border);
  vertical-align: top;
}
th {
  font-size: 0.8rem;
  text-transform: uppercase;
  letter-spacing: 0.04em;
  color: var(--ink-muted);
  background: var(--surface-alt);
}
.mono { font-family: var(--font-mono); font-size: 0.86rem; }

/* Chart */
.chart-box {
  background: var(--surface-alt);
  border: 1px solid var(--border);
  border-radius: 8px;
  padding: 16px;
}
.chart-svg { width: 100%; height: 220px; display: block; }
.chart-summary {
  display: flex;
  flex-wrap: wrap;
  gap: 20px;
  margin-top: 12px;
  font-size: 0.86rem;
  color: var(--ink-muted);
}
.chart-summary strong { color: var(--ink); font-family: var(--font-mono); }

/* Code & Copy */
.code-block {
  position: relative;
  background: var(--code-bg);
  color: var(--code-ink);
  border-radius: 8px;
  padding: 14px 16px;
  font-family: var(--font-mono);
  font-size: 0.84rem;
  line-height: 1.5;
  overflow-x: auto;
  margin: 10px 0;
}
.code-block pre { margin: 0; white-space: pre; }
.copy-btn {
  margin-top: 8px;
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 5px 10px;
  border-radius: 6px;
  border: 1px solid var(--border);
  background: var(--surface);
  color: var(--ink);
  font-size: 0.8rem;
  font-weight: 600;
  cursor: pointer;
  font-family: inherit;
}
.copy-btn:hover { background: var(--surface-alt); }

/* Accordions & Details */
details.acc {
  border: 1px solid var(--border);
  border-radius: 8px;
  background: var(--surface);
  margin-bottom: 10px;
}
details.acc summary {
  padding: 14px 16px;
  font-weight: 600;
  cursor: pointer;
  list-style: none;
  display: flex;
  justify-content: space-between;
  align-items: center;
  gap: 12px;
}
details.acc summary::-webkit-details-marker { display: none; }
details.acc summary::after {
  content: "+";
  font-family: var(--font-mono);
  font-size: 1.15rem;
  color: var(--accent);
  flex-shrink: 0;
}
details.acc[open] summary::after { content: "−"; }
details.acc .acc-body {
  padding: 0 16px 16px;
  border-top: 1px solid var(--border);
  padding-top: 12px;
  color: var(--ink-muted);
}

/* Tabs */
.tablist {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  border-bottom: 1px solid var(--border);
  padding-bottom: 10px;
  margin-bottom: 16px;
}
.tab-btn {
  padding: 8px 14px;
  border: 1px solid var(--border);
  background: var(--surface-alt);
  color: var(--ink);
  border-radius: 7px;
  font-family: inherit;
  font-weight: 600;
  font-size: 0.88rem;
  cursor: pointer;
}
.tab-btn[aria-selected="true"] {
  background: var(--accent);
  border-color: var(--accent);
  color: #fff;
}
.tab-panel[hidden] { display: none; }

/* Progress bars */
.bar-track {
  width: 100%;
  height: 10px;
  background: var(--surface-alt);
  border-radius: 999px;
  overflow: hidden;
  border: 1px solid var(--border);
}
.bar-fill {
  height: 100%;
  background: var(--accent);
  border-radius: 999px;
}

/* Calculator */
.calc-grid {
  display: grid;
  grid-template-columns: repeat(2, 1fr);
  gap: 16px;
  align-items: end;
}
.field label {
  display: block;
  font-size: 0.86rem;
  font-weight: 600;
  margin-bottom: 6px;
}
.field input[type="range"],
.field select {
  width: 100%;
  padding: 9px 12px;
  border: 1px solid var(--border);
  border-radius: 8px;
  font-family: inherit;
  font-size: 0.94rem;
  background: var(--surface);
  color: var(--ink);
}
.field input[type="range"] { padding: 4px 0; border: 0; }
.calc-result {
  background: var(--accent-soft);
  border: 1px solid var(--accent);
  border-radius: 8px;
  padding: 16px;
  margin-top: 16px;
  display: flex;
  flex-wrap: wrap;
  gap: 24px;
}
.calc-result div strong {
  display: block;
  font-family: var(--font-mono);
  font-size: 1.25rem;
  color: var(--accent-hover);
}

.empty-state {
  padding: 24px;
  text-align: center;
  color: var(--ink-muted);
  border: 1px dashed var(--border);
  border-radius: 8px;
}

/* Footer */
.site-footer {
  background: var(--surface);
  border-top: 1px solid var(--border);
  padding: 28px 0;
  font-size: 0.88rem;
  color: var(--ink-muted);
}
.footer-inner {
  display: flex;
  flex-wrap: wrap;
  justify-content: space-between;
  gap: 16px;
  align-items: center;
}
.footer-links { display: flex; flex-wrap: wrap; gap: 16px; }
.footer-links a { color: var(--ink-muted); text-decoration: none; }
.footer-links a:hover { color: var(--accent); text-decoration: underline; }

/* Responsive */
@media (max-width: 960px) {
  .hero { grid-template-columns: 1fr; padding: 26px; }
  .metrics { grid-template-columns: repeat(2, 1fr); }
  .grid-3 { grid-template-columns: repeat(2, 1fr); }
}
@media (max-width: 720px) {
  .nav-toggle { display: inline-flex; }
  .site-nav {
    display: none;
    position: absolute;
    top: 68px;
    left: 0;
    right: 0;
    background: var(--surface);
    border-bottom: 1px solid var(--border);
    flex-direction: column;
    align-items: stretch;
    padding: 12px 20px 18px;
    box-shadow: 0 8px 20px rgba(0,0,0,0.08);
  }
  .site-nav.is-open { display: flex; }
  .site-nav a { padding: 11px 12px; }
  .grid-2, .grid-3, .calc-grid { grid-template-columns: 1fr; }
}
@media (max-width: 480px) {
  .metrics { grid-template-columns: 1fr; }
  .hero { padding: 20px; }
  .panel { padding: 18px; }
}
DECOY_EOF
  cat > "$d/assets/img/hero-rack.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 420 260" role="img" aria-labelledby="rack-title">
  <title id="rack-title">Серверная стойка и оптические интерфейсы 10G</title>
  <rect width="420" height="260" rx="10" fill="#111827"/>
  <rect x="26" y="22" width="210" height="216" rx="8" fill="#1f2937" stroke="#374151" stroke-width="2"/>
  <!-- Blade 1 -->
  <rect x="40" y="38" width="182" height="34" rx="4" fill="#0f172a" stroke="#334155"/>
  <circle cx="56" cy="55" r="4" fill="#10b981"/>
  <circle cx="70" cy="55" r="4" fill="#10b981"/>
  <rect x="86" y="49" width="60" height="5" rx="2" fill="#334155"/>
  <rect x="86" y="58" width="42" height="4" rx="2" fill="#0f766e"/>
  <rect x="164" y="47" width="46" height="16" rx="3" fill="#1e293b"/>
  <text x="187" y="58" text-anchor="middle" font-size="9" fill="#99f6e4" font-family="monospace">NVMe-0</text>
  <!-- Blade 2 -->
  <rect x="40" y="82" width="182" height="34" rx="4" fill="#0f172a" stroke="#334155"/>
  <circle cx="56" cy="99" r="4" fill="#10b981"/>
  <circle cx="70" cy="99" r="4" fill="#38bdf8"/>
  <rect x="86" y="93" width="60" height="5" rx="2" fill="#334155"/>
  <rect x="86" y="102" width="52" height="4" rx="2" fill="#0f766e"/>
  <rect x="164" y="91" width="46" height="16" rx="3" fill="#1e293b"/>
  <text x="187" y="102" text-anchor="middle" font-size="9" fill="#99f6e4" font-family="monospace">NVMe-1</text>
  <!-- Blade 3 -->
  <rect x="40" y="126" width="182" height="34" rx="4" fill="#0f172a" stroke="#334155"/>
  <circle cx="56" cy="143" r="4" fill="#10b981"/>
  <circle cx="70" cy="143" r="4" fill="#10b981"/>
  <rect x="86" y="137" width="60" height="5" rx="2" fill="#334155"/>
  <rect x="86" y="146" width="48" height="4" rx="2" fill="#0f766e"/>
  <rect x="164" y="135" width="46" height="16" rx="3" fill="#1e293b"/>
  <text x="187" y="146" text-anchor="middle" font-size="9" fill="#99f6e4" font-family="monospace">ZFS-R10</text>
  <!-- Switch -->
  <rect x="40" y="176" width="182" height="44" rx="4" fill="#0b3b38" stroke="#0f766e" stroke-width="1.5"/>
  <text x="52" y="194" font-size="10" fill="#ccfbf1" font-family="monospace">SFP+ 10GbE UPLINK</text>
  <rect x="52" y="203" width="14" height="9" rx="1.5" fill="#10b981"/>
  <rect x="72" y="203" width="14" height="9" rx="1.5" fill="#10b981"/>
  <rect x="92" y="203" width="14" height="9" rx="1.5" fill="#38bdf8"/>
  <rect x="112" y="203" width="14" height="9" rx="1.5" fill="#334155"/>
  <!-- Right telemetry panel -->
  <rect x="254" y="22" width="140" height="216" rx="8" fill="#1e293b" stroke="#334155"/>
  <text x="268" y="48" font-size="10" fill="#94a3b8" font-family="monospace">КАНАЛ ПОРТА</text>
  <text x="268" y="72" font-size="20" font-weight="700" fill="#ffffff" font-family="monospace">10 Gbps</text>
  <line x1="268" y1="86" x2="380" y2="86" stroke="#334155"/>
  <text x="268" y="108" font-size="10" fill="#94a3b8" font-family="monospace">ПРОТОКОЛЫ</text>
  <text x="268" y="128" font-size="12" fill="#5eead4" font-family="monospace">HTTPS / HTTP2</text>
  <text x="268" y="146" font-size="12" fill="#5eead4" font-family="monospace">rsync :: 873</text>
  <line x1="268" y1="162" x2="380" y2="162" stroke="#334155"/>
  <text x="268" y="184" font-size="10" fill="#94a3b8" font-family="monospace">ХРАНИЛИЩЕ</text>
  <text x="268" y="204" font-size="13" font-weight="700" fill="#ffffff" font-family="monospace">48 ТБ NVMe</text>
  <text x="268" y="222" font-size="10" fill="#a7f3d0" font-family="monospace">ECC RAM 128 ГБ</text>
</svg>
DECOY_EOF
  cat > "$d/assets/img/network-topology.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 760 270" role="img" aria-labelledby="topo-title">
  <title id="topo-title">Схема маршрутизации и синхронизации зеркала Северный Узел</title>
  <rect width="760" height="270" rx="10" fill="#f8fafc" stroke="#d5dde6"/>
  <!-- Upstream -->
  <rect x="24" y="34" width="165" height="84" rx="8" fill="#ffffff" stroke="#0f766e" stroke-width="2"/>
  <text x="106" y="64" text-anchor="middle" font-size="12" font-weight="700" fill="#111827" font-family="sans-serif">Upstream-мастера</text>
  <text x="106" y="84" text-anchor="middle" font-size="10.5" fill="#4b5563" font-family="monospace">deb.debian.org</text>
  <text x="106" y="100" text-anchor="middle" font-size="10.5" fill="#4b5563" font-family="monospace">archive.ubuntu.com</text>

  <rect x="24" y="148" width="165" height="84" rx="8" fill="#ffffff" stroke="#0f766e" stroke-width="2"/>
  <text x="106" y="178" text-anchor="middle" font-size="12" font-weight="700" fill="#111827" font-family="sans-serif">Архивы и карты</text>
  <text x="106" y="198" text-anchor="middle" font-size="10.5" fill="#4b5563" font-family="monospace">planet.osm.org</text>
  <text x="106" y="214" text-anchor="middle" font-size="10.5" fill="#4b5563" font-family="monospace">download.kiwix.org</text>

  <!-- Arrows left to center -->
  <line x1="189" y1="76" x2="275" y2="118" stroke="#0f766e" stroke-width="2.2"/>
  <line x1="189" y1="190" x2="275" y2="148" stroke="#0f766e" stroke-width="2.2"/>
  <text x="232" y="88" text-anchor="middle" font-size="10" fill="#0b5c56" font-family="monospace">rsync</text>
  <text x="232" y="185" text-anchor="middle" font-size="10" fill="#0b5c56" font-family="monospace">cron</text>

  <!-- Core Node -->
  <rect x="275" y="64" width="210" height="142" rx="10" fill="#111827"/>
  <text x="380" y="96" text-anchor="middle" font-size="13" font-weight="700" fill="#ffffff" font-family="sans-serif">Северный Узел (DC-1)</text>
  <text x="380" y="118" text-anchor="middle" font-size="11" fill="#5eead4" font-family="monospace">ZFS RAID-10 · 48 ТБ NVMe</text>
  <text x="380" y="138" text-anchor="middle" font-size="11" fill="#cbd5e1" font-family="monospace">L2ARC Cache · 128 ГБ ECC</text>
  <text x="380" y="158" text-anchor="middle" font-size="11" fill="#cbd5e1" font-family="monospace">TLS 1.3 · HTTP/2 · IPv4/v6</text>
  <rect x="315" y="172" width="130" height="22" rx="4" fill="#0f766e"/>
  <text x="380" y="187" text-anchor="middle" font-size="10.5" font-weight="700" fill="#ffffff" font-family="monospace">2x 10 Gbps LACP</text>

  <!-- Arrows center to right -->
  <line x1="485" y1="118" x2="572" y2="76" stroke="#0f766e" stroke-width="2.2"/>
  <line x1="485" y1="148" x2="572" y2="190" stroke="#0f766e" stroke-width="2.2"/>
  <text x="530" y="88" text-anchor="middle" font-size="10" fill="#0b5c56" font-family="monospace">HTTPS</text>
  <text x="530" y="185" text-anchor="middle" font-size="10" fill="#0b5c56" font-family="monospace">IXP</text>

  <!-- Consumers -->
  <rect x="572" y="34" width="164" height="84" rx="8" fill="#ffffff" stroke="#334155" stroke-width="1.5"/>
  <text x="654" y="64" text-anchor="middle" font-size="12" font-weight="700" fill="#111827" font-family="sans-serif">Серверы и CI/CD</text>
  <text x="654" y="84" text-anchor="middle" font-size="10.5" fill="#4b5563" font-family="monospace">apt / dnf / apk</text>
  <text x="654" y="100" text-anchor="middle" font-size="10.5" fill="#4b5563" font-family="monospace">Сборочные фермы</text>

  <rect x="572" y="148" width="164" height="84" rx="8" fill="#ffffff" stroke="#334155" stroke-width="1.5"/>
  <text x="654" y="178" text-anchor="middle" font-size="12" font-weight="700" fill="#111827" font-family="sans-serif">Пользователи и вузы</text>
  <text x="654" y="198" text-anchor="middle" font-size="10.5" fill="#4b5563" font-family="monospace">ISO-образы 4–6 ГБ</text>
  <text x="654" y="214" text-anchor="middle" font-size="10.5" fill="#4b5563" font-family="monospace">Датасеты и карты</text>
</svg>
DECOY_EOF
  cat > "$d/assets/img/storage-zfs.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 360 190" role="img" aria-labelledby="zfs-title">
  <title id="zfs-title">Архитектура дискового пула ZFS</title>
  <rect width="360" height="190" rx="8" fill="#eef2f6" stroke="#d5dde6"/>
  <rect x="18" y="18" width="324" height="38" rx="6" fill="#111827"/>
  <text x="32" y="41" font-size="12" font-weight="700" fill="#ffffff" font-family="monospace">ARC + L2ARC КЭШ ЧТЕНИЯ (RAM 128 ГБ)</text>
  <rect x="18" y="68" width="102" height="102" rx="6" fill="#ffffff" stroke="#0f766e" stroke-width="1.5"/>
  <text x="69" y="92" text-anchor="middle" font-size="11" font-weight="700" fill="#0f766e" font-family="monospace">vdev-0</text>
  <text x="69" y="114" text-anchor="middle" font-size="10" fill="#4b5563" font-family="sans-serif">2× 15.36 ТБ</text>
  <text x="69" y="132" text-anchor="middle" font-size="10" fill="#4b5563" font-family="monospace">NVMe Gen4</text>
  <text x="69" y="154" text-anchor="middle" font-size="10" fill="#14532d" font-family="monospace">ONLINE</text>

  <rect x="129" y="68" width="102" height="102" rx="6" fill="#ffffff" stroke="#0f766e" stroke-width="1.5"/>
  <text x="180" y="92" text-anchor="middle" font-size="11" font-weight="700" fill="#0f766e" font-family="monospace">vdev-1</text>
  <text x="180" y="114" text-anchor="middle" font-size="10" fill="#4b5563" font-family="sans-serif">2× 15.36 ТБ</text>
  <text x="180" y="132" text-anchor="middle" font-size="10" fill="#4b5563" font-family="monospace">NVMe Gen4</text>
  <text x="180" y="154" text-anchor="middle" font-size="10" fill="#14532d" font-family="monospace">ONLINE</text>

  <rect x="240" y="68" width="102" height="102" rx="6" fill="#ffffff" stroke="#0f766e" stroke-width="1.5"/>
  <text x="291" y="92" text-anchor="middle" font-size="11" font-weight="700" fill="#0f766e" font-family="monospace">vdev-2</text>
  <text x="291" y="114" text-anchor="middle" font-size="10" fill="#4b5563" font-family="sans-serif">2× 15.36 ТБ</text>
  <text x="291" y="132" text-anchor="middle" font-size="10" fill="#4b5563" font-family="monospace">NVMe Gen4</text>
  <text x="291" y="154" text-anchor="middle" font-size="10" fill="#14532d" font-family="monospace">ONLINE</text>
</svg>
DECOY_EOF
  cat > "$d/assets/js/app.js" <<'DECOY_EOF'
(function () {
  "use strict";

  // 1. Mobile navigation toggle with keyboard support
  var navBtn = document.querySelector("[data-nav-toggle]");
  var navMenu = document.getElementById("primary-nav");
  if (navBtn && navMenu) {
    navBtn.addEventListener("click", function () {
      var expanded = navBtn.getAttribute("aria-expanded") === "true";
      navBtn.setAttribute("aria-expanded", String(!expanded));
      navMenu.classList.toggle("is-open", !expanded);
    });
    document.addEventListener("keydown", function (e) {
      if (e.key === "Escape" && navMenu.classList.contains("is-open")) {
        navBtn.setAttribute("aria-expanded", "false");
        navMenu.classList.remove("is-open");
        navBtn.focus();
      }
    });
  }

  // 2. Copy to clipboard buttons
  document.querySelectorAll("[data-copy-target]").forEach(function (btn) {
    btn.addEventListener("click", function () {
      var targetId = btn.getAttribute("data-copy-target");
      var el = document.getElementById(targetId);
      if (!el) return;
      var text = el.textContent.trim();
      var done = function () {
        var orig = btn.getAttribute("data-label") || btn.textContent;
        btn.setAttribute("data-label", orig);
        btn.textContent = "Скопировано";
        setTimeout(function () { btn.textContent = orig; }, 1800);
      };
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(text).then(done).catch(fallbackCopy);
      } else {
        fallbackCopy();
      }
      function fallbackCopy() {
        var ta = document.createElement("textarea");
        ta.value = text;
        ta.setAttribute("readonly", "");
        ta.style.position = "fixed";
        ta.style.opacity = "0";
        document.body.appendChild(ta);
        ta.select();
        try { document.execCommand("copy"); done(); } catch (err) {}
        document.body.removeChild(ta);
      }
    });
  });

  // 3. Throughput chart on homepage (24h / 7d / 30d)
  var chartSvg = document.getElementById("traffic-chart");
  if (chartSvg) {
    var datasets = {
      "24h": {
        labels: ["00:00", "04:00", "08:00", "12:00", "16:00", "20:00", "23:00"],
        values: [3.1, 2.4, 4.8, 6.9, 8.2, 7.6, 5.4],
        peak: "8.24 Гбит/с",
        avg: "5.48 Гбит/с",
        total: "24.8 ТБ"
      },
      "7d": {
        labels: ["Пн", "Вт", "Ср", "Чт", "Пт", "Сб", "Вс"],
        values: [5.9, 6.4, 7.1, 6.8, 7.9, 8.6, 7.2],
        peak: "8.91 Гбит/с",
        avg: "6.98 Гбит/с",
        total: "178.4 ТБ"
      },
      "30d": {
        labels: ["Нед 1", "Нед 2", "Нед 3", "Нед 4", "Нед 5"],
        values: [6.1, 6.8, 7.4, 7.9, 7.2],
        peak: "9.12 Гбит/с",
        avg: "7.08 Гбит/с",
        total: "742.0 ТБ"
      }
    };

    var renderChart = function (range) {
      var d = datasets[range] || datasets["24h"];
      var w = 680, h = 210, padL = 44, padR = 18, padT = 18, padB = 34;
      var plotW = w - padL - padR;
      var plotH = h - padT - padB;
      var maxVal = 10;
      var points = d.values.map(function (v, i) {
        var x = padL + (plotW * i) / (d.values.length - 1);
        var y = padT + plotH - (v / maxVal) * plotH;
        return { x: x, y: y, v: v, label: d.labels[i] };
      });
      var linePath = points.map(function (p, i) {
        return (i === 0 ? "M" : "L") + p.x.toFixed(1) + " " + p.y.toFixed(1);
      }).join(" ");
      var areaPath = linePath + " L" + points[points.length - 1].x.toFixed(1) + " " + (padT + plotH) +
        " L" + points[0].x.toFixed(1) + " " + (padT + plotH) + " Z";

      var grid = "";
      [0, 2.5, 5, 7.5, 10].forEach(function (val) {
        var y = padT + plotH - (val / maxVal) * plotH;
        grid += '<line x1="' + padL + '" y1="' + y.toFixed(1) + '" x2="' + (w - padR) + '" y2="' + y.toFixed(1) + '" stroke="#d5dde6" stroke-dasharray="3 3"/>';
        grid += '<text x="' + (padL - 8) + '" y="' + (y + 4).toFixed(1) + '" text-anchor="end" font-size="11" fill="#4b5563" font-family="monospace">' + val + '</text>';
      });

      var dots = points.map(function (p) {
        return '<circle cx="' + p.x.toFixed(1) + '" cy="' + p.y.toFixed(1) + '" r="4.5" fill="#0f766e" stroke="#ffffff" stroke-width="2"><title>' +
          p.label + ": " + p.v + " Гбит/с</title></circle>" +
          '<text x="' + p.x.toFixed(1) + '" y="' + (h - 10) + '" text-anchor="middle" font-size="11" fill="#4b5563" font-family="monospace">' + p.label + "</text>";
      }).join("");

      chartSvg.innerHTML =
        grid +
        '<path d="' + areaPath + '" fill="rgba(15, 118, 110, 0.14)"/>' +
        '<path d="' + linePath + '" fill="none" stroke="#0f766e" stroke-width="2.5" stroke-linejoin="round"/>' +
        dots;

      var peakEl = document.getElementById("chart-peak");
      var avgEl = document.getElementById("chart-avg");
      var totalEl = document.getElementById("chart-total");
      if (peakEl) peakEl.textContent = d.peak;
      if (avgEl) avgEl.textContent = d.avg;
      if (totalEl) totalEl.textContent = d.total;
    };

    document.querySelectorAll("[data-chart-range]").forEach(function (btn) {
      btn.addEventListener("click", function () {
        document.querySelectorAll("[data-chart-range]").forEach(function (b) {
          b.setAttribute("aria-pressed", "false");
        });
        btn.setAttribute("aria-pressed", "true");
        renderChart(btn.getAttribute("data-chart-range"));
      });
    });
    renderChart("24h");
  }

  // 4. Filterable search lists (catalog, home quick-search, status logs)
  document.querySelectorAll("[data-filter-root]").forEach(function (root) {
    var input = root.querySelector("[data-filter-input]");
    var chips = root.querySelectorAll("[data-filter-cat]");
    var items = root.querySelectorAll("[data-filter-item]");
    var empty = root.querySelector("[data-filter-empty]");
    var countEl = root.querySelector("[data-filter-count]");
    var activeCat = "all";

    var apply = function () {
      var q = input ? input.value.trim().toLowerCase() : "";
      var visible = 0;
      items.forEach(function (item) {
        var cat = item.getAttribute("data-category") || "";
        var text = (item.getAttribute("data-search") || item.textContent || "").toLowerCase();
        var okCat = activeCat === "all" || cat === activeCat;
        var okQuery = !q || text.indexOf(q) !== -1;
        var show = okCat && okQuery;
        item.hidden = !show;
        if (show) visible += 1;
      });
      if (empty) empty.hidden = visible > 0;
      if (countEl) countEl.textContent = String(visible);
    };

    if (input) input.addEventListener("input", apply);
    chips.forEach(function (chip) {
      chip.addEventListener("click", function () {
        chips.forEach(function (c) { c.setAttribute("aria-pressed", "false"); });
        chip.setAttribute("aria-pressed", "true");
        activeCat = chip.getAttribute("data-filter-cat") || "all";
        apply();
      });
    });
    apply();
  });

  // 5. Accessible Tabs (guides.html)
  document.querySelectorAll('[role="tablist"]').forEach(function (tablist) {
    var tabs = Array.prototype.slice.call(tablist.querySelectorAll('[role="tab"]'));
    var activate = function (tab) {
      tabs.forEach(function (t) {
        var selected = t === tab;
        t.setAttribute("aria-selected", String(selected));
        t.setAttribute("tabindex", selected ? "0" : "-1");
        var panelId = t.getAttribute("aria-controls");
        var panel = panelId ? document.getElementById(panelId) : null;
        if (panel) panel.hidden = !selected;
      });
    };
    tabs.forEach(function (tab, idx) {
      tab.addEventListener("click", function () { activate(tab); });
      tab.addEventListener("keydown", function (e) {
        if (e.key === "ArrowRight") {
          e.preventDefault();
          var next = tabs[(idx + 1) % tabs.length];
          activate(next);
          next.focus();
        } else if (e.key === "ArrowLeft") {
          e.preventDefault();
          var prev = tabs[(idx - 1 + tabs.length) % tabs.length];
          activate(prev);
          prev.focus();
        }
      });
    });
  });

  // 6. Download time calculator (topology.html)
  var sizeInput = document.getElementById("calc-size");
  var speedSelect = document.getElementById("calc-speed");
  if (sizeInput && speedSelect) {
    var updateCalc = function () {
      var gb = parseFloat(sizeInput.value) || 4;
      var mbps = parseFloat(speedSelect.value) || 1000;
      var sizeOut = document.getElementById("calc-size-label");
      var timeOut = document.getElementById("calc-time");
      var rateOut = document.getElementById("calc-rate");
      if (sizeOut) sizeOut.textContent = gb.toFixed(1) + " ГБ";
      // Effective throughput accounting for ~6% TCP/TLS overhead
      var effMBs = (mbps / 8) * 0.94;
      var totalSec = (gb * 1024) / effMBs;
      var text;
      if (totalSec < 60) {
        text = Math.round(totalSec) + " сек";
      } else if (totalSec < 3600) {
        var m = Math.floor(totalSec / 60);
        var s = Math.round(totalSec % 60);
        text = m + " мин " + s + " сек";
      } else {
        var h = Math.floor(totalSec / 3600);
        var rm = Math.round((totalSec % 3600) / 60);
        text = h + " ч " + rm + " мин";
      }
      if (timeOut) timeOut.textContent = text;
      if (rateOut) rateOut.textContent = effMBs.toFixed(1) + " МБ/с";
    };
    sizeInput.addEventListener("input", updateCalc);
    speedSelect.addEventListener("change", updateCalc);
    updateCalc();
  }
})();
DECOY_EOF
  cat > "$d/catalog.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Каталог зеркал и образов — Северный Узел</title>
  <meta name="description" content="Полный каталог зеркал дистрибутивов Linux, пакетных репозиториев, карт OpenStreetMap и научных архивов с контрольными суммами SHA-256.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Перейти к основному содержимому</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">SU</span>
        <span>
          Северный Узел
          <span class="brand-sub">Open-Source Mirror · 10 Gbps</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Меню</button>
      <nav id="primary-nav" class="site-nav" aria-label="Основная навигация">
        <a href="/">Обзор</a>
        <a href="/catalog.html" aria-current="page">Каталог зеркал</a>
        <a href="/topology.html">Сеть и трафик</a>
        <a href="/guides.html">Инструкции</a>
        <a href="/status.html">Статус</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="panel" data-filter-root>
      <span class="eyebrow">12 активных разделов · суммарно 29.4 ТБ</span>
      <h1>Каталог зеркал и ISO-архивов</h1>
      <p class="lead">Используйте поиск или фильтры категорий. Внутри каждой карточки доступны параметры синхронизации, команды для настройки пакетного менеджера и локальные списки SHA-256.</p>

      <div class="toolbar">
        <label class="skip-link" for="cat-search">Поиск по каталогу</label>
        <input id="cat-search" class="search-input" type="search" placeholder="Поиск по названию, архитектуре или протоколу (amd64, arm64, rsync, PBF)..." data-filter-input>
        <div class="filter-group" role="group" aria-label="Категории каталога">
          <button type="button" class="chip" data-filter-cat="all" aria-pressed="true">Все (<span data-filter-count>12</span>)</button>
          <button type="button" class="chip" data-filter-cat="linux" aria-pressed="false">Linux ISO</button>
          <button type="button" class="chip" data-filter-cat="packages" aria-pressed="false">Пакеты</button>
          <button type="button" class="chip" data-filter-cat="maps" aria-pressed="false">Карты</button>
          <button type="button" class="chip" data-filter-cat="datasets" aria-pressed="false">Датасеты</button>
        </div>
      </div>

      <div class="grid-2">
        <article class="card" data-filter-item data-category="linux" data-search="debian 12 bookworm stable amd64 arm64 iso apt">
          <div class="card-meta"><span class="badge badge-ok">Синхронизирован</span><span>1.84 ТБ</span><span>каждые 4 ч</span></div>
          <h3>Debian GNU/Linux (Bookworm / Testing)</h3>
          <p style="margin:0; color:var(--ink-muted);">Полное зеркало пакетов <code>main</code>, <code>contrib</code>, <code>non-free-firmware</code> и установочных образов netinst/DVD для amd64 и arm64.</p>
          <details class="acc">
            <summary>Конфигурация APT и контрольные суммы</summary>
            <div class="acc-body">
              <div class="code-block"><pre id="cmd-debian">deb https://mirror.local/debian bookworm main contrib non-free-firmware
deb https://mirror.local/debian bookworm-updates main contrib</pre></div>
              <div class="btn-row">
                <button type="button" class="copy-btn" data-copy-target="cmd-debian">Копировать sources.list</button>
                <a class="btn btn-secondary btn-sm" href="/manifests/debian-12.sha256.txt">Открыть SHA256SUMS</a>
              </div>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="linux" data-search="ubuntu 24.04 noble 22.04 jammy lts server desktop iso apt">
          <div class="card-meta"><span class="badge badge-ok">Синхронизирован</span><span>2.92 ТБ</span><span>каждые 4 ч</span></div>
          <h3>Ubuntu Archive &amp; Releases (24.04 LTS)</h3>
          <p style="margin:0; color:var(--ink-muted);">Репозитории <code>main</code>, <code>universe</code>, <code>restricted</code>, <code>multiverse</code> и полные серверные/десктопные образы ISO.</p>
          <details class="acc">
            <summary>Конфигурация APT и контрольные суммы</summary>
            <div class="acc-body">
              <div class="code-block"><pre id="cmd-ubuntu">Types: deb
URIs: https://mirror.local/ubuntu
Suites: noble noble-updates noble-security
Components: main restricted universe multiverse</pre></div>
              <div class="btn-row">
                <button type="button" class="copy-btn" data-copy-target="cmd-ubuntu">Копировать ubuntu.sources</button>
                <a class="btn btn-secondary btn-sm" href="/manifests/ubuntu-24.04.sha256.txt">Открыть SHA256SUMS</a>
              </div>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="linux" data-search="alpine linux 3.20 3.19 apk container docker minirootfs iso">
          <div class="card-meta"><span class="badge badge-ok">Синхронизирован</span><span>310 ГБ</span><span>каждые 2 ч</span></div>
          <h3>Alpine Linux (v3.19 / v3.20 / edge)</h3>
          <p style="margin:0; color:var(--ink-muted);">Компактные образы для контейнеров и виртуальных машин (x86_64, aarch64, riscv64), ветки main и community.</p>
          <details class="acc">
            <summary>Конфигурация APK и контрольные суммы</summary>
            <div class="acc-body">
              <div class="code-block"><pre id="cmd-alpine">https://mirror.local/alpine/v3.20/main
https://mirror.local/alpine/v3.20/community</pre></div>
              <div class="btn-row">
                <button type="button" class="copy-btn" data-copy-target="cmd-alpine">Копировать repositories</button>
                <a class="btn btn-secondary btn-sm" href="/manifests/alpine-3.20.sha256.txt">Открыть SHA256SUMS</a>
              </div>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="linux" data-search="rocky linux 9 rhel rpm dnf dvd iso enterprise">
          <div class="card-meta"><span class="badge badge-ok">Синхронизирован</span><span>1.46 ТБ</span><span>каждые 6 ч</span></div>
          <h3>Rocky Linux 9 (BaseOS / AppStream)</h3>
          <p style="margin:0; color:var(--ink-muted);">Бинарно-совместимый с RHEL корпоративный дистрибутив: образы Minimal/DVD до 10.4 ГБ и ветки CRB/Extras.</p>
          <details class="acc">
            <summary>Настройка DNF</summary>
            <div class="acc-body">
              <div class="code-block"><pre id="cmd-rocky">sed -e 's|^mirrorlist=|#mirrorlist=|g' \
    -e 's|^#baseurl=http://dl.rockylinux.org|baseurl=https://mirror.local|g' \
    -i.bak /etc/yum.repos.d/rocky*.repo</pre></div>
              <button type="button" class="copy-btn" data-copy-target="cmd-rocky">Копировать команду</button>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="linux" data-search="fedora 41 workstation server rpm dnf iso">
          <div class="card-meta"><span class="badge badge-ok">Синхронизирован</span><span>2.10 ТБ</span><span>каждые 6 ч</span></div>
          <h3>Fedora Linux (40 / 41 Everything &amp; Cloud)</h3>
          <p style="margin:0; color:var(--ink-muted);">Свежие сборки Workstation, Server, IoT и QCOW2-образы для облачных гипервизоров KVM/Proxmox.</p>
          <details class="acc">
            <summary>Подключение репозитория</summary>
            <div class="acc-body">
              <p style="margin:0 0 8px;">Добавьте параметр <code>baseurl=https://mirror.local/fedora/releases/$releasever/Everything/$basearch/os/</code> в <code>/etc/yum.repos.d/fedora.repo</code>.</p>
              <a class="btn btn-secondary btn-sm" href="/guides.html">Подробное руководство</a>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="linux" data-search="freebsd 14 pkg zfs iso unix">
          <div class="card-meta"><span class="badge badge-ok">Синхронизирован</span><span>890 ГБ</span><span>каждые 12 ч</span></div>
          <h3>FreeBSD 14-RELEASE &amp; Ports Snapshots</h3>
          <p style="margin:0; color:var(--ink-muted);">Установочные образы disc1/dvd1/memstick, снимки дерева портов и бинарные архивы <code>quarterly</code>/<code>latest</code>.</p>
          <details class="acc">
            <summary>Параметры синхронизации</summary>
            <div class="acc-body">
              <p style="margin:0;">Синхронизация выполняется дважды в сутки по rsync с проверкой MANIFEST. Поддерживаются amd64 и arm64.</p>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="packages" data-search="arch linux pacman rolling mirrorlist packages">
          <div class="card-meta"><span class="badge badge-ok">Синхронизирован</span><span>480 ГБ</span><span>каждые 2 ч</span></div>
          <h3>Arch Linux (Core / Extra / Multilib)</h3>
          <p style="margin:0; color:var(--ink-muted);">Высокочастотное rolling-зеркало с поддержкой дельта-синхронизации и актуальным ежемесячным ISO.</p>
          <details class="acc">
            <summary>Строка для mirrorlist</summary>
            <div class="acc-body">
              <div class="code-block"><pre id="cmd-arch">Server = https://mirror.local/archlinux/$repo/os/$arch</pre></div>
              <button type="button" class="copy-btn" data-copy-target="cmd-arch">Копировать строку</button>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="packages" data-search="postgresql pgdg apt rpm database sql packages">
          <div class="card-meta"><span class="badge badge-ok">Синхронизирован</span><span>640 ГБ</span><span>каждые 6 ч</span></div>
          <h3>PostgreSQL PGDG Packages (14–17)</h3>
          <p style="margin:0; color:var(--ink-muted);">Официальные пакеты СУБД PostgreSQL, PostGIS, TimescaleDB и утилит резервного копирования pgBackRest.</p>
          <details class="acc">
            <summary>Поддерживаемые платформы</summary>
            <div class="acc-body">
              <p style="margin:0;">Debian 11/12, Ubuntu 22.04/24.04, Rocky Linux 8/9. Все пакеты подписаны ключом ACCC4CF8.</p>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="packages" data-search="python pypi wheel pip cache packages ml">
          <div class="card-meta"><span class="badge badge-ok">Синхронизирован</span><span>3.85 ТБ</span><span>каждые 3 ч</span></div>
          <h3>Python PyPI Simple Wheel Mirror</h3>
          <p style="margin:0; color:var(--ink-muted);">Зеркало популярных бинарных пакетов manylinux (NumPy, SciPy, PyTorch CPU/CUDA, GDAL) для ускорения сборок в CI.</p>
          <details class="acc">
            <summary>Использование с pip</summary>
            <div class="acc-body">
              <div class="code-block"><pre id="cmd-pip">pip install --index-url https://mirror.local/pypi/simple/ numpy scipy</pre></div>
              <button type="button" class="copy-btn" data-copy-target="cmd-pip">Копировать команду</button>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="maps" data-search="openstreetmap osm pbf eurasia maps gis geo">
          <div class="card-meta"><span class="badge badge-ok">Синхронизирован</span><span>4.15 ТБ</span><span>раз в сутки</span></div>
          <h3>OpenStreetMap Planet &amp; Eurasia PBF</h3>
          <p style="margin:0; color:var(--ink-muted);">Ежедневные дампы <code>planet-latest.osm.pbf</code> (78 ГБ) и региональные нарезки для маршрутизаторов OSRM/Valhalla и тайл-серверов.</p>
          <details class="acc">
            <summary>Контрольные суммы и формат</summary>
            <div class="acc-body">
              <p style="margin:0 0 8px;">Выгрузки пересобираются в 03:00 UTC с помощью Osmium. Доступны хэши SHA-256 и минутные diff-файлы.</p>
              <a class="btn btn-secondary btn-sm" href="/manifests/archives.sha256.txt">Открыть SHA256SUMS</a>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="datasets" data-search="kiwix wikipedia zim offline encyclopedia archive">
          <div class="card-meta"><span class="badge badge-ok">Синхронизирован</span><span>6.80 ТБ</span><span>раз в неделю</span></div>
          <h3>Kiwix ZIM Offline Archives</h3>
          <p style="margin:0; color:var(--ink-muted);">Полные офлайн-снимки Википедии, StackExchange, Project Gutenberg и документации MDN в формате ZIM (до 105 ГБ на файл).</p>
          <details class="acc">
            <summary>Детали архива</summary>
            <div class="acc-body">
              <p style="margin:0 0 8px;">Рекомендуется скачивание с поддержкой докачки (<code>curl -C -</code> или <code>rsync --partial</code>).</p>
              <a class="btn btn-secondary btn-sm" href="/manifests/archives.sha256.txt">Открыть SHA256SUMS</a>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="datasets" data-search="openneuro mri science dataset research bids">
          <div class="card-meta"><span class="badge badge-warn">Обновляется</span><span>3.92 ТБ</span><span>раз в неделю</span></div>
          <h3>Открытые научные датасеты (BIDS / FITS)</h3>
          <p style="margin:0; color:var(--ink-muted);">Региональная копия открытых астрономических каталогов FITS и корпусов обработки естественного языка с лицензией CC0/CC-BY.</p>
          <details class="acc">
            <summary>JSON-индекс репозиториев</summary>
            <div class="acc-body">
              <p style="margin:0 0 8px;">Машиночитаемый перечень всех разделов и объёмов хранения доступен в локальном JSON-файле.</p>
              <a class="btn btn-secondary btn-sm" href="/manifests/mirrors-index.json">Открыть mirrors-index.json</a>
            </div>
          </details>
        </article>
      </div>

      <div class="empty-state" data-filter-empty hidden style="margin-top:16px;">Ни один репозиторий не соответствует фильтру. Очистите строку поиска или выберите категорию «Все».</div>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 Северный Узел · Публичное некоммерческое зеркало свободного ПО</div>
      <div class="footer-links">
        <a href="/">Обзор</a>
        <a href="/topology.html">Сеть</a>
        <a href="/guides.html">Инструкции</a>
        <a href="/status.html">Статус</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
  cat > "$d/favicon.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32">
  <rect width="32" height="32" rx="7" fill="#0f766e"/>
  <rect x="7" y="8" width="18" height="5" rx="1.5" fill="#ffffff"/>
  <rect x="7" y="15" width="18" height="5" rx="1.5" fill="#d1fae5"/>
  <rect x="7" y="22" width="11" height="3" rx="1.2" fill="#99f6e4"/>
  <circle cx="22.5" cy="23.5" r="2" fill="#ffffff"/>
</svg>
DECOY_EOF
  cat > "$d/guides.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Инструкции по подключению — Северный Узел</title>
  <meta name="description" content="Пошаговые инструкции по подключению зеркала для Debian, Ubuntu, Alpine, Rocky Linux и проверке контрольных сумм SHA-256.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Перейти к основному содержимому</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">SU</span>
        <span>
          Северный Узел
          <span class="brand-sub">Open-Source Mirror · 10 Gbps</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Меню</button>
      <nav id="primary-nav" class="site-nav" aria-label="Основная навигация">
        <a href="/">Обзор</a>
        <a href="/catalog.html">Каталог зеркал</a>
        <a href="/topology.html">Сеть и трафик</a>
        <a href="/guides.html" aria-current="page">Инструкции</a>
        <a href="/status.html">Статус</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="panel">
      <span class="eyebrow">Документация системного администратора</span>
      <h1>Настройка пакетных менеджеров и проверка подписей</h1>
      <p class="lead">Выберите ваш дистрибутив ниже (доступна навигация клавишами «Влево» и «Вправо»). Перед изменением конфигурации рекомендуется сохранить резервную копию исходных файлов.</p>

      <div class="tablist" role="tablist" aria-label="Выбор дистрибутива">
        <button id="tab-deb" class="tab-btn" type="button" role="tab" aria-selected="true" aria-controls="panel-deb" tabindex="0">Debian / Ubuntu</button>
        <button id="tab-alp" class="tab-btn" type="button" role="tab" aria-selected="false" aria-controls="panel-alp" tabindex="-1">Alpine Linux</button>
        <button id="tab-rpm" class="tab-btn" type="button" role="tab" aria-selected="false" aria-controls="panel-rpm" tabindex="-1">Rocky / Fedora</button>
        <button id="tab-rsync" class="tab-btn" type="button" role="tab" aria-selected="false" aria-controls="panel-rsync" tabindex="-1">rsync &amp; SHA-256</button>
      </div>

      <div id="panel-deb" class="tab-panel" role="tabpanel" aria-labelledby="tab-deb">
        <h3>Debian 12 (Bookworm)</h3>
        <p>Замените базовый адрес репозитория в <code>/etc/apt/sources.list</code> и обновите индекс пакетов:</p>
        <div class="code-block"><pre id="guide-deb">sudo cp /etc/apt/sources.list /etc/apt/sources.list.bak
cat &lt;&lt;'EOF' | sudo tee /etc/apt/sources.list
deb https://mirror.local/debian bookworm main contrib non-free-firmware
deb https://mirror.local/debian bookworm-updates main contrib non-free-firmware
deb https://mirror.local/debian-security bookworm-security main contrib
EOF
sudo apt-get update</pre></div>
        <button type="button" class="copy-btn" data-copy-target="guide-deb">Копировать инструкцию</button>
      </div>

      <div id="panel-alp" class="tab-panel" role="tabpanel" aria-labelledby="tab-alp" hidden>
        <h3>Alpine Linux 3.20</h3>
        <p>Укажите локальное зеркало в <code>/etc/apk/repositories</code> (удобно внутри Dockerfile и CI-раннеров):</p>
        <div class="code-block"><pre id="guide-alp">cat &lt;&lt;'EOF' &gt; /etc/apk/repositories
https://mirror.local/alpine/v3.20/main
https://mirror.local/alpine/v3.20/community
EOF
apk update &amp;&amp; apk upgrade</pre></div>
        <button type="button" class="copy-btn" data-copy-target="guide-alp">Копировать инструкцию</button>
      </div>

      <div id="panel-rpm" class="tab-panel" role="tabpanel" aria-labelledby="tab-rpm" hidden>
        <h3>Rocky Linux 9 / Fedora</h3>
        <p>Переключите <code>dnf</code> на прямое обращение к зеркалу и очистите старый кэш метаданных:</p>
        <div class="code-block"><pre id="guide-rpm">sudo sed -i.bak \
  -e 's|^mirrorlist=|#mirrorlist=|g' \
  -e 's|^#baseurl=http://dl.rockylinux.org|baseurl=https://mirror.local|g' \
  /etc/yum.repos.d/rocky*.repo
sudo dnf clean all &amp;&amp; sudo dnf makecache</pre></div>
        <button type="button" class="copy-btn" data-copy-target="guide-rpm">Копировать инструкцию</button>
      </div>

      <div id="panel-rsync" class="tab-panel" role="tabpanel" aria-labelledby="tab-rsync" hidden>
        <h3>Проверка целостности ISO и докачка</h3>
        <p>После скачивания крупного образа обязательно сверьте хэш с локальным манифестом:</p>
        <div class="code-block"><pre id="guide-rsync">curl -fL -C - -O https://mirror.local/debian-cd/debian-12.8.0-amd64-netinst.iso
sha256sum -c debian-12.sha256.txt --ignore-missing</pre></div>
        <button type="button" class="copy-btn" data-copy-target="guide-rsync">Копировать команды</button>
      </div>
    </section>

    <section class="panel" aria-labelledby="faq-heading">
      <h2 id="faq-heading">Частые вопросы</h2>
      <details class="acc">
        <summary>Нужна ли регистрация или API-ключ для скачивания?</summary>
        <div class="acc-body">Нет. Все репозитории и архивы открыты для анонимного чтения по HTTPS без авторизации и куки.</div>
      </details>
      <details class="acc">
        <summary>Безопасно ли использовать стороннее зеркало для системных обновлений?</summary>
        <div class="acc-body">Да. Пакетные менеджеры <code>apt</code>, <code>dnf</code>, <code>apk</code> и <code>pacman</code> проверяют криптографические подписи официальных разработчиков дистрибутива. Зеркало не может подменить пакет без нарушения подписи.</div>
      </details>
      <details class="acc">
        <summary>Есть ли ограничения по числу потоков для корпоративных сборочных ферм?</summary>
        <div class="acc-body">Рекомендуется не более 8 одновременных подключений с одного IP-адреса. Для локального кэширования внутри крупной организации используйте <code>apt-cacher-ng</code> или <code>rsync</code> по расписанию в ночные часы (01:00–05:00 UTC).</div>
      </details>
      <details class="acc">
        <summary>Как проверить, актуален ли репозиторий прямо сейчас?</summary>
        <div class="acc-body">Время последней успешной синхронизации каждого раздела публикуется на странице <a href="/status.html">Статус и журнал</a>, а также в файле <a href="/manifests/mirrors-index.json">mirrors-index.json</a>.</div>
      </details>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 Северный Узел · Публичное некоммерческое зеркало свободного ПО</div>
      <div class="footer-links">
        <a href="/">Обзор</a>
        <a href="/catalog.html">Каталог</a>
        <a href="/topology.html">Сеть</a>
        <a href="/status.html">Статус</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
  cat > "$d/index.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Северный Узел — публичное зеркало открытого ПО и архивов</title>
  <meta name="description" content="Высокоскоростное зеркало дистрибутивов Linux, ISO-образов, репозиториев пакетов, карт OpenStreetMap и научных наборов данных на канале 10 Gbps.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Перейти к основному содержимому</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">SU</span>
        <span>
          Северный Узел
          <span class="brand-sub">Open-Source Mirror · 10 Gbps</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">
        Меню
      </button>
      <nav id="primary-nav" class="site-nav" aria-label="Основная навигация">
        <a href="/" aria-current="page">Обзор</a>
        <a href="/catalog.html">Каталог зеркал</a>
        <a href="/topology.html">Сеть и трафик</a>
        <a href="/guides.html">Инструкции</a>
        <a href="/status.html">Статус</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="hero">
      <div>
        <span class="eyebrow">Публичный узел синхронизации · IPv4 / IPv6</span>
        <h1>Высокоскоростное зеркало Linux, ISO-образов и открытых архивов</h1>
        <p class="lead">Независимый узел раздачи свободного программного обеспечения, пакетных репозиториев, выгрузок OpenStreetMap и офлайн-библиотек Kiwix. Ежедневный объём исходящего трафика превышает 24 ТБ благодаря прямым сессиям сборочных серверов и пользователей.</p>
        <div class="btn-row">
          <a class="btn btn-primary" href="/catalog.html">Открыть каталог зеркал</a>
          <a class="btn btn-secondary" href="/guides.html">Настроить apt / dnf / rsync</a>
        </div>
      </div>
      <div class="hero-art">
        <img src="/assets/img/hero-rack.svg" alt="Схема серверной стойки Северный Узел: три узла NVMe RAID-10 и оптический аплинк 10 Gbps" width="420" height="260">
      </div>
    </section>

    <section class="metrics" aria-label="Ключевые показатели узла">
      <div class="metric-card">
        <div class="metric-label">Исходящий трафик (24 ч)</div>
        <div class="metric-value">24.8 ТБ</div>
        <div class="metric-note">Пик 8.24 Гбит/с по HTTPS</div>
      </div>
      <div class="metric-card">
        <div class="metric-label">Объём хранилища</div>
        <div class="metric-value">48 ТБ</div>
        <div class="metric-note">ZFS RAID-10 · NVMe Gen4</div>
      </div>
      <div class="metric-card">
        <div class="metric-label">Активных зеркал</div>
        <div class="metric-value">12</div>
        <div class="metric-note">Синхронизация каждые 2–6 ч</div>
      </div>
      <div class="metric-card">
        <div class="metric-label">Доступность (90 дней)</div>
        <div class="metric-value">99.96%</div>
        <div class="metric-note">TLS 1.3 · HTTP/2 · HSTS</div>
      </div>
    </section>

    <section class="panel" aria-labelledby="chart-heading">
      <div class="panel-head">
        <div>
          <h2 id="chart-heading">Пропускная способность исходящего канала</h2>
          <p class="lead" style="margin:0; font-size:0.92rem;">Статистика отдачи статических пакетов, образов дистрибутивов и геоархивов через интерфейс SFP+ 10GbE.</p>
        </div>
        <div class="filter-group" role="group" aria-label="Период графика трафика">
          <button type="button" class="chip" data-chart-range="24h" aria-pressed="true">24 часа</button>
          <button type="button" class="chip" data-chart-range="7d" aria-pressed="false">7 дней</button>
          <button type="button" class="chip" data-chart-range="30d" aria-pressed="false">30 дней</button>
        </div>
      </div>
      <div class="chart-box">
        <svg id="traffic-chart" class="chart-svg" viewBox="0 0 680 210" role="img" aria-label="График исходящей пропускной способности в гигабитах в секунду"></svg>
        <div class="chart-summary">
          <span>Пиковая скорость: <strong id="chart-peak">8.24 Гбит/с</strong></span>
          <span>Средняя нагрузка: <strong id="chart-avg">5.48 Гбит/с</strong></span>
          <span>Передано за период: <strong id="chart-total">24.8 ТБ</strong></span>
        </div>
      </div>
    </section>

    <section class="panel" data-filter-root aria-labelledby="quick-mirrors-heading">
      <div class="panel-head">
        <h2 id="quick-mirrors-heading" style="margin:0;">Основные зеркала и репозитории</h2>
        <a class="btn btn-secondary btn-sm" href="/catalog.html">Весь каталог (12) →</a>
      </div>
      <div class="toolbar">
        <label class="skip-link" for="home-search">Поиск по зеркалам</label>
        <input id="home-search" class="search-input" type="search" placeholder="Быстрый поиск: Debian, Ubuntu, Alpine, OSM, Kiwix..." data-filter-input>
        <div class="filter-group" role="group" aria-label="Фильтр категорий">
          <button type="button" class="chip" data-filter-cat="all" aria-pressed="true">Все</button>
          <button type="button" class="chip" data-filter-cat="linux" aria-pressed="false">Дистрибутивы</button>
          <button type="button" class="chip" data-filter-cat="packages" aria-pressed="false">Пакеты</button>
          <button type="button" class="chip" data-filter-cat="datasets" aria-pressed="false">Архивы</button>
        </div>
      </div>

      <div class="table-wrap">
        <table>
          <thead>
            <tr>
              <th>Репозиторий</th>
              <th>Категория</th>
              <th>Объём</th>
              <th>Интервал</th>
              <th>Статус</th>
              <th>Манифест</th>
            </tr>
          </thead>
          <tbody>
            <tr data-filter-item data-category="linux" data-search="debian bookworm stable iso apt linux">
              <td><strong>Debian Linux (12 Bookworm / 13 Testing)</strong></td>
              <td>Дистрибутив</td>
              <td class="mono">1.84 ТБ</td>
              <td class="mono">4 ч</td>
              <td><span class="badge badge-ok">OK</span></td>
              <td><a href="/manifests/debian-12.sha256.txt">SHA256SUMS</a></td>
            </tr>
            <tr data-filter-item data-category="linux" data-search="ubuntu noble jammy lts iso apt linux">
              <td><strong>Ubuntu Archive &amp; Releases (24.04 LTS)</strong></td>
              <td>Дистрибутив</td>
              <td class="mono">2.92 ТБ</td>
              <td class="mono">4 ч</td>
              <td><span class="badge badge-ok">OK</span></td>
              <td><a href="/manifests/ubuntu-24.04.sha256.txt">SHA256SUMS</a></td>
            </tr>
            <tr data-filter-item data-category="linux" data-search="alpine linux apk docker container iso">
              <td><strong>Alpine Linux (v3.19 / v3.20 / edge)</strong></td>
              <td>Дистрибутив</td>
              <td class="mono">310 ГБ</td>
              <td class="mono">2 ч</td>
              <td><span class="badge badge-ok">OK</span></td>
              <td><a href="/manifests/alpine-3.20.sha256.txt">SHA256SUMS</a></td>
            </tr>
            <tr data-filter-item data-category="packages" data-search="arch linux pacman rolling packages">
              <td><strong>Arch Linux Core / Extra / Multilib</strong></td>
              <td>Пакеты</td>
              <td class="mono">480 ГБ</td>
              <td class="mono">2 ч</td>
              <td><span class="badge badge-ok">OK</span></td>
              <td><a href="/manifests/mirrors-index.json">JSON-индекс</a></td>
            </tr>
            <tr data-filter-item data-category="datasets" data-search="openstreetmap osm pbf maps картография">
              <td><strong>OpenStreetMap Eurasia PBF Extracts</strong></td>
              <td>Карты и данные</td>
              <td class="mono">4.15 ТБ</td>
              <td class="mono">24 ч</td>
              <td><span class="badge badge-ok">OK</span></td>
              <td><a href="/manifests/archives.sha256.txt">SHA256SUMS</a></td>
            </tr>
            <tr data-filter-item data-category="datasets" data-search="kiwix wikipedia zim offline archive">
              <td><strong>Kiwix ZIM Offline Libraries (RU / EN)</strong></td>
              <td>Архив знаний</td>
              <td class="mono">6.80 ТБ</td>
              <td class="mono">7 дн</td>
              <td><span class="badge badge-ok">OK</span></td>
              <td><a href="/manifests/archives.sha256.txt">SHA256SUMS</a></td>
            </tr>
          </tbody>
        </table>
      </div>
      <div class="empty-state" data-filter-empty hidden>По вашему запросу зеркал не найдено. Попробуйте изменить фильтр или открыть <a href="/catalog.html">полный каталог</a>.</div>
    </section>

    <section class="grid-3" aria-label="Преимущества и архитектура">
      <article class="card">
        <h3>Прямая отдача с NVMe</h3>
        <p style="margin:0; color:var(--ink-muted);">Горячие индексные файлы и свежие образы кешируются в ARC/L2ARC памяти объёмом 128 ГБ, исключая задержки при массовых обновлениях CI/CD-кластеров.</p>
      </article>
      <article class="card">
        <h3>Криптографическая проверка</h3>
        <p style="margin:0; color:var(--ink-muted);">Каждая сессия синхронизации сверяет подписи Release.gpg и контрольные суммы SHA-256 с официальными upstream-серверами до публикации.</p>
      </article>
      <article class="card">
        <h3>Открытый доступ без лимитов</h3>
        <p style="margin:0; color:var(--ink-muted);">Поддержка HTTPS/TLS 1.3 и протокола rsync без регистрации и ограничения скорости на одно соединение. См. <a href="/topology.html">схему сети</a>.</p>
      </article>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 Северный Узел · Публичное некоммерческое зеркало свободного ПО</div>
      <div class="footer-links">
        <a href="/catalog.html">Каталог</a>
        <a href="/topology.html">Сеть</a>
        <a href="/guides.html">Инструкции</a>
        <a href="/status.html">Статус</a>
        <a href="/manifests/mirrors-index.json">JSON API</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
  cat > "$d/manifests/alpine-3.20.sha256.txt" <<'DECOY_EOF'
# SHA256SUMS — Alpine Linux 3.20.3
# Проверено зеркалом Северный Узел (локальный манифест)
9a5c71e4b28f03d61e94c8a27b5f3d10c6e8a4b2d9071f5c3a8e6b4d2091c7f5  alpine-standard-3.20.3-x86_64.iso
4e8b2c6a91d50f37c4a8e2b690d1f5c3a7e4b8d209c6f1a5e3b7d904c2a8e610  alpine-virt-3.20.3-x86_64.iso
2c6a8e04b9d1f573a6e8c204b9d1f573a6e8c204b9d1f573a6e8c204b9d1f573  alpine-minirootfs-3.20.3-x86_64.tar.gz
DECOY_EOF
  cat > "$d/manifests/archives.sha256.txt" <<'DECOY_EOF'
# SHA256SUMS — OpenStreetMap & Kiwix Archives
# Проверено зеркалом Северный Узел (локальный манифест)
f1a9c3e7b502d846a0c4e8b2d6f1a9c3e7b502d846a0c4e8b2d6f1a9c3e7b502  eurasia-latest.osm.pbf
b84d20f6c9a1e357b84d20f6c9a1e357b84d20f6c9a1e357b84d20f6c9a1e357  wikipedia_ru_all_maxi_2026-11.zim
6c3e91a5d7b2f4086c3e91a5d7b2f4086c3e91a5d7b2f4086c3e91a5d7b2f408  rocky-9.5-x86_64-dvd.iso
DECOY_EOF
  cat > "$d/manifests/debian-12.sha256.txt" <<'DECOY_EOF'
# SHA256SUMS — Debian 12.8.0 (bookworm) amd64/arm64
# Проверено зеркалом Северный Узел (локальный манифест)
e4b2c71a904f8d22e65d91b7c32a5f6880a23bc14e781f90c3b65d187e42a109  debian-12.8.0-amd64-netinst.iso
7b9d41e3c820fa661e4b30c5a72e9f88d15c603a492e1b8d7f04c92a55e61d34  debian-12.8.0-amd64-DVD-1.iso
3f81c92a5e07d4b16c8a29f0e41d73b8a6502c94e71b3d8f20a4c6e91b58d702  debian-12.8.0-arm64-netinst.iso
DECOY_EOF
  cat > "$d/manifests/mirrors-index.json" <<'DECOY_EOF'
{
  "mirror": "Severny Uzel Open Mirror",
  "capacity_gbps": 10,
  "storage_tb": 48,
  "updated_utc": "2026-12-07T22:00:00Z",
  "repositories": [
    { "id": "debian", "category": "linux", "size_gb": 1840, "sync_hours": 4, "status": "ok" },
    { "id": "ubuntu", "category": "linux", "size_gb": 2920, "sync_hours": 4, "status": "ok" },
    { "id": "alpine", "category": "linux", "size_gb": 310, "sync_hours": 2, "status": "ok" },
    { "id": "rocky", "category": "linux", "size_gb": 1460, "sync_hours": 6, "status": "ok" },
    { "id": "arch", "category": "packages", "size_gb": 480, "sync_hours": 2, "status": "ok" },
    { "id": "osm-eurasia", "category": "maps", "size_gb": 4150, "sync_hours": 24, "status": "ok" },
    { "id": "kiwix-zim", "category": "datasets", "size_gb": 6800, "sync_hours": 168, "status": "ok" }
  ]
}
DECOY_EOF
  cat > "$d/manifests/ubuntu-24.04.sha256.txt" <<'DECOY_EOF'
# SHA256SUMS — Ubuntu 24.04.1 LTS (Noble Numbat)
# Проверено зеркалом Северный Узел (локальный манифест)
d6dab0c3a657988501b4bd76f1297c053df710e06e0c3aece60dead24f270b4d  ubuntu-24.04.1-live-server-amd64.iso
c2e6f4dc37ac944e2ed507f87c6188dd4d3179bf4a3f9e110d3c88d1f3294bdc  ubuntu-24.04.1-desktop-amd64.iso
8a42b9c71e60d3f548a1b7e29c04f6a8d3e15b79c2a40e68f1d3b5c7a9e24081  ubuntu-24.04.1-live-server-arm64.iso
DECOY_EOF
  cat > "$d/robots.txt" <<DECOY_URL_EOF
User-agent: *
Allow: /
Sitemap: https://${host}/sitemap.xml
DECOY_URL_EOF
  cat > "$d/sitemap.xml" <<DECOY_URL_EOF
<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
  <url><loc>https://${host}/</loc><lastmod>2026-12-07</lastmod></url>
  <url><loc>https://${host}/catalog.html</loc><lastmod>2026-12-07</lastmod></url>
  <url><loc>https://${host}/topology.html</loc><lastmod>2026-12-07</lastmod></url>
  <url><loc>https://${host}/guides.html</loc><lastmod>2026-12-07</lastmod></url>
  <url><loc>https://${host}/status.html</loc><lastmod>2026-12-07</lastmod></url>
</urlset>
DECOY_URL_EOF
  cat > "$d/status.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Статус синхронизации и разделы — Северный Узел</title>
  <meta name="description" content="Журнал синхронизации зеркал, заполненность пулов ZFS и правила использования публичного зеркала Северный Узел.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Перейти к основному содержимому</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">SU</span>
        <span>
          Северный Узел
          <span class="brand-sub">Open-Source Mirror · 10 Gbps</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Меню</button>
      <nav id="primary-nav" class="site-nav" aria-label="Основная навигация">
        <a href="/">Обзор</a>
        <a href="/catalog.html">Каталог зеркал</a>
        <a href="/topology.html">Сеть и трафик</a>
        <a href="/guides.html">Инструкции</a>
        <a href="/status.html" aria-current="page">Статус</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="panel">
      <span class="eyebrow">Состояние хранилища и сервисов</span>
      <h1>Статус узла и журнал синхронизации</h1>
      <p class="lead">Все основные сервисы работают в штатном режиме. Свободный резерв пулов поддерживается выше 35% для стабильной производительности записи ZFS.</p>

      <div class="grid-3">
        <div class="card">
          <div style="display:flex; justify-content:space-between; font-size:0.9rem;">
            <strong>Пул /pool/linux</strong>
            <span class="mono">9.5 / 16.0 ТБ (59%)</span>
          </div>
          <div class="bar-track" role="progressbar" aria-valuenow="59" aria-valuemin="0" aria-valuemax="100" aria-label="Заполнение пула linux 59%">
            <div class="bar-fill" style="width:59%;"></div>
          </div>
          <span class="badge badge-ok">ZFS Scrub: 0 ошибок</span>
        </div>

        <div class="card">
          <div style="display:flex; justify-content:space-between; font-size:0.9rem;">
            <strong>Пул /pool/packages</strong>
            <span class="mono">5.0 / 12.0 ТБ (42%)</span>
          </div>
          <div class="bar-track" role="progressbar" aria-valuenow="42" aria-valuemin="0" aria-valuemax="100" aria-label="Заполнение пула packages 42%">
            <div class="bar-fill" style="width:42%;"></div>
          </div>
          <span class="badge badge-ok">ZFS Scrub: 0 ошибок</span>
        </div>

        <div class="card">
          <div style="display:flex; justify-content:space-between; font-size:0.9rem;">
            <strong>Пул /pool/archives</strong>
            <span class="mono">14.9 / 20.0 ТБ (74%)</span>
          </div>
          <div class="bar-track" role="progressbar" aria-valuenow="74" aria-valuemin="0" aria-valuemax="100" aria-label="Заполнение пула archives 74%">
            <div class="bar-fill" style="width:74%;"></div>
          </div>
          <span class="badge badge-ok">ZFS Scrub: 0 ошибок</span>
        </div>
      </div>
    </section>

    <section class="panel" data-filter-root aria-labelledby="log-heading">
      <div class="panel-head">
        <h2 id="log-heading" style="margin:0;">Журнал последних синхронизаций</h2>
        <div class="filter-group" role="group" aria-label="Фильтр журнала по статусу">
          <button type="button" class="chip" data-filter-cat="all" aria-pressed="true">Все записи</button>
          <button type="button" class="chip" data-filter-cat="ok" aria-pressed="false">Успешно</button>
          <button type="button" class="chip" data-filter-cat="sync" aria-pressed="false">В процессе</button>
        </div>
      </div>

      <div class="table-wrap">
        <table>
          <thead>
            <tr>
              <th>Время (UTC)</th>
              <th>Раздел</th>
              <th>Дельта</th>
              <th>Длительность</th>
              <th>Статус</th>
            </tr>
          </thead>
          <tbody>
            <tr data-filter-item data-category="ok">
              <td class="mono">2026-12-07 22:00</td>
              <td>Alpine Linux v3.20 / edge</td>
              <td class="mono">+412 МБ</td>
              <td class="mono">18 сек</td>
              <td><span class="badge badge-ok">OK</span></td>
            </tr>
            <tr data-filter-item data-category="ok">
              <td class="mono">2026-12-07 21:30</td>
              <td>Arch Linux Core / Extra</td>
              <td class="mono">+1.94 ГБ</td>
              <td class="mono">54 сек</td>
              <td><span class="badge badge-ok">OK</span></td>
            </tr>
            <tr data-filter-item data-category="ok">
              <td class="mono">2026-12-07 20:00</td>
              <td>Debian 12 Bookworm</td>
              <td class="mono">+3.20 ГБ</td>
              <td class="mono">2 мин 11 сек</td>
              <td><span class="badge badge-ok">OK</span></td>
            </tr>
            <tr data-filter-item data-category="ok">
              <td class="mono">2026-12-07 20:00</td>
              <td>Ubuntu 24.04 Archive</td>
              <td class="mono">+6.45 ГБ</td>
              <td class="mono">4 мин 08 сек</td>
              <td><span class="badge badge-ok">OK</span></td>
            </tr>
            <tr data-filter-item data-category="ok">
              <td class="mono">2026-12-07 18:00</td>
              <td>Rocky Linux 9 / Fedora 41</td>
              <td class="mono">+2.81 ГБ</td>
              <td class="mono">1 мин 49 сек</td>
              <td><span class="badge badge-ok">OK</span></td>
            </tr>
            <tr data-filter-item data-category="sync">
              <td class="mono">2026-12-07 22:15</td>
              <td>Научные датасеты BIDS / FITS</td>
              <td class="mono">+48.2 ГБ</td>
              <td class="mono">идёт сверка</td>
              <td><span class="badge badge-warn">SYNC</span></td>
            </tr>
            <tr data-filter-item data-category="ok">
              <td class="mono">2026-12-07 03:12</td>
              <td>OpenStreetMap Eurasia PBF</td>
              <td class="mono">+14.6 ГБ</td>
              <td class="mono">6 мин 22 сек</td>
              <td><span class="badge badge-ok">OK</span></td>
            </tr>
          </tbody>
        </table>
      </div>
      <div class="empty-state" data-filter-empty hidden>Записей с выбранным статусом нет.</div>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 Северный Узел · Публичное некоммерческое зеркало свободного ПО</div>
      <div class="footer-links">
        <a href="/">Обзор</a>
        <a href="/catalog.html">Каталог</a>
        <a href="/topology.html">Сеть</a>
        <a href="/guides.html">Инструкции</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
  cat > "$d/topology.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Инфраструктура, сеть и трафик — Северный Узел</title>
  <meta name="description" content="Схема маршрутизации, аппаратная конфигурация сервера зеркала на 48 ТБ NVMe и калькулятор скорости загрузки образов.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Перейти к основному содержимому</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">SU</span>
        <span>
          Северный Узел
          <span class="brand-sub">Open-Source Mirror · 10 Gbps</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Меню</button>
      <nav id="primary-nav" class="site-nav" aria-label="Основная навигация">
        <a href="/">Обзор</a>
        <a href="/catalog.html">Каталог зеркал</a>
        <a href="/topology.html" aria-current="page">Сеть и трафик</a>
        <a href="/guides.html">Инструкции</a>
        <a href="/status.html">Статус</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="panel">
      <span class="eyebrow">Сетевая топология и аппаратная платформа</span>
      <h1>Почему узел генерирует десятки терабайт трафика</h1>
      <p class="lead">Зеркало обслуживает одновременные потоки обновления пакетов, выкачивания DVD-образов дистрибутивов, тайловых карт OpenStreetMap и CI-раннеров. Всё содержимое отдаётся по шифрованному HTTPS (TLS 1.3) с включённым HTTP/2 и sendfile-ускорением ядра Linux.</p>
      <figure style="margin:18px 0 0;">
        <img src="/assets/img/network-topology.svg" alt="Схема потоков данных: от upstream-мастеров через rsync на Северный Узел (ZFS 48 ТБ, 2x10 Gbps) к серверам и пользователям по HTTPS" width="760" height="270">
        <figcaption style="margin-top:8px; font-size:0.85rem; color:var(--ink-muted);">Рис. 1. Двунаправленный обмен: плановая синхронизация с мастер-узлами и круглосуточная раздача конечным клиентам.</figcaption>
      </figure>
    </section>

    <div class="grid-2" style="margin-bottom:24px;">
      <section class="panel" style="margin-bottom:0;">
        <h2>Аппаратная конфигурация</h2>
        <div class="table-wrap">
          <table>
            <tbody>
              <tr><th>Процессор</th><td class="mono">AMD EPYC 7313P (16C / 32T)</td></tr>
              <tr><th>Оперативная память</th><td class="mono">128 ГБ DDR4 ECC (84 ГБ под ZFS ARC)</td></tr>
              <tr><th>Подсистема дисков</th><td class="mono">6× 15.36 ТБ U.2 NVMe · RAID-10</td></tr>
              <tr><th>Сетевой интерфейс</th><td class="mono">2× 10GbE SFP+ LACP (BGP IPv4/IPv6)</td></tr>
              <tr><th>Веб-сервер</th><td class="mono">Caddy 2 / TLS 1.3 · HTTP/2</td></tr>
              <tr><th>Средний трафик</th><td class="mono">~720–780 ТБ / месяц</td></tr>
            </tbody>
          </table>
        </div>
      </section>

      <section class="panel" style="margin-bottom:0;">
        <h2>Дисковый массив ZFS</h2>
        <p style="margin-top:0; color:var(--ink-muted);">Три зеркальные пары vdev обеспечивают последовательное чтение свыше 14 ГБ/с и защиту от одновременного выхода из строя дисков в разных парах.</p>
        <img src="/assets/img/storage-zfs.svg" alt="Диаграмма пула ZFS с тремя vdev-парами NVMe и кэшем ARC 128 ГБ" width="360" height="190">
      </section>
    </div>

    <section class="panel" aria-labelledby="calc-heading">
      <h2 id="calc-heading">Калькулятор времени загрузки образа</h2>
      <p style="margin-top:0; color:var(--ink-muted);">Оцените время скачивания ISO-образа или архива OSM/ZIM с учётом накладных расходов TCP/TLS (~6%).</p>

      <div class="calc-grid">
        <div class="field">
          <label for="calc-size">Размер файла: <span id="calc-size-label" class="mono">4.7 ГБ</span></label>
          <input id="calc-size" type="range" min="0.5" max="100" step="0.5" value="4.5">
        </div>
        <div class="field">
          <label for="calc-speed">Скорость вашего канала</label>
          <select id="calc-speed">
            <option value="50">50 Мбит/с (домашний тариф)</option>
            <option value="100">100 Мбит/с (Fast Ethernet)</option>
            <option value="300">300 Мбит/с (оптика FTTH)</option>
            <option value="1000" selected>1 Гбит/с (серверный порт)</option>
            <option value="2500">2.5 Гбит/с (мультигигабит)</option>
            <option value="10000">10 Гбит/с (дата-центр)</option>
          </select>
        </div>
      </div>

      <div class="calc-result" aria-live="polite">
        <div>
          <span style="font-size:0.82rem; color:var(--ink-muted);">Расчётное время загрузки</span>
          <strong id="calc-time">39 сек</strong>
        </div>
        <div>
          <span style="font-size:0.82rem; color:var(--ink-muted);">Эффективная скорость</span>
          <strong id="calc-rate">117.5 МБ/с</strong>
        </div>
      </div>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 Северный Узел · Публичное некоммерческое зеркало свободного ПО</div>
      <div class="footer-links">
        <a href="/">Обзор</a>
        <a href="/catalog.html">Каталог</a>
        <a href="/guides.html">Инструкции</a>
        <a href="/status.html">Статус</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
}

decoy_footage() {
  local d="$1" host="${2:-example.com}"
  mkdir -p "$d/assets" "$d/assets/css" "$d/assets/img" "$d/assets/js" "$d/manifests"
  cat > "$d/404.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>404 — Asset Not Found — KinoVault Archive</title>
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Skip to main content</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">KV</span>
        <span>
          KinoVault Archive
          <span class="brand-sub">4K/6K Masters · ACEScg · WAV</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Menu</button>
      <nav id="primary-nav" class="site-nav" aria-label="Primary navigation">
        <a href="/">Overview</a>
        <a href="/library.html">Media Library</a>
        <a href="/collections.html">Collections</a>
        <a href="/specs.html">Color &amp; Specs</a>
        <a href="/license.html">License</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="panel" style="max-width:680px; margin:24px auto;">
      <span class="eyebrow">HTTP 404</span>
      <h1>Requested Reel or Asset Not Found</h1>
      <p class="lead">The plate path or manifest you requested is not in this archive directory. Return to the Media Library to browse active 4K/6K plates and HDRI collections.</p>
      <div class="btn-row">
        <a class="btn btn-primary" href="/library.html">Browse Media Library</a>
        <a class="btn btn-secondary" href="/">Back to Overview</a>
      </div>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 KinoVault Archive · Independent Open Post-Production Library</div>
      <div class="footer-links">
        <a href="/">Overview</a>
        <a href="/library.html">Library</a>
        <a href="/collections.html">Collections</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
  cat > "$d/assets/css/style.css" <<'DECOY_EOF'
:root {
  --bg: #0d1015;
  --surface: #151a22;
  --surface-alt: #1d2430;
  --ink: #f3f5f8;
  --ink-muted: #adb6c4;
  --border: #2b3444;
  --accent: #f0a53a;
  --accent-hover: #f7b95c;
  --accent-ink: #11141a;
  --accent-soft: rgba(240, 165, 58, 0.14);
  --ok-bg: rgba(34, 197, 94, 0.16);
  --ok-ink: #86efac;
  --radius: 10px;
  --font-sans: system-ui, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
  --font-mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
}

*, *::before, *::after { box-sizing: border-box; }
html { font-size: 16px; scroll-behavior: smooth; }
@media (prefers-reduced-motion: reduce) {
  html { scroll-behavior: auto; }
  *, *::before, *::after { transition-duration: 0.01ms !important; animation-duration: 0.01ms !important; }
}

body {
  margin: 0;
  font-family: var(--font-sans);
  background: var(--bg);
  color: var(--ink);
  line-height: 1.6;
  min-height: 100vh;
  display: flex;
  flex-direction: column;
}

img { max-width: 100%; height: auto; display: block; }
a { color: var(--accent); text-underline-offset: 3px; }
a:hover { color: var(--accent-hover); }

:focus-visible {
  outline: 3px solid var(--accent);
  outline-offset: 2px;
  border-radius: 4px;
}

.skip-link {
  position: absolute;
  left: -9999px;
  top: 0;
  background: var(--accent);
  color: var(--accent-ink);
  padding: 10px 16px;
  z-index: 1000;
  text-decoration: none;
  font-weight: 700;
}
.skip-link:focus { left: 12px; top: 12px; }

.container {
  width: 100%;
  max-width: 1140px;
  margin: 0 auto;
  padding: 0 20px;
}

/* Header */
.site-header {
  background: rgba(13, 16, 21, 0.94);
  border-bottom: 1px solid var(--border);
  position: sticky;
  top: 0;
  z-index: 100;
}
.header-inner {
  display: flex;
  align-items: center;
  justify-content: space-between;
  min-height: 68px;
  gap: 16px;
}
.brand {
  display: inline-flex;
  align-items: center;
  gap: 11px;
  text-decoration: none;
  color: var(--ink);
  font-weight: 700;
  font-size: 1.05rem;
}
.brand-mark {
  width: 34px;
  height: 34px;
  border-radius: 7px;
  background: var(--accent);
  color: var(--accent-ink);
  display: grid;
  place-items: center;
  font-family: var(--font-mono);
  font-weight: 800;
  font-size: 0.85rem;
  flex-shrink: 0;
}
.brand-sub {
  display: block;
  font-size: 0.72rem;
  font-weight: 500;
  color: var(--ink-muted);
  letter-spacing: 0.04em;
  text-transform: uppercase;
}

.nav-toggle {
  display: none;
  background: var(--surface-alt);
  border: 1px solid var(--border);
  color: var(--ink);
  border-radius: 8px;
  padding: 8px 13px;
  font-size: 0.9rem;
  font-weight: 600;
  cursor: pointer;
}
.nav-toggle:hover { border-color: var(--accent); }

.site-nav {
  display: flex;
  align-items: center;
  gap: 6px;
}
.site-nav a {
  text-decoration: none;
  color: var(--ink-muted);
  font-weight: 500;
  font-size: 0.94rem;
  padding: 8px 12px;
  border-radius: 7px;
  transition: background 0.15s ease, color 0.15s ease;
}
.site-nav a:hover { background: var(--surface-alt); color: var(--ink); }
.site-nav a[aria-current="page"] {
  background: var(--accent-soft);
  color: var(--accent);
  font-weight: 600;
}

main { flex: 1; padding: 34px 0 64px; }

/* Typography */
.eyebrow {
  display: inline-block;
  font-family: var(--font-mono);
  font-size: 0.76rem;
  font-weight: 700;
  text-transform: uppercase;
  letter-spacing: 0.08em;
  color: var(--accent);
  background: var(--accent-soft);
  padding: 4px 10px;
  border-radius: 999px;
  margin-bottom: 14px;
}
h1 {
  margin: 0 0 12px;
  font-size: clamp(1.75rem, 3.2vw, 2.45rem);
  line-height: 1.18;
  letter-spacing: -0.02em;
}
h2 { margin: 0 0 14px; font-size: 1.38rem; line-height: 1.28; }
h3 { margin: 0 0 8px; font-size: 1.06rem; line-height: 1.35; }
.lead { color: var(--ink-muted); font-size: 1.03rem; margin: 0 0 22px; }
.mono { font-family: var(--font-mono); font-size: 0.86rem; }

/* Buttons */
.btn-row { display: flex; flex-wrap: wrap; gap: 12px; }
.btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 8px;
  padding: 10px 18px;
  border-radius: 8px;
  font-weight: 700;
  font-size: 0.92rem;
  text-decoration: none;
  border: 1px solid transparent;
  cursor: pointer;
  font-family: inherit;
  transition: background 0.15s ease, border-color 0.15s ease;
}
.btn-primary { background: var(--accent); color: var(--accent-ink); }
.btn-primary:hover { background: var(--accent-hover); color: var(--accent-ink); }
.btn-secondary {
  background: var(--surface-alt);
  color: var(--ink);
  border-color: var(--border);
}
.btn-secondary:hover { border-color: var(--accent); color: var(--ink); }
.btn-sm { padding: 6px 12px; font-size: 0.84rem; }

/* Hero */
.hero {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 36px;
  display: grid;
  grid-template-columns: 1.15fr 1fr;
  gap: 32px;
  align-items: center;
  margin-bottom: 28px;
}
.hero-frame {
  background: #090b0f;
  border: 1px solid var(--border);
  border-radius: 8px;
  overflow: hidden;
}

/* Metrics */
.metrics {
  display: grid;
  grid-template-columns: repeat(4, 1fr);
  gap: 16px;
  margin-bottom: 28px;
}
.metric-card {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 18px 20px;
}
.metric-label { font-size: 0.82rem; color: var(--ink-muted); margin-bottom: 6px; }
.metric-value { font-family: var(--font-mono); font-size: 1.45rem; font-weight: 700; color: var(--ink); }
.metric-note { font-size: 0.78rem; color: var(--accent); margin-top: 4px; }

/* Panels & Grids */
.panel {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 26px;
  margin-bottom: 24px;
}
.panel-head {
  display: flex;
  flex-wrap: wrap;
  justify-content: space-between;
  align-items: center;
  gap: 12px;
  margin-bottom: 18px;
}
.grid-2 { display: grid; grid-template-columns: repeat(2, 1fr); gap: 20px; }
.grid-3 { display: grid; grid-template-columns: repeat(3, 1fr); gap: 18px; }

/* Media Cards */
.media-card {
  background: var(--surface-alt);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  overflow: hidden;
  display: flex;
  flex-direction: column;
  transition: border-color 0.15s ease;
}
.media-card:hover { border-color: var(--accent); }
.media-thumb {
  position: relative;
  background: #090b0f;
  aspect-ratio: 16 / 9;
  overflow: hidden;
}
.media-thumb img { width: 100%; height: 100%; object-fit: cover; }
.media-tag {
  position: absolute;
  top: 10px;
  left: 10px;
  background: rgba(13, 16, 21, 0.88);
  color: var(--accent);
  border: 1px solid rgba(240, 165, 58, 0.4);
  font-family: var(--font-mono);
  font-size: 0.72rem;
  font-weight: 700;
  padding: 3px 8px;
  border-radius: 5px;
}
.media-size {
  position: absolute;
  bottom: 10px;
  right: 10px;
  background: rgba(13, 16, 21, 0.88);
  color: var(--ink);
  font-family: var(--font-mono);
  font-size: 0.72rem;
  padding: 3px 7px;
  border-radius: 5px;
}
.media-body {
  padding: 16px;
  display: flex;
  flex-direction: column;
  gap: 8px;
  flex: 1;
}
.media-meta {
  font-family: var(--font-mono);
  font-size: 0.78rem;
  color: var(--ink-muted);
}
.media-actions { margin-top: auto; padding-top: 8px; display: flex; gap: 8px; flex-wrap: wrap; }

/* Toolbar & Filters */
.toolbar {
  display: flex;
  flex-wrap: wrap;
  gap: 12px;
  align-items: center;
  margin-bottom: 20px;
}
.search-input {
  flex: 1 1 240px;
  padding: 10px 14px;
  border: 1px solid var(--border);
  border-radius: 8px;
  font-size: 0.94rem;
  font-family: inherit;
  color: var(--ink);
  background: var(--bg);
}
.filter-group { display: flex; flex-wrap: wrap; gap: 6px; }
.chip {
  padding: 7px 13px;
  border-radius: 999px;
  border: 1px solid var(--border);
  background: var(--surface-alt);
  color: var(--ink-muted);
  font-family: inherit;
  font-size: 0.84rem;
  font-weight: 600;
  cursor: pointer;
}
.chip:hover { color: var(--ink); border-color: var(--accent); }
.chip[aria-pressed="true"] {
  background: var(--accent);
  border-color: var(--accent);
  color: var(--accent-ink);
}

/* Tables */
.table-wrap { overflow-x: auto; }
table { width: 100%; border-collapse: collapse; font-size: 0.92rem; }
th, td { padding: 11px 12px; text-align: left; border-bottom: 1px solid var(--border); }
th {
  font-size: 0.78rem;
  text-transform: uppercase;
  letter-spacing: 0.05em;
  color: var(--ink-muted);
  background: var(--surface-alt);
}

/* Accordions */
details.acc {
  border: 1px solid var(--border);
  border-radius: 8px;
  background: var(--surface-alt);
  margin-bottom: 10px;
}
details.acc summary {
  padding: 14px 16px;
  font-weight: 600;
  cursor: pointer;
  list-style: none;
  display: flex;
  justify-content: space-between;
  align-items: center;
  gap: 12px;
}
details.acc summary::-webkit-details-marker { display: none; }
details.acc summary::after {
  content: "+";
  font-family: var(--font-mono);
  font-size: 1.15rem;
  color: var(--accent);
}
details.acc[open] summary::after { content: "−"; }
details.acc .acc-body {
  padding: 12px 16px 16px;
  border-top: 1px solid var(--border);
  color: var(--ink-muted);
}

/* Code & Calculator */
.code-block {
  background: #090b0f;
  border: 1px solid var(--border);
  border-radius: 8px;
  padding: 12px 14px;
  font-family: var(--font-mono);
  font-size: 0.82rem;
  color: #e2e8f0;
  overflow-x: auto;
  margin: 10px 0;
}
.code-block pre { margin: 0; white-space: pre; }

.calc-grid { display: grid; grid-template-columns: repeat(2, 1fr); gap: 16px; }
.field label { display: block; font-size: 0.86rem; font-weight: 600; margin-bottom: 6px; }
.field select, .field input[type="range"] {
  width: 100%;
  padding: 9px 12px;
  border: 1px solid var(--border);
  border-radius: 8px;
  font-family: inherit;
  font-size: 0.94rem;
  background: var(--bg);
  color: var(--ink);
}
.field input[type="range"] { border: 0; padding: 4px 0; background: transparent; }
.calc-result {
  background: var(--accent-soft);
  border: 1px solid var(--accent);
  border-radius: 8px;
  padding: 16px 20px;
  margin-top: 18px;
  display: flex;
  flex-wrap: wrap;
  gap: 28px;
}
.calc-result strong {
  display: block;
  font-family: var(--font-mono);
  font-size: 1.3rem;
  color: var(--accent);
}

/* Lightbox Modal */
.modal-backdrop {
  position: fixed;
  inset: 0;
  background: rgba(5, 7, 10, 0.85);
  display: flex;
  align-items: center;
  justify-content: center;
  padding: 20px;
  z-index: 500;
}
.modal-backdrop[hidden] { display: none; }
.modal-dialog {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  max-width: 860px;
  width: 100%;
  max-height: 92vh;
  overflow-y: auto;
  padding: 22px;
}
.modal-head {
  display: flex;
  justify-content: space-between;
  align-items: center;
  gap: 12px;
  margin-bottom: 14px;
}
.modal-media {
  background: #090b0f;
  border: 1px solid var(--border);
  border-radius: 8px;
  overflow: hidden;
  margin-bottom: 16px;
}
.modal-media img { width: 100%; aspect-ratio: 16 / 9; object-fit: cover; }
.scope-canvas {
  width: 100%;
  height: 74px;
  display: block;
  background: #090b0f;
  border-top: 1px solid var(--border);
}
.spec-list {
  display: grid;
  grid-template-columns: repeat(3, 1fr);
  gap: 10px;
  margin-bottom: 14px;
}
.spec-item {
  background: var(--surface-alt);
  border: 1px solid var(--border);
  border-radius: 6px;
  padding: 8px 10px;
  font-size: 0.82rem;
}
.spec-item span { display: block; color: var(--ink-muted); font-size: 0.74rem; }
.spec-item strong { font-family: var(--font-mono); color: var(--ink); }

.empty-state {
  padding: 24px;
  text-align: center;
  color: var(--ink-muted);
  border: 1px dashed var(--border);
  border-radius: 8px;
}

/* Footer */
.site-footer {
  background: var(--surface);
  border-top: 1px solid var(--border);
  padding: 28px 0;
  font-size: 0.88rem;
  color: var(--ink-muted);
}
.footer-inner {
  display: flex;
  flex-wrap: wrap;
  justify-content: space-between;
  gap: 16px;
  align-items: center;
}
.footer-links { display: flex; flex-wrap: wrap; gap: 16px; }
.footer-links a { color: var(--ink-muted); text-decoration: none; }
.footer-links a:hover { color: var(--accent); text-decoration: underline; }

@media (max-width: 960px) {
  .hero { grid-template-columns: 1fr; padding: 26px; }
  .metrics { grid-template-columns: repeat(2, 1fr); }
  .grid-3 { grid-template-columns: repeat(2, 1fr); }
}
@media (max-width: 720px) {
  .nav-toggle { display: inline-flex; }
  .site-nav {
    display: none;
    position: absolute;
    top: 68px;
    left: 0;
    right: 0;
    background: var(--surface);
    border-bottom: 1px solid var(--border);
    flex-direction: column;
    align-items: stretch;
    padding: 12px 20px 18px;
  }
  .site-nav.is-open { display: flex; }
  .site-nav a { padding: 11px 12px; }
  .grid-2, .grid-3, .calc-grid, .spec-list { grid-template-columns: 1fr; }
}
@media (max-width: 480px) {
  .metrics { grid-template-columns: 1fr; }
  .hero, .panel { padding: 18px; }
}
DECOY_EOF
  cat > "$d/assets/img/clip-coastal.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 270" role="img" aria-label="Coastal Fog Cliffs 6K RAW plate preview">
  <defs>
    <linearGradient id="c1" x1="0" y1="0" x2="0" y2="1"><stop offset="0%" stop-color="#334155"/><stop offset="55%" stop-color="#64748b"/><stop offset="100%" stop-color="#94a3b8"/></linearGradient>
  </defs>
  <rect width="480" height="270" fill="url(#c1)"/>
  <path d="M0,165 L140,122 L205,155 L260,185 L0,185 Z" fill="#1e293b"/>
  <path d="M295,185 L370,136 L480,115 L480,185 Z" fill="#0f172a"/>
  <rect x="0" y="182" width="480" height="88" fill="#1e293b"/>
  <path d="M0 198 Q120 188 240 200 T480 196" fill="none" stroke="#e2e8f0" stroke-width="2" opacity="0.5"/>
  <path d="M0 222 Q130 212 260 224 T480 220" fill="none" stroke="#cbd5e1" stroke-width="1.5" opacity="0.35"/>
</svg>
DECOY_EOF
  cat > "$d/assets/img/clip-desert-hdri.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 270" role="img" aria-label="Desert Dusk 32-bit HDRI Sky Dome preview">
  <defs>
    <linearGradient id="d1" x1="0" y1="0" x2="0" y2="1"><stop offset="0%" stop-color="#0f172a"/><stop offset="48%" stop-color="#9a3412"/><stop offset="72%" stop-color="#f59e0b"/><stop offset="100%" stop-color="#291c14"/></linearGradient>
  </defs>
  <rect width="480" height="270" fill="url(#d1)"/>
  <circle cx="320" cy="154" r="22" fill="#fef9c3"/>
  <path d="M0 176 Q140 162 280 178 T480 172 L480 270 L0 270 Z" fill="#23160f"/>
  <circle cx="240" cy="135" r="88" fill="none" stroke="#fde68a" stroke-dasharray="3 5" opacity="0.5"/>
  <text x="240" y="254" text-anchor="middle" font-size="11" fill="#fde68a" font-family="monospace">HDRI DOME 12K · 22 EV UNCLIPPED SUN</text>
</svg>
DECOY_EOF
  cat > "$d/assets/img/clip-forest.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 270" role="img" aria-label="Pine Forest Dawn Mist 4K plate preview">
  <defs>
    <linearGradient id="f1" x1="0" y1="0" x2="0" y2="1"><stop offset="0%" stop-color="#1e293b"/><stop offset="50%" stop-color="#3f4f44"/><stop offset="100%" stop-color="#d97706"/></linearGradient>
  </defs>
  <rect width="480" height="270" fill="url(#f1)"/>
  <circle cx="240" cy="148" r="34" fill="#fde68a" opacity="0.55"/>
  <path d="M30 270 L55 110 L80 270 M95 270 L125 90 L155 270 M170 270 L195 130 L220 270 M275 270 L305 100 L335 270 M355 270 L388 85 L420 270 M415 270 L445 120 L475 270" fill="#0d1512"/>
  <rect x="0" y="190" width="480" height="32" fill="#e2e8f0" opacity="0.16"/>
</svg>
DECOY_EOF
  cat > "$d/assets/img/clip-foundry.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 270" role="img" aria-label="Industrial Foundry Sparks 120fps High-Speed plate preview">
  <rect width="480" height="270" fill="#120c09"/>
  <rect x="0" y="175" width="480" height="95" fill="#1c1410"/>
  <rect x="170" y="95" width="140" height="90" fill="#291d18" stroke="#44332a"/>
  <circle cx="240" cy="140" r="34" fill="#f97316" opacity="0.45"/>
  <circle cx="240" cy="140" r="16" fill="#fef08a"/>
  <path d="M240 140 L150 72 M240 140 L335 66 M240 140 L125 148 M240 140 L368 156 M240 140 L190 218 M240 140 L312 224" stroke="#f0a53a" stroke-width="2" stroke-dasharray="6 10" stroke-linecap="round"/>
</svg>
DECOY_EOF
  cat > "$d/assets/img/clip-nordic.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 270" role="img" aria-label="Nordic Fjord Winter Aerial plate preview">
  <defs>
    <linearGradient id="g1" x1="0" y1="0" x2="0" y2="1"><stop offset="0%" stop-color="#1e3a5f"/><stop offset="60%" stop-color="#64748b"/><stop offset="100%" stop-color="#cbd5e1"/></linearGradient>
  </defs>
  <rect width="480" height="270" fill="url(#g1)"/>
  <polygon points="0,190 95,95 190,175 305,78 410,168 480,122 480,270 0,270" fill="#1e293b"/>
  <polygon points="95,95 128,132 104,138 78,125" fill="#e2e8f0"/>
  <polygon points="305,78 342,126 312,132 282,118" fill="#f1f5f9"/>
  <rect x="0" y="205" width="480" height="65" fill="#0f172a" opacity="0.88"/>
  <line x1="60" y1="228" x2="210" y2="228" stroke="#94a3b8" stroke-width="1.5" opacity="0.5"/>
  <line x1="250" y1="244" x2="420" y2="244" stroke="#94a3b8" stroke-width="1.2" opacity="0.4"/>
</svg>
DECOY_EOF
  cat > "$d/assets/img/clip-ocean-audio.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 270" role="img" aria-label="North Atlantic Surf Hydrophone WAV waveform preview">
  <rect width="480" height="270" fill="#0b131e"/>
  <line x1="20" y1="135" x2="460" y2="135" stroke="#243247"/>
  <g fill="#38bdf8">
    <rect x="30" y="108" width="6" height="54" rx="2"/><rect x="44" y="94" width="6" height="82" rx="2"/>
    <rect x="58" y="88" width="6" height="94" rx="2"/><rect x="72" y="76" width="6" height="118" rx="2"/>
    <rect x="86" y="82" width="6" height="106" rx="2"/><rect x="100" y="96" width="6" height="78" rx="2"/>
    <rect x="114" y="106" width="6" height="58" rx="2"/><rect x="128" y="112" width="6" height="46" rx="2"/>
    <rect x="142" y="100" width="6" height="70" rx="2"/><rect x="156" y="84" width="6" height="102" rx="2"/>
    <rect x="170" y="64" width="6" height="142" rx="2"/><rect x="184" y="56" width="6" height="158" rx="2"/>
    <rect x="198" y="72" width="6" height="126" rx="2"/><rect x="212" y="90" width="6" height="90" rx="2"/>
    <rect x="226" y="104" width="6" height="62" rx="2"/><rect x="240" y="114" width="6" height="42" rx="2"/>
    <rect x="254" y="108" width="6" height="54" rx="2"/><rect x="268" y="92" width="6" height="86" rx="2"/>
    <rect x="282" y="78" width="6" height="114" rx="2"/><rect x="296" y="66" width="6" height="138" rx="2"/>
    <rect x="310" y="76" width="6" height="118" rx="2"/><rect x="324" y="94" width="6" height="82" rx="2"/>
    <rect x="338" y="108" width="6" height="54" rx="2"/><rect x="352" y="114" width="6" height="42" rx="2"/>
    <rect x="366" y="102" width="6" height="66" rx="2"/><rect x="380" y="88" width="6" height="94" rx="2"/>
    <rect x="394" y="96" width="6" height="78" rx="2"/><rect x="408" y="106" width="6" height="58" rx="2"/>
    <rect x="422" y="112" width="6" height="46" rx="2"/><rect x="436" y="116" width="6" height="38" rx="2"/>
  </g>
  <text x="24" y="250" font-size="11" fill="#adb6c4" font-family="monospace">WAV PCM · 192 kHz / 32-BIT FLOAT · STEREO ORTF</text>
</svg>
DECOY_EOF
  cat > "$d/assets/img/clip-rain.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 270" role="img" aria-label="Rain and Neon Urban Night plate preview">
  <rect width="480" height="270" fill="#0b101b"/>
  <rect x="30" y="65" width="70" height="145" fill="#162033"/>
  <rect x="115" y="40" width="90" height="170" fill="#1b263b"/>
  <rect x="225" y="75" width="82" height="135" fill="#141e30"/>
  <rect x="325" y="48" width="110" height="162" fill="#1e293b"/>
  <rect x="132" y="80" width="52" height="12" rx="2" fill="#f0a53a"/>
  <rect x="242" y="108" width="44" height="10" rx="2" fill="#38bdf8"/>
  <rect x="345" y="92" width="64" height="12" rx="2" fill="#f43f5e"/>
  <rect x="0" y="205" width="480" height="65" fill="#070a12"/>
  <rect x="132" y="216" width="52" height="36" fill="#f0a53a" opacity="0.22"/>
  <rect x="242" y="216" width="44" height="30" fill="#38bdf8" opacity="0.22"/>
  <rect x="345" y="216" width="64" height="34" fill="#f43f5e" opacity="0.22"/>
  <path d="M55 20 L48 65 M160 15 L153 60 M280 28 L273 75 M405 18 L398 62 M92 110 L86 155 M310 120 L304 165" stroke="#94a3b8" stroke-width="1" opacity="0.45"/>
</svg>
DECOY_EOF
  cat > "$d/assets/img/clip-studio-hdri.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 270" role="img" aria-label="32-bit EXR Studio Cyclorama HDRI equirectangular preview">
  <rect width="480" height="270" fill="#111827"/>
  <ellipse cx="240" cy="135" rx="200" ry="105" fill="#1f2937" stroke="#475569" stroke-width="1.5"/>
  <ellipse cx="240" cy="135" rx="135" ry="105" fill="none" stroke="#334155" stroke-dasharray="4 4"/>
  <line x1="40" y1="135" x2="440" y2="135" stroke="#475569" stroke-dasharray="4 4"/>
  <rect x="115" y="72" width="68" height="40" rx="4" fill="#fef3c7" opacity="0.92"/>
  <rect x="295" y="72" width="68" height="40" rx="4" fill="#e0f2fe" opacity="0.88"/>
  <circle cx="240" cy="135" r="24" fill="#f0a53a" opacity="0.25" stroke="#f0a53a"/>
  <text x="240" y="255" text-anchor="middle" font-size="11" fill="#adb6c4" font-family="monospace">EQUIRECTANGULAR 16K · 32-BIT FLOAT EXR · 18 EV</text>
</svg>
DECOY_EOF
  cat > "$d/assets/img/clip-subway-audio.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 270" role="img" aria-label="Subway Station Ambience 96kHz 24-bit WAV waveform preview">
  <rect width="480" height="270" fill="#0d121a"/>
  <line x1="20" y1="135" x2="460" y2="135" stroke="#2b3444"/>
  <g fill="#f0a53a">
    <rect x="30" y="112" width="6" height="46" rx="2"/><rect x="44" y="96" width="6" height="78" rx="2"/>
    <rect x="58" y="84" width="6" height="102" rx="2"/><rect x="72" y="102" width="6" height="66" rx="2"/>
    <rect x="86" y="70" width="6" height="130" rx="2"/><rect x="100" y="54" width="6" height="162" rx="2"/>
    <rect x="114" y="66" width="6" height="138" rx="2"/><rect x="128" y="88" width="6" height="94" rx="2"/>
    <rect x="142" y="98" width="6" height="74" rx="2"/><rect x="156" y="108" width="6" height="54" rx="2"/>
    <rect x="170" y="92" width="6" height="86" rx="2"/><rect x="184" y="78" width="6" height="114" rx="2"/>
    <rect x="198" y="60" width="6" height="150" rx="2"/><rect x="212" y="48" width="6" height="174" rx="2"/>
    <rect x="226" y="68" width="6" height="134" rx="2"/><rect x="240" y="84" width="6" height="102" rx="2"/>
    <rect x="254" y="100" width="6" height="70" rx="2"/><rect x="268" y="114" width="6" height="42" rx="2"/>
    <rect x="282" y="104" width="6" height="62" rx="2"/><rect x="296" y="86" width="6" height="98" rx="2"/>
    <rect x="310" y="72" width="6" height="126" rx="2"/><rect x="324" y="90" width="6" height="90" rx="2"/>
    <rect x="338" y="106" width="6" height="58" rx="2"/><rect x="352" y="96" width="6" height="78" rx="2"/>
    <rect x="366" y="80" width="6" height="110" rx="2"/><rect x="380" y="94" width="6" height="82" rx="2"/>
    <rect x="394" y="108" width="6" height="54" rx="2"/><rect x="408" y="116" width="6" height="38" rx="2"/>
    <rect x="422" y="102" width="6" height="66" rx="2"/><rect x="436" y="114" width="6" height="42" rx="2"/>
  </g>
  <text x="24" y="250" font-size="11" fill="#adb6c4" font-family="monospace">WAV PCM · 96 kHz / 24-BIT · QUAD AMBISONIC FOA</text>
</svg>
DECOY_EOF
  cat > "$d/assets/img/hero-cinema.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 560 315" role="img" aria-labelledby="hc-t">
  <title id="hc-t">4K Cinema Anamorphic Frame Viewfinder Overlay</title>
  <defs>
    <linearGradient id="sky" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#0f172a"/>
      <stop offset="55%" stop-color="#1e293b"/>
      <stop offset="100%" stop-color="#451a03"/>
    </linearGradient>
    <linearGradient id="glow" x1="0" y1="0" x2="1" y2="0">
      <stop offset="0%" stop-color="#f0a53a" stop-opacity="0"/>
      <stop offset="50%" stop-color="#f0a53a" stop-opacity="0.55"/>
      <stop offset="100%" stop-color="#f0a53a" stop-opacity="0"/>
    </linearGradient>
  </defs>
  <rect width="560" height="315" fill="url(#sky)"/>
  <!-- Mountain silhouettes -->
  <polygon points="0,240 85,158 175,212 275,134 380,205 465,148 560,224 560,315 0,315" fill="#111827"/>
  <polygon points="0,268 120,208 230,248 345,192 480,245 560,215 560,315 0,315" fill="#090b0f"/>
  <!-- Anamorphic flare -->
  <rect x="40" y="132" width="480" height="3" fill="url(#glow)"/>
  <circle cx="275" cy="133" r="18" fill="#f0a53a" opacity="0.22"/>
  <circle cx="275" cy="133" r="5" fill="#fde68a"/>
  <!-- Cinema letterbox bars & HUD -->
  <rect x="0" y="0" width="560" height="32" fill="#05070a"/>
  <rect x="0" y="283" width="560" height="32" fill="#05070a"/>
  <!-- Framing corners -->
  <path d="M24 56 V44 H42 M536 56 V44 H518 M24 259 V271 H42 M536 259 V271 H518" fill="none" stroke="#f0a53a" stroke-width="1.8" opacity="0.85"/>
  <text x="20" y="20" font-size="11" fill="#f3f5f8" font-family="monospace">PRORES 4444 XQ · 4096×1716 · 24.000 FPS</text>
  <text x="540" y="20" text-anchor="end" font-size="11" fill="#f0a53a" font-family="monospace">REC · TC 01:14:22:08</text>
  <text x="20" y="303" font-size="11" fill="#adb6c4" font-family="monospace">ACEScg 16-BIT · 1.65 Gbps MASTER</text>
  <text x="540" y="303" text-anchor="end" font-size="11" fill="#86efac" font-family="monospace">ISO 800 · 5600K · 180°</text>
</svg>
DECOY_EOF
  cat > "$d/assets/js/app.js" <<'DECOY_EOF'
(function () {
  "use strict";

  // 1. Mobile Navigation
  var navBtn = document.querySelector("[data-nav-toggle]");
  var navMenu = document.getElementById("primary-nav");
  if (navBtn && navMenu) {
    navBtn.addEventListener("click", function () {
      var expanded = navBtn.getAttribute("aria-expanded") === "true";
      navBtn.setAttribute("aria-expanded", String(!expanded));
      navMenu.classList.toggle("is-open", !expanded);
    });
    document.addEventListener("keydown", function (e) {
      if (e.key === "Escape" && navMenu.classList.contains("is-open")) {
        navBtn.setAttribute("aria-expanded", "false");
        navMenu.classList.remove("is-open");
        navBtn.focus();
      }
    });
  }

  // 2. Copy Buttons
  document.querySelectorAll("[data-copy-target]").forEach(function (btn) {
    btn.addEventListener("click", function () {
      var id = btn.getAttribute("data-copy-target");
      var el = document.getElementById(id);
      if (!el) return;
      var text = el.textContent.trim();
      var done = function () {
        var orig = btn.getAttribute("data-label") || btn.textContent;
        btn.setAttribute("data-label", orig);
        btn.textContent = "Copied";
        setTimeout(function () { btn.textContent = orig; }, 1800);
      };
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(text).then(done).catch(fallback);
      } else {
        fallback();
      }
      function fallback() {
        var ta = document.createElement("textarea");
        ta.value = text;
        ta.setAttribute("readonly", "");
        ta.style.position = "fixed";
        ta.style.opacity = "0";
        document.body.appendChild(ta);
        ta.select();
        try { document.execCommand("copy"); done(); } catch (err) {}
        document.body.removeChild(ta);
      }
    });
  });

  // 3. Search & Category Filter
  document.querySelectorAll("[data-filter-root]").forEach(function (root) {
    var input = root.querySelector("[data-filter-input]");
    var chips = root.querySelectorAll("[data-filter-cat]");
    var items = root.querySelectorAll("[data-filter-item]");
    var empty = root.querySelector("[data-filter-empty]");
    var countEl = root.querySelector("[data-filter-count]");
    var activeCat = "all";

    var apply = function () {
      var q = input ? input.value.trim().toLowerCase() : "";
      var visible = 0;
      items.forEach(function (item) {
        var cat = item.getAttribute("data-category") || "";
        var text = (item.getAttribute("data-search") || item.textContent || "").toLowerCase();
        var show = (activeCat === "all" || cat === activeCat) && (!q || text.indexOf(q) !== -1);
        item.hidden = !show;
        if (show) visible += 1;
      });
      if (empty) empty.hidden = visible > 0;
      if (countEl) countEl.textContent = String(visible);
    };
    if (input) input.addEventListener("input", apply);
    chips.forEach(function (chip) {
      chip.addEventListener("click", function () {
        chips.forEach(function (c) { c.setAttribute("aria-pressed", "false"); });
        chip.setAttribute("aria-pressed", "true");
        activeCat = chip.getAttribute("data-filter-cat") || "all";
        apply();
      });
    });
    apply();
  });

  // 4. Media Library Lightbox + Local Canvas Waveform/Luma Scope
  var modal = document.getElementById("plate-modal");
  if (modal) {
    var triggers = Array.prototype.slice.call(document.querySelectorAll("[data-inspect]"));
    var closeBtn = modal.querySelector("[data-modal-close]");
    var prevBtn = modal.querySelector("[data-modal-prev]");
    var nextBtn = modal.querySelector("[data-modal-next]");
    var titleEl = document.getElementById("modal-title");
    var imgEl = document.getElementById("modal-img");
    var codecEl = document.getElementById("modal-codec");
    var resEl = document.getElementById("modal-res");
    var sizeEl = document.getElementById("modal-size");
    var colorEl = document.getElementById("modal-color");
    var rateEl = document.getElementById("modal-rate");
    var shaEl = document.getElementById("modal-sha");
    var descEl = document.getElementById("modal-desc");
    var canvas = document.getElementById("modal-scope");
    var currentIndex = -1;
    var lastFocus = null;

    var drawScope = function (seed, isAudio) {
      if (!canvas || !canvas.getContext) return;
      var ctx = canvas.getContext("2d");
      var w = canvas.width;
      var h = canvas.height;
      ctx.fillStyle = "#090b0f";
      ctx.fillRect(0, 0, w, h);

      // Grid lines
      ctx.strokeStyle = "#1f2937";
      ctx.lineWidth = 1;
      for (var gy = 18; gy < h; gy += 18) {
        ctx.beginPath();
        ctx.moveTo(0, gy);
        ctx.lineTo(w, gy);
        ctx.stroke();
      }

      if (isAudio) {
        ctx.fillStyle = "#f0a53a";
        for (var x = 6; x < w - 6; x += 5) {
          var v = Math.abs(Math.sin(x * 0.045 + seed) * Math.cos(x * 0.017 + seed * 2));
          var barH = Math.max(4, v * (h - 14));
          ctx.fillRect(x, (h - barH) / 2, 3, barH);
        }
      } else {
        var colors = ["rgba(239,68,68,0.65)", "rgba(34,197,94,0.65)", "rgba(59,130,246,0.65)"];
        colors.forEach(function (col, idx) {
          ctx.strokeStyle = col;
          ctx.lineWidth = 1.6;
          ctx.beginPath();
          for (var px = 0; px <= w; px += 6) {
            var norm = px / w;
            var y = h * 0.52 + Math.sin(norm * 10 + seed + idx * 1.4) * 18 + Math.cos(norm * 23 + idx) * 8;
            if (px === 0) ctx.moveTo(px, y);
            else ctx.lineTo(px, y);
          }
          ctx.stroke();
        });
      }
    };

    var openIndex = function (idx) {
      if (idx < 0 || idx >= triggers.length) return;
      currentIndex = idx;
      var btn = triggers[idx];
      titleEl.textContent = btn.getAttribute("data-title") || "";
      imgEl.src = btn.getAttribute("data-img") || "";
      imgEl.alt = btn.getAttribute("data-alt") || "";
      codecEl.textContent = btn.getAttribute("data-codec") || "";
      resEl.textContent = btn.getAttribute("data-res") || "";
      sizeEl.textContent = btn.getAttribute("data-size") || "";
      colorEl.textContent = btn.getAttribute("data-color") || "";
      rateEl.textContent = btn.getAttribute("data-rate") || "";
      shaEl.textContent = btn.getAttribute("data-sha") || "";
      descEl.textContent = btn.getAttribute("data-desc") || "";
      drawScope(idx + 1, btn.getAttribute("data-kind") === "audio");
      modal.hidden = false;
      document.body.style.overflow = "hidden";
      if (closeBtn) closeBtn.focus();
    };

    var closeModal = function () {
      modal.hidden = true;
      document.body.style.overflow = "";
      if (lastFocus) lastFocus.focus();
    };

    triggers.forEach(function (btn, idx) {
      btn.addEventListener("click", function () {
        lastFocus = btn;
        openIndex(idx);
      });
    });

    if (closeBtn) closeBtn.addEventListener("click", closeModal);
    if (prevBtn) prevBtn.addEventListener("click", function () {
      openIndex((currentIndex - 1 + triggers.length) % triggers.length);
    });
    if (nextBtn) nextBtn.addEventListener("click", function () {
      openIndex((currentIndex + 1) % triggers.length);
    });

    modal.addEventListener("click", function (e) {
      if (e.target === modal) closeModal();
    });

    document.addEventListener("keydown", function (e) {
      if (modal.hidden) return;
      if (e.key === "Escape") closeModal();
      else if (e.key === "ArrowRight") openIndex((currentIndex + 1) % triggers.length);
      else if (e.key === "ArrowLeft") openIndex((currentIndex - 1 + triggers.length) % triggers.length);
    });
  }

  // 5. Storage & Transfer Calculator (specs.html)
  var codecSel = document.getElementById("calc-codec");
  var durRange = document.getElementById("calc-dur");
  var speedSel = document.getElementById("calc-link");
  if (codecSel && durRange && speedSel) {
    var updateCalc = function () {
      var mbpsCodec = parseFloat(codecSel.value) || 707;
      var mins = parseFloat(durRange.value) || 10;
      var linkMbps = parseFloat(speedSel.value) || 1000;
      var durLabel = document.getElementById("calc-dur-label");
      var bitrateOut = document.getElementById("calc-bitrate");
      var sizeOut = document.getElementById("calc-gb");
      var timeOut = document.getElementById("calc-eta");
      if (durLabel) durLabel.textContent = mins + " min";
      var totalGB = (mbpsCodec * mins * 60) / 8 / 1024;
      var effMbps = linkMbps * 0.92;
      var sec = (totalGB * 1024 * 8) / effMbps;
      var eta;
      if (sec < 60) eta = Math.round(sec) + " sec";
      else if (sec < 3600) eta = Math.floor(sec / 60) + " min " + Math.round(sec % 60) + " sec";
      else eta = Math.floor(sec / 3600) + " h " + Math.round((sec % 3600) / 60) + " min";
      if (bitrateOut) bitrateOut.textContent = mbpsCodec + " Mbps";
      if (sizeOut) sizeOut.textContent = totalGB.toFixed(2) + " GB";
      if (timeOut) timeOut.textContent = eta;
    };
    codecSel.addEventListener("change", updateCalc);
    durRange.addEventListener("input", updateCalc);
    speedSel.addEventListener("change", updateCalc);
    updateCalc();
  }
})();
DECOY_EOF
  cat > "$d/collections.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Curated Media Collections — KinoVault Archive</title>
  <meta name="description" content="Multi-gigabyte themed bundles of 4K ProRes aerials, night rain VFX plates, 32-bit EXR HDRI domes and uncompressed WAV Foley stems.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Skip to main content</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">KV</span>
        <span>
          KinoVault Archive
          <span class="brand-sub">4K/6K Masters · ACEScg · WAV</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Menu</button>
      <nav id="primary-nav" class="site-nav" aria-label="Primary navigation">
        <a href="/">Overview</a>
        <a href="/library.html">Media Library</a>
        <a href="/collections.html" aria-current="page">Collections</a>
        <a href="/specs.html">Color &amp; Specs</a>
        <a href="/license.html">License</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="panel">
      <span class="eyebrow">Multi-Gigabyte Studio Bundles</span>
      <h1>Themed Collections &amp; Archive Manifests</h1>
      <p class="lead">Instead of pulling individual clips, post-production teams pull complete production packs over persistent HTTP/2 sessions. Each pack includes matching camera metadata, color charts, and JSON manifests.</p>

      <div class="grid-2">
        <article class="panel" style="margin-bottom:0; background:var(--surface-alt);">
          <div class="mono" style="color:var(--accent); margin-bottom:6px;">PACK 01 · 48.2 GB · 14 CLIPS</div>
          <h2>Nordic Winter Aerials Vol. 2</h2>
          <p style="color:var(--ink-muted);">Overcast fjords, glacial valleys, and boreal dawn mist captured in 4K ProRes 4444 and 6K CinemaDNG RAW.</p>
          <details class="acc">
            <summary>Inspect pack contents &amp; sync command</summary>
            <div class="acc-body">
              <div class="code-block"><pre id="pack-cmd-1">curl -fL -C - -O https://kinovault.local/packs/nordic-winter-vol2.tar
sha256sum -c nordic-winter-vol2.sha256</pre></div>
              <div class="btn-row">
                <button type="button" class="btn btn-secondary btn-sm" data-copy-target="pack-cmd-1">Copy command</button>
                <a class="btn btn-primary btn-sm" href="/manifests/nordic-winter.json">Open Manifest JSON</a>
              </div>
            </div>
          </details>
        </article>

        <article class="panel" style="margin-bottom:0; background:var(--surface-alt);">
          <div class="mono" style="color:var(--accent); margin-bottom:6px;">PACK 02 · 62.6 GB · 11 CLIPS</div>
          <h2>Rain &amp; Neon Urban Night Plates</h2>
          <p style="color:var(--ink-muted);">High-ISO low-light city streets, wet asphalt reflections, and 120 fps industrial sparks mastered in ACEScg.</p>
          <details class="acc">
            <summary>Inspect pack contents &amp; sync command</summary>
            <div class="acc-body">
              <div class="code-block"><pre id="pack-cmd-2">curl -fL -C - -O https://kinovault.local/packs/rain-neon-plates.tar
sha256sum -c rain-neon-plates.sha256</pre></div>
              <div class="btn-row">
                <button type="button" class="btn btn-secondary btn-sm" data-copy-target="pack-cmd-2">Copy command</button>
                <a class="btn btn-primary btn-sm" href="/manifests/rain-plates.json">Open Manifest JSON</a>
              </div>
            </div>
          </details>
        </article>

        <article class="panel" style="margin-bottom:0; background:var(--surface-alt);">
          <div class="mono" style="color:var(--accent); margin-bottom:6px;">PACK 03 · 19.4 GB · 18 DOMES</div>
          <h2>32-bit EXR Studio &amp; Outdoor HDRIs</h2>
          <p style="color:var(--ink-muted);">12K–16K equirectangular lighting domes with 18–22 EV unclipped dynamic range for Blender, Houdini, and Arnold.</p>
          <details class="acc">
            <summary>Inspect pack contents &amp; sync command</summary>
            <div class="acc-body">
              <div class="code-block"><pre id="pack-cmd-3">curl -fL -C - -O https://kinovault.local/packs/hdri-domes-exr32.tar
sha256sum -c hdri-domes-exr32.sha256</pre></div>
              <div class="btn-row">
                <button type="button" class="btn btn-secondary btn-sm" data-copy-target="pack-cmd-3">Copy command</button>
                <a class="btn btn-primary btn-sm" href="/manifests/hdri-domes.json">Open Manifest JSON</a>
              </div>
            </div>
          </details>
        </article>

        <article class="panel" style="margin-bottom:0; background:var(--surface-alt);">
          <div class="mono" style="color:var(--accent); margin-bottom:6px;">PACK 04 · 14.8 GB · 28 STEMS</div>
          <h2>Uncompressed Foley &amp; Ambisonic WAV</h2>
          <p style="color:var(--ink-muted);">96 kHz / 24-bit first-order ambisonic room tones and 192 kHz / 32-bit float field recordings with BWF timecode.</p>
          <details class="acc">
            <summary>Inspect pack contents &amp; sync command</summary>
            <div class="acc-body">
              <div class="code-block"><pre id="pack-cmd-4">curl -fL -C - -O https://kinovault.local/packs/foley-ambisonic-wav.tar
sha256sum -c foley-ambisonic-wav.sha256</pre></div>
              <div class="btn-row">
                <button type="button" class="btn btn-secondary btn-sm" data-copy-target="pack-cmd-4">Copy command</button>
                <a class="btn btn-primary btn-sm" href="/manifests/foley-stems.json">Open Manifest JSON</a>
              </div>
            </div>
          </details>
        </article>
      </div>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 KinoVault Archive · Independent Open Post-Production Library</div>
      <div class="footer-links">
        <a href="/">Overview</a>
        <a href="/library.html">Library</a>
        <a href="/specs.html">Specs</a>
        <a href="/license.html">License</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
  cat > "$d/favicon.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32">
  <rect width="32" height="32" rx="7" fill="#151a22"/>
  <rect x="4" y="7" width="24" height="18" rx="2.5" fill="none" stroke="#f0a53a" stroke-width="2.2"/>
  <polygon points="13,12 21,16 13,20" fill="#f0a53a"/>
</svg>
DECOY_EOF
  cat > "$d/index.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>KinoVault Archive — 4K/6K ProRes Stock Footage, HDRI &amp; Cinema Audio</title>
  <meta name="description" content="Independent post-production media archive delivering uncompressed 4K ProRes, 6K RAW VFX plates, 32-bit EXR HDRI domes and 96kHz Foley audio stems.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Skip to main content</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">KV</span>
        <span>
          KinoVault Archive
          <span class="brand-sub">4K/6K Masters · ACEScg · WAV</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Menu</button>
      <nav id="primary-nav" class="site-nav" aria-label="Primary navigation">
        <a href="/" aria-current="page">Overview</a>
        <a href="/library.html">Media Library</a>
        <a href="/collections.html">Collections</a>
        <a href="/specs.html">Color &amp; Specs</a>
        <a href="/license.html">License</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="hero">
      <div>
        <span class="eyebrow">Post-Production Asset Node · Direct HTTPS</span>
        <h1>Uncompressed 4K/6K Cinema Plates, HDRI Domes &amp; Ambisonic Stems</h1>
        <p class="lead">KinoVault is an independent open-access vault for colorists, VFX compositors, and indie filmmakers. Multi-gigabyte ProRes 4444 XQ masters, CinemaDNG sequences, and 32-bit EXR lighting domes are served straight from high-throughput NVMe storage with zero re-encoding.</p>
        <div class="btn-row">
          <a class="btn btn-primary" href="/library.html">Browse Media Library</a>
          <a class="btn btn-secondary" href="/specs.html">Bitrate Calculator</a>
        </div>
      </div>
      <div class="hero-frame">
        <img src="/assets/img/hero-cinema.svg" alt="Anamorphic 4K cinema viewfinder frame showing ProRes 4444 XQ 1.65 Gbps ACEScg master telemetry" width="560" height="315">
      </div>
    </section>

    <section class="metrics" aria-label="Archive statistics">
      <div class="metric-card">
        <div class="metric-label">Master Vault Size</div>
        <div class="metric-value">38.6 TB</div>
        <div class="metric-note">ProRes 4444, RAW &amp; EXR</div>
      </div>
      <div class="metric-card">
        <div class="metric-label">Daily Media Egress</div>
        <div class="metric-value">18.4 TB</div>
        <div class="metric-note">Direct studio &amp; VFX pulls</div>
      </div>
      <div class="metric-card">
        <div class="metric-label">Curated Plates</div>
        <div class="metric-value">420+</div>
        <div class="metric-note">24 / 60 / 120 fps masters</div>
      </div>
      <div class="metric-card">
        <div class="metric-label">Color Pipeline</div>
        <div class="metric-value">ACEScg</div>
        <div class="metric-note">12-bit Log &amp; 32-bit float</div>
      </div>
    </section>

    <section class="panel" aria-labelledby="featured-heading">
      <div class="panel-head">
        <div>
          <h2 id="featured-heading" style="margin:0;">Featured Studio Plates</h2>
          <p class="lead" style="margin:4px 0 0; font-size:0.92rem;">Inspect full color-space metadata, SHA-256 hashes, and RGB/audio scopes inside the Media Library.</p>
        </div>
        <a class="btn btn-secondary btn-sm" href="/library.html">Open full gallery →</a>
      </div>

      <div class="grid-3">
        <article class="media-card">
          <div class="media-thumb">
            <img src="/assets/img/clip-nordic.svg" alt="Nordic fjord winter aerial ridge shot" width="480" height="270">
            <span class="media-tag">4K PRORES 4444</span>
            <span class="media-size">7.4 GB</span>
          </div>
          <div class="media-body">
            <h3>Nordic Fjord Ridge Push</h3>
            <div class="media-meta">4096×2160 · 24 fps · ARRI LogC3 · 34s</div>
            <p style="margin:0; font-size:0.9rem; color:var(--ink-muted);">Stabilized aerial tracking pass over overcast granite fjords for matte painting and grading tests.</p>
            <div class="media-actions">
              <a class="btn btn-secondary btn-sm" href="/library.html">Inspect in Library</a>
            </div>
          </div>
        </article>

        <article class="media-card">
          <div class="media-thumb">
            <img src="/assets/img/clip-rain.svg" alt="Wet asphalt neon reflections at night in rain" width="480" height="270">
            <span class="media-tag">6K RAW DNG</span>
            <span class="media-size">21.4 GB</span>
          </div>
          <div class="media-body">
            <h3>Wet Asphalt Neon Dolly</h3>
            <div class="media-meta">6144×3160 · 24 fps · 12-bit RAW · 42s</div>
            <p style="margin:0; font-size:0.9rem; color:var(--ink-muted);">High-contrast sodium and neon street reflections captured in rain for cleanup and tracking practice.</p>
            <div class="media-actions">
              <a class="btn btn-secondary btn-sm" href="/library.html">Inspect in Library</a>
            </div>
          </div>
        </article>

        <article class="media-card">
          <div class="media-thumb">
            <img src="/assets/img/clip-studio-hdri.svg" alt="32-bit EXR studio cyclorama equirectangular HDRI dome" width="480" height="270">
            <span class="media-tag">16K EXR HDRI</span>
            <span class="media-size">2.4 GB</span>
          </div>
          <div class="media-body">
            <h3>Studio Cyclorama Softboxes</h3>
            <div class="media-meta">16384×8192 · 32-bit Float · 18 EV</div>
            <p style="margin:0; font-size:0.9rem; color:var(--ink-muted);">Neutral twin-softbox lighting dome calibrated with a ColorChecker chart for CGI look-dev.</p>
            <div class="media-actions">
              <a class="btn btn-secondary btn-sm" href="/library.html">Inspect in Library</a>
            </div>
          </div>
        </article>
      </div>
    </section>

    <section class="grid-3" aria-label="Workflow principles">
      <article class="panel" style="margin-bottom:0;">
        <h3>No Proxy Compression</h3>
        <p style="margin:0; color:var(--ink-muted);">Every clip is archived in mezzanine or camera-native format (700–3,200 Mbps) so chroma keys and grain matching hold up in Nuke, Fusion, and Resolve.</p>
      </article>
      <article class="panel" style="margin-bottom:0;">
        <h3>Verified Checksums</h3>
        <p style="margin:0; color:var(--ink-muted);">Multi-gigabyte bundles ship with JSON manifests and SHA-256 digests to ensure bit-exact transfers across high-bandwidth studio pipelines.</p>
      </article>
      <article class="panel" style="margin-bottom:0;">
        <h3>Clear CC0 Licensing</h3>
        <p style="margin:0; color:var(--ink-muted);">No paywalls, accounts, or DRM watermarks. Use plates freely in indie films, commercial reels, and color-science research. See <a href="/license.html">License terms</a>.</p>
      </article>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 KinoVault Archive · Independent Open Post-Production Library</div>
      <div class="footer-links">
        <a href="/library.html">Library</a>
        <a href="/collections.html">Collections</a>
        <a href="/specs.html">Specs</a>
        <a href="/license.html">License</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
  cat > "$d/library.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Media Library — KinoVault Archive</title>
  <meta name="description" content="Searchable gallery of 4K ProRes, 6K CinemaDNG RAW plates, 32-bit EXR HDRI domes and 96kHz/192kHz WAV audio stems with interactive plate inspector.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Skip to main content</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">KV</span>
        <span>
          KinoVault Archive
          <span class="brand-sub">4K/6K Masters · ACEScg · WAV</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Menu</button>
      <nav id="primary-nav" class="site-nav" aria-label="Primary navigation">
        <a href="/">Overview</a>
        <a href="/library.html" aria-current="page">Media Library</a>
        <a href="/collections.html">Collections</a>
        <a href="/specs.html">Color &amp; Specs</a>
        <a href="/license.html">License</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="panel" data-filter-root>
      <span class="eyebrow">Interactive Plate Gallery &amp; Scope Inspector</span>
      <h1>Master Media Library</h1>
      <p class="lead">Filter by format or search by subject, frame rate, or color space. Click <strong>Inspect Plate</strong> on any card to open the keyboard-accessible lightbox with full technical specs and waveform/RGB scope.</p>

      <div class="toolbar">
        <label class="skip-link" for="lib-search">Search media library</label>
        <input id="lib-search" class="search-input" type="search" placeholder="Search: ProRes, 6K RAW, HDRI, 120fps, rain, fjord, ambisonic..." data-filter-input>
        <div class="filter-group" role="group" aria-label="Format filter">
          <button type="button" class="chip" data-filter-cat="all" aria-pressed="true">All (<span data-filter-count>9</span>)</button>
          <button type="button" class="chip" data-filter-cat="4k" aria-pressed="false">4K ProRes</button>
          <button type="button" class="chip" data-filter-cat="6k" aria-pressed="false">6K RAW</button>
          <button type="button" class="chip" data-filter-cat="hdri" aria-pressed="false">32-bit HDRI</button>
          <button type="button" class="chip" data-filter-cat="audio" aria-pressed="false">WAV Audio</button>
        </div>
      </div>

      <div class="grid-3">
        <article class="media-card" data-filter-item data-category="4k" data-search="nordic fjord winter aerial prores 4444 4k 24fps logc3">
          <div class="media-thumb">
            <img src="/assets/img/clip-nordic.svg" alt="Nordic fjord winter aerial" width="480" height="270">
            <span class="media-tag">4K PRORES 4444</span>
            <span class="media-size">7.4 GB</span>
          </div>
          <div class="media-body">
            <h3>Nordic Fjord Ridge Push</h3>
            <div class="media-meta">KV-0101 · 4096×2160 · 24 fps · 34s</div>
            <div class="media-actions">
              <button type="button" class="btn btn-primary btn-sm" data-inspect
                data-kind="video"
                data-title="KV-0101 — Nordic Fjord Ridge Push"
                data-img="/assets/img/clip-nordic.svg"
                data-alt="Nordic fjord winter aerial plate"
                data-codec="Apple ProRes 4444"
                data-res="4096×2160 · 24.000 fps"
                data-size="7.42 GB (34s)"
                data-color="ARRI LogC3 / Wide Gamut"
                data-rate="1,650 Mbps"
                data-sha="9f82c1d4a7e3b052...14e8"
                data-desc="Gimbal-stabilized push over overcast granite peaks. Clean atmospheric depth suitable for sky replacement and matte extensions.">Inspect Plate</button>
              <a class="btn btn-secondary btn-sm" href="/manifests/nordic-winter.json">JSON</a>
            </div>
          </div>
        </article>

        <article class="media-card" data-filter-item data-category="6k" data-search="rain neon urban night wet asphalt dolly 6k raw dng">
          <div class="media-thumb">
            <img src="/assets/img/clip-rain.svg" alt="Wet asphalt neon reflections in rain" width="480" height="270">
            <span class="media-tag">6K RAW DNG</span>
            <span class="media-size">21.4 GB</span>
          </div>
          <div class="media-body">
            <h3>Wet Asphalt Neon Dolly</h3>
            <div class="media-meta">KV-0201 · 6144×3160 · 24 fps · 42s</div>
            <div class="media-actions">
              <button type="button" class="btn btn-primary btn-sm" data-inspect
                data-kind="video"
                data-title="KV-0201 — Wet Asphalt Neon Dolly"
                data-img="/assets/img/clip-rain.svg"
                data-alt="Rain and neon night street plate"
                data-codec="CinemaDNG 12-bit RAW"
                data-res="6144×3160 · 24.000 fps"
                data-size="21.40 GB (42s)"
                data-color="Linear ACEScg (Debayered)"
                data-rate="3,840 Mbps"
                data-sha="4c7a0b91e28d6f30...88c2"
                data-desc="Low-angle street dolly pass in steady rain with specular neon signage reflections and natural bokeh.">Inspect Plate</button>
              <a class="btn btn-secondary btn-sm" href="/manifests/rain-plates.json">JSON</a>
            </div>
          </div>
        </article>

        <article class="media-card" data-filter-item data-category="6k" data-search="coastal fog cliffs ocean waves 6k raw 60fps">
          <div class="media-thumb">
            <img src="/assets/img/clip-coastal.svg" alt="Coastal fog cliffs and ocean waves" width="480" height="270">
            <span class="media-tag">6K RAW 60FPS</span>
            <span class="media-size">18.9 GB</span>
          </div>
          <div class="media-body">
            <h3>North Sea Basalt Cliffs</h3>
            <div class="media-meta">KV-0204 · 6144×3160 · 60 fps · 26s</div>
            <div class="media-actions">
              <button type="button" class="btn btn-primary btn-sm" data-inspect
                data-kind="video"
                data-title="KV-0204 — North Sea Basalt Cliffs"
                data-img="/assets/img/clip-coastal.svg"
                data-alt="Coastal fog cliffs over dark water"
                data-codec="CinemaDNG 12-bit RAW"
                data-res="6144×3160 · 59.94 fps"
                data-size="18.90 GB (26s)"
                data-color="REDWideGamutRGB / Log3G10"
                data-rate="5,420 Mbps"
                data-sha="a1d3e8f027c4b591...72fa"
                data-desc="High frame-rate tripod lock-off of ocean swell rolling past basalt sea stacks in rolling coastal mist.">Inspect Plate</button>
              <a class="btn btn-secondary btn-sm" href="/manifests/nordic-winter.json">JSON</a>
            </div>
          </div>
        </article>

        <article class="media-card" data-filter-item data-category="hdri" data-search="studio cyclorama softbox hdri exr 32-bit 16k lighting">
          <div class="media-thumb">
            <img src="/assets/img/clip-studio-hdri.svg" alt="Studio cyclorama equirectangular HDRI dome" width="480" height="270">
            <span class="media-tag">16K EXR HDRI</span>
            <span class="media-size">2.4 GB</span>
          </div>
          <div class="media-body">
            <h3>Studio Cyclorama Softboxes</h3>
            <div class="media-meta">KV-0301 · 16384×8192 · 32-bit EXR</div>
            <div class="media-actions">
              <button type="button" class="btn btn-primary btn-sm" data-inspect
                data-kind="hdri"
                data-title="KV-0301 — Studio Cyclorama Softboxes"
                data-img="/assets/img/clip-studio-hdri.svg"
                data-alt="Equirectangular 16K studio HDRI dome"
                data-codec="OpenEXR 32-bit Float (PIZ)"
                data-res="16384×8192 Equirectangular"
                data-size="2.41 GB (9-stop bracket)"
                data-color="Linear sRGB / ACEScg"
                data-rate="18 EV Dynamic Range"
                data-sha="e7b49c102f83a6d5...09b1"
                data-desc="Twin-softbox neutral gray cyclorama captured with 9-bracket nodal pan for reflections and product shading.">Inspect Plate</button>
              <a class="btn btn-secondary btn-sm" href="/manifests/hdri-domes.json">JSON</a>
            </div>
          </div>
        </article>

        <article class="media-card" data-filter-item data-category="4k" data-search="pine forest dawn mist sunlight 4k prores 422hq">
          <div class="media-thumb">
            <img src="/assets/img/clip-forest.svg" alt="Pine forest dawn mist backlit sun" width="480" height="270">
            <span class="media-tag">4K PRORES 422HQ</span>
            <span class="media-size">4.8 GB</span>
          </div>
          <div class="media-body">
            <h3>Boreal Pine Dawn Mist</h3>
            <div class="media-meta">KV-0108 · 3840×2160 · 24 fps · 52s</div>
            <div class="media-actions">
              <button type="button" class="btn btn-primary btn-sm" data-inspect
                data-kind="video"
                data-title="KV-0108 — Boreal Pine Dawn Mist"
                data-img="/assets/img/clip-forest.svg"
                data-alt="Backlit pine forest at sunrise with valley mist"
                data-codec="Apple ProRes 422 HQ"
                data-res="3840×2160 · 24.000 fps"
                data-size="4.85 GB (52s)"
                data-color="S-Gamut3.Cine / S-Log3"
                data-rate="754 Mbps"
                data-sha="3b6e2f90d14c8a72...45ef"
                data-desc="Warm golden-hour shafts piercing pine silhouettes with slow ground fog drift. Ideal for LUT stress testing.">Inspect Plate</button>
              <a class="btn btn-secondary btn-sm" href="/manifests/nordic-winter.json">JSON</a>
            </div>
          </div>
        </article>

        <article class="media-card" data-filter-item data-category="4k" data-search="industrial foundry sparks 120fps slow motion 4k prores">
          <div class="media-thumb">
            <img src="/assets/img/clip-foundry.svg" alt="Industrial foundry molten sparks 120fps" width="480" height="270">
            <span class="media-tag">4K 120FPS XQ</span>
            <span class="media-size">12.6 GB</span>
          </div>
          <div class="media-body">
            <h3>Foundry Sparks High-Speed</h3>
            <div class="media-meta">KV-0209 · 4096×2160 · 120 fps · 14s</div>
            <div class="media-actions">
              <button type="button" class="btn btn-primary btn-sm" data-inspect
                data-kind="video"
                data-title="KV-0209 — Foundry Sparks High-Speed"
                data-img="/assets/img/clip-foundry.svg"
                data-alt="High-speed sparks inside industrial foundry"
                data-codec="Apple ProRes 4444 XQ"
                data-res="4096×2160 · 120.00 fps"
                data-size="12.60 GB (14s)"
                data-color="ARRI LogC4 / ACEScg"
                data-rate="6,900 Mbps (burst)"
                data-sha="7c19e4b8a502d3f6...c19a"
                data-desc="5× slow-motion molten spark burst against dark matte steel for additive blending and VFX particle comps.">Inspect Plate</button>
              <a class="btn btn-secondary btn-sm" href="/manifests/rain-plates.json">JSON</a>
            </div>
          </div>
        </article>

        <article class="media-card" data-filter-item data-category="hdri" data-search="desert dusk sun hdri dome 12k 32-bit exr outdoor">
          <div class="media-thumb">
            <img src="/assets/img/clip-desert-hdri.svg" alt="Desert dusk unclipped sun 12K HDRI dome" width="480" height="270">
            <span class="media-tag">12K EXR HDRI</span>
            <span class="media-size">1.8 GB</span>
          </div>
          <div class="media-body">
            <h3>Desert Dusk Unclipped Sun</h3>
            <div class="media-meta">KV-0302 · 12288×6144 · 22 EV</div>
            <div class="media-actions">
              <button type="button" class="btn btn-primary btn-sm" data-inspect
                data-kind="hdri"
                data-title="KV-0302 — Desert Dusk Unclipped Sun"
                data-img="/assets/img/clip-desert-hdri.svg"
                data-alt="Desert horizon dusk 12K HDRI dome"
                data-codec="OpenEXR 32-bit Float (ZIP)"
                data-res="12288×6144 Equirectangular"
                data-size="1.82 GB (13-stop bracket)"
                data-color="Linear ACEScg"
                data-rate="22 EV Unclipped Sun"
                data-sha="c05f8a21b93e7d44...3d10"
                data-desc="ND-filtered solar disc capture preserving hard directional shadows at golden hour without highlight clipping.">Inspect Plate</button>
              <a class="btn btn-secondary btn-sm" href="/manifests/hdri-domes.json">JSON</a>
            </div>
          </div>
        </article>

        <article class="media-card" data-filter-item data-category="audio" data-search="subway station ambience wav 96khz 24-bit ambisonic audio foley">
          <div class="media-thumb">
            <img src="/assets/img/clip-subway-audio.svg" alt="Subway station ambience 96kHz WAV waveform" width="480" height="270">
            <span class="media-tag">96KHZ WAV FOA</span>
            <span class="media-size">1.9 GB</span>
          </div>
          <div class="media-body">
            <h3>Subway Platform Ambisonic</h3>
            <div class="media-meta">KV-0401 · 96 kHz / 24-bit · 5m 10s</div>
            <div class="media-actions">
              <button type="button" class="btn btn-primary btn-sm" data-inspect
                data-kind="audio"
                data-title="KV-0401 — Subway Platform Ambisonic"
                data-img="/assets/img/clip-subway-audio.svg"
                data-alt="Subway platform quad ambisonic audio waveform"
                data-codec="Broadcast WAV PCM (4-ch FOA)"
                data-res="96 kHz · 24-bit · AmbiX"
                data-size="1.90 GB (310s)"
                data-color="BWF Timecode Metadata"
                data-rate="9.2 Mbps"
                data-sha="2f94d8c3a61e5b07...67bc"
                data-desc="First-order ambisonic recording of distant rail rumble, ventilation hum, and tunnel air pressure shifts.">Inspect Plate</button>
              <a class="btn btn-secondary btn-sm" href="/manifests/foley-stems.json">JSON</a>
            </div>
          </div>
        </article>

        <article class="media-card" data-filter-item data-category="audio" data-search="north atlantic surf ocean waves 192khz 32-bit wav audio">
          <div class="media-thumb">
            <img src="/assets/img/clip-ocean-audio.svg" alt="North Atlantic surf 192kHz stereo WAV waveform" width="480" height="270">
            <span class="media-tag">192KHZ 32-BIT</span>
            <span class="media-size">2.8 GB</span>
          </div>
          <div class="media-body">
            <h3>North Atlantic Surf ORTF</h3>
            <div class="media-meta">KV-0402 · 192 kHz / 32-bit · 7m 00s</div>
            <div class="media-actions">
              <button type="button" class="btn btn-primary btn-sm" data-inspect
                data-kind="audio"
                data-title="KV-0402 — North Atlantic Surf ORTF"
                data-img="/assets/img/clip-ocean-audio.svg"
                data-alt="North Atlantic ocean surf 192kHz waveform"
                data-codec="WAV 32-bit Float (Stereo ORTF)"
                data-res="192 kHz · 32-bit Float"
                data-size="2.80 GB (420s)"
                data-color="Ultrasonic Headroom (90 kHz)"
                data-rate="12.3 Mbps"
                data-sha="6a41b7e9d20f8c35...e204"
                data-desc="High-sample-rate shoreline surf recorded with Schoeps ORTF pair; pitches down 4× cleanly for sound design.">Inspect Plate</button>
              <a class="btn btn-secondary btn-sm" href="/manifests/foley-stems.json">JSON</a>
            </div>
          </div>
        </article>
      </div>

      <div class="empty-state" data-filter-empty hidden style="margin-top:16px;">No assets match your current search or filter. Reset to "All" to view the full library.</div>
    </section>
  </main>

  <!-- Accessible Lightbox Modal -->
  <div id="plate-modal" class="modal-backdrop" role="dialog" aria-modal="true" aria-labelledby="modal-title" hidden>
    <div class="modal-dialog">
      <div class="modal-head">
        <h2 id="modal-title" style="margin:0; font-size:1.2rem;">Plate Inspector</h2>
        <div class="btn-row">
          <button type="button" class="btn btn-secondary btn-sm" data-modal-prev aria-label="Previous plate">← Prev</button>
          <button type="button" class="btn btn-secondary btn-sm" data-modal-next aria-label="Next plate">Next →</button>
          <button type="button" class="btn btn-primary btn-sm" data-modal-close>Close (Esc)</button>
        </div>
      </div>
      <div class="modal-media">
        <img id="modal-img" src="/assets/img/clip-nordic.svg" alt="">
        <canvas id="modal-scope" class="scope-canvas" width="800" height="74" aria-label="RGB parade or audio waveform scope"></canvas>
      </div>
      <div class="spec-list">
        <div class="spec-item"><span>Codec / Container</span><strong id="modal-codec"></strong></div>
        <div class="spec-item"><span>Resolution / Rate</span><strong id="modal-res"></strong></div>
        <div class="spec-item"><span>Master File Size</span><strong id="modal-size"></strong></div>
        <div class="spec-item"><span>Color / Metadata</span><strong id="modal-color"></strong></div>
        <div class="spec-item"><span>Bitrate / Range</span><strong id="modal-rate"></strong></div>
        <div class="spec-item"><span>SHA-256 Digest</span><strong id="modal-sha"></strong></div>
      </div>
      <p id="modal-desc" style="margin:0; color:var(--ink-muted); font-size:0.93rem;"></p>
    </div>
  </div>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 KinoVault Archive · Independent Open Post-Production Library</div>
      <div class="footer-links">
        <a href="/">Overview</a>
        <a href="/collections.html">Collections</a>
        <a href="/specs.html">Specs</a>
        <a href="/license.html">License</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
  cat > "$d/license.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Licensing &amp; FAQ — KinoVault Archive</title>
  <meta name="description" content="CC0 and open studio licensing terms, commercial rights matrix, and frequently asked questions about KinoVault Archive.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Skip to main content</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">KV</span>
        <span>
          KinoVault Archive
          <span class="brand-sub">4K/6K Masters · ACEScg · WAV</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Menu</button>
      <nav id="primary-nav" class="site-nav" aria-label="Primary navigation">
        <a href="/">Overview</a>
        <a href="/library.html">Media Library</a>
        <a href="/collections.html">Collections</a>
        <a href="/specs.html">Color &amp; Specs</a>
        <a href="/license.html" aria-current="page">License</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="panel">
      <span class="eyebrow">Open Creative Commons CC0-1.0</span>
      <h1>Licensing &amp; Usage Guidelines</h1>
      <p class="lead">All footage plates, 32-bit HDRI domes, and WAV audio stems published in KinoVault Archive are dedicated under CC0 1.0 Universal so independent artists and studios can work without legal friction.</p>

      <div class="grid-2">
        <div class="panel" style="margin-bottom:0; background:var(--surface-alt);">
          <h2 style="color:var(--ok-ink);">Permitted Uses</h2>
          <ul style="padding-left:20px; margin:0; color:var(--ink-muted);">
            <li>Commercial feature films, documentaries, music videos, and advertisements.</li>
            <li>VFX showreels, color-grading portfolios, and look-dev lighting tests.</li>
            <li>Open-source 3D projects, game engines, and academic computer-vision benchmarks.</li>
            <li>Unrestricted editing, re-timing, color transforms, and redistribution inside finished works.</li>
          </ul>
        </div>
        <div class="panel" style="margin-bottom:0; background:var(--surface-alt);">
          <h2 style="color:var(--accent);">Archive Integrity Notes</h2>
          <ul style="padding-left:20px; margin:0; color:var(--ink-muted);">
            <li>Do not re-package unmodified master packs for sale as standalone stock bundles.</li>
            <li>Attribution ("KinoVault Archive") is never required, though appreciated in film credits.</li>
            <li>All clips are model- and property-cleared at the time of capture; no identifiable faces appear in plates.</li>
          </ul>
        </div>
      </div>
    </section>

    <section class="panel" aria-labelledby="faq-title">
      <h2 id="faq-title">Frequently Asked Questions</h2>
      <details class="acc">
        <summary>Why are files distributed over raw HTTPS instead of a streaming player?</summary>
        <div class="acc-body">Web video players re-compress footage to 8-bit H.264/VP9, destroying log curves, 12-bit color depth, and EXR float precision. Direct HTTPS delivery preserves bit-exact mezzanine files for NLE and compositing tools.</div>
      </details>
      <details class="acc">
        <summary>Which software supports ACEScg and OpenEXR HDRI files out of the box?</summary>
        <div class="acc-body">DaVinci Resolve, Foundry Nuke, Blender 4.x, SideFX Houdini, Cinema 4D, and Unreal Engine natively read 32-bit OpenEXR domes and ACEScg color transforms.</div>
      </details>
      <details class="acc">
        <summary>How can I verify that a 20 GB download finished without corruption?</summary>
        <div class="acc-body">Each collection publishes a JSON manifest and SHA-256 digest. Run <code>sha256sum -c</code> on Linux/macOS or <code>Get-FileHash -Algorithm SHA256</code> on Windows after downloading.</div>
      </details>
      <details class="acc">
        <summary>Are accounts or API tokens needed to access the archive?</summary>
        <div class="acc-body">No. KinoVault operates as a static, read-only public archive without user accounts, tracking cookies, or third-party scripts.</div>
      </details>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 KinoVault Archive · Independent Open Post-Production Library</div>
      <div class="footer-links">
        <a href="/">Overview</a>
        <a href="/library.html">Library</a>
        <a href="/collections.html">Collections</a>
        <a href="/specs.html">Specs</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
  cat > "$d/manifests/foley-stems.json" <<'DECOY_EOF'
{
  "pack": "Uncompressed Foley & Ambisonic Stems",
  "license": "CC0-1.0",
  "format": "WAV PCM 96kHz/24-bit & 192kHz/32-bit float",
  "total_size_gb": 14.8,
  "tracks": [
    { "id": "KV-0401", "file": "subway_platform_ambisonic_foa.wav", "duration_sec": 310, "size_gb": 1.9 },
    { "id": "KV-0402", "file": "north_atlantic_surf_ortf_192k.wav", "duration_sec": 420, "size_gb": 2.8 }
  ]
}
DECOY_EOF
  cat > "$d/manifests/hdri-domes.json" <<'DECOY_EOF'
{
  "pack": "32-bit EXR Studio & Outdoor HDRI Domes",
  "license": "CC0-1.0",
  "dynamic_range_ev": "18-22 EV",
  "total_size_gb": 19.4,
  "assets": [
    { "id": "KV-0301", "file": "studio_cyclorama_softbox_16k.exr", "size_gb": 2.4 },
    { "id": "KV-0302", "file": "desert_dusk_unclipped_12k.exr", "size_gb": 1.8 }
  ]
}
DECOY_EOF
  cat > "$d/manifests/nordic-winter.json" <<'DECOY_EOF'
{
  "pack": "Nordic Winter Aerials Vol. 2",
  "license": "CC0-1.0 / Indie Studio Open License",
  "color_space": "ARRI LogC3 / ACEScg",
  "total_size_gb": 48.2,
  "clips": [
    { "id": "KV-0101", "file": "fjord_ridge_push_4k_prores4444.mov", "duration_sec": 34, "size_gb": 7.4 },
    { "id": "KV-0102", "file": "glacier_mist_pan_6k_raw.dng.tar", "duration_sec": 28, "size_gb": 16.8 },
    { "id": "KV-0103", "file": "ice_shelf_overcast_4k_422hq.mov", "duration_sec": 45, "size_gb": 4.9 }
  ]
}
DECOY_EOF
  cat > "$d/manifests/rain-plates.json" <<'DECOY_EOF'
{
  "pack": "Rain & Neon Urban Night Plates",
  "license": "CC0-1.0 / Indie Studio Open License",
  "color_space": "ACEScg 16-bit EXR / ProRes 4444 XQ",
  "total_size_gb": 62.6,
  "clips": [
    { "id": "KV-0201", "file": "wet_asphalt_neon_dolly_4k.mov", "duration_sec": 42, "size_gb": 11.2 },
    { "id": "KV-0202", "file": "rain_window_bokeh_6k_raw.tar", "duration_sec": 36, "size_gb": 21.4 }
  ]
}
DECOY_EOF
  cat > "$d/robots.txt" <<DECOY_URL_EOF
User-agent: *
Allow: /
Sitemap: https://${host}/sitemap.xml
DECOY_URL_EOF
  cat > "$d/sitemap.xml" <<DECOY_URL_EOF
<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
  <url><loc>https://${host}/</loc><lastmod>2026-12-07</lastmod></url>
  <url><loc>https://${host}/library.html</loc><lastmod>2026-12-07</lastmod></url>
  <url><loc>https://${host}/collections.html</loc><lastmod>2026-12-07</lastmod></url>
  <url><loc>https://${host}/specs.html</loc><lastmod>2026-12-07</lastmod></url>
  <url><loc>https://${host}/license.html</loc><lastmod>2026-12-07</lastmod></url>
</urlset>
DECOY_URL_EOF
  cat > "$d/specs.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Color Pipeline &amp; Bitrate Specs — KinoVault Archive</title>
  <meta name="description" content="ACEScg color management standards, mezzanine codec comparison table, and interactive footage storage and transfer time calculator.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Skip to main content</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">KV</span>
        <span>
          KinoVault Archive
          <span class="brand-sub">4K/6K Masters · ACEScg · WAV</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Menu</button>
      <nav id="primary-nav" class="site-nav" aria-label="Primary navigation">
        <a href="/">Overview</a>
        <a href="/library.html">Media Library</a>
        <a href="/collections.html">Collections</a>
        <a href="/specs.html" aria-current="page">Color &amp; Specs</a>
        <a href="/license.html">License</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="panel">
      <span class="eyebrow">Post-Production Engineering</span>
      <h1>Codec Standards &amp; Color Pipeline</h1>
      <p class="lead">All KinoVault video plates are mastered without sub-sampled 8-bit delivery compression so VFX teams can pull clean keys, stabilize lenses, and grade in wide-gamut ACES workflows.</p>

      <div class="table-wrap">
        <table>
          <thead>
            <tr>
              <th>Format</th>
              <th>Chroma / Depth</th>
              <th>4K 24fps Bitrate</th>
              <th>10 Min Volume</th>
              <th>Primary Use Case</th>
            </tr>
          </thead>
          <tbody>
            <tr>
              <td><strong>Apple ProRes 422 HQ</strong></td>
              <td class="mono">4:2:2 · 10-bit</td>
              <td class="mono">707 Mbps</td>
              <td class="mono">51.8 GB</td>
              <td>Editorial timelines &amp; broadcast color</td>
            </tr>
            <tr>
              <td><strong>Apple ProRes 4444</strong></td>
              <td class="mono">4:4:4 · 12-bit</td>
              <td class="mono">1,320 Mbps</td>
              <td class="mono">96.7 GB</td>
              <td>VFX compositing, keying &amp; alpha plates</td>
            </tr>
            <tr>
              <td><strong>Apple ProRes 4444 XQ</strong></td>
              <td class="mono">4:4:4 · 12-bit</td>
              <td class="mono">2,000 Mbps</td>
              <td class="mono">146.5 GB</td>
              <td>HDR wide-gamut &amp; log archival masters</td>
            </tr>
            <tr>
              <td><strong>CinemaDNG 6K RAW</strong></td>
              <td class="mono">Bayer · 12-bit</td>
              <td class="mono">3,840 Mbps</td>
              <td class="mono">281.3 GB</td>
              <td>Full debayer control &amp; camera-native plates</td>
            </tr>
            <tr>
              <td><strong>OpenEXR 32-bit Float</strong></td>
              <td class="mono">RGB · 32-bit</td>
              <td class="mono">1.8–2.4 GB / dome</td>
              <td class="mono">—</td>
              <td>CGI image-based lighting (18–22 EV)</td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>

    <section class="panel" aria-labelledby="calc-heading">
      <h2 id="calc-heading">Footage Volume &amp; Transfer Estimator</h2>
      <p style="margin-top:0; color:var(--ink-muted);">Calculate storage requirements and HTTPS pull time for uncompressed mastering codecs before starting a studio transfer.</p>

      <div class="calc-grid">
        <div class="field">
          <label for="calc-codec">Mastering Codec (4K / 6K)</label>
          <select id="calc-codec">
            <option value="707" selected>4K ProRes 422 HQ (707 Mbps)</option>
            <option value="1320">4K ProRes 4444 (1,320 Mbps)</option>
            <option value="2000">4K ProRes 4444 XQ (2,000 Mbps)</option>
            <option value="3840">6K CinemaDNG RAW (3,840 Mbps)</option>
            <option value="12">192 kHz / 32-bit Stereo WAV (12 Mbps)</option>
          </select>
        </div>

        <div class="field">
          <label for="calc-link">Studio Link Speed</label>
          <select id="calc-link">
            <option value="100">100 Mbps</option>
            <option value="500">500 Mbps</option>
            <option value="1000" selected>1 Gbps Fiber</option>
            <option value="2500">2.5 Gbps</option>
            <option value="10000">10 Gbps Studio Trunk</option>
          </select>
        </div>

        <div class="field" style="grid-column: 1 / -1;">
          <label for="calc-dur">Clip / Sequence Duration: <span id="calc-dur-label" class="mono">10 min</span></label>
          <input id="calc-dur" type="range" min="1" max="60" step="1" value="10">
        </div>
      </div>

      <div class="calc-result" aria-live="polite">
        <div>
          <span style="font-size:0.82rem; color:var(--ink-muted);">Codec Data Rate</span>
          <strong id="calc-bitrate">707 Mbps</strong>
        </div>
        <div>
          <span style="font-size:0.82rem; color:var(--ink-muted);">Disk Volume Needed</span>
          <strong id="calc-gb">51.78 GB</strong>
        </div>
        <div>
          <span style="font-size:0.82rem; color:var(--ink-muted);">Est. HTTPS Pull Time</span>
          <strong id="calc-eta">7 min 30 sec</strong>
        </div>
      </div>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 KinoVault Archive · Independent Open Post-Production Library</div>
      <div class="footer-links">
        <a href="/">Overview</a>
        <a href="/library.html">Library</a>
        <a href="/collections.html">Collections</a>
        <a href="/license.html">License</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
}

decoy_meteo() {
  local d="$1" host="${2:-example.com}"
  mkdir -p "$d/assets" "$d/assets/css" "$d/assets/img" "$d/assets/js" "$d/manifests"
  cat > "$d/404.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>404 — Раздел не найден — МетеоПоток</title>
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Перейти к основному содержимому</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">МП</span>
        <span>
          МетеоПоток
          <span class="brand-sub">Архив ДЗЗ · Радары · NetCDF4</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Меню</button>
      <nav id="primary-nav" class="site-nav" aria-label="Основная навигация">
        <a href="/">Обзор</a>
        <a href="/datasets.html">Каталог геоданных</a>
        <a href="/gallery.html">Галерея снимков</a>
        <a href="/stations.html">Станции</a>
        <a href="/methodology.html">Методика</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="panel" style="max-width:680px; margin:24px auto;">
      <span class="eyebrow">HTTP 404</span>
      <h1>Запрошенный тайл или страница не найдены</h1>
      <p class="lead">Возможно, оперативный радарный срез уже перенесён в суточный архив или указан неверный адрес. Воспользуйтесь каталогом геоданных или вернитесь на главную.</p>
      <div class="btn-row">
        <a class="btn btn-primary" href="/datasets.html">Каталог геоданных</a>
        <a class="btn btn-secondary" href="/">На главную</a>
      </div>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 МетеоПоток · Открытый архив ДЗЗ и климатических данных</div>
      <div class="footer-links">
        <a href="/">Обзор</a>
        <a href="/datasets.html">Геоданные</a>
        <a href="/stations.html">Станции</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
  cat > "$d/assets/css/style.css" <<'DECOY_EOF'
:root {
  --bg: #f3f6fa;
  --surface: #ffffff;
  --surface-alt: #eaf0f7;
  --ink: #0f2137;
  --ink-muted: #455970;
  --border: #cdd9e6;
  --accent: #1a56a0;
  --accent-hover: #13417a;
  --accent-soft: #e4effc;
  --teal: #13795b;
  --teal-soft: #dff5ed;
  --code-bg: #0f1b2d;
  --code-ink: #e2ecf8;
  --radius: 10px;
  --shadow: 0 2px 10px rgba(15, 33, 55, 0.06);
  --font-sans: system-ui, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
  --font-mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
}

*, *::before, *::after { box-sizing: border-box; }
html { font-size: 16px; scroll-behavior: smooth; }
@media (prefers-reduced-motion: reduce) {
  html { scroll-behavior: auto; }
  *, *::before, *::after { transition-duration: 0.01ms !important; animation-duration: 0.01ms !important; }
}

body {
  margin: 0;
  font-family: var(--font-sans);
  background: var(--bg);
  color: var(--ink);
  line-height: 1.6;
  min-height: 100vh;
  display: flex;
  flex-direction: column;
}

img { max-width: 100%; height: auto; display: block; }
a { color: var(--accent); text-underline-offset: 3px; }
a:hover { color: var(--accent-hover); }

:focus-visible {
  outline: 3px solid var(--accent);
  outline-offset: 2px;
  border-radius: 4px;
}

.skip-link {
  position: absolute;
  left: -9999px;
  top: 0;
  background: var(--ink);
  color: #fff;
  padding: 10px 16px;
  z-index: 1000;
  text-decoration: none;
  font-weight: 600;
}
.skip-link:focus { left: 12px; top: 12px; }

.container {
  width: 100%;
  max-width: 1140px;
  margin: 0 auto;
  padding: 0 20px;
}

/* Header */
.site-header {
  background: var(--surface);
  border-bottom: 1px solid var(--border);
  position: sticky;
  top: 0;
  z-index: 100;
}
.header-inner {
  display: flex;
  align-items: center;
  justify-content: space-between;
  min-height: 68px;
  gap: 16px;
}
.brand {
  display: inline-flex;
  align-items: center;
  gap: 10px;
  text-decoration: none;
  color: var(--ink);
  font-weight: 700;
  font-size: 1.06rem;
}
.brand-mark {
  width: 34px;
  height: 34px;
  border-radius: 8px;
  background: var(--accent);
  color: #fff;
  display: grid;
  place-items: center;
  font-family: var(--font-mono);
  font-weight: 700;
  font-size: 0.84rem;
  flex-shrink: 0;
}
.brand-sub {
  display: block;
  font-size: 0.72rem;
  font-weight: 500;
  color: var(--ink-muted);
}

.nav-toggle {
  display: none;
  background: var(--surface-alt);
  border: 1px solid var(--border);
  color: var(--ink);
  border-radius: 8px;
  padding: 8px 13px;
  font-size: 0.9rem;
  font-weight: 600;
  cursor: pointer;
}
.nav-toggle:hover { background: var(--border); }

.site-nav { display: flex; align-items: center; gap: 6px; }
.site-nav a {
  text-decoration: none;
  color: var(--ink-muted);
  font-weight: 500;
  font-size: 0.94rem;
  padding: 8px 12px;
  border-radius: 7px;
  transition: background 0.15s ease, color 0.15s ease;
}
.site-nav a:hover { background: var(--surface-alt); color: var(--ink); }
.site-nav a[aria-current="page"] {
  background: var(--accent-soft);
  color: var(--accent-hover);
  font-weight: 600;
}

main { flex: 1; padding: 32px 0 60px; }

.eyebrow {
  display: inline-block;
  font-family: var(--font-mono);
  font-size: 0.76rem;
  font-weight: 700;
  text-transform: uppercase;
  letter-spacing: 0.06em;
  color: var(--accent-hover);
  background: var(--accent-soft);
  padding: 4px 10px;
  border-radius: 999px;
  margin-bottom: 14px;
}
h1 {
  margin: 0 0 12px;
  font-size: clamp(1.7rem, 3vw, 2.35rem);
  line-height: 1.2;
  letter-spacing: -0.02em;
}
h2 { margin: 0 0 14px; font-size: 1.35rem; line-height: 1.3; }
h3 { margin: 0 0 8px; font-size: 1.06rem; line-height: 1.35; }
.lead { color: var(--ink-muted); font-size: 1.03rem; margin: 0 0 22px; }
.mono { font-family: var(--font-mono); font-size: 0.86rem; }

.btn-row { display: flex; flex-wrap: wrap; gap: 12px; }
.btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 8px;
  padding: 10px 18px;
  border-radius: 8px;
  font-weight: 600;
  font-size: 0.93rem;
  text-decoration: none;
  border: 1px solid transparent;
  cursor: pointer;
  font-family: inherit;
  transition: background 0.15s ease, border-color 0.15s ease;
}
.btn-primary { background: var(--accent); color: #fff; }
.btn-primary:hover { background: var(--accent-hover); color: #fff; }
.btn-secondary { background: var(--surface-alt); color: var(--ink); border-color: var(--border); }
.btn-secondary:hover { background: var(--border); color: var(--ink); }
.btn-sm { padding: 6px 12px; font-size: 0.84rem; }

.hero {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 34px;
  box-shadow: var(--shadow);
  display: grid;
  grid-template-columns: 1.25fr 0.95fr;
  gap: 28px;
  align-items: center;
  margin-bottom: 26px;
}
.hero-art {
  background: var(--surface-alt);
  border: 1px solid var(--border);
  border-radius: 8px;
  padding: 12px;
}

.metrics {
  display: grid;
  grid-template-columns: repeat(4, 1fr);
  gap: 16px;
  margin-bottom: 26px;
}
.metric-card {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 18px 20px;
  box-shadow: var(--shadow);
}
.metric-label { font-size: 0.82rem; color: var(--ink-muted); margin-bottom: 6px; }
.metric-value { font-family: var(--font-mono); font-size: 1.45rem; font-weight: 700; color: var(--ink); }
.metric-note { font-size: 0.78rem; color: var(--teal); margin-top: 4px; font-weight: 600; }

.panel {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 26px;
  box-shadow: var(--shadow);
  margin-bottom: 24px;
}
.panel-head {
  display: flex;
  flex-wrap: wrap;
  justify-content: space-between;
  align-items: center;
  gap: 12px;
  margin-bottom: 18px;
}

.grid-2 { display: grid; grid-template-columns: repeat(2, 1fr); gap: 20px; }
.grid-3 { display: grid; grid-template-columns: repeat(3, 1fr); gap: 18px; }

.card {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 20px;
  display: flex;
  flex-direction: column;
  gap: 10px;
}
.badge {
  display: inline-block;
  font-family: var(--font-mono);
  font-size: 0.75rem;
  font-weight: 600;
  padding: 2px 8px;
  border-radius: 6px;
  background: var(--surface-alt);
  color: var(--ink);
}
.badge-teal { background: var(--teal-soft); color: var(--teal); }

/* Map Canvas Panel */
.map-stage {
  border: 1px solid var(--border);
  border-radius: 8px;
  overflow: hidden;
  background: #0d1c2e;
}
.map-canvas { width: 100%; height: 290px; display: block; }
.map-legend {
  display: flex;
  flex-wrap: wrap;
  justify-content: space-between;
  align-items: center;
  gap: 12px;
  padding: 12px 16px;
  background: var(--surface-alt);
  border-top: 1px solid var(--border);
  font-size: 0.85rem;
}

/* Gallery cards */
.geo-card {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  overflow: hidden;
  display: flex;
  flex-direction: column;
}
.geo-thumb { background: #0d1c2e; aspect-ratio: 16 / 10; overflow: hidden; }
.geo-thumb img { width: 100%; height: 100%; object-fit: cover; }
.geo-body { padding: 16px; display: flex; flex-direction: column; gap: 8px; flex: 1; }

/* Search & Chips */
.toolbar { display: flex; flex-wrap: wrap; gap: 12px; align-items: center; margin-bottom: 18px; }
.search-input {
  flex: 1 1 240px;
  padding: 10px 14px;
  border: 1px solid var(--border);
  border-radius: 8px;
  font-size: 0.94rem;
  font-family: inherit;
  color: var(--ink);
  background: var(--surface);
}
.filter-group { display: flex; flex-wrap: wrap; gap: 6px; }
.chip {
  padding: 7px 13px;
  border-radius: 999px;
  border: 1px solid var(--border);
  background: var(--surface);
  color: var(--ink-muted);
  font-family: inherit;
  font-size: 0.84rem;
  font-weight: 600;
  cursor: pointer;
}
.chip:hover { background: var(--surface-alt); color: var(--ink); }
.chip[aria-pressed="true"] {
  background: var(--accent);
  border-color: var(--accent);
  color: #fff;
}

/* Tables */
.table-wrap { overflow-x: auto; }
table { width: 100%; border-collapse: collapse; font-size: 0.92rem; }
th, td { padding: 11px 12px; text-align: left; border-bottom: 1px solid var(--border); }
th {
  font-size: 0.78rem;
  text-transform: uppercase;
  letter-spacing: 0.04em;
  color: var(--ink-muted);
  background: var(--surface-alt);
}
.sort-btn {
  background: none;
  border: 0;
  padding: 0;
  font: inherit;
  text-transform: inherit;
  letter-spacing: inherit;
  color: var(--ink);
  cursor: pointer;
  font-weight: 700;
}
.sort-btn:hover { color: var(--accent); }
tr.is-selected td { background: var(--accent-soft); }

/* Code & Accordions */
.code-block {
  background: var(--code-bg);
  color: var(--code-ink);
  border-radius: 8px;
  padding: 12px 14px;
  font-family: var(--font-mono);
  font-size: 0.82rem;
  overflow-x: auto;
  margin: 10px 0;
}
.code-block pre { margin: 0; white-space: pre; }

details.acc {
  border: 1px solid var(--border);
  border-radius: 8px;
  background: var(--surface);
  margin-bottom: 10px;
}
details.acc summary {
  padding: 13px 16px;
  font-weight: 600;
  cursor: pointer;
  list-style: none;
  display: flex;
  justify-content: space-between;
  align-items: center;
  gap: 12px;
}
details.acc summary::-webkit-details-marker { display: none; }
details.acc summary::after {
  content: "+";
  font-family: var(--font-mono);
  font-size: 1.15rem;
  color: var(--accent);
}
details.acc[open] summary::after { content: "−"; }
details.acc .acc-body {
  padding: 12px 16px 16px;
  border-top: 1px solid var(--border);
  color: var(--ink-muted);
}

/* Calculator */
.calc-grid { display: grid; grid-template-columns: repeat(2, 1fr); gap: 16px; }
.field label { display: block; font-size: 0.86rem; font-weight: 600; margin-bottom: 6px; }
.field select, .field input[type="range"] {
  width: 100%;
  padding: 9px 12px;
  border: 1px solid var(--border);
  border-radius: 8px;
  font-family: inherit;
  font-size: 0.94rem;
  background: var(--surface);
  color: var(--ink);
}
.field input[type="range"] { border: 0; padding: 4px 0; }
.calc-result {
  background: var(--accent-soft);
  border: 1px solid var(--accent);
  border-radius: 8px;
  padding: 16px 20px;
  margin-top: 16px;
  display: flex;
  flex-wrap: wrap;
  gap: 26px;
}
.calc-result strong {
  display: block;
  font-family: var(--font-mono);
  font-size: 1.25rem;
  color: var(--accent-hover);
}

/* Lightbox Modal */
.modal-backdrop {
  position: fixed;
  inset: 0;
  background: rgba(10, 20, 34, 0.82);
  display: flex;
  align-items: center;
  justify-content: center;
  padding: 20px;
  z-index: 500;
}
.modal-backdrop[hidden] { display: none; }
.modal-dialog {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  max-width: 820px;
  width: 100%;
  max-height: 92vh;
  overflow-y: auto;
  padding: 22px;
}
.modal-head {
  display: flex;
  justify-content: space-between;
  align-items: center;
  gap: 12px;
  margin-bottom: 14px;
}
.modal-media {
  border: 1px solid var(--border);
  border-radius: 8px;
  overflow: hidden;
  background: #0d1c2e;
  margin-bottom: 14px;
}
.modal-media img { width: 100%; aspect-ratio: 16 / 10; object-fit: cover; }

.empty-state {
  padding: 24px;
  text-align: center;
  color: var(--ink-muted);
  border: 1px dashed var(--border);
  border-radius: 8px;
}

.site-footer {
  background: var(--surface);
  border-top: 1px solid var(--border);
  padding: 28px 0;
  font-size: 0.88rem;
  color: var(--ink-muted);
}
.footer-inner {
  display: flex;
  flex-wrap: wrap;
  justify-content: space-between;
  gap: 16px;
  align-items: center;
}
.footer-links { display: flex; flex-wrap: wrap; gap: 16px; }
.footer-links a { color: var(--ink-muted); text-decoration: none; }
.footer-links a:hover { color: var(--accent); text-decoration: underline; }

@media (max-width: 960px) {
  .hero { grid-template-columns: 1fr; padding: 26px; }
  .metrics { grid-template-columns: repeat(2, 1fr); }
  .grid-3 { grid-template-columns: repeat(2, 1fr); }
}
@media (max-width: 720px) {
  .nav-toggle { display: inline-flex; }
  .site-nav {
    display: none;
    position: absolute;
    top: 68px;
    left: 0;
    right: 0;
    background: var(--surface);
    border-bottom: 1px solid var(--border);
    flex-direction: column;
    align-items: stretch;
    padding: 12px 20px 18px;
    box-shadow: 0 8px 20px rgba(15, 33, 55, 0.1);
  }
  .site-nav.is-open { display: flex; }
  .site-nav a { padding: 11px 12px; }
  .grid-2, .grid-3, .calc-grid { grid-template-columns: 1fr; }
}
@media (max-width: 480px) {
  .metrics { grid-template-columns: 1fr; }
  .hero, .panel { padding: 18px; }
}
DECOY_EOF
  cat > "$d/assets/img/dem-relief.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 300" role="img" aria-label="Цифровая модель рельефа DEM с изолиниями высот">
  <rect width="480" height="300" fill="#1e293b"/>
  <path d="M0 245 Q120 185 240 215 T480 180 L480 300 L0 300 Z" fill="#15803d"/>
  <path d="M0 215 Q130 140 250 175 T480 135 L480 240 Q320 210 210 230 T0 245 Z" fill="#65a30d"/>
  <path d="M40 165 Q160 85 270 130 T460 95 L460 155 Q310 155 210 175 T40 200 Z" fill="#ca8a04"/>
  <path d="M110 118 Q185 52 265 92 T385 68 L360 112 Q260 118 190 128 Z" fill="#b45309"/>
  <path d="M155 86 Q190 48 228 74 Z" fill="#f8fafc"/>
  <text x="16" y="284" font-size="11" fill="#f8fafc" font-family="monospace">COPERNICUS DEM GLO-30 · GEOTIFF 32-BIT · 30 м</text>
</svg>
DECOY_EOF
  cat > "$d/assets/img/hero-orbit.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 460 270" role="img" aria-labelledby="orb-t">
  <title id="orb-t">Схема орбитального приёма спутниковых снимков и передачи тайлов GeoTIFF</title>
  <rect width="460" height="270" rx="8" fill="#0d1c2e"/>
  <!-- Earth arc -->
  <circle cx="230" cy="360" r="215" fill="#163252" stroke="#38bdf8" stroke-width="2"/>
  <path d="M90 198 Q180 164 265 182 T410 196" fill="none" stroke="#34d399" stroke-width="2" opacity="0.65"/>
  <!-- Orbit path -->
  <path d="M35 128 Q230 18 425 112" fill="none" stroke="#93c5fd" stroke-width="1.5" stroke-dasharray="5 5"/>
  <!-- Satellite -->
  <g transform="translate(212,56)">
    <rect x="-32" y="6" width="24" height="12" rx="2" fill="#38bdf8"/>
    <rect x="26" y="6" width="24" height="12" rx="2" fill="#38bdf8"/>
    <rect x="-8" y="2" width="34" height="20" rx="3" fill="#f8fafc"/>
    <circle cx="9" cy="12" r="4" fill="#1a56a0"/>
  </g>
  <!-- Downlink cone -->
  <polygon points="221,78 158,176 286,176" fill="#38bdf8" opacity="0.14"/>
  <line x1="221" y1="78" x2="221" y2="176" stroke="#34d399" stroke-width="1.5" stroke-dasharray="3 4"/>
  <!-- Ground antenna -->
  <path d="M210 188 L221 174 L232 188 Z" fill="#f8fafc"/>
  <text x="20" y="24" font-size="11" fill="#93c5fd" font-family="monospace">DOWNLINK L-BAND / X-BAND · 150 Мбит/с</text>
  <text x="20" y="254" font-size="11" fill="#cbd5e1" font-family="monospace">COG GeoTIFF · NetCDF4 · 10 м/пикс · 16.5 ТБ/сут</text>
</svg>
DECOY_EOF
  cat > "$d/assets/img/radar-precip.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 300" role="img" aria-label="Доплеровская радарная карта интенсивности осадков">
  <rect width="480" height="300" fill="#0b1726"/>
  <circle cx="240" cy="145" r="120" fill="none" stroke="#1e3a5f" stroke-width="1.5"/>
  <circle cx="240" cy="145" r="80" fill="none" stroke="#1e3a5f" stroke-width="1.5"/>
  <circle cx="240" cy="145" r="40" fill="none" stroke="#1e3a5f" stroke-width="1.5"/>
  <line x1="120" y1="145" x2="360" y2="145" stroke="#1e3a5f"/>
  <line x1="240" y1="25" x2="240" y2="265" stroke="#1e3a5f"/>
  <ellipse cx="205" cy="130" rx="54" ry="36" fill="#0ea5e9" opacity="0.55"/>
  <ellipse cx="212" cy="128" rx="32" ry="22" fill="#22c55e" opacity="0.72"/>
  <ellipse cx="216" cy="126" rx="14" ry="10" fill="#facc15" opacity="0.88"/>
  <ellipse cx="295" cy="168" rx="40" ry="24" fill="#0ea5e9" opacity="0.5"/>
  <text x="16" y="284" font-size="11" fill="#93c5fd" font-family="monospace">ДМРЛ-С КОМПОЗИТ · R=250 км · 12–48 dBZ</text>
</svg>
DECOY_EOF
  cat > "$d/assets/img/sat-ir.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 300" role="img" aria-label="Инфракрасный тепловой снимок облачного вихря">
  <rect width="480" height="300" fill="#101828"/>
  <circle cx="240" cy="145" r="115" fill="#1e3a8a" opacity="0.7"/>
  <circle cx="248" cy="140" r="82" fill="#0284c7" opacity="0.72"/>
  <circle cx="252" cy="136" r="52" fill="#38bdf8" opacity="0.75"/>
  <circle cx="255" cy="134" r="24" fill="#f8fafc" opacity="0.88"/>
  <path d="M120 170 Q180 75 290 88 Q365 112 340 195" fill="none" stroke="#e0f2fe" stroke-width="5" opacity="0.65" stroke-linecap="round"/>
  <text x="16" y="284" font-size="11" fill="#bae6fd" font-family="monospace">МЕТЕОР-М №2-3 · ИК 10.8 мкм · Т_обл −54 °C</text>
</svg>
DECOY_EOF
  cat > "$d/assets/img/sat-ndvi.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 300" role="img" aria-label="Индекс вегетации NDVI сельскохозяйственного сектора">
  <rect width="480" height="300" fill="#0f291e"/>
  <rect x="20" y="20" width="130" height="82" fill="#15803d"/>
  <rect x="162" y="20" width="145" height="82" fill="#22c55e"/>
  <rect x="319" y="20" width="140" height="82" fill="#84cc16"/>
  <rect x="20" y="114" width="190" height="74" fill="#166534"/>
  <rect x="222" y="114" width="110" height="74" fill="#eab308"/>
  <rect x="344" y="114" width="115" height="74" fill="#15803d"/>
  <rect x="20" y="200" width="140" height="60" fill="#4ade80"/>
  <rect x="172" y="200" width="160" height="60" fill="#16a34a"/>
  <rect x="344" y="200" width="115" height="60" fill="#f59e0b"/>
  <text x="16" y="286" font-size="11" fill="#dcfce7" font-family="monospace">NDVI (B08−B04)/(B08+B04) · АГРОСЕКТОР · 10 м</text>
</svg>
DECOY_EOF
  cat > "$d/assets/img/sat-rgb.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 300" role="img" aria-label="Спутниковый композит Sentinel-2 RGB">
  <rect width="480" height="300" fill="#133a5c"/>
  <path d="M0,90 Q110,60 210,120 T480,105 L480,300 L0,300 Z" fill="#2c5e3b"/>
  <path d="M80,300 Q150,210 245,195 T430,110 L460,130 Q340,215 260,230 T130,300 Z" fill="#1a56a0"/>
  <path d="M180,145 Q230,120 290,150 Q260,185 200,175 Z" fill="#4f7942"/>
  <ellipse cx="120" cy="88" rx="76" ry="22" fill="#f8fafc" opacity="0.55"/>
  <ellipse cx="360" cy="64" rx="88" ry="20" fill="#f8fafc" opacity="0.45"/>
  <text x="16" y="284" font-size="11" fill="#e2ecf8" font-family="monospace">SENTINEL-2 L2A · B04/B03/B02 RGB · 10 м/пикс</text>
</svg>
DECOY_EOF
  cat > "$d/assets/img/wind-isobars.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 300" role="img" aria-label="Синоптическая карта барических изобар и поля ветра">
  <rect width="480" height="300" fill="#0f2137"/>
  <ellipse cx="185" cy="145" rx="110" ry="74" fill="none" stroke="#38bdf8" stroke-width="1.8"/>
  <ellipse cx="185" cy="145" rx="74" ry="48" fill="none" stroke="#60a5fa" stroke-width="1.8"/>
  <ellipse cx="185" cy="145" rx="38" ry="24" fill="none" stroke="#93c5fd" stroke-width="1.8"/>
  <text x="185" y="150" text-anchor="middle" font-size="16" font-weight="700" fill="#38bdf8" font-family="monospace">L 986</text>
  <ellipse cx="365" cy="135" rx="85" ry="62" fill="none" stroke="#f59e0b" stroke-width="1.8"/>
  <ellipse cx="365" cy="135" rx="46" ry="34" fill="none" stroke="#fbbf24" stroke-width="1.8"/>
  <text x="365" y="140" text-anchor="middle" font-size="16" font-weight="700" fill="#fbbf24" font-family="monospace">H 1032</text>
  <text x="16" y="284" font-size="11" fill="#cbd5e1" font-family="monospace">РЕАНАЛИЗ ERA5 / GRIB2 · ИЗОБАРЫ 4 гПа · 0.25°</text>
</svg>
DECOY_EOF
  cat > "$d/assets/js/app.js" <<'DECOY_EOF'
(function () {
  "use strict";

  // 1. Mobile Navigation
  var navBtn = document.querySelector("[data-nav-toggle]");
  var navMenu = document.getElementById("primary-nav");
  if (navBtn && navMenu) {
    navBtn.addEventListener("click", function () {
      var expanded = navBtn.getAttribute("aria-expanded") === "true";
      navBtn.setAttribute("aria-expanded", String(!expanded));
      navMenu.classList.toggle("is-open", !expanded);
    });
    document.addEventListener("keydown", function (e) {
      if (e.key === "Escape" && navMenu.classList.contains("is-open")) {
        navBtn.setAttribute("aria-expanded", "false");
        navMenu.classList.remove("is-open");
        navBtn.focus();
      }
    });
  }

  // 2. Copy Buttons
  document.querySelectorAll("[data-copy-target]").forEach(function (btn) {
    btn.addEventListener("click", function () {
      var el = document.getElementById(btn.getAttribute("data-copy-target"));
      if (!el) return;
      var text = el.textContent.trim();
      var done = function () {
        var orig = btn.getAttribute("data-label") || btn.textContent;
        btn.setAttribute("data-label", orig);
        btn.textContent = "Скопировано";
        setTimeout(function () { btn.textContent = orig; }, 1800);
      };
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(text).then(done).catch(fallback);
      } else {
        fallback();
      }
      function fallback() {
        var ta = document.createElement("textarea");
        ta.value = text;
        ta.setAttribute("readonly", "");
        ta.style.position = "fixed";
        ta.style.opacity = "0";
        document.body.appendChild(ta);
        ta.select();
        try { document.execCommand("copy"); done(); } catch (err) {}
        document.body.removeChild(ta);
      }
    });
  });

  // 3. Interactive Multi-Layer Radar/Satellite Canvas Map (index.html)
  var mapCanvas = document.getElementById("meteo-map");
  if (mapCanvas && mapCanvas.getContext) {
    var ctx = mapCanvas.getContext("2d");
    var layerInfo = {
      radar: {
        title: "Радарный композит осадков (dBZ)",
        summary: "Охват 18 доплеровских радаров · шаг 10 мин · 12–48 dBZ",
        palette: ["rgba(56,189,248,0.55)", "rgba(34,197,94,0.65)", "rgba(250,204,21,0.72)"]
      },
      temp: {
        title: "Приземная температура воздуха (2 м, °C)",
        summary: "Сетка реанализа 0.1° · диапазон от −14 °C на севере до +4 °C на юге",
        palette: ["rgba(59,130,246,0.55)", "rgba(16,185,129,0.55)", "rgba(245,158,11,0.6)"]
      },
      wind: {
        title: "Поле ветра на уровне 10 м и изобары (гПа)",
        summary: "Порывы до 17 м/с в циклоническом секторе · шаг 3 ч",
        palette: ["rgba(148,163,184,0.7)", "rgba(56,189,248,0.8)", "rgba(244,114,182,0.7)"]
      },
      ir: {
        title: "ИК-канал облачности (10.8 мкм, Метеор-М)",
        summary: "Верхняя граница облачности −52…−18 °C · разрешение 1 км",
        palette: ["rgba(226,232,240,0.45)", "rgba(248,250,252,0.68)", "rgba(186,230,253,0.75)"]
      }
    };

    var drawMap = function (mode) {
      var w = mapCanvas.width;
      var h = mapCanvas.height;
      ctx.fillStyle = "#0d1c2e";
      ctx.fillRect(0, 0, w, h);

      // Coordinate grid
      ctx.strokeStyle = "rgba(148,163,184,0.18)";
      ctx.lineWidth = 1;
      for (var gx = 60; gx < w; gx += 80) {
        ctx.beginPath(); ctx.moveTo(gx, 0); ctx.lineTo(gx, h); ctx.stroke();
      }
      for (var gy = 48; gy < h; gy += 60) {
        ctx.beginPath(); ctx.moveTo(0, gy); ctx.lineTo(w, gy); ctx.stroke();
      }

      // Stylized Eurasian landmass contour
      ctx.fillStyle = "#162c46";
      ctx.strokeStyle = "#33557a";
      ctx.lineWidth = 1.5;
      ctx.beginPath();
      ctx.moveTo(60, 230);
      ctx.lineTo(130, 110);
      ctx.lineTo(250, 72);
      ctx.lineTo(430, 62);
      ctx.lineTo(610, 86);
      ctx.lineTo(720, 140);
      ctx.lineTo(690, 255);
      ctx.lineTo(490, 268);
      ctx.lineTo(290, 248);
      ctx.closePath();
      ctx.fill();
      ctx.stroke();

      var info = layerInfo[mode] || layerInfo.radar;

      if (mode === "radar" || mode === "ir") {
        var cells = [
          { x: 230, y: 150, r: 78, c: info.palette[0] },
          { x: 255, y: 145, r: 44, c: info.palette[1] },
          { x: 262, y: 142, r: 18, c: info.palette[2] },
          { x: 485, y: 130, r: 92, c: info.palette[0] },
          { x: 505, y: 138, r: 52, c: info.palette[1] },
          { x: 515, y: 144, r: 22, c: info.palette[2] }
        ];
        cells.forEach(function (c) {
          var grad = ctx.createRadialGradient(c.x, c.y, 4, c.x, c.y, c.r);
          grad.addColorStop(0, c.c);
          grad.addColorStop(1, "rgba(13,28,46,0)");
          ctx.fillStyle = grad;
          ctx.beginPath();
          ctx.arc(c.x, c.y, c.r, 0, Math.PI * 2);
          ctx.fill();
        });
      } else if (mode === "temp") {
        var gradT = ctx.createLinearGradient(0, 40, 0, h);
        gradT.addColorStop(0, info.palette[0]);
        gradT.addColorStop(0.55, info.palette[1]);
        gradT.addColorStop(1, info.palette[2]);
        ctx.fillStyle = gradT;
        ctx.fillRect(0, 0, w, h);
      } else if (mode === "wind") {
        ctx.strokeStyle = info.palette[1];
        ctx.lineWidth = 1.6;
        for (var r = 30; r <= 120; r += 30) {
          ctx.beginPath();
          ctx.ellipse(380, 145, r * 1.45, r * 0.85, -0.2, 0, Math.PI * 2);
          ctx.stroke();
        }
        // Wind vectors
        ctx.strokeStyle = "#f8fafc";
        ctx.lineWidth = 1.4;
        for (var vx = 140; vx <= 640; vx += 100) {
          for (var vy = 90; vy <= 220; vy += 65) {
            ctx.beginPath();
            ctx.moveTo(vx, vy);
            ctx.lineTo(vx + 22, vy - 10);
            ctx.lineTo(vx + 15, vy - 12);
            ctx.stroke();
          }
        }
      }

      // Station markers
      var pts = [
        { x: 195, y: 142, name: "СПб" },
        { x: 265, y: 168, name: "МСК" },
        { x: 390, y: 162, name: "КЗН" },
        { x: 495, y: 152, name: "ЕКБ" },
        { x: 610, y: 175, name: "НСК" }
      ];
      ctx.font = "11px monospace";
      pts.forEach(function (p) {
        ctx.fillStyle = "#ffffff";
        ctx.beginPath();
        ctx.arc(p.x, p.y, 3.8, 0, Math.PI * 2);
        ctx.fill();
        ctx.fillStyle = "#e2ecf8";
        ctx.fillText(p.name, p.x + 7, p.y + 4);
      });

      var lTitle = document.getElementById("map-layer-title");
      var lSum = document.getElementById("map-layer-summary");
      if (lTitle) lTitle.textContent = info.title;
      if (lSum) lSum.textContent = info.summary;
    };

    document.querySelectorAll("[data-map-layer]").forEach(function (btn) {
      btn.addEventListener("click", function () {
        document.querySelectorAll("[data-map-layer]").forEach(function (b) {
          b.setAttribute("aria-pressed", "false");
        });
        btn.setAttribute("aria-pressed", "true");
        drawMap(btn.getAttribute("data-map-layer"));
      });
    });
    drawMap("radar");
  }

  // 4. Filterable lists (datasets, gallery, stations)
  document.querySelectorAll("[data-filter-root]").forEach(function (root) {
    var input = root.querySelector("[data-filter-input]");
    var chips = root.querySelectorAll("[data-filter-cat]");
    var items = root.querySelectorAll("[data-filter-item]");
    var empty = root.querySelector("[data-filter-empty]");
    var countEl = root.querySelector("[data-filter-count]");
    var activeCat = "all";

    var apply = function () {
      var q = input ? input.value.trim().toLowerCase() : "";
      var visible = 0;
      items.forEach(function (item) {
        var cat = item.getAttribute("data-category") || "";
        var text = (item.getAttribute("data-search") || item.textContent || "").toLowerCase();
        var show = (activeCat === "all" || cat === activeCat) && (!q || text.indexOf(q) !== -1);
        item.hidden = !show;
        if (show) visible += 1;
      });
      if (empty) empty.hidden = visible > 0;
      if (countEl) countEl.textContent = String(visible);
    };
    if (input) input.addEventListener("input", apply);
    chips.forEach(function (chip) {
      chip.addEventListener("click", function () {
        chips.forEach(function (c) { c.setAttribute("aria-pressed", "false"); });
        chip.setAttribute("aria-pressed", "true");
        activeCat = chip.getAttribute("data-filter-cat") || "all";
        apply();
      });
    });
    apply();
  });

  // 5. Satellite Gallery Lightbox (gallery.html)
  var modal = document.getElementById("geo-modal");
  if (modal) {
    var triggers = Array.prototype.slice.call(document.querySelectorAll("[data-geo-open]"));
    var closeBtn = modal.querySelector("[data-modal-close]");
    var prevBtn = modal.querySelector("[data-modal-prev]");
    var nextBtn = modal.querySelector("[data-modal-next]");
    var titleEl = document.getElementById("geo-modal-title");
    var imgEl = document.getElementById("geo-modal-img");
    var metaEl = document.getElementById("geo-modal-meta");
    var descEl = document.getElementById("geo-modal-desc");
    var cur = -1;
    var lastFocus = null;

    var showAt = function (idx) {
      if (idx < 0 || idx >= triggers.length) return;
      cur = idx;
      var t = triggers[idx];
      titleEl.textContent = t.getAttribute("data-title") || "";
      imgEl.src = t.getAttribute("data-img") || "";
      imgEl.alt = t.getAttribute("data-alt") || "";
      metaEl.textContent = t.getAttribute("data-meta") || "";
      descEl.textContent = t.getAttribute("data-desc") || "";
      modal.hidden = false;
      document.body.style.overflow = "hidden";
      if (closeBtn) closeBtn.focus();
    };
    var hide = function () {
      modal.hidden = true;
      document.body.style.overflow = "";
      if (lastFocus) lastFocus.focus();
    };
    triggers.forEach(function (t, i) {
      t.addEventListener("click", function () { lastFocus = t; showAt(i); });
    });
    if (closeBtn) closeBtn.addEventListener("click", hide);
    if (prevBtn) prevBtn.addEventListener("click", function () { showAt((cur - 1 + triggers.length) % triggers.length); });
    if (nextBtn) nextBtn.addEventListener("click", function () { showAt((cur + 1) % triggers.length); });
    modal.addEventListener("click", function (e) { if (e.target === modal) hide(); });
    document.addEventListener("keydown", function (e) {
      if (modal.hidden) return;
      if (e.key === "Escape") hide();
      else if (e.key === "ArrowRight") showAt((cur + 1) % triggers.length);
      else if (e.key === "ArrowLeft") showAt((cur - 1 + triggers.length) % triggers.length);
    });
  }

  // 6. Sortable Stations Table + SVG Diurnal Chart (stations.html)
  var stTable = document.getElementById("stations-table");
  var stChart = document.getElementById("station-chart");
  if (stTable && stChart) {
    var tbody = stTable.querySelector("tbody");
    var rows = Array.prototype.slice.call(tbody.querySelectorAll("tr"));
    var sortState = { key: "name", dir: 1 };

    var renderStationChart = function (row) {
      rows.forEach(function (r) { r.classList.remove("is-selected"); });
      row.classList.add("is-selected");
      var name = row.getAttribute("data-station-name") || "";
      var series = (row.getAttribute("data-series") || "-6,-7,-5,-3,-2,-4,-6").split(",").map(Number);
      var labels = ["00:00", "04:00", "08:00", "12:00", "16:00", "20:00", "23:00"];
      var titleOut = document.getElementById("station-chart-title");
      if (titleOut) titleOut.textContent = "Суточный ход температуры: " + name;

      var minV = Math.min.apply(null, series) - 2;
      var maxV = Math.max.apply(null, series) + 2;
      var w = 640, h = 180, padL = 42, padR = 20, padT = 18, padB = 30;
      var pw = w - padL - padR, ph = h - padT - padB;
      var pts = series.map(function (v, i) {
        var x = padL + (pw * i) / (series.length - 1);
        var y = padT + ph - ((v - minV) / (maxV - minV || 1)) * ph;
        return { x: x, y: y, v: v, label: labels[i] };
      });
      var path = pts.map(function (p, i) { return (i === 0 ? "M" : "L") + p.x.toFixed(1) + " " + p.y.toFixed(1); }).join(" ");
      var svg = '<line x1="' + padL + '" y1="' + (padT + ph) + '" x2="' + (w - padR) + '" y2="' + (padT + ph) + '" stroke="#cdd9e6"/>' +
        '<path d="' + path + '" fill="none" stroke="#1a56a0" stroke-width="2.5"/>';
      pts.forEach(function (p) {
        svg += '<circle cx="' + p.x.toFixed(1) + '" cy="' + p.y.toFixed(1) + '" r="4" fill="#13795b" stroke="#fff" stroke-width="1.5"/>' +
          '<text x="' + p.x.toFixed(1) + '" y="' + (p.y - 9).toFixed(1) + '" text-anchor="middle" font-size="11" fill="#0f2137" font-family="monospace">' + p.v + '°</text>' +
          '<text x="' + p.x.toFixed(1) + '" y="' + (h - 8) + '" text-anchor="middle" font-size="10.5" fill="#455970" font-family="monospace">' + p.label + '</text>';
      });
      stChart.innerHTML = svg;
    };

    rows.forEach(function (row) {
      var btn = row.querySelector("[data-select-station]");
      if (btn) btn.addEventListener("click", function () { renderStationChart(row); });
    });

    stTable.querySelectorAll("[data-sort]").forEach(function (btn) {
      btn.addEventListener("click", function () {
        var key = btn.getAttribute("data-sort");
        sortState.dir = sortState.key === key ? -sortState.dir : 1;
        sortState.key = key;
        rows.sort(function (a, b) {
          var av = a.getAttribute("data-" + key) || "";
          var bv = b.getAttribute("data-" + key) || "";
          var an = parseFloat(av), bn = parseFloat(bv);
          if (!isNaN(an) && !isNaN(bn)) return (an - bn) * sortState.dir;
          return av.localeCompare(bv, "ru") * sortState.dir;
        });
        rows.forEach(function (r) { tbody.appendChild(r); });
      });
    });

    if (rows[0]) renderStationChart(rows[0]);
  }

  // 7. GIS GeoTIFF Volume Calculator (methodology.html)
  var areaEl = document.getElementById("gis-area");
  var resEl = document.getElementById("gis-res");
  var bandsEl = document.getElementById("gis-bands");
  var passesEl = document.getElementById("gis-passes");
  if (areaEl && resEl && bandsEl && passesEl) {
    var updateGis = function () {
      var areaKm2 = parseFloat(areaEl.value) || 50; // thousand km2
      var resM = parseFloat(resEl.value) || 10;
      var bands = parseInt(bandsEl.value, 10) || 4;
      var passes = parseInt(passesEl.value, 10) || 12;
      var areaLabel = document.getElementById("gis-area-label");
      var passLabel = document.getElementById("gis-passes-label");
      var volOut = document.getElementById("gis-volume");
      var pixOut = document.getElementById("gis-pixels");
      if (areaLabel) areaLabel.textContent = areaKm2 + " тыс. км²";
      if (passLabel) passLabel.textContent = passes + " пролётов";
      // Pixels = (areaKm2 * 1000 * 1e6 m^2) / (resM^2), 16-bit (2 bytes) per band, ~0.55 DEFLATE compression
      var pixels = (areaKm2 * 1e9) / (resM * resM);
      var bytes = pixels * bands * 2 * passes * 0.55;
      var gb = bytes / (1024 * 1024 * 1024);
      if (volOut) volOut.textContent = gb >= 1024 ? (gb / 1024).toFixed(2) + " ТБ" : gb.toFixed(1) + " ГБ";
      if (pixOut) pixOut.textContent = (pixels / 1e6).toFixed(0) + " Мпикс / сцену";
    };
    areaEl.addEventListener("input", updateGis);
    resEl.addEventListener("change", updateGis);
    bandsEl.addEventListener("change", updateGis);
    passesEl.addEventListener("input", updateGis);
    updateGis();
  }
})();
DECOY_EOF
  cat > "$d/datasets.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Каталог геоданных и снимков — МетеоПоток</title>
  <meta name="description" content="Поиск и фильтрация наборов спутниковых снимков Sentinel-2 COG, радарных мозаик осадков, реанализа NetCDF4 и моделей рельефа DEM.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Перейти к основному содержимому</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">МП</span>
        <span>
          МетеоПоток
          <span class="brand-sub">Архив ДЗЗ · Радары · NetCDF4</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Меню</button>
      <nav id="primary-nav" class="site-nav" aria-label="Основная навигация">
        <a href="/">Обзор</a>
        <a href="/datasets.html" aria-current="page">Каталог геоданных</a>
        <a href="/gallery.html">Галерея снимков</a>
        <a href="/stations.html">Станции</a>
        <a href="/methodology.html">Методика</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="panel" data-filter-root>
      <span class="eyebrow">8 регулярных наборов · 31.2 ТБ в открытом доступе</span>
      <h1>Каталог геоданных и архивов ДЗЗ</h1>
      <p class="lead">Отфильтруйте наборы по источнику или найдите нужную проекцию, формат или сенсор. Внутри каждой карточки приведены команды <code>gdalinfo</code> / <code>curl</code> и ссылки на локальные JSON-манифесты.</p>

      <div class="toolbar">
        <label class="skip-link" for="ds-search">Поиск по каталогу геоданных</label>
        <input id="ds-search" class="search-input" type="search" placeholder="Поиск: Sentinel, Метеор-М, GeoTIFF, NetCDF, DEM, EPSG:3857, радар..." data-filter-input>
        <div class="filter-group" role="group" aria-label="Фильтр типа геоданных">
          <button type="button" class="chip" data-filter-cat="all" aria-pressed="true">Все (<span data-filter-count>8</span>)</button>
          <button type="button" class="chip" data-filter-cat="satellite" aria-pressed="false">Спутники</button>
          <button type="button" class="chip" data-filter-cat="radar" aria-pressed="false">Радары</button>
          <button type="button" class="chip" data-filter-cat="climate" aria-pressed="false">Реанализ</button>
          <button type="button" class="chip" data-filter-cat="dem" aria-pressed="false">Рельеф</button>
        </div>
      </div>

      <div class="grid-2">
        <article class="card" data-filter-item data-category="satellite" data-search="sentinel-2 l2a cog geotiff rgb ndvi 10m epsg:32637">
          <div style="display:flex; gap:8px; flex-wrap:wrap;"><span class="badge badge-teal">COG GeoTIFF</span><span class="badge">14.2 ТБ</span><span class="badge">10 м/пикс</span></div>
          <h3>Sentinel-2 L2A (безоблачные мозаики)</h3>
          <p style="margin:0; color:var(--ink-muted);">Атмосферно-корректированные каналы B02–B11 и маска облачности SCL, нарезанные в тайлы 100×100 км.</p>
          <details class="acc">
            <summary>Метаданные и команда GDAL</summary>
            <div class="acc-body">
              <div class="code-block"><pre id="g-cmd-1">gdalinfo /vsicurl/https://meteopotok.local/cog/s2_2026_12_37V.tif</pre></div>
              <div class="btn-row">
                <button type="button" class="btn btn-secondary btn-sm" data-copy-target="g-cmd-1">Копировать команду</button>
                <a class="btn btn-primary btn-sm" href="/manifests/sentinel-cog.json">Манифест JSON</a>
              </div>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="satellite" data-search="метеор-м 2-3 ик облачность hrpt 1км geotiff">
          <div style="display:flex; gap:8px; flex-wrap:wrap;"><span class="badge badge-teal">GeoTIFF 16-bit</span><span class="badge">3.8 ТБ</span><span class="badge">1 км</span></div>
          <h3>Метеор-М №2-3 (МСУ-МР, видимый + ИК)</h3>
          <p style="margin:0; color:var(--ink-muted);">Полосы обзора 2900 км в 6 спектральных каналах с геопривязкой по орбитальным элементам TLE, 4 пролёта в сутки.</p>
          <details class="acc">
            <summary>Метаданные и команда GDAL</summary>
            <div class="acc-body">
              <div class="code-block"><pre id="g-cmd-2">gdal_translate -projwin 28 62 45 52 /vsicurl/https://meteopotok.local/meteor/ir108_latest.tif cut.tif</pre></div>
              <button type="button" class="btn btn-secondary btn-sm" data-copy-target="g-cmd-2">Копировать команду</button>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="radar" data-search="дмрл радар осадки dbz композит 10 минут hdf5 epsg:3857">
          <div style="display:flex; gap:8px; flex-wrap:wrap;"><span class="badge badge-teal">HDF5 / GeoTIFF</span><span class="badge">6.4 ТБ</span><span class="badge">шаг 10 мин</span></div>
          <h3>Доплеровский радарный композит осадков</h3>
          <p style="margin:0; color:var(--ink-muted);">Единая мозаика радиолокационной отражаемости (dBZ) и накопленных осадков с 18 станций ДМРЛ-С в проекции EPSG:3857.</p>
          <details class="acc">
            <summary>Параметры архива и манифест</summary>
            <div class="acc-body">
              <div class="code-block"><pre id="g-cmd-3">curl -fL -O https://meteopotok.local/radar/composite_20261207_2210.tif</pre></div>
              <div class="btn-row">
                <button type="button" class="btn btn-secondary btn-sm" data-copy-target="g-cmd-3">Копировать команду</button>
                <a class="btn btn-primary btn-sm" href="/manifests/radar-mosaic.json">Манифест JSON</a>
              </div>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="radar" data-search="радар грозовые ячейки высота верхней границы облачности">
          <div style="display:flex; gap:8px; flex-wrap:wrap;"><span class="badge badge-teal">GeoTIFF</span><span class="badge">1.4 ТБ</span><span class="badge">2 км</span></div>
          <h3>Высота верхней границы облачности (Echo Tops)</h3>
          <p style="margin:0; color:var(--ink-muted);">Растры вертикального профиля конвективных ячеек для авиационной метеорологии и анализа шквалов.</p>
          <details class="acc">
            <summary>Структура слоёв</summary>
            <div class="acc-body">
              <p style="margin:0;">Значения закодированы в сотнях метров (uint16, nodata=65535). Совместимо с QGIS и Python rasterio.</p>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="climate" data-search="era5 реанализ netcdf4 температура ветер давление epsg:4326">
          <div style="display:flex; gap:8px; flex-wrap:wrap;"><span class="badge badge-teal">NetCDF4</span><span class="badge">8.9 ТБ</span><span class="badge">0.1°</span></div>
          <h3>Региональный реанализ приземных полей (1991–2026)</h3>
          <p style="margin:0; color:var(--ink-muted);">Почасовые 3D-массивы <code>t2m</code>, <code>msl</code>, <code>u10/v10</code> и суммарных осадков <code>tp</code> в сжатом формате NetCDF4 (zlib level 4).</p>
          <details class="acc">
            <summary>Чтение в Python / xarray</summary>
            <div class="acc-body">
              <div class="code-block"><pre id="g-cmd-4">ncdump -h reanalysis_2026_11.nc
# переменные: t2m(time,lat,lon), msl(time,lat,lon), tp(time,lat,lon)</pre></div>
              <div class="btn-row">
                <button type="button" class="btn btn-secondary btn-sm" data-copy-target="g-cmd-4">Копировать команду</button>
                <a class="btn btn-primary btn-sm" href="/manifests/climate-netcdf.json">Манифест JSON</a>
              </div>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="climate" data-search="снежный покров влажность почвы grib2 zarr агрометеорология">
          <div style="display:flex; gap:8px; flex-wrap:wrap;"><span class="badge badge-teal">Zarr / GRIB2</span><span class="badge">2.1 ТБ</span><span class="badge">9 км</span></div>
          <h3>Снежный покров и влажность почвы (Агро-сетка)</h3>
          <p style="margin:0; color:var(--ink-muted);">Суточные массивы запаса воды в снеге (SWE) и температуры пахотного слоя 0–28 см для гидрологического моделирования.</p>
          <details class="acc">
            <summary>Формат хранения</summary>
            <div class="acc-body">
              <p style="margin:0;">Хранится в виде Zarr v2 чанков 256×256 по пространству и 30 суток по времени для быстрых выборок временных рядов.</p>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="dem" data-search="copernicus dem glo-30 рельеф высоты 30м geotiff 32-bit">
          <div style="display:flex; gap:8px; flex-wrap:wrap;"><span class="badge badge-teal">COG 32-bit Float</span><span class="badge">1.7 ТБ</span><span class="badge">30 м</span></div>
          <h3>Цифровая модель рельефа DEM GLO-30</h3>
          <p style="margin:0; color:var(--ink-muted);">Бесшовная высотная сетка с шагом 1 угловая секунда (~30 м), предрасчитанными уклонами и экспозицией склонов.</p>
          <details class="acc">
            <summary>Система высот и проекция</summary>
            <div class="acc-body">
              <p style="margin:0;">Горизонтальная СК: WGS84 (EPSG:4326), вертикальный датум: EGM2008. Тайлы 1°×1° с внутренними пирамидами.</p>
            </div>
          </details>
        </article>

        <article class="card" data-filter-item data-category="dem" data-search="гидрография водосборы вектор geopackage gpkg реки">
          <div style="display:flex; gap:8px; flex-wrap:wrap;"><span class="badge badge-teal">GeoPackage</span><span class="badge">420 ГБ</span><span class="badge">вектор</span></div>
          <h3>Границы водосборов и речная сеть</h3>
          <p style="margin:0; color:var(--ink-muted);">Векторные полигоны речных бассейнов, озёр и гидропостов, согласованные с моделью рельефа DEM GLO-30.</p>
          <details class="acc">
            <summary>Индекс станций и гидропостов</summary>
            <div class="acc-body">
              <p style="margin:0 0 8px;">Содержит пространственные индексы R-Tree и атрибуты расхода воды.</p>
              <a class="btn btn-primary btn-sm" href="/manifests/stations-feed.json">Открыть stations-feed.json</a>
            </div>
          </details>
        </article>
      </div>

      <div class="empty-state" data-filter-empty hidden style="margin-top:16px;">По вашему запросу наборы данных не найдены. Сбросьте фильтр, чтобы увидеть все 8 разделов.</div>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 МетеоПоток · Открытый архив ДЗЗ и климатических данных</div>
      <div class="footer-links">
        <a href="/">Обзор</a>
        <a href="/gallery.html">Галерея</a>
        <a href="/stations.html">Станции</a>
        <a href="/methodology.html">Методика</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
  cat > "$d/favicon.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32">
  <rect width="32" height="32" rx="7" fill="#1a56a0"/>
  <circle cx="16" cy="16" r="10" fill="none" stroke="#ffffff" stroke-width="2"/>
  <ellipse cx="16" cy="16" rx="10" ry="4.5" fill="none" stroke="#93c5fd" stroke-width="1.6"/>
  <circle cx="22" cy="11" r="2.2" fill="#34d399"/>
</svg>
DECOY_EOF
  cat > "$d/gallery.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Галерея спутниковых и радарных снимков — МетеоПоток</title>
  <meta name="description" content="Визуальная галерея спутниковых композитов RGB, NDVI, инфракрасной облачности, радарных карт осадков и моделей рельефа.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Перейти к основному содержимому</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">МП</span>
        <span>
          МетеоПоток
          <span class="brand-sub">Архив ДЗЗ · Радары · NetCDF4</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Меню</button>
      <nav id="primary-nav" class="site-nav" aria-label="Основная навигация">
        <a href="/">Обзор</a>
        <a href="/datasets.html">Каталог геоданных</a>
        <a href="/gallery.html" aria-current="page">Галерея снимков</a>
        <a href="/stations.html">Станции</a>
        <a href="/methodology.html">Методика</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="panel" data-filter-root>
      <span class="eyebrow">Спектральные и радарные превью · Полноэкранный просмотр</span>
      <h1>Галерея композитов и карт</h1>
      <p class="lead">Выберите спектральный диапазон или откройте любой композит для подробного просмотра (поддерживаются клавиши ←, → и Esc).</p>

      <div class="toolbar">
        <div class="filter-group" role="group" aria-label="Фильтр спектральных диапазонов">
          <button type="button" class="chip" data-filter-cat="all" aria-pressed="true">Все (<span data-filter-count>6</span>)</button>
          <button type="button" class="chip" data-filter-cat="optical" aria-pressed="false">Оптика / NDVI</button>
          <button type="button" class="chip" data-filter-cat="radar" aria-pressed="false">Радар / ИК</button>
          <button type="button" class="chip" data-filter-cat="model" aria-pressed="false">Рельеф / Модели</button>
        </div>
      </div>

      <div class="grid-3">
        <article class="geo-card" data-filter-item data-category="optical">
          <div class="geo-thumb">
            <img src="/assets/img/sat-rgb.svg" alt="Спутниковый снимок Sentinel-2 в естественных цветах RGB" width="480" height="300">
          </div>
          <div class="geo-body">
            <span class="badge badge-teal">Sentinel-2 · RGB</span>
            <h3>Дельта и лесной массив (B04/B03/B02)</h3>
            <p style="margin:0; font-size:0.9rem; color:var(--ink-muted);">Пространственное разрешение 10 м/пикс, тайл 37V, объём полного COG-архива 1.15 ГБ.</p>
            <div style="margin-top:auto; padding-top:8px;">
              <button type="button" class="btn btn-primary btn-sm" data-geo-open
                data-title="Sentinel-2 L2A — Композит естественных цветов (RGB)"
                data-img="/assets/img/sat-rgb.svg"
                data-alt="Спутниковый композит Sentinel-2 RGB"
                data-meta="Сенсор: MSI · Каналы: B04, B03, B02 · Шаг: 10 м · Размер сцены: 1.15 ГБ"
                data-desc="Снимок в естественной цветопередаче с атмосферной коррекцией Sen2Cor. Используется для картирования береговой линии, вырубок и паводков.">Открыть крупно</button>
            </div>
          </div>
        </article>

        <article class="geo-card" data-filter-item data-category="optical">
          <div class="geo-thumb">
            <img src="/assets/img/sat-ndvi.svg" alt="Карта индекса вегетации NDVI сельскохозяйственных полей" width="480" height="300">
          </div>
          <div class="geo-body">
            <span class="badge badge-teal">Sentinel-2 · NDVI</span>
            <h3>Индекс вегетации агросектора</h3>
            <p style="margin:0; font-size:0.9rem; color:var(--ink-muted);">Расчёт (B08−B04)/(B08+B04) по ближнему ИК и красному каналам для оценки состояния посевов.</p>
            <div style="margin-top:auto; padding-top:8px;">
              <button type="button" class="btn btn-primary btn-sm" data-geo-open
                data-title="Индекс вегетации NDVI — Агросектор"
                data-img="/assets/img/sat-ndvi.svg"
                data-alt="Карта вегетационного индекса NDVI"
                data-meta="Формула: (B08−B04)/(B08+B04) · Шаг: 10 м · Формат: Float32 COG · 640 МБ"
                data-desc="Нормализованный разностный вегетационный индекс выделяет участки с плотной биомассой (зелёный) и зоны дефицита влаги (жёлто-оранжевый).">Открыть крупно</button>
            </div>
          </div>
        </article>

        <article class="geo-card" data-filter-item data-category="radar">
          <div class="geo-thumb">
            <img src="/assets/img/sat-ir.svg" alt="Инфракрасный тепловой снимок облачного циклона" width="480" height="300">
          </div>
          <div class="geo-body">
            <span class="badge badge-teal">Метеор-М · ИК 10.8</span>
            <h3>Облачный вихрь (тепловой ИК)</h3>
            <p style="margin:0; font-size:0.9rem; color:var(--ink-muted);">Радиационная температура верхней границы облаков до −54 °C, круглосуточный приём.</p>
            <div style="margin-top:auto; padding-top:8px;">
              <button type="button" class="btn btn-primary btn-sm" data-geo-open
                data-title="Метеор-М №2-3 — Тепловой инфракрасный канал 10.8 мкм"
                data-img="/assets/img/sat-ir.svg"
                data-alt="Инфракрасный снимок облачного вихря"
                data-meta="Сенсор: МСУ-МР · Канал: 10.8 мкм · Шаг: 1 км · Пролёт: 420 МБ"
                data-desc="Тепловой канал позволяет отслеживать фронты и облачные вихри в полярную ночь независимо от солнечного освещения.">Открыть крупно</button>
            </div>
          </div>
        </article>

        <article class="geo-card" data-filter-item data-category="radar">
          <div class="geo-thumb">
            <img src="/assets/img/radar-precip.svg" alt="Доплеровская радарная карта интенсивности осадков dBZ" width="480" height="300">
          </div>
          <div class="geo-body">
            <span class="badge badge-teal">ДМРЛ-С · Радар</span>
            <h3>Радарная отражаемость осадков</h3>
            <p style="margin:0; font-size:0.9rem; color:var(--ink-muted);">Радиус обзора 250 км, обновление каждые 10 минут, выделение ливневых ядер 40–48 dBZ.</p>
            <div style="margin-top:auto; padding-top:8px;">
              <button type="button" class="btn btn-primary btn-sm" data-geo-open
                data-title="ДМРЛ-С — Композит радиолокационной отражаемости"
                data-img="/assets/img/radar-precip.svg"
                data-alt="Радарная карта осадков в dBZ"
                data-meta="Диапазон: C-band · Радиус: 250 км · Цикл: 10 мин · 12–48 dBZ"
                data-desc="Оперативная мозаика интенсивности осадков, пересчитываемая в миллиметры в час по Z–R соотношению Маршалла–Пальмера.">Открыть крупно</button>
            </div>
          </div>
        </article>

        <article class="geo-card" data-filter-item data-category="model">
          <div class="geo-thumb">
            <img src="/assets/img/dem-relief.svg" alt="Цифровая модель рельефа DEM с высотными ступенями" width="480" height="300">
          </div>
          <div class="geo-body">
            <span class="badge badge-teal">DEM GLO-30</span>
            <h3>Гипсометрическая модель рельефа</h3>
            <p style="margin:0; font-size:0.9rem; color:var(--ink-muted);">Высотная матрица 32-bit Float с шагом 30 м для расчёта стока, видимости и орографии.</p>
            <div style="margin-top:auto; padding-top:8px;">
              <button type="button" class="btn btn-primary btn-sm" data-geo-open
                data-title="Copernicus DEM GLO-30 — Цифровая модель рельефа"
                data-img="/assets/img/dem-relief.svg"
                data-alt="Гипсометрическая карта высот DEM"
                data-meta="Формат: 32-bit Float COG · Датум: EGM2008 · Шаг: 30 м"
                data-desc="Применяется для ортотрансформирования спутниковых снимков, моделирования затоплений и поправок радиолокационного затенения.">Открыть крупно</button>
            </div>
          </div>
        </article>

        <article class="geo-card" data-filter-item data-category="model">
          <div class="geo-thumb">
            <img src="/assets/img/wind-isobars.svg" alt="Синоптическая карта барических изобар L и H" width="480" height="300">
          </div>
          <div class="geo-body">
            <span class="badge badge-teal">ERA5 / GRIB2</span>
            <h3>Барическое поле и изобары (гПа)</h3>
            <p style="margin:0; font-size:0.9rem; color:var(--ink-muted);">Контраст циклона (986 гПа) и антициклона (1032 гПа) с шагом изобар 4 гПа.</p>
            <div style="margin-top:auto; padding-top:8px;">
              <button type="button" class="btn btn-primary btn-sm" data-geo-open
                data-title="Реанализ ERA5 — Приземное давление и изобары"
                data-img="/assets/img/wind-isobars.svg"
                data-alt="Синоптическая карта изобар и центров давления"
                data-meta="Сетка: 0.25° · Изобары: шаг 4 гПа · Формат: NetCDF4 / GRIB2"
                data-desc="Приведённое к уровню моря атмосферное давление (MSL) позволяет оценивать градиент ветра и траектории барических образований.">Открыть крупно</button>
            </div>
          </div>
        </article>
      </div>
      <div class="empty-state" data-filter-empty hidden style="margin-top:16px;">Композиты в выбранной категории не найдены.</div>
    </section>
  </main>

  <div id="geo-modal" class="modal-backdrop" role="dialog" aria-modal="true" aria-labelledby="geo-modal-title" hidden>
    <div class="modal-dialog">
      <div class="modal-head">
        <h2 id="geo-modal-title" style="margin:0; font-size:1.2rem;">Просмотр композита</h2>
        <div class="btn-row">
          <button type="button" class="btn btn-secondary btn-sm" data-modal-prev aria-label="Предыдущий снимок">← Назад</button>
          <button type="button" class="btn btn-secondary btn-sm" data-modal-next aria-label="Следующий снимок">Вперёд →</button>
          <button type="button" class="btn btn-primary btn-sm" data-modal-close>Закрыть (Esc)</button>
        </div>
      </div>
      <div class="modal-media">
        <img id="geo-modal-img" src="/assets/img/sat-rgb.svg" alt="">
      </div>
      <p id="geo-modal-meta" class="mono" style="margin:0 0 8px; color:var(--accent-hover);"></p>
      <p id="geo-modal-desc" style="margin:0; color:var(--ink-muted);"></p>
    </div>
  </div>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 МетеоПоток · Открытый архив ДЗЗ и климатических данных</div>
      <div class="footer-links">
        <a href="/">Обзор</a>
        <a href="/datasets.html">Геоданные</a>
        <a href="/stations.html">Станции</a>
        <a href="/methodology.html">Методика</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
  cat > "$d/index.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>МетеоПоток — открытый архив спутниковых снимков и метеоданных</title>
  <meta name="description" content="Региональный открытый архив спутниковых тайлов GeoTIFF (COG), доплеровских радарных композитов и климатических сеток NetCDF4.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Перейти к основному содержимому</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">МП</span>
        <span>
          МетеоПоток
          <span class="brand-sub">Архив ДЗЗ · Радары · NetCDF4</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Меню</button>
      <nav id="primary-nav" class="site-nav" aria-label="Основная навигация">
        <a href="/" aria-current="page">Обзор</a>
        <a href="/datasets.html">Каталог геоданных</a>
        <a href="/gallery.html">Галерея снимков</a>
        <a href="/stations.html">Станции</a>
        <a href="/methodology.html">Методика</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="hero">
      <div>
        <span class="eyebrow">Открытый узел геоданных · COG / NetCDF4 / GRIB2</span>
        <h1>Архив спутниковой съёмки, радарных композитов и метеотелеметрии</h1>
        <p class="lead">«МетеоПоток» собирает и раздаёт по HTTPS многогигабайтные растры дистанционного зондирования Земли, 10-минутные радарные мозаики осадков и климатические сетки реанализа для QGIS, GDAL, агромониторинга и научных расчётов.</p>
        <div class="btn-row">
          <a class="btn btn-primary" href="/datasets.html">Перейти к наборам данных</a>
          <a class="btn btn-secondary" href="/gallery.html">Галерея композитов</a>
        </div>
      </div>
      <div class="hero-art">
        <img src="/assets/img/hero-orbit.svg" alt="Схема орбитального приёма спутниковых снимков в X-диапазоне и публикации GeoTIFF" width="460" height="270">
      </div>
    </section>

    <section class="metrics" aria-label="Ключевые показатели архива">
      <div class="metric-card">
        <div class="metric-label">Объём геоархива</div>
        <div class="metric-value">31.2 ТБ</div>
        <div class="metric-note">GeoTIFF COG · NetCDF4 · HDF5</div>
      </div>
      <div class="metric-card">
        <div class="metric-label">Суточная отдача</div>
        <div class="metric-value">16.5 ТБ</div>
        <div class="metric-note">HTTP Range-запросы QGIS/GDAL</div>
      </div>
      <div class="metric-card">
        <div class="metric-label">Опорные станции</div>
        <div class="metric-value">48</div>
        <div class="metric-note">18 радаров · шаг 10 мин</div>
      </div>
      <div class="metric-card">
        <div class="metric-label">Пространственный шаг</div>
        <div class="metric-value">10 м</div>
        <div class="metric-note">Sentinel-2 L2A &amp; Метеор-М</div>
      </div>
    </section>

    <section class="panel" aria-labelledby="map-heading">
      <div class="panel-head">
        <div>
          <h2 id="map-heading" style="margin:0;">Оперативная карта слоёв (локальный рендер)</h2>
          <p class="lead" style="margin:4px 0 0; font-size:0.92rem;">Переключайте тематические слои для просмотра структуры текущего синоптического и радарного композита.</p>
        </div>
        <div class="filter-group" role="group" aria-label="Выбор тематического слоя карты">
          <button type="button" class="chip" data-map-layer="radar" aria-pressed="true">Осадки (dBZ)</button>
          <button type="button" class="chip" data-map-layer="temp" aria-pressed="false">Температура</button>
          <button type="button" class="chip" data-map-layer="wind" aria-pressed="false">Ветер и изобары</button>
          <button type="button" class="chip" data-map-layer="ir" aria-pressed="false">ИК-облачность</button>
        </div>
      </div>

      <div class="map-stage">
        <canvas id="meteo-map" class="map-canvas" width="760" height="290" aria-label="Интерактивная схема региональных метеослоёв"></canvas>
        <div class="map-legend">
          <strong id="map-layer-title">Радарный композит осадков (dBZ)</strong>
          <span id="map-layer-summary" class="mono" style="color:var(--ink-muted);">Охват 18 доплеровских радаров · шаг 10 мин · 12–48 dBZ</span>
        </div>
      </div>
    </section>

    <section class="grid-3" aria-label="Особенности формата и трафика">
      <article class="card">
        <h3>Cloud Optimized GeoTIFF</h3>
        <p style="margin:0; color:var(--ink-muted);">Пирамиды обзорных слоёв и внутренняя тайловая структура позволяют QGIS и <code>vsicurl</code> читать нужный фрагмент 4-гигабайтного снимка прямыми HTTPS Range-запросами.</p>
      </article>
      <article class="card">
        <h3>Открытые научные форматы</h3>
        <p style="margin:0; color:var(--ink-muted);">Многолетние ряды температуры, влажности и ветра упакованы в сжатый NetCDF4/HDF5 с единой сеткой координат EPSG:4326. См. <a href="/methodology.html">описание форматов</a>.</p>
      </article>
      <article class="card">
        <h3>Единый индекс телеметрии</h3>
        <p style="margin:0; color:var(--ink-muted);">Сводка действующих станций и последние наблюдения публикуются в <a href="/stations.html">таблице телеметрии</a> и в <a href="/manifests/stations-feed.json">JSON-индексе</a>.</p>
      </article>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 МетеоПоток · Открытый архив ДЗЗ и климатических данных</div>
      <div class="footer-links">
        <a href="/datasets.html">Геоданные</a>
        <a href="/gallery.html">Галерея</a>
        <a href="/stations.html">Станции</a>
        <a href="/methodology.html">Методика</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
  cat > "$d/manifests/climate-netcdf.json" <<'DECOY_EOF'
{
  "dataset": "Климатический реанализ и приземные сетки NetCDF4",
  "crs": "EPSG:4326",
  "grid_deg": 0.1,
  "variables": ["t2m", "msl", "u10", "v10", "tp", "tcc"],
  "archive_tb": 8.9,
  "updated_utc": "2026-12-07T21:00:00Z"
}
DECOY_EOF
  cat > "$d/manifests/radar-mosaic.json" <<'DECOY_EOF'
{
  "dataset": "Доплеровский радарный композит осадков ДМРЛ-С",
  "crs": "EPSG:3857",
  "step_minutes": 10,
  "format": "GeoTIFF 16-bit + HDF5",
  "archive_tb": 6.4,
  "updated_utc": "2026-12-07T22:10:00Z"
}
DECOY_EOF
  cat > "$d/manifests/sentinel-cog.json" <<'DECOY_EOF'
{
  "dataset": "Sentinel-2 L2A Cloud Optimized GeoTIFF (COG)",
  "crs": "EPSG:32637 / EPSG:3857",
  "resolution_m": 10,
  "archive_tb": 14.2,
  "updated_utc": "2026-12-07T18:40:00Z",
  "bands": ["B02", "B03", "B04", "B08", "B11", "SCL"]
}
DECOY_EOF
  cat > "$d/manifests/stations-feed.json" <<'DECOY_EOF'
{
  "network": "МетеоПоток — региональная сеть станций",
  "stations_active": 48,
  "updated_utc": "2026-12-07T22:00:00Z",
  "sample": [
    { "wmo": "26063", "name": "Санкт-Петербург", "temp_c": -3.4, "hpa": 1004, "wind_ms": 6.2 },
    { "wmo": "27612", "name": "Москва (ВДНХ)", "temp_c": -5.1, "hpa": 1011, "wind_ms": 4.5 },
    { "wmo": "27595", "name": "Казань", "temp_c": -7.8, "hpa": 1019, "wind_ms": 3.8 },
    { "wmo": "28440", "name": "Екатеринбург", "temp_c": -11.2, "hpa": 1026, "wind_ms": 5.1 },
    { "wmo": "29634", "name": "Новосибирск", "temp_c": -14.6, "hpa": 1031, "wind_ms": 2.9 }
  ]
}
DECOY_EOF
  cat > "$d/methodology.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Методика, форматы и калькулятор выгрузки — МетеоПоток</title>
  <meta name="description" content="Стандарты GeoTIFF COG, NetCDF4, GRIB2, калькулятор объёма спутниковых выгрузок и ответы на частые вопросы исследователей.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Перейти к основному содержимому</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">МП</span>
        <span>
          МетеоПоток
          <span class="brand-sub">Архив ДЗЗ · Радары · NetCDF4</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Меню</button>
      <nav id="primary-nav" class="site-nav" aria-label="Основная навигация">
        <a href="/">Обзор</a>
        <a href="/datasets.html">Каталог геоданных</a>
        <a href="/gallery.html">Галерея снимков</a>
        <a href="/stations.html">Станции</a>
        <a href="/methodology.html" aria-current="page">Методика</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="panel">
      <span class="eyebrow">Спецификация форматов и стандартов OGC</span>
      <h1>Форматы хранения и методика обработки</h1>
      <p class="lead">Чтобы ГИС-клиенты и научные скрипты могли читать крупные растры без лишнего перекодирования, архив использует открытые бинарные стандарты с поддержкой частичного чтения по HTTP.</p>

      <div class="table-wrap">
        <table>
          <thead>
            <tr>
              <th>Формат</th>
              <th>Тип данных</th>
              <th>Сжатие</th>
              <th>Типичный размер файла</th>
              <th>Инструменты</th>
            </tr>
          </thead>
          <tbody>
            <tr>
              <td><strong>Cloud Optimized GeoTIFF (COG)</strong></td>
              <td>Спутниковые растры, DEM</td>
              <td class="mono">DEFLATE / ZSTD</td>
              <td class="mono">0.6 – 4.5 ГБ</td>
              <td>QGIS, GDAL, rasterio</td>
            </tr>
            <tr>
              <td><strong>NetCDF4 (HDF5)</strong></td>
              <td>Реанализ, временные ряды</td>
              <td class="mono">zlib level 4</td>
              <td class="mono">2.0 – 18.0 ГБ</td>
              <td>xarray, Panoply, CDO</td>
            </tr>
            <tr>
              <td><strong>Zarr v2</strong></td>
              <td>Многомерные чанки</td>
              <td class="mono">Blosc / LZ4</td>
              <td class="mono">чанки по 8–32 МБ</td>
              <td>Dask, Python zarr</td>
            </tr>
            <tr>
              <td><strong>GRIB2</strong></td>
              <td>Синоптические сетки ВМО</td>
              <td class="mono">JPEG2000 / CCSDS</td>
              <td class="mono">0.8 – 3.2 ГБ</td>
              <td>ecCodes, wgrib2, cfgrib</td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>

    <section class="panel" aria-labelledby="gis-calc-h">
      <h2 id="gis-calc-h">Калькулятор объёма выгрузки геоданных (COG 16-bit)</h2>
      <p style="margin-top:0; color:var(--ink-muted);">Рассчитайте примерный объём трафика при загрузке серии спутниковых снимков с DEFLATE-сжатием (~45% экономии).</p>

      <div class="calc-grid">
        <div class="field">
          <label for="gis-area">Площадь территории: <span id="gis-area-label" class="mono">50 тыс. км²</span></label>
          <input id="gis-area" type="range" min="10" max="500" step="10" value="50">
        </div>
        <div class="field">
          <label for="gis-passes">Число пролётов (дат): <span id="gis-passes-label" class="mono">12 пролётов</span></label>
          <input id="gis-passes" type="range" min="1" max="36" step="1" value="12">
        </div>
        <div class="field">
          <label for="gis-res">Пространственное разрешение</label>
          <select id="gis-res">
            <option value="10" selected>10 м/пикс (Sentinel-2 RGB + NIR)</option>
            <option value="20">20 м/пикс (Sentinel-2 SWIR)</option>
            <option value="30">30 м/пикс (Landsat / DEM GLO-30)</option>
            <option value="250">250 м/пикс (обзорные композиты)</option>
          </select>
        </div>
        <div class="field">
          <label for="gis-bands">Число спектральных каналов</label>
          <select id="gis-bands">
            <option value="1">1 канал (NDVI / DEM / ИК)</option>
            <option value="3">3 канала (RGB)</option>
            <option value="4" selected>4 канала (RGB + NIR)</option>
            <option value="12">12 каналов (полный мультиспектр)</option>
          </select>
        </div>
      </div>

      <div class="calc-result" aria-live="polite">
        <div>
          <span style="font-size:0.82rem; color:var(--ink-muted);">Оценочный объём архива</span>
          <strong id="gis-volume">49.2 ГБ</strong>
        </div>
        <div>
          <span style="font-size:0.82rem; color:var(--ink-muted);">Пикселей в одной сцене</span>
          <strong id="gis-pixels">500 Мпикс / сцену</strong>
        </div>
      </div>
    </section>

    <section class="panel" aria-labelledby="faq-h">
      <h2 id="faq-h">Частые вопросы</h2>
      <details class="acc">
        <summary>Какая лицензия действует на снимки и таблицы наблюдений?</summary>
        <div class="acc-body">Все производные композиты и архивы распространяются по открытой лицензии CC-BY 4.0 с указанием исходного источника данных (Copernicus Sentinel / открытые сводки ВМО).</div>
      </details>
      <details class="acc">
        <summary>Почему при работе через QGIS создаётся большое число HTTPS-соединений?</summary>
        <div class="acc-body">Драйвер GDAL <code>/vsicurl/</code> читает внутренние пирамиды COG GeoTIFF параллельными Range-запросами по HTTP/2, подгружая только видимые на экране тайлы.</div>
      </details>
      <details class="acc">
        <summary>Требуется ли регистрация или токен доступа?</summary>
        <div class="acc-body">Нет, архив работает в полностью открытом статическом режиме без учётных записей, куки и сторонних скриптов.</div>
      </details>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 МетеоПоток · Открытый архив ДЗЗ и климатических данных</div>
      <div class="footer-links">
        <a href="/">Обзор</a>
        <a href="/datasets.html">Геоданные</a>
        <a href="/gallery.html">Галерея</a>
        <a href="/stations.html">Станции</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
  cat > "$d/robots.txt" <<DECOY_URL_EOF
User-agent: *
Allow: /
Sitemap: https://${host}/sitemap.xml
DECOY_URL_EOF
  cat > "$d/sitemap.xml" <<DECOY_URL_EOF
<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
  <url><loc>https://${host}/</loc><lastmod>2026-12-07</lastmod></url>
  <url><loc>https://${host}/datasets.html</loc><lastmod>2026-12-07</lastmod></url>
  <url><loc>https://${host}/gallery.html</loc><lastmod>2026-12-07</lastmod></url>
  <url><loc>https://${host}/stations.html</loc><lastmod>2026-12-07</lastmod></url>
  <url><loc>https://${host}/methodology.html</loc><lastmod>2026-12-07</lastmod></url>
</urlset>
DECOY_URL_EOF
  cat > "$d/stations.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Сеть станций и телеметрия — МетеоПоток</title>
  <meta name="description" content="Интерактивная таблица опорных метеостанций с сортировкой, поиском и графиком суточного хода температуры.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/assets/css/style.css">
</head>
<body>
  <a class="skip-link" href="#main">Перейти к основному содержимому</a>

  <header class="site-header">
    <div class="container header-inner">
      <a class="brand" href="/">
        <span class="brand-mark" aria-hidden="true">МП</span>
        <span>
          МетеоПоток
          <span class="brand-sub">Архив ДЗЗ · Радары · NetCDF4</span>
        </span>
      </a>
      <button class="nav-toggle" type="button" data-nav-toggle aria-expanded="false" aria-controls="primary-nav">Меню</button>
      <nav id="primary-nav" class="site-nav" aria-label="Основная навигация">
        <a href="/">Обзор</a>
        <a href="/datasets.html">Каталог геоданных</a>
        <a href="/gallery.html">Галерея снимков</a>
        <a href="/stations.html" aria-current="page">Станции</a>
        <a href="/methodology.html">Методика</a>
      </nav>
    </div>
  </header>

  <main id="main" class="container">
    <section class="panel" aria-labelledby="chart-title-wrap">
      <div class="panel-head">
        <h1 id="chart-title-wrap" style="margin:0; font-size:1.55rem;">Опорные метеостанции и суточный профиль</h1>
        <a class="btn btn-secondary btn-sm" href="/manifests/stations-feed.json">Скачать JSON-сводку</a>
      </div>
      <p id="station-chart-title" class="mono" style="color:var(--accent-hover); margin:0 0 10px;">Суточный ход температуры: Санкт-Петербург</p>
      <div style="background:var(--surface-alt); border:1px solid var(--border); border-radius:8px; padding:12px;">
        <svg id="station-chart" style="width:100%; height:180px; display:block;" viewBox="0 0 640 180" role="img" aria-label="График суточного хода температуры выбранной метеостанции"></svg>
      </div>
    </section>

    <section class="panel" data-filter-root aria-labelledby="st-list-heading">
      <h2 id="st-list-heading">Сводка наблюдений (нажмите на заголовок колонки для сортировки)</h2>
      <div class="toolbar">
        <label class="skip-link" for="st-search">Поиск станции</label>
        <input id="st-search" class="search-input" type="search" placeholder="Поиск по городу, коду ВМО или округу..." data-filter-input>
      </div>

      <div class="table-wrap">
        <table id="stations-table">
          <thead>
            <tr>
              <th>ВМО</th>
              <th><button type="button" class="sort-btn" data-sort="name">Станция ↕</button></th>
              <th><button type="button" class="sort-btn" data-sort="temp">Темп. (°C) ↕</button></th>
              <th><button type="button" class="sort-btn" data-sort="hpa">Давление (гПа) ↕</button></th>
              <th><button type="button" class="sort-btn" data-sort="wind">Ветер (м/с) ↕</button></th>
              <th>Профиль</th>
            </tr>
          </thead>
          <tbody>
            <tr data-filter-item data-search="26063 санкт-петербург северо-запад" data-name="Санкт-Петербург" data-temp="-3.4" data-hpa="1004" data-wind="6.2" data-station-name="Санкт-Петербург (ВМО 26063)" data-series="-5,-5,-4,-2,-3,-3,-4">
              <td class="mono">26063</td>
              <td><strong>Санкт-Петербург</strong></td>
              <td class="mono">−3.4</td>
              <td class="mono">1004</td>
              <td class="mono">6.2</td>
              <td><button type="button" class="btn btn-secondary btn-sm" data-select-station>График</button></td>
            </tr>
            <tr data-filter-item data-search="27612 москва вднх центр" data-name="Москва (ВДНХ)" data-temp="-5.1" data-hpa="1011" data-wind="4.5" data-station-name="Москва ВДНХ (ВМО 27612)" data-series="-7,-8,-6,-4,-4,-5,-6">
              <td class="mono">27612</td>
              <td><strong>Москва (ВДНХ)</strong></td>
              <td class="mono">−5.1</td>
              <td class="mono">1011</td>
              <td class="mono">4.5</td>
              <td><button type="button" class="btn btn-secondary btn-sm" data-select-station>График</button></td>
            </tr>
            <tr data-filter-item data-search="27595 казань поволжье" data-name="Казань" data-temp="-7.8" data-hpa="1019" data-wind="3.8" data-station-name="Казань (ВМО 27595)" data-series="-10,-11,-9,-7,-6,-8,-9">
              <td class="mono">27595</td>
              <td><strong>Казань</strong></td>
              <td class="mono">−7.8</td>
              <td class="mono">1019</td>
              <td class="mono">3.8</td>
              <td><button type="button" class="btn btn-secondary btn-sm" data-select-station>График</button></td>
            </tr>
            <tr data-filter-item data-search="28440 екатеринбург урал" data-name="Екатеринбург" data-temp="-11.2" data-hpa="1026" data-wind="5.1" data-station-name="Екатеринбург (ВМО 28440)" data-series="-14,-15,-13,-10,-9,-11,-13">
              <td class="mono">28440</td>
              <td><strong>Екатеринбург</strong></td>
              <td class="mono">−11.2</td>
              <td class="mono">1026</td>
              <td class="mono">5.1</td>
              <td><button type="button" class="btn btn-secondary btn-sm" data-select-station>График</button></td>
            </tr>
            <tr data-filter-item data-search="29634 новосибирск сибирь" data-name="Новосибирск" data-temp="-14.6" data-hpa="1031" data-wind="2.9" data-station-name="Новосибирск (ВМО 29634)" data-series="-18,-19,-16,-13,-12,-15,-17">
              <td class="mono">29634</td>
              <td><strong>Новосибирск</strong></td>
              <td class="mono">−14.6</td>
              <td class="mono">1031</td>
              <td class="mono">2.9</td>
              <td><button type="button" class="btn btn-secondary btn-sm" data-select-station>График</button></td>
            </tr>
            <tr data-filter-item data-search="34731 ростов-на-дону юг" data-name="Ростов-на-Дону" data-temp="1.8" data-hpa="1016" data-wind="7.4" data-station-name="Ростов-на-Дону (ВМО 34731)" data-series="0,-1,1,4,3,2,1">
              <td class="mono">34731</td>
              <td><strong>Ростов-на-Дону</strong></td>
              <td class="mono">+1.8</td>
              <td class="mono">1016</td>
              <td class="mono">7.4</td>
              <td><button type="button" class="btn btn-secondary btn-sm" data-select-station>График</button></td>
            </tr>
            <tr data-filter-item data-search="22113 мурманск арктика заполярье" data-name="Мурманск" data-temp="-8.9" data-hpa="994" data-wind="9.1" data-station-name="Мурманск (ВМО 22113)" data-series="-10,-11,-10,-9,-8,-9,-10">
              <td class="mono">22113</td>
              <td><strong>Мурманск</strong></td>
              <td class="mono">−8.9</td>
              <td class="mono">994</td>
              <td class="mono">9.1</td>
              <td><button type="button" class="btn btn-secondary btn-sm" data-select-station>График</button></td>
            </tr>
          </tbody>
        </table>
      </div>
      <div class="empty-state" data-filter-empty hidden style="margin-top:12px;">Станции по вашему запросу не найдены.</div>
    </section>
  </main>

  <footer class="site-footer">
    <div class="container footer-inner">
      <div>© 2024–2026 МетеоПоток · Открытый архив ДЗЗ и климатических данных</div>
      <div class="footer-links">
        <a href="/">Обзор</a>
        <a href="/datasets.html">Геоданные</a>
        <a href="/gallery.html">Галерея</a>
        <a href="/methodology.html">Методика</a>
      </div>
    </div>
  </footer>

  <script src="/assets/js/app.js"></script>
</body>
</html>
DECOY_EOF
}

site_label() {
  case "$1" in
    mirror)  echo "Северный Узел (зеркало Linux/ISO, рус.)" ;;
    footage) echo "KinoVault Archive (4K/RAW медиаархив, англ.)" ;;
    meteo)   echo "МетеоПоток (спутниковые и метеоданные, рус.)" ;;
    blog)    echo "Полевые заметки (старый шаблон)" ;;
    bench)   echo "bench notes (старый шаблон)" ;;
    kitchen) echo "Кухонная тетрадь (старый шаблон)" ;;
    custom)  echo "свой сайт" ;;
    *)       echo "не задан" ;;
  esac
}

# Поставить шаблон: mirror / footage / meteo / random
site_install_template() {
  local t="$1" d="$SELFSTEAL_DIR/html" host="${DOMAIN:-example.com}"
  local all=(mirror footage meteo)
  case "$t" in
    mirror|footage|meteo) ;;
    *) t="${all[RANDOM % ${#all[@]}]}" ;;
  esac
  mkdir -p "$d"
  find "$d" -mindepth 1 -delete
  "decoy_$t" "$d" "$host"
  SITE_TEMPLATE="$t"
  save_conf
  ok "Сайт-маскировка: $(site_label "$t")"
}

# Вызывается при установке self-steal
site_ensure() {
  local idx="$SELFSTEAL_DIR/html/index.html"
  # сайт уже стоит — не трогаем
  [[ -f "$idx" && -n "$SITE_TEMPLATE" ]] && return 0
  # старые версии скрипта: заглушка или VPN-лендинг — заменяем,
  # всё остальное считаем своим сайтом
  if [[ -f "$idx" ]] && ! grep -qE "Site under construction|Mikhalich VPN" "$idx"; then
    SITE_TEMPLATE="custom"; save_conf
    return 0
  fi
  site_install_template "$SITE_TEMPLATE"
}

site_choose() {
  local c t
  echo
  echo -e "  Сейчас: ${C_B}$(site_label "$SITE_TEMPLATE")${C_0}"
  echo
  echo "  1) $(site_label mirror)"
  echo "  2) $(site_label footage)"
  echo "  3) $(site_label meteo)"
  echo "  4) Случайный"
  read -rp "Выбери: " c
  case "$c" in
    1) t=mirror ;; 2) t=footage ;; 3) t=meteo ;; 4) t=random ;;
    *) return 0 ;;
  esac
  warn "Текущий сайт будет полностью заменён."
  ask_yes "Продолжить?" || return 0
  site_install_template "$t"
}

# Загрузить свой сайт: файл index.html или папка с сайтом
site_upload() {
  local src d="$SELFSTEAL_DIR/html"
  echo
  echo "Положи свой сайт на сервер (например, через SFTP) и укажи путь:"
  echo "  — к файлу index.html, или"
  echo "  — к папке, где лежат index.html, стили, картинки и т.д."
  echo "Совет: добавь в папку 404.html — его покажут на несуществующих страницах."
  read -rp "Путь [Enter = /root/site]: " src
  src="${src:-/root/site}"
  if [[ -d "$src" && ! -f "$src/index.html" ]]; then
    err "В папке $src нет index.html"
    return 1
  elif [[ ! -e "$src" ]]; then
    err "Не найдено: $src"
    return 1
  fi
  warn "Текущий сайт будет полностью заменён."
  ask_yes "Продолжить?" || return 0
  mkdir -p "$d"
  find "$d" -mindepth 1 -delete
  if [[ -d "$src" ]]; then
    cp -r "$src"/. "$d/" || { err "Не удалось скопировать"; return 1; }
  else
    cp "$src" "$d/index.html" || { err "Не удалось скопировать"; return 1; }
  fi
  SITE_TEMPLATE="custom"; save_conf
  ok "Сайт обновлён. Перезапуск не нужен — Caddy уже отдаёт новые файлы."
}

wait_cert() {
  local i
  step "Получение сертификата (до 3 минут)"
  for i in $(seq 1 36); do
    if curl -s -o /dev/null --max-time 5 --resolve "$DOMAIN:9443:127.0.0.1" "https://$DOMAIN:9443"; then
      echo
      ok "Сертификат получен, сайт-заглушка работает"
      return 0
    fi
    echo -n "."
    sleep 5
  done
  echo
  err "Сертификат пока не получен. Последние строки лога Caddy:"
  docker logs --tail 15 "$CADDY_NAME" 2>&1
  echo
  info "Частые причины: DNS ещё не обновился или порт 80 закрыт у хостера."
  info "Caddy сам повторит попытку. Проверить позже: mikhalich → «Проверить»."
  return 1
}

selfsteal_core() {
  if ! free_ports; then
    # вернуть прежний контейнер, если он был
    [[ -f "$SELFSTEAL_DIR/docker-compose.yml" ]] && (cd "$SELFSTEAL_DIR" && docker compose up -d >/dev/null 2>&1)
    return 1
  fi
  if ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow 80/tcp >/dev/null
    ufw allow 443/tcp >/dev/null
  fi
  step "Установка self-steal для $DOMAIN"
  write_caddy_files
  (cd "$SELFSTEAL_DIR" && docker compose up -d --force-recreate) || { err "Caddy не запустился"; return 1; }
  wait_cert
  # После выдачи/продления сертификата маска должна подхватить файлы — на всякий
  # случай перезапускаем её один раз (дальше — ежедневный cron из write_caddy_files).
  docker restart "$MASK_NAME" >/dev/null 2>&1 || true
}

selfsteal_install() {
  base_packages
  ask_domain || return 1
  dns_check || return 1
  docker_install || return 1
  selfsteal_core
}

selfsteal_remove() {
  warn "Будет удалён Caddy и сайт-заглушка ($SELFSTEAL_DIR)."
  ask_yes "Точно удалить?" || return 0
  (cd "$SELFSTEAL_DIR" 2>/dev/null && docker compose down -v)
  rm -rf "$SELFSTEAL_DIR"
  ok "Self-steal удалён"
}

# ---------------------------------------------------------------------
#  Проверка
# ---------------------------------------------------------------------
FAILS=0
good() { echo -e "  ${C_GRN}✔${C_0} $*"; }
bad()  { echo -e "  ${C_RED}✘${C_0} $*"; FAILS=$((FAILS+1)); }
hint() { echo -e "      ${C_YEL}→ $*${C_0}"; }

check_all() {
  FAILS=0
  local ip ips code exp ver ufw_out

  step "Сервисы"
  if docker info >/dev/null 2>&1; then good "Docker работает"; else bad "Docker не работает"; hint "Пункт меню «Установить Docker»"; fi
  if is_running "$CADDY_NAME"; then good "Self-steal (Caddy) работает"; else bad "Self-steal (Caddy) не запущен"; hint "Пункт меню «Установить self-steal»"; fi
  if is_running "$MASK_NAME"; then good "Маска Reality (caddy-mask) работает"; else bad "Маска Reality не запущена"; hint "Пункт меню «Установить self-steal» (пересоздаст оба контейнера)"; fi
  if is_running "$NODE_NAME"; then good "Remnanode работает"; else bad "Remnanode не запущена"; hint "Пункт меню «Установить ноду»"; fi
  if ss -tlnH '( sport = :443 )' 2>/dev/null | grep -q .; then
    good "Порт 443 слушается (Xray)"
  else
    bad "На порту 443 никто не слушает"
    hint "Нода не подключена в панели или в профиле нет inbound на 443"
  fi

  if [[ -z "$DOMAIN" ]]; then
    warn "Домен не задан — остальные проверки пропущены."
    return
  fi

  step "Домен $DOMAIN"
  ip=$(public_ip)
  ips=$(dig +short A "$DOMAIN" @8.8.8.8 2>/dev/null | grep -E '^[0-9.]+$')
  if [[ -z "$ips" ]]; then
    bad "У домена нет A-записи"
  elif [[ -n "$ip" ]] && grep -qx "$ip" <<<"$ips"; then
    good "A-запись указывает на этот сервер ($ip)"
  else
    warn "A-запись ($ips) не совпадает с IP сервера ($ip) — ок, если у сервера несколько IP"
  fi

  if curl -s -o /dev/null --max-time 5 --resolve "$DOMAIN:9444:127.0.0.1" "https://$DOMAIN:9444"; then
    exp=$(timeout 8 openssl s_client -connect 127.0.0.1:9444 -servername "$DOMAIN" </dev/null 2>/dev/null \
          | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
    good "Сертификат действителен${exp:+ (до $exp, продлевается сам)}"
  else
    bad "Сертификата нет или он недействителен"
    hint "Смотри логи Caddy: пункт меню «Логи»"
  fi

  step "Маскировка (как видит её РКН)"
  code=$(curl -s -o /dev/null --max-time 10 -w '%{http_code}' "http://$DOMAIN" 2>/dev/null)
  if [[ "$code" == "301" ]]; then good "HTTP (80) → редирект 301"; else bad "HTTP (80) отвечает '$code' вместо 301"; fi

  if curl -sI --max-time 10 "https://$DOMAIN" 2>/dev/null | grep -qi '^strict-transport-security'; then
    good "HTTPS (443) открывает сайт, HSTS есть"
  else
    bad "HTTPS (443) не открывает сайт-заглушку или нет HSTS"
    hint "Проверь в inbound: target 127.0.0.1:9443 и serverNames $DOMAIN"
  fi

  code=$(curl -s -o /dev/null --max-time 10 -w '%{http_code}' "https://$DOMAIN/no-such-page-$RANDOM" 2>/dev/null)
  if [[ "$code" == "404" ]]; then
    good "Несуществующая страница отдаёт 404, как у обычного сайта"
  else
    bad "Несуществующая страница отдаёт '$code' вместо 404"
    hint "Переустанови self-steal (пункт 3) — обновится Caddyfile"
  fi

  for ver in 1.2 1.3; do
    if timeout 10 openssl s_client -connect "$DOMAIN:443" -servername "$DOMAIN" "-tls${ver/./_}" </dev/null 2>/dev/null \
         | grep -q "TLSv$ver"; then
      good "TLS $ver поддерживается"
    else
      bad "TLS $ver не поддерживается"
    fi
  done

  if timeout 10 openssl s_client -connect "$DOMAIN:443" -noservername </dev/null 2>/dev/null \
       | openssl x509 -noout -text 2>/dev/null | grep -q "DNS:${DOMAIN}"; then
    good "Без SNI отдаётся сертификат $DOMAIN (как у обычного сайта)"
  else
    bad "Без SNI сервер обрывает соединение (сканеры подсети тебя не видят)"
    hint "Пункт меню «Установить / переустановить self-steal» — добавит default_sni"
  fi

  # Чужой SNI — именно так прощупывает детектор Reality (twitch.com и т.п.).
  # Нормальный веб-сервер отдаёт сертификат на любой SNI; если алерт — палево.
  if timeout 10 openssl s_client -connect "$DOMAIN:443" -servername twitch.com </dev/null 2>/dev/null \
       | openssl x509 -noout -text 2>/dev/null | grep -q "DNS:${DOMAIN}"; then
    good "Чужой SNI (twitch.com) отдаёт сертификат $DOMAIN — детектор не палит Reality"
  else
    bad "Чужой SNI обрывается TLS-алертом — детектор видит Reality"
    hint "Переустанови self-steal (пункт 3): новый Caddyfile-mask отдаёт сертификат на любой SNI"
  fi

  step "Файрвол"
  ufw_out=$(ufw status 2>/dev/null)
  if grep -q "Status: active" <<<"$ufw_out"; then good "Файрвол включён"; else bad "Файрвол выключен"; hint "Пункт меню «Настроить файрвол»"; fi
  if grep -Eq "^${NODE_PORT}(/tcp)?[[:space:]]+ALLOW[[:space:]]+Anywhere" <<<"$ufw_out"; then
    bad "Порт ноды $NODE_PORT открыт для всех"
    hint "Пункт меню «Настроить файрвол»"
  elif grep -Eq "^${NODE_PORT}(/tcp)?[[:space:]]+ALLOW[[:space:]]+${PANEL_IP//./\\.}" <<<"$ufw_out"; then
    good "Порт ноды $NODE_PORT открыт только для панели"
  else
    bad "Нет правила для порта ноды $NODE_PORT"
    hint "Пункт меню «Настроить файрвол»"
  fi

  echo
  if [[ $FAILS -eq 0 ]]; then
    echo -e "${C_GRN}${C_B}Всё работает.${C_0}"
  else
    echo -e "${C_RED}${C_B}Проблем: $FAILS.${C_0} Подсказки — под пунктами с ✘."
  fi
}

# ---------------------------------------------------------------------
#  Локализация
# ---------------------------------------------------------------------
localization_setup() {
  step "Настройка локализации en_US.UTF-8"
  warn "После успешного выполнения всех шагов сервер будет перезагружен, SSH-соединение прервётся."
  ask_yes "Настроить локализацию и перезагрузить сервер?" || return 0

  # Скрипт уже запущен от root (need_root), поэтому sudo не требуется.
  step "ШАГ 1. Обновление списков пакетов и установка пакета locales"
  apt update || { err "Не удалось обновить списки пакетов"; return 1; }
  apt install -y locales || { err "Не удалось установить пакет locales"; return 1; }

  step "ШАГ 2. Генерация локали en_US.UTF-8"
  locale-gen en_US.UTF-8 || { err "Не удалось сгенерировать локаль en_US.UTF-8"; return 1; }

  step "ШАГ 3. Установка локали по умолчанию для всей системы"
  update-locale LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 \
    || { err "Не удалось установить локаль по умолчанию"; return 1; }
  ok "Локаль en_US.UTF-8 установлена по умолчанию"

  step "ШАГ 4. Перезагрузка сервера для применения настроек"
  reboot || { err "Не удалось перезагрузить сервер. Выполни reboot вручную."; return 1; }
  exit 0
}

# ---------------------------------------------------------------------
#  Прочее
# ---------------------------------------------------------------------
show_logs() {
  echo
  echo "  1) Логи self-steal (Caddy)"
  echo "  2) Логи Remnanode"
  read -rp "Выбери: " c
  local name
  case "$c" in
    1) name="$CADDY_NAME" ;;
    2) name="$NODE_NAME" ;;
    *) return ;;
  esac
  echo -e "${C_YEL}Выход из логов — Ctrl+C${C_0}"
  sleep 1
  docker logs -f --tail 100 "$name"
}

restart_all() {
  step "Перезапуск"
  local n
  for n in "$CADDY_NAME" "$NODE_NAME"; do
    if docker inspect "$n" >/dev/null 2>&1; then
      docker restart "$n" >/dev/null && ok "$n перезапущен"
    fi
  done
}

update_script() {
  if [[ -z "$SCRIPT_URL" ]]; then
    warn "Ссылка для обновления не задана в скрипте (SCRIPT_URL)."
    return
  fi
  if curl -fsSL "$SCRIPT_URL" -o "$BIN.new"; then
    mv "$BIN.new" "$BIN" && chmod +x "$BIN"
    ok "Скрипт обновлён. Запусти mikhalich заново."
    exit 0
  else
    rm -f "$BIN.new"
    err "Не удалось скачать обновление"
  fi
}

full_install() {
  step "Полная установка ноды"
  info "Скрипт сам: обновит систему, поставит Docker, настроит файрвол"
  info "и поставит self-steal."
  ask_domain || return 1
  base_packages
  dns_check || return 1

  step "Обновление системы (может занять несколько минут)"
  apt-get update -y && apt-get upgrade -y

  docker_install || return 1
  firewall_setup
  selfsteal_core || return 1

  echo
  ok "Self-steal готов. Дальше: пункт «Установить ноду», затем «Проверить»."
}

# ---------------------------------------------------------------------
#  Multitest
# ---------------------------------------------------------------------
multitest_install() {
  step "Установка multitest"
  if curl -sL https://raw.githubusercontent.com/saveksme/multitest/master/multitest.sh -o /usr/local/bin/multitest \
     && [[ -s /usr/local/bin/multitest ]] && chmod +x /usr/local/bin/multitest; then
    ok "Установлено! Запуск: multitest"
    echo
    ask_yes "Запустить multitest сейчас?" && multitest
  else
    err "Не удалось скачать multitest"
    rm -f /usr/local/bin/multitest
    return 1
  fi
}

# ---------------------------------------------------------------------
#  Меню
# ---------------------------------------------------------------------
header() {
  clear
  echo -e "${C_CYN}${C_B}"
  echo "  ╔══════════════════════════════════════╗"
  echo "  ║      MIKHALICH — настройка ноды      ║"
  echo "  ╚══════════════════════════════════════╝"
  echo -e "${C_0}"
  echo -e "  Домен:      ${DOMAIN:-${C_YEL}не задан${C_0}}"
  echo -e "  Панель:     $PANEL_IP   порт ноды: $NODE_PORT"
  if command -v docker >/dev/null 2>&1; then
    echo -e "  Self-steal: $(container_state "$CADDY_NAME")"
    echo -e "  Remnanode:  $(container_state "$NODE_NAME")"
    [[ -n "$SITE_TEMPLATE" ]] && echo -e "  Сайт:       $(site_label "$SITE_TEMPLATE")"
  else
    echo -e "  Docker:     ${C_YEL}не установлен${C_0}"
  fi
  echo
  echo "   1) Полная установка (всё сразу)"
  echo "   2) Установить / обновить Docker"
  echo "   3) Установить / переустановить self-steal"
  echo "   4) Установить ноду (Remnanode)"
  echo "   5) Настроить файрвол"
  echo "   6) Проверить, всё ли работает"
  echo "   7) Логи"
  echo "   8) Перезапустить сервисы"
  echo "   9) Удалить self-steal"
  echo "  10) Установить multitest"
  echo "  11) Сменить сайт-маскировку"
  echo "  12) Загрузить свой сайт"
  [[ -n "$SCRIPT_URL" ]] && echo "  13) Обновить скрипт"
  echo "  14) Настроить локализацию en_US.UTF-8 и перезагрузить сервер"
  echo "  15) Установить fail2ban (защита SSH от перебора)"
  echo "   0) Выход"
  echo
}

main_menu() {
  local c
  while true; do
    header
    read -rp "Выбери пункт и нажми Enter: " c
    case "$c" in
      1)  full_install ;;
      2)  base_packages; docker_update ;;
      3)  selfsteal_install ;;
      4)  node_install ;;
      5)  base_packages; firewall_setup ;;
      6)  base_packages; check_all ;;
      7)  show_logs ;;
      8)  restart_all ;;
      9)  selfsteal_remove ;;
      10) multitest_install ;;
      11) site_choose ;;
      12) site_upload ;;
      13) update_script ;;
      14) localization_setup ;;
      15) fail2ban_install ;;
      0|q|Q) clear; exit 0 ;;
      *)  continue ;;
    esac
    pause
  done
}

# ---------------------------------------------------------------------
#  fail2ban (защита SSH от перебора паролей)
# ---------------------------------------------------------------------
fail2ban_install() {
  step "Установка fail2ban (защита SSH)"
  apt-get update -qq >/dev/null 2>&1
  apt-get install -y -qq fail2ban >/dev/null 2>&1 || { err "Не удалось установить fail2ban"; return 1; }
  cat > /etc/fail2ban/jail.local <<EOF
# Сгенерировано mikhalich.sh. Банит только перебор SSH — VPN (443/51030) не трогается.
[DEFAULT]
bantime = 4h
findtime = 10m
maxretry = 3
ignoreip = 127.0.0.1/8 ::1 ${PANEL_IP}

[sshd]
enabled = true
maxretry = 3
bantime = 4h
EOF
  systemctl enable --now fail2ban >/dev/null 2>&1
  sleep 3
  if systemctl is-active --quiet fail2ban; then
    ok "fail2ban работает. Активный джейл: sshd (VPN-трафик не трогается)"
    info "Статус: fail2ban-client status sshd"
  else
    err "fail2ban не запустился — смотри: journalctl -u fail2ban"
    return 1
  fi
}

# ---------------------------------------------------------------------
#  Старт
# ---------------------------------------------------------------------
need_root
install_self
trap 'echo' INT   # Ctrl+C выходит из логов, но не из меню

case "${1:-}" in
  check) base_packages >/dev/null; check_all ;;
  *)     main_menu ;;
esac
