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

  masu.setup({ window = "float" })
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
test("Selection modes (v, V, C-v, gV, ga, o, Esc) and extmark cell-only boundaries", function()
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
  sess:move(1, 1) -- now anchor=(2,2), cursor=(3,3)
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
  sess:move(1, 0)
  assert_eq({ state_mod.get_selection_bounds(sess.state) }, { 2, 1, 3, 3 })

  -- Column data selection `<C-v>` excludes header row 1!
  sess:clear_selection_mode()
  sess:jump(1, 2)
  sess:toggle_selection("col_data")
  sess:move(0, 1)
  assert_eq({ state_mod.get_selection_bounds(sess.state) }, { 2, 2, 4, 3 })

  -- Column full selection `gV` includes header row 1!
  sess:clear_selection_mode()
  sess:jump(2, 2)
  sess:toggle_selection("col_all")
  assert_eq({ state_mod.get_selection_bounds(sess.state) }, { 1, 2, 4, 2 })

  -- Entire table selection `ga`
  sess:toggle_selection("all")
  assert_eq({ state_mod.get_selection_bounds(sess.state) }, { 1, 1, 4, 3 })

  sess:close()
  masu.setup({ window = "float" })
  cleanup_buf(buf)
end)

test("Auto-SUM (vertical, horizontal, 2D, single-cell), row insert/delete with formula shifting", function()
  local buf = make_buf({
    "Item\tQ1\tQ2",
    "A\t10\t20",
    "B\t30\t40",
  })

  local sess = masu.open({ bufnr = buf, cursor_line = 1 })

  -- 2D selection B2:C3 -> auto_sum appends row 4 with SUM(B2:B3) and SUM(C2:C3)
  sess:jump(2, 2)
  sess:toggle_selection("cell")
  sess:jump(3, 3)
  sess:auto_sum()
  assert_eq(sess.state.nrows, 4)
  assert_eq(sess.state.cells[4][2].formula, "=SUM(B2:B3)")
  assert_eq(sess.state.cells[4][2].rendered, "40")
  assert_eq(sess.state.cells[4][3].formula, "=SUM(C2:C3)")
  assert_eq(sess.state.cells[4][3].rendered, "60")

  -- Horizontal selection B2:C2 -> auto_sum appends col D with SUM(B2:C2)
  sess:jump(2, 2)
  sess:toggle_selection("cell")
  sess:jump(2, 3)
  sess:auto_sum()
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
  sess:delete_row()
  assert_eq(sess.state.nrows, 4)
  assert_eq(sess.state.cells[4][2].formula, "=SUM(B2:B3)")
  assert_eq(sess.state.cells[4][2].rendered, "40")

  -- Single-cell auto_sum on empty D3 (to the right of 30, 40)
  sess:jump(3, 4)
  sess:auto_sum()
  -- D2 above is numeric (30), so single-cell checks above first -> SUM(D2:D2) = 30
  assert_eq(sess.state.cells[3][4].formula, "=SUM(D2:D2)")

  -- Clear selection (`x`)
  sess:clear_cells()
  assert_eq(sess.state.cells[3][4].raw, "")
  assert_eq(sess.state.cells[3][4].formula, nil)

  sess:close()
  cleanup_buf(buf)
end)

test(":MasuOpen command registration and single-undo write-back with ZZ / q", function()
  local cmds = vim.api.nvim_get_commands({})
  assert_true(cmds.MasuOpen ~= nil, ":MasuOpen command must be registered")

  local buf = make_buf({
    "| Name | Price |",
    "| --- | ---: |",
    "| Pen | 100 |",
  })

  vim.cmd("MasuOpen")
  local float_win = vim.api.nvim_get_current_win()
  assert_true(vim.bo[vim.api.nvim_win_get_buf(float_win)].filetype == "masu")

  -- Press q to close without changing source buffer
  vim.api.nvim_feedkeys("q", "x", false)
  assert_eq(vim.api.nvim_get_current_buf(), buf)
  assert_eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[3], "| Pen | 100 |")

  -- Reopen, edit via keymaps (move to B2, press + for decimal, press ZZ to write & quit)
  vim.cmd("MasuOpen")
  vim.api.nvim_feedkeys("jl+ZZ", "x", false)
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
  sess:delete_row()
  sess:save()
  sess:close()

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert_eq(lines[1], "before")
  assert_eq(lines[#lines], "after")
  assert_eq(#lines, 5)

  -- close_on_save = true closes on `w`
  masu.setup({ window = "float", close_on_save = true })
  vim.api.nvim_win_set_cursor(0, { 3, 0 })
  vim.cmd("MasuOpen")
  vim.api.nvim_feedkeys("w", "x", false)
  assert_eq(vim.api.nvim_get_current_buf(), buf, "w should close when close_on_save=true")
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
  vim.api.nvim_feedkeys("q", "x", false)

  cleanup_buf(mix_buf)
  cleanup_buf(single_buf)
end)

test("Output format conversion: CSV inside Markdown -> Markdown table (W, gf, :MasuOpen to=markdown)", function()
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
  sess:toggle_selection("cell")
  sess:jump(3, 3)
  sess:auto_sum() -- appends row 4 with =SUM(C2:C3) = 2000
  sess:jump(4, 1)
  sess:set_active_cell_value("合計")
  sess:jump(2, 3)
  sess:toggle_selection("col_data")
  sess:toggle_comma()

  -- Simulate `W` picker: verify "markdown" is offered first when src_buf is markdown!
  local orig_select = vim.ui.select
  local captured_choices = nil
  vim.ui.select = function(items, _opts, on_choice)
    captured_choices = items
    on_choice(items[1]) -- pick #1 ("markdown")
  end
  sess:choose_output_format(true)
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
-- Summary
--------------------------------------------------------------------------------
io.write(string.format("\nTest Summary: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  vim.cmd("cq 1")
end
