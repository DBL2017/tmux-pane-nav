# tmux-pane-nav

`tmux-pane-nav` 为每个 tmux client 提供 pane 后退/前进导航，覆盖同一 tmux
server 中的不同 session、window 和 pane。插件记录 pane 访问顺序；浏览历史
时保留前向分支，从游标中间进行新导航时才截断该分支。

## 依赖与安装

需要 Bash 和 tmux 3.8 或更新版本。使用 TPM 安装：

```tmux
set -g @plugin 'YOUR_ORG/tmux-pane-nav'
```

历史采集依赖 tmux 的 `focus-events`。在 `.tmux.conf` 中启用；启用后已连接的
client 需要 detach/reattach：

```tmux
set -g focus-events on
```

插件不会修改 `focus-events`。在 tmux 中运行
`~/.tmux/plugins/tmux-pane-nav/scripts/pane-nav.sh doctor` 可检查 hooks、
快捷键绑定、历史上限和各 session 的设置。

## 快捷键与配置

| 操作 | 默认快捷键 | 配置项 |
| --- | --- | --- |
| 后退 | `prefix` + `H` | `@pane_nav_back_key` |
| 前进 | `prefix` + `F` | `@pane_nav_forward_key` |
| 清除当前 client 历史 | `prefix` + `M-h` | `@pane_nav_clear_key` |
| 每个 client 的历史上限 | `100` | `@pane_nav_history_limit` |

请在加载插件前设置配置项。值为 `off` 时禁用对应快捷键。历史上限必须为
1–10000 的整数；未设置时为 100。调低上限会裁剪最旧记录。插件不覆盖已有
绑定，且会报告插件内部的快捷键冲突。

`.tmux.conf` 配置示例（请放在 TPM 的 `run` 行之前）：

```tmux
set -g @pane_nav_history_limit 200
set -g @pane_nav_back_key H
set -g @pane_nav_forward_key F
set -g @pane_nav_clear_key M-h
```

如果终端无法发送 Meta/Alt+h，可将清除键改为其他按键，或用
`set -g @pane_nav_clear_key off` 禁用清除快捷键。

`M-h` 表示 Meta/Alt+h，能否传给 tmux 取决于终端和操作系统。请在实际终端
按 `prefix`、再按 `M-h`，确认清除提示出现后取消提示；自动化 tmux 测试无法
替代这一步。若提示未出现，可将 `@pane_nav_clear_key` 改为终端能发送的键。

插件不占用 `prefix` + `R`；该键仍由 `tmux-agent-state` 用于 Overview 返回。

## 历史行为

若访问顺序为 `A → B → C`，H 将游标移到 B，但保留 C；F 可再次前进。从 B
导航到 D 后，历史变为 `A → B → D`。同一 pane ID 可以重复出现。

Overview 和 Pick 跳转都作为普通导航记录。例如 Overview 从 A 跳到 B 后，
历史为 `A → B`；按 H 回到 A，B 仍保留为前向记录。R 继续执行 Overview 的
专用返回行为。

每个 client 的历史相互独立。同一 session 的 client 可能共享 tmux active
pane，因此执行 H/F 前，插件会先按该 client 的实际 pane 对齐游标。导航遇到
已关闭 pane 时会清理失效记录。`prefix` + `M-h` 确认后，只把当前 client 的
历史重置为当前 pane。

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
