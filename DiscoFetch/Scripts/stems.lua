-- DiscoFetch stem sync: runs the discostems engine (see engine/) and turns its results into a beat grid.
-- Nothing in here touches the game, so it can be tested outside it (engine/tests/test_lua.py).

local S = {}

S.ORDER = { "mix", "drums", "bass", "vocals", "guitar", "piano", "other" }
S.LABEL = { mix = "Full mix", drums = "Drums", bass = "Bass", vocals = "Vocals", guitar = "Guitar", piano = "Piano", other = "Other",
            saved = "As it is now", auto = "Game's own analysis" }
S.MIN_BPM, S.MAX_BPM = 50, 320     -- the game silently clamps tempos to this range
S.MAX_GAME_RATE = 48000            -- the game's beat analysis never finishes on 96 kHz files

local cfg, root, runBatch
local function q(x) return '"' .. x .. '"' end
local function readFile(p) local f = io.open(p, "rb"); if not f then return nil end local s = f:read("a"); f:close(); return s end
local function exists(p) local f = io.open(p, "rb"); if f then f:close(); return true end return false end

function S.init(config, modRoot, batchRunner) cfg, root, runBatch = config, modRoot, batchRunner end

local function engineDir() return cfg.engineDir or ((os.getenv("USERPROFILE") or "C:") .. "\\.discofetch") end
local function python() return engineDir() .. "\\env\\Scripts\\python.exe" end

function S.available() return exists(python()) end

-- "drums+bass" -> "Drums + Bass"
function S.label(key)
    local out = {}
    for part in key:gmatch("[^+]+") do out[#out + 1] = S.LABEL[part] or (part:sub(1, 1):upper() .. part:sub(2)) end
    return table.concat(out, " + ")
end

-- One folder per audio file. The size is part of the name so two different "song.mp3" do not share results.
function S.workDir(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local size = f:seek("end"); f:close()
    local name = (path:match("([^\\/]+)$") or path):gsub("%.%w+$", ""):gsub("[^%w%-_]", "_"):sub(1, 60)
    return root .. "\\stems\\" .. name .. "_" .. size
end

-- Sample rate of a .wav or .flac file from its header; nil for anything else.
function S.sampleRate(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local head = f:read(4096) or ""; f:close()
    if head:sub(1, 4) == "fLaC" and #head >= 21 then
        local a, b, c = head:byte(19, 21)       -- 20 bits, big-endian, right after the frame sizes
        return a * 4096 + b * 16 + c // 16
    elseif head:sub(1, 4) == "RIFF" then
        local at = head:find("fmt ", 13, true)
        if at and #head >= at + 15 then return (string.unpack("<I4", head, at + 12)) end
    end
    return nil
end

-- Start the engine for one song. combo ("drums+bass") adds a row for those stems played together.
function S.start(dir, song, combo)
    local esc = function(x) return (x:gsub("%%", "%%%%")) end      -- double % for batch
    os.execute('mkdir "' .. dir .. '" 2>nul')
    for _, name in ipairs({ "finished.txt", "error.txt", "progress.txt" }) do os.remove(dir .. "\\" .. name) end
    local bat = dir .. "\\run.bat"
    local f = io.open(bat, "wb")
    if not f then return false end
    local cmd = table.concat({
        q(esc(python())), "-W ignore -m discostems.cli analyze", q(esc(song)), "--work", q(esc(dir)),
        "--engine-dir", q(esc(engineDir())), "--model", cfg.stemModel, "--device", cfg.stemDevice,
        combo and ("--combo " .. combo) or "",
    }, " ")
    f:write("@echo off\r\nchcp 65001 >nul\r\n" .. cmd .. " > " .. q(esc(dir) .. "\\engine.log") .. " 2>&1\r\n" ..
        "(echo %errorlevel%)> " .. q(esc(dir) .. "\\finished.txt") .. "\r\n")     -- without the brackets, "0>" is a redirect
    f:close()
    runBatch(bat)
    return true
end

-- Which stems of a song have their audio on disk: { [stem] = true }
function S.audio(dir)
    local out = {}
    for _, name in ipairs(S.ORDER) do if name ~= "mix" and exists(dir .. "\\" .. name .. ".flac") then out[name] = true end end
    return out
end

-- What the player should do now, as one line (read by engine/src/discostems/player.py). l is picker.listening.
function S.listenLine(id, beat, l)
    local keys = {}
    for _, k in ipairs(S.ORDER) do if l.keys[k] then keys[#keys + 1] = k end end
    return table.concat({ id, beat, table.concat(keys, "+"), l.jump, l.file, l.dir, "end" }, "\t")
end

-- Start the player. It follows `file` and ends by itself; whatever it writes to `logFile` went wrong.
function S.startPlayer(file, id, logFile)
    local esc = function(x) return (x:gsub("%%", "%%%%")) end
    local bat = root .. "\\jobs\\listen.bat"
    local f = io.open(bat, "wb")
    if not f then return false end
    -- pythonw and start /b: no window stays open while the music plays
    f:write("@echo off\r\nchcp 65001 >nul\r\nstart \"\" /b " .. q(esc(engineDir() .. "\\env\\Scripts\\pythonw.exe")) ..
        " -W ignore -m discostems.cli play " .. q(esc(file)) .. " --id " .. id .. " --volume " .. cfg.listenVolume ..
        " > " .. q(esc(logFile)) .. " 2>&1\r\n")
    f:close()
    runBatch(bat)
    return true
end

-- "running", percent, text  |  "done"  |  "failed", reason
function S.poll(dir)
    local code = readFile(dir .. "\\finished.txt")
    code = code and code:match("%-?%d+")
    if code then
        if code == "0" and exists(dir .. "\\results.tsv") then return "done" end
        return "failed", readFile(dir .. "\\error.txt") or "the stem engine stopped unexpectedly (see engine.log)"
    end
    local percent, text = (readFile(dir .. "\\progress.txt") or ""):match("^(%d+)\t(.+)$")
    return "running", tonumber(percent) or 0, text or "Starting the stem engine"
end

-- Returns { duration, best, keys = { ... }, rows = { [key] = row } } or nil if there are no usable results.
function S.results(dir)
    local text = readFile(dir .. "\\results.tsv")
    if not text or not text:match("^v\t1\n") then return nil end
    local r = { keys = {}, rows = {} }
    for line in text:gmatch("[^\r\n]+") do
        local c = {}
        for field in (line .. "\t"):gmatch("([^\t]*)\t") do c[#c + 1] = field end
        local kind, key = c[1], c[2]
        if kind == "song" then r.duration, r.model = tonumber(c[2]), c[3]
        elseif kind == "best" then r.best = key
        elseif kind == "none" then
            r.keys[#r.keys + 1] = key
            r.rows[key] = { key = key, none = true }
        elseif kind == "row" then
            r.keys[#r.keys + 1] = key
            r.rows[key] = { key = key, tempo = tonumber(c[3]), offset = tonumber(c[4]), fit = tonumber(c[5]), coverage = tonumber(c[6]),
                            drift = tonumber(c[7]), halfShift = tonumber(c[8]), beats = tonumber(c[9]) }
        elseif kind == "var" and r.rows[key] then
            r.rows[key].var = { tempo = tonumber(c[3]), offset = tonumber(c[4]), halfShift = tonumber(c[5]), fit = tonumber(c[6]), sections = {} }
        elseif kind == "sec" and r.rows[key] and r.rows[key].var then
            table.insert(r.rows[key].var.sections, { start = tonumber(c[3]), tempo = tonumber(c[4]) })
        end
    end
    if not r.rows[r.best] or r.rows[r.best].none then
        r.best = nil
        for _, k in ipairs(r.keys) do if not r.rows[k].none then r.best = k; break end end
    end
    return r
end

-- Results from an earlier run, unless they were made with a different model than the one set now.
function S.cached(dir)
    local r = S.results(dir)
    return r and r.model == cfg.stemModel and r or nil
end

-- 2 -> "x2", 0.25 -> "x1/4"
function S.times(factor)
    return factor < 1 and string.format("x1/%d", math.floor(1 / factor + 0.5)) or string.format("x%d", math.floor(factor + 0.5))
end

-- Build the grid to give the game.
--   factor    a power of two. Every beat that remains is still on a detected beat, so the song stays in sync.
--   shift     move the grid by half of its own beat; below x1 that is another set of real beats
--   sections  follow the tempo changes instead of using one BPM
-- Returns { tempo, offset (ms), sections, label }, or nil, the reason, and which limit was hit ("low" / "high").
function S.grid(row, opt)
    if not row or row.none then return nil, "no steady beat was found in that stem" end
    local factor, from = opt.factor or 1, (opt.sections and row.var) or row
    local tempos, marks = { from.tempo * factor }, { from.offset / 1000 }
    for _, s in ipairs(opt.sections and row.var and row.var.sections or {}) do
        tempos[#tempos + 1], marks[#marks + 1] = s.tempo * factor, s.start
    end
    for _, t in ipairs(tempos) do
        if t < S.MIN_BPM then return nil, string.format("the game cannot go below %d BPM", S.MIN_BPM), "low" end
        if t > S.MAX_BPM then return nil, string.format("the game cannot go above %d BPM", S.MAX_BPM), "high" end
    end
    -- Below x1 only some beats remain; start on one that has the downbeats.
    if factor < 1 then marks[1] = marks[1] + from.halfShift * 60 / from.tempo end
    -- Each section must start exactly on a beat of the section before it, as the engine makes them. Two things
    -- can put the grid half a beat away from a section's start: "shift", and x1/4, where a section may start
    -- between two of the beats that remain. Such a section starts half a beat later instead.
    -- (x1 and up without "shift" needs neither, and leaves sections made in the game's editor alone.)
    local late = opt.shift and 0.5 or 0
    local fix = factor < 1 or late ~= 0
    local original, before = { table.unpack(marks) }, { table.unpack(tempos) }
    marks[1] = marks[1] + late * 60 / tempos[1]
    for i = 2, fix and #marks or 1 do
        local halves = math.floor((original[i] - original[i - 1]) * before[i - 1] / 30 + 0.5)     -- length in half beats
        local nextLate = (late - halves / 2) % 1
        if late ~= 0 or nextLate ~= 0 then
            marks[i] = original[i] + nextLate * 60 / before[i]
            tempos[i - 1] = 60 * (halves / 2 + nextLate - late) / (marks[i] - marks[i - 1])      -- a whole number of beats
        end
        late = nextLate
    end
    local beat = 60000 / tempos[1]
    local offset = math.floor((marks[1] * 1000) % beat + 0.5)
    if offset >= beat then offset = 0 end
    local sections = {}
    for i = 2, #marks do sections[i - 1] = { start = marks[i], tempo = tempos[i] } end
    return { tempo = tempos[1], offset = offset, sections = sections,
             label = S.label(row.key) .. (factor ~= 1 and " " .. S.times(factor) or "") }
end

-- Rows for a song that is already in the library: its saved timing, the game's analysis, then the stems
-- (engine is nil when they have not been analysed yet).
function S.withSaved(engine, song)
    local r = { best = "saved", keys = { "saved" }, rows = {}, duration = engine and engine.duration, stems = engine ~= nil }
    local var = song.sections and #song.sections > 0 and { tempo = song.tempo, offset = song.offset, halfShift = 0, sections = song.sections } or nil
    r.rows.saved = { key = "saved", tempo = song.tempo, offset = song.offset, halfShift = 0, var = var }
    if song.auto then
        r.keys[2] = "auto"
        r.rows.auto = { key = "auto", tempo = song.auto.tempo, offset = song.auto.offset, halfShift = 0 }
    end
    for _, k in ipairs(engine and engine.keys or {}) do r.keys[#r.keys + 1] = k; r.rows[k] = engine.rows[k] end
    return r
end

-- The game stores numbers as 32-bit floats and writes them out in full.
local function number(x) return string.format("%.17g", (string.unpack("<f", string.pack("<f", x)))) end

-- Put a new grid into the text of a song's Meta.json. Nothing else in the file changes, so the audio does not
-- have to be encoded again. Returns nil and a reason if the file does not look exactly as expected.
function S.patchMeta(text, sync)
    -- The game writes UTF-16 when a title or artist is not plain ASCII.
    local wide = text:sub(1, 2) == "\xFF\xFE"
    if wide then
        if #text % 2 ~= 0 then return nil, "the file is damaged" end
        local out = {}
        for i = 3, #text, 2 do out[#out + 1] = utf8.char((string.unpack("<I2", text, i))) end   -- surrogates stay as pairs
        text = table.concat(out)
    end
    local eol = text:find("\r\n", 1, true) and "\r\n" or "\n"
    local sections = {}
    for i, s in ipairs(sync.sections or {}) do
        sections[i] = table.concat({ "\t\t{", '\t\t\t"tempo": ' .. number(s.tempo) .. ",", '\t\t\t"startAbsoluteTime": ' .. number(s.start), "\t\t}" }, eol)
    end
    local list = #sections == 0 and "[]" or "[" .. eol .. table.concat(sections, "," .. eol) .. eol .. "\t]"
    -- A line break and one tab: the song's own values, not the ones inside "analyseResult" or a title.
    for _, field in ipairs({
        { '(\n\t"tempo": )[%d%.eE+-]+(,)', number(sync.tempo) },
        { '(\n\t"beatOffset": )%-?%d+(,)', string.format("%d", sync.offset) },
        { '(\n\t"customTempoSections": )%b[](,)', list },
    }) do
        local n
        text, n = text:gsub(field[1], function(a, b) return a .. field[2] .. b end)
        if n ~= 1 then return nil, "the song's file is not in the expected format" end
    end
    if wide then
        local out = { "\xFF\xFE" }
        for _, c in utf8.codes(text, true) do out[#out + 1] = string.pack("<I2", c) end
        text = table.concat(out)
    end
    return text
end

-- Delete the separated audio but keep the small results file, so another stem can be chosen later at once.
function S.deleteStems(dir)
    for _, name in ipairs(S.ORDER) do os.remove(dir .. "\\" .. name .. ".flac") end
end

-- Songs waiting for a choice, so they are still there after a restart. One line each, tab-separated.
local FIELDS = { "title", "artist", "file", "dir", "songId" }
function S.savePending(path, jobs)
    local f = io.open(path, "wb")
    if not f then return end
    for _, job in ipairs(jobs) do
        local c = {}
        for i, k in ipairs(FIELDS) do c[i] = (tostring(job[k] or ""):gsub("[\t\r\n]", " ")) end
        f:write(table.concat(c, "\t") .. "\n")
    end
    f:close()
end

function S.loadPending(path)
    local jobs = {}
    for line in (readFile(path) or ""):gmatch("[^\r\n]+") do
        local job, i = {}, 0
        for field in (line .. "\t"):gmatch("([^\t]*)\t") do i = i + 1; if FIELDS[i] then job[FIELDS[i]] = field end end
        job.songId = tonumber(job.songId)
        job.results = job.dir and S.results(job.dir)
        -- A song number means an older version was re-syncing a library song; that no longer waits here.
        if not job.songId and job.results and job.file and exists(job.file) then jobs[#jobs + 1] = job end
    end
    return jobs
end

return S
