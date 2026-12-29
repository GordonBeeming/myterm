#!/usr/bin/env bash
# Runs a development MyTerm server in the foreground with its relay listener on, so a Companion can
# reach it while the Mac app is closed. No app or installer starts a server this way.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
development_identifier='com.gordonbeeming.myterm.dev.local-terminal'

if [[ "$#" -lt 2 || "$#" -gt 3 ]]; then
  cat >&2 <<USAGE
usage: $0 <socket-path> <relay-state-directory> [myterm-server]

The state directory is the server's enrollment folder, already enrolled with relay access.
The server is a signed development build. By default it is the one that
script/build_and_run.sh --local-rust-workspaces --bundle leaves in dist.

The socket is named terminal.sock, in a folder of its own. To turn conversations on, create an
empty file named conversations.enabled in that folder. Conversations and saved panes are kept in
the state directory, in "restore".
USAGE
  exit 2
fi

fail() {
  echo "$1" >&2
  exit 1
}

socket="$1"
state="$2"
server="${3:-$root/dist/rust-workspaces/myterm-dev.app/Contents/MacOS/myterm-server}"

[[ "$socket" == /* ]] || fail 'The socket path must be absolute.'
[[ "$(basename "$socket")" == terminal.sock ]] ||
  fail 'Name the socket terminal.sock. A server with another name has no conversations.'
[[ -d "$state" ]] || fail "The relay state directory does not exist: $state"
[[ -x "$server" ]] || fail "No server at $server. Build it first, or name one."

name="$(basename "$socket")"
directory="$(dirname "$socket")"
if [[ ! -e "$directory" ]]; then
  parent="$(cd -P "$(dirname "$directory")" && pwd)" || fail "No folder to hold $directory"
  directory="$parent/$(basename "$directory")"
else
  directory="$(cd -P "$directory" && pwd)"
fi
state="$(cd -P "$state" && pwd)"

# The production app names its socket folder after a hash of its profile folder.
profile="$HOME/Library/Application Support/myterm/rust-terminal/workspaces"
if [[ -d "$profile" ]]; then profile="$(cd -P "$profile" && pwd)"; fi
for scope in "handoff-v1:$profile" "$profile"; do
  hash="$(printf '%s' "$scope" | shasum -a 256 | cut -c 1-24)"
  if [[ "$directory" == "/private/tmp/myterm-rust-$(id -u)-$hash" ]]; then
    fail 'That is the production MyTerm server socket. Use a development one.'
  fi
done
# Installed servers keep theirs in a hidden folder named after the instance.
case "$directory" in
  */.m[0-9a-f][0-9a-f][0-9a-f][0-9a-f]*|*/.r[0-9a-f][0-9a-f][0-9a-f][0-9a-f]*|*"/MyTerm Server"*)
    fail 'That is the socket of an installed MyTerm server. Use a development one.' ;;
esac

case "$state/" in
  "$HOME/Library/Application Support/myterm/"*|*"/MyTerm Server/"*)
    fail 'That state belongs to a MyTerm app or an installed server. Use a development one.' ;;
esac

identifier="$(codesign -dv "$server" 2>&1 | sed -n 's/^Identifier=//p')" || identifier=''
[[ "$identifier" == "$development_identifier" ]] ||
  fail "Only a signed development server can run here. $server is signed as '${identifier:-nothing}'."

if [[ ! -e "$directory" ]]; then mkdir -m 700 "$directory"; fi

# A shell in a MyTerm pane can carry the folder where the app's own server keeps saved panes and
# conversations. This server must not open those, and its own must outlive the socket folder.
command=(env "MYTERM_RESTORE_DIRECTORY=$state/restore" "$server" "$directory/$name" --relay-state "$state")
printf 'Running:'
printf ' %q' "${command[@]}"
printf '\n'
exec "${command[@]}"
