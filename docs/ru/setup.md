# Установка и запуск

## Подготовка

Эти шаги предназначены для новой установки на Linux x86_64 с Docker Engine,
Compose plugin, Git и доступным `/dev/net/tun`. Выполняй Docker-команды от
пользователя с доступом к Docker. Подготовка зависимостей и метки volume для
SELinux описаны в [инструкции установщика](quick-install.md).

Подготовь рабочий каталог и приватные файлы:

```bash
git clone https://github.com/astronaut808/awg-forge.git
cd awg-forge
umask 077
cp .env.example .env
mkdir -m 700 data
```

Перед продолжением отредактируй `.env`: замени `PASSWORD` и `SESSION_SECRET`
независимыми случайными значениями, а в `EXTERNAL_INTERFACE` укажи WAN-интерфейс
хоста. Сохрани приватные права файла. Пример включает SQLite; команда миграции
ниже подготовит базу перед запуском. TLS, WARP и другие настройки описаны в
[конфигурации](configuration.md).

Выбери один из режимов сети ниже: host networking или bridge networking.

## Host Networking

Host networking — рекомендуемый production-режим для awg-forge. В этом режиме туннели, созданные в UI, могут использовать любые свободные UDP-порты без изменения Docker port mappings.

После подготовки `.env` создай первый туннель и запусти сервис:

```bash
curl -fsSL https://raw.githubusercontent.com/astronaut808/awg-forge/master/install.sh -o install.sh
chmod +x install.sh
sudo ./install.sh
```

Подробнее: [Быстрая установка](quick-install.md).

Для новой установки подготовь файл окружения и каталог данных.

```bash
(umask 077; cp -n .env.example .env; mkdir -p data)
```

Перед запуском задай надёжный `PASSWORD` в `.env`. Укажи случайный `SESSION_SECRET` или удали строку с примером, чтобы сервис сгенерировал секрет сам. Доступ на чтение `.env` должен быть только у учётной записи, которая управляет Compose.

```bash
docker compose run --rm --no-deps awg-forge init \
  --server-name MyServer \
  --server-host vpn.example.com \
  --external-interface eth0 \
  --profile awg_2_0 \
  --tunnel-name awg20 \
  --listen-port 51830 \
  --ipv4-subnet 10.20.0.0/24
docker compose run --rm --no-deps awg-forge db migrate
docker compose up -d
```

Перед `init` замени примеры имени, host, интерфейса, порта и подсети; если имя не нужно, убери `--server-name`. Также задай WAN-интерфейс хоста в `EXTERNAL_INTERFACE` файла `.env`, согласовав его с `--external-interface`: работающий сервис берет эту настройку из `.env`. Команда создаёт первый постоянный туннель в `data/state.json`; изменение legacy tunnel-переменных в `.env` после этого его не обновит.

По умолчанию Web UI слушает `127.0.0.1:51821`. Для доступа используй SSH tunnel:

```bash
ssh -L 51821:127.0.0.1:51821 user@server
```

Затем открой:

```text
http://127.0.0.1:51821
```

При `network_mode: host` не добавляй `ports:` в `docker-compose.yml`.

## Bridge Networking

Bridge networking тоже может работать, но UDP-порты должны быть опубликованы до старта контейнера. Так как awg-forge позволяет создавать туннели в UI, нужно заранее опубликовать диапазон портов и создавать туннели только внутри него.

`docker-compose.bridge.yml` использует те же `.env` и `data/`. Подготовь их по инструкции выше.

```bash
docker compose -f docker-compose.bridge.yml run --rm --no-deps awg-forge init \
  --server-name MyServer \
  --server-host vpn.example.com \
  --external-interface eth0 \
  --profile awg_2_0 \
  --tunnel-name awg20 \
  --listen-port 51830 \
  --ipv4-subnet 10.20.0.0/24
docker compose -f docker-compose.bridge.yml run --rm --no-deps awg-forge db migrate
docker compose -f docker-compose.bridge.yml up -d
```

Для bridge networking выбери `--listen-port` из опубликованного UDP-диапазона.

Пример `docker-compose.bridge.yml` публикует:

- Web UI: `127.0.0.1:51821:51821/tcp`;
- UDP-порты туннелей: `51820-51840:51820-51840/udp`.

Этот пример рассчитан на доступ к HTTP через loopback или SSH tunnel. Чтобы использовать встроенный TLS `acme-domain` или `acme-ip` в bridge mode, также опубликуй HTTP-01 listener и разреши TCP/80 в firewall хоста и security group провайдера:

```yaml
ports:
  - "80:80/tcp"
```

TCP/80 нужен только для ACME-проверки; Web UI остаётся на `WEBUI_PORT`.

В bridge mode держи tunnel listen ports внутри `51820-51840`, если не меняешь compose-файл и не пересоздаешь контейнер.

Для bridge mode также выставь:

```env
PUBLISHED_UDP_PORTS=51820-51840
TUNNEL_UDP_PORT_RANGE=51820-51840
```

Автоматический выбор использует только пересечение `TUNNEL_UDP_PORT_RANGE` и `PUBLISHED_UDP_PORTS`. Пример сохраняет прежний опубликованный диапазон для обратной совместимости.

## Проверка запуска

```bash
docker compose ps
docker exec awg-forge awg-forge doctor
```

Если UI недоступен, проверь:

- SSH tunnel;
- `WEBUI_HOST`;
- `WEBUI_PORT`;
- `docker compose logs -f`.
