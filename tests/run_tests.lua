-- Headless Neovim test suite for masu.nvim
-- Run with: nvim --headless -u NONE --cmd "set rtp+=." -l tests/run_tests.lua

local masu = require("masu")
local parser = require("masu.parser")
local state_mod = require("masu.state")
local engine = require("masu.engine")
local ui = require("masu.ui")

-- Source plugin/masu.lua to verify command registration
vim.cmd("runtime plugin/masu.lua")

local passed = 0
local failed = 0
local errors = {}

local function assert_eq(actual, expected, msg)
  if not vim.deep_equal(actual, expected) then
    error(string.format(
      "%s\n  expected: %s\n  actual:   %s",
      msg or "assertion failed",
      vim.inspect(expected),
      vim.inspect(actual)
    ), 2)
  end
end

local function assert_true(cond, msg)
  if not cond then
    error(msg or "expected true, got false/nil", 2)
  end
end

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    io.write("  PASS: " .. name .. "\n")
  else
    failed = failed + 1
    errors[#errors + 1] = { name = name, err = tostring(err) }
    io.write("  FAIL: " .. name .. "\n    " .. tostring(err) .. "\n")
  end
end

local function make_buf(lines)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_set_current_buf(buf)
  return buf
end

local function cleanup_buf(buf)
  if vim.api.nvim_buf_is_valid(buf) then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
end

--------------------------------------------------------------------------------
-- 1. Column & coordinate utilities
--------------------------------------------------------------------------------
test("col_to_letters and letters_to_col (A..Z, AA..ZZ)", function()
  assert_eq(parser.col_to_letters(1), "A")
  assert_eq(parser.col_to_letters(26), "Z")
  assert_eq(parser.col_to_letters(27), "AA")
  assert_eq(parser.col_to_letters(52), "AZ")
  assert_eq(parser.col_to_letters(53), "BA")
  assert_eq(parser.col_to_letters(702), "ZZ")

  assert_eq(parser.letters_to_col("A"), 1)
  assert_eq(parser.letters_to_col("z"), 26)
  assert_eq(parser.letters_to_col("aa"), 27)
  assert_eq(parser.letters_to_col("BA"), 53)
  assert_eq(parser.letters_to_col("ZZ"), 702)

  local r, c = parser.parse_cell_ref("aa12")
  assert_eq(r, 12)
  assert_eq(c, 27)
end)

--------------------------------------------------------------------------------
-- 2. Markdown detection, parsing, multibyte width, serialization, metadata
--------------------------------------------------------------------------------
test("Markdown table detection, alignments, multibyte widths, and escaped pipes", function()
  local buf = make_buf({
    "# Report",
    "",
    "  | 品目 | 数量 | 金額 | 備考 |",
    "  | :--- | :---: | ---: | --- |",
    "  | りんご | 3 | 1200 | a\\|b |",
    "  | みかん | 5 | 800 | 甘い |",
    "",
    "Footer text",
  })

  local det = parser.detect_and_parse(buf, { cursor_line = 5 })
  assert_eq(det.format, "markdown")
  assert_eq(det.start_line, 3)
  assert_eq(det.end_line, 6)
  assert_eq(det.parsed.indent, "  ")
  assert_eq(det.parsed.has_separator, true)
  assert_eq(det.parsed.alignments, { "left", "center", "right", "default" })
  assert_eq(det.parsed.rows[2][4], "a|b")

  local out = parser.serialize_markdown(det.parsed.rows, {
    alignments = det.parsed.alignments,
    has_separator = det.parsed.has_separator,
    indent = det.parsed.indent,
    metadata = {},
  })
  -- No metadata comment when empty
  assert_eq(#out, 4)
  -- Verify every serialized line has identical display width!
  local w1 = vim.fn.strdisplaywidth(out[1])
  for i = 2, #out do
    assert_eq(vim.fn.strdisplaywidth(out[i]), w1, "display width mismatch on line " .. i)
  end
  -- Verify alignment markers preserved in separator row
  assert_true(out[2]:find(":%-+") ~= nil, "left alignment preserved")
  assert_true(out[2]:find(":%-+:") ~= nil, "center alignment preserved")
  assert_true(out[2]:find("%-+: ") ~= nil, "right alignment preserved")
  -- Verify escaped pipe restored
  assert_true(out[3]:find("a\\|b", 1, true) ~= nil, "escaped pipe preserved")

  cleanup_buf(buf)
end)

test("Markdown metadata comment write, reload, manual edit integrity check, and removal", function()
  local buf = make_buf({
    "| Item | Val |",
    "| --- | ---: |",
    "| A | 1234.567 |",
    "| B | 100 |",
    "| Total | 0 |",
  })

  masu.setup({ window = "float", metadata_comment = true })
  local sess = masu.open({ bufnr = buf, cursor_line = 2 })
  assert_true(sess ~= nil)

  -- Format B2: decimals=1, comma=true -> "1,234.6" (raw stays "1234.567")
  sess:jump(2, 2)
  sess:adjust_decimals(-1) -- 3 -> 2
  sess:adjust_decimals(-1) -- 2 -> 1
  sess:toggle_comma()
  assert_eq(sess.state.cells[2][2].rendered, "1,234.6")
  assert_eq(sess.state.cells[2][2].raw, "1234.567")

  -- Formula in B4: =SUM(B2:B3) -> 1334.567, formatted with comma & 2 decimals -> "1,334.57"
  sess:jump(4, 2)
  sess:set_active_cell_value("=SUM(B2:B3)")
  sess:adjust_decimals(-1) -- 3 -> 2
  sess:toggle_comma()
  assert_eq(sess.state.cells[4][2].rendered, "1,334.57")
  assert_eq(sess.state.cells[4][2].raw, "1334.567")

  sess:save()
  sess:close()

  -- Verify HTML comment written below table
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert_eq(#lines, 6)
  assert_true(lines[6]:match("^<!%-%-%s*masu:") ~= nil, "metadata comment emitted")

  -- Reopen unchanged -> verify raw precision and formula restored
  local sess2 = masu.open({ bufnr = buf, cursor_line = 2 })
  assert_eq(sess2.state.cells[2][2].raw, "1234.567")
  assert_eq(sess2.state.cells[2][2].decimals, 1)
  assert_eq(sess2.state.cells[2][2].comma, true)
  assert_eq(sess2.state.cells[4][2].formula, "=SUM(B2:B3)")
  -- Increase decimals twice on B2 -> restores exact "1,234.567"!
  sess2:jump(2, 2)
  sess2:adjust_decimals(1)
  sess2:adjust_decimals(1)
  assert_eq(sess2.state.cells[2][2].rendered, "1,234.567")
  sess2:close()

  -- Manually edit B2 in source buffer (simulate user editing directly in Vim)
  lines[3] = "| A | 999 |"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)

  -- Reopen: B2 metadata must be discarded (raw="999"), B4 formula must remain and recalculate!
  local sess3 = masu.open({ bufnr = buf, cursor_line = 2 })
  assert_eq(sess3.state.cells[2][2].raw, "999")
  assert_eq(sess3.state.cells[2][2].decimals, nil)
  assert_eq(sess3.state.cells[2][2].comma, false)
  assert_eq(sess3.state.cells[4][2].formula, "=SUM(B2:B3)")
  assert_eq(sess3.state.cells[4][2].raw, "1099")
  assert_eq(sess3.state.cells[4][2].rendered, "1,099.00")

  -- Clear formula & format so no metadata remains -> comment line must be removed on save!
  sess3:jump(4, 2)
  sess3:set_active_cell_value("1099")
  sess3:reset_format()
  sess3:save()
  sess3:close()

  local final_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert_eq(#final_lines, 5, "metadata comment should be removed when no cell has metadata")

  cleanup_buf(buf)
end)

test("Without metadata_comment, formulas stay in memory and follow the table", function()
  masu.setup({ window = "float" })
  local tbl = { "| A | B |", "| --- | --- |", "| 2 | 0 |" }
  local buf = make_buf(tbl)
  local function formula(line)
    local s = masu.open({ bufnr = buf, cursor_line = line })
    local f = s.state.cells[2][2].formula
    s:close()
    return f
  end
  local sess = masu.open({ bufnr = buf, cursor_line = 1 })
  sess:jump(2, 2)
  sess:set_active_cell_value("=A2*3")
  sess:save()
  sess:save()
  sess:close()
  local saved = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert_eq(#saved, 3, "no comment is written")
  assert_true(saved[3]:find("6", 1, true) ~= nil, "the result is written")
  assert_eq(formula(1), "=A2*3")

  -- Another table with the same values takes its place: the formula stays with the first one
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, vim.list_extend(vim.deepcopy(saved), { "" }))
  assert_eq(formula(1), nil)
  assert_eq(formula(5), "=A2*3")
  cleanup_buf(buf)
  assert_eq(state_mod.inspect_tsv_cache(buf), nil)

  -- An existing comment is read, and removed by saving
  buf = make_buf({ tbl[1], tbl[2], "| 2 | 6 |", '<!-- masu: {"B2":{"formula":"=A2*3","rendered":"6"}} -->', "after" })
  assert_eq(formula(1), "=A2*3")
  sess = masu.open({ bufnr = buf, cursor_line = 1 })
  sess:save()
  sess:close()
  assert_eq(vim.api.nvim_buf_get_lines(buf, 3, -1, false), { "after" })
  assert_eq(formula(1), "=A2*3")
  cleanup_buf(buf)

  -- A whole CSV buffer converted to Markdown keeps its formulas, too
  buf = make_buf({ "A,B", "2,0" })
  sess = masu.open({ bufnr = buf, cursor_line = 1, output_format = "markdown" })
  sess:jump(2, 2)
  sess:set_active_cell_value("=A2*3")
  sess:save()
  sess:close()
  assert_eq(formula(1), "=A2*3")
  cleanup_buf(buf)
end)

--------------------------------------------------------------------------------
-- 3. TSV detection, visual range, in-memory cache & BufWipeout cleanup
--------------------------------------------------------------------------------
test("TSV whole-buffer and visual-range parsing, cache persistence, and BufWipeout release", function()
  local buf = make_buf({
    "Item\tQty\tPrice",
    "Apple\t2\t150.555",
    "Orange\t3\t200",
    "Total\t\t",
  })

  local sess = masu.open({ bufnr = buf, cursor_line = 1 })
  assert_eq(sess.state.format, "tsv")
  assert_eq(sess.state.nrows, 4)
  assert_eq(sess.state.ncols, 3)

  -- Format C2 and add formula in C4
  sess:jump(2, 3)
  sess:adjust_decimals(-1) -- 3 -> 2 -> "150.56"
  sess:jump(4, 3)
  sess:set_active_cell_value("=SUM(C2:C3)")
  assert_eq(sess.state.cells[4][3].rendered, "350.555")

  sess:save()
  sess:close()

  -- Verify TSV file contains ONLY pure strings (no HTML comment!)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert_eq(#lines, 4)
  assert_eq(lines[2], "Apple\t2\t150.56")
  assert_eq(lines[4], "Total\t\t350.555")

  -- Reopen: TSV cache restores raw precision & formula
  local sess2 = masu.open({ bufnr = buf, cursor_line = 1 })
  assert_eq(sess2.state.cells[2][3].raw, "150.555")
  assert_eq(sess2.state.cells[4][3].formula, "=SUM(C2:C3)")
  sess2:close()

  -- Verify cache exists before wipeout and is cleared after bwipeout
  assert_true(state_mod.inspect_tsv_cache(buf) ~= nil, "cache should exist before wipeout")
  vim.cmd("bwipeout! " .. buf)
  assert_eq(state_mod.inspect_tsv_cache(buf), nil, "cache should be freed on BufWipeout")
end)

test("TSV visual range only edits selected lines and preserves trailing tabs", function()
  local buf = make_buf({
    "HEADER LINE",
    "a\t10\t",
    "b\t20\t",
    "FOOTER LINE",
  })

  local sess = masu.open({ bufnr = buf, range = 2, line1 = 2, line2 = 3 })
  assert_eq(sess.state.format, "tsv")
  assert_eq(sess.state.nrows, 2)
  assert_eq(sess.state.ncols, 3)

  sess:jump(1, 3)
  sess:set_active_cell_value("=B1*2")
  sess:jump(2, 3)
  sess:set_active_cell_value("=B2*2")
  sess:save()
  sess:close()

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert_eq(lines, {
    "HEADER LINE",
    "a\t10\t20",
    "b\t20\t40",
    "FOOTER LINE",
  })
  cleanup_buf(buf)
end)

--------------------------------------------------------------------------------
-- 4. Formula engine: arithmetic, functions, dependencies, errors, sandbox
--------------------------------------------------------------------------------
test("Formula engine evaluates arithmetic, functions, dependencies, errors, and blocks sandbox escapes", function()
  local buf = make_buf({
    "Label\tVal\tExpr",
    "n1\t10\t=B2+B3*2",
    "n2\t20\t=(B2+B3)^2",
    "n3\t30\t=SUM(b2:b4)",
    "txt\thello\t=AVG(B2:B5)",
    "r1\t\t=AVERAGE(B2:B4)",
    "r2\t\t=MIN(B2:B5)",
    "r3\t\t=MAX(B2:B5)",
    "r4\t\t=COUNT(B2:B5)",
    "r5\t\t=ROUND(123.456, 2)",
    "r6\t\t=ROUND(1234, -2)",
    "dep\t\t=C4 + C2",
    "div0\t\t=1/0",
    "div0avg\t\t=AVG(B5:B5)",
    "synerr\t\t=1+*2",
    "unkfn\t\t=NOPE(B2)",
    "cyc1\t\t=C18",
    "cyc2\t\t=C17",
    "selfcyc\t\t=SUM(C19:C19)",
    "sbx1\t\t=os.execute('id')",
    "sbx2\t\t=vim.cmd('q')",
    "sbx3\t\t=io.open('/etc/passwd')",
    "sbx4\t\t=(function() return 1 end)()",
    "unary\t\t=+B2 - (-B3)",
  })

  local det = parser.detect_and_parse(buf, { cursor_line = 1 })
  local st = state_mod.from_detection(buf, 0, det)
  -- Convert C column entries starting with '=' into formulas
  for r = 2, st.nrows do
    local raw = st.cells[r][3].raw
    if raw:sub(1, 1) == "=" then
      st.cells[r][3].formula = raw
    end
  end

  engine.recalculate(st)

  assert_eq(st.cells[2][3].rendered, "50", "precedence B2+B3*2")
  assert_eq(st.cells[3][3].rendered, "900", "(B2+B3)^2")
  assert_eq(st.cells[4][3].rendered, "60", "case-insensitive SUM")
  assert_eq(st.cells[5][3].rendered, "20", "AVG ignores text")
  assert_eq(st.cells[6][3].rendered, "20", "AVERAGE alias")
  assert_eq(st.cells[7][3].rendered, "10", "MIN")
  assert_eq(st.cells[8][3].rendered, "30", "MAX")
  assert_eq(st.cells[9][3].rendered, "3", "COUNT ignores text")
  assert_eq(st.cells[10][3].rendered, "123.46", "ROUND positive digits")
  assert_eq(st.cells[11][3].rendered, "1200", "ROUND negative digits")
  assert_eq(st.cells[12][3].rendered, "110", "dependency chain C4+C2")
  assert_eq(st.cells[13][3].rendered, "#DIV/0", "division by zero")
  assert_eq(st.cells[14][3].rendered, "#DIV/0", "AVG of empty/text range")
  assert_eq(st.cells[15][3].rendered, "#ERR", "syntax error")
  assert_eq(st.cells[16][3].rendered, "#ERR", "unknown function")
  assert_eq(st.cells[17][3].rendered, "#CYCLE", "mutual cycle 1")
  assert_eq(st.cells[18][3].rendered, "#CYCLE", "mutual cycle 2")
  assert_eq(st.cells[19][3].rendered, "#CYCLE", "self cycle in range")
  assert_eq(st.cells[20][3].rendered, "#ERR", "sandbox os blocked")
  assert_eq(st.cells[21][3].rendered, "#ERR", "sandbox vim blocked")
  assert_eq(st.cells[22][3].rendered, "#ERR", "sandbox io blocked")
  assert_eq(st.cells[23][3].rendered, "#ERR", "sandbox function literal blocked")
  assert_eq(st.cells[24][3].rendered, "30", "unary + and -")

  cleanup_buf(buf)
end)

--------------------------------------------------------------------------------
-- 5. Formatting combinations: decimals, comma, percent, reset
--------------------------------------------------------------------------------
test("Percent, comma, decimal adjustment, and reset formatting", function()
  local buf = make_buf({
    "Metric\tRate",
    "Growth\t0.12345",
    "Big\t12.3456",
  })

  local sess = masu.open({ bufnr = buf, cursor_line = 1 })
  sess:jump(2, 2)
  sess:toggle_percent()
  assert_eq(sess.state.cells[2][2].rendered, "12.345%")

  sess:adjust_decimals(-1) -- 3 -> 2
  assert_eq(sess.state.cells[2][2].rendered, "12.35%")

  -- Verify winbar escapes '%' properly without error
  assert_true(sess.status_text:find("12.35%%", 1, false) ~= nil)
  assert_true(vim.wo[sess.win].winbar:find("12.35%%%%", 1, false) ~= nil)

  -- Combined comma + percent + decimals on B3
  sess:jump(3, 2)
  sess:toggle_percent()
  sess:toggle_comma()
  sess:adjust_decimals(-1) -- 2 -> 1
  assert_eq(sess.state.cells[3][2].rendered, "1,234.6%")

  -- Reset restores original raw
  sess:reset_format()
  assert_eq(sess.state.cells[3][2].rendered, "12.3456")

  sess:close()
  cleanup_buf(buf)
end)

--------------------------------------------------------------------------------
-- 6. Rectangular selection modes, extmarks, movement, auto-SUM, row ops, split mode
--------------------------------------------------------------------------------
test("Selection modes (v, V, C-v, gV, o, Esc) and extmark cell-only boundaries", function()
  local buf = make_buf({
    "| 項目 | A列 | B列 |",
    "| --- | ---: | ---: |",
    "| りんご | 10 | 20 |",
    "| みかん | 30 | 40 |",
    "| ぶどう | 50 | 60 |",
  })

  masu.setup({ window = "split" })
  local sess = masu.open({ bufnr = buf, cursor_line = 1 })
  assert_true(vim.api.nvim_win_is_valid(sess.win))

  -- Verify every grid line has exact same display width despite Japanese chars
  local grid_lines = vim.api.nvim_buf_get_lines(sess.buf, 0, -1, false)
  local w0 = vim.fn.strdisplaywidth(grid_lines[1])
  for i = 2, #grid_lines do
    assert_eq(vim.fn.strdisplaywidth(grid_lines[i]), w0, "grid line width mismatch at " .. i)
  end

  -- Check cell rect selection `v` and swap `o`
  sess:jump(2, 2)
  sess:toggle_selection("cell")
  sess:jump(3, 3) -- now anchor=(2,2), cursor=(3,3)
  assert_eq({ state_mod.get_selection_bounds(sess.state) }, { 2, 2, 3, 3 })

  -- Verify extmarks do NOT include box border '│' or border padding
  local ns = vim.api.nvim_get_namespaces().masu_ui
  local marks = vim.api.nvim_buf_get_extmarks(sess.buf, ns, 0, -1, { details = true })
  local sel_count = 0
  for _, m in ipairs(marks) do
    local d = m[4]
    if d.hl_group == "MasuSelection" or d.hl_group == "MasuActiveCell" then
      sel_count = sel_count + 1
      local line = grid_lines[m[2] + 1]
      local slice = line:sub(m[3] + 1, d.end_col)
      assert_true(slice:find("│", 1, true) == nil, "selection extmark must not cover border")
    end
  end
  assert_eq(sel_count, 4, "2x2 selection should highlight exactly 4 cells")

  -- Swap anchor and cursor via `o`
  sess:handle_o()
  assert_eq(sess.state.cursor, { r = 2, c = 2 })
  assert_eq(sess.state.anchor, { r = 3, c = 3 })

  -- Row selection `V`
  sess:clear_selection_mode()
  sess:jump(2, 2)
  sess:toggle_selection("row")
  sess:jump(3)
  assert_eq({ state_mod.get_selection_bounds(sess.state) }, { 2, 1, 3, 3 })

  -- Column full selection `gV` includes header row 1!
  sess:clear_selection_mode()
  sess:jump(2, 2)
  sess:toggle_selection("col_all")
  assert_eq({ state_mod.get_selection_bounds(sess.state) }, { 1, 2, 4, 2 })

  sess:close()
  masu.setup({ window = "float" })
  cleanup_buf(buf)
end)

test("Row insert/delete with formula shifting", function()
  local buf = make_buf({
    "Item\tQ1\tQ2",
    "A\t10\t20",
    "B\t30\t40",
  })

  local sess = masu.open({ bufnr = buf, cursor_line = 1 })

  state_mod.insert_row(sess.state, 4)
  sess:jump(4, 2)
  sess:set_active_cell_value("=SUM(B2:B3)")
  sess:jump(4, 3)
  sess:set_active_cell_value("=SUM(C2:C3)")
  assert_eq(sess.state.nrows, 4)
  assert_eq(sess.state.cells[4][2].formula, "=SUM(B2:B3)")
  assert_eq(sess.state.cells[4][2].rendered, "40")
  assert_eq(sess.state.cells[4][3].formula, "=SUM(C2:C3)")
  assert_eq(sess.state.cells[4][3].rendered, "60")

  state_mod.append_column(sess.state)
  sess:jump(2, 4)
  sess:set_active_cell_value("=SUM(B2:C2)")
  assert_eq(sess.state.ncols, 4)
  assert_eq(sess.state.cells[2][4].formula, "=SUM(B2:C2)")
  assert_eq(sess.state.cells[2][4].rendered, "30")

  -- Insert row below row 2 (`o` in non-selection mode) -> shifts row 4 SUM to row 5 with B2:B4!
  sess:clear_selection_mode()
  sess:jump(2, 1)
  sess:handle_o()
  assert_eq(sess.state.nrows, 5)
  assert_eq(sess.state.cursor.r, 3)
  sess:jump(3, 2)
  sess:set_active_cell_value("5")
  assert_eq(sess.state.cells[5][2].formula, "=SUM(B2:B4)")
  assert_eq(sess.state.cells[5][2].rendered, "45")

  -- Delete row 3 (`dd`) -> shifts SUM back to row 4 with B2:B3 = 40!
  sess:jump(3, 2)
  sess:delete_range({ rows = true, r1 = 3, r2 = 3, c1 = 1, c2 = sess.state.ncols }, '"')
  assert_eq(sess.state.nrows, 4)
  assert_eq(sess.state.cells[4][2].formula, "=SUM(B2:B3)")
  assert_eq(sess.state.cells[4][2].rendered, "40")

  sess:jump(3, 4)
  sess:set_active_cell_value("=SUM(D2:D2)")
  -- Clear selection (`x`)
  sess:delete_range({ r1 = 3, r2 = 3, c1 = 4, c2 = 4 }, '"')
  assert_eq(sess.state.cells[3][4].raw, "")
  assert_eq(sess.state.cells[3][4].formula, nil)

  sess:close()
  cleanup_buf(buf)
end)

test(":MasuOpen command registration and single-undo write-back with ZZ / :q", function()
  local cmds = vim.api.nvim_get_commands({})
  assert_true(cmds.MasuOpen ~= nil, ":MasuOpen command must be registered")

  local buf = make_buf({
    "| Name | Price |",
    "| --- | ---: |",
    "| Pen | 100 |",
  })

  masu.setup({ window = "float", metadata_comment = true })
  vim.cmd("MasuOpen")
  local float_win = vim.api.nvim_get_current_win()
  assert_true(vim.bo[vim.api.nvim_win_get_buf(float_win)].filetype == "masu")

  -- :q closes without changing source buffer
  vim.cmd("quit")
  assert_eq(vim.api.nvim_get_current_buf(), buf)
  assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[3], "| Pen | 100 |")

  -- Reopen, edit via keymaps (move to B2, press + for decimal, press ZZ to write & quit)
  vim.cmd("MasuOpen")
  vim.api.nvim_feedkeys("jl>wZZ", "x", false)
  assert_eq(vim.api.nvim_get_current_buf(), buf)
  local updated = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert_true(updated[3]:find("100.0", 1, true) ~= nil, "ZZ should write formatted value")
  assert_true(updated[4]:match("^<!%-%-%s*masu:") ~= nil, "ZZ should write metadata comment")

  -- Verify single-undo restores original table in one step
  vim.cmd("undo")
  assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), {
    "| Name | Price |",
    "| --- | ---: |",
    "| Pen | 100 |",
  }, "single undo must revert entire write-back")

  cleanup_buf(buf)
end)

test("close_on_save option, repeated saves updating end_line, and 27-column AA ref", function()
  local buf = make_buf({
    "before",
    "| K | V |",
    "| --- | ---: |",
    "| x | 10 |",
    "after",
  })

  masu.setup({ window = "float", close_on_save = false })
  local sess = masu.open({ bufnr = buf, cursor_line = 3 })
  sess:jump(2, 1)
  sess:handle_o() -- add row 3
  sess:jump(3, 2)
  sess:set_active_cell_value("=SUM(B2:B2)")
  sess:save() -- stays open, end_line updates
  assert_true(vim.api.nvim_win_is_valid(sess.win), "window stays open when close_on_save=false")

  -- Delete added row and save again; 'after' line must remain intact
  sess:delete_range({ rows = true, r1 = 3, r2 = 3, c1 = 1, c2 = sess.state.ncols }, '"')
  sess:save()
  sess:close()

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert_eq(lines[1], "before")
  assert_eq(lines[#lines], "after")
  assert_eq(#lines, 5)

  -- close_on_save = true closes on :w
  masu.setup({ window = "float", close_on_save = true })
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.cmd("MasuOpen")
  vim.cmd("write")
  vim.wait(50, function() return vim.api.nvim_get_current_buf() == buf end)
  assert_eq(vim.api.nvim_get_current_buf(), buf, ":w should close when close_on_save=true")
  masu.setup({ window = "float", close_on_save = false })
  cleanup_buf(buf)

  -- 27-column table testing AA1 reference
  local cols = {}
  for i = 1, 27 do
    cols[i] = tostring(i)
  end
  local wide_buf = make_buf({
    table.concat(cols, "\t"),
    string.rep("\t", 26),
  })
  local wsess = masu.open({ bufnr = wide_buf, cursor_line = 1 })
  wsess:jump(2, 27)
  wsess:set_active_cell_value("=A1 + AA1")
  assert_eq(wsess.state.cells[2][27].rendered, "28")
  wsess:close()
  cleanup_buf(wide_buf)
end)

--------------------------------------------------------------------------------
-- 7. CSV and Space-delimited format support
--------------------------------------------------------------------------------
test("CSV RFC 4180 parsing, quoting comma-formatted numbers, cache, and BufWipeout", function()
  local buf = make_buf({
    'Item,City,Price,Note',
    'Apple,"Tokyo, Japan",1234.567,"He said ""hi"""',
    'Orange,Osaka,800,',
    'Total,,,',
  })

  local sess = masu.open({ bufnr = buf, cursor_line = 1 })
  assert_eq(sess.state.format, "csv")
  assert_eq(sess.state.nrows, 4)
  assert_eq(sess.state.ncols, 4)
  assert_eq(sess.state.cells[2][2].raw, "Tokyo, Japan")
  assert_eq(sess.state.cells[2][4].raw, 'He said "hi"')
  assert_eq(sess.state.cells[3][4].raw, "")

  -- Format C2 with comma + 2 decimals -> must be quoted in CSV output as "1,234.57"!
  sess:jump(2, 3)
  sess:adjust_decimals(-1) -- 3 -> 2
  sess:toggle_comma()
  assert_eq(sess.state.cells[2][3].rendered, "1,234.57")

  -- Add SUM formula in C4
  sess:jump(4, 3)
  sess:set_active_cell_value("=SUM(C2:C3)")
  sess:toggle_comma()
  assert_eq(sess.state.cells[4][3].rendered, "2,034.567")

  sess:save()
  sess:close()

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert_eq(#lines, 4, "CSV must not emit HTML metadata comment")
  assert_eq(lines[2], 'Apple,"Tokyo, Japan","1,234.57","He said ""hi"""')
  assert_eq(lines[4], 'Total,,"2,034.567",')

  -- Reopen: session cache restores raw precision & formula
  local sess2 = masu.open({ bufnr = buf, cursor_line = 1 })
  assert_eq(sess2.state.format, "csv")
  assert_eq(sess2.state.cells[2][3].raw, "1234.567")
  assert_eq(sess2.state.cells[4][3].formula, "=SUM(C2:C3)")
  sess2:close()

  assert_true(state_mod.inspect_tsv_cache(buf) ~= nil)
  vim.cmd("bwipeout! " .. buf)
  assert_eq(state_mod.inspect_tsv_cache(buf), nil, "CSV cache freed on BufWipeout")
end)

test("Space-delimited parsing (single-space, aligned multibyte, quoted spaces, comma numbers)", function()
  -- 1. Single-space delimited
  local buf1 = make_buf({
    "Item Qty Price",
    "Apple 3 1200",
    "Orange 5 800",
  })
  local s1 = masu.open({ bufnr = buf1, cursor_line = 1 })
  assert_eq(s1.state.format, "space")
  assert_eq(s1.state.space_aligned, false)
  s1:jump(2, 1)
  s1:set_active_cell_value("Red Apple")
  s1:jump(2, 3)
  s1:toggle_comma()
  s1:save()
  s1:close()

  local lines1 = vim.api.nvim_buf_get_lines(buf1, 0, -1, false)
  assert_eq(lines1[2], '"Red Apple" 3 1,200')

  -- Reopen after formatting with comma ("1,200"): must STILL detect as "space", not "csv"!
  local s1b = masu.open({ bufnr = buf1, cursor_line = 1 })
  assert_eq(s1b.state.format, "space")
  assert_eq(s1b.state.cells[2][1].raw, "Red Apple")
  assert_eq(s1b.state.cells[2][3].raw, "1200")
  assert_eq(s1b.state.cells[2][3].comma, true)
  s1b:close()
  cleanup_buf(buf1)

  -- 2. Multi-space aligned table with indent, Japanese chars, and interior empty cell
  local buf2 = make_buf({
    "  品目      数量  金額",
    "  りんご    3     1200",
    "  みかん    5     800",
  })
  local s2 = masu.open({ bufnr = buf2, cursor_line = 1 })
  assert_eq(s2.state.format, "space")
  assert_eq(s2.state.space_aligned, true)
  assert_eq(s2.state.indent, "  ")

  -- Insert Total row with interior empty cell in col 2 and SUM in col 3
  s2:jump(3, 1)
  s2:handle_o()
  s2:set_active_cell_value("合計")
  s2:jump(4, 3)
  s2:set_active_cell_value("=SUM(C2:C3)")
  s2:save()
  s2:close()

  local lines2 = vim.api.nvim_buf_get_lines(buf2, 0, -1, false)
  assert_eq(#lines2, 4)
  assert_true(lines2[1]:sub(1, 2) == "  ", "indent preserved")
  assert_true(lines2[4]:find('""', 1, true) ~= nil, "interior empty cell quoted to preserve columns")

  -- Verify reopening preserves 3 columns cleanly on all 4 rows
  local s2b = masu.open({ bufnr = buf2, cursor_line = 1 })
  assert_eq(s2b.state.format, "space")
  assert_eq(s2b.state.nrows, 4)
  assert_eq(s2b.state.ncols, 3)
  assert_eq(s2b.state.cells[4][1].raw, "合計")
  assert_eq(s2b.state.cells[4][2].raw, "")
  assert_eq(s2b.state.cells[4][3].formula, "=SUM(C2:C3)")
  assert_eq(s2b.state.cells[4][3].rendered, "2000")
  s2b:close()
  cleanup_buf(buf2)
end)

test("Format disambiguation (TSV vs CSV vs Space) and explicit :MasuOpen <format>", function()
  -- TSV containing both commas and spaces -> TSV
  local tsv_buf = make_buf({
    "City\tPop\tNote",
    "New York\t1,234\tbig city",
  })
  assert_eq(parser.detect_and_parse(tsv_buf, { cursor_line = 1 }).format, "tsv")
  cleanup_buf(tsv_buf)

  -- CSV containing spaces -> CSV
  local csv_buf = make_buf({
    "City,Pop,Note",
    'New York,"1,234",big city',
  })
  assert_eq(parser.detect_and_parse(csv_buf, { cursor_line = 1 }).format, "csv")
  cleanup_buf(csv_buf)

  -- Visual selection of space-delimited snippet inside plain text
  local mix_buf = make_buf({
    "Notes:",
    "alpha 10 20",
    "beta 30 40",
    "End.",
  })
  local sess = masu.open({ bufnr = mix_buf, range = 2, line1 = 2, line2 = 3 })
  assert_eq(sess.state.format, "space")
  sess:jump(1, 3)
  sess:set_active_cell_value("=B1*3")
  sess:save()
  sess:close()
  assert_eq(vim.api.nvim_buf_get_lines(mix_buf, 0, -1, false), {
    "Notes:",
    "alpha 10 30",
    "beta 30 40",
    "End.",
  })

  -- Explicit :MasuOpen csv override on ambiguous single-column lines
  local single_buf = make_buf({ "foo", "bar" })
  vim.cmd("MasuOpen csv")
  local float_win = vim.api.nvim_get_current_win()
  local cfg = vim.api.nvim_win_get_config(float_win)
  assert_true(vim.inspect(cfg.title):find("csv", 1, true) ~= nil, "float title shows csv")
  vim.cmd("quit")

  cleanup_buf(mix_buf)
  cleanup_buf(single_buf)
end)

test("Output format conversion: CSV inside Markdown -> Markdown table (:MasuFormat, :MasuOpen to=markdown)", function()
  masu.setup({ window = "float", metadata_comment = true })
  local buf = make_buf({
    "# 売上メモ",
    "",
    "品目,数量,金額",
    "りんご,3,1200",
    "みかん,5,800",
    "",
    "以上",
  })
  vim.bo[buf].filetype = "markdown"

  -- Open CSV lines 3..5 inside Markdown buffer via range
  local sess = masu.open({ bufnr = buf, range = 2, line1 = 3, line2 = 5 })
  assert_eq(sess.state.format, "csv")
  assert_eq(sess.state.output_format, "csv")

  -- Add SUM row & format comma on C2:C4
  sess:jump(2, 3)
  state_mod.insert_row(sess.state, 4)
  sess:jump(4, 3)
  sess:set_active_cell_value("=SUM(C2:C3)") -- 2000
  sess:jump(4, 1)
  sess:set_active_cell_value("合計")
  sess:jump(2, 3)
  sess:toggle_selection("col_all")
  sess:toggle_comma()

  -- Simulate the :MasuFormat picker: verify "markdown" is offered first when src_buf is markdown!
  local orig_select = vim.ui.select
  local captured_choices = nil
  vim.ui.select = function(items, _opts, on_choice)
    captured_choices = items
    on_choice(items[1]) -- pick #1 ("markdown")
  end
  sess:choose_output_format()
  sess:save()
  vim.ui.select = orig_select

  assert_eq(captured_choices[1], "markdown", "markdown should be first choice inside markdown buffer")
  assert_eq(sess.state.format, "markdown")
  assert_eq(sess.state.output_format, "markdown")

  -- Save a second time in the same session to verify end_line updated cleanly
  sess:save()
  sess:close()

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert_eq(lines[1], "# 売上メモ")
  assert_eq(lines[2], "")
  assert_true(lines[3]:match("^| 品目") ~= nil, "header converted to markdown table")
  assert_true(lines[4]:match("^| %-%-+ |") ~= nil, "separator row emitted on CSV -> Markdown conversion")
  assert_true(lines[5]:find("1,200", 1, true) ~= nil)
  assert_true(lines[7]:find("2,000", 1, true) ~= nil)
  assert_true(lines[8]:match("^<!%-%-%s*masu:") ~= nil, "metadata comment emitted below converted table")
  assert_eq(lines[9], "")
  assert_eq(lines[10], "以上")

  -- Reopen the converted Markdown table -> formula & formatting restored!
  local sess2 = masu.open({ bufnr = buf, cursor_line = 5 })
  assert_eq(sess2.state.format, "markdown")
  assert_eq(sess2.state.cells[4][3].formula, "=SUM(C2:C3)")
  assert_eq(sess2.state.cells[4][3].comma, true)
  assert_eq(sess2.state.cells[4][3].rendered, "2,000")

  -- Convert back from Markdown -> CSV (must remove separator & HTML comment!)
  sess2:set_output_format("csv")
  assert_eq(sess2.state.output_format, "csv")
  sess2:save()
  sess2:close()

  local csv_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert_eq(csv_lines, {
    "# 売上メモ",
    "",
    "品目,数量,金額",
    'りんご,3,"1,200"',
    "みかん,5,800",
    '合計,,"2,000"',
    "",
    "以上",
  })

  -- Test `:3,6MasuOpen to=markdown` command with ZZ
  vim.cmd("3,6MasuOpen to=markdown")
  local fwin = vim.api.nvim_get_current_win()
  local fcfg = vim.api.nvim_win_get_config(fwin)
  assert_true(vim.inspect(fcfg.title):find("csv -> markdown", 1, true) ~= nil, "title shows csv -> markdown")
  vim.api.nvim_feedkeys("ZZ", "x", false)

  local after_cmd = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert_true(after_cmd[3]:match("^| 品目") ~= nil, ":MasuOpen to=markdown + ZZ writes markdown table")
  assert_true(after_cmd[4]:match("^| %-%-+ |") ~= nil, "separator emitted")

  cleanup_buf(buf)
end)

--------------------------------------------------------------------------------
-- Interactive behaviour: real keystrokes in an embedded Neovim
--------------------------------------------------------------------------------

--- Run `fn(keys, lua)` against a child Neovim showing `lines` in spreadsheet mode.
local function with_child(lines, setup, fn)
  local chan = vim.fn.jobstart(
    { vim.v.progpath, "--embed", "--headless", "-u", "NONE", "-i", "NONE", "--cmd", "set rtp+=. noswapfile" },
    { rpc = true }
  )
  local function lua(code, ...)
    return vim.rpcrequest(chan, "nvim_exec_lua", code, { ... })
  end
  local function keys(...)
    for _, k in ipairs({ ... }) do
      vim.rpcrequest(chan, "nvim_input", k)
      vim.wait(40)
    end
  end
  local ok, err = pcall(function()
    lua([[
      local lines, setup = ...
      vim.o.lines, vim.o.columns = 40, 120
      vim.cmd("runtime plugin/masu.lua")
      vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
      require("masu").setup(setup)
      S = require("masu").open({})
      function rows() return require("masu.state").get_rendered_rows(S.state) end
    ]], lines, setup)
    fn(keys, lua)
    assert_eq(lua("return vim.v.errmsg"), "", "child reported an error")
  end)
  vim.fn.jobstop(chan)
  if not ok then
    error(err, 0)
  end
end

-- Confirm a cell edit without moving (<CR> also goes to the cell below)
local OK = "<Esc>:wq<CR>"
local SHEET = { "name\tprice\tqty\ttotal", "a\t10\t2\t", "b\t20\t3\t", "c\t30\t4\t" }

test("Copy / paste: yy + p inserts a row, V + p overwrites, ddp moves, formulas are translated", function()
  with_child(SHEET, vim.empty_dict(), function(keys, lua)
    keys("j", "yy", "p")
    assert_eq(lua("return { rows()[2], rows()[3], rows()[4][1], S.state.nrows, S.state.cursor.r }"),
      { { "a", "10", "2", "" }, { "a", "10", "2", "" }, "b", 5, 3 }, "yy p adds the row below")
    keys("u")
    assert_eq(lua("return S.state.nrows"), 4)
    keys("gg", "j", "yy", "j", "V", "p")
    assert_eq(lua("return rows()[3]"), { "a", "10", "2", "" }, "V p overwrites the selected row")
    assert_eq(lua("return S.state.nrows"), 4)
    assert_eq(lua("return vim.fn.getreg('\"')"), "a\t10\t2\t\n", "register receives TSV")
    keys("gp")
    assert_eq(lua("return S.state.nrows"), 5, "gp inserts a row")
    keys("u", "u")
    assert_eq(lua("return rows()[3]"), { "b", "20", "3", "" })
    keys("dd", "p")
    assert_eq(lua("return { rows()[3][1], rows()[4][1], S.state.nrows }"), { "c", "b", 4 }, "ddp moves the row")
    keys("u", "u")

    -- Formula copied down a selection becomes relative
    lua("S:jump(2, 4); S:set_active_cell_value('=B2*C2')")
    keys("yw", "j", "v", "j", "p")
    assert_eq(lua("return { S.state.cells[3][4].formula, S.state.cells[4][4].formula }"), { "=B3*C3", "=B4*C4" })
    assert_eq(lua("return { rows()[3][4], rows()[4][4] }"), { "60", "120" })

    -- Text from elsewhere (e.g. Excel) grows the table
    lua("vim.fn.setreg('\"', 'x\\ty\\r\\n1\\t2\\r\\n')")
    keys("G", "$", "p")
    assert_eq(lua("return { S.state.nrows, S.state.ncols, rows()[5][5] }"), { 5, 5, "2" })
  end)
end)

test("Undo / redo restore contents and the modified flag, and new edits drop redo", function()
  with_child(SHEET, vim.empty_dict(), function(keys, lua)
    keys("j", "l", "x")
    assert_eq(lua("return { rows()[2][2], S.state.modified }"), { "", true })
    keys("G", "O")
    assert_eq(lua("return S.state.nrows"), 5)
    keys("2u")
    assert_eq(lua("return { S.state.nrows, rows()[2][2], S.state.modified }"), { 4, "10", false })
    keys("<C-r>")
    assert_eq(lua("return { rows()[2][2], S.state.modified }"), { "", true })
    keys(":w<CR>", "u")
    assert_eq(lua("return S.state.modified"), true, "undoing past a save is a modification")
    keys("x", "<C-r>")
    assert_eq(lua("return { #S.redo_stack, S.state.nrows }"), { 0, 4 })
  end)
end)

test("Cell editor: function and range completion, auto-closed parens, Tab moves right", function()
  with_child(SHEET, vim.empty_dict(), function(keys, lua)
    local before = lua("return vim.o.completeopt")
    keys("G", "l", "o", "i", "=")
    assert_eq(lua("return vim.fn.pumvisible()"), 1, "popup opens right after =")
    keys("s", "u")
    assert_eq(lua("return vim.tbl_map(function(i) return i.word end, vim.fn.complete_info({'items'}).items)"), { "SUM(" })
    keys("<Tab>")
    assert_eq(lua("return vim.api.nvim_get_current_line()"), "=SUM(")
    assert_eq(lua("return vim.fn.complete_info({'items'}).items[1].word"), "B2:B4", "range above is offered")
    keys("<CR>", OK)
    assert_eq(lua("return S.state.cells[5][2].formula"), "=SUM(B2:B4)")
    assert_eq(lua("return rows()[5][2]"), "60")
    assert_eq(lua("return { vim.fn.mode(), vim.bo.filetype, vim.o.completeopt }"), { "n", "masu", before })

    keys("i", "9", "<Esc>", ":q<CR>")
    assert_eq(lua("return { rows()[5][2], vim.bo.filetype }"), { "60", "masu" },  "<Esc> :q cancels")
    keys("cw", "7", "<Tab>", "<Esc>", ":q<CR>")
    assert_eq(lua("return { rows()[5][2], S.state.cursor.c }"), { "7", 3 })
    keys("g?")
    assert_eq(lua("return vim.bo.filetype"), "")
    keys("q")
    assert_eq(lua("return vim.bo.filetype"), "masu", "help closes back to the sheet")
  end)
end)

test("<Tab>, <S-Tab> and <CR> move the cursor without editing", function()
  with_child(SHEET, vim.empty_dict(), function(keys, lua)
    local where = "return { S.state.cursor.r, S.state.cursor.c, vim.bo.filetype, S.state.modified }"
    keys("<Tab>")
    assert_eq(lua(where), { 1, 2, "masu", false })
    keys("3<Tab>")
    assert_eq(lua(where), { 2, 1, "masu", false }, "continues on the next row")
    keys("<S-Tab>")
    assert_eq(lua(where), { 1, 4, "masu", false }, "and back")
    keys("<CR>")
    assert_eq(lua(where), { 2, 4, "masu", false }, "<CR> stays in the column")
    keys("9<CR>", "<CR>", "<Tab>")
    assert_eq(lua(where), { 4, 4, "masu", false }, "stops at the last cell")
    keys("gg", "0", "v", "<Tab>", "<CR>")
    assert_eq(lua("return { S.state.selection_mode, S.state.anchor, S.state.cursor }"),
      { "cell", { r = 1, c = 1 }, { r = 2, c = 2 } }, "extends a selection")
    keys("<Esc>", "i", "x", "<CR>", "<Tab>")
    assert_eq(lua(where), { 3, 3, "masu", true }, "moves on after confirming an edit")
  end)
end)

test("Longer global mappings and which-key triggers do not swallow y / p", function()
  with_child(SHEET, vim.empty_dict(), function(keys, lua)
    lua([[
      S:close()
      package.loaded["which-key.config"] = { disable = { ft = {}, bt = {} } }
      vim.keymap.set("n", "yp", function() GLOBAL_HIT = true end)
      S = require("masu").open({})
    ]])
    assert_eq(lua("return package.loaded['which-key.config'].disable.ft"), { "masu" })
    keys("j", "y", "y", "p")
    assert_eq(lua("return { S.state.nrows, GLOBAL_HIT == nil }"), { 5, true })
  end)
end)

test("Copy / paste works with a write-only OSC 52 clipboard and unnamedplus", function()
  with_child(SHEET, vim.empty_dict(), function(keys, lua)
    lua([[
      local function copy() end
      local function paste() return { vim.fn.split(vim.fn.getreg('"'), "\n"), vim.fn.getregtype('"') } end
      vim.g.clipboard = { name = "osc52", copy = { ["+"] = copy, ["*"] = copy }, paste = { ["+"] = paste, ["*"] = paste } }
      vim.o.clipboard = "unnamedplus"
      vim.fn.setreg('"', "stale")
      S:jump(2, 4)
      S:set_active_cell_value("=B2*C2")
    ]])
    keys("yy", "p")
    assert_eq(lua("return { rows()[3], S.state.cells[3][4].formula, S.state.nrows }"), { { "a", "10", "2", "20" }, "=B3*C3", 5 })
    keys("h", "yl", "j", "p")
    assert_eq(lua("return rows()[4][3]"), "2")
  end)
end)

test("Absolute references: evaluation, copy, row shifts, and <C-t> / <F4>", function()
  local tr = state_mod.translate_formula
  assert_eq(tr("=B2*$E$1+$B2+B$2", 1, 1), "=C3*$E$1+$B3+C$2")
  assert_eq(tr("=SUM($B$2:B2)", 2, 0), "=SUM($B$2:B4)")
  assert_eq(tr("=A$1", 0, -1), "=#REF!")
  -- Inserting / deleting rows moves absolute references too, as in Excel
  assert_eq(state_mod.shift_formula_rows("=$B$3+SUM(B$2:$B$4)", 3, 1), "=$B$4+SUM(B$2:$B$5)")
  assert_eq(state_mod.shift_formula_rows("=$B$3", 1, -1), "=$B$2")
  assert_eq({ engine.transpile_formula("=$b$2+SUM(B$2:$C3)") }, { "__cell(2,2) + SUM ( __range(2,2,3,3) )" })
  for _, bad in ipairs({ "=$", "=A$B$2", "=B$2$3", "=$5", "=B2$" }) do
    assert_eq(select(2, engine.transpile_formula(bad)), "#ERR", bad)
  end

  local cycle = require("masu.editor").cycle_absolute
  local text, seen = "=A1+B2", {}
  for i = 1, 4 do
    text = cycle(text, #text)
    seen[i] = text
  end
  assert_eq(seen, { "=A1+$B$2", "=A1+B$2", "=A1+$B2", "=A1+B2" })
  assert_eq({ cycle("=SUM(B2:B4)", 10) }, { "=SUM($B$2:$B$4)", 14 })
  assert_eq({ cycle("=SUM(", 5) }, { "=SUM(", 5 })

  with_child(SHEET, vim.empty_dict(), function(keys, lua)
    keys("j", "$", "i", "=B2*C2", "<F4>", OK)
    assert_eq(lua("return { S.state.cells[2][4].formula, rows()[2][4] }"), { "=B2*$C$2", "20" })
    keys("yw", "j", "v", "j", "p")
    assert_eq(lua("return { S.state.cells[4][4].formula, rows()[3][4], rows()[4][4] }"), { "=B4*$C$2", "40", "60" })
  end)
  with_child(SHEET, vim.empty_dict(), function(keys, lua)
    local line = "return { vim.api.nvim_get_current_line(), vim.fn.mode() }"
    keys("j", "$", "i", "=B2*C2", "<C-t>")
    assert_eq(lua(line), { "=B2*$C$2", "i" })
    keys("<C-t>", "+1")
    assert_eq(lua(line), { "=B2*C$2+1", "i" }, "typing continues after the reference")
    keys("<C-u>", "=SUM(B", "<C-u>", "=SUM(B2:B3", "<C-t>", OK)
    assert_eq(lua("return S.state.cells[2][4].formula"), "=SUM($B$2:$B$3)")
  end)
end)

test("Pointing at cells with the arrow keys while entering a formula", function()
  local can = require("masu.editor").can_point
  for _, c in ipairs({ { "=", "" }, { "=SUM(", ")" }, { "=B2 * ", " " }, { "=SUM(B2, ", ")" }, { "=SUM(B2:", "" } }) do
    assert_eq(can(c[1], c[2]), true, c[1])
  end
  for _, c in ipairs({ { "", "" }, { "a-", "" }, { "=B2", "" }, { "=SU", "" }, { "=B2*", "C2" }, { "=", "B2" }, { "=5%", "" } }) do
    assert_eq(can(c[1], c[2]), false, c[1] .. "|" .. c[2])
  end

  with_child(SHEET, vim.empty_dict(), function(keys, lua)
    local line = "return { vim.api.nvim_get_current_line(), vim.fn.mode(), vim.fn.pumvisible() }"
    local marks = "return #vim.api.nvim_buf_get_extmarks(S.buf, vim.api.nvim_create_namespace('masu_reference'), 0, -1, {})"
    keys("j", "$", "i", "=", "<Left>")
    assert_eq(lua(line), { "=C2", "i", 0 })
    assert_eq(lua(marks), 1)
    keys("<Left>")
    assert_eq(lua(line), { "=B2", "i", 0 }, "the next arrow moves the reference")
    keys("*")
    assert_eq(lua(marks), 0, "typing ends it")
    keys("<Left>", "<CR>")
    assert_eq(lua("return { S.state.cells[2][4].formula, rows()[2][4], S.state.cursor }"),
      { "=B2*C2", "20", { r = 3, c = 4 } })

    -- Ranges; <CR> confirms instead of accepting a suggestion, and closes the parenthesis
    keys("G", "h", "i", "<C-u>", "=SUM(", "<Up>", "<S-Up>")
    assert_eq(lua(line), { "=SUM(C2:C3", "i", 0 })
    assert_eq(lua(marks), 2)
    keys("<S-Left>")
    assert_eq(lua(line)[1], "=SUM(B2:C3")
    keys("<Left>")
    assert_eq(lua(line)[1], "=SUM(A2", "without <S-> it is a single cell again")
    keys("<Right>", ":", "<Down>", "<S-Down>")
    assert_eq(lua(line)[1], "=SUM(B2:B4", "continues from the start of the range")
    keys("<CR>")
    assert_eq(lua("return { S.state.cells[4][3].formula, rows()[4][3] }"), { "=SUM(B2:B4)", "60" })

    -- `v` extends, `o` swaps the ends, hjkl move; all only until the formula goes on
    keys("G", "0", "2l", "i", "<C-u>", "=SUM(", "<Up>", "v", "k")
    assert_eq(lua(line), { "=SUM(C2:C3", "i", 0 })
    keys("o", "h")
    assert_eq(lua(line)[1], "=SUM(B2:C3", "o: continues from the other end")
    keys("<Up>")
    assert_eq(lua(line)[1], "=SUM(B2:C2")
    keys("v", "l")
    assert_eq(lua(line)[1], "=SUM(C2", "v again: a single cell")
    keys(",", "v", "o", "h", "j", "k", "l")
    assert_eq(lua(line)[1], "=SUM(C2,vohjkl", "letters are text again")
    keys("<C-u>", "=", "<Up>", "*vh")
    assert_eq(lua(line)[1], "=C3*vh", "also when typed at once")
    -- The sheet's motions and counts
    for _, case in ipairs({
      { { "v", "gg" }, "=C1:C3" }, { { "v", "G" }, "=C3:C4" }, { { "v", "0" }, "=A3:C3" }, { { "v", "$" }, "=C3:D3" },
      { { "gg", "0", "v", "G", "$" }, "=A1:D4" }, { { "2G" }, "=C2" }, { { "v", "2k" }, "=C1:C3" }, { { "10h" }, "=A3" },
      { { "b", "v", "w" }, "=B3:C3" }, { { "B" }, "=A3" }, { { "^2" }, "=C3^2" }, { { "+10" }, "=C3+10" },
      { { "2", "*3" }, "=C3*3" },
    }) do
      keys("<C-u>", "=", "<Up>")
      keys(unpack(case[1]))
      assert_eq(lua(line)[1], case[2], table.concat(case[1], " "))
    end
    keys("<C-u>", "=B2:", "<Down>", "v", "o", "j")
    assert_eq(lua(line)[1], "=B2:B4")
    keys("<Esc>", ":q<CR>")

    -- <C-t> applies to the reference just entered
    keys("gg", "j", "$", "i", "<C-u>", "=", "<Left>", "<C-t>", "+1", "<CR>")
    assert_eq(lua("return S.state.cells[2][4].formula"), "=$C$2+1")

    -- Elsewhere the arrows move the cursor, also when that is a place for a reference
    keys("gg", "j", "$", "i", "<C-u>", "=B2*C2", "<Left>", "<Left>", "<Left>", "1")
    assert_eq(lua(line)[1], "=B21*C2")
    keys("<C-e>", "<Esc>", ":q<CR>", "j", "0", "i", "x-", "<Left>", "y", "<CR>")
    assert_eq(lua("return rows()[3][1]"), "bxy-")

    -- Cancelling leaves the sheet's cursor on its cell
    for _, cancel in ipairs({ { "<Esc>", ":q<CR>" }, { "<C-o>:q<CR>" } }) do
      keys("gg", "$", "i", "<C-u>", "=", "<Down>", "<Down>", "<Left>")
      assert_eq(lua(line)[1], "=C3")
      keys(unpack(cancel))
      assert_eq(lua("return { vim.bo.filetype, S.state.cursor, rows()[1][4] }"), { "masu", { r = 1, c = 4 }, "total" })
      assert_eq(lua(marks), 0)
      keys("<Esc>")
    end

    -- The editor never covers the cell pointed at, and returns afterwards
    local covered = [[
      vim.cmd.redraw()
      local w = vim.api.nvim_get_current_win()
      local pos, ns = vim.api.nvim_win_get_position(w), vim.api.nvim_create_namespace("masu_reference")
      local m = vim.api.nvim_buf_get_extmarks(S.buf, ns, 0, -1, {})[1]
      local p = vim.fn.screenpos(S.win, m[2] + 1, m[3] + 1)
      assert(p.row > 0, "scrolled into view")
      return p.row > pos[1] and p.row <= pos[1] + vim.api.nvim_win_get_height(w) + 2
        and p.col > pos[2] and p.col <= pos[2] + vim.api.nvim_win_get_width(w) + 2
    ]]
    for _ = 1, 30 do
      lua("S:insert_row_below()")
    end
    for _, start in ipairs({ "gg", "3G", "15G", "G" }) do
      keys(start, "0", "i", "<C-u>", "=")
      local home = lua("vim.cmd.redraw() return vim.api.nvim_win_get_position(0)")
      for _, k in ipairs({ "<Up>", "<Up>", "<Right>", "<Down>", "<Down>", "<Down>", "<Down>" }) do
        keys(k)
        if lua(line)[1] ~= "=" then
          assert_eq(lua(covered), false, start .. " " .. k)
        end
      end
      for _ = 1, 25 do
        keys(start == "G" and "<Up>" or "<Down>")
      end
      assert_eq(lua(covered), false, start .. " after scrolling")
      keys("+")
      assert_eq(lua("vim.cmd.redraw() return vim.api.nvim_win_get_position(0)"), home, start .. " returns")
      keys("<Esc>", ":q<CR>")
    end
  end)
end)

test("gy copies the reference", function()
  with_child(SHEET, vim.empty_dict(), function(keys, lua)
    local reg = "return { vim.fn.getreg('\"'), vim.fn.getregtype('\"') }"
    keys("j", "x", "gyw")
    assert_eq(lua(reg), { "A2", "v" })
    keys("gyy")
    assert_eq(lua(reg)[1], "A2:D2")
    keys("l", "gyj")
    assert_eq(lua(reg)[1], "A2:D3")
    keys("gV", "gy")
    assert_eq(lua(reg)[1], "B1:B4")
    keys("2G", "v", "2j", '"a', "gy")
    assert_eq(lua("return { vim.fn.getreg('a'), S.state.selection_mode, S.state.cursor }"),
      { "B2:B4", "none", { r = 2, c = 2 } })
    keys("G", "$", "i", "=SUM(", "<C-r>a", "<CR>")
    assert_eq(lua("return { S.state.cells[4][4].formula, rows()[4][4] }"), { "=SUM(B2:B4)", "60" })
    keys("gg", "gyw", ".")
    assert_eq(lua("return S.state.cells[1][4].formula"), "=SUM(#REF!:B1)", "gy is not a change: . repeats the edit")
  end)
end)

test("Cell editor is modal: <Esc>, operators, :w, :wq, :q, ZZ", function()
  with_child(SHEET, vim.empty_dict(), function(keys, lua)
    lua([[vim.o.timeoutlen = 5000; vim.keymap.set("i", "<Esc>[1;5B", "<C-Down>")]])
    local where = "return { vim.fn.mode(), vim.bo.filetype, rows()[2][1], #vim.api.nvim_list_wins() }"
    keys("j", "i", " foo bar", "<Esc>")
    assert_eq(lua(where), { "n", "masu_input", "a", 3 }, "<Esc> stays in the editor")
    keys("ciw", "baz", "<Esc>", ":q<CR>")
    assert_eq(lua(where), { "n", "masu", "a", 2 }, ":q discards and closes only the editor")

    keys("i", " foo bar", "<Esc>", "ciw", "baz", "<Esc>", ":w<CR>")
    assert_eq(lua(where), { "n", "masu_input", "a foo baz", 3 }, ":w applies and keeps editing")
    keys("x", ":wq<CR>")
    assert_eq(lua(where), { "n", "masu", "a foo ba", 2 }, ":wq applies and closes only the editor")
    keys("i", "!", "<Esc>", "ZZ")
    assert_eq(lua(where), { "n", "masu", "a foo ba!", 2 })
    keys("i", "?", "<Esc>", OK)
    assert_eq(lua(where), { "n", "masu", "a foo ba!?", 2 })

    -- `u` never goes past the initial text
    keys("i", "<Esc>", "u", "yyp")
    assert_eq(lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"), { "a foo ba!?", "a foo ba!?" })
    keys(":q<CR>", "u")
    assert_eq(lua(where), { "n", "masu", "a foo ba!", 2 }, "each edit is one undo step in the sheet")
  end)
end)

test("Table position is tracked through edits of the source buffer", function()
  local old = { "a", "b", "T1", "T2", "T3", "c" }
  local function map(new)
    return { ui.map_range(old, new, 3, 5) }
  end
  assert_eq(map(old), { 3, 5, true })
  assert_eq(map({ "x", "a", "b", "T1", "T2", "T3", "c" }), { 4, 6, true }, "insert at top")
  assert_eq(map({ "a", "b", "x", "T1", "T2", "T3", "y", "c" }), { 4, 6, true }, "insert right before / after")
  assert_eq(map({ "b", "T1", "T2", "T3", "c" }), { 2, 4, true }, "delete above")
  assert_eq(map({ "a", "B!", "T1", "T2", "T3" }), { 3, 5, true }, "change above, delete below")
  assert_eq(map({ "a", "b", "T1", "T2 new", "T3", "c" }), { 3, 5, false })
  assert_eq(map({ "a", "b", "T1", "T2", "x", "T3", "c" }), { 3, 6, false }, "row added")
  assert_eq(map({ "a", "b", "T1", "T3", "c" }), { 3, 4, false }, "row removed")
  assert_eq(map({ "a", "b", "c" }), { 3, 2, false }, "table removed")
end)

test("Saving: :w writes the file, :q protects changes, :wq closes", function()
  local path = vim.fn.tempname() .. ".md"
  vim.fn.writefile({ "intro", "", "| K | V |", "| --- | ---: |", "| x | 10 |", "", "outro" }, path)
  local function disk()
    return vim.fn.readfile(path)
  end
  with_child({ "x" }, vim.empty_dict(), function(keys, lua)
    lua([[
      S:close()
      vim.cmd("edit! " .. ...)
      SRC = vim.api.nvim_get_current_buf()
      vim.api.nvim_win_set_cursor(0, { 3, 0 })
      S = require("masu").open({})
    ]], path)
    local state = "return { vim.bo.filetype == 'masu', vim.bo.modified, S.state.modified }"
    lua("S:jump(2, 2); S:set_active_cell_value('20')")
    assert_eq(lua(state), { true, true, true })
    assert_eq(lua("return { pcall(vim.cmd, 'quit') }")[1], false, ":q refuses with unsaved changes")
    assert_eq(lua(state), { true, true, true })
    assert_eq(disk()[5], "| x | 10 |")

    keys(":w<CR>")
    assert_eq(lua(state), { true, false, false })
    assert_true(disk()[5]:find("20", 1, true) ~= nil, ":w reaches the disk")

    -- Lines inserted above while the sheet is open
    lua("vim.api.nvim_buf_set_lines(SRC, 0, 0, false, { 'new', 'lines' })")
    lua("S:set_active_cell_value('30')")
    keys(":w<CR>")
    local d = disk()
    assert_eq({ d[1], d[3], d[9], #d }, { "new", "intro", "outro", 9 })
    assert_true(d[7]:find("30", 1, true) ~= nil)

    -- Format-on-save that rewrites the table and the text above it
    lua([[FMT = vim.api.nvim_create_autocmd("BufWritePre", { buffer = SRC, callback = function()
      local l = vim.api.nvim_buf_get_lines(SRC, 0, -1, false)
      for i, x in ipairs(l) do l[i] = x:gsub("%s+|", " |") end
      for i = 5, 7 do vim.api.nvim_buf_set_lines(SRC, i - 1, i, false, { l[i] }) end
      vim.api.nvim_buf_set_lines(SRC, 0, 0, false, { "fmt" })
    end })]])
    for _, v in ipairs({ "41", "42" }) do
      lua("S:set_active_cell_value(...)", v)
      keys(":w<CR>")
    end
    d = disk()
    assert_eq({ #d, d[#d] }, { 11, "outro" }, "table is replaced, not duplicated")
    assert_eq(#vim.tbl_filter(function(x) return x:find("^| x ") end, d), 1)
    assert_true(d[9]:find("42", 1, true) ~= nil)
    lua("vim.api.nvim_del_autocmd(FMT)")

    -- The table itself was edited elsewhere: ask before overwriting
    lua("vim.fn.confirm = function() ASKED = (ASKED or 0) + 1; return ANSWER end; ANSWER = 2")
    lua("vim.api.nvim_buf_set_lines(SRC, 8, 9, false, { '| x | 77 |' }); S:set_active_cell_value('50')")
    keys(":w<CR>")
    assert_eq(lua("return vim.api.nvim_buf_get_lines(SRC, 8, 9, false)"), { "| x | 77 |" })
    lua("ANSWER = 1")
    keys(":w<CR>")
    assert_eq(lua("return ASKED"), 2)
    assert_eq({ disk()[6], #disk() }, { "", 11 })
    assert_true(disk()[9]:find("50", 1, true) ~= nil)

    -- :q! discards
    lua("S:set_active_cell_value('60')")
    keys(":q!<CR>")
    assert_eq(lua("return vim.api.nvim_get_current_buf() == SRC"), true)
    assert_true(disk()[9]:find("50", 1, true) ~= nil)

    lua("vim.api.nvim_win_set_cursor(0, { 9, 0 }); S = require('masu').open({}); S:jump(2, 2); S:set_active_cell_value('99')")
    keys(":wq<CR>")
    assert_eq(lua("return { vim.api.nvim_get_current_buf() == SRC, #vim.api.nvim_list_wins() }"), { true, 1 })
    assert_true(disk()[9]:find("99", 1, true) ~= nil, ":wq saves and closes")

    -- A failed write keeps the sheet open and modified
    lua([[S = require('masu').open({}); S:set_active_cell_value('1')
      vim.notify = function(m) NOTE = m end
      vim.bo[SRC].readonly = true]])
    keys("ZZ")
    assert_eq(lua(state), { true, true, true })
    assert_true(lua("return NOTE"):find("could not write", 1, true) ~= nil)
    lua("vim.v.errmsg = ''")
  end)
  vim.fn.delete(path)
end)

test("Vim-style keys: counts, w / b, native motions, user mappings stay reachable", function()
  with_child(SHEET, vim.empty_dict(), function(keys, lua)
    local cur = "return { S.state.cursor.r, S.state.cursor.c }"
    keys("2j", "2l")
    assert_eq(lua(cur), { 3, 3 })
    keys("w", "w")
    assert_eq(lua(cur), { 4, 1 }, "w continues on the next row")
    keys("b")
    assert_eq(lua(cur), { 3, 4 })
    keys("2G", "0")
    assert_eq(lua(cur), { 2, 1 })
    keys("/30<CR>")
    assert_eq(lua(cur), { 4, 2 }, "search activates the matching cell")
    keys("ggVG")
    assert_eq(lua("return { require('masu.state').get_selection_bounds(S.state) }"), { 1, 1, 4, 4 })
    keys("<Esc>", "2G", "2yy", "G", "p")
    assert_eq(lua("return { S.state.nrows, rows()[5][1], rows()[6][1] }"), { 6, "a", "b" })
    keys("2dd")
    assert_eq(lua("return S.state.nrows"), 4)
    keys("2G", "0", "l", ">w", ">w")
    assert_eq(lua("return rows()[2][2]"), "10.00")

    for _, lhs in ipairs({ "s", "r", "q", "f", "t", ",", "-", "=", "%", "+", "?", "<C-S>" }) do
      assert_eq(lua("return vim.fn.maparg(..., 'n', false, true).buffer or 0", lhs), 0, lhs .. " is left alone")
    end
    lua("vim.keymap.set('n', 'sk', '<C-w>k')")
    keys("sk")
    assert_eq(lua("return vim.api.nvim_get_current_win() ~= S.win"), true, "user's sk works")
    keys("<C-w>j", ":MasuFormat csv<CR>")
    assert_eq(lua("return { S.state.output_format, vim.bo.modified }"), { "csv", true })
  end)
end)

test("Operators: {y,d,c}{motion}, counts, registers, native motions, aliases, dot repeat", function()
  local sheet = { "a\tb\tc\td", "1\t2\t3\t4", "5\t6\t7\t8", "9\t10\t11\t12" }
  --- Type keys at B2 on a fresh sheet; returns "row/row" contents, register and cursor
  local function at_b2(keyseq, check)
    with_child(sheet, vim.empty_dict(), function(keys, lua)
      lua("S:jump(2, 2)")
      for _, k in ipairs(keyseq) do
        keys(k)
      end
      local got = lua([[return {
        table.concat(vim.tbl_map(function(r) return table.concat(r, ",") end, rows()), "/"),
        vim.fn.getreg('"'), S.state.cursor.r .. "," .. S.state.cursor.c, #S.undo_stack }]])
      assert_eq(got, check, table.concat(keyseq))
      assert_eq(lua("return vim.fn.mode(1)"), "n", table.concat(keyseq))
    end)
  end
  local same = "a,b,c,d/1,2,3,4/5,6,7,8/9,10,11,12"

  at_b2({ "yw" }, { same, "2", "2,2", 0 })
  at_b2({ "yiw" }, { same, "2", "2,2", 0 })
  at_b2({ "2yw" }, { same, "2\t3", "2,2", 0 })
  at_b2({ "y9w" }, { same, "2\t3\t4", "2,2", 0 })
  at_b2({ "y$" }, { same, "2\t3\t4", "2,2", 0 })
  at_b2({ "Y" }, { same, "2\t3\t4", "2,2", 0 })
  at_b2({ "yb" }, { same, "1", "2,1", 0 })
  at_b2({ "yj" }, { same, "1\t2\t3\t4\n5\t6\t7\t8\n", "2,2", 0 })
  at_b2({ "ygg" }, { same, "a\tb\tc\td\n1\t2\t3\t4\n", "1,2", 0 })
  at_b2({ "y/4<CR>" }, { same, "2\t3", "2,2", 0 })

  at_b2({ "dw" }, { "a,b,c,d/1,,3,4/5,6,7,8/9,10,11,12", "2", "2,2", 1 })
  at_b2({ "x" }, { "a,b,c,d/1,,3,4/5,6,7,8/9,10,11,12", "2", "2,2", 1 })
  at_b2({ "d0" }, { "a,b,c,d/,2,3,4/5,6,7,8/9,10,11,12", "1", "2,1", 1 })
  at_b2({ "D" }, { "a,b,c,d/1,,,/5,6,7,8/9,10,11,12", "2\t3\t4", "2,2", 1 })
  at_b2({ "dj" }, { "a,b,c,d/9,10,11,12", "1\t2\t3\t4\n5\t6\t7\t8\n", "2,2", 1 })
  at_b2({ "dG" }, { "a,b,c,d", "1\t2\t3\t4\n5\t6\t7\t8\n9\t10\t11\t12\n", "1,2", 1 })
  at_b2({ "vjd" }, { "a,b,c,d/1,,3,4/5,,7,8/9,10,11,12", "2\n6\n", "2,2", 1 })
  at_b2({ "Vd" }, { "a,b,c,d/5,6,7,8/9,10,11,12", "1\t2\t3\t4\n", "2,2", 1 })
  -- No-ops: cancelled, impossible, or mismatched motions
  local noop = { same, "", "2,2", 0 }
  at_b2({ "d", "<Esc>" }, noop)
  at_b2({ "dy" }, noop)

  at_b2({ "cw", "X", OK }, { "a,b,c,d/1,X,3,4/5,6,7,8/9,10,11,12", "2", "2,2", 1 })
  at_b2({ "C", "X", OK }, { "a,b,c,d/1,X,,/5,6,7,8/9,10,11,12", "2\t3\t4", "2,2", 1 })
  at_b2({ "cc", "X", OK }, { "a,b,c,d/X,,,/5,6,7,8/9,10,11,12", "1\t2\t3\t4\n", "2,1", 1 })
  at_b2({ "cc", "X", "<Esc>", ":q<CR>" }, { same, "1\t2\t3\t4\n", "2,1", 0 })

  at_b2({ "dw", "j", "." }, { "a,b,c,d/1,,3,4/5,,7,8/9,10,11,12", "6", "3,2", 2 })
  at_b2({ "dd", "." }, { "a,b,c,d/9,10,11,12", "5\t6\t7\t8\n", "2,2", 2 })
  at_b2({ "cw", "=A2+1", OK, "j", "." }, { "a,b,c,d/1,2,3,4/5,6,7,8/9,10,11,12", "6", "3,2", 2 })
  at_b2({ "i", "0", OK, "j", "." }, { "a,b,c,d/1,20,3,4/5,20,7,8/9,10,11,12", "", "3,2", 2 })
  at_b2({ "yy", "2p" }, { "a,b,c,d/1,2,3,4/1,2,3,4/1,2,3,4/5,6,7,8/9,10,11,12", "1\t2\t3\t4\n", "3,2", 1 })

  -- p goes right from the cursor, P goes left and ends at the cursor
  at_b2({ "yw", "j", "P" }, { "a,b,c,d/1,2,3,4/5,2,7,8/9,10,11,12", "2", "3,2", 1 })
  at_b2({ "2yw", "j", "p" }, { "a,b,c,d/1,2,3,4/5,2,3,8/9,10,11,12", "2\t3", "3,2", 1 })
  at_b2({ "2yw", "j$", "P" }, { "a,b,c,d/1,2,3,4/5,6,2,3/9,10,11,12", "2\t3", "3,4", 1 })
  at_b2({ "2yw", "j$", "P", "j", "." }, { "a,b,c,d/1,2,3,4/5,6,2,3/9,10,2,3", "2\t3", "4,4", 2 })
  at_b2({ "2yw", "j0", "P" }, { same, "2\t3", "3,1", 0 })
  at_b2({ "vjly", "$", "P" }, { "a,b,c,d/1,2,2,3/5,6,6,7/9,10,11,12", "2\t3\n6\t7\n", "2,4", 1 })
  at_b2({ "yy", "P" }, { "a,b,c,d/1,2,3,4/1,2,3,4/5,6,7,8/9,10,11,12", "1\t2\t3\t4\n", "2,2", 1 })

  -- gp / gP shift the row instead
  at_b2({ "gdw", "gP" }, { same, "2", "2,2", 2 })
  at_b2({ "gdw", "gp" }, { "a,b,c,d/1,3,2,4/5,6,7,8/9,10,11,12", "2", "2,3", 2 })
  at_b2({ "gd$", "gP" }, { "a,b,c,d/1,2,3,4/5,6,7,8/9,10,11,12", "2\t3\t4", "2,4", 2 })
  at_b2({ "yw", "gp" }, { "a,b,c,d,/1,2,2,3,4/5,6,7,8,/9,10,11,12,", "2", "2,3", 1 })
  at_b2({ "2yw", "j", "gP" }, { "a,b,c,d,,/1,2,3,4,,/5,2,3,6,7,8/9,10,11,12,,", "2\t3", "3,3", 1 })
  at_b2({ "yw", "2gp" }, { "a,b,c,d,,/1,2,2,2,3,4/5,6,7,8,,/9,10,11,12,,", "2", "2,4", 1 })
  at_b2({ "vjy", "j", "j", "gP" }, {
    "a,b,c,d,/1,2,3,4,/5,6,7,8,/9,2,10,11,12/,6,,,", "2\n6\n", "4,2", 1 }, "block past the last row")
  at_b2({ "yy", "gP" }, { "a,b,c,d/1,2,3,4/1,2,3,4/5,6,7,8/9,10,11,12", "1\t2\t3\t4\n", "2,2", 1 })
  at_b2({ "gVgd", "gp" }, { "a,c,b,d/1,3,2,4/5,7,6,8/9,11,10,12", "b\n2\n6\n10\n", "1,3", 2 })

  with_child(sheet, vim.empty_dict(), function(keys, lua)
    keys("jl", '"ayw', "j", "yw", "j", '"ap')
    assert_eq(lua("return { rows()[4][2], vim.fn.getreg('a') }"), { "2", "2" }, "named registers")
  end)
end)

test("W / B / E / iW / aW work on runs of non-empty cells", function()
  local ops = require("masu.operators")
  local buf = make_buf({ "a\tb\t\t\tc\td\t", "\te\tf\t\t\tg\th" })
  local sess = masu.open({ bufnr = buf, cursor_line = 1 })
  local st = sess.state
  local motions, objects = {}, {}
  for _, m in ipairs(ops.MOTIONS) do
    for _, k in ipairs(m.keys) do motions[k] = m end
  end
  for _, o in ipairs(ops.OBJECTS) do
    for _, k in ipairs(o.keys) do objects[k] = o end
  end
  local function walk(key, r, c, n)
    local path = {}
    sess:jump(r, c)
    for _ = 1, 5 do
      local tr, tc = motions[key].to(st, n or 1, n ~= nil)
      sess:jump(tr, tc)
      path[#path + 1] = parser.cell_ref(st.cursor.r, st.cursor.c)
    end
    return table.concat(path, " ")
  end
  assert_eq(walk("W", 1, 1), "E1 B2 F2 G2 G2")
  assert_eq(walk("E", 1, 1), "B1 F1 C2 G2 G2")
  assert_eq(walk("B", 2, 7), "F2 B2 E1 A1 A1")
  assert_eq(walk("W", 1, 1, 2), "B2 G2 G2 G2 G2")

  local function range(key, r, c, op, n)
    sess:jump(r, c)
    local got
    if objects[key] then
      got = objects[key].range(st, n or 1)
    else
      local tr, tc = motions[key].to(st, n or 1, n ~= nil)
      got = motions[key].range(st, n or 1, tr, tc, op or "d")
    end
    return got and parser.cell_ref(got.r1, got.c1) .. ":" .. parser.cell_ref(got.r2, got.c2)
  end
  assert_eq(range("W", 1, 1), "A1:D1", "dW includes the gap")
  assert_eq(range("W", 1, 1, "c"), "A1:B1", "cW does not")
  assert_eq(range("W", 1, 2, "c"), "B1:B1", "cW on the last cell of a run")
  assert_eq(range("W", 1, 3, "c"), "C1:D1", "cW on a gap")
  assert_eq(range("W", 1, 1, "c", 2), "A1:F1")
  assert_eq(range("W", 1, 5), "E1:G1", "dW stays in the row")
  assert_eq(range("E", 1, 1), "A1:B1")
  assert_eq(range("E", 1, 2), "B1:F1")
  assert_eq(range("B", 1, 6), "E1:E1")
  assert_eq(range("B", 1, 5), "A1:D1")
  assert_eq(range("B", 2, 2), "A2:A2", "dB stays in the row")
  assert_eq(range("B", 2, 1), nil)
  assert_eq(range("iW", 1, 2), "A1:B1")
  assert_eq(range("iW", 1, 3), "C1:D1")
  assert_eq(range("aW", 1, 2), "A1:D1")
  assert_eq(range("aW", 1, 3), "C1:F1")
  assert_eq(range("aW", 2, 7), "D2:G2", "no gap after: takes the one before")
  sess:close()
  cleanup_buf(buf)

  with_child({ "a\tb\t\tc" , "1\t2\t3\t4" }, vim.empty_dict(), function(keys, lua)
    keys("W")
    assert_eq(lua("return S.state.cursor.c"), 4)
    keys("0", "ciW", "X", OK)
    assert_eq(lua("return rows()[1]"), { "X", "", "", "c" })
    keys("yW", "j", "diW")
    assert_eq(lua("return { vim.fn.getreg('\"'), table.concat(rows()[2]) }"), { "1\t2\t3\t4", "" })
  end)
end)

test(":MasuNew inserts a value or a table; :MasuOpen never opens prose or code as a table", function()
  --- Open with `cmd` at `pos` in a buffer, type keys; returns the source lines
  local function run(lines, ft, pos, cmd, keyseq)
    local result
    with_child({ "x" }, vim.empty_dict(), function(keys, lua)
      lua([[
        S:close()
        local lines, ft, pos, cmd = ...
        vim.cmd("enew!")
        SRC = vim.api.nvim_get_current_buf()
        vim.bo.filetype = ft
        vim.api.nvim_buf_set_lines(SRC, 0, -1, false, lines)
        vim.api.nvim_win_set_cursor(0, pos)
        vim.cmd(cmd)
      ]], lines, ft, pos, cmd)
      vim.wait(50)
      for _, k in ipairs(keyseq) do
        keys(k)
      end
      result = lua("return { vim.api.nvim_buf_get_lines(SRC, 0, -1, false), vim.api.nvim_win_get_cursor(0)[2] }")
    end)
    return result[1], result[2]
  end

  -- Calculator: after the cursor, multibyte safe
  local lines, col = run({ "合計は円です" }, "markdown", { 1, 6 }, "MasuNew", { "=12*34", "<CR>", ":wq<CR>" })
  assert_eq(lines, { "合計は408円です" })
  assert_eq(col, #"合計は408" - 1, "cursor on the inserted value")
  assert_eq(run({ "" }, "markdown", { 1, 0 }, "MasuNew", { "=1/4", "<CR>", "g%", ":wq<CR>" }), { "25%" })
  assert_eq(run({ "a b" }, "markdown", { 1, 0 }, "MasuNew", { "1", "<CR>", ":w<CR>", "cw", "22", "<CR>", ":wq<CR>" }),
    { "a22 b" }, "saving again replaces the value")
  assert_eq(run({ "a b" }, "markdown", { 1, 0 }, "MasuNew", { "<Esc>", ":q<CR>", ":q<CR>" }), { "a b" }, "nothing without saving")

  -- Tables
  local table_lines = { "| a   | b   |", "| --- | --- |", "| 1   | 2   |" }
  local typed = { "a", "<Tab>", "b", "<Tab>", "1", "<Tab>", "2", "<CR>", ":wq<CR>" }
  local got = run({ "before", "after" }, "markdown", { 1, 0 }, "MasuNew 2x2", typed)
  assert_eq(#got, 7)
  assert_eq({ got[1], got[2], got[6], got[7] }, { "before", "", "", "after" })
  assert_eq(parser.parse_markdown(vim.list_slice(got, 3, 5)).rows, parser.parse_markdown(table_lines).rows)
  got = run({ "before", "", "", "after" }, "markdown", { 2, 0 }, "MasuNew 2x2", typed)
  assert_eq({ #got, got[1], got[2], got[6], got[7] }, { 7, "before", "", "", "after" }, "stays separated from the text")
  got = run({ "before", "", "" }, "markdown", { 3, 0 }, "MasuNew 2x2", typed)
  assert_eq({ #got, got[1], got[2] }, { 5, "before", "" }, "a blank line is replaced")
  assert_eq(run({ "x,y" }, "csv", { 1, 0 }, "MasuNew 1x2", { "1", "<Tab>", "2", "<CR>", ":wq<CR>" }), { "x,y", "1,2" })
  assert_eq(run({ "x" }, "markdown", { 1, 0 }, "MasuNew 1x2 tsv", { "1", "<Tab>", "2", "<CR>", ":wq<CR>" }), { "x", "1\t2" })

  -- A saved value that grows into a table, then saved twice
  got = run({ "t" }, "markdown", { 1, 0 }, "MasuNew", { "1", "<CR>", ":w<CR>", "go", "cw", "2", "<CR>", ":w<CR>", "cw", "3", "<CR>", ":wq<CR>" })
  assert_eq({ #got, got[1], got[2] }, { 4, "t", "" })
  assert_eq(parser.parse_markdown(vim.list_slice(got, 3, 4)).rows, { { "1", "3" } })

  -- :MasuOpen without a table
  for _, ft in ipairs({ "markdown", "lua" }) do
    local prose = { "some  text here", "more   words" }
    assert_eq(run(prose, ft, { 2, 3 }, "MasuOpen", { "7", "<CR>", ":wq<CR>" }), { "some  text here", "more7   words" })
  end
  assert_eq(run({ "a b", "c d" }, "text", { 1, 0 }, "MasuOpen", { "cw", "X", "<CR>", ":wq<CR>" }), { "X b", "c d" })
end)

test("<CR> confirms and goes to the cell below", function()
  with_child({ "a\tb", "1\t2", "3\t4" }, vim.empty_dict(), function(keys, lua)
    local state = "return { vim.fn.mode(), vim.bo.filetype, S.state.cursor.r, S.state.cursor.c }"
    keys("l", "i", "x", "<CR>")
    assert_eq(lua(state), { "n", "masu", 2, 2 })
    keys("cw", "=A2*10", "<CR>", ".")
    assert_eq(lua("return rows()"), { { "a", "bx" }, { "1", "10" }, { "3", "30" } })
    assert_eq(lua(state), { "n", "masu", 3, 2 })
    keys("i", "<CR>")
    assert_eq(lua(state), { "n", "masu", 3, 2 }, "stays on the last row")
    keys("gg", "i", "<Esc>", "<CR>")
    assert_eq(lua(state), { "n", "masu", 2, 2 }, "also from normal mode, and without a change")
    keys("gg", "ga", "new", "<CR>")
    assert_eq(lua(state), { "n", "masu", 2, 3 })
    assert_eq(lua("return rows()[1]"), { "a", "bx", "new" })
  end)
end)

test("Line breaks in cells: shown as lines, stored as \\\\n", function()
  with_child({ "a\tb\tc", "1\t2\tone\\ntwo" }, vim.empty_dict(), function(keys, lua)
    local grid = function() return lua("return vim.api.nvim_buf_get_lines(S.buf, 3, -1, false)") end
    assert_eq(grid(), {
      "│  1 │ a   │ b   │ c   │",
      "│  2 │   1 │   2 │ one │",
      "│    │     │     │ two │",
      "└────┴─────┴─────┴─────┘",
    })
    keys("i", "x", "<C-CR>", "日本", "<S-CR>", "z", "<C-j>", "w")
    assert_eq(lua("return { vim.api.nvim_buf_get_lines(0, 0, -1, false), vim.api.nvim_win_get_height(0), vim.fn.line('w0') }"),
      { { "ax", "日本", "z", "w" }, 4, 1 }, "the editor grows")
    keys(OK)
    assert_eq(lua("return rows()[1][1]"), "ax\\n日本\\nz\\nw")
    assert_eq(grid()[2], "│    │ 日本 │     │     │")

    -- Motions treat a multi-line row as one row; native motions find the right cell
    keys("j")
    assert_eq(lua("return { S.state.cursor.r, S.state.cursor.c }"), { 2, 1 })
    keys("/two<CR>")
    assert_eq(lua("return { S.state.cursor.r, S.state.cursor.c }"), { 2, 3 })
    keys("i")
    assert_eq(lua("return { vim.api.nvim_buf_get_lines(0, 0, -1, false), vim.fn.line('.') }"), { { "one", "two" }, 2 })
    keys("<Esc>", "o", "three", "<Esc>", ":wq<CR>")
    assert_eq(lua("return rows()[2][3]"), "one\\ntwo\\nthree")
    keys("yw", "0", "p", "dd")
    assert_eq(lua("return S.state.nrows"), 1)

    -- A formula stays on one line, and the popup does not get in the way
    keys("$", "cw", "=s", "<C-CR>", "<Esc>", "ggcG", "=1+", "<C-j>", "2", OK)
    assert_eq(lua("return rows()[1][3]"), "3")
    keys(":w<CR>")
    assert_eq(lua("return vim.api.nvim_buf_get_lines(S.state.src_buf, 0, -1, false)"), { "ax\\n日本\\nz\\nw\tb\t3" })
  end)

  -- Markdown round trip
  local buf = make_buf({ "| a | b |", "| --- | --- |", "| x\\ny \\| z | 1 |" })
  local sess = masu.open({ bufnr = buf, cursor_line = 1 })
  assert_eq(sess.state.cells[2][1].raw, "x\\ny | z")
  sess:save()
  sess:close()
  sess = masu.open({ bufnr = buf, cursor_line = 1 })
  assert_eq(sess.state.cells[2][1].raw, "x\\ny | z")
  sess:close()
  cleanup_buf(buf)
end)

test("<Tab> / <S-Tab> in the cell editor continue with the next / previous cell", function()
  with_child({ "a\tb\tc", "\t\t" }, vim.empty_dict(), function(keys, lua)
    local where = "return { vim.fn.mode(), vim.bo.filetype, S.state.cursor.r, S.state.cursor.c, vim.api.nvim_get_current_line() }"
    local saved = lua("return vim.o.completeopt")
    keys("$", "i", "1", "<Tab>")
    assert_eq(lua(where), { "i", "masu_input", 2, 1, "" }, "continues on the next row, still inserting")
    keys("x", "<Tab>", "y", "<Tab>", "=A", "<C-e>", "1", "<S-Tab>")
    assert_eq(lua(where), { "i", "masu_input", 2, 2, "y" }, "back to the previous cell")
    keys("z", OK)
    assert_eq(lua("return rows()"), { { "a", "b", "c1" }, { "x", "yz", "a" } })
    assert_eq(lua("return { vim.fn.mode(), vim.bo.filetype, vim.o.completeopt, #vim.api.nvim_list_wins() }"), { "n", "masu", saved, 2 })
    assert_eq(lua("return #S.undo_stack"), 5, "one undo step per cell")

    keys("gg", "0", "i", "<Esc>", "<Tab>")
    assert_eq(lua(where), { "n", "masu_input", 1, 2, "b" }, "normal mode is kept, too")
    keys("<Tab>", "i", "<Esc>", ":q<CR>")
    assert_eq(lua("return { vim.fn.mode(), vim.bo.filetype, S.state.cursor.c }"), { "n", "masu", 3 })
    keys("G", "$", "i", "<Tab>")
    assert_eq(lua("return { vim.fn.mode(), vim.bo.filetype }"), { "n", "masu" }, "stops at the last cell")

    -- Cells inserted with gi / ga
    keys("gg", "0", "ga", "N", "<Tab>")
    assert_eq(lua(where), { "i", "masu_input", 1, 3, "b" })
    keys("<Esc>", ":q<CR>")
    assert_eq(lua("return rows()[1]"), { "a", "N", "b", "c1" })
  end)
end)

test("go / gO insert empty columns, and A keeps an added column when confirmed empty", function()
  local path = vim.fn.tempname() .. ".md"
  vim.fn.writefile({ "| a | b |", "| --- | ---: |", "| 1 | 2 |" }, path)
  with_child({ "x" }, vim.empty_dict(), function(keys, lua)
    lua([[S:close(); vim.cmd("edit! " .. ...); S = require("masu").open({})]], path)
    local shape = "return { rows()[1], rows()[2], S.state.alignments, S.state.cursor.c, #S.undo_stack }"
    keys("$", "go")
    assert_eq(lua(shape), { { "a", "b", "" }, { "1", "2", "" }, { "default", "right", "default" }, 3, 1 })
    keys("u", "0", "go")
    assert_eq(lua(shape), { { "a", "", "b" }, { "1", "", "2" }, { "default", "default", "right" }, 2, 1 })
    keys("u", "0", "2gO")
    assert_eq(lua(shape), { { "", "", "a", "b" }, { "", "", "1", "2" }, { "default", "default", "default", "right" }, 1, 1 })
    keys(".")
    assert_eq(lua("return S.state.ncols"), 6)
    keys("2u")
    lua("S:jump(2, 1); S:set_active_cell_value('=SUM(B1:B2)')")
    keys("go")
    assert_eq(lua("return S.state.cells[2][1].formula"), "=SUM(C1:C2)")
    keys("2u")

    keys("gg", "A", OK)
    assert_eq(lua("return { rows()[1], #S.undo_stack }"), { { "a", "b", "" }, 1 }, "empty column is kept")
    keys("A", OK)
    assert_eq(lua("return { rows()[1], #S.undo_stack }"), { { "a", "b", "" }, 1 }, "the empty cell is used, no more columns")
    keys(":wq<CR>")
    lua([[S = require("masu").open({})]])
    assert_eq(lua("return rows()"), { { "a", "b", "" }, { "1", "2", "" } }, "survives saving and reopening")
  end)
  vim.fn.delete(path)
end)

test("gi / ga insert a shifted cell, gd closes the gap, formulas follow", function()
  with_child({ "a\tb\tc\t", "1\t2\t3\t4" }, vim.empty_dict(), function(keys, lua)
    local function row(r) return lua("return rows()[...]", r) end
    local steps = function() return lua("return #S.undo_stack") end
    lua("S:jump(2, 4); S:set_active_cell_value('=B1+SUM(A2:C2)+C2')")
    local n = steps()

    keys("gg", "0", "l", "gi", "X", OK)
    assert_eq(row(1), { "a", "X", "b", "c" }, "gi uses the empty cell at the end")
    assert_eq(lua("return S.state.cells[2][4].formula"), "=C1+SUM(A2:C2)+C2", "reference follows the shifted cell")
    assert_eq(steps(), n + 1)
    keys("ga", "Y", OK)
    assert_eq(row(1), { "a", "X", "Y", "b", "c" }, "ga adds a column when the row is full")
    assert_eq(lua("return S.state.cursor.c"), 3)
    keys("gi", "Z", "<Esc>", ":q<CR>")
    assert_eq(row(1), { "a", "X", "Y", "b", "c" }, "cancelling shifts back")
    assert_eq(steps(), n + 2)
    keys("u")
    assert_eq(row(1), { "a", "X", "b", "c" })
    keys("0", "l", "gi", "Q", OK, ".")
    assert_eq(row(1), { "a", "Q", "Q", "X", "b", "c" }, "dot repeats gi")
    keys("2gdw")
    assert_eq(row(1), { "a", "X", "b", "c", "", "" })
    assert_eq(lua("return vim.fn.getreg('\"')"), "Q\tQ")
    keys("gi", OK)
    assert_eq(row(1), { "a", "", "X", "b", "c", "" }, "confirming an empty value inserts an empty cell")
    keys("$", "ga", "end", OK)
    assert_eq(#row(1), 7)

    -- Inside the summed range
    keys("j", "0", "gi", "5", OK)
    assert_eq(lua("return S.state.cells[2][5].formula"), "=D1+SUM(B2:D2)+D2")
    keys("l", "gdw")
    assert_eq(lua("return S.state.cells[2][4].formula"), "=D1+SUM(B2:C2)+C2")
    keys("gd$")
    assert_eq(row(2), { "5", "", "", "", "", "", "" })
    keys("gdd")
    assert_eq(lua("return S.state.nrows"), 1)
  end)

  -- Removing whole columns
  local buf = make_buf({ "| a | b | c |", "| --- | ---: | :---: |", "| 1 | 2 | 3 |", "| 4 | 5 | 6 |" })
  local sess = masu.open({ bufnr = buf, cursor_line = 1 })
  sess:jump(2, 1)
  sess:set_active_cell_value("=SUM(B2:C3)+B2")
  sess:jump(1, 2)
  sess:toggle_selection("col_all")
  sess:delete_range(require("masu.operators").selection_range(sess.state), '"', true)
  assert_eq(sess.state.ncols, 2)
  assert_eq(sess.state.alignments, { "default", "center" })
  assert_eq(sess.state.cells[2][1].formula, "=SUM(B2:B3)+#REF!")
  assert_eq(sess.state.cells[2][1].rendered, "#ERR")
  sess:paste({ shift = true, before = false })
  assert_eq(sess.state.alignments, { "default", "center", "right" }, "a moved column keeps its alignment")
  assert_eq(sess.state.cells[3][3].rendered, "5")
  sess:undo()
  sess:undo()
  assert_eq(sess.state.cells[2][1].rendered, "18")
  assert_eq(sess.state.alignments, { "default", "right", "center" })
  sess:close()
  cleanup_buf(buf)
end)

test("> / < change decimals as operators; <C-a> / <C-x> change numbers", function()
  local sheet = { "n\tx\ty\tz", "a\t1.25\t2\t3", "b\t4\t5\t6", "c\t7\titem 9\t" }
  local function check(keyseq, expected, undo_steps, mode)
    with_child(sheet, vim.empty_dict(), function(keys, lua)
      lua("S:jump(2, 2)")
      for _, k in ipairs(keyseq) do
        keys(k)
      end
      local got = lua([[return {
        table.concat(vim.tbl_map(function(r) return table.concat(r, ",") end, vim.list_slice(rows(), 2)), "/"),
        #S.undo_stack, S.state.selection_mode }]])
      assert_eq(got, { expected, undo_steps or 1, mode or "none" }, table.concat(keyseq))
    end)
  end
  check({ ">w" }, "a,1.250,2,3/b,4,5,6/c,7,item 9,")
  check({ "<lt>w" }, "a,1.3,2,3/b,4,5,6/c,7,item 9,")
  check({ ">>" }, "a,1.250,2.0,3.0/b,4,5,6/c,7,item 9,")
  check({ "2>>" }, "a,1.250,2.0,3.0/b,4.0,5.0,6.0/c,7,item 9,")
  check({ "<lt><lt>", "." }, "a,1,2,3/b,4,5,6/c,7,item 9,", 2)
  check({ ">$" }, "a,1.250,2.0,3.0/b,4,5,6/c,7,item 9,")
  check({ "jvl", ">" }, "a,1.25,2,3/b,4.0,5.0,6/c,7,item 9,", 1, "cell")
  check({ "jvl", "2>" }, "a,1.25,2,3/b,4.00,5.00,6/c,7,item 9,", 1, "cell")
  check({ "jvl", ">", "." }, "a,1.25,2,3/b,4.00,5.00,6/c,7,item 9,", 2, "cell")
  check({ "jvl", ">", ">", ">", "<lt>" }, "a,1.25,2,3/b,4.00,5.00,6/c,7,item 9,", 4, "cell")
  check({ "V", ">", "g=", "g%", "g%", "." }, "a,125.000%,200.000%,300.000%/b,4,5,6/c,7,item 9,", 5, "row")
  check({ "jvl", ">", "<Esc>", "k0l", "." }, "a,1.250,2.0,3/b,4.0,5.0,6/c,7,item 9,", 2)
  check({ "jvl", "g%", "g0" }, "a,1.25,2,3/b,4,5,6/c,7,item 9,", 2, "cell")
  check({ "gV", "<lt>" }, "a,1.3,2,3/b,4,5,6/c,7,item 9,", 1, "col_all")
  check({ "jgV", "g=" }, "a,1.25,2,3/b,4.00,5,6/c,7.00,item 9,", 1, "col_all")
  check({ "g=j" }, "a,1.25,2,3/b,4.00,5,6/c,7,item 9,")
  check({ "g==" }, "a,1.25,2.00,3.00/b,4,5,6/c,7,item 9,")
  check({ ">$", "g=ip", "." }, "a,1.250,2.0,3.0/b,4.000,5.0,6.0/c,7.000,item 9,", 2)
  check({ "g=w" }, "a,1.25,2,3/b,4,5,6/c,7,item 9,", 0)
  check({ ">dw" }, "a,1.25,2,3/b,4,5,6/c,7,item 9,", 0)

  check({ "<C-a>" }, "a,2.25,2,3/b,4,5,6/c,7,item 9,")
  check({ "5<C-x>" }, "a,-3.75,2,3/b,4,5,6/c,7,item 9,")
  check({ "3<C-a>", "j", "." }, "a,4.25,2,3/b,7,5,6/c,7,item 9,", 2)
  check({ "vjjl", "<C-a>" }, "a,2.25,3,3/b,5,6,6/c,8,item 10,")
  check({ "lvj", "10g<C-a>" }, "a,1.25,12,3/b,4,25,6/c,7,item 9,")
  check({ "0<C-a>" }, "a,1.25,2,3/b,4,5,6/c,7,item 9,", 0)

  for _, case in ipairs({
    { "9", 1, "10" }, { "0", -1, "-1" }, { "-1", 1, "0" }, { "0.1", 1, "1.1" }, { ".5", 1, "1.5" }, { "-0.5", 1, "0.5" },
    { "1,999", 1, "2,000" }, { "999", 1, "1000" }, { "12%", 1, "13%" }, { "1e3", 1, "1001" }, { "0.12", 0.01, "0.13" },
    { "0.5", 0.01, "0.51" }, { "v007", 1, "v008" }, { "2024-01-05", 1, "2025-01-05" }, { "item 9 of 10", 1, "item 10 of 10" },
    { "item 0", -1, "item 0" },
  }) do
    assert_eq(engine.increment(case[1], case[2]), case[3], case[1])
  end
  assert_eq(engine.increment("abc", 1), nil)

  -- Numbers with separators are numbers
  for text, value in pairs({ ["1,234"] = 1234, ["-1,234,567.89"] = -1234567.89, ["12,345"] = 12345, ["1,234.5%"] = 12.345 }) do
    assert_eq(engine.parse_number(text), value, text)
  end
  for _, text in ipairs({ "1,23", "1234,567", "1,,234", ",123", "1,2345", "1,234,", "1,234.5.6" }) do
    assert_eq(engine.parse_number(text), nil, text)
  end
  local buf = make_buf({ "1,500\t2,500\t" })
  local sess = masu.open({ bufnr = buf, cursor_line = 1 })
  sess:jump(1, 3)
  sess:set_active_cell_value("=SUM(A1:B1)")
  assert_eq(sess.state.cells[1][3].rendered, "4000")
  sess:jump(1, 1)
  sess:adjust_decimals(1)
  assert_eq(sess.state.cells[1][1].rendered, "1,500.0")
  sess:close()
  cleanup_buf(buf)
  assert_eq(engine.increment("", 1), nil)
end)

test("Text objects work in selections: viw, viW, vip, vap; and with operators: dip", function()
  with_child({ "a\tb", "c\td", "\t", "\t", "e\tf", "g\t" }, vim.empty_dict(), function(keys, lua)
    local sel = "return { S.state.selection_mode, require('masu.state').get_selection_bounds(S.state) }"
    keys("vip")
    assert_eq(lua(sel), { "row", 1, 1, 2, 2 })
    keys("<Esc>", "gg", "vap")
    assert_eq(lua(sel), { "row", 1, 1, 4, 2 })
    keys("<Esc>", "G", "vap")
    assert_eq(lua(sel), { "row", 3, 1, 6, 2 }, "no empty rows after: takes the ones before")
    keys("<Esc>", "gg", "0", "viW")
    assert_eq(lua(sel), { "cell", 1, 1, 1, 2 })
    keys("<Esc>", "0", "viw")
    assert_eq(lua(sel), { "cell", 1, 1, 1, 1 })
    keys("iz", "<Esc>")
    assert_eq(lua("return { vim.bo.filetype, S.state.selection_mode }"), { "masu", "none" })
    keys("dip")
    assert_eq(lua("return { S.state.nrows, rows()[3][1] }"), { 4, "e" })
  end)
end)

test("A enters text after the last non-empty cell, I at the start of the first cell", function()
  with_child({ "a\tb\tc\td", "\t\tx\t", "1\t2\t3\t4", "\t\t\t" }, vim.empty_dict(), function(keys, lua)
    keys("j", "A", "new", OK)
    assert_eq(lua("return rows()[2]"), { "", "", "x", "new" })
    keys("I", "p", OK)
    assert_eq(lua("return rows()[2]"), { "p", "", "x", "new" })
    keys("$", "I", "q", OK)
    assert_eq(lua("return rows()[2]"), { "qp", "", "x", "new" })

    -- A full row grows the table, as one undo step, and not at all when cancelled
    local n = lua("return #S.undo_stack")
    keys("j", "A", "zzz", "<Esc>", ":q<CR>")
    assert_eq(lua("return { S.state.ncols, #S.undo_stack, S.state.cursor.r, S.state.cursor.c }"), { 4, n, 3, 1 })
    keys("A", "5", OK)
    assert_eq(lua("return { S.state.ncols, rows()[3][5], #S.undo_stack }"), { 5, "5", n + 1 })
    keys("u")
    assert_eq(lua("return S.state.ncols"), 4)

    keys("3G", "I", "0", OK)
    assert_eq(lua("return rows()[3]"), { "01", "2", "3", "4" })
    keys("G", "A", "e", OK)
    assert_eq(lua("return rows()[4]"), { "e", "", "", "" }, "empty row starts at the first column")
    keys(".", ".")
    assert_eq(lua("return rows()[4]"), { "e", "e", "e", "" }, "dot repeats A")
  end)
end)

test("A function is defined in one place: evaluation and completion follow engine.FUNCTIONS", function()
  with_child({ "1", "2", "" }, vim.empty_dict(), function(keys, lua)
    lua([[
      local list = require("masu.engine").FUNCTIONS
      table.insert(list, { name = "TAX", signature = "TAX(value)", desc = "With tax", fn = function(x) return x * 2 end })
      table.insert(list, { name = "SPAN", signature = "SPAN(range, ...)", desc = "Max - min", aggregate = true,
        fn = function(nums) return math.max(unpack(nums)) - math.min(unpack(nums)) end })
    ]])
    assert_eq(lua([[
      local function words(text)
        local _, items = require("masu.editor").candidates(text, S.state, 3, 1)
        return vim.tbl_map(function(i) return i.word end, items)
      end
      return { words("=ta"), words("=TAX("), words("=sp"), words("=SPAN(") }
    ]]), { { "TAX(" }, {}, { "SPAN(" }, { "A1:A2" } })
    keys("G", "i", "=tax(A2)+SPAN(A1:A2)", OK)
    assert_eq(lua("return rows()[3][1]"), "5")
  end)
end)

test("ROUNDDOWN / ROUNDUP / ABS, and % as percent", function()
  with_child({ "100\t-2.5\tx", "" }, vim.empty_dict(), function(_, lua)
    local function eval(formula)
      return lua([[
        local st = S.state
        st.cells[2][1].formula = ...
        require("masu.engine").recalculate(st)
        return st.cells[2][1].rendered
      ]], formula)
    end
    for formula, expected in pairs({
      ["=ROUNDDOWN(1234.567, 2)"] = "1234.56",
      ["=ROUNDDOWN(1280*1.1+0.9)"] = "1408",
      ["=ROUNDDOWN(1299, -2)"] = "1200",
      ["=ROUNDDOWN(B1, 0)"] = "-2",
      ["=ROUNDDOWN(0-0.5, 0)"] = "0",
      ["=ROUNDDOWN(1.15*100, 0)"] = "115", -- 114.99999999999999
      ["=ROUNDUP(1234.561, 2)"] = "1234.57",
      ["=ROUNDUP(1201, -2)"] = "1300",
      ["=ROUNDUP(B1, 0)"] = "-3",
      ["=ROUNDUP(A1*1.1, 0)"] = "110", -- 110.00000000000001
      ["=ROUNDUP(0, 0)"] = "0",
      ["=ABS(B1)"] = "2.5",
      ["=abs(B1-A1)"] = "102.5",
      ["=ABS(C1)"] = "#ERR",
      ["=ABS()"] = "#ERR",
      ["=ROUNDUP(1/0, 0)"] = "#DIV/0",
      ["=ROUNDUP(1, C1)"] = "#ERR",
      ["=A1*10%"] = "10",
      ["=A1*(1+10%)"] = "110",
      ["=A1%"] = "1",
      ["=1/10%"] = "10",
      ["=4^50%"] = "2",
      ["=-10%+1"] = "0.9",
      ["=(A1+B1)%*100"] = "97.5",
      ["=SUM(A1:B1)%*100"] = "97.5",
      ["=1/ABS(B1*(1+1))%"] = "20",
      ["=ROUNDDOWN(A1*12.5 %, 0)"] = "12",
      ["=100%%"] = "0.01",
      ["=7%3"] = "#ERR", -- not modulo
      ["=7%A1"] = "#ERR",
      ["=7%(3)"] = "#ERR",
      ["=%5"] = "#ERR",
      ["=5*%"] = "#ERR",
      ["=)%"] = "#ERR",
    }) do
      assert_eq(eval(formula), expected, formula)
    end
  end)
end)

test("gv selects the previous area again", function()
  with_child({ "1\t2\t3", "4\t5\t6", "7\t8\t9" }, vim.empty_dict(), function(keys, lua)
    local function selection()
      return lua([[
        local st = S.state
        return { st.selection_mode, st.anchor.r, st.anchor.c, st.cursor.r, st.cursor.c }
      ]])
    end
    keys("g", "v")
    assert_eq(selection()[1], "none", "nothing to select yet")

    -- After <Esc>, after an operator, and after bulk entry; the cursor end is kept
    keys("gg0l", "v", "j", "l", "<Esc>", "gg0", "gv")
    assert_eq(selection(), { "cell", 1, 2, 2, 3 })
    keys("o", "y", "gv")
    assert_eq(selection(), { "cell", 2, 3, 1, 2 })
    keys("c", "x", "<CR>", "gv", "A", "y", "<CR>")
    assert_eq(lua("return rows()"), { { "1", "xy", "xy" }, { "4", "xy", "xy" }, { "7", "8", "9" } })

    -- The mode is kept; while selecting, the two areas are exchanged
    keys("G0", "V", "<Esc>", "gg", "gv")
    assert_eq(selection(), { "row", 3, 1, 3, 1 })
    keys("<Esc>", "gg0", "v", "l", "gv")
    assert_eq(selection(), { "row", 3, 1, 3, 1 })
    keys("gv")
    assert_eq(selection(), { "cell", 1, 1, 1, 2 })

    -- Clamped when the rows are gone
    keys("<Esc>", "2G", "V", "j", "d", "gv")
    assert_eq(selection(), { "row", 1, 2, 1, 2 })
  end)
end)

test("c / I / A on a selection enter text in every cell", function()
  with_child({ "a\tb\tc", "1\t2\t", "3\t4\t", "5\t6\t" }, vim.empty_dict(), function(keys, lua)
    local function rows()
      return lua("return rows()")
    end
    local original = rows()
    local n = lua("return #S.undo_stack")

    -- c: formulas are adjusted per cell; one undo step; the cursor returns to the first cell
    keys("2G$", "v", "G", "c", "=A2*B2", "<CR>")
    assert_eq(lua("return vim.tbl_map(function(r) return S.state.cells[r][3].formula end, { 2, 3, 4 })"),
      { "=A2*B2", "=A3*B3", "=A4*B4" })
    assert_eq(lua("return { #S.undo_stack, S.state.cursor.r, S.state.cursor.c, S.state.selection_mode }"), { n + 1, 2, 3, "none" })

    -- I / A leave formulas alone, also when applied twice with :w
    keys("0", "v", "G", "$", "I", "x", "<Esc>", ":w<CR>", "A", "y", "<Esc>", ":wq<CR>")
    assert_eq({ rows()[2][1], rows()[2][2] }, { "xy1", "xy2" })
    assert_eq(rows()[4][2], "xy6")
    assert_eq(lua("return S.state.cells[4][3].formula"), "=A4*B4")
    keys("u", "u", "u")
    assert_eq(rows(), original, "undo")

    keys("2G0", "v", "j", "A", "kg", "<CR>")
    assert_eq({ rows()[2][1], rows()[3][1], rows()[4][1] }, { "1kg", "3kg", "5" })
    keys("l", ".")
    assert_eq({ rows()[2][2], rows()[3][2], rows()[4][2] }, { "2kg", "4kg", "6" }, "dot repeats on the same size")
    keys("u", "u")

    -- Cancelled: nothing changes
    keys("2G0", "v", "j", "I", "zzz", "<Esc>", ":q<CR>")
    assert_eq(rows(), original)

    -- Linewise c is still cc
    keys("2G", "V", "j", "c", "new", "<CR>")
    assert_eq({ rows()[2], rows()[3] }, { { "new", "", "" }, { "", "", "" } })
  end)
end)

test("<C-Space> / <S-Space> select column / row", function()
  with_child(SHEET, vim.empty_dict(), function(keys, lua)
    keys("j", "l", "<C-Space>")
    assert_eq(lua("return { require('masu.state').get_selection_bounds(S.state) }"), { 1, 2, 4, 2 })
    keys("<Esc>", "<S-Space>")
    assert_eq(lua("return { require('masu.state').get_selection_bounds(S.state) }"), { 2, 1, 2, 4 })
  end)
end)

test("Split position / size options and validation", function()
  local dims = "return { vim.api.nvim_win_get_height(S.win), vim.api.nvim_win_get_width(S.win), vim.api.nvim_win_get_position(S.win) }"
  with_child(SHEET, vim.empty_dict(), function(_, lua)
    local d = lua(dims)
    assert_true(math.abs(d[1] - 20) <= 1 and d[2] == 120 and d[3][1] > 15, "default is the bottom half: " .. vim.inspect(d))
  end)
  with_child(SHEET, { split = { position = "right" } }, function(_, lua)
    local d = lua(dims)
    assert_true(d[2] == 60 and d[3][2] == 60, "right half: " .. vim.inspect(d))
  end)
  with_child(SHEET, { split = { position = "top", size = 10 } }, function(_, lua)
    local d = lua(dims)
    assert_true(math.abs(d[1] - 10) <= 1 and d[3][1] == 0, "top 10 lines: " .. vim.inspect(d))
  end)
  local notify, msg = vim.notify, nil
  vim.notify = function(m) msg = m end
  masu.setup({ split = { position = "botom" } })
  vim.notify = notify
  assert_true(msg:find("bottom, top, left, right", 1, true) ~= nil, "lists valid values")
  assert_eq(masu.config.split.position, "bottom")
end)

--------------------------------------------------------------------------------
-- Summary
--------------------------------------------------------------------------------
io.write(string.format("\nTest Summary: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  vim.cmd("cq 1")
end
