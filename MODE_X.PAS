UNIT MODE_X;

INTERFACE
USES Dos, Crt;

procedure TextMode;
procedure Mode13h;
procedure SetModeX_200;
procedure SetModeX_240;
procedure FlipPage;
procedure ClearModeX_VRAM;

IMPLEMENTATION

procedure FlipPage; assembler;
asm
  mov dx, $03D4        { CRTC index port }
  mov al, $0C          { index 0Ch = Start Address High }
  out dx, al
  inc dx               { DX = $03D5, CRTC data port }
  in  al, dx           { current high byte: 00h = page 0, 4Bh = page 1 }
  or  al, al           { sets ZF, and the mov below leaves flags alone }
  mov al, $4B          { assume page 0 -> switch to 19200 ($4B00) }
  jz  @Write
  xor al, al           { was page 1 -> back to 0 }
@Write:
  out dx, al
end;

procedure TextMode; assembler;
asm
  mov ax, $0003
  int $10
end;

procedure Mode13h; assembler;
  asm
   mov ax, $0013
   int $10
   end;

procedure SetModeX_200; assembler;
asm
  { Step 1: start from BIOS mode 13h }
  mov ax, $0013
  int $10

  { Step 2: Sequencer Memory Mode (index 04h): clear Chain-4 (bit 3).
    Bit 2 = 1 disables odd/even addressing (sequential planes).
    Result is $06, the standard Mode X value. }
  mov dx, $03C4
  mov al, $04
  out dx, al
  inc dx
  in  al, dx
  and al, $F7
  or  al, $04
  out dx, al

  { Step 3: CRTC Mode Control (index 17h): set bit 6 = Byte Mode }
  mov dx, $03D4
  mov al, $17
  out dx, al
  inc dx
  in  al, dx
  or  al, $40
  out dx, al

  { Step 4: CRTC Underline Location (index 14h): clear bit 6 = Doubleword Mode }
  mov dx, $03D4
  mov al, $14
  out dx, al
  inc dx
  in  al, dx
  and al, $BF
  out dx, al

  { Step 5: Clear all 4 planes (Map Mask = $0F).  32768 words = 64K of
    address space; each write hits all 4 planes. Plain stosw is used so
    no 386 instructions are needed and the upper half of EAX (which is
    undefined here) cannot leak into video memory. }
  mov dx, $03C4
  mov al, $02
  out dx, al
  inc dx
  mov al, $0F
  out dx, al

  mov ax, $A000
  mov es, ax
  xor di, di
  db $66
  xor ax, ax
  cld
  mov cx, 16384
  db $66
  rep stosw
  end;

procedure ClearModeX_VRAM; assembler;
asm
{ Step 5: Clear all 4 planes (Map Mask = $0F).  32768 words = 64K of
    address space; each write hits all 4 planes. Plain stosw is used so
    no 386 instructions are needed and the upper half of EAX (which is
    undefined here) cannot leak into video memory. }
  mov dx, $03C4
  mov al, $02
  out dx, al
  inc dx
  mov al, $0F
  out dx, al

  mov ax, $A000
  mov es, ax
  xor di, di
  db $66
  xor ax, ax
  cld
  mov cx, 16384
  db $66
  rep stosw
  end;

procedure SetModeX_240; assembler;
asm
  { Set up unchained 320x200 Mode X first (this also clears video RAM,
    and already leaves CRTC 14h = $00 and CRTC 17h = $E3 as needed) }
  call SetModeX_200
  { Sequencer synchronous reset while changing the Misc Output register }
  mov dx, $03C4
  mov ax, $0100
  out dx, ax

  { Misc Output: $E3 = 25 MHz clock, 480-line sync polarity, RAM enabled }
  mov dx, $03C2
  mov al, $E3
  out dx, al

  { Release the reset }
  mov dx, $03C4
  mov ax, $0300
  out dx, ax

  { Unlock CRTC registers 0-7 (clear bit 7 of index 11h) }
  mov dx, $03D4
  mov al, $11
  out dx, al
  inc dx
  in  al, dx
  and al, $7F
  out dx, al
  dec dx                { back to $03D4 }

  { Load vertical timing: AL = index, AH = value }
  mov ax, $0D06         { Vertical Total }
  out dx, ax
  mov ax, $3E07         { Overflow (bit 8/9 of vertical counts) }
  out dx, ax
  mov ax, $4109         { Max Scan Line: 1 = double-scan (480 -> 240 rows) }
  out dx, ax
  mov ax, $EA10         { Vertical Retrace Start }
  out dx, ax
  mov ax, $AC11         { Vertical Retrace End; bit 7 re-protects CRTC 0-7 }
  out dx, ax
  mov ax, $DF12         { Vertical Display End = 239 }
  out dx, ax
  mov ax, $E715         { Start Vertical Blanking }
  out dx, ax
  mov ax, $0616         { End Vertical Blanking }
  out dx, ax

  { Make sure all four planes are write-enabled }
  mov dx, $03C4
  mov ax, $0F02
  out dx, ax
end;

begin
end.
