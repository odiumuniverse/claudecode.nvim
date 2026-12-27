# claudecode.nvim

[![CI](https://github.com/odiumuniverse/claudecode.nvim/actions/workflows/ci.yml/badge.svg)](https://github.com/odiumuniverse/claudecode.nvim/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/odiumuniverse/claudecode.nvim)](https://github.com/odiumuniverse/claudecode.nvim/releases)
[![Neovim 0.11+](https://img.shields.io/badge/Neovim-0.11%2B-57A143?logo=neovim&logoColor=white)](https://neovim.io)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](https://github.com/odiumuniverse/claudecode.nvim/blob/main/LICENSE)

**Claude Code in Neovim, with Cursor-style review: keep or revert each change Claude makes, hunk by hunk.**

Built on [coder/claudecode.nvim](https://github.com/coder/claudecode.nvim) and kept up to date with it. The plugin connects the `claude` CLI to Neovim over the protocol of Anthropic's VS Code extension and adds:

- **Hunk review**: keep or revert each change, not the whole file.
- **Notes for Claude**: write what to rework right under the line, in any file, then send every note at once.
- **Zen mode**: Claude full screen inside Neovim, the code one key away.
- **Accounts**: `:ClaudeCode run 1` switches the Claude account through [cswap](https://github.com/realiti4/claude-swap).

https://github.com/user-attachments/assets/d73ae76b-5275-43ff-a12c-5db5bcab75b1

Claude runs as the unmodified `claude` binary, signed in with your own subscription. You need Neovim 0.11+ (older versions get upstream's behavior), and `git` to review the edits Claude makes through Bash. The full reference is `:help claudecode`.

## Install

With LazyVim, copy [lazyvim/claudecode.lua](https://github.com/odiumuniverse/claudecode.nvim/blob/main/lazyvim/claudecode.lua) to `~/.config/nvim/lua/plugins/claudecode.lua` instead of the `ai.claudecode` extra. With plain lazy.nvim:

```lua
{
  "odiumuniverse/claudecode.nvim",
  dependencies = { "folke/snacks.nvim" },
  event = "VeryLazy", -- so a file Claude edited before a restart comes back under review
  keys = {
    { "<leader>at", "<cmd>ClaudeCode<cr>", desc = "Toggle Claude" },
    { "<leader>ak", "<cmd>ClaudeCodeReview<cr>", desc = "Files waiting for review" },
    { "<leader>an", "<cmd>ClaudeCodeReviewNotes<cr>", desc = "Notes for Claude" },
    { "<M-z>", "<cmd>ClaudeCodeZen<cr>", desc = "Claude zen" },
  },
  opts = {},
}
```

Start Claude from Neovim (`:ClaudeCode`, zen or `cz`): the review hooks ride on that launch. `:checkhealth claudecode` checks the connection, the hooks and zen.

From upstream we keep `:ClaudeCode [args]`, `:ClaudeCodeFocus`, `:ClaudeCodeSend`, `:ClaudeCodeAdd` and `:ClaudeCodeTreeAdd`, and all its options. The commands that review replaces, or that the plugin does on its own, are gone: `:ClaudeCodeDiffAccept`, `:ClaudeCodeOpen`, `:ClaudeCodeStart` and the like.

## Modes

Claude's permission mode picks the review; shift+tab in Claude switches it.

| Claude's mode                        | What happens to an edit                                       |
| ------------------------------------ | ------------------------------------------------------------- |
| Manual (`default`)                   | The proposal opens in Neovim; you decide before Claude writes |
| Auto, `bypassPermissions`, `dontAsk` | Claude writes; the changes wait for you as hunks              |
| Accept edits                         | Claude writes; the plugin keeps the edit without review       |
| Plan                                 | The plan opens in Neovim for your notes                       |

`<leader>am` in the LazyVim spec starts Claude in Manual mode. A Claude you start outside Neovim has no hooks and no review after write.

## Hunk review

Claude edits your files; the plugin shows each change on top of the code: deleted lines in red above it, added lines in green, changed words highlighted. The statusline says what Claude does and counts what waits: `Claude: 2/5 Writing tests · review: 4 files`.

| Key                         | Action                          |
| --------------------------- | ------------------------------- |
| `cs` / `cx`                 | Keep / revert the hunk          |
| `cS` / `cX`                 | Keep / revert the whole file    |
| `<leader>ak` / `<leader>ax` | Visual: keep / revert the lines |
| `]k` / `[k`                 | Next / previous hunk, then file |
| `cr` / `cR`                 | Note for Claude / send all      |
| `<leader>ak`                | Files waiting for review        |
| `<leader>aK`                | All changes in one buffer       |
| `<leader>an`                | Your notes                      |

After `cs` or `cx` the cursor moves on. `cr` and `<leader>an` work in every file, also on code Claude never touched: say what to change, and the edit comes back as hunks. Claude learns what you reverted with its next step. Your own edits outside a hunk stay yours. Review survives restarts and follows git: a commit counts as keeping.

Reviewed: Edit, Write, MultiEdit, NotebookEdit, and the files Bash changes in git repositories and their worktrees. Not reviewed: binary files, files over 2 MB, changes made outside Claude. Details: `:help claudecode-review`.

## Review before write

In Manual mode the proposal opens in place of the file, with the same hunks and keys. Once every hunk is decided, Claude gets the text you kept; `:w` answers at once, `cS` and `cX` take or refuse it all. `cr` reverts a hunk with a reason, and Claude reworks it in the same turn. `review.before_write = false` brings back upstream's diff views.

## Claude's plan

When Claude asks you to approve its plan, the plan file opens in Neovim. Leave notes on its lines with `cr`, and `cR` puts them into Claude's dialog as "Tell Claude what to change": Claude rewrites the plan, and the window shows the new one. Approve in Claude's dialog; the window goes back to your file.

## Zen mode

`<M-z>` puts Claude full screen in a tab of its own and brings you back to the code. When Claude proposes an edit, zen steps aside and returns once you have decided. `:ClaudeCodeZen --resume` passes its arguments to `claude`. `bin/cz` opens Neovim straight into zen:

```sh
ln -s ~/.local/share/nvim/lazy/claudecode.nvim/bin/cz ~/.local/bin/cz
cz --resume
```

## Worktrees

When Claude moves into a git worktree, Neovim follows: its directory and the open files switch to the worktree's copies, and come back when Claude leaves. `worktree.follow = false` turns this off.

## Accounts

`:ClaudeCode run <account>` runs Claude as one of your [cswap](https://github.com/realiti4/claude-swap) accounts, by number, alias or email; `<Tab>` completes them. The account sticks for every later launch from this Neovim. A running Claude is replaced without asking.

```vim
:ClaudeCode run 1 --resume
```

## Options

They go into the same `opts` as upstream's. The ones you are most likely to change:

```lua
opts = {
  review = {
    before_write = true,     -- review Manual-mode proposals; false: upstream's diff views
    advance = "hunk",        -- after cs/cx: "hunk", "file", or false to stay
    hint_overflow = "above", -- a hint too long for its line: "above" the hunk or "statusline"
    picker = "auto",         -- "snacks", "fzf" or "select"
    keymaps = { keep = "cs", revert = "cx" },
  },
  zen = { keymap = "<M-z>" },
  worktree = { follow = true },
}
```

Every option, highlight group and event is in `:help claudecode-options`. `diff_opts.provider` lets your own UI answer Claude's proposals: `:help claudecode-diff-provider`.

## Development

```sh
mise install && mise run setup
mise run all          # format, lint and upstream's tests
scripts/test-nvim.sh  # our specs in a real Neovim
fork/sync.sh          # merge upstream/main
```

Our code lives in `lua/claudecode/review/`, `hooks/`, `zen/` and `features/`; upstream's files get only small marked seams. Design notes: [docs/DESIGN.md](https://github.com/odiumuniverse/claudecode.nvim/blob/main/docs/DESIGN.md). Changes: [docs/CHANGELOG.md](https://github.com/odiumuniverse/claudecode.nvim/blob/main/docs/CHANGELOG.md).

## License

MIT. Copyright (c) 2025 Coder Technologies Inc. and (c) 2026 odiumuniverse. See [LICENSE](https://github.com/odiumuniverse/claudecode.nvim/blob/main/LICENSE).
