-- DiscoFetch settings. Copy this file to config.lua (same folder) and edit it.
-- Anything you leave out keeps its default.
return {
    -- Full path to yt-dlp.exe, or just "yt-dlp" if it is on PATH.
    -- ytdlp = [[C:\Tools\yt-dlp.exe]],

    -- Folder containing ffmpeg.exe. Leave nil if ffmpeg is on PATH.
    -- ffmpegDir = [[C:\Tools\ffmpeg\bin]],

    -- Format for downloaded songs: "flac", "mp3" or "wav".
    -- downloadFormat, stemSync and keepStems can also be changed in the panel; the panel's choice wins.
    -- downloadFormat = "flac",

    -- Pick which stem a song syncs to before importing. Needs the stem engine (engine\setup.ps1).
    -- stemSync = true,

    -- Keep the separated audio in DiscoFetch\stems after importing (roughly 40 MB per song).
    -- keepStems = false,

    -- "bs-roformer-sw" (6 stems, best quality) or "htdemucs_ft" (4 stems).
    -- stemModel = "bs-roformer-sw",

    -- "auto" uses the NVIDIA graphics card if there is one. "cpu" never does; it is much slower.
    -- stemDevice = "auto",

    -- How loud stems play when you listen to them in the panel, from 0 to 1.
    -- listenVolume = 0.6,

    -- How many songs can download at the same time, and how many can have their stems analysed at the same
    -- time. Two analyses only help with plenty of free graphics memory (about 3 GB each on top of the game).
    -- maxDownloads = 3,
    -- stemJobs = 1,

    -- Where engine\setup.ps1 installed the stem engine, if not %USERPROFILE%\.discofetch.
    -- engineDir = [[D:\Tools\discofetch-engine]],

    -- Keep the job .bat/.log files after a successful import (they are deleted by default).
    -- Downloaded audio is always kept: the game refuses a song whose original file is gone.
    -- keepJobFiles = false,

    -- Enable the troubleshooting commands (!debug, !uistate, !click, !shot, !cmd, !delete) in request.txt.
    -- debug = false,
}
