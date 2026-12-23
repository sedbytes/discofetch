-- DiscoFetch in-game UI: a UMG overlay built at runtime (no assets needed).
--   * Panel (Ctrl+F10): text box for a URL or search, live log, key hints.
--   * Toast (top-right): current stage while a job runs, fades after completion.
-- Every function here must run on the game thread.

local UI = { open = false, lines = {}, stage = nil, stageUntil = 0, dirty = true }
local W = {}                 -- widget refs
local MAX_LINES = 8

local VIS_VISIBLE, VIS_COLLAPSED, VIS_HIT_TEST_INVISIBLE = 0, 1, 3

local function cls(path)
    local c = StaticFindObject(path)
    if not c or not c:IsValid() then error("class not found: " .. path) end
    return c
end

local function new(path, outer)
    return StaticConstructObject(cls(path), outer, FName("None"))
end

local function color(r, g, b, a) return { R = r, G = g, B = b, A = a or 1 } end
local function slateColor(r, g, b, a) return { SpecifiedColor = color(r, g, b, a), ColorUseRule = 0 } end
local function margin(l, t, r, b) return { Left = l, Top = t, Right = r or l, Bottom = b or t } end

local function text(outer, str, size, c)
    local tb = new("/Script/UMG.TextBlock", outer)
    tb:SetText(FText(str or ""))
    if size then pcall(function() tb.Font.Size = size end) end
    if c then pcall(function() tb:SetColorAndOpacity(slateColor(table.unpack(c))) end) end
    return tb
end

local function addV(vbox, child, padTop)
    local slot = vbox:AddChildToVerticalBox(child)
    if padTop then pcall(function() slot:SetPadding(margin(0, padTop, 0, 0)) end) end
    return slot
end

local function valid(o) return o ~= nil and o:IsValid() end

local function playerController()
    local pc = FindFirstOf("PlayerController")
    if valid(pc) then return pc end
end

function UI.build()
    if valid(W.root) then
        if not W.root:IsInViewport() then W.root:AddToViewport(1000) end
        return true
    end
    local gi = FindFirstOf("GameInstance")
    if not valid(gi) then return false end

    local root = StaticConstructObject(cls("/Script/UMG.UserWidget"), gi, FName("DiscoFetchUI_" .. os.time()))
    -- remember the widget's path so a hot-reloaded copy of this script can remove it without scanning all objects
    if UI.stateFile then
        local full = root:GetFullName()
        local f = io.open(UI.stateFile, "a")
        if f then f:write((full:match("^%S+%s+(.+)$") or full) .. "\n"); f:close() end
    end
    local tree = new("/Script/UMG.WidgetTree", root)
    root.WidgetTree = tree
    local canvas = new("/Script/UMG.CanvasPanel", tree)
    tree.RootWidget = canvas

    -- Panel: centered near the top.
    local panel = new("/Script/UMG.Border", tree)
    panel:SetBrushColor(color(0.03, 0.01, 0.06, 0.98))
    panel:SetPadding(margin(28, 22))
    local ps = canvas:AddChildToCanvas(panel)
    ps:SetAnchors({ Minimum = { X = 0.5, Y = 0.1 }, Maximum = { X = 0.5, Y = 0.1 } })
    ps:SetAlignment({ X = 0.5, Y = 0.0 })
    ps:SetAutoSize(true)
    ps:SetZOrder(10)

    local vbox = new("/Script/UMG.VerticalBox", tree)
    panel:SetContent(vbox)

    addV(vbox, text(tree, "DISCO FETCH", 30, { 1.0, 0.25, 0.75, 1 }))
    addV(vbox, text(tree, "Type a song name, or paste (Ctrl+V) a YouTube link or an audio file path", 15, { 0.85, 0.85, 0.9, 1 }), 4)

    local sizer = new("/Script/UMG.SizeBox", tree)
    sizer:SetWidthOverride(720)
    local box = new("/Script/UMG.EditableTextBox", tree)
    box:SetHintText(FText("artist - song   /   YouTube link   /   audio file path"))
    -- The default style is a light box with light-grey hint text; make it dark with light text instead.
    -- The hint is drawn in the foreground color at reduced opacity, so this fixes both.
    local fg, bg = slateColor(0.96, 0.95, 1.0, 1), slateColor(0.2, 0.11, 0.3, 1)
    for _, step in ipairs({
        function() box.WidgetStyle.BackgroundColor = bg end,
        function() box.WidgetStyle.ForegroundColor = fg end,
        function() box.WidgetStyle.FocusedForegroundColor = fg end,
        function() box.WidgetStyle.TextStyle.ColorAndOpacity = fg end,
        function() box:SetForegroundColor(color(0.96, 0.95, 1.0, 1)) end,
    }) do
        local ok, err = pcall(step)
        if not ok then print("[DiscoFetch] input style: " .. tostring(err) .. "\n") end
    end
    sizer:SetContent(box)
    addV(vbox, sizer, 14)

    addV(vbox, text(tree, "Enter  fetch & import      Esc  close      Ctrl+F10  toggle", 13, { 0.55, 0.9, 1.0, 1 }), 8)

    local logText = text(tree, "", 14, { 0.9, 0.9, 0.9, 1 })
    pcall(function() logText:SetAutoWrapText(true) end)
    local logSizer = new("/Script/UMG.SizeBox", tree)
    logSizer:SetWidthOverride(720)
    logSizer:SetContent(logText)
    addV(vbox, logSizer, 16)

    -- Toast: top-right corner.
    local toast = new("/Script/UMG.Border", tree)
    toast:SetBrushColor(color(0.03, 0.01, 0.06, 0.85))
    toast:SetPadding(margin(18, 10))
    local ts = canvas:AddChildToCanvas(toast)
    ts:SetAnchors({ Minimum = { X = 1, Y = 0 }, Maximum = { X = 1, Y = 0 } })
    ts:SetAlignment({ X = 1, Y = 0 })
    ts:SetPosition({ X = -32, Y = 32 })
    ts:SetAutoSize(true)
    local toastText = text(tree, "", 18, { 1.0, 0.85, 0.3, 1 })
    toast:SetContent(toastText)

    panel:SetVisibility(VIS_COLLAPSED)
    toast:SetVisibility(VIS_COLLAPSED)
    root:AddToViewport(1000)

    W = { root = root, panel = panel, box = box, log = logText, toast = toast, toastText = toastText }
    UI.dirty = true
    return true
end

local savedCursor = false

local function focusInput()
    local pc = playerController()
    local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    if pc and valid(wbl) then
        savedCursor = pc.bShowMouseCursor
        pcall(function() wbl:SetInputMode_UIOnlyEx(pc, W.box, 0, false) end)
        pc.bShowMouseCursor = true
    end
    pcall(function() W.box:SetKeyboardFocus() end)
end

local function releaseInput()
    local pc = playerController()
    local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    if pc and valid(wbl) then
        if savedCursor then
            pcall(function() wbl:SetInputMode_GameAndUIEx(pc, nil, 0, false, false) end)  -- menus: keep cursor
        else
            pcall(function() wbl:SetInputMode_GameOnly(pc, false) end)                   -- gameplay
        end
        pc.bShowMouseCursor = savedCursor
    end
end

function UI.setOpen(open)
    if not UI.build() then return end
    if open == UI.open then return end
    UI.open = open
    W.panel:SetVisibility(open and VIS_VISIBLE or VIS_COLLAPSED)
    if open then focusInput() else releaseInput() end
    UI.dirty = true
end

function UI.toggle() UI.setOpen(not UI.open) end

-- Returns the text box contents and clears it.
function UI.takeInput()
    if not valid(W.box) then return "" end
    local t = W.box:GetText():ToString()
    W.box:SetText(FText(""))
    return t
end

-- Thread-safe (just records); refresh() applies on the game thread.
function UI.push(line)
    table.insert(UI.lines, line)
    while #UI.lines > MAX_LINES do table.remove(UI.lines, 1) end
    UI.dirty = true
end

-- stage: text to show in the toast; holdSec keeps it visible after the job ends.
function UI.setStage(stage, holdSec)
    UI.stage = stage
    UI.stageUntil = holdSec and (os.time() + holdSec) or math.huge
    UI.dirty = true
end

function UI.clearStage(afterSec)
    UI.stageUntil = os.time() + (afterSec or 0)
    UI.dirty = true
end

function UI.refresh()
    if UI.stage and os.time() >= UI.stageUntil then UI.stage = nil; UI.dirty = true end
    if not UI.dirty then return end
    if not UI.open and not UI.stage then
        if valid(W.toast) then W.toast:SetVisibility(VIS_COLLAPSED) end
        UI.dirty = false
        return
    end
    if not UI.build() then return end
    UI.dirty = false
    W.log:SetText(FText(table.concat(UI.lines, "\n")))
    if UI.stage then
        W.toastText:SetText(FText("DiscoFetch  |  " .. UI.stage))
        W.toast:SetVisibility(VIS_HIT_TEST_INVISIBLE)
    else
        W.toast:SetVisibility(VIS_COLLAPSED)
    end
end

-- Remove overlays left behind by a previous (hot-reloaded) copy of this script.
-- Looks them up by the paths recorded in UI.stateFile (a full ForEachUObject scan crashed during level loads).
function UI.cleanupOrphans()
    local n = 0
    if not UI.stateFile then return 0 end
    local f = io.open(UI.stateFile, "r")
    if not f then return 0 end
    local paths = {}
    for line in f:lines() do if line ~= "" then paths[#paths + 1] = line end end
    f:close()
    local keep = {}
    for _, p in ipairs(paths) do
        local o = StaticFindObject(p)
        if o and o:IsValid() then
            if W.root and o:GetAddress() == W.root:GetAddress() then
                keep[#keep + 1] = p
            elseif pcall(function() o:RemoveFromParent() end) then
                n = n + 1
            end
        end
    end
    f = io.open(UI.stateFile, "w")
    if f then for _, p in ipairs(keep) do f:write(p .. "\n") end f:close() end
    return n
end

return UI
