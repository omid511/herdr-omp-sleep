#!/bin/bash
# Install the omp pane sleep scripts, extensions, startup hook and user timer.
set -euo pipefail

SRC=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PREFIX="${PREFIX:-$HOME/.local/bin}"
AGENT_DIR="${PI_CODING_AGENT_DIR:-$HOME/.omp/agent}"
EXT_DIR="$AGENT_DIR/extensions"
STATE_DIR="$HOME/.local/state"
LABEL="com.$(id -un).omp-reap-idle"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"
IDLE_MIN=15
DO_TEMPLATES=0
DO_UNINSTALL=0

SCRIPTS=(omp-pane omp-frozen omp-render omp-hist omp-reap-idle)
EXTENSIONS=(draft-keeper.ts full-hist.ts sleep-state.ts)

# The launchd timer cannot cover a herdr restart. Its interval runs from load,
# so after a reboot the first sweep lands up to 15 minutes after herdr has
# already restored every pane as a bare shell — measured at 22 minutes on
# 2026-09-03, long after the human went looking for their sessions. A plugin
# `[[startup]]` hook fires exactly once "after Herdr restores the session and
# its API socket is ready" (herdr 0.7.5+), and again when a new server takes
# over during live handoff, which is the other case that strands panes.
PLUGIN_ID="omp-sleep"
PLUGIN_DIR="$STATE_DIR/omp-sleep-herdr-plugin"

die() {
	printf 'error: %s\n' "$1" >&2
	exit 1
}

usage() {
	cat <<'EOF'
Usage: ./install.sh [options]

  --prefix DIR       where the scripts go (default: ~/.local/bin)
  --idle-min N       minutes idle before a pane sleeps (default: 15)
  --herdr-templates  point existing herdr pane templates at omp-pane
  --uninstall        remove installed files and stop the timer; keep frozen state
  -h, --help
EOF
}

while [ $# -gt 0 ]; do
	case $1 in
	--prefix)
		PREFIX=${2:?--prefix needs a directory}
		shift 2
		;;
	--idle-min)
		IDLE_MIN=${2:?--idle-min needs a number}
		shift 2
		;;
	--herdr-templates)
		DO_TEMPLATES=1
		shift
		;;
	--uninstall)
		DO_UNINSTALL=1
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	*) die "unknown option: $1 (see --help)" ;;
	esac
done

case $IDLE_MIN in
'' | *[!0-9]*) die "--idle-min must be a whole number of minutes, got: $IDLE_MIN" ;;
esac
while [[ $IDLE_MIN == 0?* ]]; do IDLE_MIN=${IDLE_MIN#0}; done

platform=$(uname -s)
case $platform in
Darwin) plugin_platform=macos ;;
Linux)
	plugin_platform=linux
	unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
	unit_dropin=90-herdr-omp-sleep.conf
	unit=omp-reap-idle
	unit_marker='# Managed by herdr-omp-sleep install.sh'
	command -v systemctl >/dev/null || die "Linux requires systemd user services"
	systemctl --user show-environment >/dev/null || die "no reachable systemd user manager; run as your logged-in user"
	;;
*) die "unsupported OS: $platform (expected Linux or macOS)" ;;
esac

edit_in_place() {
	if [ "$platform" = Darwin ]; then
		sed -i '' -E "$@"
	else
		sed -i -E "$@"
	fi
}

managed_unit_file() {
	[ ! -L "$1" ] && [ -f "$1" ] && grep -Fxq "$unit_marker" "$1"
}

unit_install_path() {
	local file="$unit_dir/$unit.$1"
	if [ ! -L "$file" ] && { [ ! -e "$file" ] || managed_unit_file "$file"; }; then
		printf '%s\n' "$file"
	else
		mkdir -p "$file.d"
		file="$file.d/$unit_dropin"
		if [ -e "$file" ] || [ -L "$file" ]; then
			managed_unit_file "$file" || die "refusing to replace unmanaged drop-in: $file"
		fi
		printf '%s\n' "$file"
	fi
}

quoted_value() {
	local value=$1
	[[ $value != *[$'\001'-$'\037'$'\177']* ]] || die "control characters are not supported in installation paths"
	value=${value//\\/\\\\}
	value=${value//\"/\\\"}
	printf '"%s"' "$value"
}

if [ "$DO_UNINSTALL" = 1 ]; then
	if [ "$platform" = Darwin ]; then
		launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
		rm -f "$PLIST"
		printf 'removed  %s\n' "$PLIST"
	else
		if managed_unit_file "$unit_dir/$unit.timer" ||
			managed_unit_file "$unit_dir/$unit.timer.d/$unit_dropin"; then
			systemctl --user disable --now "$unit.timer"
			case $(systemctl --user show --property=ActiveState --value "$unit.service") in
			inactive | failed) ;;
			*) die "the reaper may still be running; wait for it to finish and retry uninstall" ;;
			esac
		fi
		for kind in timer service; do
			file="$unit_dir/$unit.$kind"
			for candidate in "$file" "$file.d/$unit_dropin"; do
				if managed_unit_file "$candidate"; then
					rm -f "$candidate"
					printf 'removed  %s\n' "$candidate"
				fi
			done
		done
		systemctl --user daemon-reload
	fi
	herdr plugin unlink "$PLUGIN_ID" >/dev/null 2>&1 || true
	rm -rf "$PLUGIN_DIR"
	printf 'removed  %s (herdr plugin %s)\n' "$PLUGIN_DIR" "$PLUGIN_ID"
	for s in "${SCRIPTS[@]}"; do
		rm -f "$PREFIX/$s"
		printf 'removed  %s\n' "$PREFIX/$s"
	done
	for e in "${EXTENSIONS[@]}"; do
		rm -f "$EXT_DIR/$e"
		printf 'removed  %s\n' "$EXT_DIR/$e"
	done
	printf 'kept     %s (session hints, baked frames, unsent drafts)\n' "$AGENT_DIR/frozen"
	printf '\nPanes parked right now keep their frozen view until you press ENTER.\n'
	exit 0
fi

missing=()
for c in herdr omp jq less nc; do
	command -v "$c" >/dev/null 2>&1 || missing+=("$c")
done
[ ${#missing[@]} -eq 0 ] || die "missing on PATH: ${missing[*]}"

mkdir -p "$PREFIX"
PREFIX=$(cd -- "$PREFIX" && pwd -P)
reaper_path="$PREFIX:$(dirname "$(command -v herdr)"):$(dirname "$(command -v omp)"):$(dirname "$(command -v jq)"):$PATH:/usr/bin:/bin"
hook_path=$(quoted_value "$reaper_path")
hook_agent=$(quoted_value "$AGENT_DIR")
hook_reaper=$(quoted_value "$PREFIX/omp-reap-idle")
hook_log=
if [ "$platform" = Darwin ]; then
	hook_log='exec >>"$HOME/.local/state/omp-sleep-hook.log" 2>&1; '
fi
hook_command=$(quoted_value "${hook_log}"'export PATH="$1" PI_CODING_AGENT_DIR="$2" IDLE_MIN="$3"; echo "=== $(date +%FT%T) startup hook ==="; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do herdr pane list >/dev/null 2>&1 && break; sleep 1; done; echo "api ready after ${i}s"; exec "$4"')
if [ "$platform" = Linux ]; then
	mkdir -p "$unit_dir"
	service_file=$(unit_install_path service)
	timer_file=$(unit_install_path timer)
fi

mkdir -p "$EXT_DIR" "$STATE_DIR" "$AGENT_DIR/frozen"

for s in "${SCRIPTS[@]}"; do
	install -m 755 "$SRC/bin/$s" "$PREFIX/$s"
	printf 'installed  %s\n' "$PREFIX/$s"
done

for e in "${EXTENSIONS[@]}"; do
	install -m 644 "$SRC/extensions/$e" "$EXT_DIR/$e"
	printf 'installed  %s\n' "$EXT_DIR/$e"
done

# Manual, scheduled and startup runs use the same idle threshold.
if [ "$IDLE_MIN" != 15 ]; then
	edit_in_place "s/^IDLE_MIN=\\\$\{IDLE_MIN:-[0-9]+\}$/IDLE_MIN=\${IDLE_MIN:-$IDLE_MIN}/" \
		"$PREFIX/omp-reap-idle"
	printf 'aligned    %s default to IDLE_MIN=%s\n' "$PREFIX/omp-reap-idle" "$IDLE_MIN"
fi

if [ "$platform" = Darwin ]; then
mkdir -p "$(dirname "$PLIST")"
cat >"$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>

	<key>ProgramArguments</key>
	<array>
		<string>$PREFIX/omp-reap-idle</string>
	</array>

	<key>EnvironmentVariables</key>
	<dict>
		<key>IDLE_MIN</key>
		<string>$IDLE_MIN</string>
		<key>PI_CODING_AGENT_DIR</key>
		<string>$AGENT_DIR</string>
		<key>PATH</key>
		<string>$reaper_path</string>
	</dict>

	<key>StartInterval</key>
	<integer>900</integer>

	<key>RunAtLoad</key>
	<false/>

	<key>StandardErrorPath</key>
	<string>$STATE_DIR/omp-reap.err</string>
</dict>
</plist>
EOF
printf 'installed  %s\n' "$PLIST"

launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
launchctl bootstrap "$DOMAIN" "$PLIST"
printf 'loaded     %s (every 900s, IDLE_MIN=%s)\n' "$LABEL" "$IDLE_MIN"
else
	# Quote systemd specifiers and disable ExecStart's environment substitution.
	service_path=$(quoted_value "PATH=${reaper_path//%/%%}")
	service_agent=$(quoted_value "PI_CODING_AGENT_DIR=${AGENT_DIR//%/%%}")
	service_reaper=$(quoted_value ":${PREFIX//%/%%}/omp-reap-idle")
	cat >"$service_file" <<EOF
$unit_marker
[Unit]
Description=Sleep idle OMP panes in Herdr

[Service]
Type=oneshot
Environment=IDLE_MIN=$IDLE_MIN
Environment=$service_path
Environment=$service_agent
ExecStart=
ExecStart=$service_reaper
StandardOutput=journal
StandardError=journal
EOF
	cat >"$timer_file" <<EOF
$unit_marker
[Unit]
Description=Check for idle OMP panes every minute

[Timer]
OnStartupSec=
OnStartupSec=1min
OnUnitActiveSec=1min
AccuracySec=1s
Unit=$unit.service

[Install]
WantedBy=timers.target
EOF
	printf 'installed  %s and %s\n' "$service_file" "$timer_file"
	systemctl --user daemon-reload
	systemctl --user add-wants timers.target "$unit.timer"
	systemctl --user restart "$unit.timer"
	printf 'loaded     %s.timer (every 60s, IDLE_MIN=%s)\n' "$unit" "$IDLE_MIN"
fi

# Absolute path, not a bare name: the hook inherits whatever PATH the herdr
# server was started with, and a server launched from anywhere but an
# interactive shell would not have $PREFIX on it.
#
# Give it an explicit PATH and its own log. On 2026-09-14 this hook exited 1
# within 0.7s of server start with both streams empty in herdr's plugin log,
# so there was nothing to diagnose and 48 panes stayed bare shells. The cause
# is PATH: the hook inherits the server's, and a login shell does not repair
# it either, because this machine's PATH is set in zsh dotfiles that `bash -l`
# never reads - so `herdr` itself is not resolvable and every query fails.
# The short wait is for the API socket, since the hook fires as the server is
# still coming up.
mkdir -p "$PLUGIN_DIR"
cat >"$PLUGIN_DIR/herdr-plugin.toml" <<EOF
id = "$PLUGIN_ID"
name = "omp sleep revival"
version = "0.1.0"
min_herdr_version = "0.7.5"
description = "Restore parked omp panes to their frozen view after a herdr restart or handoff."
platforms = ["$plugin_platform"]

[[startup]]
command = ["/bin/bash", "-c", $hook_command, "omp-sleep-startup", $hook_path, $hook_agent, "$IDLE_MIN", $hook_reaper]
EOF
printf 'installed  %s\n' "$PLUGIN_DIR/herdr-plugin.toml"

if herdr plugin link "$PLUGIN_DIR" >/dev/null 2>&1; then
	printf 'linked     herdr plugin %s (revives parked panes on herdr start)\n' "$PLUGIN_ID"
else
	printf 'warning    could not link herdr plugin %s; run: herdr plugin link %s\n' \
		"$PLUGIN_ID" "$PLUGIN_DIR" >&2
fi

if [ "$DO_TEMPLATES" = 1 ]; then
	tpl_dir="${HERDR_CONFIG_DIR:-$HOME/.config/herdr}/plugins/config"
	if [ ! -d "$tpl_dir" ]; then
		printf 'skipped    no herdr plugin config at %s\n' "$tpl_dir"
	else
		stamp=$(date +%Y%m%d%H%M%S)
		n=0
		while IFS= read -r f; do
			cp "$f" "$f.bak.$stamp"
			edit_in_place 's/^([[:space:]]*command[[:space:]]*=[[:space:]]*)"omp"[[:space:]]*$/\1"omp-pane"/' "$f"
			printf 'rewrote    %s (backup: %s)\n' "$f" "$(basename "$f").bak.$stamp"
			n=$((n + 1))
		done < <(grep -rlE '^[[:space:]]*command[[:space:]]*=[[:space:]]*"omp"[[:space:]]*$' \
			--include='*.toml' "$tpl_dir" 2>/dev/null |
			grep -v '\.bak\.' || true)
		printf 'rewrote    %s herdr template(s)\n' "$n"
	fi
fi

case ":$PATH:" in
*":$PREFIX:"*) ;;
*) printf '\nwarning: %s is not on your PATH — herdr will not find omp-pane\n' "$PREFIX" ;;
esac

cat <<EOF

Done. New OMP processes load sleep-state.ts. Existing processes without its
snapshot stay awake; cursorless old parked panes are not revived to a guessed branch.
Preserve/select the intended branch before restarting an old shared-file session.

Verify — what would sleep right now, without touching anything:
  DRY_RUN=1 IDLE_MIN=0 $PREFIX/omp-reap-idle
What it has actually done:
  tail $STATE_DIR/omp-reap.log
The schedule itself:
EOF
if [ "$platform" = Darwin ]; then
	cat <<EOF
  launchctl print $DOMAIN/$LABEL | grep -E 'state|runs'
EOF
else
	cat <<EOF
  systemctl --user list-timers $unit.timer
Service output and errors:
  journalctl --user -u $unit.service
EOF
fi
