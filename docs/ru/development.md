# Разработка

## Ветки и pull requests

Создавай ветки для новых функций и исправлений от актуального `develop` и
направляй pull request в `develop`. GitHub может предложить ветку по умолчанию,
`master`; перед отправкой поменяй base на `develop`. `master` предназначен для
релизов. Требования к изменениям и проверкам описаны в
[CONTRIBUTING.md](../../CONTRIBUTING.md).

## Требования

- Go `1.26.9`;
- Node.js `24.21.0` и npm для сборки Web UI;
- Deno `2.x` для lint frontend source;
- `golangci-lint` `2.x` для Go linting;
- Docker для проверки image/runtime сценариев.

## Основные команды

```bash
make test
make test-race
make vet
make build
make ui-check
make ui-build
make ui-test
make api-contract
make lint-go
make lint-js
make lint-markdown
make lint-shell
make lint-docker
make lint-actions
make lint-actions-security
make npm-audit
make quality
make ci
git diff --check
```

В Linux добавьте `--with-deps` при установке Chromium, если не хватает системных
библиотек. `make ci` запускает тесты Go, shell-скриптов и интерфейса, линтеры и
проверку контракта OpenAPI. Для отдельной проверки установки, обновления и
удаления запустите `make test-shell`.

Исходники интерфейса находятся в `web/`. После изменений запустите
`npm run ui:build`, чтобы обновить файлы, встроенные в бинарник Go.

Используйте общие элементы из `web/src/ui.tsx`: `SelectField` привязывает список
к полю и оформляет его в теме приложения, `ChoiceGroup` показывает небольшой
набор вариантов настройки. Списки внутри диалога выводятся через портал в его
корень, за пределами прокручиваемого содержимого. Сохраняйте имена полей формы,
выбор с клавиатуры, возврат фокуса и закрытие одного слоя за раз по Escape.
Действующую CSP менять не нужно.

## Локальный запуск интерфейса

```bash
config_dir="$(mktemp -d "${TMPDIR:-/tmp}/awg-forge-dev.XXXXXX")" &&
CONFIG_DIR="$config_dir" \
WEBUI_HOST=127.0.0.1 \
WEBUI_PORT=51821 \
WEBUI_USERNAME=admin \
PASSWORD=test \
APPLY_CONFIG=false \
go run ./cmd/awg-forge serve
```

Откройте <http://127.0.0.1:51821> и войдите с логином `admin` и паролем `test`.
Данные сохраняются во временный каталог, а `APPLY_CONFIG=false` отключает
применение настроек туннелей на хосте.

Для разработки интерфейса запустите `npm run ui:dev` и откройте
<http://127.0.0.1:51923/static/>. Сервер разработки по умолчанию обращается к
локальному серверу на `127.0.0.1:51821`. Если адрес отличается, задайте
`AWG_UI_BACKEND`. Если порты браузерных тестов заняты, задайте `UI_TEST_PORT`.

Стандартный Docker-образ содержит экспериментальный userspace runtime AWG 3.x.
Для локальной проверки UI без применения конфигов явно включи ту же compiled capability:

```bash
CONFIG_DIR=/private/tmp/awg-forge-dev \
WEBUI_HOST=127.0.0.1 \
WEBUI_PORT=51821 \
PASSWORD=test \
APPLY_CONFIG=false \
go run -ldflags='-X github.com/astronaut808/awg-forge/internal/buildinfo.AWG3Runtime=true' ./cmd/awg-forge serve
```

Оставь `APPLY_CONFIG=false`. Локальный `go run` не устанавливает закреплённые
runtime tools AWG 3.x, которые входят в стандартный Docker-образ.

## Проверки перед коммитом

После `npm ci` установи закреплённый браузер один раз; повтори установку после обновления Playwright:

```bash
npx --no-install playwright install chromium
```

На Linux добавь `--with-deps`, если не хватает системных библиотек браузера.

```bash
make ci
git diff --check
```

`make ci` запускает:

- `go test ./...`;
- `make test-shell`, проверяющий сценарии установки, обновления, удаления и release-workflow;
- `go vet ./...`;
- `go build ./...`;
- `golangci-lint run`;
- `npm run ui:check`;
- `npm run ui:test`, который собирает встроенный UI и выполняет регрессионные тесты Chromium;
- `make api-contract`, который разбирает исходный OpenAPI-документ и проверяет описанные core control-plane routes и envelope ошибок;
- `npm run ui:lint`, проверяющий исходники frontend и браузерные тесты;
- `make lint-markdown`, проверяющий структуру Markdown и ссылки внутри документа;
- `npm run quality:aislop`, который запускает `aislop ci` с проектным `.aislop/config.yml`.

Workflow `CI` на GitHub запускает `Go checks` и `UI checks` параллельно на
отдельных runner'ах. `Go checks` проверяет форматирование, Go-тесты, shell-тесты,
vet, сборку и Go lint. `UI checks` проверяет Markdown, типы и сборку UI, контракт
API, воспроизводимость сгенерированного UI, браузерные тесты, UI lint и Aislop.

Общая проверка сохраняет прежнее имя `Go`. Она ждёт обе задачи и завершается
успешно только при успехе обеих; ошибка, отмена или пропуск зависимой задачи
не могут дать успешный общий результат. В защите веток сохраняйте `Go` как
обязательную проверку CI. Локальный `make ci` по-прежнему выполняет полный набор
проверок; браузерные тесты используют четыре воркера. Их время и стабильность
нужно проверять на CI runner.

Для pull request отдельно запускаются jobs `Security`, `Race` и проверка Docker-образа. Security job выполняет `govulncheck`, npm audit, Gitleaks, focused Semgrep и Trivy filesystem scans, ShellCheck, Hadolint, actionlint и offline pedantic-аудит zizmor. Docker job запускает собранный образ с отключённым runtime apply, выполняет вход в API, проверяет встроенные AmneziaWG binaries и parser сгенерированного конфига, перезапускает контейнер и убеждается, что конфигурация туннеля осталась доступной и корректно разбирается.

Aislop CI gate сейчас падает при score ниже `80`. Config исключает воспроизводимые generated Web UI assets и словари локализации, которые дают scanner-only шум. Source warnings стоит оставлять видимыми, если finding не является документированным false positive.

Еженедельные Dependabot version updates для Go modules, GitHub Actions, npm и Docker направляются в `develop`. Dependabot security updates по правилам GitHub по-прежнему направляются в default branch репозитория, `master`, независимо от `target-branch`.

## Проверка Markdown

После `npm ci` запускайте `make lint-markdown` или `npm run docs:lint`. Эта же
проверка входит в `make quality`, `make ci` и workflow GitHub CI.

Закреплённый `markdownlint-cli` использует `.markdownlint.jsonc` с явным
списком правил. Проверяются структура заголовков и блоков, пробелы в конце строк,
копируемые примеры команд, язык блоков кода, пустые и перевёрнутые ссылки, локальные
якоря, reference labels, alt-текст изображений и число столбцов таблиц. Доступность
внешних URL и существование файлов по ссылкам не проверяются.

Длина строк, нумерация и маркеры списков, стиль выделения, raw HTML, bare URL и
визуальное выравнивание таблиц не ограничиваются. Заголовки разрешено повторять
под разными родительскими разделами, включая версии в `CHANGELOG.md`. Табуляция
в примерах кода и намеренный текст в квадратных скобках сохраняются. Новые правила
требуют явного изменения конфигурации и не включаются автоматически при обновлении.

Проверка охватывает Markdown во всём репозитории, учитывает `.gitignore` и исключает
зависимости, generated UI assets и локальные каталоги инструментов.
Она сообщает об ошибках без перезаписи файлов; автоматические исправления не входят в CI.

Точечные npm overrides закрепляют исправленные версии `smol-toml`, `js-yaml` и KaTeX для
Markdown-инструмента. Пересматривайте их при обновлении инструмента и запускайте
`make npm-audit` перед удалением этих ограничений.

## Security Checks

Перед публикацией версии запусти release security gate:

```bash
make security
```

`make security` запускает `govulncheck` для AWG-Forge и корневого daemon package из точного `AMNEZIAWG_GO_REF`, а также ShellCheck, Hadolint, actionlint, zizmor, Gitleaks, Trivy и полный набор Semgrep registry rules. Оба security gate также проверяют полный npm lock, включая dev dependencies, и отклоняют findings уровня MODERATE и выше. Команде может понадобиться доступ к сети для pinned upstream source, npm audit, Go tools, баз сканеров и правил. Zizmor дополняет actionlint и проверяет permissions, опасные triggers, mutable action references, обработку untrusted input и другие security-свойства GitHub Actions.

`make npm-audit` отдельно запускает ту же проверку lockfile. Она явно включает dev, optional и peer dependencies и выполняет online-аудит даже при включённой настройке npm `offline`. Недоступность audit registry приводит к ошибке проверки.

Для более быстрой локальной проверки:

```bash
make security-fast
```

Быстрый gate использует focused Semgrep rules и findings Trivy уровня HIGH/CRITICAL. Локально Gitleaks проверяет историю, достижимую из `HEAD`; в pull request проверка ограничена диапазоном коммитов PR. Проверка Docker-образа блокирует исправляемые HIGH/CRITICAL уязвимости пакетов операционной системы. Findings в application dependencies остаются информационными; blocking source checks отдельно определяют достижимость в AWG-Forge и точном pinned AmneziaWG daemon, не отклоняя неиспользуемые packages из более широкого upstream module.

Два Semgrep findings, требующие финальный non-root `USER`, подавляются точечно только на соответствующих инструкциях `ENTRYPOINT` и `CMD` runtime Dockerfile. AWG-Forge намеренно запускается от root с capabilities, выданными через Compose, поскольку управляет TUN-интерфейсами, маршрутами и firewall в host network namespace. Для безопасного отказа от root потребуется вынести эти операции в отдельный привилегированный helper; repository-wide исключения правил скрыли бы findings в будущих Dockerfiles и не допускаются.

После локальной сборки можно запустить тот же непривилегированный image smoke test, который используется в pull request:

```bash
make docker-build
make docker-smoke IMAGE=awg-forge:local
make docker-runtime-smoke IMAGE=awg-forge:local
make docker-relay-smoke IMAGE=awg-forge:local
```

Для быстрой локальной проверки можно использовать `make security-fast`. Для
проверки передачи зашифрованного IPv4-трафика по всем поддерживаемым профилям
нужен Linux Docker Engine с `/dev/net/tun`. Тест использует изолированную сеть
Docker. Обновление, откат и работу нативных VPN-клиентов проверяйте отдельно
на тестовой установке.

Подготовь проверенный кандидат в релизной ветке и открой PR в `master`.
После проверки развёртывания оформи датированную секцию changelog и версию
OpenAPI. Создавай подписанный тег версии после попадания релизного коммита
в `master`.

`make ui-test` проверяет вход и выход, сохранение языка и темы, формы клиентов и туннелей, ошибки внутри форм, обслуживание, экспорт и кэш QR для AWG 2.0/3.x. Chromium запускается с настольным и мобильным размером окна, светлой/тёмной темой и английским/русским UI. Тесты используют настоящие HTTP handlers и временные данные при `APPLY_CONFIG=false`; они не подтверждают передачу VPN-трафика или совместимость нативных мобильных клиентов.

Runner запускает изолированные loopback-backend на портах `51924`–`51927` и удаляет их временные каталоги при штатном завершении. `UI_TEST_PORT` меняет первый порт диапазона. Существующие серверы не переиспользуются, настройки окружения рабочего развёртывания не передаются в backend. Traces, скриншоты и видео в CI отключены, поскольку экспорты содержат ключи; отчёты тестов исключены из Git и не загружаются как артефакты.

Frontend source находится в `web/` и собирается через Vite + Preact + TypeScript.

Generated output находится в `internal/server/static/` и встраивается в Go-бинарь через `embed.FS`. Эти файлы нужно обновлять командой:

```bash
npm ci
npm run ui:build
```

Для dev-сервера frontend:

```bash
npm run ui:dev
```

`ui:dev` проксирует `/api` и `/clients` на локальный backend `127.0.0.1:51821`.

Runtime и Docker image не требуют Node/npm/Deno. Эти инструменты нужны только для разработки и CI.

## Backend

Основные зоны:

- `cmd/awg-forge`: CLI entrypoint;
- `internal/app`: service layer, state mutations, rollback, rendering/apply orchestration;
- `internal/backup`: encrypted backup and restore validation;
- `internal/config`: env/state model;
- `internal/firewall`: managed iptables check/repair model;
- `internal/protocol`: protocol profiles and validation;
- `internal/render`: server/client config rendering;
- `internal/server`: Web UI/API;
- `internal/doctor`: diagnostics;
- `internal/support`: secret-free support bundle generation;
- `internal/updates`: AmneziaWG upstream update checks.

`internal/protocol` владеет упорядоченным реестром профилей, их ID, отображаемыми именами, версиями, редактируемыми параметрами, значениями по умолчанию, валидацией и рендерингом. `internal/server` владеет только представлением для браузера: вкладками, групповыми метками, признаком экспериментального профиля и runtime-доступностью. Frontend получает имя и статус профиля из `/api/state` и не должен поддерживать собственную таблицу соответствия profile ID. При добавлении профиля его нужно один раз зарегистрировать в `internal/protocol`, добавить server presentation metadata и расширить тесты полноты реестра и API-каталога.

## Checkpoint обновления снимка

[Дизайн доставки](../design/snapshot-refresh-delivery.md) описывает реализованный
read-only протокол. Migration 12 добавляет durable операции и archive validation;
restore удаляет очередь в транзакции сброса authority. Единый worker узла управляет
sequence и повторами pending result, включая DB-off. UI source хранится в `web/`;
embedded static пересобирается через `npm run ui:build`. Contracts и negative tests
проверяют strict JSON, коррелированный success, replay и fencing. Выполни `make ci`,
`make quality`, `make security-fast`, `go test -race ./...`; приёмка итогового образа
требует настоящего TLS/mTLS worker, браузера и Linux-root recovery tests. Native
multi-host G12 остаётся самостоятельным release requirement.

CI тега проверяет принадлежность коммита истории `master` и заметки релиза.
Он собирает образ `linux/amd64` на Ubuntu 26.04, запускает Docker smoke-тесты
и Trivy и проверяет UDP-реле с тем же образом на Ubuntu 24.04. Публикация
GitHub Release зависит от успешной публикации образа.
