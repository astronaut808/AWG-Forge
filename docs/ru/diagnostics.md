# Диагностика и troubleshooting

## Doctor

Запуск:

```bash
docker exec awg-forge awg-forge doctor
```

Вывод Doctor сгруппирован по диагностическим категориям: system, security, database, network, firewall, tunnels, clients и WARP.

Doctor проверяет:

- root/capabilities;
- `/dev/net/tun`;
- `awg`, `awg-quick`, `amneziawg-go`;
- `iptables`, `ip`, `nf_tables`;
- session cookie security policy;
- режим TLS Web UI, валидность manual или cached ACME certificate и trusted proxy configuration;
- optional database mode, schema и journal mode;
- превышенные client traffic limits, если включен SQLite;
- IPv4 forwarding;
- external interface;
- IPv4 egress route и совпадение с `EXTERNAL_INTERFACE`;
- `rp_filter` для host/default/external/tunnel interfaces;
- права config directory;
- WARP config, runtime link и policy rules для туннелей с WARP;
- UDP listen ports;
- UDP listener через `ss`;
- диапазоны Docker published UDP ports;
- рендер server configs;
- runtime config `/etc/amnezia/amneziawg/<interface>.conf`;
- `awg-quick strip` для runtime config;
- runtime tunnel links;
- runtime `awg show` listen ports;
- NAT/FORWARD firewall rules;
- runtime peers;
- stale client configs;
- handshakes и transfer counters.

## Диагностика AmneziaWG и WARP

Проверки ниже разделяют три наблюдаемых состояния: входящий UDP-пакет не виден, после прихода пакета нет handshake, после handshake нет egress.

WARP egress применяется на сервере после того, как трафик дошёл до VPS. Он не меняет AmneziaWG endpoint, настроенный на клиенте. Обычный проксируемый DNS record Cloudflare не передаёт произвольный UDP; для AmneziaWG endpoint используй DNS-only запись.

Не добавляй private keys и полные client configs в диагностические отчёты.

### UDP не приходит на сервер

На сервере захвати только порт туннеля во время одной попытки подключения:

```bash
sudo tcpdump -ni "${EXTERNAL_INTERFACE:?Set EXTERNAL_INTERFACE first}" "udp dst port ${LISTEN_PORT:?Set LISTEN_PORT first}"
```

Если пакеты не видны на выбранном интерфейсе:

- сравни DNS-ответ endpoint с ожидаемым IP VPS;
- убедись, что DNS-запись endpoint не проксируется Cloudflare;
- проверь security group провайдера, если она настроена;
- проверь порт и endpoint в заново скачанном client `.conf`;
- повтори проверку из другой сети и зафиксируй результат.

### UDP приходит, но handshake нет

После того как пакеты видны на внешнем интерфейсе, проверь, что сервис их принимает:

```bash
docker exec awg-forge ss -lunp
docker inspect awg-forge --format '{{.HostConfig.NetworkMode}}'
docker port awg-forge
```

`docker port` применим только для bridge networking. Затем выполни:

```bash
docker exec awg-forge awg-forge doctor
```

Doctor показывает runtime peers, handshakes и transfer counters без раскрытия protocol secrets. Не публикуй raw output `awg show` без редактирования: для AWG 3.x он содержит `HeaderProtectionKey`, а `awg show <interface> dump` также может содержать private key интерфейса и preshared keys. Источник данных AWG-Forge — выбранный profile, stale-config status и необходимость заново скачать client config после client-facing изменений туннеля. Для AmneziaWG 2.0 используй fallback через `.conf`, если у целевого клиента есть compatibility limitations.

Зафиксируй сеть, время, версию клиента и результат packet capture до изменения настроек.

### Handshake есть, но интернет не работает

Следуй разделу [Нет Интернета Через VPN](#нет-интернета-через-vpn) и сравни counters туннеля с counters managed `FORWARD` и `POSTROUTING`.

Если выбран WARP egress, Doctor также проверяет runtime WARP и policy rules.

### Проблема есть только у части сетей

Проверь один и тот же client, свежий config, endpoint и временной интервал в рабочей и нерабочей сети. Зафиксируй наблюдаемое состояние:

- DNS resolution;
- UDP до VPS;
- завершение handshake;
- последующий сбой egress; или
- ухудшение после длительной передачи трафика.

### WARP включен, но endpoint недоступен

WARP начинает работать после того, как зашифрованный туннель клиента дошёл до VPS. Сначала проверь путь от клиента до VPS; диагностика WARP имеет смысл после возможного handshake.

## Support Bundle

Support bundle нужен, чтобы передать диагностику без приватных ключей и полных конфигов.

В UI открой `Maintenance` -> `Support`, чтобы скачать `.zip`.

В Docker:

```bash
docker exec awg-forge awg-forge support-bundle
```

С заданным именем файла:

```bash
docker exec awg-forge awg-forge support-bundle /tmp/awg-forge-support.zip
docker cp awg-forge:/tmp/awg-forge-support.zip .
```

Bundle включает:

- redacted config/state summary;
- Doctor results;
- database status metadata, если настроена optional operational database;
- runtime output `ip` и `iptables`; сведения о peers, handshakes и transfer берутся из redacted Doctor report;
- inventory config directory без содержимого `.conf`.

Bundle не должен включать:

- private keys;
- preshared keys;
- password;
- session secret;
- rendered server/client configs;
- import keys, `vpn://` links, QR payloads или packed AmneziaVPN QR strings;
- database table rows;
- raw protocol parameter values.

Bundle также включает `audit-log.redacted.jsonl`: последние audit events с уже отредактированными secret-looking fields.

## Audit Log

Audit log помогает понять последовательность событий: кто-то создал клиента, поменял tunnel settings, скачал новый config, сделал firewall repair, запустил backup или получил apply error.

Команды:

```bash
docker exec awg-forge awg-forge logs
docker exec awg-forge awg-forge logs --tail 200
docker exec awg-forge awg-forge logs --level warn
docker exec awg-forge awg-forge logs --event tunnel.settings.updated
docker exec awg-forge awg-forge logs --json
```

Audit log хранится в `CONFIG_DIR/audit.log`, по умолчанию `/etc/awg-forge/audit.log`, с правами `0600` и ротацией.

Текущие сбои сервиса отдельно проверяй по runtime JSON-логам:

```bash
docker compose logs --tail 200 awg-forge
docker compose logs --no-log-prefix awg-forge | jq 'select(.level == "ERROR" or .level == "WARN")'
```

Не публикуй raw container logs. Секреты в них редактируются, но могут оставаться operational metadata, например tunnel identifiers и interface names.

Если нужно расследовать “подключение есть, но интернета нет”, полезно смотреть:

- `tunnel.settings.updated`;
- `tunnel.protocol.updated`;
- `client.config.downloaded`;
- `tunnel.apply.failed`;
- `firewall.repaired`;
- `doctor.completed`.

## Encrypted Backup / Restore

Новая сборка читает копии со схемой v3 и v4 и создаёт копии со схемой v5. Если может понадобиться откат, сохраните копию, сделанную до обновления: старые релизы не принимают state и backup схемы v5.

Резервная копия содержит закрытые ключи и конфигурации клиентов. Храни архив и пароль в защищённом месте. В Bash пароль можно ввести скрыто, без записи в историю команд.

```bash
IFS= read -rsp 'Backup password: ' BACKUP_PASSWORD
printf '\n'
export BACKUP_PASSWORD
```

Проверить backup с тем же паролем можно при работающем сервере:

```bash
cp ./<backup-file>.afbackup ./data/backup.afbackup
docker exec -e BACKUP_PASSWORD='long-random-backup-password' awg-forge awg-forge restore verify /etc/awg-forge/backup.afbackup
```

Сам restore выполняется только offline. Останови сервер, запусти restore в
одноразовом контейнере с тем же mounted data directory, затем снова запусти
сервер:

```bash
docker compose stop awg-forge
docker compose run --rm -e BACKUP_PASSWORD='long-random-backup-password' awg-forge restore /etc/awg-forge/backup.afbackup
docker compose up -d awg-forge
```

Работающий сервер удерживает блокировку state directory, поэтому online restore
завершается до чтения или изменения текущего state. `docker exec` видит только
filesystem целевого контейнера; файл в mounted `./data` доступен и одноразовому
restore-контейнеру.

`restore verify` расшифровывает и валидирует backup, рендерит server и client configs в памяти и выводит summary без секретов. Он не пишет в config directory, не создает pre-restore backup, не перезапускает tunnels и не меняет runtime state.

```bash
test -f "$backup_file" &&
  docker compose stop awg-forge &&
  docker compose run --rm --no-deps -T -e BACKUP_PASSWORD \
    --volume "$backup_file:/tmp/backup.afbackup:ro" \
    awg-forge restore /tmp/backup.afbackup &&
  docker compose up -d awg-forge
unset BACKUP_PASSWORD
```

При локальном запуске перед восстановлением останови работающий процесс. Используй ту же переменную `BACKUP_PASSWORD` с командами `awg-forge backup`, `awg-forge restore verify` и `awg-forge restore`.

В панели открой «Обслуживание» → «Резервные копии», чтобы проверить файл `.afbackup` без применения. Проверка выводит сводку без секретов и оставляет настройки туннелей без изменений.

Перед заменой текущего config directory restore сохраняет encrypted pre-restore backup в `backups/` внутри восстановленного config directory.
Существующие архивы в `backups/`, настроенный audit log и его ротации
сохраняются. Остальные файлы внутри `CONFIG_DIR` заменяются; сторонние файлы
держи вне каталога приложения. Если пользовательский путь audit log делит
верхний каталог с восстанавливаемыми данными, до restore перенеси журнал в
отдельный приватный каталог.

Backup контроллера также содержит `controller-auth.keys` и согласованный снимок
SQLite. Восстановление допускается только на остановленной установке с тем же
`controller_id`. Храни архив вне `CONFIG_DIR`; для Docker подключи его в
одноразовый контейнер по отдельному пути. Если `DATABASE_PATH` находится вне
`CONFIG_DIR`, сохрани тот же mount и переменную окружения.
Если отключённая control identity была подготовлена, зашифрованный архив также
содержит приватные ключи и сертификаты именно тех поколений CA и сервера, на
которые ссылается состояние. Restore сохраняет identity отключённой. Identity
с истёкшим сроком можно восстановить, но использовать её для control TLS нельзя
до будущего явного обновления сертификата. В этом этапе control listener
отсутствует.
Если файлы текущей подготовленной identity повреждены, restore остановится до
замены файлов: проверенный pre-restore backup создать нельзя. Сохрани исправный
зашифрованный архив и разбери или восстанови текущие файлы офлайн; не удаляй
маркер незавершённого restore ради обхода ошибки.

```bash
docker compose stop awg-forge
docker compose run --rm -v "$PWD/<backup-file>.afbackup:/restore/controller.afbackup:ro" -e BACKUP_PASSWORD='long-random-backup-password' awg-forge restore /restore/controller.afbackup
```

Restore отзывает браузерные сессии и коды восстановления и отключает
восстановленного администратора. Он также отзывает все восстановленные
сертификаты и привязки нод, сохраняя историю реестра. Это правило действует
для свежих архивов, повторного restore и pre-restore backup. Восстановление
администратора не возвращает доступ нодам: им нужны явное локальное
восстановление и новый enrollment по [офлайн-сценарию](security.md#локальное-восстановление-node).
До замены файлов проверка архива сопоставляет реестр со схемой, identity
контроллера и архивной CA. Несогласованные архивы отклоняются.

Перед запуском `serve` выполни офлайн-команду
`controller recover-admin` от root из раздела [Использование](usage.md), сохрани
новый секрет TOTP и коды восстановления, затем запусти сервис. Архив контроллера
не создаёт вторую установку и не заменяет другой `controller_id`.

Пока `.restore-pending.json` существует, он блокирует запуск сервера,
восстановление администратора и новые backup. При ошибке финального удаления
маркер может уже отсутствовать, но браузерные и node-credentials к этому
моменту надёжно отозваны. Любая сообщённая ошибка restore требует
офлайн-разбора; оставь сервер остановленным.
Сохрани архив и каталоги `.restore-old-*` или внешние
`.awg-restore-old-db-*` для офлайн-разбора; не удаляй маркер только ради запуска.

Managed identity автоматически сохраняется только при точном совпадении с
identity текущей установки. Restore managed backup на новую или другую
установку, а также restore standalone backup поверх managed-ноды завершается
ошибкой. Чтобы сохранить локальные туннели и клиентов, но удалить привязку к
контроллеру, явно выполни restore от локального root:

```bash
docker compose stop awg-forge
docker compose run --rm -e BACKUP_PASSWORD='long-random-backup-password' awg-forge restore --detach-managed-node /etc/awg-forge/backup.afbackup
docker compose up -d awg-forge
```

Этот флаг не выполняет enrollment или rebind восстановленной установки.
После detach явно выполни `node enroll`; для существующей привязки используй
[офлайн-восстановление](security.md#локальное-восстановление-node).

Побайтовая копия всего data directory содержит тот же ключ managed-ноды и те
же identity metadata, поэтому локально распознать её как клон невозможно. Не
запускай обе копии одновременно: держи клон offline и используй detached
restore перед повторным использованием. Контроллер отсеивает конкурирующие
запуски процессов, но не может надёжно распознать полный клон; при необходимости
отдельно отзови скопированные credentials на прежнем контроллере.

Если новая конфигурация установлена, а временный каталог удалить не удалось, restore завершается успешно и выводит предупреждение с путём к каталогу. Проверь восстановленный сервис перед удалением оставшихся файлов.

При сбое staging восстановление возвращает уже перенесённые записи на исходные места. Если откат не удался, оставшиеся исходные файлы сохраняются в `.restore-pending/old/`, а повтор блокируется. Оставь сервис остановленным и сохрани весь каталог конфигурации перед ручным восстановлением. Каталоги восстановления старых версий `.restore-old-*` также блокируют новый restore. Удаляй каталоги восстановления только после проверки восстановленного состояния. Закрытые каталоги имеют права `0700`, восстановленные файлы — `0600`.

Restore проверяет:

- пароль и целостность шифротекста;
- `metadata.json`;
- schema version;
- checksums файлов;
- валидность `state.json`;
- возможность render server configs.

Restore не применяет runtime автоматически. Последующий запуск сервера загружает
восстановленный desired state и TLS assets. Backup standalone и managed-ноды
не включает SQLite operational history; backup контроллера содержит согласованный
SQLite snapshot с аутентификацией и реестром нод. При `APPLY_CONFIG=true` запуск применяет включенные
туннели, а затем согласует runtime WARP. `awg-forge tunnel restart` перезапускает
только первый туннель и не перезагружает настройки работающего сервиса или
runtime WARP. После запуска восстанови managed firewall rules и проверь
состояние:

```bash
docker exec awg-forge awg-forge firewall repair
docker exec awg-forge awg-forge doctor
```

## Firewall Check / Repair

`doctor` показывает missing или duplicate managed firewall rules. Для ручной проверки:

```bash
docker exec awg-forge awg-forge firewall check
```

Для восстановления managed rules:

```bash
docker exec awg-forge awg-forge firewall repair
```

Repair делает только ожидаемые awg-forge rules для enabled tunnels:

- `nat POSTROUTING MASQUERADE` для tunnel subnet;
- `INPUT udp --dport <port> ACCEPT`;
- stateful forwarding из tunnel subnet через выбранный WAN или WARP egress;
- обратный forwarding из этого egress в tunnel subnet только для соединений `ESTABLISHED,RELATED`.

У каждого текущего managed rule есть comment `awg-forge-<tunnel-id>-...`. Repair удаляет дубли только этих tagged rules и добавляет отсутствующие; чужие firewall rules не трогает. Disabled tunnels не получают новые rules.

После обновления при apply AWG-Forge сначала устанавливает ограниченные rules, затем удаляет точные старые широкие правила `FORWARD -i/-o <interface> ACCEPT` этого туннеля. Миграция распознаёт собственные legacy-директивы runtime-конфигурации и соответствующие остаточные rules на хосте; чужие firewall rules не удаляются. Маршрутизация в приватные сети, доступные через выбранный egress, остаётся задачей operator firewall и routing policy.

Если `APPLY_CONFIG=false`, `firewall check/repair` ничего не меняет и показывает предупреждение.

В UI запусти `Maintenance` -> `Doctor`. Если Doctor показывает проблему с managed firewall rules и `APPLY_CONFIG=true`, в результатах появится `Восстановить firewall rules`.

## Статусы клиентов в UI

Список клиентов показывает базовый runtime status без отдельного окна диагностики:

- `active now`: клиент недавно сделал handshake;
- `seen recently`: клиент подключался ранее, но сейчас может быть неактивен;
- `never seen`: handshake еще не было;
- `last seen`, `received` и `sent`: время последнего handshake и runtime counters со стороны сервера.

Для глубокой диагностики используй `Maintenance` -> `Doctor`, `Support bundle` и CLI-команды ниже.

## Проверка IPv4 Egress

После импорта клиентского конфига:

```bash
curl -4 https://ifconfig.co
```

Ответ должен показать внешний IP сервера.

## Нет интернета через VPN

Проверь внешний интерфейс:

```bash
ip route get 1.1.1.1
```

Если в выводе `dev ens3`, значит:

```env
EXTERNAL_INTERFACE=ens3
```

Дальше:

- запусти `docker exec awg-forge awg-forge doctor`;
- проверь IPv4 forwarding;
- проверь host firewall/UFW;
- в bridge mode проверь, опубликован ли UDP-порт туннеля;
- экспортируй новый конфиг через «Действия» → «Подключить», если изменились настройки туннеля или параметры протокола.

Если `doctor` показывает:

```text
runtime <tunnel>/awg: <interface> link exists, but awg cannot access it: Protocol not supported
```

это значит, что Linux interface существует, но AmneziaWG runtime не может прочитать его как AWG interface. Обычно это stale/broken runtime link после неудачного apply, смены версии tools или ручных экспериментов. Перезапусти туннель из UI или CLI:

```bash
docker exec awg-forge awg-forge tunnel restart
docker exec awg-forge awg-forge doctor
```

Если перезапуск не помог, уточни имя интерфейса туннеля по выводу Doctor и проверь его через `ip link show`. При сетевом режиме хоста команды в контейнере могут удалить интерфейсы хоста. Удаляй только проверенный интерфейс туннеля. Затем перезапусти этот туннель на его странице в панели.

Если `doctor` показывает `external route` mismatch, значит NAT может уходить не через тот interface. Проверь `ip route get 1.1.1.1` и обнови `EXTERNAL_INTERFACE`.

Если `rp_filter` в strict mode (`1`), reverse path filtering может отбрасывать VPN-трафик при нестандартных маршрутах или дополнительных firewall/router rules. В простом host-networking setup это редко основная причина, но такой WARN полезен при сложной сети.

Если в строке клиента видно, что `received` растет, а `sent` остается `0 B`, и counters в:

```bash
docker exec awg-forge iptables -L FORWARD -v -n
docker exec awg-forge iptables -t nat -L POSTROUTING -v -n
```

не растут для нужного tunnel subnet/interface, значит трафик не дошел до forwarding/NAT слоя. Проверь результаты Doctor для peers/handshakes, stale link, свежий client config и правильный protocol profile.

## UI недоступен

Проверь:

- SSH tunnel;
- `WEBUI_HOST=127.0.0.1`;
- `WEBUI_PORT=51821`;
- `docker compose logs -f`.

## TUN недоступен

Проверь, что на host существует:

```bash
ls -l /dev/net/tun
```

Compose должен содержать:

```yaml
devices:
  - /dev/net/tun:/dev/net/tun
```

## iptables backend

Doctor ожидает `nf_tables` backend:

```bash
iptables -V
```

В выводе должно быть `nf_tables`.

## Порт уже используется

Если UDP port занят:

- выбери другой tunnel port;
- или останови процесс/интерфейс, который уже слушает этот порт.
