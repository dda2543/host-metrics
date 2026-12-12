#!/usr/bin/env bash
# 05-preflight.sh — разведка перед проектом host-metrics. Сам ничего не меняет.
#
#   bash 05-preflight.sh                  # только чтение
#   bash 05-preflight.sh --mount-test     # + проверка :ro-монтирований хоста в контейнер
#
# --mount-test запускает ОДИН временный контейнер (`podman run --rm`) на образе, который уже
# есть на хосте, и монтирует /proc, /sys и / только на чтение. Ничего не пишет и не оставляет.
# Это решает главный вопрос схемы A (README): увидит ли контейнер стенда метрики хоста.
#
# Секретов в выводе нет: печатаются статусы и метрики, не переменные окружения и не конфиги.
set -uo pipefail

MOUNT_TEST=0
[ "${1:-}" = "--mount-test" ] && MOUNT_TEST=1

sec() { printf '\n===== %s =====\n' "$1"; }
run() { printf '$ %s\n' "$*"; eval "$*" 2>&1 | sed 's/^/  /' || true; }
val() { local v; v="$(eval "$2" 2>/dev/null | head -1)"; printf '  %-32s %s\n' "$1" "${v:-—}"; }
ok()  { printf '  %-32s %s\n' "$1" "$2"; }

echo "разведка снята: $(date -Is)  (хост: $(hostname 2>/dev/null || echo безымянный))"

sec "ЧТО ХОТИМ МЕРИТЬ — ЕСТЬ ЛИ ИСТОЧНИК"
val "RAM"                 'grep -m1 "^MemTotal:" /proc/meminfo'
val "swap"                'swapon --show --noheadings 2>/dev/null | head -1'
val "load average"        'cat /proc/loadavg | cut -d" " -f1-3'
val "CPU, ядер"           'nproc'
val "аптайм"              'uptime -p 2>/dev/null || cat /proc/uptime'
val "PSI (pressure)"      'ls /proc/pressure 2>/dev/null | tr "\n" " "'
val "thermal-зоны"        'ls -d /sys/class/thermal/thermal_zone* 2>/dev/null | wc -l'
val "temperatures"        'for f in /sys/class/thermal/thermal_zone*/temp; do [ -r "$f" ] && cat "$f"; done | head -1'
val "diskstats доступна"  '[ -r /proc/diskstats ] && echo да || echo "нет"'
echo
run "lsblk -o NAME,SIZE,TYPE,ROTA,RM,MOUNTPOINTS,FSTYPE"
echo "  (ROTA=1 вращающийся, RM=1 съёмный; корень на SD/eMMC — тот носитель, чей износ надо видеть)"
val "корень на"           'findmnt -no SOURCE / '
val "свободно на /"       'df -h / | awk "NR==2{print \$4}"'

sec "СХЕМА A: PODMAN КАК ХОСТ МЕТРИК"
val "podman"              'podman --version 2>/dev/null || echo "не установлен"'
val "rootless"            'podman info --format "{{.Host.Security.Rootless}}" 2>/dev/null'
val "uid"                 'id -u'
val "образ-кандидат"      'podman images --format "{{.Repository}}:{{.Tag}}" 2>/dev/null | grep -i "node-exporter" | head -1'
echo "  образ node_exporter: docker.io/prometheus/node-exporter — тег и digest подтверждает человек"
val "реестр отвечает"     'timeout 12 podman search --limit 1 docker.io/prometheus/node-exporter 2>/dev/null | tail -1'
echo "  (пусто/ошибка = реестр с хоста не отвечает или search отключён — это не баг, тег всё равно снимает человек)"

sec "СХЕМА B/C: ЕСЛИ МЕТРИКИ С ХОСТА"
val "node на хосте"       'node -v 2>/dev/null || echo "нет (для своего отправщика нужен)"'
val "systemd --user"      'systemctl --user is-system-running 2>&1 | head -1'
val "linger"              "loginctl show-user '${USER:-$(id -un)}' -p Linger 2>/dev/null"
val "порт 9100 занят"     'ss -ltn 2>/dev/null | grep -c ":9100"'
val "VM слушает на хосте" 'ss -ltn 2>/dev/null | grep -c ":8428"'
val "VM /health с хоста"  'curl -s -m 3 -o /dev/null -w "%{http_code}" http://127.0.0.1:8428/health 2>/dev/null || echo "не отвечает"'
echo
echo "  Ожидаем: 8428 на хосте НЕ слушается (у VM нет PublishPort) — значит VM не сможет"
echo "  проскрейпить хост сама, и для B/C нужен либо push, либо вторая сеть (README)."

sec "СЕТЬ СТЕНДА (напоминание, почему нельзя просто добавить цель)"
run "podman network ls --format '{{.Name}}  internal={{.Internal}}'"
run "podman ps --format '{{.Names}}  {{.Status}}  {{.Ports}}'"

if [ "$MOUNT_TEST" = "1" ]; then
  sec "MOUNT-TEST: видит ли контейнер метрики хоста"
  IMG="$(podman images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -i grafana | head -1)"
  [ -z "$IMG" ] && IMG="$(podman images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -v '<none>' | head -1)"
  if [ -z "$IMG" ]; then
    echo "  нет ни одного локального образа с шеллом — пропустить (--mount-test нечего запускать)"
  else
    echo "  тестовый образ: $IMG  (монтируем /proc, /sys, / только на чтение)"
    echo '$ podman run --rm --user 65534:65534 --read-only --cap-drop=ALL -v /proc:/host/proc:ro -v /sys:/host/sys:ro -v /:/host/root:ro <образ> sh -c …'
    podman run --rm --user 65534:65534 --read-only --cap-drop=ALL \
      -v /proc:/host/proc:ro -v /sys:/host/sys:ro -v /:/host/root:ro \
      "$IMG" sh -c 'echo "meminfo:   $(head -1 /host/proc/meminfo 2>&1)"
                    echo "loadavg:   $(cat /host/proc/loadavg 2>&1)"
                    echo "diskstats: $(head -1 /host/proc/diskstats 2>&1)"
                    echo "root fs:   $(df -h /host/root 2>&1 | tail -1)"
                    echo "mounts, строк: $(wc -l < /host/proc/mounts 2>&1)"
                    echo "thermal:   $(ls /host/sys/class/thermal 2>&1 | tr "\n" " ")"' 2>&1 | sed 's/^/  /'
    cat <<'EOF'
  Как читать:
    meminfo/loadavg/diskstats непустые  → схема A работает, метрики хоста будут;
    "root fs" размером с хостовый корень → statfs по /host/root проходит, файловые системы
                                          хоста видны (свободное место, порог);
    пустые строки или Permission denied → A под вопросом: смотреть, что именно закрыто,
                                          и тогда B/C (метрики остаются на хосте).
EOF
  fi
else
  echo
  echo "Для схемы A прогоните ещё раз с --mount-test: он проверяет, увидит ли контейнер"
  echo "метрики хоста через :ro-монтирования. Вывод — сюда же, в чат."
fi
