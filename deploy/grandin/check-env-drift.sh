#!/usr/bin/env bash
set -euo pipefail

usage() { echo 'usage: check-env-drift.sh [--env-file FILE]' >&2; }
if (( $# != 0 )); then
  if (( $# != 2 )) || [[ $1 != --env-file || -z $2 ]]; then usage; exit 2; fi
  env_file=$2
else
  env_file=''
fi
cd "$(dirname "$0")/../.."

# Check source references before Compose interpolation, including variables in
# optional services. Report names only: interpolation values may be secrets.
if ! python3 - <<'PY'
from pathlib import Path
import re, sys
source = '\n'.join(Path(name).read_text() for name in (
    'docker-compose.selfhost.yml', 'docker-compose.selfhost.build.yml'))
referenced = set(re.findall(r'\$\{([A-Za-z_][A-Za-z0-9_]*)', source))
reviewed = set()
for line in Path('deploy/grandin/upstream-env.reviewed').read_text().splitlines():
    parts = line.split('\t', 2)
    if len(parts) != 3 or parts[1] not in {'pinned', 'from-env', 'default-ok'} or not parts[2]:
        print('FAIL invalid reviewed setting entry', file=sys.stderr)
        sys.exit(1)
    reviewed.add(parts[0])
missing = sorted(referenced - reviewed)
for name in missing:
    print(f'FAIL unreviewed setting: {name}', file=sys.stderr)
sys.exit(bool(missing))
PY
then
  exit 1
fi

compose=(docker compose)
if [[ -n $env_file ]]; then compose+=(--env-file "$env_file"); fi
compose+=(-f docker-compose.selfhost.yml -f docker-compose.selfhost.build.yml -f deploy/grandin/docker-compose.grandin.yml config --format json)
# Compose may print substituted values in diagnostics; keep those off stdout and
# stderr. The verifier emits setting names and pass/fail only.
if ! "${compose[@]}" 2>/dev/null | python3 -c '
import json, re, sys
from pathlib import Path
try:
    config = json.load(sys.stdin)
except (ValueError, UnicodeError):
    print("FAIL compose render", file=sys.stderr)
    sys.exit(1)
expected_nonempty = {
    "ALLOW_SIGNUP": "false",
    "APP_ENV": "production",
    "DISABLE_WORKSPACE_CREATION": "true",
    "DO_NOT_TRACK": "1",
    "ANALYTICS_DISABLED": "1",
    "MULTICA_THEME_REGISTRY_URL": "off",
    "MULTICA_TRUSTED_PROXIES": "127.0.0.1/32",
    "MULTICA_VCS_INTEGRATION_ENABLED": "false",
}
pinned = set()
for line in Path("deploy/grandin/upstream-env.reviewed").read_text().splitlines():
    name, status, _ = line.split("\t", 2)
    if status == "pinned":
        pinned.add(name)
pinned.add("ANALYTICS_DISABLED")
failed = False
for service_name, service in config.get("services", {}).items():
    environment = service.get("environment") or {}
    if isinstance(environment, list):
        environment = dict(item.split("=", 1) for item in environment if "=" in item)
    for name in sorted(pinned & environment.keys()):
        expected = expected_nonempty.get(name, "")
        if str(environment[name]) != expected:
            print(f"FAIL pinned setting: {service_name}.{name}", file=sys.stderr)
            failed = True
backend = (config.get("services", {}).get("backend") or {}).get("environment") or {}
if isinstance(backend, list):
    backend = dict(item.split("=", 1) for item in backend if "=" in item)
allowed = backend.get("ALLOWED_EMAILS", "")
if not isinstance(allowed, str) or not re.fullmatch(r"[^\s,@*]+@[^\s,@*]+\.[^\s,@*]+", allowed):
    print("FAIL ALLOWED_EMAILS must contain exactly one address", file=sys.stderr)
    failed = True
sys.exit(1 if failed else 0)
'; then
  echo 'FAIL environment drift check' >&2
  exit 1
fi
echo 'OK: upstream settings reviewed, pinned settings verified, one allowed address'
