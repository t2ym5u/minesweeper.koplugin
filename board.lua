local _dir = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"
local function lrequire(name)
    local key = _dir .. name
    if not package.loaded[key] then
        package.loaded[key] = assert(loadfile(_dir .. name .. ".lua"))()
    end
    return package.loaded[key]
end

local grid_utils = lrequire("common/grid_utils")
local Timer      = lrequire("common/timer")
local Hint       = require("hint")
local Topology   = require("grid_topology")

local emptyGrid     = grid_utils.emptyGrid
local emptyBoolGrid = grid_utils.emptyBoolGrid
local copyGrid      = grid_utils.copyGrid

-- Cell visible states
local STATE_HIDDEN   = 0
local STATE_REVEALED = 1
local STATE_FLAGGED  = 2

-- Preset configurations: { rows, cols, mines }
local PRESETS = {
    beginner     = { rows =  9, cols =  9, mines = 10 },
    intermediate = { rows = 16, cols = 16, mines = 40 },
    expert       = { rows = 16, cols = 20, mines = 70 },
}
local PRESET_ORDER = { "beginner", "intermediate", "expert" }

-- Board variants, in menu order: the grid (8 neighbours on squares, 6 on
-- hexagons), connected edges (a cell on an edge touches the cells facing it
-- on the opposite edge), and shapes that leave some cells out. A shaped
-- board scales its mine count to the cells it keeps. A hexagonal board
-- with connected edges needs an even number of rows: Beginner gets a tenth.
local VARIANTS = {
    { id = "square",      kind = "king", shape = "rectangle", wrap = false },
    { id = "square_wrap", kind = "king", shape = "rectangle", wrap = true },
    { id = "cross",       kind = "king", shape = "cross",     wrap = false },
    { id = "ring",        kind = "king", shape = "ring",      wrap = false },
    { id = "diamond",     kind = "king", shape = "diamond",   wrap = false },
    { id = "hex",         kind = "hex",  shape = "rectangle", wrap = false },
    { id = "hex_wrap",    kind = "hex",  shape = "rectangle", wrap = true },
    { id = "hexagon",     kind = "hex",  shape = "hexagon",   wrap = false },
}
-- Radius of the hexagon board per preset: 61, 169 and 271 cells.
local HEXAGON_RADIUS = { beginner = 4, intermediate = 7, expert = 9 }
local VARIANT_BY_ID = {}
for _, v in ipairs(VARIANTS) do VARIANT_BY_ID[v.id] = v end

-- ---------------------------------------------------------------------------
-- MinesweeperBoard
-- ---------------------------------------------------------------------------

local MinesweeperBoard = {}
MinesweeperBoard.__index = MinesweeperBoard

function MinesweeperBoard:new(opts)
    opts = opts or {}
    local preset = opts.preset or "beginner"
    local cfg    = PRESETS[preset] or PRESETS.beginner
    local obj = setmetatable({
        rows        = cfg.rows,
        cols        = cfg.cols,
        mine_count  = cfg.mines,
        preset      = preset,
        variant     = VARIANT_BY_ID[opts.variant or ""] and opts.variant or "square",
        mines       = nil,
        counts      = nil,
        state       = nil,
        started     = false,
        game_over   = false,
        win         = false,
        flags_placed = 0,
        timer       = Timer:new(),
    }, self)
    local v = VARIANT_BY_ID[obj.variant]
    if v.kind == "hex" and v.wrap and obj.rows % 2 == 1 then
        obj.rows = obj.rows + 1
    elseif v.shape == "hexagon" then
        -- A hexagon of radius R fills a (2R+1)-sided square.
        local R = HEXAGON_RADIUS[preset] or HEXAGON_RADIUS.beginner
        obj.rows, obj.cols = 2 * R + 1, 2 * R + 1
    end
    obj:_buildTopology()
    if obj.variant ~= "square" then
        -- Same density of mines on the cells the shape keeps.
        local cells = obj.topo:count()
        obj.mine_count = math.floor(cfg.mines * cells / (cfg.rows * cfg.cols) + 0.5)
    end
    obj:_reset()
    return obj
end

-- The topology of the board's variant, and each cell's neighbour list.
function MinesweeperBoard:_buildTopology()
    local v = VARIANT_BY_ID[self.variant] or VARIANTS[1]
    self.topo = Topology.new{
        kind = v.kind, rows = self.rows, cols = self.cols, wrap = v.wrap,
        mask = Topology.shapeMask(v.shape, self.rows, self.cols),
    }
    self.grid = v.kind == "hex" and "hex" or "square"
    self.wrap = v.wrap
    self._nb = {}
end

-- Whether (r, c) is a cell of the board (false for the holes of a shape).
function MinesweeperBoard:hasCell(r, c)
    return self.topo:has(r, c)
end

-- Neighbours of (r, c) as a list of { r, c } (cached).
function MinesweeperBoard:neighbours(r, c)
    local i = (r - 1) * self.cols + c
    local l = self._nb[i]
    if not l then
        l = {}
        for _, p in ipairs(self.topo:neighbours(r, c)) do l[#l + 1] = { p.r, p.c } end
        self._nb[i] = l
    end
    return l
end

function MinesweeperBoard:_reset()
    local rows, cols = self.rows, self.cols
    self.mines       = emptyBoolGrid(cols, rows)
    self.counts      = emptyGrid(cols, rows)
    self.state       = emptyGrid(cols, rows)
    -- The holes of a shaped board count as open from the start.
    for r = 1, rows do
        for c = 1, cols do
            if not self:hasCell(r, c) then self.state[r][c] = STATE_REVEALED end
        end
    end
    self.started     = false
    self.game_over   = false
    self.win         = false
    self.flags_placed = 0
    self.timer:reset()
end

-- Place the mines, avoiding (safe_r, safe_c) and its 8-neighbours, in a
-- layout that can be cleared from that first tap by deduction alone: no
-- guess is ever needed (see mine_gen.lua).
function MinesweeperBoard:_placeMines(safe_r, safe_c)
    local rows, cols = self.rows, self.cols
    local MineGen = lrequire("mine_gen")
    local topo = self.variant ~= "square" and self.topo or nil
    local layout = MineGen.generate(rows, cols, self.mine_count, safe_r, safe_c, nil, topo)
    for r = 1, rows do
        for c = 1, cols do
            self.mines[r][c] = layout[(r - 1) * cols + c] and true or false
        end
    end

    -- Compute neighbour counts
    for r = 1, rows do
        for c = 1, cols do
            if not self.mines[r][c] and self:hasCell(r, c) then
                local cnt = 0
                for _, p in ipairs(self:neighbours(r, c)) do
                    if self.mines[p[1]][p[2]] then cnt = cnt + 1 end
                end
                self.counts[r][c] = cnt
            end
        end
    end
end

-- BFS flood-fill reveal for zero-count cells
function MinesweeperBoard:_floodReveal(r0, c0)
    local queue = { { r0, c0 } }
    local head  = 1
    while head <= #queue do
        local r, c = queue[head][1], queue[head][2]
        head = head + 1
        for _, p in ipairs(self:neighbours(r, c)) do
            local nr, nc = p[1], p[2]
            if self.state[nr][nc] == STATE_HIDDEN and not self.mines[nr][nc] then
                self.state[nr][nc] = STATE_REVEALED
                if self.counts[nr][nc] == 0 then
                    queue[#queue + 1] = { nr, nc }
                end
            end
        end
    end
end

-- Returns "ok", "mine" (game over), or "already" (no action needed)
function MinesweeperBoard:reveal(r, c)
    if self.game_over or self.win then return "already" end
    if self.state[r][c] ~= STATE_HIDDEN then return "already" end

    if not self.started then
        self:_placeMines(r, c)
        self.started = true
        self.timer:start()
    end
    self:_startDailyClock()

    if self.mines[r][c] then
        self.state[r][c] = STATE_REVEALED
        self.game_over   = true
        self.timer:stop()
        return "mine"
    end

    self.state[r][c] = STATE_REVEALED
    if self.counts[r][c] == 0 then
        self:_floodReveal(r, c)
    end

    if self:_checkWin() then
        self.win = true
        self.timer:stop()
        return "win"
    end
    return "ok"
end

function MinesweeperBoard:toggleFlag(r, c)
    if self.game_over or self.win then return end
    if self.state[r][c] == STATE_REVEALED then return end
    self:_startDailyClock()
    if self.state[r][c] == STATE_HIDDEN then
        self.state[r][c] = STATE_FLAGGED
        self.flags_placed = self.flags_placed + 1
    else
        self.state[r][c] = STATE_HIDDEN
        self.flags_placed = self.flags_placed - 1
    end
end

-- Chord: if a revealed numbered cell has exactly as many adjacent flags as its
-- count, reveal all remaining hidden neighbours.
-- Returns "mine" if a wrong flag caused a detonation, otherwise "ok"/"noop".
function MinesweeperBoard:chord(r, c)
    if self.state[r][c] ~= STATE_REVEALED then return "noop" end
    if self.game_over or self.win then return "noop" end
    local cnt = self.counts[r][c]
    if cnt == 0 then return "noop" end

    local adj_flags = 0
    for _, p in ipairs(self:neighbours(r, c)) do
        if self.state[p[1]][p[2]] == STATE_FLAGGED then adj_flags = adj_flags + 1 end
    end
    if adj_flags ~= cnt then return "noop" end

    local hit_mine = false
    for _, p in ipairs(self:neighbours(r, c)) do
        if self.state[p[1]][p[2]] == STATE_HIDDEN then
            local res = self:reveal(p[1], p[2])
            if res == "mine" then hit_mine = true end
        end
    end
    return hit_mine and "mine" or "ok"
end

-- ---------------------------------------------------------------------------
-- Daily Challenge
--
-- Mines are normally placed after the first tap, around it, so two players
-- never share a board. Today's board makes that first tap itself: a cell
-- drawn from math.random (seeded by DailySeed.run), the mines placed around
-- it by the same no-guess generator, and its area opened. Everyone starts
-- from the same open area of the same board, and the generator's guarantee
-- holds from there: no guess is ever needed. `day` is DailySeed.today().
-- ---------------------------------------------------------------------------

function MinesweeperBoard:startDaily(day)
    self:_reset()
    local r, c
    repeat
        r, c = math.random(self.rows), math.random(self.cols)
    until self:hasCell(r, c)
    self.daily       = day
    self.daily_start = { r, c }
    self:_placeMines(r, c)
    self.started = true
    self.state[r][c] = STATE_REVEALED
    if self.counts[r][c] == 0 then self:_floodReveal(r, c) end
    -- The clock waits for the player's first move (_startDailyClock).
end

-- A daily board was opened by startDaily, not by the player: its clock
-- starts with the player's first reveal or flag.
function MinesweeperBoard:_startDailyClock()
    if self.daily and not self.clock_started then
        self.clock_started = true
        if not self.timer:isRunning() then self.timer:start() end
    end
end

function MinesweeperBoard:_checkWin()
    local rows, cols = self.rows, self.cols
    for r = 1, rows do
        for c = 1, cols do
            if not self.mines[r][c] and self.state[r][c] ~= STATE_REVEALED then
                return false
            end
        end
    end
    return true
end

function MinesweeperBoard:getRemainingMines()
    return self.mine_count - self.flags_placed
end

-- Reveal all mines (called when game over to show board)
function MinesweeperBoard:revealAllMines()
    local rows, cols = self.rows, self.cols
    for r = 1, rows do
        for c = 1, cols do
            if self.mines[r][c] then
                self.state[r][c] = STATE_REVEALED
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- Persistence
-- ---------------------------------------------------------------------------

function MinesweeperBoard:serialize()
    local rows, cols = self.rows, self.cols
    local mines_out  = emptyBoolGrid(cols, rows)
    for r = 1, rows do
        for c = 1, cols do mines_out[r][c] = self.mines[r][c] == true end
    end
    local counts_out = copyGrid(self.counts, cols, rows)
    local state_out  = copyGrid(self.state, cols, rows)
    return {
        rows         = rows,
        cols         = cols,
        mine_count   = self.mine_count,
        preset       = self.preset,
        variant      = self.variant,
        mines        = mines_out,
        counts       = counts_out,
        state        = state_out,
        started      = self.started,
        game_over    = self.game_over,
        win          = self.win,
        flags_placed = self.flags_placed,
        timer        = self.timer:serialize(),
        daily        = self.daily,
        daily_start  = self.daily_start,
        clock_started = self.clock_started,
        -- Kept so a hinted board stays "assisted" for the records once it
        -- is put aside and resumed (the Daily Challenge).
        hints_used   = self.hints_used,
    }
end

function MinesweeperBoard:load(data)
    if type(data) ~= "table" or not data.state then return false end
    local rows, cols = data.rows or 9, data.cols or 9
    self.rows        = rows
    self.cols        = cols
    self.mine_count  = data.mine_count or 10
    self.preset      = data.preset or "beginner"
    -- Saves from before the variants have none: the classic board.
    self.variant     = VARIANT_BY_ID[data.variant or ""] and data.variant or "square"
    self:_buildTopology()
    -- Mines are `true`; anything else is no mine. Saves before 1.4.0 wrote
    -- the mine-free cells as 0 (copyGrid's filler), which Lua reads as true.
    self.mines       = emptyBoolGrid(cols, rows)
    local src_mines  = type(data.mines) == "table" and data.mines or {}
    for r = 1, rows do
        local row = src_mines[r]
        for c = 1, cols do
            self.mines[r][c] = type(row) == "table" and row[c] == true
        end
    end
    self.counts      = copyGrid(data.counts or {}, cols, rows)
    self.state       = copyGrid(data.state  or {}, cols, rows)
    self.started     = data.started    or false
    self.game_over   = data.game_over  or false
    self.win         = data.win        or false
    self.flags_placed = data.flags_placed or 0
    self.timer = Timer:new()
    if data.timer then self.timer:load(data.timer) end
    self.daily         = tonumber(data.daily)
    self.daily_start   = type(data.daily_start) == "table" and data.daily_start or nil
    self.clock_started = data.clock_started and true or nil
    self.hints_used    = tonumber(data.hints_used)
    return true
end

-- ---------------------------------------------------------------------------
-- Exports
-- ---------------------------------------------------------------------------

MinesweeperBoard.STATE_HIDDEN   = STATE_HIDDEN
MinesweeperBoard.STATE_REVEALED = STATE_REVEALED
MinesweeperBoard.STATE_FLAGGED  = STATE_FLAGGED
MinesweeperBoard.PRESETS        = PRESETS
MinesweeperBoard.VARIANTS       = VARIANTS
-- The mines are not placed until the first cell is opened, so before that
-- there is no solution to reason from and no hint to give -- the board would
-- otherwise look entirely mine-free and the hint would "prove" any cell safe.
-- Once started: an unopened safe cell is offered to be opened, an unopened
-- mine to be flagged, and a flag on a safe cell is reported as the mistake it
-- is. Uncovering is done through reveal(), so its flood fill still runs.
Hint.install(MinesweeperBoard, {
    getUser     = function(b, r, c) return b.state[r][c] end,
    getSolution = function(b, r, c)
        return b.mines[r][c] and STATE_FLAGGED or STATE_REVEALED
    end,
    isEmpty     = function(v) return v == STATE_HIDDEN end,
    equals      = function(u, s) return (u == STATE_FLAGGED) == (s == STATE_FLAGGED) end,
    setCell     = function(b, r, c, v)
        if v == STATE_FLAGGED then
            b:toggleFlag(r, c)
        else
            b:reveal(r, c)
        end
        return true
    end,
    clearCell   = function(b, r, c)
        if b.state[r][c] == STATE_FLAGGED then b:toggleFlag(r, c) end
        return true
    end,
})

-- Wrap findHint so it stays silent until the mines exist.
local minesweeperFindHint = MinesweeperBoard.findHint
function MinesweeperBoard:findHint()
    if not self.started or self.game_over or self.win then return nil, "stuck" end
    return minesweeperFindHint(self)
end

MinesweeperBoard.PRESET_ORDER   = PRESET_ORDER

return MinesweeperBoard
