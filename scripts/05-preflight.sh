#!/usr/bin/env bash
# 05-preflight.sh — разведка перед установкой роли host-metrics. Сам ничего не меняет.
#
#   bash scripts/05-preflight.sh                    # зависимости машины и источники метрик
#   bash scripts/05-preflight.sh --check-transport  # + проверка: достаём ли VM (URL из host.env)
#
# Только чтение: ничего не создаётся, не монтируется и не останавливается.
# Секретов в выводе нет — печатаются статусы и метрики хоста, не переменные окружения.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
CHECK_TRANSPORT=0
if [ "${1:-}" = "--check-transport" ]; then CHECK_TRANSPORT=1; fi

[ -f "$ROOT/deploy/host.env" ] && . "$ROOT/deploy/host.env"
[ -f "$ROOT/deploy/host.env.local" ] && . "$ROOT/deploy/host.env.local"
: "${ROLE:=monitoring-host}"
: "${VM_WRITE_URL:=http://127.0.0.1:8428/api/v1/write}"
: "${VMAGENT_STATE_DIR:=$HOME/.local/state/vmagent}"
: "${VMAGENT_BUFFER_KB:=2097152}"
: "${NODE_EXPORTER_LISTEN:=127.0.0.1:9100}"
: "${NODE_EXPORTER_BIN_DIR:=$HOME/.local/bin}"
: "${VMAGENT_BIN_DIR:=$HOME/.local/bin}"

sec() { printf '\n===== %s =====\n' "$1"; }
run() { printf '$ %s\n' "$*"; eval "$*" 2>&1 | sed 's/^/  /' || true; }
val() { local v; v="$(eval "$2" 2>/dev/null | head -1)"; printf '  %-30s %s\n' "$1" "${v:-—}"; }
need() { if eval "$2" >/dev/null 2>&1; then printf '  ok    %s\n' "$1"; else printf '  НЕТ   %s — %s\n' "$1" "$3"; fi; }

echo "разведка снята: $(date -Is)  (хост: $(hostname 2>/dev/null || echo безымянный), роль: $ROLE)"

sec "ЧТО ХОТИМ МЕРИТЬ — ЕСТЬ ЛИ ИСТОЧНИК"
val "RAM"                'grep -m1 "^MemTotal:" /proc/meminfo'
val "swap"               'swapon --show --noheadings 2>/dev/null | head -1'
val "load average"       'cut -d" " -f1-3 /proc/loadavg'
val "CPU, ядер"          'nproc'
val "PSI (pressure)"     'ls /proc/pressure 2>/dev/null | tr "\n" " "'
val "thermal-зон"        'ls -d /sys/class/thermal/thermal_zone* 2>/dev/null | wc -l'
val "diskstats"          '[ -r /proc/diskstats ] && echo читается || echo "нет"'
echo
run "lsblk -o NAME,SIZE,TYPE,ROTA,RM,MOUNTPOINTS,FSTYPE"
echo "  (RM=1 съёмный, ROTA=1 вращающийся; носитель корня — тот, чей износ надо видеть)"
val "корень на"          'findmnt -no SOURCE /'
val "свободно на /"      'df -h / | awk "NR==2{print \$4}"'
if [ "$ROLE" = "llm-server" ]; then
  val "GPU в pci"         'lspci 2>/dev/null | grep -iE "vga|display|3d" | head -1'
  val "устройства AMD"    'ls /dev/kfd /dev/dri 2>/dev/null | tr "\n" " "'
  echo "  (есть /dev/kfd → ROCm-экспортёр имеет что мерить; имя пакета и метрики сверяем на машине)"
fi

sec "ЗАВИСИМОСТИ ЭТОЙ МАШИНЫ"
need "systemd (user-юниты)"              'systemctl --user is-system-running' "без systemd юнит не поставить (OpenRC/runit — нет)"
need "linger (юнит без активной сессии)" "loginctl show-user '${USER:-$(id -un)}' -p Linger | grep -q yes" "loginctl enable-linger \$USER"
need "cgroup v2 + memory (для MemoryMax)" 'grep -qw memory /sys/fs/cgroup/cgroup.controllers 2>/dev/null' "уберите MemoryMax из юнитов; на Pi контроллер выключают bootargs"
need "wget или curl"                     'command -v wget || command -v curl' "нужен check.sh"
need "tar (распаковка бинарников)"        'command -v tar' "нужен install.sh"
need "PSI в ядре (collector.pressure)"   '[ -d /proc/pressure ]' "старое ядро: уберите pressure из NODE_EXPORTER_COLLECTORS"
if [ "$ROLE" = "monitoring-host" ]; then
  need "podman (там стоит стенд)"         'command -v podman' "стенд на нём и так не встанет"
  need "nft (граница порта приёма)"       'command -v nft' "нужна там, где порт приёма смотрит в сеть; на хосте стенда поток идёт по loopback и правило не применяется"
fi

sec "БИНАРНИКИ (их надо принести)"
# Без них роль не встает, а из песочницы их не принести (реестры и github закрыты). Версию
# подтверждает человек — скрипт только отвечает, лежат ли бинарники уже где надо.
have_bins=0
for cand in "$NODE_EXPORTER_BIN_DIR/node_exporter" "$VMAGENT_BIN_DIR"/vmagent*; do
  case "$cand" in *'*'*) continue;; esac   # глоб не сработал — такого файла нет
  if [ -x "$cand" ]; then have_bins=1; printf '  есть   %s\n' "$cand"; fi
done
if [ "$ROLE" = "llm-server" ] && [ -x "$NODE_EXPORTER_BIN_DIR/blackbox_exporter" ]; then
  have_bins=1; printf '  есть   %s\n' "$NODE_EXPORTER_BIN_DIR/blackbox_exporter"
fi
if [ "$have_bins" = 0 ]; then
  printf '  нет ни в %s, ни в %s — принести:\n' "$NODE_EXPORTER_BIN_DIR" "$VMAGENT_BIN_DIR"
  printf '    bash scripts/60-fetch-binaries.sh --node-tag <т> --vm-tag <т>\n'
  printf '  тег подтверждает человек: podman search --list-tags --limit 200 <репозиторий>\n'
fi

sec "МЕШАЕТ ЛИ ЧТО-ТО УЖЕ УСТАНОВЛЕННОЕ"
for p in "${NODE_EXPORTER_LISTEN##*:}" 8429; do
  if ss -ltnH 2>/dev/null | grep -q ":$p "; then
    printf '  занят порт %s — наш юнит туда не встанется, поменяйте адрес в host.env\n' "$p"
  else
    printf '  свободен %s\n' "$p"
  fi
done
FS_AVAIL_KB="$(df -Pk "$(dirname "$VMAGENT_STATE_DIR" 2>/dev/null || echo "$HOME")" 2>/dev/null | awk 'NR==2{print $4}')"
if [ -n "$FS_AVAIL_KB" ]; then
  printf '  буферу нужно %s KB, свободно на ФС %s KB — %s\n' "$VMAGENT_BUFFER_KB" "$FS_AVAIL_KB" \
    "$(if [ "$FS_AVAIL_KB" -gt "$VMAGENT_BUFFER_KB" ]; then echo ок; else echo 'мало: уменьшите VMAGENT_BUFFER_KB'; fi)"
fi

if [ "$CHECK_TRANSPORT" = 0 ]; then
  echo
  echo "Дальше: bash scripts/05-preflight.sh --check-transport — проверка доступности VM."
  exit 0
fi

sec "ТРАНСПОРТ: достаём ли VM"
VMH="$(printf '%s' "$VM_WRITE_URL" | sed -e 's|^[a-z]*://||' -e 's|/.*||' -e 's|:.*||')"
VMP="$(printf '%s' "$VM_WRITE_URL" | sed -e 's|^[a-z]*://||' -e 's|/.*||' | grep -o ':[0-9]*' | tr -d ':')"
: "${VMP:=8428}"
printf '  цель: %s:%s (из VM_WRITE_URL)\n' "$VMH" "$VMP"
printf '  tcp-порт: %s\n' "$(timeout 5 sh -c "echo > /dev/tcp/$VMH/$VMP" 2>/dev/null && echo открыт || echo 'закрыт/не отвечает')"
printf '  /health: %s\n' "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$VMH:$VMP/health" 2>/dev/null || echo 'не отвечает')"
if [ "$ROLE" = "monitoring-host" ]; then
  val "VM контейнер запущен" 'podman ps --format "{{.Names}}  {{.Status}}" 2>/dev/null | grep victoria-metrics'
  val "порт опубликован"     'podman ps --format "{{.Names}}  {{.Ports}}" 2>/dev/null | grep victoria-metrics'
  echo "  (PublishPort у VM — правка основного репозитория; без неё запись принимается только"
  echo "   внутри сети стенда, и удалённые машины метрики не донесут)"
fi
cat <<'EOF'

  Как читать:
    tcp открыт + /health 200 → путь есть, можно ставить роль и смотреть check.sh;
    tcp закрыт → PublishPort у VM не опубликован на адрес в VLAN, либо VLAN не маршрутизируется,
    либо ingress-guard.nft режет раньше (проверять в этом порядке);
    порт открыт, /health не отвечает → за портом не VM (другой сервис, неверный порт).
EOF
