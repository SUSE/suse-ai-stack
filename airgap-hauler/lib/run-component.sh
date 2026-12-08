# shellcheck shell=bash
# Runs one component in its own process (invoked by build_component).
set -euo pipefail
# shellcheck disable=SC1091
source "${AIRGAP_ROOT}/lib/common.sh"
# shellcheck disable=SC1091
source "${AIRGAP_ROOT}/lib/sources.sh"
# shellcheck disable=SC1091
source "${AIRGAP_ROOT}/lib/component.sh"
run_component "$1"
