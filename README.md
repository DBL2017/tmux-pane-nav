# tmux-pane-nav

`tmux-pane-nav` provides per-client back/forward navigation across panes in a
single tmux server. It records pane visits, preserves a forward branch while
moving through history, and truncates that branch after a new navigation.

## Requirements and installation

Requires Bash and tmux 3.8 or newer. Install with TPM:

```tmux
set -g @plugin 'YOUR_ORG/tmux-pane-nav'
```

Pane focus tracking depends on tmux's `focus-events` option. Enable it in
`.tmux.conf`; clients already attached when the option changes must detach and
reattach:

```tmux
set -g focus-events on
```

The plugin does not change `focus-events`. Run
`~/.tmux/plugins/tmux-pane-nav/scripts/pane-nav.sh doctor` inside tmux to check
the hooks, prefix-key bindings, history limit, and session settings.

## Keys and options

| Action | Default | Option |
| --- | --- | --- |
| Back | `prefix` + `H` | `@pane_nav_back_key` |
| Forward | `prefix` + `J` | `@pane_nav_forward_key` |
| Clear this client's history | `prefix` + `C-t` | `@pane_nav_clear_key` |
| Maximum visits per client | `100` | `@pane_nav_history_limit` |

Set options before the plugin is loaded. Use `off` to disable a key. The
history limit must be an integer from 1 to 10000; it defaults to 100. When the
limit is reduced, the oldest visits are trimmed. Existing bindings are never
overwritten, and duplicate pane-nav key settings are reported.

Example `.tmux.conf` settings (place them before TPM's `run` line):

```tmux
set -g @pane_nav_history_limit 200
set -g @pane_nav_back_key H
set -g @pane_nav_forward_key J
set -g @pane_nav_clear_key C-t
```

`C-t` means Ctrl+t. The clear action asks for confirmation. Change the key if
it conflicts with another prefix binding, or disable it with
`set -g @pane_nav_clear_key off`.

Verify the clear binding in the actual terminal by pressing `prefix`, then
`C-t`; the confirmation prompt should appear. Cancel the prompt during this
check.

The plugin does not bind `prefix` + `R`. That remains
`tmux-agent-state`'s Overview return key.

## History behavior

If visits are `A → B → C`, H moves the cursor to B without removing C; J moves
forward again. Navigating from B to D creates `A → B → D`. Pane IDs can repeat
in the sequence.

Overview and Pick jumps are ordinary navigation events. For example, an
Overview jump from A to B records `A → B`; H returns to A while retaining B as
the forward entry. R continues to perform the Overview-specific return.

Each client has its own history. Clients attached to the same session may
share tmux's active pane; before H/J, the plugin aligns that client's history
to its actual pane. Closed panes are removed as navigation reaches them.
`prefix` + `C-t` asks for confirmation, then resets only the current client's
history to its current pane.

## Maintenance

Remove this plugin's runtime hooks, keys, and history without changing
`.tmux.conf`:

```sh
~/.tmux/plugins/tmux-pane-nav/scripts/pane-nav.sh uninstall
```

The plugin is independent of `tmux-agent-state` and does not read or write
`@agent_state_*` options.

Run the isolated tests with:

```sh
test/run.sh
```
