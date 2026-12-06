#!/usr/bin/env bash
# Exercises check-env-drift.sh's sign-in allowlist rules against throwaway env
# files with dummy, non-secret values. Run from anywhere:
#   bash deploy/grandin/test-env-drift-allowlist.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
research='research-runner@agents.grandin.invalid'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Compose lets shell variables override --env-file values, so run every case
# in a clean environment that keeps only what the docker CLI needs.
clean_env=(env -i "PATH=$PATH" "HOME=$HOME")
for name in DOCKER_HOST DOCKER_CONTEXT DOCKER_CONFIG; do
  if [[ -n ${!name:-} ]]; then clean_env+=("$name=${!name}"); fi
done

write_env() { # file allowed_emails
  cat >"$1" <<EOF
POSTGRES_PASSWORD=dummy-test-password
GRANDIN_PIN=0000000test
JWT_SECRET=dummy-test-jwt-secret
ALLOWED_EMAILS=$2
TAILNET_ORIGIN=https://board.example.test
TAILNET_ORIGINS=https://board.example.test
EOF
}

failures=0
report() { # status label
  echo "$1 $2"
  if [[ $1 != PASS ]]; then failures=$((failures + 1)); fi
}

expect_check() { # label want(pass|fail) allowed_emails
  local file="$tmp/$1.env"
  write_env "$file" "$3"
  local got=fail
  if "${clean_env[@]}" bash "$here/check-env-drift.sh" --env-file "$file" >/dev/null 2>&1; then got=pass; fi
  if [[ $got == "$2" ]]; then report PASS "$1: drift check ${2}ed as expected"; else report FAIL "$1: drift check should have ${2}ed"; fi
}

expect_check single-address pass 'alice@example.test'
expect_check two-addresses fail 'alice@example.test,bob@example.test'
expect_check wildcard fail '*@example.test'
expect_check research-as-owner fail "$research"

# Render assertion: only the two test-address settings are compared, and only
# pass/fail is printed.
file="$tmp/render.env"
write_env "$file" 'alice@example.test'
if (cd "$root" && "${clean_env[@]}" docker compose --env-file "$file" \
      -f docker-compose.selfhost.yml -f docker-compose.selfhost.build.yml \
      -f deploy/grandin/docker-compose.grandin.yml config --format json 2>/dev/null) |
   RESEARCH="$research" python3 -c '
import json, os, sys
env = json.load(sys.stdin)["services"]["backend"]["environment"]
want = {
    "ALLOWED_EMAILS": "alice@example.test," + os.environ["RESEARCH"],
    "ACCESS_ALLOWED_EMAILS": "alice@example.test," + os.environ["RESEARCH"],
    "WORKSPACE_CREATION_ALLOWED_EMAILS": "alice@example.test",
}
bad = [name for name, value in want.items() if env.get(name) != value]
for name in bad:
    print(f"  mismatch: {name}", file=sys.stderr)
sys.exit(1 if bad else 0)
'; then
  report PASS 'render: sign-in lists are alice@example.test plus the research login; workspace creation is alice@example.test'
else
  report FAIL 'render: backend allowlist settings do not match'
fi

if (( failures )); then
  echo "FAILED: $failures case(s)"
  exit 1
fi
echo 'ALL PASS'
