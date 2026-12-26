-- What the DiscoFetch panel shows below the text box, and what a click on it does.
-- view() describes every control; ui.lua draws them and reports clicks back to click().
-- No game calls in here, so it can be tested outside the game (engine/tests/test_picker.py).
--
-- The panel works on one job at a time: a new song waiting for its stem (ready[1]), or a song from the
-- library that is being tuned (self.tuning). Tuned songs are saved at once, without another import.

local P = {}

P.SLOTS = 10            -- rows available for stems or library songs
local FORMATS = { "mp3", "flac", "wav" }

-- hooks: import(job, sync), analyse(job, combo or nil), save(job, grid) -> ok, message, changed(),
--        stemAudio(job) -> { [key] = true } for what can be played, listen(what to play, or nil to stop),
--        librarySongs(), currentSong() -> song or nil and a reason, tuneJob(song) -> job, engineReady()
function P.new(S, cfg, hooks)
    local self = { ready = {}, tuning = nil, library = false, filter = "", message = nil, undo = {},
                   listening = nil }      -- { file, dir, keys = { [stem] = true }, jump = seconds skipped so far }
    local sel, opt, songs, shownJob = {}, {}, {}, nil

    local function job() return self.tuning or self.ready[1] end

    local function quiet()
        if self.listening then self.listening = nil; hooks.listen(nil) end
    end

    local function reset()
        if self.listening and not (job() and job().file == self.listening.file) then quiet() end
        shownJob, sel, opt, self.message = job(), {}, { factor = 1 }, nil
        local best = shownJob and shownJob.results.best
        sel[best or "game"] = true
        if best == "saved" then opt.sections = shownJob.results.rows.saved.var ~= nil or nil end
    end

    -- The job can change at any time (another one finishes, a song is imported)
    local function sync() if job() ~= shownJob then reset() end end

    -- Rows that cannot be combined with others. The rest are single stems.
    local ALONE = { mix = true, game = true, saved = true, auto = true }
    local function alone(k) return ALONE[k] or k:find("+", 1, true) ~= nil end

    -- Ticked single stems, in display order, as a combination key such as "drums+bass".
    local function chosenKey()
        local keys = {}
        for _, k in ipairs(S.ORDER) do if sel[k] then keys[#keys + 1] = k end end
        if #keys > 0 then return table.concat(keys, "+") end
        for k in pairs(sel) do return k end
    end

    local function chosenGrid()
        local key = chosenKey()
        if not key then return nil, "tick at least one row" end
        if key == "game" then return "game" end
        local row = job().results.rows[key]
        if not row then return "combine" end
        return S.grid(row, opt)
    end

    local function hasSections()
        local key = job() and chosenKey()
        local row = key and job().results.rows[key]
        return row and row.var ~= nil
    end

    -- A tuned song whose choices are still what is saved
    local function unchanged()
        return self.tuning and sel.saved and opt.factor == 1 and not opt.shift and (opt.sections or false) == hasSections()
    end

    -- Would multiplying the BPM once more (by 2 or 0.5) go past the game's limit on that side?
    local function blocked(by)
        local row = job().results.rows[chosenKey() or ""]
        if not row then return true end
        local _, _, limit = S.grid(row, { factor = opt.factor * by, sections = opt.sections })
        return limit == (by < 1 and "low" or "high")
    end

    local function percent(x) return string.format("%d%%", math.floor(x * 100 + 0.5)) end

    local function rowText(r)
        if r.none then return S.label(r.key) .. "   no steady beat" end
        local t = string.format("%s   %.2f BPM   %d ms", S.label(r.key), r.tempo, r.offset)
        if not r.fit then return t .. (r.var and string.format("   %d tempo changes", #r.var.sections) or "") end
        t = t .. string.format("   on beat %s   heard %s", percent(r.fit), percent(r.coverage))
        if r.var then t = t .. string.format("   (with sections %s)", percent(r.var.fit)) end
        return t
    end

    function self.add(j) table.insert(self.ready, j); sync(); hooks.changed() end

    function self.setFilter(text)
        if text == self.filter then return false end
        self.filter = text
        return self.library
    end

    -- Work on a song from the library.
    function self.tune(song)
        self.library, self.tuning = false, hooks.tuneJob(song)
        reset()
    end

    -- The panel was opened: start with the song you are on, unless a new one is waiting for you.
    function self.opened()
        self.message, self.tuning, self.library = nil, nil, false
        local song = #self.ready == 0 and hooks.currentSong()
        if song then self.tune(song) else sync() end
    end

    function self.closed() quiet() end

    -- Another song was picked in the game's list while tuning.
    function self.follow(song)
        if not self.tuning or self.library or song.songId == self.tuning.songId then return false end
        self.tune(song)
        return true
    end

    -- Returns { options = {...}, title, slots = {...}, listen = {...}, seek = {...}, tweaks = {...}, summary, actions = {...} };
    -- each control is { id, text, on (nil: plain text, no tick box), off (cannot be clicked) }.
    function self.view()
        sync()
        local v = { options = {}, slots = {}, listen = {}, seek = {}, tweaks = {}, actions = {} }
        for _, f in ipairs(FORMATS) do table.insert(v.options, { id = "format:" .. f, text = f:upper(), on = cfg.downloadFormat == f }) end
        table.insert(v.options, { id = "stemSync", text = "Stem sync", on = cfg.stemSync, off = not hooks.engineReady() })
        table.insert(v.options, { id = "keepStems", text = "Keep stems", on = cfg.keepStems, off = not hooks.engineReady() })
        table.insert(v.options, { id = "library", text = "My songs", on = self.library })
        table.insert(v.options, { id = "current", text = "This song", on = not self.library and self.tuning ~= nil })

        if self.library then
            songs = {}
            local want = self.filter:lower()
            for _, s in ipairs(hooks.librarySongs()) do
                if want == "" or (s.title .. " " .. s.artist):lower():find(want, 1, true) then songs[#songs + 1] = s end
            end
            v.title = #songs == 0 and "No imported song matches" or "Click a song to tune it. Type to filter."
            for i = 1, math.min(#songs, P.SLOTS) do
                v.slots[i] = { id = "song:" .. i, text = string.format("%s   %.2f BPM", songs[i].title, songs[i].tempo) }
            end
            if #songs > P.SLOTS then v.summary = string.format("...and %d more", #songs - P.SLOTS) end
            return v
        end

        local j = job()
        if not j then v.summary = self.message; return v end
        if self.tuning then v.title = "Tune '" .. j.title .. "' to:"
        else v.title = "Sync '" .. j.title .. "' to:" .. (#self.ready > 1 and string.format("   (1 of %d waiting)", #self.ready) or "") end
        for _, key in ipairs(j.results.keys) do
            local r = j.results.rows[key]
            if #v.slots < P.SLOTS - (self.tuning and 0 or 1) then
                table.insert(v.slots, { id = "row:" .. key, text = rowText(r), on = sel[key] or false, off = r.none })
            end
        end
        if not self.tuning then table.insert(v.slots, { id = "row:game", text = "Game's own analysis", on = sel.game or false }) end

        local audio, playing = hooks.engineReady() and hooks.stemAudio(j) or {}, self.listening and self.listening.keys or {}
        local separated = false
        for _, key in ipairs(S.ORDER) do
            if audio[key] then
                if #v.listen == 0 then v.listen[1] = { id = "listen", text = "Listen:" } end
                table.insert(v.listen, { id = "hear:" .. key, text = S.label(key), on = playing[key] or false })
                separated = separated or key ~= "mix"
            end
        end
        if next(playing) then v.seek = { { id = "back", text = "<< 10 s" }, { id = "ahead", text = "10 s >>" } } end

        local grid, why = chosenGrid()
        if grid ~= "game" and grid ~= "combine" then
            v.tweaks = {
                { id = "slower", text = "[ - ]", off = blocked(0.5) },
                { id = "factor", text = "BPM " .. S.times(opt.factor) },
                { id = "faster", text = "[ + ]", off = blocked(2) },
                { id = "shift", text = "Shift half a beat", on = opt.shift or false },
            }
            if hasSections() then table.insert(v.tweaks, { id = "sections", text = "Tempo sections", on = opt.sections or false }) end
        end
        if self.message then v.summary = self.message
        elseif grid == "game" then v.summary = "The game finds the beat itself, as without stem sync."
        elseif grid == "combine" then v.summary = S.label(chosenKey()) .. " have to be analysed together first."
        elseif not grid then v.summary = "Not possible: " .. why
        else
            v.summary = string.format("%s: %.2f BPM, beat offset %d ms%s", unchanged() and "Saved" or "Result", grid.tempo, grid.offset,
                #grid.sections > 0 and string.format(", %d tempo changes", #grid.sections) or "")
        end
        local verb = grid == "combine" and "Analyse together" or self.tuning and "Save" or "Import"
        v.actions = { { id = "go", text = verb, off = not grid or unchanged() or grid == "combine" and j.working ~= nil } }
        if self.tuning then
            if not j.results.stems or not separated then      -- the audio may have been deleted ("Keep stems" off)
                table.insert(v.actions, { id = "stems", text = j.working and "Finding stems..." or j.results.stems and "Get stem audio" or "Find stems", off = j.working ~= nil or not hooks.engineReady() })
            end
            if self.undo[j.songId] then table.insert(v.actions, { id = "undo", text = "Undo" }) end
        else
            table.insert(v.actions, { id = "discard", text = "Discard song" })
        end
        return v
    end

    -- Save a grid for the song being tuned, and show the song again as it is now.
    local function save(grid, isUndo)
        local j = self.tuning
        local old = S.grid(j.results.rows.saved, { sections = true })
        local ok, message, song = hooks.save(j, grid)
        if ok then
            self.undo[j.songId] = not isUndo and old or nil
            self.tune(song)
        end
        self.message = message
    end

    -- Enter with an empty text box does the same as clicking the first action.
    function self.go()
        sync()
        local j = job()
        if not j or self.library then return end
        local grid = chosenGrid()
        if not grid or unchanged() then return end
        if grid == "combine" then if not j.working then hooks.analyse(j, chosenKey()) end return end
        if self.tuning then return save(grid) end
        table.remove(self.ready, 1)
        hooks.changed()
        hooks.import(j, grid ~= "game" and grid or nil)
    end

    -- Double or halve a library song and save it, without the panel. Returns a message.
    function self.nudge(song, factor)
        local j = hooks.tuneJob(song)
        local saved = j.results.rows.saved
        local grid, why = S.grid(saved, { factor = factor, sections = saved.var ~= nil })
        if not grid then return false, string.format("Stays at %.2f BPM: ", song.tempo) .. why end
        local ok, message, now = hooks.save(j, grid)
        if ok then
            self.undo[j.songId] = S.grid(saved, { sections = true })
            if self.tuning and self.tuning.songId == j.songId then self.tune(now) end
        end
        return ok, message
    end

    -- An analysis finished: select the new combination, or say why there is nothing to select.
    function self.analysed(j, combo)
        if j ~= job() then return end
        sync()
        self.message = nil
        if not combo then return end
        local r = j.results.rows[combo]
        if r and not r.none then sel, opt.sections = { [combo] = true }, nil else self.message = S.label(combo) .. ": no steady beat found. Try other stems." end
    end

    function self.click(id)
        sync()
        self.message = nil
        local kind, arg = id:match("^(%w+):?(.*)$")
        if kind == "format" then cfg.downloadFormat = arg; hooks.changed()
        elseif kind == "stemSync" or kind == "keepStems" then cfg[kind] = not cfg[kind]; hooks.changed()
        elseif kind == "library" then self.library = not self.library; quiet()
        elseif kind == "current" then
            if self.tuning and not self.library then self.tuning = nil; return sync() end
            local song, why = hooks.currentSong()
            self.library = false
            if song then self.tune(song) else sync(); self.message = why end
        elseif kind == "song" then
            local song = songs[tonumber(arg)]
            if song then self.tune(song) end
        elseif not job() then return
        elseif kind == "row" then
            local wasOn = sel[arg]
            if alone(arg) then sel = { [arg] = true }
            else                -- real stems can be ticked together
                for k in pairs(sel) do if alone(k) then sel[k] = nil end end
                sel[arg] = not wasOn or nil
            end
            if not hasSections() then opt.sections = nil elseif sel.saved then opt.sections = true end
        elseif kind == "hear" then
            local j = job()
            if not hooks.stemAudio(j)[arg] then return end
            local l = self.listening or { file = j.file, dir = j.dir, keys = {}, jump = 0 }
            local wasOn = l.keys[arg]
            -- The full mix already has every stem in it, so it plays alone. Stems play together.
            if arg == "mix" then l.keys = {} else l.keys.mix = nil end
            l.keys[arg] = not wasOn or nil
            self.listening = l
            hooks.listen(l)
        elseif (kind == "back" or kind == "ahead") and self.listening then
            self.listening.jump = self.listening.jump + (kind == "back" and -10 or 10)
            hooks.listen(self.listening)
        elseif kind == "slower" and not blocked(0.5) then opt.factor = opt.factor / 2
        elseif kind == "faster" and not blocked(2) then opt.factor = opt.factor * 2
        elseif kind == "shift" then opt.shift = not opt.shift
        elseif kind == "sections" then opt.sections = not opt.sections
        elseif kind == "go" then self.go()
        elseif kind == "stems" and self.tuning then if not job().working then hooks.analyse(job(), nil) end
        elseif kind == "undo" and self.tuning and self.undo[self.tuning.songId] then save(self.undo[self.tuning.songId], true)
        elseif kind == "discard" and not self.tuning then table.remove(self.ready, 1); hooks.changed()
        end
    end

    reset()
    return self
end

return P
