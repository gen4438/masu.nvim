local parser = require("masu.parser")
local state_mod = require("masu.state")
local ui = require("masu.ui")

local M = {}

local default_config = {
  window = "float", -- "float" | "split"
  close_on_save = false,
  output_format = nil, -- nil keeps input format; or "markdown"|"tsv"|"csv"|"space"
  float = {
    border = "rounded",
    max_width_ratio = 0.9,
    max_height_ratio = 0.85,
  },
  split = {
    position = "botright",
    height = nil,
  },
}

M.config = vim.deepcopy(default_config)

--- Configure masu.nvim options.
---@param opts table|nil
function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", vim.deepcopy(default_config), opts or {})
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
