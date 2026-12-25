#!/usr/bin/env bash
# install.sh — поставить роль host-metrics на хост: node_exporter + vmagent (+ blackbox для llm).
#
#   bash scripts/60-fetch-binaries.sh --node-tag <т> --vm-tag <т>   # бинарники в ~/.local/bin
#   bash scripts/install.sh --role monitoring-host --dry-run        # что будет, без записи
#   bash scripts/install.sh --role monitoring-host                  # бинарники уже в каталоге
#   bash scripts/install.sh --role server \
#        --node-tarball    ~/downloads/node_exporter-<ver>.linux-amd64.tar.gz \
#        --vmagent-tarball  ~/downloads/vmagent-linux-amd64-<ver>.tar.gz
#   bash scripts/install.sh --uninstall                            # остановить и убрать юниты
#
# Root не нужен: юниты пользовательские (~/.config/systemd/user), бинарники в $HOME/.local/bin.
# Root нужен человеку на одно — nft-правило на сервере мониторинга; скрипт его рендерит и
# подсказывает команду (на хосте стенда, где VM достается по loopback, правило не применяется).
#
# Версию не назначает репозиторий: она читается из бинарника, архитектура сверяется с хостом.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/binarch.sh"
ROOT="$(dirname "$HERE")"
UNIT_DIR="$HOME/.config/systemd/user"
CONF_DIR="$HOME/.config/host-metrics"
BUILD="$ROOT/build"

NODE_TARBALL=""; VMAGENT_TARBALL=""; BLACKBOX_TARBALL=""
NODE_BIN=""; VMAGENT_BIN=""; BLACKBOX_BIN=""
DRY=0; UNINSTALL=0; ROLE_CLI=""

usage() { sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0; }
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
# Сколько памяти vmagent разрешает себе сам (флаг -memory.allowedBytes). По умолчанию он
# оценивает доступную память по MemTotal всей машины, а не по потолку юнита: на машине с
# 8 GB это «можно ~3 GB» при MemoryMax=128M, и под нагрузкой процесс упирается в cgroup и
# получает OOM-kill вместо того, чтобы просто ужать кэш. Предел объявлен дважды и
# согласован; 0 — вернуть автоповедение конкретной сборки (смысл 0 сверьте по --help).
: "${VMAGENT_MEMORY_ALLOWED_MB:=96}"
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

to_mb() {  # to_mb 128M | 1G | 1048576 → мегабайты; нужно, чтобы сравнить два лимита между собой
  case "$1" in
    *[Gg]) printf '%s' "$(( ${1%[Gg]} * 1024 ))";;
    *[Mm]) printf '%s' "${1%[Mm]}";;
    *)     printf '%s' "$(( ${1:-0} / 1048576 ))";;
  esac
}

case "$VMAGENT_MEMORY_ALLOWED_MB" in
  ''|*[!0-9]*)
    echo "VMAGENT_MEMORY_ALLOWED_MB — целое число мегабайт (0 = автоповедение сборки), а не '$VMAGENT_MEMORY_ALLOWED_MB'" >&2
    exit 2;;
esac
VMAGENT_MEMORY_ALLOWED_BYTES=$(( VMAGENT_MEMORY_ALLOWED_MB * 1048576 ))
if [ "$VMAGENT_MEMORY_ALLOWED_MB" -gt 0 ] \
   && [ "$(to_mb "$VMAGENT_MEMORY_LIMIT")" -lt "$VMAGENT_MEMORY_ALLOWED_MB" ]; then
  echo "ВНИМАНИЕ: VMAGENT_MEMORY_ALLOWED_MB=$VMAGENT_MEMORY_ALLOWED_MB больше MemoryMax=$VMAGENT_MEMORY_LIMIT —" >&2
  echo "          процесс упрётся в cgroup и получит OOM-kill раньше собственного предела" >&2
fi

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
check_bin() {  # check_bin ПУТЬ — архитектура против хоста (см. binarch.sh), затем версия
  local bin="$1" ver arch hostarch
  if [ ! -x "$bin" ]; then echo "нет исполняемого бинарника: $bin (нужен --*-tarball или --*-bin)" >&2; exit 1; fi
  # Архитектура — до запуска бинарника: спрашивать версию у сборки чужой архитектуры бессмысленно,
  # она либо не запустится вовсе («Exec format error»), либо — как под Rosetta — пришибёт сигналом
  # уже свой скрипт, и вместо «возьмите сборку amd64» человек увидит код возврата 133.
  arch="$(bin_arch "$bin")"
  hostarch="$(host_arch)"
  case "$arch" in
    неизвестно|нет-файла)
      say "ВНИМАНИЕ: архитектура бинарника не опознана по ELF-заголовку — сверьте вручную (uname -m=$hostarch)";;
    "$hostarch") : ;;
    *)
      echo "архитектура бинарника ($arch) не совпадает с хостом ($hostarch) — возьмите сборку $hostarch" >&2
      echo "  бинарник: $bin" >&2
      exit 1;;
  esac
  ver="$("$bin" --version 2>&1 | head -1 || true)"
  say "  $bin"
  say "    $(printf '%s' "$ver" | cut -c1-100)  [архитектура: $arch]"
}

dry_bin() {  # dry_bin ЧТО ПУТЬ АРХИВ STEM — наличие бинарника в --dry-run, словами
  local what="$1" bin="$2" tarball="$3" stem="$4" arch
  if [ -n "$tarball" ]; then
    say "  $what: из архива $tarball"
    say "    в --dry-run архив не распаковывается: версия, архитектура и имена коллекторов"
    say "    сверятся при установке"
  elif [ -x "$bin" ]; then
    arch="$(bin_arch "$bin")"
    say "  $what: $bin"
    say "    $("$bin" --version 2>&1 | head -1 | cut -c1-96 || true)  [архитектура: $arch]"
    if [ "$arch" != "$(host_arch)" ]; then
      say "    !!! архитектура $arch, а хост $(host_arch) — установка это не примет"
    fi
  else
    say "  $what: НЕТ ($bin)"
    say "    принести: bash scripts/60-fetch-binaries.sh --node-tag <т> --vm-tag <т>"
    say "    или аргументы --$stem-tarball PATH / --$stem-bin PATH"
  fi
}

help_text() {  # help_text БИНАРНИК — вывод справки во всех формах, которые сборка понимает
  # Стек аргументов у наших бинарников разный: node_exporter на kingpin, vmagent на Go-flag,
  # и форму «--help» они понимают по-разному. Форма считается годной, если в её выводе не
  # меньше пяти строк начинаются с дефиса — порог отделяет список флагов от строки ошибки
  # («flag provided but not defined»): сверять имена по пустоте — значит врать в обе стороны.
  # Берётся объединение годных форм, а не первая попавшаяся: форма, выдающая текст без флагов
  # юнита, не должна решать за проверку.
  #
  # Про сборку, из-за которой всё это: vmagent v1.159.0 на хосте 2026-12-25 даёт на --help,
  # -help и -h ОДИН И ТОТ ЖЕ список из 252 имён, и подстановка `"$bin" --help 2>&1` возвращает
  # его целиком (замер с хоста: 79 201 байт, `-httpListenAddr` встречается 12 раз). При этом
  # отказ «не знает все семь флагов» не воспроизводится ни на чём: та же проверка из dd37724
  # на синтетической справке такого же объёма называет ровно одно расхождение —
  # remoteWrite.maxDiskUsageKBytes, которого в этой сборке действительно нет (лимит буфера
  # там называется maxDiskUsagePerURL).
  #
  # ГЛАВНОЕ про этот текст, оно стоило двух ложных отказов на хосте: в скрипте стоит
  # `set -euo pipefail`, и искать по справке нужно БЕЗ конвейера. `printf '%s' "$help" |
  # grep -q шаблон` на тексте больше буфера трубы (64 КБ) убивает printf по SIGPIPE: grep -q
  # выходит на первом совпадении, printf не успевает дописать, pipefail отдаёт статус 141,
  # и вызывающий читает это как «имени нет» — при том что имя в тексте есть. Ровно так
  # vmagent v1.159.0 (справка 79 КБ) «не знал» всех семи флагов юнита, а node_exporter,
  # когда справка из двух форм склеилась в 2×64 КБ, — всех девятнадцати коллекторов.
  # Поэтому в verify_* стоит here-string (`grep -q шаблон <<< "$help"`), а ниже по порогу —
  # grep -c: он дочитывает ввод до конца и SIGPIPE не ловит вообще.
  local bin="$1" form out merged=""
  for form in --help -help -h; do
    out="$("$bin" "$form" 2>&1 || true)"
    # Строка флага: `-httpListenAddr`, `--web.listen-address` или форма kingpin
    # `--[no-]collector.cpu`. Строки ошибки («flag provided but not defined») под шаблон не
    # попадают — на них и держится порог.
    if [ "$(printf '%s\n' "$out" | grep -cE '^[[:space:]]*--?[a-z[]')" -ge 5 ]; then
      merged="$merged$out
"
    fi
  done
  [ -n "$merged" ] || return 1
  printf '%s' "$merged"
}

help_flag_names() {  # help_flag_names БИНАРНИК — имена флагов этой сборки, по одному на строку
  # Имена вырезаются только из строк, которые НАЧИНАЮТСЯ с дефиса (формат Go-справки и
  # kingpin). Это не придирка к красоте: в строке «flag provided but not defined:
  # -remoteWrite.url» имя флага есть, а самого флага нет, и по такой строке проверка
  # сказала бы «знает». Возвращаем без дефисов — дальше имена сравниваются целиком, потому
  # что поиск по подстроке «-promscrape.config» нашёлся бы и в «-promscrape.configCheckInterval».
  help_text "$1" \
    | grep -oE '^[[:space:]]*--?[a-zA-Z0-9._-]+' \
    | sed -E 's/^[[:space:]]*--?//' | sort -u
}

help_form_probe() {  # help_form_probe БИНАРНИК — сколько строк со флагами даёт каждая форма справки
  # Печатается только при несверке. Если сборка отвечает на одну из форм не списком флагов,
  # по этим числам видно, какая именно форма врёт и есть ли где-то полный список, —
  # по одному слову «не знает» этого не восстановить, а гадать по хосту дорого.
  local bin="$1" form out n
  for form in --help -help -h; do
    out="$("$bin" "$form" 2>&1 || true)"
    n="$(printf '%s\n' "$out" | grep -cE '^[[:space:]]*--?[a-z[]')"
    printf '    справка «%s»: %s строк со флагами\n' "$form" "$n" >&2
  done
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
  local bin="$1" help unknown="" c total=0 matched=0
  if ! help="$(help_text "$bin")"; then
    say "ВНИМАНИЕ: $bin не выдал список флагов ни на --help, ни на -help, ни на -h —"
    say "    имена коллекторов не сверены; ошибка всплывёт на старте юнита"
    return 0
  fi
  # Ищем через here-string, а не конвейером `printf … | grep -q`: см. предупреждение у
  # help_text — на справке больше 64 КБ конвейер с grep -q даёт SIGPIPE на printf, а
  # pipefail превращает это в «имени нет».
  for c in $NODE_EXPORTER_COLLECTORS; do
    total=$((total + 1))
    if grep -qE "collector\.${c}([^a-z0-9_]|$)" <<< "$help"; then
      matched=$((matched + 1))
    else
      unknown="$unknown $c"
    fi
  done
  if [ -n "$unknown" ]; then
    # Ноль совпадений из всего списка — это почти никогда «сборка без коллекторов»: у
    # node_exporter их десятки в любой поставке. Гораздо вероятнее, что в справку попало не
    # то, что печатает терминал, и сказать это надо прямо: «не знает» по пустому захвату
    # отправляет править не тот файл.
    if [ "$matched" = 0 ]; then
      echo "ни одного совпадения из $total имён коллекторов — справка прочитана не целиком," >&2
      echo "  это не «сборка без коллекторов»; ниже — что именно попало в захват:" >&2
    else
      echo "эта сборка node_exporter не знает коллекторов:$unknown" >&2
    fi
    echo "  в захвате ${#help} байт, строк со флагами $(printf '%s\n' "$help" | grep -cE '^[[:space:]]*--?[a-z[]'), имён collector.* $(printf '%s\n' "$help" | grep -oE 'collector\.[a-z0-9_]+' | sort -u | wc -l)" >&2
    help_form_probe "$bin"
    echo "  список имён этой версии: $bin --help 2>&1 | grep -o 'collector\\.[a-z_]*' | sort -u" >&2
    echo "  правьте NODE_EXPORTER_COLLECTORS в deploy/host.env, а не шаблон юнита" >&2
    exit 1
  fi
  say "    коллекторы сверены с --help:$NODE_EXPORTER_COLLECTORS"
}

# Флаги vmagent, которые юнит ставит в ExecStart. Смысл тот же, что у verify_collectors:
# на неизвестном флаге vmagent не стартует, и опечатка выглядела бы как краш-цикл юнита.
# Имена метрик самоощущения vmagent этим не проверяются — только то, что он примет запуск.
VMAGENT_FLAGS="promscrape.config promscrape.configCheckInterval httpListenAddr \
remoteWrite.url remoteWrite.tmpDataPath remoteWrite.maxDiskUsagePerURL memory.allowedBytes"

verify_vmagent_flags() {  # verify_vmagent_flags БИНАРНИК — имена флагов против справки этой сборки
  local bin="$1" names unknown="" f n total=0 matched=0
  names="$(help_flag_names "$bin")"
  if [ -z "$names" ]; then
    say "ВНИМАНИЕ: $bin не выдал список флагов ни на --help, ни на -help, ни на -h —"
    say "    флаги vmagent не сверены; ошибка всплывёт на старте юнита"
    return 0
  fi
  n="$(printf '%s\n' "$names" | grep -c .)"
  for f in $VMAGENT_FLAGS; do
    total=$((total + 1))
    # here-string вместо конвейера — см. предупреждение у help_text.
    if grep -qxF -- "$f" <<< "$names"; then matched=$((matched + 1)); else unknown="$unknown $f"; fi
  done
  if [ -n "$unknown" ]; then
    # См. то же рассуждение в verify_collectors: ноль совпадений из всего списка — признак
    # того, что справку мы не прочитали, а не того, что сборка без флагов.
    if [ "$matched" = 0 ]; then
      echo "ни одного совпадения из $total флагов — справка прочитана не целиком," >&2
      echo "  это не «сборка без флагов»; ниже — что именно попало в захват:" >&2
    else
      echo "эта сборка vmagent не знает флагов:$unknown" >&2
    fi
    echo "  совпало $matched из $total; в справке $n имён; по формам справки:" >&2
    help_form_probe "$bin"
    echo "  список флагов этой версии: $bin -help 2>&1 | grep -oE '^[[:space:]]*-[a-zA-Z0-9._-]+' | sort -u" >&2
    echo "  правьте ExecStart в deploy/systemd/vmagent.service под свою сборку" >&2
    exit 1
  fi
  say "    флаги vmagent сверены по справке сборки ($n имён)"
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

if [ -n "$VMAGENT_TARBALL" ]; then VMAGENT_BIN="$(unpack "$VMAGENT_TARBALL" "$VMAGENT_BIN_DIR" 'vmagent*')"; fi
if [ -z "$VMAGENT_BIN" ]; then
  # Бинарник VictoriaMetrics в разных поставках называется то vmagent, то vmagent-prod, то
  # vmagent-linux-amd64-prod — поэтому поиск по префиксу. Иначе повторный запуск install.sh
  # («применить правку host.env») не нашёл бы то, что поставил первый, и сказал бы «нет бинарника».
  for cand in "$VMAGENT_BIN_DIR"/vmagent*; do
    case "$cand" in *'*'*) continue;; esac   # глоб не сработал — такого файла нет
    if [ -x "$cand" ]; then VMAGENT_BIN="$cand"; break; fi
  done
  : "${VMAGENT_BIN:=$VMAGENT_BIN_DIR/vmagent}"
fi

if [ -n "$BLACKBOX_TARBALL" ]; then BLACKBOX_BIN="$(unpack "$BLACKBOX_TARBALL" "$NODE_EXPORTER_BIN_DIR" blackbox_exporter)"; fi
if [ -z "$BLACKBOX_BIN" ]; then BLACKBOX_BIN="$NODE_EXPORTER_BIN_DIR/blackbox_exporter"; fi

# В --dry-run бинарник не обязателен: юниты можно посмотреть и без него. Но пустая строка после
# «бинарники:» читалась как «всё на месте» — на хосте 2026-12-25 так и прошло: рендер напечатан,
# а ставить нечего. Поэтому отсутствие пишется словами, а если бинарник всё-таки есть — здесь же
# сверяются имена коллекторов и флаги (обе проверки только спрашивают бинарник, ничего не меняют).
if [ "$DRY" = 1 ]; then
  dry_bin node_exporter "$NODE_BIN" "$NODE_TARBALL" node
  if [ -x "$NODE_BIN" ]; then verify_collectors "$NODE_BIN"; fi
  dry_bin vmagent "$VMAGENT_BIN" "$VMAGENT_TARBALL" vmagent
  if [ -x "$VMAGENT_BIN" ]; then verify_vmagent_flags "$VMAGENT_BIN"; fi
  if [ "$NEED_BLACKBOX" = 1 ]; then dry_bin blackbox_exporter "$BLACKBOX_BIN" "$BLACKBOX_TARBALL" blackbox; fi
else
  check_bin "$NODE_BIN"
  verify_collectors "$NODE_BIN"
  check_bin "$VMAGENT_BIN"
  verify_vmagent_flags "$VMAGENT_BIN"
  if [ "$NEED_BLACKBOX" = 1 ]; then check_bin "$BLACKBOX_BIN"; fi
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
      -e "s|@VMAGENT_MEMORY_ALLOWED_BYTES@|$VMAGENT_MEMORY_ALLOWED_BYTES|g" \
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
  if grep -q '@[A-Z_]*@' <<< "$chunk"; then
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
say "Дальше — проверка роли: bash scripts/check.sh --role $ROLE"
say "Порт приёма ($VM_WRITE_HOST:$VM_WRITE_PORT) публикует сам стенд: значение адреса и его"
say "граница — решение основного репозитория (VM_WRITE_ADDR, ingress-guard, TLS), здесь они"
say "не задаются, а фактическое опубликование видно по `podman ps` и в разделе 5 check.sh."
