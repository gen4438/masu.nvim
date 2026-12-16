local parser = require("masu.parser")

local M = {}

---@class MasuCell
---@field raw string            -- Original raw value (e.g. "1234.567")
---@field formula string|nil    -- Formula string (e.g. "=SUM(B2:B5)"), nil if not a formula
---@field decimals number|nil   -- Decimal places to display (nil keeps raw precision)
---@field comma boolean         -- 3-digit comma separator (default: false)
---@field percent boolean       -- Percent display (default: false, multiplies by 100 + "%")
---@field rendered string       -- Last rendered/written display string

---@class MasuState
---@field src_buf number
---@field src_win number
---@field format "markdown"|"tsv"|"csv"|"space"
---@field output_format "markdown"|"tsv"|"csv"|"space"
---@field start_line number     -- 1-indexed inclusive
---@field end_line number       -- 1-indexed inclusive
---@field is_full_buffer boolean
---@field alignments string[]
---@field has_separator boolean
---@field indent string
---@field space_aligned boolean
---@field cells MasuCell[][]
---@field nrows number
---@field ncols number
---@field cursor { r: number, c: number }
---@field anchor { r: number, c: number }
---@field selection_mode "none"|"cell"|"row"|"col_all"
---@field modified boolean
---@field new { line: string, col: number }|nil Not in the source buffer yet: the cursor line and where to insert in it

-- Formulas and formats kept in memory for tables saved without a metadata comment, by source bufnr.
-- An extmark follows each table when lines are added or removed above it; `line` is used when the
-- mark is gone (:e clears them).
---@type table<number, { id: number, line: number, meta: table<string, table> }[]>
local tsv_cache = {}
local ns = vim.api.nvim_create_namespace("masu_cache")
local last_mark_id = 0
local autocmd_registered = false

local function ensure_wipeout_autocmd()
  if autocmd_registered then
    return
  end
  autocmd_registered = true
  local group = vim.api.nvim_create_augroup("MasuTsvCache", { clear = true })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(ev)
      tsv_cache[ev.buf] = nil
    end,
  })
end

local function entry_line(bufnr, entry)
  local pos = vim.api.nvim_buf_get_extmark_by_id(bufnr, ns, entry.id, {})
  return pos[1] and pos[1] + 1 or entry.line
end

--- Retrieve the cached metadata of the table starting at a line.
---@param bufnr number
---@param start_line number
---@return table|nil
function M.get_tsv_cache(bufnr, start_line)
  for _, entry in ipairs(tsv_cache[bufnr] or {}) do
    if entry_line(bufnr, entry) == start_line then
      return entry.meta
    end
  end
end

--- Forget the cached metadata of tables starting within a range of lines.
---@param bufnr number
---@param first number
---@param last number
function M.drop_tsv_cache(bufnr, first, last)
  local kept = {}
  for _, entry in ipairs(tsv_cache[bufnr] or {}) do
    local line = entry_line(bufnr, entry)
    if line >= first and line <= last then
      vim.api.nvim_buf_del_extmark(bufnr, ns, entry.id)
    else
      kept[#kept + 1] = entry
    end
  end
  tsv_cache[bufnr] = kept[1] and kept or nil
end

--- Keep metadata in memory for the table that is now at a line, until the buffer is wiped out.
---@param bufnr number
---@param start_line number
---@param meta table
function M.set_tsv_cache(bufnr, start_line, meta)
  if next(meta) == nil then
    return
  end
  ensure_wipeout_autocmd()
  last_mark_id = last_mark_id + 1
  local text = vim.api.nvim_buf_get_lines(bufnr, start_line - 1, start_line, false)[1]
  -- After the first character, so that a line inserted right above moves the mark
  vim.api.nvim_buf_set_extmark(bufnr, ns, start_line - 1, math.min(1, #text), {
    id = last_mark_id,
    right_gravity = false,
  })
  tsv_cache[bufnr] = tsv_cache[bufnr] or {}
  table.insert(tsv_cache[bufnr], { id = last_mark_id, line = start_line, meta = vim.deepcopy(meta) })
end

--- Clear TSV cache for a specific buffer (or all buffers if bufnr is nil).
---@param bufnr number|nil
function M.clear_tsv_cache(bufnr)
  if bufnr == nil then
    tsv_cache = {}
  else
    tsv_cache[bufnr] = nil
  end
end

--- Inspect raw TSV cache table (primarily for debugging/testing).
---@param bufnr number
---@return table|nil
function M.inspect_tsv_cache(bufnr)
  return tsv_cache[bufnr]
end

--- Create a new MasuCell from buffer text and optional metadata entry with integrity check.
---@param buf_str string
---@param meta_entry table|nil
---@return MasuCell
function M.new_cell(buf_str, meta_entry)
  local str = buf_str or ""
  -- Integrity check (spec 4.3): restore metadata only if rendered matches current buffer text
  if type(meta_entry) == "table" and meta_entry.rendered == str then
    local formula = type(meta_entry.formula) == "string" and meta_entry.formula or nil
    local decimals = type(meta_entry.decimals) == "number" and meta_entry.decimals or nil
    local comma = meta_entry.comma == true
    local percent = meta_entry.percent == true
    local raw = type(meta_entry.raw) == "string" and meta_entry.raw or str
    return {
      raw = raw,
      formula = formula,
      decimals = decimals,
      comma = comma,
      percent = percent,
      rendered = str,
    }
  end

  return {
    raw = str,
    formula = nil,
    decimals = nil,
    comma = false,
    percent = false,
    rendered = str,
  }
end

--- Create a MasuState from a parser detection result.
---@param src_buf number
---@param src_win number
---@param detection table
---@param opts table|nil { is_full_buffer?: boolean, output_format?: "markdown"|"tsv"|"csv"|"space"|nil }
---@return MasuState
function M.from_detection(src_buf, src_win, detection, opts)
  opts = opts or {}
  local parsed = detection.parsed
  local is_full_buffer = opts.is_full_buffer == true

  local metadata = parsed.metadata or M.get_tsv_cache(src_buf, detection.start_line)

  local cells = {}
  local nrows = #parsed.rows
  local ncols = nrows > 0 and #parsed.rows[1] or 1

  for r = 1, nrows do
    cells[r] = {}
    for c = 1, ncols do
      local ref = parser.cell_ref(r, c)
      local meta_entry = metadata and metadata[ref] or nil
      cells[r][c] = M.new_cell(parsed.rows[r][c] or "", meta_entry)
    end
  end

  return {
    src_buf = src_buf,
    src_win = src_win,
    format = detection.format,
    output_format = opts.output_format or detection.format,
    start_line = detection.start_line,
    end_line = detection.end_line,
    is_full_buffer = is_full_buffer,
    alignments = vim.deepcopy(parsed.alignments),
    has_separator = parsed.has_separator,
    indent = parsed.indent or "",
    space_aligned = parsed.space_aligned == true,
    cells = cells,
    nrows = nrows,
    ncols = ncols,
    cursor = { r = 1, c = 1 },
    anchor = { r = 1, c = 1 },
    selection_mode = "none",
    -- A pending format conversion is something to save (:x and ZZ only write modified buffers)
    modified = opts.output_format ~= nil and opts.output_format ~= detection.format,
  }
end

--- Build metadata dictionary for cells that carry formulas, formatting, or hidden raw precision.
---@param state MasuState
---@return table
function M.export_metadata(state)
  local meta = {}
  for r = 1, state.nrows do
    for c = 1, state.ncols do
      local cell = state.cells[r][c]
      local has_meta = (cell.formula ~= nil)
        or (cell.decimals ~= nil)
        or cell.comma
        or cell.percent
        or (cell.raw ~= cell.rendered)
      if has_meta then
        local ref = parser.cell_ref(r, c)
        local entry = {
          rendered = cell.rendered,
        }
        if cell.formula ~= nil then
          entry.formula = cell.formula
        elseif cell.raw ~= cell.rendered then
          entry.raw = cell.raw
        end
        if cell.decimals ~= nil then
          entry.decimals = cell.decimals
        end
        if cell.comma then
          entry.comma = true
        end
        if cell.percent then
          entry.percent = true
        end
        meta[ref] = entry
      end
    end
  end
  return meta
end

--- Return 2D array of rendered cell strings.
---@param state MasuState
---@return string[][]
function M.get_rendered_rows(state)
  local rows = {}
  for r = 1, state.nrows do
    rows[r] = {}
    for c = 1, state.ncols do
      rows[r][c] = state.cells[r][c].rendered or ""
    end
  end
  return rows
end

--- Compute normalized rectangular selection bounds (r1 <= r2, c1 <= c2).
---@param state MasuState
---@return number r1, number c1, number r2, number c2
function M.get_selection_bounds(state)
  local mode = state.selection_mode
  local cr, cc = state.cursor.r, state.cursor.c
  local ar, ac = state.anchor.r, state.anchor.c

  if mode == "none" then
    return cr, cc, cr, cc
  elseif mode == "cell" then
    return math.min(ar, cr), math.min(ac, cc), math.max(ar, cr), math.max(ac, cc)
  elseif mode == "row" then
    return math.min(ar, cr), 1, math.max(ar, cr), state.ncols
  elseif mode == "col_all" then
    return 1, math.min(ac, cc), state.nrows, math.max(ac, cc)
  end

  return cr, cc, cr, cc
end

--- Clamp cursor and anchor within table bounds.
---@param state MasuState
function M.clamp_cursor(state)
  state.cursor.r = math.max(1, math.min(state.cursor.r, state.nrows))
  state.cursor.c = math.max(1, math.min(state.cursor.c, state.ncols))
  state.anchor.r = math.max(1, math.min(state.anchor.r, state.nrows))
  state.anchor.c = math.max(1, math.min(state.anchor.c, state.ncols))
end

--- Shift row references inside a formula string when a row is inserted (delta = +1) or deleted (delta = -1).
---@param formula string
---@param at_row number
---@param delta number (+1 for insert at at_row, -1 for delete at at_row)
---@return string
function M.shift_formula_rows(formula, at_row, delta)
  if type(formula) ~= "string" or formula:sub(1, 1) ~= "=" then
    return formula
  end

  local body = formula:sub(2)
  local out = {}
  local i = 1
  local len = #body

  while i <= len do
    -- Range reference: e.g. B2:D5
    local col1, row1_s, col2, row2_s = body:match("^(%$?[A-Za-z]+%$?)(%d+):(%$?[A-Za-z]+%$?)(%d+)", i)
    if col1 then
      local r1 = tonumber(row1_s)
      local r2 = tonumber(row2_s)
      if delta > 0 then
        if r1 >= at_row then
          r1 = r1 + delta
        end
        if r2 >= at_row then
          r2 = r2 + delta
        end
      elseif delta < 0 then
        local lo = math.min(r1, r2)
        local hi = math.max(r1, r2)
        if lo == at_row and hi == at_row then
          -- Entire 1-row range was deleted; keep valid row bound
          r1 = math.max(1, at_row - 1)
          r2 = r1
        else
          if r1 > at_row then
            r1 = r1 + delta
          end
          if r2 >= at_row then
            r2 = math.max(1, r2 + delta)
          end
        end
      end
      out[#out + 1] = string.format("%s%d:%s%d", col1, r1, col2, r2)
      i = i + #col1 + #row1_s + 1 + #col2 + #row2_s
    else
      -- Identifier (could be function call or cell ref)
      local ident = body:match("^([A-Za-z_$][A-Za-z0-9_$]*)", i)
      if ident then
        local next_idx = i + #ident
        local next_non_ws = body:match("^%s*(.)", next_idx)
        local col_part, row_part = ident:match("^(%$?[A-Za-z]+%$?)(%d+)$")
        if next_non_ws ~= "(" and col_part and row_part then
          local r = tonumber(row_part)
          if delta > 0 and r >= at_row then
            r = r + delta
          elseif delta < 0 and r > at_row then
            r = r + delta
          end
          out[#out + 1] = col_part .. tostring(r)
        else
          out[#out + 1] = ident
        end
        i = next_idx
      else
        out[#out + 1] = body:sub(i, i)
        i = i + 1
      end
    end
  end

  return "=" .. table.concat(out)
end

---@class masu.Ref
---@field abs_c string "$" or ""
---@field c number
---@field abs_r string "$" or ""
---@field r number

local function ref_string(ref)
  if ref.r < 1 or ref.c < 1 then
    return "#REF!"
  end
  return ref.abs_c .. parser.col_to_letters(ref.c) .. ref.abs_r .. ref.r
end

--- Rewrite the references in a formula. `fn(first, last)` gets a range, or a single cell as both
--- arguments, and changes them in place; returning false makes the reference "#REF!" (an error).
---@param formula string
---@param fn fun(first: masu.Ref, last: masu.Ref): boolean|nil
---@return string
local function map_refs(formula, fn)
  local function parse(i)
    local abs_c, col, abs_r, row = formula:match("^(%$?)([A-Za-z]+)(%$?)(%d+)%f[^%w_$]", i)
    if col then
      return { abs_c = abs_c, c = parser.letters_to_col(col), abs_r = abs_r, r = tonumber(row) }, i + #abs_c + #col + #abs_r + #row
    end
  end

  local out = {}
  local i = 1
  while i <= #formula do
    local first, after = parse(i)
    if first and not formula:match("^%s*%(", after) then
      local last, range_end
      if formula:sub(after, after) == ":" then
        last, range_end = parse(after + 1)
      end
      if fn(first, last or first) == false then
        out[#out + 1] = "#REF!"
      else
        out[#out + 1] = ref_string(first) .. (last and ":" .. ref_string(last) or "")
      end
      i = range_end or after
    else
      local tok = formula:match("^%d+%.?%d*[eE][+-]?%d+", i)
        or formula:match("^%d+", i)
        or formula:match("^[A-Za-z_$][A-Za-z0-9_$]*", i)
        or formula:sub(i, i)
      out[#out + 1] = tok
      i = i + #tok
    end
  end
  return table.concat(out)
end

--- Translate all cell references in a formula by (dr, dc), as when copying a cell elsewhere.
--- Parts marked with "$" ($B$2, B$2, $B2) stay fixed.
--- References that would leave the sheet become "#REF!" (evaluates to #ERR).
---@param formula string
---@param dr number
---@param dc number
---@return string
function M.translate_formula(formula, dr, dc)
  local function move(ref)
    ref.r = ref.r + (ref.abs_r == "" and dr or 0)
    ref.c = ref.c + (ref.abs_c == "" and dc or 0)
  end
  return map_refs(formula, function(first, last)
    move(first)
    if last ~= first then
      move(last)
    end
  end)
end

--- Apply `fn` (see map_refs) to every formula of the sheet, for references within rows r1..r2.
local function map_sheet_refs(state, r1, r2, fn)
  for _, row in ipairs(state.cells) do
    for _, cell in ipairs(row) do
      if cell.formula then
        cell.formula = map_refs(cell.formula, function(first, last)
          if math.min(first.r, last.r) >= r1 and math.max(first.r, last.r) <= r2 then
            return fn(first, last)
          end
        end)
      end
    end
  end
end

--- Insert an empty cell at column `c` in rows r1..r2, shifting the cells from there to the right.
--- Uses up an empty cell at the end of the rows, or else adds a column.
---@param state MasuState
---@param r1 number
---@param r2 number
---@param c number may be ncols + 1
---@param whole_column boolean|nil The rows are a complete column: always add one, with its alignment
function M.insert_cells(state, r1, r2, c, whole_column)
  local room = c <= state.ncols and not whole_column
  for r = r1, r2 do
    local last = state.cells[r][state.ncols]
    room = room and last.raw == "" and last.formula == nil
  end
  if not room then
    M.append_column(state)
    if whole_column then
      table.insert(state.alignments, c, table.remove(state.alignments))
    end
  end
  map_sheet_refs(state, r1, r2, function(first, last)
    local single = first == last
    if first.c >= c then
      first.c = first.c + 1
    end
    if not single and last.c >= c then
      last.c = last.c + 1
    end
  end)
  for r = r1, r2 do
    table.insert(state.cells[r], c, M.new_cell("", nil))
    table.remove(state.cells[r])
  end
  state.modified = true
end

--- Delete columns c1..c2 of rows r1..r2, shifting the cells after them to the left.
--- When this covers every row, the columns themselves are removed.
---@param state MasuState
---@param r1 number
---@param c1 number
---@param r2 number
---@param c2 number
function M.delete_cells(state, r1, c1, r2, c2)
  local n = c2 - c1 + 1
  map_sheet_refs(state, r1, r2, function(first, last)
    local lo, hi = first, last
    if lo.c > hi.c then
      lo, hi = hi, lo
    end
    if lo.c >= c1 and hi.c <= c2 then
      return false
    end
    local function shift(ref, inside)
      if ref.c > c2 then
        ref.c = ref.c - n
      elseif ref.c >= c1 then
        ref.c = inside
      end
    end
    shift(lo, c1)
    if hi ~= lo then
      shift(hi, c1 - 1)
    end
  end)
  for r = r1, r2 do
    for _ = 1, n do
      table.remove(state.cells[r], c1)
      table.insert(state.cells[r], M.new_cell("", nil))
    end
  end
  if r1 == 1 and r2 == state.nrows then
    for _ = 1, math.min(n, state.ncols - 1) do
      for r = 1, state.nrows do
        table.remove(state.cells[r])
      end
      table.remove(state.alignments, c1)
      state.ncols = state.ncols - 1
    end
    while #state.alignments < state.ncols do
      state.alignments[#state.alignments + 1] = "default"
    end
  end
  state.modified = true
  M.clamp_cursor(state)
end

local function copy_cell(cell)
  return {
    raw = cell.raw,
    formula = cell.formula,
    decimals = cell.decimals,
    comma = cell.comma,
    percent = cell.percent,
    rendered = cell.rendered,
  }
end
M.copy_cell = copy_cell

--- Take an immutable snapshot of the table contents for undo/redo.
--- Unchanged rows and cells are shared with `prev`; returns `prev` itself if nothing changed.
---@param state MasuState
---@param prev table|nil
---@return table
function M.snapshot(state, prev)
  local changed = not prev or prev.nrows ~= state.nrows or prev.ncols ~= state.ncols
  local rows = {}
  for r = 1, state.nrows do
    local prow = prev and prev.cells[r]
    local same = prow ~= nil and #prow == state.ncols
    local row = {}
    for c = 1, state.ncols do
      local cell, p = state.cells[r][c], prow and prow[c]
      if
        p
        and p.raw == cell.raw
        and p.formula == cell.formula
        and p.decimals == cell.decimals
        and p.comma == cell.comma
        and p.percent == cell.percent
      then
        row[c] = p
      else
        row[c] = copy_cell(cell)
        same = false
      end
    end
    rows[r] = same and prow or row
    changed = changed or not same
  end
  if not changed then
    return prev
  end
  return {
    cells = rows,
    nrows = state.nrows,
    ncols = state.ncols,
    alignments = vim.deepcopy(state.alignments),
  }
end

--- Restore table contents from a snapshot.
---@param state MasuState
---@param snap table
function M.restore(state, snap)
  local cells = {}
  for r, row in ipairs(snap.cells) do
    cells[r] = vim.tbl_map(copy_cell, row)
  end
  state.cells = cells
  state.nrows = snap.nrows
  state.ncols = snap.ncols
  state.alignments = vim.deepcopy(snap.alignments)
end

--- Insert a new empty row at 1-indexed position `at_row`.
---@param state MasuState
---@param at_row number
function M.insert_row(state, at_row)
  at_row = math.max(1, math.min(at_row, state.nrows + 1))

  -- Shift existing formula references first
  for r = 1, state.nrows do
    for c = 1, state.ncols do
      local cell = state.cells[r][c]
      if cell.formula then
        cell.formula = M.shift_formula_rows(cell.formula, at_row, 1)
      end
    end
  end

  local new_row = {}
  for c = 1, state.ncols do
    new_row[c] = M.new_cell("", nil)
  end
  table.insert(state.cells, at_row, new_row)
  state.nrows = #state.cells
  state.modified = true
  M.clamp_cursor(state)
end

--- Delete row at 1-indexed position `at_row`. If only 1 row exists, clears its cells instead.
---@param state MasuState
---@param at_row number
function M.delete_row(state, at_row)
  at_row = math.max(1, math.min(at_row, state.nrows))
  if state.nrows <= 1 then
    for c = 1, state.ncols do
      state.cells[1][c] = M.new_cell("", nil)
    end
    state.modified = true
    return
  end

  table.remove(state.cells, at_row)
  state.nrows = #state.cells

  -- Shift remaining formula references
  for r = 1, state.nrows do
    for c = 1, state.ncols do
      local cell = state.cells[r][c]
      if cell.formula then
        cell.formula = M.shift_formula_rows(cell.formula, at_row, -1)
      end
    end
  end

  state.modified = true
  M.clamp_cursor(state)
end

--- Append a new empty column at the right edge of the table.
---@param state MasuState
function M.append_column(state)
  state.ncols = state.ncols + 1
  state.alignments[state.ncols] = "default"
  for r = 1, state.nrows do
    state.cells[r][state.ncols] = M.new_cell("", nil)
  end
  state.modified = true
end

return M
