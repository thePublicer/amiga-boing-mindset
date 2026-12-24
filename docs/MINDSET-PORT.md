# The Mindset port

`mindset/` holds a native port of this demo to the **Mindset** (Mindset Corp., 1984): an 80186 at 6 MHz, a graphics co-processor, 16 colours from 512 at 320 × 200, and a programmable sound processor. It is a port of the AMICUS program in `src/`, with the same physics, ball, room and colour cycling. The Amiga side is described in [ANIMATION-DETAILS.md](ANIMATION-DETAILS.md) and [BOING-ANALYSIS.md](BOING-ANALYSIS.md).

## Build and run

```sh
./scripts/build-mindset.sh     # needs yasm (or nasm) and python3; not vendor/
./scripts/run-mindset.sh       # Mindset_Rust emulator, and a Mindset boot.rom
```

`build/mindset/boing.img` is a 360 KB floppy that boots straight into the demo (about 3 seconds of set-up show the empty room first). `BOING.COM`, also on that disk, runs from the Mindset's MS-DOS; 256 KB of RAM is enough. **Space** pauses, **Esc** quits.

`./scripts/run-mindset.sh --stereo` fits the emulated machine with the Stereo Sound Module; the program finds it by itself.

`run-mindset.sh` looks for the emulator in `../Mindset_Rust` and the ROM next to it; set `MINDSET_EMU` and `MINDSET_ROM` otherwise.

| File | |
|---|---|
| `mindset/boing.asm` | the program |
| `mindset/boot.asm` | boot sector |
| `mindset/mkassets.py` | evaluates the maths of `src/globe.s` into a ball bitmap, resamples `boing.samples` |
| `mindset/mkdisk.py` | makes the floppy image |

## How it works

**Packed pixels, not bitplanes.** The Amiga is planar; the Mindset keeps each pixel's 4-bit colour number in one piece, two pixels to a byte with the left one in the high half:

| | Amiga (planar) | Mindset (packed) |
|---|---|---|
| One pixel | 1 bit in each of 5 bitplanes | 4 bits side by side |
| A 16-bit word | 1 bit each for 16 pixels | 4 complete pixels |
| A row of 320 | 40 bytes in each of 5 planes | 160 bytes in one block |

- There is one picture layer. The Amiga's room has a bitplane of its own that the hardware combines with the ball; here the program has to write the combined result.
- One 16-bit write sets four finished pixels instead of touching five planes, which helps the CPU to redraw the ball in every field.
- The ball can sit in four ways within a word, so each needs its own drawing code.

One planar idea survives in the colour numbers: grey is 0, shadow 1, wire 2 and shadowed wire 3, so bit 0 acts as a shadow plane. At start-up `OR 1111h` darkens the room four pixels at a time into a second copy, and the drawing code takes the shadowed pixels from there.

**18 colours in 16 registers.** The Amiga shows grey, shadow, wire, shadowed wire and 14 cycled stripes. That leaves 12 Mindset registers for the stripes. At any one phase only some neighbouring stripes differ, so there are two versions of the ball that merge different neighbours: one is right for phases 0–3 and 7–10, the other for 4–6 and 11–13. The spin is still colour cycling, one step per field, and all 28 phase/direction combinations show exactly the Amiga's stripes, pink glint included.

**No scrolling, so redraw.** The Amiga moves the ball by scrolling a playfield. The Mindset cannot, and has only one frame buffer in 16 colours. At start-up the program turns the ball into drawing code, one routine for each of the four pixel positions within a word. A routine writes the ball, its shadow and a margin of clean room, each pixel once with its final value: nothing is erased, so nothing flickers. A fifth routine, for the ball at the right wall, stays off the end of the row.

The CPU does this rather than the co-processor. Three overlapping blits (room, shadow, ball) come to about 94,000 of a field's 100,000 clocks by the emulator's timing, and would flicker. The co-processor draws the room's grid.

**Racing the beam.** The display interrupt is set 24 rows above the ball's last row, and moves with it. The redraw starts at the top of the ball, far behind the beam and slower than it, and finishes before the beam returns. The 24 rows also give the palette call time before the vertical blank when the ball is at the bottom.

**Sound.** The sound processor's "see-through" mode passes bytes to its DAC. 80186 timer 1 sends about 7,000 a second, which suits an output filter that ends near 3.5 kHz. Pitch and volume of the two impacts are applied when the samples are built.

**Stereo.** The optional Stereo Sound Module is a second sound processor on the right channel. The program looks for its ID (13h) in the BIOS's module table (GET MODULE ID TABLE, INT EEh AH=20h), so it may be in any slot. If it is there, the program pans as the Amiga does (ANIMATION-DETAILS §7): the near speaker plays the sample as it is, the far one plays it quieter and up to 10 ms later. The interrupt reads the sample a second time, further back, and scales it through a table made at start-up. The Amiga's wrapped balance is kept, so a floor bounce at the far left is heard from the right. Without the module, the mono interrupt routine is used.

## Differences from the Amiga

- **Mono without the Stereo Sound Module.**
- **60 Hz.** One step per field, like an NTSC Amiga: 20 % faster than the PAL recording in ANIMATION-DETAILS.
- **Colours** are the nearest of the Mindset's 3-bit levels: the background is `B6B6B6` instead of `AAAAAA`.
- The room is drawn 1:1; pixel shape depends on the monitor.

**Direction.** `_x` goes into `RxOffset`, which moves the *window*, so the ball is at **160 − x**: it sets off to the left and ranges over 56…240. `docs/hero.gif` shows the same.

## Verification

Checked in the Mindset_Rust emulator, not on a real Mindset. A test program built on its library compared every displayed field with an independent model of the Amiga program (the bitmap from `mkassets.py`, the physics and the palette rule), over thousands of fields: booted on the M1001 and the Mindset II, each with and without the stereo module, and under MS-DOS on a 256 KB M1001. All 64,000 pixels matched in every field, with no field missed; the CPU was idle for at least 23 % of each, or 13 % with the module. The model itself was compared with the FS-UAE capture `docs/hero.gif`: about 0.5 % of pixels differ, in a scaled and palette-reduced GIF.

The stereo sound was recorded over 177 impacts and compared with the arithmetic of `_Boing`: the correct side leads every time, the delay is within 0.1 ms and the far side's level within 1 % of full. The emulator has the module in slot 0 only, and that it is the right channel is the emulator's word; the Developer's Guide does not say.

The emulator's bus and co-processor timing are partly estimates (its `docs/ACCURACY.md`). A slower real machine would first show tearing on the ball, then drop to half speed.

## Pitfalls

- **Never write past byte 31,999 of the frame buffer.** The BIOS keeps the co-processor's mailbox and command packets in the last 768 bytes; clearing them hangs the next graphics call.
- `GCP WAIT` (INT EFh AH=18h) hung here; poll `GET GCP STATUS` (AH=24h, BL bit 0) instead.
- The BIOS does not pass the boot drive in DL, and its disk table assumes 8 sectors per track.
- `BLT POLYLINE` rounds slanted lines differently from the Amiga; `draw_rays` steps them itself.
- yasm turns an out-of-range conditional jump into a 386 instruction despite `cpu 186`. The build script checks for it.
- Timer 1's vector is 12h, which is also the BIOS memory-size call; it is restored on exit.
