#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/bin" "$scratch/other bundle"
cat > "$scratch/bin/agy" <<'EOF'
#!/bin/sh
if [ -n "${MYTERM_AGY_ROUTE:-}" ] && [ "${MYTERM_AGY_ROUTE_PID:-}" != "$$" ]; then exit 1; fi
printf '%s\n' "${MYTERM_AGY_ROUTE:-none}"
printf '<%s>\n' "$@"
EOF
chmod +x "$scratch/bin/agy"
cp "$root/Resources/agy" "$scratch/other bundle/agy"
export PATH="$root/Resources:$scratch/other bundle:$scratch/bin:/usr/bin:/bin"

check() {
  local expected=$1
  shift
  local actual
  actual=$(agy "$@")
  if [[ "$actual" != "$expected" ]]; then
    printf 'Expected:\n%s\nGot:\n%s\n' "$expected" "$actual" >&2
    exit 1
  fi
}

unset MYTERM_AGY_ROUTE MYTERM_AGY_ROUTE_PID MYTERM_PANE_ID
check $'none\n<--remote-agent>' --remote-agent
export MYTERM_PANE_ID=pane
check $'unknown\n<--project>\n<work project>\n<--remote-agent>' --project 'work project' --remote-agent
check $'unknown\n<-remote-agent>\n<-project=work project>' -remote-agent '-project=work project'
check $'remote-agent\n<-model>\n<example model>\n<-remote-agent>' -model 'example model' -remote-agent
check $'local\n<-prompt-interactive>\n<-remote-agent>' -prompt-interactive -remote-agent
check $'local\n<->\n<--remote-agent>' - --remote-agent
check $'unknown\n<--remote-agent=unsupported>' --remote-agent=unsupported
check $'unknown\n<--remote-agent>\n<--new-project>' --remote-agent --new-project
check $'remote-agent\n<--remote-agent=true>\n<--conversation>\n<original-id>' --remote-agent=true --conversation original-id
check $'local\n<--remote-agent>\n<--remote-agent=false>' --remote-agent --remote-agent=false
check $'local\n<--prompt-interactive>\n<--remote-agent>' --prompt-interactive --remote-agent
check $'local\n<-->\n<--remote-agent>' -- --remote-agent
