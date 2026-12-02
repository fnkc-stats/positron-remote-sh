# positron-remote-sh

Проекты в отдельных контейнерах на командном сервере, открываемые из Positron по SSH, — как
[positron-remote](https://github.com/fnkc-stats/positron-remote), но только на SSH, bash и Docker, без Node.js на
сервере и у аналитиков. Каждый проект — свой контейнер; репозиторий клонируется внутри контейнера; проект называется
так же, как репозиторий в Gitea. Образы окружений (R-пакеты и сервер Positron) собирает и публикует positron-remote,
проект закрепляет образ по дайджесту в `container.json`.

Состоит из трёх частей:

- **сервер**: скрипты на bash в `/opt/fnkc-ctl-sh/current/`, учётная запись шлюза SSH `fnkcsh` с принудительной
  командой `fnkc-ctl`; у пользователей нет доступа к Docker;
- **расширение Positron FNKC Projects SH** (`fnkc-stats.fnkcsh-projects`): открывает, останавливает и удаляет
  проекты, обновляется само из [релизов](https://github.com/fnkc-stats/positron-remote-sh/releases);
- **`fnkc`** — небольшая программа на bash для терминала: `fnkc list`, `fnkc stop <проект>`, `fnkc doctor`.

Расширение и сервер можно ставить рядом с positron-remote: имена, папки и контейнеры у них разные. Только не
открывайте проекты с одинаковыми именами в обоих расширениях
([почему](docs/workflow.md#если-стоят-оба-расширения)).

## Аналитикам

- [Коротко: как работать с проектом](docs/manual.md)
- [Подробная инструкция](docs/workflow.md), в том числе [командная строка `fnkc`](docs/workflow.md#командная-строка-fnkc)

Быстрый старт:

1. Получите у администратора адрес сервера, отпечаток его SSH-ключа хоста, адрес Gitea и файл `config.json`.
   Отправьте администратору свой **публичный** SSH-ключ (`~/.ssh/id_ed25519.pub`) и добавьте его в свою учётную
   запись Gitea.
2. Установите Positron той версии, которую назовёт администратор, и расширение из
   [последнего выпуска](https://github.com/fnkc-stats/positron-remote-sh/releases/latest/download/fnkcsh-projects.vsix):
   в Positron **Extensions → … → Install from VSIX**. Дальше расширение обновляется само.
3. Выполните **FNKC Projects SH: Import Configuration…** и выберите `config.json`.
4. Сверьте ключи хостов с полученными отпечатками, затем выполните `ssh-add` для своего ключа.
5. Выполните **FNKC Projects SH: Check Setup** и исправьте всё, о чём она сообщит (в том числе выключите
   автоматические обновления Positron).
6. Выполните **FNKC Projects SH: Open Project…** и введите имя репозитория, например `thesis` (или `владелец/имя`,
   или ссылку на репозиторий из Gitea). Первое открытие нового образа на сервере занимает несколько минут, следующие —
   секунды.
7. Работайте в открывшемся окне, коммитьте и пушьте как обычно. Закончив, выполните **FNKC Projects SH: Stop This
   Project and Close the Window**. После намеренной установки пакетов сначала выполните в терминале
   `fnkc-projects snapshot`, проверьте и закоммитьте `renv.lock`.

Новый репозиторий проекта создаётся в Gitea из шаблона нужной версии R: в нём уже есть `container.json` и `renv.lock`.

## Администраторам

Установка сервера, обновления, резервное копирование и отключение пользователей: [docs/admin-setup.md](docs/admin-setup.md),
[docs/operations.md](docs/operations.md), [docs/reference.md](docs/reference.md). **Обновления: сначала сервер, потом
клиенты** — расширение предлагает обновление само, когда серверы готовы.

## Разработка

План — [docs/plan.md](docs/plan.md); контракт сервера — [docs/spec.md](docs/spec.md); поведение, которое нужно
сохранить, — [reference/](reference/) (замороженные документы positron-remote); как добавлять запросы, команды и
тесты — [docs/conventions.md](docs/conventions.md). Тесты на bats с подменными `docker`/`ssh`/`gh`.

Проверки перед коммитом: `./lint.sh --install-hook`.
