# tmux-pane-nav

`tmux-pane-nav` 为每个 tmux client 提供后退/前进导航。可配置历史项代表
pane、window 或 session；默认使用 pane 粒度。

## 依赖与安装

需要 Bash 和 tmux 3.8 或更新版本。使用 TPM 安装：

```tmux
set -g @plugin 'YOUR_ORG/tmux-pane-nav'
```

Pane 和 window 历史依赖 tmux 的 `focus-events`。在 `.tmux.conf` 中启用；启用后
已连接的 client 需要 detach/reattach。Session 历史使用
`client-session-changed`，不依赖 `focus-events`：

```tmux
set -g focus-events on
```

插件不会修改 `focus-events`。在 tmux 中运行
`~/.tmux/plugins/tmux-pane-nav/scripts/pane-nav.sh doctor` 可检查 hooks、
快捷键绑定、历史粒度、历史上限，以及 pane/window 模式下各 session 的
`focus-events` 状态。

## 快捷键与配置

| 操作 | 默认快捷键 | 配置项 |
| --- | --- | --- |
| 后退 | `prefix` + `H` | `@pane_nav_back_key` |
| 前进 | `prefix` + `J` | `@pane_nav_forward_key` |
| 清除当前 client 历史 | `prefix` + `C-t` | `@pane_nav_clear_key` |
| 历史粒度 | `pane` | `@pane_nav_history_scope` |
| 每个 client 的历史上限 | `100` | `@pane_nav_history_limit` |

请在加载插件前设置配置项。快捷键值为 `off` 时禁用对应快捷键。历史粒度只
能设为 `pane`、`window` 或 `session`，未设置时为 `pane`。历史上限必须为
1–10000 的整数；未设置时为 100。调低上限会裁剪最旧记录。配置粒度变化在
插件下次运行时会清空所有已连接 client 的历史，并以各自当前对象重新开始，
不会转换旧记录。插件不覆盖已有绑定，且会报告插件内部的快捷键冲突。

`.tmux.conf` 配置示例（请放在 TPM 的 `run` 行之前）：

```tmux
set -g @pane_nav_history_limit 200
set -g @pane_nav_history_scope pane
set -g @pane_nav_back_key H
set -g @pane_nav_forward_key J
set -g @pane_nav_clear_key C-t
```

`C-t` 表示 Ctrl+t，清除操作会先要求确认。若与其他 prefix 快捷键冲突，可
更换按键，或用 `set -g @pane_nav_clear_key off` 禁用清除快捷键。

请在实际终端按 `prefix`、再按 `C-t`，确认清除提示出现后取消提示。

插件不占用 `prefix` + `R`；该键仍由 `tmux-agent-state` 用于 Overview 返回。

## 历史行为

默认 `pane` 粒度下，若访问顺序为 `A → B → C`，H 将游标移到 B，但保留 C；
J 可再次前进。从 B 导航到 D 后，历史变为 `A → B → D`。同一 ID 可以重复出现。

将 `@pane_nav_history_scope` 设为 `window` 可只记录 window 访问，设为 `session`
则只记录 session 访问。Window 历史项同时保存 `window_id` 和用于恢复的
`session_id` 路由；同一个 window 链接到多个 session 时，可以恢复正确上下文。
Session 粒度下，同一 session 内的 pane/window 切换不会新增历史项。H、J 和清除
操作都只作用于所选粒度。

Overview 和 Pick 跳转都作为普通导航记录。例如 Overview 从 A 跳到 B 后，
历史为 `A → B`；按 H 回到 A，B 仍保留为前向记录。R 继续执行 Overview 的
专用返回行为。

每个 client 的历史相互独立。共享 session 的 client 可能看到相同的 active
pane/window，因此执行 H/J 前，插件会先按该 client 的当前对象对齐历史。导航遇到
已关闭的 pane、window 或 session 时会清理失效记录。`prefix` + `C-t` 确认后，只
把当前 client 的历史重置为当前粒度对象。

## 维护

卸载本插件的运行时 hooks、快捷键和历史数据（不会修改 `.tmux.conf`）：

```sh
~/.tmux/plugins/tmux-pane-nav/scripts/pane-nav.sh uninstall
```

插件独立于 `tmux-agent-state`，不会读取或写入 `@agent_state_*` 选项。

运行隔离测试：

```sh
test/run.sh
```
