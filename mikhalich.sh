#!/usr/bin/env bash
# =====================================================================
#  mikhalich — меню настройки ноды Remnawave (self-steal + Remnanode)
#  Ubuntu 22.04 / 24.04
#
#  Первый запуск:  bash mikhalich.sh
#  Дальше:         mikhalich
#  Быстрая проверка без меню:  mikhalich check
# =====================================================================

VERSION="1.4.4"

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
SITE_TEMPLATE=""   # blog / bench / kitchen / custom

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
decoy_blog() {
  local d="$1"
  cat > "$d/404.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Не найдено — Полевые заметки</title>
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<div class="page">
<header class="site">
  <a class="name" href="/">Полевые заметки</a>
  <nav><a href="/">Записи</a><a href="/about.html">Обо мне</a></nav>
</header>
<h1>Такой страницы нет</h1>
<p>Возможно, я её удалил или переименовал. Все записи есть <a href="/">на главной</a>.</p>
</div>
</body>
</html>
DECOY_EOF
  cat > "$d/about.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Обо мне — Полевые заметки</title>
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<div class="page">
<header class="site">
  <a class="name" href="/">Полевые заметки</a>
  <nav><a href="/">Записи</a><a href="/about.html">Обо мне</a></nav>
</header>

<h1>Обо мне</h1>
<p>Меня зовут Илья. Работаю с базами данных, а в свободное время чиню то, что другие выбросили бы, и иногда снимаю.</p>
<p>Сайт сделан руками: несколько HTML-файлов и одна таблица стилей. Ни счётчиков, ни комментариев, ни рекламы здесь нет.</p>
<p>Раньше здесь были комментарии, но их заспамили боты, и я их отключил.</p>

<footer><a href="/">← ко всем записям</a></footer>
</div>
</body>
</html>
DECOY_EOF
  cat > "$d/favicon.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect width="32" height="32" fill="#fbfaf7"/><path d="M7 25 L16 7 L25 25 Z" fill="none" stroke="#2b5d3a" stroke-width="2.5" stroke-linejoin="round"/><path d="M12 25 L16 17 L20 25" fill="none" stroke="#2b5d3a" stroke-width="2" stroke-linejoin="round"/></svg>
DECOY_EOF
  cat > "$d/film.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Первая плёнка за пятнадцать лет — Полевые заметки</title>
<meta name="description" content="Зенит-Е, Гелиос-44 и Kodak ColorPlus 200: что получилось с первой плёнки.">
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<div class="page">
<header class="site">
  <a class="name" href="/">Полевые заметки</a>
  <nav><a href="/">Записи</a><a href="/about.html">Обо мне</a></nav>
</header>

<article>
<h1>Первая плёнка за пятнадцать лет</h1>
<span class="date">2026-08-23</span>

<p>Разбирали антресоли у родителей и нашли отцовский «Зенит-Е» с «Гелиосом-44». Затвор щёлкает, шторки целые, плёнку протягивает. Я решил, что это знак.</p>

<h2>Плёнка и проявка</h2>
<p>Купил Kodak ColorPlus 200: дешевле цветной сейчас, кажется, нет. Проявил и отсканировал в лаборатории за 700 рублей. Сканы пришли через неделю обычными JPEG, примерно 3000 пикселей по длинной стороне.</p>

<h2>Что пошло не так</h2>
<p>Экспонометр. В «Зените-Е» он селеновый, с батарейкой не связан, и за полвека врёт как хочет. Первые десять кадров я снимал по нему, и они почти все пересвечены. Потом поставил на телефон приложение-экспонометр и снимал по нему. Стало заметно лучше.</p>
<p>Ещё одна мелочь: у «Гелиоса» предварительная установка диафрагмы. Если забыть довернуть кольцо перед спуском, снимешь на открытой. Так я «потерял» пару кадров, где хотел резкость по всей глубине.</p>

<h2>Что получилось</h2>
<p>Одиннадцать нормальных кадров из тридцати шести. Два из них мне правда нравятся: соседский двор с бельём на верёвках и электричка на платформе в Перхушково. У «Гелиоса» на открытой характерный закрученный фон. Теперь понятно, почему его до сих пор покупают.</p>

<p>Уже зарядил вторую плёнку, на этот раз чёрно-белую. Попробую проявить сам: говорят, это проще, чем кажется.</p>
</article>

<footer><a href="/">← ко всем записям</a></footer>
</div>
</body>
</html>
DECOY_EOF
  cat > "$d/index.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Полевые заметки</title>
<meta name="description" content="Личные заметки: старое железо, плёнка, всякое по мелочи.">
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<div class="page">
<header class="site">
  <a class="name" href="/">Полевые заметки</a>
  <nav><a href="/">Записи</a><a href="/about.html">Обо мне</a></nav>
</header>

<p>Пишу сюда, когда что-то починил, разобрался или просто хочу запомнить. Пишу редко.</p>

<ul class="posts">
  <li>
    <span class="date">2026-08-23</span><br>
    <a href="/film.html">Первая плёнка за пятнадцать лет</a>
    <p>Достал с антресолей отцовский «Зенит-Е», зарядил ColorPlus и пошёл гулять. Из 36 кадров нормальных вышло одиннадцать.</p>
  </li>
  <li>
    <span class="date">2026-03-02</span><br>
    <a href="/plain-text.html">Почему я веду заметки в обычных текстовых файлах</a>
    <p>Перепробовал четыре приложения и вернулся к папке с .md-файлами. Объясняю, почему.</p>
  </li>
  <li>
    <span class="date">2025-11-16</span><br>
    <a href="/x220.html">ThinkPad X220: вторая жизнь за 4000 рублей</a>
    <p>Купил на Авито ноутбук 2011 года, поменял диск, память и термопасту. Пишу этот текст на нём.</p>
  </li>
</ul>

<footer>Илья, 2025–2026</footer>
</div>
</body>
</html>
DECOY_EOF
  cat > "$d/plain-text.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Почему я веду заметки в обычных текстовых файлах — Полевые заметки</title>
<meta name="description" content="Заметки в папке с markdown-файлами вместо приложений: что получилось за полтора года.">
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<div class="page">
<header class="site">
  <a class="name" href="/">Полевые заметки</a>
  <nav><a href="/">Записи</a><a href="/about.html">Обо мне</a></nav>
</header>

<article>
<h1>Почему я веду заметки в обычных текстовых файлах</h1>
<span class="date">2026-03-02</span>

<p>За последние лет пять я сменил четыре приложения для заметок. Каждый раз всё заканчивалось одинаково: экспорт кривой, половина форматирования теряется, вложения отдельно. Полтора года назад я сдался и сделал самое скучное, что можно было придумать: одна папка и в ней файлы <code>.md</code>.</p>

<h2>Как это устроено</h2>
<p>Структура почти плоская:</p>
<pre><code>notes/
  inbox.md
  2026-02-27 стиральная машина ошибка E21.md
  рецепты.md
  книги.md
  x220.md
  ...</code></pre>
<p>Дата в имени нужна только тем заметкам, которые привязаны ко времени. Всё новое сначала попадает в <code>inbox.md</code>, а раз в неделю я его разбираю. Если честно, раз в две.</p>

<h2>Поиск</h2>
<p>Самое неожиданное: <code>grep</code> оказался удобнее любого поиска в приложениях. Он быстрый, понятный и не пытается угадать, что я имел в виду.</p>
<pre><code>grep -ril "гарантия" notes/</code></pre>
<p>На телефоне поиск похуже, но я там в основном дописываю, а не ищу.</p>

<h2>Синхронизация</h2>
<p>Папка синхронизируется между ноутбуком, телефоном и старым компьютером через Syncthing. Облака нет и аккаунта тоже нет. Конфликты бывают пару раз в месяц: появляется второй файл с пометкой <code>sync-conflict</code>, я сравниваю их руками и один удаляю.</p>

<h2>Чего не хватает</h2>
<p>Картинок. Они лежат в соседней папке <code>img/</code>, и в тексте на них ссылки, но на телефоне эти ссылки не открываются. Ещё нет напоминаний. Для них у меня отдельный календарь, и, наверное, так и правильно.</p>

<p>В общем, ничего революционного. Просто файлы, которые откроются и через двадцать лет.</p>
</article>

<footer><a href="/">← ко всем записям</a></footer>
</div>
</body>
</html>
DECOY_EOF
  cat > "$d/style.css" <<'DECOY_EOF'
html { font-size: 18px; }
body {
  margin: 0;
  background: #fbfaf7;
  color: #222;
  font-family: Georgia, "Times New Roman", serif;
  line-height: 1.6;
}
.page { max-width: 640px; margin: 0 auto; padding: 32px 20px 60px; }
header.site { border-bottom: 1px solid #ddd; padding-bottom: 14px; margin-bottom: 32px; }
header.site a.name { font-size: 1.3rem; font-weight: bold; color: #222; text-decoration: none; }
header.site nav { margin-top: 4px; font-size: .9rem; }
header.site nav a { color: #666; margin-right: 14px; }
a { color: #1a5a96; }
a:visited { color: #6b3f8f; }
h1 { font-size: 1.6rem; line-height: 1.25; margin: 0 0 6px; }
h2 { font-size: 1.15rem; margin-top: 1.8em; }
.date { font-family: Menlo, Consolas, monospace; font-size: .8rem; color: #888; }
ul.posts { list-style: none; padding: 0; }
ul.posts li { margin-bottom: 22px; }
ul.posts a { font-size: 1.1rem; }
ul.posts p { margin: 4px 0 0; color: #555; font-size: .95rem; }
code { font-family: Menlo, Consolas, monospace; font-size: .85em; background: #eeece6; padding: 1px 4px; }
pre { background: #eeece6; padding: 12px; overflow-x: auto; font-size: .8rem; line-height: 1.45; }
pre code { background: none; padding: 0; }
blockquote { margin: 1em 0; padding-left: 14px; border-left: 3px solid #ccc; color: #555; }
footer { margin-top: 48px; padding-top: 14px; border-top: 1px solid #ddd; font-size: .8rem; color: #888; }
DECOY_EOF
  cat > "$d/x220.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>ThinkPad X220: вторая жизнь за 4000 рублей — Полевые заметки</title>
<meta name="description" content="Как я восстановил ThinkPad X220 2011 года: SSD, память, термопаста, батарея.">
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<div class="page">
<header class="site">
  <a class="name" href="/">Полевые заметки</a>
  <nav><a href="/">Записи</a><a href="/about.html">Обо мне</a></nav>
</header>

<article>
<h1>ThinkPad X220: вторая жизнь за 4000 рублей</h1>
<span class="date">2025-11-16</span>

<p>Давно хотел маленький ноутбук для текста, чтобы в нём не было ничего лишнего. Новые в этом размере стоят как подержанная машина, поэтому полез на Авито. X220 нашёлся за 4000: i5 второго поколения, 4 ГБ памяти, жёсткий диск на 320 ГБ, родная батарея, которая держала минут двадцать.</p>

<h2>Что поменял</h2>
<ul>
  <li><b>Диск.</b> Поставил самый дешёвый SATA SSD на 256 ГБ. Это даёт больше всего: система грузится секунд за пятнадцать вместо полутора минут.</li>
  <li><b>Память.</b> Докупил вторую планку DDR3 на 4 ГБ, стало 8. Для браузера и редактора хватает с запасом.</li>
  <li><b>Термопаста.</b> Старая высохла в камень, вентилятор выл даже в простое. Чтобы добраться до кулера, нужно снять клавиатуру и подлокотник. Винты подписаны на днище значками, и это очень выручает.</li>
  <li><b>Батарея.</b> Взял неоригинальную на 6 ячеек. Держит около четырёх часов. Будем смотреть, сколько протянет.</li>
</ul>

<h2>Что оставил как есть</h2>
<p>Экран. Он здесь TN с разрешением 1366×768, и под углом цвета уплывают. Есть версии с IPS, и можно поменять матрицу, но мне для текста хватает. Клавиатура старая, семирядная, ради неё такие ноутбуки и покупают. Две кнопки слегка залипали, помогли ватная палочка и изопропиловый спирт.</p>

<h2>Итог</h2>
<p>Вместе с запчастями вышло около 7500 рублей. Ноутбук тяжеловат, и экран так себе, но печатать на нём одно удовольствие, и сломать его, кажется, невозможно. Этот текст написан на нём.</p>

<blockquote>Если будете покупать: проверьте, что все защёлки на крышке целые, и спросите про BIOS-пароль. Сбросить его на этой модели не так просто.</blockquote>
</article>

<footer><a href="/">← ко всем записям</a></footer>
</div>
</body>
</html>
DECOY_EOF
}

decoy_bench() {
  local d="$1"
  cat > "$d/404.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>not found | bench notes</title>
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<header>
  <a class="title" href="/">bench notes</a>
  <nav><a href="/">posts</a><a href="/about.html">about</a></nav>
</header>
<hr>
<main>
<h1>404</h1>
<p>Nothing here. Try the <a href="/">post list</a>.</p>
</main>
</body>
</html>
DECOY_EOF
  cat > "$d/about.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>about | bench notes</title>
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<header>
  <a class="title" href="/">bench notes</a>
  <nav><a href="/">posts</a><a href="/about.html">about</a></nav>
</header>
<hr>
<main>
<h1>about</h1>
<p>Hobbyist, not an engineer. I fix old audio gear and test equipment, mostly things from flea markets and relatives' garages.</p>
<p>The bench: an old analog scope and a cheap digital one, a temperature-controlled iron, a hot air station I mostly use for heat shrink, and too many boxes of salvaged parts.</p>
<p>None of what's written here is advice. Mains voltage and big filter capacitors can hurt you. Please be careful.</p>
</main>
<footer><a href="/">&larr; all posts</a></footer>
</body>
</html>
DECOY_EOF
  cat > "$d/bench-supply.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>A cheap bench supply, measured | bench notes</title>
<meta name="description" content="Measuring ripple, accuracy and turn-on behaviour of an inexpensive 30 V / 5 A switching bench power supply.">
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<header>
  <a class="title" href="/">bench notes</a>
  <nav><a href="/">posts</a><a href="/about.html">about</a></nav>
</header>
<hr>
<main>
<h1>A cheap bench supply, measured</h1>
<p class="meta">2026-07-11</p>

<p>I bought one of the generic 30&nbsp;V / 5&nbsp;A switching bench supplies sold under a dozen different brand names. My old linear supply is heavy and only does 2&nbsp;A, so I wanted something for higher-current work. Before trusting it with anything I care about, I measured it.</p>

<h2>Setup</h2>
<p>Load: an electronic load in constant-current mode. Voltage: a handheld multimeter I trust more than the supply's display. Ripple: a scope at 20&nbsp;MHz bandwidth limit, measured with a short ground spring rather than the long ground lead.</p>

<h2>Display accuracy</h2>
<table>
  <tr><th>Set</th><th>Display</th><th>Meter</th></tr>
  <tr><td>3.30 V</td><td>3.30 V</td><td>3.27 V</td></tr>
  <tr><td>5.00 V</td><td>5.00 V</td><td>4.96 V</td></tr>
  <tr><td>12.00 V</td><td>12.00 V</td><td>11.93 V</td></tr>
  <tr><td>24.00 V</td><td>24.00 V</td><td>23.86 V</td></tr>
</table>
<p>It consistently reads about half a percent high. It's close enough for most things. When it matters I check with the meter anyway.</p>

<h2>Ripple</h2>
<p>At 12&nbsp;V I saw roughly 15&nbsp;mV peak-to-peak with no load and around 40&nbsp;mV at 2&nbsp;A, mostly switching spikes. That's fine for motors, LEDs and charging. For audio or anything analog and sensitive I'll keep using the linear supply.</p>

<h2>Turn-on overshoot</h2>
<p>This was the main thing I wanted to check. I set it to 5&nbsp;V, disconnected the output, and toggled the mains switch. I saw no visible overshoot on the scope. Toggling the output enable button was also clean. Good.</p>

<h2>Annoyances</h2>
<ul>
  <li>The fan runs at full speed all the time and is loud.</li>
  <li>The rotary encoders skip a step now and then if you turn them fast.</li>
  <li>The banana jacks are a bit loose. I'll probably replace them.</li>
</ul>

<p>Overall it's worth the money as a second supply. I just wouldn't make it the only one on the bench.</p>
</main>
<footer><a href="/">&larr; all posts</a></footer>
</body>
</html>
DECOY_EOF
  cat > "$d/favicon.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect width="32" height="32" rx="4" fill="#1d1d1d"/><path d="M4 18 H10 L13 10 L19 24 L22 16 H28" fill="none" stroke="#e8a03a" stroke-width="2.5" stroke-linejoin="round" stroke-linecap="round"/></svg>
DECOY_EOF
  cat > "$d/index.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>bench notes</title>
<meta name="description" content="Notes from a hobby electronics bench: repairs, measurements, small projects.">
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<header>
  <a class="title" href="/">bench notes</a>
  <nav><a href="/">posts</a><a href="/about.html">about</a></nav>
</header>
<hr>
<main>
<p>Repairs, measurements and the occasional small build. Mostly so I can find my own notes again.</p>

<ul class="posts">
  <li><time>2026-07-11</time><a href="/bench-supply.html">A cheap bench supply, measured</a></li>
  <li><time>2026-01-29</time><a href="/receiver.html">Recapping a late-70s stereo receiver</a></li>
</ul>
</main>
<footer>No tracking, no comments. Written in a text editor, served as plain files.</footer>
</body>
</html>
DECOY_EOF
  cat > "$d/receiver.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Recapping a late-70s stereo receiver | bench notes</title>
<meta name="description" content="Replacing electrolytic capacitors, setting bias and cleaning controls on an old stereo receiver.">
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<header>
  <a class="title" href="/">bench notes</a>
  <nav><a href="/">posts</a><a href="/about.html">about</a></nav>
</header>
<hr>
<main>
<h1>Recapping a late-70s stereo receiver</h1>
<p class="meta">2026-01-29 &middot; about 6 evenings</p>

<p>My uncle's receiver had been sitting in a garage for about ten years. It powered up and played, but the left channel crackled, both volume and balance pots were scratchy, and half the dial lamps were dead. Nothing dramatic. It's a good candidate for a weekend that turns into two weeks.</p>

<h2>First power-up</h2>
<p>I didn't plug it straight into the wall. It went through a dim-bulb tester first (a 60&nbsp;W incandescent in series with mains). The bulb flashed and then settled to a faint glow, which suggested no dead short anywhere. Only after that did I try it with a variac.</p>

<h2>Capacitors</h2>
<p>I replaced all the electrolytics except the two big filter cans. Those measured fine for capacitance and ESR, and replacements in the same form factor are expensive. In total I swapped 47 caps. I made a BOM from the service manual and checked every value against the board, because the manual was wrong in two places.</p>

<table>
  <tr><th>Section</th><th>Caps replaced</th><th>Notes</th></tr>
  <tr><td>Power supply (small)</td><td>8</td><td>two were visibly bulging</td></tr>
  <tr><td>Phono / tone</td><td>14</td><td>used film caps for the coupling ones</td></tr>
  <tr><td>Driver / output</td><td>11</td><td></td></tr>
  <tr><td>Tuner</td><td>14</td><td>left the tuner alignment alone</td></tr>
</table>

<h2>Bias and offset</h2>
<p>After the recap I set the idle current and DC offset per the service manual: I let the unit warm up for 20 minutes and adjusted the bias with no signal. Offset ended up under 10&nbsp;mV on both channels, which is fine.</p>

<h2>Controls and lamps</h2>
<p>Contact cleaner fixed the scratchy pots. I worked each one about fifty times end to end. I replaced the dial lamps with warm-white LEDs. That turned out to be a mistake: they're too even and too blue next to the original amber look. I'll go back to incandescent ones and just run them at lower voltage.</p>

<p class="note">If you do this yourself: photograph every board before removing anything. Some caps sit in odd orientations, and silkscreen polarity marks on old boards aren't always trustworthy.</p>

<p>It now lives in the living room and sounds great. The crackle is gone. It was a cracked solder joint on a driver transistor, not a capacitor at all, as it so often is.</p>
</main>
<footer><a href="/">&larr; all posts</a></footer>
</body>
</html>
DECOY_EOF
  cat > "$d/style.css" <<'DECOY_EOF'
body {
  margin: 0;
  background: #fff;
  color: #1d1d1d;
  font: 16px/1.65 -apple-system, "Segoe UI", Helvetica, Arial, sans-serif;
}
main, header, footer { max-width: 700px; margin: 0 auto; padding: 0 18px; }
header { padding-top: 26px; padding-bottom: 8px; display: flex; flex-wrap: wrap; align-items: baseline; justify-content: space-between; gap: 8px; }
header .title { font-family: "Courier New", Courier, monospace; font-weight: bold; font-size: 1.25rem; color: #1d1d1d; text-decoration: none; }
header nav a { font-size: .9rem; margin-left: 16px; color: #555; }
hr { border: 0; border-top: 1px dashed #bbb; max-width: 700px; margin: 0 auto 26px; }
a { color: #b4451f; }
h1 { font-size: 1.55rem; line-height: 1.3; margin: 0 0 4px; }
h2 { font-size: 1.1rem; margin-top: 2em; font-family: "Courier New", Courier, monospace; }
.meta { color: #888; font-size: .85rem; margin-bottom: 22px; }
table { border-collapse: collapse; margin: 12px 0; font-size: .9rem; width: 100%; }
th, td { border: 1px solid #ddd; padding: 5px 9px; text-align: left; }
th { background: #f4f4f4; }
.posts { list-style: none; padding: 0; margin: 0; }
.posts li { display: flex; gap: 16px; padding: 7px 0; border-bottom: 1px solid #eee; }
.posts time { color: #888; font-family: "Courier New", Courier, monospace; font-size: .9rem; flex: none; }
.note { background: #fff8e5; border-left: 3px solid #e0b040; padding: 8px 12px; font-size: .92rem; }
footer { color: #999; font-size: .8rem; padding-top: 40px; padding-bottom: 40px; }
@media (max-width: 480px) { .posts li { flex-direction: column; gap: 0; } header nav a { margin-left: 0; margin-right: 14px; } }
DECOY_EOF
}

decoy_kitchen() {
  local d="$1"
  cat > "$d/404.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Не найдено — Кухонная тетрадь</title>
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<div class="wrap">
<div class="top">
  <a class="home" href="/">Кухонная тетрадь</a><br>
  <span class="sub">рецепты, которые получаются</span>
</div>
<h1>Здесь пусто</h1>
<p>Такого рецепта в тетради нет. <a href="/">Вернуться к списку</a>.</p>
</div>
</body>
</html>
DECOY_EOF
  cat > "$d/borsch.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Борщ без спешки — Кухонная тетрадь</title>
<meta name="description" content="Борщ на говяжьем бульоне: пропорции на 3-литровую кастрюлю и порядок закладки.">
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<div class="wrap">
<div class="top">
  <a class="home" href="/">Кухонная тетрадь</a><br>
  <span class="sub">рецепты, которые получаются</span>
</div>

<h1>Борщ без спешки</h1>
<p class="info">Кастрюля 4 л · примерно 8 тарелок · 2,5 часа, из них активно минут 40</p>

<h2>Продукты</h2>
<ul class="ingr">
  <li><span>Говядина на кости</span><span>500–600 г</span></li>
  <li><span>Вода</span><span>3 л</span></li>
  <li><span>Свёкла</span><span>2 средние (~400 г)</span></li>
  <li><span>Капуста белокочанная</span><span>300 г</span></li>
  <li><span>Картофель</span><span>3 шт.</span></li>
  <li><span>Морковь</span><span>1 шт.</span></li>
  <li><span>Лук</span><span>1 шт.</span></li>
  <li><span>Томатная паста</span><span>2 ст. л.</span></li>
  <li><span>Уксус 9% или лимонный сок</span><span>1 ч. л.</span></li>
  <li><span>Чеснок</span><span>2–3 зубчика</span></li>
  <li><span>Лавровый лист, перец горошком, соль</span><span>по вкусу</span></li>
  <li><span>Укроп, сметана</span><span>к подаче</span></li>
</ul>

<h2>Как готовлю</h2>
<ol class="steps">
  <li>Мясо залить холодной водой, довести до кипения и снять пену. Варить на слабом огне 1,5 часа, чтобы еле булькало. Посолить в середине.</li>
  <li>Пока варится бульон, натереть свёклу на крупной тёрке и тушить её на сковороде с ложкой масла, томатной пастой и уксусом минут 15. Уксус нужен, чтобы свёкла не побурела, и его вкус потом не чувствуется.</li>
  <li>На другой сковороде обжарить лук и морковь до мягкости.</li>
  <li>Достать мясо, снять с кости и нарезать. В бульон положить картофель кубиками, через 10 минут добавить нашинкованную капусту.</li>
  <li>Когда картофель почти готов, вернуть мясо и добавить зажарку и свёклу. Положить лавровый лист и перец. Дать покипеть 5 минут.</li>
  <li>Выключить огонь, выдавить чеснок, накрыть крышкой и оставить минимум на полчаса.</li>
</ol>

<p class="aside">Главное здесь не спешить с бульоном и дать борщу настояться. На второй день он всегда вкуснее, чем в первый.</p>

<p class="bottom"><a href="/">← все рецепты</a></p>
</div>
</body>
</html>
DECOY_EOF
  cat > "$d/bread.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Хлеб на закваске — Кухонная тетрадь</title>
<meta name="description" content="Пшеничный хлеб на закваске в чугунной кастрюле: пропорции, растяжки, холодная расстойка.">
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<div class="wrap">
<div class="top">
  <a class="home" href="/">Кухонная тетрадь</a><br>
  <span class="sub">рецепты, которые получаются</span>
</div>

<h1>Хлеб на закваске</h1>
<p class="info">1 буханка ~800 г · начинать вечером, печь на следующий день</p>

<h2>Продукты</h2>
<ul class="ingr">
  <li><span>Пшеничная мука хлебопекарная</span><span>500 г</span></li>
  <li><span>Вода тёплая</span><span>350 г</span></li>
  <li><span>Активная закваска (100% влажности)</span><span>100 г</span></li>
  <li><span>Соль</span><span>10 г</span></li>
</ul>

<h2>Как пеку</h2>
<ol class="steps">
  <li>Утром покормить закваску. Она готова, когда за 4–6 часов вырастет в два раза и кусочек всплывает в воде.</li>
  <li>Смешать муку и 320 г воды до однородности и оставить на час (автолиз).</li>
  <li>Добавить закваску, соль и оставшиеся 30 г воды. Мять руками в миске минут пять, пока всё не соберётся.</li>
  <li>Следующие 2–3 часа каждые 30–40 минут делать растяжки и складывания: поднять край теста, растянуть и сложить к центру, повернуть миску, повторить 4 раза. Всего 4 серии.</li>
  <li>Когда тесто стало гладким, выросло примерно на половину и на поверхности видны пузыри, сформовать тугой шар и уложить в корзинку, посыпанную мукой, швом вверх.</li>
  <li>Накрыть пакетом и убрать в холодильник на ночь, на 10–14 часов.</li>
  <li>Разогреть духовку до 250°C вместе с чугунной кастрюлей, минимум 45 минут. Перевернуть тесто на пергамент, сделать надрез, переложить в кастрюлю.</li>
  <li>20 минут печь под крышкой, затем снять крышку, убавить до 230°C и печь ещё 20–25 минут до тёмной корки.</li>
  <li>Дать остыть на решётке хотя бы час, иначе мякиш будет липким.</li>
</ol>

<p class="aside">Первые три буханки у меня были плоскими. Почти всегда это недобродившее тесто: на шаге с растяжками лучше смотреть на тесто, а не на часы. Зимой у меня этот этап занимает на час больше.</p>

<p class="bottom"><a href="/">← все рецепты</a></p>
</div>
</body>
</html>
DECOY_EOF
  cat > "$d/favicon.svg" <<'DECOY_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect width="32" height="32" rx="6" fill="#8c2f1b"/><path d="M6 15 H26 L24 25 H8 Z" fill="#f6f0e4"/><path d="M11 12 C11 9 13 9 13 6 M16 12 C16 9 18 9 18 6 M21 12 C21 9 23 9 23 6" fill="none" stroke="#f6f0e4" stroke-width="1.8" stroke-linecap="round"/></svg>
DECOY_EOF
  cat > "$d/index.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Кухонная тетрадь</title>
<meta name="description" content="Домашние рецепты, проверенные много раз: борщ, хлеб на закваске, сырники.">
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<div class="wrap">
<div class="top">
  <a class="home" href="/">Кухонная тетрадь</a><br>
  <span class="sub">рецепты, которые получаются</span>
</div>

<p>Сюда я переписываю рецепты из маминой тетради и из своих черновиков. Правило одно: рецепт попадает сюда только после того, как я приготовил его хотя бы раз пять и он получился.</p>

<div class="cat">
  <h2>Супы</h2>
  <ul>
    <li><a href="/borsch.html">Борщ без спешки</a> <small>· 2,5 часа</small></li>
  </ul>
</div>

<div class="cat">
  <h2>Выпечка</h2>
  <ul>
    <li><a href="/bread.html">Хлеб на закваске</a> <small>· два дня, но рук минут на тридцать</small></li>
  </ul>
</div>

<div class="cat">
  <h2>Завтраки</h2>
  <ul>
    <li><a href="/syrniki.html">Сырники, которые не разваливаются</a> <small>· 30 минут</small></li>
  </ul>
</div>

<p class="bottom">Обновляется, когда дохожу. Последний раз: сентябрь 2026.</p>
</div>
</body>
</html>
DECOY_EOF
  cat > "$d/style.css" <<'DECOY_EOF'
body {
  margin: 0;
  background: #f6f0e4;
  color: #2d2620;
  font-family: "PT Serif", Georgia, serif;
  font-size: 17px;
  line-height: 1.6;
}
.wrap { max-width: 680px; margin: 0 auto; padding: 0 20px 50px; }
.top { padding: 28px 0 18px; border-bottom: 2px solid #2d2620; margin-bottom: 28px; }
.top a.home { color: #2d2620; text-decoration: none; font-size: 1.5rem; font-weight: bold; }
.top .sub { color: #7a6a58; font-style: italic; font-size: .95rem; }
a { color: #8c2f1b; }
h1 { font-size: 1.7rem; line-height: 1.25; margin: 0 0 6px; }
h2 { font-size: 1.15rem; margin: 1.8em 0 .5em; text-transform: uppercase; letter-spacing: .05em; color: #6d4a2f; }
.info { color: #7a6a58; font-size: .9rem; margin-bottom: 18px; }
ul.ingr { padding-left: 0; list-style: none; border-top: 1px dotted #b8a68f; }
ul.ingr li { display: flex; justify-content: space-between; gap: 12px; border-bottom: 1px dotted #b8a68f; padding: 5px 0; }
ul.ingr li span:last-child { color: #6d4a2f; white-space: nowrap; }
ol.steps li { margin-bottom: 10px; }
.cat { margin-bottom: 26px; }
.cat h2 { margin-top: 0; }
.cat ul { padding-left: 18px; margin: 0; }
.cat li { margin-bottom: 4px; }
.cat li small { color: #7a6a58; }
.aside { background: #efe5d2; padding: 12px 14px; font-size: .95rem; margin-top: 20px; }
.bottom { margin-top: 44px; font-size: .85rem; color: #7a6a58; }
DECOY_EOF
  cat > "$d/syrniki.html" <<'DECOY_EOF'
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Сырники, которые не разваливаются — Кухонная тетрадь</title>
<meta name="description" content="Сырники из творога 9% с минимумом муки: пропорции и как жарить.">
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<div class="wrap">
<div class="top">
  <a class="home" href="/">Кухонная тетрадь</a><br>
  <span class="sub">рецепты, которые получаются</span>
</div>

<h1>Сырники, которые не разваливаются</h1>
<p class="info">10–12 штук · 30 минут</p>

<h2>Продукты</h2>
<ul class="ingr">
  <li><span>Творог 9%, сухой, не пастообразный</span><span>500 г</span></li>
  <li><span>Яйцо</span><span>1 шт.</span></li>
  <li><span>Мука</span><span>2–3 ст. л. + на обвалку</span></li>
  <li><span>Сахар</span><span>1–2 ст. л.</span></li>
  <li><span>Соль</span><span>щепотка</span></li>
  <li><span>Масло для жарки</span><span>2–3 ст. л.</span></li>
</ul>

<h2>Как делаю</h2>
<ol class="steps">
  <li>Если творог влажный, отжать его через марлю. Это самое важное: из мокрого творога сырники расплывутся, сколько муки ни добавляй.</li>
  <li>Размять творог вилкой с яйцом, сахаром и солью. Добавить муку по ложке, пока масса не перестанет липнуть к рукам.</li>
  <li>Скатать шарики размером с грецкий орех, обвалять в муке и прижать ладонью до толщины примерно 1,5 см.</li>
  <li>Жарить на среднем огне по 3–4 минуты с каждой стороны. Под крышкой они пропекаются внутри, и края не подгорают.</li>
</ol>

<p class="aside">С изюмом тоже хорошо, только изюм надо заранее замочить и обсушить. А вот манку в сырники я не кладу: с ней они получаются скорее как запеканка.</p>

<p class="bottom"><a href="/">← все рецепты</a></p>
</div>
</body>
</html>
DECOY_EOF
}

site_label() {
  case "$1" in
    blog)    echo "Полевые заметки (личный блог, рус.)" ;;
    bench)   echo "bench notes (блог про электронику, англ.)" ;;
    kitchen) echo "Кухонная тетрадь (рецепты, рус.)" ;;
    custom)  echo "свой сайт" ;;
    *)       echo "не задан" ;;
  esac
}

# Поставить шаблон: blog / bench / kitchen / random
site_install_template() {
  local t="$1" d="$SELFSTEAL_DIR/html"
  local all=(blog bench kitchen)
  [[ -z "$t" || "$t" == "random" || "$t" == "custom" ]] && t="${all[RANDOM % ${#all[@]}]}"
  mkdir -p "$d"
  find "$d" -mindepth 1 -delete
  "decoy_$t" "$d"
  printf 'User-agent: *\nAllow: /\n' > "$d/robots.txt"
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
  echo "  1) $(site_label blog)"
  echo "  2) $(site_label bench)"
  echo "  3) $(site_label kitchen)"
  echo "  4) Случайный"
  read -rp "Выбери: " c
  case "$c" in
    1) t=blog ;; 2) t=bench ;; 3) t=kitchen ;; 4) t=random ;;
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
