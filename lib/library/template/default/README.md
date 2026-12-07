---
description: The tmuxinator templates workspace ships: a three-pane project layout and its worktree variant
---
# default

The built-in tmuxinator template set. Select it with `tmuxinator.template` (and `tmuxinator.worktree_template`), or copy it with `workspace template new NAME` and edit the copy.

- `project.yml` is the layout of a standard project, rooted in the checkout.
- `worktree.yml` is the layout of a git worktree, rooted in the worktree directory.

Both open one window of three panes, top to bottom:

0. A banner of the workspace's display name (`ascii-banner "NAME"` when it is installed, else `|| echo "NAME"`). Its command also tags the tmux session with `@workspace` and sizes the panes to 15% and 35%.
1. The coding agent (`{{AGENT_COMMAND}}`, from `agent.kind` and `agent.commands.<kind>`).
2. A shell, which has focus (`startup_pane: 2`). It starts with `Ready to work on NAME` for a project or `Worktree — BRANCH (PROJECT)` for a worktree. `workspace rename` rewrites the banner text and these lines, and `workspace template adopt` reads the banner and the `Worktree — ...` line, so keep their forms in a copy.

`tmux_options: -CC` opens the session in iTerm2's tmux integration. `workspace launch` attaches it and starts the workspace's agent daemon (`agentd`). Running `tmuxinator start` yourself skips the daemon.

`workspace template variables` lists the placeholders each kind takes; so does [docs/README.template.md](../../../../docs/README.template.md), from `lib/workspace/core/template_variables.rb`.

## Adding a monitor pane

A second coding agent can watch the main agent pane and keep it moving (`workspace ai monitor`). The shipped set does not open one. To add it, work on a copy, since the built-in set is read-only:

1. `workspace template new team --from default` copies the set.
2. `workspace template edit team` opens `project.yml` and `worktree.yml`. In each, add `- {{MONITOR_COMMAND}}` on the line after `- {{AGENT_COMMAND}}`. Put it after the agent pane: the first agent pane in the config is taken as the main one, and the monitor watches that pane.
3. Make room for it. The banner pane's command sizes the panes with `tmux resize-pane ... -y 15%` and `-y 35%`; the pane indexes shift by one once a pane sits between the agent and the shell, so in both files change the `0.2` in the second `resize-pane` to `0.3` and `startup_pane: 2` to `3`, and lower the percentages if the agent pane gets too small. Or leave the panes alone and put `- {{MONITOR_COMMAND}}` in a second window of its own.
4. `workspace template use team` and `workspace template use team --kind worktree` select the copy for project and worktree configs (or set `tmuxinator.template` and `tmuxinator.worktree_template` as in [docs/README.template.md](../../../../docs/README.template.md)).
5. `workspace template apply --all --dry-run --diff`, then `workspace template apply --all`, brings existing configs along. Relaunch a workspace to get the new pane.

The panes of the first window in `project.yml` then read (`worktree.yml` has the same shape, with `{{TMUX_SESSION_NAME}}` in the `resize-pane` targets):

```yaml
      panes:
        - |
          tmux resize-pane -t {{PROJECT_NAME}}:0.0 -y 15% || true
          tmux resize-pane -t {{PROJECT_NAME}}:0.3 -y 35% || true
          # banner command as before
        - {{AGENT_COMMAND}}
        - {{MONITOR_COMMAND}}
        - echo 'Ready to work on {{PROJECT_NAME}}'
```

`workspace template validate team` checks the edit, and `workspace template render team --sample` (add `--kind worktree` for the worktree file) shows the result with `workspace ai monitor` after the agent line.
