# binarch.sh — архитектура ELF-бинарника: чтобы сверять её с хостом, а не с памятью.
#
# Подключается из install.sh и 60-fetch-binaries.sh. Реализация одна на оба скрипта:
# две проверки, написанные отдельно, расходятся молча.
#
# Почему читаем заголовок файла, а не вывод `--version`. Строки вида «goarch: amd64»,
# из которой install.sh вытаскивал архитектуру до 2026-12-25, в выводе наших бинарников
# нет: node_exporter печатает «platform: linux/amd64», vmagent — «vmagent-<ver> linux-amd64».
# sed не находил ничего, переменная оставалась пустой, и проверка архитектуры проходила
# молча для сборки любой архитектуры — то есть не работала вовсе.
#
# e_machine — два байта со смещения 18, little-endian для всех интересующих нас целей.
# Берём младший байт: у x86-64 (0x3e), aarch64 (0xb7), ARM (0x28), i386 (0x03) и riscv64
# (0xf3) младшие байты различаются, а `od --endian` — расширение GNU, его может не быть.

bin_arch() {  # bin_arch ПУТЬ → amd64 | arm64 | arm | 386 | riscv64 | неизвестно
  local m
  [ -f "$1" ] || { printf 'нет-файла\n'; return 1; }
  m="$(od -An -j18 -N1 -t u1 "$1" 2>/dev/null | tr -d '[:space:]')"
  case "$m" in
    62)  printf 'amd64\n';;    # 0x3e EM_X86_64
    183) printf 'arm64\n';;    # 0xb7 EM_AARCH64
    40)  printf 'arm\n';;      # 0x28 EM_ARM
    3)   printf '386\n';;      # 0x03 EM_386
    243) printf 'riscv64\n';;  # 0xf3 EM_RISCV
    *)   printf 'неизвестно\n';;
  esac
}

host_arch() {  # архитектура хоста в той же записи, что возвращает bin_arch
  case "$(uname -m)" in
    x86_64)          printf 'amd64\n';;
    aarch64|arm64)   printf 'arm64\n';;
    armv7l|armv6l)   printf 'arm\n';;
    i386|i686)       printf '386\n';;
    riscv64)         printf 'riscv64\n';;
    *)               printf '%s\n' "$(uname -m)";;  # незнакомо — печатаем как есть
  esac
}
