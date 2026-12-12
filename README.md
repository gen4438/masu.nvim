# masu.nvim

Pure Lua spreadsheet mode plugin for Neovim (0.10+, zero external dependencies).  
Open a Markdown table, TSV, CSV, or space-delimited table in a temporary spreadsheet UI, apply Excel-like number formatting and formulas, and write the result back to the original buffer in a single undoable edit.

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
  - Markdown tables persist formulas/formats in an HTML comment directly below the table (`<!-- masu: {...} -->`, omitted when unused).
  - TSV, CSV, and space-delimited tables keep metadata in session memory (automatically freed on `BufWipeout`) and write pure data strings to the file (CSV automatically quotes values containing `,` or `"` such as `"1,234.50"`).
  - Detects manual buffer edits on reopen by comparing `rendered` values and discards stale cell metadata automatically.
- **Sandboxed formula engine**:
  - A1 / range references (`A1`, `AA12`, `B2:D5`, case-insensitive), `+ - * / ^ ( )`.
  - Built-in functions: `SUM`, `AVG` / `AVERAGE`, `MIN`, `MAX`, `COUNT`, `ROUND`.
  - Recursive dependency resolution, cycle detection (`#CYCLE`), division-by-zero (`#DIV/0`), and syntax/runtime errors (`#ERR`) inside a sandboxed `load(..., "t", env)` environment.

## Installation (lazy.nvim)

```lua
{
  dir = "/path/to/masu.nvim",
  cmd = "MasuOpen",
  opts = {
    window = "float",       -- "float" | "split"
    close_on_save = false,  -- true to close spreadsheet mode on w / <C-s> / W
    output_format = nil,    -- nil keeps input format; or "markdown"|"tsv"|"csv"|"space"
    float = {
      border = "rounded",
      max_width_ratio = 0.9,
      max_height_ratio = 0.85,
    },
    split = {
      position = "botright",
      height = nil,
    },
  },
}
```

## Keymaps (inside spreadsheet mode)

| Category | Key | Action |
|---|---|---|
| Move | `h` / `j` / `k` / `l` | Move cursor by cell |
| | `<Tab>` / `<S-Tab>` | Move right / left |
| | `0` / `$` / `gg` / `G` | First col / last col / first row / last row |
| Select | `v` | Toggle rectangular cell selection |
| | `V` | Toggle row selection |
| | `<C-v>` | Toggle column selection (data rows only, excluding row 1 header) |
| | `gV` | Toggle full column selection (including row 1 header) |
| | `ga` | Select entire table |
| | `o` (while selecting) | Swap selection anchor and cursor |
| | `<Esc>` | Clear selection |
| Format | `+` / `-` | Increase / decrease decimal places |
| | `,` | Toggle 3-digit comma separator |
| | `%` | Toggle percentage display |
| | `r` | Reset formatting |
| Edit / Calc | `i` / `<CR>` | Edit active cell |
| | `=` | Enter formula (prefilled with `=`) |
| | `s` | Insert / auto-compute `SUM` below or to the right of selection |
| | `x` | Clear selected cells |
| Rows | `o` (not selecting) / `O` | Insert empty row below / above |
| | `dd` | Delete current row (or selected rows) |
| Save / Exit | `w` / `<C-s>` | Write back to source buffer (using current output format) |
| | `W` | Pick output format (`markdown`/`csv`/`tsv`/`space`) and write back |
| | `gf` | Change output format for subsequent `w` / `<C-s>` / `ZZ` |
| | `ZZ` | Write back and close |
| | `q` | Close without writing |

## Running Tests

```bash
nvim --headless -u NONE --cmd "set rtp+=." -l tests/run_tests.lua
```
