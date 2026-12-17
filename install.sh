#!/usr/bin/env bash
# ============================================================================
#  install.sh — установка серверов NaiveProxy (Caddy + forwardproxy)
#               и mieru (mita) на VPS с Ubuntu 24.04 (x86_64).
#
#  Запуск:      sudo bash install.sh
#  Проверено:   Ubuntu 24.04 x86_64, systemd
#
#  Что устанавливается:
#    * NaiveProxy-сервер — Caddy с плагином forwardproxy (klzgrad/forwardproxy)
#      /opt/naive/caddy, /opt/naive/Caddyfile, служба naive.service
#    * mieru-сервер — mita (enfein/mieru)
#      /etc/mita/server-config.json, служба mita.service
#
#  Скрипт спрашивает:
#    - домен для naive (A-запись должна указывать на этот VPS);
#    - порт для naive (по умолчанию 443/TCP);
#    - UDP-порт для mieru (по умолчанию 9010/UDP);
#    - логины и пароли для naive и mieru.
#
#  Логины и пароли можно задать вручную. Если пароль оставить пустым,
#  он генерируется случайно. Данные сохраняются в /etc/naive-mieru-installer.conf
#  (chmod 600). Ссылки/конфиги для подключения:
#    /root/naive-link.txt
#    /root/mieru-client.json
#
#  Переопределяемые переменные окружения:
#    NAIVE_FP_VERSION   версия klzgrad/forwardproxy (по умолчанию v2.11.7-naive2)
#    MITA_VERSION       версия mita (по умолчанию 3.40.0 — совместимость
#                       с клиентами mieru 3.30, в т.ч. Nekobox)
#    ALLOW_UNSUPPORTED_OS=1  — не отказываться от установки не на Ubuntu 24.04
# ============================================================================
set -Eeuo pipefail

DEFAULT_NAIVE_FP_VERSION="v2.11.7-naive2"
DEFAULT_MITA_VERSION="3.40.0"

NAIVE_FP_VERSION="${NAIVE_FP_VERSION:-$DEFAULT_NAIVE_FP_VERSION}"
NAIVE_FP_SHA256="${NAIVE_FP_SHA256:-c273dc07dd79c5919f97639cbdcb559d40ce90475dbd8aac80641b0a8c8065ff}"
MITA_VERSION="${MITA_VERSION:-$DEFAULT_MITA_VERSION}"

STATE_FILE="/etc/naive-mieru-installer.conf"
NAIVE_DIR="/opt/naive"
NAIVE_DATA_DIR="/var/lib/naive"
NAIVE_LINK_FILE="/root/naive-link.txt"
MITA_CONFIG_FILE="/etc/mita/server-config.json"
MITA_CLIENT_FILE="/root/mieru-client.json"

TMP_DIR="$(mktemp -d)"
export TMP_DIR
TLS_OK=0

info() { printf '\n==> %s\n' "$*"; }
ok()   { printf '    [OK] %s\n' "$*"; }
warn() { printf '\n[ВНИМАНИЕ] %s\n' "$*" >&2; }
die()  { printf '\n[ОШИБКА] %s\n' "$*" >&2; exit 1; }

trap 'printf "\nУстановка прервана (код %s, строка %s).\n" "$?" "$LINENO" >&2' ERR
trap 'rm -rf "$TMP_DIR"' EXIT

usage() {
    cat <<'EOF'
Использование: sudo bash install.sh

Скрипт задаст вопросы (домен и порт naive, UDP-порт mieru, логины и пароли)
и установит NaiveProxy (Caddy forwardproxy) и mieru (mita) на Ubuntu 24.04 x86_64.

Логин можно ввести свой или согласиться со значением по умолчанию
(naive / mieru). Пароль вводится скрыто; пустой пароль при первой установке
генерируется автоматически. При повторном запуске Enter оставляет прежние
логин и пароль.

Переменные окружения (необязательно):
  NAIVE_FP_VERSION=v2.11.7-naive2  версия Caddy forwardproxy
  MITA_VERSION=3.40.0              версия mita
  ALLOW_UNSUPPORTED_OS=1           продолжить на другой ОС

Подробности — в README.md.
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

# ---------------------------------------------------------------------------
# Проверки окружения
# ---------------------------------------------------------------------------
[[ "${EUID}" -eq 0 ]] || die "Запустите скрипт от имени root: sudo bash install.sh"
if ! command -v systemctl >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
    die "Нужен systemd (Ubuntu 24.04 на обычном VPS)."
fi
[[ -r /etc/os-release ]] || die "Не найден /etc/os-release."

# shellcheck disable=SC1091
. /etc/os-release
if [[ "${ID:-}" != "ubuntu" || "${VERSION_ID:-}" != "24.04" ]]; then
    if [[ "${ALLOW_UNSUPPORTED_OS:-0}" == "1" ]]; then
        warn "Обнаружено: ${PRETTY_NAME:-неизвестная ОС}. Скрипт рассчитан на Ubuntu 24.04 — продолжаю, потому что задан ALLOW_UNSUPPORTED_OS=1."
    else
        die "Скрипт рассчитан на Ubuntu 24.04 (обнаружено: ${PRETTY_NAME:-неизвестная ОС}). Для запуска на свой риск: ALLOW_UNSUPPORTED_OS=1 sudo -E bash install.sh"
    fi
fi

ARCH_RAW="$(uname -m)"
if [[ "$ARCH_RAW" != "x86_64" && "$ARCH_RAW" != "amd64" ]]; then
    die "Поддерживается только x86_64 (обнаружено: $ARCH_RAW): готовый Caddy forwardproxy выпускается только для amd64."
fi
ARCH="amd64"

command -v apt-get >/dev/null 2>&1 || die "Не найден apt-get."

# ---------------------------------------------------------------------------
# Вспомогательные функции
# ---------------------------------------------------------------------------
validate_domain() {
    if [[ ! "$1" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; then
        echo "    Некорректный домен «$1». Нужно имя вида vpn.example.com — без https://, пути и пробелов." >&2
        return 1
    fi
}

validate_naive_port() {
    if [[ ! "$1" =~ ^[0-9]{1,5}$ ]] || (( 10#$1 < 1 || 10#$1 > 65535 )); then
        echo "    Порт должен быть числом от 1 до 65535." >&2
        return 1
    fi
    if (( 10#$1 == 80 )); then
        echo "    Порт 80 нужен Caddy для проверки сертификата (ACME) — выберите другой, обычно 443." >&2
        return 1
    fi
}

validate_mita_port() {
    if [[ ! "$1" =~ ^[0-9]{1,5}$ ]] || (( 10#$1 < 1025 || 10#$1 > 65535 )); then
        echo "    mieru: порт должен быть числом от 1025 до 65535 (рекомендуется 9010)." >&2
        return 1
    fi
}

validate_ipv4() {
    if [[ ! "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        echo "    Нужен IPv4-адрес, например 203.0.113.10." >&2
        return 1
    fi
}

validate_username() {
    local LC_ALL=C
    local _username="$1"
    if (( ${#_username} < 1 || ${#_username} > 64 )); then
        echo "    Логин должен содержать от 1 до 64 символов." >&2
        return 1
    fi
    if [[ ! "$_username" =~ ^[A-Za-z0-9._@+-]+$ ]]; then
        echo "    Логин: латинские буквы, цифры и знаки . _ @ + - (без пробелов)." >&2
        return 1
    fi
}

validate_password() {
    local LC_ALL=C
    local _password="$1" _bad
    if (( ${#_password} < 8 || ${#_password} > 64 )); then
        echo "    Пароль должен содержать от 8 до 64 символов." >&2
        return 1
    fi
    if [[ ! "$_password" =~ ^[!-~]+$ ]]; then
        echo "    В пароле допустимы только видимые ASCII-символы без пробелов (латиница, цифры, знаки)." >&2
        return 1
    fi
    for _bad in '"' '\' '{' '}'; do
        if [[ "$_password" == *"$_bad"* ]]; then
            echo '    В пароле нельзя использовать двойные кавычки, обратный слэш и фигурные скобки.' >&2
            return 1
        fi
    done
}

# Процентное кодирование для данных пользователя в ссылке naive+https://...
urlencode() {
    local LC_ALL=C
    local _input="$1" _out="" _ch _hex _i
    for ((_i = 0; _i < ${#_input}; _i++)); do
        _ch="${_input:_i:1}"
        case "$_ch" in
            [A-Za-z0-9._~-]) _out+="$_ch" ;;
            *)
                printf -v _hex '%%%02X' "'$_ch"
                _out+="$_hex"
                ;;
        esac
    done
    printf '%s' "$_out"
}

# ask_value <имя_переменной> <текст_вопроса> <значение_по_умолчанию> <валидатор>
ask_value() {
    local _var="$1" _prompt="$2" _default="${3:-}" _validator="${4:-}" _value=""
    while true; do
        if [[ -n "$_default" ]]; then
            read -r -p "$_prompt [$_default]: " _value || { echo; die "Ввод прерван."; }
        else
            read -r -p "$_prompt: " _value || { echo; die "Ввод прерван."; }
        fi
        _value="${_value//[[:space:]]/}"
        if [[ -z "$_value" ]]; then
            _value="$_default"
        fi
        if [[ -z "$_value" ]]; then
            echo "    Значение не может быть пустым."
            continue
        fi
        if [[ -n "$_validator" ]] && ! "$_validator" "$_value"; then
            continue
        fi
        printf -v "$_var" '%s' "$_value"
        return 0
    done
}

# ask_username <имя_переменной> <текст_вопроса> <значение_по_умолчанию>
# В отличие от ask_value не удаляет пробелы внутри значения: недопустимый
# логин должен вызвать ошибку, а не молча превратиться в другой логин.
ask_username() {
    local _var="$1" _prompt="$2" _default="${3:-}" _value=""
    while true; do
        read -r -p "$_prompt [$_default]: " _value || { echo; die "Ввод прерван."; }
        _value="${_value#"${_value%%[![:space:]]*}"}"
        _value="${_value%"${_value##*[![:space:]]}"}"
        if [[ -z "$_value" ]]; then
            _value="$_default"
        fi
        if [[ -z "$_value" ]]; then
            echo "    Значение не может быть пустым."
            continue
        fi
        if validate_username "$_value"; then
            printf -v "$_var" '%s' "$_value"
            return 0
        fi
    done
}

# ask_password <имя_переменной> <текст_вопроса> <текущее значение или "">
# Ввод не отображается. Enter оставляет текущий пароль, а если его ещё нет —
# генерирует случайный. Для ручного пароля запрашивается подтверждение.
ask_password() {
    local _var="$1" _prompt="$2" _current="${3:-}" _value="" _confirm="" _hint=""
    while true; do
        if [[ -n "$_current" ]]; then
            _hint="Enter — оставить текущий"
        else
            _hint="Enter — сгенерировать автоматически"
        fi
        read -r -s -p "$_prompt [$_hint]: " _value || { echo; die "Ввод прерван."; }
        printf '\n'
        if [[ -z "$_value" ]]; then
            if [[ -n "$_current" ]]; then
                _value="$_current"
            else
                _value="$(openssl rand -hex 16)"
                echo "    Пароль сгенерирован автоматически."
            fi
            printf -v "$_var" '%s' "$_value"
            return 0
        fi
        if ! validate_password "$_value"; then
            continue
        fi
        read -r -s -p "    Повторите пароль: " _confirm || { echo; die "Ввод прерван."; }
        printf '\n'
        if [[ "$_value" != "$_confirm" ]]; then
            echo "    Пароли не совпадают — попробуйте ещё раз."
            continue
        fi
        printf -v "$_var" '%s' "$_value"
        return 0
    done
}

detect_public_ip() {
    local ip url
    for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com"; do
        ip="$(curl -fsS4 --connect-timeout 4 --max-time 6 "$url" 2>/dev/null | tr -d '[:space:]')" || true
        if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
            printf '%s' "$ip"
            return 0
        fi
    done
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}')" || true
    if [[ -n "$ip" && ! "$ip" =~ ^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.) ]]; then
        printf '%s' "$ip"
        return 0
    fi
    return 1
}

ensure_dependencies() {
    local missing=()
    command -v curl >/dev/null 2>&1 || missing+=(curl)
    command -v xz >/dev/null 2>&1 || missing+=(xz-utils)
    command -v openssl >/dev/null 2>&1 || missing+=(openssl)
    command -v ss >/dev/null 2>&1 || missing+=(iproute2)
    [[ -s /etc/ssl/certs/ca-certificates.crt ]] || missing+=(ca-certificates)
    if (( ${#missing[@]} > 0 )); then
        info "Устанавливаю недостающие пакеты: ${missing[*]}"
        export DEBIAN_FRONTEND=noninteractive
        # stdin закрываем, чтобы apt не «съел» заранее подготовленные ответы на вопросы
        apt-get update -qq < /dev/null
        apt-get install -y -qq "${missing[@]}" < /dev/null
    fi
}

save_state() {
    local tmp="$STATE_FILE.tmp"
    {
        printf 'NAIVE_DOMAIN=%q\n' "$NAIVE_DOMAIN"
        printf 'NAIVE_PORT=%q\n' "$NAIVE_PORT"
        printf 'NAIVE_USER=%q\n' "$NAIVE_USER"
        printf 'NAIVE_PASS=%q\n' "$NAIVE_PASS"
        printf 'MITA_PORT=%q\n' "$MITA_PORT"
        printf 'MITA_USER=%q\n' "$MITA_USER"
        printf 'MITA_PASS=%q\n' "$MITA_PASS"
        printf 'PUBLIC_IP=%q\n' "$PUBLIC_IP"
    } > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$STATE_FILE"
}

# ---------------------------------------------------------------------------
# 1. Параметры
# ---------------------------------------------------------------------------
if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    . "$STATE_FILE"
    info "Найдена прошлая установка ($STATE_FILE) — текущие параметры и учётные данные подставлю по умолчанию (Enter — оставить)."
else
    if [[ -e "$NAIVE_DIR/Caddyfile" || -e "/etc/mita/server.conf.pb" || -e "$MITA_CONFIG_FILE" ]]; then
        warn "На сервере уже есть установка naive или mieru, но файла состояния скрипта нет."
        read -r -p "Продолжить и перенастроить сервисы (логины и пароли можно будет задать ниже)? [y/N]: " _answer || _answer=""
        case "$_answer" in
            y|Y|yes|Yes|YES|д|Д|да|Да) ;;
            *) echo "Отменено."; exit 0 ;;
        esac
    fi
fi

ensure_dependencies

echo
echo "================ Параметры установки ================"
ask_value NAIVE_DOMAIN "Домен для naive (A-запись должна указывать на этот VPS)" "${NAIVE_DOMAIN:-}" validate_domain
NAIVE_DOMAIN="${NAIVE_DOMAIN,,}"
ask_value NAIVE_PORT "Порт для naive (TCP)" "${NAIVE_PORT:-443}" validate_naive_port
ask_value MITA_PORT "UDP-порт для mieru" "${MITA_PORT:-9010}" validate_mita_port

echo
echo "---------------- Учётные данные ----------------"
echo "Логины и пароли можно задать свои. Enter для логина — значение по умолчанию;"
echo "пустой пароль: при первой установке — сгенерировать случайный, при повторной — оставить прежний."

ask_username NAIVE_USER "Логин для NaiveProxy" "${NAIVE_USER:-naive}"
ask_password NAIVE_PASS "Пароль для NaiveProxy" "${NAIVE_PASS:-}"
ask_username MITA_USER "Логин для mieru" "${MITA_USER:-mieru}"
ask_password MITA_PASS "Пароль для mieru" "${MITA_PASS:-}"

PUBLIC_IP="${PUBLIC_IP:-}"
_detected_ip="$(detect_public_ip || true)"
if [[ -n "$_detected_ip" ]]; then
    PUBLIC_IP="$_detected_ip"
fi
if [[ -z "$PUBLIC_IP" ]]; then
    ask_value PUBLIC_IP "Внешний IPv4 этого сервера (автоматически не определился)" "" validate_ipv4
fi

_resolved="$(getent ahostsv4 "$NAIVE_DOMAIN" 2>/dev/null | awk 'NR == 1 { print $1 }')" || true
if [[ -z "$_resolved" ]]; then
    warn "Домен $NAIVE_DOMAIN сейчас не резолвится в IPv4. Caddy не сможет выпустить сертификат, пока не появится A-запись."
elif [[ "$_resolved" != "$PUBLIC_IP" ]]; then
    warn "Домен $NAIVE_DOMAIN указывает на $_resolved, а внешний IP этого сервера — $PUBLIC_IP. Исправьте A-запись, иначе TLS-сертификат не выпустится."
else
    ok "DNS: $NAIVE_DOMAIN -> $_resolved"
fi

save_state

# ---------------------------------------------------------------------------
# 2. NaiveProxy (Caddy + forwardproxy)
# ---------------------------------------------------------------------------
install_naive() {
    info "NaiveProxy: ставлю Caddy forwardproxy $NAIVE_FP_VERSION"
    mkdir -p "$NAIVE_DIR/www" "$NAIVE_DATA_DIR/caddy"
    chmod 700 "$NAIVE_DATA_DIR"

    local url="https://github.com/klzgrad/forwardproxy/releases/download/${NAIVE_FP_VERSION}/caddy-forwardproxy-naive.tar.xz"
    local archive="$TMP_DIR/caddy-forwardproxy-naive.tar.xz"
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 -sS -o "$archive" "$url" \
        || die "Не удалось скачать Caddy forwardproxy: $url"

    if [[ "$NAIVE_FP_VERSION" == "$DEFAULT_NAIVE_FP_VERSION" ]]; then
        echo "${NAIVE_FP_SHA256}  ${archive}" | sha256sum -c - >/dev/null 2>&1 \
            || die "Скачанный архив Caddy не прошёл проверку sha256."
        ok "sha256 архива Caddy совпал"
    fi

    mkdir -p "$TMP_DIR/caddy-extract"
    tar -xJf "$archive" -C "$TMP_DIR/caddy-extract"
    local caddy_bin
    caddy_bin="$(find "$TMP_DIR/caddy-extract" -maxdepth 3 -type f -name caddy -print -quit)"
    [[ -n "$caddy_bin" ]] || die "В архиве forwardproxy не найден бинарник caddy."
    install -m 0755 "$caddy_bin" "$NAIVE_DIR/caddy"

    cat > "$NAIVE_DIR/Caddyfile" <<EOF
{
	order forward_proxy before file_server
	admin off
	storage file_system $NAIVE_DATA_DIR/caddy
}

:$NAIVE_PORT, $NAIVE_DOMAIN:$NAIVE_PORT {
	tls force_automate
	forward_proxy {
		basic_auth "$NAIVE_USER" "$NAIVE_PASS"
		hide_ip
		hide_via
		probe_resistance
	}
	file_server {
		root $NAIVE_DIR/www
	}
}
EOF
    chmod 600 "$NAIVE_DIR/Caddyfile"

    if [[ ! -f "$NAIVE_DIR/www/index.html" ]]; then
        cat > "$NAIVE_DIR/www/index.html" <<'HTML'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Welcome</title>
</head>
<body>
<h1>It works!</h1>
<p>This is the default welcome page.</p>
</body>
</html>
HTML
    fi

    if ! "$NAIVE_DIR/caddy" validate --config "$NAIVE_DIR/Caddyfile" --adapter caddyfile > "$TMP_DIR/caddy-validate.log" 2>&1; then
        cat "$TMP_DIR/caddy-validate.log" >&2
        die "Caddyfile не прошёл проверку (caddy validate)."
    fi
    ok "Caddyfile проверен"

    cat > /etc/systemd/system/naive.service <<EOF
[Unit]
Description=NaiveProxy (Caddy forwardproxy)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$NAIVE_DIR
ExecStart=$NAIVE_DIR/caddy run --config $NAIVE_DIR/Caddyfile --adapter caddyfile
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable naive.service >/dev/null 2>&1
    systemctl restart naive.service
    sleep 2
    if ! systemctl is-active --quiet naive.service; then
        journalctl -u naive.service -n 30 --no-pager >&2 || true
        die "Служба naive не запустилась. Смотрите: journalctl -u naive -n 50 --no-pager"
    fi
    ok "Служба naive запущена (systemd: naive.service)"
}

# ---------------------------------------------------------------------------
# 3. mieru (mita)
# ---------------------------------------------------------------------------
install_mieru() {
    info "mieru (mita): ставлю версию $MITA_VERSION"
    local url="https://github.com/enfein/mieru/releases/download/v${MITA_VERSION}/mita_${MITA_VERSION}_${ARCH}.deb"
    local deb="$TMP_DIR/mita.deb"
    curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 -sS -o "$deb" "$url" \
        || die "Не удалось скачать mita: $url"

    if ! apt-get install -y -qq "$deb" > "$TMP_DIR/mita-install.log" 2>&1 < /dev/null; then
        tail -n 20 "$TMP_DIR/mita-install.log" >&2
        die "Не удалось установить пакет mita."
    fi
    ok "Пакет mita установлен: $(mita version 2>/dev/null | head -n 1)"

    mkdir -p /etc/mita
    cat > "$MITA_CONFIG_FILE" <<EOF
{
    "portBindings": [
        {
            "port": $MITA_PORT,
            "protocol": "UDP"
        }
    ],
    "users": [
        {
            "name": "$MITA_USER",
            "password": "$MITA_PASS"
        }
    ],
    "loggingLevel": "INFO",
    "mtu": 1400,
    "dns": {
        "dualStack": "PREFER_IPv4"
    }
}
EOF
    chmod 600 "$MITA_CONFIG_FILE"

    # Команды mita общаются с демоном, поэтому служба должна быть запущена.
    systemctl enable mita.service >/dev/null 2>&1
    systemctl restart mita.service

    local _i _ready=0
    for _i in $(seq 1 15); do
        if mita status >/dev/null 2>&1; then
            _ready=1
            break
        fi
        sleep 1
    done
    if [[ "$_ready" != "1" ]]; then
        journalctl -u mita.service -n 30 --no-pager >&2 || true
        die "Демон mita не запустился (systemctl status mita)."
    fi

    if ! mita replace config "$MITA_CONFIG_FILE" > "$TMP_DIR/mita-config.log" 2>&1; then
        cat "$TMP_DIR/mita-config.log" >&2
        die "mita не приняла конфигурацию ($MITA_CONFIG_FILE)."
    fi
    mita stop > "$TMP_DIR/mita-stop.log" 2>&1 || true
    if ! mita start > "$TMP_DIR/mita-start.log" 2>&1; then
        cat "$TMP_DIR/mita-start.log" >&2
        journalctl -u mita.service -n 30 --no-pager >&2 || true
        die "mita не запустилась."
    fi

    local _i _status=""
    for _i in $(seq 1 20); do
        _status="$(mita status 2>&1 || true)"
        if [[ "$_status" == *RUNNING* ]]; then
            break
        fi
        sleep 1
    done
    if [[ "$_status" != *RUNNING* ]]; then
        printf '%s\n' "$_status" >&2
        journalctl -u mita.service -n 30 --no-pager >&2 || true
        die "mita не перешла в состояние RUNNING."
    fi
    ok "Служба mita запущена и слушает UDP :$MITA_PORT"

    # Готовый конфиг клиента mieru
    cat > "$MITA_CLIENT_FILE" <<EOF
{
    "profiles": [
        {
            "profileName": "mieru-$MITA_PORT",
            "user": {
                "name": "$MITA_USER",
                "password": "$MITA_PASS"
            },
            "servers": [
                {
                    "ipAddress": "$PUBLIC_IP",
                    "portBindings": [
                        {
                            "port": $MITA_PORT,
                            "protocol": "UDP"
                        }
                    ]
                }
            ],
            "mtu": 1400,
            "multiplexing": {
                "level": "MULTIPLEXING_LOW"
            },
            "handshakeMode": "HANDSHAKE_STANDARD"
        }
    ],
    "activeProfile": "mieru-$MITA_PORT",
    "rpcPort": 5491,
    "socks5Port": 1088,
    "loggingLevel": "INFO",
    "httpProxyPort": 8088,
    "socks5ListenLAN": false,
    "httpProxyListenLAN": false
}
EOF
    chmod 600 "$MITA_CLIENT_FILE"
    ok "Конфиг клиента mieru: $MITA_CLIENT_FILE"
}

# ---------------------------------------------------------------------------
# 4. Ссылка для naive и firewall
# ---------------------------------------------------------------------------
write_naive_link() {
    local _user_url _pass_url
    _user_url="$(urlencode "$NAIVE_USER")"
    _pass_url="$(urlencode "$NAIVE_PASS")"
    printf 'naive+https://%s:%s@%s:%s\n' "$_user_url" "$_pass_url" "$NAIVE_DOMAIN" "$NAIVE_PORT" > "$NAIVE_LINK_FILE"
    chmod 600 "$NAIVE_LINK_FILE"
}

open_firewall() {
    if command -v ufw >/dev/null 2>&1; then
        ufw allow 80/tcp >/dev/null 2>&1 || true
        ufw allow "${NAIVE_PORT}/tcp" >/dev/null 2>&1 || true
        ufw allow "${MITA_PORT}/udp" >/dev/null 2>&1 || true
        ok "ufw: разрешены 80/tcp, ${NAIVE_PORT}/tcp, ${MITA_PORT}/udp"
    else
        info "ufw не установлен — проверьте, что облачный файрвол VPS открывает TCP 80, TCP $NAIVE_PORT и UDP $MITA_PORT."
    fi
}

wait_for_tls() {
    info "Жду TLS-сертификат для $NAIVE_DOMAIN (до ~90 секунд)…"
    local _i
    for _i in $(seq 1 45); do
        if curl -fsS --max-time 4 --resolve "$NAIVE_DOMAIN:$NAIVE_PORT:127.0.0.1" \
            "https://$NAIVE_DOMAIN:$NAIVE_PORT/" -o /dev/null 2>/dev/null; then
            ok "HTTPS отвечает, сертификат получен и прошёл проверку."
            TLS_OK=1
            return 0
        fi
        sleep 2
    done
    TLS_OK=0
    warn "TLS-сертификат для $NAIVE_DOMAIN пока не получен.
    Проверьте: A-запись домена должна указывать на $PUBLIC_IP; в облачном файрволе
    должны быть открыты TCP 80 и TCP $NAIVE_PORT. Логи Caddy:
        journalctl -u naive -n 80 --no-pager
    После исправления DNS/фаервола Caddy сам повторит выпуск сертификата."
    return 0
}

# Повторяет символ _char _count раз (для рамок таблиц).
repeat_char() {
    local _count="$1" _char="$2" _spaces
    printf -v _spaces '%*s' "$_count" ''
    printf '%s' "${_spaces// /$_char}"
}

# print_table3: таблица из трёх колонок. Первые три аргумента — заголовок,
# остальные — строки по три ячейки. Ширина колонок подбирается по содержимому.
print_table3() {
    # C.UTF-8 нужен, чтобы ${#...} считал буквы, а не байты, и рамки не «плыли».
    local LC_ALL=C.UTF-8
    local -a _cells=("$@")
    local _i _n _w0=0 _w1=0 _w2=0
    local _d0 _d1 _d2 _row0 _row1 _row2 _p0 _p1 _p2

    if (( ${#_cells[@]} < 3 || ${#_cells[@]} % 3 != 0 )); then
        printf 'print_table3: нужно не менее трёх ячеек, их число должно делиться на 3\n' >&2
        return 1
    fi

    for ((_i = 0; _i < ${#_cells[@]}; _i += 3)); do
        _n=${#_cells[$_i]}
        (( _n > _w0 )) && _w0=$_n
        _n=${#_cells[$((_i + 1))]}
        (( _n > _w1 )) && _w1=$_n
        _n=${#_cells[$((_i + 2))]}
        (( _n > _w2 )) && _w2=$_n
    done

    printf -v _d0 '%*s' "$((_w0 + 2))" ''
    printf -v _d1 '%*s' "$((_w1 + 2))" ''
    printf -v _d2 '%*s' "$((_w2 + 2))" ''
    _d0="${_d0// /-}"
    _d1="${_d1// /-}"
    _d2="${_d2// /-}"

    printf '  +%s+%s+%s+\n' "$_d0" "$_d1" "$_d2"
    for ((_i = 0; _i < ${#_cells[@]}; _i += 3)); do
        _row0="${_cells[$_i]}"
        _row1="${_cells[$((_i + 1))]}"
        _row2="${_cells[$((_i + 2))]}"
        _p0='' _p1='' _p2=''
        if (( _w0 > ${#_row0} )); then printf -v _p0 '%*s' "$((_w0 - ${#_row0}))" ''; fi
        if (( _w1 > ${#_row1} )); then printf -v _p1 '%*s' "$((_w1 - ${#_row1}))" ''; fi
        if (( _w2 > ${#_row2} )); then printf -v _p2 '%*s' "$((_w2 - ${#_row2}))" ''; fi
        printf '  | %s%s | %s%s | %s%s |\n' "$_row0" "$_p0" "$_row1" "$_p1" "$_row2" "$_p2"
        if (( _i == 0 )); then
            printf '  +%s+%s+%s+\n' "$_d0" "$_d1" "$_d2"
        fi
    done
    printf '  +%s+%s+%s+\n' "$_d0" "$_d1" "$_d2"
}

print_summary() {
    local _naive_link _user_url _pass_url
    _user_url="$(urlencode "$NAIVE_USER")"
    _pass_url="$(urlencode "$NAIVE_PASS")"
    printf -v _naive_link 'naive+https://%s:%s@%s:%s' \
        "$_user_url" "$_pass_url" "$NAIVE_DOMAIN" "$NAIVE_PORT"

    cat <<EOF

=====================================================================
  УСТАНОВКА ЗАВЕРШЕНА
=====================================================================
  IP сервера: $PUBLIC_IP

  ПАРАМЕТРЫ ПОДКЛЮЧЕНИЙ
EOF
    print_table3 \
        "Параметр" "NaiveProxy" "mieru" \
        "Сервер" "$NAIVE_DOMAIN" "$PUBLIC_IP" \
        "Порт" "$NAIVE_PORT/TCP" "$MITA_PORT/UDP" \
        "Транспорт" "TCP + TLS" "UDP" \
        "Сертификат" "автоматически (ACME)" "-" \
        "MTU" "-" "1400" \
        "Мультиплексирование" "-" "MULTIPLEXING_LOW" \
        "Handshake" "-" "HANDSHAKE_STANDARD"

    printf '\n  УЧЁТНЫЕ ДАННЫЕ\n'
    print_table3 \
        "Сервис" "Пользователь" "Пароль" \
        "NaiveProxy" "$NAIVE_USER" "$NAIVE_PASS" \
        "mieru" "$MITA_USER" "$MITA_PASS"

    printf '\n  ГОТОВЫЕ КОНФИГУРАЦИИ\n'
    print_table3 \
        "Сервис" "Что использовать" "Файл" \
        "NaiveProxy" "ссылка naive+https://..." "$NAIVE_LINK_FILE" \
        "mieru" "JSON клиента mieru" "$MITA_CLIENT_FILE"

    cat <<EOF

  Ссылка NaiveProxy (готова к вставке):
    $_naive_link

  Управление службами:
    systemctl status naive  |  journalctl -u naive -n 80 --no-pager
    systemctl status mita   |  mita status  |  journalctl -u mita -n 80 --no-pager

  Файл параметров установки (пароли, chmod 600):
    $STATE_FILE

  ЕСЛИ НЕ ПОДКЛЮЧАЕТСЯ — проверьте:
    1) облачный файрвол VPS: открыты TCP 80, TCP $NAIVE_PORT, UDP $MITA_PORT;
    2) у домена $NAIVE_DOMAIN A-запись указывает на $PUBLIC_IP;
    3) для naive в клиент вставляется именно ссылка naive+https://...
       (NaiveProxy: https://github.com/klzgrad/naiveproxy);
    4) для mieru импортируйте $MITA_CLIENT_FILE в клиент mieru
       или перенесите параметры вручную (клиенты Nekobox тоже подходят).
EOF
    if [[ "$TLS_OK" == "1" ]]; then
        printf '\n  TLS: сертификат получен, https://%s:%s/ открывается.\n' "$NAIVE_DOMAIN" "$NAIVE_PORT"
    else
        printf '\n  TLS: сертификат ещё не получен — смотрите предупреждение выше и журнал naive.\n'
    fi
    printf '\n'
}

# ---------------------------------------------------------------------------
# 5. Установка
# ---------------------------------------------------------------------------
info "Параметры: naive — $NAIVE_DOMAIN:$NAIVE_PORT/TCP, mieru — $PUBLIC_IP:$MITA_PORT/UDP"
install_naive
write_naive_link
install_mieru
open_firewall
wait_for_tls
print_summary
