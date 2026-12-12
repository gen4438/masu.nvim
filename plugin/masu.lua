if vim.g.loaded_masu then
  return
end
vim.g.loaded_masu = 1

vim.api.nvim_create_user_command("MasuNew", function(opts)
  local args = {}
  for _, arg in ipairs(opts.fargs) do
    local rows, cols = arg:match("^(%d+)[xX](%d+)$")
    if rows then
      args.rows, args.cols = tonumber(rows), tonumber(cols)
    else
      args.format = arg
    end
  end
  require("masu").new(args)
end, {
  nargs = "*",
  complete = function(arg_lead)
    return vim.tbl_filter(function(item)
      return vim.startswith(item, arg_lead)
    end, { "markdown", "tsv", "csv", "space", "3x3" })
  end,
  desc = "Create a table at the cursor (:MasuNew [{rows}x{cols}] [format])",
})

vim.api.nvim_create_user_command("MasuOpen", function(opts)
  local in_fmt = nil
  local out_fmt = nil
  local positional = {}

  for _, arg in ipairs(opts.fargs) do
    local to_val = arg:match("^to=(.+)$")
    if to_val then
      out_fmt = to_val
    else
      positional[#positional + 1] = arg
    end
  end

  if positional[1] and positional[1]:lower() ~= "auto" then
    in_fmt = positional[1]
  end
  if positional[2] and not out_fmt then
    out_fmt = positional[2]
  end

  require("masu").open({
    range = opts.range,
    line1 = opts.line1,
    line2 = opts.line2,
    format = in_fmt,
    output_format = out_fmt,
  })
end, {
  range = true,
  nargs = "*",
  complete = function(arg_lead, cmd_line)
    local parts = vim.split(cmd_line:sub(1, #cmd_line - #arg_lead), "%s+", { trimempty = true })
    local candidates
    if #parts <= 1 then
      candidates = {
        "markdown",
        "tsv",
        "csv",
        "space",
        "auto",
        "to=markdown",
        "to=csv",
        "to=tsv",
        "to=space",
      }
    else
      candidates = { "markdown", "tsv", "csv", "space" }
    end
    return vim.tbl_filter(function(item)
      return vim.startswith(item, arg_lead)
    end, candidates)
  end,
  desc = "Open table in masu spreadsheet mode (:MasuOpen [in_fmt|auto|to=out_fmt] [out_fmt])",
})
