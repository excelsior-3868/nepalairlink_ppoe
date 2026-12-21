#!/usr/bin/env bash
# Render deploy/ha/sql/golden_ha.sql (passwords from the environment) and apply it with ha_sql.
#   REPL_GOLDEN_PASSWORD HA_ADMIN_PASSWORD RESYNC_GOLDEN_PASSWORD  must be set
#   --print   print the rendered SQL instead of applying it
# Applying needs DB_CONTAINER (ha.env); the root password is read inside the container.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

render() {
  python3 -I - "$HERE/sql/golden_ha.sql" <<'PY'
import os, sys
names = ["REPL_GOLDEN_PASSWORD", "HA_ADMIN_PASSWORD", "RESYNC_GOLDEN_PASSWORD"]
missing = [n for n in names if not os.environ.get(n)]
if missing:
    sys.stderr.write("apply-golden-ha-sql: missing environment variable(s): %s\n" % ", ".join(missing))
    sys.exit(1)
sql = open(sys.argv[1]).read()
for n in names:
    sql = sql.replace("@%s@" % n, os.environ[n].replace("\\", "\\\\").replace("'", "\\'"))
sys.stdout.write(sql)
PY
}

if [ "${1:-}" = "--print" ]; then render; exit; fi
rendered="$(render)"
# shellcheck disable=SC1091
. "$HERE/lib/ha.sh"
ha_sql "$rendered"
