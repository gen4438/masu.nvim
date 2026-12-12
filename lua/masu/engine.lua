local parser = require("masu.parser")

local M = {}

--- Check whether a number is finite (not NaN, not +/-inf).
---@param n any
---@return boolean
local function is_finite(n)
  return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

--- Parse a string into a finite number, supporting plain numbers, comma-grouped numbers, and percentages.
---@param str string|nil
---@return number|nil
function M.parse_number(str)
  if type(str) ~= "string" then
    return nil
  end
  local trimmed = str:match("^%s*(.-)%s*$")
  if trimmed == "" then
    return nil
  end

  -- Plain number (reject Lua's "inf" / "nan" strings)
  local lower = trimmed:lower()
  if lower:find("inf", 1, true) or lower:find("nan", 1, true) then
    return nil
  end

  local direct = tonumber(trimmed)
  if direct ~= nil and is_finite(direct) then
    return direct
  end

  -- Comma-grouped number: e.g. "1,234", "-1,234,567.89"
  local int = trimmed:match("^[+-]?(%d[%d,]*)%.?%d*$")
  if int and int:gsub("^%d%d?%d?", "", 1):gsub(",%d%d%d", "") == "" then
    local stripped = trimmed:gsub(",", "")
    local n = tonumber(stripped)
    if n ~= nil and is_finite(n) then
      return n
    end
  end

  -- Percentage string: e.g. "12.5%", "-1,234.5%"
  local pct_body = trimmed:match("^([+-]?[%d,]+%.?%d*)%%$") or trimmed:match("^([+-]?%.%d+)%%$")
  if pct_body then
    local stripped = pct_body:gsub(",", "")
    local n = tonumber(stripped)
    if n ~= nil and is_finite(n) then
      return n / 100
    end
  end

  return nil
end

--- Round a number half-away-from-zero to `digits` decimal places (digits may be negative).
---@param val number
---@param digits number|nil
---@return number
function M.round(val, digits)
  local d = digits or 0
  d = d >= 0 and math.floor(d) or math.ceil(d)
  if d == 0 then
    if val >= 0 then
      return math.floor(val + 0.5 + 1e-12)
    else
      return math.ceil(val - 0.5 - 1e-12)
    end
  elseif d > 0 then
    local mult = 10 ^ d
    if val >= 0 then
      return math.floor(val * mult + 0.5 + 1e-12) / mult
    else
      return math.ceil(val * mult - 0.5 - 1e-12) / mult
    end
  else
    local div = 10 ^ (-d)
    local scaled = val / div
    if scaled >= 0 then
      return math.floor(scaled + 0.5 + 1e-12) * div
    else
      return math.ceil(scaled - 0.5 - 1e-12) * div
    end
  end
end

--- Round toward zero (math.floor) or away from zero (math.ceil) to `digits` decimal places.
---@param val number
---@param digits number may be negative
---@param towards fun(n: number): number applied to the absolute value
---@return number
function M.round_directed(val, digits, towards)
  local d = digits >= 0 and math.floor(digits) or math.ceil(digits)
  local scale = 10 ^ math.abs(d)
  local scaled = d >= 0 and math.abs(val) * scale or math.abs(val) / scale
  -- Like Excel, use 15 significant digits: 100 * 1.1 is 110.00000000000001 and must not round up to 111
  local n = towards(tonumber(string.format("%.15g", scaled)))
  n = d >= 0 and n / scale or n * scale
  return (val < 0 and n ~= 0) and -n or n
end

--- Format a number cleanly without floating-point noise (e.g. 0.1+0.2 -> "0.3").
---@param num number
---@return string
function M.format_clean_number(num)
  if math.abs(num) < 1e-14 then
    return "0"
  end
  if math.abs(num) < 1e15 and math.abs(num - math.floor(num + 0.5)) < 1e-12 then
    local rounded = math.floor(num + 0.5)
    if rounded == 0 then
      return "0"
    end
    return string.format("%.0f", rounded)
  end
  if math.abs(num) >= 1e-6 and math.abs(num) < 1e15 then
    local s = string.format("%.10f", num)
    s = s:gsub("(%..-)0+$", "%1"):gsub("%.$", "")
    if s == "-0" then
      return "0"
    end
    return s
  end
  local s = string.format("%.12g", num)
  if s == "-0" then
    return "0"
  end
  return s
end

--- Insert 3-digit comma separators into the integer part of a numeric string.
---@param num_str string
---@return string
local function add_commas(num_str)
  local sign, int_part, frac_part = num_str:match("^([+-]?)(%d+)(.*)$")
  if not int_part then
    return num_str
  end
  local k
  repeat
    int_part, k = int_part:gsub("^(%d+)(%d%d%d)", "%1,%2")
  until k == 0
  return sign .. int_part .. frac_part
end

--- Add `n` to the number in a cell value, like <C-a> in Vim. Keeps decimals, separators and "%".
--- In other text the first number is changed ("item 9" -> "item 10", "v007" -> "v008").
---@param raw string
---@param n number
---@return string|nil value nil when there is no number
function M.increment(raw, n)
  local lead, sign, int, frac, tail = raw:match("^(%s*)([+-]?)([%d,]*)(%.?%d*)(%%?%s*)$")
  local num = M.parse_number(raw)
  if num and int and (int .. frac):find("%d") then
    local value = tonumber((sign == "-" and "-" or "") .. int:gsub(",", "") .. frac) + n
    -- Decimals of the step, e.g. 0.01 for cells shown as percentages
    local step_frac = string.format("%.10g", math.abs(n)):match("%.(%d+)$") or ""
    local str = string.format("%." .. math.max(#frac - 1, #step_frac, 0) .. "f", value)
    if not str:find("[1-9]") then
      str = str:gsub("^%-", "")
    end
    return lead .. (int:find(",", 1, true) and add_commas(str) or str) .. tail
  elseif num then
    return M.format_clean_number(num + n)
  end

  local s, e = raw:find("%d+")
  if not s then
    return nil
  end
  local digits = raw:sub(s, e)
  local value = math.max(0, tonumber(digits) + n)
  local width = digits:sub(1, 1) == "0" and #digits or 1
  return raw:sub(1, s - 1) .. string.format("%0" .. width .. ".0f", value) .. raw:sub(e + 1)
end

--- Determine current visible decimal places of a cell (used when +/- adjusts decimals from nil).
---@param cell MasuCell
---@return number
function M.get_current_decimals(cell)
  if cell.decimals ~= nil then
    return cell.decimals
  end
  local sample = cell.rendered
  if not sample or sample == "" then
    sample = cell.raw or ""
  end
  local cleaned = sample:gsub(",", ""):gsub("%%$", ""):match("^%s*(.-)%s*$")
  local frac = cleaned:match("%.(%d+)$")
  if frac then
    return #frac
  end
  return 0
end

--- Format a MasuCell into its display string based on raw value and formatting flags.
---@param cell MasuCell
---@return string
function M.format_cell(cell)
  local raw = cell.raw or ""
  if raw == "" or raw:sub(1, 1) == "#" then
    return raw
  end

  local num = M.parse_number(raw)
  if num == nil then
    return raw
  end

  local has_format = (cell.decimals ~= nil) or cell.comma or cell.percent

  -- Preserve exact raw string for unformatted non-formula cells
  if not has_format and cell.formula == nil then
    return raw
  end

  local display_num = cell.percent and (num * 100) or num
  local suffix = cell.percent and "%" or ""
  local str

  if cell.decimals ~= nil then
    local d = math.max(0, math.floor(cell.decimals))
    local rounded = M.round(display_num, d)
    if math.abs(rounded) == 0 then
      rounded = 0
    end
    str = string.format("%." .. tostring(d) .. "f", rounded)
  else
    -- Keep raw decimal precision when not scaled by percent and not a formula
    if not cell.percent and cell.formula == nil then
      local cleaned_raw = raw:match("^%s*(.-)%s*$"):gsub(",", "")
      if cleaned_raw:match("^[+-]?%d+%.?%d*$") then
        str = cleaned_raw
      else
        str = M.format_clean_number(display_num)
      end
    else
      str = M.format_clean_number(display_num)
    end
  end

  -- Values typed with separators keep them when only the decimals change
  if cell.comma or raw:find(",", 1, true) then
    str = add_commas(str)
  end

  return str .. suffix
end

--- Tokenize and transpile a spreadsheet formula (starting with '=') into safe Lua expression code.
---@param formula string
---@return string|nil lua_expr
---@return string|nil err_code
function M.transpile_formula(formula)
  if type(formula) ~= "string" or formula:sub(1, 1) ~= "=" then
    return nil, "#ERR"
  end

  -- "$" only matters when a formula is copied, so evaluate $B$2 as B2 (a stray "$" stays and is an error)
  local body = formula:sub(2)
  body = body:gsub("()%$?([A-Za-z]+)%$?(%d+)", function(pos, col, row)
    if not body:sub(pos - 1, pos - 1):match("[%w_$]") or pos == 1 then
      return col .. row
    end
  end)
  local tokens = {}
  local i = 1
  local len = #body
  local prev_kind = "start" -- "start" | "op" | "lparen" | "comma" | "value" | "rparen" | "func"
  local operand -- index of the token where the last complete value starts (for "%")
  local open = {} -- the same for every unclosed "("

  while i <= len do
    local ch = body:sub(i, i)
    if ch:match("%s") then
      i = i + 1
    else
      -- 1. Range reference: e.g. A2:B10
      local col1, row1_s, col2, row2_s = body:match("^([A-Za-z]+)(%d+):([A-Za-z]+)(%d+)", i)
      if col1 then
        local c1 = parser.letters_to_col(col1)
        local r1 = tonumber(row1_s)
        local c2 = parser.letters_to_col(col2)
        local r2 = tonumber(row2_s)
        if not c1 or not r1 or r1 < 1 or not c2 or not r2 or r2 < 1 then
          return nil, "#ERR"
        end
        tokens[#tokens + 1] = string.format("__range(%d,%d,%d,%d)", r1, c1, r2, c2)
        prev_kind = "value"
        operand = #tokens
        i = i + #col1 + #row1_s + 1 + #col2 + #row2_s
      else
        -- 2. Number literal
        local num_lit = body:match("^(%d+%.?%d*[eE][+-]?%d+)", i)
          or body:match("^(%.%d+[eE][+-]?%d+)", i)
          or body:match("^(%d+%.%d+)", i)
          or body:match("^(%.%d+)", i)
          or body:match("^(%d+)", i)
        if num_lit then
          tokens[#tokens + 1] = num_lit
          prev_kind = "value"
          operand = #tokens
          i = i + #num_lit
        else
          -- 3. Identifier (function call or cell reference)
          local ident = body:match("^([A-Za-z_][A-Za-z0-9_]*)", i)
          if ident then
            local next_idx = i + #ident
            local next_non_ws = body:match("^%s*(.)", next_idx)
            if next_non_ws == "(" then
              local fname = ident:upper()
              if not M.get_function(fname) then
                return nil, "#ERR"
              end
              tokens[#tokens + 1] = fname
              prev_kind = "func"
            else
              local r, c = parser.parse_cell_ref(ident)
              if not r or not c then
                return nil, "#ERR"
              end
              tokens[#tokens + 1] = string.format("__cell(%d,%d)", r, c)
              prev_kind = "value"
              operand = #tokens
            end
            i = next_idx
          elseif ch == "+" then
            -- Skip unary '+' since Lua does not support unary '+'
            if prev_kind ~= "start" and prev_kind ~= "op" and prev_kind ~= "lparen" and prev_kind ~= "comma" then
              tokens[#tokens + 1] = "+"
              prev_kind = "op"
            end
            i = i + 1
          elseif ch == "-" or ch == "*" or ch == "/" or ch == "^" then
            tokens[#tokens + 1] = ch
            prev_kind = "op"
            i = i + 1
          elseif ch == "(" then
            tokens[#tokens + 1] = "("
            open[#open + 1] = prev_kind == "func" and #tokens - 1 or #tokens
            prev_kind = "lparen"
            i = i + 1
          elseif ch == ")" then
            tokens[#tokens + 1] = ")"
            operand = table.remove(open)
            prev_kind = "rparen"
            i = i + 1
          elseif ch == "%" and operand and (prev_kind == "value" or prev_kind == "rparen") then
            -- Percent as in Excel, never modulo. It binds tighter than any operator: 1/10% is 1/(10/100)
            tokens[operand] = "(" .. tokens[operand]
            tokens[#tokens + 1] = "/ 100 )"
            i = i + 1
          elseif ch == "," then
            tokens[#tokens + 1] = ","
            prev_kind = "comma"
            i = i + 1
          else
            return nil, "#ERR"
          end
        end
      end
    end
  end

  if #tokens == 0 then
    return nil, "#ERR"
  end

  return table.concat(tokens, " "), nil
end

--- Raise a structured formula error caught by pcall during evaluation.
---@param code string
local function raise_formula_error(code)
  error({ masu_err = code }, 0)
end

--- Flatten scalar and range arguments into a list of finite numbers for aggregate functions.
---@param ... any
---@return number[]
local function collect_numbers(...)
  local nums = {}
  local argc = select("#", ...)
  for idx = 1, argc do
    local arg = select(idx, ...)
    if type(arg) == "table" and arg.__is_range then
      for _, v in ipairs(arg.values) do
        nums[#nums + 1] = v
      end
    elseif type(arg) == "number" then
      if not is_finite(arg) then
        raise_formula_error("#DIV/0")
      end
      nums[#nums + 1] = arg
    elseif type(arg) == "string" then
      local parsed = M.parse_number(arg)
      if parsed ~= nil then
        nums[#nums + 1] = parsed
      end
    end
  end
  return nums
end

local function average(nums)
  if #nums == 0 then
    raise_formula_error("#DIV/0")
  end
  local total = 0
  for _, n in ipairs(nums) do
    total = total + n
  end
  return total / #nums
end

local function check_number(val)
  if type(val) ~= "number" then
    raise_formula_error("#ERR")
  end
  if not is_finite(val) then
    raise_formula_error("#DIV/0")
  end
end

--- Formula function (value, digits) around `round`; digits defaults to 0.
---@param round fun(val: number, digits: number): number
local function rounding(round)
  return function(val, digits)
    check_number(val)
    if digits ~= nil and (type(digits) ~= "number" or not is_finite(digits)) then
      raise_formula_error("#ERR")
    end
    return round(val, digits or 0)
  end
end

---@class masu.Function
---@field name string upper case
---@field signature string shown in the completion popup and as a hint while typing the arguments
---@field desc string
---@field aggregate boolean|nil `fn` gets the list of all numbers in the arguments; completion suggests ranges
---@field fn function otherwise `fn` gets the arguments as they are

--- Functions available in formulas. This is the only place to edit to add one: evaluation,
--- completion, hints and the help window all use this list.
---@type masu.Function[]
M.FUNCTIONS = {
  {
    name = "SUM",
    signature = "SUM(range, ...)",
    desc = "Total of the numbers",
    aggregate = true,
    fn = function(nums)
      local total = 0
      for _, n in ipairs(nums) do
        total = total + n
      end
      return total
    end,
  },
  { name = "AVG", signature = "AVG(range, ...)", desc = "Average of the numbers", aggregate = true, fn = average },
  { name = "AVERAGE", signature = "AVERAGE(range, ...)", desc = "Average of the numbers", aggregate = true, fn = average },
  {
    name = "MIN",
    signature = "MIN(range, ...)",
    desc = "Smallest number",
    aggregate = true,
    fn = function(nums)
      local min = nums[1] or 0
      for _, n in ipairs(nums) do
        min = math.min(min, n)
      end
      return min
    end,
  },
  {
    name = "MAX",
    signature = "MAX(range, ...)",
    desc = "Largest number",
    aggregate = true,
    fn = function(nums)
      local max = nums[1] or 0
      for _, n in ipairs(nums) do
        max = math.max(max, n)
      end
      return max
    end,
  },
  {
    name = "COUNT",
    signature = "COUNT(range, ...)",
    desc = "How many numbers",
    aggregate = true,
    fn = function(nums)
      return #nums
    end,
  },
  {
    name = "ROUND",
    signature = "ROUND(value, digits)",
    desc = "Round to digits",
    fn = rounding(M.round),
  },
  {
    name = "ROUNDDOWN",
    signature = "ROUNDDOWN(value, digits)",
    desc = "Round toward zero",
    fn = rounding(function(val, digits)
      return M.round_directed(val, digits, math.floor)
    end),
  },
  {
    name = "ROUNDUP",
    signature = "ROUNDUP(value, digits)",
    desc = "Round away from zero",
    fn = rounding(function(val, digits)
      return M.round_directed(val, digits, math.ceil)
    end),
  },
  {
    name = "ABS",
    signature = "ABS(value)",
    desc = "Value without its sign",
    fn = function(val)
      check_number(val)
      return math.abs(val)
    end,
  },
}

---@param name string|nil upper case
---@return masu.Function|nil
function M.get_function(name)
  for _, f in ipairs(M.FUNCTIONS) do
    if f.name == name then
      return f
    end
  end
end

--- Recalculate all cells in a MasuState, resolving formula dependencies, cycles, and formatting.
---@param state MasuState
function M.recalculate(state)
  local visiting = {}
  local memo = {}

  local function cell_key(r, c)
    return tostring(r) .. ":" .. tostring(c)
  end

  local env

  ---@return { kind: "number"|"string"|"empty"|"error", value: any }
  local function eval_cell(r, c)
    if r < 1 or r > state.nrows or c < 1 or c > state.ncols then
      return { kind = "empty", value = 0 }
    end

    local key = cell_key(r, c)
    if memo[key] then
      return memo[key]
    end
    if visiting[key] then
      return { kind = "error", value = "#CYCLE" }
    end

    local cell = state.cells[r][c]
    if not cell.formula then
      local raw = cell.raw or ""
      if raw == "" then
        local res = { kind = "empty", value = 0 }
        memo[key] = res
        return res
      end
      local num = M.parse_number(raw)
      if num ~= nil then
        local res = { kind = "number", value = num }
        memo[key] = res
        return res
      end
      local res = { kind = "string", value = raw }
      memo[key] = res
      return res
    end

    visiting[key] = true

    local lua_expr, transpile_err = M.transpile_formula(cell.formula)
    if transpile_err or not lua_expr then
      visiting[key] = nil
      local res = { kind = "error", value = transpile_err or "#ERR" }
      memo[key] = res
      return res
    end

    -- Sandboxed execution: "t" disables binary chunks, env isolates all globals
    local chunk, load_err = load("return (" .. lua_expr .. ")", "formula", "t", env)
    if not chunk or load_err then
      visiting[key] = nil
      local res = { kind = "error", value = "#ERR" }
      memo[key] = res
      return res
    end

    local ok, val = pcall(chunk)
    visiting[key] = nil

    if not ok then
      local code = "#ERR"
      if type(val) == "table" and type(val.masu_err) == "string" then
        code = val.masu_err
      end
      local res = { kind = "error", value = code }
      memo[key] = res
      return res
    end

    if type(val) == "number" then
      if not is_finite(val) then
        local res = { kind = "error", value = "#DIV/0" }
        memo[key] = res
        return res
      end
      local res = { kind = "number", value = val }
      memo[key] = res
      return res
    elseif type(val) == "string" then
      local res = { kind = "string", value = val }
      memo[key] = res
      return res
    else
      local res = { kind = "error", value = "#ERR" }
      memo[key] = res
      return res
    end
  end

  -- Everything a formula can access
  env = {
    __cell = function(tr, tc)
      local ref_res = eval_cell(tr, tc)
      if ref_res.kind == "error" then
        raise_formula_error(ref_res.value)
      elseif ref_res.kind == "empty" then
        return 0
      else
        return ref_res.value
      end
    end,
    __range = function(r1, c1, r2, c2)
      local sr, er = math.min(r1, r2), math.max(r1, r2)
      local sc, ec = math.min(c1, c2), math.max(c1, c2)
      local values = {}
      for rr = sr, er do
        for cc = sc, ec do
          local ref_res = eval_cell(rr, cc)
          if ref_res.kind == "error" then
            raise_formula_error(ref_res.value)
          elseif ref_res.kind == "number" then
            values[#values + 1] = ref_res.value
          end
        end
      end
      return { __is_range = true, values = values }
    end,
  }
  for _, f in ipairs(M.FUNCTIONS) do
    env[f.name] = f.aggregate and function(...)
      return f.fn(collect_numbers(...))
    end or f.fn
  end

  for r = 1, state.nrows do
    for c = 1, state.ncols do
      local cell = state.cells[r][c]
      local res = eval_cell(r, c)
      if cell.formula then
        if res.kind == "error" then
          cell.raw = res.value
        elseif res.kind == "number" then
          cell.raw = M.format_clean_number(res.value)
        elseif res.kind == "string" then
          cell.raw = res.value
        else
          cell.raw = ""
        end
      end
      cell.rendered = M.format_cell(cell)
    end
  end
end

return M
