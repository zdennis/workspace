---
name: workspace-handoff
description: "Hand off when your context is full or the person asks to save state and continue: run `workspace handoff check`, write the save-state doc it names, run the embedded `handoff new`, and carry on in a fresh conversation. Covers the handoff verb family: check outcomes, new flags, doc defaults, the daemon follow-up, pane_bound_to_run refusals. Not sub-agents, not restarting other panes."
---

Written against workspace 0.256.0; check with the working --help form (`handoff check --help`, `handoff new --help`). Gate features on `workspace capabilities --json`, not on the version. Shared rules, `--json` and exit codes: [machine contract](../workspace/references/machine-contract.md).

A handoff moves this pane's work into a fresh conversation that resumes from a doc. `handoff check` decides when; `handoff new` performs the move. Any conversation not saved in the doc is lost, so the doc is written first, always.

## When to check

In your own pane, after each task — never from a sub-agent: the handoff clears this pane's conversation, and a sub-agent running it would restart the main agent mid-task. Check after each task rather than when the pane is already drowning: the doc is cheaper to write with room left. Both verbs need the workspace's agent daemon (`workspace agentd --ensure`): check reads the pane's context usage through it, and without it check cannot determine the usage.

```
workspace handoff check --pane "$TMUX_PANE" --json
```

| Exit | Meaning | Do |
|---|---|---|
| 0 | Under the threshold; or the pane is bound to a going run, which the result reports as status bound_to_run | Nothing was sent. Keep working; a run-owned pane never hands off. |
| 1 | At or over the threshold | A save-state prompt was typed into your pane; if tmux could not deliver it the JSON says status handoff_send_failed, so look at the pane before doing anything. Follow the prompt, below. |
| 2 | Usage cannot be determined | Nothing was sent. Check again after the next task; after three exit 2s in a row, treat the usage as over the threshold and hand off without a prompt: write the default doc (the workspace's plan when its notes directory has one, else HANDOFF.md there), then run `workspace handoff new --pane "$TMUX_PANE" --json`. |

Read the exit code and the JSON (`next`, `doc`), not the text. `--threshold PCT` and `--context-pct N` exist for one-off runs; the configured threshold (handoff.threshold, default 11) is what you keep.

## When the save-state prompt arrives

1. Write the doc it names, following its own instructions. Never run `handoff new` before the doc is written.
2. Run the `handoff new` command the prompt embeds, exactly once, as written.
3. End your turn. The fresh conversation picks the work up from the doc.

## handoff new

`workspace handoff new [WS] --json` clears the pane's conversation and types the resume prompt. From the pane being restarted, or from outside it:

| Flag | Meaning |
|---|---|
| `--pane P` | The pane to restart. Defaults to the calling pane when it is a Claude Code or Codex pane of the workspace, else the first Claude Code pane, else the first Codex pane — which may not be yours, so pass `--pane` for another pane. |
| `--handoff-doc PATH` | The doc to resume from. With neither this nor `--handoff-prompt TEXT` (a prompt sent verbatim instead of a doc; the two are mutually exclusive), the doc is the workspace's plan (IMPLEMENTATION_PLAN.md) when its notes directory has one, else HANDOFF.md there. When the plan is the doc, the pane is also bound to the implementation-plan play. |
| `--wait` | Wait for the restart to finish. Never on your own pane: you would wait on yourself. |
| `--name WS` | The workspace, when not detected from the directory. |

Exit codes: 0 the restart started (with `--wait`, finished); 1 refused or failed. Without `--wait`, 0 does not mean the restart worked: a refusal (a draft in the input box, pane_busy with details.reason input_not_empty) or a later failure shows only in the agent daemon's log (`workspace daemon log`). If `/clear` is typed but no new conversation appears within 30s it stops with `clear_not_confirmed` and types no resume prompt.

## The daemon follow-up

After a save-state prompt, a Claude Code pane in hook mode is watched: if the agent goes quiet without running `handoff new`, the daemon types a follow-up asking whether you are handing off. Run the command it gives. If you already ran it, do nothing. If it was refused or you cannot, say why and stop. A pane bound to a run or review is never watched, and the follow-up is tuned or turned off with handoff.followup_interval, handoff.followup_max and handoff.followup_prompt.

## Refusals

| Code | When | Do |
|---|---|---|
| `pane_bound_to_run` | The pane a going workflow run owns: `handoff check` reports it as bound_to_run and exits 0; `handoff new` refuses it, nothing restarted | On your own pane: finish or record where the step stands, then end the turn — the run owns the handoff. On another pane: the refusal's `details.use` names the `workflow` command to use instead. |
| `clear_not_confirmed` | `/clear` was typed but no new conversation showed | Look at the pane before deciding anything. |
| `notes_dir_unresolved` | `handoff new`: the notes directory can't be worked out | Pass `--handoff-doc PATH` with the doc you wrote. |

## Never unasked

Do not restart another pane's agent on your own initiative: a fresh conversation there ends work the person may want kept. Pane messaging and `agent-run restart` live in skill `workspace-agent-run`.
