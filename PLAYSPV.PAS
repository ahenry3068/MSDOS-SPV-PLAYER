Program Play_SP_I;
{ ===========================================================================}
{  EXPERIMENTAL player: audio ring buffer, auto-init DMA, read-ahead video.   }
{  VERSION "I": interrupt driven.                                             }
{    The main program only keeps the read-ahead buffers full (and skips      }
{    ahead if the disk falls behind).  The Sound Blaster interrupt, once per  }
{    audio block (= once per video frame), puts the next frame on the screen }
{    itself.  There is one interrupt routine for Mode 13h and a separate one  }
{    for Mode X.                                                             }
{                                                                             }
{  Common to both:                                                            }
{    - The audio is one DMA buffer holding K = D+1 slots of one audio chunk   }
{      each, played in auto-init mode (SB DSP command 1Ch), block size =      }
{      one chunk, so the SB interrupt comes once per frame.  The audio rate  }
{      is the clock; the frame rate follows it.                              }
{    - D = RING_FRAMES video slots (frame + palette) are read ahead.          }
{    - If the disk falls behind, records are skipped (video AND audio, the    }
{      audio of a skipped record is silence) and the player catches up.      }
{    - Needs SB_UNIT.PAS with  SB_InitDSPDMA(.. Rate : word ..)  (rate fix).  }
{      The interrupt, DMA and DSP are driven by this program itself; only    }
{      detection, speaker, mixer and the DMA buffer come from SB_UNIT.        }
{    - Same keys as PLAYSPV.  -TIMING prints ring / interrupt statistics.     }
{                                                                             }
{  Video types: 86 (Mode 13h), 88 (Mode X), 88 with BPP 4 (16 colour planar,   }
{  BIOS mode 0Dh, 320 wide, up to 200 lines, 48 byte palette, Mode X flip).     }
{                                                                             }
{  NOT COMPILED / NOT TESTED when this was written.  TP7 real mode, 386+.     }
{ ===========================================================================}

Uses CRT,DOS,SB_Unit,MODE_X;

TYPE
  id_Array = array[0..3] of byte;

  VIDHDR_TYPE = RECORD
     ID : id_Array;
     VTYPE : byte;
     BPP : byte;
     FPS : byte;
     SWIDTH : byte;
     SHEIGHT : byte;
     FrmWidth : word;
     FrmHeight : word;
     NumFrames : LongInt;
     SHint : char;
     VERARATE : byte;
     AUD_FRM_SIZE : word;
     AUD_FLAG : char;
     XCFG : byte;
     X_FPS : word;
     EXTRA : array[0..6] of byte;
       PAD : array[0..479] of byte;
END;

const
   RING_FRAMES    = 4;       { video read-ahead slots D (frame + palette)   }
   MAX_RING       = 8;       { largest D allowed (-RING=n)                  }
   ISR_STACK_SIZE = 1024;    { private interrupt stack (OWNSTACK)            }
   SB16_EXACT     = false;   { true: SB16 DSP 4.xx exact rate (cmd 41h)     }

{ Run the interrupt routine on its own small stack (DOS may be in the middle }
{ of a disk read on a very small internal stack).  Remove to use the stack   }
{ of whatever was interrupted.                                               }
{$DEFINE OWNSTACK}

Var
   MODEX_VIDEO : boolean;
   VGA16_VIDEO : boolean;  { VTYPE 88 + BPP 4: 16 colour planar, BIOS mode 0Dh (uses the Mode X paths) }
   VideoBytes : LongInt;   { video bytes per frame in the file                }
   PalBytes : word;        { palette bytes per frame: 768, or 48 (BPP 4)    }
   FlipVal : byte;         { CRTC start address (high byte) of the 2nd page    }
   PageOfs : word;         { VRAM offset of the 2nd page                       }
   CurrentFrame : longint;
   VideoHeader : VIDHDR_TYPE;
   PalPtr : pointer;
   ScrnPtr : pointer;
   FrmPtr : pointer;
   XScrn_1 : pointer;
   XScrn_2 : pointer;
   XPlaneSize : word;
   XQSize : word;
   FileStr : String[80];                  { Filename parameter string.      }
   FileName : Array[1..80] of char;       { ASCIZ converted filename.       }
   Loop : integer;                        { Misc. loop counter.             }
   FileHandle : word;                     { File handle (returned by DOS).  }
   ReadError : byte;                      { Disk read error code.           }
   BufferSize : word;                     { Audio chunk size (bytes).       }
   SampleRate : word;                     { Playback rate (in Hz).          }
   OrigSampleRate : word;
   HError : byte;
   HSize : word;

   X_BuffSize : Word;      { Mode X: bytes per read (whole frame, or half)  }
   USE_TWO_BUFFS : Boolean;
   FrameBytes : Word;      { Mode 13h frame size (Width * Height)           }
   ScreenHeight : Word;    { Visible screen lines: 200 or 240               }
   TopLines : Word;        { Blank lines above the video (centering)        }
   VidOffset : Word;       { TopLines converted to a VRAM byte offset       }

   PAUSE_AT_END : boolean;
   SHOW_STATS : boolean;
   FROM_INFO  : boolean;
   LegX, LegY : integer;
   LOOP_PLAY  : boolean;
   NO_BOOKMARK : boolean;
   USER_QUIT : boolean;
   HAVE_PRIME : boolean;     { Leading audio chunk present in file     }
   Volume    : integer;
   StartFrame : LongInt;
   MarkName : String[80];

   { ---- ring buffers ---- }
   RingArg : integer;                     { -RING=n, 0 = use the constant   }
   ChunkSz : word;                        { video read size per DOS call    }
   RingD, RingK : integer;                { video slots, audio slots (D+1)  }
   AudBase : pointer;                     { DMA buffer (all audio slots)    }
   AudLin : LongInt;                      { its linear address              }
   AudTotal : word;                       { its used size, RingK*BufferSize }
   VRing, VRing2, PRing : array[0..MAX_RING-1] of pointer;
   SlotValid : array[0..MAX_RING-1] of boolean;  { slot holds a whole record }
   SlotRec : array[0..MAX_RING-1] of word;       { ... this record (low word)}
   Prime : integer;                       { 1 = file has a leading chunk    }
   Base : LongInt;                        { first record of this run        }
   NumRecs : LongInt;                     { records that can be played      }
   RecSize : LongInt;                     { bytes per record in the file    }

   { ---- shared with the interrupt ---- }
   Ev : word;                  { audio blocks started (counted by the ISR)  }
   DoneEv : word;              { events already handled                     }
   ShEv : word;                { last event whose display is finished       }
   LastRead : word;            { last record completely read (low word)     }
   ShowRec : LongInt;          { last record put on the screen              }
   InIsr : byte;
   IsrStack : array[0..ISR_STACK_SIZE-1] of byte;
   SaveSS, SaveSP : word;
   CopyB1, CopyB2 : pointer;   { Mode X: source of planes 0-1 / planes 2-3  }
   CopyDst : word;             { Mode X: VRAM offset of the hidden page      }

   { ---- main program only ---- }
   EvL, ShLong : LongInt;         { Ev, ShEv with the 16 bit wrap removed       }
   ReadFail : boolean;
   OldSBVec : pointer;
   ISRInstalled, AudioRunning : boolean;
   OldExitProc : pointer;
   DSPMajor : byte;

   { ---- -TIMING ---- }
   TIMING_ON : boolean;
   PITChanged : boolean;
   TMode : string[8];
   PauseAcc : LongInt;
   RunStart : LongInt;
   StRunSum : LongInt;         { stamps of play time (pauses removed)       }
   StBlocks : LongInt;         { audio blocks played (all runs)             }
   StShown, StLate, StSkipped, StDeferred : LongInt;
   StRecN, StRecSum, StRecMax : LongInt;
   StEvN, StEvSum, StEvMax : LongInt;
   StLeadMin : integer;
   StLeadSum : LongInt;

Procedure Instructions;
{ Outputs instructions for command line usage.                              }
   Begin
      TextColor(7);
      Writeln;
      Write(' Usage:');
      TextColor(15);
      Writeln(' PLAYSP-I <filename> [options]');
      TextColor(7);
      Writeln('  (Plays a VGA encoded SPV Video file.)');
      Writeln('  (EXPERIMENTAL: interrupt driven, audio ring buffer)');
      Writeln;
      TextColor(15);
      Writeln(' VALID OPTIONS');
      TextColor(14);
      Writeln(' -------------');
      TextColor(10); Write('      -P'); TextColor(7); Writeln(' (pause on last frame)');
      TextColor(10); Write('   -INFO'); TextColor(7); Writeln(' (Print Video Info)');
      TextColor(10); Write(' -NOBOOKMARK'); TextColor(7);
      Writeln(' (ignore bookmarks this run)');
      TextColor(10); Write('    -LOOP'); TextColor(7);
      Writeln(' (restart automatically at the end)');
      TextColor(10); Write('  -TIMING'); TextColor(7);
      Writeln(' (show time spent per phase at the end)');
      TextColor(10); Write('  -RING=n'); TextColor(7);
      Writeln(' (video read-ahead slots, 2..8)');
   end;

Procedure FlushKeys;
begin
  while KeyPressed do ReadKey;
end;


Procedure ReadBuffer(Handle : word; Buffer : pointer; Var Size : word;
                    Var Error : byte); assembler;
{ Reads Size bytes from file Handle into Buffer. Size returns with the      }
{ actual number of bytes read, and Error returns with error code (if any).  }
      asm
         cld                              { Forward string moves.           }
         push  ds                         { Can't modify ds.                }
         mov   ax,word ptr Buffer+2       { Segment of Buffer pointer.      }
         mov   ds,ax
         mov   dx,word ptr Buffer         { Offset of Buffer pointer.       }
         mov   bx,Handle                  { bx = File handle.               }
         mov   es,word ptr Size+2         { es:si -> Size                   }
         mov   si,word ptr Size
         mov   di,word ptr Error          { <seg>:di -> Error               }
         mov   cx,es:[si]                 { cx = Size.                      }
         mov   ah,3Fh                     { DOS - read from file.           }
         int   21h
         jnc   @@Success
         @@Fail:
            mov   es,word ptr Error+2     { Return error code.              }
            mov   es:[di],al
            jmp   @@Finish
         @@Success:
            mov   es:[si],ax              { Return actual number read.      }
            mov   es,word ptr Error+2
            mov   al,0                    { No error.                       }
            mov   es:[di],al
         @@Finish:
            pop   ds
      end;

Procedure FileSeek(Handle : word; SeekPos : LongInt; Origin : byte;
                   Var NewPos : LongInt; Var Error : byte); assembler;
{ Moves the file pointer of Handle. Origin: 0 = from start of file,        }
{ 1 = from current position, 2 = from end of file. NewPos returns the new  }
{ absolute position, and Error returns with the DOS error code (if any).   }
      asm
         mov   bx,Handle                  { bx = File handle.               }
         mov   dx,word ptr SeekPos        { cx:dx = 32 bit offset.          }
         mov   cx,word ptr SeekPos+2
         mov   al,Origin
         mov   ah,42h                     { DOS - move file pointer.        }
         int   21h
         jnc   @@Success
         @@Fail:
            mov   es,word ptr Error+2     { Return error code.              }
            mov   di,word ptr Error
            mov   es:[di],al
            jmp   @@Finish
         @@Success:
            mov   es,word ptr NewPos+2    { dx:ax = new position.           }
            mov   di,word ptr NewPos
            mov   es:[di],ax
            mov   es:[di+2],dx
            mov   es,word ptr Error+2
            mov   di,word ptr Error
            mov   byte ptr es:[di],0      { No error.                       }
         @@Finish:
      end;

{ -TIMING clock }
{$S-}
procedure PITTimingStart;
begin
   Port[$43] := $34;                  { ch 0, lo/hi byte, mode 2, binary }
   Port[$40] := 0;
   Port[$40] := 0;
   PITChanged := true;
end;

procedure PITRestore;
begin
   if PITChanged then
      begin
         Port[$43] := $36;            { ch 0, lo/hi byte, mode 3, binary }
         Port[$40] := 0;
         Port[$40] := 0;
         PITChanged := false;
      end;
end;

function GetStamp : LongInt;
var
   Lo, Hi, IRR : byte;
   Cnt : word;
   T : LongInt;
begin
   asm cli end;
   T := MemL[$0040:$006C];            { BIOS tick count (18.2 per sec)  }
   Port[$43] := $00;                  { latch PIT channel 0             }
   Lo := Port[$40];
   Hi := Port[$40];
   Port[$20] := $0A;                  { PIC: read the request register  }
   IRR := Port[$20];
   asm sti end;
   Cnt := Word(Hi) * 256 + Lo;
   { Counter already wrapped but the tick interrupt is still pending }
   if (IRR and 1) <> 0 then T := T + 1;
   { mode 2: the count runs 0 (= 65536), 65535 ... 1 }
   GetStamp := (T shl 16) + ((LongInt(65536) - Cnt) and $FFFF);
end;
{$S+}

{ Pieces of FlipPageAndPalette / LoadVGAPalette, so the retrace wait and  }
{ the palette write can be timed separately.  Same instructions, in the   }
{ same order.  Only used with -TIMING.                                    }
procedure SetFlipRegister; assembler;
asm
  mov dx, $03D4
  mov al, $0C
  out dx, al
  inc dx
  in  al, dx
  or  al, al
  mov al, byte ptr [FlipVal]
  jz  @DoWrite
  xor al, al
@DoWrite:
  out dx, al
end;

procedure WaitVRetraceStart; assembler;
asm
  mov dx, $03DA
@WaitEnd:
  in al, dx
  test al, 8
  jnz @WaitEnd
@WaitStart:
  in al, dx
  test al, 8
  jz @WaitStart
end;

procedure WritePalette768; assembler;
asm
  push ds
  mov dx, $03C8
  xor al, al
  out dx, al
  inc dx
  mov si, word ptr PalPtr
  mov ax, word ptr PalPtr+2
  mov cx, word ptr [PalBytes]
  mov ds, ax
  cld
  rep outsb
  pop ds
end;
function IsValidVideo : boolean;
var
  tmp : boolean;
  tmpL1 : longint;
  tmpL2 : longint;
  tmpBig : longint;
  I : Integer;
   DBuff : Pointer;
   DSize : word;
   DError : byte;

begin
 MODEX_VIDEO := false;
 VGA16_VIDEO := false;
 tmp := (VideoHeader.ID[0] = 83) and (VideoHeader.ID[1]=80);
 tmp := tmp and (VideoHeader.ID[2]=82) and (VideoHeader.ID[3]=86);
 tmp := tmp and ((VideoHeader.VTYPE = 86) or (VideoHeader.VTYPE = 88));

 if tmp then
 begin
      BufferSize := VideoHeader.AUD_FRM_SIZE;
      tmpL1 := longint(BufferSize);
      if VideoHeader.X_FPS > 0 then
         tmpL2 := longint(VideoHeader.X_FPS)
      else
         tmpL2 := LongInt(VideoHeader.FPS) * 100;
      TmpBig := (tmpL1 * tmpL2) div 100;
      SampleRate := word(TmpBig);
      OrigSampleRate := SampleRate;
      { Older files may not fill in the frame size: default to 320x200 }
      if VideoHeader.FrmWidth = 0 then VideoHeader.FrmWidth := 320;
      if VideoHeader.FrmHeight = 0 then VideoHeader.FrmHeight := 200;
      tmpL1 := LongInt(VideoHeader.FrmWidth) * LongInt(VideoHeader.FrmHeight);
      VideoBytes := tmpL1;
      PalBytes := 768;
      FlipVal := $4B;
      PageOfs := 19200;
      if (VideoHeader.VTYPE=88) and (VideoHeader.BPP=4) then
         begin
            { VTYPE 88 with BPP 4 = 16 colour planar (BIOS mode 0Dh): width 320, 200 lines at most }
            if (VideoHeader.FrmWidth <> 320) or (VideoHeader.FrmHeight > 200) then
               tmp := false;
            VGA16_VIDEO := true;
            MODEX_VIDEO := true;
            PalBytes := 48;
            FlipVal := $20;
            PageOfs := $2000;
            VideoBytes := LongInt(VideoHeader.FrmWidth div 8) *
                          LongInt(VideoHeader.FrmHeight) * 4;
            XPlaneSize := word(VideoBytes div 4);
            XQSize := XPlaneSize DIV 4;
         end
      else if (VideoHeader.VTYPE=88) then
         begin
            MODEX_VIDEO := true;
            tmpBig := tmpL1 DIV 4;
            XPlaneSize := word(tmpBig);
            XQSize := XPlaneSize DIV 4;
         end
      else
         begin
            FrameBytes := word(tmpL1);
            XQSize := FrameBytes DIV 4;
         end;

      { Pick the screen height.  Mode 13h is always 200 lines.              }
      { Mode X: the Movie Maker marks the header, EXTRA[0] = 'X' and        }
      { EXTRA[1] = 0 for the 320 x 200 screen or 1 for the 320 x 240 screen. }
      { Without the 'X' marker (older files) fall back on the frame height: }
      { video taller than 150 lines uses the 240 line screen, shorter video }
      { stays on the 200 line screen.                                       }
      ScreenHeight := 200;
      if MODEX_VIDEO then
         begin
            if VideoHeader.EXTRA[0] = Ord('X') then
               begin
                  if VideoHeader.EXTRA[1] = 1 then ScreenHeight := 240;
               end
            else
               if VideoHeader.FrmHeight > 150 then ScreenHeight := 240;
         end;

      if VGA16_VIDEO then ScreenHeight := 200;

      { Center vertically. Mode X rows are 80 bytes, Mode 13h rows are 320. }
      if VideoHeader.FrmHeight < ScreenHeight then
         TopLines := (ScreenHeight - VideoHeader.FrmHeight) DIV 2
      else
         TopLines := 0;
      if VGA16_VIDEO then
         VidOffset := TopLines * 40
      else if MODEX_VIDEO then
         VidOffset := TopLines * 80
      else
         VidOffset := TopLines * 320;
 end;
 IsValidVideo := tmp;
end;
procedure CleanText; assembler;
asm
    { 1. Wait for the vertical retrace to begin to prevent screen tearing/flicker }
    mov     dx, 03DAh           { VGA Input Status Register 1 }
@WaitVBlankStart:
    in      al, dx
    test    al, 08h             { Check bit 3 (Vertical Retrace active?) }
    jnz     @WaitVBlankStart    { If already in retrace, wait for it to clear first }
@WaitVBlankEnd:
    in      al, dx
    test    al, 08h
    jz      @WaitVBlankEnd      { Wait until it turns ON (start of blanking) }

    { Blank the screen immediately using the Sequencer }
    mov     dx, 03C4h           { Sequencer Index Register }
    mov     al, 01h             { Index 1: Clocking Mode Register }
    out     dx, al
    inc     dx                  { 03C5h: Sequencer Data Register }
    in      al, dx
    or      al, 20h             { Set bit 5 (Screen Off) }
    out     dx, al

    { 3. Use BIOS to reset to standard 80x25 Color Text Mode (Mode 03h) }
    { This re-chains the video memory and restores default text fonts/registers. }
    mov     ax, 0003h           { AH = 00h (Set Video Mode), AL = 03h (80x25 Text) }
    int     10h

    { 4. Explicitly clear the VGA Sequencer's Screen Off bit }
    { (Some older or cloned BIOS chips fail to unblank the screen automatically) }
    mov     dx, 03C4h           { Sequencer Index Register }
    mov     al, 01h             { Index 1: Clocking Mode Register }
    out     dx, al
    inc     dx                  { 03C5h: Sequencer Data Register }
    in      al, dx
    and     al, 0DFh            { Clear bit 5 (Screen On) }
    out     dx, al
  end;
procedure ClearVRAM; assembler;
{ Blanks all 64K of VGA memory (all 4 planes in Mode X) so the bars above }
{ and below a centered video are black on both pages.                     }
asm
  mov dx, $03C4
  mov ax, $0F02
  out dx, ax
  mov ax, $A000
  mov es, ax
  xor di, di
  xor ax, ax
  mov cx, 32768
  cld
  rep stosw
end;

Procedure FrameUpdate; assembler;
   asm
     cld
     push ds
     { Load everything from the data segment BEFORE DS is changed }
     mov cx, [XQSize]
     mov di, word ptr ScrnPtr
     mov si, word ptr FrmPtr
     mov ax, word ptr FrmPtr+2
     mov bx, $A000
     mov es, bx
     mov ds, ax

     {rep MOVSD i386 Mov DoubleWord }
     db $66
     rep movsw

     pop ds
   end;
function ReadVideoHeader : boolean;
  begin
    HSize := 512;
    ReadBuffer(FileHandle, @VideoHeader, HSize, HError);
    ReadVideoHeader := IsValidVideo;
   end;
{ ---------------------------- BOOKMARKS (.MRK) ---------------------------- }
{ A .MRK file holds one LongInt: the frame number to resume from.           }

var
   OldInt24 : pointer;

{$IFOPT S+} {$S-} {$DEFINE STACKWAS} {$ENDIF}
procedure CritHandler(Flags, CS, IP, AX, BX, CX, DX, SI, DI, DS, ES, BP : Word);
interrupt;
{ DOS critical error (INT 24h) handler: always answer "Fail" (AL = 3) so a  }
{ read-only or write-protected drive never shows Abort, Retry, Fail?       }
begin
   AX := (AX and $FF00) or 3;
end;
{$IFDEF STACKWAS} {$S+} {$ENDIF}

procedure CritOn;
begin
   GetIntVec($24, OldInt24);
   SetIntVec($24, @CritHandler);
end;

procedure CritOff;
begin
   SetIntVec($24, OldInt24);
end;

procedure MakeMarkName;
{ Bookmark file = video file name with the extension changed to .MRK }
var
   i, dotpos : integer;
begin
   MarkName := FileStr;
   dotpos := 0;
   for i := 1 to Ord(MarkName[0]) do
      begin
         if MarkName[i] = '.' then dotpos := i;
         if (MarkName[i] = '\') or (MarkName[i] = ':') then dotpos := 0;
      end;
   if dotpos > 0 then MarkName[0] := Chr(dotpos - 1);
   MarkName := MarkName + '.MRK';
end;

function ReadBookmark : LongInt;
{ Returns the bookmarked frame number, or 0 if there is none (or it is bad). }
var
   F : File of LongInt;
   V : LongInt;
begin
   V := 0;
   CritOn;
   Assign(F, MarkName);
   {$I-}
   Reset(F);
   if IOResult = 0 then
      begin
         Read(F, V);
         if IOResult <> 0 then V := 0;
         Close(F);
         if IOResult <> 0 then V := 0;
      end;
   {$I+}
   CritOff;
   if (V < 0) or (V >= VideoHeader.NumFrames) then V := 0;
   ReadBookmark := V;
end;

function WriteBookmark(Frame : LongInt) : boolean;
{ Returns True only if the bookmark was really written. A read-only drive  }
{ (CD / DVD) just returns False, quietly.                                  }
var
   F : File of LongInt;
   OK : boolean;
begin
   OK := false;
   CritOn;
   Assign(F, MarkName);
   {$I-}
   Rewrite(F);
   if IOResult = 0 then
      begin
         Write(F, Frame);
         OK := (IOResult = 0);
         Close(F);
         if IOResult <> 0 then OK := false;
      end;
   {$I+}
   CritOff;
   WriteBookmark := OK;
end;

procedure DeleteBookmark;
var
   F : File;
begin
   CritOn;
   Assign(F, MarkName);
   {$I-}
   Erase(F);
   if IOResult <> 0 then ;
   {$I+}
   CritOff;
end;

procedure WriteTime(Frame : LongInt);
{ Prints h:mm:ss -- digits light gray, colons light red. }
var
   T, H, M, S : LongInt;
   a, b, c, txt : String[10];
   k : integer;
begin
   if VideoHeader.FPS > 0 then T := Frame div VideoHeader.FPS else T := 0;
   H := T div 3600;  T := T - H * 3600;
   M := T div 60;
   S := T - M * 60;
   Str(H, a);  Str(M, b);  Str(S, c);
   if M < 10 then b := '0' + b;
   if S < 10 then c := '0' + c;
   txt := a + ':' + b + ':' + c;
   for k := 1 to Ord(txt[0]) do
      begin
         if txt[k] = ':' then TextColor(12) else TextColor(7);
         Write(txt[k]);
      end;
end;

procedure WriteMarkInfo(Msg : String; Frame : LongInt);
{ "<Msg>: <frame> (h:mm:ss)" in the player's bookmark colors. }
begin
   TextColor(15); Write(' ', Msg);
   TextColor(12); Write(':');
   TextColor(10); Write(' ', Frame);
   TextColor(2);  Write(' (');
   WriteTime(Frame);
   TextColor(2);  Write(')');
end;

procedure KeyLine(Key, Action : String);
{ "KEY - Action" legend line.  Keys are right aligned in a 4 character    }
{ field so the dashes form a straight column.  With LegX > 0 the line is  }
{ placed at LegX,LegY (INFO screen), otherwise it is printed in the flow.  }
begin
   if LegX > 0 then
      begin
         GotoXY(LegX, LegY);
         Inc(LegY);
      end
   else
      Write('     ');
   if Ord(Key[0]) < 4 then Write(' ' : 4 - Ord(Key[0]));
   TextColor(10); Write(Key);
   TextColor(2);  Write(' - ');
   TextColor(7);
   if LegX > 0 then Write(Action) else Writeln(Action);
end;

procedure LegendGap;
begin
   if LegX > 0 then Inc(LegY) else Writeln;
end;

procedure ShowLegend(X, Y : integer);
{ The key legend.  X = 0: print at the cursor.  X > 0: INFO screen block. }
begin
   LegX := X;
   LegY := Y;
   KeyLine('SPC', 'Pause');
   KeyLine('F5', 'Loop');
   KeyLine('ESC', 'Exit');
   KeyLine('PGUP', 'FPS Up');
   KeyLine('PGDN', 'FPS Down');
   KeyLine('R', 'Original FPS');
   LegendGap;
   KeyLine(#24#25, 'Volume');
   LegX := 0;
end;
procedure ParseParms;
var
test : string;
   i : integer;
   GOODPARM : boolean;
begin
   for loop := 2 to ParamCount do
   begin
        GOODPARM := false;
        test := ParamStr(loop);

        { force parm to uppercase for comparison }
        for i := 1 to ord(test[0]) do
           if (ord(test[i]) > 96) and (ord(test[i])<123) then test[i] := char(ord(test[i])-32);

        if (test = '-P') or (test = '-PAUSE') then
          begin
             PAUSE_AT_END := true;
             GOODPARM := true;
             continue;
          end;
        if (test = '-STATS') or (test = '-INFO') then
        begin
           SHOW_STATS := true;
           GOODPARM := true;
           continue;
        end;
        if test = '-TIMING' then
        begin
           TIMING_ON := true;
           GOODPARM := true;
           continue;
        end;
        if test = '-LOOP' then
        begin
           LOOP_PLAY := true;
           GOODPARM := true;
           continue;
        end;
        if (test = '-NOBOOKMARK') or (test = '-NOBOOKMARKS') then
        begin
           NO_BOOKMARK := true;
           GOODPARM := true;
           continue;
        end;
        if Copy(test, 1, 6) = '-RING=' then
        begin
           Val(Copy(test, 7, 5), RingArg, i);
           if i <> 0 then RingArg := 0;
           GOODPARM := true;
           continue;
        end;
        if not GOODPARM then
          begin
             Writeln;
             TextColor(15);
             Writeln(' Bad Parameter ');
             TextColor(7);
             TextBackGround(0);
             for i := 0 to ParamCount do
               begin
                  if i = loop then
                     begin
                        TextColor(12);
                        Write(ParamStr(i),' ');
                        TextColor(15);
                     end
                  else
                   Write(ParamStr(i),' ')
               end;
             Writeln;
             Writeln;
             Halt(4);
          end;
    end;
end;

procedure ShowVideoStats;
var
   i : integer;
   Fmt1 : string;
   Fmt2 : string;
   Ch : char;
   TTotal : longint;
   THrs : longint;
   TMins : longint;
   TSecs : longint;

begin
   TextColor(15);
   TextBackground(1);
   ClrScr;

   GoToXY(2,2);
   Write('  SPV Video File: '); TextColor(13); Write(filestr);

   GoToXY(2,4);
   TextColor(15);
   Write('           VTYPE: '); TextColor(10); Write(VideoHeader.VTYPE);

   GoToXY(2,5);
   TextColor(15);
   Write('      FRAME TYPE: '); TextColor(2); Write('VGA ');

   TextColor(10);

   if VideoHeader.VTYPE = 86 then
       Write('Mode 13h')
   else if (VideoHeader.VTYPE = 88) and (VideoHeader.BPP = 4) then
       Write('Mode 0Dh, 16 colour planar')
   else
      Write('Mode X');

   GoToXY(2,7);
   TextColor(15);
   Write('    TOTAL Frames: '); TextColor(14); Write(VideoHeader.NumFrames);


   GotoXY(2,8);
   TextColor(15);
   Write('      Frame Rate: '); TextColor(14);
   if VideoHeader.X_FPS > 0 then
      begin
         Str(VideoHeader.X_FPS, Fmt1);
         Fmt2[0] := #5;
         for i := 1 to 2 do Fmt2[i] := Fmt1[i];
         Fmt2[3] := '.';
         for i := 3 to 4 do Fmt2[i+1] := Fmt1[i];
         Write(Fmt2);
      end
   else
      Write(VideoHeader.FPS);
   TextColor(12); Write(' fps');

  if VideoHeader.X_FPS > 0 then
      TTotal := ((VideoHeader.NumFrames * 100) DIV VideoHeader.X_FPS)
   else
      TTotal := VideoHeader.NumFrames DIV VideoHeader.FPS;

  THrs := TTotal DIV 3600;
  str(THrs,Fmt1);
  if Fmt1[0] = #1 then
     begin
       Fmt1[2] := Fmt1[1];
       Fmt1[1] := '0';
       Fmt1[0] := #2;
     end;

  TTotal := TTotal - (THrs * 3600);
  TMins := TTotal DIV 60;
  str(TMins,Fmt2);
  if Fmt2[0] = #1 then
     begin
       Fmt2[2] := Fmt2[1];
       Fmt2[1] := '0';
       Fmt2[0] := #2;
     end;
  TTotal := TTotal - (TMins * 60);
  TSecs := TTotal;

   GoToXY(2,9);
   TextColor(15);
   Write('       Play Time: ');
   TextColor(11); Write(Fmt1); TextColor(2); Write(':');
   TextColor(11); Write(Fmt2); TextColor(2); Write(':');
   TextColor(11);
   if TSecs < 10 then Write('0');
   Write(TSecs);


   GoToXY(2,11);
   TextColor(15);
   Write('     FRAME Width: '); TextColor(14); Write(VideoHeader.FrmWidth);
   GoToXY(2,12);
   TextColor(15);
   Write('    FRAME Height: '); TextColor(14); Write(VideoHeader.FrmHeight);

   GotoXY(2,14);
   TextColor(15);
   Write('Audio Chunk size: '); TextColor(14); Write(VideoHeader.AUD_FRM_SIZE);
   textcolor(12); Write(' bytes');

   TextColor(15);
   GotoXY(2,15);
   Write(' PCM Sample rate: '); TextColor(14); Write(SampleRate);
   textcolor(12); Write(' hz');

   { Key legend for playback, on the right half of the screen. }
   GotoXY(47,4);
   TextColor(15); Write('Keys During Playback');
   GotoXY(47,5);
   TextColor(2);  Write('--------------------');
   ShowLegend(47, 7);

   GotoXY(4,17);
   TextColor(15); Write('['); TextColor(10); Write('ESC'); TextColor(15); Write(']');
   Textcolor(12); Write(' - '); TextColor(7); Write('Exit to DOS'); TextColor(4); Write('.');

   TextColor(15);
   GotoXY(4,19);
   Writeln('Press any other Key to play the Video.');

   while not KeyPressed do;
   Ch := ReadKey;
   FlushKeys;
   if Ch = #27 then
   begin
     NormVideo;
     Halt(0);
   end;
end;

procedure SetVolume(Level : integer);
{ The mixer only uses bits 7-3 of its master volume registers (32 steps),  }
{ so volume is kept as a 0..31 level and written as Level * 8.  Stepping   }
{ with SB_VolumeUp(2) fails: the read-back value + 2 is rounded straight   }
{ back down by the hardware, so it never rises (it only worked downward).  }
begin
   if Level < 0 then Level := 0;
   if Level > 31 then Level := 31;
   Volume := Level;
   SB_SetMasterVolume(byte(Level * 8), byte(Level * 8));
end;

procedure VolumeUp;
begin
   SetVolume(Volume + 1);
end;

procedure VolumeDown;
begin
   SetVolume(Volume - 1);
end;

{ ======================================================================== }
{  Mode X copy to the hidden page.  Parameters are globals (CopyB1, CopyB2, }
{  CopyDst) so it can run inside the interrupt.  Same plane order as the    }
{  old ReadX_BUFFER: B1 = planes 0,1   B2 = planes 2,3.                    }
{ ======================================================================== }
procedure XCopyToVRAM; assembler;
asm
  push ds
  push bp
  cld
  mov  bx, word ptr [XQSize]
  mov  bp, word ptr [CopyDst]
  mov  dx, $A000
  mov  es, dx
  mov  ax, word ptr [CopyB2+2]
  push ax
  mov  ax, word ptr [CopyB2]
  push ax
  lds  si, dword ptr [CopyB1]
  { plane 0 }
  mov  dx, $03C4
  mov  ax, $0102
  out  dx, ax
  mov  di, bp
  mov  cx, bx
  db $66
  rep movsw
  { plane 1 }
  mov  ax, $0202
  out  dx, ax
  mov  di, bp
  mov  cx, bx
  db $66
  rep movsw
  { planes 2 and 3 come from the second buffer }
  pop  si
  pop  ds
  mov  ax, $0402
  out  dx, ax
  mov  di, bp
  mov  cx, bx
  db $66
  rep movsw
  mov  ax, $0802
  out  dx, ax
  mov  di, bp
  mov  cx, bx
  db $66
  rep movsw
  pop  bp
  pop  ds
end;

{ ======================================================================== }
{  VTYPE 88, BPP 4: 16 colour planar video in BIOS mode 0Dh (320 x 200, 4 planes,  }
{  40 bytes per row).  Frame = 4 planes one after the other, so the Mode X  }
{  copy routine above does the work (planes 0,1 from B1, planes 2,3 from    }
{  B2).  Pages: 0 and $2000, flipped through CRTC register 0Ch.             }
{ ======================================================================== }
procedure SetModeVGA16; assembler;
asm
  mov  ax, $000D
  int  $10
  { graphics controller: write mode 0, no set/reset, bit mask FF }
  mov  dx, $03CE
  mov  ax, $0005
  out  dx, ax
  mov  ax, $0001
  out  dx, ax
  mov  ax, $0003
  out  dx, ax
  mov  ax, $FF08
  out  dx, ax
  { attribute palette registers 0..15 = 0..15, so colour n is DAC entry n }
  mov  dx, $03DA
  in   al, dx
  mov  dx, $03C0
  xor  bl, bl
@Pal16:
  mov  al, bl
  out  dx, al
  out  dx, al
  inc  bl
  cmp  bl, 16
  jb   @Pal16
  mov  al, $14                 { colour select = 0 }
  out  dx, al
  xor  al, al
  out  dx, al
  mov  al, $20                 { video on }
  out  dx, al
end;

{ ======================================================================== }
{  Memory                                                                  }
{ ======================================================================== }
{$F+}
function HeapFail(Size : word) : integer;
{ Make GetMem return nil instead of stopping with runtime error 203. }
begin
   HeapFail := 1;
end;
{$F-}

function AllocVid(var P : pointer; BSize : word) : boolean;
{ Buffer start aligned to 4 bytes (fast 32 bit moves). }
var Raw : pointer;
begin
   GetMem(Raw, BSize + 3);
   if Raw = nil then
      begin
         P := nil;
         AllocVid := false;
      end
   else
      begin
         P := Ptr(Seg(Raw^), (Ofs(Raw^) + 3) and $FFFC);
         AllocVid := true;
      end;
end;

function LinPtr(L : LongInt) : pointer;
begin
   LinPtr := Ptr(word(L shr 4), word(L and 15));
end;

function AudPtr(Slot : integer) : pointer;
{ Start of audio slot Slot inside the DMA buffer. }
begin
   AudPtr := LinPtr(AudLin + LongInt(Slot) * BufferSize);
end;

procedure SilenceSlot(Slot : integer);
var P : pointer;
begin
   P := AudPtr(Slot);
   FillChar(P^, BufferSize, $80);          { unsigned 8 bit silence }
end;

function RecPos(R : LongInt) : LongInt;
{ File offset of the start of record R (its audio chunk). }
begin
   RecPos := 512 + LongInt(Prime) * BufferSize + R * RecSize;
end;

procedure AllocateRings;
var
   D, i : integer;
   FrameSz, L : LongInt;
   SlotBytes : LongInt;
   Okay : boolean;
begin
   HeapError := @HeapFail;

   { ---- audio: K = D+1 slots in one DMA buffer, at most 65000 bytes ---- }
   D := RING_FRAMES;
   if RingArg > 0 then D := RingArg;
   if D < 2 then D := 2;
   if D > MAX_RING then D := MAX_RING;
   while (D > 2) and (LongInt(D + 1) * BufferSize > 65000) do Dec(D);
   if LongInt(D + 1) * BufferSize > 65000 then
      begin
         Writeln('Audio chunk of ', BufferSize, ' bytes is too big for the ring buffer.');
         Halt(5);
      end;
   RingK := D + 1;
   AudTotal := word(LongInt(RingK) * BufferSize);
   SB_MakeDMABuffer(AudBase, word((AudTotal + 31) div 16));
   if AudBase = nil then
      begin
         Writeln('Unable to allocate the audio DMA buffer.');
         Halt(5);
      end;
   AudLin := LongInt(Seg(AudBase^)) * 16 + Ofs(AudBase^);
   if (AudLin and $FFFF) + AudTotal > $10000 then
      begin
         Writeln('The audio DMA buffer crosses a 64K page boundary.');
         Halt(5);
      end;
   FillChar(AudBase^, AudTotal, $80);

   { ---- video geometry (as the old AllocateSPVBuffers) ---- }
   FrameSz := VideoBytes;
   ScrnPtr := Ptr($A000, VidOffset);
   if MODEX_VIDEO then
      begin
         XScrn_2 := ScrnPtr;
         XScrn_1 := Ptr($A000, PageOfs + VidOffset);
         if VideoHeader.FrmHeight <= 200 then
            begin
               USE_TWO_BUFFS := false;
               X_BuffSize := word(FrameSz);          { whole frame, one read }
            end
         else
            begin
               USE_TWO_BUFFS := true;
               X_BuffSize := word(FrameSz div 2);    { two half frame reads  }
            end;
      end;
   SlotBytes := FrameSz + PalBytes + 32;

   { ---- video slots: as many as asked for, as memory allows ---- }
   RingD := 0;
   for i := 0 to D - 1 do
      begin
         if (i >= 2) and (MemAvail < SlotBytes + 12000) then break;
         Okay := true;
         GetMem(PRing[i], PalBytes);
         if PRing[i] = nil then Okay := false;
         if Okay then
            begin
               if MODEX_VIDEO then
                  begin
                     if USE_TWO_BUFFS then
                        begin
                           Okay := AllocVid(VRing[i], X_BuffSize);
                           if Okay then Okay := AllocVid(VRing2[i], X_BuffSize);
                        end
                     else
                        begin
                           Okay := AllocVid(VRing[i], X_BuffSize);
                           if Okay then
                              VRing2[i] := Ptr(Seg(VRing[i]^),
                                               Ofs(VRing[i]^) + (X_BuffSize div 2));
                        end;
                  end
               else
                  Okay := AllocVid(VRing[i], FrameBytes);
            end;
         if not Okay then break;
         RingD := i + 1;
      end;
   if RingD < 2 then
      begin
         Writeln('Not enough memory for the video read-ahead buffers.');
         Halt(5);
      end;

   { ---- read size per DOS call ---- }
   L := 0;
   ChunkSz := 65000;                  { whole frame in one DOS read }
end;

{ ======================================================================== }
{  Sound Blaster DSP / DMA / interrupt, auto-init                           }
{ ======================================================================== }
procedure DSPWrite(B : byte);
begin
   while (Port[WritePort] and $80) <> 0 do ;
   Port[WritePort] := B;
end;

function DSPRead : byte;
begin
   while (Port[DataPort] and $80) = 0 do ;
   DSPRead := Port[ReadPort];
end;

function TimeConstant(Rate : word) : byte;
{ Nearest divisor: the DSP plays 1000000 / (256 - tc) samples per second. }
var Dv : LongInt;
begin
   Dv := (1000000 + (LongInt(Rate) div 2)) div Rate;
   if Dv > 255 then Dv := 255;
   if Dv < 1 then Dv := 1;
   TimeConstant := byte(256 - Dv);
end;

procedure SetDSPRate;
begin
   if SB16_EXACT and (DSPMajor >= 4) then
      begin
         DSPWrite($41);                  { SB16: exact output rate }
         DSPWrite(Hi(SampleRate));
         DSPWrite(Lo(SampleRate));
      end
   else
      begin
         DSPWrite($40);                  { time constant }
         DSPWrite(TimeConstant(SampleRate));
      end;
end;

procedure ApplyRate;
{ PGUP / PGDN / R while playing. }
begin
   if AudioRunning then SetDSPRate;
end;

procedure AI_InitDMA;
{ 8237 channel: single mode, auto-init, memory -> device, over the whole ring. }
var
   Ch, Page : byte;
   Off : word;
begin
   Ch := SB_DMAChannel;
   Page := byte(AudLin shr 16);
   Off := word(AudLin and $FFFF);
   Port[$0A] := Ch + 4;                    { mask the channel          }
   Port[$0C] := 0;                         { clear byte pointer        }
   Port[$0B] := $58 + Ch;                  { single, auto-init, read   }
   Port[Ch shl 1] := Lo(Off);
   Port[Ch shl 1] := Hi(Off);
   case Ch of
      0 : Port[$87] := Page;
      1 : Port[$83] := Page;
      2 : Port[$81] := Page;
      3 : Port[$82] := Page;
   end;
   Port[(Ch shl 1) + 1] := Lo(AudTotal - 1);
   Port[(Ch shl 1) + 1] := Hi(AudTotal - 1);
   Port[$0A] := Ch;                        { unmask                    }
end;

procedure StartAudioHW(NewISR : pointer);
{ Hooks the interrupt and starts the endless DMA / DSP transfer. }
begin
   SB_Speaker(1);
   GetIntVec(SB_Int, OldSBVec);
   SetIntVec(SB_Int, NewISR);
   ISRInstalled := true;
   Port[$21] := Port[$21] and not (1 shl (SB_Int - 8));
   AI_InitDMA;
   SetDSPRate;
   DSPWrite($48);                          { block size = one audio chunk }
   DSPWrite(Lo(BufferSize - 1));
   DSPWrite(Hi(BufferSize - 1));
   DSPWrite($1C);                          { 8 bit auto-init DMA playback }
   AudioRunning := true;
end;

procedure StopAudio;
begin
   if ISRInstalled then
      begin
         Port[$21] := Port[$21] or (1 shl (SB_Int - 8));    { mask the IRQ }
         SetIntVec(SB_Int, OldSBVec);
         ISRInstalled := false;
      end;
   if AudioRunning then
      begin
         DSPWrite($D0);                    { halt the DMA transfer         }
         DSPWrite($DA);                    { leave auto-init mode          }
         Port[$0A] := SB_DMAChannel + 4;   { mask the DMA channel          }
         AudioRunning := false;
         SB_Speaker(0);
         SB_DSPReset(SB_Base);
      end;
end;

{$F+}
procedure RingExit;
{ ExitProc: put the vector / DSP / timer back even after a runtime error. }
begin
   ExitProc := OldExitProc;
   StopAudio;
   PITRestore;
end;
{$F-}

{ ======================================================================== }
{  Putting a record on the screen                                           }
{ ======================================================================== }
{$S-}
function ShowRecord13(F : LongInt) : boolean;
{ Mode 13h.  False if record F is not (completely) in its slot. }
var
   Slot : integer;
   Lead : integer;
begin
   ShowRecord13 := false;
   Slot := integer(F mod RingD);
   if SlotValid[Slot] and (SlotRec[Slot] = word(F)) then
      begin
         Lead := integer(LastRead - word(F));
         if Lead < StLeadMin then StLeadMin := Lead;
         StLeadSum := StLeadSum + Lead;
         PalPtr := PRing[Slot];
         FrmPtr := VRing[Slot];
         WaitVRetraceStart;
         WritePalette768;
         FrameUpdate;
         Inc(StShown);
         ShowRecord13 := true;
      end;
end;

function ShowRecordX(F : LongInt) : boolean;
{ Mode X: copy into the hidden page, flip, palette in the retrace, swap. }
var
   Slot : integer;
   Lead : integer;
   T : pointer;
begin
   ShowRecordX := false;
   Slot := integer(F mod RingD);
   if SlotValid[Slot] and (SlotRec[Slot] = word(F)) then
      begin
         Lead := integer(LastRead - word(F));
         if Lead < StLeadMin then StLeadMin := Lead;
         StLeadSum := StLeadSum + Lead;
         CopyB1 := VRing[Slot];
         CopyB2 := VRing2[Slot];
         CopyDst := Ofs(XScrn_1^);
         XCopyToVRAM;
         SetFlipRegister;
         WaitVRetraceStart;
         PalPtr := PRing[Slot];
         WritePalette768;
         T := XScrn_1;
         XScrn_1 := XScrn_2;
         XScrn_2 := T;
         Inc(StShown);
         ShowRecordX := true;
      end;
end;

function ShowOne(F : LongInt) : boolean;
begin
   if MODEX_VIDEO then ShowOne := ShowRecordX(F)
   else ShowOne := ShowRecord13(F);
end;

{ ------------------------------------------------------------------------ }
{ Interrupt work.  Runs with interrupts on, never calls DOS or the BIOS.     }
{ Counts every audio block; shows the frame that belongs to the newest one.  }
{ ------------------------------------------------------------------------ }
procedure Work13;
var
   Cur, D : word;
   F, T0, T1 : LongInt;
begin
   asm sti end;
   if TIMING_ON then T0 := GetStamp;
   Cur := Ev;
   D := Cur - DoneEv;
   DoneEv := Cur;
   ShowRec := ShowRec + D;
   F := ShowRec;
   if D > 1 then StLate := StLate + (D - 1);
   if (F >= Base) and (F < NumRecs) then
      if not ShowRecord13(F) then Inc(StLate);
   ShEv := Cur;
   if TIMING_ON then
      begin
         T1 := GetStamp - T0;
         Inc(StEvN);
         StEvSum := StEvSum + T1;
         if T1 > StEvMax then StEvMax := T1;
      end;
end;

procedure WorkX;
var
   Cur, D : word;
   F, T0, T1 : LongInt;
begin
   asm sti end;
   if TIMING_ON then T0 := GetStamp;
   Cur := Ev;
   D := Cur - DoneEv;
   DoneEv := Cur;
   ShowRec := ShowRec + D;
   F := ShowRec;
   if D > 1 then StLate := StLate + (D - 1);
   if (F >= Base) and (F < NumRecs) then
      if not ShowRecordX(F) then Inc(StLate);
   ShEv := Cur;
   if TIMING_ON then
      begin
         T1 := GetStamp - T0;
         Inc(StEvN);
         StEvSum := StEvSum + T1;
         if T1 > StEvMax then StEvMax := T1;
      end;
end;
{$S+}

{ Interrupt entry points.  A second block interrupt while the first one is   }
{ still working (InIsr) is only counted.                                     }
{$F+}
procedure ISR13h; assembler;
asm
   push ax
   push bx
   push cx
   push dx
   push si
   push di
   push bp
   push ds
   push es
   mov  ax, seg @Data
   mov  ds, ax
   mov  dx, word ptr [DataPort]
   in   al, dx                      { acknowledge the SB                }
   mov  al, 20h
   out  20h, al                     { end of interrupt                  }
   inc  word ptr [Ev]
   cmp  byte ptr [InIsr], 0
   jne  @Nested
   mov  byte ptr [InIsr], 1
{$IFDEF OWNSTACK}
   mov  word ptr [SaveSS], ss
   mov  word ptr [SaveSP], sp
   mov  ax, ds
   mov  ss, ax
   mov  sp, offset IsrStack + ISR_STACK_SIZE
{$ENDIF}
   cld
   call Work13
{$IFDEF OWNSTACK}
   cli
   mov  ss, word ptr [SaveSS]
   mov  sp, word ptr [SaveSP]
{$ENDIF}
   mov  byte ptr [InIsr], 0
@Nested:
   pop  es
   pop  ds
   pop  bp
   pop  di
   pop  si
   pop  dx
   pop  cx
   pop  bx
   pop  ax
   iret
end;

procedure ISRModeX; assembler;
asm
   push ax
   push bx
   push cx
   push dx
   push si
   push di
   push bp
   push ds
   push es
   mov  ax, seg @Data
   mov  ds, ax
   mov  dx, word ptr [DataPort]
   in   al, dx
   mov  al, 20h
   out  20h, al
   inc  word ptr [Ev]
   cmp  byte ptr [InIsr], 0
   jne  @Nested
   mov  byte ptr [InIsr], 1
{$IFDEF OWNSTACK}
   mov  word ptr [SaveSS], ss
   mov  word ptr [SaveSP], sp
   mov  ax, ds
   mov  ss, ax
   mov  sp, offset IsrStack + ISR_STACK_SIZE
{$ENDIF}
   cld
   call WorkX
{$IFDEF OWNSTACK}
   cli
   mov  ss, word ptr [SaveSS]
   mov  sp, word ptr [SaveSP]
{$ENDIF}
   mov  byte ptr [InIsr], 0
@Nested:
   pop  es
   pop  ds
   pop  bp
   pop  di
   pop  si
   pop  dx
   pop  cx
   pop  bx
   pop  ax
   iret
end;
{$F-}

{ ======================================================================== }
{  Reading                                                                  }
{ ======================================================================== }
procedure ReadVideoPart(Dest : pointer; Total : word);
{ Reads Total bytes in pieces of at most ChunkSz bytes. }
var
   Done, Want, N : word;
   P : pointer;
begin
   Done := 0;
   while (Done < Total) and not ReadFail do
      begin
         Want := Total - Done;
         if Want > ChunkSz then Want := ChunkSz;
         N := Want;
         P := Ptr(Seg(Dest^), Ofs(Dest^) + Done);
         ReadBuffer(FileHandle, P, N, HError);
         if (HError <> 0) or (N <> Want) then ReadFail := true
         else Done := Done + N;
      end;
end;

procedure ReadRecord(R : LongInt);
{ The file pointer is at the start of record R: audio chunk, frame, palette. }
var
   Slot, ASlot : integer;
   ASize : word;
   P : pointer;
   T0 : LongInt;
begin
   if TIMING_ON then
      begin
         T0 := GetStamp;
      end;
   Slot := integer(R mod RingD);
   SlotValid[Slot] := false;
   ASlot := integer((R + Prime - Base) mod RingK);
   P := AudPtr(ASlot);
   ASize := BufferSize;
   ReadBuffer(FileHandle, P, ASize, HError);
   if (HError <> 0) or (ASize <> BufferSize) then ReadFail := true;
   if not ReadFail then
      begin
         if MODEX_VIDEO then
            begin
               ReadVideoPart(VRing[Slot], X_BuffSize);
               if USE_TWO_BUFFS then ReadVideoPart(VRing2[Slot], X_BuffSize);
            end
         else
            ReadVideoPart(VRing[Slot], FrameBytes);
      end;
   if not ReadFail then ReadVideoPart(PRing[Slot], PalBytes);
   if not ReadFail then
      begin
         SlotRec[Slot] := word(R);
         SlotValid[Slot] := true;
         LastRead := word(R);
      end;
   if TIMING_ON then
      begin
         T0 := GetStamp - T0;
         Inc(StRecN);
         StRecSum := StRecSum + T0;
         if T0 > StRecMax then StRecMax := T0;
      end;
end;

{ ======================================================================== }
{  Playback control                                                         }
{ ======================================================================== }
procedure UpdateEv;
{ Ev / ShEv are 16 bit counters; keep long versions here. }
var D : word;
begin
   D := Ev - word(EvL);
   EvL := EvL + D;
   D := ShEv - word(ShLong);
   ShLong := ShLong + D;
end;

procedure StartPlayback(StartRec : LongInt; var NextRec : LongInt);
{ Fills the read-ahead buffers, then starts the audio.  The first interrupt   }
{ comes one audio chunk later.                                              }
var
   i : integer;
   P : LongInt;
   E : byte;
   ASize : word;
   AP : pointer;
begin
   Base := StartRec;
   Ev := 0;  DoneEv := 0;  ShEv := 0;  EvL := 0;  ShLong := 0;  InIsr := 0;
   ShowRec := Base - Prime;
   LastRead := word(Base - 1);
   for i := 0 to MAX_RING - 1 do SlotValid[i] := false;
   ReadFail := false;
   FillChar(AudBase^, AudTotal, $80);

   { With a leading chunk, chunk number Base is the first one played: it sits }
   { at the head of record Base-1 (or at the start of the data for Base = 0). }
   if Prime = 1 then
      begin
         if Base = 0 then P := 512 else P := RecPos(Base - 1);
         FileSeek(FileHandle, P, 0, P, E);
         ASize := BufferSize;
         AP := AudPtr(0);
         ReadBuffer(FileHandle, AP, ASize, HError);
         if (E <> 0) or (HError <> 0) or (ASize <> BufferSize) then ReadFail := true;
      end;
   P := RecPos(Base);
   FileSeek(FileHandle, P, 0, P, E);

   NextRec := Base;
   while (NextRec < NumRecs) and (NextRec - Base < RingD) and not ReadFail do
      begin
         ReadRecord(NextRec);
         if not ReadFail then Inc(NextRec);
      end;
   if ReadFail then
      begin
         NumRecs := NextRec;
         ReadFail := false;
      end;

   { Without a leading chunk the first frame goes up with the first audio. }
   if (Prime = 0) and (NextRec > Base) then ShowOne(Base);

   PauseAcc := 0;
   if TIMING_ON then RunStart := GetStamp;
   if MODEX_VIDEO then StartAudioHW(@ISRModeX)
   else StartAudioHW(@ISR13h);
end;

procedure SkipAhead(var NextRec : LongInt);
{ The disk fell behind: the audio block of record NextRec has already started. }
{ Jump to a record whose block is still 2 blocks away; the blocks in between  }
{ play silence.                                                              }
var
   NewRec, B, LastB, P : LongInt;
   E : byte;
begin
   NewRec := Base - Prime + EvL + 2;
   if NewRec >= NumRecs then
      begin
         StSkipped := StSkipped + (NumRecs - NextRec);
         NextRec := NumRecs;
         LastB := NumRecs + Prime - Base;
      end
   else
      begin
         StSkipped := StSkipped + (NewRec - NextRec);
         LastB := NewRec + Prime - Base - 1;
         P := RecPos(NewRec);
         FileSeek(FileHandle, P, 0, P, E);
         NextRec := NewRec;
      end;
   if LastB > EvL + RingK - 1 then LastB := EvL + RingK - 1;
   B := EvL + 1;
   while B <= LastB do
      begin
         SilenceSlot(integer(B mod RingK));
         Inc(B);
      end;
end;

procedure RateUp;
begin
   SampleRate := SampleRate + 100;
   if SampleRate > 44100 then SampleRate := 44100;
end;

procedure RateDown;
begin
   SampleRate := SampleRate - 100;
   if SampleRate < 5000 then SampleRate := 5000;
end;

procedure DoPause;
var
   Ch : char;
   T : LongInt;
begin
   if TIMING_ON then T := GetStamp;
   DSPWrite($D0);                        { halt the audio transfer }
   repeat
      Ch := ReadKey;
      if Ch = #0 then
         begin
            ReadKey;                     { swallow the scan code }
            Ch := #1;
         end;
   until (Ch = #32) or (Ch = #27);
   if Ch = #27 then USER_QUIT := true;
   DSPWrite($D4);                        { continue }
   if TIMING_ON then PauseAcc := PauseAcc + (GetStamp - T);
end;

procedure HandleKeys;
var Ch : char;
begin
   if KeyPressed then
      begin
         Ch := ReadKey;
         if Ch = #0 then
            begin
               Ch := ReadKey;              { extended key (scan code) }
               case Ch of
                  #73 : begin RateUp; ApplyRate; end;      { PGUP }
                  #81 : begin RateDown; ApplyRate; end;    { PGDN }
                  #63 : LOOP_PLAY := true;                 { F5   }
                  #72 : VolumeUp;                          { UP   }
                  #80 : VolumeDown;                        { DOWN }
               end;
            end
         else
            case Ch of
               #27 : USER_QUIT := true;
               #32 : DoPause;
               #114, #82 : begin SampleRate := OrigSampleRate; ApplyRate; end;
            end;
      end;
end;

procedure PlayRun(StartRec : LongInt);
{ Plays from record StartRec until the end of the file or ESC. }
var
   NextRec, nd, EndEv : LongInt;
   Silenced, Finished : boolean;
   T : LongInt;
begin
   StartPlayback(StartRec, NextRec);
   Silenced := false;
   Finished := false;
   while (not USER_QUIT) and (not Finished) do
      begin
         UpdateEv;
         HandleKeys;
         EndEv := NumRecs + Prime - Base;             { block after the last one }
         if NextRec < NumRecs then
            begin
               nd := NextRec + Prime - Base;          { block this record plays in }
               if nd <= EvL then
                  SkipAhead(NextRec)
               else if nd - ShLong <= RingD then
                  begin
                     ReadRecord(NextRec);
                     if ReadFail then
                        begin
                           NumRecs := NextRec;        { play what we have }
                           ReadFail := false;
                        end
                     else
                        Inc(NextRec);
                  end;
            end
         else
            if (not Silenced) and (EvL >= EndEv - 1) then
               begin
                  { last block is playing: the next one must be silent }
                  SilenceSlot(integer(EndEv mod RingK));
                  Silenced := true;
               end;
         if EvL >= EndEv then Finished := true;
      end;

   UpdateEv;
   if TIMING_ON then
      begin
         T := GetStamp;
         StRunSum := StRunSum + (T - RunStart - PauseAcc);
      end;
   StopAudio;
   StBlocks := StBlocks + EvL;
   CurrentFrame := ShowRec + 1;
   if CurrentFrame < Base then CurrentFrame := Base;
   if CurrentFrame > NumRecs then CurrentFrame := NumRecs;
   if Finished then CurrentFrame := NumRecs;
end;

procedure ProgramCleanUp;
begin
   PITRestore;
   StopAudio;
   SB_Speaker(0);
   if PAUSE_AT_END then
      while not KeyPressed do;
   CleanText;
end;

{ ======================================================================== }
{  -TIMING report                                                           }
{ ======================================================================== }
procedure ShowTiming;
var
   FileFps, RunS, X, Y : Real;
   VB, AB, RB : LongInt;
begin
   Writeln;
   TextColor(15);
   Write(' TIMING  ', TMode, '  ring player PLAYSP-I');
   TextColor(7);
   Writeln;
   VB := VideoBytes;
   AB := BufferSize;
   RB := VB + AB + PalBytes;
   if VideoHeader.X_FPS > 0 then FileFps := VideoHeader.X_FPS / 100.0
   else FileFps := VideoHeader.FPS;
   Writeln('  frame ', VideoHeader.FrmWidth, ' x ', VideoHeader.FrmHeight,
           ' on a ', ScreenHeight, ' line screen,  record ', RB, ' bytes');
   if FileFps > 0 then
      Writeln('  file rate ', FileFps:0:2, ' fps = ', RB * FileFps / 1024.0:0:1,
              ' KB/s needed  (KB = 1024)');
   Writeln('  ring: ', RingD, ' video slots, ', RingK, ' audio slots of ', BufferSize,
           ' bytes (DMA buffer ', AudTotal, ' bytes)');
   RunS := StRunSum / 1193182.0;
   if RunS <= 0 then
      begin
         Writeln('  (no play time was measured)');
         Exit;
      end;
   Writeln;
   Writeln('  play time          ', RunS:8:2, ' s');
   Writeln('  audio blocks       ', StBlocks:8, '   = ', StBlocks / RunS:0:2,
           ' per s   (audio rate check: ', StBlocks / RunS * BufferSize:0:0, ' Hz)');
   Writeln('  frames shown       ', StShown:8, '   = ', StShown / RunS:0:2, ' fps');
   Writeln('  frames late/missed ', StLate:8, '   (not read in time, or events merged)');
   Writeln('  records skipped    ', StSkipped:8, '   (disk too slow: audio of these is silent)');
   Writeln;
   if StRecN > 0 then
      begin
         X := StRecSum / StRecN / 1193.182;
         Writeln('  record read avg    ', X:8:2, ' ms   max ', StRecMax / 1193.182:0:2, ' ms',
                 '   = ', (RB / 1024.0) / (X / 1000.0):0:0, ' KB/s');
      end;
   if StEvN > 0 then
      begin
         Writeln('  interrupt work avg ', StEvSum / StEvN / 1193.182:8:2, ' ms   max ',
                 StEvMax / 1193.182:0:2, ' ms   busy ',
                 StEvSum / 1193182.0 / RunS * 100.0:0:1, ' % of the time');
      end;
   if StShown > 0 then
      Writeln('  read-ahead at show ', StLeadSum / StShown:8:2, ' records avg, min ',
              StLeadMin, '   (0 = frame was only just read)');
   Writeln;
end;

label
 fileretry;
var FileTrys : integer;
    VolL, VolR : byte;
    MarkSaved : boolean;
    StartRec, FSize, PP, Avail : LongInt;
    SE : byte;
    Ended : boolean;

Begin
   PAUSE_AT_END := false;
   TIMING_ON := false;
   NO_BOOKMARK := false;
   LOOP_PLAY := false;
   USER_QUIT := false;
   StartFrame := 0;
   FileTrys := 0;
   RingArg := 0;
   StLeadMin := 32767;
   ISRInstalled := false;
   AudioRunning := false;
   ClrScr;

   { If no command line parameters, output instructions and exit. }
   If (ParamCount = 0)
      then
         Begin
            Instructions;
            Halt(1);
         end;

   if ParamCount > 1 then ParseParms;

   { Convert Pascal-style filename string to null-terminated. }
   FileStr := ParamStr(1);
   For Loop := 1 to Ord(FileStr[0]) do
      FileName[Loop] := FileStr[Loop];
   FileName[Ord(FileStr[0])+1] := #0;     { Null tail. }
fileretry:
   asm
      push  ds                         { Can't modify ds.                   }
      mov   ax,seg FileName
      mov   ds,ax
      mov   dx,offset FileName         { ds:dx -> ASCIZ filename.           }
      mov   ax,3D00h
      int   21h                        { DOS - open file.                   }
      jnc   @@Success
      @@Fail:
         mov   [ReadError],al          { Return the error code.             }
         jmp   @@Finish
      @@Success:
         mov   [FileHandle],ax         { Return the file handle.            }
         mov   [ReadError],0           { No error.                          }
      @@Finish:
      pop   ds
   end;

   If (ReadError <> 0)
      then
         Begin
            if FileTrys = 0 then
             begin
               FileStr := FileStr + '.SPV';
               For Loop := 1 to Ord(FileStr[0]) do
               FileName[Loop] := FileStr[Loop];
               FileName[Ord(FileStr[0])+1] := #0;     { Null tail. }
               Inc(FileTrys);
               goto fileretry;
             end;

            Writeln(' Invalid filename: ',Paramstr(1));
            Halt(2);
         end;

   If not ReadVideoHeader then
     begin
        Writeln;
        Writeln(' ',FileStr,' is Not a Valid Video file.');
        Writeln;
        Halt(4);
     end;

   { Record layout.  With an audio chunk of 2048 bytes or less the file has  }
   { one leading chunk: record i = audio chunk i+1, frame i, palette i.      }
   HAVE_PRIME := BufferSize < 2049;
   if HAVE_PRIME then Prime := 1 else Prime := 0;
   RecSize := LongInt(BufferSize) +
              VideoBytes + PalBytes;
   FileSeek(FileHandle, 0, 2, FSize, SE);
   FileSeek(FileHandle, 512, 0, PP, SE);
   Avail := (FSize - 512 - LongInt(Prime) * BufferSize) div RecSize;
   NumRecs := VideoHeader.NumFrames;
   if (NumRecs <= 0) or (NumRecs > Avail) then NumRecs := Avail;
   if NumRecs < 1 then
     begin
        Writeln;
        Writeln(' ',FileStr,' contains no frames.');
        Halt(4);
     end;

   MakeMarkName;
   if not NO_BOOKMARK then StartFrame := ReadBookmark;
   if StartFrame >= NumRecs then StartFrame := 0;

   if SB_FindAndInit then
      begin
       SB_Speaker(1);
       { Our own interrupt routine is hooked when playback starts. }
       SB_GetMasterVolume(VolL, VolR);
       if VolR > VolL then VolL := VolR;
       Volume := VolL shr 3;
       DSPMajor := 0;
       if SB16_EXACT then
          begin
             DSPWrite($E1);                 { DSP version }
             DSPMajor := DSPRead;
             VolL := DSPRead;
          end;
       OldExitProc := ExitProc;
       ExitProc := @RingExit;
      end
   else
     begin
      writeln;
      writeln(' No Sound Blaster Detected !');
      halt(4);
     end;

   FROM_INFO := false;
   if SHOW_STATS then
   begin
      ShowVideoStats;
      FROM_INFO := true;
      TextColor(15);
      TextBackGround(0);
      ClrScr;
   end;

   AllocateRings;

   CurrentFrame := StartFrame;

   { Startup screen: bookmark message (if any) and the key legend. }
   Writeln;
   if CurrentFrame > 0 then
     begin
       WriteMarkInfo('Resuming from bookmark at frame', CurrentFrame);
       Writeln;
       Writeln;
     end;
   if not FROM_INFO then
     begin
       ShowLegend(0, 0);
       Delay(3800);
     end
   else
     if CurrentFrame > 0 then Delay(1500);

   if TIMING_ON then
     begin
        PITTimingStart;
        if VGA16_VIDEO then TMode := 'Mode 0Dh'
        else if MODEX_VIDEO then TMode := 'Mode X'
        else TMode := 'Mode 13h';
     end;

   StartRec := StartFrame;
   if MODEX_VIDEO then
     begin
        if VGA16_VIDEO then
           SetModeVGA16
        else if ScreenHeight = 200 then
           SetModeX_200
        else
           SetModeX_240;
       if TopLines > 0 then ClearVRAM;
     end
   else
     begin
        Mode13h;
        if TopLines > 0 then ClearVRAM;
     end;
   repeat
      PlayRun(StartRec);
      StartRec := 0;
   until USER_QUIT or not LOOP_PLAY;

   if CurrentFrame < VideoHeader.NumFrames then
      PAUSE_AT_END := false;

   { ESC saves a bookmark; reaching the end of the file removes it. }
   MarkSaved := false;
   if not NO_BOOKMARK then
      begin
         if USER_QUIT and (CurrentFrame > 0) and
            (CurrentFrame < NumRecs) then
            begin
               MarkSaved := WriteBookmark(CurrentFrame);
            end
         else
            DeleteBookmark;
      end;

   ProgramCleanUp;

   if TIMING_ON then ShowTiming;

   if MarkSaved then
      begin
         Writeln;
         WriteMarkInfo('Bookmark saved at frame', CurrentFrame);
         TextColor(7);
         Writeln('  ', MarkName);
         Writeln;
      end;
   halt(0);
end.
