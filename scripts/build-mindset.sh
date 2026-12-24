#!/usr/bin/env bash
# Build the Mindset port: build/mindset/BOING.COM and a self-booting floppy
# image, build/mindset/boing.img. Needs yasm (or nasm) and python3.
set -euo pipefail
cd "$(dirname "$0")/.."

ASM="$(command -v yasm || command -v nasm || true)"
[ -n "$ASM" ] || { echo "error: yasm or nasm not found (brew install yasm)" >&2; exit 1; }

OUT=build/mindset
python3 mindset/mkassets.py "$OUT"
"$ASM" -f bin -I "$OUT/" -o "$OUT/BOING.COM" -l "$OUT/boing.lst" mindset/boing.asm
# yasm turns an out-of-range conditional jump into a 386 one even with "cpu 186".
if grep -E '^ *[0-9]+ +([0-9]+ )?[0-9A-F]{8} 0F8[0-9A-F]' "$OUT/boing.lst"; then
  echo "error: 386-only long conditional jump (see above)" >&2; exit 1
fi
"$ASM" -f bin -o "$OUT/boot.bin" mindset/boot.asm
python3 mindset/mkdisk.py "$OUT/boot.bin" "$OUT/BOING.COM" "$OUT/boing.img"
