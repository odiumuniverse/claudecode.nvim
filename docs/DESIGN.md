# claudecode.nvim: design

The decisions behind hunk review, zen and the rest, one or two sentences each, with the reason. How we got there is in `git log`.

## Foundation

1. **The chat is the native `claude` TUI,** talking to Neovim over the IDE protocol. You sign in to the unmodified binary with your own account; no ACP, no Agent SDK.
2. **No MCP server of our own.** Neovim learns about edits from Claude Code hooks; Claude edits only with its own Edit, Write and Bash.
3. **Built on coder/claudecode.nvim,** the `upstream` remote. The repository is not a GitHub fork: it started private.
4. **Sync by merge.** `fork/sync.sh` merges `upstream/main` and deletes the files of `fork/cleanup.txt` in the merge commit. We rebased until 2026-12-08; with a public repository, releases and merged PRs, a rebase would rewrite `main` and leave the tags off it.
5. **What we delete** (`fork/cleanup.txt`): upstream's release tooling, workflows, agent setup (`.claude/`, `.agents/`), the long READMEs it writes for its agents, and the specs of commands we cut. Our CI is `.github/workflows/ci.yml`. `VERSION` stays and holds our version: upstream's `init.lua` reads it.
6. **LICENSE:** our line goes under Coder's.
7. **Our code lives in its own modules** (`review/`, `hooks/`, `zen/`, `features/`); upstream's files get small seams marked `claudecode.nvim:`. The seams: provider branches in `diff.lua` (setup, `_resolve_diff_as_rejected`, `teardown_diff`), `hooks.decorate`, `set_launch_cmd` and `claude_in_pane` in `terminal.lua`, `features.setup` and `:ClaudeCode run` in `init.lua`, `features.checks` in `health.lua`.

   **Cut upstream commands** (the user's choice of 2026-10-20, again on 2026-12-08): `:ClaudeCodeDiffAccept`, `:ClaudeCodeDiffDeny`, `:ClaudeCodeCloseAllDiffs`, `:ClaudeCodeOpen`, `:ClaudeCodeClose`, `:ClaudeCodeStart`, `:ClaudeCodeStop`, `:ClaudeCodeStatus`, `:ClaudeCodeSelectModel`, `:ClaudeCodeSendText`. A user typed one, got "No pending Claude diffs to close" and took the plugin for broken. They are cut from upstream's code, not unregistered, knowing it costs merge conflicts in `init.lua` `_create_commands`, the end of `diff.lua`, `health.lua` hints, and upstream's specs that use them: `tests/unit/{init,command_args,diff_client_ownership,diff_opened_handler_resolves}_spec.lua`, `tests/integration/{command_args,diff_close_save,diff_answer_every_call,diff_window_sizes,terminal_cwd}_spec.lua` the `terminal_placement_*` specs (`:ClaudeCodeOpen` became `:ClaudeCode`) and the `pane-providers` fixture. `M.start`, `M.stop`, `terminal.open`, `close` and `send_to_terminal` stay: setup, zen and notes use them. `diff.close_saved_diffs` and `close_rejected_diffs` lost their only caller and stay on purpose: deleting them would conflict with every upstream change there.

   **Upstream's specs test upstream's views,** so review and zen stay off in them: `tests/minimal_init.lua` sets `CLAUDECODE_NVIM_FEATURES=off`, which `features.config` reads and the child Neovims of those specs inherit. Review would replace upstream's diff views and add `--settings` to the launch command, which the specs' `sleep 3600` refuses.

   **`CLAUDE.md`** is upstream's, but every Claude session here reads it, so it opens with "This Repository" and has our release and pre-commit parts. On a merge, keep ours.

## Review: before and after write

8. **Claude's permission mode picks the review.** Auto, `bypassPermissions` and `dontAsk` review after write, as Cursor does; Manual reviews before write; accept edits and plan take edits without review.
9. **Review before write is a diff provider:** `diff_opts.provider = { open(ctx), close(ctx, reason) }`, with `ctx.accept(text)` and `ctx.reject()`. Ours opens the proposal in place of the file with the review's hunks, cursor on the first one. A proposal with no hunk goes back accepted: a rejection would stop Claude's turn over a change nobody saw.
10. **Text accepted through the provider becomes the base at once,** so review after write does not show it again.

The provider gets the diff even when the file's buffer has unsaved edits, fires `ClaudeCodeDiffOpened` with `layout = "provider"`, and its `reject_command` tears the UI down when Claude closes the tab first.

**How the modes work.** Every hook input carries `permission_mode`, so the hooks read it at each call.

- **Manual.** `PreToolUse` of the edit tools answers `ask`, which beats `permissions.allow`; without it an allowed Edit never reaches `openDiff`. Bash is never asked about.
- **Accept edits and plan.** No base is taken; an edit of a file that has one is carried into it (`hunks.carry`), so waiting hunks stay.
- **Claude's plan** (`review/plan.lua`, the user's choice of 2026-12-25: read in Neovim, answer in Claude's dialog). `PreToolUse` of ExitPlanMode sends the plan's path and text; the plan opens in the editor window, from the text, since Claude may write the file only after the hook. Claude's own dialog keeps the approval and the choice of mode. While it asks, `cR` types the notes into "Tell Claude what to change" with bracketed paste (`dialog.answer_plan`): Claude rewrites the plan in the same turn and asks again. `PostToolUse` of ExitPlanMode means approved: the window goes back to your file. `Stop` and `UserPromptSubmit` end the asking (Esc, an answer typed in Claude; after Esc no `Stop` comes, so the next prompt ends it), but not the session: when Claude asks again, the approval still gives the window back to your file. A paste the dialog did not take, with the dialog still on screen, leaves the notes and puts the message in the clipboard: typed into the menu, "1. …" would pick an option.
- **A mode that changes between the two hooks of one call** (shift+tab, "Yes, and switch to accept edits"): the edit goes without review if either hook saw accept edits.
- **Neovim hears of every file Claude wrote,** in every mode, so open buffers reload.

## Where the base comes from

11. **Edit, Write, MultiEdit, NotebookEdit:** `PreToolUse` copies the file before the edit.
12. **Bash:** `git stash create` on a copy of the index before the call (never your `index.lock`), `git diff --name-only` after. The old text is copied at once, since `git gc` may drop the commit. A call that moves HEAD: files git merely checked out get no base; your uncommitted work it threw away does. In a folder of repositories the hook snapshots up to 32 one level below, plus their worktrees, all git commands started before it waits on any.
13. **Untracked files** up to 2 MB (200 files, 20 MB) are copied before each Bash call, cloned on APFS, so a rewrite of one comes up for review.
14. **Changes from outside Claude stay out of review, also in a file under review.** The store keeps the file as Claude's last tool call left it (`bases/<sha>.known`); whatever differs on disk came from outside, and `Store:absorb` carries it into the base. Only a change that overlaps a hunk joins it. Otherwise a formatter's line joined Claude's hunk, and a revert erased it.
15. **The base accumulates until you decide, or until HEAD moves.** A commit, branch switch, rebase or pull moves the base along; committing counts as keeping (the user's choice). Without this, 66 files of a finished task stayed on the list a day later.
16. **Your edits** outside a hunk go into the base; inside a hunk they change Claude's proposal, which still waits for `cs` or `cx`.

## Display and keys

17. **Our own extmark engine** on `vim.text.diff`: deleted lines as red virtual lines above, added lines green, changed words lit. The hint `2/5  cs keep · cx revert · cr note` moves above the hunk or to the statusline when the line has no room (`review.hint_overflow`). Added lines are a range highlight, not `line_hl_group`, which hides the changed words.
18. **We leave the sign column to gitsigns.**
19. **The list of files** (`<leader>ak`) uses LazyVim's picker, else snacks.picker, fzf-lua, `vim.ui.select`. Counts come first and the path last, so a long path cannot push them off. Reverting a new file deletes it and its empty folders. A file with unsaved edits is not reverted from the list. **The list of notes** (`<leader>an`) shows every note with its code before you send. **`claude://review`** (`<leader>aK`, the user's choice of 2026-12-25) shows every hunk of every file in one buffer; `cs`/`cx` there decide through the engine on the file's buffer, loaded for it, so a revert tells Claude as in the file. A hunk is taken by its content, not its number: when the file changed since the drawing, nothing is decided.
20. **Keys** all start with a key after which Neovim waits anyway (`c`, `]`, `[`, `<leader>`), so nothing delays `k` or `K`. In a buffer under review `c` reads its next key without a timeout; any other key goes back as `c`. Visual `<leader>ak`/`<leader>ax` take part of a hunk, cut as gitsigns stages one. After `cs`/`cx` the cursor moves on; `]k` past the last hunk opens the next file.
21. **Disk:** `cx` writes at once with `noautocmd` (no format-on-save), then fires `BufWritePost`. A file changed on disk since loading is not overwritten.
22. **Claude learns what you reverted:** a summary goes in `additionalContext` of the next hook, `PostToolUse` or `UserPromptSubmit`, to the sessions that edited the file only. The CLI itself tells the model nothing useful.

    **Notes for Claude** open a box under the line; the code moves down. Saved notes stay drawn as dimmed boxes. Shift+Enter or `cR` sends every note in one message, the code as a ` ```diff ` block, through `terminal.send_to_terminal`; without a Claude terminal it goes to the clipboard. A note's line follows the file on disk. Notes go when Claude's change is gone without review.

    **Notes on any code** (as Cursor's Cmd+K, the user's choice of 2026-12-25): `cr` and `<leader>an` work in every file with a name, so Claude's edit of code it never touched comes back as hunks. A note away from Claude's edits goes as a plain code block in the file's language, without its common indent. In a file under review the review keeps the keys and gives them back once every hunk is decided, so the notes attach on `BufReadPost` before the review does. After `c`, which-key waits only `timeoutlen` outside review: a slow `c`, `r` does nothing there (accepted).

23. **State lives on disk** in `stdpath("state")/claudecode/review/<sha256 of the project root>/`; hunks are recomputed, never stored.

## Hooks

24. **Hooks are Lua scripts run with `nvim --clean --headless -l`,** so LazyVim does not load on every edit. They reach Neovim through `CLAUDECODE_NVIM` or `$NVIM`.
25. **Only Claude started from Neovim gets hooks:** `claude --settings <file>`. The file is named after this Neovim binary and plugin copy, so a second copy cannot rewrite the first one's hooks.
26. **`--settings` hooks add to yours.** The same file sets `preferredNotifChannel = "notifications_disabled"`, and a `Notification` hook shows Claude's notifications with `vim.notify`: under some multiplexers Claude's OSC 99 showed up as text over its prompt.

**Claude's state in the statusline** (`bridge.activity`, the user's choice of 2026-12-25: a notification only when Claude is out of sight). `UserPromptSubmit` and every `PostToolUse` mean working; `Stop` means done, until you enter Claude's terminal, and nothing when the cursor is already there; a `permission_prompt` or `elicitation_dialog` notification means waiting. The task in progress comes from `PostToolUse` of TaskCreate, TaskUpdate and TodoWrite, which pass their input and response along (shapes of Claude Code 2.1.352). `idle_prompt` comes about a minute after an Esc, which sends no `Stop`.

## Zen mode

27. **Zen is a tab with a single Claude window.** A terminal takes the width of its widest window, so a second copy would garble the split. Zen hides the tabline, also against bufferline.nvim, and returns to the tab you came from.
28. **Two states,** zen and work; `<M-z>` switches.
29. **A proposal in zen** switches to work and comes back once decided.
30. **Progress:** zen's winbar and the statusline say `review: N files`; the hint numbers the hunk.

**Not with Claude in a pane.** Since upstream's `15e37a5`, `terminal.provider = "auto"` in Ghostty or Rex runs Claude in a pane of that terminal beside Neovim (`terminal/pane.lua`). We follow upstream there (the user's choice of 2026-12-20): review hooks, notes (`send_to_terminal` types into the pane) and `:ClaudeCode run` (`terminal.close()` stops the pane's Claude) work with a pane; zen refuses, since no Neovim window can hold the pane, and `cr` with a reason in Manual mode falls back to the clipboard: it reads Claude's dialog from the terminal buffer; Neovim leaves a worktree when Claude does, not when the pane closes (`features/worktree.lua` watches the terminal buffer).

## Worktrees

After EnterWorktree the hook's `cwd` is the worktree, `CLAUDE_PROJECT_DIR` stays the project, and PostToolUse fires for EnterWorktree and ExitWorktree. **Neovim follows** (`features/worktree.lua`): `:cd` into the worktree, and windows on the main checkout show the worktree's copies; back when Claude leaves or its terminal closes, unless you moved meanwhile. Files of other worktrees stay put: another Claude session may work there.

## Accounts (cswap)

`:ClaudeCode run <account>` runs `cswap run <account> -- <args>`; `--settings` goes after `--`. The IDE connection holds through `CLAUDE_CODE_SSE_PORT`. `set_launch_cmd` makes the account stick for every later launch. A running Claude is replaced without asking; the account is checked against `cswap list --json` first.

## What openDiff taught us

Checked on Claude Code 2.1.303–2.1.304.

- **The CLI writes exactly the text we answer with,** and tells the model only "the user modified your proposed content".
- **By tool:** an Edit's answer becomes a patch and lands byte for byte; a Write's answer, or any new file's, loses one trailing `\n`, so `ctx.accept` adds one. The hooks note the tool, since `openDiff` does not say.
- **With Edit in `permissions.allow`,** `openDiff` never fires; hence Manual mode's `ask`.
- **A rejection carries no text and ends the turn.** Claude's own permission dialog has "No, and tell Claude what to do differently"; `cr` in a proposal answers through it (`review/dialog.lua`), pressing each key only once the screen shows what it needs, else a plain rejection with the reason in the clipboard.

## Modules and contracts

```
review/hunks.lua      pure logic: hunks, word diff, cs/cx, carrying edits
review/render.lua     extmarks, highlights, the hint
review/init.lua       engine: attach/detach, keep/revert, nvim_buf_attach
review/keymaps.lua    buffer-local keys
review/disk.lua       stamps, writes without format-on-save
review/store.lua      the state directory
review/repo.lua       work tree, git dir, worktrees, HEAD from files
review/text.lua       bytes ↔ lines, encodings
review/summary.lua    the revert summary for Claude
review/controller.lua glue between hooks, store and engine
review/bridge.lua     a hook's message in the editor
review/picker.lua     lists of files and notes, claude://review
review/plan.lua       Claude's plan in the editor window
review/provider.lua   review before write
review/dialog.lua     Claude's permission dialog
review/notes.lua      notes; review/note_box.lua the box
hooks/                settings file, entry script, handlers, git snapshots
zen/init.lua          zen
features/             options, setup, worktree, :checkhealth sections
spec/                 tests in a real headless Neovim
```

The engine (`require("claudecode.review")`): `attach(bufnr, base_lines, opts)`, `detach`, `hunks`, `base`, `keep`, `revert`, `keep_all`, `revert_all`; `opts` has `on_base`, `on_revert`, `on_done`, `write_on_revert`. It fires `User ClaudeCodeReviewChanged`; the controller fires `ClaudeCodeReviewPending`.

The state directory (mode 0700): `bases/<sha>` (a JSON header line, then the bytes), `.lock`, `.known`; `bash/`, `editing/`, `accepting/` for calls in flight; `reverts/<session_id>.jsonl`; `hooks.log`. A base is created with one atomic `fs_link`; header changes take its lock (hooks wait 2 s, the editor 100 ms). A hook waits 500 ms for Neovim, then hands the socket to `head -c 1` so the message survives a hit-enter prompt. A hook logs errors and exits 0: review may miss an edit, Claude never hangs.

## Tests

31. **TDD with busted.** `spec/` drives the real seams in headless Neovim: keys in real buffers, hook scripts as Claude runs them. Upstream's suites stay green.

## Edges the tests found

- **Encodings and line endings:** bases keep bytes, compared in the buffer's encoding; CRLF survives; an emptied buffer is an empty file.
- **A hook that hangs up at once loses its message** under terminal load; it waits for the answer.
- **A stale lock froze the editor** for seconds; it now waits 100 ms.
- **`git stash create` on the real index** fought your git; it runs on a copy dated like the index.
- **A branch switch is not an edit;** an edit committed in the same Bash call escapes review, by choice.
- **Snapshotting 22 repositories** one by one took 1.35 s; started together, 0.15–0.2 s.
- **Claude Code puts the shell back** after a `cd` out of the project, hence the worktree snapshots.
- **`line_hl_group`** hid the changed words; specs now read the screen with `nvim__inspect_cell`.
- **`c` then a pause** ran the change operator; `c` now reads its next key itself.
