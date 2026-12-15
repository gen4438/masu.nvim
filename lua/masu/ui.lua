local editor = require("masu.editor")
local engine = require("masu.engine")
local operators = require("masu.operators")
local parser = require("masu.parser")
local state_mod = require("masu.state")

local M = {}

local NS = vim.api.nvim_create_namespace("masu_ui")
local REFERENCE_NS = vim.api.nvim_create_namespace("masu_reference")
local UNDO_LIMIT = 200
local HINTS = "i:edit  v/V:select  y/p:copy/paste  u:undo  :w save  :q quit  g?:help"
local hl_initialized = false

-- Last copied cells, shared between sessions
---@type table|nil
local clipboard = nil

local function ensure_highlights()
  if hl_initialized then
    return
  end
  hl_initialized = true
  vim.api.nvim_set_hl(0, "MasuSelection", { link = "Visual", default = true })
  vim.api.nvim_set_hl(0, "MasuActiveCell", { link = "CurSearch", default = true })
  vim.api.nvim_set_hl(0, "MasuReference", { link = "Search", default = true })
  vim.api.nvim_set_hl(0, "MasuHeader", { link = "Title", default = true })
  vim.api.nvim_set_hl(0, "MasuBorder", { link = "FloatBorder", default = true })
  vim.api.nvim_set_hl(0, "MasuFormula", { link = "Function", default = true })
  vim.api.nvim_set_hl(0, "MasuError", { link = "DiagnosticError", default = true })
end

--- Escape '%' for Neovim statusline / winbar strings.
---@param s string
---@return string
local function escape_statusline(s)
  return (s:gsub("%%", "%%%%"))
end

--- Decide visual display alignment for a cell inside the grid UI.
---@param st MasuState
---@param r number
---@param c number
---@return string
local function cell_display_align(st, r, c)
  local align = st.alignments[c] or "default"
  if align ~= "default" then
    return align
  end
  local cell = st.cells[r][c]
  if cell and engine.parse_number(cell.raw) ~= nil then
    return "right"
  end
  return "left"
end

--- Where a cell is in the buffer: `parts` has one entry per line of the cell's row, `line`,
--- `start_col` and `end_col` are those of the first one. Lines are 0-based.
---@class masu.Span
---@field line number
---@field last_line number
---@field start_col number
---@field end_col number
---@field parts { line: number, start_col: number, end_col: number }[]

---@class masu.Visual
---@field mode "cell"|"row"|"col_all"
---@field anchor { r: number, c: number }
---@field cursor { r: number, c: number }

---@class MasuSession
---@field state MasuState
---@field config table
---@field buf number
---@field win number
---@field cell_spans table<number, table<number, masu.Span>>
---@field status_text string
---@field visual masu.Visual|nil The current selection
---@field last_visual masu.Visual|nil The one before it, for `gv`
local Session = {}
Session.__index = Session

--- Build grid lines and exact byte-offset spans for all cells.
---@param st MasuState
---@return string[] lines
---@return table cell_spans
---@return number[] border_lines
---@return table header_highlights
function M.build_grid(st)
  local row_num_width = math.max(2, #tostring(st.nrows))
  local col_widths = {}

  for c = 1, st.ncols do
    local letter = parser.col_to_letters(c)
    local w = math.max(3, vim.fn.strdisplaywidth(letter))
    for r = 1, st.nrows do
      for _, text in ipairs(parser.cell_lines(st.cells[r][c].rendered or "")) do
        w = math.max(w, vim.fn.strdisplaywidth(text))
      end
    end
    col_widths[c] = w
  end

  local gutter_pad = string.rep(" ", row_num_width + 3)
  local gutter_bar = string.rep("─", row_num_width + 2)

  local function make_rule(left_prefix, left_ch, mid_ch, right_ch)
    local segs = {}
    for c = 1, st.ncols do
      segs[c] = string.rep("─", col_widths[c] + 2)
    end
    return left_prefix .. left_ch .. table.concat(segs, mid_ch) .. right_ch
  end

  local lines = {}
  local cell_spans = {}
  local border_lines = {}
  local header_highlights = {}

  -- Line 0: top border for column headers
  lines[#lines + 1] = make_rule(gutter_pad, "┌", "┬", "┐")
  border_lines[#border_lines + 1] = #lines - 1

  -- Line 1: column headers (A, B, C...)
  do
    local parts = {}
    local byte_pos = 0
    local function push(s)
      parts[#parts + 1] = s
      byte_pos = byte_pos + #s
    end
    push(gutter_pad .. "│")
    local line_idx = #lines
    for c = 1, st.ncols do
      push(" ")
      local s_col = byte_pos
      local label = parser.pad_display(parser.col_to_letters(c), col_widths[c], "center")
      push(label)
      local e_col = byte_pos
      header_highlights[#header_highlights + 1] = {
        line = line_idx,
        start_col = s_col,
        end_col = e_col,
      }
      push(" │")
    end
    lines[#lines + 1] = table.concat(parts)
  end

  -- Line 2: border between column headers and row 1
  lines[#lines + 1] = make_rule("┌" .. gutter_bar, "┼", "┼", "┤")
  border_lines[#border_lines + 1] = #lines - 1

  -- Data rows, as high as their cell with the most lines
  for r = 1, st.nrows do
    local texts, height = {}, 1
    cell_spans[r] = {}
    for c = 1, st.ncols do
      texts[c] = parser.cell_lines(st.cells[r][c].rendered or "")
      height = math.max(height, #texts[c])
      cell_spans[r][c] = { parts = {} }
    end

    for n = 1, height do
      local line_idx = #lines -- 0-indexed line number in buffer
      local parts = {}
      local byte_pos = 0
      local function push(text)
        parts[#parts + 1] = text
        byte_pos = byte_pos + #text
      end

      push("│ ")
      local rnum_start = byte_pos
      push(parser.pad_display(n == 1 and tostring(r) or "", row_num_width, "right"))
      header_highlights[#header_highlights + 1] = {
        line = line_idx,
        start_col = rnum_start,
        end_col = byte_pos,
      }
      push(" │")

      for c = 1, st.ncols do
        push(" ")
        local start_col = byte_pos
        push(parser.pad_display(texts[c][n] or "", col_widths[c], cell_display_align(st, r, c)))
        cell_spans[r][c].parts[n] = { line = line_idx, start_col = start_col, end_col = byte_pos }
        push(" │")
      end
      lines[#lines + 1] = table.concat(parts)
    end

    for c = 1, st.ncols do
      local span = cell_spans[r][c]
      span.line, span.last_line = span.parts[1].line, span.parts[height].line
      span.start_col, span.end_col = span.parts[1].start_col, span.parts[1].end_col
    end

    -- Divider under header row for Markdown tables with separator
    if r == 1 and st.has_separator and st.nrows > 1 then
      lines[#lines + 1] = make_rule("├" .. gutter_bar, "┼", "┼", "┤")
      border_lines[#border_lines + 1] = #lines - 1
    end
  end

  -- Bottom border
  lines[#lines + 1] = make_rule("└" .. gutter_bar, "┴", "┴", "┘")
  border_lines[#border_lines + 1] = #lines - 1

  return lines, cell_spans, border_lines, header_highlights
end

--- Build status / formula bar text for active cell and selection.
---@param st MasuState
---@return string
function M.build_status_text(st)
  local cr, cc = st.cursor.r, st.cursor.c
  local cell = st.cells[cr][cc]
  local active_ref = parser.cell_ref(cr, cc)
  local r1, c1, r2, c2 = state_mod.get_selection_bounds(st)

  local coord_str
  if r1 ~= r2 or c1 ~= c2 then
    coord_str = string.format(
      "[%s:%s @ %s]",
      parser.cell_ref(r1, c1),
      parser.cell_ref(r2, c2),
      active_ref
    )
  else
    coord_str = string.format("[%s]", active_ref)
  end

  local value_str
  if cell.formula then
    value_str = string.format("%s  (raw: %s)", cell.formula, cell.raw or "")
  elseif cell.raw ~= cell.rendered then
    value_str = string.format("%s  (raw: %s)", cell.rendered or "", cell.raw or "")
  else
    value_str = cell.rendered or ""
  end

  local flags = {}
  if cell.decimals ~= nil then
    flags[#flags + 1] = "." .. tostring(cell.decimals)
  end
  if cell.comma then
    flags[#flags + 1] = ","
  end
  if cell.percent then
    flags[#flags + 1] = "%"
  end
  local flag_str = #flags > 0 and ("  [" .. table.concat(flags, " ") .. "]") or ""

  local mode_labels = {
    cell = "CELL",
    row = "ROW",
    col_all = "COL",
  }
  local mode_str = mode_labels[st.selection_mode] and ("  --" .. mode_labels[st.selection_mode] .. "--") or ""
  local mod_str = st.modified and " [+]" or ""

  return string.format(" %s %s%s%s%s", coord_str, value_str, flag_str, mode_str, mod_str)
end

--- Format label for window title / statusline.
---@param st MasuState
---@return string
local function format_badge(st)
  local out_fmt = st.output_format or st.format
  if out_fmt ~= st.format then
    return string.format("%s -> %s", st.format, out_fmt)
  end
  return st.format
end

--- Compute floating window dimensions fitted to grid lines.
---@param lines string[]
---@param config table
---@param badge string|nil
---@return table win_opts
local function compute_float_geometry(lines, config, badge)
  local float_cfg = config.float or {}
  local max_w_ratio = float_cfg.max_width_ratio or 0.9
  local max_h_ratio = float_cfg.max_height_ratio or 0.85

  local content_w = 0
  for _, line in ipairs(lines) do
    local w = vim.fn.strdisplaywidth(line)
    if w > content_w then
      content_w = w
    end
  end

  local max_w = math.max(30, math.floor(vim.o.columns * max_w_ratio))
  local max_h = math.max(5, math.floor((vim.o.lines - vim.o.cmdheight - 3) * max_h_ratio))

  local width = math.min(max_w, math.max(54, content_w + 2))
  local height = math.min(max_h, math.max(5, #lines + 1))

  local row = math.max(0, math.floor((vim.o.lines - vim.o.cmdheight - height) / 2) - 1)
  local col = math.max(0, math.floor((vim.o.columns - width) / 2))

  local title = badge and string.format(" masu.nvim (%s) ", badge) or " masu.nvim "

  return {
    relative = "editor",
    row = row,
    col = col,
    width = width,
    height = height,
    style = "minimal",
    border = float_cfg.border or "rounded",
    title = title,
    title_pos = "center",
    footer = " " .. HINTS .. " ",
    footer_pos = "center",
  }
end

--- Render grid, extmark highlights, cursor position, and winbar.
function Session:render()
  if not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end

  local st = self.state
  state_mod.clamp_cursor(st)
  self:remember_selection()
  engine.recalculate(st)
  self:commit()

  local lines, cell_spans, border_lines, header_highlights = M.build_grid(st)
  self.cell_spans = cell_spans

  vim.bo[self.buf].modifiable = true
  vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, lines)
  vim.bo[self.buf].modifiable = false
  vim.bo[self.buf].modified = st.modified -- lets :q refuse to drop unsaved changes

  -- Resize floating window gently if dimensions changed
  if self.config.window ~= "split" and vim.api.nvim_win_is_valid(self.win) then
    local geom = compute_float_geometry(lines, self.config, format_badge(st))
    pcall(vim.api.nvim_win_set_config, self.win, geom)
  elseif self.config.window == "split" and vim.api.nvim_win_is_valid(self.win) then
    vim.wo[self.win].statusline = string.format(
      " masu.nvim (%s) │ " .. HINTS .. " ",
      format_badge(st)
    )
  end

  -- Apply extmarks
  vim.api.nvim_buf_clear_namespace(self.buf, NS, 0, -1)

  -- Highlight horizontal border lines
  for _, lnum in ipairs(border_lines) do
    vim.api.nvim_buf_set_extmark(self.buf, NS, lnum, 0, {
      end_col = #lines[lnum + 1],
      hl_group = "MasuBorder",
      priority = 10,
    })
  end

  -- Highlight column letters and row numbers
  for _, h in ipairs(header_highlights) do
    vim.api.nvim_buf_set_extmark(self.buf, NS, h.line, h.start_col, {
      end_col = h.end_col,
      hl_group = "MasuHeader",
      priority = 15,
    })
  end

  local function highlight(span, hl_group, priority)
    for _, part in ipairs(span.parts) do
      vim.api.nvim_buf_set_extmark(self.buf, NS, part.line, part.start_col, {
        end_col = part.end_col,
        hl_group = hl_group,
        priority = priority,
      })
    end
  end

  -- Highlight formula & error cells
  for r = 1, st.nrows do
    for c = 1, st.ncols do
      local cell = st.cells[r][c]
      if cell.rendered and cell.rendered:sub(1, 1) == "#" then
        highlight(cell_spans[r][c], "MasuError", 20)
      elseif cell.formula then
        highlight(cell_spans[r][c], "MasuFormula", 20)
      end
    end
  end

  -- Highlight selection range (cell inner areas only, never borders or padding)
  local r1, c1, r2, c2 = state_mod.get_selection_bounds(st)
  for r = r1, r2 do
    for c = c1, c2 do
      local is_active = (r == st.cursor.r and c == st.cursor.c)
      highlight(cell_spans[r][c], is_active and "MasuActiveCell" or "MasuSelection", is_active and 40 or 30)
    end
  end

  -- Position Neovim window cursor at active cell so scrolling tracks the active cell
  if vim.api.nvim_win_is_valid(self.win) then
    local active_span = cell_spans[st.cursor.r][st.cursor.c]
    pcall(vim.api.nvim_win_set_cursor, self.win, { active_span.line + 1, active_span.start_col })

    self.status_text = M.build_status_text(st)
    vim.wo[self.win].winbar = escape_statusline(self.status_text)
  end
end

--- The part of a cell on (or nearest to) a 0-based buffer line.
---@param span masu.Span
---@param line number
---@return { line: number, start_col: number, end_col: number }
function M.part_at(span, line)
  return span.parts[math.max(1, math.min(#span.parts, line - span.line + 1))]
end

--- Follow native cursor motions (search, scrolling, mouse, ...) by activating the nearest cell.
function Session:sync_cursor()
  local pos = vim.api.nvim_win_get_cursor(self.win)
  local line, col = pos[1] - 1, pos[2]
  local cur = self.cell_spans[self.state.cursor.r][self.state.cursor.c]
  if line == cur.line and col == cur.start_col then
    return
  end
  local function nearest(count, distance)
    local best, best_d = 1, math.huge
    for i = 1, count do
      local d = distance(i)
      if d < best_d then
        best, best_d = i, d
      end
    end
    return best
  end
  local r = nearest(self.state.nrows, function(i)
    local span = self.cell_spans[i][1]
    return math.max(span.line - line, line - span.last_line, 0)
  end)
  local c = nearest(self.state.ncols, function(i)
    local span = M.part_at(self.cell_spans[r][i], line)
    return math.max(span.start_col - col, col - span.end_col, 0)
  end)
  self:jump(r, c)
end

--- Jump cursor directly to (r, c) (nil keeps current coordinate).
---@param r number|nil
---@param c number|nil
function Session:jump(r, c)
  local st = self.state
  if r ~= nil then
    st.cursor.r = math.max(1, math.min(st.nrows, r))
  end
  if c ~= nil then
    st.cursor.c = math.max(1, math.min(st.ncols, c))
  end
  if st.selection_mode == "none" then
    st.anchor.r = st.cursor.r
    st.anchor.c = st.cursor.c
  end
  self:render()
end

--- Toggle or switch selection mode.
---@param mode "cell"|"row"|"col_all"
function Session:toggle_selection(mode)
  local st = self.state
  if st.selection_mode == mode then
    st.selection_mode = "none"
    st.anchor = { r = st.cursor.r, c = st.cursor.c }
  else
    if st.selection_mode == "none" then
      st.anchor = { r = st.cursor.r, c = st.cursor.c }
    end
    st.selection_mode = mode
  end
  self:render()
end

--- Keep track of the selection. Called for every change of it, however it starts or ends.
function Session:remember_selection()
  local st = self.state
  if st.selection_mode ~= "none" then
    self.visual = {
      mode = st.selection_mode,
      anchor = vim.deepcopy(st.anchor),
      cursor = vim.deepcopy(st.cursor),
    }
  elseif self.visual then
    self.last_visual, self.visual = self.visual, nil
  end
end

--- `gv`: select the previous area again. While selecting, exchange it with the current one.
function Session:reselect()
  local st = self.state
  local last = self.last_visual
  if not last then
    return
  end
  self.last_visual = self.visual or last
  st.selection_mode = last.mode
  st.anchor = vim.deepcopy(last.anchor)
  st.cursor = vim.deepcopy(last.cursor)
  self:render()
end

--- Clear active selection back to single cell at cursor.
function Session:clear_selection_mode()
  local st = self.state
  st.selection_mode = "none"
  st.anchor = { r = st.cursor.r, c = st.cursor.c }
  self:render()
end

--- Swap anchor and cursor when in selection mode; insert row below when not selecting.
function Session:handle_o()
  local st = self.state
  if st.selection_mode ~= "none" then
    local ar, ac = st.anchor.r, st.anchor.c
    st.anchor.r, st.anchor.c = st.cursor.r, st.cursor.c
    st.cursor.r, st.cursor.c = ar, ac
    self:render()
  else
    self:insert_row_below()
  end
end

--- Increase or decrease decimal places for all numeric cells in a range (default: the selection).
---@param delta number (+1 or -1)
---@param range masu.Range|nil
function Session:adjust_decimals(delta, range)
  local st = self.state
  range = range or operators.selection_range(st)
  local r1, c1, r2, c2 = range.r1, range.c1, range.r2, range.c2
  local changed = false
  for r = r1, r2 do
    for c = c1, c2 do
      local cell = st.cells[r][c]
      if engine.parse_number(cell.raw) ~= nil then
        local cur = engine.get_current_decimals(cell)
        cell.decimals = math.max(0, cur + delta)
        changed = true
      end
    end
  end
  if changed then
    st.modified = true
  end
  self:render()
end

--- Give numbers the same decimal places, the most that any of them shows: per column, or across the
--- cells when the range is a single row. The header of a Markdown table is left alone.
---@param range masu.Range
function Session:align_decimals(range)
  local st = self.state
  local groups = {}
  local first = range.r1
  if first == 1 and range.r2 > 1 and st.has_separator then
    first = 2
  end
  for r = first, range.r2 do
    for c = range.c1, range.c2 do
      if engine.parse_number(st.cells[r][c].raw) ~= nil then
        local key = range.r1 == range.r2 and 1 or c
        groups[key] = groups[key] or {}
        table.insert(groups[key], st.cells[r][c])
      end
    end
  end
  for _, cells in pairs(groups) do
    local most = 0
    for _, cell in ipairs(cells) do
      most = math.max(most, engine.get_current_decimals(cell))
    end
    for _, cell in ipairs(cells) do
      if engine.get_current_decimals(cell) ~= most then
        cell.decimals = most
        st.modified = true
      end
    end
  end
end

--- Add `n` to every number in a range. Empty cells and formulas are left alone.
---@param n number
---@param range masu.Range
---@param progressive boolean Add n, 2n, 3n, ... (g<C-a>)
function Session:increment(n, range, progressive)
  local st = self.state
  local step = n
  for r = range.r1, range.r2 do
    for c = range.c1, range.c2 do
      local cell = st.cells[r][c]
      -- One step is what is shown as 1: 12% -> 13%
      local value = not cell.formula and engine.increment(cell.raw, cell.percent and step / 100 or step)
      if value then
        cell.raw = value
        st.modified = true
        step = progressive and step + n or step
      end
    end
  end
  self:finish_range(range)
end

--- Toggle 3-digit comma separator for numeric cells in selection.
function Session:toggle_comma()
  local st = self.state
  local r1, c1, r2, c2 = state_mod.get_selection_bounds(st)
  local numeric_cells = {}
  local all_on = true

  for r = r1, r2 do
    for c = c1, c2 do
      local cell = st.cells[r][c]
      if engine.parse_number(cell.raw) ~= nil then
        numeric_cells[#numeric_cells + 1] = cell
        if not cell.comma then
          all_on = false
        end
      end
    end
  end

  if #numeric_cells == 0 then
    return
  end

  local target = not all_on
  for _, cell in ipairs(numeric_cells) do
    cell.comma = target
  end
  st.modified = true
  self:render()
end

--- Toggle percent formatting for numeric cells in selection.
function Session:toggle_percent()
  local st = self.state
  local r1, c1, r2, c2 = state_mod.get_selection_bounds(st)
  local numeric_cells = {}
  local all_on = true

  for r = r1, r2 do
    for c = c1, c2 do
      local cell = st.cells[r][c]
      if engine.parse_number(cell.raw) ~= nil then
        numeric_cells[#numeric_cells + 1] = cell
        if not cell.percent then
          all_on = false
        end
      end
    end
  end

  if #numeric_cells == 0 then
    return
  end

  local target = not all_on
  for _, cell in ipairs(numeric_cells) do
    cell.percent = target
  end
  st.modified = true
  self:render()
end

--- Reset formatting (decimals, comma, percent) for all cells in selection.
function Session:reset_format()
  local st = self.state
  local r1, c1, r2, c2 = state_mod.get_selection_bounds(st)
  local changed = false
  for r = r1, r2 do
    for c = c1, c2 do
      local cell = st.cells[r][c]
      if cell.decimals ~= nil or cell.comma or cell.percent then
        cell.decimals = nil
        cell.comma = false
        cell.percent = false
        changed = true
      end
    end
  end
  if changed then
    st.modified = true
  end
  self:render()
end

--- Apply a new user-entered value or formula to the active cell.
---@param value string
function Session:set_active_cell_value(value)
  local st = self.state
  local cell = st.cells[st.cursor.r][st.cursor.c]
  if value:sub(1, 1) == "=" then
    cell.formula = value
  else
    cell.formula = nil
    cell.raw = value
  end
  st.modified = true
  self:render()
end

--- Highlight the cells that the cell editor points at, and scroll to (r, c). Without a range: undo both.
---@param range masu.Range|nil
---@param r number|nil
---@param c number|nil
---@return masu.Span|nil span of (r, c)
function Session:show_reference(range, r, c)
  if not (vim.api.nvim_buf_is_valid(self.buf) and vim.api.nvim_win_is_valid(self.win)) then
    return nil
  end
  vim.api.nvim_buf_clear_namespace(self.buf, REFERENCE_NS, 0, -1)
  if range then
    self.view = self.view or vim.api.nvim_win_call(self.win, vim.fn.winsaveview)
    for row = range.r1, range.r2 do
      for col = range.c1, range.c2 do
        for _, part in ipairs(self.cell_spans[row][col].parts) do
          vim.api.nvim_buf_set_extmark(self.buf, REFERENCE_NS, part.line, part.start_col, {
            end_col = part.end_col,
            hl_group = "MasuReference",
            priority = 50,
          })
        end
      end
    end
    local span = self.cell_spans[r][c]
    vim.api.nvim_win_set_cursor(self.win, { span.line + 1, span.start_col })
    return span
  elseif self.view then
    -- The cursor has to be back on the active cell before the sheet is entered: see sync_cursor()
    local view = self.view
    self.view = nil
    vim.api.nvim_win_call(self.win, function()
      vim.fn.winrestview(view)
    end)
  end
end

--- Open the cell editor on the active cell.
---@param opts { blank?: boolean, title?: string, stay?: boolean, at_start?: boolean, normal_mode?: boolean, apply?: fun(value: string), again?: fun(value: string) }|nil
function Session:edit_cell(opts)
  opts = opts or {}
  local st = self.state
  local r, c = st.cursor.r, st.cursor.c
  local cell = st.cells[r][c]
  local default_val = opts.blank and "" or cell.formula or cell.raw or ""

  local span = self.cell_spans[r][c]
  editor.open({
    win = self.win,
    line = span.line,
    col = span.start_col,
    r = r,
    c = c,
    state = st,
    default = default_val,
    title = opts.title,
    at_start = opts.at_start,
    normal_mode = opts.normal_mode,
    show_reference = function(...)
      return self:show_reference(...)
    end,
    on_submit = function(value, direction)
      if opts.apply then
        opts.apply(value)
        self.last_change.value = value
        self.last_change.r, self.last_change.c = r, c
      elseif value ~= (cell.formula or cell.raw or "") or self:has_preparation() then
        self.uncommitted = nil
        self:set_active_cell_value(value)
        self:set_repeat(opts.again or function(v)
          self:set_active_cell_value(v)
        end, value)
      end
      if direction and not opts.stay then
        self.uncommitted = nil -- nothing left to take back, and the cursor moves on
        if direction == "down" then
          self:jump(st.cursor.r + 1, nil)
          return false
        end
        local next_r, next_c = operators.step(st, direction)
        local moved = next_r ~= st.cursor.r or next_c ~= st.cursor.c
        self:jump(next_r, next_c)
        return moved
      end
    end,
    on_close = function(continue, inserting)
      self:rollback()
      if continue then
        vim.api.nvim_set_current_win(self.win)
        self:edit_cell({ normal_mode = not inserting })
        return
      end
      if vim.api.nvim_win_is_valid(self.win) then
        vim.api.nvim_set_current_win(self.win)
        -- Leaving insert mode shifts the cursor; put it back on the active cell
        vim.schedule(function()
          self:render()
        end)
      end
    end,
  })
end

--- Whether edit_prepared() changed the table for the edit in progress.
---@return boolean
function Session:has_preparation()
  return self.uncommitted ~= nil and state_mod.snapshot(self.state, self.snap) ~= self.snap
end

--- Take back changes made for an edit that was not confirmed (see edit_prepared).
function Session:rollback()
  local before = self.uncommitted
  if not before then
    return
  end
  self.uncommitted = nil
  state_mod.restore(self.state, self.snap)
  self.state.modified = before.modified
  self.state.cursor = before.cursor
  self.state.anchor = vim.deepcopy(before.cursor)
end

--- Put the cursor where `A` enters text: right of the last non-empty cell of the row.
--- Adds a column when the row is full.
function Session:goto_append()
  local st = self.state
  local c = st.ncols
  while c >= 1 and (st.cells[st.cursor.r][c].rendered or "") == "" do
    c = c - 1
  end
  if c == st.ncols then
    state_mod.append_column(st)
  end
  self:jump(nil, c + 1)
end

--- Edit a cell that `prepare` makes room for and moves to. Together they are one undo step, and
--- cancelling takes back the preparation as well.
---@param prepare fun()
--- Confirming an empty value keeps it (an added cell or column).
function Session:edit_prepared(prepare)
  local st = self.state
  local function begin()
    st.selection_mode = "none"
    self.uncommitted = { modified = st.modified, cursor = vim.deepcopy(st.cursor) }
    prepare()
  end
  begin()
  self:edit_cell({
    again = function(value)
      begin()
      self.uncommitted = nil
      self:set_active_cell_value(value)
    end,
  })
end

--- `gi` / `ga`: insert a cell at / after the cursor, shifting the rest of the row to the right.
---@param offset 0|1
function Session:edit_inserted(offset)
  self:edit_prepared(function()
    local st = self.state
    local c = st.cursor.c + offset
    state_mod.insert_cells(st, st.cursor.r, st.cursor.r, c)
    self:jump(nil, c)
  end)
end

--- `go` / `gO`: insert empty columns right / left of the cursor and move there.
---@param offset 0|1
---@param count number
function Session:insert_columns(offset, count)
  local st = self.state
  local c = st.cursor.c + offset
  for _ = 1, count do
    state_mod.insert_cells(st, 1, st.nrows, c, true)
  end
  st.cursor.c = c
  self:clear_selection_mode()
end

--- `I`: edit the first cell of the row from its start.
function Session:edit_first()
  self.state.selection_mode = "none"
  self:jump(nil, 1)
  self:edit_cell({
    at_start = true,
    again = function(value)
      self:jump(nil, 1)
      self:set_active_cell_value(value)
    end,
  })
end

local function echo(msg)
  vim.api.nvim_echo({ { "masu: " .. msg } }, false, {})
end

---@param register string
---@param lines string[]
---@param regtype "v"|"V"
local function set_register(register, lines, regtype)
  -- Like a native yank, also fill the unnamed register: write-only clipboard providers (OSC 52) read it back
  if register == "+" or register == "*" then
    vim.fn.setreg('"', lines, regtype)
  end
  if not pcall(vim.fn.setreg, register, lines, regtype) then
    vim.fn.setreg('"', lines, regtype)
  end
end

--- Copy a block of cells to the clipboard (keeps formulas/formats) and to a register (as TSV).
---@param kind "cell"|"row"|"col"
---@param r1 number
---@param c1 number
---@param r2 number
---@param c2 number
---@param register string|nil
function Session:copy_block(kind, r1, c1, r2, c2, register)
  local st = self.state
  local cells, text = {}, {}
  for r = r1, r2 do
    local row, trow = {}, {}
    for c = c1, c2 do
      row[#row + 1] = state_mod.copy_cell(st.cells[r][c])
      trow[#trow + 1] = st.cells[r][c].rendered or ""
    end
    cells[#cells + 1] = row
    text[#text + 1] = trow
  end

  local regtype = (kind == "row" or r2 > r1) and "V" or "v"
  local lines = parser.serialize_tsv(text)
  set_register(register or vim.v.register, lines, regtype)
  clipboard = {
    kind = kind,
    r = r1,
    c = c1,
    cells = cells,
    alignments = kind == "col" and vim.list_slice(st.alignments, c1, c2) or nil,
    text = table.concat(lines, "\n"),
  }
  return clipboard
end

--- Operator `y`.
---@param range masu.Range
---@param register string
function Session:yank_range(range, register)
  self:copy_block(range.rows and "row" or range.cols and "col" or "cell", range.r1, range.c1, range.r2, range.c2, register)
  self:finish_range(range)
  echo(string.format("copied %s:%s", parser.cell_ref(range.r1, range.c1), parser.cell_ref(range.r2, range.c2)))
end

--- Operator `gy`: copy the reference instead of the contents, to put into a formula.
---@param range masu.Range
---@param register string
function Session:yank_reference(range, register)
  local ref = parser.range_ref(range.r1, range.c1, range.r2, range.c2)
  set_register(register, { ref }, "v")
  self:finish_range(range)
  echo("copied the reference " .. ref)
end

--- Operator `d`: rows are removed, cells are emptied (the table keeps its shape).
--- Operator `gd` (close_gap): the cells to the right move into the gap; whole columns are removed.
---@param range masu.Range
---@param register string
---@param close_gap boolean|nil
function Session:delete_range(range, register, close_gap)
  local st = self.state
  if range.rows then
    self:copy_block("row", range.r1, 1, range.r2, st.ncols, register)
    for _ = range.r1, range.r2 do
      state_mod.delete_row(st, range.r1)
    end
  else
    local kind = range.cols and "col" or "cell"
    self:copy_block(kind, range.r1, range.c1, range.r2, range.c2, register).moved = true
    if close_gap then
      state_mod.delete_cells(st, range.r1, range.c1, range.r2, range.c2)
    else
      self:clear_range(range)
    end
  end
  self:finish_range(range)
end

--- Enter text once for every cell of a range, like a blockwise `c`, `I` or `A` in Vim.
--- Formulas are adjusted for each cell as if copied from the first one.
---@param range masu.Range
---@param where "replace"|"start"|"end" "start" and "end" add to the cells and leave formulas alone
---@param value string|nil Use this value instead of opening the editor (for `.`)
function Session:fill_range(range, where, value)
  local st = self.state
  st.cursor = { r = range.r1, c = range.c1 }
  self:clear_selection_mode()
  -- Always start from the original contents: `:w` in the editor applies more than once
  local originals = {}
  for r = range.r1, range.r2 do
    for c = range.c1, range.c2 do
      local cell = st.cells[r][c]
      if where == "replace" or not cell.formula then
        originals[#originals + 1] = { r = r, c = c, text = where == "replace" and "" or cell.raw or "" }
      end
    end
  end

  local function apply(v)
    for _, o in ipairs(originals) do
      local text = where == "end" and o.text .. v or v .. o.text
      local cell = st.cells[o.r][o.c]
      if text:sub(1, 1) == "=" then
        cell.formula = state_mod.translate_formula(text, o.r - range.r1, o.c - range.c1)
        st.modified = true
      elseif cell.formula or cell.raw ~= text then
        cell.formula = nil
        cell.raw = text
        st.modified = true
      end
    end
    self:render()
  end
  if value then
    apply(value)
    return
  end

  local ref = parser.cell_ref(range.r1, range.c1) .. ":" .. parser.cell_ref(range.r2, range.c2)
  local prefix = { replace = "", start = "Insert: ", ["end"] = "Append: " }
  -- Not from within operatorfunc: opening a window and entering insert mode must happen afterwards
  vim.schedule(function()
    self:edit_cell({
      blank = true,
      stay = true,
      title = prefix[where] .. ref,
      apply = function(v)
        self:set_repeat(function(again)
          local r, c = st.cursor.r, st.cursor.c
          self:fill_range({
            r1 = r,
            c1 = c,
            r2 = math.min(st.nrows, r + range.r2 - range.r1),
            c2 = math.min(st.ncols, c + range.c2 - range.c1),
          }, where, again)
        end, v)
        apply(v)
      end,
    })
  end)
end

--- Operator `c`: empty the range and edit its first cell. Nothing is lost if the editor is cancelled.
---@param range masu.Range
---@param register string
---@param value string|nil Use this value instead of opening the editor (for `.`)
function Session:change_range(range, register, value)
  local st = self.state
  self:copy_block(range.rows and "row" or "cell", range.r1, range.c1, range.r2, range.c2, register)
  if range.fill then
    return self:fill_range(range, "replace", value)
  end
  st.cursor = { r = range.r1, c = range.c1 }
  self:clear_selection_mode()
  local function apply(v)
    if range.r1 ~= range.r2 or range.c1 ~= range.c2 then
      self:clear_range(range)
    end
    self:set_active_cell_value(v)
  end
  if value then
    apply(value)
  else
    -- Not from within operatorfunc: opening a window and entering insert mode must happen afterwards
    vim.schedule(function()
      self:edit_cell({ blank = true, apply = apply })
    end)
  end
end

--- Leave selection mode with the cursor at the start of the range, as after an operator in Vim.
---@param range masu.Range
function Session:finish_range(range)
  local st = self.state
  st.cursor = { r = range.r1, c = range.rows and st.cursor.c or range.c1 }
  self:clear_selection_mode()
end

--- Remember how to repeat the last change with `.`.
---@param fn fun(value: string|nil)
---@param value string|nil Text entered by the change
function Session:set_repeat(fn, value)
  local cur = self.state.cursor
  self.last_change = { run = fn, value = value, r = cur.r, c = cur.c }
end

--- `.`: repeat the last change at the cursor. Formulas are adjusted as if they were copied.
function Session:repeat_change()
  local last, cur = self.last_change, self.state.cursor
  if not last then
    return
  end
  local value = last.value
  if value and value:sub(1, 1) == "=" then
    value = state_mod.translate_formula(value, cur.r - last.r, cur.c - last.c)
  end
  last.run(value)
end

--- Read what should be pasted: our own cells if the register still holds them, else its text as TSV.
---@return table|nil
local function read_clipboard()
  local ok, text = pcall(vim.fn.getreg, vim.v.register)
  -- Clipboard tools may add or drop the final newline
  if not ok or text == "" or (clipboard and text:gsub("\n$", "") == clipboard.text) then
    return clipboard
  end
  local lines = vim.split((text:gsub("\r\n", "\n"):gsub("\n$", "")), "\n", { plain = true })
  local cells = {}
  for i, row in ipairs(parser.parse_tsv(lines).rows) do
    cells[i] = vim.tbl_map(function(value)
      local cell = state_mod.new_cell(value, nil)
      if value:sub(1, 1) == "=" then
        cell.formula = value
      end
      return cell
    end, row)
  end
  return { kind = "text", cells = cells, moved = true }
end

--- Paste at the active cell.
--- Copied rows are inserted as rows below the cursor row ("before": above it).
--- Cells overwrite: the block starts at the cursor and extends right ("before": it ends at the cursor
--- and extends left). With `shift` they are inserted after ("before": at) the cursor instead, moving
--- the rest of the row to the right.
--- The table grows as needed, and a selection that is a multiple of the copied size is filled.
---@param opts { before?: boolean, shift?: boolean, count?: number }|nil count: repeat inserted content
function Session:paste(opts)
  opts = opts or {}
  local st = self.state
  local clip = read_clipboard()
  if not clip then
    vim.notify("masu: nothing to paste", vim.log.levels.WARN)
    return
  end

  local selecting = st.selection_mode ~= "none"
  local count = opts.count or 1
  local h, w = #clip.cells, #clip.cells[1]
  local r1, c1, r2, c2 = state_mod.get_selection_bounds(st)
  -- Size of the pasted area; the copied block is repeated to fill it
  local rows, cols = h, w
  local cursor_c

  if clip.kind == "row" and (opts.shift or not selecting) then
    -- Whole rows (yy, dd, V + y) become new rows like in Vim; select a target to overwrite instead
    rows = h * count
    r1, c1 = opts.before and r1 or r2 + 1, 1
    for _ = 1, rows do
      state_mod.insert_row(st, r1)
    end
    cursor_c = st.cursor.c
  elseif opts.shift then
    cols = w * count
    r1 = clip.kind == "col" and clip.r or r1
    c1 = opts.before and c1 or c2 + 1
    while st.nrows < r1 + rows - 1 do
      state_mod.insert_row(st, st.nrows + 1)
    end
    for _ = 1, cols do
      state_mod.insert_cells(st, r1, r1 + rows - 1, c1, clip.kind == "col")
    end
    for j = 0, clip.alignments and cols - 1 or -1 do
      st.alignments[c1 + j] = clip.alignments[j % w + 1]
    end
    cursor_c = c1 + cols - 1
  else
    local sel_rows, sel_cols = r2 - r1 + 1, c2 - c1 + 1
    rows = sel_rows % h == 0 and sel_rows or h
    cols = sel_cols % w == 0 and sel_cols or w
    if clip.kind == "row" then
      c1, cols = 1, w
      cursor_c = st.cursor.c
    elseif clip.kind == "col" then
      r1, rows = clip.r, h
    end
    if opts.before and not selecting then
      cursor_c = c1
      c1 = c1 - w + 1
      if c1 < 1 then
        vim.notify(string.format("masu: not enough columns to the left for %d cells", w), vim.log.levels.WARN)
        return
      end
    end
    while st.nrows < r1 + rows - 1 do
      state_mod.insert_row(st, st.nrows + 1)
    end
  end
  while st.ncols < c1 + cols - 1 do
    state_mod.append_column(st)
  end

  for i = 0, rows - 1 do
    for j = 0, cols - 1 do
      local si, sj = i % h, j % w
      local cell = state_mod.copy_cell(clip.cells[si + 1][sj + 1])
      if cell.formula and not clip.moved then
        cell.formula = state_mod.translate_formula(cell.formula, (r1 + i) - (clip.r + si), (c1 + j) - (clip.c + sj))
      end
      st.cells[r1 + i][c1 + j] = cell
    end
  end

  st.modified = true
  st.cursor = { r = r1, c = cursor_c or c1 }
  self:clear_selection_mode()
end

--- Record the current contents as an undo step if they changed since the last one.
function Session:commit()
  if self.uncommitted then
    return
  end
  local st = self.state
  local snap = state_mod.snapshot(st, self.snap)
  if self.snap and snap ~= self.snap then
    self.undo_stack[#self.undo_stack + 1] = { snap = self.snap, r = st.cursor.r, c = st.cursor.c }
    if #self.undo_stack > UNDO_LIMIT then
      table.remove(self.undo_stack, 1)
    end
    self.redo_stack = {}
  end
  self.snap = snap
end

---@param from table[]
---@param to table[]
---@param label string
function Session:time_travel(from, to, label)
  local st = self.state
  for _ = 1, vim.v.count1 do
    local entry = table.remove(from)
    if not entry then
      echo("already at " .. label)
      break
    end
    to[#to + 1] = { snap = self.snap, r = entry.r, c = entry.c }
    state_mod.restore(st, entry.snap)
    self.snap = entry.snap
    st.cursor = { r = entry.r, c = entry.c }
    st.modified = self.snap ~= self.saved_snap or st.output_format ~= st.format
  end
  self:clear_selection_mode()
end

function Session:undo()
  self:time_travel(self.undo_stack, self.redo_stack, "oldest change")
end

function Session:redo()
  self:time_travel(self.redo_stack, self.undo_stack, "newest change")
end

--- Show all keymaps in a floating window.
function Session:show_help()
  local lines = {}
  for _, k in ipairs(self.keys) do
    lines[#lines + 1] = string.format("  %-10s %s", k[1], k[2])
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "  Formulas (press i, then type =)"
  for _, f in ipairs(engine.FUNCTIONS) do
    lines[#lines + 1] = string.format("  %-22s %s", f.signature, f.desc)
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  local width = math.min(64, vim.o.columns - 4)
  local height = math.max(1, math.min(#lines, vim.o.lines - 6))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = " masu.nvim keys (q to close) ",
    zindex = 70,
  })
  vim.wo[win].winbar = ""
  for _, lhs in ipairs({ "q", "<Esc>", "g?" }) do
    vim.keymap.set("n", lhs, function()
      pcall(vim.api.nvim_win_close, win, true)
      if vim.api.nvim_win_is_valid(self.win) then
        vim.api.nvim_set_current_win(self.win)
      end
    end, { buffer = buf, nowait = true })
  end
end

--- Empty all cells in a range.
---@param range masu.Range
function Session:clear_range(range)
  local st = self.state
  for r = range.r1, range.r2 do
    for c = range.c1, range.c2 do
      st.cells[r][c] = state_mod.new_cell("", nil)
    end
  end
  st.modified = true
end

--- Insert an empty row below the cursor row.
function Session:insert_row_below()
  local st = self.state
  local new_r = st.cursor.r + 1
  state_mod.insert_row(st, new_r)
  st.cursor.r = new_r
  st.anchor = { r = st.cursor.r, c = st.cursor.c }
  st.selection_mode = "none"
  self:render()
end

--- Insert an empty row above the cursor row.
function Session:insert_row_above()
  local st = self.state
  local new_r = st.cursor.r
  state_mod.insert_row(st, new_r)
  st.cursor.r = new_r
  st.anchor = { r = st.cursor.r, c = st.cursor.c }
  st.selection_mode = "none"
  self:render()
end

--- Change the format written by the next save.
---@param fmt string
---@return boolean ok
function Session:set_output_format(fmt)
  local st = self.state
  local norm = parser.normalize_format(fmt)
  if not norm then
    vim.notify("masu: unsupported format: " .. fmt .. " (expected: markdown, csv, tsv, space)", vim.log.levels.ERROR)
    return false
  end
  st.output_format = norm
  st.modified = st.modified or norm ~= st.format
  self:render()
  return true
end

--- Pick the output format with vim.ui.select.
function Session:choose_output_format()
  local st = self.state
  -- Put "markdown" first when editing inside a Markdown buffer, otherwise the current output format
  local preferred = st.output_format or st.format
  if vim.api.nvim_buf_is_valid(st.src_buf) then
    local ft = (vim.bo[st.src_buf].filetype or ""):lower()
    local name = (vim.api.nvim_buf_get_name(st.src_buf) or ""):lower()
    if (ft == "markdown" or name:match("%.md$") or name:match("%.markdown$")) and st.format ~= "markdown" then
      preferred = "markdown"
    end
  end

  local choices = { preferred }
  for _, f in ipairs({ "markdown", "csv", "tsv", "space" }) do
    if f ~= preferred then
      choices[#choices + 1] = f
    end
  end

  vim.ui.select(choices, {
    prompt = "Output format:",
    format_item = function(item)
      return item .. (item == (st.output_format or st.format) and " [current]" or "")
    end,
  }, function(choice)
    if choice then
      self:set_output_format(choice)
    end
    if vim.api.nvim_win_is_valid(self.win) then
      vim.api.nvim_set_current_win(self.win)
    end
  end)
end

--- Map the line range first..last of `old` to the same place in `new` by diffing them.
---@param old string[]
---@param new string[]
---@param first number 1-based
---@param last number 1-based inclusive
---@return number first
---@return number last (first - 1 if the lines are gone)
---@return boolean unchanged false when lines inside the range differ
function M.map_range(old, new, first, last)
  local diff = vim.text and vim.text.diff or vim.diff
  local hunks = diff(table.concat(old, "\n") .. "\n", table.concat(new, "\n") .. "\n", {
    result_type = "indices",
    linematch = 60,
  })
  local new_first, new_last, unchanged = first, last, true
  for _, h in ipairs(hunks) do
    local a1, ca, b1, cb = h[1], h[2], h[3], h[4]
    if ca == 0 then
      a1 = a1 + 1 -- pure insertion: placed before old line a1
    end
    if cb == 0 then
      b1 = b1 + 1
    end
    local a2 = a1 + ca - 1
    if a1 > last then
      break
    elseif a2 < first and a1 <= first then
      new_first = new_first + cb - ca
      new_last = new_last + cb - ca
    else
      unchanged = false
      if a1 < first then
        new_first = b1 + math.min(first - a1, cb)
      end
      if a2 > last then
        new_last = b1 + cb - 1 - math.min(a2 - last, cb)
      else
        new_last = new_last + cb - ca
      end
    end
  end
  return new_first, math.max(new_last, new_first - 1), unchanged
end

--- Remember where the table is in the source buffer and what the buffer looks like.
---@param first number 1-based
---@param last number 1-based inclusive
function Session:track_source(first, last)
  self.state.start_line, self.state.end_line = first, last
  self.src_lines = vim.api.nvim_buf_get_lines(self.state.src_buf, 0, -1, false)
end

--- Find the table in the source buffer again, which may have been edited since.
---@return number first
---@return number last
---@return boolean unchanged false when the table itself was edited
function Session:locate_source()
  local st = self.state
  local lines = vim.api.nvim_buf_get_lines(st.src_buf, 0, -1, false)
  if st.is_full_buffer then
    return 1, #lines, vim.deep_equal(lines, self.src_lines)
  end
  return M.map_range(self.src_lines, lines, st.start_line, st.end_line)
end

--- Write the source buffer to its file (does nothing for buffers without a file).
---@return boolean ok
function Session:write_source_file()
  local buf = self.state.src_buf
  local name = vim.api.nvim_buf_get_name(buf)
  local bt = vim.bo[buf].buftype
  if name == "" or (bt ~= "" and bt ~= "acwrite") then
    echo("updated the source buffer (it has no file)")
    return true
  end
  local ok, err = pcall(vim.api.nvim_buf_call, buf, function()
    vim.cmd("silent write")
  end)
  if not ok or vim.bo[buf].modified then
    vim.notify("masu: could not write " .. name .. ": " .. tostring(err), vim.log.levels.ERROR)
    return false
  end
  -- Format-on-save may have changed the buffer
  local first, last = self:locate_source()
  self:track_source(first, last)
  echo("wrote " .. vim.fn.fnamemodify(name, ":~:."))
  return true
end

--- Write the table back to the source buffer (as one undo step) and save its file.
---@param target_format string|nil Optional output format override ("markdown"|"tsv"|"csv"|"space")
---@return boolean ok
function Session:save(target_format)
  local st = self.state
  if not vim.api.nvim_buf_is_valid(st.src_buf) then
    vim.notify("masu: source buffer is no longer valid", vim.log.levels.ERROR)
    return false
  end
  if not vim.bo[st.src_buf].modifiable then
    vim.notify("masu: source buffer is not modifiable", vim.log.levels.ERROR)
    return false
  end

  local out_fmt = st.output_format or st.format
  if target_format ~= nil and target_format ~= "" then
    local norm = parser.normalize_format(target_format)
    if not norm then
      vim.notify("masu: unsupported output format: " .. tostring(target_format), vim.log.levels.ERROR)
      return false
    end
    out_fmt = norm
  end

  local first, last, unchanged = self:locate_source()
  if
    not unchanged
    and vim.fn.confirm("masu: the table was edited in the source buffer. Overwrite it?", "&Yes\n&No", 2) ~= 1
  then
    return false
  end
  engine.recalculate(st)
  if st.new and st.nrows == 1 and st.ncols == 1 then
    return self:save_value(first, last)
  end

  -- A new table goes below the cursor line, or in its place if that is blank.
  -- Markdown needs blank lines between a table and the text around it.
  local above, below = {}, {}
  if st.new then
    if st.new.line:find("%S") then
      above = out_fmt == "markdown" and { st.new.line, "" } or { st.new.line }
    elseif out_fmt == "markdown" and first > 1 then
      local previous = vim.api.nvim_buf_get_lines(st.src_buf, first - 2, first - 1, false)[1]
      above = previous:find("%S") and { "" } or {}
    end
    local next_line = vim.api.nvim_buf_get_lines(st.src_buf, last, last + 1, false)[1]
    if out_fmt == "markdown" and next_line and next_line:find("%S") then
      below = { "" }
    end
  end
  st.start_line, st.end_line = first + #above, last

  local rendered_rows = state_mod.get_rendered_rows(st)
  local meta = state_mod.export_metadata(st)

  local out_lines
  if out_fmt == "markdown" then
    local has_sep = true
    if st.format == "markdown" then
      has_sep = st.has_separator
    end
    out_lines = parser.serialize_markdown(rendered_rows, {
      alignments = st.alignments,
      has_separator = has_sep,
      indent = st.indent,
      metadata = meta,
    })
    st.has_separator = has_sep
    -- Inline HTML comment now holds metadata; clear any prior delimited memory cache
    state_mod.set_tsv_cache(st.src_buf, st.start_line, st.is_full_buffer, nil)
  elseif out_fmt == "csv" then
    out_lines = parser.serialize_csv(rendered_rows)
    st.has_separator = false
    state_mod.set_tsv_cache(st.src_buf, st.start_line, st.is_full_buffer, meta)
  elseif out_fmt == "space" then
    local aligned = true
    if st.format == "space" then
      aligned = st.space_aligned
    end
    out_lines = parser.serialize_space(rendered_rows, {
      indent = st.indent,
      space_aligned = aligned,
    })
    st.has_separator = false
    st.space_aligned = aligned
    state_mod.set_tsv_cache(st.src_buf, st.start_line, st.is_full_buffer, meta)
  else
    out_lines = parser.serialize_tsv(rendered_rows)
    st.has_separator = false
    state_mod.set_tsv_cache(st.src_buf, st.start_line, st.is_full_buffer, meta)
  end

  local text = vim.list_extend(vim.list_extend(above, out_lines), below)
  vim.api.nvim_buf_set_lines(st.src_buf, first - 1, last, false, text)
  st.new = nil
  st.format = out_fmt
  st.output_format = out_fmt
  self:track_source(st.start_line, st.start_line + #out_lines - 1)
  return self:finish_save()
end

--- Save a new sheet that has a single cell: insert its value as text at the cursor. Saving again
--- replaces it, and adding cells later still turns it into a table.
---@param first number
---@param last number
---@return boolean ok
function Session:save_value(first, last)
  local st = self.state
  local value = st.cells[1][1].rendered or ""
  local before = st.new.line:sub(1, st.new.col) .. value
  vim.api.nvim_buf_set_lines(st.src_buf, first - 1, last, false, { before .. st.new.line:sub(st.new.col + 1) })
  self:track_source(first, first)
  if value ~= "" and vim.api.nvim_win_is_valid(st.src_win) and vim.api.nvim_win_get_buf(st.src_win) == st.src_buf then
    vim.api.nvim_win_set_cursor(st.src_win, { first, #before - 1 })
  end
  return self:finish_save()
end

--- Write the file and update the modified state.
---@return boolean ok
function Session:finish_save()
  local ok = self:write_source_file()
  self.state.modified = not ok
  self:render()
  self.saved_snap = ok and self.snap or nil
  return ok
end

--- Make :w, :wq, :x and :e work in the spreadsheet buffer, and add :MasuFormat.
function Session:setup_commands()
  vim.api.nvim_create_autocmd("CursorMoved", {
    buffer = self.buf,
    callback = function()
      if vim.api.nvim_get_current_win() == self.win then
        self:sync_cursor()
      end
    end,
  })
  vim.api.nvim_buf_create_user_command(self.buf, "MasuFormat", function(cmd)
    if cmd.args == "" then
      self:choose_output_format()
    else
      self:set_output_format(cmd.args)
    end
  end, {
    nargs = "?",
    complete = function(lead)
      return vim.tbl_filter(function(f)
        return vim.startswith(f, lead)
      end, { "markdown", "csv", "tsv", "space" })
    end,
    desc = "masu: set the format written by :w",
  })
  local name = vim.api.nvim_buf_get_name(self.buf)
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = self.buf,
    nested = true, -- run BufWritePre / BufWritePost (format on save, ...) of the source file
    callback = function(ev)
      if ev.file ~= name and ev.match ~= name then
        vim.notify("masu: use :w without a file name", vim.log.levels.ERROR)
        return
      end
      if self:save() and self.config.close_on_save then
        vim.schedule(function()
          self:close()
        end)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufReadCmd", {
    buffer = self.buf,
    callback = function()
      self:render()
    end,
  })
end

--- Close the spreadsheet scratch window and return focus to the source window.
function Session:close()
  if vim.api.nvim_win_is_valid(self.win) then
    vim.api.nvim_win_close(self.win, true)
  end
  if vim.api.nvim_buf_is_valid(self.buf) then
    pcall(vim.api.nvim_buf_delete, self.buf, { force = true })
  end
  if vim.api.nvim_win_is_valid(self.state.src_win) then
    pcall(vim.api.nvim_set_current_win, self.state.src_win)
  end
end

--- Attach buffer-local keymaps per specification 5.3.
function Session:setup_keymaps()
  self.keys = {}
  local function map(lhs, fn, desc)
    self.keys[#self.keys + 1] = { lhs, desc }
    vim.keymap.set("n", lhs, fn, {
      buffer = self.buf,
      noremap = true,
      silent = true,
      nowait = true,
      desc = "masu: " .. desc,
    })
  end

  --- Map a change that `.` can repeat
  local function change(lhs, fn, desc)
    map(lhs, function()
      local n = vim.v.count1
      self:set_repeat(function()
        fn(n)
      end)
      fn(n)
    end, desc)
  end

  -- Movement, operators (y, d, c) and their shorthands.
  -- Other motions (/, <C-d>, H, mouse, ...) are native: see sync_cursor()
  operators.setup(self, map)

  -- Selection
  map("v", function() self:toggle_selection("cell") end, "Select cells")
  map("<C-v>", function() self:toggle_selection("cell") end, "Select cells")
  map("V", function() self:toggle_selection("row") end, "Select rows")
  map("gV", function() self:toggle_selection("col_all") end, "Select columns")
  map("gv", function() self:reselect() end, "Select the previous area again")
  -- Excel-style shortcuts; terminals send Ctrl+Space as <C-Space> or <C-@>
  map("<C-Space>", function() self:toggle_selection("col_all") end, "Select columns (like Excel)")
  map("<C-@>", function() self:toggle_selection("col_all") end, "Select columns (like Excel)")
  map("<S-Space>", function() self:toggle_selection("row") end, "Select rows (like Excel)")
  map("<Esc>", function() self:clear_selection_mode() end, "Clear selection")

  -- Edit
  -- While selecting, "i" and "a" start a text object (viw, vip, ...)
  for _, lhs in ipairs({ "i", "a" }) do
    map(lhs, function()
      if self.state.selection_mode ~= "none" then
        operators.select_object(self, lhs)
      else
        self:edit_cell()
      end
    end, "Edit cell / text object while selecting")
  end
  map("gi", function() self:edit_inserted(0) end, "Insert a cell here, shifting the row to the right")
  map("ga", function() self:edit_inserted(1) end, "Insert a cell after this one, shifting the row to the right")
  map("A", function()
    if self.state.selection_mode ~= "none" then
      self:fill_range(operators.selection_range(self.state), "end")
    else
      self:edit_prepared(function() self:goto_append() end)
    end
  end, "Enter text after the last non-empty cell of the row / append to every selected cell")
  map("I", function()
    if self.state.selection_mode ~= "none" then
      self:fill_range(operators.selection_range(self.state), "start")
    else
      self:edit_first()
    end
  end, "Edit the first cell of the row from its start / insert in every selected cell")
  map("o", function()
    if self.state.selection_mode == "none" then
      self:set_repeat(function() self:insert_row_below() end)
    end
    self:handle_o()
  end, "Insert row below / swap selection ends")
  change("O", function() self:insert_row_above() end, "Insert row above")

  change("go", function(n) self:insert_columns(1, n) end, "Insert column to the right")
  change("gO", function(n) self:insert_columns(0, n) end, "Insert column to the left")

  -- Paste / Undo
  change("p", function(n) self:paste({ count = n }) end, "Paste (rows: insert below, cells: from the cursor to the right)")
  change("P", function(n) self:paste({ before = true, count = n }) end, "Paste (rows: insert above, cells: to the left, ending at the cursor)")
  change("gp", function(n) self:paste({ shift = true, count = n }) end, "Insert after the cursor, shifting the row (rows: below)")
  change("gP", function(n) self:paste({ before = true, shift = true, count = n }) end, "Insert at the cursor, shifting the row (rows: above)")
  map(".", function() self:repeat_change() end, "Repeat the last change")
  map("u", function() self:undo() end, "Undo")
  map("<C-r>", function() self:redo() end, "Redo")

  -- Number format (decimals: see the > and < operators): behind "g" so that Vim's and the user's own keys stay free
  change("g,", function() self:toggle_comma() end, "Toggle thousands separator")
  change("g%", function() self:toggle_percent() end, "Toggle percent")
  change("g0", function() self:reset_format() end, "Reset number format")

  map("g?", function() self:show_help() end, "Show this help")
end

--- Keep which-key from attaching to spreadsheet buffers. Its buffer-local triggers (e.g. "ya")
--- defeat <nowait>, so `y` would wait for more keys and `yp` could run a global mapping.
local function disable_which_key()
  local config = package.loaded["which-key.config"]
  local ok, fts = pcall(function()
    return config.disable.ft
  end)
  if ok and type(fts) == "table" and not vim.tbl_contains(fts, "masu") then
    table.insert(fts, "masu")
  end
end

--- Accepted values of `split.position`.
M.SPLIT_POSITIONS = {
  bottom = { modifier = "botright" },
  top = { modifier = "topleft" },
  right = { modifier = "botright", vertical = true },
  left = { modifier = "topleft", vertical = true },
}

--- Open a new spreadsheet UI session for the given MasuState.
---@param st MasuState
---@param config table
---@return MasuSession
function M.open(st, config)
  ensure_highlights()
  disable_which_key()
  engine.recalculate(st)

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  local src_name = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(st.src_buf), ":t")
  vim.api.nvim_buf_set_name(buf, string.format("masu://%d/%s", buf, src_name))
  vim.b[buf].completion = false
  vim.bo[buf].filetype = "masu"
  vim.bo[buf].modifiable = false

  local initial_lines = M.build_grid(st)
  local win

  if config.window == "split" then
    local split_cfg = config.split or {}
    local pos = M.SPLIT_POSITIONS[split_cfg.position or "bottom"] or M.SPLIT_POSITIONS.bottom
    local total = pos.vertical and vim.o.columns or (vim.o.lines - vim.o.cmdheight)
    local size = split_cfg.size or 0.5
    if size <= 1 then
      size = total * size
    end
    size = math.max(1, math.floor(size))
    vim.cmd(string.format("%s %d%s", pos.modifier, size, pos.vertical and "vsplit" or "split"))
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
  else
    local geom = compute_float_geometry(initial_lines, config, format_badge(st))
    win = vim.api.nvim_open_win(buf, true, geom)
  end

  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].foldcolumn = "0"
  vim.wo[win].cursorline = false
  vim.wo[win].cursorcolumn = false
  vim.wo[win].wrap = false
  vim.wo[win].spell = false
  vim.wo[win].list = false

  if config.window == "split" then
    vim.wo[win].statusline = string.format(
      " masu.nvim (%s) │ " .. HINTS .. " ",
      format_badge(st)
    )
  end

  local session = setmetatable({
    state = st,
    config = config,
    buf = buf,
    win = win,
    cell_spans = {},
    part_at = M.part_at,
    status_text = "",
    undo_stack = {},
    redo_stack = {},
  }, Session)

  session:track_source(st.start_line, st.end_line)
  session:setup_keymaps()
  session:setup_commands()
  session:render()
  session.saved_snap = session.snap
  return session
end

return M
