-- DiscoFetch settings. Copy this file to config.lua (same folder) and edit it.
-- Anything you leave out keeps its default.
return {
    -- Full path to yt-dlp.exe, or just "yt-dlp" if it is on PATH.
    -- ytdlp = [[C:\Tools\yt-dlp.exe]],

    -- Folder containing ffmpeg.exe. Leave nil if ffmpeg is on PATH.
    -- ffmpegDir = [[C:\Tools\ffmpeg\bin]],

    -- Keep the job .bat/.log files after a successful import (they are deleted by default).
    -- Downloaded audio is always kept: the game refuses a song whose original file is gone.
    -- keepJobFiles = false,

    -- Enable the troubleshooting commands (!debug, !uistate, !shot, !cmd, !delete) in request.txt.
    -- debug = false,
}
