#!/usr/bin/env bash

TMUX_BIN=${TMUX_BIN:-tmux}
SCRIPT_DIR=$(CDPATH='' cd "$(dirname "$0")" && pwd)
SELF=$SCRIPT_DIR/$(basename "$0")
# Use a control-character separator because tmux client names may contain spaces.
US=$'\037'
HISTORY_PREFIX=@pane_nav_history_
CLIENT_NAME_PREFIX=@pane_nav_client_name_
# History is stored per server and keyed by PID; client_created guards against PID reuse.
# tmux 3.8 omits PID and client_created from client-detached, so the saved name is the lookup key.
HISTORY_LIMIT=100
HISTORY_LIMIT_MAX=10000
HISTORY_PANES=()
HISTORY_CURSOR=0
HISTORY_LOAD_STATUS=missing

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
	local wanted_pid=$1 output client_pid client_created client_name pane
	case "$wanted_pid" in
		''|*[!0-9]*) return 1 ;;
	esac
	TMUX_CLIENT_READ_STATUS=error
	output=$(t list-clients -F "#{client_pid}$US#{client_created}$US#{client_name}$US#{pane_id}") || return 1
	output=$(unus "$output")
	TMUX_CLIENT_READ_STATUS=missing
	while IFS="$US" read -r client_pid client_created client_name pane; do
		[ "$client_pid" = "$wanted_pid" ] || continue
		TMUX_CLIENT_CREATED=$client_created
		TMUX_CLIENT_NAME=$client_name
		TMUX_CLIENT_PANE=$pane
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

# 检查 pane ID 当前是否仍存在于 tmux server。
pane_exists() {
	local pane=$1 current
	current=$(t display-message -p -t "$pane" '#{pane_id}') || return 1
	[ "$current" = "$pane" ]
}

# 根据 client PID 生成该 client 的历史 server-option 名称。
history_option() {
	printf '%s%s' "$HISTORY_PREFIX" "$1"
}

# 根据 client PID 生成名称映射 server-option 名称。
client_name_option() {
	printf '%s%s' "$CLIENT_NAME_PREFIX" "$1"
}

# 保存或更新 client 名称到 PID 的映射。
client_name_store() {
	local client_pid=$1 client_name=$2 option stored
	[ -n "$client_name" ] || return 1
	option=$(client_name_option "$client_pid")
	stored=$(t show-options -s -q -v "$option") || return 1
	[ "$stored" = "$client_name" ] || t set-option -s "$option" "$client_name"
}

# 读取并校验 client 历史，同时处理 PID 重用和上限裁剪。
history_load() {
	local client_pid=$1 expected_created=$2 option raw stored_created cursor pane_list extra pane
	local -a panes
	HISTORY_PANES=()
	HISTORY_CURSOR=0
	HISTORY_LOAD_STATUS=missing
	option=$(history_option "$client_pid")
	raw=$(t show-options -s -q -v "$option") || {
		HISTORY_LOAD_STATUS=error
		return 1
	}
	[ -n "$raw" ] || return 1

	IFS='|' read -r stored_created cursor pane_list extra <<< "$raw"
	HISTORY_LOAD_STATUS=invalid
	[ -n "$stored_created" ] || return 1
	[ -z "$extra" ] || return 1
	if [ "$stored_created" != "$expected_created" ]; then
		# A PID can be reused; never apply the previous client's history to its successor.
		HISTORY_LOAD_STATUS=stale
		return 1
	fi
	case "$cursor" in
		''|*[!0-9]*) return 1 ;;
	esac
	[ "${#cursor}" -le 5 ] || return 1
	case "$pane_list" in
		''|,*|*,|*,,*) return 1 ;;
	esac
	IFS=, read -r -a panes <<< "$pane_list"
	[ "${#panes[@]}" -gt 0 ] || return 1
	for pane in "${panes[@]}"; do
		[[ $pane =~ ^%[0-9]+$ ]] || return 1
	done
	HISTORY_CURSOR=$((10#$cursor))
	[ "$HISTORY_CURSOR" -lt "${#panes[@]}" ] || return 1
	HISTORY_PANES=("${panes[@]}")
	HISTORY_LOAD_STATUS=valid
	if [ "${#HISTORY_PANES[@]}" -gt "$HISTORY_LIMIT" ]; then
		history_trim
		if ! history_write "$client_pid" "$expected_created"; then
			HISTORY_LOAD_STATUS=error
			return 1
		fi
	fi
	return 0
}

# 将当前历史游标和 pane 序列写回 tmux server-option。
history_write() {
	local client_pid=$1 client_created=$2 option pane pane_list=
	[ "${#HISTORY_PANES[@]}" -gt 0 ] || return 1
	[ "$HISTORY_CURSOR" -ge 0 ] && [ "$HISTORY_CURSOR" -lt "${#HISTORY_PANES[@]}" ] || return 1
	for pane in "${HISTORY_PANES[@]}"; do
		[[ $pane =~ ^%[0-9]+$ ]] || return 1
		[ -z "$pane_list" ] || pane_list+=,
		pane_list+=$pane
	done
	option=$(history_option "$client_pid")
	t set-option -s "$option" "$client_created|$HISTORY_CURSOR|$pane_list"
}

# 丢弃超限的最旧历史项并调整游标位置。
history_trim() {
	local excess
	if [ "${#HISTORY_PANES[@]}" -gt "$HISTORY_LIMIT" ]; then
		excess=$((${#HISTORY_PANES[@]} - HISTORY_LIMIT))
		# Drop oldest entries and rebase the cursor to preserve its visit when possible.
		HISTORY_PANES=("${HISTORY_PANES[@]:$excess}")
		HISTORY_CURSOR=$((HISTORY_CURSOR - excess))
		[ "$HISTORY_CURSOR" -ge 0 ] || HISTORY_CURSOR=0
	fi
}

# 记录一次普通 pane 访问，并按需截断前向分支。
history_record_pane() {
	local client_pid=$1 client_created=$2 pane=$3 show_invalid=${4:-0}
	if history_load "$client_pid" "$client_created"; then
		[ "${HISTORY_PANES[$HISTORY_CURSOR]}" != "$pane" ] || return 0
		if [ "$HISTORY_CURSOR" -lt "$((${#HISTORY_PANES[@]} - 1))" ]; then
			# A new visit from the middle of history starts a branch, discarding forward visits.
			HISTORY_PANES=("${HISTORY_PANES[@]:0:$((HISTORY_CURSOR + 1))}")
		fi
	else
		[ "$HISTORY_LOAD_STATUS" != error ] || return 1
		if [ "$show_invalid" = 1 ] && [ "$HISTORY_LOAD_STATUS" = invalid ]; then
			notify_pid "$client_pid" 'Pane history was invalid; starting a new history.'
		fi
		HISTORY_PANES=()
		HISTORY_CURSOR=0
	fi
	HISTORY_PANES+=("$pane")
	HISTORY_CURSOR=$((${#HISTORY_PANES[@]} - 1))
	history_trim
	history_write "$client_pid" "$client_created"
}

# 将该 client 的历史重置为只包含当前 pane。
history_reset() {
	local client_pid=$1 client_created=$2 pane=$3
	HISTORY_PANES=("$pane")
	HISTORY_CURSOR=0
	history_write "$client_pid" "$client_created"
}

# 从内存历史中删除指定索引并调整游标。
history_remove_at() {
	local index=$1
	local -a before after
	before=("${HISTORY_PANES[@]:0:$index}")
	after=("${HISTORY_PANES[@]:$((index + 1))}")
	HISTORY_PANES=("${before[@]}" "${after[@]}")
	if [ "$index" -lt "$HISTORY_CURSOR" ]; then
		HISTORY_CURSOR=$((HISTORY_CURSOR - 1))
	fi
}

# 校验 client 身份及目标 pane 后切换，并确认最终目标。
tmux_switch_client_to_pane() {
	local client_pid=$1 client_created=$2 pane=$3 client_name
	tmux_read_client "$client_pid" || return 1
	[ "$TMUX_CLIENT_CREATED" = "$client_created" ] || return 1
	client_name=$TMUX_CLIENT_NAME
	[ -n "$client_name" ] || return 1
	pane_exists "$pane" || return 1
	t switch-client -c "$client_name" -t "$pane" || return 1
	tmux_read_client "$client_pid" || return 1
	[ "$TMUX_CLIENT_CREATED" = "$client_created" ] && [ "$TMUX_CLIENT_PANE" = "$pane" ]
}

# 处理 pane-focus-in 事件并记录事件携带的 pane 与 client 信息。
cmd_record() {
	local pane=$1 client_pid=$2 client_created=$3
	[[ $pane =~ ^%[0-9]+$ ]] || return 0
	case "$client_pid" in
		''|*[!0-9]*) return 0 ;;
	esac
	[ -n "$client_created" ] || return 0
	tmux_read_client "$client_pid" || return 0
	[ "$TMUX_CLIENT_CREATED" = "$client_created" ] || return 0
	if ! load_history_limit; then
		notify_client "$TMUX_CLIENT_NAME" 'Unable to use @pane_nav_history_limit.'
		return 1
	fi
	if ! client_name_store "$client_pid" "$TMUX_CLIENT_NAME"; then
		notify_client "$TMUX_CLIENT_NAME" 'Unable to save the tmux client identity.'
		return 1
	fi
	# Keep the hook pane even if a later switch already changed the active pane.
	if ! history_record_pane "$client_pid" "$client_created" "$pane"; then
		notify_client "$TMUX_CLIENT_NAME" 'Unable to update pane history.'
		return 1
	fi
}

# 初始化新连接 client 的历史和 detach 清理所需的名称映射。
cmd_attached() {
	local client_pid=$1 client_created=$2
	[ -n "$client_created" ] || return 0
	tmux_read_client "$client_pid" || return 0
	[ "$TMUX_CLIENT_CREATED" = "$client_created" ] || return 0
	if ! load_history_limit; then
		notify_client "$TMUX_CLIENT_NAME" 'Unable to initialize pane history: invalid history limit.'
		return 1
	fi
	if ! client_name_store "$client_pid" "$TMUX_CLIENT_NAME"; then
		notify_client "$TMUX_CLIENT_NAME" 'Unable to save the tmux client identity.'
		return 1
	fi
	if ! history_load "$client_pid" "$client_created"; then
		[ "$HISTORY_LOAD_STATUS" != error ] || {
			notify_client "$TMUX_CLIENT_NAME" 'Unable to read pane history.'
			return 1
		}
		if [ "$HISTORY_LOAD_STATUS" = invalid ]; then
			notify_client "$TMUX_CLIENT_NAME" 'Pane history was invalid; starting a new history.'
		fi
		if ! history_reset "$client_pid" "$client_created" "$TMUX_CLIENT_PANE"; then
			notify_client "$TMUX_CLIENT_NAME" 'Unable to initialize pane history.'
			return 1
		fi
	fi
}

# 根据 detach hook 提供的 client 名称移除对应历史和映射。
cmd_detached() {
	local hook_client=$1 options option client_pid stored_name history active_names active_name
	[ -n "$hook_client" ] || return 0
	active_names=$(t list-clients -F '#{client_name}') || return 1
	while IFS= read -r active_name; do
		# A replacement client may already be connected with this name.
		[ "$active_name" = "$hook_client" ] && return 0
	done <<< "$active_names"
	options=$(t show-options -s -F '#{option_name}') || return 1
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
		t set-option -s -u -q "$history" || return 1
		t set-option -s -u -q "$option" || return 1
	done <<< "$options"
}

# 执行后退或前进，并处理游标、共享 pane 对齐和失效历史项。
cmd_navigate() {
	local direction=$1 label=$2 client_pid=$3 client_created=$4
	local client_name current pane old_cursor target_index
	if ! tmux_read_client "$client_pid"; then
		printf 'tmux-pane-nav: unable to identify client %s\n' "$client_pid" >&2
		return 1
	fi
	if [ -z "$client_created" ] || [ "$TMUX_CLIENT_CREATED" != "$client_created" ]; then
		notify_client "$TMUX_CLIENT_NAME" 'Pane history belongs to a different client; attach again before navigating.'
		return 1
	fi
	client_name=$TMUX_CLIENT_NAME
	current=$TMUX_CLIENT_PANE
	if ! load_history_limit; then
		notify_client "$client_name" 'Unable to use @pane_nav_history_limit.'
		return 1
	fi
	if ! client_name_store "$client_pid" "$client_name"; then
		notify_client "$client_name" 'Unable to save the tmux client identity.'
		return 1
	fi
	# Clients in one session can share the active pane; sync this client's history first.
	if ! history_record_pane "$client_pid" "$client_created" "$current" 1; then
		notify_client "$client_name" 'Unable to synchronize pane history.'
		return 1
	fi

	while :; do
		target_index=$((HISTORY_CURSOR + direction))
		if [ "$target_index" -lt 0 ] || [ "$target_index" -ge "${#HISTORY_PANES[@]}" ]; then
			notify_client "$client_name" "Pane history: no $label pane."
			return 0
		fi
		pane=${HISTORY_PANES[$target_index]}
		if ! pane_exists "$pane"; then
			history_remove_at "$target_index"
			if ! history_write "$client_pid" "$client_created"; then
				notify_client "$client_name" 'Unable to clean pane history.'
				return 1
			fi
			continue
		fi

		old_cursor=$HISTORY_CURSOR
		HISTORY_CURSOR=$target_index
		# Persist before switching so the resulting focus hook does not append a duplicate visit.
		if ! history_write "$client_pid" "$client_created"; then
			HISTORY_CURSOR=$old_cursor
			notify_client "$client_name" 'Unable to move the pane history cursor.'
			return 1
		fi
		if tmux_switch_client_to_pane "$client_pid" "$client_created" "$pane"; then
			return 0
		fi
		# The switch may fail for reasons other than a closed pane; restore the prior cursor.
		if ! tmux_read_client "$client_pid"; then
			HISTORY_CURSOR=$old_cursor
			history_write "$client_pid" "$client_created"
			printf 'tmux-pane-nav: client %s disconnected during pane history navigation\n' "$client_pid" >&2
			return 1
		fi
		HISTORY_CURSOR=$old_cursor
		if ! pane_exists "$pane"; then
			history_remove_at "$target_index"
			if ! history_write "$client_pid" "$client_created"; then
				notify_client "$client_name" 'Unable to clean pane history.'
				return 1
			fi
			continue
		fi
		if ! history_write "$client_pid" "$client_created"; then
			notify_client "$client_name" 'Unable to restore the pane history cursor.'
			return 1
		fi
		notify_client "$client_name" 'Unable to switch to the historical pane.'
		return 1
	done
}

# 清除指定 client 的历史，并以其当前 pane 重新初始化。
cmd_clear() {
	local client_pid=$1 client_created=$2 client_name pane
	if ! tmux_read_client "$client_pid"; then
		printf 'tmux-pane-nav: unable to identify client %s\n' "$client_pid" >&2
		return 1
	fi
	if [ -z "$client_created" ] || [ "$TMUX_CLIENT_CREATED" != "$client_created" ]; then
		notify_client "$TMUX_CLIENT_NAME" 'Pane history belongs to a different client; nothing was cleared.'
		return 1
	fi
	client_name=$TMUX_CLIENT_NAME
	pane=$TMUX_CLIENT_PANE
	if ! load_history_limit; then
		notify_client "$client_name" 'Unable to use @pane_nav_history_limit.'
		return 1
	fi
	if ! client_name_store "$client_pid" "$client_name"; then
		notify_client "$client_name" 'Unable to save the tmux client identity.'
		return 1
	fi
	if ! history_reset "$client_pid" "$client_created" "$pane"; then
		notify_client "$client_name" 'Unable to clear pane history.'
		return 1
	fi
	notify_client "$client_name" 'Pane history cleared.'
}

# 生成可注册到 tmux hook 的 handler 命令。
hook_command() {
	local action=$1 quoted_self
	quoted_self=$(shell_quote "$SELF")
	case "$action" in
		record) printf 'run-shell "%s record '\''#{pane_id}'\'' '\''#{client_pid}'\'' '\''#{client_created}'\''"' "$quoted_self" ;;
		attached) printf 'run-shell "%s attached '\''#{client_pid}'\'' '\''#{client_created}'\''"' "$quoted_self" ;;
		# q: quotes hook_client before run-shell passes it as a shell argument.
		detached) printf 'run-shell "%s detached #{q:hook_client}"' "$quoted_self" ;;
	esac
}

# 检查指定 hook 是否已注册本插件的对应 handler。
hook_has_action() {
	local event=$1 action=$2 line
	while IFS= read -r line; do
		case "$line" in
			*'pane-nav.sh'*"$action"*) return 0 ;;
		esac
	done <<< "$(t show-hooks -g "$event")"
	return 1
}

# 幂等地追加本插件所需 hooks，并保留其他 hook。
hooks_ensure() {
	local event action command
	for event in pane-focus-in client-attached client-detached; do
		case "$event" in
			pane-focus-in) action=record ;;
			client-attached) action=attached ;;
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
	for event in pane-focus-in client-attached client-detached; do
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
	forward=$(read_key_config @pane_nav_forward_key F) || return 1
	clear=$(read_key_config @pane_nav_clear_key M-h) || return 1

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
	local options option client_pid history name_option
	# Reconcile after setup to clean records left behind when a detach hook was missed.
	options=$(t show-options -s -F '#{option_name}') || return 1
	while IFS= read -r option; do
		case "$option" in
			"$HISTORY_PREFIX"*) client_pid=${option#"$HISTORY_PREFIX"} ;;
			"$CLIENT_NAME_PREFIX"*) client_pid=${option#"$CLIENT_NAME_PREFIX"} ;;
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
		t set-option -s -u -q "$history" || return 1
		t set-option -s -u -q "$name_option" || return 1
	done <<< "$options"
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
	load_history_limit || return 1
	hooks_ensure || return 1
	keys_install || return 1
	clients_initialize || return 1
	cleanup_orphaned_clients
}

# 输出 tmux 版本、配置、快捷键、hooks 和 focus-events 的诊断结果。
cmd_doctor() {
	local status=0 event action session sessions limit back forward clear
	if tmux_version_supported; then
		printf 'tmux version: supported (3.8+)\n'
	else
		printf 'tmux version: unsupported (requires 3.8 or newer)\n'
		status=1
	fi
	if load_history_limit; then
		printf 'history limit: %s\n' "$HISTORY_LIMIT"
	else
		printf 'history limit: invalid; set @pane_nav_history_limit to an integer from 1 to 10000\n'
		status=1
	fi
	back=$(read_key_config @pane_nav_back_key H) || return 1
	forward=$(read_key_config @pane_nav_forward_key F) || return 1
	clear=$(read_key_config @pane_nav_clear_key M-h) || return 1
	doctor_key_binding back "$back" back "$back" "$forward" "$clear" || status=1
	doctor_key_binding forward "$forward" forward "$back" "$forward" "$clear" || status=1
	doctor_key_binding clear "$clear" clear "$back" "$forward" "$clear" || status=1
	for event in pane-focus-in client-attached client-detached; do
		case "$event" in
			pane-focus-in) action=record ;;
			client-attached) action=attached ;;
			client-detached) action=detached ;;
		esac
		if hook_has_action "$event" "$action"; then
			printf '%s hook: installed\n' "$event"
		else
			printf '%s hook: missing (run setup)\n' "$event"
			status=1
		fi
	done
	sessions=$(t list-sessions -F '#{session_id}') || return 1
	while IFS= read -r session; do
		[ -n "$session" ] || continue
		limit=$(t show-options -q -v -t "$session" focus-events) || return 1
		if [ "$limit" = on ]; then
			printf 'focus-events for %s: on\n' "$session"
		else
			printf 'focus-events for %s: off (ordinary pane navigation will not be recorded)\n' "$session"
			status=1
		fi
	done <<< "$sessions"
	return "$status"
}

# 移除本插件的运行时 hooks、快捷键、历史记录和名称映射。
cmd_uninstall() {
	local options option suffix
	hooks_remove || return 1
	key_remove_own || return 1
	options=$(t show-options -s -F '#{option_name}') || return 1
	while IFS= read -r option; do
		case "$option" in
			"$HISTORY_PREFIX"*) suffix=${option#"$HISTORY_PREFIX"} ;;
			"$CLIENT_NAME_PREFIX"*) suffix=${option#"$CLIENT_NAME_PREFIX"} ;;
			*) continue ;;
		esac
		case "$suffix" in
			''|*[!0-9]*) continue ;;
		esac
		t set-option -s -u -q "$option" || return 1
	done <<< "$options"
	printf 'tmux-pane-nav: removed its hooks, keys, and history from the running tmux server\n'
}

case "${1:-}" in
	setup) cmd_setup ;;
	record) cmd_record "${2:-}" "${3:-}" "${4:-}" ;;
	attached) cmd_attached "${2:-}" "${3:-}" ;;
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
