#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
commands=(help menu version doctor add list info edit delete enable disable url qr user outbound route dns config cert firewall start stop restart status test log install install-tool update backup backups restore rollback uninstall uuid key port core)
for cmd in "${commands[@]}"; do bash xrayctl.sh help "$cmd" >/dev/null; done
version=$(bash xrayctl.sh version)
[[ ${version%%$'\n'*} == "xrayctl $(<VERSION)" ]]
bash xrayctl.sh uuid | grep -Eq '^[0-9a-f-]{36}$'
bash xrayctl.sh key shortid | grep -Eq '^[0-9a-f]{16}$'
if bash xrayctl.sh definitely-invalid >/dev/null 2>&1; then exit 1; fi
if bash xrayctl.sh port 65536 >/dev/null 2>&1; then exit 1; fi
[[ $(./bin/xrayctl --version) == "xrayctl $(<VERSION)" ]]
for script in xrayctl.sh bin/xrayctl install.sh tests/smoke.sh; do bash -n "$script"; done
printf 'CLI smoke: %s command help checks, 6 behavior checks, syntax checks passed\n' "${#commands[@]}"
