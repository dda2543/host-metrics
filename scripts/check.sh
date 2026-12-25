#!/usr/bin/env bash
# check.sh — проверка роли по частям: юниты → локальные экспортёры → vmagent → дошли ли
# метрики до VictoriaMetrics. Только чтение, ничего не чинит.
#
#   bash scripts/check.sh                 # роль из deploy/host.env
#   bash scripts/check.sh --role llm-server
#
# Порядок не случайный: если не работает шаг N, дальше смотреть бессмысленно — об этом и
# пишет подсказка в конце.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
. "$HERE/binarch.sh"
ROLE_CLI=""
if [ "${1:-}" = "--role" ]; then ROLE_CLI="${2:-}"; fi

[ -f "$ROOT/deploy/host.env" ] && . "$ROOT/deploy/host.env"
[ -f "$ROOT/deploy/host.env.local" ] && . "$ROOT/deploy/host.env.local"
# --role сильнее host.env, но host.env читан выше аргументов — поэтому раздельно.
if [ -n "$ROLE_CLI" ]; then ROLE="$ROLE_CLI"; fi
: "${ROLE:=monitoring-host}"
: "${NODE_EXPORTER_LISTEN:=127.0.0.1:9100}"
: "${NODE_EXPORTER_BIN_DIR:=$HOME/.local/bin}"
: "${VMAGENT_BIN_DIR:=$HOME/.local/bin}"
: "${VMAGENT_STATE_DIR:=$HOME/.local/state/vmagent}"
: "${VM_WRITE_URL:=http://127.0.0.1:8428/api/v1/write}"
HOST_LABEL="${HOST_LABEL:-$(hostname -s 2>/dev/null || echo host)}"

sec() { printf '\n===== %s =====\n' "$1"; }
val() { local v; v="$(eval "$2" 2>/dev/null | head -1)"; printf '  %-30s %s\n' "$1" "${v:-—}"; }
# stderr наружу не пускаем: иначе текст ошибки вместо пустого вывода выглядит как «метрики есть»
fetch() { if command -v curl >/dev/null 2>&1; then curl -fsS -m 8 "$1" 2>/dev/null; else wget -q -T 8 -O - "$1" 2>/dev/null; fi; }
url_host() { printf '%s' "$1" | sed -e 's|^[a-z]*://||' -e 's|/.*||' -e 's|:.*||'; }
url_port() { printf '%s' "$1" | sed -e 's|^[a-z]*://||' -e 's|/.*||' | grep -o ':[0-9]*' | tr -d ':' || printf 8428; }

sec "1. ЮНИТЫ (роль: $ROLE)"
for u in node-exporter vmagent; do
  printf '  %-16s %s\n' "$u" "$(systemctl --user is-active $u.service 2>&1) / $(systemctl --user is-enabled $u.service 2>&1)"
done
# Бинарники — рядом с юнитами: «inactive / not-found» одинаково выглядит и когда бинарник
# не принесли, и когда юнит просто не включили, а починки у этих случаев разные.
found_bins=""
for cand in "$NODE_EXPORTER_BIN_DIR/node_exporter" "$VMAGENT_BIN_DIR"/vmagent*; do
  case "$cand" in *'*'*) continue;; esac   # глоб не сработал — такого файла нет
  if [ -x "$cand" ]; then
    found_bins="$found_bins $(basename "$cand")"
    printf '  %-16s %s  [архитектура %s]\n' "$(basename "$cand")" "$cand" "$(bin_arch "$cand")"
  fi
done
if [ -z "$found_bins" ]; then
  printf '  бинарников нет ни в %s, ни в %s — ставить нечего:\n' "$NODE_EXPORTER_BIN_DIR" "$VMAGENT_BIN_DIR"
  printf '    bash scripts/60-fetch-binaries.sh --node-tag <т> --vm-tag <т>\n'
fi
for u in node-exporter vmagent; do
  err="$(journalctl --user -u "$u.service" -p err -n 1 --no-pager -o cat 2>/dev/null)"
  if [ -n "$err" ]; then printf '  %s: %s\n' "$u" "$err"; fi
done

sec "2. ЛОКАЛЬНЫЕ СЛУШАТЕЛИ (должны быть только loopback)"
for ep in "$NODE_EXPORTER_LISTEN" "127.0.0.1:8429"; do
  port="${ep##*:}"
  actual="$(ss -ltnH 2>/dev/null | grep ":$port " | awk '{print $4}' | head -1)"
  printf '  %-22s слушает %s\n' "$ep" "${actual:-нигде}"
  case "$actual" in
    127.0.0.1:*|::1:*|\[::1\]:*) : ;;
    0.0.0.0:*|\*:*|::*) printf '     !!! наружу: порт %s виден всей сети\n' "$port";;
  esac
done
if [ "$ROLE" = "llm-server" ]; then
  val "blackbox отвечает" "fetch http://${BLACKBOX_LISTEN:-127.0.0.1:9115}/-/ready | head -c 40"
fi

sec "3. ЧТО ОТДАЁТ node_exporter"
METRICS="$(fetch "http://$NODE_EXPORTER_LISTEN/metrics" || true)"
if [ -z "$METRICS" ]; then
  echo "  !!! /metrics не отвечает — дальше идти некуда, смотрите раздел 1."
  echo "      бинарников нет там же → bash scripts/60-fetch-binaries.sh --node-tag <т> --vm-tag <т>"
  echo "      бинарники есть → systemctl --user status node-exporter; архитектура и флаги — install.sh"
  exit 1
fi
printf '  версия: %s\n' "$(printf '%s\n' "$METRICS" | grep -m1 '^node_exporter_build_info' | sed 's/.*version="\([^"]*\)".*/\1/')"
printf '  строк метрик: %s\n' "$(printf '%s\n' "$METRICS" | wc -l)"
# Список — то, ради чего роль и ставится (запрос владельца 2026-12-25: CPU, ОЗУ, диски,
# сеть, температуры, кулеры). Проверяется наличие строки в /metrics, а не «коллектор
# включён в host.env»: метрика может не быть и потому, что у ядра/драйвера её нет.
for m in node_cpu_seconds_total node_load1 node_memory_MemTotal_bytes node_memory_SwapTotal_bytes \
         node_vmstat_pswpout node_filesystem_avail_bytes node_disk_written_bytes_total \
         node_network_receive_bytes_total node_boot_time_seconds \
         node_pressure_io_stalled_seconds_total node_thermal_zone_temp \
         node_hwmon_temp_celsius node_hwmon_fan_rpm node_uname_info; do
  # here-string, а не конвейер: /metrics весит больше буфера трубы (64 КБ), а `printf … |
  # grep -q` на таком объёме ловит SIGPIPE на printf (141), и при `set -o pipefail` это
  # читается как «метрики нет». Подробно — предупреждение у help_text в install.sh.
  if grep -q "^$m" <<< "$METRICS"; then printf '  есть   %s\n' "$m"; else printf '  нет    %s\n' "$m"; fi
done
echo "  смонтированные ФС (в дашборде группировать по mountpoint, а не по именам устройств):"
printf '%s\n' "$METRICS" | grep '^node_filesystem_avail_bytes' | sed 's/.*mountpoint="\([^"]*\)".*/    \1/' | sort -u | head -12
echo "  устройства сети (это реальные интерфейсы хоста: экспортёр запущен на хосте, а не в контейнере):"
printf '%s\n' "$METRICS" | grep '^node_network_receive_bytes_total' | sed 's/.*device="\([^"]*\)".*/    \1/' | sort -u | head -12
echo "  температуры hwmon (chip / sensor):"
printf '%s\n' "$METRICS" | grep '^node_hwmon_temp_celsius' \
  | sed 's/.*chip="\([^"]*\)".*sensor="\([^"]*\)".*/    \1 \/ \2/' | sort -u | head -12
echo "  кулеры hwmon:"
printf '%s\n' "$METRICS" | grep '^node_hwmon_fan_rpm' \
  | sed 's/.*chip="\([^"]*\)".*sensor="\([^"]*\)".*/    \1 \/ \2/' | sort -u | head -12
echo "  thermal-зоны:"
printf '%s\n' "$METRICS" | grep '^node_thermal_zone_temp' \
  | sed 's/.*zone="\([^"]*\)".*type="\([^"]*\)".*/    \1 \/ \2/' | sort -u | head -12
# Коллектор, который запустился и ничего не принёс, выглядит как «такой метрики нет»:
# печатаем отказ явно — иначе «нет температур» читается как «на плате нет датчиков».
echo "  коллекторы, которые отработали с ошибкой (node_scrape_collector_success = 0):"
fails="$(printf '%s\n' "$METRICS" | grep '^node_scrape_collector_success' | grep ' 0$' \
  | sed 's/.*collector="\([^"]*\)".*/    \1/' | sort -u)"
printf '%s\n' "${fails:-    (таких нет)}"

sec "4. vmagent: жив ли и что у него с отправкой"
VMM="$(fetch "http://127.0.0.1:8429/metrics" || true)"
if [ -z "$VMM" ]; then
  echo "  !!! vmagent не отвечает на 127.0.0.1:8429 — отправки нет."
else
  printf '  метрик самоощущения: %s (префикс vmagent_)\n' "$(printf '%s\n' "$VMM" | grep -c '^vmagent_')"
  echo "  что он сам говорит про удалённую запись (имена метрик сверяйте со своей версией):"
  printf '%s\n' "$VMM" | grep -E '^vmagent_(remotewrite|errors)' | head -12 | sed 's/^/    /'
  printf '  буфер на диске: %s\n' "$(du -sh "$VMAGENT_STATE_DIR/buffer" 2>/dev/null | awk '{print $1}' || echo 'каталога нет')"
fi

sec "5. ДОСТАЁМ ЛИ СТЕНД"
VMH="$(url_host "$VM_WRITE_URL")"; VMP="$(url_port "$VM_WRITE_URL")"
printf '  цель: %s:%s\n' "$VMH" "$VMP"
if [ "$VMH" = "127.0.0.1" ] || [ "$VMH" = "localhost" ]; then
  printf '  локальная VM /health: %s\n' "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$VMH:$VMP/health" 2>/dev/null || echo 'не отвечает')"
else
  printf '  /health стенда: %s\n' "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$VMH:$VMP/health" 2>/dev/null || echo 'не отвечает')"
  printf '  порт открыт: %s\n' "$(timeout 5 sh -c "echo > /dev/tcp/$VMH/$VMP" 2>/dev/null && echo да || echo 'нет — VLAN/firewall/PublishPort')"
fi

sec "6. ДОШЛИ ЛИ МЕТРИКИ ДО БАЗЫ"
# Спрашиваем VM изнутри сети стенда: в образе VM нет шелла, а Grafana — в той же сети.
if grep -qx grafana <<< "$(podman ps --format '{{.Names}}' 2>/dev/null)"; then
  vmq() { podman exec grafana wget -q -O - "http://victoria-metrics:8428/api/v1/query?query=$1" 2>&1; }
  q="up%7Bhost%3D%22$HOST_LABEL%22%7D"
  out="$(vmq "$q" | head -c 400)"
  printf '  up{host="%s"}: %s\n' "$HOST_LABEL" "${out:-нет ответа}"
  # Сколько серий дошло по всем job'ам этой машины. Отдельно от up: up есть и когда
  # коллектор жив, но отдаёт одну метрику, а дашборд строится по всему набору.
  n="$(vmq "count%28%7Bhost%3D%22$HOST_LABEL%22%7D%29" | sed -n 's/.*"value":\[[^,]*,\("[0-9.]*\)"\].*/\1/p')"
  printf '  всего серий этой машины в базе: %s\n' "${n:-не читается}"
  # Роль — то, по чему дашборд стенда отличает эту машину от чужих node_* в общей базе
  # (на приёмной VM лежат и метрики других хостов). external_labels vmagent'а.
  r="$(vmq "count%28%7Brole%3D%22$ROLE%22%7D%29" | sed -n 's/.*"value":\[[^,]*,\("[0-9.]*\)"\].*/\1/p')"
  printf '  серий с role="%s": %s\n' "$ROLE" "${r:-не читается}"
  case "$out" in
    *'"value"'*) echo "  → метрики этой машины в базе.";;
    *) echo "  → в базе их нет: смотрите раздел 4 (отправка) и 5 (доступность стенда).";;
  esac
else
  echo "  grafana не запущена (это не сервер мониторинга?) — проверьте up{host=\"$HOST_LABEL\"} в Grafana руками"
fi

sec "ЧТО ЧИНИТЬ, ЕСЛИ ПУСТО"
cat <<'EOF'
  1. юнит упал → journalctl --user -u vmagent -n 50; чаще всего бинарник не той архитектуры
     или каталог буфера недоступен на запись (ProtectSystem=strict + ReadWritePaths).
  2. слушает не loopback → правьте NODE_EXPORTER_LISTEN в host.env: наружу из машины ничего
     не торчит, кроме исходящего remote_write.
  3. vmagent жив, но стенда не достает → порт приёма не опубликован (PublishPort у VM — это
     основной репозиторий), либо VLAN не маршрутизируется, либо ingress-guard.nft режет
     раньше. На хосте самого стенда правило не применяется: там поток идёт по loopback.
  4. достает, а в базе пусто → VM отвергает запись (TLS/формат); смотрите ошибки vmagent в
     разделе 4 и логи VM.
EOF
