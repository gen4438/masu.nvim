local M = {}

--- Lines of a cell. Tables have one line per row, so a line break is stored as the two characters "\\n".
---@param text string
---@return string[]
function M.cell_lines(text)
  return vim.split(text, "\\n", { plain = true })
end

--- Inverse of cell_lines().
---@param lines string[]
---@return string
function M.join_cell_lines(lines)
  return table.concat(lines, "\\n")
end

--- Convert 1-based column index to Excel-style letters (1 -> "A", 27 -> "AA").
---@param col number
---@return string
function M.col_to_letters(col)
  local s = ""
  local n = col
  while n > 0 do
    local rem = (n - 1) % 26
    s = string.char(65 + rem) .. s
    n = math.floor((n - 1) / 26)
  end
  return s
end

--- Convert Excel-style column letters to 1-based column index ("A" -> 1, "AA" -> 27).
---@param letters string
---@return number|nil
function M.letters_to_col(letters)
  if type(letters) ~= "string" or #letters == 0 then
    return nil
  end
  local upper = letters:upper()
  local col = 0
  for i = 1, #upper do
    local b = upper:byte(i)
    if b < 65 or b > 90 then
      return nil
    end
    col = col * 26 + (b - 64)
  end
  return col
end

--- Build A1-style cell reference from 1-based row and col.
---@param row number
---@param col number
---@return string
function M.cell_ref(row, col)
  return M.col_to_letters(col) .. tostring(row)
end

--- "C2:C4", or "C2" for a single cell.
---@return string
function M.range_ref(r1, c1, r2, c2)
  local ref = M.cell_ref(r1, c1)
  if r1 == r2 and c1 == c2 then
    return ref
  end
  return ref .. ":" .. M.cell_ref(r2, c2)
end

--- Parse A1-style cell reference into 1-based row, col.
---@param ref string
---@return number|nil, number|nil
function M.parse_cell_ref(ref)
  if type(ref) ~= "string" then
    return nil, nil
  end
  local letters, digits = ref:match("^([A-Za-z]+)(%d+)$")
  if not letters or not digits then
    return nil, nil
  end
  local col = M.letters_to_col(letters)
  local row = tonumber(digits)
  if not col or not row or row < 1 then
    return nil, nil
  end
  return row, col
end

--- Check if a line looks like a Markdown table row (starts with optional spaces + '|').
---@param line string|nil
---@return boolean
function M.is_markdown_table_line(line)
  if type(line) ~= "string" then
    return false
  end
  return line:match("^%s*|") ~= nil
end

--- Check if a line is a masu metadata HTML comment and return decoded table if so.
---@param line string|nil
---@return table|nil
function M.parse_metadata_comment(line)
  if type(line) ~= "string" then
    return nil
  end
  local json_str = line:match("^%s*<!%-%-%s*masu:%s*(.-)%s*%-%->%s*$")
  if not json_str or json_str == "" then
    return nil
  end
  local ok, decoded = pcall(vim.json.decode, json_str)
  if ok and type(decoded) == "table" then
    return decoded
  end
  return nil
end

--- Format metadata table as a masu HTML comment line. Returns nil if metadata is empty.
---@param meta table|nil
---@param indent string|nil
---@return string|nil
function M.format_metadata_comment(meta, indent)
  if type(meta) ~= "table" or next(meta) == nil then
    return nil
  end
  local ok, encoded = pcall(vim.json.encode, meta)
  if not ok or not encoded then
    return nil
  end
  -- Prevent prematurely closing HTML comments if raw content contains "-->"
  encoded = encoded:gsub("%-%->", "--\\u003e")
  return (indent or "") .. "<!-- masu: " .. encoded .. " -->"
end

--- Split a Markdown table row into trimmed cell strings, respecting escaped pipes `\|`.
---@param line string
---@return string[]
function M.split_markdown_row(line)
  local trimmed = line:match("^%s*(.-)%s*$")
  if trimmed:sub(1, 1) == "|" then
    trimmed = trimmed:sub(2)
  end
  -- Remove trailing unescaped '|'
  if trimmed:sub(-1) == "|" then
    local backslashes = 0
    local i = #trimmed - 1
    while i >= 1 and trimmed:sub(i, i) == "\\" do
      backslashes = backslashes + 1
      i = i - 1
    end
    if backslashes % 2 == 0 then
      trimmed = trimmed:sub(1, -2)
    end
  end

  local cells = {}
  local buf = {}
  local i = 1
  local len = #trimmed
  while i <= len do
    local ch = trimmed:sub(i, i)
    if ch == "\\" and i < len and trimmed:sub(i + 1, i + 1) == "|" then
      buf[#buf + 1] = "|"
      i = i + 2
    elseif ch == "|" then
      local raw_cell = table.concat(buf)
      cells[#cells + 1] = raw_cell:match("^%s*(.-)%s*$")
      buf = {}
      i = i + 1
    else
      buf[#buf + 1] = ch
      i = i + 1
    end
  end
  local last_cell = table.concat(buf)
  cells[#cells + 1] = last_cell:match("^%s*(.-)%s*$")
  return cells
end

--- Escape unescaped pipes in a cell string for Markdown table output.
---@param text string
---@return string
local function escape_markdown_cell(text)
  return (text:gsub("|", "\\|"))
end

--- Check if a split Markdown row is a separator row and return alignments if so.
---@param cells string[]
---@return string[]|nil alignments ("default"|"left"|"right"|"center")
function M.parse_separator_row(cells)
  if #cells == 0 then
    return nil
  end
  local alignments = {}
  for _, cell in ipairs(cells) do
    local left_colon, dashes, right_colon = cell:match("^(:?)(%-+)(:?)$")
    if not dashes or #dashes < 1 then
      return nil
    end
    if left_colon == ":" and right_colon == ":" then
      alignments[#alignments + 1] = "center"
    elseif right_colon == ":" then
      alignments[#alignments + 1] = "right"
    elseif left_colon == ":" then
      alignments[#alignments + 1] = "left"
    else
      alignments[#alignments + 1] = "default"
    end
  end
  return alignments
end

--- Parse Markdown table lines (optionally ending with a metadata comment).
---@param lines string[]
---@return table parsed { format="markdown", rows=string[][], alignments=string[], has_separator=boolean, indent=string, metadata=table|nil }
function M.parse_markdown(lines)
  local indent = ""
  if #lines > 0 then
    indent = lines[1]:match("^(%s*)") or ""
  end

  local metadata = nil
  local table_lines = {}
  for idx, line in ipairs(lines) do
    if idx == #lines then
      local parsed_meta = M.parse_metadata_comment(line)
      if parsed_meta then
        metadata = parsed_meta
        break
      end
    end
    table_lines[#table_lines + 1] = line
  end

  local rows = {}
  local alignments = nil
  local has_separator = false
  local max_cols = 0

  for idx, line in ipairs(table_lines) do
    local cells = M.split_markdown_row(line)
    if idx == 2 and not has_separator then
      local sep = M.parse_separator_row(cells)
      if sep then
        alignments = sep
        has_separator = true
        if #sep > max_cols then
          max_cols = #sep
        end
      else
        rows[#rows + 1] = cells
        if #cells > max_cols then
          max_cols = #cells
        end
      end
    else
      rows[#rows + 1] = cells
      if #cells > max_cols then
        max_cols = #cells
      end
    end
  end

  if #rows == 0 then
    rows = { { "" } }
    max_cols = math.max(max_cols, 1)
  end
  if max_cols < 1 then
    max_cols = 1
  end

  alignments = alignments or {}
  for c = 1, max_cols do
    alignments[c] = alignments[c] or "default"
  end

  for _, row in ipairs(rows) do
    for c = #row + 1, max_cols do
      row[c] = ""
    end
  end

  return {
    format = "markdown",
    rows = rows,
    alignments = alignments,
    has_separator = has_separator,
    indent = indent,
    metadata = metadata,
  }
end

--- Split a TSV line by literal tab characters, preserving empty trailing fields.
---@param line string
---@return string[]
function M.split_tsv_line(line)
  local fields = {}
  local pos = 1
  while true do
    local tab_pos = line:find("\t", pos, true)
    if not tab_pos then
      fields[#fields + 1] = line:sub(pos)
      break
    end
    fields[#fields + 1] = line:sub(pos, tab_pos - 1)
    pos = tab_pos + 1
  end
  return fields
end

--- Parse TSV lines into normalized string rows.
---@param lines string[]
---@return table parsed { format="tsv", rows=string[][], alignments=string[], has_separator=false, indent="" }
function M.parse_tsv(lines)
  local rows = {}
  local max_cols = 1

  for _, line in ipairs(lines) do
    local fields = M.split_tsv_line(line)
    if #fields > max_cols then
      max_cols = #fields
    end
    rows[#rows + 1] = fields
  end

  if #rows == 0 then
    rows = { { "" } }
  end

  local alignments = {}
  for c = 1, max_cols do
    alignments[c] = "default"
  end
  for _, row in ipairs(rows) do
    for c = #row + 1, max_cols do
      row[c] = ""
    end
  end

  return {
    format = "tsv",
    rows = rows,
    alignments = alignments,
    has_separator = false,
    indent = "",
    metadata = nil,
  }
end

--- Split a CSV line per RFC 4180 (supports double-quoted fields and `""` escapes).
---@param line string
---@return string[]
function M.split_csv_line(line)
  local fields = {}
  local i = 1
  local len = #line

  if len == 0 then
    return { "" }
  end

  while true do
    if i > len then
      fields[#fields + 1] = ""
      break
    end

    if line:sub(i, i) == '"' then
      -- Quoted field
      i = i + 1
      local buf = {}
      while i <= len do
        local ch = line:sub(i, i)
        if ch == '"' then
          if i < len and line:sub(i + 1, i + 1) == '"' then
            buf[#buf + 1] = '"'
            i = i + 2
          else
            i = i + 1
            break
          end
        else
          buf[#buf + 1] = ch
          i = i + 1
        end
      end
      fields[#fields + 1] = table.concat(buf)
      -- Advance past optional spaces up to comma or end of line
      while i <= len and line:sub(i, i) ~= "," do
        i = i + 1
      end
      if i > len then
        break
      end
      -- Consume comma; if comma is the last character, loop emits trailing empty field
      i = i + 1
    else
      -- Unquoted field
      local comma_pos = line:find(",", i, true)
      if not comma_pos then
        fields[#fields + 1] = line:sub(i)
        break
      end
      fields[#fields + 1] = line:sub(i, comma_pos - 1)
      i = comma_pos + 1
    end
  end

  return fields
end

--- Parse CSV lines into normalized string rows.
---@param lines string[]
---@return table parsed { format="csv", rows=string[][], alignments=string[], has_separator=false, indent="" }
function M.parse_csv(lines)
  local rows = {}
  local max_cols = 1

  for _, line in ipairs(lines) do
    local fields = M.split_csv_line(line)
    if #fields > max_cols then
      max_cols = #fields
    end
    rows[#rows + 1] = fields
  end

  if #rows == 0 then
    rows = { { "" } }
  end

  local alignments = {}
  for c = 1, max_cols do
    alignments[c] = "default"
  end
  for _, row in ipairs(rows) do
    for c = #row + 1, max_cols do
      row[c] = ""
    end
  end

  return {
    format = "csv",
    rows = rows,
    alignments = alignments,
    has_separator = false,
    indent = "",
    metadata = nil,
  }
end

--- Split a space-delimited line into fields (supports double-quoted fields and `""` escapes).
---@param line string
---@return string[]
function M.split_space_line(line)
  local fields = {}
  local i = 1
  local len = #line

  while i <= len do
    -- Skip spaces
    while i <= len and line:sub(i, i) == " " do
      i = i + 1
    end
    if i > len then
      break
    end

    if line:sub(i, i) == '"' then
      -- Quoted token
      i = i + 1
      local buf = {}
      while i <= len do
        local ch = line:sub(i, i)
        if ch == '"' then
          if i < len and line:sub(i + 1, i + 1) == '"' then
            buf[#buf + 1] = '"'
            i = i + 2
          else
            i = i + 1
            break
          end
        else
          buf[#buf + 1] = ch
          i = i + 1
        end
      end
      fields[#fields + 1] = table.concat(buf)
    else
      local start_i = i
      while i <= len and line:sub(i, i) ~= " " do
        i = i + 1
      end
      fields[#fields + 1] = line:sub(start_i, i - 1)
    end
  end

  if #fields == 0 then
    return { "" }
  end
  return fields
end

--- Compute common leading space indentation across non-empty lines.
---@param lines string[]
---@return string
local function common_space_indent(lines)
  local min_indent = nil
  for _, line in ipairs(lines) do
    if line:match("%S") then
      local spaces = line:match("^( *)") or ""
      if min_indent == nil or #spaces < #min_indent then
        min_indent = spaces
      end
    end
  end
  return min_indent or ""
end

--- Parse space-delimited lines into normalized string rows.
---@param lines string[]
---@return table parsed { format="space", rows=string[][], alignments=string[], has_separator=false, indent=string, space_aligned=boolean }
function M.parse_space(lines)
  local indent = common_space_indent(lines)
  local rows = {}
  local max_cols = 1
  local space_aligned = false

  for _, line in ipairs(lines) do
    local body = (#indent > 0 and line:sub(1, #indent) == indent) and line:sub(#indent + 1) or line
    local trimmed = body:match("^ *(.-) *$")
    -- Detect whether source lines use multi-space column alignment (2+ spaces outside quotes)
    if not space_aligned then
      local in_q = false
      local run = 0
      for i = 1, #trimmed do
        local ch = trimmed:sub(i, i)
        if ch == '"' then
          in_q = not in_q
          run = 0
        elseif not in_q and ch == " " then
          run = run + 1
          if run >= 2 then
            space_aligned = true
            break
          end
        else
          run = 0
        end
      end
    end

    local fields = M.split_space_line(trimmed)
    if #fields > max_cols then
      max_cols = #fields
    end
    rows[#rows + 1] = fields
  end

  if #rows == 0 then
    rows = { { "" } }
  end

  local alignments = {}
  for c = 1, max_cols do
    alignments[c] = "default"
  end
  for _, row in ipairs(rows) do
    for c = #row + 1, max_cols do
      row[c] = ""
    end
  end

  return {
    format = "space",
    rows = rows,
    alignments = alignments,
    has_separator = false,
    indent = indent,
    space_aligned = space_aligned,
    metadata = nil,
  }
end

--- Normalize user-provided format string.
---@param fmt string|nil
---@return "markdown"|"tsv"|"csv"|"space"|nil
function M.normalize_format(fmt)
  if type(fmt) ~= "string" or fmt == "" then
    return nil
  end
  local lower = fmt:lower()
  if lower == "markdown" or lower == "md" then
    return "markdown"
  elseif lower == "tsv" then
    return "tsv"
  elseif lower == "csv" then
    return "csv"
  elseif lower == "space" or lower == "ssv" then
    return "space"
  end
  return nil
end

--- Check if all numbers in a list are identical and >= 2.
---@param counts number[]
---@return boolean
local function is_consistent_multi_col(counts)
  if #counts == 0 or counts[1] < 2 then
    return false
  end
  for i = 2, #counts do
    if counts[i] ~= counts[1] then
      return false
    end
  end
  return true
end

--- Detect delimited format ("tsv" | "csv" | "space") from buffer metadata and line contents.
---@param bufnr number
---@param lines string[]
---@return "tsv"|"csv"|"space"
function M.detect_delimited_format(bufnr, lines)
  local ft = ""
  local name = ""
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    ft = (vim.bo[bufnr].filetype or ""):lower()
    name = (vim.api.nvim_buf_get_name(bufnr) or ""):lower()
  end

  local ft_hint = nil
  if ft == "csv" or name:match("%.csv$") then
    ft_hint = "csv"
  elseif ft == "tsv" or name:match("%.tsv$") then
    ft_hint = "tsv"
  end

  local non_empty = 0
  local tab_lines = 0
  local comma_lines = 0
  local space_lines = 0
  local comma_cols = {}
  local space_cols = {}

  for _, line in ipairs(lines) do
    if line:match("%S") then
      non_empty = non_empty + 1
      if line:find("\t", 1, true) then
        tab_lines = tab_lines + 1
      end
      local cfields = M.split_csv_line(line)
      comma_cols[#comma_cols + 1] = #cfields
      if #cfields > 1 then
        comma_lines = comma_lines + 1
      end
      local sfields = M.split_space_line(line)
      space_cols[#space_cols + 1] = #sfields
      if #sfields > 1 then
        space_lines = space_lines + 1
      end
    end
  end

  if ft_hint == "tsv" and tab_lines > 0 then
    return "tsv"
  end
  if ft_hint == "csv" and comma_lines > 0 then
    return "csv"
  end

  if tab_lines > 0 then
    if comma_lines == 0 then
      return "tsv"
    end
    if ft_hint == "csv" and tab_lines < comma_lines then
      return "csv"
    end
    if tab_lines >= comma_lines or tab_lines >= non_empty * 0.5 then
      return "tsv"
    end
  end

  if comma_lines > 0 then
    -- Guard against space-delimited tables that happen to contain comma-formatted numbers (e.g. "1,200")
    if ft_hint ~= "csv"
      and space_lines == non_empty
      and comma_lines < non_empty
      and is_consistent_multi_col(space_cols)
      and not is_consistent_multi_col(comma_cols)
    then
      return "space"
    end
    return "csv"
  end

  if ft_hint then
    return ft_hint
  end

  if space_lines > 0 then
    return "space"
  end

  return "tsv"
end

--- Parse lines using a specific delimited format ("tsv" | "csv" | "space").
---@param fmt "tsv"|"csv"|"space"
---@param lines string[]
---@return table
local function parse_delimited(fmt, lines)
  if fmt == "csv" then
    return M.parse_csv(lines)
  elseif fmt == "space" then
    return M.parse_space(lines)
  else
    return M.parse_tsv(lines)
  end
end

--- Detect table format and line range from a Neovim buffer.
---@param bufnr number
---@param opts table|nil { range?: number, line1?: number, line2?: number, cursor_line?: number, format?: string }
---@return table|nil detection { format, start_line, end_line, parsed }
---@return string|nil err
function M.detect_and_parse(bufnr, opts)
  opts = opts or {}
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  if line_count == 0 then
    return nil, "Buffer is empty"
  end

  local explicit_fmt = nil
  if opts.format ~= nil and opts.format ~= "" then
    explicit_fmt = M.normalize_format(opts.format)
    if not explicit_fmt then
      return nil, "Unsupported format: " .. tostring(opts.format) .. " (expected: markdown, tsv, csv, space)"
    end
  end

  local all_lines = vim.api.nvim_buf_get_lines(bufnr, 0, line_count, false)
  local has_range = opts.range and opts.range > 0

  if has_range then
    local start_line = math.max(1, math.min(opts.line1 or 1, line_count))
    local end_line = math.max(start_line, math.min(opts.line2 or start_line, line_count))

    if explicit_fmt == "markdown" then
      if end_line < line_count and M.parse_metadata_comment(all_lines[end_line]) == nil then
        if M.parse_metadata_comment(all_lines[end_line + 1]) ~= nil then
          end_line = end_line + 1
        end
      end
      local slice = {}
      for l = start_line, end_line do
        slice[#slice + 1] = all_lines[l]
      end
      return {
        format = "markdown",
        start_line = start_line,
        end_line = end_line,
        parsed = M.parse_markdown(slice),
      }
    end

    if explicit_fmt then
      local slice = {}
      for l = start_line, end_line do
        slice[#slice + 1] = all_lines[l]
      end
      return {
        format = explicit_fmt,
        start_line = start_line,
        end_line = end_line,
        parsed = parse_delimited(explicit_fmt, slice),
      }
    end

    -- Check if the visual selection itself is a Markdown table (with optional trailing comment)
    local all_md = true
    for l = start_line, end_line do
      local is_last_meta = (l == end_line) and (M.parse_metadata_comment(all_lines[l]) ~= nil)
      if not M.is_markdown_table_line(all_lines[l]) and not is_last_meta then
        all_md = false
        break
      end
    end

    if all_md and M.is_markdown_table_line(all_lines[start_line]) then
      -- Also include metadata comment on the line immediately below if not already selected
      if end_line < line_count and M.parse_metadata_comment(all_lines[end_line]) == nil then
        if M.parse_metadata_comment(all_lines[end_line + 1]) ~= nil then
          end_line = end_line + 1
        end
      end
      local slice = {}
      for l = start_line, end_line do
        slice[#slice + 1] = all_lines[l]
      end
      return {
        format = "markdown",
        start_line = start_line,
        end_line = end_line,
        parsed = M.parse_markdown(slice),
      }
    end

    -- Otherwise auto-detect TSV / CSV / space over the selected range
    local slice = {}
    for l = start_line, end_line do
      slice[#slice + 1] = all_lines[l]
    end
    local fmt = M.detect_delimited_format(bufnr, slice)
    return {
      format = fmt,
      start_line = start_line,
      end_line = end_line,
      parsed = parse_delimited(fmt, slice),
    }
  end

  -- Normal mode: if explicitly requested delimited format, open whole buffer with that format
  if explicit_fmt and explicit_fmt ~= "markdown" then
    return {
      format = explicit_fmt,
      start_line = 1,
      end_line = line_count,
      parsed = parse_delimited(explicit_fmt, all_lines),
    }
  end

  -- Normal mode: check cursor line for contiguous Markdown table block
  local cur_line = opts.cursor_line
  if not cur_line then
    cur_line = vim.api.nvim_win_get_cursor(0)[1]
  end
  cur_line = math.max(1, math.min(cur_line, line_count))

  -- Also allow launching when cursor sits on the metadata comment right below a Markdown table
  local probe_line = cur_line
  if not M.is_markdown_table_line(all_lines[probe_line])
    and M.parse_metadata_comment(all_lines[probe_line]) ~= nil
    and probe_line > 1
    and M.is_markdown_table_line(all_lines[probe_line - 1])
  then
    probe_line = probe_line - 1
  end

  if M.is_markdown_table_line(all_lines[probe_line]) then
    local start_line = probe_line
    while start_line > 1 and M.is_markdown_table_line(all_lines[start_line - 1]) do
      start_line = start_line - 1
    end
    local end_line = probe_line
    while end_line < line_count and M.is_markdown_table_line(all_lines[end_line + 1]) do
      end_line = end_line + 1
    end
    -- Include metadata comment line immediately below table if present
    if end_line < line_count and M.parse_metadata_comment(all_lines[end_line + 1]) ~= nil then
      end_line = end_line + 1
    end

    local slice = {}
    for l = start_line, end_line do
      slice[#slice + 1] = all_lines[l]
    end
    return {
      format = "markdown",
      start_line = start_line,
      end_line = end_line,
      parsed = M.parse_markdown(slice),
    }
  end

  if explicit_fmt == "markdown" then
    return nil, "No Markdown table found at cursor line"
  end

  -- Fallback in normal mode: entire buffer auto-detected as TSV / CSV / space
  local fmt = M.detect_delimited_format(bufnr, all_lines)
  return {
    format = fmt,
    start_line = 1,
    end_line = line_count,
    parsed = parse_delimited(fmt, all_lines),
  }
end

--- Pad a string to a target display width respecting alignment and multibyte width.
---@param text string
---@param target_width number
---@param align string "default"|"left"|"right"|"center"
---@return string
function M.pad_display(text, target_width, align)
  local w = vim.fn.strdisplaywidth(text)
  local pad = target_width - w
  if pad <= 0 then
    return text
  end
  if align == "right" then
    return string.rep(" ", pad) .. text
  elseif align == "center" then
    local left_pad = math.floor(pad / 2)
    local right_pad = pad - left_pad
    return string.rep(" ", left_pad) .. text .. string.rep(" ", right_pad)
  else
    return text .. string.rep(" ", pad)
  end
end

--- Build a Markdown separator cell matching alignment and column display width.
---@param width number
---@param align string
---@return string
local function format_separator_cell(width, align)
  local w = math.max(3, width)
  if align == "center" then
    return ":" .. string.rep("-", math.max(1, w - 2)) .. ":"
  elseif align == "right" then
    return string.rep("-", math.max(2, w - 1)) .. ":"
  elseif align == "left" then
    return ":" .. string.rep("-", math.max(2, w - 1))
  else
    return string.rep("-", w)
  end
end

--- Serialize rendered cell rows to Markdown table lines (+ optional metadata comment).
---@param rendered_rows string[][]
---@param opts table { alignments?: string[], has_separator?: boolean, indent?: string, metadata?: table|nil }
---@return string[]
function M.serialize_markdown(rendered_rows, opts)
  opts = opts or {}
  local alignments = opts.alignments or {}
  local has_separator = opts.has_separator
  if has_separator == nil then
    has_separator = true
  end
  local indent = opts.indent or ""

  local ncols = 0
  for _, row in ipairs(rendered_rows) do
    if #row > ncols then
      ncols = #row
    end
  end
  if ncols < 1 then
    ncols = 1
  end

  -- Escape pipes and compute display widths per column
  local escaped_rows = {}
  local col_widths = {}
  for c = 1, ncols do
    col_widths[c] = 3
  end

  for r, row in ipairs(rendered_rows) do
    local erow = {}
    for c = 1, ncols do
      local text = escape_markdown_cell(row[c] or "")
      erow[c] = text
      local w = vim.fn.strdisplaywidth(text)
      if w > col_widths[c] then
        col_widths[c] = w
      end
    end
    escaped_rows[r] = erow
  end

  local out = {}
  for r, erow in ipairs(escaped_rows) do
    local padded = {}
    for c = 1, ncols do
      local align = alignments[c] or "default"
      padded[c] = M.pad_display(erow[c], col_widths[c], align)
    end
    out[#out + 1] = indent .. "| " .. table.concat(padded, " | ") .. " |"

    if r == 1 and has_separator then
      local sep = {}
      for c = 1, ncols do
        local align = alignments[c] or "default"
        sep[c] = format_separator_cell(col_widths[c], align)
      end
      out[#out + 1] = indent .. "| " .. table.concat(sep, " | ") .. " |"
    end
  end

  local comment = M.format_metadata_comment(opts.metadata, indent)
  if comment then
    out[#out + 1] = comment
  end

  return out
end

--- Serialize rendered cell rows to TSV lines (no metadata in file).
---@param rendered_rows string[][]
---@return string[]
function M.serialize_tsv(rendered_rows)
  local out = {}
  for _, row in ipairs(rendered_rows) do
    local cleaned = {}
    for c, val in ipairs(row) do
      -- Replace literal tabs/newlines inside cell values so TSV integrity is preserved
      cleaned[c] = (val or ""):gsub("[\t\r\n]", " ")
    end
    out[#out + 1] = table.concat(cleaned, "\t")
  end
  return out
end

--- Serialize rendered cell rows to RFC 4180 CSV lines (no metadata in file).
---@param rendered_rows string[][]
---@return string[]
function M.serialize_csv(rendered_rows)
  local out = {}
  for _, row in ipairs(rendered_rows) do
    local fields = {}
    for c, val in ipairs(row) do
      local cleaned = (val or ""):gsub("[\r\n]", " ")
      if cleaned:find('[,"]') then
        fields[c] = '"' .. cleaned:gsub('"', '""') .. '"'
      else
        fields[c] = cleaned
      end
    end
    out[#out + 1] = table.concat(fields, ",")
  end
  return out
end

--- Encode a single token for space-delimited output.
---@param val string
---@param must_quote_empty boolean
---@return string
local function encode_space_token(val, must_quote_empty)
  local cleaned = (val or ""):gsub("[\t\r\n]", " ")
  if cleaned == "" then
    return must_quote_empty and '""' or ""
  end
  if cleaned:find('[ "]') then
    return '"' .. cleaned:gsub('"', '""') .. '"'
  end
  return cleaned
end

--- Serialize rendered cell rows to space-delimited lines (preserving alignment & indent).
---@param rendered_rows string[][]
---@param opts table|nil { indent?: string, space_aligned?: boolean }
---@return string[]
function M.serialize_space(rendered_rows, opts)
  opts = opts or {}
  local indent = opts.indent or ""
  local aligned = opts.space_aligned == true

  local ncols = 0
  for _, row in ipairs(rendered_rows) do
    if #row > ncols then
      ncols = #row
    end
  end
  if ncols < 1 then
    ncols = 1
  end

  local encoded_rows = {}
  local last_non_empty = {}
  local col_widths = {}
  for c = 1, ncols do
    col_widths[c] = 0
  end

  for r, row in ipairs(rendered_rows) do
    local last_c = 0
    for c = ncols, 1, -1 do
      if (row[c] or "") ~= "" then
        last_c = c
        break
      end
    end
    last_non_empty[r] = last_c

    local erow = {}
    for c = 1, last_c do
      local tok = encode_space_token(row[c] or "", c < last_c)
      erow[c] = tok
      local w = vim.fn.strdisplaywidth(tok)
      if w > col_widths[c] then
        col_widths[c] = w
      end
    end
    encoded_rows[r] = erow
  end

  local out = {}
  for r, erow in ipairs(encoded_rows) do
    local last_c = last_non_empty[r]
    if last_c == 0 then
      out[#out + 1] = ""
    elseif aligned then
      local parts = {}
      for c = 1, last_c - 1 do
        parts[c] = M.pad_display(erow[c], col_widths[c] + 2, "left")
      end
      parts[last_c] = erow[last_c]
      out[#out + 1] = indent .. table.concat(parts)
    else
      out[#out + 1] = indent .. table.concat(erow, " ")
    end
  end

  return out
end

return M
