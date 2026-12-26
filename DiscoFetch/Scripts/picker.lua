-- What the DiscoFetch panel shows below the text box, and what a click on it does.
-- view() describes every control; ui.lua draws them and reports clicks back to click().
-- No game calls in here, so it can be tested outside the game (engine/tests/test_picker.py).

local P = {}

P.SLOTS = 10            -- rows available for stems or library songs
local FORMATS = { "mp3", "flac", "wav" }

-- hooks: import(job, sync), analyse(job, combo), pickSong(song), changed(), librarySongs()
function P.new(S, cfg, hooks)
    local self = { ready = {}, library = false, filter = "", message = nil }
    local sel, opt, songs, shownJob = {}, {}, {}, nil

    local function job() return self.ready[1] end

    local function reset()
        shownJob, sel, opt, self.message = job(), {}, { factor = 1 }, nil
        local best = shownJob and shownJob.results.best
        sel[best or "game"] = true
    end

    -- ready[1] can change at any time (a job finishes, a song is imported)
    local function sync() if job() ~= shownJob then reset() end end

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
        local t = string.format("%s   %.2f BPM   %d ms   on beat %s   heard %s", S.label(r.key), r.tempo, r.offset, percent(r.fit), percent(r.coverage))
        if r.var then t = t .. string.format("   (with sections %s)", percent(r.var.fit)) end
        return t
    end

    function self.add(j) table.insert(self.ready, j); sync(); hooks.changed() end

    function self.setFilter(text)
        if text == self.filter then return false end
        self.filter = text
        return self.library
    end

    -- Returns { options = {...}, title, slots = {...}, tweaks = {...}, summary, actions = {...} };
    -- each control is { id, text, on (nil: plain text, no tick box), off (cannot be clicked) }.
    function self.view()
        sync()
        local v = { options = {}, slots = {}, tweaks = {}, actions = {} }
        for _, f in ipairs(FORMATS) do table.insert(v.options, { id = "format:" .. f, text = f:upper(), on = cfg.downloadFormat == f }) end
        table.insert(v.options, { id = "stemSync", text = "Stem sync", on = cfg.stemSync, off = not hooks.engineReady() })
        table.insert(v.options, { id = "keepStems", text = "Keep stems", on = cfg.keepStems, off = not hooks.engineReady() })
        table.insert(v.options, { id = "library", text = "My songs", on = self.library, off = not hooks.engineReady() })

        if self.library then
            songs = {}
            local want = self.filter:lower()
            for _, s in ipairs(hooks.librarySongs()) do
                if want == "" or (s.title .. " " .. s.artist):lower():find(want, 1, true) then songs[#songs + 1] = s end
            end
            v.title = #songs == 0 and "No imported song matches" or "Click a song to re-sync it. Type to filter."
            for i = 1, math.min(#songs, P.SLOTS) do
                v.slots[i] = { id = "song:" .. i, text = string.format("%s   %.2f BPM", songs[i].title, songs[i].tempo) }
            end
            if #songs > P.SLOTS then v.summary = string.format("...and %d more", #songs - P.SLOTS) end
            return v
        end

        local j = job()
        if not j then return v end
        v.title = "Sync '" .. j.title .. "' to:" .. (#self.ready > 1 and string.format("   (1 of %d waiting)", #self.ready) or "")
        for _, key in ipairs(j.results.keys) do
            local r = j.results.rows[key]
            if #v.slots < P.SLOTS - 1 then table.insert(v.slots, { id = "row:" .. key, text = rowText(r), on = sel[key] or false, off = r.none }) end
        end
        if not j.songId then table.insert(v.slots, { id = "row:game", text = "Game's own analysis", on = sel.game or false }) end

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
            v.summary = string.format("Result: %.2f BPM, beat offset %d ms%s", grid.tempo, grid.offset,
                #grid.sections > 0 and string.format(", %d tempo changes", #grid.sections) or "")
        end
        local verb = grid == "combine" and "Analyse together" or j.songId and "Save new sync" or "Import"
        v.actions = { { id = "go", text = verb, off = not grid }, { id = "discard", text = j.songId and "Leave as it is" or "Discard song" } }
        return v
    end

    -- Enter with an empty text box does the same as clicking the first action.
    function self.go()
        sync()
        local j = job()
        if not j or self.library then return end
        local grid = chosenGrid()
        if not grid then return end
        if grid == "combine" then return hooks.analyse(j, chosenKey()) end
        table.remove(self.ready, 1)
        hooks.changed()
        hooks.import(j, grid ~= "game" and grid or nil)
    end

    -- A combination was analysed: select it, or say why there is nothing to select.
    function self.combined(j, key)
        if j ~= job() then return end
        sync()
        self.message = nil
        local r = j.results.rows[key]
        if r and not r.none then sel = { [key] = true } else self.message = S.label(key) .. ": no steady beat found. Try other stems." end
    end

    function self.click(id)
        sync()
        self.message = nil
        local kind, arg = id:match("^(%w+):?(.*)$")
        if kind == "format" then cfg.downloadFormat = arg; hooks.changed()
        elseif kind == "stemSync" or kind == "keepStems" then cfg[kind] = not cfg[kind]; hooks.changed()
        elseif kind == "library" then self.library = not self.library
        elseif kind == "song" then
            local song = songs[tonumber(arg)]
            if song then self.library = false; hooks.pickSong(song) end
        elseif not job() then return
        elseif kind == "row" then
            local wasOn = sel[arg]
            local single = arg ~= "mix" and arg ~= "game" and not arg:find("+", 1, true)
            if single then      -- real stems can be ticked together; everything else stands alone
                for k in pairs(sel) do if k == "mix" or k == "game" or k:find("+", 1, true) then sel[k] = nil end end
                sel[arg] = not wasOn or nil
            else
                sel = { [arg] = true }
            end
            if not hasSections() then opt.sections = nil end
        elseif kind == "slower" and not blocked(0.5) then opt.factor = opt.factor / 2
        elseif kind == "faster" and not blocked(2) then opt.factor = opt.factor * 2
        elseif kind == "shift" then opt.shift = not opt.shift
        elseif kind == "sections" then opt.sections = not opt.sections
        elseif kind == "go" then self.go()
        elseif kind == "discard" then table.remove(self.ready, 1); hooks.changed()
        end
    end

    reset()
    return self
end

return P
