-- Cell editor with built-in formula completion and signature hints.
local engine = require("masu.engine")
local parser = require("masu.parser")

local M = {}

--- Find the innermost unclosed function call in `text`.
---@param text string
---@return string|nil name Upper-cased function name
local function enclosing_function(text)
  local depth = 0
  for i = #text, 1, -1 do
    local ch = text:sub(i, i)
    if ch == ")" then
      depth = depth + 1
    elseif ch == "(" then
      if depth == 0 then
        local name = text:sub(1, i - 1):match("([A-Za-z_]+)%s*$")
        return name and name:upper() or nil
      end
      depth = depth - 1
    end
  end
  return nil
end

--- Contiguous numeric ranges directly above and to the left of a cell.
---@param st MasuState
---@param r number
---@param c number
---@return table[] { range: string, desc: string }
local function nearby_ranges(st, r, c)
  local function numeric(rr, cc)
    return engine.parse_number(st.cells[rr][cc].raw) ~= nil
  end
  local out = {}
  local first_row = st.has_separator and 2 or 1
  local top = r
  while top - 1 >= first_row and numeric(top - 1, c) do
    top = top - 1
  end
  if top < r then
    out[#out + 1] = { range = parser.cell_ref(top, c) .. ":" .. parser.cell_ref(r - 1, c), desc = "cells above" }
  end
  local left = c
  while left - 1 >= 1 and numeric(r, left - 1) do
    left = left - 1
  end
  if left < c then
    out[#out + 1] = { range = parser.cell_ref(r, left) .. ":" .. parser.cell_ref(r, c - 1), desc = "cells to the left" }
  end
  return out
end

--- Compute completion candidates for the text before the cursor.
---@param before string
---@param st MasuState
---@param r number
---@param c number
---@return number|nil start 1-based byte column where the completed word starts
---@return table[] items complete-items
function M.candidates(before, st, r, c)
  if before:sub(1, 1) ~= "=" then
    return nil, {}
  end
  local word = before:match("[A-Za-z][A-Za-z0-9:]*$") or ""
  local head = before:sub(1, #before - #word)
  if not head:match("[=(,+%-*/^]%s*$") then
    return nil, {}
  end

  local items = {}
  local upper = word:upper()
  local func = enclosing_function(head)

  local def = engine.get_function(func)
  if def and def.aggregate then
    for _, cand in ipairs(nearby_ranges(st, r, c)) do
      if cand.range ~= upper and vim.startswith(cand.range, upper) then
        items[#items + 1] = { word = cand.range, menu = cand.desc, icase = 1 }
      end
    end
  end
  if word ~= "" or not func then
    for _, f in ipairs(engine.FUNCTIONS) do
      if vim.startswith(f.name, upper) then
        items[#items + 1] = { word = f.name .. "(", abbr = f.signature, menu = f.desc, icase = 1 }
      end
    end
  end
  return #before - #word + 1, items
end

--- Append missing closing parentheses to a formula (like Excel does).
---@param text string
---@return string
function M.close_parens(text)
  if text:sub(1, 1) ~= "=" then
    return text
  end
  local _, open = text:gsub("%(", "")
  local _, close = text:gsub("%)", "")
  return text .. string.rep(")", open - close)
end

--- Cycle the reference or range touching the cursor: B2 -> $B$2 -> B$2 -> $B2 -> B2 (Excel's F4).
---@param text string
---@param col number 0-based byte column of the cursor
---@return string text
---@return number col
function M.cycle_absolute(text, col)
  if text:sub(1, 1) ~= "=" then
    return text, col
  end
  local ref = "(%$?)([A-Za-z]+)(%$?)(%d+)"
  local init = 1
  while true do
    local s, e = text:find("[%w_$:]+", init)
    if not s then
      return text, col
    end
    local token = text:sub(s, e)
    if s - 1 <= col and col <= e and (token:match("^" .. ref .. "$") or token:match("^" .. ref .. ":" .. ref .. "$")) then
      local abs_c, _, abs_r = token:match("^" .. ref)
      local next_c, next_r = "$", "$"
      if abs_c ~= "" and abs_r ~= "" then
        next_c = ""
      elseif abs_r ~= "" then
        next_r = ""
      elseif abs_c ~= "" then
        next_c, next_r = "", ""
      end
      local new = token:gsub(ref, function(_, letters, _, row)
        return next_c .. letters .. next_r .. row
      end)
      return text:sub(1, s - 1) .. new .. text:sub(e + 1), s - 1 + #new
    end
    init = e + 1
  end
end

---@param before string
---@return string
local function hint(before)
  if before:sub(1, 1) == "=" then
    local f = engine.get_function(enclosing_function(before))
    if f then
      return string.format(" %s - %s ", f.signature, f.desc)
    end
  end
  return " <CR> ok  <S-CR> newline  <Tab> next  <C-t> $  <Esc> normal "
end

local NORMAL_HINT = " NORMAL  <CR> / :wq ok   :q cancel   i insert "

--- Open the editor over a cell. It starts in insert mode and behaves like a small Vim buffer.
---@param opts { win: number, line: number, col: number, r: number, c: number, state: MasuState, default: string, at_start?: boolean, normal_mode?: boolean, on_submit: fun(value: string, direction: 1|-1|"down"|nil): boolean|nil, on_close: fun(continue: boolean, inserting: boolean) }
function M.open(opts)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  -- "acwrite" makes :w / :wq / ZZ go through BufWriteCmd below
  vim.bo[buf].buftype = "acwrite"
  vim.api.nvim_buf_set_name(buf, string.format("masu://%d/%s", buf, parser.cell_ref(opts.r, opts.c)))
  vim.bo[buf].filetype = "masu_input"
  -- Keep completion plugins from competing with the built-in popup
  vim.b[buf].completion = false
  vim.bo[buf].undolevels = -1 -- `u` must not remove the initial text
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, parser.cell_lines((opts.default:gsub("[\r\n]", " "))))
  vim.bo[buf].undolevels = vim.go.undolevels
  -- Only the user adds line breaks
  vim.bo[buf].textwidth = 0
  vim.bo[buf].wrapmargin = 0
  vim.bo[buf].autoindent = false
  vim.bo[buf].modified = false
  if package.loaded["cmp"] then
    pcall(function()
      vim.api.nvim_buf_call(buf, function()
        require("cmp").setup.buffer({ enabled = false })
      end)
    end)
  end

  local width = math.max(62, vim.fn.strdisplaywidth(opts.default) + 10)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "win",
    win = opts.win,
    bufpos = { opts.line, opts.col },
    row = -1,
    col = -1,
    width = math.min(width, vim.o.columns - 4),
    height = vim.api.nvim_buf_line_count(buf),
    style = "minimal",
    border = "rounded",
    title = " " .. (opts.title or parser.cell_ref(opts.r, opts.c)) .. " ",
    footer = hint(opts.default),
    zindex = 60,
  })
  vim.wo[win].winbar = ""
  vim.wo[win].wrap = false

  local saved_completeopt = vim.o.completeopt
  vim.o.completeopt = "menuone,noinsert"

  local function get_value()
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    if lines[1]:sub(1, 1) == "=" then
      return M.close_parens(table.concat(lines, " "))
    end
    return parser.join_cell_lines(lines)
  end

  local function fit_height()
    if vim.api.nvim_win_is_valid(win) then
      local height = math.min(vim.api.nvim_buf_line_count(buf), math.max(1, vim.o.lines - 6))
      if height ~= vim.api.nvim_win_get_height(win) then
        vim.api.nvim_win_set_height(win, height)
        -- Scroll back: the window was too small when the line was added
        vim.api.nvim_win_call(win, function()
          local view = vim.fn.winsaveview()
          view.topline = 1
          vim.fn.winrestview(view)
        end)
      end
    end
  end

  local done = false
  ---@param submit boolean
  ---@param direction 1|-1|"down"|nil 1, -1: continue with the next / previous cell, in the same mode
  local function finish(submit, direction)
    if done then
      return
    end
    done = true
    -- After :q the buffer is already gone, but then there is nothing to submit
    local value = submit and get_value()
    local inserting = vim.fn.mode():sub(1, 1) == "i"
    vim.o.completeopt = saved_completeopt
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    local continue = submit and opts.on_submit(value, direction) or false
    if inserting and not continue then
      vim.cmd("stopinsert")
    end
    opts.on_close(continue, inserting)
  end

  local function refresh()
    if done or vim.api.nvim_get_current_buf() ~= buf or vim.fn.mode():sub(1, 1) ~= "i" then
      return
    end
    fit_height()
    local before = vim.api.nvim_get_current_line():sub(1, vim.api.nvim_win_get_cursor(win)[2])
    vim.api.nvim_win_set_config(win, { footer = hint(before) })
    local start, items = M.candidates(before, opts.state, opts.r, opts.c)
    if start and #items > 0 then
      vim.fn.complete(start, items)
    elseif vim.fn.pumvisible() == 1 then
      vim.fn.complete(#before + 1, {})
    end
  end

  vim.api.nvim_create_autocmd({ "TextChangedI", "TextChangedP" }, { buffer = buf, callback = refresh })
  vim.api.nvim_create_autocmd("TextChanged", { buffer = buf, callback = fit_height })
  vim.api.nvim_create_autocmd("InsertEnter", {
    buffer = buf,
    callback = function()
      vim.api.nvim_win_set_config(win, { footer = hint(vim.api.nvim_get_current_line()) })
    end,
  })
  vim.api.nvim_create_autocmd("InsertLeave", {
    buffer = buf,
    callback = function()
      if not done and vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_win_set_config(win, { footer = NORMAL_HINT })
      end
    end,
  })
  -- :w applies the value and keeps editing; :wq / :x / ZZ then close the window themselves
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
      opts.on_submit(get_value())
      vim.bo[buf].modified = false
    end,
  })
  -- :q discards without asking for "!"
  vim.api.nvim_create_autocmd("QuitPre", {
    buffer = buf,
    callback = function()
      vim.bo[buf].modified = false
    end,
  })
  vim.api.nvim_create_autocmd("CompleteDone", {
    buffer = buf,
    callback = function()
      -- After accepting e.g. "SUM(", immediately offer its arguments
      if (vim.v.completed_item or {}).word then
        vim.schedule(refresh)
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    callback = function()
      vim.schedule(function()
        finish(false)
      end)
    end,
  })

  --- Insert-mode key that acts as `keys` while the popup is open and runs `fn` otherwise
  local function imap(lhs, keys, fn)
    keys = vim.keycode(keys)
    vim.keymap.set("i", lhs, function()
      if vim.fn.pumvisible() == 1 then
        vim.api.nvim_feedkeys(keys, "in", false)
      elseif fn then
        fn()
      end
    end, { buffer = buf, nowait = true })
  end
  imap("<CR>", "<C-y>", function() finish(true, "down") end)
  -- Many terminals send <S-CR> / <C-CR> as <CR>; <C-j> always works
  for _, lhs in ipairs({ "<S-CR>", "<C-CR>", "<C-j>" }) do
    vim.keymap.set("i", lhs, function()
      local close_popup = vim.fn.pumvisible() == 1 and "<C-e>" or ""
      vim.api.nvim_feedkeys(vim.keycode(close_popup .. "<C-j>"), "in", false)
    end, { buffer = buf, nowait = true })
  end
  imap("<Tab>", "<C-y>", function() finish(true, 1) end)
  -- Select with <Down>/<Up> semantics so browsing does not insert text
  imap("<C-n>", "<Down>")
  imap("<C-p>", "<Up>")
  imap("<S-Tab>", "<Up>", function() finish(true, -1) end)
  local function cycle_reference()
    local pos = vim.api.nvim_win_get_cursor(win)
    local text, col = M.cycle_absolute(vim.api.nvim_get_current_line(), pos[2])
    vim.api.nvim_set_current_line(text)
    vim.api.nvim_win_set_cursor(win, { pos[1], col })
  end
  vim.keymap.set({ "i", "n" }, "<F4>", cycle_reference, { buffer = buf, nowait = true })
  -- For terminals where <F4> is taken. Insert mode only: <C-t> is often mapped in normal mode
  vim.keymap.set("i", "<C-t>", cycle_reference, { buffer = buf, nowait = true })
  -- Do not wait for longer global mappings that start with <Esc>
  vim.keymap.set("i", "<Esc>", "<Esc>", { buffer = buf, nowait = true })
  local function nmap(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true })
  end
  nmap("<CR>", function() finish(true, "down") end)
  nmap("<Tab>", function() finish(true, 1) end)
  nmap("<S-Tab>", function() finish(true, -1) end)

  if not opts.at_start then
    vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
  end
  local last = vim.api.nvim_win_get_cursor(win)[1]
  local line_end = #vim.api.nvim_get_current_line()
  if opts.normal_mode then
    vim.api.nvim_win_set_cursor(win, { last, math.max(0, line_end - 1) })
    vim.api.nvim_win_set_config(win, { footer = NORMAL_HINT })
  elseif vim.fn.mode():sub(1, 1) == "i" then
    -- Coming from the previous cell with <Tab>
    vim.api.nvim_win_set_cursor(win, { last, line_end })
  else
    vim.cmd(opts.at_start and "startinsert" or "startinsert!")
  end
end

return M
