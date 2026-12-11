# tmux-pane-nav pane 历史导航实施方案

> 状态：已实施；语法、ShellCheck 和隔离 tmux 集成测试通过。真实终端 M-h 与 Agent 插件共存仍待手动验收。  
> 目标：实现独立于 Agent 状态的 tmux pane 历史导航插件 `tmux-pane-nav`

## 1. 已确认决策

- 插件作为独立 TPM 插件发布，不依赖或调用 `tmux-agent-state`。
- 首版以 tmux 3.8 为兼容基线；不承诺 tmux 3.2。
- 默认快捷键为 `prefix+H` 后退、`prefix+F` 前进、`prefix+M-h` 确认清除当前 client 历史。
- `prefix+R` 保持 `tmux-agent-state` 的 Overview 一次性返回行为，不由 pane-nav 占用。Overview 从 A 跳到 B 后，历史为 `A → B`；按 H 移动游标回 A，不新增节点。
- 历史长度通过 `@pane_nav_history_limit` 配置；未配置时为 100。配置必须为正整数，首版实现限制为 1–10000。
- M-h 先作为默认清除键。自动化 tmux 测试不能验证终端是否将 Alt/Meta+h 传给 tmux，因此验收时还要在真实终端手动测试；若无法到达，再推荐替代键。
- `tmux-agent-state` 当前 `pick` 和 Overview 已按 pane ID 直接跳转，本次不改动该插件。

## 2. 目标与非目标

### 目标

- 支持当前 client 在同一 tmux server 的不同 session、window 和 pane 之间后退、前进。
- 每个 client 保存独立历史；普通 pane 切换、`tmux-agent-state` 的 Pick 和 Overview 跳转都作为新导航记录。
- 从历史中间位置发生新导航时，截断前向分支。
- 清除、detach、PID 重用、失效 pane、键位冲突均有明确行为。

### 非目标

- 不筛选 Agent pane，不读取或修改任何 `@agent_state_*` 选项。
- 不改变 Agent 候选排序、状态机、通知、标签、边框或 ack 行为。
- 不跨 tmux server/socket 分享历史，不写外部文件、不运行守护进程。
- 不将 Overview 的返回位置迁移到 pane-nav；它仍由 `prefix+R` 独立管理。

## 3. 历史语义

历史是 pane ID 序列和一个 0 起始游标。Pane ID 可以重复，因为历史记录的是访问顺序，而不是 pane 的去重集合。

当前序列为 `A → B → C`，游标在 C：

1. H 将游标移到 B；再按 H 到 A。序列不变。
2. F 将游标移回 B，再按一次回到 C。
3. 在 B 处通过普通导航切到 D，丢弃 C，序列变成 `A → B → D`。
4. 从 C 手动选择旧 pane B 是新访问，序列变成 `A → B → C → B`；之后去 D 则为 `A → B → C → B → D`。

只有 H/F 是游标移动。鼠标、tmux 原生切换、Pick、Overview 跳转和 Overview 的 R 返回都属于普通导航。若目标 pane 与当前游标项相同，不重复追加。

因此 Overview 从 A 跳到 B 后，pane-nav 记录 `A → B`，H 返回 A 且保留 B 的前向记录。R 仍执行 Overview 的精确来源返回；如果按 R 从 B 返回 A，它是一次普通导航，历史会变成 `A → B → A`。

边界处不切换并显示简短提示。遇到已关闭 pane 时，清理失效项并继续寻找下一个有效目标。清除只作用于当前 client，并将其历史重置为 `[当前 pane]`。

## 4. 配置和数据模型

配置项：

| 配置项 | 默认值 | 说明 |
|---|---|---|
| `@pane_nav_back_key` | `H` | 后退；`off` 可关闭 |
| `@pane_nav_forward_key` | `F` | 前进；`off` 可关闭 |
| `@pane_nav_clear_key` | `M-h` | 确认后清除；`off` 可关闭 |
| `@pane_nav_history_limit` | `100` | 每 client 保留的最大访问数，范围 1–10000 |

配置项使用 `@pane_nav_*` 命名空间。若用户快捷键已占用，插件不覆盖；若多个动作配置成相同键，相关绑定均不安装并提示冲突。非法历史上限应明确报错，不静默回退。

历史使用 tmux **server user options**（命令使用 `set-option -s`）：

```text
@pane_nav_history_<client_pid> = <client_created>|<cursor>|<pane_id_1>,<pane_id_2>,...
@pane_nav_client_name_<client_pid> = <client_name>
```

`client_created` 用于识别 PID 重用；client 名称映射用于处理 detach hook 的上下文限制。超过上限时从最旧端裁剪，并相应调整游标。用户配置项在卸载时保留，运行期历史和映射在卸载时清除。

## 5. Hooks、client 身份和并发

### Hooks 与 client 生命周期

- `setup` 枚举已连接 client；`client-attached` 初始化新 client。通过 `list-clients` 取得 PID、创建时间、名称和当前 pane。
- `pane-focus-in` 记录普通导航，hook 捕获的 pane ID 是访问事件的依据；同时校验 client 仍存在且 `client_created` 匹配。
- tmux 3.8 的 `client-detached` hook 中 `client_pid` 和 `client_created` 为空，只有 `hook_client` 名称。因此 attach 时保存 `client_name → PID` 映射；detach 时以 shell-safe 的 `#{q:hook_client}` 查映射，再删除对应历史和映射。
- `setup` 对账作为兜底：将存储记录与当前 `list-clients` 比较，移除已不存在的 client 记录；发现同 PID、不同创建时间时按新 client 初始化。
- Hooks 以追加方式注册，setup 幂等；卸载时只识别并移除本插件的 hooks，且按索引倒序删除，不影响其他插件或用户 hook。

### 顺序与快速切换

历史更新不能使用无序的 `run-shell -b`。记录 handler 使用串行执行，并保留 hook 传入的 pane ID；不能因为查询到 client 当前 pane 已经变化，就丢弃较早的焦点事件，否则快速 A→B→C 可能漏记 B。测试需验证事件顺序并测量同步 handler 对切换延迟的影响。Agent 插件现有异步 ack hook 保持独立。

### H/F 跳转

1. 按 client PID 查询 client，并校验 `client_created`。
2. 如果实际 pane 与游标项不一致（例如同 session 的其他 client 改变了共享 active pane），先把实际 pane 作为一次普通导航记入历史，再执行 H/F。
3. 找到相邻有效 pane，先写入目标游标，再通过 `switch-client -c <client_name> -t <pane_id>` 直接跳转并验证实际目标。
4. 成功后保留游标；失败时恢复游标。pane 已关闭则删除该项并继续查找；不能把失败切换记录成成功。

预先移动游标可避免目标 pane 的 `pane-focus-in` 被重复追加。pane-nav 自己实现直接跳转 helper，不与 Agent 插件共享运行时代码。

## 6. 快捷键、诊断和卸载

- 默认不占用 `prefix+R`；Agent Overview 返回和 pane-nav 历史后退保持不同语义。
- 清除键用 `confirm-before`：确认后清空旧序列并初始化当前 pane；取消不改变历史。
- 不自动修改 `focus-events`。该选项需在相关 session 开启；启用后现有 client 需要 detach/reattach。
- `doctor` 检查 tmux 版本、插件 hooks、各 session 的 `focus-events`、历史上限及快捷键状态，并给出修复提示。
- `uninstall` 只移除本插件的快捷键、hooks、`@pane_nav_history_*` 和 `@pane_nav_client_name_*`；不修改 `.tmux.conf`、`focus-events` 或 Agent 设置。

## 7. 文件布局和实施阶段

```text
pane-nav.tmux                 TPM 入口
scripts/pane-nav.sh           独立 Bash 命令入口及运行逻辑
test/run.sh                   隔离 tmux server 测试
README.md
README-ZH_CN.md
```

实施顺序：

1. 建立 TPM 入口、命令分发和配置读取。
2. 实现 server option 历史存储、上限裁剪、client 名称映射、attach/detach hooks 和 setup 对账。
3. 实现焦点记录、H/F 游标跳转、失效 pane 清理、清除确认。
4. 实现无覆盖快捷键安装、`doctor`、幂等 setup 和卸载。
5. 补齐双语文档、隔离测试、tmux-agent-state 共存验证和真实终端 M-h 手动验证。

## 8. 验收结果

隔离测试使用独立 tmux socket，不访问用户当前 server。当前验证通过：

1. 快速 A→B→C 记录顺序、H/H/F/F 游标行为、分支截断、旧 pane 再访问和已关闭 pane 清理。
2. 跨 session 跳转、多个 client 的历史隔离、同 session 共享 active pane 下的导航对齐。
3. attach 初始化、detach 历史和名称映射清理，以及使用不同 `client_created` 模拟 PID 重用。
4. 默认及可配置历史上限、调低配置后裁剪旧记录、非法配置诊断。
5. H/F 键绑定、M-h 确认和取消、重复键及用户键冲突、R 绑定保留、卸载保留用户绑定。
6. `bash -n`、ShellCheck 和 `test/run.sh` 均通过；隔离集成测试目前报告 46 项检查通过。

仍需在用户终端环境手动验收：

- 按 `prefix`、`M-h` 时，真实终端/操作系统是否将按键送达 tmux。自动化测试通过 tmux `send-keys -K` 验证绑定后的确认和取消流程，不能验证物理键的传递。
- 与实际 `tmux-agent-state` 共存时，执行 Overview A→B 后按 H 返回 A，并确认 R 仍执行 Overview 返回。隔离测试验证了等价的普通 pane 跳转和 R 键保留，但未启动 Agent 插件本身。
- 在真实使用负载下观察同步 hook 对 pane 切换延迟的影响；自动化覆盖快速切换顺序，但未做延迟基准测试。
