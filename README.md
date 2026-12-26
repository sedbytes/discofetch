# DiscoFetch

An unofficial [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS) Lua mod for **Dead as Disco**. It adds songs
to your library without leaving the game. Press **Ctrl+F10**, type a song name (or paste a YouTube link
or a local file path), press **Enter**, and about 30 seconds later the song is in your song list, beat-mapped.

With the optional **stem engine**, DiscoFetch also splits each song into drums, bass, vocals, guitar, piano and
the rest, finds the beat of each one, and lets you pick which stem the song syncs to.

![The DiscoFetch panel open over the title screen, with "Daft Punk - One More Time" typed in the search field](docs/screenshots/panel.jpg)

Without the stem engine, DiscoFetch does no beat detection of its own. It drives the game's built-in song importer: the same
decode, normalize, BeatThis beat analysis and save steps that the in-game "import song" button uses.
The result is a normal imported song (`ImportedSongs\<name>\Audio.ogg` + `Meta.json`), the same as one
you imported by hand.

> Not affiliated with or endorsed by Brain Jar Games. Using any mod turns off leaderboards in the game.

## What it does

1. **Gets the audio**
   - A typed song name searches YouTube Music's *songs* results first, which gives studio audio
     without music-video intros or skits. If that finds nothing, it falls back to a plain YouTube search.
   - A pasted link is downloaded as-is.
   - A local `.mp3` / `.ogg` / `.wav` / `.flac` path is used directly, with no download. Files above 48 kHz
     are first converted to a FLAC copy, because the game's beat analysis never finishes on them.
   - Downloads are saved as FLAC, MP3 or WAV; choose in the panel. FLAC and WAV avoid a second lossy
     encode, but can't sound better than YouTube's own audio.
2. **Imports it with the game's own code:** decode, beat analysis (BPM, beat offset, fit quality),
   then save. The title and artist come from the video or file metadata.
3. **Shows progress:** a small banner in the top-right corner shows each step (Downloading, Decoding,
   Finding the beat, Saving, Encoding audio, Imported). You can enter several songs in a row.

Typical time per song is 25–40 s: about 5 s to download, 4 s to decode, 10–20 s for beat analysis,
and a few seconds to encode.

| Finding the beat | Imported |
| --- | --- |
| ![The panel log during an import, with the corner banner showing "Finding the beat"](docs/screenshots/importing.jpg) | ![The panel log after a finished import: 164 BPM, beat offset 61 ms, imported in 30 s](docs/screenshots/imported.jpg) |

## Stem sync

The game finds the beat in the full mix, and vocals or synths can pull it off. A single stem is often much
clearer: on "Sweet Dreams", 76% of the beats found in the full mix land on the grid, against 100% for the drums.

When a song has been analysed, it waits in the panel until you choose:

- **Tick a row** to sync to that stem. *On beat* is how many of the detected beats fit the BPM; *heard* is how
  much of the song has a beat in that stem. You want both high. Drums are usually best.
- **Tick several stems** to analyse them together. This takes a few extra seconds.
- **[ - ] / [ + ]** halve or double the BPM each time you press them (x1/2, x1, x2, x4...). The song stays in sync:
  every beat that remains is still on a detected beat, starting from a downbeat. The game only accepts 50 to
  320 BPM, so a button goes grey when the next step would pass that.
- **Shift half a beat** moves the grid if it landed on the off-beats. Below x1, it switches to another set of
  beats.
- **Tempo sections** appears when one BPM doesn't fit, such as a live drummer who drifts. It follows the tempo
  with several sections.
- **Game's own analysis** imports the song as if stem sync were off.

Press **Enter** with an empty text box, or click **Import**, to continue. Songs that are waiting are still there
after you restart the game.

### Tune a song at any time

Highlight one of your songs in the game's song list, or start playing it, and press **Ctrl+F10**. The panel opens
with that song, ready to tune, and follows when you click another one in the list. **My songs** lists all your
imported songs; type to filter. If a new song is waiting for its stem, the panel shows that first; click
**This song** to switch.

- **[ - ] / [ + ]**, **Shift half a beat** and **Tempo sections** work right away, starting from how the song is now.
- **Find stems** adds the stem rows. It runs in the background, so you can close the panel and play.
- **Save** (or Enter) takes effect immediately, because only the timing is rewritten and not the audio. **Undo** puts
  the previous timing back. The song's file as it was before the first change is kept in `DiscoFetch\originals`.

**Ctrl+=** doubles and **Ctrl+-** halves the beat of the current song without opening the panel, even in the middle
of a song. The music keeps its speed. The beats change at once, but the game only updates its internal BPM number,
which it uses for things like animation speed, when the song starts again.

This works for songs you imported, not for the game's own songs.

### Listen to the stems

The **Listen** row plays the full mix or any stem of the song in the panel, so you can hear what you are syncing
to. Tick several stems to hear them together; switching keeps your place in the song. Untick everything to pause,
and use **<< 10 s** / **10 s >>** to skip. It starts a little way into the song, because intros are often silent.
The game's own music pauses meanwhile and continues when you close the panel or move to another song.

This needs the separated audio. If it was deleted because **Keep stems** is off, **Get stem audio** makes it again.
`listenVolume` in `config.lua` sets how loud it is.

### Several songs at once

Downloads (up to 3), one stem analysis and one import run at the same time, so you can enter several songs in a
row. The banner shows a line for each. `maxDownloads` and `stemJobs` in `config.lua` change the limits.

**Keep stems** saves the separated audio in `DiscoFetch\stems` (roughly 40 MB per song). When it's off, the audio is
deleted after importing and made again if you need it. The BPM results are always kept, so choosing a different
single stem later is instant.

### Install the stem engine

It needs about 4 GB of disk space, and an NVIDIA graphics card is strongly recommended. Install
[uv](https://docs.astral.sh/uv/), then run the setup script from a copy of this repository:

```powershell
winget install astral-sh.uv
```

```powershell
powershell -ExecutionPolicy Bypass -File engine\setup.ps1
```

Add `-Cpu` if you don't have an NVIDIA card; it works, but a song takes 10 minutes or more. Everything goes into
`%USERPROFILE%\.discofetch`; delete that folder to uninstall it. Restart the game afterwards.

On an RTX 5070, a 3 to 4 minute song takes 50 to 80 seconds with the game open. It uses the graphics card at the same
time as the game, so expect lower frame rates if you play meanwhile. Set `stemDevice = "cpu"` to avoid that.

## Requirements

- Dead as Disco on Windows. Tested on build v0.4.0 (Unreal Engine 5.8).
- [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS/releases) **v4.0.0**, configured as described in
  [docs/ue4ss-settings.md](docs/ue4ss-settings.md). This step is required: the default settings
  crash this game.
- For downloads (not needed for local files):
  - [yt-dlp](https://github.com/yt-dlp/yt-dlp)
  - [ffmpeg](https://ffmpeg.org/download.html)
  - Recommended: [Deno](https://deno.com/). yt-dlp uses it for YouTube and fails more often
    (HTTP 403) without it.

Quick install of the tools with winget:

```powershell
winget install yt-dlp.yt-dlp
```

```powershell
winget install Gyan.FFmpeg
```

```powershell
winget install DenoLand.Deno
```

## Install

1. Install UE4SS 4.0.0: extract it into `Dead as Disco\Pagoda\Binaries\Win64\`, so that
   `dwmapi.dll` sits next to `PagodaSteam-Win64-Shipping.exe`.
2. Apply the settings in [docs/ue4ss-settings.md](docs/ue4ss-settings.md).
3. Copy the `DiscoFetch` folder into `Pagoda\Binaries\Win64\ue4ss\Mods\`.
4. Add `DiscoFetch : 1` to `ue4ss\Mods\mods.txt`, above the `Keybinds` line.
5. If yt-dlp or ffmpeg isn't on your PATH, copy `DiscoFetch\config.example.lua` to
   `DiscoFetch\config.lua` and set the paths.
6. Start the game. `ue4ss\UE4SS.log` should show `[DiscoFetch] ready`.

To uninstall, delete the `DiscoFetch` folder. To remove UE4SS entirely, delete `dwmapi.dll`.

## Use

| Key | Action |
| --- | --- |
| Ctrl+F10 | open or close the panel |
| Ctrl+= / Ctrl+- | double / halve the beat of the current song |
| Enter | fetch what's in the text box; if it's empty, import the waiting song |
| Esc | close the panel |

While the panel is open, it takes the keyboard. Close it to get back to the game.

You can also add requests without the panel: append one line per song to `DiscoFetch\request.txt`.
The mod reads it every second.

The panel shows a short log of each step. `DiscoFetch\status.log` has the full detail, including file
paths and the game's object names.

## Settings

See [`DiscoFetch/config.example.lua`](DiscoFetch/config.example.lua):

| Setting | Default | |
| --- | --- | --- |
| `ytdlp` | `"yt-dlp"` | path to yt-dlp, or a name on PATH |
| `ffmpegDir` | `nil` | folder with ffmpeg.exe; `nil` = PATH |
| `downloadFormat` | `"flac"` | `"flac"`, `"mp3"` or `"wav"`; the panel's choice wins |
| `stemSync` | `true` | pick a stem before importing (needs the stem engine); the panel's choice wins |
| `keepStems` | `false` | keep the separated audio; the panel's choice wins |
| `stemModel` | `"bs-roformer-sw"` | or `"htdemucs_ft"` (drums, bass, vocals, other) |
| `stemDevice` | `"auto"` | `"cpu"` never uses the graphics card |
| `engineDir` | `nil` | where the stem engine is installed; `nil` = `%USERPROFILE%\.discofetch` |
| `keepJobFiles` | `false` | keep the job `.bat`/`.log` files after a successful import |
| `debug` | `false` | enables `!debug`, `!uistate`, `!click <control>`, `!shot`, `!cmd <console command>`, `!delete <uniqueId>` in `request.txt` |

## Known limits

- **Beat timing without stem sync:** it's whatever the game's analysis finds. Songs with a weak or changing beat
  can come out slightly off. Check the fit value in `status.log` (below about 0.7 is suspect), then re-sync the song
  to a stem or fix it in the game's song editor.
- **Tempo changes** need the stem engine; the game's own analysis finds a single BPM.
- **Stems without a beat:** vocals, piano and "other" often have no steady beat. The panel says so.
- **YouTube 403s:** YouTube sometimes refuses downloads for a minute or two. DiscoFetch tries three
  times; if all three fail, enter the song again a little later.
- **Dropped songs:** the game sometimes discards a half-imported song, most often when you change level
  during decoding or analysis, but it has also happened on the title screen. DiscoFetch notices this and
  retries (up to 3 times).
- **Keep the `downloads` folder:** the game records each song's original audio file and refuses to
  play the song ("Original source file no longer exists") if it is deleted or moved.
- **Game updates:** DiscoFetch calls the game's internal import functions
  (`PagodaSongCatalogSubsystem`), so a game update can break it.

## How it works (for modders)

- **Downloading:** yt-dlp runs in a detached `.bat` file per job, so the game never blocks on it.
  The mod polls for a `.done` file.
- **Import calls:** it calls `LoadNewSongRawDataForImport`, `AnalyseSong`, `ApplyAnalyseResult`,
  `TryAddAndSaveImportedSong` and `UnloadSongRawDataAfterImport` on `PagodaSongCatalogSubsystem`.
- **No callbacks:** the delegate arguments are passed as `nil`. Binding a Lua callback
  (`BindUFunction`) crashes on UE 5.8, so the mod polls object state instead.
- **Finding the new song:** `PagodaSong` objects are caught with `NotifyOnNewObject`, because
  `FindAllOf` doesn't see objects created after UE4SS started.
- **Waiting for the encode:** after "saved", the game encodes `Audio.ogg` in the background, and
  unloading the raw audio too early writes a silent file. The mod waits for the file size to stop changing.
- **The panel:** a UMG widget built at runtime (no `.pak` needed). Its controls are check boxes read four times
  a second, since a click callback would crash.
- **Setting the sync:** `PagodaSong:SetTempoAndBeatOffset(bpm, ms)` after `ApplyAnalyseResult`, and
  `SongCrafterData.CustomTempoSections` for tempo sections.
- **Re-syncing:** `LoadRawDataForExistingImportedSong` with the original file, set the tempo, then
  `TryAddAndSaveImportedSong`. Don't use `RenameImportedSong` to save: without the raw audio loaded, it deletes the song.
- **The stem engine** (`engine/`, a Python package called `discostems`) runs as a separate low-priority process and
  writes a tab-separated results file. It separates with BS-Roformer-SW through
  [audio-separator](https://github.com/nomadkaraoke/python-audio-separator) and finds beats with
  [Beat This!](https://github.com/CPJKU/beat_this). Its full-mix results match the game's own analysis closely.
- **Tests:** `engine\setup.ps1 -Dev`, then `python -m pytest engine` with the engine's Python.

## Legal

DiscoFetch only automates tools you install yourself. You're responsible for what you download and for
following YouTube's terms and your local copyright law. Importing audio you own (local files) needs no
downloader at all.

The setup script downloads the stem and beat models from their own hosts; they aren't part of this repository and
have their own terms. No clear licence was found for the BS-Roformer-SW weights, so check before any commercial use.

MIT licensed. See [LICENSE](LICENSE).
