#!/bin/sh
# Starts Claude Code with the hub as an MCP server in push mode, for the live check in
# docs/hub-push-check.md. Run it yourself, in a pane of your own: Claude shows the
# development-channels dialog, and only you may accept it.
#
#   HUB_SOCKET=/path/to/hub.sock script/hub-push-check.sh [--dry-run] [NAME]
#
# NAME is the hub name the session attaches as (default push-check). The socket is
# $HUB_SOCKET, else $HUB_HOME/hub.sock. The client is $HUB (default bin/hub here).
# Claude starts in $PUSH_CHECK_DIR (default var/agent-sandbox in this checkout).
#
# The session is your normal Claude Code, with your own settings, MCP servers, hooks and
# permission mode, plus one MCP server `hub` from a temporary --mcp-config file (0600,
# removed when Claude exits) and development channels for it. It refuses if your user
# config (~/.claude.json) or a .mcp.json already has a server named `hub`, since the
# two would clash. The script writes no Claude settings.
#
# --dry-run checks everything, prints the configuration and the command line, and stops
# before starting Claude.
set -eu

root="$(cd "$(dirname "$0")/.." && pwd -P)"
dry=0
if [ "${1:-}" = "--dry-run" ]; then dry=1; shift; fi
if [ $# -gt 1 ]; then echo "usage: $0 [--dry-run] [NAME]" >&2; exit 2; fi

name="${1:-push-check}"
hub="${HUB:-$root/bin/hub}"
dir="${PUSH_CHECK_DIR:-$root/var/agent-sandbox}"

if [ -n "${HUB_SOCKET:-}" ]; then
  socket="$HUB_SOCKET"
elif [ -n "${HUB_HOME:-}" ]; then
  socket="$HUB_HOME/hub.sock"
else
  echo "push-check: set HUB_SOCKET (or HUB_HOME) to the hub you test against" >&2
  exit 2
fi

fail() { echo "push-check: $*" >&2; exit 1; }

case "$name" in
  *[!A-Za-z0-9_.-]*|"") fail "the name may use only letters, digits, '.', '_' and '-'" ;;
esac
for v in "$hub" "$socket"; do
  case "$v" in *'"'*|*'\'*) fail "a path with a double quote or a backslash cannot go into the configuration: $v" ;; esac
done
[ -x "$hub" ] || fail "no hub client at $hub (set HUB)"
[ -S "$socket" ] || fail "no hub socket at $socket; is the hub running?"
[ -d "$dir" ] || fail "no directory $dir (set PUSH_CHECK_DIR)"
command -v claude >/dev/null 2>&1 || fail "claude is not on PATH"

# The name must not be in use by a live session: two attaches under one name would fight.
# `agents` prints JSON, one {…} per endpoint.
agents="$(HUB_SOCKET="$socket" "$hub" agents 2>/dev/null)" || fail "the hub at $socket did not answer agents"
if printf '%s' "$agents" | tr '{' '\n' | grep -F "\"name\":\"$name\"," | grep -qF '"online":true'; then
  fail "$name is online already; pick another name"
fi

# A server named hub in your own config would clash with this one. User scope and .mcp.json
# files are checked here; a "local" scope entry (claude mcp add -s local) is not, so check
# that with `claude mcp get hub` yourself if you use that scope.
for f in "$HOME/.claude.json" "$root/.mcp.json" "$dir/.mcp.json"; do
  if [ -f "$f" ] && plutil -extract mcpServers.hub raw -o - "$f" >/dev/null 2>&1; then
    fail "$f already has an MCP server named hub; remove or rename it for this check"
  fi
done

cfg="$(mktemp "${TMPDIR:-/tmp}/hub-push-check.XXXXXX")"
trap 'rm -f "$cfg"' EXIT
trap 'exit 130' INT TERM HUP
cat > "$cfg" <<EOF
{"mcpServers": {"hub": {
  "command": "$hub",
  "args": ["mcp", "--as", "$name", "--harness", "claude", "--push"],
  "env": {"HUB_SOCKET": "$socket"}
}}}
EOF

set -- --mcp-config "$cfg" --dangerously-load-development-channels server:hub

echo "push-check: $name on $socket, in $dir"
if [ "$dry" = 1 ]; then
  cat "$cfg"
  echo "cd $dir && claude $*"
  echo "(the dry run removes that file again on exit)"
  exit 0
fi

cd "$dir"
status=0
claude "$@" || status=$?
exit "$status"
