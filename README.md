# DiscoFetch

An unofficial [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS) Lua mod for **Dead as Disco**. It adds songs
to your library without leaving the game. Press **Ctrl+F10**, type a song name (or paste a YouTube link
or a local file path), press **Enter**, and about 30 seconds later the song is in your song list, beat-mapped.

![The DiscoFetch panel open over the title screen, with "Daft Punk - One More Time" typed in the search field](docs/screenshots/panel.jpg)

DiscoFetch doesn't do its own beat detection. It drives the game's built-in song importer: the same
decode, normalize, BeatThis beat analysis and save steps that the in-game "import song" button uses.
The result is a normal imported song (`ImportedSongs\<name>\Audio.ogg` + `Meta.json`), the same as one
you imported by hand.

> Not affiliated with or endorsed by Brain Jar Games. Using any mod turns off leaderboards in the game.

## What it does

1. **Gets the audio**
   - A typed song name searches YouTube Music's *songs* results first, which gives studio audio
     without music-video intros or skits. If that finds nothing, it falls back to a plain YouTube search.
   - A pasted link is downloaded as-is.
   - A local `.mp3` / `.ogg` / `.wav` / `.flac` path is used directly, with no download.
2. **Imports it with the game's own code:** decode, beat analysis (BPM, beat offset, fit quality),
   then save. The title and artist come from the video or file metadata.
3. **Shows progress:** a small banner in the top-right corner shows each step (Downloading, Decoding,
   Finding the beat, Saving, Encoding audio, Imported). Requests queue up, so you can enter several in a row.

Typical time per song is 25–40 s: about 5 s to download, 4 s to decode, 10–20 s for beat analysis,
and a few seconds to encode.

| Finding the beat | Imported |
| --- | --- |
| ![The panel log during an import, with the corner banner showing "Finding the beat"](docs/screenshots/importing.jpg) | ![The panel log after a finished import: 164 BPM, beat offset 61 ms, imported in 30 s](docs/screenshots/imported.jpg) |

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
| Enter | fetch and import what's in the text box |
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
| `keepJobFiles` | `false` | keep the job `.bat`/`.log` files after a successful import |
| `debug` | `false` | enables `!debug`, `!uistate`, `!shot`, `!cmd <console command>`, `!delete <uniqueId>` in `request.txt` |

## Known limits

- **Beat timing:** it's whatever the game's analysis finds. Songs with a weak or changing beat can come
  out slightly off. Check the fit value in `status.log` (below about 0.7 is suspect) and fix the song
  in the game's song editor.
- **Tempo changes:** only a single BPM is detected.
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
- **The panel:** a UMG widget built at runtime (no `.pak` needed).

## Legal

DiscoFetch only automates tools you install yourself. You're responsible for what you download and for
following YouTube's terms and your local copyright law. Importing audio you own (local files) needs no
downloader at all.

MIT licensed. See [LICENSE](LICENSE).
