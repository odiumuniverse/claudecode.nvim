# Changelog

## 1.6.0 (2026-12-28)

Notes on any code, every change waiting for review in one buffer, Claude's plan in Neovim and Claude's state in the statusline. Upstream merged up to `d9ab81b` (2026-12-14): Claude can run in a Ghostty or Rex pane beside Neovim.

### Upgrading

- In Ghostty (macOS) or Rex, `terminal.provider = "auto"` runs Claude in a pane of that terminal, not in Neovim. Zen needs Claude inside Neovim: `terminal.provider = "snacks"` keeps it there.

### Added

- Notes on any code: `cr` and `<leader>an` work in every file, also where Claude changed nothing, and Claude's edit comes back as hunks (`:help claudecode-notes`).
- `:edit claude://review` (`<leader>aK` in the LazyVim spec) shows every change waiting for review in one buffer; `cs`, `cx`, `cS`, `cX` decide there, Enter opens the file at the hunk (`:help claudecode-review-all`).
- Claude's plan opens in Neovim when Claude asks you to approve it; notes on it go into Claude's dialog as what to change (`:help claudecode-plan`).
- The statusline says what Claude does: working, the task in progress (`2/5 Writing tests`), waiting for you, done. A turn that ends out of sight shows a notification (`:help claudecode-review-status`).
- `terminal.provider = "ghostty"` or `"rex"`: Claude in a split of that terminal beside Neovim. Review, notes and `:ClaudeCode run` work with it (`:help claudecode-pane`).

## 1.5.0 (2026-12-09)

Six months of upstream fixes: coder/claudecode.nvim merged up to `b9a7edf` (2026-12-03), 244 commits to the Claude terminal, the connection to Claude, selection tracking, `openFile` and @mentions.

### Upgrading

- The Claude terminal buffer has the filetype `claudecode`, and Ctrl-Z in it suspends Neovim.
- The docs are much shorter; `:help claudecode` holds the details.

### Fixed

- Closing the Claude terminal stops Claude, and a plugin reload finds the Claude that runs.
- Autocmds of other plugins no longer move the Claude terminal into the wrong window.
- A dead connection drops fast; a live Claude no longer times out.
- @mentions arrive once and in order, with absolute paths; `:ClaudeCodeAdd` takes paths with spaces.
- `openFile` selects the lines Claude asks for and leaves your Visual mode, unsaved text and focus alone.
- The selection Claude sees counts multibyte characters and Select mode as Neovim does.
- Project folders with spaces, commas, `$` or `\` in the name work.

## 1.4.0 (2026-10-23)

Changes from outside Claude stay out of Claude's hunks, and a part of a hunk can be kept or reverted.

### Upgrading

- With LazyVim on fzf-lua the lists open in fzf-lua; `review.picker = "snacks"` keeps snacks.picker.
- The list no longer reverts a file whose buffer has unsaved edits.
- In Visual mode `<leader>ak` keeps and `<leader>ax` reverts the selected lines.

### Added

- Keep or revert a part of a hunk: select lines, then `<leader>ak` or `<leader>ax`.
- `review.hint_overflow`: a hint too long for its line goes above the hunk or to the statusline.
- `:checkhealth claudecode` names other plugins' mappings that the review keys hide.

### Fixed

- A formatter, `git stash pop` or another editor changing a file under review no longer adds to Claude's hunks, and a revert keeps that change.
- The changed words of added lines light up again.
- Reverting a new file from the list says so and removes the folders it leaves empty.
- A proposal opens with the cursor on its first hunk.

## 1.3.0 (2026-10-21)

Review follows git and worktrees, and Neovim follows Claude into a worktree.

### Upgrading

- Committing a file counts as keeping it; after a partial commit only the uncommitted hunks wait.
- Neovim changes its directory to the worktree Claude works in (`worktree.follow = false` turns this off).
- The list of files puts the path last: `+12 -3  3 hunks · 1 note  14:58  lua/cart.lua`.

### Added

- `<Tab>` picks several files in the list; `<A-o>` keeps and `<A-x>` reverts them all.
- The list shows when each file came under review, and its branch.

### Fixed

- Files you committed, switched or pulled no longer stay on the list for good.
- Bash in a worktree outside the project is reviewed.
- A message to Neovim at a hit-enter prompt is no longer lost.
- A proposal with nothing to review goes back accepted, not rejected.

## 1.2.0 (2026-10-21)

Notes you can read over before sending, Claude's notifications in Neovim, and ten upstream commands removed.

### Upgrading

- Gone: `:ClaudeCodeDiffAccept`, `:ClaudeCodeDiffDeny`, `:ClaudeCodeCloseAllDiffs` (use `cS`, `cX`, `:w`), `:ClaudeCodeOpen`, `:ClaudeCodeClose` (use `:ClaudeCode`), `:ClaudeCodeStart`, `:ClaudeCodeStop`, `:ClaudeCodeStatus` (use `:checkhealth claudecode`), `:ClaudeCodeSelectModel` (use `:ClaudeCode --model`) and `:ClaudeCodeSendText`.
- In a buffer under review `c` waits for its next key without a timeout.
- Shift+Enter in a file under review sends your notes.
- Claude started from Neovim shows its notifications with `vim.notify`.
- `ClaudeCodeReviewNoteSign` is now `ClaudeCodeReviewNoteBorder`.

### Added

- `<leader>an` lists your notes before you send them.
- `cr` in a proposal rejects a hunk with a reason, and Claude reworks it in the same turn.
- The list of files counts the hunks and notes of each file.

### Fixed

- Bash edits in a folder of several repositories are reviewed.
- An untracked file Bash rewrites is reviewed.
- The Bash snapshot no longer takes your `index.lock`.
- A note keeps its line after you save and close its file.

## 1.1.0 (2026-10-20)

Notes for Claude, a cursor that moves on by itself, and faster keys.

### Upgrading

- The review keys moved from `ko`, `kx`, `KO`, `KX` to `cs`, `cx`, `cS`, `cX`.
- After `cs` or `cx` the cursor moves to the next hunk (`review.advance = false` keeps it).

### Added

- Notes for Claude: `cr` on a line, `cR` sends them all.
- `]k` and `[k` go on to the next and previous file.
- The hint numbers the hunks (`2/5`), and the statusline counts the files that wait.

### Fixed

- A branch switch by Claude no longer floods review with the files git checked out.

## 1.0.0 (2026-10-20)

The first release, built on [coder/claudecode.nvim](https://github.com/coder/claudecode.nvim) at `2390c6e` (2026-06-25).

### Added

- Hunk review of Edit, Write, MultiEdit, NotebookEdit and Bash edits, kept across restarts.
- Claude learns what you reverted.
- Review before write in Manual mode; the review follows Claude's permission mode.
- Zen mode (`<M-z>`, `bin/cz`).
- Accounts through cswap (`:ClaudeCode run`).
- `diff_opts.provider`, `:help claudecode`, health checks and a LazyVim spec.
