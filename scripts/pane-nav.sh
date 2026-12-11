#!/usr/bin/env bash

TMUX_BIN=${TMUX_BIN:-tmux}
SCRIPT_DIR=$(CDPATH='' cd "$(dirname "$0")" && pwd)
SELF=$SCRIPT_DIR/$(basename "$0")
# Use a control-character separator because tmux client names may contain spaces.
US=$'\037'
HISTORY_PREFIX=@pane_nav_history_
CLIENT_NAME_PREFIX=@pane_nav_client_name_
PENDING_PREFIX=@pane_nav_pending_
RUNTIME_SCOPE_OPTION=@pane_nav_runtime_scope
HISTORY_LOCK_CHANNEL='tmux-pane-nav-history-lock'
# History is stored per server and keyed by PID; client_created guards against PID reuse.
# tmux 3.8 omits PID and client_created from client-detached, so the saved name is the lookup key.
HISTORY_LIMIT=100
HISTORY_LIMIT_MAX=10000
HISTORY_SCOPE=pane
HISTORY_ITEMS=()
HISTORY_CURSOR=0
HISTORY_LOAD_STATUS=missing
HISTORY_LOCK_HELD=0

# 执行 tmux 命令，并支持通过 TMUX_BIN 指定 tmux 可执行文件。
t() {
	"$TMUX_BIN" "$@"
}

# 将路径转义为可安全传入 shell 的单个参数。
shell_quote() {
	local value=$1 quoted="'" char i
	# run-shell commands need the script path represented as one POSIX shell word.
	for ((i = 0; i < ${#value}; i++)); do
		char=${value:i:1}
		if [ "$char" = "'" ]; then
			quoted+="'\\''"
		else
			quoted+=$char
		fi
	done
	quoted+="'"
	printf '%s' "$quoted"
}

# 将 tmux 输出中转义的分隔符还原为原始控制字符。
unus() {
	# tmux may render the separator as the escaped string \037 in format output.
	case "$1" in
		*"$US"*) printf '%s\n' "$1" ;;
		*) printf '%s\n' "${1//'\037'/$US}" ;;
	esac
}

# 优先向指定 client 显示提示，失败时回退到当前 client 或标准错误。
notify_client() {
	local client_name=$1 message=$2
	if [ -n "$client_name" ] && t display-message -c "$client_name" "$message" 2>/dev/null; then
		return 0
	fi
	if t display-message "$message" 2>/dev/null; then
		return 0
	fi
	printf 'tmux-pane-nav: %s\n' "$message" >&2
}

# 根据 PID 定位 client 并向其显示提示。
notify_pid() {
	local client_pid=$1 message=$2
	if tmux_read_client "$client_pid"; then
		notify_client "$TMUX_CLIENT_NAME" "$message"
	else
		printf 'tmux-pane-nav: %s\n' "$message" >&2
	fi
}

# 按 PID 查询 client，并缓存创建时间、名称和当前 pane。
tmux_read_client() {
	local wanted_pid=$1 output client_pid client_created client_name pane session window
	case "$wanted_pid" in
		''|*[!0-9]*) return 1 ;;
	esac
	TMUX_CLIENT_READ_STATUS=error
	output=$(t list-clients -F "#{client_pid}$US#{client_created}$US#{client_name}$US#{pane_id}$US#{session_id}$US#{window_id}") || return 1
	output=$(unus "$output")
	TMUX_CLIENT_READ_STATUS=missing
	while IFS="$US" read -r client_pid client_created client_name pane session window; do
		[ "$client_pid" = "$wanted_pid" ] || continue
		TMUX_CLIENT_CREATED=$client_created
		TMUX_CLIENT_NAME=$client_name
		TMUX_CLIENT_PANE=$pane
		TMUX_CLIENT_SESSION_ID=$session
		TMUX_CLIENT_WINDOW_ID=$window
		TMUX_CLIENT_READ_STATUS=found
		return 0
	done <<< "$output"
	return 1
}

# 判断当前 tmux 是否满足 3.8 及以上的版本要求。
tmux_version_supported() {
	local raw version major minor
	raw=$(t -V) || return 1
	version=${raw#tmux }
	version=${version//[^0-9.]/}
	major=${version%%.*}
	minor=${version#*.}
	minor=${minor%%.*}
	[ "${major:-0}" -gt 3 ] 2>/dev/null || {
		[ "${major:-0}" -eq 3 ] && [ "${minor:-0}" -ge 8 ]
	} 2>/dev/null
}

# 读取并校验历史上限配置，未设置时使用默认值。
load_history_limit() {
	local raw value
	raw=$(t show-options -g -q -v @pane_nav_history_limit) || return 1
	if [ -z "$raw" ]; then
		HISTORY_LIMIT=100
		return 0
	fi
	case "$raw" in
		*[!0-9]*)
			notify_client '' '@pane_nav_history_limit must be an integer from 1 to 10000.'
			return 1
			;;
	esac
	value=$raw
	while [ "${#value}" -gt 1 ] && [ "${value:0:1}" = 0 ]; do
		value=${value#0}
	done
	if [ "${#value}" -gt 5 ] || [ "$value" -lt 1 ] || [ "$value" -gt "$HISTORY_LIMIT_MAX" ]; then
		notify_client '' '@pane_nav_history_limit must be an integer from 1 to 10000.'
		return 1
	fi
	HISTORY_LIMIT=$value
}

# 读取并校验历史粒度配置；未设置时保持兼容的 pane 模式。
load_history_scope() {
	local raw
	raw=$(t show-options -g -q -v @pane_nav_history_scope) || return 1
	[ -n "$raw" ] || raw=pane
	case "$raw" in
		pane|window|session) HISTORY_SCOPE=$raw ;;
		*)
			notify_client '' '@pane_nav_history_scope must be pane, window, or session.'
			return 1
			;;
	esac
}

# 判断历史项是否符合当前粒度对应的 tmux ID 格式。
history_item_format_valid() {
	local item=$1
	case "$HISTORY_SCOPE" in
		pane) [[ $item =~ ^%[0-9]+$ ]] ;;
		window) [[ $item =~ ^\$[0-9]+:@[0-9]+$ ]] ;;
		session) [[ $item =~ ^\$[0-9]+$ ]] ;;
		*) return 1 ;;
	esac
}

# 从当前 client 状态生成 pane、window route 或 session 历史项。
current_history_item() {
	local item
	case "$HISTORY_SCOPE" in
		pane) item=$TMUX_CLIENT_PANE ;;
		window) item=$TMUX_CLIENT_SESSION_ID:$TMUX_CLIENT_WINDOW_ID ;;
		session) item=$TMUX_CLIENT_SESSION_ID ;;
		*) return 1 ;;
	esac
	history_item_format_valid "$item" || return 1
	printf '%s' "$item"
}

# 根据 tmux client 当前的 session 名称查询稳定 session ID。
session_id_for_name() {
	local name=$1 session_id
	[ -n "$name" ] || return 1
	session_id=$(t display-message -p -t "=$name" '#{session_id}' 2>/dev/null) || return 1
	[[ $session_id =~ ^\$[0-9]+$ ]] || return 1
	printf '%s' "$session_id"
}

# 检查 pane ID 当前是否仍存在于 tmux server。
pane_exists() {
	local pane=$1 current
	current=$(t display-message -p -t "$pane" '#{pane_id}') || return 1
	[ "$current" = "$pane" ]
}

# 确认历史项指向的 pane、window link 或 session 仍然存在。
history_item_exists() {
	local item=$1 session_id window_id current
	history_item_format_valid "$item" || return 1
	case "$HISTORY_SCOPE" in
		pane)
			pane_exists "$item"
			;;
		window)
			session_id=${item%%:*}
			window_id=${item#*:}
			current=$(t display-message -p -t "$session_id:$window_id" '#{session_id}:#{window_id}') || return 1
			[ "$current" = "$item" ]
			;;
		session)
			current=$(t display-message -p -t "$item" '#{session_id}') || return 1
			[ "$current" = "$item" ]
			;;
	esac
}

# 根据 client PID 生成该 client 的历史 server-option 名称。
history_option() {
	printf '%s%s' "$HISTORY_PREFIX" "$1"
}

# 串行化 tmux hook 与快捷键对 server-option 历史的读改写。
history_lock() {
	[ "$HISTORY_LOCK_HELD" -eq 0 ] || return 1
	t wait-for -L "$HISTORY_LOCK_CHANNEL" || return 1
	HISTORY_LOCK_HELD=1
}

# 释放历史读改写锁；退出 trap 会兜底释放意外中断的操作。
history_unlock() {
	[ "$HISTORY_LOCK_HELD" -eq 1 ] || return 0
	t wait-for -U "$HISTORY_LOCK_CHANNEL" || return 1
	HISTORY_LOCK_HELD=0
}

# 根据 client PID 生成名称映射 server-option 名称。
client_name_option() {
	printf '%s%s' "$CLIENT_NAME_PREFIX" "$1"
}

# 根据 client PID 生成待处理导航目标的 server-option 名称。
pending_option() {
	printf '%s%s' "$PENDING_PREFIX" "$1"
}

# 保存 plugin 发起的目标，用于过滤跳转后迟到或重复的 focus hook。
pending_store() {
	local client_pid=$1 client_created=$2 source_item=$3 target_item=$4 target_seen=${5:-0} option
	history_item_format_valid "$source_item" || return 1
	history_item_format_valid "$target_item" || return 1
	case "$target_seen" in
		0|1) ;;
		*) return 1 ;;
	esac
	option=$(pending_option "$client_pid")
	t set-option -s "$option" "$client_created|$HISTORY_SCOPE|$source_item|$target_item|$target_seen"
}

# 清除指定 client 的待处理导航目标。
pending_clear() {
	local option
	option=$(pending_option "$1")
	t set-option -s -u -q "$option"
}

# 忽略 plugin 跳转产生的迟到焦点事件，并保留真正的当前访问。
history_pending_filter() {
	local client_pid=$1 client_created=$2 event_item=$3 current_item=$4
	local option raw pending_created pending_scope pending_source pending_target target_seen extra
	PENDING_FILTER_ITEM=$event_item
	PENDING_FILTER_SKIP=0
	option=$(pending_option "$client_pid")
	raw=$(t show-options -s -q -v "$option") || return 1
	[ -n "$raw" ] || return 0
	IFS='|' read -r pending_created pending_scope pending_source pending_target target_seen extra <<< "$raw"
	if [ -n "$extra" ] || [ "$pending_created" != "$client_created" ] || [ "$pending_scope" != "$HISTORY_SCOPE" ] || ! history_item_format_valid "$pending_source" || ! history_item_format_valid "$pending_target" || { [ "$target_seen" != 0 ] && [ "$target_seen" != 1 ]; }; then
		pending_clear "$client_pid" || return 1
		return 0
	fi
	if [ "$event_item" = "$pending_target" ]; then
		if [ "$current_item" = "$pending_target" ]; then
			if [ "$target_seen" = 0 ]; then
				pending_store "$client_pid" "$client_created" "$pending_source" "$pending_target" 1 || return 1
			fi
			PENDING_FILTER_SKIP=1
			return 0
		fi
		pending_clear "$client_pid" || return 1
		PENDING_FILTER_ITEM=$current_item
		return 0
	fi
	if [ "$event_item" != "$current_item" ]; then
		PENDING_FILTER_SKIP=1
		return 0
	fi
	if [ "$current_item" = "$pending_target" ] || { [ "$current_item" = "$pending_source" ] && [ "$target_seen" = 0 ]; }; then
		PENDING_FILTER_SKIP=1
		return 0
	fi
	pending_clear "$client_pid" || return 1
	PENDING_FILTER_ITEM=$current_item
}

# 保存或更新 client 名称到 PID 的映射。
client_name_store() {
	local client_pid=$1 client_name=$2 option stored
	[ -n "$client_name" ] || return 1
	option=$(client_name_option "$client_pid")
	stored=$(t show-options -s -q -v "$option") || return 1
	[ "$stored" = "$client_name" ] || t set-option -s "$option" "$client_name"
}

# 读取并校验 client 历史；旧格式只在 pane 模式下兼容迁移。
history_load() {
	local client_pid=$1 expected_created=$2 option raw stored_created stored_scope cursor item_list item
	local legacy=0
	local -a fields items
	HISTORY_ITEMS=()
	HISTORY_CURSOR=0
	HISTORY_LOAD_STATUS=missing
	option=$(history_option "$client_pid")
	raw=$(t show-options -s -q -v "$option") || {
		HISTORY_LOAD_STATUS=error
		return 1
	}
	[ -n "$raw" ] || return 1

	IFS='|' read -r -a fields <<< "$raw"
	case "${#fields[@]}" in
		3)
			stored_created=${fields[0]}
			stored_scope=pane
			cursor=${fields[1]}
			item_list=${fields[2]}
			legacy=1
			;;
		4)
			stored_created=${fields[0]}
			stored_scope=${fields[1]}
			cursor=${fields[2]}
			item_list=${fields[3]}
			;;
		*)
			HISTORY_LOAD_STATUS=invalid
			return 1
			;;
	esac
	HISTORY_LOAD_STATUS=invalid
	[ -n "$stored_created" ] || return 1
	if [ "$stored_created" != "$expected_created" ]; then
		# A PID can be reused; never apply the previous client's history to its successor.
		HISTORY_LOAD_STATUS=stale
		return 1
	fi
	if [ "$stored_scope" != "$HISTORY_SCOPE" ]; then
		HISTORY_LOAD_STATUS=scope-mismatch
		return 1
	fi
	case "$cursor" in
		''|*[!0-9]*) return 1 ;;
	esac
	[ "${#cursor}" -le 5 ] || return 1
	case "$item_list" in
		''|,*|*,|*,,*) return 1 ;;
	esac
	IFS=, read -r -a items <<< "$item_list"
	[ "${#items[@]}" -gt 0 ] || return 1
	for item in "${items[@]}"; do
		history_item_format_valid "$item" || return 1
	done
	HISTORY_CURSOR=$((10#$cursor))
	[ "$HISTORY_CURSOR" -lt "${#items[@]}" ] || return 1
	HISTORY_ITEMS=("${items[@]}")
	HISTORY_LOAD_STATUS=valid
	if [ "$legacy" -eq 1 ] || [ "${#HISTORY_ITEMS[@]}" -gt "$HISTORY_LIMIT" ]; then
		history_trim
		if ! history_write "$client_pid" "$expected_created"; then
			HISTORY_LOAD_STATUS=error
			return 1
		fi
	fi
	return 0
}

# 将当前 scope、历史游标和对象 ID 序列写回 tmux server-option。
history_write() {
	local client_pid=$1 client_created=$2 option item item_list=
	[ "${#HISTORY_ITEMS[@]}" -gt 0 ] || return 1
	[ "$HISTORY_CURSOR" -ge 0 ] && [ "$HISTORY_CURSOR" -lt "${#HISTORY_ITEMS[@]}" ] || return 1
	for item in "${HISTORY_ITEMS[@]}"; do
		history_item_format_valid "$item" || return 1
		[ -z "$item_list" ] || item_list+=,
		item_list+=$item
	done
	option=$(history_option "$client_pid")
	t set-option -s "$option" "$client_created|$HISTORY_SCOPE|$HISTORY_CURSOR|$item_list"
}

# 丢弃超限的最旧历史项并调整游标位置。
history_trim() {
	local excess
	if [ "${#HISTORY_ITEMS[@]}" -gt "$HISTORY_LIMIT" ]; then
		excess=$((${#HISTORY_ITEMS[@]} - HISTORY_LIMIT))
		# Drop oldest entries and rebase the cursor to preserve its visit when possible.
		HISTORY_ITEMS=("${HISTORY_ITEMS[@]:$excess}")
		HISTORY_CURSOR=$((HISTORY_CURSOR - excess))
		[ "$HISTORY_CURSOR" -ge 0 ] || HISTORY_CURSOR=0
	fi
}

# 记录一次普通 scope 访问，并按需截断前向分支。
history_record_item() {
	local client_pid=$1 client_created=$2 item=$3 show_invalid=${4:-0}
	history_item_format_valid "$item" || return 1
	if history_load "$client_pid" "$client_created"; then
		[ "${HISTORY_ITEMS[$HISTORY_CURSOR]}" != "$item" ] || return 0
		if [ "$HISTORY_CURSOR" -lt "$((${#HISTORY_ITEMS[@]} - 1))" ]; then
			# A new visit from the middle of history starts a branch, discarding forward visits.
			HISTORY_ITEMS=("${HISTORY_ITEMS[@]:0:$((HISTORY_CURSOR + 1))}")
		fi
	else
		[ "$HISTORY_LOAD_STATUS" != error ] || return 1
		if [ "$show_invalid" = 1 ] && [ "$HISTORY_LOAD_STATUS" = invalid ]; then
			notify_pid "$client_pid" 'Pane navigation history was invalid; starting a new history.'
		fi
		HISTORY_ITEMS=()
		HISTORY_CURSOR=0
	fi
	HISTORY_ITEMS+=("$item")
	HISTORY_CURSOR=$((${#HISTORY_ITEMS[@]} - 1))
	history_trim
	history_write "$client_pid" "$client_created"
}

# 将该 client 的历史重置为只包含当前 scope 对象。
history_reset() {
	local client_pid=$1 client_created=$2 item=$3
	history_item_format_valid "$item" || return 1
	pending_clear "$client_pid" || return 1
	HISTORY_ITEMS=("$item")
	HISTORY_CURSOR=0
	history_write "$client_pid" "$client_created"
}

# 从内存历史中删除指定索引并调整游标。
history_remove_at() {
	local index=$1
	local -a before after
	before=("${HISTORY_ITEMS[@]:0:$index}")
	after=("${HISTORY_ITEMS[@]:$((index + 1))}")
	HISTORY_ITEMS=("${before[@]}" "${after[@]}")
	if [ "$index" -lt "$HISTORY_CURSOR" ]; then
		HISTORY_CURSOR=$((HISTORY_CURSOR - 1))
	fi
}

# 校验 client 身份，按历史粒度跳转并确认最终目标。
tmux_switch_client_to_item() {
	local client_pid=$1 client_created=$2 item=$3 client_name session_id window_id
	tmux_read_client "$client_pid" || return 1
	[ "$TMUX_CLIENT_CREATED" = "$client_created" ] || return 1
	client_name=$TMUX_CLIENT_NAME
	[ -n "$client_name" ] || return 1
	history_item_exists "$item" || return 1
	case "$HISTORY_SCOPE" in
		pane)
			t switch-client -c "$client_name" -t "$item" || return 1
			;;
		window)
			session_id=${item%%:*}
			window_id=${item#*:}
			t switch-client -c "$client_name" -t "$session_id:$window_id" || return 1
			;;
		session)
			t switch-client -c "$client_name" -t "$item" || return 1
			;;
	esac
	tmux_read_client "$client_pid" || return 1
	[ "$TMUX_CLIENT_CREATED" = "$client_created" ] || return 1
	case "$HISTORY_SCOPE" in
		pane) [ "$TMUX_CLIENT_PANE" = "$item" ] ;;
		window) [ "$TMUX_CLIENT_SESSION_ID:$TMUX_CLIENT_WINDOW_ID" = "$item" ] ;;
		session) [ "$TMUX_CLIENT_SESSION_ID" = "$item" ] ;;
	esac
}

# 当全局 scope 变化时清除所有旧序列，并为每个已连接 client 重新播种。
reset_all_client_histories() {
	local options option suffix output client_pid client_created item
	options=$(t show-options -s -F '#{option_name}') || return 1
	while IFS= read -r option; do
		case "$option" in
			"$HISTORY_PREFIX"*) suffix=${option#"$HISTORY_PREFIX"} ;;
			"$PENDING_PREFIX"*) suffix=${option#"$PENDING_PREFIX"} ;;
			*) continue ;;
		esac
		case "$suffix" in
			''|*[!0-9]*) continue ;;
		esac
		t set-option -s -u -q "$option" || return 1
	done <<< "$options"

	output=$(t list-clients -F "#{client_pid}$US#{client_created}") || return 1
	output=$(unus "$output")
	while IFS="$US" read -r client_pid client_created; do
		[ -n "$client_pid" ] || continue
		if ! tmux_read_client "$client_pid"; then
			[ "$TMUX_CLIENT_READ_STATUS" != error ] || return 1
			continue
		fi
		[ "$TMUX_CLIENT_CREATED" = "$client_created" ] || continue
		item=$(current_history_item) || return 1
		client_name_store "$client_pid" "$TMUX_CLIENT_NAME" || return 1
		history_reset "$client_pid" "$client_created" "$item" || return 1
	done <<< "$output"
}

# 初始化运行时 scope；若配置变化则重置所有在线 client 的历史。
ensure_active_scope() {
	local active_scope
	history_lock || return 1
	active_scope=$(t show-options -s -q -v "$RUNTIME_SCOPE_OPTION") || {
		history_unlock
		return 1
	}
	if [ -z "$active_scope" ]; then
		if ! t set-option -s "$RUNTIME_SCOPE_OPTION" "$HISTORY_SCOPE"; then
			history_unlock
			return 1
		fi
		history_unlock
		return $?
	fi
	if [ "$active_scope" = "$HISTORY_SCOPE" ]; then
		history_unlock
		return $?
	fi
	if ! reset_all_client_histories || ! t set-option -s "$RUNTIME_SCOPE_OPTION" "$HISTORY_SCOPE"; then
		history_unlock
		return 1
	fi
	history_unlock
}

# 处理 pane-focus-in 事件，并按当前 scope 记录事件时的导航对象。
cmd_record() {
	local pane=$1 session_id=$2 window_id=$3 client_pid=$4 client_created=$5 route_session_name=$6 item current route_session_id read_status
	case "$client_pid" in
		''|*[!0-9]*) return 0 ;;
	esac
	[ -n "$client_created" ] || return 0
	load_history_scope || return 1
	ensure_active_scope || return 1
	tmux_read_client "$client_pid" || return 0
	[ "$TMUX_CLIENT_CREATED" = "$client_created" ] || return 0
	case "$HISTORY_SCOPE" in
		pane) item=$pane ;;
		window|session)
			if route_session_id=$(session_id_for_name "$route_session_name"); then
				session_id=$route_session_id
			else
				session_id=$TMUX_CLIENT_SESSION_ID
			fi
			if [ "$HISTORY_SCOPE" = window ]; then
				item=$session_id:$window_id
			else
				item=$session_id
			fi
			;;
	esac
	history_item_format_valid "$item" || return 0
	if ! load_history_limit; then
		notify_client "$TMUX_CLIENT_NAME" 'Unable to use @pane_nav_history_limit.'
		return 1
	fi
	if ! history_lock; then
		notify_client "$TMUX_CLIENT_NAME" 'Unable to lock navigation history.'
		return 1
	fi
	if ! tmux_read_client "$client_pid"; then
		read_status=$TMUX_CLIENT_READ_STATUS
		history_unlock || return 1
		if [ "$read_status" = error ]; then
			notify_client "$TMUX_CLIENT_NAME" 'Unable to read the tmux client state.'
			return 1
		fi
		return 0
	fi
	if [ "$TMUX_CLIENT_CREATED" != "$client_created" ]; then
		history_unlock
		return 0
	fi
	if ! client_name_store "$client_pid" "$TMUX_CLIENT_NAME"; then
		history_unlock
		notify_client "$TMUX_CLIENT_NAME" 'Unable to save the tmux client identity.'
		return 1
	fi
	current=$(current_history_item) || {
		history_unlock
		return 1
	}
	if ! history_pending_filter "$client_pid" "$client_created" "$item" "$current"; then
		history_unlock
		notify_client "$TMUX_CLIENT_NAME" 'Unable to inspect pending navigation state.'
		return 1
	fi
	if [ "$PENDING_FILTER_SKIP" -eq 1 ]; then
		history_unlock
		return 0
	fi
	item=$PENDING_FILTER_ITEM
	# Keep the hook's captured object even if the client has already moved again.
	if ! history_record_item "$client_pid" "$client_created" "$item"; then
		history_unlock
		notify_client "$TMUX_CLIENT_NAME" 'Unable to update navigation history.'
		return 1
	fi
	if ! history_unlock; then
		notify_client "$TMUX_CLIENT_NAME" 'Unable to unlock navigation history.'
		return 1
	fi
}

# 处理 client-session-changed，并记录当前 scope 的对象。
cmd_session_changed() {
	local client_pid=$1 client_created=$2 event_session_name=$3 item current event_session_id configured_scope read_status
	case "$client_pid" in
		''|*[!0-9]*) return 0 ;;
	esac
	[ -n "$client_created" ] || return 0
	configured_scope=$(t show-options -g -q -v @pane_nav_history_scope) || return 1
	[ -n "$configured_scope" ] || configured_scope=pane
	[ "$configured_scope" = session ] || return 0
	load_history_scope || return 1
	ensure_active_scope || return 1
	tmux_read_client "$client_pid" || return 0
	[ "$TMUX_CLIENT_CREATED" = "$client_created" ] || return 0
	if ! load_history_limit; then
		notify_client "$TMUX_CLIENT_NAME" 'Unable to use @pane_nav_history_limit.'
		return 1
	fi
	if ! history_lock; then
		notify_client "$TMUX_CLIENT_NAME" 'Unable to lock navigation history.'
		return 1
	fi
	if ! tmux_read_client "$client_pid"; then
		read_status=$TMUX_CLIENT_READ_STATUS
		history_unlock || return 1
		if [ "$read_status" = error ]; then
			notify_client "$TMUX_CLIENT_NAME" 'Unable to read the tmux client state.'
			return 1
		fi
		return 0
	fi
	if [ "$TMUX_CLIENT_CREATED" != "$client_created" ]; then
		history_unlock
		return 0
	fi
	if ! client_name_store "$client_pid" "$TMUX_CLIENT_NAME"; then
		history_unlock
		notify_client "$TMUX_CLIENT_NAME" 'Unable to save the tmux client identity.'
		return 1
	fi
	if event_session_id=$(session_id_for_name "$event_session_name"); then
		item=$event_session_id
	else
		item=$TMUX_CLIENT_SESSION_ID
	fi
	history_item_format_valid "$item" || {
		history_unlock
		return 0
	}
	current=$(current_history_item) || {
		history_unlock
		return 1
	}
	if ! history_pending_filter "$client_pid" "$client_created" "$item" "$current"; then
		history_unlock
		notify_client "$TMUX_CLIENT_NAME" 'Unable to inspect pending navigation state.'
		return 1
	fi
	if [ "$PENDING_FILTER_SKIP" -eq 1 ]; then
		history_unlock
		return 0
	fi
	item=$PENDING_FILTER_ITEM
	if ! history_record_item "$client_pid" "$client_created" "$item"; then
		history_unlock
		notify_client "$TMUX_CLIENT_NAME" 'Unable to update navigation history.'
		return 1
	fi
	if ! history_unlock; then
		notify_client "$TMUX_CLIENT_NAME" 'Unable to unlock navigation history.'
		return 1
	fi
}

# 初始化新连接 client 的历史和 detach 清理所需的名称映射。
cmd_attached() {
	local client_pid=$1 client_created=$2 item read_status
	[ -n "$client_created" ] || return 0
	load_history_scope || return 1
	ensure_active_scope || return 1
	tmux_read_client "$client_pid" || return 0
	[ "$TMUX_CLIENT_CREATED" = "$client_created" ] || return 0
	if ! load_history_limit; then
		notify_client "$TMUX_CLIENT_NAME" 'Unable to initialize navigation history: invalid history limit.'
		return 1
	fi
	if ! history_lock; then
		notify_client "$TMUX_CLIENT_NAME" 'Unable to lock navigation history.'
		return 1
	fi
	if ! tmux_read_client "$client_pid"; then
		read_status=$TMUX_CLIENT_READ_STATUS
		history_unlock || return 1
		if [ "$read_status" = error ]; then
			notify_client "$TMUX_CLIENT_NAME" 'Unable to read the tmux client state.'
			return 1
		fi
		return 0
	fi
	if [ "$TMUX_CLIENT_CREATED" != "$client_created" ]; then
		history_unlock
		return 0
	fi
	if ! client_name_store "$client_pid" "$TMUX_CLIENT_NAME"; then
		history_unlock
		notify_client "$TMUX_CLIENT_NAME" 'Unable to save the tmux client identity.'
		return 1
	fi
	if ! history_load "$client_pid" "$client_created"; then
		[ "$HISTORY_LOAD_STATUS" != error ] || {
			history_unlock
			notify_client "$TMUX_CLIENT_NAME" 'Unable to read navigation history.'
			return 1
		}
		if [ "$HISTORY_LOAD_STATUS" = invalid ]; then
			notify_client "$TMUX_CLIENT_NAME" 'Navigation history was invalid; starting a new history.'
		fi
		item=$(current_history_item) || {
			history_unlock
			return 1
		}
		if ! history_reset "$client_pid" "$client_created" "$item"; then
			history_unlock
			notify_client "$TMUX_CLIENT_NAME" 'Unable to initialize navigation history.'
			return 1
		fi
	fi
	history_unlock
}

# 根据 detach hook 提供的 client 名称移除对应历史和映射。
cmd_detached() {
	local hook_client=$1 options option client_pid stored_name history pending active_names active_name
	[ -n "$hook_client" ] || return 0
	active_names=$(t list-clients -F '#{client_name}') || return 1
	while IFS= read -r active_name; do
		# A replacement client may already be connected with this name.
		[ "$active_name" = "$hook_client" ] && return 0
	done <<< "$active_names"
	history_lock || return 1
	options=$(t show-options -s -F '#{option_name}') || {
		history_unlock
		return 1
	}
	# Resolve the detached name to its saved PID, then guard against PID reuse.
	while IFS= read -r option; do
		case "$option" in
			"$CLIENT_NAME_PREFIX"*) client_pid=${option#"$CLIENT_NAME_PREFIX"} ;;
			*) continue ;;
		esac
		case "$client_pid" in
			''|*[!0-9]*) continue ;;
		esac
		stored_name=$(t show-options -s -q -v "$option") || return 1
		[ "$stored_name" = "$hook_client" ] || continue
		if tmux_read_client "$client_pid"; then
			continue
		elif [ "$TMUX_CLIENT_READ_STATUS" = error ]; then
			return 1
		fi
		history=$(history_option "$client_pid")
		pending=$(pending_option "$client_pid")
		t set-option -s -u -q "$history" || return 1
		t set-option -s -u -q "$pending" || return 1
		t set-option -s -u -q "$option" || return 1
	done <<< "$options"
	history_unlock
}

# 执行后退或前进，并处理游标、共享 pane 对齐和失效历史项。
cmd_navigate() {
	local direction=$1 label=$2 client_pid=$3 client_created=$4
	local client_name current item old_cursor target_index read_status
	load_history_scope || return 1
	ensure_active_scope || return 1
	if ! tmux_read_client "$client_pid"; then
		printf 'tmux-pane-nav: unable to identify client %s\n' "$client_pid" >&2
		return 1
	fi
	if [ -z "$client_created" ] || [ "$TMUX_CLIENT_CREATED" != "$client_created" ]; then
		notify_client "$TMUX_CLIENT_NAME" 'Navigation history belongs to a different client; attach again before navigating.'
		return 1
	fi
	client_name=$TMUX_CLIENT_NAME
	if ! load_history_limit; then
		notify_client "$client_name" 'Unable to use @pane_nav_history_limit.'
		return 1
	fi
	if ! history_lock; then
		notify_client "$client_name" 'Unable to lock navigation history.'
		return 1
	fi
	if ! tmux_read_client "$client_pid"; then
		read_status=$TMUX_CLIENT_READ_STATUS
		history_unlock || return 1
		if [ "$read_status" = error ]; then
			notify_client "$client_name" 'Unable to read the tmux client state.'
			return 1
		fi
		printf 'tmux-pane-nav: client %s disconnected before navigation\n' "$client_pid" >&2
		return 1
	fi
	if [ "$TMUX_CLIENT_CREATED" != "$client_created" ]; then
		history_unlock
		notify_client "$TMUX_CLIENT_NAME" 'Navigation history belongs to a different client; attach again before navigating.'
		return 1
	fi
	client_name=$TMUX_CLIENT_NAME
	current=$(current_history_item) || {
		history_unlock
		notify_client "$client_name" 'Unable to identify the current navigation target.'
		return 1
	}
	if ! client_name_store "$client_pid" "$client_name"; then
		history_unlock
		notify_client "$client_name" 'Unable to save the tmux client identity.'
		return 1
	fi
	# Clients can share active windows or panes; align this client's history before navigation.
	if ! history_record_item "$client_pid" "$client_created" "$current" 1; then
		history_unlock
		notify_client "$client_name" 'Unable to synchronize navigation history.'
		return 1
	fi

	while :; do
		target_index=$((HISTORY_CURSOR + direction))
		if [ "$target_index" -lt 0 ] || [ "$target_index" -ge "${#HISTORY_ITEMS[@]}" ]; then
			history_unlock || return 1
			notify_client "$client_name" "Navigation history: no $label $HISTORY_SCOPE."
			return 0
		fi
		item=${HISTORY_ITEMS[$target_index]}
		if ! history_item_exists "$item"; then
			history_remove_at "$target_index"
			if ! history_write "$client_pid" "$client_created"; then
				history_unlock
				notify_client "$client_name" 'Unable to clean navigation history.'
				return 1
			fi
			continue
		fi

		old_cursor=$HISTORY_CURSOR
		HISTORY_CURSOR=$target_index
		# Persist before switching so the resulting focus hook does not append a duplicate visit.
		if ! history_write "$client_pid" "$client_created" || ! pending_store "$client_pid" "$client_created" "$current" "$item"; then
			HISTORY_CURSOR=$old_cursor
			pending_clear "$client_pid"
			history_write "$client_pid" "$client_created"
			history_unlock
			notify_client "$client_name" 'Unable to move the navigation history cursor.'
			return 1
		fi
		if ! history_unlock; then
			notify_client "$client_name" 'Unable to unlock navigation history.'
			return 1
		fi
		if tmux_switch_client_to_item "$client_pid" "$client_created" "$item"; then
			return 0
		fi
		# The switch may fail for reasons other than a closed pane; restore the prior cursor.
		if ! tmux_read_client "$client_pid"; then
			if history_lock && history_load "$client_pid" "$client_created"; then
				pending_clear "$client_pid"
				if [ "$old_cursor" -lt "${#HISTORY_ITEMS[@]}" ]; then
					HISTORY_CURSOR=$old_cursor
					history_write "$client_pid" "$client_created"
				fi
				history_unlock
			fi
			printf 'tmux-pane-nav: client %s disconnected during navigation\n' "$client_pid" >&2
			return 1
		fi
		if ! history_lock || ! history_load "$client_pid" "$client_created"; then
			history_unlock
			notify_client "$client_name" 'Unable to reload navigation history after a failed switch.'
			return 1
		fi
		pending_clear "$client_pid" || {
			history_unlock
			notify_client "$client_name" 'Unable to clear pending navigation state.'
			return 1
		}
		if ! history_item_exists "$item"; then
			if [ "$target_index" -lt "${#HISTORY_ITEMS[@]}" ] && [ "${HISTORY_ITEMS[$target_index]}" = "$item" ]; then
				history_remove_at "$target_index"
			fi
			if ! history_write "$client_pid" "$client_created"; then
				history_unlock
				notify_client "$client_name" 'Unable to clean navigation history.'
				return 1
			fi
			history_unlock || return 1
			continue
		fi
		if [ "$HISTORY_CURSOR" -eq "$target_index" ] && [ "$old_cursor" -lt "${#HISTORY_ITEMS[@]}" ]; then
			HISTORY_CURSOR=$old_cursor
		fi
		if ! history_write "$client_pid" "$client_created"; then
			history_unlock
			notify_client "$client_name" 'Unable to restore the navigation history cursor.'
			return 1
		fi
		history_unlock || return 1
		notify_client "$client_name" "Unable to switch to the historical $HISTORY_SCOPE."
		return 1
	done
}

# 清除指定 client 的历史，并以其当前 scope 对象重新初始化。
cmd_clear() {
	local client_pid=$1 client_created=$2 client_name item read_status
	load_history_scope || return 1
	ensure_active_scope || return 1
	if ! tmux_read_client "$client_pid"; then
		printf 'tmux-pane-nav: unable to identify client %s\n' "$client_pid" >&2
		return 1
	fi
	if [ -z "$client_created" ] || [ "$TMUX_CLIENT_CREATED" != "$client_created" ]; then
		notify_client "$TMUX_CLIENT_NAME" 'Navigation history belongs to a different client; nothing was cleared.'
		return 1
	fi
	client_name=$TMUX_CLIENT_NAME
	if ! load_history_limit; then
		notify_client "$client_name" 'Unable to use @pane_nav_history_limit.'
		return 1
	fi
	if ! history_lock; then
		notify_client "$client_name" 'Unable to lock navigation history.'
		return 1
	fi
	if ! tmux_read_client "$client_pid"; then
		read_status=$TMUX_CLIENT_READ_STATUS
		history_unlock || return 1
		if [ "$read_status" = error ]; then
			notify_client "$client_name" 'Unable to read the tmux client state.'
		else
			notify_client "$client_name" 'Unable to identify the current tmux client.'
		fi
		return 1
	fi
	if [ "$TMUX_CLIENT_CREATED" != "$client_created" ]; then
		history_unlock
		notify_client "$TMUX_CLIENT_NAME" 'Navigation history belongs to a different client; nothing was cleared.'
		return 1
	fi
	client_name=$TMUX_CLIENT_NAME
	if ! client_name_store "$client_pid" "$client_name"; then
		history_unlock
		notify_client "$client_name" 'Unable to save the tmux client identity.'
		return 1
	fi
	item=$(current_history_item) || {
		history_unlock
		notify_client "$client_name" 'Unable to identify the current navigation target.'
		return 1
	}
	if ! history_reset "$client_pid" "$client_created" "$item"; then
		history_unlock
		notify_client "$client_name" 'Unable to clear navigation history.'
		return 1
	fi
	if ! history_unlock; then
		notify_client "$client_name" 'Unable to unlock navigation history.'
		return 1
	fi
	notify_client "$client_name" "Navigation history cleared ($HISTORY_SCOPE)."
}

# 生成可注册到 tmux hook 的 handler 命令。
hook_command() {
	local action=$1 quoted_self
	quoted_self=$(shell_quote "$SELF")
	case "$action" in
		record) printf 'run-shell "%s record '\''#{pane_id}'\'' '\''#{session_id}'\'' '\''#{window_id}'\'' '\''#{client_pid}'\'' '\''#{client_created}'\'' #{q:client_session}"' "$quoted_self" ;;
		attached) printf 'run-shell "%s attached '\''#{client_pid}'\'' '\''#{client_created}'\''"' "$quoted_self" ;;
		session_changed) printf 'run-shell "%s session-changed '\''#{client_pid}'\'' '\''#{client_created}'\'' #{q:client_session}"' "$quoted_self" ;;
		# q: quotes hook_client before run-shell passes it as a shell argument.
		detached) printf 'run-shell "%s detached #{q:hook_client}"' "$quoted_self" ;;
	esac
}

# 检查指定 hook 是否已注册本插件的对应 handler。
hook_has_action() {
	local event=$1 action=$2 search_action line
	case "$action" in
		session_changed) search_action='session-changed' ;;
		*) search_action=$action ;;
	esac
	while IFS= read -r line; do
		case "$line" in
			*'pane-nav.sh'*"$search_action"*) return 0 ;;
		esac
	done <<< "$(t show-hooks -g "$event")"
	return 1
}

# 幂等地追加本插件所需 hooks，并保留其他 hook。
hooks_ensure() {
	local event action command
	for event in pane-focus-in client-attached client-session-changed client-detached; do
		case "$event" in
			pane-focus-in) action=record ;;
			client-attached) action=attached ;;
			client-session-changed) action=session_changed ;;
			client-detached) action=detached ;;
		esac
		if ! hook_has_action "$event" "$action"; then
			command=$(hook_command "$action")
			# Append our handler instead of replacing hooks owned by tmux users or other plugins.
			t set-hook -ag "$event" "$command" || return 1
		fi
	done
}

# 移除本插件注册的 hooks，同时保留其他插件和用户 hook。
hooks_remove() {
	local event line index
	for event in pane-focus-in client-attached client-session-changed client-detached; do
		# Remove highest indices first because deleting an array entry shifts later indices.
		while IFS= read -r line; do
			case "$line" in
				*'pane-nav.sh'*) ;;
				*) continue ;;
			esac
			index=${line%%]*}
			index=${index##*[}
			t set-hook -gu "${event}[$index]" || return 1
		done <<< "$(t show-hooks -g "$event" | sort -t'[' -k2,2rn)"
	done
}

# 列出 prefix key table 的绑定，供冲突检测和清理使用。
key_binding_lines() {
	t list-keys -T prefix 2>/dev/null
}

# 只删除命令路径指向本插件的 prefix 快捷键。
key_remove_own() {
	local line key
	while IFS= read -r line; do
		case "$line" in
			*'pane-nav.sh'*) ;;
			*) continue ;;
		esac
		key=$(printf '%s\n' "$line" | awk '{print $4}')
		[ -n "$key" ] || continue
		t unbind-key -T prefix "$key" || return 1
	done <<< "$(key_binding_lines)"
}

# 读取快捷键配置；未配置时返回对应的默认键位。
read_key_config() {
	local option=$1 default=$2 value
	value=$(t show-options -g -q -v "$option") || return 1
	if [ -n "$value" ]; then
		printf '%s' "$value"
	else
		printf '%s' "$default"
	fi
}

# 判断某个非 off 键位是否被多个 pane-nav 操作重复配置。
key_duplicate() {
	local key=$1 back=$2 forward=$3 clear=$4 count=0 candidate
	[ "$key" != off ] || return 1
	for candidate in "$back" "$forward" "$clear"; do
		[ "$candidate" = "$key" ] && count=$((count + 1))
	done
	[ "$count" -gt 1 ]
}

# 安装单个快捷键；遇到已有绑定时不覆盖。
key_install_one() {
	local key=$1 action=$2 quoted_self command existing
	existing=$(t list-keys -T prefix "$key" 2>/dev/null || :)
	if [ -n "$existing" ]; then
		notify_client '' "Prefix+$key is already bound; tmux-pane-nav left it unchanged."
		return 0
	fi
	quoted_self=$(shell_quote "$SELF")
	case "$action" in
		back|forward)
			command="$quoted_self $action '#{client_pid}' '#{client_created}'"
			if ! t bind-key -T prefix "$key" run-shell "$command"; then
				notify_client '' "Unable to bind prefix+$key for pane history."
				return 1
			fi
			;;
		clear)
			# confirm-before reparses this string, so pass the full script call to run-shell.
			command="run-shell \"$quoted_self clear '#{client_pid}' '#{client_created}'\""
			if ! t bind-key -T prefix "$key" confirm-before -p 'Clear pane history for this client?' "$command"; then
				notify_client '' "Unable to bind prefix+$key for clearing pane history."
				return 1
			fi
			;;
	esac
}

# 检查单个快捷键的安装、禁用、冲突或重复配置状态。
doctor_key_binding() {
	local label=$1 key=$2 action=$3 back=$4 forward=$5 clear=$6 existing
	if [ "$key" = off ]; then
		printf '%s key: disabled\n' "$label"
		return 0
	fi
	if key_duplicate "$key" "$back" "$forward" "$clear"; then
		printf '%s key: %s (duplicate configuration)\n' "$label" "$key"
		return 1
	fi
	existing=$(t list-keys -T prefix "$key" 2>/dev/null || :)
	case "$existing" in
		*'pane-nav.sh'*"$action"*)
			printf '%s key: %s (installed)\n' "$label" "$key"
			return 0
			;;
		*'pane-nav.sh'*)
			printf '%s key: %s (bound to a different pane-nav action)\n' "$label" "$key"
			return 1
			;;
		?*)
			printf '%s key: %s (conflict: already bound)\n' "$label" "$key"
			return 1
			;;
		*)
			printf '%s key: %s (missing; run setup)\n' "$label" "$key"
			return 1
			;;
	esac
}

# 按配置安装后退、前进和清除快捷键，并处理冲突及重复键位。
keys_install() {
	local back forward clear key action index=0
	key_remove_own || return 1
	back=$(read_key_config @pane_nav_back_key H) || return 1
	forward=$(read_key_config @pane_nav_forward_key J) || return 1
	clear=$(read_key_config @pane_nav_clear_key C-t) || return 1

	# Resolve duplicates together so no action wins merely because it was installed first.
	for key in "$back" "$forward" "$clear"; do
		index=$((index + 1))
		[ "$key" != off ] || continue
		if key_duplicate "$key" "$back" "$forward" "$clear"; then
			case "$index" in
				2) [ "$key" = "$back" ] && continue ;;
				3)
					if [ "$key" = "$back" ] || [ "$key" = "$forward" ]; then
						continue
					fi
					;;
			esac
			notify_client '' "Prefix+$key is configured for multiple pane-history actions; none were bound."
			continue
		fi
		case "$key" in
			"$back") action=back ;;
			"$forward") action=forward ;;
			"$clear") action=clear ;;
		esac
		key_install_one "$key" "$action" || return 1
	done
}

# 为 setup 时已连接的 client 初始化历史和名称映射。
clients_initialize() {
	local output client_pid client_created client_name pane
	# Setup may run after clients are already attached, so initialize them from a snapshot.
	output=$(t list-clients -F "#{client_pid}$US#{client_created}$US#{client_name}$US#{pane_id}") || return 1
	output=$(unus "$output")
	while IFS="$US" read -r client_pid client_created client_name pane; do
		[ -n "$client_pid" ] || continue
		cmd_attached "$client_pid" "$client_created" || return 1
	done <<< "$output"
}

# 清理已不存在 client 遗留的历史记录和名称映射。
cleanup_orphaned_clients() {
	local options option client_pid history name_option pending
	# Reconcile after setup to clean records left behind when a detach hook was missed.
	history_lock || return 1
	options=$(t show-options -s -F '#{option_name}') || {
		history_unlock
		return 1
	}
	while IFS= read -r option; do
		case "$option" in
			"$HISTORY_PREFIX"*) client_pid=${option#"$HISTORY_PREFIX"} ;;
			"$CLIENT_NAME_PREFIX"*) client_pid=${option#"$CLIENT_NAME_PREFIX"} ;;
			"$PENDING_PREFIX"*) client_pid=${option#"$PENDING_PREFIX"} ;;
			*) continue ;;
		esac
		case "$client_pid" in
			''|*[!0-9]*) continue ;;
		esac
		if tmux_read_client "$client_pid"; then
			continue
		elif [ "$TMUX_CLIENT_READ_STATUS" = error ]; then
			return 1
		fi
		history=$(history_option "$client_pid")
		name_option=$(client_name_option "$client_pid")
		pending=$(pending_option "$client_pid")
		t set-option -s -u -q "$history" || return 1
		t set-option -s -u -q "$name_option" || return 1
		t set-option -s -u -q "$pending" || return 1
	done <<< "$options"
	history_unlock
}

# 检查运行环境并安装 hooks、快捷键，随后初始化 client 状态。
cmd_setup() {
	if [ -z "${TMUX:-}" ]; then
		printf 'tmux-pane-nav: setup must run inside tmux\n' >&2
		return 1
	fi
	if ! tmux_version_supported; then
		printf 'tmux-pane-nav: tmux 3.8 or newer is required\n' >&2
		return 1
	fi
	load_history_scope || return 1
	load_history_limit || return 1
	ensure_active_scope || return 1
	hooks_ensure || return 1
	keys_install || return 1
	clients_initialize || return 1
	cleanup_orphaned_clients
}

# 输出 tmux 版本、历史粒度、配置、快捷键、hooks 和 focus-events 的诊断结果。
cmd_doctor() {
	local status=0 event action session sessions limit back forward clear
	if tmux_version_supported; then
		printf 'tmux version: supported (3.8+)\n'
	else
		printf 'tmux version: unsupported (requires 3.8 or newer)\n'
		status=1
	fi
	if load_history_scope; then
		printf 'history scope: %s\n' "$HISTORY_SCOPE"
	else
		printf 'history scope: invalid; set @pane_nav_history_scope to pane, window, or session\n'
		status=1
	fi
	if load_history_limit; then
		printf 'history limit: %s\n' "$HISTORY_LIMIT"
	else
		printf 'history limit: invalid; set @pane_nav_history_limit to an integer from 1 to 10000\n'
		status=1
	fi
	back=$(read_key_config @pane_nav_back_key H) || return 1
	forward=$(read_key_config @pane_nav_forward_key J) || return 1
	clear=$(read_key_config @pane_nav_clear_key C-t) || return 1
	doctor_key_binding back "$back" back "$back" "$forward" "$clear" || status=1
	doctor_key_binding forward "$forward" forward "$back" "$forward" "$clear" || status=1
	doctor_key_binding clear "$clear" clear "$back" "$forward" "$clear" || status=1
	for event in pane-focus-in client-attached client-session-changed client-detached; do
		case "$event" in
			pane-focus-in) action=record ;;
			client-attached) action=attached ;;
			client-session-changed) action=session_changed ;;
			client-detached) action=detached ;;
		esac
		if hook_has_action "$event" "$action"; then
			printf '%s hook: installed\n' "$event"
		else
			printf '%s hook: missing (run setup)\n' "$event"
			status=1
		fi
	done
	if [ "$HISTORY_SCOPE" = pane ] || [ "$HISTORY_SCOPE" = window ]; then
		sessions=$(t list-sessions -F '#{session_id}') || return 1
		while IFS= read -r session; do
			[ -n "$session" ] || continue
			limit=$(t show-options -q -v -t "$session" focus-events) || return 1
			if [ "$limit" = on ]; then
				printf 'focus-events for %s: on\n' "$session"
			else
				printf 'focus-events for %s: off (ordinary navigation will not be recorded)\n' "$session"
				status=1
			fi
		done <<< "$sessions"
	else
		printf 'focus-events: not required for session history\n'
	fi
	return "$status"
}

# 移除本插件的运行时 hooks、快捷键、历史记录和名称映射。
cmd_uninstall() {
	local options option suffix
	hooks_remove || return 1
	key_remove_own || return 1
	history_lock || return 1
	options=$(t show-options -s -F '#{option_name}') || {
		history_unlock
		return 1
	}
	while IFS= read -r option; do
		case "$option" in
			"$HISTORY_PREFIX"*) suffix=${option#"$HISTORY_PREFIX"} ;;
			"$CLIENT_NAME_PREFIX"*) suffix=${option#"$CLIENT_NAME_PREFIX"} ;;
			"$PENDING_PREFIX"*) suffix=${option#"$PENDING_PREFIX"} ;;
			*) continue ;;
		esac
		case "$suffix" in
			''|*[!0-9]*) continue ;;
		esac
		t set-option -s -u -q "$option" || return 1
	done <<< "$options"
	history_unlock || return 1
	t set-option -s -u -q "$RUNTIME_SCOPE_OPTION" || return 1
	printf 'tmux-pane-nav: removed its hooks, keys, and history from the running tmux server\n'
}

trap 'if [ "$HISTORY_LOCK_HELD" -eq 1 ]; then t wait-for -U "$HISTORY_LOCK_CHANNEL" >/dev/null 2>&1 || :; fi' EXIT

case "${1:-}" in
	setup) cmd_setup ;;
	record) cmd_record "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}" "${7:-}" ;;
	attached) cmd_attached "${2:-}" "${3:-}" ;;
	session-changed) cmd_session_changed "${2:-}" "${3:-}" "${4:-}" ;;
	detached) cmd_detached "${2:-}" ;;
	back) cmd_navigate -1 older "${2:-}" "${3:-}" ;;
	forward) cmd_navigate 1 newer "${2:-}" "${3:-}" ;;
	clear) cmd_clear "${2:-}" "${3:-}" ;;
	doctor) cmd_doctor ;;
	uninstall) cmd_uninstall ;;
	*)
		printf 'Usage: %s {setup|doctor|uninstall}\n' "$0" >&2
		exit 2
		;;
esac
