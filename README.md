# inlaine

Dispatch coding-agent jobs straight from your code, via marker comments.

Drop a marker anywhere in a file:

```rust
// TODO(@inlaine): make `parse` return a Result instead of panicking
```

Save the buffer. `inlaine` collects every new marker in that file and hands
them, as one batch, to a coding agent (**Claude Code**, run headlessly) with
the surrounding git repo as its workspace; the agent edits your code to carry
out the tasks. A docked side panel streams progress. The agent returns a
per-marker report, and every marker it completes is resolved in place so it is
visibly done and won't fire again — a completed `TODO` becomes
`DONE(@inlaine): ...`. Markers it skips stay put and are retried on the next
save.

You can also ask a question instead of requesting a change:

```rust
// QUESTION(@inlaine): does `parse` allocate on the happy path?
```

For a `QUESTION` marker the agent investigates the repo and answers **without
editing code**, rewriting the marker in place to the answer:

```rust
// ANSWER(@trezm): No — it borrows the input slice and only allocates on error.
```

Markers are batched **per file**: one save means one agent session for that
file (so it coordinates related edits and can't race itself), while different
files run in parallel.

## Install

`inlaine` is a single file with no third-party dependencies (Emacs 27.1+).
Requires the [`claude`](https://code.claude.com) CLI on your `PATH`
(or set `inlaine-claude-executable` to its absolute path).

```elisp
(add-to-list 'load-path "~/dev/inlaine")
(require 'inlaine)
(inlaine-mode 1)                                   ; watch every saved file
(global-set-key (kbd "C-c i") #'inlaine-panel-toggle)
```

## Use

- Write `TODO(@inlaine): <instruction>` (to change code) or
  `QUESTION(@inlaine): <question>` (to get an answer) and save. One job is
  dispatched per file, covering all of that file's new markers.
- `M-x inlaine-panel-toggle` — show/hide the progress panel.
- `M-x inlaine-scan-buffer` — scan the current buffer on demand (ignores the
  save trigger).
- In the panel: `RET` visits the file, `k` kills the job at point, `c` clears
  finished jobs, `g` refreshes, `q` buries it.

By default jobs run with `--permission-mode acceptEdits`, so edits are applied
to your working tree without confirmation — review them with your VCS.

## Configuration

| Variable | Default | Meaning |
| --- | --- | --- |
| `inlaine-claude-executable` | `"claude"` | Name/path of the CLI. |
| `inlaine-model` | `nil` | Model alias (`"opus"`, `"sonnet"`, …) or nil for the CLI default. |
| `inlaine-permission-mode` | `"acceptEdits"` | `"plan"` for a no-edit dry run; see `claude --help`. |
| `inlaine-extra-args` | `("--strict-mcp-config")` | Extra `claude` args, e.g. widen `--allowedTools`. |
| `inlaine-idle-delay` | `0.6` | Debounce after save before scanning. |
| `inlaine-mark-done` | `t` | Resolve the marker on success (`TODO`→`DONE(@inlaine):`, `QUESTION`→`ANSWER(@trezm):`). |
| `inlaine-prompt-template` | … | Prompt sent to the agent (`%f` file, `%n` marker count, `%t` numbered marker list). |
| `inlaine-panel-side` / `inlaine-panel-width` | `right` / `52` | Panel placement. |

## How it works

`inlaine` adds a single function to `after-save-hook`. On save it does only a
cheap regexp scan; if any marker is present (and no job is already running for
the file) it schedules a debounced idle timer that dispatches one
`claude -p --output-format stream-json --json-schema …` subprocess for the
whole file (via `make-process`, with a separate stderr pipe). The
newline-delimited JSON event stream is parsed incrementally to drive the panel.
The agent's final `result` event carries a `structured_output` per-marker
report; the process sentinel finalizes the job — refreshing the buffer from disk
(picking up the agent's edits), resolving each completed marker in place
(`TODO`→`DONE`, `QUESTION`→`ANSWER`), and saving once.

> The backend is selectable (`inlaine-backend`) but only `claude` is
> implemented today; the scaffolding is there to add `codex` / `gemini`.
