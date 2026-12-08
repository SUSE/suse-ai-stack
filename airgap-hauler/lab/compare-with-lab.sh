#!/usr/bin/env bash
# Compares what aif-airgap would mirror (images.lst and charts.yaml of the rendered components,
# in $BUILD_DIR, default build/) with the lab's own artifact list for a profile. Differences are
# findings: either aif-airgap misses an image or chart the lab needs, or it mirrors one the lab
# does not.
#
#   lab/compare-with-lab.sh <lab artifacts.yml> <profile> [component ...]
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd -- "${here}/.." && pwd)"
build="${BUILD_DIR:-${root}/build}"
manifest="${1:?usage: compare-with-lab.sh <artifacts.yml> <profile> [component ...]}"
profile="${2:?profile}"
shift 2
components=("$@")
((${#components[@]})) || mapfile -t components < "${build}/components.txt"

# Normalise to <host>/<repo>:<tag>, with docker.io for short names.
norm() {
  while IFS= read -r ref; do
    [[ -n "${ref}" ]] || continue
    first="${ref%%/*}"
    if [[ "${ref}" == */* && ( "${first}" == *.* || "${first}" == *:* ) ]]; then printf '%s\n' "${ref}"
    elif [[ "${ref}" == */* ]]; then printf 'docker.io/%s\n' "${ref}"
    else printf 'docker.io/library/%s\n' "${ref}"; fi
  done | sort -u
}

ours="$(for c in "${components[@]}"; do cat "${build}/components/${c}/images.lst"; done | norm)"
theirs="$("${here}/lab-images.sh" "${manifest}" "${profile}" | norm)"

# Charts: <project>/<chart>:<version>
ours_charts="$(for c in "${components[@]}"; do
    f="${build}/components/${c}/hauler/charts.yaml"
    if [[ -f "${f}" ]]; then yq -r '.spec.charts[] | .rewrite + ":" + .version' "${f}"; fi
  done | sort -u)"
theirs_charts="$("${here}/lab-charts.sh" "${manifest}" "${profile}")"

only_lab="$(comm -13 <(printf '%s\n' "${ours}") <(printf '%s\n' "${theirs}"))"
only_ours="$(comm -23 <(printf '%s\n' "${ours}") <(printf '%s\n' "${theirs}"))"
only_lab_charts="$(comm -13 <(printf '%s\n' "${ours_charts}") <(printf '%s\n' "${theirs_charts}"))"
only_ours_charts="$(comm -23 <(printf '%s\n' "${ours_charts}") <(printf '%s\n' "${theirs_charts}"))"
indent() { sed 's/^/  /'; }
printf 'aif-airgap: %s images, %s charts; lab (%s): %s images, %s charts\n' \
  "$(grep -c . <<<"${ours}")" "$(grep -c . <<<"${ours_charts}")" "${profile}" \
  "$(grep -c . <<<"${theirs}")" "$(grep -c . <<<"${theirs_charts}")"
printf '\nIn the lab but NOT mirrored by aif-airgap (would fail in the lab):\n'
{ printf '%s\n' "${only_lab}" "${only_lab_charts}" | sed '/^$/d'; } | indent
[[ -n "${only_lab}${only_lab_charts}" ]] || echo "  (none)"
printf '\nMirrored by aif-airgap but not used by the lab (harmless, but check):\n'
{ printf '%s\n' "${only_ours}" "${only_ours_charts}" | sed '/^$/d'; } | indent
[[ -n "${only_ours}${only_ours_charts}" ]] || echo "  (none)"
[[ -z "${only_lab}${only_lab_charts}" ]]
