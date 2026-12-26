-- DiscoFetch: fetch a song with yt-dlp (or take a local audio file) and push it through Dead as Disco's
-- own import pipeline (decode -> BeatThis beat analysis -> save to ImportedSongs) without leaving the game.
-- With stem sync on, the song is first split into stems (engine/), and you pick which one sets the BPM.
--
-- Use:  Ctrl+F10 opens the in-game panel. Type a song name, paste a YouTube link or a local file path,
--       press Enter. Esc closes the panel. Lines appended to DiscoFetch\request.txt work too.
-- Settings: copy config.example.lua to config.lua next to the Scripts folder and edit it.

local CFG = {
    ytdlp              = "yt-dlp",  -- path to yt-dlp.exe, or a name found on PATH
    ffmpegDir          = nil,       -- folder containing ffmpeg.exe; nil = let yt-dlp find it on PATH
    keepJobFiles       = false,     -- keep the job .bat/.log files after a successful import (audio is always kept)
    downloadFormat     = "flac",    -- "mp3", "flac" or "wav" (panel setting)
    stemSync           = true,      -- pick a stem to sync to before importing; needs the stem engine (panel setting)
    keepStems          = false,     -- keep the separated audio after importing (panel setting)
    stemModel          = "bs-roformer-sw",  -- or "htdemucs_ft"
    stemDevice         = "auto",    -- "auto" uses the GPU when there is one; "cpu" never does
    engineDir          = nil,       -- where engine\setup.ps1 installed the stem engine; nil = %USERPROFILE%\.discofetch
    stemTimeoutSec     = 3600,
    debug              = false,     -- enable !debug, !uistate, !click, !shot, !cmd and !delete in request.txt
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

-- Choices made in the panel win over config.lua, because they are newer.
local SETTINGS_FILE, PENDING_FILE = ROOT .. "\\settings.txt", ROOT .. "\\pending.tsv"
local PANEL_SETTINGS = { "downloadFormat", "stemSync", "keepStems" }
do
    local f = io.open(SETTINGS_FILE, "r")
    if f then
        for line in f:lines() do
            local k, v = line:match("^(%w+)=(%w+)")
            for _, name in ipairs(PANEL_SETTINGS) do
                if k == name then if v == "true" or v == "false" then CFG[k] = v == "true" else CFG[k] = v end end
            end
        end
        f:close()
    end
    if not ({ mp3 = true, flac = true, wav = true })[CFG.downloadFormat] then CFG.downloadFormat = "flac" end
end

local Stems = dofile(ROOT .. "\\Scripts\\stems.lua")
local Picker = dofile(ROOT .. "\\Scripts\\picker.lua")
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

Stems.init(CFG, ROOT, runBatch)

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
local tasks = {}      -- functions to run before the next queued song: imports and re-syncs you confirmed
local picker          -- the panel's stem picker (created below)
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
    local good, rest = text:match("^(%u[%u%-]+) (.*)$")
    if good == "IMPORTED" or good == "RE-SYNCED" or good == "ANALYSED" then
        UI.setStage((good:sub(1, 1) .. good:sub(2):lower() .. " " .. rest):gsub(" %->.*$", ""), 12)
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

-- The game encodes Audio.ogg in the background after "saved"; unloading the raw PCM before it
-- finishes produces a silent file. Wait for the size to settle, then call onDone(size).
local function waitForEncode(oggPath, onDone)
    local last, stable, deadline = -1, 0, os.time() + 180
    LoopAsync(1000, function()
        local f = io.open(oggPath, "rb")
        local size = f and f:seek("end") or -1
        if f then f:close() end
        if size > 0 and size == last then stable = stable + 1 else stable = 0 end
        last = size
        if stable >= 3 or os.time() > deadline or (size < 0 and os.time() > deadline - 150) then
            onDone(size)
            return true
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
                                waitForEncode(oggPath, function(size)
                                    onGame(function()
                                        pcall(function() catalog():UnloadSongRawDataAfterImport(song) end)
                                        if job.cleanup and not (CFG.keepJobFiles or CFG.keepDownloads) then
                                            for _, p in ipairs(job.cleanup) do os.remove(p) end
                                        end
                                        if job.dir and not CFG.keepStems then Stems.deleteStems(job.dir) end
                                        local tempo = job.sync and job.sync.tempo or song.AnalyseResult.bAnalyseSuccessful and song.AnalyseResult.Tempo
                                        finish("IMPORTED '%s'%s%s in %ds (%.1f MB ogg) -> %s", job.title,
                                            tempo and string.format(" (%.0f BPM)", tempo) or "",
                                            job.artist ~= "" and (" by " .. job.artist) or "",
                                            os.time() - job.started, math.max(size, 0) / 1048576, dir)
                                    end)
                                end)
                            end)
                        end)
                    end)
                end)
            end)
        end)
    end)
end

local function deferTask(fn) table.insert(tasks, fn) end

-- Run the stem engine for a job, then call onDone(results) or onDone(nil, reason).
local function runEngine(job, combo, onDone)
    if not Stems.start(job.dir, job.file, combo) then return onDone(nil, "cannot write to " .. job.dir) end
    local deadline = os.time() + CFG.stemTimeoutSec
    LoopAsync(500, function()
        local state, a, b = Stems.poll(job.dir)
        if state == "running" then
            UI.setStage(string.format("%s: '%s' %d%%", b, job.title, a))
            if os.time() < deadline then return false end
            onDone(nil, string.format("timed out after %ds", CFG.stemTimeoutSec))
        elseif state == "failed" then onDone(nil, a)
        else
            local results = Stems.results(job.dir)
            onDone(results, not results and "unreadable results" or nil)
        end
        return true
    end)
end

local function offerPick(job)
    busy, current = false, nil
    picker.add(job)
    log("ready: pick what to sync '%s' to", job.title)
    UI.setStage("Pick a stem for '" .. job.title .. "' (Ctrl+F10)", 30)
end

-- Between "the audio file is here" and "import it": find each stem's beat and let the user choose.
-- Without the engine, or if it fails, the song is imported with the game's own analysis as before.
local function stemsThenImport(job)
    if not CFG.stemSync then return importIntoGame(job) end
    if not Stems.available() then
        log("stem engine not installed (see README); importing without stem sync")
        return importIntoGame(job)
    end
    job.dir = Stems.workDir(job.file)
    if not job.dir then return finish("cannot read %s", job.file) end
    job.results = Stems.cached(job.dir)
    if job.results then return offerPick(job) end
    log("separating stems of '%s'", job.title)
    local t0 = os.time()
    runEngine(job, nil, function(results, why)
        if not results then
            log("stem sync failed: %s", why)
            log("importing '%s' without it", job.title)
            return importIntoGame(job)
        end
        job.results = results
        detail("stems of '%s' analysed in %ds -> %s", job.title, os.time() - t0, job.dir)
        offerPick(job)
    end)
end

-- Stage 2: download with yt-dlp in a detached process; it writes a .done file when the audio is ready.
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
        q(CFG.ytdlp), CFG.ffmpegDir and ("--ffmpeg-location " .. q(CFG.ffmpegDir)) or "", "--no-playlist", "--playlist-items", "1", "-x", "--audio-format", CFG.downloadFormat, "--audio-quality", "0", "--embed-metadata",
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
        stemsThenImport({ title = trim(title), artist = trim(artist), file = trim(file), started = jobStarted,
                         cleanup = { bat, logf, done } })   -- keep the audio: the game plays from its imported ogg but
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
    -- Lua's io and the game both use the ANSI code page, so neither can open non-ASCII paths.
    local ascii = not path:find("[\128-\255]")
    if ascii and not fileExists(path) then return finish("file not found: %s", path) end
    local rate = ascii and Stems.sampleRate(path)
    if ascii and not (rate and rate > Stems.MAX_GAME_RATE) then
        log("importing local file '%s'", baseName(path))
        return stemsThenImport(job)
    end
    local id = os.date("%Y%m%d%H%M%S") .. tostring(math.random(100, 999))
    -- Make a copy the game can use: ASCII name, and at most 48 kHz because its beat analysis hangs above that.
    local function copy(command, dst, label, onDone)
        local bat, ok = JOB_DIR .. "\\" .. id .. ".bat", JOB_DIR .. "\\" .. id .. ".ok"
        local f = io.open(bat, "wb")
        if not f then return finish("cannot write %s", bat) end
        f:write("@echo off\r\nchcp 65001 >nul\r\n" .. command .. " >nul 2>&1\r\n" ..
            "if errorlevel 1 (echo fail> \"" .. ok .. "\") else (echo ok> \"" .. ok .. "\")\r\n")
        f:close()
        log("%s '%s'", label, baseName(path))
        runBatch(bat)
        waitFor(label, 500, 180, function() return (readFile(ok) or ""):find("%a") ~= nil end, function(done)
            local good = done and readFile(ok):find("ok") and fileExists(dst)
            os.remove(bat); os.remove(ok)
            if not good then return finish("%s failed: %s", label, path) end
            job.file = dst      -- keep the copy: the game records it as the source file
            onDone()
        end)
    end
    local esc = function(x) return (x:gsub("%%", "%%%%")) end
    local function limitRate(src, srcRate)
        if not (srcRate and srcRate > Stems.MAX_GAME_RATE) then return stemsThenImport(job) end
        local ffmpeg = CFG.ffmpegDir and (CFG.ffmpegDir .. "\\ffmpeg.exe") or "ffmpeg"
        local dst = DL_DIR .. "\\local_" .. id .. "_hq.flac"
        copy(string.format('"%s" -v error -y -i "%s" -map 0:a:0 -ar %d "%s"', esc(ffmpeg), esc(src), srcRate % 44100 == 0 and 44100 or 48000, dst),
            dst, "converting", function()
                if src ~= path then os.remove(src) end
                stemsThenImport(job)
            end)
    end
    if ascii then return limitRate(path, rate) end
    local dst = DL_DIR .. "\\local_" .. id .. "." .. ext
    copy('copy /y "' .. esc(path) .. '" "' .. dst .. '"', dst, "copying", function() limitRate(dst, Stems.sampleRate(dst)) end)
end

-- Your imported songs, for the panel's "My songs" list. Game thread only.
local function librarySongs()
    local out = {}
    catalog().SongAssets:ForEach(function(_, e)
        local s = e:get()
        if s:IsValid() and s.bImportedSong then
            local artist = ""
            pcall(function() artist = str(s.PerformedBy[1]) end)
            out[#out + 1] = { songId = s.ImportedSongUniqueId, title = str(s.SongName), artist = artist,
                              file = str(s.OriginalAudioFilePath):gsub("/", "\\"), tempo = s.SongCrafterData.Tempo }
        end
    end)
    table.sort(out, function(a, b) return a.title:lower() < b.title:lower() end)
    return out
end

-- Give a song that is already in the library a new grid. The game rewrites the whole song when it saves,
-- so its files are copied first and put back if anything goes wrong.
-- (Never use RenameImportedSong to save: without the raw audio loaded it deletes the song.)
local function resyncInGame(job, sync)
    busy, current = true, job.title
    local song, meta, ogg
    local function backup(name) return job.dir .. "\\before_" .. name end
    local function writeFile(p, data) local f = io.open(p, "wb"); if not f then return false end f:write(data); f:close(); return true end
    local function saved()
        local text = (readFile(meta) or ""):gsub("%z", "")      -- UTF-16 when the title is not ASCII
        local tempo, offset = text:match('"tempo":%s*([%d%.]+)'), text:match('"beatOffset":%s*(%-?%d+)')
        return tempo and math.abs(tonumber(tempo) - sync.tempo) < 0.01 and tonumber(offset) == sync.offset
    end
    local function restore(why)
        local okM = readFile(meta) and saved() or writeFile(meta, readFile(backup("Meta.json")) or "")
        local okO = writeFile(ogg, readFile(backup("Audio.ogg")) or "")
        finish("%s; %s", why, okM and okO and "the song was put back as it was (restart the game)" or ("its files are safe in " .. job.dir))
    end
    onGame(function()
        song = catalog():GetImportedSongFromUniqueId(job.songId)
        if not (song and song:IsValid()) then error("'" .. job.title .. "' is no longer in the library", 0) end
        meta, ogg = str(catalog():GetImportedSongJsonPath(song)), str(catalog():GetImportedSongOggPath(song))
        for name, p in pairs({ ["Meta.json"] = meta, ["Audio.ogg"] = ogg }) do
            local data = readFile(p)
            if not data or #data == 0 or not writeFile(backup(name), data) or #(readFile(backup(name)) or "") ~= #data then
                error("could not back up " .. name .. ", so nothing was changed", 0)
            end
        end
        log("re-syncing '%s'", job.title)
        UI.setStage("Re-syncing '" .. job.title .. "'")
        -- From the original file: LoadExistingSongRawDataForImport would re-encode the game's own ogg,
        -- losing a little quality and 70 ms of the ending every time.
        catalog():LoadRawDataForExistingImportedSong(song, job.file, nil)
    end, function()
        waitGame("load", CFG.decodeTimeoutSec, function() return song:GetEndTimeWithRawData() > 0 end, function(loaded)
            if not loaded then return finish("the game could not load '%s'; nothing was changed", job.title) end
            -- With the old file gone, a file that appears and stops growing is certainly the new one.
            -- Windows refuses to delete it while the song is playing.
            if not os.remove(ogg) then
                onGame(function() catalog():UnloadSongRawDataAfterImport(song) end, function()
                    finish("'%s' is in use; stop playing it and try again. Nothing was changed", job.title)
                end)
                return
            end
            onGame(function()
                applySync(song, sync)
                catalog():TryAddAndSaveImportedSong(song, nil)
            end, function()
                waitForEncode(ogg, function(size)
                    onGame(function()
                        pcall(function() catalog():UnloadSongRawDataAfterImport(song) end)
                        if size <= 0 or not saved() then return restore("the game did not save '" .. job.title .. "'") end
                        os.remove(backup("Meta.json")); os.remove(backup("Audio.ogg"))
                        if not CFG.keepStems then Stems.deleteStems(job.dir) end
                        finish("RE-SYNCED '%s' to %s (%.2f BPM)", job.title, sync.label, sync.tempo)
                    end)
                end)
            end)
        end)
    end)
end

local function saveSettings()
    local f = io.open(SETTINGS_FILE, "w")
    if f then for _, k in ipairs(PANEL_SETTINGS) do f:write(k .. "=" .. tostring(CFG[k]) .. "\n") end f:close() end
end

local engineReady = Stems.available()
picker = Picker.new(Stems, CFG, {
    engineReady = function() return engineReady end,
    librarySongs = librarySongs,
    changed = function()
        saveSettings()
        if picker then Stems.savePending(PENDING_FILE, picker.ready) end
        UI.touch()
    end,
    import = function(job, sync)
        deferTask(function()
            if job.songId then return resyncInGame(job, sync) end
            busy, current = true, job.title
            job.sync, job.started, job.attempts = sync, os.time(), nil
            importIntoGame(job)
        end)
        log("%s: '%s'", job.songId and "saving" or "importing", job.title)
    end,
    analyse = function(job, combo)
        if job.combo then return end
        job.combo = combo
        log("analysing %s of '%s' together", Stems.label(combo), job.title)
        deferTask(function()
            busy, current = true, job.title
            runEngine(job, combo, function(results, why)
                job.combo = nil
                if results then job.results = results else log("could not analyse %s: %s", Stems.label(combo), why) end
                picker.combined(job, combo)
                UI.touch()
                finish(results and "ANALYSED %s" or "%s could not be analysed", Stems.label(combo))
            end)
        end)
    end,
    pickSong = function(song)
        if not fileExists(song.file) then return log("the original audio of '%s' is missing, so it cannot be re-synced", song.title) end
        for _, j in ipairs(picker.ready) do if j.songId == song.songId then return log("'%s' is already waiting", song.title) end end
        local job = { title = song.title, artist = song.artist, file = song.file, songId = song.songId, started = os.time() }
        deferTask(function()
            busy, current = true, job.title
            job.dir = Stems.workDir(job.file)
            job.results = job.dir and Stems.cached(job.dir)
            if job.results then return offerPick(job) end
            log("separating stems of '%s'", job.title)
            runEngine(job, nil, function(results, why)
                if not results then return finish("stem sync failed: %s", why) end
                job.results = results
                offerPick(job)
            end)
        end)
    end,
})
UI.getView, UI.onFilter = function() return picker.view() end, function(t) return picker.setFilter(t) end
UI.onClick = function(id)
    local filtering = picker.library
    picker.click(id)
    -- Leaving the song list: drop the filter text, or the next Enter would fetch it as a song name.
    if filtering and not picker.library then UI.takeInput() end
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
    local control = CFG.debug and q:match("^!click%s+(%S+)")
    if control then return ExecuteInGameThread(function() picker.view(); picker.click(control); UI.touch() end) end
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
        if not busy and #tasks > 0 then
            table.remove(tasks, 1)()
        elseif not busy and #queue > 0 then
            local q = table.remove(queue, 1)
            if localAudioPath(q) then startLocal(q) else startJob(q) end
        end
    end)
    if not ok then print("[DiscoFetch] request loop: " .. tostring(err) .. "\n") end
    return false
end)

-- UI: refresh loop + keys. Keybind callbacks run off the game thread, so hop over.
-- An open panel is checked often: two clicks on one control between checks would cancel out.
LoopAsync(80, function()
    refreshTicks = refreshTicks + 1
    if not refreshing and (UI.open or refreshTicks % 3 == 0) then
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
        if picker.library then return end       -- the text box is the song filter there
        local ok, q = pcall(UI.takeInput)
        if not ok then return log("ui: %s", tostring(q)) end
        if trim(q) ~= "" then enqueue(q) else picker.go(); UI.touch() end
    end)
end)

RegisterKeyBind(Key.ESCAPE, function()
    if not UI.open then return end
    ExecuteInGameThread(function() pcall(UI.setOpen, false) end)
end)

if not readFile(REQUEST_FILE) then local f = io.open(REQUEST_FILE, "w"); if f then f:close() end end
for _, dir in ipairs({ DL_DIR, JOB_DIR, ROOT .. "\\stems" }) do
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
for _, job in ipairs(Stems.loadPending(PENDING_FILE)) do picker.add(job) end
if #picker.ready > 0 then log("%d song(s) still waiting for you to pick a stem", #picker.ready) end
if CFG.stemSync and not engineReady then log("stem engine not installed: songs import without stem sync (see README)") end
log("ready - Ctrl+F10 opens the DiscoFetch panel")
