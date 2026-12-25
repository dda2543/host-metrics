#!/usr/bin/env bash
# install.sh — поставить роль host-metrics на хост: node_exporter + vmagent (+ blackbox для llm).
#
#   bash scripts/install.sh --role server \
#        --node-tarball    ~/downloads/node_exporter-<ver>.linux-arm64.tar.gz \
#        --vmagent-tarball ~/downloads/vmagent-linux-arm64-<ver>.tar.gz
#   bash scripts/install.sh --role monitoring-host --dry-run     # показать, что будет
#   bash scripts/install.sh --uninstall                          # остановить и убрать юниты
#
# Root не нужен: юниты пользовательские (~/.config/systemd/user), бинарники в $HOME/.local/bin.
# Root нужен человеку на одно — nft-правило на сервере мониторинга; скрипт его рендерит и
# подсказывает команду.
#
# Версию не назначает репозиторий: она читается из бинарника, архитектура сверяется с хостом.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
UNIT_DIR="$HOME/.config/systemd/user"
CONF_DIR="$HOME/.config/host-metrics"
BUILD="$ROOT/build"

NODE_TARBALL=""; VMAGENT_TARBALL=""; BLACKBOX_TARBALL=""
NODE_BIN=""; VMAGENT_BIN=""; BLACKBOX_BIN=""
DRY=0; UNINSTALL=0; ROLE_CLI=""

usage() { sed -n '2,14p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0; }
while [ $# -gt 0 ]; do
  case "$1" in
    --role)            ROLE_CLI="${2:?--role: monitoring-host | server | llm-server | k8s-cluster}"; shift 2;;
    --node-tarball)    NODE_TARBALL="${2:?нужен путь к архиву}"; shift 2;;
    --vmagent-tarball) VMAGENT_TARBALL="${2:?нужен путь к архиву}"; shift 2;;
    --node-bin)        NODE_BIN="${2:?нужен путь к бинарнику}"; shift 2;;
    --vmagent-bin)     VMAGENT_BIN="${2:?нужен путь к бинарнику}"; shift 2;;
    --blackbox-tarball) BLACKBOX_TARBALL="${2:?нужен путь к архиву}"; shift 2;;
    --blackbox-bin)   BLACKBOX_BIN="${2:?нужен путь к бинарнику}"; shift 2;;
    --dry-run)         DRY=1; shift;;
    --uninstall)       UNINSTALL=1; shift;;
    -h|--help)         usage;;
    *) echo "непонятный аргумент: $1 (--help)" >&2; exit 2;;
  esac
done

say() { printf '%s\n' "$*"; }
do_() { if [ "$DRY" = 1 ]; then printf '  [dry-run] %s\n' "$*"; else eval "$@"; fi; }

# --- значения хоста ---
if [ -f "$ROOT/deploy/host.env" ]; then . "$ROOT/deploy/host.env"; fi
if [ -f "$ROOT/deploy/host.env.local" ]; then . "$ROOT/deploy/host.env.local"; fi
# --role сильнее host.env, но host.env прочитан позже аргументов — поэтому раздельно.
if [ -n "$ROLE_CLI" ]; then ROLE="$ROLE_CLI"; fi
: "${ROLE:=monitoring-host}"
: "${NODE_EXPORTER_LISTEN:=127.0.0.1:9100}"
: "${NODE_EXPORTER_BIN_DIR:=$HOME/.local/bin}"
: "${NODE_EXPORTER_MEMORY_LIMIT:=64M}"
# Дефолт обязан совпадать с deploy/host.env: без host.env юнит собирается отсюда, и
# расхождение двух списков выглядело бы как «метрик нет» без внятной причины.
# Обоснование состава и почему здесь нет `uptime` — комментарии в deploy/host.env.
: "${NODE_EXPORTER_COLLECTORS:=cpu cpufreq diskstats dmi entropy filefd filesystem hwmon loadavg meminfo netclass netdev os pressure stat thermal_zone time uname vmstat}"
: "${VMAGENT_BIN_DIR:=$HOME/.local/bin}"
: "${VMAGENT_STATE_DIR:=$HOME/.local/state/vmagent}"
: "${VMAGENT_MEMORY_LIMIT:=128M}"
: "${VMAGENT_BUFFER_KB:=2097152}"
: "${VMAGENT_SCRAPE_INTERVAL:=30s}"
: "${VM_WRITE_URL:=http://127.0.0.1:8428/api/v1/write}"
: "${MONITOR_SUBNET:=10.250.200.0/24}"
: "${VM_WRITE_PORT:=8428}"
: "${BLACKBOX_LISTEN:=127.0.0.1:9115}"
: "${BLACKBOX_MEMORY_LIMIT:=64M}"
HOST_LABEL="${HOST_LABEL:-$(hostname -s 2>/dev/null || echo host)}"

COLLECTOR_ARGS=""
for c in $NODE_EXPORTER_COLLECTORS; do COLLECTOR_ARGS="$COLLECTOR_ARGS --collector.$c"; done

if [ "$UNINSTALL" = 1 ]; then
  say "останавливаем юниты роли '$ROLE' (бинарники и буфер в \$HOME остаются — удаляйте сами)"
  for u in vmagent node-exporter blackbox-exporter; do
    systemctl --user disable --now "$u.service" 2>/dev/null || true
    do_ rm -f "$UNIT_DIR/$u.service"
  done
  if [ "$DRY" = 0 ]; then systemctl --user daemon-reload; fi
  say "готово. nft-таблицу на сервере мониторинга снимает человек: nft delete table inet ingress_guard"
  exit 0
fi

# --- роль → конфиг скрейпа ---
NEED_BLACKBOX=0
case "$ROLE" in
  monitoring-host|server) SCRAPE_TEMPLATE="$ROOT/deploy/vmagent/scrape.host.yml";;
  llm-server)             SCRAPE_TEMPLATE="$ROOT/deploy/vmagent/scrape.llm.yml"; NEED_BLACKBOX=1;;
  k8s-cluster)
    echo "роль k8s-cluster ставится не этим скриптом: там DaemonSet'ы кластера (манифесты ещё не написаны)." >&2
    exit 2;;
  *) echo "неизвестная роль: $ROLE" >&2; exit 2;;
esac

# --- бинарники ---
check_bin() {  # check_bin ПУТЬ — версия и goarch против uname -m
  local bin="$1" ver goarch hostarch
  if [ ! -x "$bin" ]; then echo "нет исполняемого бинарника: $bin (нужен --*-tarball или --*-bin)" >&2; exit 1; fi
  ver="$("$bin" --version 2>&1 | head -1)"
  goarch="$(printf '%s' "$ver" | sed -n 's/.*goarch: \([a-z0-9_]*\).*/\1/p')"
  hostarch="$(uname -m)"
  case "$hostarch" in
    aarch64) hostarch=arm64;; x86_64) hostarch=amd64;;
    armv7l|armv6l) hostarch=arm;; i386|i686) hostarch=386;;
  esac
  if [ -n "$goarch" ] && [ "$goarch" != "$hostarch" ]; then
    case "$hostarch" in
      arm64|amd64|arm|386)
        echo "архитектура бинарника ($goarch) не совпадает с хостом ($hostarch) — возьмите правильную сборку" >&2
        exit 1;;
      *) say "ВНИМАНИЕ: не смогли сверить архитектуру (uname -m=$hostarch, goarch=$goarch) — проверьте вручную.";;
    esac
  fi
  say "  $bin"
  say "    $(printf '%s' "$ver" | cut -c1-100)"
}

verify_collectors() {  # verify_collectors БИНАРНИК — имена коллекторов против --help этой сборки
  # Смысл: юнит собирается как `--collector.disable-defaults --collector.<имя> …`, и
  # node_exporter на неизвестном флаге не стартует вообще — опечатка в host.env выглядит
  # как краш-цикл юнита, а не как «одной метрики нет». Список коллекторов конкретной
  # сборки офлайн не увидеть (бинарник приносит человек), поэтому спрашиваем бинарник.
  #
  # Ищем без ведущих дефисов: kingpin печатает флаги коллекторов в форме
  # `--[no-]collector.cpu`, и поиск по «--collector.cpu» не нашёл бы ни одного имени.
  # Граница слова нужна, чтобы `cpu` не находилось внутри `cpufreq`.
  local bin="$1" help unknown="" c
  help="$("$bin" --help 2>&1 || true)"
  if [ -z "$help" ]; then
    say "ВНИМАНИЕ: $bin --help не ответил — имена коллекторов не сверены, ошибка всплывёт на старте юнита"
    return 0
  fi
  for c in $NODE_EXPORTER_COLLECTORS; do
    printf '%s' "$help" | grep -qE "collector\.${c}([^a-z0-9_]|$)" || unknown="$unknown $c"
  done
  if [ -n "$unknown" ]; then
    echo "эта сборка node_exporter не знает коллекторов:$unknown" >&2
    echo "  список имён этой версии: $bin --help 2>&1 | grep -o 'collector\\.[a-z_]*' | sort -u" >&2
    echo "  правьте NODE_EXPORTER_COLLECTORS в deploy/host.env, а не шаблон юнита" >&2
    exit 1
  fi
  say "    коллекторы сверены с --help:$NODE_EXPORTER_COLLECTORS"
}

unpack() {  # unpack АРХИВ КАТАЛОГ ШАБЛОН_ИМЕНИ — распаковать и вернуть путь к бинарнику
  local tarball="$1" destdir="$2" pattern="$3" tmp src name
  if [ ! -f "$tarball" ]; then echo "нет архива: $tarball" >&2; exit 1; fi
  tmp="$(mktemp -d)"
  tar -xzf "$tarball" -C "$tmp"
  src="$(find "$tmp" -maxdepth 2 -type f -name "$pattern" | head -1)"
  if [ -z "$src" ]; then echo "в архиве нет файла '$pattern'" >&2; rm -rf "$tmp"; exit 1; fi
  name="$(basename "$src")"
  if [ "$DRY" = 0 ]; then
    mkdir -p "$destdir"
    cp "$src" "$destdir/$name"
    chmod 755 "$destdir/$name"
  fi
  rm -rf "$tmp"
  printf '%s/%s' "$destdir" "$name"
}

say "роль: $ROLE (скрейп: $(basename "$SCRAPE_TEMPLATE"))"
say "хост в метриках: host=$HOST_LABEL"
say "отправка: $VM_WRITE_URL"
say ""
say "бинарники:"

if [ -n "$NODE_TARBALL" ]; then NODE_BIN="$(unpack "$NODE_TARBALL" "$NODE_EXPORTER_BIN_DIR" node_exporter)"; fi
if [ -z "$NODE_BIN" ]; then NODE_BIN="$NODE_EXPORTER_BIN_DIR/node_exporter"; fi
if [ "$DRY" = 0 ]; then check_bin "$NODE_BIN"; verify_collectors "$NODE_BIN"; fi

if [ -n "$VMAGENT_TARBALL" ]; then VMAGENT_BIN="$(unpack "$VMAGENT_TARBALL" "$VMAGENT_BIN_DIR" 'vmagent*')"; fi
if [ -z "$VMAGENT_BIN" ]; then
  # в релизных архивах VictoriaMetrics бинарник называется vmagent-prod
  if [ -x "$VMAGENT_BIN_DIR/vmagent-prod" ]; then VMAGENT_BIN="$VMAGENT_BIN_DIR/vmagent-prod"; else VMAGENT_BIN="$VMAGENT_BIN_DIR/vmagent"; fi
fi
if [ "$DRY" = 0 ]; then check_bin "$VMAGENT_BIN"; fi

if [ "$NEED_BLACKBOX" = 1 ]; then
  if [ -n "$BLACKBOX_TARBALL" ]; then BLACKBOX_BIN="$(unpack "$BLACKBOX_TARBALL" "$NODE_EXPORTER_BIN_DIR" blackbox_exporter)"; fi
  if [ -z "$BLACKBOX_BIN" ]; then BLACKBOX_BIN="$NODE_EXPORTER_BIN_DIR/blackbox_exporter"; fi
  if [ "$DRY" = 0 ]; then check_bin "$BLACKBOX_BIN"; fi
fi

# --- рендер ---
render() {
  sed -e "s|@NODE_EXPORTER_BIN@|$NODE_BIN|g" \
      -e "s|@NODE_EXPORTER_LISTEN@|$NODE_EXPORTER_LISTEN|g" \
      -e "s|@NODE_EXPORTER_COLLECTOR_ARGS@|$COLLECTOR_ARGS|g" \
      -e "s|@NODE_EXPORTER_MEMORY_LIMIT@|$NODE_EXPORTER_MEMORY_LIMIT|g" \
      -e "s|@VMAGENT_BIN@|$VMAGENT_BIN|g" \
      -e "s|@VMAGENT_CONFIG@|$CONF_DIR/scrape.yml|g" \
      -e "s|@VMAGENT_STATE_DIR@|$VMAGENT_STATE_DIR|g" \
      -e "s|@VMAGENT_MEMORY_LIMIT@|$VMAGENT_MEMORY_LIMIT|g" \
      -e "s|@VMAGENT_BUFFER_KB@|$VMAGENT_BUFFER_KB|g" \
      -e "s|@VMAGENT_SCRAPE_INTERVAL@|$VMAGENT_SCRAPE_INTERVAL|g" \
      -e "s|@VM_WRITE_URL@|$VM_WRITE_URL|g" \
      -e "s|@HOST_LABEL@|$HOST_LABEL|g" \
      -e "s|@ROLE@|$ROLE|g" \
      -e "s|@LLM_APP_TARGET@|${LLM_APP_TARGET:-127.0.0.1:8080}|g" \
      -e "s|@LLM_HEALTH_URL@|${LLM_HEALTH_URL:-http://127.0.0.1:8080/health}|g" \
      -e "s|@BLACKBOX_LISTEN@|${BLACKBOX_LISTEN:-127.0.0.1:9115}|g" \
      -e "s|@BLACKBOX_BIN@|${BLACKBOX_BIN:-нет-бинарника}|g" \
      -e "s|@BLACKBOX_CONFIG@|$CONF_DIR/blackbox.yml|g" \
      -e "s|@BLACKBOX_MEMORY_LIMIT@|${BLACKBOX_MEMORY_LIMIT:-64M}|g" \
      "$1"
}

NODE_UNIT="$(render "$ROOT/deploy/systemd/node-exporter.service")"
VM_UNIT="$(render "$ROOT/deploy/systemd/vmagent.service")"
SCRAPE_CFG="$(render "$SCRAPE_TEMPLATE")"
BB_UNIT=""
if [ "$NEED_BLACKBOX" = 1 ]; then BB_UNIT="$(render "$ROOT/deploy/systemd/blackbox-exporter.service")"; fi
for chunk in "$NODE_UNIT" "$VM_UNIT" "$SCRAPE_CFG" "$BB_UNIT"; do
  if printf '%s' "$chunk" | grep -q '@[A-Z_]*@'; then
    echo "остались неподставленные плейсхолдеры — правьте deploy/host.env, а не шаблон:" >&2
    printf '%s\n' "$chunk" | grep '@[A-Z_]*@' | sed 's/^/  /' >&2
    exit 1
  fi
done

say ""
say "node-exporter.service:"
printf '%s\n' "$NODE_UNIT" | sed 's/^/  | /'
say ""
say "vmagent.service:"
printf '%s\n' "$VM_UNIT" | sed 's/^/  | /'
say ""
say "scrape.yml — конфиг скрейпа vmagent:"
printf '%s\n' "$SCRAPE_CFG" | sed 's/^/  | /'

if [ "$DRY" = 1 ]; then
  say ""
  say "[dry-run] ничего не записано"
else
  mkdir -p "$UNIT_DIR" "$CONF_DIR" "$VMAGENT_STATE_DIR"
  printf '%s\n' "$NODE_UNIT" > "$UNIT_DIR/node-exporter.service"
  printf '%s\n' "$VM_UNIT"   > "$UNIT_DIR/vmagent.service"
  printf '%s\n' "$SCRAPE_CFG" > "$CONF_DIR/scrape.yml"
  systemctl --user daemon-reload
  systemctl --user enable --now node-exporter.service
  systemctl --user enable --now vmagent.service
  if [ "$NEED_BLACKBOX" = 1 ]; then
    printf '%s\n' "$BB_UNIT" > "$UNIT_DIR/blackbox-exporter.service"
    cp "$ROOT/deploy/blackbox/blackbox.yml" "$CONF_DIR/blackbox.yml"
    systemctl --user enable --now blackbox-exporter.service
  fi
  say ""
  say "юниты включены: systemctl --user status node-exporter vmagent$( [ "$NEED_BLACKBOX" = 1 ] && echo ' blackbox-exporter')"
fi

# --- входящая граница стенда: рендерим, применяет человек ---
# Правило нужно ТОЛЬКО там, где порт приёма метрик смотрит в сеть: оно разрешает запись
# подсети VLAN и запрещает всем остальным. Когда VM достают по loopback (стенд на этой же
# машине — роль monitoring-host), входящего порта для этого потока нет вовсе, а применение
# правила на хосте стенда ограничило бы и тех, кто уже пишет сейчас: halogen-сервер шлёт
# remote_write из локальной сети, а не из подсети VLAN, и `drop` в правиле выключил бы его
# метрики. Поэтому для loopback-адреса записи блок пропускается и объясняется почему.
render_guard() { sed -e "s|@MONITOR_SUBNET@|$MONITOR_SUBNET|g" -e "s|@VM_WRITE_PORT@|$VM_WRITE_PORT|g" "$1"; }
VM_WRITE_HOST="$(printf '%s' "$VM_WRITE_URL" | sed -e 's|^[a-z]*://||' -e 's|/.*||' -e 's|:.*||')"
GUARD_APPLIES=1
case "$VM_WRITE_HOST" in 127.0.0.1|localhost|::1|\[::1\]) GUARD_APPLIES=0;; esac
say ""
if [ "$GUARD_APPLIES" = 0 ]; then
  say "ВХОДЯЩАЯ ГРАНИЦА не применяется: VM достается по loopback ($VM_WRITE_HOST), нового"
  say "входящего порта этот поток не создаёт. Правило «писать разрешено только подсети"
  say "$MONITOR_SUBNET» на этом хосте наоборот ломает существующую запись — те, кто шлёт"
  say "метрики из локальной сети, в неё не попадают. Граница порта приёма — решение"
  say "основного репозитория (VM_WRITE_ADDR в deploy/host.env стенда)."
elif [ "$DRY" = 1 ]; then
  say "nft-правило было бы таким:"
  render_guard "$ROOT/deploy/nftables/ingress-guard.nft" | sed 's/^/  | /'
  say ""
else
  mkdir -p "$BUILD"
  render_guard "$ROOT/deploy/nftables/ingress-guard.nft" > "$BUILD/ingress-guard.nft"
  say "ВХОДЯЩАЯ ГРАНИЦА (нужна только там, где стоит VM): писать в VM разрешено подсети"
  say "$MONITOR_SUBNET, остальным — отказ. Это root, применяет человек:"
  say "    sudo nft -f $BUILD/ingress-guard.nft"
fi
say ""
say "Дальше: PublishPort у VM в основном репозитории ($VM_WRITE_ADDR:$VM_WRITE_PORT) и проверка:"
say "bash scripts/check.sh --role $ROLE"
