#!/usr/bin/env bash
# 60-fetch-binaries.sh — достать бинарники node_exporter / vmagent / blackbox_exporter на ту
# машину, где их ставят, и положить в каталог бинарников (по умолчанию ~/.local/bin).
#
#   bash scripts/60-fetch-binaries.sh --node-tag <т> --vm-tag <т>
#   bash scripts/60-fetch-binaries.sh --vm-image docker.io/victoriametrics/vmagent:<т>
#   bash scripts/60-fetch-binaries.sh --node-tag <т> --dest ~/downloads
#
# После этого install.sh находит бинарники в каталоге сам — аргументы про архивы не нужны.
#
# Почему из образов реестра. Реестр образов с хостов отвечает (это проверяет 05-preflight.sh),
# а github — второй путь, он тоже годится: скачайте релизные архивы сами и передайте их
# install.sh через --node-tarball / --vmagent-tarball. Смысл этого скрипта в том, что
# поставка уже отлажена на образах: те же зеркала, тот же прокси, тот же порядок «тег
# подтверждает человек».
#
# Образы node_exporter, vmagent и blackbox_exporter собраны на scratch и статические,
# поэтому бинарник из образа работает на хосте как есть: ему не нужны ни файлы образа,
# ни монтирования. Отсюда же требование сверять архитектуру — pull по умолчанию берёт образ
# своей платформы, но ошибочный тег или чужое зеркало проще поймать по ELF-заголовку.
#
# Версию скрипт не выдумывает: тег обязателен аргументом, дефолтов и «последней версии»
# здесь нет — номера из головы уже приводили к несуществующему образу (victoria-logs:v1.3.2).
# Список тегов даёт реестр: podman search --list-tags --limit 200 <репозиторий>
#
# Root не нужен: pull, create и export работают в rootless podman. Из образа ничего не
# запускается — контейнер только создаётся и тут же удаляется, а его корневая ФС выгружается
# через `podman export`.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/binarch.sh"

NODE_REF=""; VM_REF=""; BB_REF=""; DEST="$HOME/.local/bin"
TMP=""; CTR=""

usage() { sed -n '2,9p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0; }
while [ $# -gt 0 ]; do
  case "$1" in
    --node-tag)       NODE_REF="docker.io/prom/node-exporter:${2:?--node-tag: нужен тег}"; shift 2;;
    --vm-tag)         VM_REF="docker.io/victoriametrics/vmagent:${2:?--vm-tag: нужен тег}"; shift 2;;
    --blackbox-tag)   BB_REF="docker.io/prom/blackbox-exporter:${2:?--blackbox-tag: нужен тег}"; shift 2;;
    --node-image)     NODE_REF="${2:?--node-image: нужен референс целиком, repo:tag}"; shift 2;;
    --vm-image)       VM_REF="${2:?--vm-image: нужен референс целиком, repo:tag}"; shift 2;;
    --blackbox-image) BB_REF="${2:?--blackbox-image: нужен референс целиком, repo:tag}"; shift 2;;
    --dest)           DEST="${2:?--dest: нужен каталог}"; shift 2;;
    -h|--help)        usage;;
    *) echo "непонятный аргумент: $1 (--help)" >&2; exit 2;;
  esac
done

if [ -z "$NODE_REF$VM_REF$BB_REF" ]; then
  echo "не указано, что качать: --node-tag / --vm-tag / --blackbox-tag (или --*-image)" >&2
  echo "  теги не берём из головы: podman search --list-tags --limit 200 docker.io/prom/node-exporter" >&2
  exit 2
fi

if ! command -v podman >/dev/null 2>&1; then
  echo "podman нет — образы недоступны; скачайте релизные архивы и дайте их install.sh" >&2
  echo "  (--node-tarball / --vmagent-tarball), либо поставьте podman" >&2
  exit 1
fi

HARCH="$(host_arch)"
say() { printf '%s\n' "$*"; }

cleanup() {  # временный контейнер и распакованный корень — за собой, в том числе по отказу
  if [ -n "$CTR" ]; then podman rm "$CTR" >/dev/null 2>&1 || true; CTR=""; fi
  if [ -n "$TMP" ]; then rm -rf "$TMP"; TMP=""; fi
}
trap cleanup EXIT

pick_elf() {  # pick_elf КАТАЛОГ ШАБЛОН — первый подходящий файл, у которого читается ELF
  local cand arch
  while IFS= read -r cand; do
    if [ -z "$cand" ]; then continue; fi
    arch="$(bin_arch "$cand" 2>/dev/null || true)"
    case "$arch" in неизвестно|нет-файла|"") continue;; esac
    printf '%s' "$cand"
    return 0
  done < <(find "$1" -type f -name "$2" 2>/dev/null)
  return 1
}

fetch_one() {  # fetch_one РЕФЕРЕНС ШАБЛОН_ИМЕНИ — образ → бинарник в $DEST
  local ref="$1" pattern="$2" found name arch ver
  TMP="$(mktemp -d)"
  CTR=""
  say ""
  say "== $ref"
  say "  pull (платформа linux/$HARCH)…"
  podman pull --platform "linux/$HARCH" "$ref" >/dev/null
  # create, а не run: нужен корневой слой, а не процесс. `podman export` работает в rootless,
  # в отличие от `podman mount` и `podman cp`, которым на части конфигураций нужен root.
  CTR="$(podman create --platform "linux/$HARCH" "$ref")"
  podman export "$CTR" | tar -x -C "$TMP"

  if ! found="$(pick_elf "$TMP" "$pattern")"; then
    echo "  в образе нет ELF-файла по шаблону '$pattern' — что лежит в /bin:" >&2
    ls -l "$TMP/bin" 2>&1 | sed 's/^/    /' >&2
    cleanup
    return 1
  fi
  name="$(basename "$found")"
  arch="$(bin_arch "$found")"
  if [ "$arch" != "$HARCH" ]; then
    echo "  образ дал бинарник архитектуры $arch, а хост — $HARCH: тег или зеркало не те" >&2
    cleanup
    return 1
  fi

  mkdir -p "$DEST"
  cp "$found" "$DEST/$name"
  chmod 755 "$DEST/$name"
  ver="$("$DEST/$name" --version 2>&1 | head -1)"
  say "  $DEST/$name  [$arch]"
  say "    ${ver:0:100}"
  say "    sha256 $(sha256sum "$DEST/$name" | awk '{print $1}')"
  say "    размер $(du -h "$DEST/$name" | awk '{print $1}') — сверьте сумму с релизом, если берёте не из реестра"
  cleanup
}

say "хост: $(uname -m) → $HARCH, каталог назначения: $DEST"
if [ -n "$NODE_REF" ]; then fetch_one "$NODE_REF" 'node_exporter'; fi
if [ -n "$VM_REF" ];   then fetch_one "$VM_REF" 'vmagent*'; fi
if [ -n "$BB_REF" ];   then fetch_one "$BB_REF" 'blackbox_exporter'; fi

say ""
say "Дальше (install.sh найдёт бинарники в $DEST сам, аргументы про архивы не нужны):"
say "  bash scripts/install.sh --role monitoring-host --dry-run"
say "  bash scripts/install.sh --role monitoring-host"
