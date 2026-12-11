# tmux-pane-nav 多粒度历史导航方案与实施记录

> 状态：已实施；`bash -n`、ShellCheck 与隔离 tmux 集成测试通过（65 项）。真实终端 C-t 与 Agent 插件共存仍待手动验收。
> 目标：实现独立于 Agent 状态、可选择 pane/window/session 历史粒度的 tmux 插件 `tmux-pane-nav`

## 1. 已确认决策

- 插件作为独立 TPM 插件发布，不依赖或调用 `tmux-agent-state`。
- 首版以 tmux 3.8 为兼容基线；不承诺 tmux 3.2。
- 默认快捷键为 `prefix+H` 后退、`prefix+J` 前进、`prefix+C-t` 确认清除当前 client 历史。
- 通过 `@pane_nav_history_scope` 配置历史粒度，允许 `pane`、`window`、`session`，默认 `pane`。配置变化在插件下一次运行时重置所有已连接 client 的历史，并以各自当前对象重新开始，不转换旧项。
- window 历史项保存一次 window 访问的 `window_id`，并附 `session_id` 作为恢复路由；同一个 window 链接到多个 session 时，session 是定位上下文而非额外历史节点。
- pane/window 历史依赖 `focus-events` 与 `pane-focus-in`；session 历史由 `client-session-changed` 记录，不要求 `focus-events`。
- `prefix+R` 保持 `tmux-agent-state` 的 Overview 一次性返回行为，不由 pane-nav 占用。Overview 从 A 跳到 B 后，历史为 `A → B`；按 H 移动游标回 A，不新增节点。
- 历史长度通过 `@pane_nav_history_limit` 配置；未配置时为 100。配置必须为正整数，首版实现限制为 1–10000。
- C-t 作为默认清除键；自动化 tmux 测试不能完全替代真实终端按键验收，因此仍需在实际终端确认清除提示可以正常打开。
- `tmux-agent-state` 当前 `pick` 和 Overview 已按 pane ID 直接跳转，本次不改动该插件。

## 2. 目标与非目标

### 目标

- 每个 client 保存独立历史；历史项粒度由 `@pane_nav_history_scope` 决定。
- pane 模式支持 pane 切换、Pick 和 Overview 跳转；window 模式只记 window 访问；session 模式只记 session 切换。
- 从历史中间位置发生新导航时，截断前向分支。
- 清除、detach、PID 重用、失效对象、scope 切换和键位冲突均有明确行为。

### 非目标

- 不筛选 Agent pane，不读取或修改任何 `@agent_state_*` 选项。
- 不改变 Agent 候选排序、状态机、通知、标签、边框或 ack 行为。
- 不跨 tmux server/socket 分享历史，不写外部文件、不运行守护进程。
- 不将 Overview 的返回位置迁移到 pane-nav；它仍由 `prefix+R` 独立管理。

## 3. 历史语义

历史是所选粒度对象 ID 序列和一个 0 起始游标。ID 可以重复，因为历史记录的是访问顺序，而不是对象去重集合。

当前序列为 `A → B → C`，游标在 C；A/B/C 代表 pane、window 或 session，取决于配置：

1. H 将游标移到 B；再按 H 到 A。序列不变。
2. J 将游标移回 B，再按一次回到 C。
3. 在 B 处通过普通导航切到 D，丢弃 C，序列变成 `A → B → D`。
4. 从 C 手动选择旧对象 B 是新访问，序列变成 `A → B → C → B`；之后去 D 则为 `A → B → C → B → D`。

只有 H/J 是游标移动。鼠标、tmux 原生切换、Pick、Overview 跳转和 Overview 的 R 返回都属于普通导航。若目标对象与当前游标项相同，不重复追加。session 模式下，同一 session 内的 pane/window 切换不构成新的历史访问。

因此 pane 模式下 Overview 从 A 跳到 B 后，pane-nav 记录 `A → B`，H 返回 A 且保留 B 的前向记录。window/session 模式只记录各自粒度，不会额外保存 pane 节点。R 仍执行 Overview 的精确来源返回；它本身是一次普通导航。

边界处不切换并显示简短提示。遇到已关闭 pane、window 或 session 时，清理失效项并继续寻找下一个有效目标。清除只作用于当前 client，并将其历史重置为 `[当前 scope 对象]`。

## 4. 配置和数据模型

配置项：

| 配置项 | 默认值 | 说明 |
|---|---|---|
| `@pane_nav_back_key` | `H` | 后退；`off` 可关闭 |
| `@pane_nav_forward_key` | `J` | 前进；`off` 可关闭 |
| `@pane_nav_clear_key` | `C-t` | 确认后清除；`off` 可关闭 |
| `@pane_nav_history_scope` | `pane` | 历史对象粒度：pane、window 或 session |
| `@pane_nav_history_limit` | `100` | 每 client 保留的最大访问数，范围 1–10000 |

配置项使用 `@pane_nav_*` 命名空间。若用户快捷键已占用，插件不覆盖；若多个动作配置成相同键，相关绑定均不安装并提示冲突。非法历史上限或 scope 应明确报错，不静默回退。检测到 scope 改变后，下一次 setup、导航、清除或记录操作会清空所有 client 的历史，并以各自当前 scope 对象为起点。

历史使用 tmux **server user options**（命令使用 `set-option -s`）：

```text
@pane_nav_history_<client_pid> = <client_created>|<scope>|<cursor>|<item_1>,<item_2>,...
@pane_nav_client_name_<client_pid> = <client_name>
@pane_nav_pending_<client_pid> = <client_created>|<scope>|<source_item>|<target_item>|<target_seen>
```

pane 项为 `%pane_id`，session 项为 `$session_id`，window 项为 `$session_id:@window_id`；后者的 session ID 是路由上下文。pane 模式可迁移旧的三字段 pane 历史格式，其他 scope 不会把旧 pane ID 当作目标。`client_created` 用于识别 PID 重用；client 名称映射用于处理 detach hook 的上下文限制。待处理项用于过滤插件跳转产生的迟到/重复 focus 事件。历史超限时从最旧端裁剪并调整游标。用户配置项在卸载时保留，运行期历史、待处理项和映射在卸载时清除。

## 5. Hooks、client 身份和并发

### Hooks 与 client 生命周期

- `setup` 枚举已连接 client；`client-attached` 初始化新 client。通过 `list-clients` 取得 PID、创建时间、名称和当前 scope 对象。
- `pane-focus-in` 记录 pane/window 访问，使用 hook 的 pane/window ID 和 `client_session` 路由上下文；按 session 名查询稳定的 session ID。校验 client 仍存在且 `client_created` 匹配。
- `client-session-changed` 仅在 session scope 记录访问；以 hook 中 `client_session` 名称解析 session ID。pane/window 模式由 `pane-focus-in` 记录，避免额外产生重复访问。
- tmux 3.8 的 `client-detached` hook 中 `client_pid` 和 `client_created` 为空，只有 `hook_client` 名称。因此 attach 时保存 `client_name → PID` 映射；detach 时以 shell-safe 的 `#{q:hook_client}` 查映射，再删除对应历史和映射。
- `setup` 对账作为兜底：将存储记录与当前 `list-clients` 比较，移除已不存在的 client 记录；发现同 PID、不同创建时间时按新 client 初始化。
- Hooks 以追加方式注册，setup 幂等；卸载时只识别并移除本插件的 hooks，且按索引倒序删除，不影响其他插件或用户 hook。

### 顺序与快速切换

历史更新不能使用无序的 `run-shell -b`。历史读改写使用 tmux `wait-for` 锁串行化。H/J 在跳转前保存游标，并写入带 source/target 的待处理标记；focus hook 在确认插件目标或识别到新访问前忽略重复/迟到事件，避免重复焦点事件在游标已经移动后重新追加目标。hook 仍使用事件携带的 pane/window ID，不因随后 client 状态变化而丢弃较早访问。Agent 插件现有异步 ack hook 保持独立。

### H/J 跳转

1. 按 client PID 查询 client，并校验 `client_created`。
2. 如果实际 scope 对象与游标项不一致（例如共享 session 的其他 client 改变了 active window），先把实际对象作为一次普通导航记入历史，再执行 H/J。
3. 找到相邻有效项，先写入目标游标与待处理标记，再按 scope 跳转：pane 用 pane ID，window 用 session/window 路由，session 用 session ID。
4. 跳转后验证当前 client 的 session/window/pane。成功后保留游标；失败时恢复游标。目标失效则删除该项并继续查找；不能把失败切换记录成成功。

pane-nav 自己实现直接跳转 helper，不与 Agent 插件共享运行时代码。

## 6. 快捷键、诊断和卸载

- 默认不占用 `prefix+R`；Agent Overview 返回和 pane-nav 历史后退保持不同语义。
- 清除键用 `confirm-before`：确认后清空旧序列并初始化当前 pane；取消不改变历史。
- 不自动修改 `focus-events`。pane/window scope 需要在相关 session 开启；启用后现有 client 需要 detach/reattach。session scope 不依赖该选项。
- `doctor` 检查 tmux 版本、scope、插件 hooks、历史上限及快捷键状态；仅在 pane/window scope 检查各 session 的 `focus-events`。
- `uninstall` 只移除本插件的快捷键、hooks、运行期历史、待处理标记、scope marker 和 client 名称映射；不修改 `.tmux.conf`、用户 scope 配置、`focus-events` 或 Agent 设置。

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
2. 实现 pane/window/session 历史模型、scope 变化重置、上限裁剪、client 名称映射、hooks 和 setup 对账。
3. 实现焦点记录、H/J 游标跳转、失效对象清理、清除确认和待处理 hook 去重。
4. 实现无覆盖快捷键安装、`doctor`、幂等 setup 和卸载。
5. 补齐双语文档及隔离测试；保留真实终端 C-t 和 tmux-agent-state 共存的手动验收。

## 8. 验收结果

隔离测试使用独立 tmux socket，不访问用户当前 server。当前验证通过：

1. pane scope 的快速访问、H/J 游标行为、分支截断、清除和失效 pane 清理。
2. window scope 的 `select-window`、next/previous window、跨 session、linked-window 路由及 Agent 式 pane-ID 跳转。
3. session scope 的跨 session 导航、session-only 序列、关闭 `focus-events` 时记录及 doctor 诊断。
4. scope 变化对所有 client 重置、旧 pane 格式迁移、每 client 隔离和待处理 focus hook 去重。
5. attach/detach 清理、PID 重用、历史上限、非法配置、快捷键冲突、C-t 确认/取消及卸载。
6. `bash -n`、`shellcheck scripts/pane-nav.sh test/run.sh` 和 `test/run.sh` 均通过；隔离集成测试报告 65 项检查通过。

仍需在用户终端环境手动验收：

- 按 `prefix`、`C-t` 时，真实终端是否将按键送达 tmux。自动化测试通过 tmux `send-keys -K` 验证绑定后的确认和取消流程，不能验证物理按键传递。
- 与实际 `tmux-agent-state` 共存时，执行 Overview A→B 后按 H 返回 A，并确认 R 仍执行 Overview 返回。隔离测试验证了等价的普通 pane 跳转和 R 键保留，但未启动 Agent 插件本身。
- 在真实使用负载下观察同步 hook 对 pane 切换延迟的影响；自动化覆盖快速切换顺序，但未做延迟基准测试。
