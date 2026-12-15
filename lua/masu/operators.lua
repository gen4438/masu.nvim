-- Vim's grammar ({operator}{motion}) on a sheet, where a cell is a word and a row is a line.
--
-- MOTIONS and OBJECTS are the single source of truth: every motion works both as a cursor movement
-- and after every operator. Operators go through Vim's own operator-pending mode (g@), so counts,
-- registers, <Esc> and native motions such as "/" behave as usual.
local state_mod = require("masu.state")

local M = {}

---@class masu.Range
---@field rows boolean whole rows ("linewise")
---@field fill boolean|nil `c` enters the same text in every cell
---@field r1 number
---@field c1 number
---@field r2 number
---@field c2 number

---@param st MasuState
---@param a number
---@param b number
---@return masu.Range
local function row_range(st, a, b)
  local first, last = math.min(a, b), math.max(a, b)
  return { rows = true, r1 = math.max(1, first), c1 = 1, r2 = math.min(st.nrows, last), c2 = st.ncols }
end

--- Cells of the cursor row, clamped to the table. nil when empty.
---@return masu.Range|nil
local function cell_range(st, c1, c2)
  c1, c2 = math.max(1, c1), math.min(st.ncols, c2)
  if c1 > c2 then
    return nil
  end
  return { rows = false, r1 = st.cursor.r, c1 = c1, r2 = st.cursor.r, c2 = c2 }
end

--- Cell `n` steps away in reading order.
local function step(st, n)
  local idx = (st.cursor.r - 1) * st.ncols + st.cursor.c - 1 + n
  idx = math.max(0, math.min(st.nrows * st.ncols - 1, idx))
  return math.floor(idx / st.ncols) + 1, idx % st.ncols + 1
end

M.step = step

-- WORDs: runs of non-empty cells, separated by empty cells or the end of the row

local function filled(st, r, c)
  return c >= 1 and c <= st.ncols and (st.cells[r][c].rendered or "") ~= ""
end
local function is_word_start(st, r, c)
  return filled(st, r, c) and not filled(st, r, c - 1)
end
local function is_word_end(st, r, c)
  return filled(st, r, c) and not filled(st, r, c + 1)
end

--- The `n`th cell matching `pred` after (dir = 1) or before (dir = -1) the cursor, in reading order.
--- Without enough matches: the last / first cell, and found = false.
---@return number r
---@return number c
---@return boolean found
local function seek(st, n, dir, pred)
  local idx = (st.cursor.r - 1) * st.ncols + st.cursor.c - 1 + dir
  while idx >= 0 and idx < st.nrows * st.ncols do
    local r, c = math.floor(idx / st.ncols) + 1, idx % st.ncols + 1
    if pred(st, r, c) then
      n = n - 1
      if n == 0 then
        return r, c, true
      end
    end
    idx = idx + dir
  end
  if dir > 0 then
    return st.nrows, st.ncols, false
  end
  return 1, 1, false
end

local function row_filled(st, r)
  for c = 1, st.ncols do
    if filled(st, r, c) then
      return true
    end
  end
  return false
end

--- Run of equal `is_filled(i)` values around `pos` (1..max); a count adds the following runs.
--- With `around`, filled runs include the empty ones after them, or before them when there are none after.
---@return number first
---@return number last
local function run_around(is_filled, pos, max, count, around)
  local function edge(i, dir)
    local kind = is_filled(i)
    while i + dir >= 1 and i + dir <= max and is_filled(i + dir) == kind do
      i = i + dir
    end
    return i
  end
  local first, last = edge(pos, -1), edge(pos, 1)
  for _ = 2, around and 2 * count or count do
    if last < max then
      last = edge(last + 1, 1)
    end
  end
  if around and is_filled(pos) and is_filled(last) and first > 1 then
    first = edge(first - 1, -1)
  end
  return first, last
end

-- What an operator covers for each type of motion
local RANGES = {
  -- `n` cells starting at the cursor; like dw in Vim, never continues on the next row
  forward = function(st, n)
    return cell_range(st, st.cursor.c, st.cursor.c + n - 1)
  end,
  -- `n` cells before the cursor
  backward = function(st, n)
    return cell_range(st, st.cursor.c - n, st.cursor.c - 1)
  end,
  -- Up to the end of the `n`th WORD
  word_end = function(st, n)
    local r, c, found = seek(st, n, 1, is_word_end)
    if is_word_end(st, st.cursor.r, st.cursor.c) then
      -- Already on the end of a WORD: cW and the like start counting with this one
      if n == 1 then
        return cell_range(st, st.cursor.c, st.cursor.c)
      end
      r, c, found = seek(st, n - 1, 1, is_word_end)
    end
    return cell_range(st, st.cursor.c, (found and r == st.cursor.r) and c or st.ncols)
  end,
}

--- dW: up to the next WORD, but never past the row. cW on a WORD keeps the gap after it (like cE).
function RANGES.word(st, n, _, _, key)
  if key == "c" and filled(st, st.cursor.r, st.cursor.c) then
    return RANGES.word_end(st, n)
  end
  local r, c, found = seek(st, n, 1, is_word_start)
  return cell_range(st, st.cursor.c, (found and r == st.cursor.r) and c - 1 or st.ncols)
end

--- iW / aW: runs of cells in the row
local function word_object(around)
  return function(st, n)
    return cell_range(st, run_around(function(c)
      return filled(st, st.cursor.r, c)
    end, st.cursor.c, st.ncols, n, around))
  end
end

--- ip / ap: runs of rows, separated by empty rows
local function paragraph_object(around)
  return function(st, n)
    return row_range(st, run_around(function(r)
      return row_filled(st, r)
    end, st.cursor.r, st.nrows, n, around))
  end
end

--- keys, desc, to(st, count, has_count) -> r, c (cursor target), range(st, count, r, c, operator) -> masu.Range|nil
M.MOTIONS = {
  { keys = { "h", "<Left>" }, desc = "Left", range = RANGES.backward,
    to = function(st, n) return st.cursor.r, st.cursor.c - n end },
  { keys = { "l", "<Right>" }, desc = "Right", range = RANGES.forward,
    to = function(st, n) return st.cursor.r, st.cursor.c + n end },
  { keys = { "j", "<Down>", "<CR>" }, desc = "Down", to = function(st, n) return st.cursor.r + n, st.cursor.c end,
    range = function(st, n)
      return st.cursor.r < st.nrows and row_range(st, st.cursor.r, st.cursor.r + n) or nil
    end },
  { keys = { "k", "<Up>" }, desc = "Up", to = function(st, n) return st.cursor.r - n, st.cursor.c end,
    range = function(st, n)
      return st.cursor.r > 1 and row_range(st, st.cursor.r, st.cursor.r - n) or nil
    end },
  { keys = { "w", "e", "<Tab>" }, desc = "Next cell (continues on the next row)", range = RANGES.forward,
    to = function(st, n) return step(st, n) end },
  { keys = { "b", "<S-Tab>" }, desc = "Previous cell (continues on the previous row)", range = RANGES.backward,
    to = function(st, n) return step(st, -n) end },
  { keys = { "W" }, desc = "Next run of non-empty cells", range = RANGES.word,
    to = function(st, n) return seek(st, n, 1, is_word_start) end },
  { keys = { "E" }, desc = "End of the run of non-empty cells",
    to = function(st, n) return seek(st, n, 1, is_word_end) end,
    range = function(st, _, r, c)
      return cell_range(st, st.cursor.c, r == st.cursor.r and c or st.ncols)
    end },
  { keys = { "B" }, desc = "Start of the run of non-empty cells",
    to = function(st, n) return seek(st, n, -1, is_word_start) end,
    range = function(st, _, r, c)
      return cell_range(st, r == st.cursor.r and c or 1, st.cursor.c - 1)
    end },
  { keys = { "0", "^" }, desc = "First column", to = function(st) return st.cursor.r, 1 end,
    range = function(st) return cell_range(st, 1, st.cursor.c - 1) end },
  { keys = { "$" }, desc = "Last column", to = function(st) return st.cursor.r, st.ncols end,
    range = function(st) return cell_range(st, st.cursor.c, st.ncols) end },
  { keys = { "gg" }, desc = "First row ({count}gg: row {count})", to = function(st, n) return n, st.cursor.c end,
    range = function(st, _, r) return row_range(st, st.cursor.r, r) end },
  { keys = { "G" }, desc = "Last row ({count}G: row {count})",
    to = function(st, n, has_count) return has_count and n or st.nrows, st.cursor.c end,
    range = function(st, _, r) return row_range(st, st.cursor.r, r) end },
}

--- Text objects, for operators (diw) and selections (viw)
M.OBJECTS = {
  { keys = { "iw", "aw" }, range = RANGES.forward },
  { keys = { "iW" }, range = word_object(false) },
  { keys = { "aW" }, range = word_object(true) },
  { keys = { "ip" }, range = paragraph_object(false) },
  { keys = { "ap" }, range = paragraph_object(true) },
}

--- Select a text object. `prefix` ("i" or "a") was typed in selection mode: read the rest of it.
---@param s MasuSession
---@param prefix string
function M.select_object(s, prefix)
  local n = vim.v.count1
  local lhs = prefix .. vim.fn.getcharstr()
  for _, o in ipairs(M.OBJECTS) do
    if vim.tbl_contains(o.keys, lhs) then
      local st = s.state
      local range = o.range(st, n)
      st.selection_mode = range.rows and "row" or "cell"
      st.anchor = { r = range.r1, c = range.c1 }
      st.cursor = { r = range.r2, c = range.rows and st.cursor.c or range.c2 }
      s:render()
      return
    end
  end
end

--- {operator}{operator}: whole rows
local function current_rows(st, n)
  return row_range(st, st.cursor.r, st.cursor.r + n - 1)
end

--- Formats are adjusted step by step, so a selection stays for the next key.
local function finish_format(s, range)
  if s.state.selection_mode == "none" then
    s:finish_range(range)
  else
    s:render()
  end
end
local function decimals(sign)
  return function(s, range, _, count)
    s:adjust_decimals(sign * count, range)
    finish_format(s, range)
  end
end
local function increment(sign, progressive)
  return function(s, range, _, count)
    s:increment(sign * count, range, progressive)
  end
end

--- run(session, range, register, count): `count` is the amount, given before the key in a selection.
--- keeps_selection: changes the format only; the selection stays, and `.` applies to it
--- immediate: does not wait for a motion, acts on the cell (or the selection)
M.OPERATORS = {
  [">"] = { desc = "More decimals", keeps_selection = true, run = decimals(1) },
  ["<lt>"] = { desc = "Fewer decimals", keeps_selection = true, run = decimals(-1) },
  ["g="] = { desc = "Align decimals", row_key = "=", keeps_selection = true, run = function(s, range)
    s:align_decimals(range)
    finish_format(s, range)
  end },
  ["<C-a>"] = { desc = "Increase the number", immediate = true, run = increment(1) },
  ["<C-x>"] = { desc = "Decrease the number", immediate = true, run = increment(-1) },
  ["g<C-a>"] = { desc = "Increase by 1, 2, 3, ... over the selection", immediate = true, run = increment(1, true) },
  ["g<C-x>"] = { desc = "Decrease by 1, 2, 3, ... over the selection", immediate = true, run = increment(-1, true) },
  y = { desc = "Copy", run = function(s, range, register) s:yank_range(range, register) end },
  gy = { desc = "Copy the reference (C2:C4)", row_key = "y",
    run = function(s, range, register) s:yank_reference(range, register) end },
  d = { desc = "Delete", run = function(s, range, register) s:delete_range(range, register) end },
  gd = { desc = "Delete and close the gap", row_key = "d",
    run = function(s, range, register) s:delete_range(range, register, true) end },
  c = { desc = "Change", run = function(s, range, register) s:change_range(range, register) end },
}

--- Shorthands, defined exactly as in Vim
M.ALIASES = {
  x = { "d", RANGES.forward, "Delete cell" },
  X = { "d", RANGES.backward, "Delete cell before the cursor" },
  D = { "d", RANGES.forward, "Delete to the last column", to_end = true },
  C = { "c", RANGES.forward, "Change to the last column", to_end = true },
  Y = { "y", RANGES.forward, "Copy to the last column", to_end = true },
  S = { "c", current_rows, "Change row" },
}

--- The selection as a range.
---@return masu.Range
function M.selection_range(st)
  local r1, c1, r2, c2 = state_mod.get_selection_bounds(st)
  local rows = st.selection_mode == "row"
  return {
    rows = rows,
    cols = st.selection_mode == "col_all",
    fill = not rows and (r1 ~= r2 or c1 ~= c2), -- `c` enters the same text in every cell, like a blockwise selection
    r1 = r1,
    c1 = c1,
    r2 = r2,
    c2 = c2,
  }
end

--- Range covered by a native motion, from the '[ and '] marks.
---@return masu.Range|nil
local function native_range(s, kind)
  local st = s.state
  local from, to = vim.api.nvim_buf_get_mark(s.buf, "["), vim.api.nvim_buf_get_mark(s.buf, "]")
  if kind == "line" then
    local first, last
    for r = 1, st.nrows do
      local span = s.cell_spans[r][1]
      if span.last_line + 1 >= from[1] and span.line + 1 <= to[1] then
        first, last = first or r, r
      end
    end
    return first and row_range(st, first, last) or nil
  end
  if from[1] ~= to[1] then
    vim.notify("masu: this motion leaves the row; use a selection (v / V) instead", vim.log.levels.WARN)
    return nil
  end
  local function start_col(c)
    return s.part_at(s.cell_spans[st.cursor.r][c], to[1] - 1).start_col
  end
  local function cell_at(col)
    local c = 1
    for i = 1, st.ncols do
      if start_col(i) <= col then
        c = i
      end
    end
    return c
  end
  local first, last = cell_at(from[2]), cell_at(to[2])
  -- An exclusive motion (/, t) into a right-aligned cell covers only its padding: not part of the range
  if last > first then
    local line = vim.api.nvim_buf_get_lines(s.buf, to[1] - 1, to[1], false)[1]
    if not line:sub(start_col(last) + 1, to[2] + 1):find("%S") then
      last = last - 1
    end
  end
  return cell_range(st, first, last)
end

--- Run an operator and remember it for `.`.
---@param s MasuSession
---@param key string
---@param range masu.Range|nil
---@param register string
---@param again (fun(st: MasuState): masu.Range|nil)|nil recompute the range at another cursor position
---@param count number|nil
function M.run(s, key, range, register, again, count)
  count = count or 1
  if not range then
    return
  end
  if key ~= "y" and key ~= "gy" then
    local h, w = range.r2 - range.r1, range.c2 - range.c1
    again = again
      or function(st)
        if range.rows then
          return row_range(st, st.cursor.r, st.cursor.r + h)
        end
        local r = cell_range(st, st.cursor.c, st.cursor.c + w)
        r.r2 = math.min(st.nrows, st.cursor.r + h)
        return r
      end
    local keep = M.OPERATORS[key].keeps_selection
    s:set_repeat(function(value)
      local selecting = keep and s.state.selection_mode ~= "none"
      local target = selecting and M.selection_range(s.state) or again(s.state)
      if target and key == "c" then
        s:change_range(target, register, value)
      elseif target then
        M.OPERATORS[key].run(s, target, register, count)
      end
    end)
  end
  M.OPERATORS[key].run(s, range, register, count)
end

local sessions = {} ---@type table<number, MasuSession>

--- 'operatorfunc' target.
---@param kind "line"|"char"|"block"
function M.operatorfunc(kind)
  local s = sessions[vim.api.nvim_get_current_buf()]
  local op = s and s.pending_op
  if not op then
    return
  end
  s.pending_op = nil
  if op.resolved then
    M.run(s, op.key, op.range, op.register, op.again)
  else
    M.run(s, op.key, native_range(s, kind), op.register)
  end
end

--- Run the pending operator on the selection.
function M.run_on_selection()
  local s = sessions[vim.api.nvim_get_current_buf()]
  local op = s.pending_op
  s.pending_op = nil
  M.run(s, op.key, M.selection_range(s.state), op.register, nil, op.count)
end

--- Define all movement / operator keymaps of a session.
---@param s MasuSession
---@param map fun(lhs: string, fn: function, desc: string)
function M.setup(s, map)
  sessions[s.buf] = s
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = s.buf,
    callback = function(ev)
      sessions[ev.buf] = nil
    end,
  })

  --- Operator-pending mapping: only decides the range, operatorfunc() then does the work.
  local function omap(lhs, resolve)
    vim.keymap.set("o", lhs, function()
      local op = s.pending_op
      if op then
        local n, has_count = vim.v.count1, vim.v.count > 0
        op.resolved = true
        op.again = function(st)
          return resolve(st, n, has_count, op.key)
        end
        op.range = op.again(s.state)
      end
    end, { buffer = s.buf, nowait = true })
  end

  for _, m in ipairs(M.MOTIONS) do
    for _, lhs in ipairs(m.keys) do
      map(lhs, function()
        s:jump(m.to(s.state, vim.v.count1, vim.v.count > 0))
      end, m.desc)
      omap(lhs, function(st, n, has_count, operator)
        local r, c = m.to(st, n, has_count)
        return m.range(st, n, r, c, operator)
      end)
    end
  end
  for _, o in ipairs(M.OBJECTS) do
    for _, lhs in ipairs(o.keys) do
      omap(lhs, o.range)
    end
  end

  local function map_immediate(key, op)
    map(key, function()
      local selecting = s.state.selection_mode ~= "none"
      local range = selecting and M.selection_range(s.state) or RANGES.forward(s.state, 1)
      M.run(s, key, range, vim.v.register, nil, vim.v.count1)
    end, op.desc)
  end

  local function map_operator(key, op)
    local shown = key:gsub("<lt>", "<")
    s.keys[#s.keys + 1] = {
      shown .. "{motion}",
      string.format("%s (%sw: cell, %s%s: row, or the selection)", op.desc, shown, shown, op.row_key or shown),
    }
    vim.keymap.set("n", key, function()
      local register = vim.v.register
      if s.state.selection_mode ~= "none" then
        -- <Cmd> instead of vim.schedule(): scheduled work may wait for the next key press
        s.pending_op = { key = key, register = register, count = vim.v.count1 }
        return "<Cmd>lua require('masu.operators').run_on_selection()<CR>"
      end
      s.pending_op = { key = key, register = register }
      vim.go.operatorfunc = "v:lua.require'masu.operators'.operatorfunc"
      return "g@"
    end, { buffer = s.buf, expr = true, nowait = true, desc = "masu: " .. op.desc })
    local row_key = op.row_key or key
    omap(row_key, function(st, n, _, pending)
      return (M.OPERATORS[pending].row_key or pending) == row_key and current_rows(st, n) or nil
    end)
  end

  for key, op in vim.spairs(M.OPERATORS) do
    (op.immediate and map_immediate or map_operator)(key, op)
  end

  for lhs, alias in vim.spairs(M.ALIASES) do
    map(lhs, function()
      local n = alias.to_end and math.huge or vim.v.count1
      local function again(st)
        return alias[2](st, n)
      end
      if s.state.selection_mode ~= "none" then
        M.run(s, alias[1], M.selection_range(s.state), vim.v.register)
      else
        M.run(s, alias[1], again(s.state), vim.v.register, again)
      end
    end, alias[3])
  end
end

return M
