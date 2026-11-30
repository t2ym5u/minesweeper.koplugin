-- Board variants: hexagons, connected edges, shaped boards. Each one must
-- be cleared by the no-trial solver from the first tap, keep its holes out
-- of play, count neighbours on its own grid, and save and load.
local DIR = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"

package.preload["gettext"] = function()
    return setmetatable({}, { __call = function(_, s) return s end })
end
package.path = DIR .. "common/?.lua;" .. DIR .. "?.lua;" .. package.path

describe("Minesweeper variants", function()
    local Board, MineGen

    setup(function()
        Board = dofile(DIR .. "board.lua")
        MineGen = dofile(DIR .. "mine_gen.lua")
    end)

    local function flat(b)
        local m = {}
        for r = 1, b.rows do
            for c = 1, b.cols do m[(r - 1) * b.cols + c] = b.mines[r][c] end
        end
        return m
    end

    -- A started board: the first tap on a cell picked from the seed.
    local function started(variant, preset, seed)
        local b = Board:new{ preset = preset, variant = variant }
        local cells = b.topo:cells()
        local p = cells[(seed * 37) % #cells + 1]
        math.randomseed(seed)
        b:reveal(p.r, p.c)
        return b, p
    end

    it("every variant, every preset: cleared without guessing from the first tap", function()
        for _, v in ipairs(Board.VARIANTS) do
            for _, preset in ipairs(Board.PRESET_ORDER) do
                for seed = 1, 3 do
                    local b, p = started(v.id, preset, seed)
                    local topo = v.id ~= "square" and b.topo or nil
                    local ok = MineGen.isNoGuess(b.rows, b.cols, b.mine_count, flat(b), p.r, p.c, topo)
                    assert.is_true(ok, v.id .. " " .. preset .. " seed " .. seed)
                end
            end
        end
    end)

    it("places exactly the mine count, never in a hole nor next to the first tap", function()
        for _, v in ipairs(Board.VARIANTS) do
            local b, p = started(v.id, "intermediate", 5)
            local n = 0
            for r = 1, b.rows do
                for c = 1, b.cols do
                    if b.mines[r][c] then
                        n = n + 1
                        assert.is_true(b:hasCell(r, c), v.id)
                    end
                end
            end
            assert.are.equal(b.mine_count, n, v.id)
            assert.is_false(b.mines[p.r][p.c])
            for _, q in ipairs(b:neighbours(p.r, p.c)) do assert.is_false(b.mines[q[1]][q[2]]) end
        end
    end)

    it("numbers count the mines among the grid's own neighbours", function()
        for _, id in ipairs({ "hex", "square_wrap", "hex_wrap", "ring" }) do
            local b = started(id, "beginner", 2)
            for _, p in ipairs(b.topo:cells()) do
                if not b.mines[p.r][p.c] then
                    local k = 0
                    for _, q in ipairs(b.topo:neighbours(p.r, p.c)) do
                        if b.mines[q.r][q.c] then k = k + 1 end
                    end
                    assert.are.equal(k, b.counts[p.r][p.c])
                end
            end
        end
        assert.are.equal(6, #Board:new{ variant = "hex", preset = "beginner" }:neighbours(5, 5))
        assert.are.equal(8, #Board:new{ variant = "square_wrap" }:neighbours(1, 1))
    end)

    it("shaped boards scale the mines to the cells they keep", function()
        local full = Board:new{ preset = "expert" }
        for _, id in ipairs({ "cross", "ring", "diamond", "hexagon" }) do
            local b = Board:new{ preset = "expert", variant = id }
            local density = b.mine_count / b.topo:count()
            assert.is_true(math.abs(density - full.mine_count / (full.rows * full.cols)) < 0.01, id)
        end
        local hb = Board:new{ preset = "beginner", variant = "hex_wrap" }
        assert.are.equal(0, hb.rows % 2)
    end)

    it("playing every safe cell wins; holes do not block the win", function()
        local b = started("ring", "beginner", 4)
        for _, p in ipairs(b.topo:cells()) do
            if not b.mines[p.r][p.c] then b:reveal(p.r, p.c) end
        end
        assert.is_true(b.win)
    end)

    it("saves and loads the variant; a save from before the variants is classic", function()
        local b = started("hexagon", "intermediate", 7)
        local b2 = Board:new()
        assert.is_true(b2:load(b:serialize()))
        assert.are.equal("hexagon", b2.variant)
        assert.are.equal(b.rows, b2.rows)
        assert.is_false(b2:hasCell(1, 1))
        assert.are.same(b.state, b2.state)

        local old = started("square", "beginner", 1):serialize()
        old.variant = nil
        local b3 = Board:new{ variant = "hex" }
        assert.is_true(b3:load(old))
        assert.are.equal("square", b3.variant)
        assert.are.equal(8, #b3:neighbours(5, 5))
    end)

    it("the same seed deals the same variant board", function()
        local a = started("hex_wrap", "expert", 9)
        local b = started("hex_wrap", "expert", 9)
        assert.are.same(flat(a), flat(b))
    end)
end)
