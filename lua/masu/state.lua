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
---@field selection_mode "none"|"cell"|"row"|"col_data"|"col_all"|"all"
---@field modified boolean

-- In-memory TSV metadata cache keyed by source bufnr
---@type table<number, table<string, table>>
local tsv_cache = {}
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

--- Compute cache key for a TSV region in a buffer.
---@param start_line number
---@param is_full_buffer boolean
---@return string
local function tsv_cache_key(start_line, is_full_buffer)
  if is_full_buffer then
    return "all"
  end
  return "line:" .. tostring(start_line)
end

--- Retrieve cached TSV metadata for a buffer & region.
---@param bufnr number
---@param start_line number
---@param is_full_buffer boolean
---@return table|nil
function M.get_tsv_cache(bufnr, start_line, is_full_buffer)
  local buf_entry = tsv_cache[bufnr]
  if not buf_entry then
    return nil
  end
  local key = tsv_cache_key(start_line, is_full_buffer)
  return buf_entry[key] or (is_full_buffer and buf_entry["line:1"]) or nil
end

--- Store TSV metadata in session memory and ensure BufWipeout cleanup.
---@param bufnr number
---@param start_line number
---@param is_full_buffer boolean
---@param meta table|nil
function M.set_tsv_cache(bufnr, start_line, is_full_buffer, meta)
  ensure_wipeout_autocmd()
  local key = tsv_cache_key(start_line, is_full_buffer)
  if not meta or next(meta) == nil then
    if tsv_cache[bufnr] then
      tsv_cache[bufnr][key] = nil
      if next(tsv_cache[bufnr]) == nil then
        tsv_cache[bufnr] = nil
      end
    end
    return
  end
  tsv_cache[bufnr] = tsv_cache[bufnr] or {}
  tsv_cache[bufnr][key] = vim.deepcopy(meta)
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

  local metadata = nil
  if detection.format == "markdown" then
    metadata = parsed.metadata
  else
    metadata = M.get_tsv_cache(src_buf, detection.start_line, is_full_buffer)
  end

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
    modified = false,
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
  elseif mode == "col_data" then
    local start_r = state.nrows >= 2 and 2 or 1
    return start_r, math.min(ac, cc), state.nrows, math.max(ac, cc)
  elseif mode == "col_all" then
    return 1, math.min(ac, cc), state.nrows, math.max(ac, cc)
  elseif mode == "all" then
    return 1, 1, state.nrows, state.ncols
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
    local col1, row1_s, col2, row2_s = body:match("^([A-Za-z]+)(%d+):([A-Za-z]+)(%d+)", i)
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
      local ident = body:match("^([A-Za-z_][A-Za-z0-9_]*)", i)
      if ident then
        local next_idx = i + #ident
        local next_non_ws = body:match("^%s*(.)", next_idx)
        local col_part, row_part = ident:match("^([A-Za-z]+)(%d+)$")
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
