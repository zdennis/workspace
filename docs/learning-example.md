# One learning example, worked by hand

The job is worth building, on thin evidence. `script/learning-example` read 94 stored runs of the `rpiv-auto-approve-local-ship` workflow and listed 16 candidate changes. Three of them are true, new and worth doing. The bar, set before anyone judged a candidate, asked for one. An earlier read of the same data had already found those three, so the example does not show that the script can find a change nobody knows about.

The workflow's steps are `research`, `plan`, three plan reviewers side by side (`supportive`, `skeptical` and `implementer`), `plan_review` (an agent that tallies their verdicts), `implement`, `verify` (runs the test suite), `code_review` (reviews the branch, then runs the suite again), `ship` (merges and releases) and `next` (starts the next roadmap item).

The three changes, by size. None has been applied.

1. **Drop the `implementer` plan reviewer** (candidate 2). It approved every plan in the stored runs and costs about 3% of the workflow's tokens. Keep the `supportive` reviewer.
2. **Tally the plan verdicts in a plain check** (candidate 4). An agent step copies three verdicts into one file, for 2.8% of the tokens. All 132 copies matched.
3. **Reuse a passing suite result while the commit is unchanged** (candidate 5). In two runs `code_review` repeated a 19 minute suite on the commit `verify` had just passed.

Changes 1 and 2 were judged apart. Done together, the check has to move onto a reviewer that stays and expect two files, and nobody has tried that.

## If the job is built

These follow from how the example went. None was tested.

- Keep it to proposing. 13 of the 16 candidates failed at least one question, and some could do harm if applied, such as lowering a limit to what three good runs needed.
- Plan for the judging, which is most of the work. The script runs in about a second. Judging 16 candidates took agents reading hundreds of evidence files and searching 74 notes.
- Run it first on a workflow nobody has studied. That is the test this example could not make.
- Have it drop a candidate whose cause is gone from the newest definition. The largest wait (candidate 13) was already fixed, and the script can't tell.

## How it was judged

```
script/learning-example rpiv-auto-approve-local-ship --until 2026-12-14T16:00:00Z \
  --exclude wr_261123154157k304 --exclude wr_261123214006bvae
```

The two excluded runs are demos. The cutoff is before the run that did this work began. Run ids and counts come from that output. Figures found by hand are marked as such.

**The bar.** Build the job if at least one candidate that the script listed is true, new and worth doing. A candidate that a person found by reading, or that the script only counted, does not meet it. We read that second sentence as ruling out candidates added to the list by hand, since the plan also says to report which leads were known beforehand. Read more strictly, it rules out all three changes above, because the research had them first, and the answer would be no. The audit that asked for this example set the stricter condition: a useful change nobody had seen. This example does not meet that one.

The three questions:

- **True:** the evidence files and check logs of at least three runs behind it (all, when there are fewer) bear out what the script says.
- **New:** no note in the `Workflow Roadmap`, `Workflow Experiments` or `Agentic Control Roadmap` folders names the change. A note that gives only the measurement does not make the change old. These are the maintainer's planning notes, kept outside this repository, so the "new" answers can't be checked from here. The wordings searched are listed so that the search can be repeated.
- **Worth doing:** the cause is still in the newest definition and code; the saving is at least 2% of the workflow's tokens, or 10 minutes a run in the runs affected; and what could be lost is known or cheap to check.

The 94 runs used 257.8 million tokens (counted by hand, engine reviews included), so 2% is 5.16 million. The total is a minimum, since 14 attempts have no stored usage; filling them in moves no verdict. After the first judging, two other agents tried to overturn every "new" and the closest "worth doing" answers. No answer changed. Some figures did, and this page has the corrected ones.

## The candidates

Savings are the script's. Don't add them up: one attempt or wait can sit behind two candidates. "Known" means that the research for this example, or the probe made for its plan, had found the lead before the script existed.

| # | Change | Runs | Saving | Known | True | New | Worth doing |
|---|---|---|---|---|---|---|---|
| 1 | Drop or re-prompt the `supportive` plan reviewer | 93 | 11.8M tokens, estimated | yes | yes | yes | no |
| 2 | Drop or re-prompt the `implementer` plan reviewer | 93 | 11.8M tokens, estimated | yes | yes | yes | **yes** |
| 3 | Skip `next` unless it has something to do | 93 | 5.0M tokens, 38.1 min | yes | yes | yes | no |
| 4 | Let a plain check do the `plan_review` tally | 94 | 7.3M tokens, 66.9 min | yes | yes | yes | **yes** |
| 5 | Reuse `verify`'s suite result in `code_review` | 2 | 38.2 min | yes | yes | yes | **yes** |
| 6 | Reuse `verify`'s suite result in a later `verify` | 2 | 30.1 min | no | yes | yes, same change as 5 | no |
| 7 | `implement` prompt line against failed `verify` checks | 5 | 2.4M tokens, 128.8 min, estimated | in part | no | no | no |
| 8 | `plan` prompt line against rejected plans | 27 | 16.8M tokens, 161.5 min, estimated | yes | no | no | no |
| 9 | Check before typing the `research` line | 3 | 1.7 min, estimated | no | yes | no | no |
| 10 | `implement` prompt line against `require_commits` | 11 | 0.7M tokens, 13.0 min, estimated | yes | yes | no | no |
| 11 | `ship` prompt line against its failed check | 6 | 0.7M tokens, 68.2 min, estimated | yes | yes | yes | no |
| 12 | `ship` prompt line against reported failures | 2 | 0.1M tokens, 19.0 min, estimated | in part | no | in part | no |
| 13 | Shorten `verify`'s wait for a lock | 28 | 806.5 min | yes | yes | no | no |
| 14 | Shorten `implement`'s `turn_ended_incomplete` wait | 3 | 410.4 min | no | yes | no | no |
| 15 | Lower the `plan_review` loop limit from 9 to 3 | 94 | 0 | yes | yes | yes | no |
| 16 | Lower the `verify` loop limit from 3 to 1 | 94 | 0 | no | yes | yes | no |

For candidates with more than 30 runs, the sections below name the runs that decided the verdict.

### 1 and 2. Plan reviewers that never reject

Runs: 93, with 130 plan reviews. One more run had its reviewers as separate steps, so the script does not compare them; with it there are 131 reviews. Among the runs: `wr_261214073008hcjc`, `wr_261214055459je44`, `wr_261206054332onog`, `wr_261206213606wugf`, `wr_261213234157oqbs`.

- **True, both.** Each approved all 130 plans. The skeptical reviewer rejected 37. Read: all three files for those 37 and for 10 approved plans, and the two reviewers' closing notes for the rest.
- **New, both.** The wordings searched covered fewer reviewers, dropping or removing one, the reviewer panel, its prompts, "never reject" and "rubber stamp". Roadmap item 23, which asked for this example, gives the measurement and no change. Outside the three folders, the notes of the 2026-12-13 audit do name dropping both.
- **`supportive`, worth doing: no.** In `wr_261214073008hcjc` it alone saw that the plan would break a development script no spec covers, and the run fixed it. In `wr_261214055459je44` two of its points on hung steps reached the code. What would be lost is known, and it is not small.
- **`implementer`, worth doing: yes, narrowly.** What it alone raised was mostly task size, test lists and names, plus a few design points (`wr_261214055459je44`, `wr_261213234157oqbs`). We found no defect that it alone caught and that would have shipped.

The script splits the group's tokens evenly. The reviewers' own transcripts, found for 99 reviews, show each of the two using about 23% of the group's tokens. That is 8.2 to 8.4 million, or 3.2% of the workflow's. The main pane's share is left out.

Drop one, not both. In the first review of `wr_261214055459je44` both quiet reviewers made a point about hung steps that the skeptical one missed. The approval check needs the skeptical reviewer and one other, so with `implementer` gone the `supportive` reviewer could block a plan, which it can't today. No stored review would have ended differently.

### 3. Skip `next`

Runs: 93. Read: `wr_2612141125375dbn`, `wr_261206154654x8dv`, `wr_261123091924xwbh`, `wr_261122154429x28z`.

- **True.** Every output starts with the same "nothing to do" line. The step serves a queue that was finished on 2026-11-17, before the first stored run that reached it.
- **New.** Searched: the step by name, skip, remove or retire, conditional step, "finds nothing". `Agentic Control Roadmap` item 11 says that it finds nothing, and the plan there says what the step should write when it does; neither says to remove it. Outside the three folders, the work queue design lists retiring it.
- **Worth doing: no.** It saves 1.95% of the tokens and 0.4 minutes a run, just under the bar. Nothing known would be lost, so it is still a fair tidy-up.

### 4. A plain check for the `plan_review` tally

Runs: 94, with 132 tallies of 131 reviews, since one review was tallied twice. Among the runs: `wr_261123015745dtoy`, `wr_2612132342492wev`, `wr_2611241331460pei`.

- **True.** All 132 tallies match the reviewers' files; every one was compared. The one other failure, `head_moved` in `wr_261123015745dtoy`, was caught by the engine and not by the agent. That tally also names a later plan revision than the reviews it copies, because tasks had been marked done since. The existing check compares revisions itself.
- **New.** Searched: tally, plain check, a step without an agent, the engine counting verdicts. The nearest note, `Agentic Control Roadmap` item 16, has the engine run the code review. Outside the three folders, a design proposal moved a later version of this preset to engine reviews.
- **Worth doing: yes.** It saves 2.83% of the tokens. The engine needs no change: the check can move onto the last reviewer and the loop back to `plan` onto the group. A copy of the definition changed that way validated and behaved in the simulator. The moved check, run by hand over the stored verdicts of all 131 reviews, gave the recorded result each time. The plan revision it compares was filled in from the review files, so that part was not tested on stored data.

What would be lost is an inbox item for each review, which an earlier experiment found nobody needed. A failed `implement` that goes back a step would also land on planning instead of on the tally, which costs more. One stored run, `wr_261123015745dtoy`, had such a failure. The change has not been tried in a live run.

### 5. Reuse `verify`'s suite result in `code_review`

Runs: `wr_2612141125375dbn`, `wr_261214091443y1pv`.

- **True.** In both runs the two steps ran the suite on one commit and got the same example count and no failure, in different random orders. The working tree was clean 8 and 27 seconds after the first suite ended. Ignored files were not checked. Read: both runs' check logs, reports and transcripts.
- **New.** Searched: same or unchanged commit, reuse, skip or cache a result, rerun the suite. The `Agentic Control Roadmap` plan gives the cost. Its item 16 gives the reason for the second suite, which is that `code_review` may commit fixes, and reuse on an unchanged commit keeps that.
- **Worth doing: yes, by the bar as written.** It saves 19.1 minutes a run in the two runs. What would be lost is one more random order; CI still runs the whole suite after the push. A few lines in the two steps' checks would do it, keyed on the commit and a clean `git status`.

This is the weakest of the three. Only 2 of 6 `code_review` attempts repeated the suite on the same commit. Two more runs ended after the cutoff, and neither would have reused a result.

### 6. Reuse `verify`'s suite result in a later `verify`

Runs: `wr_261123091900zyzp`, `wr_261123002757rluq`.

- **True.** `ship` failed, the run went back one step, and the suite ran again on the same commit. Read: both runs' check logs and second reports.
- **New,** but it is the change in candidate 5, so it does not count twice.
- **Worth doing: no.** A failed `ship` now goes back to `code_review`, so this path is gone.

### 7. `implement` against failed `verify` checks

Runs: `wr_2612141125375dbn`, `wr_2612132342492wev`, `wr_2612060332095qgm`, `wr_2611241331460pei`, `wr_261122204114vwpt`.

- **True: no.** The five failures have no single cause. Three are specs that the change broke and the agent did not pick, each for a different reason. Two are flaky specs. Read: all five check logs.
- **New: no.** Searched: spec selection, whole suite, flaky, what `verify` missed. The `Workflow Roadmap` plan already describes the pattern and its remedy, a rule in the project's instructions.
- **Worth doing: no.** The saving passes the bar at 25.8 minutes a run, but all five are fixed, and each of the three gaps has its own rule.

### 8. `plan` against rejected plans

Runs: `wr_261214090829h6va`, `wr_261214072123ej8g`, `wr_261214055520ljo3`, `wr_261214055459je44`, `wr_2612132342492wev`, `wr_261213234157oqbs`, `wr_261207023017yasr`, `wr_261207022643vdjx`, `wr_261207021328uxhf`, `wr_261206220318wwmo`, `wr_261206214957nh2t`, `wr_261206213606wugf`, `wr_261206203212bahv`, `wr_261206202544rxl4`, `wr_261206200642sorw`, `wr_261206195022fc3d`, `wr_261206175104sqtx`, `wr_261206174954ipq9`, `wr_261206141723tnyh`, `wr_261206100731cdtv`, `wr_261206084403qcbg`, `wr_261206074331sgsm`, `wr_261206071947ugvt`, `wr_261206054332onog`, `wr_261206044118zjhr`, `wr_261206033134pxkt`, `wr_261123042753g67x`.

- **True: no.** The 37 rejections fall into four kinds: 19 missed a case or a regression, 12 relied on something the code does not do, 3 had a commit that would leave the tests red, and 3 conflicted with the task. This is one reader's grouping, from the start of all 37 objections.
- **New: no.** Searched: self-check, plan prompt, check each claim, commit order. Experiment S3 proposed a self-check in the plan prompt and dropped it.
- **Worth doing: no.** The best single line fits at most 12 of the 37. Preventing all 12 would save about 2.1% of the tokens (by hand: 12/37 of the script's figure), but that is unlikely: `wr_261206175104sqtx` was rejected three times running for that same kind, with the earlier objections in hand.

### 9. The `research` line that was not delivered

Runs: `wr_261206141723tnyh`, `wr_2612060844300bcv`, `wr_261122161453v2ai`.

- **True,** but the script's suggestion misses. Read: all three run files and event logs. The failure shows only after `/clear` is typed, so a check before typing can't catch it.
- **New: no.** Searched: unconfirmed clear, retry, not delivered. `Agentic Control Roadmap` item 02 names the retry and these three runs.
- **Worth doing: no.** The retry shipped in v0.230.0.

### 10. `implement` against `require_commits`

Runs: `wr_261123091924xwbh`, `wr_261123091900zyzp`, `wr_261123042753g67x`, `wr_261123015745dtoy`, `wr_2611230057519gjz`, `wr_261123002757rluq`, `wr_261122232757rwer`, `wr_261122230756t8rw`, `wr_261122220744h59a`, `wr_261122213043vpn0`, `wr_261122213016fu6i`.

- **True.** All 11 have one cause: the branch was pushed without an upstream, and the proof then counted no commits. The fault is in the proof, not the prompt. Read: all 11 failures and the attempts after them.
- **New: no.** Searched: commit proof, upstream, empty commit. `Agentic Control Roadmap` item 21 names the fix.
- **Worth doing: no.** It saves 0.3% of the tokens and 1.2 minutes a run, and has not happened since 2026-11-23.

### 11. `ship` against its failed check

Runs: `wr_261123091924xwbh`, `wr_261123042753g67x`, `wr_261123015745dtoy`, `wr_261123002757rluq`, `wr_261122220744h59a`, `wr_261122213043vpn0`.

- **True.** All six briefs forbade a release, and the step's check needs a release tag. Read: all six failures and the attempts after them.
- **New.** Searched: no releases or tags, brief against ship, takes precedence, authority. The `Workflow Experiments` plan records one such failure and proposes nothing. Outside the three folders, the audit notes name the conflict.
- **Worth doing: no.** The saving passes the bar at 11.4 minutes a run, but the cause was one batch of 13 briefs, and none of the 75 later runs has that sentence. The prompt already gave authority to release, and the agents followed the brief. A stronger line could override someone who means "no release".

### 12. `ship` against reported failures

Runs: `wr_261123091900zyzp`, `wr_261111011632jzju`.

- **True: no.** The two failures have two causes: the conflict in candidate 11, and uncommitted changes in the main checkout. Read: both.
- **New: in part.** Searched: uncommitted, dirty main, stash, and the wordings of candidate 11. The first cause is as new as candidate 11. The change for the second is already in the definition.
- **Worth doing: no.** One run is left, and candidate 11 covers it.

### 13. `verify` waiting for a lock

Runs: `wr_261207023017yasr`, `wr_261207022643vdjx`, `wr_261207021754pgro`, `wr_261207021534orpa`, `wr_261206234210farf`, `wr_261206231015gfin`, `wr_261206220318wwmo`, `wr_261206191821gski`, `wr_2612060844300bcv`, `wr_261206084334gtl8`, `wr_261206074331sgsm`, `wr_261206064353vuk0`, `wr_261206064328ctru`, `wr_261206054358766r`, `wr_261206044416wt6v`, `wr_261206044332ebg3`, `wr_2611241331460pei`, `wr_261124133124kivc`, `wr_261123152956w5a8`, `wr_261123091924xwbh`, `wr_261123091837gbu7`, `wr_2611230057519gjz`, `wr_261122232757rwer`, `wr_261122230756t8rw`, `wr_261122220744h59a`, `wr_261122213043vpn0`, `wr_261122213016fu6i`, `wr_261122204114vwpt`.

- **True.** 28 waits, the longest 79.2 minutes. Read: the stored wait and definition of all 28 runs.
- **New: no.** Searched: the lock by name, waiting for the lock, suites side by side. `Agentic Control Roadmap` item 04 names the change.
- **Worth doing: no.** The newest definition no longer takes the lock at `verify`. None of the 10 runs since has waited there.

### 14. `implement` waiting on `turn_ended_incomplete`

Runs: `wr_261123152956w5a8`, `wr_261122161453v2ai`, `wr_261122154429x28z`.

- **True,** but the name misleads. Sub-agents stuck at permission dialogs nobody saw account for 364.7 of the 410.4 minutes. A leftover shell that held a finished step accounts for the rest. Read: all five waits, in the run files, transcripts and hook event log.
- **New: no.** Searched: permission dialog, background hold, plain command, stuck sub-agent. `Workflow Roadmap` item 28 names the first cause and `Agentic Control Roadmap` item 05 the second.
- **Worth doing: no.** Both are fixed, in v0.188.0 and v0.240.0.

### 15. Lower the `plan_review` loop limit

Runs: 94. Three reached three failures and then passed: `wr_2612132342492wev`, `wr_261206175104sqtx`, `wr_261206044118zjhr`.

- **True.** No run failed there more than three times. Read: the loop counters of all 94 runs.
- **New.** Searched: lower or reduce a limit, loop limit, rounds, the numbers themselves. The nearest note, `Agentic Control Roadmap` item 07, mentions the 9 loops and keeps them.
- **Worth doing: no.** It saves nothing. The limit was raised to 9 on purpose, after a run was stopped while the skeptical reviewer was still finding faults. A limit of 3 leaves those three good runs no margin.

### 16. Lower the `verify` loop limit

Runs: 94. Six failed there: `wr_2612141125375dbn`, `wr_2612132342492wev`, `wr_2612060332095qgm`, `wr_2611241331460pei`, `wr_261122204114vwpt` and `wr_261123015745dtoy`. The first five failed the suite and passed on the next try. In the sixth the suite had passed, and the agent reported a failure because `ship` needed a release the brief forbade.

- **True.** No run failed there twice. Read: the loop counters of all 94 runs and the five suite logs.
- **New.** Same searches as candidate 15.
- **Worth doing: no.** It saves nothing. The engine already stops a step that fails the same way twice, so a limit of 1 would add only stops on a second, different failure.

## A second workflow

The rules name no step or workflow. Run unchanged on `deliver-goal-fast` (79 runs, all from 2026-11-22), the script listed five candidates: three repeated failures, one long wait and one unused limit. They were not judged, so they show only that the rules find something elsewhere. The rules behind the three changes above found nothing there. That workflow has one plan reviewer, so a quiet one has nothing to be compared with.

## What this example can't show

- **Whether the script finds unknown changes.** The rules were written after the leads were known. Of the four candidates this research had not found (6, 9, 14 and 16), none is worth doing, and the roadmap already named 9 and 14.
- **Anything about 2026-11-12 to 11-21.** No run from those days is stored, so "never" here means never in the stored runs.
- **Before and after.** 83 of the 94 runs share one definition.
- **What one reviewer costs.** The stored usage covers the whole group, so the script's figures for candidates 1 and 2 are an even split.
- **Verdicts in another format.** The tally rule reads bare `role: verdict` lines only. A workflow that writes them as bullets would not be listed, and nothing would say so.
- **Cause.** The script groups failures by code. Candidates 7, 8 and 12 each mix causes that only reading separates.

## Against the earlier decision

Approved lessons (roadmap item 21) were put off as overloaded, and a later review of repeated failures (execution approach 9) found none that lessons would fix. This example agrees about failures: no prompt line against a repeated failure is worth adding (candidates 7, 8, 10, 11 and 12). The three useful changes are of a kind that review did not look for, which is work that costs something and changes no outcome. So the case is for a job that proposes changes to a workflow's definition, not for lessons added to prompts.

Decision: build the job, because the script listed three changes that are true, new and worth doing (drop the `implementer` plan reviewer, tally plan verdicts in a plain check, reuse a suite result on an unchanged commit), but research had already found all three, so try it first on a workflow nobody has studied.
