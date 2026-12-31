{ TPLAY.PAS - TVD video player for the Tandy 1000 TX (prototype)       }
{ Turbo Pascal 7.0, real mode.  Copyright (c) 2026 Anthony W. Henry,   }
{ MIT No Attribution (MIT-0).                                          }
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
{ Use:  TPLAY file.TVD        Esc stops.  A summary goes to TPLAY.TXT. }

program TPlay;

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

function Played: LongInt;      { samples played so far (32 bits) }
var L: Word;
begin
  L := PlayedLo;
  if L < LastLo then Inc(PlayedHi, 65536);
  LastLo := L;
  Played := PlayedHi + L;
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

procedure RingPut(var Src; N: Word);  { N samples into the ring }
var
  W, First : Word;
  S        : array[0..2047] of Byte absolute Src;
begin
  W := Word(Written) and (RingLen - 1);
  First := RingLen - W;
  if First >= N then Move(S, Ring[W], N)
  else
  begin
    Move(S, Ring[W], First);
    Move(S[First], Ring[0], N - First);
  end;
  Inc(Written, N);
end;

function ReadAudio: Boolean;   { the next audio block into the ring }
var Got: Word;
begin
  BlockRead(F, ABuf, Hdr.ABlock, Got);
  ReadAudio := Got = Hdr.ABlock;
  if Got = Hdr.ABlock then RingPut(ABuf, Hdr.SampPerFr);
end;

{ ------------------------------------------------------------------ video }

procedure SetMode(M: Byte);
var R: Registers;
begin
  R.AH := 0; R.AL := M;
  Intr($10, R);
end;

procedure GetPages(var Crt, Cpu: Byte);
var R: Registers;
begin
  R.AX := $0580;
  Intr($10, R);
  Crt := R.BH; Cpu := R.BL;
end;

procedure SetCpuPage(P: Byte);
var R: Registers;
begin
  R.AX := $0581; R.BL := P;
  Intr($10, R);
end;

procedure SetCrtPage(P: Byte);
var R: Registers;
begin
  R.AX := $0582; R.BH := P;
  Intr($10, R);
end;

function ReadVideo: Boolean;   { a frame's two halves into the hidden page }
var Got: Word;
begin
  BlockRead(F, Mem[$B800:EvenOfs], Hdr.Half, Got);
  if Got = Hdr.Half then
    BlockRead(F, Mem[$B800:OddOfs], Hdr.Half, Got);
  ReadVideo := Got = Hdr.Half;
end;

procedure Flip;
var T: Byte;
begin
  SetCrtPage(DrawPg);
  T := ShowPg; ShowPg := DrawPg; DrawPg := T;
  SetCpuPage(DrawPg);
end;

function EscPressed: Boolean;
var R: Registers;
begin
  EscPressed := False;
  R.AH := 1;
  Intr($16, R);
  if (R.Flags and FZero) = 0 then
  begin
    R.AH := 0;
    Intr($16, R);
    EscPressed := R.AL = 27;
  end;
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
    WriteLn('TPLAY file.TVD   (Esc stops)');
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
      Seek(F, FilePos(F) + 2 * LongInt(Hdr.Half));
      Inc(Dropped);
    end
    else
    begin
      if not ReadVideo then Break;
      while Played < Due do ;          { its time }
      Flip;
      Inc(Shown);
    end;
    if Played > Written then Inc(Late); { the ring ran dry: a glitch heard }
    Quit := EscPressed;
    Inc(n);
  end;

  { the last frames' sound: let the queued audio play out }
  if not Quit then
    while Played < n * LongInt(Hdr.SampPerFr) do ;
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
  WriteLn(Log, ParamStr(1), ': ', n, ' of ', Hdr.Frames, ' frames, ',
          Shown, ' shown, ', Dropped, ' dropped, audio late ', Late,
          ' times; ', S, ' frames/s shown (target ', Hdr.Fps, ')');
  Close(Log);
end.
