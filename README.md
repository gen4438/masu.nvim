<p align="center">
  <img src="assets/logo-wordmark.svg" alt="masu.nvim logo" width="480">
</p>

# masu.nvim

*masu* (マス) is Japanese for the squares that make up a grid.

Pure Lua spreadsheet mode plugin for Neovim (0.10+, zero external dependencies).  
Open a Markdown table, TSV, CSV, or space-delimited table in a temporary spreadsheet UI, apply Excel-like number formatting and formulas, and save the result back to the original file with `:w`.

![Opening a Markdown table, filling it with formulas, and saving it back](assets/demo.gif)

## Features

- **Markdown / TSV / CSV / Space-delimited support**:
  - `:MasuOpen` in normal mode detects contiguous `|`-prefixed Markdown table lines around the cursor (preserving alignments, indentation, and escaped `\|`), or auto-detects the whole buffer as TSV, CSV (RFC 4180 quoting/escaping), or space-delimited (preserving single-space vs multi-space column alignment and indentation).
  - Visual selection (`:'<,'>MasuOpen`) opens the selected line range with automatic format detection.
  - Optional format override & conversion with completion:
    - `:MasuOpen [markdown|tsv|csv|space]` (specify input format)
    - `:MasuOpen to=markdown` (auto-detect input, write back as Markdown table)
    - `:MasuOpen csv markdown` / `:MasuOpen auto markdown` (specify input & output format)
- **Multibyte safe**: Uses `vim.fn.strdisplaywidth()` so Japanese / CJK full-width characters never break grid, Markdown, or aligned space-delimited tables.
- **Non-destructive formatting & metadata**:
  - Separates raw precision from formatted display (`decimals`, `,`, `%`).
  - Files get the displayed values only. Formulas and formats are kept in memory until the buffer is wiped out or Neovim exits.
  - Markdown tables can optionally persist them in an HTML comment below the table (see [Keeping formulas in the file](#keeping-formulas-in-the-file)).
  - TSV, CSV, and space-delimited tables always contain pure data strings (CSV automatically quotes values containing `,` or `"` such as `"1,234.50"`).
  - Detects manual buffer edits on reopen by comparing `rendered` values and discards stale cell metadata automatically.
- **Sandboxed formula engine**:
  - A1 / range references (`A1`, `AA12`, `B2:D5`, case-insensitive), absolute references (`$B$2`, `B$2`, `$B2`), `+ - * / ^ ( )`, and `%` as percent like in Excel (`=B2*10%`, `=B2*(1+10%)`; it is never modulo).
  - Built-in functions: `SUM`, `AVG` / `AVERAGE`, `MIN`, `MAX`, `COUNT`, `ROUND`, `ROUNDDOWN`, `ROUNDUP`, `ABS`.
  - Recursive dependency resolution, cycle detection (`#CYCLE`), division-by-zero (`#DIV/0`), and syntax/runtime errors (`#ERR`) inside a sandboxed `load(..., "t", env)` environment.

## Installation (lazy.nvim)

```lua
{
  "gen4438/masu.nvim",
  cmd = { "MasuOpen", "MasuNew" },
  opts = {}, -- the defaults open the bottom half of the screen
}
```

## Try it

Open this file in Neovim and follow along. `:w` saves the file, so work on a copy (`:saveas /tmp/masu-example.md`) if you want to keep the original.

### Formulas and number formats

Put the cursor on the table below and run `:MasuOpen`.

| Item   |   Price | Qty | Amount |
| :----- | ------: | --: | -----: |
| Apple  |     120 |  35 |        |
| Banana |    98.5 |  60 |        |
| Coffee | 1480.75 |   7 |        |
| Total  |         |     |        |

| Type | What happens |
|---|---|
| `2G$` | Go to row 2, last column (`D2`) |
| `i` `=B2*C2` `<CR>` | Enter a formula; `<CR>` moves to the cell below |
| `.` `j` `.` | Repeat it for the next two rows, as `=B3*C3` and `=B4*C4` |
| `j` `i` `=su` `<Tab>` `<Tab>` `<CR>` | Complete `SUM(`, then the range above: `=SUM(D2:D4)` |
| `gV` `g=` | Select the column and align the decimals |
| `g,` | Add thousands separators; the column is still selected |
| `:wq` | Save and close |

The table in the file becomes:

```markdown
| Item   |   Price | Qty |    Amount |
| :----- | ------: | --: | --------: |
| Apple  |     120 |  35 |  4,200.00 |
| Banana |    98.5 |  60 |  5,910.00 |
| Coffee | 1480.75 |   7 | 10,365.25 |
| Total  |         |     | 20,475.25 |
```

Run `:MasuOpen` on the table again to continue where you left off, or press `u` to take back the whole edit. The formulas are only remembered until you quit Neovim; to keep them in the file, see [Keeping formulas in the file](#keeping-formulas-in-the-file).

### Moving things around

Run `:MasuOpen` on this table.

| Task   | Mon | Tue | Wed |
| ------ | --- | --- | --- |
| Design | x   |     |     |
| Build  |     | x   | x   |
| Test   |     |     | x   |

| Type | What happens |
|---|---|
| `3G` `dd` `p` | Move the `Build` row below `Test` |
| `gg` `$` `gV` `gd` | Remove the `Wed` column |
| `0` `gp` | Put it back, right after `Task` |
| `$` `go` `i` `Thu` `<CR>` | Add a column at the right end |
| `u` `u` ... | Undo step by step |
| `:q!` | Close without saving |

### CSV to Markdown

Select the three lines inside the block with `V`, then run `:'<,'>MasuOpen to=markdown` and `:wq`.

```csv
city,population
Tokyo,"14,000,000"
Osaka,"8,800,000"
```

### Calculator

Put the cursor on the colon below, run `:MasuNew`, and type `=1280*1.1` `<CR>` `:wq`. The result is inserted as plain text.

Price including tax:

## Creating a table

`:MasuNew [{rows}x{cols}] [markdown|tsv|csv|space]` starts a new table at the cursor, ready to type into (1x1 by default; grow it with `go` and `o`). Nothing is inserted until you save.

- **A single cell is inserted as plain text** right after the cursor, which makes it a calculator: `:MasuNew`, `=1280*1.1`, `<CR>`, `:wq` inserts `1408`.
- **Anything larger becomes a table** below the cursor line (in its place if the line is blank). The format defaults to Markdown, or to the type of a CSV / TSV file.

`:MasuOpen` does the same where there is no table, for example in the prose of a Markdown file. Only plain text, CSV and TSV buffers are opened as a whole; for other files, select the lines first.

## Configuration

Default values:

```lua
opts = {
  window = "split",
  close_on_save = false,
  output_format = nil,
  metadata_comment = false,
  split = {
    position = "bottom",
    size = 0.5,
  },
  float = {
    border = "rounded",
    max_width_ratio = 0.9,
    max_height_ratio = 0.85,
  },
}
```

| Option | Accepted values | Description |
|---|---|---|
| `window` | `"split"`, `"float"` | Open in a split or a floating window |
| `close_on_save` | `true`, `false` | Close spreadsheet mode after `:w` |
| `output_format` | `nil`, `"markdown"`, `"tsv"`, `"csv"`, `"space"` | Format written back (`nil` keeps the input format) |
| `metadata_comment` | `true`, `false` | Keep formulas and formats in an HTML comment below Markdown tables (see [below](#keeping-formulas-in-the-file)) |
| `split.position` | `"bottom"`, `"top"`, `"left"`, `"right"` | Side of the screen used by the split |
| `split.size` | number | Up to `1`: fraction of the screen (`0.5` = half). Above `1`: lines (`bottom` / `top`) or columns (`left` / `right`) |
| `float.border` | `"rounded"`, `"single"`, `"double"`, `"solid"`, `"shadow"`, `"none"` | Border style (see `:help nvim_open_win()`) |
| `float.max_width_ratio` | `0` - `1` | Maximum width as a fraction of the screen |
| `float.max_height_ratio` | `0` - `1` | Maximum height as a fraction of the screen |

### Keeping formulas in the file

By default, only the displayed values are written to the file. Formulas, number formats and hidden digits (`1234.567` shown as `1,234.6`) are kept in memory: they are still there when you reopen the table, but are lost when you quit Neovim or wipe out the buffer.

With `metadata_comment = true`, saving a Markdown table that uses any of them adds one line directly below it:

```markdown
| Item  | Price | Qty |   Amount |
| :---- | ----: | --: | -------: |
| Apple |   120 |  35 | 4,200.00 |
<!-- masu: {"D2":{"formula":"=B2*C2","decimals":2,"comma":true,"rendered":"4,200.00"}} -->
```

- `:MasuOpen` restores the formulas and formats from it, also after a restart or on another computer.
- It is invisible when the Markdown is rendered, but it is part of the file: it shows up in the source and in diffs, and anyone who gets the file can read the formulas and the unrounded values.
- It grows with the number of cells that have a formula or format.
- Keep it directly below the table. If you edit a cell by hand, the formula and format of that cell are dropped the next time you open the table.

Existing comments are read with either setting. With `false`, **saving the table removes its comment**.

This applies to Markdown only. Nothing is ever added to CSV, TSV and space-delimited files.

## Keymaps (inside spreadsheet mode)

Press `g?` to show this list inside Neovim. **A cell is a word, a run of non-empty cells is a WORD, and a row is a line**; with that in mind, Vim's grammar applies. Keys not listed here keep their usual meaning, including your own mappings.

### Motions

| Key | Moves to | After an operator (`y`, `d`, `c`, `>`, ...) |
|---|---|---|
| `h` / `l` | Left / right cell | Cells before / from the cursor |
| `w`, `e`, `<Tab>` / `b`, `<S-Tab>` | Next / previous cell, continuing on the next / previous row | Cells from / before the cursor (stays in the row) |
| `W` / `B` / `E` | Next / previous start, or end, of a run of non-empty cells | `dW` up to the next run, `dE` to the end of the run, `dB` back to its start (stays in the row) |
| `0`, `^` / `$` | First / last column | Cells up to there |
| `j`, `<CR>` / `k` | Row below / above | Whole rows |
| `gg` / `G` / `{n}G` | First / last / nth row | Whole rows up to there |
| `iw`, `aw` | - | The cell |
| `iW` / `aW` | - | The run of non-empty cells around the cursor / including the empty cells next to it |
| `ip` / `ap` | - | The run of non-empty rows around the cursor / including the empty rows next to it |
| `/`, `n`, `<C-d>`, mouse, ... | Nearest cell | Works within a row, or for whole rows |

Most terminals send `<C-i>` as `<Tab>`, so in the sheet `<C-i>` usually moves to the next cell instead of through the jump list.

### Operators

| Key | Action |
|---|---|
| `y{motion}` | Copy: `yw` cell, `yy` row, `y$`, `yj`, `yG`, ... |
| `gy{motion}` | Copy the **reference** instead of the contents, for use in a formula: `gyw` copies `C2`, a selection `C2:C4`, `gyy` the row, `gV` `gy` the column (with its header). Insert it in the cell editor with `<C-r>"`, or `p` in normal mode |
| `d{motion}` | Delete: `dw` empties the cell, `dd` removes the row, `d$`, `dj`, ... |
| `gd{motion}` | Delete and close the gap: `gdw` moves the cells on the right one to the left, `gdd` = `dd`. With a column selection (`gV` `gd`) the columns are removed |
| `>{motion}` / `<{motion}` | More / fewer decimal places: `>w` cell, `>>` all numbers in the row, `>j`, ... In a selection `>` / `<`, with a count for several places (`2>`); the selection stays, so `<` `<` `<` goes on |
| `g={motion}` | Align decimal places to the longest one, per column: `gV` `g=` this column, `g=ip` the whole table, `g==` across the row |
| `<C-a>` / `<C-x>` | Add / subtract 1, or the count, for the cell or every number in the selection. Text works too (`item 9` → `item 10`) |
| `g<C-a>` / `g<C-x>` | In a selection: add 1, 2, 3, ... (turns a column of `0` into a sequence) |
| `c{motion}` | Change: `cw` cell, `cc` empties the row and edits its first cell, ... |
| `x` `X` `D` `C` `Y` `S` | Same as `dl` `dh` `d$` `c$` `y$` `cc` |
| `.` | Repeat the last change (formulas are adjusted as if copied) |

Counts (`3yw`, `2dd`, `d2j`) and registers (`"ayw`) work. `d` empties cells and the other cells do not move; `gd` closes the gap. References in formulas follow cells shifted by `gi` / `ga` / `gd`. With a selection, operators apply to it directly.

The `g` variants shift the rest of the row, the plain keys keep every other cell in place:

| | Keep the table's shape | Shift the row |
|---|---|---|
| Enter | `i` / `a` | `gi` / `ga` |
| Delete | `dw` | `gdw` |
| Paste | `p` / `P` | `gp` / `gP` |

### Entering text in many cells

Select cells with `v` or columns with `gV`, then, as in Vim's blockwise visual mode:

| Key | Action |
|---|---|
| `c` | Replace every selected cell with the text. Formulas are adjusted per cell: `=B2*C2` becomes `=B3*C3` one row down |
| `I` / `A` | Add the text at the start / end of every selected cell, including empty ones. Cells with a formula are left alone |

Confirm with `<CR>`. It is one undo step, and `.` repeats it on the same number of cells from the cursor. With rows selected (`V`), `c` is `cc`: it empties the rows and edits the first cell.

### Other keys

| Category | Key | Action |
|---|---|---|
| Select | `v` / `<C-v>` | Select cells |
| | `V` / `<S-Space>` | Select rows |
| | `gV` / `<C-Space>` | Select columns |
| | `iw` `iW` `ip` ... (while selecting) | Select a text object: `viW`, `vip`, ... (`ggVG` selects the entire table) |
| | `gv` | Select the previous area again, e.g. after `y` or `c` (while selecting: exchange the two areas) |
| | `o` (while selecting) | Swap selection anchor and cursor |
| | `<Esc>` | Clear selection |
| Edit | `i` / `a` | Edit cell (type `=` first for a formula) |
| | `gi` / `ga` | **Insert** a cell at / after the cursor and shift the rest of the row to the right (adds a column if the row is full) |
| | `A` | Enter text right of the last non-empty cell of the row (adds a column if the row is full, which stays even when confirmed empty) |
| | `I` | Edit the first cell of the row, with the cursor at its start |
| | `o` / `O` | Insert empty row below / above |
| | `go` / `gO` | Insert empty column to the right / left (`$go`: at the right end, `3go`: three columns) |
| | `dd` / `gV` `gd` | Remove the row / column (`gV` `d` only empties the column) |
| Paste | `p` | Copied rows: insert as **new rows** below. Cells: paste **over** cells, from the cursor to the right |
| | `P` | Copied rows: insert as **new rows** above. Cells: paste **over** cells to the left, the last one at the cursor |
| | `p` (while selecting) | Overwrite / fill the selection (e.g. `yy`, then `V` `p` on another row) |
| | `gp` / `gP` | Copied rows: same as `p` / `P`. Cells: **insert** after / at the cursor and shift the rest of the row to the right (`gdw` `gP` restores, `gdw` `gp` swaps two cells). Columns (`gV`): insert as new columns |
| Undo | `u` / `<C-r>` | Undo / redo |
| Number format | `g,` | Toggle thousands separator. Like `>`, `<` and `g=`, the keys in this group keep the selection, so that they can be combined and repeated (`<Esc>` ends it) |
| | `g%` | Toggle percentage |
| | `g0` | Reset number format |
| Save / Exit | `:w` | Save to the source file |
| | `:wq` / `:x` / `ZZ` | Save and close (`ZZ` is Vim's own, so it follows your mappings) |
| | `:q` / `:q!` | Close (`:q` refuses if there are unsaved changes) / discard changes |
| | `:MasuFormat [markdown\|csv\|tsv\|space]` | Format written by the next `:w` (without argument: pick from a list) |

`<S-Space>` only reaches Neovim in terminals that support extended keys (kitty, WezTerm, Ghostty, foot, ...; tmux needs `extended-keys on`). If the terminal, OS, or an input method captures `<S-Space>` / `<C-Space>`, use `V` / `gV`.

### Saving

Saving replaces the table in the source buffer as a single undo step **and writes that file to disk**, including any other unsaved changes in it. If the source buffer has no file, only the buffer is updated. Lines added or removed around the table while the sheet is open are handled; if the table itself was edited, masu.nvim asks before overwriting it. `[+]` in the sheet means there are unsaved changes.

### Copying

- Formulas are copied with relative references: `=B2*C2` copied one row down becomes `=B3*C3`. Deleting and pasting (`dw`, `p`) keeps references as they are.
- Use `$` to keep a reference fixed when copying: `$B$2` (both), `B$2` (row), `$B2` (column). Press `<C-t>` while typing to switch between them (or `<F4>`, as in Excel).
- Copied cells also go to the Vim register as TSV, and TSV text from other applications (such as Excel) can be pasted with `p`. The system clipboard is used when `clipboard=unnamedplus` is set, or with `"+y` / `"+p`.

### Entering formulas

Edit a cell and type `=`: a popup lists the available functions with their arguments. Inside a function, the numeric range above / to the left of the cell is suggested.

| Key | Action |
|---|---|
| `<Tab>` / `<CR>` | Accept the completion while the popup is open |
| `<C-n>` / `<C-p>` | Select next / previous candidate |
| Arrow keys | After `=`, an operator, `(`, `,` or `:`: enter a reference by moving to the cell. Press again to move on, type to continue the formula. Elsewhere they move the cursor (or select in the popup) |
| `v` (after an arrow key) | Extend that reference to a range with the arrow keys; `v` again stops. `o` moves the other end |
| `h` `j` `k` `l` `w` `b` `W` `0` `$` `gg` `G` `3G` ... (after an arrow key) | The motions of the sheet, with counts, until you type on with an operator, `,`, `)`, ... (`^` is the power operator here) |
| `<S-Arrow>` | Extend to a range without `v`, if your terminal passes these keys on |
| `<CR>` | Confirm and go to the cell below (missing `)` are added) |
| `<S-CR>` / `<C-CR>` / `<C-j>` | Line break in the cell |
| `<Tab>` / `<S-Tab>` | Confirm and edit the next / previous cell, staying in the same mode |
| `<C-t>` / `<F4>` | Cycle the reference at the cursor: `B2` → `$B$2` → `B$2` → `$B2`. `<F4>` also works in normal mode |
| `<Esc>` | Normal mode |

The cell editor is a small Vim buffer, so normal mode motions and operators (`ciw`, `b`, `u`, `o` for a new line, ...) work. In normal mode:

| Key | Action |
|---|---|
| `<CR>` | Confirm and go to the cell below |
| `:wq` / `ZZ` | Confirm and stay on the cell |
| `<Tab>` / `<S-Tab>` | Confirm and edit the next / previous cell, staying in the same mode |
| `:w` | Apply to the sheet and keep editing |
| `:q` | Close without applying |

A line break is shown as such in the sheet and stored as the two characters `\n` in the file, since these formats have one line per row. Any `\n` already in the file is shown as a line break, too.

`<S-CR>` and `<C-CR>` only reach Neovim in terminals that support extended keys (see the note on `<S-Space>`); otherwise they act as `<CR>`. `<C-j>` works everywhere.

For example, `i` `=su` `<Tab>` `<Tab>` `<CR>` below a column of numbers enters `=SUM(B2:B5)`. To pick the cells yourself: `=` `<Left>` `<Left>` `*` `<Left>` in `D2` enters `=B2*C2`, and `=SUM(` `<Up>` `v` `<Up>` `<Up>` in `C5` enters `=SUM(C2:C4)`.

### Adding a function

The built-in set is small on purpose: masu.nvim is for quick edits, not a replacement for Excel. Functions are defined in one place, `M.FUNCTIONS` in [`lua/masu/engine.lua`](lua/masu/engine.lua). An entry added there works in formulas and shows up in completion, argument hints, and the `g?` help:

```lua
-- =TAX(B2): `fn` gets the arguments as they are
{
  name = "TAX",
  signature = "TAX(value)",
  desc = "With tax",
  fn = function(x) return x * 1.1 end,
},
-- =SPAN(B2:B5): with `aggregate`, `fn` gets a list of all numbers in the arguments,
-- and completion suggests nearby ranges
{
  name = "SPAN",
  signature = "SPAN(range, ...)",
  desc = "Max - min",
  aggregate = true,
  fn = function(nums) return math.max(unpack(nums)) - math.min(unpack(nums)) end,
},
```

Names are upper case here; formulas accept any case.

## Running Tests

```bash
nvim --headless -u NONE --cmd "set rtp+=." -l tests/run_tests.lua
```

## Recording the demo

```bash
uv run scripts/demo/record.py
```

Rewrites `assets/demo.gif` by driving Neovim in tmux. The keys and timings are in `scenario()` in [`scripts/demo/record.py`](scripts/demo/record.py); use `--font` / `--font-bold` if you don't have Hack Nerd Font Mono.

## License

[MIT](LICENSE)
