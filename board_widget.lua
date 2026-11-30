local _dir = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"
local function lrequire(name)
    local key = _dir .. name
    if not package.loaded[key] then
        package.loaded[key] = assert(loadfile(_dir .. name .. ".lua"))()
    end
    return package.loaded[key]
end

local Blitbuffer     = require("ffi/blitbuffer")
local Device         = require("device")
local Font           = require("ui/font")
local Geom           = require("ui/geometry")
local GestureRange   = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local RenderText     = require("ui/rendertext")
local Size           = require("ui/size")

local gwb      = lrequire("common/grid_widget_base")
local drawLine = gwb.drawLine
local HexGrid       = require("hex_grid")
local HexWidgetBase = require("hex_widget_base")

local MinesweeperBoard = lrequire("board")

local STATE_HIDDEN   = MinesweeperBoard.STATE_HIDDEN
local STATE_REVEALED = MinesweeperBoard.STATE_REVEALED
local STATE_FLAGGED  = MinesweeperBoard.STATE_FLAGGED

-- ---------------------------------------------------------------------------
-- Colours
-- ---------------------------------------------------------------------------

local C_BG          = Blitbuffer.COLOR_WHITE
local C_HIDDEN      = Blitbuffer.COLOR_GRAY_E
local C_REVEALED    = Blitbuffer.COLOR_WHITE
local C_SELECTED    = Blitbuffer.COLOR_GRAY_D
local C_MINE_BG     = Blitbuffer.COLOR_GRAY_3
local C_FLAG_FG     = Blitbuffer.COLOR_BLACK
local C_BORDER      = Blitbuffer.COLOR_BLACK
local C_GRID        = Blitbuffer.COLOR_GRAY_9

-- Digit colours by count (1-8): use grey shades
local DIGIT_COLORS = {
    Blitbuffer.COLOR_BLACK,    -- 1
    Blitbuffer.COLOR_GRAY_4,   -- 2
    Blitbuffer.COLOR_GRAY_4,   -- 3
    Blitbuffer.COLOR_GRAY_2,   -- 4
    Blitbuffer.COLOR_GRAY_2,   -- 5
    Blitbuffer.COLOR_BLACK,    -- 6
    Blitbuffer.COLOR_BLACK,    -- 7
    Blitbuffer.COLOR_BLACK,    -- 8
}

-- Largest face whose ink of `sample` fits max_w × max_h.
local function fitFace(sample, cell, max_w, max_h)
    local lo, hi, best = 5, math.max(5, math.floor(cell)), 5
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        local m   = RenderText:sizeUtf8Text(0, Device.screen:getWidth(),
            Font:getFace("smallinfofont", mid), sample, true, false)
        if m.x <= max_w and (m.y_top + m.y_bottom) <= max_h then
            best, lo = mid, mid + 1
        else
            hi = mid - 1
        end
    end
    return Font:getFace("smallinfofont", best)
end

-- Text centred on (cx, cy).
local function centredText(bb, face, text, cx, cy, box, color)
    local m    = RenderText:sizeUtf8Text(0, box, face, text, true, false)
    local base = math.floor(cy + (m.y_top - m.y_bottom) / 2)
    RenderText:renderUtf8Text(bb, math.floor(cx - m.x / 2), base, face, text, true, false, color)
end

-- What a cell shows once uncovered or flagged, centred on (cx, cy); `size`
-- is the cell's inner width. Covered cells show nothing.
local function paintContent(self, bb, r, c, cx, cy, size)
    local board = self.board
    local st = board.state[r][c]
    if st == STATE_REVEALED then
        if board.mines[r][c] then
            bb:paintCircle(math.floor(cx), math.floor(cy), math.floor(size * 0.3), C_FLAG_FG)
        else
            local cnt = board.counts[r][c]
            if cnt > 0 then
                centredText(bb, self.number_face, tostring(cnt), cx, cy, size,
                    DIGIT_COLORS[cnt] or Blitbuffer.COLOR_BLACK)
            end
        end
    elseif st == STATE_FLAGGED then
        centredText(bb, self.flag_face, "F", cx, cy, size, C_FLAG_FG)
    end
end

-- Dashes along a rectangle's sides: the board's edges are connected.
local function dashedFrame(bb, x, y, w, h, t, dash, color)
    for k = 0, w - 1, 2 * dash do
        local len = math.min(dash, w - k)
        drawLine(bb, x + k, y, len, t, color)
        drawLine(bb, x + k, y + h - t, len, t, color)
    end
    for k = 0, h - 1, 2 * dash do
        local len = math.min(dash, h - k)
        drawLine(bb, x, y + k, t, len, color)
        drawLine(bb, x + w - t, y + k, t, len, color)
    end
end

-- ---------------------------------------------------------------------------
-- MinesweeperBoardWidget
-- ---------------------------------------------------------------------------

local MinesweeperBoardWidget = InputContainer:extend{
    board        = nil,
    cellTapCallback  = nil,
    cellHoldCallback = nil,
    max_width    = 0,
    max_height   = 0,
}

function MinesweeperBoardWidget:init()
    local board = self.board
    local rows, cols = board.rows, board.cols

    -- Fit board into available space, keeping cells square
    -- Connected edges leave a margin for the dashed frame round the board.
    self.margin = board.wrap and math.max(4, math.floor(math.min(self.max_width / cols, self.max_height / rows) * 0.25)) or 0
    local m2 = 2 * self.margin
    local cell = math.floor(math.min((self.max_width - m2) / cols, (self.max_height - m2) / rows))
    cell = math.max(cell, 10)
    self.cell   = cell
    self.w      = cell * cols + m2
    self.h      = cell * rows + m2

    self.dimen  = Geom:new{ w = self.w, h = self.h }

    -- Largest faces whose ink fits the cell. Measured unbounded (with a
    -- width limit sizeUtf8Text truncates, so a width test against it can
    -- never fail); ink height is y_top + y_bottom. A size scaled off `cell`
    -- was scaled a second time by DPI in Font:getFace() and overflowed the
    -- small cells of the larger presets.
    self.number_face = fitFace("8", cell, cell * 0.7, cell * 0.55)
    self.flag_face   = fitFace("F", cell, cell * 0.7, cell * 0.55)

    self.paint_rect = nil

    self:_registerGestures()
end

function MinesweeperBoardWidget:_registerGestures()
    self.ges_events = {
        CellTap  = { GestureRange:new{ ges = "tap",          range = function() return self.paint_rect end } },
        CellHold = { GestureRange:new{ ges = "hold_release", range = function() return self.paint_rect end } },
    }
end

function MinesweeperBoardWidget:onCellTap(_, ges)
    if not (ges and ges.pos) then return end
    local r, c = self:_cellAt(ges.pos.x, ges.pos.y)
    if r and self.cellTapCallback then self.cellTapCallback(r, c) end
    return true
end

function MinesweeperBoardWidget:onCellHold(_, ges)
    if not (ges and ges.pos) then return end
    local r, c = self:_cellAt(ges.pos.x, ges.pos.y)
    if r and self.cellHoldCallback then self.cellHoldCallback(r, c) end
    return true
end

function MinesweeperBoardWidget:_cellAt(px, py)
    local rect = self.paint_rect
    if not rect then return nil end
    local lx = px - rect.x - self.margin
    local ly = py - rect.y - self.margin
    if lx < 0 or ly < 0 then return nil end
    local c = math.floor(lx / self.cell) + 1
    local r = math.floor(ly / self.cell) + 1
    local board = self.board
    if r < 1 or r > board.rows or c < 1 or c > board.cols then return nil end
    if not board:hasCell(r, c) then return nil end
    return r, c
end

function MinesweeperBoardWidget:refresh()
    local UIManager = require("ui/uimanager")
    UIManager:setDirty(self, function()
        return "ui", self.paint_rect or self.dimen
    end)
end

-- ---------------------------------------------------------------------------
-- paintTo
-- ---------------------------------------------------------------------------

function MinesweeperBoardWidget:paintTo(bb, x, y)
    self.paint_rect = Geom:new{ x = x, y = y, w = self.w, h = self.h }
    local board = self.board
    local rows, cols = board.rows, board.cols
    local cell = self.cell
    local thin = Size.line.thin or 1
    local thick = math.max(2, math.floor(cell * 0.06))

    bb:paintRect(x, y, self.w, self.h, C_BG)
    if board.wrap then
        dashedFrame(bb, x, y, self.w, self.h, thick, math.max(4, math.floor(cell / 3)), C_BORDER)
    end
    local m = self.margin
    x, y = x + m, y + m
    local gw, gh = cell * cols, cell * rows

    -- Cell backgrounds and their grid lines; holes stay blank.
    for r = 1, rows do
        for c = 1, cols do
            if board:hasCell(r, c) then
                local cx = x + (c - 1) * cell
                local cy = y + (r - 1) * cell
                local st = board.state[r][c]
                local bg
                -- A flag sits on a still-covered cell: keep the covered shade,
                -- or a flagged cell reads as an uncovered blank.
                if st == STATE_HIDDEN or st == STATE_FLAGGED then
                    bg = C_HIDDEN
                elseif st == STATE_REVEALED and board.mines[r][c] then
                    bg = C_MINE_BG
                else
                    bg = C_REVEALED
                end
                bb:paintRect(cx, cy, cell, cell, C_GRID)
                bb:paintRect(cx + thin, cy + thin, cell - thin, cell - thin, bg)
            end
        end
    end

    -- Outer border (thick): round the whole rectangle, or round each
    -- shaped board's cells where they meet a hole or the edge.
    local shaped = false
    for r = 1, rows do
        for c = 1, cols do
            if not board:hasCell(r, c) then shaped = true end
        end
    end
    if not shaped then
        drawLine(bb, x,              y,              gw, thick, C_BORDER)
        drawLine(bb, x,              y + gh - thick, gw, thick, C_BORDER)
        drawLine(bb, x,              y,              thick, gh, C_BORDER)
        drawLine(bb, x + gw - thick, y,              thick, gh, C_BORDER)
    else
        local function has(r, c) return board:hasCell(r, c) end
        for r = 1, rows do
            for c = 1, cols do
                if has(r, c) then
                    local cx = x + (c - 1) * cell
                    local cy = y + (r - 1) * cell
                    if not has(r - 1, c) then drawLine(bb, cx, cy, cell + thin, thick, C_BORDER) end
                    if not has(r + 1, c) then drawLine(bb, cx, cy + cell - thick + thin, cell + thin, thick, C_BORDER) end
                    if not has(r, c - 1) then drawLine(bb, cx, cy, thick, cell + thin, C_BORDER) end
                    if not has(r, c + 1) then drawLine(bb, cx + cell - thick + thin, cy, thick, cell + thin, C_BORDER) end
                end
            end
        end
    end

    local pad = math.max(1, math.floor(cell * 0.1))
    for r = 1, rows do
        for c = 1, cols do
            if board:hasCell(r, c) then
                paintContent(self, bb, r, c, x + (c - 1) * cell + cell / 2,
                    y + (r - 1) * cell + cell / 2, cell - 2 * pad)
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- MinesweeperHexWidget — the same board on hexagons: covered cells grey,
-- uncovered white, numbers, flags and mines as on squares.
-- ---------------------------------------------------------------------------

local MinesweeperHexWidget = HexWidgetBase:extend{
    board            = nil,
    cellTapCallback  = nil,
    cellHoldCallback = nil,
}

function MinesweeperHexWidget:init()
    local board = self.board
    self.rows, self.cols = board.rows, board.cols
    self.has = function(r, c) return board:hasCell(r, c) end
    if board.wrap then
        -- Room for the dashed frame.
        self.max_width, self.max_height = self.max_width - 12, self.max_height - 12
    end
    HexWidgetBase.init(self)
    if board.wrap then
        self.layout.ox, self.layout.oy = self.layout.ox + 6, self.layout.oy + 6
        self.layout.w, self.layout.h = self.layout.w + 12, self.layout.h + 12
        self.dimen.w, self.dimen.h = self.layout.w, self.layout.h
    end
    local inner = self.layout.hw * 2
    self.number_face = fitFace("8", inner, inner * 0.6, self.layout.s * 0.8)
    self.flag_face   = fitFace("F", inner, inner * 0.6, self.layout.s * 0.8)
    self.w, self.h = self.dimen.w, self.dimen.h
end

function MinesweeperHexWidget:onCellTap(r, c)
    if self.cellTapCallback then self.cellTapCallback(r, c) end
end

function MinesweeperHexWidget:onCellHold(r, c)
    if self.cellHoldCallback then self.cellHoldCallback(r, c) end
end

function MinesweeperHexWidget:paintTo(bb, x, y)
    self:beginPaint(bb, x, y, C_BG)
    local board, L = self.board, self.layout
    local lw = math.max(1, math.floor(L.s * 0.06))
    if board.wrap then
        dashedFrame(bb, x, y, self.dimen.w, self.dimen.h, math.max(2, lw),
            math.max(4, math.floor(L.s / 2)), C_BORDER)
    end
    for r = 1, board.rows do
        for c = 1, board.cols do
            if board:hasCell(r, c) then
                local cx, cy = self:cellCenter(r, c)
                cx, cy = x + cx, y + cy
                local st = board.state[r][c]
                local bg
                if st == STATE_HIDDEN or st == STATE_FLAGGED then
                    bg = C_HIDDEN
                elseif board.mines[r][c] then
                    bg = C_MINE_BG
                else
                    bg = C_REVEALED
                end
                HexGrid.paintCell(bb, cx, cy, L.s, bg, C_GRID, lw)
            end
        end
    end
    -- Thick outline where a cell meets the edge of the board.
    local thick = math.max(2, math.floor(L.s * 0.1))
    for r = 1, board.rows do
        for c = 1, board.cols do
            if board:hasCell(r, c) and not board.wrap then
                local cx, cy = self:cellCenter(r, c)
                for d = 1, 6 do
                    if not board.topo:step(r, c, d) then
                        HexGrid.paintEdge(bb, x + cx, y + cy, L.s, d, thick, C_BORDER)
                    end
                end
            end
        end
    end
    for r = 1, board.rows do
        for c = 1, board.cols do
            if board:hasCell(r, c) then
                local cx, cy = self:cellCenter(r, c)
                paintContent(self, bb, r, c, x + cx, y + cy, L.hw * 1.6)
            end
        end
    end
end

-- The widget a board needs: squares or hexagons.
function MinesweeperBoardWidget.forBoard(board, opts)
    opts.board = board
    if board.grid == "hex" then return MinesweeperHexWidget:new(opts) end
    return MinesweeperBoardWidget:new(opts)
end

return MinesweeperBoardWidget
