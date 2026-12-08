# shellcheck shell=bash
# Entry point for component generators written in bash:
#
#   #!/usr/bin/env bash
#   set -euo pipefail
#   source "${AIRGAP_ROOT}/lib/generator.sh"
#   add_chart application-collection milvus 5.0.22
#
# Provides everything from common.sh, sources.sh and component.sh.
[[ -n "${AIRGAP_ROOT:-}" && -n "${COMPONENT_OUT:-}" ]] \
  || { echo "generator.sh must be sourced from a generator run by aif-airgap" >&2; exit 1; }
# shellcheck disable=SC1091
source "${AIRGAP_ROOT}/lib/common.sh"
# shellcheck disable=SC1091
source "${AIRGAP_ROOT}/lib/sources.sh"
# shellcheck disable=SC1091
source "${AIRGAP_ROOT}/lib/component.sh"
