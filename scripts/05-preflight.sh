#!/usr/bin/env bash
# 05-preflight.sh — разведка перед установкой host-metrics. Сам ничего не меняет.
#
#   bash scripts/05-preflight.sh              # только чтение
#   bash scripts/05-preflight.sh --net-test   # + проверка маршрута «контейнер → хост»
#
# --net-test — главный вопрос схемы C: достанет ли контейнер из не-internal сети адрес шлюза
# на хосте. Поднимает временную сеть, временный контейнер и временный HTTP-слушатель на адресе
# шлюза, потом всё убирает (trap по выходу). Ничего общего с стендом не имеет: свои имена сетей.
#
# Секретов в выводе нет: печатаются статусы и метрики хоста, не переменные окружения.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
NET_TEST=0
[ "${1:-}" = "--net-test" ] && NET_TEST=1

[ -f "$ROOT/deploy/host.env" ] && . "$ROOT/deploy/host.env"
[ -f "$ROOT/deploy/host.env.local" ] && . "$ROOT/deploy/host.env.local"
: "${HOSTVIEW_SUBNET:=10.251.0.0/24}"
: "${HOSTVIEW_GATEWAY:=10.251.0.1}"

sec() { printf '\n===== %s =====\n' "$1"; }
run() { printf '$ %s\n' "$*"; eval "$*" 2>&1 | sed 's/^/  /' || true; }
val() { local v; v="$(eval "$2" 2>/dev/null | head -1)"; printf '  %-30s %s\n' "$1" "${v:-—}"; }

echo "разведка снята: $(date -Is)  (хост: $(hostname 2>/dev/null || echo безымянный))"
echo "подсети из deploy/host.env: $HOSTVIEW_SUBNET, шлюз $HOSTVIEW_GATEWAY"

sec "ЧТО ХОТИМ МЕРИТЬ — ЕСТЬ ЛИ ИСТОЧНИК"
val "RAM"                'grep -m1 "^MemTotal:" /proc/meminfo'
val "swap"               'swapon --show --noheadings 2>/dev/null | head -1'
val "load average"       'cut -d" " -f1-3 /proc/loadavg'
val "CPU, ядер"          'nproc'
val "PSI (pressure)"     'ls /proc/pressure 2>/dev/null | tr "\n" " "'
val "thermal-зон"        'ls -d /sys/class/thermal/thermal_zone* 2>/dev/null | wc -l'
val "temperatures"       'for f in /sys/class/thermal/thermal_zone*/temp; do [ -r "$f" ] && cat "$f"; done | head -1'
val "diskstats"          '[ -r /proc/diskstats ] && echo читается || echo "нет"'
echo
run "lsblk -o NAME,SIZE,TYPE,ROTA,RM,MOUNTPOINTS,FSTYPE"
echo "  (RM=1 съёмный, ROTA=1 вращающийся; носитель корня — тот, чей износ надо видеть)"
val "корень на"          'findmnt -no SOURCE /'
val "свободно на /"      'df -h / | awk "NR==2{print \$4}"'

sec "СЕТЬ: КУДА ВСТАВЛЯТЬ hostview"
val "подсеть уже занята" "ip -o route show | grep -c \"$(printf '%s' "$HOSTVIEW_SUBNET" | cut -d/ -f1 | cut -d. -f1-3).\""
echo "  (нужно 0: если занято — поменяйте HOSTVIEW_SUBNET здесь и в основном репозитории)"
run "ip -o route show | grep -E '^(10\\.|172\\.1[6-9]\\.|172\\.2[0-9]\\.|192\\.168\\.)' | head -10"
val "nft"                'nft --version 2>/dev/null || echo "нет (правило изоляции применять нечем)"'
val "iproute2 (ip)"      'command -v ip || echo "нет — юнит не сможет ждать адрес моста"'
val "wget/curl на хосте" 'command -v wget >/dev/null && echo wget; command -v curl >/dev/null && echo curl'
val "node на хосте"      'node -v 2>/dev/null || echo "нет (нужен только для --net-test)"'

sec "СТЕНД СЕЙЧАС"
run "podman network ls --format '{{.Name}}  internal={{.Internal}}  subnet={{.Subnet}}'"
run "podman ps --format '{{.Names}}  {{.Status}}  {{.Networks}}'"
echo "  Ожидаем: monitoring internal=true; у victoria-metrics появится вторая сеть (hostview)"
echo "  после правки основного репозитория. Сейчас её нет — это нормально."

sec "ЧТО НУЖНО СХЕМЕ C — ЗАВИСИМОСТИ ЭТОЙ МАШИНЫ"
need() { if eval "$2" >/dev/null 2>&1; then printf '  ok    %s\n' "$1"; else printf '  НЕТ   %s — %s\n' "$1" "$3"; fi; }
need "systemd (user-юниты)"            'systemctl --user is-system-running' "без systemd юнит не поставить (OpenRC/runit — нет)"
need "linger (юнит без активной сессии)" "loginctl show-user '${USER:-$(id -un)}' -p Linger | grep -q yes" "loginctl enable-linger \$USER"
need "cgroup v2 + memory (для MemoryMax)" 'grep -qw memory /sys/fs/cgroup/cgroup.controllers 2>/dev/null' "уберите MemoryMax из юнита; на Pi контроллер выключают bootargs"
need "podman"                           'command -v podman' "стенд на нём и так не встанет"
need "nft (правило изоляции hostview)"  'command -v nft' "без него VM остаётся с маршрутом наружу — не применять схему до решения"
need "iproute2 (ip)"                    'command -v ip' "юнит ждёт адрес моста через ip"
need "wget или curl"                    'command -v wget || command -v curl' "нужен check.sh"
need "PSI в ядре (collector.pressure)" '[ -d /proc/pressure ]' "старое ядро: уберите pressure из NODE_EXPORTER_COLLECTORS"
val "бэкенд сети podman" 'podman info --format "{{.Host.NetworkBackend}}" 2>/dev/null'
echo "  нужен netavark: на cni имени host.containers.internal может не быть — тогда в scrape.yml"
echo "  пишут адрес шлюза вместо имени"
echo "  thermal-зон: $(ls -d /sys/class/thermal/thermal_zone* 2>/dev/null | wc -l) (на облачных ВМ обычно 0 — collector молчит, это не ошибка)"

if [ "$NET_TEST" = 0 ]; then
  echo
  echo "Прогоните ещё: bash scripts/05-preflight.sh --net-test"
  echo "Он отвечает на единственный вопрос, без ответа в схему C верить нельзя."
  exit 0
fi

sec "NET-TEST: контейнер → хост"
if ! command -v podman >/dev/null 2>&1; then echo "  podman нет"; exit 1; fi
IMG="$(podman images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -i grafana | head -1)"
[ -z "$IMG" ] && IMG="$(podman images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -v '<none>' | head -1)"
[ -z "$IMG" ] && { echo "  нет ни одного образа с wget — тест нечего запускать"; exit 1; }
command -v node >/dev/null 2>&1 || { echo "  нужен node на хосте (временный слушатель)"; exit 1; }

T_NET=hm-preflight; T_PROBE=hm-probe
T_NET2=hm-preflight-int; T_PROBE2=hm-probe-int; GW2=10.253.0.1; SUB2=10.253.0.0/24
LPID=""
cleanup() {
  [ -n "$LPID" ] && kill "$LPID" 2>/dev/null
  podman rm -f "$T_PROBE" "$T_PROBE2" >/dev/null 2>&1
  podman network rm -f "$T_NET" "$T_NET2" >/dev/null 2>&1
  echo "  (временные сеть/контейнер/слушатель убраны)"
}
trap cleanup EXIT

listen() {  # listen АДРЕС ПОРТ — временный HTTP-сервер на хосте
  node -e 'const h=require("http"),a=process.argv[1],p=+process.argv[2];
    h.createServer((q,r)=>r.end("hm-preflight-ok")).listen(p,a,()=>console.log("слушает",a+":"+p))' "$1" "$2" &
  LPID=$!; sleep 1
}

echo "  сеть $T_NET ($HOSTVIEW_SUBNET, шлюз $HOSTVIEW_GATEWAY), образ $IMG"
podman network rm -f "$T_NET" >/dev/null 2>&1
podman network create --subnet "$HOSTVIEW_SUBNET" --gateway "$HOSTVIEW_GATEWAY" "$T_NET" >/dev/null || {
  echo "  не удалось создать сеть (конфликт подсети?) — поменяйте HOSTVIEW_SUBNET"; exit 1; }
# Контейнер стартует ПЕРВЫМ: мост появляется только когда сеть кем-то используется.
# Это тот же эффект, из-за которого юниту нужен цикл ожидания адреса.
podman run -d --name "$T_PROBE" --network "$T_NET" "$IMG" sleep 120 >/dev/null
listen "$HOSTVIEW_GATEWAY" 9100

echo "  адрес шлюза напрямую:"
podman exec "$T_PROBE" sh -c "wget -q -T 5 -O - http://$HOSTVIEW_GATEWAY:9100/ 2>&1 | head -1" 2>&1 | sed 's/^/    /'
echo "  через host.containers.internal (так будет записано в scrape.yml):"
podman exec "$T_PROBE" sh -c 'wget -q -T 5 -O - http://host.containers.internal:9100/ 2>&1 | head -1' 2>&1 | sed 's/^/    /'

echo
echo "  контраст: та же проверка на internal-сети ($SUB2) — ожидаем таймаут"
podman network rm -f "$T_NET2" >/dev/null 2>&1
if podman network create --internal --subnet "$SUB2" --gateway "$GW2" "$T_NET2" >/dev/null 2>&1; then
  podman run -d --name "$T_PROBE2" --network "$T_NET2" "$IMG" sleep 120 >/dev/null
  listen "$GW2" 9101
  podman exec "$T_PROBE2" sh -c "wget -q -T 5 -O - http://$GW2:9101/ 2>&1 | head -1" 2>&1 | sed 's/^/    /'
  echo "    (пусто/таймаут = internal действительно изолирует, как и задокументировано)"
fi

cat <<'EOF'

  Как читать:
    «hm-preflight-ok» в обеих строках не-internal теста → схема C работает, можно ставить
    node_exporter и править основной репозиторий;
    шлюз отвечает, а host.containers.internal — нет → в сети отключён DNS (DNSEnabled=false),
    в scrape.yml придётся адрес шлюза;
    не отвечает ничего → маршрута нет, схему C пересматривать (остаются A или B).
EOF
