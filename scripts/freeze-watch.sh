#!/bin/bash
# VRonMac freeze watcher. Started by the launcher for each session.
#
# Watches the bridge log. When a connected game stops delivering frames for two
# consecutive 5 s stats windows (after it had been delivering), it captures:
#   - `sample` stacks of the game, render server, wineserver and bridge processes
#   - process list, memory pressure and top snapshots
#   - the runtime log, the watchdog stall report, the latest VRChat log and the
#     compatibility-tool log
# into <session>/Freeze-<time>/, and writes <session>/freeze-detected so the
# launcher can tell the user. Captures once per freeze; re-arms when frames resume.
#
# Usage: freeze-watch.sh <session-directory> <game-prefix> [poll-seconds]
set -u

SESSION=${1:?session directory}
PREFIX=${2:?game prefix}
POLL=${3:-2}
LOG="$SESSION/bridge.log"
SUPPORT="$HOME/Library/Application Support"
PARENT=$PPID

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }

stats_count() { local n; n=$(grep -ac '^\[bridge\] host' "$LOG" 2>/dev/null); echo "${n:-0}"; }
connect_count() { local n; n=$(grep -ac '^\[bridge\] guest connected' "$LOG" 2>/dev/null); echo "${n:-0}"; }
last_stats() { tail -c 65536 "$LOG" 2>/dev/null | grep -a '^\[bridge\] host' | tail -1; }

copy_tail() { # copy_tail <source> <destination> [max-bytes]
	local src=$1 dst=$2 max=${3:-4194304}
	[ -f "$src" ] || return 0
	tail -c "$max" "$src" > "$dst" 2>/dev/null || true
}

capture() {
	local dir="$SESSION/Freeze-$(date '+%Y%m%d-%H%M%S')"
	mkdir -p "$dir" || return
	log "freeze detected; capturing to $dir"
	printf '%s capturing\n' "$(basename "$dir")" > "$SESSION/freeze-detected"
	{
		echo "Freeze detected $(date)"
		echo "Last bridge stats: $(last_stats)"
	} > "$dir/summary.txt"

	ps -axo pid,ppid,%cpu,%mem,rss,state,etime,command > "$dir/ps.txt" 2>&1 || true
	vm_stat > "$dir/vm_stat.txt" 2>&1 || true
	memory_pressure -Q > "$dir/memory_pressure.txt" 2>&1 || true
	top -l 1 -o cpu -n 25 -stats pid,command,cpu,mem,state,threads > "$dir/top.txt" 2>&1 || true

	local pids="" pattern
	for pattern in 'VRChat\.exe' 'virgl_(render|test)_server' 'wineserver' 'vrconmac-bridge'; do
		pids="$pids $(pgrep -f "$pattern" 2>/dev/null | head -4 | tr '\n' ' ')"
	done
	local count=0 pid
	for pid in $pids; do
		[ "$pid" = "$$" ] && continue
		count=$((count + 1))
		[ $count -gt 10 ] && break
		ps -o pid=,command= -p "$pid" >> "$dir/sampled-processes.txt" 2>/dev/null
		sample "$pid" 3 -mayDie -file "$dir/sample-$pid.txt" > /dev/null 2>&1 &
	done
	wait

	# The runtime's full all-threads snapshot lands 12 s into the stall; give it time.
	sleep "${FREEZE_WATCH_SETTLE:-6}"

	local prefix
	for prefix in "$PREFIX" "$SUPPORT/VRonMac/Media/v1/home/prefix"; do
		[ -d "$prefix/drive_c" ] || continue
		local tag
		tag=$(printf '%s' "$prefix" | cksum | cut -d' ' -f1)
		copy_tail "$prefix/drive_c/vrconmac/vrconmac_xr.log" "$dir/vrconmac_xr-$tag.log"
		copy_tail "$prefix/drive_c/vrconmac/vrconmac_watchdog.log" "$dir/vrconmac_watchdog-$tag.log"
		local game
		game=$(ls -t "$prefix"/drive_c/users/*/AppData/LocalLow/VRChat/VRChat/output_log_*.txt 2>/dev/null | head -1)
		[ -n "$game" ] && copy_tail "$game" "$dir/vrchat-$tag-$(basename "$game")"
	done
	copy_tail "$SUPPORT/Steam/steamapps/compatdata/438100/vrconmac-lkd.log" "$dir/vrconmac-lkd.log"
	copy_tail "$LOG" "$dir/bridge.log"
	echo "Capture finished $(date)" >> "$dir/summary.txt"
	printf '%s saved\n' "$(basename "$dir")" > "$SESSION/freeze-detected"
	log "capture finished"
}

log "watching $LOG"
seen_frames=0
zero_windows=0
captured=0
last_seen_stats=$(stats_count)
connections=$(connect_count)

# Follow the newest bridge log: Apply Now / Reconnect Headset restart the bridge into bridge-*.log.
newest_log() { ls -t "$SESSION"/bridge*.log 2>/dev/null | head -1; }

while kill -0 "$PARENT" 2>/dev/null; do
	sleep "$POLL"
	current=$(newest_log)
	if [ -n "$current" ] && [ "$current" != "$LOG" ]; then
		LOG=$current
		log "bridge restarted; now watching $LOG"
		seen_frames=0; zero_windows=0; captured=0
		last_seen_stats=$(stats_count)
		connections=$(connect_count)
		continue
	fi
	[ -f "$LOG" ] || continue

	now_connections=$(connect_count)
	if [ "$now_connections" != "$connections" ]; then
		connections=$now_connections
		seen_frames=0; zero_windows=0; captured=0
		log "guest (re)connected; re-armed"
	fi

	now_stats=$(stats_count)
	[ "$now_stats" = "$last_seen_stats" ] && continue
	last_seen_stats=$now_stats

	line=$(last_stats)
	case "$line" in
	*"guest running"*) ;;
	*) zero_windows=0; continue ;;
	esac
	fps=$(printf '%s' "$line" | sed -E 's/.*guest running, ([0-9.]+) fps received.*/\1/')
	if awk -v f="$fps" 'BEGIN { exit !(f + 0 > 0) }'; then
		if [ $captured -eq 1 ]; then log "frames resumed"; fi
		seen_frames=1; zero_windows=0; captured=0
	elif [ $seen_frames -eq 1 ]; then
		zero_windows=$((zero_windows + 1))
		if [ $zero_windows -ge 2 ] && [ $captured -eq 0 ]; then
			captured=1
			capture
		fi
	fi
done
log "launcher exited; stopping"
