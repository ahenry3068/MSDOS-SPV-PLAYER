Unit VBE;
{ ===========================================================================}
{  VESA BIOS Extension calls for PLAYVSPV (INT 10h, AX = 4Fxxh).            }
{  Banked (windowed) memory only: it works in real mode, under EMM386, in   }
{  a Windows 9x DOS box and in DOSBox.                                       }
{                                                                            }
{  By Anthony W. Henry, MIT-0.                                               }
{ ===========================================================================}

Interface

type
   TVbeInfo = record                  { 4F00h, 512 bytes }
      Sig      : array[0..3] of char; { 'VESA' (set to 'VBE2' to ask for 2.0 data) }
      Version  : word;                { $0200 = VBE 2.0 }
      OemPtr   : pointer;
      Caps     : LongInt;             { bit 1 = controller not VGA compatible }
      ModePtr  : pointer;             { list of mode numbers, $FFFF at the end }
      TotalMem : word;                { video memory in 64 KB blocks }
      Rest     : array[0..491] of byte;
   end;

   TModeInfo = record                 { 4F01h, 256 bytes }
      Attr     : word;                { 0 supported, 3 colour, 4 graphics, 5 not VGA, 6 no windows }
      WinAAttr : byte;                { 0 exists, 1 readable, 2 writable }
      WinBAttr : byte;
      Gran     : word;                { window granularity, KB }
      WinSize  : word;                { window size, KB }
      WinASeg  : word;
      WinBSeg  : word;
      WinFunc  : pointer;
      Pitch    : word;                { bytes per scan line }
      XRes     : word;
      YRes     : word;
      XChar    : byte;
      YChar    : byte;
      Planes   : byte;
      Bpp      : byte;
      Banks    : byte;
      MemModel : byte;                { 4 = packed pixel }
      BankSize : byte;
      Pages    : byte;
      Res1     : byte;
      Rest     : array[0..224] of byte;
   end;

function VBE_GetInfo(var I : TVbeInfo) : boolean;     { VBE present (any version) }
function VBE_GetModeInfo(Mode : word; var M : TModeInfo) : boolean;
function VBE_SetMode(Mode : word) : boolean;          { banked, clears the screen }
procedure VBE_SetBank(Win : byte; Bank : word);
function VBE_SetStart(X, Y : word; Retrace : boolean) : boolean;
function VBE_SetPalette(First, Count : word; Table : pointer) : boolean;  { B,G,R,0 entries }

Implementation

function Call4F00(Buf : pointer) : word; assembler;
asm
   push bp
   push ds
   les  di, Buf
   mov  ax, 4F00h
   int  10h
   pop  ds
   pop  bp
end;

function Call4F01(Mode : word; Buf : pointer) : word; assembler;
asm
   push bp
   push ds
   mov  cx, Mode
   les  di, Buf
   mov  ax, 4F01h
   int  10h
   pop  ds
   pop  bp
end;

function Call4F02(Mode : word) : word; assembler;
asm
   push bp
   push ds
   mov  bx, Mode
   mov  ax, 4F02h
   int  10h
   pop  ds
   pop  bp
end;

procedure VBE_SetBank(Win : byte; Bank : word); assembler;
asm
   push bp
   push ds
   mov  dx, Bank
   mov  bl, Win
   xor  bh, bh
   mov  ax, 4F05h
   int  10h
   pop  ds
   pop  bp
end;

function Call4F07(X, Y : word; How : byte) : word; assembler;
asm
   push bp
   push ds
   mov  cx, X
   mov  dx, Y
   mov  bl, How
   xor  bh, bh
   mov  ax, 4F07h
   int  10h
   pop  ds
   pop  bp
end;

function Call4F09(First, Count : word; Table : pointer) : word; assembler;
asm
   push bp
   push ds
   mov  dx, First
   mov  cx, Count
   les  di, Table
   xor  bl, bl
   mov  ax, 4F09h
   int  10h
   pop  ds
   pop  bp
end;

function VBE_GetInfo(var I : TVbeInfo) : boolean;
begin
   FillChar(I, SizeOf(I), 0);
   I.Sig[0] := 'V'; I.Sig[1] := 'B'; I.Sig[2] := 'E'; I.Sig[3] := '2';
   VBE_GetInfo := (Call4F00(@I) = $004F) and
                  (I.Sig[0] = 'V') and (I.Sig[1] = 'E') and
                  (I.Sig[2] = 'S') and (I.Sig[3] = 'A');
end;

function VBE_GetModeInfo(Mode : word; var M : TModeInfo) : boolean;
begin
   FillChar(M, SizeOf(M), 0);
   VBE_GetModeInfo := Call4F01(Mode, @M) = $004F;
end;

function VBE_SetMode(Mode : word) : boolean;
begin
   VBE_SetMode := Call4F02(Mode and $3FFF) = $004F;   { banked (bit 14 off), cleared (bit 15 off) }
end;

function VBE_SetStart(X, Y : word; Retrace : boolean) : boolean;
begin
   if Retrace then
      VBE_SetStart := Call4F07(X, Y, $80) = $004F    { set it during the vertical retrace }
   else
      VBE_SetStart := Call4F07(X, Y, $00) = $004F;
end;

function VBE_SetPalette(First, Count : word; Table : pointer) : boolean;
begin
   VBE_SetPalette := Call4F09(First, Count, Table) = $004F;
end;

end.
