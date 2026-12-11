#!/usr/bin/env bash

ROOT=$(CDPATH='' cd "$(dirname "$0")/.." && pwd)
PLUGIN=$ROOT/scripts/pane-nav.sh
# Keep the test isolated from the user's tmux server.
SOCKET="pane-nav-test-$$"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/pane-nav-test.XXXXXX")
CLIENT1=
CLIENT2=
PASS=0
FAIL=0

# 通过专用 socket 执行隔离的 tmux 命令。
T() {
	tmux -L "$SOCKET" "$@"
}

# 结束测试 server/client，并清理测试 FIFO 和临时文件。
cleanup() {
	T kill-server 2>/dev/null || :
	exec 3>&- 2>/dev/null || :
	exec 4>&- 2>/dev/null || :
	[ -z "$CLIENT1" ] || wait "$CLIENT1" 2>/dev/null || :
	[ -z "$CLIENT2" ] || wait "$CLIENT2" 2>/dev/null || :
	rm -f "$WORK/client1.input" "$WORK/client1.output" "$WORK/client2.input" "$WORK/client2.output"
	rmdir "$WORK" 2>/dev/null || :
}
trap cleanup EXIT

# 比较实际值与预期值，并累计通过或失败的检查数量。
chk() {
	local name=$1 actual=$2 expected=$3
	if [ "$actual" = "$expected" ]; then
		PASS=$((PASS + 1))
	else
		FAIL=$((FAIL + 1))
		printf 'FAIL %s: got [%s], want [%s]\n' "$name" "$actual" "$expected"
	fi
}

# 轮询直到连接的 client 数量达到预期。
wait_clients() {
	local expected=$1 count i
	for ((i = 0; i < 80; i++)); do
		count=$(T list-clients -F '#{client_pid}' 2>/dev/null | wc -l | tr -d ' ')
		[ "$count" = "$expected" ] && return 0
		sleep 0.05
	done
	return 1
}

# 返回连接到指定 session 的 client PID。
client_pid_for_session() {
	T list-clients -F '#{client_pid} #{client_session}' |
		awk -v session="$1" '$2 == session { print $1; exit }'
}

# 查询指定 PID 对应 client 的创建时间标识。
client_created_for_pid() {
	T list-clients -F '#{client_pid} #{client_created}' |
		awk -v pid="$1" '$1 == pid { print $2; exit }'
}

# 查询指定 PID 对应的 tmux client 名称。
client_name_for_pid() {
	T list-clients -F '#{client_pid} #{client_name}' |
		awk -v pid="$1" '$1 == pid { print $2; exit }'
}

# 读取指定 PID 的 pane-nav 历史 server-option。
history_for_pid() {
	T show-options -s -q -v "@pane_nav_history_$1"
}

# 读取指定 PID 的 client 名称映射。
client_name_option_for_pid() {
	T show-options -s -q -v "@pane_nav_client_name_$1"
}

# 轮询等待 client 历史更新到预期内容。
wait_history() {
	local pid=$1 expected=$2 actual i
	for ((i = 0; i < 80; i++)); do
		actual=$(history_for_pid "$pid")
		[ "$actual" = "$expected" ] && return 0
		sleep 0.05
	done
	return 1
}

# 查询指定 client 当前选中的 pane ID。
current_for_client() {
	T display-message -p -c "$1" '#{pane_id}'
}

# 通过 control mode 启动连接到指定 session 的测试 client。
start_client() {
	local slot=$1 session=$2
	# Control-mode clients provide multiple independent clients without needing a real terminal.
	mkfifo "$WORK/$slot.input"
	case "$slot" in
		client1)
			exec 3<> "$WORK/$slot.input"
			T -C attach-session -t "$session" < "$WORK/$slot.input" 3>&- > "$WORK/$slot.output" 2>&1 &
			LAST_CLIENT=$!
			;;
		client2)
			exec 4<> "$WORK/$slot.input"
			T -C attach-session -t "$session" < "$WORK/$slot.input" 4>&- > "$WORK/$slot.output" 2>&1 &
			LAST_CLIENT=$!
			;;
	esac
}

if ! tmux -V | awk '{ split($2, v, "."); exit !(v[1] > 3 || (v[1] == 3 && v[2] >= 8)) }'; then
	printf 'tmux 3.8 or newer is required for these tests\n' >&2
	exit 1
fi

T -f /dev/null new-session -d -s home -n a -x 120 -y 30 'sleep 900' || exit 1
T new-window -d -t home -n b 'sleep 900' || exit 1
T new-window -d -t home -n c 'sleep 900' || exit 1
T new-window -d -t home -n d 'sleep 900' || exit 1
T new-session -d -s other -n e -x 120 -y 30 'sleep 900' || exit 1
T new-window -d -t other -n f 'sleep 900' || exit 1
T set-option -g focus-events on
T bind-key -T prefix R display-message preserved-return
TMUX="$(T display-message -p '#{socket_path}'),0,0"
export TMUX

T run-shell "$ROOT/pane-nav.tmux" || exit 1
chk setup-installs-focus-hook "$(T show-hooks -g pane-focus-in | grep -F -c 'pane-nav.sh' || :)" 1
chk setup-binds-default-back "$(T list-keys -T prefix H 2>/dev/null | grep -F -c 'pane-nav.sh' || :)" 1
chk setup-binds-default-forward "$(T list-keys -T prefix J 2>/dev/null | grep -F -c 'pane-nav.sh' || :)" 1
chk setup-confirms-before-clear "$(T list-keys -T prefix C-t 2>/dev/null | grep -F -c 'confirm-before' || :)" 1
chk setup-preserves-return-key "$(T list-keys -T prefix R | grep -F -c preserved-return || :)" 1
"$PLUGIN" setup || exit 1
chk setup-is-idempotent "$(T show-hooks -g pane-focus-in | grep -F -c 'pane-nav.sh' || :)" 1

start_client client1 home
CLIENT1=$LAST_CLIENT
wait_clients 1 || {
	printf 'FAIL client-attach: control-mode client did not attach\n'
	exit 1
}
PID1=$(client_pid_for_session home)
CREATED1=$(client_created_for_pid "$PID1")
NAME1=$(client_name_for_pid "$PID1")
A=$(T list-panes -t home:a -F '#{pane_id}')
B=$(T list-panes -t home:b -F '#{pane_id}')
C=$(T list-panes -t home:c -F '#{pane_id}')
D=$(T list-panes -t home:d -F '#{pane_id}')
E=$(T list-panes -t other:e -F '#{pane_id}')
F=$(T list-panes -t other:f -F '#{pane_id}')
wait_history "$PID1" "$CREATED1|0|$A" || {
	printf 'FAIL client-attached: initial history was not created\n'
	exit 1
}
chk attach-stores-client-name "$(client_name_option_for_pid "$PID1")" "$NAME1"
# A mismatched creation timestamp simulates the OS reusing a client's PID.
OLD_CREATED=$((CREATED1 - 1))
T set-option -s "@pane_nav_history_$PID1" "$OLD_CREATED|0|$A"
"$PLUGIN" attached "$PID1" "$CREATED1"
chk pid-reuse-resets-history "$(history_for_pid "$PID1")" "$CREATED1|0|$A"

T switch-client -c "$NAME1" -t "$B"
T switch-client -c "$NAME1" -t "$C"
wait_history "$PID1" "$CREATED1|2|$A,$B,$C" || {
	printf 'FAIL rapid-focus-events-keep-order: history was not updated in pane order\n'
	exit 1
}
"$PLUGIN" back "$PID1" "$CREATED1"
chk back-switches-to-previous-pane "$(current_for_client "$NAME1")" "$B"
chk back-retains-forward-branch "$(history_for_pid "$PID1")" "$CREATED1|1|$A,$B,$C"
"$PLUGIN" back "$PID1" "$CREATED1"
chk back-reaches-oldest-pane "$(current_for_client "$NAME1")" "$A"
"$PLUGIN" forward "$PID1" "$CREATED1"
chk forward-replays-history "$(current_for_client "$NAME1")" "$B"
"$PLUGIN" forward "$PID1" "$CREATED1"
chk forward-reaches-newest-pane "$(current_for_client "$NAME1")" "$C"

"$PLUGIN" back "$PID1" "$CREATED1"
T switch-client -c "$NAME1" -t "$D"
wait_history "$PID1" "$CREATED1|2|$A,$B,$D" || {
	printf 'FAIL branch-truncates-forward-history: unexpected history\n'
	exit 1
}
T switch-client -c "$NAME1" -t "$B"
T switch-client -c "$NAME1" -t "$D"
wait_history "$PID1" "$CREATED1|4|$A,$B,$D,$B,$D" || {
	printf 'FAIL manual-old-pane-creates-new-visit: unexpected history\n'
	exit 1
}

"$PLUGIN" back "$PID1" "$CREATED1"
T kill-pane -t "$D"
"$PLUGIN" forward "$PID1" "$CREATED1"
chk closed-pane-is-removed-from-history "$(history_for_pid "$PID1")" "$CREATED1|3|$A,$B,$D,$B"

T switch-client -c "$NAME1" -t "$E"
wait_history "$PID1" "$CREATED1|4|$A,$B,$D,$B,$E" || {
	printf 'FAIL cross-session-switch: target was not recorded\n'
	exit 1
}
chk cross-session-switch-selects-target "$(current_for_client "$NAME1")" "$E"
"$PLUGIN" back "$PID1" "$CREATED1"
chk cross-session-history-returns-to-origin "$(current_for_client "$NAME1")" "$B"

start_client client2 other
CLIENT2=$LAST_CLIENT
wait_clients 2 || {
	printf 'FAIL second-client-attach: control-mode client did not attach\n'
	exit 1
}
PID2=$(client_pid_for_session other)
CREATED2=$(client_created_for_pid "$PID2")
NAME2=$(client_name_for_pid "$PID2")
wait_history "$PID2" "$CREATED2|0|$E" || {
	printf 'FAIL second-client-initial-history: history was not isolated\n'
	exit 1
}
T switch-client -c "$NAME2" -t "$F"
wait_history "$PID2" "$CREATED2|1|$E,$F" || {
	printf 'FAIL second-client-history: history was not updated\n'
	exit 1
}
chk client-histories-are-isolated "$(history_for_pid "$PID1")" "$CREATED1|3|$A,$B,$D,$B,$E"
# Suppress the hook so H must reconcile the second client's shared active pane itself.
T set-hook -gu pane-focus-in
T switch-client -c "$NAME2" -t "$B"
chk same-session-client-switch "$(current_for_client "$NAME2")" "$B"
chk shared-pane-switch-does-not-record-without-hook \
	"$(history_for_pid "$PID2")" "$CREATED2|1|$E,$F"
T switch-client -c "$NAME1" -t "$A"
chk same-session-client-sees-shared-pane "$(current_for_client "$NAME2")" "$A"
chk shared-pane-focus-is-not-in-second-history \
	"$(history_for_pid "$PID2")" "$CREATED2|1|$E,$F"
"$PLUGIN" setup || exit 1
"$PLUGIN" back "$PID2" "$CREATED2"
chk navigation-aligns-shared-pane-before-back "$(current_for_client "$NAME2")" "$F"
chk navigation-records-shared-pane-alignment "$(history_for_pid "$PID2")" "$CREATED2|1|$E,$F,$A"
T switch-client -c "$NAME1" -t "$B"
# Inject keys at tmux's client layer; this cannot verify physical terminal key delivery.
T send-keys -K -c "$NAME1" C-b C-t &
CLEAR_PROMPT=$!
sleep 0.05
T send-keys -K -c "$NAME1" y
wait "$CLEAR_PROMPT"
wait_history "$PID1" "$CREATED1|0|$B" || {
	printf 'FAIL clear-confirmation: confirmed clear did not reset history\n'
	exit 1
}
chk clear-resets-current-client "$(history_for_pid "$PID1")" "$CREATED1|0|$B"
chk clear-keeps-second-client-history "$(history_for_pid "$PID2")" "$CREATED2|1|$E,$F,$A"
T switch-client -c "$NAME1" -t "$E"
wait_history "$PID1" "$CREATED1|1|$B,$E" || {
	printf 'FAIL clear-cancel-setup: new visit was not recorded\n'
	exit 1
}
T send-keys -K -c "$NAME1" C-b C-t &
CLEAR_PROMPT=$!
sleep 0.05
T send-keys -K -c "$NAME1" n
wait "$CLEAR_PROMPT"
sleep 0.05
chk clear-cancellation-preserves-history "$(history_for_pid "$PID1")" "$CREATED1|1|$B,$E"

T detach-client -t "$NAME2"
wait_history "$PID2" '' || {
	printf 'FAIL client-detached-hook: history was not removed\n'
	exit 1
}
chk detach-cleans-client-name-map "$(client_name_option_for_pid "$PID2")" ''
exec 4>&-

doctor_output=$("$PLUGIN" doctor 2>&1)
chk doctor-uses-default-history-limit "$(printf '%s\n' "$doctor_output" | grep -F -c 'history limit: 100')" 1
chk doctor-reports-installed-back-key "$(printf '%s\n' "$doctor_output" | grep -F -c 'back key: H (installed)')" 1
chk doctor-reports-installed-forward-key "$(printf '%s\n' "$doctor_output" | grep -F -c 'forward key: J (installed)')" 1
chk doctor-reports-installed-clear-key "$(printf '%s\n' "$doctor_output" | grep -F -c 'clear key: C-t (installed)')" 1
doctor_status=0
"$PLUGIN" doctor >/dev/null || doctor_status=$?
chk doctor-accepts-enabled-focus-events "$doctor_status" 0

T set-option -g @pane_nav_history_limit 2
"$PLUGIN" record "$A" "$PID1" "$CREATED1"
"$PLUGIN" record "$C" "$PID1" "$CREATED1"
"$PLUGIN" record "$D" "$PID1" "$CREATED1"
chk configurable-history-limit-trims-oldest "$(history_for_pid "$PID1")" "$CREATED1|1|$C,$D"
T set-option -g @pane_nav_history_limit 1
"$PLUGIN" attached "$PID1" "$CREATED1"
chk reducing-history-limit-trims-existing-records "$(history_for_pid "$PID1")" "$CREATED1|0|$D"
T set-option -g @pane_nav_history_limit 2
T set-option -g @pane_nav_history_limit invalid
doctor_status=0
"$PLUGIN" doctor >/dev/null || doctor_status=$?
chk doctor-reports-invalid-history-limit "$doctor_status" 1
T set-option -gu @pane_nav_history_limit

T set-option -g focus-events off
doctor_status=0
"$PLUGIN" doctor >/dev/null || doctor_status=$?
chk doctor-reports-disabled-focus-events "$doctor_status" 1
T set-option -g focus-events on

T set-option -g @pane_nav_forward_key H
T set-option -g @pane_nav_clear_key off
"$PLUGIN" setup
chk duplicate-configured-keys-are-not-installed \
	"$(T list-keys -T prefix H 2>/dev/null | grep -F -c 'pane-nav.sh' || :)" 0
doctor_output=$("$PLUGIN" doctor 2>&1 || :)
chk doctor-reports-duplicate-key "$(printf '%s\n' "$doctor_output" | grep -F -c 'back key: H (duplicate configuration)')" 1
T set-option -gu @pane_nav_forward_key
T set-option -gu @pane_nav_clear_key
"$PLUGIN" setup

T bind-key -T prefix H display-message user-binding
"$PLUGIN" setup
chk key-conflict-is-preserved \
	"$(T list-keys -T prefix H 2>/dev/null | grep -F -c user-binding || :)" 1
chk conflict-does-not-claim-user-binding \
	"$(T list-keys -T prefix H 2>/dev/null | grep -F -c 'pane-nav.sh' || :)" 0
doctor_output=$("$PLUGIN" doctor 2>&1 || :)
chk doctor-reports-user-key-conflict "$(printf '%s\n' "$doctor_output" | grep -F -c 'back key: H (conflict: already bound)')" 1

"$PLUGIN" uninstall
chk uninstall-removes-hooks "$(T show-hooks -g pane-focus-in | grep -F -c 'pane-nav.sh' || :)" 0
chk uninstall-preserves-user-key \
	"$(T list-keys -T prefix H 2>/dev/null | grep -F -c user-binding || :)" 1
chk uninstall-preserves-agent-return-key \
	"$(T list-keys -T prefix R | grep -F -c preserved-return || :)" 1
chk uninstall-clears-history "$(history_for_pid "$PID1")" ''
chk uninstall-clears-client-name-map "$(client_name_option_for_pid "$PID1")" ''

printf 'pass=%s fail=%s\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
