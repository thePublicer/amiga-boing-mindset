; =============================================================================
; BOING for the Mindset (1984, 80186 at 6 MHz)
;
; A port of the AMICUS Disk 9 Boing demo in ../src. The physics, the ball
; picture, the room and the colour cycling are the Amiga program's; how they
; reach the screen is not, because the two machines differ:
;
;   Amiga                                Mindset
;   scrolls a bitplane playfield         redraws the ball every field
;   32 colour registers (18 colours)     16 colour registers (see PALETTE)
;   Paula plays the sample by DMA        a timer interrupt feeds the sound
;                                        processor's "see-through" DAC mode
;
; Build with scripts/build-mindset.sh (yasm). docs/MINDSET-PORT.md explains
; the design. One .COM file serves both DOS and the self-booting disk.
;
; Keys: Space pauses, Esc quits.
; =============================================================================
        cpu 186
        bits 16
        org 100h

%include "assets.inc"

MARGIN      equ 4               ; the ball moves at most 4 rows per field
ROWS        equ BALL_H + 2*MARGIN
BALL_STRIDE equ BALL_W / 2
PITCH       equ 160             ; bytes per screen row, 320 x 4 bpp
SCREEN_SIZE equ 200*PITCH
SHADOWED    equ SCREEN_SIZE     ; offset of the shadowed room in room_seg
VARIANTS    equ 5               ; drawing routines: 4 pixel shifts + 1
CODE_SLOT   equ 6*1024          ; per generated drawing routine (they take 5.3 KB)
STACK_SIZE  equ 1024
LEAD        equ 24              ; rows from the display interrupt to the ball's end

DAC         equ 82A2h           ; sound processor, see-through mode
STEREO_ID   equ 13h             ; module ID of the Stereo Sound Module
VOL_MIN     equ 25              ; quietest far-side floor volume, of 63
VOLUMES     equ 63 - VOL_MIN + 2 ; volume tables: 25-63 of 63, and the wall's
WALL_FAR    equ 18              ; far-side wall volume, of 40 (see pan)
WALL_DELAY  equ 68              ; ... and delay: 204 Amiga samples, 3 to 1 here
PCM_PAD     equ 80              ; silence around the samples, > longest delay
T1_COUNT    equ 0FF58h          ; 80186 timer 1
T1_MAXA     equ 0FF5Ah
T1_CON      equ 0FF5Eh
EOI         equ 0FF22h
TIMER_EOI   equ 8               ; all three timers share this EOI type
T1_VECTOR   equ 12h*4           ; also BIOS INT 12h: restored on exit

; Colour registers. The shadow is bit 0, so shadowing the room is OR 1111h.
C_BACK      equ 0
C_SHADOW    equ 1
C_WIRE      equ 2
C_WIRE_SH   equ 3
C_BALL      equ 4               ; 4-15: the cycled stripes

; Palette words: IRGB for a monitor in bits 15-12, BBBGGGRRR for TV/RGB.
P_WHITE     equ 0F000h | 777q
P_RED       equ 0C000h | 007q
P_PINK      equ 0F000h | 667q   ; $0FDD, the glint on the leading stripe

start:
        cld
        mov     ax, cs
        mov     ds, ax
        ; ---- memory: carve up what follows this program
        mov     ax, cs
        add     ax, (prog_end - start + 100h + 15) / 16
        mov     [room_seg], ax
        add     ax, 2*SCREEN_SIZE/16
        mov     [ball_seg], ax
        add     ax, (8*BALL_SLOT + STACK_SIZE + 15) / 16
        mov     [code_seg], ax
        add     ax, VARIANTS*CODE_SLOT/16
        cmp     ax, [2]                 ; PSP: first segment past our memory
        jbe     .enough
        mov     si, msg_memory
        call    print
        jmp     exit
.enough:
        ; The stack shares the ball segment so that [bp+n] reads ball data.
        mov     ax, [ball_seg]
        cli
        mov     ss, ax
        mov     sp, 8*BALL_SLOT + STACK_SIZE
        sti

        call    init_screen
        call    find_spans
        call    generate
        call    init_sound
        call    init_vsync

; -----------------------------------------------------------------------------
; Main loop: one step per video field, as on the Amiga. The display interrupt
; is set near the ball's last row, so the redraw follows the beam down the old
; ball and has until the beam comes round to it again. The
; palette call takes effect in the vertical blank in between. Nothing tears.
; -----------------------------------------------------------------------------
main_loop:
.wait:  hlt
        cmp     byte [fields], 0
        je      .wait
        mov     byte [fields], 0
        mov     ah, 1
        int     16h                     ; key waiting?
        jz      .no_key
        mov     ah, 0
        int     16h
        cmp     al, 27
        je      quit
        cmp     al, ' '
        jne     .no_key
        xor     byte [paused], 1
.no_key:
        cmp     byte [paused], 0
        jne     .wait
        call    spin
        call    physics
        call    set_stripes
        call    draw_ball
        call    impact_sound
        call    set_line
        jmp     main_loop

quit:
        call    stop_sound
        xor     bx, bx
        mov     es, bx
        mov     ah, 0Fh                 ; SET DISPLAY INT ADDRESS: none
        int     0EFh
        mov     ax, 0003h
        int     10h                     ; text mode
exit:
        cmp     word [0], 20CDh         ; a PSP starts with INT 20h
        jne     .booted
        mov     ax, 4C00h
        int     21h
.booted:
        int     19h                     ; started from the boot disk

print:  lodsb
        test    al, al
        jz      .done
        mov     ah, 0Eh
        mov     bx, 7
        int     10h
        jmp     print
.done:  ret

; =============================================================================
; Motion - .palette_step and .physics_y/.physics_x in src/main.s
; =============================================================================
; Stripe phase: one step per field, direction from the old X velocity.
spin:
        mov     ax, [phase]
        cmp     word [vx], 0
        jge     .down
        inc     ax
        cmp     ax, 14
        jb      .store
        xor     ax, ax
        jmp     .store
.down:  dec     ax
        jns     .store
        mov     ax, 13
.store: mov     [phase], ax
        mov     ax, [vx]
        mov     [spin_vx], ax           ; the glint uses the same velocity
        ret

; The Amiga keeps Y in floating point but only ever adds whole numbers to it.
; Its floor damping divides by zero-initialised _dampy, which comes out as no
; damping at all: the ball bounces for ever.
physics:
        mov     word [impact], 0
        mov     ax, [vy]
        cwd
        mov     cx, 10
        idiv    cx                      ; truncates, like ldivt
        add     ax, [y]
        cmp     ax, 0
        jg      .below_top
        neg     ax
        neg     word [vy]
.below_top:
        cmp     ax, 96
        jle     .store_y
        mov     word [impact], 1
        neg     ax
        add     ax, 192
        neg     word [vy]
        js      .store_y
        mov     word [vy], 0            ; never reached in practice
        mov     ax, 1
.store_y:
        mov     [y], ax

        mov     ax, [x]
        add     ax, [vx]
        cmp     ax, -80
        jge     .not_left
        neg     ax
        sub     ax, 160
        jmp     .wall
.not_left:
        cmp     ax, 104
        jle     .store_x
        neg     ax
        add     ax, 208
.wall:  mov     word [impact], 2        ; vx tells which wall
        neg     word [vx]
.store_x:
        mov     [x], ax
        inc     word [vy]               ; gravity, last
        ret

; =============================================================================
; PALETTE
;
; The Amiga demo shows 18 colours: grey, shadow, wire, shadowed wire and 14
; cycled stripes. The Mindset has 16 registers, which leaves 12 for stripes.
; At any one phase only a few of the 14 stripes need to be told apart, so the
; ball exists in two versions that merge neighbouring stripes: version 0 is
; right for phases 0-3 and 7-10, version 1 for 4-6 and 11-13. Every one of the
; 28 phase/direction combinations comes out exactly as on the Amiga.
; =============================================================================
set_stripes:
        mov     ax, [phase]
        mov     bx, ax
        cmp     ax, 7
        jb      .half
        sub     ax, 7
.half:  mov     si, stripes0
        mov     word [version], 0
        cmp     ax, 4
        jb      .version
        mov     si, stripes1
        mov     word [version], 1
.version:
        xor     dh, dh                  ; DH = stripe with the glint:
        cmp     word [spin_vx], 0       ; the first white one or the last
        jge     .glint
        mov     dh, 6
.glint: push    ds
        pop     es
        mov     di, stripe_pal
        mov     cx, 12
.next:  lodsb                           ; a stripe this register stands for
        sub     al, bl
        jns     .phase_ok
        add     al, 14
.phase_ok:
        mov     dl, al
        mov     ax, P_PINK
        cmp     dl, dh
        je      .put
        mov     ax, P_WHITE
        cmp     dl, 7
        jb      .put
        mov     ax, P_RED
.put:   stosw
        loop    .next
        mov     bx, stripe_pal
        mov     cx, 12
        mov     dx, C_BALL
        mov     ax, 0A00h + C_BACK      ; SET PALETTE, border = background
        int     0EFh
        ret

; =============================================================================
; Drawing the ball
;
; The generated code writes every pixel of the ball, its shadow and the strip
; of room around them exactly once, with its final value. There is no erase
; step and so no flicker, though 16-colour mode has only one frame buffer.
; =============================================================================
draw_ball:
        ; The Amiga puts _x in RxOffset, so the ball sits at 160 - x.
        mov     ax, BALL_X0
        sub     ax, [x]
        mov     si, ax
        and     si, 3
        cmp     ax, 320 - 136           ; shadow touching the right edge?
        jne     .inside
        mov     si, 4                   ; the routine that stays on the row
.inside:
        shl     si, 1                   ; SI = routine * 2
        sar     ax, 2
        shl     ax, 1
        mov     di, ax
        mov     ax, [y]
        add     ax, BALL_Y0 - MARGIN    ; AX = first screen row
        mov     bx, 200
        sub     bx, ax                  ; BX = rows left on the screen
        imul    ax, ax, PITCH
        add     di, ax

        mov     ax, [code_start + si]
        mov     [draw_ptr], ax
        mov     ax, [code_seg]
        mov     [draw_ptr + 2], ax
        ; Clip at the bottom: put a RETF where the first hidden row starts.
        mov     word [clip_at], 0
        cmp     bx, ROWS
        jae     .no_clip
        shl     bx, 1
        imul    ax, si, ROWS            ; SI is already routine * 2
        add     bx, ax
        mov     bx, [row_start + bx]
        mov     [clip_at], bx
        mov     es, [code_seg]
        mov     byte [es:bx], 0CBh
.no_clip:
        mov     bp, [ball_start + si]
        cmp     word [version], 0
        je      .have_ball
        add     bp, BALL_SLOT
.have_ball:
        mov     es, [screen_seg]
        mov     dx, [ball_seg]
        mov     bx, [room_seg]
        xor     cx, cx
        push    ds
        mov     ds, bx
        call    far [cs:draw_ptr]
        pop     ds
        mov     bx, [clip_at]
        test    bx, bx
        jz      .done
        mov     es, [code_seg]
        mov     byte [es:bx], 81h       ; the ADD DI that was there
.done:  ret

; =============================================================================
; Set-up: turn ball.bin into drawing code
; =============================================================================
; First and last used pixel of each picture row, then the range each row must
; repaint: everything the ball can have covered one field ago.
find_spans:
        push    ds
        pop     es
        mov     di, span_lo             ; empty rows: lo = 7FFFh, hi = -7FFFh
        mov     cx, SPAN_ROWS
        mov     ax, 7FFFh
        rep     stosw
        mov     di, span_hi
        mov     cx, SPAN_ROWS
        mov     ax, -7FFFh
        rep     stosw
        mov     si, ball_bits
        mov     di, 2*(2*MARGIN)
        mov     dx, BALL_H
.row:   xor     bx, bx                  ; BX = pixel
.byte:  lodsb
        test    al, 0F0h
        jz      .right
        call    .extend
.right: inc     bx
        test    al, 0Fh
        jz      .next
        call    .extend
.next:  inc     bx
        cmp     bx, BALL_W
        jb      .byte
        add     di, 2
        dec     dx
        jnz     .row

        xor     di, di                  ; widen
.wrow:  mov     ax, 7FFFh
        mov     bx, -7FFFh
        mov     si, di
        mov     cx, 2*MARGIN + 1
.near:  cmp     ax, [span_lo + si]
        jle     .lo_ok
        mov     ax, [span_lo + si]
.lo_ok: cmp     bx, [span_hi + si]
        jge     .hi_ok
        mov     bx, [span_hi + si]
.hi_ok: add     si, 2
        loop    .near
        dec     ax                      ; one pixel per field sideways
        inc     bx
        mov     [paint_lo + di], ax
        mov     [paint_hi + di], bx
        add     di, 2
        cmp     di, 2*ROWS
        jb      .wrow
        ret
.extend:
        cmp     bx, [span_lo + di]
        jge     .not_lo
        mov     [span_lo + di], bx
.not_lo:
        cmp     bx, [span_hi + di]
        jle     .not_hi
        mov     [span_hi + di], bx
.not_hi:
        ret

; Generate one routine per pixel shift (a word holds 4 pixels), and a fifth for
; the ball at the right wall. That one (shift 0) paints nothing to the right of
; the shadow: it would be off the row, and on row 199 off the frame buffer.
; Registers in them:
;   ES:DI  screen            DS=BX  room (+SHADOWED: the same in shadow)
;   DX     ball segment      SS:BP  ball words of the chosen version
;   CX     0 between runs
; Each row is a list of runs: room, shadow, ball, or single mixed words.
T_ROOM      equ 0
T_SHADOW    equ 1
T_BALL      equ 2
T_NONE      equ 0FFh

generate:
        mov     word [g_routine], 0
.routine:
        mov     bx, [g_routine]
        mov     ax, bx
        and     ax, 3
        mov     [g_shift], ax
        imul    ax, ax, 2*BALL_SLOT
        mov     [g_base], ax
        mov     word [g_ball], 0
        shl     bx, 1
        mov     [ball_start + bx], ax
        mov     ax, [g_routine]
        imul    ax, ax, CODE_SLOT
        mov     [code_start + bx], ax
        mov     di, ax                  ; ES:DI = code being written
        mov     word [g_x], 0           ; where the routine's DI will be
        mov     word [g_row], 0
.row:   mov     es, [code_seg]
        mov     ax, [g_routine]         ; row_start[routine][row] = DI
        imul    ax, ax, ROWS
        add     ax, [g_row]
        mov     bx, ax
        shl     bx, 1
        mov     [row_start + bx], di
        mov     bx, [g_row]
        shl     bx, 1
        mov     ax, [paint_lo + bx]
        add     ax, [g_shift]
        sar     ax, 2
        mov     [g_word], ax
        mov     cx, [paint_hi + bx]
        cmp     word [g_routine], 4
        jne     .to_margin
        cmp     cx, 135
        jle     .to_margin
        mov     cx, 135
.to_margin:
        add     cx, [g_shift]
        sar     cx, 2
        mov     [g_last], cx
        shl     ax, 1                   ; add di, <to the row's first word>
        sub     ax, [g_x]
        mov     word [es:di], 0C781h
        mov     [es:di + 2], ax
        add     di, 4
        mov     ax, [g_last]            ; g_x = 2*(last+1) - PITCH
        inc     ax
        shl     ax, 1
        sub     ax, PITCH
        mov     [g_x], ax
        mov     byte [g_type], T_NONE
        mov     word [g_run], 0
        call    unpack_row
.word:  call    read_word
        call    emit_word
        inc     word [g_word]
        mov     ax, [g_word]
        cmp     ax, [g_last]
        jle     .word
        call    flush_run
        inc     word [g_row]
        cmp     word [g_row], ROWS
        jae     .rows_done
        jmp     .row
.rows_done:
        mov     byte [es:di], 0CBh      ; retf
        inc     di
        inc     word [g_routine]
        cmp     word [g_routine], VARIANTS
        jae     .all_done
        jmp     .routine
.all_done:
        ret

; Unpack picture row g_row - MARGIN into row_pixels, one byte per pixel, with
; clear pixels on both sides for the parts of words that stick out.
SIDE        equ 8
unpack_row:
        push    es
        push    di
        push    ds
        pop     es
        mov     di, row_pixels
        xor     ax, ax
        mov     cx, (BALL_W + 2*SIDE)/2
        rep     stosw
        mov     ax, [g_row]
        sub     ax, MARGIN
        cmp     ax, BALL_H              ; unsigned: above the picture too
        jae     .done
        imul    si, ax, BALL_STRIDE
        add     si, ball_bits
        mov     di, row_pixels + SIDE
        mov     cx, BALL_STRIDE
.byte:  lodsb
        mov     ah, al
        shr     al, 4
        and     ah, 0Fh
        stosw
        loop    .byte
.done:  pop     di
        pop     es
        ret

; Look at the 4 pixels of word g_word. Sets w_shadow (1 in shadow pixels),
; w_keep (F where the room shows) and w_ball0/w_ball1, in memory byte order.
read_word:
        mov     si, [g_word]
        shl     si, 2
        sub     si, [g_shift]
        add     si, row_pixels + SIDE
        mov     ax, [si]                ; quick ways out: all clear, all shadow
        cmp     ax, [si + 2]
        jne     .mixed
        cmp     ax, 0101h
        ja      .mixed
        cmp     al, ah
        jne     .mixed
        mov     ah, al                  ; 0000 or 1111h
        shl     ah, 4
        or      al, ah
        mov     ah, al
        mov     [w_shadow], ax
        mov     word [w_keep], 0FFFFh
        ret
.mixed: push    di
        xor     cx, cx                  ; CX shadow, DX keep, DI/BP balls
        xor     dx, dx
        xor     di, di
        xor     bp, bp
%macro read_pixel 0
        shl     cx, 4
        shl     dx, 4
        shl     di, 4
        shl     bp, 4
        lodsb
        mov     bl, al
        xor     bh, bh
        cmp     al, 2
        jae     %%ball
        or      cl, al
        or      dl, 0Fh
        jmp     %%next
%%ball: mov     al, [remap0 + bx - 2]
        xor     ah, ah
        or      di, ax
        mov     al, [remap1 + bx - 2]
        or      bp, ax
%%next:
%endmacro
        read_pixel
        read_pixel
        read_pixel
        read_pixel
        xchg    cl, ch
        xchg    dl, dh
        mov     [w_shadow], cx
        mov     [w_keep], dx
        mov     ax, di
        xchg    al, ah
        mov     [w_ball0], ax
        mov     ax, bp
        xchg    al, ah
        mov     [w_ball1], ax
        pop     di
        ret

; Add the word to the current run, or write out a mixed word.
emit_word:
        mov     ax, [w_keep]
        mov     cl, T_BALL
        test    ax, ax
        jz      .plain
        cmp     ax, 0FFFFh
        jne     .mixed
        mov     cl, T_ROOM
        cmp     word [w_shadow], 0
        je      .plain
        mov     cl, T_SHADOW
        cmp     word [w_shadow], 1111h
        jne     .mixed
.plain: cmp     cl, [g_type]
        je      .same
        push    cx
        call    flush_run
        pop     cx
        mov     [g_type], cl
        mov     ax, [g_ball]
        mov     [g_from], ax
.same:  inc     word [g_run]
        cmp     cl, T_BALL
        je      store_ball
        ret
.mixed: call    flush_run
        mov     word [es:di], 058Bh     ; mov ax, [di]
        add     di, 2
        mov     ax, [w_shadow]
        test    ax, ax
        jz      .no_shadow
        mov     byte [es:di], 0Dh       ; or ax, <shadow>
        mov     [es:di + 1], ax
        add     di, 3
.no_shadow:
        mov     ax, [w_keep]
        cmp     ax, 0FFFFh
        je      .no_ball
        mov     byte [es:di], 25h       ; and ax, <keep>
        mov     [es:di + 1], ax
        mov     word [es:di + 3], 860Bh ; or ax, [bp + <ball>]
        mov     ax, [g_ball]
        mov     [es:di + 5], ax
        add     di, 7
        call    store_ball
.no_ball:
        mov     byte [es:di], 0ABh      ; stosw
        inc     di
        ret

store_ball:                             ; append to both versions' data
        push    ds
        mov     bx, [g_base]
        add     bx, [g_ball]
        mov     ax, [w_ball0]
        mov     cx, [w_ball1]
        mov     ds, [ball_seg]
        mov     [bx], ax
        mov     [bx + BALL_SLOT], cx
        pop     ds
        add     word [g_ball], 2
        ret

flush_run:
        mov     cx, [g_run]
        jcxz    .none
        cmp     byte [g_type], T_SHADOW
        jb      .room
        je      .shadow
        mov     word [es:di], 0DA8Eh    ; mov ds, dx
        mov     word [es:di + 2], 0B68Dh ; lea si, [bp + <ball>]
        mov     ax, [g_from]
        mov     [es:di + 4], ax
        add     di, 6
        call    .copy
        mov     word [es:di], 0DB8Eh    ; mov ds, bx
        add     di, 2
        jmp     .none
.room:  mov     word [es:di], 0F78Bh    ; mov si, di
        add     di, 2
        call    .copy
        jmp     .none
.shadow:
        mov     word [es:di], 0B58Dh    ; lea si, [di + SHADOWED]
        mov     word [es:di + 2], SHADOWED
        add     di, 4
        call    .copy
.none:  mov     word [g_run], 0
        mov     byte [g_type], T_NONE
        ret
.copy:  cmp     cx, 1
        je      .single
        mov     byte [es:di], 0B1h      ; mov cl, <words>
        mov     [es:di + 1], cl
        mov     byte [es:di + 2], 0F3h  ; rep
        add     di, 3
.single:
        mov     byte [es:di], 0A5h      ; movsw
        inc     di
        ret

; =============================================================================
; Set-up: screen and room
; =============================================================================
init_screen:
        mov     ax, 0002h               ; SET SCREEN MODE: 320 x 200 x 16
        int     0EFh
        mov     ah, 0Eh                 ; GET BUFFER INFO
        int     0EFh
        mov     [screen_seg], bx
        push    ds
        pop     es
        mov     bx, first_pal
        mov     cx, 16
        xor     dx, dx
        mov     ax, 0A00h + C_BACK
        int     0EFh
        ; Stop at SCREEN_SIZE: the BIOS keeps the co-processor's mailbox and
        ; command packets in the last 768 bytes of the frame buffer memory.
        mov     es, [screen_seg]
        xor     di, di
        xor     ax, ax
        mov     cx, SCREEN_SIZE/2
        rep     stosw
        xor     si, si                  ; SET CLIP RECTANGLE: the screen
        mov     di, 319
        xor     cx, cx
        mov     dx, 199
        mov     ah, 14h
        int     0EFh
        xor     bx, bx                  ; SET TRANSFER MODE: opaque, replace
        mov     ah, 02h
        int     0EFh
        push    ds
        pop     es
        mov     ax, 0D00h               ; BLT POLYLINE: the co-processor
        mov     bx, room_lines          ; draws the room
        mov     cx, (room_lines_end - room_lines) / 4
        mov     dx, C_WIRE*256 + 1      ; paired end points
        xor     si, si
        xor     di, di
        int     0EFh
.drawing:
        mov     ah, 24h                 ; GET GCP STATUS
        int     0EFh
        test    bl, 1                   ; idle?
        jz      .drawing
        call    draw_rays

        ; Keep a clean copy of the room, and one with the shadow bit set.
        push    ds
        mov     es, [room_seg]
        mov     ds, [screen_seg]
        xor     si, si
        xor     di, di
        mov     cx, SCREEN_SIZE/2
        rep     movsw
        push    es
        pop     ds
        xor     si, si
        mov     cx, SCREEN_SIZE/2
.shade: lodsw
        or      ax, 1111h
        stosw
        loop    .shade
        pop     ds
        ret

; The receding floor lines, from (i, 192) towards (160 + (i-160)*5/4, 215) as
; far as the screen goes. BLT POLYLINE rounds these differently from the
; Amiga, by one pixel here and there, so step them here.
draw_rays:
        mov     es, [screen_seg]
        mov     si, 48
.ray:   push    si
        mov     cx, si                  ; CX = dx, BP = x direction, DY = 23
        mov     bp, 1
        sub     cx, 160
        jns     .right
        neg     bp
        neg     cx
.right: sar     cx, 2
        mov     bx, cx
        sub     bx, 23                  ; BX = error term, dx - dy
        mov     di, 192*PITCH
.pixel: push    di
        mov     dx, si
        shr     dx, 1
        mov     ax, C_WIRE << 4 | 0F00h ; left pixel: OR value, AND mask
        jnc     .plot
        mov     ax, C_WIRE | 0F000h
.plot:  add     di, dx
        and     [es:di], ah
        or      [es:di], al
        pop     di
        mov     dx, bx
        shl     dx, 1
        cmp     dx, -23
        jle     .same_x
        sub     bx, 23
        add     si, bp
.same_x:
        cmp     dx, cx
        jge     .pixel
        add     bx, cx
        add     di, PITCH
        cmp     di, SCREEN_SIZE
        jb      .pixel
        pop     si
        add     si, 16
        cmp     si, 300
        jb      .ray
        ret

; =============================================================================
; Field interrupt
; =============================================================================
; Ask for the next interrupt LEAD rows before the last one the ball routines
; painted. The redraw starts at the ball's top, far behind the beam, and is
; slower than it. With the ball at the bottom, LEAD is the time SET PALETTE has
; before the vertical blank; without it the stripes were sometimes a field late.
; The beam is above that row by now, so this cannot fire twice in one field.
set_line:
        mov     ax, [y]
        add     ax, BALL_Y0 - MARGIN + ROWS - 1
        cmp     ax, 199
        jbe     .visible
        mov     ax, 199
.visible:
        sub     ax, LEAD
        mov     ah, 07h                 ; SET DISPLAY INTERRUPT, no marker
        xor     bx, bx
        int     0EEh
        ret

init_vsync:
        call    set_line
        push    ds
        pop     es
        mov     bx, field_int
        mov     ah, 0Fh                 ; SET DISPLAY INT ADDRESS
        int     0EFh
        ret

field_int:                              ; far-called by the BIOS
        inc     byte [cs:fields]
        retf

; =============================================================================
; Sound
;
; In mode 4 the sound processor copies whatever is written to its command
; port to the DAC. Timer 1 writes one sample per interrupt, about 7 kHz: the
; output filter passes little above 3.5 kHz. mkassets.py has already applied
; the pitches and volumes of the Amiga's two sounds. A new impact cuts off
; the old sound.
; =============================================================================
init_sound:
        call    find_stereo
        mov     al, [csps]
        mov     ah, 24h                 ; SET SOUND MODE
        mov     bl, 8                   ; mode 4, see-through
        int     0EEh
        call    rest_dacs
        xor     ax, ax
        mov     es, ax
        cli
        mov     ax, [es:T1_VECTOR]
        mov     [old_t1], ax
        mov     ax, [es:T1_VECTOR + 2]
        mov     [old_t1 + 2], ax
        mov     bx, sample_int
        cmp     word [stereo_dac], 0
        je      .mono
        mov     bx, stereo_int
.mono:  mov     [es:T1_VECTOR], bx
        mov     [es:T1_VECTOR + 2], cs
        sti
        ret

impact_sound:
        mov     ax, [impact]
        test    ax, ax
        jz      .none
        mov     si, floor_pcm
        mov     di, floor_end
        mov     bx, FLOOR_COUNT
        dec     ax
        jz      .play
        mov     si, wall_pcm
        mov     di, wall_end
        mov     bx, WALL_COUNT
.play:  cmp     word [stereo_dac], 0
        je      .mono
        call    pan
.mono:  cli
        mov     [sample_int.ptr], si
        mov     [sample_int.end], di
        mov     [stereo_int.ptr], si
        mov     [stereo_int.end], di
        cmp     word [stereo_dac], 0
        je      .start
        mov     [stereo_int.near], cx
        mov     [stereo_int.far], dx
        mov     [stereo_int.delay], bp
        mov     [stereo_int.volume], ah
.start:
        mov     dx, T1_MAXA
        mov     ax, bx
        out     dx, ax
        mov     dx, T1_COUNT
        xor     ax, ax
        out     dx, ax
        mov     dx, T1_CON
        mov     ax, 0E001h              ; enable, interrupt, continuous
        out     dx, ax
        sti
.none:  ret

stop_sound:
        mov     dx, T1_CON
        mov     ax, 4000h
        out     dx, ax
        call    rest_dacs
        xor     ax, ax
        mov     es, ax
        cli
        mov     ax, [old_t1]
        mov     [es:T1_VECTOR], ax
        mov     ax, [old_t1 + 2]
        mov     [es:T1_VECTOR + 2], ax
        sti
        mov     al, [csps]
        mov     ah, 24h
        mov     bl, 1                   ; mode 1, as the BIOS leaves it
        int     0EEh
        ret

; Both DACs to their mid level.
rest_dacs:
        mov     al, 80h
        mov     dx, DAC
        out     dx, al
        mov     dx, [stereo_dac]
        test    dx, dx
        jz      .none
        out     dx, al
.none:  ret

; Look for the optional Stereo Sound Module: a second sound processor, on the
; right channel, in any of the module slots. If it is there, set stereo_dac
; and make the volume tables: VOLUMES pages of 256 bytes, sample -> sample.
find_stereo:
        mov     ah, 20h                 ; GET MODULE ID TABLE
        int     0EEh                    ; -> es:bx, cx entries, dx slot 0 port
        push    cs
        pop     ds
        jcxz    .none
.slot:  mov     al, [es:bx]
        and     al, 7Fh                 ; bit 7: wake-up line
        cmp     al, STEREO_ID
        je      .found
        inc     bx
        add     dx, 40h
        loop    .slot
.none:  ret
.found: add     dx, 2                   ; its DAC, like DAC for the on-board one
        mov     [stereo_dac], dx
        mov     byte [csps], 3
        push    cs
        pop     es
        mov     di, volumes + 255
        and     di, 0FF00h              ; page-aligned for stereo_int
        mov     ax, di
        mov     [volume_page], ah
        mov     bx, VOL_MIN
        mov     cx, 63
.table: call    .scale
        inc     bx
        cmp     bx, 63
        jbe     .table
        mov     bx, WALL_FAR
        mov     cx, 40
.scale: mov     si, -128                ; 128 + sample * bx / cx
.entry: mov     ax, si
        imul    bx
        idiv    cx
        add     al, 128
        stosb
        inc     si
        cmp     si, 128
        jl      .entry
        ret

; The Amiga's panning (_Boing in anim.s). The near speaker plays the sample as
; it is. The far one plays it quieter, and up to 10 ms later:
;     volume * (54613 - |balance|) / 54613,  |balance| / 32768 * 10 ms
; Balance is +-30000 for the walls and -384 * _x for the floor, positive to the
; right. _Boing uses its low word only, so it wraps for _x > 85: a floor bounce
; at the far left is heard from the right. Kept, by the 16-bit multiplication.
; In:  si, di sample; bx timer count
; Out: cx near port, dx far port, bp minus the delay, ah volume table page,
;      di later by the delay; bx, si kept
pan:
        push    bx
        cmp     word [impact], 1
        je      .floor
        mov     bp, WALL_DELAY
        mov     bh, 63 - VOL_MIN + 1
        mov     ax, [vx]                ; bounced to +1 at _x = -80, on the right
        jmp     .side
.floor: imul    cx, [x], -384
        push    cx
        test    cx, cx
        jns     .positive
        neg     cx
.positive:
        mov     ax, 140                 ; 10 * 3580 / period 255, as _Boing
        mul     cx                      ; dx:ax >> 15 Amiga samples, two to one
        mov     bp, dx                  ; of ours
        mov     ax, 54613
        sub     ax, cx
        mov     cx, 63
        mul     cx
        mov     cx, 54613
        div     cx
        sub     al, VOL_MIN
        mov     bh, al
        pop     ax
.side:  add     bh, [volume_page]
        add     di, bp
        neg     bp
        mov     cx, [stereo_dac]
        mov     dx, DAC
        test    ax, ax
        jns     .right
        xchg    cx, dx
.right: mov     ah, bh
        pop     bx
        ret

; Runs 7000 times a second, so it patches its own operands.
sample_int:
        push    ax
        push    dx
        db      2Eh, 0A0h               ; mov al, [cs:<ptr>]
.ptr:   dw      0
        mov     dx, DAC
        out     dx, al
        mov     ax, [cs:.ptr]
        inc     ax
        mov     [cs:.ptr], ax
        db      3Dh                     ; cmp ax, <end>
.end:   dw      0
        jb      .more
        mov     dx, T1_CON
        mov     ax, 4000h               ; stop the timer
        out     dx, ax
.more:  mov     dx, EOI
        mov     ax, TIMER_EOI
        out     dx, ax
        pop     dx
        pop     ax
        iret

; The same with the Stereo Sound Module.
stereo_int:
        push    ax
        push    bx
        push    dx
        db      0BBh                    ; mov bx, <ptr>
.ptr:   dw      0
        mov     al, [cs:bx]
        db      0BAh                    ; mov dx, <near port>
.near:  dw      0
        out     dx, al
        db      2Eh, 8Ah, 9Fh           ; mov bl, [cs:bx - <delay>]
.delay: dw      0
        db      0B7h                    ; mov bh, <volume table>
.volume: db     0
        mov     al, [cs:bx]
        db      0BAh                    ; mov dx, <far port>
.far:   dw      0
        out     dx, al
        mov     ax, [cs:.ptr]
        inc     ax
        mov     [cs:.ptr], ax
        db      3Dh                     ; cmp ax, <end>
.end:   dw      0
        jb      .more
        mov     dx, T1_CON
        mov     ax, 4000h               ; stop the timer
        out     dx, ax
.more:  mov     dx, EOI
        mov     ax, TIMER_EOI
        out     dx, ax
        pop     dx
        pop     bx
        pop     ax
        iret

; =============================================================================
; Data
; =============================================================================
msg_memory: db "BOING needs more free memory.", 13, 10, 0

; Motion, as main.s initialises it.
x:      dw 0
y:      dw 1                            ; _fy = 1.0
vx:     dw 1
vy:     dw 0
phase:  dw 0
spin_vx: dw 1
impact: dw 0                            ; 0 none, 1 floor, 2 wall
version: dw 0
fields: db 0
paused: db 0
stereo_dac: dw 0                        ; port, 0 without the module
csps:   db 1                            ; sound processors: 1 on-board, 2 module
volume_page: db 0

first_pal:
        dw 07000h | 555q                ; $0AAA grey
        dw 08000h | 333q                ; $0666 shadow
        dw 05000h | 505q                ; $0A0A magenta
        dw 05000h | 303q                ; $0606 magenta in shadow
        times 12 dw P_RED

; For each ball version: a stripe (0-13) that each register stands for, and
; the register that each stripe uses.
stripes0: db 0, 1, 2, 3, 4, 6, 7, 8, 9, 10, 11, 13      ; 4=5, 11=12
stripes1: db 0, 3, 4, 5, 6, 7, 10, 11, 12, 13, 13, 13   ; 0=1=2, 7=8=9
remap0: db 4, 5, 6, 7, 8, 8, 9, 10, 11, 12, 13, 14, 14, 15
remap1: db 4, 4, 4, 5, 6, 7, 8, 9, 9, 9, 10, 11, 12, 13

; The room, from Phase 10 of main.s: pairs of end points.
room_lines:
%assign i 48
%rep 16
        dw i, 0, i, 192                         ; back wall, vertical
%assign i i+16
%endrep
%assign i 0
%rep 13
        dw 48, i, 288, i                        ; back wall, horizontal
%assign i i+16
%endrep
        dw 45, 194, 291, 194                    ; floor, across
        dw 41, 197, 295, 197
room_lines_end:

ball_bits: incbin "ball.bin"
        times PCM_PAD db 80h
floor_pcm: incbin "floor.bin"
floor_end:
        times PCM_PAD db 80h
wall_pcm: incbin "wall.bin"
wall_end:
        times PCM_PAD db 80h
file_end:

; Uninitialised data, past the end of the file.
SPAN_ROWS   equ ROWS + 2*MARGIN
        absolute file_end
        alignb 2
room_seg:   resw 1
ball_seg:   resw 1
code_seg:   resw 1
screen_seg: resw 1
old_t1:     resw 2
draw_ptr:   resw 2
clip_at:    resw 1
stripe_pal: resw 12
code_start: resw VARIANTS
ball_start: resw VARIANTS
row_start:  resw VARIANTS*ROWS
span_lo:    resw SPAN_ROWS
span_hi:    resw SPAN_ROWS
paint_lo:   resw ROWS
paint_hi:   resw ROWS
g_routine:  resw 1
g_shift:    resw 1
g_row:      resw 1
g_word:     resw 1
g_last:     resw 1
g_x:        resw 1
g_base:     resw 1
g_ball:     resw 1
g_from:     resw 1
g_run:      resw 1
g_type:     resw 1
row_pixels: resb BALL_W + 2*SIDE
w_shadow:   resw 1
w_keep:     resw 1
w_ball0:    resw 1
w_ball1:    resw 1
volumes:    resb (VOLUMES + 1)*256      ; from the first page boundary
prog_end:
