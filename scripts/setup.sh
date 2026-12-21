#!/usr/bin/env bash
set -euo pipefail

project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$project_root"
venv="$project_root/backend/venv"

# Conductor copies ignored configuration before setup. Never overwrite an
# existing workspace or take credentials from a sibling checkout.
if [[ ! -e backend/.env && ! -L backend/.env ]]; then
  (umask 077 && cp backend/.env.example backend/.env)
fi

if [[ ! -x "$venv/bin/python" ]]; then
  python_bin=""
  for candidate in python3.12 /opt/homebrew/bin/python3.12 /usr/local/bin/python3.12 python3.13 python3.11; do
    if command -v "$candidate" >/dev/null; then
      python_bin="$candidate"
      break
    fi
  done
  if [[ -z "$python_bin" ]]; then
    echo "Python 3.12 is recommended. Install it before running setup." >&2
    exit 1
  fi
  "$python_bin" -m venv "$venv"
fi

"$venv/bin/python" -m pip install --quiet -r backend/requirements.txt -r backend/requirements-dev.txt
"$venv/bin/python" -m pip check
"$venv/bin/python" - <<'PY'
from dotenv import dotenv_values

config = dotenv_values("backend/.env")
examples = dotenv_values("backend/.env.example")
for key in ("DATABASE_URL", "OPENAI_API_KEY"):
    if not config.get(key) or config[key] == examples[key]:
        print(f"Set {key} in the backend deployment before serving requests.")
PY

"$venv/bin/python" backend/scripts/export_openapi.py --check
echo "Workspace ready. Open Daily.xcodeproj to run the app against the hosted API."
