-- Daily Challenge: today's board is the same for everyone (DailySeed), a
-- different one tomorrow, never needs a guess (the generator's own
-- no-trial solver clears it from its open area), comes back as it was left
-- once started, and its solve is reported to the Dashboard as a Daily
-- Challenge; a hint keeps it out of the records.
local DIR = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"
local H = dofile(DIR .. "test_screen_harness.lua")

describe("Minesweeper Daily Challenge", function()
    local Board, MineGen

    setup(function()
        H.setup(DIR)
        Board = require("board")
        MineGen = dofile(DIR .. "mine_gen.lua")
    end)
    teardown(function() H.teardown() end)
    before_each(function() H.stats_rows = {} end)

    local DAY = 2026343

    local function flat(b)
        local m = {}
        for r = 1, b.rows do
            for c = 1, b.cols do m[(r - 1) * b.cols + c] = b.mines[r][c] end
        end
        return m
    end

    local function opened(b)
        local o = {}
        for r = 1, b.rows do
            for c = 1, b.cols do o[#o + 1] = b.state[r][c] end
        end
        return table.concat(o)
    end

    -- Plays the board out the way the hint would: every safe cell opened.
    local function clear(s)
        local b = s.board
        for r = 1, b.rows do
            for c = 1, b.cols do
                if not b.mines[r][c] and b.state[r][c] == Board.STATE_HIDDEN then
                    s:_doReveal(r, c)
                end
            end
        end
    end

    it("deals the same board all day, a different one the next day", function()
        local a, b, c
        H.onDay(DAY, function() a = H.screen("minesweeper"); a:onDailyGame() end)
        H.onDay(DAY, function() b = H.screen("minesweeper"); b:onDailyGame() end)
        H.onDay(DAY + 1, function() c = H.screen("minesweeper"); c:onDailyGame() end)
        assert.are.same(flat(a.board), flat(b.board))
        assert.are.same(a.board.daily_start, b.board.daily_start)
        assert.are.equal(opened(a.board), opened(b.board))
        assert.are_not.same(flat(a.board), flat(c.board))
        assert.are.equal(DAY, a.board.daily)
    end)

    it("is the Intermediate square whatever the player's own choice, which it keeps", function()
        H.onDay(DAY, function()
            local s, _, store = H.screen("minesweeper")
            store.preset, store.variant = "expert", "hex"
            s:onDailyGame()
            assert.are.equal(16, s.board.rows)
            assert.are.equal(16, s.board.cols)
            assert.are.equal(40, s.board.mine_count)
            assert.are.equal("square", s.board.variant)
            s:onNewGame()
            assert.are.equal("expert", s.board.preset)
            assert.are.equal("hex", s.board.variant)
            assert.is_nil(s.board.daily)
        end)
    end)

    it("needs no guess, from its open area, on 60 days (the generator's own check)", function()
        local cfg = Board.PRESETS.intermediate
        local DailySeed = require("daily_seed")
        for d = 0, 59 do
            local day = 2026001 + d
            H.onDay(day, function()
                local b = Board:new{ preset = "intermediate" }
                DailySeed.run("minesweeper", function() b:startDaily(day) end)
                local r, c = b.daily_start[1], b.daily_start[2]
                assert.is_false(b.mines[r][c])
                assert.are.equal(cfg.mines, b.mine_count)
                local ok = MineGen.isNoGuess(cfg.rows, cfg.cols, cfg.mines, flat(b), r, c)
                assert.is_true(ok, "day " .. day)
                -- the first area is open, nothing else is
                assert.are.equal(Board.STATE_REVEALED, b.state[r][c])
                assert.is_false(b.game_over)
                assert.is_false(b.win)
            end)
        end
    end)

    it("starts its clock with the player's first move, not on opening", function()
        H.onDay(DAY, function()
            local s = H.screen("minesweeper")
            s:onDailyGame()
            assert.is_false(s.board.timer:isRunning())
            s:_doFlag(1, 1)
            assert.is_true(s.board.timer:isRunning())
        end)
    end)

    it("comes back as it was left after another game, and is not dealt again", function()
        H.onDay(DAY, function()
            local s = H.screen("minesweeper")
            s:onDailyGame()
            local b = s.board
            -- flag one mine, as a player would
            local fr, fc
            for r = 1, b.rows do
                for c = 1, b.cols do
                    if not fr and b.mines[r][c] and b.state[r][c] == Board.STATE_HIDDEN then fr, fc = r, c end
                end
            end
            s:_doFlag(fr, fc)
            local before = opened(s.board)
            s:onNewGame()
            assert.is_nil(s.board.daily)
            s:onDailyGame()
            assert.are.equal(DAY, s.board.daily)
            assert.are.equal(before, opened(s.board))
            assert.are.equal(Board.STATE_FLAGGED, s.board.state[fr][fc])
            -- chosen again while on screen: it stays
            local same = s.board
            s:onDailyGame()
            assert.are.equal(same, s.board)
        end)
    end)

    it("reopens on today's board after the game is closed", function()
        H.onDay(DAY, function()
            local s, p, store = H.screen("minesweeper")
            s:onDailyGame()
            local before = flat(s.board)
            local s2 = H.screen("minesweeper", p, store)
            assert.are.equal(DAY, s2.board.daily)
            assert.are.same(before, flat(s2.board))
        end)
    end)

    it("reports a daily solved as the Daily Challenge, once", function()
        H.onDay(DAY, function()
            local s, _, store = H.screen("minesweeper")
            s:onDailyGame()
            clear(s)
            assert.is_true(s.board.win)
            local PuzzleStats = require("puzzle_stats")
            assert.are.equal(1, store.puzzle_records.daily)
            assert.are.equal(PuzzleStats.dayOfSeed(DAY), H.stats_rows.minesweeper.daily_day)
            assert.is_truthy(s:solveRecord().daily)
            -- put aside and resumed: not counted twice
            s:onNewGame()
            s:onDailyGame()
            s:updateStatus()
            assert.are.equal(1, store.puzzle_records.solved)
        end)
    end)

    it("does not count a daily finished with a hint, even after it was put aside", function()
        H.onDay(DAY, function()
            local s, _, store = H.screen("minesweeper")
            s:onDailyGame()
            s:onHint()
            s:onHint()          -- second tap: the hinted cell is played
            assert.are.equal(1, s.board:getHintsUsed())
            s:onNewGame()
            s:onDailyGame()     -- resumed
            clear(s)
            assert.is_true(s.board.win)
            assert.is_nil(store.puzzle_records)
            assert.is_nil(H.stats_rows.minesweeper)
        end)
    end)

    it("an ordinary game is not a daily", function()
        local s = H.screen("minesweeper")
        s:onNewGame()
        s:_doReveal(5, 5)
        clear(s)
        assert.is_false(s:solveRecord().daily)
    end)
end)
