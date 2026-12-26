-- Runs jobs side by side. Each kind of work has its own lane with its own limit, so a download, a stem
-- analysis and a game import can all be in progress at once. Lua itself only watches: the heavy work happens
-- in other processes (yt-dlp, the stem engine) or in the game's own threads.
-- No game calls in here, so it can be tested outside the game (engine/tests/test_jobs.py).

local J = {}

-- limits: { lane = how many jobs may run in it at once }; onError(job, err) is called if a job cannot start
function J.new(limits, clock, onError)
    local self = { limits = limits, waiting = {}, running = {}, stages = {} }
    clock = clock or os.time
    for lane in pairs(limits) do self.waiting[lane], self.running[lane] = {}, 0 end

    -- Start whatever has a free place. fn(job) must lead to release(job) or to run() in another lane.
    function self.pump()
        for lane, list in pairs(self.waiting) do
            while #list > 0 and self.running[lane] < self.limits[lane] do
                local w = table.remove(list, 1)
                self.running[lane] = self.running[lane] + 1
                w.job.lane, w.job.queued = lane, nil
                local ok, err = pcall(w.fn, w.job)
                if not ok then
                    self.release(w.job)         -- or the lane would stay blocked
                    if onError then onError(w.job, err) end
                end
            end
        end
    end

    function self.release(job)
        if not job.lane then return end
        self.running[job.lane] = self.running[job.lane] - 1
        job.lane = nil
    end

    -- Move a job to a lane; it starts at the next pump(), in order.
    function self.run(lane, job, fn)
        self.release(job)
        job.queued = lane
        table.insert(self.waiting[lane], { job = job, fn = fn })
    end

    function self.count(lane) return self.running[lane], #self.waiting[lane] end

    -- What a job is doing now, or for its last holdSec seconds. nil removes it.
    function self.stage(job, text, holdSec)
        for i, s in ipairs(self.stages) do
            if s.job == job then
                if not text then return table.remove(self.stages, i) end
                s.text, s.till = text, holdSec and clock() + holdSec
                return
            end
        end
        if text then table.insert(self.stages, { job = job, text = text, till = holdSec and clock() + holdSec }) end
    end

    -- The banner: one line per job, oldest first.
    function self.text(maxLines)
        for i = #self.stages, 1, -1 do
            local s = self.stages[i]
            if s.till and clock() >= s.till then table.remove(self.stages, i) end
        end
        if #self.stages == 0 then return nil end
        local out = {}
        for i = 1, math.min(#self.stages, maxLines) do out[i] = self.stages[i].text end
        if #self.stages > maxLines then out[#out + 1] = string.format("...and %d more", #self.stages - maxLines) end
        return table.concat(out, "\n")
    end

    return self
end

return J
