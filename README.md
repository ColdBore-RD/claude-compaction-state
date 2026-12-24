<div align="center">

  <h1>claude-compaction-state</h1>

  <h3>Keep the plan and the pending ask when Claude Code compacts a session.</h3>

  <p>
    Two Claude Code hooks. One saves what a compaction must not lose just before it runs.
    The other puts it back into context right after.
  </p>

<p>
  <img src="https://img.shields.io/badge/version-1.0.0-blue" alt="version 1.0.0" />
  <img src="https://img.shields.io/badge/platform-Windows%20%C2%B7%20PowerShell%205.1-lightgrey" alt="Windows, Windows PowerShell 5.1" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT license" /></a>
</p>

<h4>
  <a href="#install">Install</a>
  <span> · </span>
  <a href="https://github.com/ColdBore-RD/claude-compaction-state/issues">Report Bug</a>
  <span> · </span>
  <a href="https://github.com/ColdBore-RD/claude-compaction-state/issues">Request Feature</a>
</h4>
</div>

<br />

<details>
<summary><strong>Table of Contents</strong></summary>

- [What the hooks do](#what-the-hooks-do)
- [Install](#install)
- [How it works](#how-it-works)
- [The experiment](#the-experiment)
- [What it showed](#what-it-showed)
- [Limits](#limits)
- [Tests](#tests)
- [License](#license)

</details>

## What the hooks do

When a Claude Code session fills its context window, Claude Code compacts it: the conversation so far is replaced by a summary. A summary can drop the things that matter most mid-task: which step of the plan is in progress, what the user asked for last, and which question is still waiting for an answer.

| Hook | Event | What it does |
|---|---|---|
| `hooks/precompact-state.ps1` | `PreCompact` (manual and auto) | Reads the session transcript and writes `~\.claude\session-state\<session_id>.md`. It also prints the same text to stdout. |
| `hooks/postcompact-inject.ps1` | `SessionStart`, matcher `compact` | Reads that file and returns it as `additionalContext`, so the restored session sees it next to the summary. |

The state file holds:

- **Task list**, replayed from `update_plan`, `TodoWrite` or `TaskCreate` / `TaskUpdate`, with each step marked done, in progress or pending.
- **Last 3 user messages**, each up to 500 characters, with system reminders and command output stripped.
- **Start of the latest assistant reply**, up to 800 characters. This keeps a plan the model wrote as plain text when the session had no task-list tool.
- **Waiting on the user**: unanswered `AskUserQuestion` calls, a pending `ExitPlanMode`, or a question at the end of the last reply.
- **Files edited** this session (up to 40), plus the working folder, git branch and any PR linked to the session.

Secret-looking values are redacted before anything is written: private keys, GitHub, Anthropic, AWS and Slack tokens, JWTs, bearer tokens, and `password=` / `token=` / `api_key=` style assignments.

Both hooks fail open. Every path exits 0, an error becomes one line on stderr, and neither hook calls a model, git or the network. The restore ignores a state file older than 24 hours and caps what it injects at 10,000 characters.

## Install

**Needs:** Windows with Windows PowerShell 5.1 (`powershell.exe`). The scripts use .NET Framework's `JavaScriptSerializer` and `%USERPROFILE%`, so they do not run under PowerShell 7 or on macOS or Linux.

### As a plugin

In Claude Code:

```text
/plugin marketplace add ColdBore-RD/claude-compaction-state
/plugin install compaction-state@claude-compaction-state
```

Then run `/reload-plugins` or start a new session.

### As a `settings.json` hooks snippet

Clone the repo, then add this to `~\.claude\settings.json` (or a project's `.claude\settings.json`). Replace `<path-to-repo>` with the clone's full path, using forward slashes.

```json
{
  "hooks": {
    "PreCompact": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "powershell.exe -NoProfile -ExecutionPolicy Bypass -File \"<path-to-repo>/hooks/precompact-state.ps1\"",
            "timeout": 10
          }
        ]
      }
    ],
    "SessionStart": [
      {
        "matcher": "compact",
        "hooks": [
          {
            "type": "command",
            "command": "powershell.exe -NoProfile -ExecutionPolicy Bypass -File \"<path-to-repo>/hooks/postcompact-inject.ps1\"",
            "timeout": 10
          }
        ]
      }
    ]
  }
}
```

To check it works, run `/compact` in a session that has a task list. The next reply should name the step in progress without being told.

Set `CLAUDE_SESSION_STATE_DIR` to keep the state files somewhere other than `~\.claude\session-state`.

## How it works

```mermaid
flowchart TD
    A["Context window fills, or /compact"] --> B["PreCompact hook<br/>precompact-state.ps1"]
    T[("Session transcript<br/>JSONL")] -.->|read| B
    B -->|"write (secrets redacted)"| S[("~/.claude/session-state/<br/>session_id.md")]
    B --> C["Claude Code compacts:<br/>conversation replaced by a summary"]
    C --> D["SessionStart hook, source = compact<br/>postcompact-inject.ps1"]
    S -.->|"read if under 24 h old"| D
    D -->|"additionalContext, max 10,000 chars"| E["Restored session sees the summary<br/>plus the saved task list, asks and open questions"]
```

The transcript is read in one pass and only lines that can matter are parsed. A transcript over 64 MB is read from its last 64 MB only, and the state file says so. In testing, reading cost about 6 ms per MB, and a 48 MB transcript took about 1.2 s including PowerShell startup. The hook runs once per compaction, which itself takes far longer.

## The experiment

These hooks came out of a four-week trial of Claude Code settings on one Windows workstation, from 2026-11-01 to 2026-12-03.

**Hypothesis.** Lowering Opus 5.5's auto-compact window from 600K to 300K tokens would cut the average context sent per API call, and with it the cache-read tokens. The state hooks would keep the extra compactions from costing task quality.

**Setup.**

| Period | Dates | `autoCompactWindow` (Opus 5.5) | State hooks |
|---|---|---|---|
| P0 baseline | 2026-11-01 to 11-08 | 600K | off (installed late on 11-08) |
| P2 week 1 | 2026-11-09 to 11-15 | 300K | on |
| P2 week 2 | 2026-11-16 to 11-22 | 300K | on |
| P2 weeks 3–4 | 2026-11-23 to 12-03 | 300K | on |

The hooks went live on 2026-11-08 and 11-09, and the window changed on 2026-11-09. P1 was the two-day build and test of the hooks themselves, so it is left out.

**Method.** A read-only script parsed the local Claude Code transcripts. It counted each API request once and measured context per call as input plus cache-creation plus cache-read tokens. It counted a compaction for each `compact_boundary` entry. Context figures cover each session's main thread, not subagents. Only Opus 5.5 sessions are in the table. Only aggregates are published here.

**Results (Opus 5.5 sessions only).**

| Period | Window | Sessions | API calls | Avg context per call | Cache read per call | Compactions per 100 calls | Sessions peaking above 300K |
|---|---|---:|---:|---:|---:|---:|---:|
| P0 baseline | 600K | 100 | 6,941 | 190K | 187K | 0.45 | 27 |
| P2 week 1 | 300K | 77 | 9,005 | 181K | 178K | 1.00 | 29 |
| P2 week 2 | 300K | 55 | 3,758 | 166K | 163K | 0.72 | 7 |
| P2 weeks 3–4 | 300K | 89 | 6,958 | 176K | 173K | 0.65 | 18 |

```mermaid
xychart-beta
    title "Compactions per 100 API calls (Opus 5.5)"
    x-axis ["P0 600K", "P2 wk 1", "P2 wk 2", "P2 wk 3-4"]
    y-axis "Compactions per 100 calls" 0 --> 1.2
    bar [0.45, 1.00, 0.72, 0.65]
```

```mermaid
xychart-beta
    title "Average context per API call, thousand tokens (Opus 5.5)"
    x-axis ["P0 600K", "P2 wk 1", "P2 wk 2", "P2 wk 3-4"]
    y-axis "Thousand tokens" 0 --> 200
    bar [190, 181, 166, 176]
```

**The hooks themselves.** From 2026-11-09 to 11-22 the PreCompact hook ran 152 times and the restore hook 130 times, with no failures. The median run took about 0.8 s and the slowest 4.8 s, both including PowerShell startup.

**Quality checks.**

- An early gate test compacted a session whose plan existed only as text, because that session had no task-list tool. The plan was lost. The hook now also saves the start of the latest assistant reply, and the `text-plan` test covers that case.
- One compaction was scored by hand against a checkpoint written before it. After the compaction, the session restated its task list and its pending step, and four key facts survived. It redid no finished work, and nothing had to be repeated.

## What it showed

- **The shorter window didn't pay off.** Average context per call fell only 5–13% (190K to 166–181K), which is within week-to-week noise. Compactions per 100 calls rose 1.4–2.2× (0.45 to 0.65–1.00). Each compaction is a model call and a break in the session's working memory. On 2026-12-03 the window moved to 400K, matching the other current models.
- **The window isn't a hard cap.** Between 7 and 29 Opus sessions per period still peaked above 300K, the highest at 774K, because compaction waits for the end of a turn.
- **The state hooks are the lasting win.** They ran every time with no failures. In the one scored sample, the restored session picked up exactly where it left off. They stay on whatever the window size.

The longer write-up is at [coldborerd.com/log/compaction-state](https://coldborerd.com/log/compaction-state/).

## Limits

- **One hand-scored quality sample.** One compaction was scored against a written checkpoint, and one gate test was run. That is evidence the restore works, not a measured quality rate.
- **The window is not a hard cap.** Compaction waits for the end of a turn, so a session can run well past the setting (774K under a 300K window).
- **The weeks aren't controlled.** Each period had different work, a different mix of sessions and different session lengths. The other settings tried in the same trial changed at the same time. Read the numbers as one workstation's experience, not as a benchmark.
- **The state files are local, and they stay.** They hold redacted excerpts of prompts and replies plus file paths, in `~\.claude\session-state\`. Nothing deletes them: prune the folder yourself if that matters. Redaction is pattern-based and can miss a secret in an unusual format.
- **Whether Claude Code uses the PreCompact hook's stdout when it writes the summary was not tested.** The restore relies only on the state file.

## Tests

```powershell
powershell.exe -NoProfile -File tests\precompact-state.Tests.ps1
powershell.exe -NoProfile -File tests\postcompact-inject.Tests.ps1
```

The fixtures in `tests\fixtures\precompact\` are synthetic transcripts. The tests assemble fake secrets at runtime, so no key-shaped string is in the repo. `-UpdateGolden` rewrites the expected files: review the diff. Speed checks allow 1.5 s above a measured `powershell.exe` startup baseline, or 5 s when `CI` is set: shared runners load .NET assemblies slowly. A heavily loaded machine can still fail one.

## License

Distributed under the MIT License. See [LICENSE](LICENSE).
