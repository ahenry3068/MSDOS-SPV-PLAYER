{ TPLAY-A.PAS - TVD video player for the Tandy 1000 TX                 }
{ Turbo Pascal 7.0, real mode.  Copyright (c) 2026 Anthony W. Henry,   }
{ MIT No Attribution (MIT-0).                                          }
{                                                                      }
{ TPLAY with its speed critical parts in assembler (UNTESTED: TPLAY.PAS }
{ stays the player until this one is tried on the TX).                 }
{                                                                      }
{ Plays a .TVD file (made by the X16 Movie Maker or tvdconv.py): video }
{ mode 8, the band the header gives (160 x 150 on lines 25-174, up to  }
{ the full 160 x 200 screen), double buffered (pages 7 and 6); 4-bit   }
{ sound on the SN76496's channel 0 volume register from the timer      }
{ interrupt.                                                           }
{                                                                      }
{ The audio is the clock: frame n is shown when n x samples-a-frame    }
{ samples have played. A record read too late has its picture skipped  }
{ (only its audio read), so the sound never waits for the disk.        }
{                                                                      }
{ What is in assembler (as in the DOS player, PLAYSPV.PAS):            }
{   - the BIOS and DOS calls made while playing: no Intr / Registers.  }
{     The page flip is ONE int 10h (AX=0583h sets the CRT and the CPU  }
{     page together) instead of two; the Esc test is int 16h directly. }
{   - the reads: DOS read (int 21h, 3Fh) on the file's handle straight }
{     into the audio buffer and the hidden page; a skipped picture is  }
{     one relative DOS seek (4201h) instead of FilePos + Seek.         }
{   - the sample count (32 bits from the interrupt's 16), the wait for }
{     a frame's time, and the copy of a block into the audio ring.     }
{ The timer interrupt was assembler already.                           }
{                                                                      }
{ Use:  TPLAY-A file[.TVD]    Esc stops.  A summary goes to TPLAY.TXT. }

program TPlayA;

{$G+}
{$R-,S-,I-}

uses Dos;

const
  RingLen   = 8192;            { audio ring (a power of 2: AND 1FFFh)  }
  SndPort   = $C0;
  PitClock  = 1193182;
  BankSize  = $2000;           { mode 8: even lines, then odd lines    }

type
  THeader = record
    Magic      : array[1..4] of Char;   { (1-based: comparable with a string) }
    Fps        : Word;
    Rate       : Word;
    Frames     : LongInt;
    SampPerFr  : Word;
    ABlock     : Word;
    Half       : Word;
    PreRoll    : Word;
    BandTop    : Word;
    BandLines  : Word;
    Rest       : array[24..511] of Byte;
  end;

var
  Hdr       : THeader;
  F         : file;
  FH        : Word;            { F's DOS handle, for the assembler reads }
  Ring      : array[0..RingLen - 1] of Byte;   { OUT-ready sample bytes }
  PlayedLo  : Word;            { the interrupt's sample count (16 bits) }
  ChainCnt  : Word;
  ChainLoad : Word;
  OldInt8   : Pointer;
  ABuf      : array[0..2047] of Byte;          { one audio block        }
  Written   : LongInt;         { samples put in the ring                }
  PlayedHi  : LongInt;         { the count's upper part (main loop)     }
  LastLo    : Word;
  ShowPg    : Byte;
  DrawPg    : Byte;
  Crt0      : Byte;
  Shown, Dropped, Late : LongInt;
  Quit      : Boolean;
  EvenOfs   : Word;            { where the band's even / odd screen    }
  OddOfs    : Word;            { lines start in the page               }

{ ------------------------------------------------------------------ audio }

procedure SampleIsr; far; assembler;
{ one sample a timer tick: Ring[PlayedLo and 1FFFh] to the chip }
asm
  push ax
  push bx
  push ds
  mov  ax, SEG @Data
  mov  ds, ax
  mov  bx, PlayedLo
  inc  PlayedLo
  and  bh, (RingLen - 1) shr 8
  mov  al, byte ptr Ring[bx]
  out  SndPort, al
  dec  ChainCnt
  jz   @chain
  mov  al, 20h
  out  20h, al
  pop  ds
  pop  bx
  pop  ax
  iret
@chain:
  mov  ax, ChainLoad
  mov  ChainCnt, ax
  pushf
  call dword ptr OldInt8
  pop  ds
  pop  bx
  pop  ax
  iret
end;

function Played: LongInt; assembler;
{ samples played so far (32 bits): the interrupt's 16 bit count, plus  }
{ 65536 each time it has wrapped since the last look.  PlayedLo is read }
{ once (one MOV, so the interrupt can't split it).                      }
asm
  mov  ax, PlayedLo
  cmp  ax, LastLo
  jae  @same
  inc  word ptr PlayedHi + 2         { wrapped: + 65536 }
@same:
  mov  LastLo, ax
  mov  dx, word ptr PlayedHi + 2
  add  ax, word ptr PlayedHi
  adc  dx, 0                         { DX:AX = the 32 bit result }
end;

procedure WaitFor(Due: LongInt); assembler;
{ until Played >= Due (the frame's time) }
asm
@again:
  call Played                        { DX:AX }
  cmp  dx, word ptr Due + 2
  jl   @again
  jg   @done
  cmp  ax, word ptr Due
  jb   @again
@done:
end;

procedure AudioStart(Rate: Word);
var Divisor: Word;
begin
  Port[SndPort] := $81; Port[SndPort] := $00;   { channel 0: period 1 }
  Port[SndPort] := $BF; Port[SndPort] := $DF; Port[SndPort] := $FF;
  PlayedLo := 0; PlayedHi := 0; LastLo := 0;
  ChainLoad := Round(Rate / 18.2065);
  ChainCnt := ChainLoad;
  Divisor := PitClock div Rate;
  GetIntVec($08, OldInt8);
  asm cli end;
  SetIntVec($08, @SampleIsr);
  Port[$43] := $36;
  Port[$40] := Lo(Divisor);
  Port[$40] := Hi(Divisor);
  asm sti end;
end;

procedure AudioStop;
begin
  asm cli end;
  Port[$43] := $36;
  Port[$40] := 0;
  Port[$40] := 0;
  SetIntVec($08, OldInt8);
  asm sti end;
  Port[SndPort] := $9F; Port[SndPort] := $BF;
  Port[SndPort] := $DF; Port[SndPort] := $FF;
end;

procedure RingPut(N: Word); assembler;
{ the first N bytes of ABuf into the ring at Written (wrapping), and    }
{ Written + N.  DS is the data segment throughout.                      }
asm
  cld
  mov  ax, ds
  mov  es, ax
  mov  di, word ptr Written
  and  di, RingLen - 1
  mov  bx, RingLen
  sub  bx, di                        { room before the ring's end }
  add  di, offset Ring
  mov  si, offset ABuf
  mov  cx, N
  add  word ptr Written, cx
  adc  word ptr Written + 2, 0
  cmp  cx, bx
  jbe  @last
  push cx
  mov  cx, bx
  rep  movsb                         { up to the end ... }
  pop  cx
  sub  cx, bx
  mov  di, offset Ring               { ... and the rest from the start }
@last:
  rep  movsb
end;

function DosRead(Sg, Ofs, N: Word): Boolean; assembler;
{ N bytes from the file to Sg:Ofs (DOS 3Fh); True when all N came }
asm
  push ds
  mov  bx, FH                        { (before DS changes) }
  mov  cx, N
  mov  dx, Ofs
  mov  ax, Sg
  mov  ds, ax
  mov  ah, 3Fh
  int  21h
  pop  ds
  jc   @bad
  cmp  ax, N
  jne  @bad
  mov  al, 1
  jmp  @out
@bad:
  xor  al, al
@out:
end;

procedure DosSkip(N: Word); assembler;
{ the file pointer N bytes on (DOS 4201h: from the current position) }
asm
  mov  bx, FH
  xor  cx, cx
  mov  dx, N
  mov  ax, 4201h
  int  21h
end;

function ReadAudio: Boolean;   { the next audio block into the ring }
begin
  ReadAudio := False;
  if not DosRead(Seg(ABuf), Ofs(ABuf), Hdr.ABlock) then Exit;
  RingPut(Hdr.SampPerFr);
  ReadAudio := True;
end;

{ ------------------------------------------------------------------ video }

procedure SetMode(M: Byte); assembler;
asm
  push bp                            { (some BIOSes don't keep BP) }
  xor  ah, ah
  mov  al, M
  int  10h
  pop  bp
end;

procedure GetPages(var Crt, Cpu: Byte); assembler;
asm
  push bp
  mov  ax, 0580h                     { Tandy: read the CRT / CPU pages }
  int  10h
  pop  bp
  les  di, Crt
  mov  es:[di], bh
  les  di, Cpu
  mov  es:[di], bl
end;

procedure SetCpuPage(P: Byte); assembler;
asm
  push bp
  mov  bl, P
  mov  ax, 0581h
  int  10h
  pop  bp
end;

function ReadVideo: Boolean;   { a frame's two halves into the hidden page }
begin
  ReadVideo := DosRead($B800, EvenOfs, Hdr.Half) and
               DosRead($B800, OddOfs, Hdr.Half);
end;

procedure Flip; assembler;
{ show the page just drawn, draw into the other: ONE BIOS call }
asm
  mov  bh, DrawPg                    { the new CRT (shown) page }
  mov  bl, ShowPg                    { the new CPU (drawing) page }
  mov  ShowPg, bh
  mov  DrawPg, bl
  push bp
  mov  ax, 0583h                     { Tandy: set the CRT and CPU pages }
  int  10h
  pop  bp
end;

function EscPressed: Boolean; assembler;
{ a key waiting? take it; True if it was Esc }
asm
  mov  ah, 1
  int  16h
  mov  al, 0                         { (MOV keeps the flags) }
  jz   @out                          { no key }
  xor  ah, ah
  int  16h
  cmp  al, 27
  mov  al, 0
  jne  @out
  mov  al, 1
@out:
end;

{ ------------------------------------------------------------------ main }

var
  Log     : Text;
  n, Due  : LongInt;
  i       : Word;
  Got     : Word;
  T0, T1  : LongInt;
  BiosTicks : LongInt absolute $0040:$006C;
  S       : string;

begin
  if ParamCount < 1 then
  begin
    WriteLn('TPLAY-A file.TVD   (Esc stops)');
    Halt(1);
  end;
  Assign(F, ParamStr(1));
  Reset(F, 1);
  if IOResult <> 0 then
  begin
    Assign(F, ParamStr(1)+'.TVD');
    Reset(F,1);
    if IOResult <> 0 then
      begin
       WriteLn('Cannot open ', ParamStr(1));
       Halt(1);
     end;
  end;
  FH := FileRec(F).Handle;

  BlockRead(F, Hdr, 512, Got);
  if (Got <> 512) or (Hdr.Magic <> 'TVD1') or (Hdr.SampPerFr > 2048) or
     (Hdr.ABlock > 2048) or (Hdr.Half < 6000) then
  begin
    WriteLn(ParamStr(1), ' is not a TVD1 file');
    Halt(1);
  end;

  { the band: its first screen line and its lines, from the header       }
  { (a header without them is the old 160 x 150 band on lines 25-174).   }
  { Each half of a record holds the rows on the even (then odd) screen   }
  { lines: line Y is at (Y and 1) * 2000h + (Y div 2) * 80 in the page.  }
  if Hdr.BandLines = 0 then
  begin
    Hdr.BandTop := 25; Hdr.BandLines := 150;
  end;
  EvenOfs := ((Hdr.BandTop + 1) div 2) * 80;
  OddOfs := BankSize + (Hdr.BandTop div 2) * 80;
  if (Hdr.BandTop + Hdr.BandLines > 200) or Odd(Hdr.BandLines) or
     (Hdr.Half < (Hdr.BandLines div 2) * 80) or
     (LongInt(EvenOfs) + Hdr.Half > BankSize) or
     (LongInt(OddOfs) + Hdr.Half > 2 * BankSize) then
  begin
    WriteLn(ParamStr(1), ': the picture band (', Hdr.BandLines,
            ' lines from line ', Hdr.BandTop, ') does not fit the screen');
    Halt(1);
  end;

  { the pre-roll: audio queued ahead of the picture }
  Written := 0;
  for i := 1 to Hdr.PreRoll do
    if not ReadAudio then Halt(1);

  SetMode(8);
  GetPages(Crt0, ShowPg);
  ShowPg := Crt0;
  DrawPg := Crt0 xor 1;
  FillChar(Mem[$B800:0], $4000, 0);
  SetCpuPage(DrawPg);
  FillChar(Mem[$B800:0], $4000, 0);

  Shown := 0; Dropped := 0; Late := 0;
  Quit := False;
  T0 := BiosTicks;
  AudioStart(Hdr.Rate);

  n := 0;
  while (n < Hdr.Frames) and not Quit do
  begin
    if not ReadAudio then Break;
    Due := n * Hdr.SampPerFr;
    if Played > Due + Hdr.SampPerFr then
    begin
      { already past this frame's slot: its audio only, skip the picture }
      DosSkip(2 * Hdr.Half);
      Inc(Dropped);
    end
    else
    begin
      if not ReadVideo then Break;
      WaitFor(Due);                    { its time }
      Flip;
      Inc(Shown);
    end;
    if Played > Written then Inc(Late); { the ring ran dry: a glitch heard }
    Quit := EscPressed;
    Inc(n);
  end;

  { the last frames' sound: let the queued audio play out }
  if not Quit then
    WaitFor(n * LongInt(Hdr.SampPerFr));
  AudioStop;
  T1 := BiosTicks;
  SetMode(3);
  Close(F);

  Str(Shown / ((T1 - T0 + 1) / 18.2065):0:1, S);
  WriteLn(ParamStr(1), ': ', n, ' of ', Hdr.Frames, ' frames, ',
          Shown, ' shown, ', Dropped, ' dropped, audio late ', Late,
          ' times; ', S, ' frames/s shown');
  Assign(Log, 'TPLAY.TXT');
  Append(Log);
  if IOResult <> 0 then Rewrite(Log);
  WriteLn(Log, ParamStr(1), ' (TPLAY-A): ', n, ' of ', Hdr.Frames, ' frames, ',
          Shown, ' shown, ', Dropped, ' dropped, audio late ', Late,
          ' times; ', S, ' frames/s shown (target ', Hdr.Fps, ')');
  Close(Log);
end.
