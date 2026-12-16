local parser = require("masu.parser")
local state_mod = require("masu.state")
local ui = require("masu.ui")

local M = {}

---@class masu.FloatConfig
---@field border? "none"|"single"|"double"|"rounded"|"solid"|"shadow"|string[]
---@field max_width_ratio? number  -- 0-1
---@field max_height_ratio? number -- 0-1

---@class masu.SplitConfig
---@field position? "bottom"|"top"|"left"|"right"
---@field size? number -- up to 1: fraction of the screen, above 1: number of lines/columns

---@class masu.Config
---@field window? "split"|"float"
---@field close_on_save? boolean
---@field output_format? "markdown"|"tsv"|"csv"|"space"
---@field metadata_comment? boolean
---@field float? masu.FloatConfig
---@field split? masu.SplitConfig

---@type masu.Config
local default_config = {
  window = "split", -- "split" | "float"
  close_on_save = false,
  output_format = nil, -- nil keeps input format; or "markdown"|"tsv"|"csv"|"space"
  metadata_comment = false, -- true: keep formulas and formats in an HTML comment below Markdown tables
  float = {
    border = "rounded",
    max_width_ratio = 0.9,
    max_height_ratio = 0.85,
  },
  split = {
    position = "bottom", -- "bottom" | "top" | "left" | "right"
    size = 0.5, -- up to 1: fraction of the screen, above 1: number of lines/columns
  },
}

M.config = vim.deepcopy(default_config)

--- Configure masu.nvim options.
---@param opts masu.Config|nil
function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", vim.deepcopy(default_config), opts or {})

  local function check(name, tbl, key, allowed)
    if not vim.tbl_contains(allowed, tbl[key]) then
      vim.notify(
        string.format("masu: invalid %s: %s (expected: %s)", name, vim.inspect(tbl[key]), table.concat(allowed, ", ")),
        vim.log.levels.WARN
      )
      tbl[key] = vim.tbl_get(default_config, unpack(vim.split(name, ".", { plain = true })))
    end
  end
  check("window", M.config, "window", { "split", "float" })
  check("split.position", M.config.split, "position", { "bottom", "top", "left", "right" })
  if type(M.config.split.size) ~= "number" or M.config.split.size <= 0 then
    vim.notify("masu: invalid split.size (expected: a positive number)", vim.log.levels.WARN)
    M.config.split.size = default_config.split.size
  end
end

-- Filetypes whose whole buffer may be a table. Anything else (prose, code) is never opened as one.
local TABLE_FILETYPES = { [""] = true, text = true, csv = true, tsv = true }

--- Create a table at the cursor. Nothing is inserted until it is saved; a single cell is then
--- inserted as plain text after the cursor, anything larger as a table below the cursor line.
---@param opts table|nil { rows?: number, cols?: number, format?: string, bufnr?: number, win?: number }
---@return MasuSession|nil
function M.new(opts)
  opts = opts or {}
  local buf = opts.bufnr or vim.api.nvim_get_current_buf()
  local win = opts.win or vim.api.nvim_get_current_win()
  local ft = vim.bo[buf].filetype
  local requested = opts.format or M.config.output_format
  local format = parser.normalize_format(requested or ((ft == "csv" or ft == "tsv") and ft or "markdown"))
  if not format then
    vim.notify("masu: unsupported format: " .. requested .. " (expected: markdown, tsv, csv, space)", vim.log.levels.WARN)
    return nil
  end

  local pos = vim.api.nvim_win_get_cursor(win)
  local line = vim.api.nvim_buf_get_lines(buf, pos[1] - 1, pos[1], false)[1]
  local rows, alignments = {}, {}
  for r = 1, math.max(1, opts.rows or 1) do
    rows[r] = {}
    for c = 1, math.max(1, opts.cols or 1) do
      rows[r][c] = ""
      alignments[c] = "default"
    end
  end
  local st = state_mod.from_detection(buf, win, {
    format = format,
    start_line = pos[1],
    end_line = pos[1],
    parsed = { rows = rows, alignments = alignments, has_separator = format == "markdown", space_aligned = true },
  })
  st.new = {
    line = line,
    col = line == "" and 0 or math.min(#line, pos[2] + 1 + vim.str_utf_end(line, math.min(#line, pos[2] + 1))),
  }

  local session = ui.open(st, M.config)
  session:edit_cell()
  return session
end

--- Open the Markdown table, TSV, CSV, or space-delimited table in spreadsheet mode.
---@param opts table|nil { range?: number, line1?: number, line2?: number, bufnr?: number, win?: number, cursor_line?: number, format?: string, output_format?: string }
---@return MasuSession|nil
function M.open(opts)
  opts = opts or {}
  local src_buf = opts.bufnr or vim.api.nvim_get_current_buf()
  local src_win = opts.win or vim.api.nvim_get_current_win()

  local out_fmt = nil
  local raw_out = opts.output_format
  if raw_out == nil or raw_out == "" then
    raw_out = M.config.output_format
  end
  if raw_out ~= nil and raw_out ~= "" then
    out_fmt = parser.normalize_format(raw_out)
    if not out_fmt then
      vim.notify(
        "masu: unsupported output format: " .. tostring(raw_out) .. " (expected: markdown, tsv, csv, space)",
        vim.log.levels.WARN
      )
      return nil
    end
  end

  local detection, err = parser.detect_and_parse(src_buf, opts)
  local whole_buffer = detection and detection.format ~= "markdown" and (not opts.range or opts.range == 0)
  if
    (whole_buffer and (opts.format or "") == "" and not TABLE_FILETYPES[vim.bo[src_buf].filetype])
    or (not detection and parser.normalize_format(opts.format or "") == "markdown")
  then
    return M.new({ bufnr = src_buf, win = src_win, format = out_fmt })
  end
  if not detection then
    vim.notify("masu: " .. (err or "failed to detect table"), vim.log.levels.WARN)
    return nil
  end

  local is_full_buffer = (not opts.range or opts.range == 0) and (detection.format ~= "markdown")
  local st = state_mod.from_detection(src_buf, src_win, detection, {
    is_full_buffer = is_full_buffer,
    output_format = out_fmt or detection.format,
  })

  return ui.open(st, M.config)
end

return M
