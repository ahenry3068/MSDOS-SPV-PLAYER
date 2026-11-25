# PLAYSPV (MS-DOS)

**An MS-DOS player for SPV videos made by the X16 Movie Maker.**
MIT-0 licensed · by Anthony W. Henry

PLAYSPV plays the VGA and Mode X flavors of SPV video (the format the X16 Movie
Maker writes for MS-DOS) with Sound Blaster audio. The Movie Maker embeds this
player in its "MS-DOS" output so that a finished video can be played on a real
DOS machine, or in DOSBox, with no extra tools.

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
| `LICENSE` | MIT-0 |

## Tested on

*Not recorded yet (real hardware, DOSBox, DOSBox-X, 86Box ...).*

## Credits and licenses

- `PLAYSPV.PAS`: by Anthony W. Henry, **MIT-0**.
- `SB_UNIT.PAS`: "Version 1.0, January 1993". Its header says "This package is public
  domain. Use it, distribute it, and modify it." The original author is not named
  in the file. It has been modified for this player.
- `MODE_X.PAS`: by Anthony W. Henry, **MIT-0**.

Part of the X16 Movie Maker project; see the SPV video format specification there.
