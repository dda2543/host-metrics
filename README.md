# host-metrics — метрики хостовых машин в стенд мониторинга

**Назначение (уточнено владельцем 2026-12-12): самостоятельный сервис сбора метрик, а не
надстройка над `Monitoring`.** Ставится на хостовые машины серверной инфраструктуры и передаёт
их метрики в VictoriaMetrics стенда. Один репозиторий, четыре роли.

Репозиторий: `git@github.com:dda2543/host-metrics.git` (клон:
https://github.com/dda2543/host-metrics). Ветка — `main`.
Связан с `/notes/project-monitoring.md` (стенд) и `/notes/HANDOFF.md` (состояние стенда).

## Транспорт: push через vmagent (решение владельца 2026-12-12)

На каждой машине стоит локальный стек, и он сам приносит метрики в стенд:

```
  хост (всё слушает на loopback)                      мониторинговый VLAN
  ┌────────────────────────────────────────┐
  │ node_exporter :9100   железо, диски    │
  │ blackbox      :9115   пробы /health ─┐ │      POST /api/v1/write
  │ сервис LLM    :8080   свой /metrics ─┼─┤──► vmagent :8429 ──────────► VM :8428
  └────────────────────────────────────────┘   (буфер на диске)          (вход из VLAN)
```

Почему push, а не pull (VM скрейпит цели):

- **буфер.** vmagent копит на диск, когда стенд недоступен, и досылает — перезапуски и простой
  стенда не превращаются в дыры в истории. У pull такой свойства нет;
- **k8s не надо дырявить.** Внутри кластера остаётся DaemonSet с vmagent, наружу идёт один
  `remote_write`. Не нужны ни `hostNetwork` у node-exporter, ни NodePort у kube-state-metrics;
- **у стенда нет исходящих в LAN вообще.** Сеть `monitoring` остаётся `Internal=true`, вторая
  сеть (`hostview`) не нужна никому — схема C отменена вместе с переходом на push;
- новый хост = поставить роль; на стороне стенда не меняется ничего.

**Цена, принятая осознанно:** у VM появляется **входящий** порт записи. В single-node OSS нет
авторизации, поэтому границу держат три вещи: выделенный мониторинговый VLAN (решение владельца),
`deploy/nftables/ingress-guard.nft` (писать разрешено только подсети VLAN) и — открытый вопрос —
TLS/mTLS на самой VM. Плюс: при длительном простое стенда буфер упирается в
`VMAGENT_BUFFER_KB` и начинает отбрасывать старые блоки; это видно по метрикам самого vmagent.

## Роли

| Роль | Что ставим | Что скрейпит vmagent локально |
|---|---|---|
| `monitoring-host` | node_exporter + vmagent | `127.0.0.1:9100` |
| `server` | node_exporter + vmagent | `127.0.0.1:9100` |
| `llm-server` | node_exporter + blackbox_exporter + vmagent | железо + `/metrics` сервиса + пробы `/health` через blackbox |
| `k8s-cluster` | DaemonSet node-exporter + kube-state-metrics + vmagent (манифесты не написаны) | поды экспортёров внутри кластера |

Разница между ролями — только в конфиге скрейпа (`deploy/vmagent/`), юниты общие.
`node_exporter` и `vmagent` слушают **только loopback**: наружу из машины торчит ровно один
исходящий `remote_write`, входящих портов на хостах нет вообще.

## Что должно измениться в основном репозитории (Monitoring)

1. `deploy/podman/victoria-metrics.container` — `PublishPort=@VM_WRITE_ADDR@:@VM_WRITE_PORT@`
   (адрес интерфейса стенда в VLAN, значение из `host.env.local`; `0.0.0.0` запрещён).
2. TLS на VM, если решаем mTLS: `--tlsCertFile/--tlsKeyFile/--tlsClientCAsFile` — **имена флагов
   проверять по `--help` контейнера**, как сверяли флаги blackbox; сертификаты только через
   podman `Secret=`, не `Environment=`.
3. `config/vm/scrape.yml` **не меняется**: чужие цели в него не добавляются, там остаётся
   самомониторинг стенда.
4. `scripts/validate.mjs` — разрешить `PublishPort` только на loopback или на `@VM_WRITE_ADDR@`,
   по-прежнему запрещать `0.0.0.0` и не-loopback литералы.
5. `scripts/smoke.mjs` — проверка, что VM принимает записью (`POST /api/v1/write` с тестовым
   блоком) и что метрика от vmagent дошла до базы. «Порт открыт» — недостаточная проверка.
6. Дашборд `json/stand/host.json` — сделан 2026-12-25 в основном репозитории: имена
   подтверждены живой базой, кроме `node_hwmon_*` (см. «Не подтверждено»), и каждый запрос
   панели обязан носить `role=`/`host=` — на это добавлена проверка в `validate.mjs`.

## Установка на хост (без root)

```bash
bash scripts/05-preflight.sh                       # разведка и зависимости роли
bash scripts/install.sh --role server \
     --node-tarball    ~/downloads/node_exporter-<ver>.linux-arm64.tar.gz \
     --vmagent-tarball  ~/downloads/vmagent-linux-arm64-<ver>.tar.gz
sudo nft -f build/ingress-guard.nft                # только на сервере мониторинга, это root
bash scripts/check.sh --role server
```

Версии не назначает репозиторий: `install.sh` читает версию из бинарника и сверяет архитектуру
с хостом (`uname -m` ↔ `goarch`). Так же, как с digest'ами образов стенда.

## Роль `monitoring-host`: метрики хоста самого стенда (решение владельца 2026-12-25)

До этого стенд не видел собственную машину вообще: ни CPU, ни ОЗУ, ни свободного места на
разделе, куда он сам пишет. Роль ставится на хост стенда и закрывает это без контейнеров и
без новых портов.

```bash
bash scripts/05-preflight.sh --check-transport     # что есть на машине, достаём ли VM
bash scripts/install.sh --role monitoring-host --dry-run
bash scripts/install.sh --role monitoring-host \
     --node-tarball    ~/downloads/node_exporter-<ver>.linux-amd64.tar.gz \
     --vmagent-tarball  ~/downloads/vmagent-linux-amd64-<ver>.tar.gz
bash scripts/check.sh --role monitoring-host       # дошли ли метрики до базы
```

Что при этом появляется на хосте и почему именно так:

| | |
|---|---|
| `node_exporter` | user-юнит, слушает `127.0.0.1:9100`. Читает `/proc` и `/sys` своим пользователем — отсюда температуры и кулеры (`hwmon`, `thermal_zone`), реальные интерфейсы хоста и реальные точки монтирования: экспортёр не в контейнере, поэтому нет ни подмены netns, ни префиксов rootfs |
| `vmagent` | user-юнит, слушает `127.0.0.1:8429`, скрейпит локальные экспортёры и пишет `remote_write` в `http://127.0.0.1:8428/api/v1/write` — порт VM уже опубликован стендом; буфер на диске переживает простой стенда |
| метки | `host=<hostname>` и `role=monitoring-host` из `external_labels` vmagent'а, `job=node` и `job=vmagent`. Дашборд стенда `json/stand/host.json` фильтрует по `role=` — приёмник общий, и в той же базе лежат `node_*` других машин (например `cluster="halogen"`), поэтому запрос без `host=`/`role=` смешал бы два хоста |
| `ingress-guard.nft` | **на этом хосте не применяется.** Поток идёт по loopback, нового входящего порта нет, а правило «писать разрешено только подсети VLAN» вырубilo бы и тех, кто уже пишет из локальной сети. `install.sh` сам распознаёт loopback-адрес записи и печатает это вместо команды `sudo nft` |

Проверки при установке: архитектура бинарника против `uname -m`, и **имена коллекторов
против `--help` этой сборки** — юнит собирается как `--collector.disable-defaults
--collector.<имя> …`, а `node_exporter` на неизвестном флаге не стартует вовсе, так что
опечатка в `host.env` иначе выглядела бы как краш-цикл юнита, а не как «нет одной метрики».

Состав коллекторов и почему в нём нет `uptime` — комментарии в `deploy/host.env`.

## Файлы

| Файл | Что делает |
|---|---|
| `deploy/host.env` | значения по умолчанию: подсеть VLAN, адрес/порт записи, роль, лимиты, буфер |
| `deploy/systemd/node-exporter.service` | юнит экспортёра железа (loopback) |
| `deploy/systemd/vmagent.service` | юнит отправщика: scrape локально, remote_write в VM, буфер на диске |
| `deploy/vmagent/scrape.host.yml` | конфиг скрейпа для `monitoring-host`/`server` |
| `deploy/vmagent/scrape.llm.yml` | + метрики LLM-сервиса и пробы `/health` через blackbox |
| `deploy/systemd/blackbox-exporter.service` | юнит проб — ставится только для `llm-server` |
| `deploy/blackbox/blackbox.yml` | модули проб `http_2xx`/`tcp_connect` для этой роли |
| `deploy/nftables/ingress-guard.nft` | входящая граница стенда: писать в VM разрешено подсети VLAN |
| `scripts/install.sh` | рендер и установка юнитов роли, проверка бинарников; `--dry-run`, `--uninstall` |
| `scripts/check.sh` | диагностика: юниты → loopback-эндпоинты → vmagent → дошли ли метрики до VM |
| `scripts/05-preflight.sh` | разведка: зависимости машины и что мешает роли |

## Правила проекта

- **node_exporter и vmagent слушают loopback.** Наружу из машины — только исходящий
  `remote_write`. Исключение оговаривается отдельно.
- **Входящий порт стенда — один, и он в VLAN.** `0.0.0.0` и «открыть на всех интерфейсах» —
  нарушение, а не упрощение.
- **Секреты и адреса не в git**: `host.env.local`, `targets.local.txt` в `.gitignore`; в стенде
  сертификаты только через `Secret=`.
- **В репозитории не бывает** имён устройств, UUID, hostname'ов, IP хоста, путей `/home/<user>` —
  только `@ПЛЕЙСХОЛДЕР@` + `deploy/host.env`.
- **Метрика в дашборд — только подтверждённая инвентаризацией** по живой базе. Имена метрик
  vmagent, blackbox и AMD-экспортёра по памяти не называем.
- **Версию не выдумываем**, флаги сверяем по `--help` конкретной сборки на хосте.

## Открытые вопросы

1. **Кто выпускает сертификаты** (внутренний CA: скрипт здесь / cert-manager в k8s / готовая PKI).
   Без перевыпуска и отзыва mTLS деградирует до «один сертификат навсегда».
2. **Адресация VLAN**: подсеть, шлюз, есть ли у сервера мониторинга интерфейс в VLAN. Значения —
   в `host.env.local`, в репозиторий не попадают.
3. **Экспортёр AMD GPU** для `llm-server`: пакет/контейнер, флаги и имена метрик — только по
   живой машине.
4. **Приём логов**: у VictoriaLogs входящие транспорты тоже появятся в VLAN (HTTP-приём и,
   возможно, syslog) — какие именно, решается вместе с `ingress-guard.nft`.
5. **Потолок буфера** `VMAGENT_BUFFER_KB`: сколько часов простоя стенда переживаем и на каком
   диске живёт буфер.

## Не подтверждено (не выдавать за проверенное)

- Флаги и поведение vmagent конкретной версии (`-remoteWrite.*`, буфер, метрики самоощущения) —
  по `--help` и `check.sh` на хосте.
- Флаги TLS у VictoriaMetrics single-node и то, принимает ли она mTLS в OSS-сборке.
- Имена метрик collectors node_exporter, blackbox и AMD-экспортёра.
- **`node_hwmon_*` (температуры и кулеры) — не подтверждены нигде, кроме документации
  коллектора.** В живой приёмной VM их нет: у хоста, чьи `node_*` там уже лежат, коллектор
  `hwmon` выключен (замер 2026-12-25: 47 имён в `node_scrape_collector_success`, `hwmon`
  среди них нет). Подтвердит `check.sh` на своём хосте — он печатает `chip / sensor` из
  `/metrics` и отдельным списком коллекторы, отработавшие с ошибкой. Всё остальное из
  набора (`cpu`, `meminfo`, `vmstat`, `filesystem`, `diskstats`, `netclass`, `netdev`,
  `thermal_zone`, `stat`, `pressure`) снято с живой базы 2026-12-25.
- Что VLAN действительно изолирует: это проверяется на коммутаторе/шлюзе, а не здесь.
