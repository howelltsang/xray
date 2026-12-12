#!/bin/bash
set -euo pipefail
entry=$(readlink -f -- "${BASH_SOURCE[0]}")
exec /bin/bash "${entry%/*}/xrayctl.sh" install-tool "$@"
