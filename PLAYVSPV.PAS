Program Play_VSPV;
{ ===========================================================================}
{  PLAYVSPV: plays VESA SPV videos (VTYPE 87) made by the X16 Movie Maker:   }
{  640 x 480 or 800 x 600, 256 colours, a palette per frame, 8 bit PCM       }
{  audio on a Sound Blaster.  Needs a VESA BIOS 2.0 and an XMS driver       }
{  (HIMEM.SYS); without either it says so and stops.                        }
{                                                                            }
{  Built on PLAYSPV (the interrupt driven "I" version):                      }
{    - The audio is one DMA buffer of K = D+1 slots of one audio chunk,      }
{      auto-init (SB DSP 1Ch), one interrupt per audio block = per frame.   }
{      The audio rate is the clock; the frame rate follows it.              }
{    - The interrupt only counts blocks.  Everything else is the main loop, }
{      in small steps so the picture flip is never far behind:             }
{        * read: one 32 KB piece of a record into a conventional buffer,    }
{          then copied into its slot of the XMS ring (D video slots);       }
{        * copy: up to 64 KB of the next frame from XMS into the hidden     }
{          video page, through the VESA bank window (XMS can copy straight  }
{          into A000h: it is real mode memory);                             }
{        * flip: when the frame's audio block starts, at the vertical       }
{          retrace, the display start moves to that page (VBE 4F07h) and   }
{          the frame's palette goes in.                                     }
{    - If the disk falls behind, records are skipped (their audio is        }
{      silent) and the player catches up, as PLAYSPV.                       }
{    - File offsets are unsigned 32 bit: files up to 4 GB (FAT32, ISO CD). }
{                                                                            }
{  Uses CRT: build with a TP7 whose CRT unit is patched for fast CPUs      }
{  (the stock one stops with runtime error 200 above about 200 MHz).       }
{                                                                            }
{  NOT COMPILED / NOT TESTED when this was written.  TP7 real mode, 386+.  }
{  By Anthony W. Henry, MIT-0.                                              }
{ ===========================================================================}

Uses CRT, DOS, SB_Unit, XMS, VBE;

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
   VESA_VTYPE     = 87;
   RING_FRAMES    = 8;       { video read-ahead slots D (in XMS)            }
   MAX_RING       = 16;      { largest D allowed (-RING=n)                  }
   PAL_BYTES      = 768;
   CHUNK          = 32768;   { bytes per disk read (even: XMS copies)       }
   COPY_STEP      = 65536;   { bytes of picture copied per loop step        }
   SB16_EXACT     = false;   { true: SB16 DSP 4.xx exact rate (cmd 41h)     }

Var
   CurrentFrame : longint;
   VideoHeader : VIDHDR_TYPE;
   FileStr : String[80];
   FileName : Array[1..80] of char;
   Loop : integer;
   FileHandle : word;
   ReadError : byte;
   BufferSize : word;                     { Audio chunk size (bytes).       }
   SampleRate : word;
   OrigSampleRate : word;
   HError : byte;
   HSize : word;

   PAUSE_AT_END : boolean;
   SHOW_STATS : boolean;
   FROM_INFO  : boolean;
   LegX, LegY : integer;
   LOOP_PLAY  : boolean;
   NO_BOOKMARK : boolean;
   FORCE_NOFLIP : boolean;
   USER_QUIT : boolean;
   Volume    : integer;
   StartFrame : LongInt;
   MarkName : String[80];

   { ---- picture and screen ---- }
   FrmW, FrmH : word;
   FrameSz : LongInt;          { FrmW * FrmH: picture bytes per record       }
   ScrW, ScrH : word;          { the VESA mode                                }
   VMode : word;
   MInfo : TModeInfo;
   VInfo : TVbeInfo;
   Pitch : LongInt;            { bytes per screen line                       }
   WinNum : byte;              { 0 = window A, 1 = window B                  }
   WinSeg : word;
   GranBytes, WinBytes : LongInt;
   CurBank : LongInt;
   PageBase : array[0..1] of LongInt;
   DstOfs : LongInt;           { picture's offset in a page (centering)      }
   RowLen : LongInt;           { bytes copied as one run (a row, or all)     }
   VGACompat : boolean;        { DAC ports and 3DAh retrace bit usable       }
   NoFlip : boolean;           { one page only: copy to the visible page     }
   Vis : integer;              { visible page                                }
   InGraphics : boolean;
   PalTab : array[0..255, 0..3] of byte;   { 4F09h: B, G, R, 0              }

   { ---- rings ---- }
   RingArg : integer;
   RingD, RingK : integer;                { video slots, audio slots (D+1)  }
   AudBase : pointer;
   AudLin : LongInt;
   AudTotal : word;
   XHandle : word;
   XAlloc : boolean;
   SlotSz : LongInt;                      { XMS bytes per video slot (even) }
   ReadBuf : pointer;                     { CHUNK bytes, conventional       }
   PRing : array[0..MAX_RING-1] of pointer;
   SlotValid : array[0..MAX_RING-1] of boolean;
   SlotRec : array[0..MAX_RING-1] of LongInt;
   Prime : integer;
   Base : LongInt;
   NumRecs : LongInt;
   RecSize : LongInt;

   { ---- reading, one step at a time ---- }
   RActive : boolean;
   RRec : LongInt;
   RSlot : integer;
   RPhase : integer;           { 0 audio, 1 picture, 2 palette              }
   RDone : LongInt;
   RTime : LongInt;
   ReadFail : boolean;

   { ---- the picture on the way to the screen ---- }
   ShownRec : LongInt;         { record on the visible page                  }
   PrepRec : LongInt;
   PrepState : integer;        { 0 none, 1 copying, 2 ready to flip          }
   CopyPos : LongInt;
   CopyPage : integer;
   CopyFail : boolean;
   CTime : LongInt;

   { ---- shared with the interrupt ---- }
   Ev : word;                  { audio blocks started (counted by the ISR)  }

   { ---- main program only ---- }
   EvL : LongInt;              { Ev with the 16 bit wrap removed             }
   OldSBVec : pointer;
   ISRInstalled, AudioRunning : boolean;
   OldExitProc : pointer;
   DSPMajor : byte;

   { ---- -TIMING ---- }
   TIMING_ON : boolean;
   PITChanged : boolean;
   PauseAcc : LongInt;
   RunStart : LongInt;
   StRunSum : LongInt;
   StBlocks : LongInt;
   StShown, StLate, StSkipped : LongInt;
   StRecN, StRecSum, StRecMax : LongInt;
   StCopyN, StCopySum, StCopyMax : LongInt;

Procedure Instructions;
   Begin
      TextColor(7);
      Writeln;
      Write(' Usage:');
      TextColor(15);
      Writeln(' PLAYVSPV <filename> [options]');
      TextColor(7);
      Writeln('  (Plays a VESA SPV video: 640 x 480 or 800 x 600, 256 colours.)');
      Writeln('  (Needs a VESA BIOS 2.0, HIMEM.SYS (XMS) and a Sound Blaster.)');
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
      Writeln(' (video read-ahead slots in XMS, 2..16)');
      TextColor(10); Write('  -NOFLIP'); TextColor(7);
      Writeln(' (one video page: for cards whose page flip fails)');
   end;

Procedure FlushKeys;
begin
  while KeyPressed do ReadKey;
end;

Procedure ReadBuffer(Handle : word; Buffer : pointer; Var Size : word;
                    Var Error : byte); assembler;
      asm
         cld
         push  ds
         mov   ax,word ptr Buffer+2
         mov   ds,ax
         mov   dx,word ptr Buffer
         mov   bx,Handle
         mov   es,word ptr Size+2
         mov   si,word ptr Size
         mov   di,word ptr Error
         mov   cx,es:[si]
         mov   ah,3Fh
         int   21h
         jnc   @@Success
         @@Fail:
            mov   es,word ptr Error+2
            mov   es:[di],al
            jmp   @@Finish
         @@Success:
            mov   es:[si],ax
            mov   es,word ptr Error+2
            mov   al,0
            mov   es:[di],al
         @@Finish:
            pop   ds
      end;

Procedure FileSeek(Handle : word; SeekPos : LongInt; Origin : byte;
                   Var NewPos : LongInt; Var Error : byte); assembler;
{ SeekPos and NewPos are UNSIGNED 32 bit file positions (up to 4 GB):     }
{ the bits go to DOS as they are.                                          }
      asm
         mov   bx,Handle
         mov   dx,word ptr SeekPos
         mov   cx,word ptr SeekPos+2
         mov   al,Origin
         mov   ah,42h
         int   21h
         jnc   @@Success
         @@Fail:
            mov   es,word ptr Error+2
            mov   di,word ptr Error
            mov   es:[di],al
            jmp   @@Finish
         @@Success:
            mov   es,word ptr NewPos+2
            mov   di,word ptr NewPos
            mov   es:[di],ax
            mov   es:[di+2],dx
            mov   es,word ptr Error+2
            mov   di,word ptr Error
            mov   byte ptr es:[di],0
         @@Finish:
      end;

function Unsigned(L : LongInt) : Real;
{ A file position or size above 2 GB is negative as a LongInt. }
begin
   if L < 0 then Unsigned := L + 4294967296.0 else Unsigned := L;
end;

{ -TIMING clock }
{$S-}
procedure PITTimingStart;
begin
   Port[$43] := $34;
   Port[$40] := 0;
   Port[$40] := 0;
   PITChanged := true;
end;

procedure PITRestore;
begin
   if PITChanged then
      begin
         Port[$43] := $36;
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
   T := MemL[$0040:$006C];
   Port[$43] := $00;
   Lo := Port[$40];
   Hi := Port[$40];
   Port[$20] := $0A;
   IRR := Port[$20];
   asm sti end;
   Cnt := Word(Hi) * 256 + Lo;
   if (IRR and 1) <> 0 then T := T + 1;
   GetStamp := (T shl 16) + ((LongInt(65536) - Cnt) and $FFFF);
end;
{$S+}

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

procedure WritePalDAC(P : pointer); assembler;
{ 768 bytes of 6 bit R,G,B to the VGA DAC. }
asm
  push ds
  mov dx, $03C8
  xor al, al
  out dx, al
  inc dx
  lds si, P
  mov cx, 768
  cld
  rep outsb
  pop ds
end;

type
   TPal768 = array[0..767] of byte;

procedure WritePalette(P : pointer);
var
   I : integer;
   B : ^TPal768;
begin
   if VGACompat then
      WritePalDAC(P)
   else
      begin
         B := P;
         for I := 0 to 255 do
            begin
               PalTab[I, 2] := B^[I * 3];          { R }
               PalTab[I, 1] := B^[I * 3 + 1];      { G }
               PalTab[I, 0] := B^[I * 3 + 2];      { B }
               PalTab[I, 3] := 0;
            end;
         VBE_SetPalette(0, 256, @PalTab);
      end;
end;

procedure CleanText; assembler;
asm
    mov     dx, 03DAh
@WaitVBlankStart:
    in      al, dx
    test    al, 08h
    jnz     @WaitVBlankStart
@WaitVBlankEnd:
    in      al, dx
    test    al, 08h
    jz      @WaitVBlankEnd
    mov     dx, 03C4h
    mov     al, 01h
    out     dx, al
    inc     dx
    in      al, dx
    or      al, 20h
    out     dx, al
    mov     ax, 0003h
    push    bp
    int     10h
    pop     bp
    mov     dx, 03C4h
    mov     al, 01h
    out     dx, al
    inc     dx
    in      al, dx
    and     al, 0DFh
    out     dx, al
end;

procedure BackToText;
begin
   if InGraphics then
      begin
         InGraphics := false;
         if VGACompat then CleanText
         else
            asm
               mov  ax, 0003h
               push bp
               int  10h
               pop  bp
            end;
      end;
end;

{ ======================================================================== }
{  The VESA screen                                                          }
{ ======================================================================== }
procedure SetBankFor(Ofs : LongInt; var WOfs : word);
{ Moves the window over video memory offset Ofs; WOfs = Ofs inside it. }
var Bank : LongInt;
begin
   Bank := Ofs div GranBytes;
   WOfs := word(Ofs mod GranBytes);
   if Bank <> CurBank then
      begin
         VBE_SetBank(WinNum, word(Bank));
         CurBank := Bank;
      end;
end;

procedure ClearPages;
{ Both pages black (the bars around a picture smaller than the screen). }
var
   Pos, Total, N : LongInt;
   WOfs : word;
begin
   if NoFlip then Total := Pitch * ScrH else Total := 2 * Pitch * ScrH;
   Pos := 0;
   while Pos < Total do
      begin
         SetBankFor(Pos, WOfs);
         N := WinBytes - WOfs;
         if N > Total - Pos then N := Total - Pos;
         if N > 32768 then
            begin
               FillChar(Ptr(WinSeg, WOfs)^, 32768, 0);
               FillChar(Ptr(WinSeg, WOfs + 32768)^, word(N - 32768), 0);
            end
         else
            FillChar(Ptr(WinSeg, WOfs)^, word(N), 0);
         Pos := Pos + N;
      end;
end;

function ModeOK(Mode : word; W, H : word) : boolean;
{ A banked 8 bit packed pixel colour graphics mode of W x H. }
var M : TModeInfo;
    Ok : boolean;
begin
   Ok := VBE_GetModeInfo(Mode, M);
   Ok := Ok and ((M.Attr and $19) = $19);         { supported, colour, graphics }
   Ok := Ok and ((M.Attr and $40) = 0);           { windows (banks) available   }
   Ok := Ok and (M.XRes = W) and (M.YRes = H) and (M.Bpp = 8);
   Ok := Ok and ((M.MemModel = 4) or (M.MemModel = 0) and (M.Planes = 1));
   Ok := Ok and (((M.WinAAttr and 5) = 5) or ((M.WinBAttr and 5) = 5));
   Ok := Ok and (M.Gran > 0) and (M.WinSize > 0);
   if Ok then MInfo := M;
   ModeOK := Ok;
end;

function FindMode(W, H : word) : boolean;
{ Looks through the card's mode list (copied first: 4F01h may write over  }
{ the info block that holds it), then the standard numbers 101h / 103h.   }
type
   TWords = array[0..127] of word;
var
   List : TWords;
   N, I : integer;
   P : ^TWords;
   Std : word;
begin
   FindMode := false;
   N := 0;
   P := VInfo.ModePtr;
   if P <> nil then
      while (N < 128) and (P^[N] <> $FFFF) do
         begin
            List[N] := P^[N];
            Inc(N);
         end;
   for I := 0 to N - 1 do
      if ModeOK(List[I], W, H) then
         begin
            VMode := List[I];
            FindMode := true;
            Exit;
         end;
   if W = 640 then Std := $101 else Std := $103;
   if ModeOK(Std, W, H) then
      begin
         VMode := Std;
         FindMode := true;
      end;
end;

function SetUpScreen : boolean;
{ Sets the mode, the window, the pages.  False if the mode could not be set. }
var Need : LongInt;
begin
   SetUpScreen := false;
   if not VBE_SetMode(VMode) then Exit;
   InGraphics := true;
   if (MInfo.WinAAttr and 5) = 5 then
      begin
         WinNum := 0;
         WinSeg := MInfo.WinASeg;
      end
   else
      begin
         WinNum := 1;
         WinSeg := MInfo.WinBSeg;
      end;
   if WinSeg = 0 then WinSeg := $A000;
   GranBytes := LongInt(MInfo.Gran) * 1024;
   WinBytes := LongInt(MInfo.WinSize) * 1024;
   if WinBytes > 65536 then WinBytes := 65536;
   if GranBytes > WinBytes then GranBytes := WinBytes;
   Pitch := MInfo.Pitch;
   if Pitch < ScrW then Pitch := ScrW;
   CurBank := -1;
   PageBase[0] := 0;
   PageBase[1] := Pitch * ScrH;
   Vis := 0;
   { two pages need the memory and a working display start (4F07h) }
   NoFlip := FORCE_NOFLIP;
   Need := 2 * Pitch * ScrH;
   if Need > LongInt(VInfo.TotalMem) * 65536 then NoFlip := true;
   if not NoFlip then
      begin
         if not VBE_SetStart(0, ScrH, false) then NoFlip := true;
         VBE_SetStart(0, 0, false);
      end;
   { centre the picture; a row is copied as one run when it fills the line }
   DstOfs := LongInt((ScrH - FrmH) div 2) * Pitch + (((ScrW - FrmW) div 2) and $FFFE);
   if LongInt(FrmW) = Pitch then RowLen := FrameSz else RowLen := FrmW;
   ClearPages;
   SetUpScreen := true;
end;

{ ======================================================================== }
function IsValidVideo : boolean;
var
  tmp : boolean;
  tmpL1, tmpL2, tmpBig : longint;
begin
 tmp := (VideoHeader.ID[0] = 83) and (VideoHeader.ID[1]=80);
 tmp := tmp and (VideoHeader.ID[2]=82) and (VideoHeader.ID[3]=86);
 tmp := tmp and (VideoHeader.VTYPE = VESA_VTYPE);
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
      FrmW := VideoHeader.FrmWidth;
      FrmH := VideoHeader.FrmHeight;
      { The Movie Maker marks the screen: EXTRA[0] = 'V', EXTRA[1] = 0 for  }
      { 640 x 480, 1 for 800 x 600.  Without it the frame size decides.     }
      if VideoHeader.EXTRA[0] = Ord('V') then
         begin
            if VideoHeader.EXTRA[1] = 1 then
               begin ScrW := 800; ScrH := 600; end
            else
               begin ScrW := 640; ScrH := 480; end;
         end
      else if (FrmW > 640) or (FrmH > 480) then
         begin ScrW := 800; ScrH := 600; end
      else
         begin ScrW := 640; ScrH := 480; end;
      if (FrmW = 0) or (FrmH = 0) or (FrmW > ScrW) or (FrmH > ScrH) or Odd(FrmW) then
         tmp := false;
      FrameSz := LongInt(FrmW) * FrmH;
 end;
 IsValidVideo := tmp;
end;

function ReadVideoHeader : boolean;
  begin
    HSize := 512;
    ReadBuffer(FileHandle, @VideoHeader, HSize, HError);
    ReadVideoHeader := (HError = 0) and (HSize = 512) and IsValidVideo;
   end;

{ ---------------------------- BOOKMARKS (.MRK) ---------------------------- }
var
   OldInt24 : pointer;

{$IFOPT S+} {$S-} {$DEFINE STACKWAS} {$ENDIF}
procedure CritHandler(Flags, CS, IP, AX, BX, CX, DX, SI, DI, DS, ES, BP : Word);
interrupt;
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
begin
   TextColor(15); Write(' ', Msg);
   TextColor(12); Write(':');
   TextColor(10); Write(' ', Frame);
   TextColor(2);  Write(' (');
   WriteTime(Frame);
   TextColor(2);  Write(')');
end;

procedure KeyLine(Key, Action : String);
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
        for i := 1 to ord(test[0]) do
           if (ord(test[i]) > 96) and (ord(test[i])<123) then test[i] := char(ord(test[i])-32);

        if (test = '-P') or (test = '-PAUSE') then
          begin
             PAUSE_AT_END := true;
             continue;
          end;
        if (test = '-STATS') or (test = '-INFO') then
        begin
           SHOW_STATS := true;
           continue;
        end;
        if test = '-TIMING' then
        begin
           TIMING_ON := true;
           continue;
        end;
        if test = '-LOOP' then
        begin
           LOOP_PLAY := true;
           continue;
        end;
        if test = '-NOFLIP' then
        begin
           FORCE_NOFLIP := true;
           continue;
        end;
        if (test = '-NOBOOKMARK') or (test = '-NOBOOKMARKS') then
        begin
           NO_BOOKMARK := true;
           continue;
        end;
        if Copy(test, 1, 6) = '-RING=' then
        begin
           Val(Copy(test, 7, 5), RingArg, i);
           if i <> 0 then RingArg := 0;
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

function Hex4(W : word) : string;
const D : string[16] = '0123456789ABCDEF';
begin
   Hex4 := D[(W shr 12) + 1] + D[((W shr 8) and 15) + 1] +
           D[((W shr 4) and 15) + 1] + D[(W and 15) + 1];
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
   Write('     SCREEN MODE: '); TextColor(2); Write('VESA ');
   TextColor(10); Write(ScrW, ' x ', ScrH, ' x 256  (mode ', Hex4(VMode), 'h)');

   GoToXY(2,6);
   TextColor(15);
   Write('      VESA BIOS: '); TextColor(10);
   Write(' ', Hi(VInfo.Version), '.', Lo(VInfo.Version), ', ', LongInt(VInfo.TotalMem) * 64, ' KB video memory');

   GoToXY(2,8);
   TextColor(15);
   Write('    TOTAL Frames: '); TextColor(14); Write(VideoHeader.NumFrames);

   GotoXY(2,9);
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
   else if VideoHeader.FPS > 0 then
      TTotal := VideoHeader.NumFrames DIV VideoHeader.FPS
   else
      TTotal := 0;

  THrs := TTotal DIV 3600;
  str(THrs,Fmt1);
  if Fmt1[0] = #1 then Fmt1 := '0' + Fmt1;
  TTotal := TTotal - (THrs * 3600);
  TMins := TTotal DIV 60;
  str(TMins,Fmt2);
  if Fmt2[0] = #1 then Fmt2 := '0' + Fmt2;
  TSecs := TTotal - (TMins * 60);

   GoToXY(2,10);
   TextColor(15);
   Write('       Play Time: ');
   TextColor(11); Write(Fmt1); TextColor(2); Write(':');
   TextColor(11); Write(Fmt2); TextColor(2); Write(':');
   TextColor(11);
   if TSecs < 10 then Write('0');
   Write(TSecs);

   GoToXY(2,12);
   TextColor(15);
   Write('     FRAME Width: '); TextColor(14); Write(FrmW);
   GoToXY(2,13);
   TextColor(15);
   Write('    FRAME Height: '); TextColor(14); Write(FrmH);

   GotoXY(2,15);
   TextColor(15);
   Write('Audio Chunk size: '); TextColor(14); Write(VideoHeader.AUD_FRM_SIZE);
   textcolor(12); Write(' bytes');

   TextColor(15);
   GotoXY(2,16);
   Write(' PCM Sample rate: '); TextColor(14); Write(SampleRate);
   textcolor(12); Write(' hz');

   GotoXY(47,4);
   TextColor(15); Write('Keys During Playback');
   GotoXY(47,5);
   TextColor(2);  Write('--------------------');
   ShowLegend(47, 7);

   GotoXY(4,18);
   TextColor(15); Write('['); TextColor(10); Write('ESC'); TextColor(15); Write(']');
   Textcolor(12); Write(' - '); TextColor(7); Write('Exit to DOS'); TextColor(4); Write('.');

   TextColor(15);
   GotoXY(4,20);
   Writeln('Press any other Key to play the Video.');

   while not KeyPressed do;
   Ch := ReadKey;
   FlushKeys;
   if Ch = #27 then
   begin
     NormVideo;
     ClrScr;
     Halt(0);
   end;
end;

procedure SetVolume(Level : integer);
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
{  Memory                                                                  }
{ ======================================================================== }
{$F+}
function HeapFail(Size : word) : integer;
begin
   HeapFail := 1;
end;
{$F-}

function LinPtr(L : LongInt) : pointer;
begin
   LinPtr := Ptr(word(L shr 4), word(L and 15));
end;

function AudPtr(Slot : integer) : pointer;
begin
   AudPtr := LinPtr(AudLin + LongInt(Slot) * BufferSize);
end;

procedure SilenceSlot(Slot : integer);
var P : pointer;
begin
   P := AudPtr(Slot);
   FillChar(P^, BufferSize, $80);
end;

function RecPos(R : LongInt) : LongInt;
{ File offset of record R.  It wraps past 2 GB: the bits are the unsigned }
{ offset, which is what FileSeek hands to DOS (files up to 4 GB).          }
begin
   RecPos := 512 + LongInt(Prime) * BufferSize + R * RecSize;
end;

procedure AllocateRings;
var
   D, i : integer;
   SlotKB, FreeKB : LongInt;
begin
   HeapError := @HeapFail;

   D := RING_FRAMES;
   if RingArg > 0 then D := RingArg;
   if D < 2 then D := 2;
   if D > MAX_RING then D := MAX_RING;
   while (D > 2) and (LongInt(D + 1) * BufferSize > 65000) do Dec(D);
   if LongInt(D + 1) * BufferSize > 65000 then
      begin
         Writeln(' Audio chunk of ', BufferSize, ' bytes is too big for the ring buffer.');
         Halt(5);
      end;

   { ---- video slots in XMS, as many as asked for and free ---- }
   SlotSz := (FrameSz + 1) and not LongInt(1);
   SlotKB := (SlotSz + 1023) div 1024;
   FreeKB := XMS_FreeKB;
   while (D > 2) and (LongInt(D) * SlotKB > FreeKB) do Dec(D);
   if (LongInt(D) * SlotKB > FreeKB) or (LongInt(D) * SlotKB > 65535) or
      not XMS_Alloc(word(LongInt(D) * SlotKB), XHandle) then
      begin
         Writeln;
         Writeln(' Not enough XMS memory: ', LongInt(2) * SlotKB, ' KB are needed, ',
                 FreeKB, ' KB are free.');
         Halt(6);
      end;
   XAlloc := true;
   RingD := D;
   RingK := D + 1;

   { ---- audio: K slots in one DMA buffer ---- }
   AudTotal := word(LongInt(RingK) * BufferSize);
   SB_MakeDMABuffer(AudBase, word((AudTotal + 31) div 16));
   if AudBase = nil then
      begin
         Writeln(' Unable to allocate the audio DMA buffer.');
         Halt(5);
      end;
   AudLin := LongInt(Seg(AudBase^)) * 16 + Ofs(AudBase^);
   if (AudLin and $FFFF) + AudTotal > $10000 then
      begin
         Writeln(' The audio DMA buffer crosses a 64K page boundary.');
         Halt(5);
      end;
   FillChar(AudBase^, AudTotal, $80);

   { ---- conventional: the read buffer and the palettes ---- }
   GetMem(ReadBuf, CHUNK);
   if ReadBuf = nil then
      begin
         Writeln(' Not enough conventional memory for the read buffer.');
         Halt(5);
      end;
   for i := 0 to RingD - 1 do
      begin
         GetMem(PRing[i], PAL_BYTES);
         if PRing[i] = nil then
            begin
               Writeln(' Not enough conventional memory for the palettes.');
               Halt(5);
            end;
      end;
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
         DSPWrite($41);
         DSPWrite(Hi(SampleRate));
         DSPWrite(Lo(SampleRate));
      end
   else
      begin
         DSPWrite($40);
         DSPWrite(TimeConstant(SampleRate));
      end;
end;

procedure ApplyRate;
begin
   if AudioRunning then SetDSPRate;
end;

procedure AI_InitDMA;
var
   Ch, Page : byte;
   Off : word;
begin
   Ch := SB_DMAChannel;
   Page := byte(AudLin shr 16);
   Off := word(AudLin and $FFFF);
   Port[$0A] := Ch + 4;
   Port[$0C] := 0;
   Port[$0B] := $58 + Ch;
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
   Port[$0A] := Ch;
end;

{ The interrupt only counts audio blocks: no DOS, no BIOS, no XMS. }
{$F+}
procedure ISRCount; assembler;
asm
   push ax
   push dx
   push ds
   mov  ax, seg @Data
   mov  ds, ax
   mov  dx, word ptr [DataPort]
   in   al, dx                      { acknowledge the SB                }
   mov  al, 20h
   out  20h, al                     { end of interrupt                  }
   inc  word ptr [Ev]
   pop  ds
   pop  dx
   pop  ax
   iret
end;
{$F-}

procedure StartAudioHW;
begin
   SB_Speaker(1);
   GetIntVec(SB_Int, OldSBVec);
   SetIntVec(SB_Int, @ISRCount);
   ISRInstalled := true;
   Port[$21] := Port[$21] and not (1 shl (SB_Int - 8));
   AI_InitDMA;
   SetDSPRate;
   DSPWrite($48);
   DSPWrite(Lo(BufferSize - 1));
   DSPWrite(Hi(BufferSize - 1));
   DSPWrite($1C);
   AudioRunning := true;
end;

procedure StopAudio;
begin
   if ISRInstalled then
      begin
         Port[$21] := Port[$21] or (1 shl (SB_Int - 8));
         SetIntVec(SB_Int, OldSBVec);
         ISRInstalled := false;
      end;
   if AudioRunning then
      begin
         DSPWrite($D0);
         DSPWrite($DA);
         Port[$0A] := SB_DMAChannel + 4;
         AudioRunning := false;
         SB_Speaker(0);
         SB_DSPReset(SB_Base);
      end;
end;

{$F+}
procedure RingExit;
{ ExitProc: sound off, timer back, XMS freed, text mode, even after a      }
{ runtime error.                                                           }
begin
   ExitProc := OldExitProc;
   StopAudio;
   PITRestore;
   if XAlloc then
      begin
         XMS_Free(XHandle);
         XAlloc := false;
      end;
   BackToText;
end;
{$F-}

{ ======================================================================== }
{  Reading, one step at a time                                              }
{ ======================================================================== }
procedure StartRead(R : LongInt);
{ The file pointer is at the start of record R: audio chunk, frame, palette. }
begin
   RRec := R;
   RSlot := integer(R mod RingD);
   SlotValid[RSlot] := false;
   RPhase := 0;
   RDone := 0;
   RActive := true;
   RTime := 0;
end;

procedure ReadStep;
var
   N : word;
   Want : LongInt;
   T0 : LongInt;
begin
   if TIMING_ON then T0 := GetStamp;
   case RPhase of
      0 : begin
             N := BufferSize;
             ReadBuffer(FileHandle, AudPtr(integer((RRec + Prime - Base) mod RingK)), N, HError);
             if (HError <> 0) or (N <> BufferSize) then ReadFail := true;
             RPhase := 1;
          end;
      1 : begin
             Want := FrameSz - RDone;
             if Want > CHUNK then Want := CHUNK;
             N := word(Want);
             ReadBuffer(FileHandle, ReadBuf, N, HError);
             if (HError <> 0) or (N <> word(Want)) then ReadFail := true
             else
                if not XMS_Put(ReadBuf, XHandle, LongInt(RSlot) * SlotSz + RDone,
                               (Want + 1) and not LongInt(1)) then ReadFail := true;
             RDone := RDone + Want;
             if RDone >= FrameSz then RPhase := 2;
          end;
      2 : begin
             N := PAL_BYTES;
             ReadBuffer(FileHandle, PRing[RSlot], N, HError);
             if (HError <> 0) or (N <> PAL_BYTES) then ReadFail := true;
             if not ReadFail then
                begin
                   SlotRec[RSlot] := RRec;
                   SlotValid[RSlot] := true;
                end;
             RActive := false;
          end;
   end;
   if ReadFail then RActive := false;
   if TIMING_ON then
      begin
         RTime := RTime + (GetStamp - T0);
         if not RActive then
            begin
               Inc(StRecN);
               StRecSum := StRecSum + RTime;
               if RTime > StRecMax then StRecMax := RTime;
            end;
      end;
end;

{ ======================================================================== }
{  The picture: copy into a page, flip                                      }
{ ======================================================================== }
function SlotHas(R : LongInt) : boolean;
var S : integer;
begin
   S := integer(R mod RingD);
   SlotHas := SlotValid[S] and (SlotRec[S] = R);
end;

procedure StartCopy(R : LongInt);
begin
   PrepRec := R;
   PrepState := 1;
   CopyPos := 0;
   CTime := 0;
   if NoFlip then CopyPage := 0 else CopyPage := 1 - Vis;
end;

procedure CopyStep;
{ Up to COPY_STEP bytes of the picture, XMS -> bank window. }
var
   Budget, N, Row, Col, Dst, Src : LongInt;
   WOfs : word;
   T0 : LongInt;
begin
   if TIMING_ON then T0 := GetStamp;
   Budget := COPY_STEP;
   Src := LongInt(integer(PrepRec mod RingD)) * SlotSz;
   while (Budget > 0) and (CopyPos < FrameSz) and not CopyFail do
      begin
         Row := CopyPos div RowLen;
         Col := CopyPos mod RowLen;
         Dst := PageBase[CopyPage] + DstOfs + Row * Pitch + Col;
         SetBankFor(Dst, WOfs);
         N := RowLen - Col;
         if N > WinBytes - WOfs then N := WinBytes - WOfs;
         if N > Budget then N := Budget;
         if not XMS_Get(XHandle, Src + CopyPos, Ptr(WinSeg, WOfs), N) then
            CopyFail := true;
         CopyPos := CopyPos + N;
         Budget := Budget - N;
      end;
   if (CopyPos >= FrameSz) or CopyFail then PrepState := 2;
   if TIMING_ON then
      begin
         CTime := CTime + (GetStamp - T0);
         if PrepState = 2 then
            begin
               Inc(StCopyN);
               StCopySum := StCopySum + CTime;
               if CTime > StCopyMax then StCopyMax := CTime;
            end;
      end;
end;

procedure Flip;
{ The prepared page goes up at the retrace, with its palette. }
var H : integer;
begin
   H := 1 - Vis;
   { The CRTC takes a new display start at the START of the vertical       }
   { retrace, so (as PLAYSPV's Mode X flip) the start goes in first, then  }
   { we wait for that retrace and load the palette in it: picture and      }
   { palette change on the same refresh.  (Start set inside the retrace    }
   { and palette at once = one refresh of the old picture in the new       }
   { colours: the "palette flashes".)                                      }
   if VGACompat then
      begin
         if not VBE_SetStart(0, PageBase[H] div Pitch, false) then NoFlip := true;
         if not NoFlip then WaitVRetraceStart;
      end
   else
      if not VBE_SetStart(0, PageBase[H] div Pitch, true) then NoFlip := true;
   if NoFlip then
      begin
         { the card refused the second page: stay on page 0 from now on }
         VBE_SetStart(0, 0, false);
         Vis := 0;
         PrepState := 0;              { this frame was on the other page }
         Exit;
      end;
   WritePalette(PRing[integer(PrepRec mod RingD)]);
   Vis := H;
   if PrepRec > ShownRec + 1 then StLate := StLate + (PrepRec - ShownRec - 1);
   ShownRec := PrepRec;
   PrepState := 0;
   Inc(StShown);
end;

procedure DisplayService(Target : LongInt);
{ Target = the record whose audio block is playing now. }
var N : LongInt;
begin
   if NoFlip then
      begin
         { one page: palette, then the copy straight to the screen }
         if PrepState = 2 then
            begin
               if PrepRec > ShownRec + 1 then StLate := StLate + (PrepRec - ShownRec - 1);
               ShownRec := PrepRec;
               PrepState := 0;
               Inc(StShown);
            end;
         if PrepState = 0 then
            begin
               N := ShownRec + 1;
               if N < Target then N := Target;
               if (N <= Target) and (N >= Base) and (N < NumRecs) and SlotHas(N) then
                  begin
                     if VGACompat then WaitVRetraceStart;
                     WritePalette(PRing[integer(N mod RingD)]);
                     StartCopy(N);
                  end;
            end;
         Exit;
      end;
   if (PrepState = 2) and (PrepRec <= Target) then Flip;
   if PrepState = 0 then
      begin
         N := ShownRec + 1;
         if N < Target then N := Target;
         if (N <= Target + 1) and (N >= Base) and (N < NumRecs) and SlotHas(N) then
            StartCopy(N);
      end;
end;

function LowNeeded(Target : LongInt) : LongInt;
{ The oldest record whose XMS slot may still be needed. }
var L : LongInt;
begin
   if PrepState > 0 then LowNeeded := PrepRec
   else
      begin
         L := ShownRec + 1;
         if L < Target then L := Target;
         LowNeeded := L;
      end;
end;

{ ======================================================================== }
{  Playback control                                                         }
{ ======================================================================== }
procedure UpdateEv;
var D : word;
begin
   D := Ev - word(EvL);
   EvL := EvL + D;
end;

procedure StartPlayback(StartRec : LongInt; var NextRec : LongInt);
{ Fills the ring, puts the first frame up (or ready), starts the audio. }
var
   i : integer;
   P : LongInt;
   E : byte;
   ASize : word;
   AP : pointer;
begin
   Base := StartRec;
   Ev := 0;  EvL := 0;
   for i := 0 to MAX_RING - 1 do SlotValid[i] := false;
   ReadFail := false;
   CopyFail := false;
   RActive := false;
   PrepState := 0;
   ShownRec := Base - 1;
   FillChar(AudBase^, AudTotal, $80);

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
         StartRead(NextRec);
         while RActive do ReadStep;
         if not ReadFail then Inc(NextRec);
      end;
   if ReadFail then
      begin
         NumRecs := NextRec;
         ReadFail := false;
      end;

   { the first frame: copied now; up at once without a leading chunk,    }
   { else it goes up with the first interrupt                           }
   if (NextRec > Base) and SlotHas(Base) then
      begin
         if NoFlip then
            begin
               WritePalette(PRing[integer(Base mod RingD)]);
               StartCopy(Base);
               while PrepState = 1 do CopyStep;
               ShownRec := Base;
               PrepState := 0;
               Inc(StShown);
            end
         else
            begin
               StartCopy(Base);
               while PrepState = 1 do CopyStep;
               if Prime = 0 then Flip;
            end;
      end;

   PauseAcc := 0;
   if TIMING_ON then RunStart := GetStamp;
   StartAudioHW;
end;

procedure SkipAhead(var NextRec : LongInt);
{ The disk fell behind: jump to a record whose block is still 2 away; the }
{ blocks in between play silence.                                        }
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
   DSPWrite($D0);
   repeat
      Ch := ReadKey;
      if Ch = #0 then
         begin
            ReadKey;
            Ch := #1;
         end;
   until (Ch = #32) or (Ch = #27);
   if Ch = #27 then USER_QUIT := true;
   DSPWrite($D4);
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
               Ch := ReadKey;
               case Ch of
                  #73 : begin RateUp; ApplyRate; end;
                  #81 : begin RateDown; ApplyRate; end;
                  #63 : LOOP_PLAY := true;
                  #72 : VolumeUp;
                  #80 : VolumeDown;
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
var
   NextRec, nd, EndEv, Target : LongInt;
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
         Target := Base - Prime + EvL;
         DisplayService(Target);
         if PrepState = 1 then
            begin
               CopyStep;
               UpdateEv;
               DisplayService(Base - Prime + EvL);
            end;

         EndEv := NumRecs + Prime - Base;
         if RActive then
            begin
               ReadStep;
               if not RActive then
                  begin
                     if ReadFail then
                        begin
                           NumRecs := RRec;
                           ReadFail := false;
                        end
                     else
                        NextRec := RRec + 1;
                  end;
            end
         else if NextRec < NumRecs then
            begin
               nd := NextRec + Prime - Base;
               if nd <= EvL then
                  SkipAhead(NextRec)
               else if (nd <= EvL + RingD) and
                       (NextRec < LowNeeded(Base - Prime + EvL) + RingD) then
                  StartRead(NextRec);
            end
         else
            if (not Silenced) and (EvL >= EndEv - 1) then
               begin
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
   CurrentFrame := ShownRec + 1;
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
      begin
         while not KeyPressed do;
         FlushKeys;
      end;
   BackToText;
end;

{ ======================================================================== }
{  -TIMING report                                                           }
{ ======================================================================== }
procedure ShowTiming;
var
   FileFps, RunS, X : Real;
   RB : LongInt;
begin
   Writeln;
   TextColor(15);
   Write(' TIMING  VESA ', ScrW, ' x ', ScrH, '  PLAYVSPV');
   TextColor(7);
   Writeln;
   RB := FrameSz + BufferSize + PAL_BYTES;
   if VideoHeader.X_FPS > 0 then FileFps := VideoHeader.X_FPS / 100.0
   else FileFps := VideoHeader.FPS;
   Writeln('  frame ', FrmW, ' x ', FrmH, ',  record ', RB, ' bytes,  ',
           'pitch ', Pitch, ',  window ', WinBytes div 1024, ' KB (', GranBytes div 1024, ' KB steps)');
   if NoFlip then Writeln('  one page (no page flipping)') else Writeln('  two pages, flipped');
   if FileFps > 0 then
      Writeln('  file rate ', FileFps:0:2, ' fps = ', RB * FileFps / 1024.0:0:1,
              ' KB/s needed  (KB = 1024)');
   Writeln('  ring: ', RingD, ' video slots in XMS, ', RingK, ' audio slots of ', BufferSize, ' bytes');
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
   Writeln('  frames not shown   ', StLate:8, '   (not read or copied in time)');
   Writeln('  records skipped    ', StSkipped:8, '   (disk too slow: audio of these is silent)');
   Writeln;
   if StRecN > 0 then
      begin
         X := StRecSum / StRecN / 1193.182;
         Writeln('  record read avg    ', X:8:2, ' ms   max ', StRecMax / 1193.182:0:2, ' ms',
                 '   = ', (RB / 1024.0) / (X / 1000.0):0:0, ' KB/s (disk + XMS)');
      end;
   if StCopyN > 0 then
      begin
         X := StCopySum / StCopyN / 1193.182;
         Writeln('  frame copy avg     ', X:8:2, ' ms   max ', StCopyMax / 1193.182:0:2, ' ms',
                 '   = ', (FrameSz / 1024.0) / (X / 1000.0):0:0, ' KB/s (XMS to video memory)');
      end;
   Writeln;
end;

label
 fileretry;
var FileTrys : integer;
    VolL, VolR : byte;
    MarkSaved : boolean;
    StartRec, FSize, PP, Avail : LongInt;
    SE : byte;

Begin
   PAUSE_AT_END := false;
   TIMING_ON := false;
   NO_BOOKMARK := false;
   LOOP_PLAY := false;
   FORCE_NOFLIP := false;
   USER_QUIT := false;
   SHOW_STATS := false;
   StartFrame := 0;
   FileTrys := 0;
   RingArg := 0;
   ISRInstalled := false;
   AudioRunning := false;
   InGraphics := false;
   XAlloc := false;
   PITChanged := false;
   VGACompat := true;
   ClrScr;

   If (ParamCount = 0) then
      Begin
         Instructions;
         Halt(1);
      end;

   if ParamCount > 1 then ParseParms;

   FileStr := ParamStr(1);
   For Loop := 1 to Ord(FileStr[0]) do
      FileName[Loop] := FileStr[Loop];
   FileName[Ord(FileStr[0])+1] := #0;
fileretry:
   asm
      push  ds
      mov   ax,seg FileName
      mov   ds,ax
      mov   dx,offset FileName
      mov   ax,3D00h
      int   21h
      jnc   @@Success
      @@Fail:
         mov   [ReadError],al
         jmp   @@Finish
      @@Success:
         mov   [FileHandle],ax
         mov   [ReadError],0
      @@Finish:
      pop   ds
   end;

   If (ReadError <> 0) then
      Begin
         if FileTrys = 0 then
          begin
            FileStr := FileStr + '.SPV';
            For Loop := 1 to Ord(FileStr[0]) do
            FileName[Loop] := FileStr[Loop];
            FileName[Ord(FileStr[0])+1] := #0;
            Inc(FileTrys);
            goto fileretry;
          end;
         Writeln(' Invalid filename: ',Paramstr(1));
         Halt(2);
      end;

   If not ReadVideoHeader then
     begin
        Writeln;
        Writeln(' ',FileStr,' is not a VESA SPV video (VTYPE 87, 640 x 480 or 800 x 600).');
        if VideoHeader.VTYPE = 86 then Writeln(' It is a Mode 13h video: play it with PLAYSPV.');
        if VideoHeader.VTYPE = 88 then Writeln(' It is a Mode X / 16 colour video: play it with PLAYSPV.');
        Writeln;
        Halt(4);
     end;

   { ---- the two things this player cannot do without ---- }
   if not XMS_Init then
     begin
        Writeln;
        TextColor(12); Write(' No XMS memory manager found.');
        TextColor(7);
        Writeln(' PLAYVSPV keeps its frames in extended memory:');
        Writeln(' load HIMEM.SYS (DEVICE=HIMEM.SYS in CONFIG.SYS) and try again.');
        Writeln;
        Halt(6);
     end;
   if (not VBE_GetInfo(VInfo)) or (VInfo.Version < $0200) then
     begin
        Writeln;
        TextColor(12); Write(' No VESA BIOS 2.0 found');
        TextColor(7);
        if VInfo.Version > 0 then
           Writeln(' (this card has VESA ', Hi(VInfo.Version), '.', Lo(VInfo.Version), ').')
        else
           Writeln('.');
        Writeln(' PLAYVSPV needs a VESA 2.0 video BIOS (or a VESA driver such as UNIVBE).');
        Writeln;
        Halt(7);
     end;
   VGACompat := (VInfo.Caps and 2) = 0;
   if not FindMode(ScrW, ScrH) then
     begin
        Writeln;
        TextColor(12); Write(' This video card has no ', ScrW, ' x ', ScrH, ' 256 colour VESA mode.');
        TextColor(7);
        Writeln;
        Writeln;
        Halt(7);
     end;
   if (MInfo.Attr and $20) <> 0 then VGACompat := false;

   { Record layout.  With an audio chunk of 2048 bytes or less the file has  }
   { one leading chunk: record i = audio chunk i+1, frame i, palette i.      }
   if BufferSize < 2049 then Prime := 1 else Prime := 0;
   RecSize := LongInt(BufferSize) + FrameSz + PAL_BYTES;
   FileSeek(FileHandle, 0, 2, FSize, SE);
   FileSeek(FileHandle, 512, 0, PP, SE);
   Avail := Trunc((Unsigned(FSize) - 512.0 - LongInt(Prime) * BufferSize) / RecSize);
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
       SB_GetMasterVolume(VolL, VolR);
       if VolR > VolL then VolL := VolR;
       Volume := VolL shr 3;
       DSPMajor := 0;
       if SB16_EXACT then
          begin
             DSPWrite($E1);
             DSPMajor := DSPRead;
             VolL := DSPRead;
          end;
      end
   else
     begin
      writeln;
      writeln(' No Sound Blaster Detected !');
      halt(4);
     end;

   OldExitProc := ExitProc;
   ExitProc := @RingExit;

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

   if TIMING_ON then PITTimingStart;

   if not SetUpScreen then
     begin
        BackToText;
        Writeln;
        Writeln(' The VESA BIOS did not set mode ', Hex4(VMode), 'h (', ScrW, ' x ', ScrH, ' x 256).');
        Writeln;
        Halt(7);
     end;

   StartRec := StartFrame;
   repeat
      PlayRun(StartRec);
      StartRec := 0;
   until USER_QUIT or not LOOP_PLAY;

   if CurrentFrame < VideoHeader.NumFrames then
      PAUSE_AT_END := false;

   MarkSaved := false;
   if not NO_BOOKMARK then
      begin
         if USER_QUIT and (CurrentFrame > 0) and
            (CurrentFrame < NumRecs) then
            MarkSaved := WriteBookmark(CurrentFrame)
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
