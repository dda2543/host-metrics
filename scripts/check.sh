#!/usr/bin/env bash
# check.sh — проверка схемы C по частям: юнит → слушатель → содержимое /metrics → достижимость
# из контейнера → видит ли метрики VictoriaMetrics. Только чтение, ничего не чинит.
#
#   bash scripts/check.sh
#   bash scripts/check.sh --network hostview     # имя второй сети, если оно другое
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
NET="hostview"
if [ "${1:-}" = "--network" ]; then NET="${2:-hostview}"; fi

[ -f "$ROOT/deploy/host.env" ] && . "$ROOT/deploy/host.env"
[ -f "$ROOT/deploy/host.env.local" ] && . "$ROOT/deploy/host.env.local"
: "${NODE_EXPORTER_LISTEN:=10.251.0.1:9100}"

sec() { printf '\n===== %s =====\n' "$1"; }
val() { local v; v="$(eval "$2" 2>/dev/null | head -1)"; printf '  %-30s %s\n' "$1" "${v:-—}"; }

fetch() {  # fetch URL — curl или wget, что есть
  if command -v curl >/dev/null 2>&1; then curl -fsS -m 8 "$1" 2>&1
  else wget -q -T 8 -O - "$1" 2>&1; fi
}

sec "1. ЮНИТ"
val "состояние"   'systemctl --user is-active node-exporter.service'
val "в автозапуске" 'systemctl --user is-enabled node-exporter.service'
val "последняя ошибка" 'journalctl --user -u node-exporter.service -p err -n 1 --no-pager -o cat'

sec "2. СЛУШАТЕЛЬ"
val "адрес из host.env" 'echo "$NODE_EXPORTER_LISTEN"'
val "фактически слушает" 'ss -ltnH 2>/dev/null | grep ":9100" | awk "{print \$4}" | head -1'
case "$NODE_EXPORTER_LISTEN" in
  0.0.0.0:*|\**:*) echo "  !!! слушать на 0.0.0.0 — метрики видны во всей LAN; должен быть адрес моста";;
esac
val "/metrics отвечает" "fetch http://$NODE_EXPORTER_LISTEN/ | head -c 40"
METRICS="$(fetch "http://$NODE_EXPORTER_LISTEN/metrics" || true)"
if [ -z "$METRICS" ]; then
  echo "  !!! /metrics не отвечает — дальше идти некуда: смотрите раздел 1 (юнит) и адрес слушания."
  exit 1
fi
printf '  строк метрик: %s\n' "$(printf '%s\n' "$METRICS" | wc -l)"

sec "3. ЧТО РЕАЛЬНО ОТДАЁТ (сверяем набор collectors)"
printf '  версия: %s\n' "$(printf '%s\n' "$METRICS" | grep -m1 '^node_exporter_build_info' | sed 's/.*version="\([^"]*\)".*/\1/')"
for m in node_memory_MemTotal_bytes node_memory_SwapTotal_bytes node_load1 \
         node_filesystem_avail_bytes node_disk_written_bytes_total node_boot_time_seconds \
         node_pressure_io_stalled_seconds_total node_thermal_zone_temp node_zram_mm_zram_size; do
  if printf '%s\n' "$METRICS" | grep -q "^$m"; then printf '  есть   %s\n' "$m"; else printf '  нет    %s\n' "$m"; fi
done
echo
echo "  серий с именем устройства (привязка к железу — в дашборде группировать по mountpoint):"
printf '%s\n' "$METRICS" | grep '^node_disk_written_bytes_total' | sed 's/.*device="\([^"]*\)".*/    \1/' | sort -u | head -8
printf '%s\n' "$METRICS" | grep '^node_filesystem_avail_bytes' | sed 's/.*mountpoint="\([^"]*\)".*/    \1/' | sort -u | head -8

sec "4. ДОСТУПНОСТЬ ИЗ КОНТЕЙНЕРА (сеть $NET)"
IMG="$(podman images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -i grafana | head -1)"
if ! podman network exists "$NET" 2>/dev/null; then
  echo "  сети $NET нет — её заводит основной репозиторий (deploy/podman/hostview.network), см. README"
elif [ -z "$IMG" ]; then
  echo "  нет локального образа с wget — пропуск (нужен grafana или любой с wget)"
else
  GW="${NODE_EXPORTER_LISTEN%%:*}"
  echo "  как резолвится host.containers.internal из контейнера:"
  podman run --rm --network "$NET" "$IMG" sh -c 'wget -q -O - "http://host.containers.internal:9100/" 2>&1 | head -1' 2>&1 | sed 's/^/    /'
  echo "  прямым адресом шлюза ($GW):"
  podman run --rm --network "$NET" "$IMG" sh -c "wget -q -O - \"http://$GW:9100/\" 2>&1 | head -1" 2>&1 | sed 's/^/    /'
  echo "  наружу из этой сети (должно быть НЕДОСТУПНО после nft-правила):"
  podman run --rm --network "$NET" "$IMG" sh -c 'wget -q -T 5 -O - "http://example.com" >/dev/null 2>&1 && echo "ВЫХОД НАРУЖУ ОТКРЫТ — применить hostview.nft" || echo "закрыто — как надо"' 2>&1 | sed 's/^/    /'
fi

sec "5. ВИДИТ ЛИ VictoriaMetrics"
# В образе VM нет шелла и wget (scratch), а Grafana — в той же сети monitoring: спрашиваем через неё.
if podman ps --format '{{.Names}}' 2>/dev/null | grep -qx grafana; then
  out="$(podman exec grafana wget -q -O - \
    'http://victoria-metrics:8428/api/v1/query?query=up%7Bjob%3D%22host%22%7D' 2>&1 | head -c 300)"
  printf '  up{job="host"}: %s\n' "${out:-нет ответа}"
  case "$out" in
    *'"value"'*) echo "  → VM скрейпит хост: цель в scrape.yml есть и доступна.";;
    *) echo "  → данных нет: job 'host' в config/vm/scrape.yml не появился или цель недостижима из VM.";;
  esac
else
  echo "  grafana не запущена — проверить up{job=\"host\"} руками"
fi

sec "ЧТО ЧИНИТЬ, ЕСЛИ ПУСТО"
cat <<'EOF'
  1. юнит упал → journalctl --user -u node-exporter -n 50; чаще всего адрес моста не появился
     (стенд не поднялся) или бинарник не той архитектуры.
  2. слушает, но из контейнера не достать → сети hostview нет у VM, либо DNSEnabled=false
     (тогда host.containers.internal не резолвится — используйте адрес шлюза), либо правило
     firewall отрезало INPUT на 9100.
  3. из контейнера достать, а up{job="host"} пусто → job 'host' не в scrape.yml; VM перечитывает
     конфиг сама за 60 с, перезапуск не нужен.
EOF
