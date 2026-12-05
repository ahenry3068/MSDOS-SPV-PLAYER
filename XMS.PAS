Unit XMS;
{ ===========================================================================}
{  Extended memory (XMS 2.0 / 3.0, HIMEM.SYS) for PLAYVSPV: find the        }
{  driver, allocate one block, copy between it and real mode memory.         }
{  A real mode address (handle 0) may be any address below 1 MB, so a copy  }
{  can go straight from XMS into the VESA bank window at A000h.              }
{  Every copy length must be even (XMS rule).                                }
{                                                                            }
{  By Anthony W. Henry, MIT-0.                                               }
{ ===========================================================================}

Interface

var
   XmsError : byte;            { BL of the last failed call }

function XMS_Init : boolean;                    { driver present? }
function XMS_FreeKB : word;                     { largest free block, KB (64 MB at most) }
function XMS_Alloc(KB : word; var Handle : word) : boolean;
procedure XMS_Free(Handle : word);
{ Real memory -> XMS block at Ofs }
function XMS_Put(Src : pointer; Handle : word; Ofs : LongInt; Len : LongInt) : boolean;
{ XMS block at Ofs -> real memory }
function XMS_Get(Handle : word; Ofs : LongInt; Dst : pointer; Len : LongInt) : boolean;

Implementation

type
   TXmsMove = record
      Len       : LongInt;
      SrcHandle : word;
      SrcOfs    : LongInt;     { handle 0: segment:offset (offset in the low word) }
      DstHandle : word;
      DstOfs    : LongInt;
   end;

var
   XmsEntry : pointer;
   MoveRec  : TXmsMove;        { in the data segment: the driver wants DS:SI }

function XMS_Init : boolean; assembler;
asm
   mov  ax, 4300h
   int  2Fh
   cmp  al, 80h
   jne  @No
   mov  ax, 4310h
   int  2Fh
   mov  word ptr [XmsEntry], bx
   mov  word ptr [XmsEntry+2], es
   mov  al, 1
   jmp  @Done
@No:
   xor  al, al
@Done:
end;

function XMS_FreeKB : word; assembler;
asm
   mov  ah, 08h
   xor  bl, bl
   call dword ptr [XmsEntry]
   { AX = largest free block in KB (0 and BL = error when there is none) }
end;

function XMS_Alloc(KB : word; var Handle : word) : boolean; assembler;
asm
   mov  ah, 09h
   mov  dx, KB
   call dword ptr [XmsEntry]
   or   ax, ax
   jnz  @Ok
   mov  [XmsError], bl
   xor  al, al
   jmp  @Done
@Ok:
   les  di, Handle
   mov  es:[di], dx
   mov  al, 1
@Done:
end;

procedure XMS_Free(Handle : word); assembler;
asm
   mov  ah, 0Ah
   mov  dx, Handle
   call dword ptr [XmsEntry]
end;

function DoMove : boolean; assembler;
asm
   mov  si, offset MoveRec
   mov  ah, 0Bh
   call dword ptr [XmsEntry]
   or   ax, ax
   jnz  @Ok
   mov  [XmsError], bl
   xor  al, al
   jmp  @Done
@Ok:
   mov  al, 1
@Done:
end;

function XMS_Put(Src : pointer; Handle : word; Ofs : LongInt; Len : LongInt) : boolean;
begin
   MoveRec.Len := Len;
   MoveRec.SrcHandle := 0;
   MoveRec.SrcOfs := LongInt(Src);
   MoveRec.DstHandle := Handle;
   MoveRec.DstOfs := Ofs;
   XMS_Put := DoMove;
end;

function XMS_Get(Handle : word; Ofs : LongInt; Dst : pointer; Len : LongInt) : boolean;
begin
   MoveRec.Len := Len;
   MoveRec.SrcHandle := Handle;
   MoveRec.SrcOfs := Ofs;
   MoveRec.DstHandle := 0;
   MoveRec.DstOfs := LongInt(Dst);
   XMS_Get := DoMove;
end;

begin
   XmsEntry := nil;
   XmsError := 0;
end.
