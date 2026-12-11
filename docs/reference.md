# Справочник администратора

Команды, настройки, файлы и скрипты сервера positron-remote-sh. Установка — [Что настроить нам](admin-setup.md),
повседневная работа — [Руководство оператора](operations.md). Точный протокол шлюза — [docs/spec.md](spec.md).

## Программа на сервере `fnkc-ctl`

Программа — `/opt/fnkc-ctl-sh/fnkc-ctl` (обёртка, которая запускает `/opt/fnkc-ctl-sh/current/server/fnkc-ctl`); в
`PATH` её нет. Перед работой она очищает окружение (оставляет только `SSH_ORIGINAL_COMMAND`, `SSH_CONNECTION` и для
`admin` — `SUDO_USER`), поэтому переменные окружения на неё не влияют.

| Команда | Что делает |
| --- | --- |
| `fnkc-ctl serve --user <user> [--agent-config <файл>] [--path <папки>]` | Принудительная команда в `authorized_keys` (пишет `admin add-user`): выполняет запрос из `SSH_ORIGINAL_COMMAND` (`fnkc-ctl agent <запрос> …`, см. [Запросы шлюза](#запросы-шлюза)). Вручную не запускается; `--path` (вместо постоянного `PATH`) — только для тестов. |
| `sudo /opt/fnkc-ctl-sh/fnkc-ctl admin <команда> …` | Команды администратора (ниже). Все, кроме `check-config` и `resolve-image`, требуют root. Команда, которой нет в этом выпуске: `admin <команда>: no such command in this release`. |

Команды администратора. У всех есть `--account <имя>` (служебная учётная запись, по умолчанию `fnkcsh`) и
`--agent-config <файл>` (по умолчанию `/etc/fnkc-ctl-sh/agent.json`). Изменяющие команды (`remove-project` — только
с `--delete`) пишут строку в [журнал](operations.md#журнал-запросов) (`command=admin-<команда>`); сообщения идут в
терминал.

| Команда | Что делает |
| --- | --- |
| `add-user <имя> <файл ключа \| "ключ">` | Пишет `<keysDir>/<имя>.pub` и строку `authorized_keys` с принудительной командой, обе атомарно, под блокировкой `host`; при замене прежнего ключа этого пользователя пишет сообщение в stderr. Имя: `^[a-z][a-z0-9]{0,31}$`. Ключи: ed25519, RSA, ECDSA и их `sk-` варианты. |
| `remove-user <имя> [--lose-work]` | Проверяет каждый проект пользователя на работу не в Gitea и отказывает («not revoked», код 1), если она есть или проект не удалось проверить; затем удаляет ключ и строку (под блокировкой `host`), останавливает работающие проекты и перечисляет оставшиеся. Тома не удаляются. `--lose-work` — без проверки ([подробно](operations.md#отключение-пользователей)). |
| `list-users` | Пользователи со строкой `fnkc-ctl-sh:<имя>` в `authorized_keys`, по одному в строке. |
| `status [--sizes] [--json]` | Проекты всех пользователей (и удалённых): состояние, последний запуск, память, образ, Positron, тома; память хоста против ограничений; установленные выпуски (`Installed release`, строки `!`); тома восстановления. `--sizes` — размеры томов (медленно); `--json` — документ. Только чтение. |
| `projects <user> [--sizes] [--json]` | То же для одного пользователя, и после `remove-user`. |
| `remove-project <user> <project> [--delete] [--lose-work]` | Что потеряет удаление проекта (отчёт, как у Delete в расширении), под блокировкой проекта. `--delete` удаляет контейнер, тома и сеть, если вся работа в Gitea (иначе «not deleted», код 1); с `--lose-work` — всё равно. Работающий проект, контейнер восстановления, том восстановления под именем проекта или чужой объект — отказ. |
| `stop-all <user> \| --all-users [--yes]` | Перечисляет работающие проекты, спрашивает `[y/N]` (без терминала — только с `--yes`) и останавливает каждый под его блокировкой. Не остановленный проект назван, код 1. |
| `check-config [файл]` | Действующие настройки с подставленными значениями по умолчанию (JSON); предупреждения о неизвестных ключах — с подсказкой, на какой ключ похоже; код 1 и причина, если файл неверен. Root не нужен. |
| `resolve-image <репозиторий@sha256:…>` | Печатает неизменяемый ID разрешённого и проверенного образа на этом хосте или отказывает с причиной ([подробно](operations.md#резервные-копии-и-восстановление-сервера)). Если запись о загрузке недоступна, команда предлагает повторить запуск через `sudo`. |
| `record-image <репозиторий@sha256:…>` | Записывает ID образа, загруженного без записи о загрузке, если его использует ровно такой контейнер проекта; запись от имени служебной учётной записи. |
| `support-export [--since <время>] [--identifiers] [--json]` | Обезличенная выдержка из журнала запросов за последние сутки. `--since` задаёт начало периода в формате `journalctl`, `--json` выдаёт JSON, `--identifiers` включает исходные поля журнала ([подробно](operations.md#журнал-запросов)). |

## Запросы шлюза

Пользователь входит как `fnkcsh@<сервер>`; его ключ выполняет только `fnkc-ctl serve --user <user>`, а команда
SSH — `fnkc-ctl agent <запрос> [аргументы]`. Ответ — одна строка JSON: `{"ok":true,"result":…}` или
`{"ok":false,"error":"…","code":"…"}`. Шлюз перепроверяет ключ пользователя при каждом запросе.

| Запрос | Что делает |
| --- | --- |
| `ping` | Версия сервера, `protocol`, `minProtocol`, `capabilities`, пользователь, нужен ли provenance и дата корня доверия. Удобен для ручной проверки: `ssh fnkcsh@<сервер> fnkc-ctl agent ping`. |
| `list` | Проекты пользователя: состояние, память, простой. Память и простой сервер собирает не дольше 15 с; что не успел, опускает и помечает проект `metricsMissing` (на панели: «usage unknown»). |
| `images` | Образы на хосте: размер, сколько контейнеров из них (чужие — только числом). |
| `start` | Открытие проекта (запрос JSON на stdin): создание или запуск контейнера, проверка образа и provenance, допуск по бюджетам, готовность. |
| `stop <project> [<repository>]` | Остановка (до 90 секунд). |
| `busy <project>` | Что сейчас считает в контейнере. |
| `keep <project>` | Продлевает работу без окна на 3 дня. |
| `checkout <project>` | Что сейчас в рабочей копии (коммит, закреплённый образ). |
| `remove-check <project>` | Отчёт перед удалением и его отпечаток. |
| `remove <project> <fingerprint>` | Удаление, если отпечаток не изменился. |
| `install-image <образ>` | Приём образа потоком от клиента ([Образы окружения](operations.md#образы-окружения)). |
| `connect <project>` | Поток SSH к sshd контейнера (ProxyCommand для Positron). |

### Коды ошибок

| Код | Когда |
| --- | --- |
| `image-missing` | закреплённого образа нет на хосте: клиент его присылает |
| `checkout-pins` | рабочая копия закрепляет другой образ |
| `quota` | превышены ограничения пользователя (`maxProjectsPerUser`, `maxMemoryPerUser`) |
| `capacity` | не хватает памяти хоста (`reserveMemory`), запуск запрещён (`maxProjectsPerUser: 0`) или у Docker кончились адреса для сетей проектов (`default-address-pools`) |
| `busy` | блокировка не освободилась вовремя |
| `image-rejected` | загруженный образ не совпал с дайджестом, размером, архитектурой или границами |
| `provenance-refused` | аттестация образа не прошла проверку |
| `replacement-not-ready` | новый контейнер работает, но не готов (Discard and Retry) |
| `unknown-command` | неизвестный запрос |
| `incompatible` | клиент и сервер несовместимы (ставит только клиент) |

## Настройки сервера `/etc/fnkc-ctl-sh/agent.json`

Образец: [server/agent.example.json](../server/agent.example.json); установщик создаёт файл из него один раз.
Проверка: `sudo /opt/fnkc-ctl-sh/fnkc-ctl admin check-config`. Значения по умолчанию под `~` — домашний каталог служебной
учётной записи. Пути — абсолютные; размеры памяти — `^[0-9]+[bkmgBKMG]?$`, больше нуля. Неизвестные ключи шлюз
пропускает, `check-config` о них предупреждает (в том числе о `docker`, `serverUrlTemplate` и других ключах
positron-remote, которых здесь нет).

| Ключ | По умолчанию | Значение |
| --- | --- | --- |
| `allowedImages` | `["ghcr.io/fnkc-stats/r-env"]` | Точные репозитории образов, которые можно запускать (только с дайджестом). |
| `keysDir` | — (в образце `/etc/fnkc-ctl-sh/keys`) | Ключи пользователей `<keysDir>/<user>.pub`. Путь обязателен. Все существующие каталоги в этом пути должны принадлежать root и быть недоступны на запись группе и остальным. Символические ссылки и компоненты `..` не допускаются. Это проверяют `check-config`, `add-user` и `remove-user`. |
| `limits` | `{ "memory": "4g", "cpus": "2", "pids": 512 }` | Ограничения каждого контейнера проекта. |
| `maxProjectsPerUser` | `2` | Сколько проектов пользователь может запускать одновременно (от 0 до 10000). При `0` запуск запрещён (обслуживание). |
| `maxMemoryPerUser` | `16g` | Сумма `limits.memory` работающих проектов пользователя. |
| `reserveMemory` | `2g` | Память хоста, которую допуск не раздаёт. |
| `idleMinutes` | `0` (в образце `120`) | Остановка при простое в минутах, 0–525600 (`0` отключает остановку). Считающий контейнер без окна останавливается через 3 дня после закрытия последнего окна. |
| `idleCheckSeconds` | — (60) | Интервал проверки простоя в секундах, от 0 до 86400. При `0` используется значение по умолчанию. Только для тестов. |
| `skipExtensions` | Jupyter, Python debugpy, Ruff, Pyrefly, GitHub PR | Префиксы id встроенных расширений Positron, которые не ставятся в контейнеры; `[]` — ставить все. |
| `pullImages` | `false` | Пробовать `docker pull` недостающего образа до загрузки с клиента. |
| `imageStagingDir` | `~/.cache/fnkc-ctl/images` | Где принимаются и проверяются загруженные образы; в `loaded/` — ID каждого загруженного образа. |
| `imageReserve`, `maxUnpackedImage`, `maxImageStorage` | `2g`, `64g`, `128g` | Свободное место, которое загрузка оставляет; наибольший распакованный образ; сколько места могут занимать образы. |
| `lockDir` | `~/.cache/fnkc-ctl/locks` | Каталог блокировок, один на демон Docker. Владелец — служебная учётная запись, права — `0700`. |
| `extraHosts` | `{}` | Имена хостов для контейнеров (`--add-host`), например только из DNS VPN. |
| `cranMirror` | `https://mirror.truenetwork.ru/CRAN/` | Зеркало CRAN для пакетов, которых нет в образе. |
| `requireProvenance` | `true`, если задан `keysDir` | Требовать GitHub Artifact Attestation образа перед созданием контейнера. |
| `provenanceRepository`, `provenanceWorkflow` | `fnkc-stats/positron-remote`, `.github/workflows/positron.yml` | Кто должен был подписать образ (ветка `refs/heads/main`). |
| `trustedRootFile` | `/etc/fnkc-ctl-sh/trusted-root.jsonl` | Корень доверия Sigstore для офлайн-проверки. Только этот путь: его обновляют установщик и таймер, другой `check-config` (и установщик) отвергает. |
| `verifiedDir` | `~/.cache/fnkc-ctl/verified` | Дайджесты, прошедшие проверку provenance. |

## Настройки клиента `~/.config/fnkc-ctl-sh/config.json`

Файл раздаёт администратор ([Что раздать команде](admin-setup.md#4-что-раздать-команде)); его читают и расширение, и
`fnkc` (другой путь — переменная `FNKC_CTL_SH_CONFIG`, у `fnkc` — `--config <файл>`). Пути с `~` раскрываются.

| Ключ | По умолчанию | Значение |
| --- | --- | --- |
| `hosts` | — | Серверы: `[{ "name": "<имя>", "ssh": "fnkcsh@<сервер>[:<порт>]" }]`; имя — `^[A-Za-z0-9][A-Za-z0-9_-]*$`, уникальное. |
| `gitRemotes` | `[]` | Откуда можно клонировать проекты, например `ssh://git@<gitea>:2221/stats`. |
| `sshKey` | первый из `~/.ssh/id_ed25519`, `id_ecdsa`, `id_rsa` | Ключ SSH пользователя. |
| `gitCryptKey` | — | Ключ git-crypt для расшифровки данных. |
| `decryptionHosts` | `[]` | Хосты, на которых можно расшифровывать данные git-crypt. |
| `envRepository` | `fnkc-stats/positron-remote` | Где публикуются образы окружений. |
| `templateRepository` | `template-r-{series}` | Имя шаблона Gitea для серии R. |
| `cacheDir` | `~/.cache/fnkc-ctl-sh` | Кеш клиента: скачанные образы, provenance, блокировки. |
| `imageCacheLimit` | `20g` | Сколько места могут занимать скачанные образы. |

## Клиент `fnkc`

Файл `fnkc` из выпуска; нужны `ssh` и `jq` (на Windows — Git Bash). Читает серверы из того же `config.json`.

| Команда | Что делает |
| --- | --- |
| `fnkc list [--host <имя>]` | Проекты на всех серверах (или одном); код 1, если какой-то сервер не ответил. |
| `fnkc stop <project> [--host <имя>]` | Останавливает контейнеры с указанным именем проекта на всех настроенных серверах независимо от репозитория. `--host` выбирает один сервер. Код 1, если какой-то из выбранных серверов не удалось проверить. |
| `fnkc doctor` | Проверяет ssh, git, jq, настройки, ключ SSH и каждый сервер (ping, ключ хоста, отказ ключа, совместимость). |
| `fnkc --help`, `fnkc --version` | Справка и версия. |

## Файлы и имена на сервере

| Что | Где |
| --- | --- |
| Выпуски | `/opt/fnkc-ctl-sh/releases/<версия>-<12 hex>/` (`server/`, `container/`, `MANIFEST`); ссылки `current`, `previous-release` |
| Программа, установщик для отката | `/opt/fnkc-ctl-sh/fnkc-ctl`, `/opt/fnkc-ctl-sh/install.sh` |
| Служебные файлы установщика | `/opt/fnkc-ctl-sh/.install.lock`, `/opt/fnkc-ctl-sh/.release-switch` (только во время переключения) |
| Настройки, ключи, корень доверия | `/etc/fnkc-ctl-sh/agent.json`, `/etc/fnkc-ctl-sh/keys/<user>.pub`, `/etc/fnkc-ctl-sh/trusted-root.jsonl` |
| Согласования и результаты рендера | `/etc/fnkc-ctl-sh/approvals/<id>.json`, `/var/lib/fnkc-ctl-sh/reports/fnkcsh.report.<запуск>` (контейнер и том рендера — `fnkcsh.report.<запуск>`, `fnkcsh.report.<запуск>.work`) |
| Таймер корня доверия | `/etc/systemd/system/fnkc-ctl-sh-trust-root.{service,timer}`, кеш `gh` в `/var/lib/fnkc-ctl-sh-trust-root` |
| sshd | `/etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf` |
| Учётная запись | `fnkcsh` (группа `docker`), `~fnkcsh/.ssh/authorized_keys`: строки `command="/opt/fnkc-ctl-sh/fnkc-ctl serve --user <user>",restrict <ключ> fnkc-ctl-sh:<user>` |
| Контейнер, тома, сеть проекта | `fnkcsh-<user>-<project>`; `fnkcsh-<user>-<project>-project`, `-data`, `-library`; `fnkcsh-ext-<user>-<project>-<arch>-<12 hex>`; `fnkcsh-<user>-<project>-net` |
| Контейнер восстановления, вспомогательные | `fnkcsh.recovery.<user>.<project>`; `fnkcsh.stale.<user>.<project>` (заменённый контейнер, который не удалось удалить; его удаляет следующее открытие); `fnkcsh.read.<user>.<project>.<12 hex>` (чтение томов), `fnkcsh.ext.<user>.<project>.<12 hex>` (подготовка тома расширений) |
| Метки | `fnkcsh.managed=1`, `fnkcsh.user`, `fnkcsh.project`, …; тома восстановления — `fnkcsh.restore`; вспомогательные — `fnkcsh.helper*` |
| Тома восстановления | `fnkcsh.restore.<имя>` |
| Блокировки | `<lockDir>/{host,project-<user>-<project>,image-upload,image-store,restore-<имя>}.kernel` |
| Загруженные образы | собственный тег `fnkcsh.local/<registry>/<path>:sha256-<digest>` (не общий с positron-remote `<repository>:sha256-<digest>`), запись `<imageStagingDir>/loaded/<digest>` |
| Журнал | `journalctl -t fnkc-ctl-sh` |

## Скрипты

Все — в каждом выпуске, `/opt/fnkc-ctl-sh/current/server/`; запускаются от root.

| Скрипт | Что делает |
| --- | --- |
| `install.sh` | Установка или обновление из распакованного пакета ([admin-setup.md](admin-setup.md#1-сервер)); `FNKC_TRUSTED_ROOT=<файл>` — корень доверия без GitHub. `/opt/fnkc-ctl-sh/install.sh --rollback [--yes]` меняет местами действующий и прежний выпуски ([operations.md](operations.md#обновление-и-откат)). |
| `refresh-trust-root.sh [--from <файл>] [назначение]` | Обновляет корень доверия Sigstore (по умолчанию `/etc/fnkc-ctl-sh/trusted-root.jsonl`) через `gh attestation trusted-root` или из файла; при неудаче оставляет прежний. Еженедельно по таймеру `fnkc-ctl-sh-trust-root.timer`. |
| `volume-backup.sh [--account …] [--agent-config …] backup <том> <образ> \| restore <снимок> <архив> fnkcsh.restore.<имя> <образ>` | Разовый зашифрованный архив тома проекта в restic и восстановление в том для проверки ([operations.md](operations.md#резервные-копии-и-восстановление-сервера)). Нужны restic 0.17+ и `RESTIC_REPOSITORY`. |
| `render-reviewed.py <id>` | Рендер согласованного коммита по `/etc/fnkc-ctl-sh/approvals/<id>.json` на отдельном хосте; нужен Python 3. |

Разработка: `./lint.sh` — все статические проверки и тесты bats (pre-commit: `./lint.sh --install-hook`).

## Workflow CI

| Workflow | Когда | Что делает |
| --- | --- | --- |
| `ci.yml` | каждый PR и push в main | `lint` (обязательная проверка результатов `lint-static` и `bats`), `lint-static` (`./lint.sh --static`: shellcheck, shfmt, actionlint, gitleaks по всей истории), `bats` (три параллельных задания в тестовом образе Linux), `integration` (каждый `test/integration/*.sh` с настоящим Docker), `provenance-pin` (опубликованный образ Positron из закрепления шаблона проходит настоящую проверку provenance, как на сервере: `.github/scripts/provenance-pin.sh`), `extension` (typecheck, тесты, сборка `.vsix`), `client-windows` (тесты `fnkc` под Git Bash). |
| `release.yml` | push в main, если с прошлого выпуска изменились `server/`, `container/`, `client/` или `extension/`; вручную из main | Сначала `ci.yml`, затем выпуск `fnkcsh-projects-v<версия>` ([Выпуски](admin-setup.md#выпуски)): только новейший коммит main, через черновик, сверенный после загрузки; «последним» становится только более новый. Если за время сборки main ушёл вперёд, запуск от push завершается с уведомлением: выпуск соберёт запуск для нового коммита. |
| `checks.yml` | по понедельникам; вручную | `ci.yml` на main и проверка последнего выпуска так, как его скачивают пользователи: все файлы, контрольные суммы, файл совместимости, состав пакета сервера и аттестации. |
