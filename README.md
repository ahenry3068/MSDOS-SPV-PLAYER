# MS-DOS players for the X16 Movie Maker

**PLAYSPV, PLAYVSPV and TPLAY: MS-DOS players for the videos the X16 Movie Maker writes.**
MIT-0 licensed · by Anthony W. Henry

| Player | Plays | Hardware |
|---|---|---|
| [PLAYSPV](#playspv-ms-dos) | SPV VTYPE 86 / 88: VGA mode 13h, Mode X, 16 colour | 386 or better, VGA, Sound Blaster |
| [PLAYVSPV](#playvspv-ms-dos-vesa) | SPV VTYPE 87: VESA 640 x 480 / 800 x 600, 256 colours | fast PC (P3 / P4 class), VESA BIOS 2.0, XMS, Sound Blaster |
| [TPLAY](#tplay-tandy-1000) | TVD1: Tandy 1000 160 x 150 to 160 x 200, 16 colours | Tandy 1000 TX (or a 1000 with the 3 voice sound chip and video mode 8) |

The Movie Maker embeds each player and writes it, with a `.BAT` that starts the movie, next to
every video it makes for that machine, so a finished video plays on a real DOS machine, or in
DOSBox, with no extra tools.

---

# PLAYSPV (MS-DOS)

PLAYSPV plays the VGA and Mode X flavors of SPV video (the format the X16 Movie
Maker writes for MS-DOS) with Sound Blaster audio.

> ## Only plays MS-DOS SPV files (VTYPE 86 and 88)
>
> PLAYSPV plays **only SPV videos made for MS-DOS: VTYPE 86 (VGA) and VTYPE 88
> (Mode X / 16 color)**. It does **not** play videos made for the Commander X16
> (sprite or bitmap types 1 to 9, 21 to 29, and so on), desktop-only types, or
> Amiga videos. Make the video with the X16 Movie Maker's MS-DOS output option.
> To play X16 videos use the X16 players or VIDKIT on a Commander X16.

> **Status: EXPERIMENTAL.** This is the interrupt driven ("I") version.
> `PLAYSPV.EXE` is built from this source with Turbo Pascal 7.

## What it plays

Only these two types (anything else is rejected):

| SPV VTYPE | Video |
|---|---|
| 86 | VGA, BIOS mode 13h (320x200, 256 colors) |
| 88 | Mode X (256 colors) |
| 88 with BPP 4 | 16 color planar (BIOS mode 0Dh, 320 wide, up to 200 lines), 16 entry palette per frame |

Audio is **unsigned 8-bit PCM** embedded in the video frames (the player has no stereo or 16-bit support). See the SPV
format specification for the file layout.

## How it works

- The audio is one DMA buffer played in auto-init mode (Sound Blaster DSP command
  1Ch). The sound card interrupt arrives once per video frame, so **the audio rate
  is the clock and the frame rate follows it**.
- That interrupt puts the next frame on the screen itself. There is one interrupt
  routine for Mode 13h and a separate one for Mode X.
- The main program only keeps a read-ahead ring of video frames (and the audio
  buffer) full from disk.
- If the disk falls behind, records are skipped (video and audio, with silence for
  the skipped audio) and the player catches up.

## Requirements

- MS-DOS (or DOSBox) in real mode, **386 or better**.
- VGA.
- A Sound Blaster or compatible card (8-bit DMA). Detection, speaker, mixer and
  the DMA buffer come from `SB_UNIT.PAS`.
- To build: **Turbo Pascal 7.0** (real mode target).

## Usage

```
PLAYSPV <filename> [options]
```

The `.SPV` extension may be left off.

| Option | Meaning |
|---|---|
| `-P` / `-PAUSE` | Pause on the last frame |
| `-INFO` / `-STATS` | Print video information |
| `-LOOP` | Restart automatically at the end |
| `-NOBOOKMARK` | Ignore bookmarks this run |
| `-TIMING` | Show time spent per phase and ring / interrupt statistics at the end |
| `-RING=n` | Number of video read-ahead slots, 2 to 8 |

### Keys while playing

| Key | Action |
|---|---|
| ESC | Quit |
| SPACE | Pause / resume |
| Up / Down | Volume up / down |
| PgUp / PgDn | Audio rate up / down |
| R | Restore the original audio rate |
| F5 | Loop at the end |

### Bookmarks

Quitting mid-video saves the frame number to a `.MRK` file next to the video
(same name, `.MRK` extension). The next run resumes from there. `-NOBOOKMARK` ignores it.

## Building

1. Put `PLAYSPV.PAS`, `SB_UNIT.PAS` and `MODE_X.PAS` in one folder.
2. Compile with Turbo Pascal 7: `tpc PLAYSPV.PAS` (or compile in the IDE with the
   target set to MS-DOS real mode). The result is `PLAYSPV.EXE`.

`SB_UNIT.PAS` must have the `SB_InitDSPDMA(Toggle, Rate, DataLength)` procedure
that takes the sample rate (the version in this repo does).

## Files

| File | Purpose |
|---|---|
| `PLAYSPV.PAS` | The player |
| `SB_UNIT.PAS` | Sound Blaster unit (see credits) |
| `MODE_X.PAS` | Mode 13h / Mode X helpers |
| `PLAYSPV.EXE` | The built player |
| `LICENSE` | MIT-0 (all three players) |

## Tested on

*Not recorded yet (real hardware, DOSBox, DOSBox-X, 86Box ...).*

---

# PLAYVSPV (MS-DOS, VESA)

**Plays VESA SPV videos (VTYPE 87): 640 x 480 or 800 x 600, 256 colours.** Made by the X16 Movie
Maker's VGA / MS-DOS choices "VESA 640x480" and "VESA 800x600". Meant for fast machines
(Pentium III / 4 class); an ISA 486 is far too slow for these frame sizes.

> **Status: EXPERIMENTAL.** Built with Turbo Pascal 7 and playing: in DOSBox, and on a 3.4 GHz
> Pentium 4 in a Windows XP command prompt (640 x 360, 12 fps). `PLAYVSPV.EXE` is built from this source.

## Requirements

- MS-DOS, FreeDOS, Windows 9x DOS mode or DOSBox, **386 or better**.
- A **VESA BIOS 2.0** (or a VESA driver such as UNIVBE) with a 640 x 480 or 800 x 600 256 colour
  banked mode. Without it PLAYVSPV says so and stops.
- An **XMS driver** (HIMEM.SYS): the frames are read ahead into extended memory (about 2.5 MB at
  640 x 480 and 4 MB at 800 x 600 with the default 8 slots). Without it PLAYVSPV says so and stops.
  EMM386 is fine.
- A Sound Blaster or compatible card (8-bit DMA, IRQ below 8), as PLAYSPV.
- Files up to 4 GB (FAT32 or an ISO CD): file offsets are handled as unsigned 32 bit numbers.

## Data rates (picture only)

| | 10 fps | 12 fps | 15 fps |
|---|---|---|---|
| 640 x 480 | 3.1 MB/s | 3.7 MB/s | 4.6 MB/s |
| 800 x 600 | 4.8 MB/s | 5.8 MB/s | 7.2 MB/s |

## Usage

`PLAYVSPV <filename> [options]`: the same options and keys as PLAYSPV, plus

| Option | Meaning |
|---|---|
| `-RING=n` | Video read-ahead slots in XMS, 2 to 16 (default 8) |
| `-NOFLIP` | One video page (for a card whose page flip fails; may tear) |

## How it works

- The Sound Blaster interrupt only counts audio blocks (one per frame): the audio is the clock.
- The main loop works in small steps so the picture is never far behind: a 32 KB piece of the
  file into conventional memory and on into the XMS ring; up to 64 KB of the next frame from XMS
  into the hidden video page through the VESA bank window; and, when the frame's audio block
  starts, a page flip at the vertical retrace (VBE 4F07h) with the frame's palette.
- If the disk falls behind, records are skipped (with silence), as PLAYSPV.
- A picture smaller than the screen (a 16:9 video is 640 x 360 or 800 x 450) is centred between
  black bars.
- `-TIMING` reports the disk + XMS read speed and the XMS to video memory copy speed.

## Building

Put `PLAYVSPV.PAS`, `XMS.PAS`, `VBE.PAS` and `SB_UNIT.PAS` in one folder and compile with Turbo
Pascal 7: `tpc PLAYVSPV.PAS`. PLAYVSPV uses the CRT unit, so on a fast CPU build it with a TP7
whose CRT is patched (the stock one stops with "Runtime error 200" above about 200 MHz).

| File | Purpose |
|---|---|
| `PLAYVSPV.PAS` | The VESA player |
| `XMS.PAS` | HIMEM.SYS calls |
| `VBE.PAS` | VESA BIOS calls |
| `PLAYVSPV.EXE` | The built VESA player |

---

# TPLAY (Tandy 1000)

**Plays TVD1 videos on a Tandy 1000 TX:** a picture band of 160 x 150 (16:9) up to the full
160 x 200 screen in 16 colours (video mode 8, double buffered on pages 7 and 6) with 4 bit sound on the SN76496's channel 0 volume
register. Made by the X16 Movie Maker's VGA / MS-DOS choice "Tandy 1000 TVD" (or by `tvdconv.py`).

> **Status: EXPERIMENTAL (a prototype).** `TANDY/TPLAY.EXE` is built from `TANDY/TPLAY.PAS`.

## How it works

- The timer interrupt plays the sound, one 4 bit sample at a time through port C0h.
  **The audio is the clock:** frame *n* is shown when *n* x (samples a frame) samples have played.
- A pre-roll of audio is queued before the first picture.
- A record read too late has its picture skipped (only its audio is read), so the sound never
  waits for the disk.
- The picture is drawn into the hidden page and flipped. Where the band goes (its first screen
  line and its lines) comes from the file header, so every height the Movie Maker writes
  (150, 166, 178 or 200 lines) is shown in place. A header without a band is taken as the old
  150 line band on lines 25-174; a band that would not fit the screen is refused.

## Requirements

- A Tandy 1000 TX, or another Tandy 1000 with video mode 8 (160 x 200, 16 colours) and the
  3 voice sound chip at port C0h. Real mode, 286 code (`{$G+}`).
- To build: Turbo Pascal 7.0.

## Usage

```
TPLAY file[.TVD]
```

The `.TVD` can be left off. Esc stops. A summary (frames shown and skipped, frames a second) is written to `TPLAY.TXT`.

## Building

`tpc TPLAY.PAS` in the `TANDY` folder (no other units).

| File | Purpose |
|---|---|
| `TANDY/TPLAY.PAS` | The Tandy 1000 player: its BIOS / DOS calls, reads, timing and ring copy in assembler |
| `TANDY/TPLAY.EXE` | The built player |
| `TANDY/TPLAYPAS.PAS` | The same player all in Pascal (slower, about 0.3 frames a second less on the TX, but easier to read) |
| `TANDY/TPLAYPAS.EXE` | It built |

The TVD1 format is described in the X16 Movie Maker (`README-TANDY.md`, `TVD-WRITER.BM`).

---

## Credits and licenses

- `PLAYSPV.PAS`: by Anthony W. Henry, **MIT-0**.
- `SB_UNIT.PAS`: "Version 1.0, January 1993". Its header says "This package is public
  domain. Use it, distribute it, and modify it." The original author is not named
  in the file. It has been modified for this player.
- `MODE_X.PAS`: by Anthony W. Henry, **MIT-0**.
- `PLAYVSPV.PAS`, `XMS.PAS`, `VBE.PAS`: by Anthony W. Henry, **MIT-0**.
- `TANDY/TPLAY.PAS`, `TANDY/TPLAYPAS.PAS`: by Anthony W. Henry, **MIT-0**.

Part of the X16 Movie Maker project; see the SPV video format specification there.
