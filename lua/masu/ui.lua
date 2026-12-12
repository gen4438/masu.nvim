local engine = require("masu.engine")
local parser = require("masu.parser")
local state_mod = require("masu.state")

local M = {}

local NS = vim.api.nvim_create_namespace("masu_ui")
local hl_initialized = false

local function ensure_highlights()
  if hl_initialized then
    return
  end
  hl_initialized = true
  vim.api.nvim_set_hl(0, "MasuSelection", { link = "Visual", default = true })
  vim.api.nvim_set_hl(0, "MasuActiveCell", { link = "CurSearch", default = true })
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

---@class MasuSession
---@field state MasuState
---@field config table
---@field buf number
---@field win number
---@field cell_spans table<number, table<number, { line: number, start_col: number, end_col: number }>>
---@field status_text string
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
      local text = st.cells[r][c].rendered or ""
      local cw = vim.fn.strdisplaywidth(text)
      if cw > w then
        w = cw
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

  -- Data rows
  for r = 1, st.nrows do
    local line_idx = #lines -- 0-indexed line number in buffer
    local parts = {}
    local byte_pos = 0
    local function push(s)
      parts[#parts + 1] = s
      byte_pos = byte_pos + #s
    end

    push("│ ")
    local rnum_start = byte_pos
    local rnum_str = parser.pad_display(tostring(r), row_num_width, "right")
    push(rnum_str)
    local rnum_end = byte_pos
    header_highlights[#header_highlights + 1] = {
      line = line_idx,
      start_col = rnum_start,
      end_col = rnum_end,
    }
    push(" │")

    cell_spans[r] = {}
    for c = 1, st.ncols do
      push(" ")
      local start_col = byte_pos
      local cell = st.cells[r][c]
      local align = cell_display_align(st, r, c)
      local padded = parser.pad_display(cell.rendered or "", col_widths[c], align)
      push(padded)
      local end_col = byte_pos
      cell_spans[r][c] = {
        line = line_idx,
        start_col = start_col,
        end_col = end_col,
      }
      push(" │")
    end

    lines[#lines + 1] = table.concat(parts)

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
    col_data = "COL:DATA",
    col_all = "COL:ALL",
    all = "ALL",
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
    footer = " i:edit =:formula v/V/C-v:sel +/-/,/%:fmt s:sum w:save W:save-as ZZ:quit q:cancel ",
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
  engine.recalculate(st)

  local lines, cell_spans, border_lines, header_highlights = M.build_grid(st)
  self.cell_spans = cell_spans

  vim.bo[self.buf].modifiable = true
  vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, lines)
  vim.bo[self.buf].modifiable = false

  -- Resize floating window gently if dimensions changed
  if self.config.window ~= "split" and vim.api.nvim_win_is_valid(self.win) then
    local geom = compute_float_geometry(lines, self.config, format_badge(st))
    pcall(vim.api.nvim_win_set_config, self.win, geom)
  elseif self.config.window == "split" and vim.api.nvim_win_is_valid(self.win) then
    vim.wo[self.win].statusline = string.format(
      " masu.nvim (%s) │ i:edit =:formula v/V/C-v:sel +/-/,/%%%%:fmt s:sum w:save W:save-as ZZ:quit q:cancel ",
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

  -- Highlight formula & error cells
  for r = 1, st.nrows do
    for c = 1, st.ncols do
      local cell = st.cells[r][c]
      local span = cell_spans[r][c]
      if cell.rendered and cell.rendered:sub(1, 1) == "#" then
        vim.api.nvim_buf_set_extmark(self.buf, NS, span.line, span.start_col, {
          end_col = span.end_col,
          hl_group = "MasuError",
          priority = 20,
        })
      elseif cell.formula then
        vim.api.nvim_buf_set_extmark(self.buf, NS, span.line, span.start_col, {
          end_col = span.end_col,
          hl_group = "MasuFormula",
          priority = 20,
        })
      end
    end
  end

  -- Highlight selection range (cell inner areas only, never borders or padding)
  local r1, c1, r2, c2 = state_mod.get_selection_bounds(st)
  for r = r1, r2 do
    for c = c1, c2 do
      local span = cell_spans[r][c]
      local is_active = (r == st.cursor.r and c == st.cursor.c)
      vim.api.nvim_buf_set_extmark(self.buf, NS, span.line, span.start_col, {
        end_col = span.end_col,
        hl_group = is_active and "MasuActiveCell" or "MasuSelection",
        priority = is_active and 40 or 30,
      })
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

--- Move cursor by (dr, dc) clamped to table bounds.
---@param dr number
---@param dc number
function Session:move(dr, dc)
  local st = self.state
  st.cursor.r = math.max(1, math.min(st.nrows, st.cursor.r + dr))
  st.cursor.c = math.max(1, math.min(st.ncols, st.cursor.c + dc))
  if st.selection_mode == "none" then
    st.anchor.r = st.cursor.r
    st.anchor.c = st.cursor.c
  end
  self:render()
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
---@param mode "cell"|"row"|"col_data"|"col_all"|"all"
function Session:toggle_selection(mode)
  local st = self.state
  if mode == "all" then
    if st.selection_mode == "all" then
      st.selection_mode = "none"
      st.anchor = { r = st.cursor.r, c = st.cursor.c }
    else
      st.selection_mode = "all"
      st.anchor = { r = 1, c = 1 }
      st.cursor = { r = st.nrows, c = st.ncols }
    end
    self:render()
    return
  end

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

--- Increase or decrease decimal places for all numeric cells in selection.
---@param delta number (+1 or -1)
function Session:adjust_decimals(delta)
  local st = self.state
  local r1, c1, r2, c2 = state_mod.get_selection_bounds(st)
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

--- Prompt user via vim.ui.input to edit the active cell.
---@param formula_mode boolean|nil If true, prefill '=' when cell has no formula
function Session:edit_cell(formula_mode)
  local st = self.state
  local cell = st.cells[st.cursor.r][st.cursor.c]
  local ref = parser.cell_ref(st.cursor.r, st.cursor.c)

  local default_val
  if formula_mode then
    default_val = cell.formula or "="
  else
    default_val = cell.formula or cell.raw or ""
  end

  local prompt = formula_mode and string.format("[%s] Formula: ", ref) or string.format("[%s] Value: ", ref)

  vim.ui.input({
    prompt = prompt,
    default = default_val,
  }, function(input)
    if input == nil then
      if vim.api.nvim_win_is_valid(self.win) then
        vim.api.nvim_set_current_win(self.win)
      end
      return
    end
    self:set_active_cell_value(input)
    if vim.api.nvim_win_is_valid(self.win) then
      vim.api.nvim_set_current_win(self.win)
    end
  end)
end

--- Clear cell values and formulas across the current selection.
function Session:clear_cells()
  local st = self.state
  local r1, c1, r2, c2 = state_mod.get_selection_bounds(st)
  for r = r1, r2 do
    for c = c1, c2 do
      local cell = st.cells[r][c]
      cell.raw = ""
      cell.formula = nil
      cell.decimals = nil
      cell.comma = false
      cell.percent = false
      cell.rendered = ""
    end
  end
  st.modified = true
  self:render()
end

--- Insert / auto-calculate SUM cell(s) at the end (below or right) of the selection.
function Session:auto_sum()
  local st = self.state
  local r1, c1, r2, c2 = state_mod.get_selection_bounds(st)

  -- Case 1: Single cell selected -> look upward, then leftward for contiguous numeric cells
  if r1 == r2 and c1 == c2 then
    local cr, cc = r1, c1
    local cur_cell = st.cells[cr][cc]
    local cur_is_empty = (cur_cell.raw == "" and cur_cell.formula == nil)

    -- Try contiguous numeric cells above
    local top_r = nil
    local bottom_r = cur_is_empty and (cr - 1) or cr
    if bottom_r >= 1 and engine.parse_number(st.cells[bottom_r][cc].raw) ~= nil then
      top_r = bottom_r
      while top_r > 1 and engine.parse_number(st.cells[top_r - 1][cc].raw) ~= nil do
        top_r = top_r - 1
      end
      local target_r = cur_is_empty and cr or (cr + 1)
      if target_r > st.nrows then
        state_mod.insert_row(st, st.nrows + 1)
      end
      local range_str = parser.cell_ref(top_r, cc) .. ":" .. parser.cell_ref(bottom_r, cc)
      st.cells[target_r][cc].formula = "=SUM(" .. range_str .. ")"
      st.cursor = { r = target_r, c = cc }
      st.anchor = { r = target_r, c = cc }
      st.selection_mode = "none"
      st.modified = true
      self:render()
      return
    end

    -- Try contiguous numeric cells to the left
    local left_c = nil
    local right_c = cur_is_empty and (cc - 1) or cc
    if right_c >= 1 and engine.parse_number(st.cells[cr][right_c].raw) ~= nil then
      left_c = right_c
      while left_c > 1 and engine.parse_number(st.cells[cr][left_c - 1].raw) ~= nil do
        left_c = left_c - 1
      end
      local target_c = cur_is_empty and cc or (cc + 1)
      if target_c > st.ncols then
        state_mod.append_column(st)
      end
      local range_str = parser.cell_ref(cr, left_c) .. ":" .. parser.cell_ref(cr, right_c)
      st.cells[cr][target_c].formula = "=SUM(" .. range_str .. ")"
      st.cursor = { r = cr, c = target_c }
      st.anchor = { r = cr, c = target_c }
      st.selection_mode = "none"
      st.modified = true
      self:render()
      return
    end

    vim.notify("masu: no numeric cells found to SUM", vim.log.levels.WARN)
    return
  end

  -- Case 2: Single-row multi-column selection -> insert SUM to the right
  if r1 == r2 and c1 < c2 then
    local target_c = c2 + 1
    if target_c > st.ncols then
      state_mod.append_column(st)
    end
    local range_str = parser.cell_ref(r1, c1) .. ":" .. parser.cell_ref(r2, c2)
    st.cells[r1][target_c].formula = "=SUM(" .. range_str .. ")"
    st.cursor = { r = r1, c = target_c }
    st.anchor = { r = r1, c = target_c }
    st.selection_mode = "none"
    st.modified = true
    self:render()
    return
  end

  -- Case 3: Multi-row (single-column or 2D block) -> insert SUM below each selected column
  local target_r = r2 + 1
  if target_r > st.nrows then
    state_mod.insert_row(st, st.nrows + 1)
  end
  for c = c1, c2 do
    local range_str = parser.cell_ref(r1, c) .. ":" .. parser.cell_ref(r2, c)
    st.cells[target_r][c].formula = "=SUM(" .. range_str .. ")"
  end
  st.cursor = { r = target_r, c = c1 }
  st.anchor = { r = target_r, c = c1 }
  st.selection_mode = "none"
  st.modified = true
  self:render()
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

--- Delete current row (or all selected rows in row selection mode).
function Session:delete_row()
  local st = self.state
  if st.selection_mode == "row" then
    local r1, _, r2, _ = state_mod.get_selection_bounds(st)
    for _ = r1, r2 do
      state_mod.delete_row(st, r1)
    end
    st.cursor.r = math.min(r1, st.nrows)
  else
    state_mod.delete_row(st, st.cursor.r)
  end
  st.selection_mode = "none"
  st.anchor = { r = st.cursor.r, c = st.cursor.c }
  self:render()
end

--- Change output format used when writing back to the source buffer.
---@param fmt string
---@return boolean ok
function Session:set_output_format(fmt)
  local norm = parser.normalize_format(fmt)
  if not norm then
    vim.notify("masu: unsupported format: " .. tostring(fmt), vim.log.levels.WARN)
    return false
  end
  self.state.output_format = norm
  self:render()
  return true
end

--- Prompt user via vim.ui.select to pick output format (optionally saving immediately).
---@param and_save boolean
function Session:choose_output_format(and_save)
  local st = self.state
  local all_formats = { "markdown", "csv", "tsv", "space" }

  -- Put "markdown" first when editing inside a Markdown buffer, otherwise current output format
  local preferred = st.output_format or st.format
  if vim.api.nvim_buf_is_valid(st.src_buf) then
    local ft = (vim.bo[st.src_buf].filetype or ""):lower()
    local name = (vim.api.nvim_buf_get_name(st.src_buf) or ""):lower()
    if (ft == "markdown" or name:match("%.md$") or name:match("%.markdown$")) and st.format ~= "markdown" then
      preferred = "markdown"
    end
  end

  local choices = { preferred }
  for _, f in ipairs(all_formats) do
    if f ~= preferred then
      choices[#choices + 1] = f
    end
  end

  local labels = {
    markdown = "markdown (Markdown table)",
    csv = "csv (comma-separated)",
    tsv = "tsv (tab-separated)",
    space = "space (space-separated)",
  }

  vim.ui.select(choices, {
    prompt = and_save and "Write back as format:" or "Set output format:",
    format_item = function(item)
      local tag = (item == (st.output_format or st.format)) and " [current]" or ""
      return (labels[item] or item) .. tag
    end,
  }, function(choice)
    if not choice then
      if vim.api.nvim_win_is_valid(self.win) then
        vim.api.nvim_set_current_win(self.win)
      end
      return
    end
    st.output_format = choice
    if and_save then
      if self:save(choice) and self.config.close_on_save then
        self:close()
        return
      end
    else
      self:render()
    end
    if vim.api.nvim_win_is_valid(self.win) then
      vim.api.nvim_set_current_win(self.win)
    end
  end)
end

--- Write serialized table back to the source buffer in a single nvim_buf_set_lines call.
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

  engine.recalculate(st)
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

  vim.api.nvim_buf_set_lines(st.src_buf, st.start_line - 1, st.end_line, false, out_lines)
  st.format = out_fmt
  st.output_format = out_fmt
  st.end_line = st.start_line + #out_lines - 1
  st.modified = false
  self:render()
  return true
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
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, {
      buffer = self.buf,
      noremap = true,
      silent = true,
      nowait = true,
      desc = "masu: " .. desc,
    })
  end

  -- Movement
  map("h", function() self:move(0, -1) end, "Move left")
  map("j", function() self:move(1, 0) end, "Move down")
  map("k", function() self:move(-1, 0) end, "Move up")
  map("l", function() self:move(0, 1) end, "Move right")
  map("<Left>", function() self:move(0, -1) end, "Move left")
  map("<Down>", function() self:move(1, 0) end, "Move down")
  map("<Up>", function() self:move(-1, 0) end, "Move up")
  map("<Right>", function() self:move(0, 1) end, "Move right")
  map("<Tab>", function() self:move(0, 1) end, "Next cell")
  map("<S-Tab>", function() self:move(0, -1) end, "Previous cell")
  map("0", function() self:jump(nil, 1) end, "First column")
  map("$", function() self:jump(nil, self.state.ncols) end, "Last column")
  map("gg", function() self:jump(1, nil) end, "First row")
  map("G", function() self:jump(self.state.nrows, nil) end, "Last row")

  -- Selection
  map("v", function() self:toggle_selection("cell") end, "Toggle cell range selection")
  map("V", function() self:toggle_selection("row") end, "Toggle row selection")
  map("<C-v>", function() self:toggle_selection("col_data") end, "Toggle column data selection")
  map("gV", function() self:toggle_selection("col_all") end, "Toggle full column selection")
  map("ga", function() self:toggle_selection("all") end, "Select entire table")
  map("o", function() self:handle_o() end, "Swap selection anchor/cursor or insert row below")
  map("<Esc>", function() self:clear_selection_mode() end, "Clear selection")

  -- Formatting
  map("+", function() self:adjust_decimals(1) end, "Increase decimals")
  map("-", function() self:adjust_decimals(-1) end, "Decrease decimals")
  map(",", function() self:toggle_comma() end, "Toggle comma separator")
  map("%", function() self:toggle_percent() end, "Toggle percent format")
  map("r", function() self:reset_format() end, "Reset formatting")

  -- Edit / Calculate
  map("i", function() self:edit_cell(false) end, "Edit cell")
  map("<CR>", function() self:edit_cell(false) end, "Edit cell")
  map("=", function() self:edit_cell(true) end, "Enter formula")
  map("s", function() self:auto_sum() end, "Auto SUM")
  map("x", function() self:clear_cells() end, "Clear selected cells")

  -- Row operations
  map("O", function() self:insert_row_above() end, "Insert row above")
  map("dd", function() self:delete_row() end, "Delete current row")

  -- Save / Exit
  local function save_action()
    if self:save() and self.config.close_on_save then
      self:close()
    end
  end
  map("w", save_action, "Write back to source buffer")
  map("<C-s>", save_action, "Write back to source buffer")
  map("W", function() self:choose_output_format(true) end, "Write back with chosen output format")
  map("gf", function() self:choose_output_format(false) end, "Change output format")
  map("ZZ", function()
    if self:save() then
      self:close()
    end
  end, "Write back and quit")
  map("q", function() self:close() end, "Quit without writing")
end

--- Open a new spreadsheet UI session for the given MasuState.
---@param st MasuState
---@param config table
---@return MasuSession
function M.open(st, config)
  ensure_highlights()
  engine.recalculate(st)

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "masu"
  vim.bo[buf].modifiable = false

  local initial_lines = M.build_grid(st)
  local win

  if config.window == "split" then
    local split_cfg = config.split or {}
    local pos = split_cfg.position or "botright"
    local height = split_cfg.height or math.min(math.max(6, #initial_lines + 2), math.floor(vim.o.lines * 0.5))
    vim.cmd(string.format("%s %dsplit", pos, height))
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
      " masu.nvim (%s) │ i:edit =:formula v/V/C-v:sel +/-/,/%%%%:fmt s:sum w:save W:save-as ZZ:quit q:cancel ",
      format_badge(st)
    )
  end

  local session = setmetatable({
    state = st,
    config = config,
    buf = buf,
    win = win,
    cell_spans = {},
    status_text = "",
  }, Session)

  session:setup_keymaps()
  session:render()
  return session
end

return M
