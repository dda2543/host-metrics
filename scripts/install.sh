#!/usr/bin/env bash
# install.sh — поставить node_exporter как user-юнит и подготовить firewall-фрагмент.
#
#   bash scripts/install.sh --tarball ~/downloads/node_exporter-<ver>.linux-arm64.tar.gz
#   bash scripts/install.sh --bin /path/to/node_exporter     # если бинарник уже где-то лежит
#   bash scripts/install.sh --dry-run                        # только показать, что будет
#   bash scripts/install.sh --uninstall                      # остановить, убрать юнит и бинарник
#
# Root не нужен: юнит — пользовательский (~/.config/systemd/user), бинарник — в $HOME.
# Root нужен человеку на одно: nft-правило, его скрипт только рендерит и подсказывает команду.
#
# Версию не назначает репозиторий: она берётся из самого бинарника и сверяется с архитектурой
# хоста. Так же, как с digest'ами образов стенда — «версия из головы» считается багом.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
UNIT_DIR="$HOME/.config/systemd/user"
UNIT="$UNIT_DIR/node-exporter.service"
BUILD="$ROOT/build"

TARBALL=""; BIN=""; DRY=0; UNINSTALL=0

usage() { sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0; }
while [ $# -gt 0 ]; do
  case "$1" in
    --tarball) TARBALL="${2:?--tarball нужен путь}"; shift 2;;
    --bin)     BIN="${2:?--bin нужен путь}"; shift 2;;
    --dry-run) DRY=1; shift;;
    --uninstall) UNINSTALL=1; shift;;
    -h|--help) usage;;
    *) echo "непонятный аргумент: $1 (--help)" >&2; exit 2;;
  esac
done

say() { printf '%s\n' "$*"; }
do_() { if [ "$DRY" = 1 ]; then printf '  [dry-run] %s\n' "$*"; else eval "$@"; fi; }

# --- значения хоста ---
if [ -f "$ROOT/deploy/host.env" ]; then . "$ROOT/deploy/host.env"; fi
if [ -f "$ROOT/deploy/host.env.local" ]; then . "$ROOT/deploy/host.env.local"; fi
: "${HOSTVIEW_GATEWAY:?HOSTVIEW_GATEWAY не задан (deploy/host.env)}"
: "${NODE_EXPORTER_LISTEN:?NODE_EXPORTER_LISTEN не задан (deploy/host.env)}"
: "${NODE_EXPORTER_BIN_DIR:=$HOME/.local/bin}"
: "${NODE_EXPORTER_MEMORY_LIMIT:=64M}"
: "${NODE_EXPORTER_COLLECTORS:=cpu meminfo loadavg stat filesystem diskstats uptime time pressure}"

COLLECTOR_ARGS=""
for c in $NODE_EXPORTER_COLLECTORS; do COLLECTOR_ARGS="$COLLECTOR_ARGS --collector.$c"; done

if [ "$UNINSTALL" = 1 ]; then
  say "останавлиаем и убираем юнит (бинарник в $NODE_EXPORTER_BIN_DIR остаётся, удаляйте сами)"
  systemctl --user disable --now node-exporter.service 2>/dev/null || true
  do_ rm -f "$UNIT"
  if [ "$DRY" = 0 ]; then systemctl --user daemon-reload; fi
  say "готово. nft-таблицу, если применяли, снимает человек: nft delete table inet hostview"
  exit 0
fi

# --- бинарник ---
if [ -n "$TARBALL" ]; then
  [ -f "$TARBALL" ] || { echo "нет файла: $TARBALL" >&2; exit 1; }
  TMP="$(mktemp -d)"
  tar -xzf "$TARBALL" -C "$TMP"
  SRC="$(find "$TMP" -maxdepth 2 -type f -name node_exporter | head -1)"
  [ -n "$SRC" ] || { echo "в архиве нет node_exporter" >&2; rm -rf "$TMP"; exit 1; }
  do_ mkdir -p "$NODE_EXPORTER_BIN_DIR"
  do_ cp "$SRC" "$NODE_EXPORTER_BIN_DIR/node_exporter"
  do_ chmod 755 "$NODE_EXPORTER_BIN_DIR/node_exporter"
  rm -rf "$TMP"
  BIN="$NODE_EXPORTER_BIN_DIR/node_exporter"
fi
[ -n "$BIN" ] || BIN="$NODE_EXPORTER_BIN_DIR/node_exporter"

if [ "$DRY" = 0 ]; then
  [ -x "$BIN" ] || { echo "бинарник не найден/не исполняемый: $BIN (нужен --tarball или --bin)" >&2; exit 1; }
  VER="$("$BIN" --version 2>&1 | head -1)"
  # node_exporter публикуется под несколько архитектур, версия сама сообщает goarch — сверяем
  # с хостом, чтобы не поставить amd64-бинарник на arm64 (и наоборот).
  GOARCH="$(printf '%s' "$VER" | sed -n 's/.*goarch: \([a-z0-9_]*\).*/\1/p')"
  HOSTARCH="$(uname -m)"
  case "$HOSTARCH" in
    aarch64) HOSTARCH=arm64;;
    x86_64)  HOSTARCH=amd64;;
    armv7l|armv6l) HOSTARCH=arm;;
    i386|i686) HOSTARCH=386;;
  esac
  if [ -n "$GOARCH" ] && [ "$GOARCH" != "$HOSTARCH" ]; then
    case "$HOSTARCH" in
      arm64|amd64|arm|386)
        echo "архитектура бинарника ($GOARCH) не совпадает с хостом ($HOSTARCH) — ставьте правильный сборочный архив" >&2
        exit 1;;
      *)
        # Неизвестное соответствие uname -m → goarch (riscv64, mips…). Не блокируем:
        # решение об архитектуре принимает человек, мы только предупреждаем.
        say "ВНИМАНИЕ: не смогли сверить архитектуру (uname -m=$HOSTARCH, бинарник goarch=$GOARCH) — проверьте вручную.";;
    esac
  fi
  say "бинарник: $BIN"
  say "версия:   $VER"
fi

# --- рендер юнита ---
render() {
  sed -e "s|@NODE_EXPORTER_BIN@|$BIN|g" \
      -e "s|@NODE_EXPORTER_LISTEN@|$NODE_EXPORTER_LISTEN|g" \
      -e "s|@NODE_EXPORTER_COLLECTOR_ARGS@|$COLLECTOR_ARGS|g" \
      -e "s|@NODE_EXPORTER_MEMORY_LIMIT@|$NODE_EXPORTER_MEMORY_LIMIT|g" \
      -e "s|@HOSTVIEW_GATEWAY@|$HOSTVIEW_GATEWAY|g" \
      "$1"
}

UNIT_CONTENT="$(render "$ROOT/deploy/systemd/node-exporter.service")"
if printf '%s' "$UNIT_CONTENT" | grep -q '@[A-Z_]*@'; then
  echo "в юните остались неподставленные плейсхолдеры — правьте deploy/host.env, а не шаблон" >&2
  printf '%s\n' "$UNIT_CONTENT" | grep '@[A-Z_]*@' | sed 's/^/  /' >&2
  exit 1
fi

say ""
say "юнит будет такой:"
printf '%s\n' "$UNIT_CONTENT" | sed 's/^/  | /'

if [ "$DRY" = 1 ]; then
  say ""
  say "[dry-run] ничего не записано"
else
  mkdir -p "$UNIT_DIR"
  printf '%s\n' "$UNIT_CONTENT" > "$UNIT"
  systemctl --user daemon-reload
  systemctl --user enable --now node-exporter.service
  say ""
  say "юнит включён: systemctl --user status node-exporter"
fi

# --- firewall: рендерим allowlist целей, применяет человек ---
if [ "$DRY" = 0 ]; then mkdir -p "$BUILD"; fi

# Список целей для allowlist. Пустой = наружу не проходит ничего (безопасно по умолчанию).
TARGETS_FILE="$ROOT/deploy/targets.local.txt"
TARGET_ELEMENTS=""
TARGET_COUNT=0
if [ -f "$TARGETS_FILE" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"; line="$(printf '%s' "$line" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
    if [ -z "$line" ]; then continue; fi
    ip="${line%% *}"; port="${line##* }"
    if ! printf '%s' "$ip" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || ! printf '%s' "$port" | grep -Eq '^[0-9]+$'; then
      echo "targets.local.txt: не понимаю строку '$line' — формат '<ipv4> <порт>'" >&2
      exit 1
    fi
    TARGET_ELEMENTS="$TARGET_ELEMENTS $ip . $port,"
    TARGET_COUNT=$((TARGET_COUNT+1))
  done < "$TARGETS_FILE"
  TARGET_ELEMENTS="${TARGET_ELEMENTS%,}"
else
  say "нет deploy/targets.local.txt — allowlist пуст: VM не достанет ни одной цели вне сервера стенда."
  say "Пример формата: deploy/targets.txt"
fi
# nft не принимает пустой set — оставляем недостижимую заглушку, правило от этого не мягче.
[ -n "$TARGET_ELEMENTS" ] || TARGET_ELEMENTS="0.0.0.0 . 1"

render_nft() {
  sed -e "s|@HOSTVIEW_SUBNET@|$HOSTVIEW_SUBNET|g" -e "s|@HOSTVIEW_TARGETS@|$TARGET_ELEMENTS|g" "$1"
}
if [ "$DRY" = 0 ]; then
  render_nft "$ROOT/deploy/nftables/hostview.nft" > "$BUILD/hostview.nft"
fi
say ""
if [ "$DRY" = 1 ]; then
  say "nft-правило было бы таким:"
  render_nft "$ROOT/deploy/nftables/hostview.nft" | sed 's/^/  | /'
  say ""
fi
say "ИЗОЛЯЦИЯ. Транспорт pull: у VM появляется маршрут в LAN. Держит его на месте allowlist —"
say "разрешены только целей: $TARGET_COUNT, остальное наружу (и интернет в том числе) — drop."
say "Правило — root, применяет человек:"
say "    sudo nft -f $BUILD/hostview.nft"
say ""
say "Дальше: правка основного репозитория (сеть hostview + второй Network у VM + job 'host')"
say "и проверка: bash scripts/check.sh"
