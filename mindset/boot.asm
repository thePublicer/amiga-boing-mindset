; Boot sector for the self-booting BOING disk (360 KB, FAT12).
; mkdisk.py puts BOING.COM in one piece at the start of the data area; this
; reads it to 1000:0100, fakes the two PSP fields boing.asm looks at (the
; memory size at 2, and no INT 20h at 0) and jumps to it. No DOS needed.
        cpu 186
        bits 16
        org 7C00h

FIRST       equ 12              ; first data sector
LOAD_SEG    equ 1000h

        jmp     short boot
        nop
        db      "BOING1.0"      ; BIOS parameter block, 360 KB disk
        dw      512
        db      2
        dw      1
        db      2
        dw      112
        dw      720
        db      0FDh
        dw      2
        dw      9
        dw      2
        dw      0

boot:   xor     ax, ax
        mov     ds, ax
        cli
        mov     ss, ax
        mov     sp, 7C00h
        sti
        cld
        ; The ROM's disk table stops at 8 sectors per track; use a copy with 9.
        lds     si, [1Eh*4]
        mov     es, ax
        mov     di, disk_table
        mov     cx, 11
        rep     movsb
        mov     ds, ax
        mov     byte [disk_table + 4], 9
        mov     word [1Eh*4], disk_table
        mov     [1Eh*4 + 2], ax
        mov     ax, LOAD_SEG
        mov     es, ax
        mov     bx, 100h
.track: mov     ax, [next]              ; to cylinder, head, sector
        xor     dx, dx
        mov     cx, 9
        div     cx
        mov     cl, dl                  ; CL = sector - 1
        mov     dl, 9
        sub     dl, cl                  ; to the end of the track
        mov     dh, al
        and     dh, 1
        shr     ax, 1
        mov     ch, al
        inc     cl
        mov     al, dl
        xor     ah, ah
        cmp     ax, [sectors]
        jbe     .count
        mov     ax, [sectors]
.count: mov     si, ax                  ; SI = sectors this time
        mov     bp, 5
.retry: mov     ax, si
        mov     ah, 2
        mov     dl, 0                   ; A: - the Mindset BIOS does not pass
                                        ; the boot drive in DL
        int     13h
        jnc     .good
        xor     ax, ax
        int     13h
        dec     bp
        jnz     .retry
        mov     si, message
.print: lodsb
        test    al, al
        jz      $
        mov     ah, 0Eh
        mov     bx, 7
        int     10h
        jmp     .print
.good:  add     [next], si
        mov     ax, si
        shl     ax, 9
        add     bx, ax
        sub     [sectors], si
        jnz     .track

        int     12h                     ; memory in KB
        shl     ax, 6
        mov     [es:2], ax
        mov     word [es:0], 0
        push    es
        pop     ds
        jmp     LOAD_SEG:100h

message: db     "Disk error", 0
next:   dw      FIRST
disk_table equ 7E00h            ; just past this sector

        times 508 - ($ - $$) db 0
sectors: dw     0                       ; length of BOING.COM, by mkdisk.py
        dw      0AA55h
