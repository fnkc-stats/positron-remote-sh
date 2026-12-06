# Что настроить нам

Первая настройка сервера, Gitea и команды. Повседневная работа, обновление, откат, восстановление и вывод сервера из
работы — в [руководстве оператора](operations.md); все команды и настройки — в [справочнике](reference.md).

positron-remote-sh может стоять на одном сервере рядом с positron-remote: у него свои учётная запись (`fnkcsh`),
папки (`/opt/fnkc-ctl-sh`, `/etc/fnkc-ctl-sh`), имена контейнеров и томов (`fnkcsh-…`), тег журнала и таймер
(`fnkc-ctl-sh…`). Команды `fnkc-ctl` в `PATH` он не ставит (`/usr/local/bin/fnkc-ctl` — команда positron-remote):
администратор вызывает программу по полному пути, `sudo /opt/fnkc-ctl-sh/fnkc-ctl admin …`. Переноса проектов,
настроек или пользователей из positron-remote нет: проекты открываются заново из Gitea.

## 1. Сервер

Нужны Linux с systemd, Docker Engine и на сервере:

- `/bin/bash` версии 5 или новее; OpenSSH server, в `/etc/ssh/sshd_config` которого `Include
  /etc/ssh/sshd_config.d/*.conf` стоит до любого блока `Match`;
- util-linux (`flock`, `setpriv`, `logger`), `getent`, coreutils (`sha256sum`, `timeout`), GNU tar, gzip, `jq`;
- GitHub CLI (`gh`): сервер проверяет provenance образов офлайн через `gh attestation verify`;
- для разовых архивов томов — restic 0.17 или новее; Python 3 — только на хосте, где рендерятся проверенные отчёты
  (`render-reviewed.py`). Node.js не нужен.

Установщик останавливается, если отсутствует обязательная зависимость, в том числе gzip для загрузки образов.
Если restic отсутствует или его версия ниже 0.17, установщик предупреждает об этом и продолжает работу.
Python 3 установщик не проверяет.

1. Возьмите `fnkc-ctl-sh-server.tar.gz` и `fnkc-ctl-sh-server.tar.gz.sha256` из
   [последнего выпуска](https://github.com/fnkc-stats/positron-remote-sh/releases/latest) (выпуски собирает workflow
   `release.yml` этого репозитория, см. [Выпуски](#выпуски)). На компьютере с `gh` сверьте контрольную сумму и
   подпись, затем перенесите архив на сервер:

   ```bash
   sha256sum -c fnkc-ctl-sh-server.tar.gz.sha256
   gh attestation verify fnkc-ctl-sh-server.tar.gz --repo fnkc-stats/positron-remote-sh
   ```

2. Распакуйте архив в папку, куда не может писать никто, кроме root, и запустите установщик из неё. В архиве на верхнем
   уровне лежат `server/` (с `install.sh` и `agent.example.json`) и `container/`; установщик копирует их от имени
   root, поэтому папку, доступную на запись другим (например, просто `/tmp` или домашнюю папку другого пользователя),
   не используйте:

   ```bash
   d="$(sudo mktemp -d)"      # /tmp/tmp.XXXXXX, владелец root, права 700
   sudo tar -xzf fnkc-ctl-sh-server.tar.gz -C "$d"
   sudo "$d/server/install.sh"
   sudo rm -rf "$d"
   ```

   Установщик ставит выпуск в `/opt/fnkc-ctl-sh/releases/`, создаёт служебную учётную запись `fnkcsh` (в группе
   `docker`), `/etc/fnkc-ctl-sh/agent.json` из образца (только если его ещё нет),
   папку ключей `/etc/fnkc-ctl-sh/keys`, корень доверия Sigstore `/etc/fnkc-ctl-sh/trusted-root.jsonl` и
   еженедельный таймер `fnkc-ctl-sh-trust-root.timer`, фрагмент sshd `/etc/ssh/sshd_config.d/00-fnkc-ctl-sh.conf`
   (для `fnkcsh` запрещены переадресация и TTY), проверяет его (`sshd -t`) и перезагружает sshd ещё до переключения
   выпуска; если sshd его не принял, возвращает прежний фрагмент и оставляет прежний выпуск. В конце он проверяет
   `agent.json` от имени `fnkcsh` и отправляет пробную строку в журнал. Перед переключением выпуска установщик
   создаёт отсутствующий каталог `lockDir` и проверяет, что он принадлежит `fnkcsh` и имеет права `0700`.
   Как всё это убрать (таймер, юниты systemd, учётную запись, папки), сказано в шаге «Удаление программы»
   [чек-листа вывода сервера](operations.md#вывод-сервера-из-работы).
   Подробно: [Установка и
   настройка](operations.md#установка-и-настройка).

   Корень доверия установщик скачивает через `gh`. Если у сервера нет доступа к GitHub, сделайте файл на компьютере с
   `gh` (`gh attestation trusted-root > trusted-root.jsonl`), перенесите его и запустите установщик так:
   `sudo FNKC_TRUSTED_ROOT=trusted-root.jsonl "$d/server/install.sh"`. Без корня доверия установка проходит, но ни
   один образ не пройдёт проверку provenance.

3. Настройте `/etc/fnkc-ctl-sh/agent.json` (образец: [server/agent.example.json](../server/agent.example.json);
   все ключи — в [справочнике](reference.md#настройки-сервера-etcfnkc-ctl-shagentjson)):

   - `allowedImages`: `ghcr.io/fnkc-stats/r-env` (образы окружений собирает и публикует positron-remote);
   - `provenanceRepository` и `provenanceWorkflow`: кто должен был подписать образ, по умолчанию
     `fnkc-stats/positron-remote` и `.github/workflows/positron.yml`;
   - `limits` (память, CPU, процессы на проект), `maxProjectsPerUser`, `maxMemoryPerUser`, `reserveMemory`;
   - `idleMinutes`: в образце `120` (2 часа простоя). Если поле отсутствует или равно `0`, остановка отключена;
   - `pullImages`: `true`, только если у сервера есть доступ к реестру.

4. Проверяйте настройки после каждой правки (можно запустить без `sudo`):

   ```bash
   sudo /opt/fnkc-ctl-sh/fnkc-ctl admin check-config
   ```

   Команда печатает действующие значения вместе со значениями по умолчанию и предупреждает о неизвестных ключах.

5. Проверьте sshd: `sudo sshd -T -C user=fnkcsh,host=localhost,addr=127.0.0.1 | grep disableforwarding` → `yes`.

Сервер проверяет подпись и provenance каждого образа до того, как создаёт из него контейнер: клиент присылает bundle
аттестации и манифест образа, сервер сверяет sha256 манифеста с закреплённым дайджестом и проверяет подпись офлайн с
`/etc/fnkc-ctl-sh/trusted-root.jsonl`. Прошедший проверку дайджест запоминается (настройка `verifiedDir`), и
следующие запуски этого образа проверки не требуют; работающий проект переподключается без неё. Таймер
`fnkc-ctl-sh-trust-root.timer` раз в неделю обновляет корень доверия (скрипт
`/opt/fnkc-ctl-sh/current/server/refresh-trust-root.sh`; при неудаче остаётся прежний файл).

### Сеть Docker

У каждого проекта своя bridge-сеть `fnkcsh-<пользователь>-<проект>-net`. Она живёт, пока существует проект: остановка
её не удаляет (следующий запуск поднимает тот же остановленный контейнер, а он ссылается на эту сеть), удаляет её только
удаление проекта. Сети проектов positron-remote на том же хосте берут адреса из тех же пулов. Пулов Docker по
умолчанию хватает примерно на 30 сетей; когда они кончаются, запуск нового проекта получает ошибку `capacity` («Docker
has no free address range for the project's network»). Установщик предупреждает, если в `/etc/docker/daemon.json` нет
`default-address-pools`.

Задайте пул, который не пересекается с сетями организации и VPN (пример: 256 сетей по `/24`):

```json
{
  "default-address-pools": [{ "base": "10.200.0.0/16", "size": 24 }]
}
```

Если `daemon.json` уже есть, добавьте ключ к остальным. Затем перезапустите Docker, когда проекты не работают
(`sudo /opt/fnkc-ctl-sh/fnkc-ctl admin stop-all --all-users`, и остановите проекты positron-remote): `sudo systemctl restart
docker`. Уже созданные сети сохраняют свои адреса; новый пул действует для новых сетей.

## 2. Gitea

Шаблоны и образы окружений общие с positron-remote: образы собирает и публикует
[positron-remote](https://github.com/fnkc-stats/positron-remote), этот репозиторий их только использует по дайджесту.

1. Шаблоны: по одному репозиторию на версию R, например `template-r-4.5`, `template-r-4.6` (имя задаёт настройка
   расширения `templateRepository`, по умолчанию `template-r-{series}`). В каждом:

   - `container.json`: `{ "image": "ghcr.io/fnkc-stats/r-env@sha256:<дайджест окружения этой серии>" }` — R-окружение,
     не образ с сервером Positron;
   - `renv.lock`: копия `env/versions/<серия>/renv.lock` из того коммита positron-remote, из которого собран этот
     дайджест;
   - `.gitignore` (например `.Rhistory`, `.Rproj.user/`, `renv/library/`);
   - `renv/.gitignore` (`library/`, `local/`, `cellar/`, `lock/`, `python/`, `sandbox/`, `staging/`).

2. Новое окружение серии — новый коммит шаблона (`container.json` и `renv.lock` вместе). Существующие проекты при этом
   не меняются; переводите их по одному коммитом с ревью. Отстал ли шаблон, видно в панели **Environment Images**
   расширения.

## 3. Пользователи

Имя пользователя — строчные латинские буквы и цифры, начинается с буквы, до 32 знаков.

1. Добавление: `sudo /opt/fnkc-ctl-sh/fnkc-ctl admin add-user anna anna.pub` (или ключ строкой в кавычках:
   `"ssh-ed25519 AAAA…"`). Команда пишет ключ в `/etc/fnkc-ctl-sh/keys/anna.pub` и строку в `authorized_keys`
   учётной записи `fnkcsh` с принудительной командой. При замене ключа команда сообщает об этом в stderr.
   Пользователь сам добавляет тот же ключ в Gitea.
2. Отключение: `sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-user anna`. Команда сначала проверяет, что вся работа
   пользователя в Gitea, и иначе отказывает (`--lose-work` — отозвать сразу, без проверки, см.
   [Отключение пользователей](operations.md#отключение-пользователей)). Оставшиеся проекты:
   `sudo /opt/fnkc-ctl-sh/fnkc-ctl admin projects anna`; удаление после проверки:
   `sudo /opt/fnkc-ctl-sh/fnkc-ctl admin remove-project anna <проект> --delete`. Кто что запустил:
   `sudo /opt/fnkc-ctl-sh/fnkc-ctl admin status`.
3. Вывод сервера из работы: сначала все отправляют работу в Gitea, затем отзыв доступа и уборка —
   [чек-лист](operations.md#вывод-сервера-из-работы).

## 4. Что раздать команде

По доверенному каналу (не тем, которым может воспользоваться посторонний):

- Файл настроек клиента `~/.config/fnkc-ctl-sh/config.json` (на Windows — `%USERPROFILE%\.config\fnkc-ctl-sh\config.json`;
  в расширении — **Import Configuration…**). Образца в репозитории нет; минимальный файл:

  ```json
  {
    "hosts": [{ "name": "team", "ssh": "fnkcsh@<сервер>" }],
    "gitRemotes": ["ssh://git@<gitea>:2221/stats"]
  }
  ```

  Остальные ключи — в [справочнике](reference.md#настройки-клиента-configfnkc-ctl-shconfigjson).
- Отпечатки ключей хостов:

  ```bash
  ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub              # сервер, на самом сервере
  ssh-keyscan -p 2221 <gitea> 2>/dev/null | ssh-keygen -lf -     # Gitea; сверьте с ключом в его конфигурации
  ```

  Если сервер переустановлен с тем же адресом, его ключ новый: раздайте новый отпечаток так же и предупредите, что ключ
  сменился ([порядок замены](operations.md#резервные-копии-и-восстановление-сервера), «Сервер пересобран с тем же
  адресом»).
- Версию Positron, под которую positron-remote собирает слои с сервером Positron (`env/positron.args` в
  positron-remote): все ставят её и выключают автоматические обновления Positron.
- Предупреждение: если у кого-то стоит и расширение positron-remote, не заводить в обоих проекты с одинаковыми
  именами (оба называют SSH-подключение к проекту его именем).

**Порядок обновления: сначала сервер, потом клиенты.** Новый сервер работает с клиентами предыдущего выпуска.
Расширение сравнивает с ответом каждого сервера файл выпуска `fnkcsh-projects-compat.json` (протокол и возможности) и
предлагает обновление, только когда все серверы из настроек пользователя к нему готовы. Откат сервера:
`sudo /opt/fnkc-ctl-sh/install.sh --rollback` ([подробнее](operations.md#обновление-и-откат)).

## 5. Резервные копии

Резервных копий томов нет: вся работа должна быть в Gitea, это единственная точка восстановления; незапушенное может
пропасть вместе с сервером, и администратор его не восстанавливает. Скажите это команде. Разовые архивы томов —
инструмент оператора на случай аварии: [Резервные копии и восстановление
сервера](operations.md#резервные-копии-и-восстановление-сервера).

## Выпуски

Выпуск `fnkcsh-projects-v<версия>` этого репозитория собирает workflow `release.yml`. Он запускается сам после
каждого push в `main`, если с прошлого выпуска изменились `server/`, `container/`, `client/` или `extension/`; его можно
запустить и вручную (Actions → Release → Run workflow, ветка `main`), тогда выпуск будет в любом случае. Сначала
проходят все проверки CI, в том числе настоящая проверка provenance опубликованного образа Positron, закреплённого в
шаблоне: без неё выпуск не публикуется. Перед упаковкой workflow проверяет ответ `ping` нового сервера
на совместимость с расширением и `fnkc`. Если хотя бы одному клиенту не хватает возможностей или версии протокола,
выпуск не публикуется.
Версия — `<major.minor из extension/package.json>.<номер запуска>`. В выпуске:

| Файл | Что это |
| --- | --- |
| `fnkc-ctl-sh-server.tar.gz` | пакет сервера: `server/` и `container/` на верхнем уровне, `server/VERSION` = версия выпуска |
| `fnkc` | клиент для терминала (`fnkc list`, `stop`, `doctor`) |
| `fnkcsh-projects.vsix` | расширение Positron |
| `fnkcsh-projects-compat.json` | что расширению нужно от сервера: `protocol` и `capabilities` |
| `<файл>.sha256`, `SHA256SUMS` | контрольные суммы (`sha256sum -c SHA256SUMS`) |

У каждого файла есть аттестация сборки: `gh attestation verify <файл> --repo fnkc-stats/positron-remote-sh`. В заметках
выпуска сказано, менялись ли `server/` и `container/` с прошлого выпуска: если нет, сервер обновлять не нужно. Сервер
сам не обновляется: новую версию администратор ставит, как в шаге 1 раздела [Сервер](#1-сервер).
