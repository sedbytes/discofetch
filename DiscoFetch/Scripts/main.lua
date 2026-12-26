-- DiscoFetch: fetch a song with yt-dlp (or take a local audio file) and push it through Dead as Disco's
-- own import pipeline (decode -> BeatThis beat analysis -> save to ImportedSongs) without leaving the game.
-- With stem sync on, the song is first split into stems (engine/), and you pick which one sets the BPM.
--
-- Use:  Ctrl+F10 opens the in-game panel. Type a song name, paste a YouTube link or a local file path,
--       press Enter. Esc closes the panel. Lines appended to DiscoFetch\request.txt work too.
--       On the song list or during a song, the panel opens with that song, ready to tune.
--       Ctrl+= and Ctrl+- double and halve its beat without the panel.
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
    listenVolume       = 0.6,       -- how loud stems play from the panel, 0 to 1
    maxDownloads       = 3,         -- downloads running at the same time
    stemJobs           = 1,         -- stem analyses at the same time; each needs about 3 GB of graphics memory
    debug              = false,     -- enable !debug, !uistate, !click, !shot, !cmd and !delete in request.txt
    downloadTimeoutSec = 300,
    decodeTimeoutSec   = 90,
    analyseTimeoutSec  = 120,
    saveTimeoutSec     = 60,
}

local ROOT = (debug.getinfo(1, "S").source:match("^@(.*)[\\/]Scripts[\\/][^\\/]+$")) or "."
local DL_DIR, JOB_DIR = ROOT .. "\\downloads", ROOT .. "\\jobs"
local REQUEST_FILE, STATUS_FILE = ROOT .. "\\request.txt", ROOT .. "\\status.log"
local LISTEN_FILE = ROOT .. "\\jobs\\listen.txt"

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
local Jobs = dofile(ROOT .. "\\Scripts\\jobs.lua")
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
    return msg
end

-- Run a batch file in a minimized window that closes when it finishes.
-- ("start x.bat" alone runs it with cmd /K, which leaves a prompt window open after every job.)
local function runBatch(bat) os.execute('start "" /min cmd /c ""' .. bat .. '""') end

Stems.init(CFG, ROOT, runBatch)

local function baseName(path) return path:match("([^\\/]+)$") or path end

local function readFile(p) local f = io.open(p, "rb"); if not f then return nil end local s = f:read("a"); f:close(); return s end
local function writeFile(p, data) local f = io.open(p, "wb"); if not f then return false end f:write(data); f:close(); return true end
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

-- Downloads, stem analyses and game imports each run in their own lane, at the same time. The game can only
-- import one song at a time, because the only way to find its new song object is by the order they appear.
local analysing = {}  -- work folder -> the stems that can still be played, while the stem engine is busy with it
local finish
local jobs = Jobs.new({ download = math.max(1, CFG.maxDownloads), engine = math.max(1, CFG.stemJobs), game = 1 }, os.time,
    function(job, err)
        if job.dir then analysing[job.dir] = nil end
        finish(job, "error: %s", tostring(err))
    end)
UI.getStage = function() return jobs.text(4) end
local asked = {}      -- what was typed -> true while it is being worked on
local picker          -- the panel's stem picker (created below)
local refreshTicks, refreshRuns = 0, 0

-- Catch PagodaSong objects the moment the game constructs them (FindAllOf can miss late objects).
local newSongs = {}
NotifyOnNewObject("/Script/Pagoda.PagodaSong", function(obj)
    table.insert(newSongs, obj)
    if jobs.count("game") > 0 then detail("game created song object %s", obj:GetFullName()) end
end)

-- The job is over: say how it went and free its lane. Messages starting with a word in CAPITALS are good news.
function finish(job, fmt, ...)
    local text = log("%s", string.format(fmt, ...))
    local good, rest = text:match("^(%u%u+) (.*)$")
    jobs.stage(job, good and (good:sub(1, 1) .. good:sub(2):lower() .. " " .. rest):gsub(" %->.*$", "") or "Failed: " .. text, 12)
    jobs.release(job)
    if job.query then asked[job.query] = nil end
end

-- Run fn on the game thread, then cb() (also on the game thread). An error ends the job, if there is one.
local function onGame(job, fn, cb)
    ExecuteInGameThread(function()
        local ok, err = pcall(fn)
        if not ok then
            if job then return finish(job, "error: %s", tostring(err)) end
            return log("error: %s", tostring(err))
        end
        if cb then cb() end
    end)
end

-- UE4SS now and then loses a function given to ExecuteInGameThread ("Ref was not function" in UE4SS.log), so
-- never wait for one without a limit. Returns run(fn), which does nothing while the last fn is still waiting.
local function oneAtATime(limitSec)
    local since, turn = nil, 0
    return function(fn)
        if since and os.time() - since <= limitSec then return end
        since, turn = os.time(), turn + 1
        local mine = turn
        ExecuteInGameThread(function()
            if mine ~= turn then return end         -- only late, not lost: another one has taken its place
            fn()
            since = nil
        end)
    end
end

-- Poll cond() on the game thread every 500 ms; onDone(true, value) when it returns a truthy value.
local function waitGame(label, timeoutSec, cond, onDone)
    local deadline, st = os.time() + timeoutSec, { value = nil, err = false }
    local run = oneAtATime(5)
    LoopAsync(500, function()
        if st.err then onDone(false); return true end
        if st.value then onDone(true, st.value); return true end
        if os.time() > deadline then log("%s: timed out after %ds", label, timeoutSec); onDone(false); return true end
        run(function()
            if st.err or st.value then return end
            local ok, r = pcall(cond)
            if not ok then log("%s: %s", label, tostring(r)); st.err = true elseif r then st.value = r end
        end)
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
            finish(job, "the game kept dropping '%s' mid-import - try again (from a menu if you were changing levels)", job.title)
            return
        end
        log("the game dropped the song mid-import - retrying in 5s (attempt %d/3)", job.attempts)
        jobs.stage(job, "Retrying '" .. job.title .. "'")
        ExecuteWithDelay(5000, function() importIntoGame(job) end)
    end
    onGame(job, function()
        local cat = catalog()
        if not cat then error("song catalog subsystem not found", 0) end
        before = #newSongs
        log("decoding '%s'", job.title)
        detail("decoding %s", job.file)
        jobs.stage(job, "Decoding '" .. job.title .. "'")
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
                return finish(job, "game never finished decoding %s", job.file)
            end
            song = s
            onGame(job, function()
                detail("decoded -> %s", pathName(song))
                log("decoded, finding the beat (BeatThis)...")
                local okN, eN = pcall(function() song:SetName(FText(job.title)) end)
                if not okN then log("SetName failed: %s", tostring(eN)) end
                if job.artist ~= "" and job.artist ~= "NA" then
                    local okA, eA = pcall(function() song:SetPerformedBy({ FText(job.artist) }) end)
                    if not okA then log("SetPerformedBy failed: %s", tostring(eA)) end
                end
                jobs.stage(job, "Finding the beat: '" .. job.title .. "'")
                catalog():AnalyseSong(song, nil)
            end, function()
                waitGame("analyse", CFG.analyseTimeoutSec, function()
                    if not song:IsValid() then job.lost = true; error("song object discarded", 0) end
                    return song.AnalyseResult.bAnalyseSuccessful
                end, function(analysed)
                    if job.lost then return retryLost() end
                    onGame(job, function()
                        if not song:IsValid() then error("song object was garbage collected", 0) end
                        if analysed then
                            local r = song.AnalyseResult
                            log("analysis ok: %.2f BPM, beat offset %d ms, fit %.3f", r.Tempo, r.BeatOffset, r.FitQuality)
                            song:ApplyAnalyseResult()
                        else
                            log("analysis did not report success; saving with game defaults (fix tempo in the song editor)")
                        end
                        if job.sync then
                            applySync(song, job.sync)
                            log("synced to %s: %.2f BPM, beat offset %d ms%s", job.sync.label, job.sync.tempo, job.sync.offset,
                                #job.sync.sections > 0 and string.format(", %d tempo sections", #job.sync.sections) or "")
                        end
                        jobs.stage(job, "Saving '" .. job.title .. "'")
                        catalog():TryAddAndSaveImportedSong(song, nil)
                    end, function()
                        waitGame("save", CFG.saveTimeoutSec, function()
                            if not song:IsValid() then job.lost = true; error("song object discarded", 0) end
                            return catalog():IsSongSavedOnDisk(song)
                        end, function(saved)
                            if job.lost then return retryLost() end
                            if not saved then return finish(job, "save not confirmed for '%s' (check the song list)", job.title) end
                            local oggPath, dir
                            onGame(job, function()
                                oggPath = str(catalog():GetImportedSongOggPath(song))
                                dir = str(catalog():GetImportedSongDirectoryPath(song))
                                jobs.stage(job, "Encoding audio: '" .. job.title .. "'")
                            end, function()
                                waitForEncode(oggPath, function(size)
                                    onGame(job, function()
                                        pcall(function() catalog():UnloadSongRawDataAfterImport(song) end)
                                        if job.cleanup and not (CFG.keepJobFiles or CFG.keepDownloads) then
                                            for _, p in ipairs(job.cleanup) do os.remove(p) end
                                        end
                                        if job.dir and not CFG.keepStems then Stems.deleteStems(job.dir) end
                                        local tempo = job.sync and job.sync.tempo or song.AnalyseResult.bAnalyseSuccessful and song.AnalyseResult.Tempo
                                        finish(job, "IMPORTED '%s'%s%s in %ds (%.1f MB ogg) -> %s", job.title,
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

-- Run the stem engine for a job, then call onDone(results) or onDone(nil, reason).
local function runEngine(job, combo, onDone)
    if not Stems.start(job.dir, job.file, combo) then return onDone(nil, "cannot write to " .. job.dir) end
    local deadline = os.time() + CFG.stemTimeoutSec
    LoopAsync(500, function()
        local state, a, b = Stems.poll(job.dir)
        if state == "running" then
            jobs.stage(job, string.format("%s: '%s' %d%%", b, job.title, a))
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
    jobs.release(job)
    if job.query then asked[job.query] = nil end
    picker.add(job)
    log("ready: pick what to sync '%s' to", job.title)
    jobs.stage(job, "Pick a stem for '" .. job.title .. "' (Ctrl+F10)", 30)
end

local function importJob(job)
    jobs.stage(job, "Waiting to import '" .. job.title .. "'")
    jobs.run("game", job, importIntoGame)
end

-- Between "the audio file is here" and "import it": find each stem's beat and let the user choose.
-- Without the engine, or if it fails, the song is imported with the game's own analysis as before.
local function stemsThenImport(job)
    if not CFG.stemSync then return importJob(job) end
    if not Stems.available() then
        log("stem engine not installed (see README); importing without stem sync")
        return importJob(job)
    end
    job.dir = Stems.workDir(job.file)
    if not job.dir then return finish(job, "cannot read %s", job.file) end
    job.results = Stems.cached(job.dir)
    if job.results then return offerPick(job) end
    jobs.stage(job, "Waiting to analyse '" .. job.title .. "'")
    jobs.run("engine", job, function()
        job.results = Stems.cached(job.dir)         -- another job may have analysed the same file meanwhile
        if job.results then return offerPick(job) end
        log("separating stems of '%s'", job.title)
        local t0 = os.time()
        analysing[job.dir] = {}
        runEngine(job, nil, function(results, why)
            analysing[job.dir] = nil
            if not results then
                log("stem sync failed: %s", why)
                log("importing '%s' without it", job.title)
                return importJob(job)
            end
            job.results = results
            detail("stems of '%s' analysed in %ds -> %s", job.title, os.time() - t0, job.dir)
            offerPick(job)
        end)
    end)
end

local lastId = 0
local function newId()      -- unique even when several downloads start in the same second
    lastId = (lastId + 1) % 1000
    return os.date("%Y%m%d%H%M%S") .. string.format("%03d", lastId)
end

-- Stage 2: download with yt-dlp in a detached process; it writes a .done file when the audio is ready.
local function startJob(job)
    local query = job.query
    job.started = os.time()
    jobs.stage(job, "Downloading: " .. query)
    local id = newId()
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
    if not f then return finish(job, "cannot write %s", bat) end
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
        if not ok then return finish(job, "download failed (details in jobs\\%s)", baseName(logf)) end
        local title, artist, file = (readFile(done):match("([^\r\n]+)")):match("^(.-)\t(.-)\t(.+)$")
        log("downloaded '%s' by '%s'", title, artist)
        job.title, job.artist, job.file = trim(title), trim(artist), trim(file)
        -- Not the audio: the game plays its own ogg, but refuses the song if the original file it recorded is gone.
        job.cleanup = { bat, logf, done }
        stemsThenImport(job)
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

local function startLocal(job)
    local path, ext = localAudioPath(job.query)
    job.title, job.artist, job.file = path:match("([^\\/]+)%.%w+$") or path, "", path
    job.started, job.cleanup = os.time(), {}
    -- Lua's io and the game both use the ANSI code page, so neither can open non-ASCII paths.
    local ascii = not path:find("[\128-\255]")
    if ascii and not fileExists(path) then return finish(job, "file not found: %s", path) end
    local rate = ascii and Stems.sampleRate(path)
    if ascii and not (rate and rate > Stems.MAX_GAME_RATE) then
        log("importing local file '%s'", baseName(path))
        return stemsThenImport(job)
    end
    local id = newId()
    -- Make a copy the game can use: ASCII name, and at most 48 kHz because its beat analysis hangs above that.
    local function copy(command, dst, label, onDone)
        local bat, ok = JOB_DIR .. "\\" .. id .. ".bat", JOB_DIR .. "\\" .. id .. ".ok"
        local f = io.open(bat, "wb")
        if not f then return finish(job, "cannot write %s", bat) end
        f:write("@echo off\r\nchcp 65001 >nul\r\n" .. command .. " >nul 2>&1\r\n" ..
            "if errorlevel 1 (echo fail> \"" .. ok .. "\") else (echo ok> \"" .. ok .. "\")\r\n")
        f:close()
        log("%s '%s'", label, baseName(path))
        runBatch(bat)
        waitFor(label, 500, 180, function() return (readFile(ok) or ""):find("%a") ~= nil end, function(done)
            local good = done and readFile(ok):find("ok") and fileExists(dst)
            os.remove(bat); os.remove(ok)
            if not good then return finish(job, "%s failed: %s", label, path) end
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

-- What the panel needs to know about one imported song. Game thread only.
local function describe(s)
    local artist, sections, a = "", {}, s.AnalyseResult
    pcall(function() artist = str(s.PerformedBy[1]) end)
    s.SongCrafterData.CustomTempoSections:ForEach(function(i, e)
        local x = e:get()
        sections[i] = { tempo = x.Tempo, start = x.StartAbsoluteTime }
    end)
    return { songId = s.ImportedSongUniqueId, title = str(s.SongName), artist = artist,
             file = (str(s.OriginalAudioFilePath):gsub("/", "\\")), tempo = s.SongCrafterData.Tempo,
             offset = s.SongCrafterData.BeatOffset, sections = sections,
             auto = a.bAnalyseSuccessful and { tempo = a.Tempo, offset = a.BeatOffset } or nil }
end

local function librarySongs()
    local out = {}
    catalog().SongAssets:ForEach(function(_, e)
        local s = e:get()
        if s:IsValid() and s.bImportedSong then out[#out + 1] = describe(s) end
    end)
    table.sort(out, function(a, b) return a.title:lower() < b.title:lower() end)
    return out
end

local function isSong(o) return o ~= nil and o:IsValid() end

-- The song list on screen, if there is one. Searching all objects is slow, so the result is kept until the
-- next search; do not call this many times per second.
local list
local function findList()
    list = nil
    for _, w in ipairs(FindAllOf("PagodaSongListWidget") or {}) do
        if w:IsValid() and w:IsVisible() then list = w; break end
    end
end

-- The highlighted song in that list: the one clicked last.
local function selectedSong()
    if not (list and list:IsValid() and list:IsVisible()) then return nil end
    local song
    pcall(function()
        local entry = list.W_SongListView:BP_GetSelectedItem()
        if entry and entry:IsValid() then song = entry.SongAsset end
    end)
    return isSong(song) and song or nil
end

-- The song you are on: under the mouse or highlighted in the song list, or else the one that is playing.
local function currentSong()
    findList()
    local song
    if list then pcall(function() song = list.LastHoveredSong end) end
    song = isSong(song) and song or selectedSong()
    if not song then
        local paused
        for _, p in ipairs(FindAllOf("PagodaSongPlayer") or {}) do
            if p:IsValid() then
                local s = p:GetCurrentSong()
                if isSong(s) and not p:IsPlayingSilentSong() then
                    if p:IsSongPlaying() then song = s; break end
                    if p:IsSongPaused() then paused = s end
                end
            end
        end
        song = song or paused
    end
    if not song then return nil, "Highlight or play one of your imported songs first." end
    if not song.bImportedSong then return nil, "'" .. str(song.SongName) .. "' is one of the game's own songs, so its beat cannot be changed." end
    return describe(song)
end

-- Give a song in the library a new grid, both in the running game and in its Meta.json. The audio is not
-- touched. (Never use RenameImportedSong to save: without the raw audio loaded it deletes the song.)
local function saveGrid(job, grid)
    local song = catalog():GetImportedSongFromUniqueId(job.songId)
    if not isSong(song) then return false, "'" .. job.title .. "' is no longer in the library." end
    local path = str(catalog():GetImportedSongJsonPath(song))
    local old = readFile(path)
    if not old then return false, "Not saved: cannot read the song's file." end
    local new, why = Stems.patchMeta(old, grid)
    if not new then return false, "Not saved: " .. why .. "." end
    local first = ROOT .. "\\originals\\" .. job.songId .. ".json"       -- the file as it was before the first change
    if not fileExists(first) and not (writeFile(first, old) and readFile(first) == old) then return false, "Not saved: no backup could be made." end
    if not writeFile(path, new) or readFile(path) ~= new then
        writeFile(path, old)
        return false, "Not saved: cannot write the song's file."
    end
    applySync(song, grid)
    if list and list:IsValid() and list:IsVisible() then pcall(function() list.W_SongListView:RegenerateAllEntries() end) end   -- shows the new BPM
    if job.dir and not CFG.keepStems and not analysing[job.dir] then Stems.deleteStems(job.dir) end
    log("saved '%s': %.2f BPM, beat offset %d ms%s", job.title, grid.tempo, grid.offset,
        #grid.sections > 0 and string.format(", %d tempo sections", #grid.sections) or "")
    return true, string.format("Saved: %.2f BPM (was %.2f).", grid.tempo, job.song.tempo), describe(song)
end

local function saveSettings()
    local f = io.open(SETTINGS_FILE, "w")
    if f then for _, k in ipairs(PANEL_SETTINGS) do f:write(k .. "=" .. tostring(CFG[k]) .. "\n") end f:close() end
end

-- Listening to stems: a small player outside the game follows LISTEN_FILE. The game's own song is paused
-- meanwhile. Game thread only, except beatPlayer.
local player            -- { id, what (picker.listening), beat, log, paused }
local function music()
    local m = FindFirstOf("PagodaMusicSubsystem")
    return m and m:IsValid() and m or nil
end

local function beatPlayer()     -- also tells the player that the game is still there
    player.beat = player.beat + 1
    return writeFile(LISTEN_FILE, Stems.listenLine(player.id, player.beat, player.what))
end

local function stopListening()
    if not player then return end
    local paused = player.paused
    player = nil
    writeFile(LISTEN_FILE, "off")
    local m = paused and music()
    if m and m:IsSongPaused() then m:ResumeSong() end
end

local playerRuns = 0
local function listen(what)
    if not what then return stopListening() end
    if player and player.what == what then beatPlayer(); return end
    stopListening()
    playerRuns = playerRuns + 1
    player = { id = newId(), what = what, beat = 0, log = JOB_DIR .. "\\listen" .. playerRuns % 2 .. ".log" }
    os.remove(player.log)
    if not (beatPlayer() and Stems.startPlayer(LISTEN_FILE, player.id, player.log)) then
        player = nil
        return log("cannot play stems: cannot write to %s", JOB_DIR)
    end
    local m = music()
    if m and m:IsSongPlaying() and not m:IsSongPaused() then m:PauseSong(); player.paused = true end
end

-- Once a second while listening.
local function checkPlayer()
    if not player then return end
    beatPlayer()
    local said = trim(readFile(player.log) or "")
    if said == "" then return end
    local failed = player
    ExecuteInGameThread(function()
        if player ~= failed then return end
        log("cannot play stems: %s", said:match("([^\r\n]+)$"))
        picker.closed()
        UI.touch()
    end)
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
    currentSong = currentSong,
    save = saveGrid,
    listen = listen,
    stemAudio = function(job)
        local out = {}
        for k in pairs(job.dir and (analysing[job.dir] or Stems.audio(job.dir)) or {}) do out[k] = true end
        out.mix = job.file and fileExists(job.file) or nil
        return out
    end,
    tuneJob = function(song)
        local dir = fileExists(song.file) and Stems.workDir(song.file) or nil
        return { title = song.title, songId = song.songId, song = song, file = song.file, dir = dir, working = dir and analysing[dir],
                 results = Stems.withSaved(dir and Stems.cached(dir), song) }
    end,
    import = function(job, sync)
        job.sync, job.started, job.attempts = sync, os.time(), nil
        log("importing: '%s'", job.title)
        importJob(job)
    end,
    -- combo: stems to analyse together; nil: separate the song and analyse every stem
    analyse = function(job, combo)
        if not job.dir then return log("the original audio of '%s' is missing, so its stems cannot be found", job.title) end
        if analysing[job.dir] then return end
        local dir, what = job.dir, combo and Stems.label(combo) or "the stems"
        analysing[dir], job.working = Stems.audio(dir), true
        local work = { title = job.title, file = job.file, dir = dir }
        log("analysing %s of '%s'", what, job.title)
        jobs.stage(work, "Waiting to analyse '" .. job.title .. "'")
        jobs.run("engine", work, function()
            runEngine(work, combo, function(results, why)
                ExecuteInGameThread(function()
                    analysing[dir] = nil
                    -- The song may have been closed and opened again in the meantime.
                    for _, j in ipairs({ job, picker.tuning ~= job and picker.tuning or nil }) do
                        if j.dir == dir then
                            j.working = nil
                            if results then j.results = j.song and Stems.withSaved(results, j.song) or results end
                            picker.analysed(j, combo)
                        end
                    end
                    UI.touch()
                    if results then finish(work, "ANALYSED %s of '%s'", what, work.title)
                    else finish(work, "could not analyse %s of '%s': %s", what, work.title, why) end
                end)
            end)
        end)
    end,
})
UI.getView, UI.onFilter = function() return picker.view() end, function(t) return picker.setFilter(t) end
local lastPicked
local function pickedId() local s = selectedSong(); return s and s.ImportedSongUniqueId end
UI.onOpen = function()
    list = nil          -- may be gone since the last time
    picker.opened()
    lastPicked = pickedId()
end
UI.onClose = function() picker.closed() end
UI.onClick = function(id)
    local filtering = picker.library
    picker.click(id)
    -- Leaving the song list: drop the filter text, or the next Enter would fetch it as a song name.
    if filtering and not picker.library then UI.takeInput() end
end

local function debugSongs()
    onGame(nil, function()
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
        return onGame(nil, function()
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
        return log("uistate: open=%s lines=%d dirty=%s stage=%s ticks=%d runs=%d",
            tostring(UI.open), #UI.lines, tostring(UI.dirty), tostring(jobs.text(9)), refreshTicks, refreshRuns)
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
    if asked[q] then return log("already working on: %s", q) end
    asked[q] = true
    local job = { query = q, title = q }
    jobs.stage(job, "Queued: " .. baseName(q))
    jobs.run("download", job, localAudioPath(q) and startLocal or startJob)
end

-- Stage 1: inputs. Starts waiting jobs, and reads request.txt once a second.
local loops = 0
LoopAsync(250, function()
    local ok, err = pcall(function()
        jobs.pump()
        loops = loops + 1
        if loops % 4 == 0 then checkPlayer() end
        local req = loops % 4 == 0 and readFile(REQUEST_FILE)
        if req and trim(req) ~= "" then
            local f = io.open(REQUEST_FILE, "w"); if f then f:close() end
            for line in req:gmatch("[^\r\n]+") do enqueue(line) end
        end
    end)
    if not ok then print("[DiscoFetch] request loop: " .. tostring(err) .. "\n") end
    return false
end)

-- UI: refresh loop + keys. Keybind callbacks run off the game thread, so hop over.
-- An open panel is checked often: two clicks on one control between checks would cancel out.
local refresh = oneAtATime(2)
LoopAsync(80, function()
    refreshTicks = refreshTicks + 1
    if UI.open or refreshTicks % 3 == 0 then
        refresh(function()
            refreshRuns = refreshRuns + 1
            local ok, err = pcall(function()
                -- Picked another song in the game's list: tune that one.
                if UI.open and picker.tuning and refreshTicks % 5 == 0 then
                    local id = pickedId()
                    if id and id ~= lastPicked then
                        lastPicked = id
                        local song = selectedSong()
                        if song.bImportedSong and picker.follow(describe(song)) then UI.touch() end
                    end
                end
                UI.refresh()
            end)
            if not ok then print("[DiscoFetch] ui refresh: " .. tostring(err) .. "\n") end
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

-- Double or halve the beat of the current song, with or without the panel.
local nudged = {}       -- stands for these messages in the banner
local function nudge(factor)
    ExecuteInGameThread(function()
        local ok, err = pcall(function()
            local song, why = currentSong()
            local message
            if song then _, message = picker.nudge(song, factor) else message = why end
            detail("%s", message)
            jobs.stage(nudged, (song and "'" .. song.title .. "': " or "") .. message, 5)
            UI.touch()
        end)
        if not ok then log("could not change the beat: %s", tostring(err)) end
    end)
end
for _, key in ipairs({ Key.OEM_PLUS, Key.ADD }) do RegisterKeyBind(key, { ModifierKey.CONTROL }, function() nudge(2) end) end
for _, key in ipairs({ Key.OEM_MINUS, Key.SUBTRACT }) do RegisterKeyBind(key, { ModifierKey.CONTROL }, function() nudge(0.5) end) end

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
for _, dir in ipairs({ DL_DIR, JOB_DIR, ROOT .. "\\stems", ROOT .. "\\originals" }) do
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
-- The mod was reloaded while listening: the player ends by itself, but the game's song is still paused.
if (readFile(LISTEN_FILE) or "off") ~= "off" then
    writeFile(LISTEN_FILE, "off")
    onGame(nil, function() local m = music(); if m and m:IsSongPaused() then m:ResumeSong() end end)
end
for _, job in ipairs(Stems.loadPending(PENDING_FILE)) do picker.add(job) end
if #picker.ready > 0 then log("%d song(s) still waiting for you to pick a stem", #picker.ready) end
if CFG.stemSync and not engineReady then log("stem engine not installed: songs import without stem sync (see README)") end
log("ready - Ctrl+F10 opens the DiscoFetch panel")
