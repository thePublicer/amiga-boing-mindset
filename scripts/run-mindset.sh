#!/usr/bin/env bash
# Run the Mindset port in the Mindset_Rust emulator, booting from its own disk.
#   MINDSET_EMU  emulator binary (default: ../Mindset_Rust/target/release/mindset)
#   MINDSET_ROM  system ROM, boot.rom or mindset2.rom (default: looked for below)
# Extra arguments go to the emulator, e.g. --composite or --mindset2.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"

"$REPO/scripts/build-mindset.sh"

EMU="${MINDSET_EMU:-$REPO/../Mindset_Rust/target/release/mindset}"
if [ ! -x "$EMU" ]; then
  echo "error: no emulator at $EMU (cargo build --release there, or set MINDSET_EMU)" >&2
  exit 1
fi
ROM="${MINDSET_ROM:-}"
if [ -z "$ROM" ]; then
  for f in "$REPO/../Mindset_Rust/roms/boot.rom" "$REPO/../Mindset_MiSTer/secret/boot.rom" \
           "$REPO/../mindset-c/mindset_examples/mindset_bios/boot.rom"; do
    if [ -f "$f" ]; then ROM="$f"; break; fi
  done
fi
[ -n "$ROM" ] || { echo "error: no Mindset boot.rom found; set MINDSET_ROM" >&2; exit 1; }

exec "$EMU" --bios "$ROM" --floppy-a "$REPO/build/mindset/boing.img" --scale 2 "$@"
