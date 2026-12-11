#!/usr/bin/env bash
# TPM entry point: `set -g @plugin 'YOUR_ORG/tmux-pane-nav'` in .tmux.conf.
exec "$(cd "$(dirname "$0")" && pwd)/scripts/pane-nav.sh" setup
