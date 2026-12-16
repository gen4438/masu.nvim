# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

masu.nvim is a pure Lua spreadsheet mode for Neovim (0.10+, no dependencies). It opens a Markdown / TSV / CSV / space-delimited table in a grid and writes it back to the source file. `README.md` is the complete user-facing specification of keys and behavior; update it together with any change to them.

## Principles

### Quick edits, not Excel

The purpose is to fix up a table without leaving Neovim. Anything advanced is done in Excel.

- Keep the function set small; add one only when it is actually needed. Conditionals (`IF`, `SUMIF`), lookups and date functions are out of scope: they would need comparisons and strings in the formula language.
- No external dependencies or runtimes, which is also why the formula engine is our own.
- Where formulas overlap with Excel, follow Excel (names, rounding, `%` as percent).

### It must feel like Vim

**A cell is a word, a run of non-empty cells is a WORD, a row is a line.** Derive new behavior from this and from what Vim does in the same situation, instead of inventing a key or patching one case.

- Extend the grammar, so that a feature combines with motions, text objects, counts, registers, selections and `.`. A new operator or motion is an entry in a table in `operators.lua`, not a special-cased mapping.
- Plain keys keep the shape of the table (`i`, `dw`, `p` leave other cells in place); their `g` variants shift the rest of the row (`gi`, `gdw`, `gp`).
- A `v` / `gV` selection behaves like blockwise visual mode (`c`, `I`, `A` act on every cell), `V` like linewise.
- Do not shadow keys users map themselves. Put extras behind `g`, leave the rest alone, and prefer Vim's own command over a custom mapping (`ZZ` is deliberately not mapped, so that a user's `<Nop>` applies).
- Use the normal Vim ways to save and quit: `:w` writes the source file, `:q` refuses to drop changes.

## Commands

```bash
# Tests. There is no filter for a single test; the run prints PASS / FAIL per test
nvim --headless -u NONE --cmd "set rtp+=." -l tests/run_tests.lua
nvim --headless -u NONE --cmd "set rtp+=." -l tests/run_tests.lua 2>&1 | grep -A8 -E "FAIL|Summary"

# Re-record assets/demo.gif (drives Neovim in tmux)
uv run scripts/demo/record.py
```

There is no build step and no lint or formatter configuration.

In tests, use `with_child(lines, setup, fn)` for anything involving keys: it starts an embedded Neovim with the sheet open as `S`, and gives `fn` a `keys(...)` and a `lua(code, ...)` function. Calling session methods directly misses mapping, mode and timing problems.

The suite runs with `-u NONE`, so it also misses conflicts with a real configuration, which have been a common source of bugs (which-key triggers, global mappings starting with `y` or `<Esc>`, write-only OSC 52 clipboards). Try key-related changes in tmux with the user's configuration as well.

## Architecture

Flow: `parser` (text → rows) → `state` (`MasuState`: cells, cursor, selection) → `engine` (formulas, number format) → `ui` (session, grid, keys) → `parser` again to serialize on save. `init.lua` holds the configuration and the entry points `open()` / `new()`.

**Rendering and undo.** A change mutates `MasuState` and calls `Session:render()`, which recalculates, records an undo step if the contents differ from the last snapshot (`commit()`), and redraws the whole buffer. There is no explicit "push undo"; rendering halfway through a change splits it into two steps. Snapshots share unchanged rows and cells. Changes made to prepare an edit that may still be cancelled (`A`, `gi`, `ga`) are held in `Session.uncommitted` and taken back by `rollback()`.

**Cursor.** The sheet is a normal, non-modifiable buffer. Native motions (search, scrolling, mouse) are not reimplemented: `sync_cursor()` activates the nearest cell on `CursorMoved`. `cell_spans` maps cells to buffer positions; a cell with line breaks spans several lines.

**Operators** (`operators.lua`) use Vim's real operator-pending mode: the key returns `g@`, buffer-local `o` mappings only resolve a range, and `operatorfunc` does the work. Other native motions are converted from the `'[` / `']` marks. Everything goes through `M.run()`, which also registers the repeat for `.`.

**Cell editor** (`editor.lua`) is a floating buffer with real insert and normal modes, its own completion, and `acwrite` semantics: `:w` applies the value and keeps editing, so `on_submit` can run more than once per edit.

**Formulas.** `engine.transpile_formula()` turns a formula into a Lua expression that runs in a sandboxed environment. `engine.FUNCTIONS` is the single definition of functions for evaluation, completion, hints and help. Adjusting references is in `state.lua`: `translate_formula()` for copying (respects `$`), the shift functions for inserted or deleted rows, columns and cells.

**Saving.** The sheet buffer is `acwrite`, so `:w` triggers `BufWriteCmd`, which replaces the table in the source buffer and writes that file (nested, so the user's format-on-save runs). The table's position is found again by diffing the source buffer against its last known contents (`locate_source()`), not with extmarks. Formulas and formats are kept in memory per source buffer (`tsv_cache` in `state.lua`, where an extmark follows each table between sessions). Only with `metadata_comment = true` are they stored in a `<!-- masu: {...} -->` comment below Markdown tables instead; that comment ends up in users' files, so keep reading its existing keys. On reopening, metadata of a cell whose text no longer matches is dropped.

A line break in a cell is stored as a literal `\n`.
