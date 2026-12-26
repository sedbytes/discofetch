-- DiscoFetch: fetch a song with yt-dlp (or take a local audio file) and push it through Dead as Disco's
-- own import pipeline (decode -> BeatThis beat analysis -> save to ImportedSongs) without leaving the game.
--
-- Use:  Ctrl+F10 opens the in-game panel. Type a song name, paste a YouTube link or a local file path,
--       press Enter. Esc closes the panel. Lines appended to DiscoFetch\request.txt work too.
-- Settings: copy config.example.lua to config.lua next to the Scripts folder and edit it.

local CFG = {
    ytdlp              = "yt-dlp",  -- path to yt-dlp.exe, or a name found on PATH
    ffmpegDir          = nil,       -- folder containing ffmpeg.exe; nil = let yt-dlp find it on PATH
    keepJobFiles       = false,     -- keep the job .bat/.log files after a successful import (audio is always kept)
    debug              = false,     -- enable !debug, !uistate, !shot, !cmd and !delete in request.txt
    downloadTimeoutSec = 300,
    decodeTimeoutSec   = 90,
    analyseTimeoutSec  = 120,
    saveTimeoutSec     = 60,
}

local ROOT = (debug.getinfo(1, "S").source:match("^@(.*)[\\/]Scripts[\\/][^\\/]+$")) or "."
local DL_DIR, JOB_DIR = ROOT .. "\\downloads", ROOT .. "\\jobs"
local REQUEST_FILE, STATUS_FILE = ROOT .. "\\request.txt", ROOT .. "\\status.log"

local function fileExists(p) local f = io.open(p, "rb"); if f then f:close(); return true end return false end

-- optional user overrides
if fileExists(ROOT .. "\\config.lua") then
    local ok, user = pcall(dofile, ROOT .. "\\config.lua")
    if ok and type(user) == "table" then
        for k, v in pairs(user) do CFG[k] = v end
    else
        print("[DiscoFetch] config.lua ignored: " .. tostring(user) .. "\n")
    end
end

local UI = dofile(ROOT .. "\\Scripts\\ui.lua")
UI.stateFile = ROOT .. "\\ui_widgets.txt"

-- detail(): status.log and the UE4SS console only. log(): also shown in the in-game panel,
-- minus any trailing " -> <path>" so the panel stays short and does not show folder names.
local function detail(fmt, ...)
    local msg = string.format(fmt, ...)
    print("[DiscoFetch] " .. msg .. "\n")
    local f = io.open(STATUS_FILE, "a")
    if f then f:write(os.date("%H:%M:%S ") .. msg .. "\n"); f:close() end
    return msg
end

local function log(fmt, ...)
    local msg = detail(fmt, ...)
    UI.push(os.date("%H:%M  ") .. (msg:gsub(" %->.*$", "")))
end

-- Run a batch file in a minimized window that closes when it finishes.
-- ("start x.bat" alone runs it with cmd /K, which leaves a prompt window open after every job.)
local function runBatch(bat) os.execute('start "" /min cmd /c ""' .. bat .. '""') end

local function baseName(path) return path:match("([^\\/]+)$") or path end

local function readFile(p) local f = io.open(p, "rb"); if not f then return nil end local s = f:read("a"); f:close(); return s end
local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end
local function str(x) if type(x) == "string" then return x end local ok, v = pcall(function() return x:ToString() end); return ok and v or "" end

-- Poll cond() every intervalMs until it returns true or timeout; then call onDone(ok).
local function waitFor(label, intervalMs, timeoutSec, cond, onDone)
    local deadline = os.time() + timeoutSec
    LoopAsync(intervalMs, function()
        local ok, res = pcall(cond)
        if not ok then log("%s: error %s", label, tostring(res)); onDone(false); return true end
        if res then onDone(true); return true end
        if os.time() > deadline then log("%s: timed out after %ds", label, timeoutSec); onDone(false); return true end
        return false
    end)
end

local function catalog()
    local c = FindFirstOf("PagodaSongCatalogSubsystem")
    if c and c:IsValid() then return c end
end

-- Delegate (callback) parameters are passed as nil: UE4SS then just Clear()s the FScriptDelegate,
-- so the game's ExecuteIfBound() skips it. Passing a {Object, FunctionName} table makes UE4SS call
-- BindUFunction, which crashes on UE 5.8. We poll object state instead of using callbacks.
local function pathName(o) local f = o:GetFullName(); return f:match("^%S+%s+(.+)$") or f end

local busy = false
local queue = {}
local refreshing, refreshTicks, refreshRuns = false, 0, 0

-- Catch PagodaSong objects the moment the game constructs them (FindAllOf can miss late objects).
local newSongs = {}
NotifyOnNewObject("/Script/Pagoda.PagodaSong", function(obj)
    table.insert(newSongs, obj)
    if busy then detail("game created song object %s", obj:GetFullName()) end
end)

local current = nil   -- query being processed
local jobStarted = 0

local function finish(msg, ...)
    if msg then log(msg, ...) end
    local text = msg and string.format(msg, ...) or "error"
    if text:find("^IMPORTED") then
        UI.setStage(text:gsub("^IMPORTED ", "Imported "):gsub(" %->.*$", ""), 12)
    else
        UI.setStage("Failed: " .. text, 12)
    end
    busy, current = false, nil
end

-- Run fn on the game thread, then cb() (also on the game thread). Errors end the job.
local function onGame(fn, cb)
    ExecuteInGameThread(function()
        local ok, err = pcall(fn)
        if not ok then log("error: %s", tostring(err)); return finish() end
        if cb then cb() end
    end)
end

-- Poll cond() on the game thread every 500 ms; onDone(true, value) when it returns a truthy value.
local function waitGame(label, timeoutSec, cond, onDone)
    local deadline, st = os.time() + timeoutSec, { inflight = false, value = nil, err = false }
    LoopAsync(500, function()
        if st.err then onDone(false); return true end
        if st.value then onDone(true, st.value); return true end
        if os.time() > deadline then log("%s: timed out after %ds", label, timeoutSec); onDone(false); return true end
        if not st.inflight then
            st.inflight = true
            ExecuteInGameThread(function()
                local ok, r = pcall(cond)
                if not ok then log("%s: %s", label, tostring(r)); st.err = true elseif r then st.value = r end
                st.inflight = false
            end)
        end
        return false
    end)
end

-- Replace the game's own beat analysis with a chosen grid: { tempo, offset (ms), label, sections? }.
-- sections is a list of { start (sec), tempo } for songs that one BPM cannot fit.
local function applySync(song, sync)
    song:SetTempoAndBeatOffset(sync.tempo, sync.offset)
    local sections = {}
    for i, s in ipairs(sync.sections or {}) do sections[i] = { Tempo = s.tempo, StartAbsoluteTime = s.start } end
    song.SongCrafterData.CustomTempoSections = sections
    log("synced to %s: %.2f BPM, beat offset %d ms%s", sync.label, sync.tempo, sync.offset,
        #sections > 0 and string.format(", %d tempo sections", #sections) or "")
end

-- Stage 3: the game's own pipeline: decode -> BeatThis analysis -> save -> rename.
local function importIntoGame(job)
    local before, song
    job.lost, job.seenAt = false, nil
    -- A level load can garbage-collect the half-imported song (nothing in the game references it yet).
    -- When that happens, start the import again from the downloaded file.
    local function retryLost()
        job.attempts = (job.attempts or 1) + 1
        if job.attempts > 3 then
            finish("the game kept dropping '%s' mid-import - try again (from a menu if you were changing levels)", job.title)
            return
        end
        log("the game dropped the song mid-import - retrying in 5s (attempt %d/3)", job.attempts)
        UI.setStage("Retrying '" .. job.title .. "'")
        ExecuteWithDelay(5000, function() importIntoGame(job) end)
    end
    onGame(function()
        local cat = catalog()
        if not cat then error("song catalog subsystem not found", 0) end
        before = #newSongs
        log("decoding '%s'", job.title)
        detail("decoding %s", job.file)
        UI.setStage("Decoding '" .. job.title .. "'")
        cat:LoadNewSongRawDataForImport(job.file, nil)
    end, function()
        waitGame("decode", CFG.decodeTimeoutSec, function()
            for i = #newSongs, before + 1, -1 do
                local s = newSongs[i]
                if s:IsValid() then
                    job.seenAt = job.seenAt or os.clock()
                    if os.clock() - job.seenAt >= 3 then return s end
                elseif job.seenAt then
                    job.lost = true
                    error("song object discarded", 0)
                elseif i == #newSongs then
                    error("the game rejected the audio file (song object discarded right away)", 0)
                end
            end
        end, function(ok, s)
            if not ok then
                if job.lost then return retryLost() end
                return finish("game never finished decoding %s", job.file)
            end
            song = s
            onGame(function()
                detail("decoded -> %s", pathName(song))
                log("decoded, finding the beat (BeatThis)...")
                local okN, eN = pcall(function() song:SetName(FText(job.title)) end)
                if not okN then log("SetName failed: %s", tostring(eN)) end
                if job.artist ~= "" and job.artist ~= "NA" then
                    local okA, eA = pcall(function() song:SetPerformedBy({ FText(job.artist) }) end)
                    if not okA then log("SetPerformedBy failed: %s", tostring(eA)) end
                end
                UI.setStage("Finding the beat: '" .. job.title .. "'")
                catalog():AnalyseSong(song, nil)
            end, function()
                waitGame("analyse", CFG.analyseTimeoutSec, function()
                    if not song:IsValid() then job.lost = true; error("song object discarded", 0) end
                    return song.AnalyseResult.bAnalyseSuccessful
                end, function(analysed)
                    if job.lost then return retryLost() end
                    onGame(function()
                        if not song:IsValid() then error("song object was garbage collected", 0) end
                        if analysed then
                            local r = song.AnalyseResult
                            log("analysis ok: %.2f BPM, beat offset %d ms, fit %.3f", r.Tempo, r.BeatOffset, r.FitQuality)
                            song:ApplyAnalyseResult()
                        else
                            log("analysis did not report success; saving with game defaults (fix tempo in the song editor)")
                        end
                        if job.sync then applySync(song, job.sync) end
                        UI.setStage("Saving '" .. job.title .. "'")
                        catalog():TryAddAndSaveImportedSong(song, nil)
                    end, function()
                        waitGame("save", CFG.saveTimeoutSec, function()
                            if not song:IsValid() then job.lost = true; error("song object discarded", 0) end
                            return catalog():IsSongSavedOnDisk(song)
                        end, function(saved)
                            if job.lost then return retryLost() end
                            if not saved then return finish("save not confirmed for '%s' (check the song list)", job.title) end
                            local oggPath, dir
                            onGame(function()
                                oggPath = str(catalog():GetImportedSongOggPath(song))
                                dir = str(catalog():GetImportedSongDirectoryPath(song))
                                UI.setStage("Encoding audio: '" .. job.title .. "'")
                            end, function()
                                -- The game encodes Audio.ogg in the background after "saved"; unloading the
                                -- raw PCM before it finishes produces a silent file. Wait for the size to settle.
                                local last, stable, deadline = -1, 0, os.time() + 180
                                LoopAsync(1000, function()
                                    local f = io.open(oggPath, "rb")
                                    local size = f and f:seek("end") or -1
                                    if f then f:close() end
                                    if size > 0 and size == last then stable = stable + 1 else stable = 0 end
                                    last = size
                                    if stable >= 3 or os.time() > deadline or (size < 0 and os.time() > deadline - 150) then
                                        onGame(function()
                                            pcall(function() catalog():UnloadSongRawDataAfterImport(song) end)
                                            if job.cleanup and not (CFG.keepJobFiles or CFG.keepDownloads) then
                                                for _, p in ipairs(job.cleanup) do os.remove(p) end
                                            end
                                            local bpm = song.AnalyseResult.bAnalyseSuccessful and string.format(" (%.0f BPM)", song.AnalyseResult.Tempo) or ""
                                            finish("IMPORTED '%s'%s%s in %ds (%.1f MB ogg) -> %s", job.title, bpm,
                                                job.artist ~= "" and (" by " .. job.artist) or "",
                                                os.time() - job.started, math.max(size, 0) / 1048576, dir)
                                        end)
                                        return true
                                    end
                                    return false
                                end)
                            end)
                        end)
                    end)
                end)
            end)
        end)
    end)
end

-- Stage 2: download with yt-dlp in a detached process; it writes a .done file when the mp3 is ready.
local function startJob(query)
    busy, current = true, query
    jobStarted = os.time()
    UI.setStage("Downloading: " .. query)
    local id = os.date("%Y%m%d%H%M%S") .. tostring(math.random(100, 999))
    local done, logf, bat = JOB_DIR .. "\\" .. id .. ".done", JOB_DIR .. "\\" .. id .. ".log", JOB_DIR .. "\\" .. id .. ".bat"
    local failf = JOB_DIR .. "\\" .. id .. ".fail"
    query = query:gsub('"', "")
    local bat_ = function(x) return (x:gsub("%%", "%%%%")) end   -- double % for batch
    local isUrl = query:match("^https?://") ~= nil
    -- Typed names search YouTube Music's "songs" shelf: studio audio, no music-video intros/skits.
    -- Plain YouTube search is the fallback.
    local enc = query:gsub("[^%w%-_%.~ ]", function(c) return string.format("%%%02X", c:byte()) end):gsub(" ", "+")
    local target = isUrl and query or ("https://music.youtube.com/search?q=" .. enc .. "#songs")
    local fallback = isUrl and query or ("ytsearch1:" .. query)
    local q = function(x) return '"' .. x .. '"' end
    local function cmd(t) return table.concat({
        q(CFG.ytdlp), CFG.ffmpegDir and ("--ffmpeg-location " .. q(CFG.ffmpegDir)) or "", "--no-playlist", "--playlist-items", "1", "-x", "--audio-format", "mp3", "--audio-quality", "0", "--embed-metadata",
        "-o", q(DL_DIR .. "\\%%(id)s_" .. id .. ".%%(ext)s"),   -- ASCII name: the game cannot open non-ASCII paths
        "--print-to-file", q("after_move:%%(track,title)s\t%%(artist,creator,uploader|)s\t%%(filepath)s"), q(done),
        "--retries", "5", "--extractor-retries", "3",
        q(bat_(t)),
    }, " ") end
    local f = io.open(bat, "wb")
    if not f then return finish("cannot write %s", bat) end
    -- one automatic retry (YouTube intermittently answers 403; a search may find nothing), then a .fail marker
    f:write("@echo off\r\nchcp 65001 >nul\r\n" ..
        cmd(target) .. " > " .. q(logf) .. " 2>&1\r\n" ..
        "if not exist " .. q(done) .. " (\r\n  timeout /t 3 /nobreak >nul\r\n  " ..
        cmd(fallback) .. " >> " .. q(logf) .. " 2>&1\r\n)\r\n" ..
        "if not exist " .. q(done) .. " (\r\n  timeout /t 12 /nobreak >nul\r\n  " ..
        cmd(target) .. " >> " .. q(logf) .. " 2>&1\r\n)\r\n" ..
        "if not exist " .. q(done) .. " echo fail > " .. q(failf) .. "\r\n")
    f:close()
    detail("downloading: %s", target)
    log(isUrl and "downloading %s" or "searching YouTube Music for '%s'", query)
    runBatch(bat)

    waitFor("download", 1000, CFG.downloadTimeoutSec, function()
        local d = readFile(done)
        if d and d:find("\t") then return true end
        if readFile(failf) then
            local l = readFile(logf) or ""
            local last
            for e in l:gmatch("ERROR:[^\r\n]*") do last = e end
            error("yt-dlp: " .. (last or "failed"), 0)
        end
        return false
    end, function(ok)
        if not ok then return finish("download failed (details in jobs\\%s)", baseName(logf)) end
        local title, artist, file = (readFile(done):match("([^\r\n]+)")):match("^(.-)\t(.-)\t(.+)$")
        log("downloaded '%s' by '%s'", title, artist)
        UI.setStage("Downloaded '" .. trim(title) .. "'")
        importIntoGame({ title = trim(title), artist = trim(artist), file = trim(file), started = jobStarted,
                         cleanup = { bat, logf, done } })   -- keep the mp3: the game plays from its imported ogg but
                         -- refuses the song if the original file it recorded is gone
    end)
end

-- Local audio file: skip the download and import it directly.
local AUDIO_EXT = { mp3 = true, ogg = true, wav = true, flac = true }
local function localAudioPath(q)
    local p = trim((q:gsub('"', "")))
    if not (p:match("^%a:[\\/]") or p:match("^\\\\")) then return nil end
    local ext = (p:match("%.(%w+)$") or ""):lower()
    if AUDIO_EXT[ext] then return p, ext end
    return nil
end

local function startLocal(query)
    local path, ext = localAudioPath(query)
    busy, current = true, query
    jobStarted = os.time()
    local title = path:match("([^\\/]+)%.%w+$") or path
    local job = { title = title, artist = "", file = path, started = jobStarted, cleanup = {} }
    if not path:find("[\128-\255]") then
        if not fileExists(path) then return finish("file not found: %s", path) end
        log("importing local file '%s'", baseName(path))
        return importIntoGame(job)
    end
    -- Lua's io and the game both use the ANSI code page, so neither can open non-ASCII paths.
    -- Copy the file to an ASCII name with a UTF-8 batch file, then import the copy.
    local id = os.date("%Y%m%d%H%M%S") .. tostring(math.random(100, 999))
    local dst, bat = DL_DIR .. "\\local_" .. id .. "." .. ext, JOB_DIR .. "\\" .. id .. ".bat"
    local f = io.open(bat, "wb")
    if not f then return finish("cannot write %s", bat) end
    f:write('@echo off\r\nchcp 65001 >nul\r\ncopy /y "' .. path:gsub("%%", "%%%%") .. '" "' .. dst .. '" >nul\r\n')
    f:close()
    log("copying local file '%s'", baseName(path))
    runBatch(bat)
    local last = -1
    waitFor("copy", 1000, 120, function()
        local h = io.open(dst, "rb")
        if not h then return false end
        local size = h:seek("end"); h:close()
        local settled = size > 0 and size == last
        last = size
        return settled
    end, function(ok)
        if not ok then os.remove(bat); return finish("file not found or unreadable: %s", path) end
        job.file, job.cleanup = dst, { bat }   -- keep the copy: the game records it as the source file
        importIntoGame(job)
    end)
end

local function debugSongs()
    onGame(function()
        local n = 0
        for _, s in ipairs(FindAllOf("PagodaSong") or {}) do
            n = n + 1
            local imp = s.bImportedSong
            local path = str(s.OriginalAudioFilePath)
            if imp or path ~= "" or not s:GetFullName():find("/Game/", 1, true) then
                log("song %s | imported=%s len=%.1f id=%s path=%s | analysed=%s tempo=%.2f",
                    s:GetFullName(), tostring(imp), s.SongLengthSec, tostring(s.ImportedSongUniqueId), path,
                    tostring(s.AnalyseResult.bAnalyseSuccessful), s.AnalyseResult.Tempo)
            end
        end
        local m, late = 0, 0
        ForEachUObject(function(o)
            if o:IsA(StaticFindObject("/Script/Pagoda.PagodaSong")) then
                m = m + 1
                if not o:GetFullName():find("/Game/", 1, true) then late = late + 1; log("scan: %s len=%.1f", o:GetFullName(), o.SongLengthSec) end
            end
        end)
        log("debug: FindAllOf=%d, full scan=%d (non-asset %d), notified since load=%d", n, m, late, #newSongs)
    end)
end

local function enqueue(q)
    q = trim(q or "")
    if q == "" then return end
    if q == "!ui" then return ExecuteInGameThread(function() UI.toggle() end) end
    if CFG.debug and q == "!debug" then return debugSongs() end
    local delId = CFG.debug and q:match("^!delete%s+(%d+)$")
    if delId then
        return onGame(function()
            local cat = catalog()
            local song = cat:GetImportedSongFromUniqueId(tonumber(delId))
            if song and song:IsValid() then
                cat:DeleteImportedSong(song)
                log("deleted imported song %s", delId)
            else
                log("no imported song with id %s", delId)
            end
        end)
    end
    if CFG.debug and q == "!uistate" then
        return log("uistate: open=%s lines=%d dirty=%s stage=%s refreshing=%s ticks=%d runs=%d",
            tostring(UI.open), #UI.lines, tostring(UI.dirty), tostring(UI.stage), tostring(refreshing), refreshTicks, refreshRuns)
    end
    if CFG.debug and q == "!shot" then q = "!cmd shot showui" end
    if CFG.debug and q:find("^!cmd ") then
        local c = q:sub(6)
        return ExecuteInGameThread(function()
            local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
            local pc = FindFirstOf("PlayerController")
            ksl:ExecuteConsoleCommand(pc, c, pc)
            log("console: %s", c)
        end)
    end
    if q:sub(1, 1) == "!" then return log("unknown command: %s%s", q, CFG.debug and "" or " (debug commands are off)") end
    if q == current then return log("already working on: %s", q) end
    for _, v in ipairs(queue) do if v == q then return log("already queued: %s", q) end end
    table.insert(queue, q)
    log("queued: %s (%d waiting)", q, #queue)
    if busy then UI.setStage("Queued (" .. #queue .. " waiting) - busy with current song") end
end

-- Stage 1: inputs. Queue runner + request.txt watcher.
LoopAsync(1000, function()
    local ok, err = pcall(function()
        local req = readFile(REQUEST_FILE)
        if req and trim(req) ~= "" then
            local f = io.open(REQUEST_FILE, "w"); if f then f:close() end
            for line in req:gmatch("[^\r\n]+") do enqueue(line) end
        end
        if not busy and #queue > 0 then
            local q = table.remove(queue, 1)
            if localAudioPath(q) then startLocal(q) else startJob(q) end
        end
    end)
    if not ok then print("[DiscoFetch] request loop: " .. tostring(err) .. "\n") end
    return false
end)

-- UI: refresh loop + keys. Keybind callbacks run off the game thread, so hop over.
LoopAsync(250, function()
    refreshTicks = refreshTicks + 1
    if not refreshing then
        refreshing = true
        ExecuteInGameThread(function()
            refreshRuns = refreshRuns + 1
            local ok, err = pcall(UI.refresh)
            if not ok then print("[DiscoFetch] ui refresh: " .. tostring(err) .. "\n") end
            refreshing = false
        end)
    end
    return false
end)

RegisterKeyBind(Key.F10, { ModifierKey.CONTROL }, function()
    ExecuteInGameThread(function()
        local ok, err = pcall(UI.toggle)
        if not ok then log("ui: %s", tostring(err)) end
    end)
end)

RegisterKeyBind(Key.RETURN, function()
    if not UI.open then return end
    ExecuteInGameThread(function()
        local ok, q = pcall(UI.takeInput)
        if ok then enqueue(q) else log("ui: %s", tostring(q)) end
    end)
end)

RegisterKeyBind(Key.ESCAPE, function()
    if not UI.open then return end
    ExecuteInGameThread(function() pcall(UI.setOpen, false) end)
end)

if not readFile(REQUEST_FILE) then local f = io.open(REQUEST_FILE, "w"); if f then f:close() end end
for _, dir in ipairs({ DL_DIR, JOB_DIR }) do
    local probe = io.open(dir .. "\\.probe", "w")
    if probe then probe:close(); os.remove(dir .. "\\.probe") else os.execute('mkdir "' .. dir .. '"') end
end

-- tell the user early if yt-dlp cannot be found
do
    local found
    if CFG.ytdlp:find("[\\/]") then
        found = fileExists(CFG.ytdlp) and CFG.ytdlp
    else
        local h = io.popen('where "' .. CFG.ytdlp .. '" 2>nul')
        if h then found = (h:read("l")); h:close() end
    end
    if found and found ~= "" then
        print("[DiscoFetch] using yt-dlp: " .. found .. "\n")
    else
        log("yt-dlp not found (looked for '%s'). Install it, or set ytdlp in DiscoFetch\\config.lua. Local files still work.", CFG.ytdlp)
    end
end
ExecuteInGameThread(function()
    local ok, n = pcall(UI.cleanupOrphans)
    if ok and n > 0 then log("removed %d leftover overlay(s) from a previous load", n) end
end)
log("ready - Ctrl+F10 opens the DiscoFetch panel")
