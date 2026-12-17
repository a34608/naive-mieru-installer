# Установщик NaiveProxy + mieru для Ubuntu 24.04

Один скрипт `install.sh`, который на чистом VPS с **Ubuntu 24.04 (x86_64)** поднимает
два прокси-сервера:

| Сервер | Что это | Порт |
|---|---|---|
| **NaiveProxy** | Caddy с плагином `forwardproxy` (klzgrad/forwardproxy), автоматический TLS от Let's Encrypt | TCP, по умолчанию **443** |
| **mieru** | `mita` (enfein/mieru), версия **3.40.0** | UDP, по умолчанию **9010** |

При установке скрипт спрашивает:

1. **домен для naive** — A-запись домена должна указывать на этот VPS;
2. **порт для naive** — по умолчанию 443/TCP;
3. **UDP-порт для mieru** — по умолчанию 9010 (Enter — согласиться).

Пароли генерируются случайно (`openssl rand -hex 16`). В конце установки скрипт
выводит таблицы с параметрами подключений, учётными данными и файлами готовых
конфигураций; ссылка и конфиг клиента сохраняются в файлы с правами `600`.

## Требования

- VPS с Ubuntu **24.04**, архитектура **x86_64**, systemd, доступ root (sudo).
- Домен, A-запись которого указывает на IP VPS. (AAAA-запись либо не нужна,
  либо должна вести на этот же сервер, иначе Let's Encrypt пойдёт не туда.)
- В облачном файрволе VPS должны быть открыты:
  - **TCP 80** — проверка сертификата (HTTP-01) и редирект на HTTPS;
  - **TCP порт naive** (по умолчанию 443);
  - **UDP порт mieru** (по умолчанию 9010).
- Свободные порты на самом VPS и доступ в интернет к `github.com`.

## Быстрый старт

```bash
curl -fLO https://raw.githubusercontent.com/a34608/naive-mieru-installer/main/install.sh
sudo bash install.sh
```

Или клонировать репозиторий:

```bash
git clone https://github.com/a34608/naive-mieru-installer.git
cd naive-mieru-installer
sudo bash install.sh
```

Скрипт задаст три вопроса и всё установит. Запускайте именно скачанный файл
(`sudo bash install.sh`), а не «`curl | bash`»: скрипту нужен ввод с клавиатуры.

В конце вы увидите таблицы с параметрами и учётными данными NaiveProxy и mieru,
путями к готовым конфигурациям и отдельной строкой — ссылку для NaiveProxy.

## Что делает скрипт

1. Проверяет ОС (Ubuntu 24.04), архитектуру (x86_64), systemd, права root.
   При необходимости ставит пакеты `curl`, `xz-utils`, `openssl`, `ca-certificates`, `iproute2`.
2. **NaiveProxy**:
   - скачивает готовый Caddy с плагином forwardproxy из
     [klzgrad/forwardproxy](https://github.com/klzgrad/forwardproxy/releases) —
     версия `v2.11.7-naive2`, sha256 сверяется;
   - кладёт бинарник в `/opt/naive/caddy`;
   - пишет `/opt/naive/Caddyfile` (chmod 600): `forward_proxy` с `basic_auth`,
     `hide_ip`, `hide_via`, `probe_resistance`, отдача статической страницы-заглушки
     и `tls force_automate` для автоматического сертификата (в т.ч. на нестандартном порту);
   - создаёт и включает службу `naive.service` (`/etc/systemd/system/naive.service`);
   - хранилище сертификатов Caddy — `/var/lib/naive/caddy`.
3. **mieru**:
   - скачивает и ставит `.deb` пакет `mita` версии `3.40.0` для amd64;
   - пишет `/etc/mita/server-config.json` (chmod 600):
     `portBindings` = UDP-порт, один пользователь, `mtu 1400`, `dns.dualStack = PREFER_IPv4`;
   - применяет конфиг (`mita replace config`), запускает службу, ждёт статус `RUNNING`;
   - пишет готовый конфиг клиента `/root/mieru-client.json`.
4. Если установлен `ufw`, добавляет правила `80/tcp`, `<порт naive>/tcp`, `<порт mieru>/udp`
   (сам `ufw` скрипт не включает). Облачный файрвол не настраивается — это делается в панели VPS.
5. Ждёт до ~90 секунд, пока Caddy выпустит сертификат и `https://домен:порт/` откроется,
   и печатает итоговую сводку с данными для подключения.

## Где лежат файлы и доступы

| Назначение | Путь |
|---|---|
| Параметры и пароли установки (chmod 600) | `/etc/naive-mieru-installer.conf` |
| Ссылка для naive (chmod 600) | `/root/naive-link.txt` |
| Конфиг клиента mieru (chmod 600) | `/root/mieru-client.json` |
| Бинарник Caddy | `/opt/naive/caddy` |
| Caddyfile | `/opt/naive/Caddyfile` |
| Служба naive | `/etc/systemd/system/naive.service` |
| Конфиг сервера mita | `/etc/mita/server-config.json` |
| Служба mita | `/usr/lib/systemd/system/mita.service` (из пакета) |

Службы включаются в автозапуск: `naive.service` и `mita.service`.

## Как подключиться

### NaiveProxy

Ссылка вида ниже лежит в `/root/naive-link.txt` и печатается в конце установки:

```
naive+https://naive:<ПАРОЛЬ>@<ДОМЕН>:<ПОРТ>
```

Её можно вставить в клиент NaiveProxy. Для официального клиента
([klzgrad/naiveproxy](https://github.com/klzgrad/naiveproxy/releases)) нужен
`config.json`:

```json
{
  "listen": "socks://127.0.0.1:1080",
  "proxy": "https://naive:<ПАРОЛЬ>@<ДОМЕН>:<ПОРТ>"
}
```

Затем `naive config.json` — SOCKS5-прокси на `127.0.0.1:1080`.

### mieru

Готовый конфиг официального клиента mieru лежит в `/root/mieru-client.json`
(профиль `mieru-<порт>`, SOCKS5 1088, HTTP 8088, RPC 5491). Установите
[официальный клиент mieru](https://github.com/enfein/mieru/releases) (проверено
с версией 3.40.0) и примените конфиг:

```bash
mieru apply config /root/mieru-client.json
mieru start
curl --socks5-hostname 127.0.0.1:1088 https://api.ipify.org
```

Последняя команда должна вернуть внешний IP VPS. Остановить клиент: `mieru stop`.

Для Nekobox (или другого клиента, который не умеет импортировать JSON
официального клиента) создайте mieru-профиль вручную:

Параметры вручную:

- сервер: внешний IPv4 VPS (печатается в конце);
- порт: UDP-порт mieru (по умолчанию 9010);
- пользователь: `mieru`;
- пароль: `<MITA_PASS>` из `/etc/naive-mieru-installer.conf`;
- транспорт: **UDP**, MTU 1400.

## Проверка после установки

```bash
systemctl status naive mita --no-pager
mita status                       # должно быть: mita server status is "RUNNING"
ss -ltnp | grep -E ':(80|443)\b'  # caddy слушает 80 и выбранный порт
ss -lunp | grep ':9010\b'         # mita слушает UDP 9010
journalctl -u naive -n 50 --no-pager
journalctl -u mita -n 50 --no-pager
```

Проверка HTTPS и сертификата (с самого VPS):

```bash
curl -v --resolve ДОМЕН:443:127.0.0.1 https://ДОМЕН/ -o /dev/null
```

Проверка, что трафик идёт через прокси: после запуска клиента
`curl -x socks5h://127.0.0.1:1088 https://api.ipify.org` должен вернуть IP VPS.

Скрипт проверен в чистом контейнере Ubuntu 24.04 x86_64 с systemd: установка,
повторный запуск (пароли и параметры сохраняются, сертификат уже на месте),
подключение клиентами NaiveProxy и mieru 3.40.0 — оба вида трафика выходят
через IP сервера.

## Повторный запуск

Скрипт идемпотентен: параметры и пароли хранятся в `/etc/naive-mieru-installer.conf`.
При повторном запуске он подставит их как значения по умолчанию и **сохранит пароли**,
перегенерирует конфиги и перезапустит службы. Сменить домен/порт можно, просто
запустив скрипт ещё раз и введя новые значения.

Если на сервере есть посторонняя установка naive/mieru, а файла состояния нет,
скрипт предупредит и спросит подтверждение перед перезаписью.

## Версии и совместимость

- **mita 3.40.0** закреплена намеренно: в mieru 3.41.0 обязательным стал «user hint»,
  и старые клиенты (например, встроенный в Nekobox mieru 3.30.0) перестают подключаться.
  Если ваши клиенты свежие, версию можно переопределить:
  `MITA_VERSION=3.41.0 sudo -E bash install.sh`. Не обновляйте mita выше 3.40.0,
  пока не обновили клиентов.
- Caddy forwardproxy: `v2.11.7-naive2` (переопределяется `NAIVE_FP_VERSION`, но
  тогда проверка sha256 не выполняется).
- Скрипт рассчитан на **x86_64**: готовый Caddy forwardproxy публикуется только
  для amd64. На arm64 установка остановится с сообщением.

## Удаление

```bash
systemctl disable --now naive mita
rm -f /etc/systemd/system/naive.service
rm -rf /opt/naive /var/lib/naive /etc/mita
rm -f /etc/naive-mieru-installer.conf /root/naive-link.txt /root/mieru-client.json
systemctl daemon-reload
apt-get remove -y mita
```

## Ограничения

- Только Ubuntu 24.04 и x86_64; другие ОС — на свой риск с `ALLOW_UNSUPPORTED_OS=1`.
- IPv4 сценарий; IPv6-only VPS не поддерживается.
- Нужен домен с A-записью на VPS и доступный извне TCP 80 (HTTP-01). Если 80 занят
  другим сервером (nginx и т.п.) или закрыт — сертификат не выпустится, скрипт
  сообщит об этом и подскажет, что проверить.
- Не настраивает BBR, DNS-записи, облачный файрвол и панель VPS.
- Не является средством обхода блокировок сам по себе — используйте только
  в рамках закона вашей страны.

## Безопасность

- Пароли и ссылки хранятся в файлах с правами `600`; не публикуйте их.
- `basic_auth` для naive и логин/пароль для mieru — единственная защита прокси.
  Не передавайте ссылку посторонним.
- Caddy работает от root (нужен для портов < 1024), `admin off`, `probe_resistance` включён.
