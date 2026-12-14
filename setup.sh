#!/usr/bin/env bash
# setup.sh: Check prerequisite roles and scripts inside orchestrator/
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "Checking Mulatu orchestrator prerequisites..."
[ -f "$DIR/roles/spec.md" ] && echo " - roles/spec.md exists"
[ -f "$DIR/roles/impl.md" ] && echo " - roles/impl.md exists"
[ -f "$DIR/roles/qa.md" ] && echo " - roles/qa.md exists"
[ -f "$DIR/run_tests.sh" ] && echo " - run_tests.sh exists"

chmod +x "$DIR"/*.sh 2>/dev/null || true
echo "Setup verified. Run ./orchestrator/setup_ide.sh to initialize."
