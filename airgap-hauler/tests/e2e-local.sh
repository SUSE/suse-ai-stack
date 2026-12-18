#!/usr/bin/env bash
# End-to-end test without Docker or cloud resources (needs network, ~200 MB):
#   build with the lab layout -> publish into a local Hauler registry -> configure ->
#   render the mirrored aif-operator chart and check where every workload image points.
#
#   tests/e2e-local.sh [--config lab/airgap.lab.conf]
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
config="${root}/lab/airgap.lab.conf"
[[ "${1:-}" == --config ]] && config="$(readlink -f "$2")"

work="$(mktemp -d)"
reg_pid=""
cleanup() { [[ -z "${reg_pid}" ]] || kill "${reg_pid}" 2>/dev/null || true; rm -rf "${work}"; }
trap cleanup EXIT

export BUILD_DIR="${work}/build" STORE_DIR="${work}/store" DIST_DIR="${work}/dist" OUT_DIR="${work}/out"
export CACHE_DIR="${AIRGAP_CACHE_DIR:-${root}/build/.cache}"
# Only the AIF component and the helper image: the Rancher images are large.
export EXTRA_IMAGES=registry.suse.com/bci/bci-busybox:15.7
aif() { "${root}/aif-airgap" --config "${config}" -c aif,extra-images "$@"; }

pass=0 fail=0
not() { ! "$@"; }
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then pass=$((pass+1)); printf '  ok   %s\n' "${d}"; else fail=$((fail+1)); printf '  FAIL %s\n' "${d}"; fi; }

echo "build (lab layout)"
aif build >"${work}/build.log" 2>&1 || { tail -20 "${work}/build.log"; exit 1; }
hauler="$(ls "${CACHE_DIR}"/hauler-*/hauler | head -n1)"

echo "publish into a local registry"
port=$((20000 + RANDOM % 20000))
# `serve registry` needs an initialised store: a tiny file artifact creates the layout.
echo placeholder > "${work}/placeholder.txt"
"${hauler}" store add file "${work}/placeholder.txt" -s "${work}/dest" >/dev/null 2>&1
"${hauler}" store serve registry -s "${work}/dest" --port "${port}" --readonly=false \
  --directory "${work}/reg" >"${work}/serve.log" 2>&1 &
reg_pid=$!
up=false
for _ in $(seq 1 30); do curl -sf "http://localhost:${port}/v2/" >/dev/null 2>&1 && { up=true; break; }; sleep 1; done
${up} || { echo "registry did not start:"; tail -5 "${work}/serve.log"; exit 1; }
aif publish "localhost:${port}" --plain-http >"${work}/publish.log" 2>&1 || { tail -20 "${work}/publish.log"; exit 1; }

catalog="$(curl -s "http://localhost:${port}/v2/_catalog")"
for repo in aif-images/ghcr.io/suse/aif-operator aif-images/ghcr.io/suse/aif-ui \
            aif-images/registry.suse.com/suse/kubectl aif-images/registry.suse.com/bci/bci-busybox \
            aif-system/aif-operator aif-system/aif-ui; do
  check "mirror has ${repo}" grep -q "\"${repo}\"" <<<"${catalog}"
done
check "mirror has no host-less duplicates" not grep -q '"suse/aif-operator"' <<<"${catalog}"

echo "configure + render from the mirror"
aif configure "localhost:${port}" --plain-http >"${work}/configure.log" 2>&1 || { tail -20 "${work}/configure.log"; exit 1; }
check "registries.yaml rewrites ghcr.io into aif-images/ghcr.io" \
  grep -qF '"^(.*)$": "aif-images/ghcr.io/$1"' "${OUT_DIR}/registries.yaml"
tools="${work}/dist/aif-airgap-2.4.0/bin"
check "chart pull from aif-system works" \
  "${tools}/helm" show chart "oci://localhost:${port}/aif-system/aif-operator" --version 2.4.0 --plain-http
rendered="${work}/rendered.yaml"
"${tools}/helm" template aif "oci://localhost:${port}/aif-system/aif-operator" --version 2.4.0 --plain-http \
  -f "${OUT_DIR}/values/aif-operator.yaml" > "${rendered}"
images="$(yq ea -N -r '(select(.kind == "Deployment" or .kind == "Job") | .spec.template.spec | ((.containers // []) + (.initContainers // []))[] | .image), (select(.kind == "InstallAIExtension") | .spec.source.helm.chartURL)' "${rendered}" | sort -u)"
printf '%s\n' "${images}" | sed 's/^/      /'
check "rendered at least one image" test -n "${images}"
check "all workload images come from the mirror's aif-images path" \
  bash -c "! grep -v '^localhost:${port}/aif-images/\\|^oci://localhost:${port}/aif-system/' <<<'${images}' | grep -q ."
check "operator image keeps its source host in the path" \
  grep -q "^localhost:${port}/aif-images/ghcr.io/suse/aif-operator:2.4.0$" <<<"${images}"
check "UI extension chart is pulled from aif-system" \
  grep -q "^oci://localhost:${port}/aif-system/aif-ui$" <<<"${images}"
check "install.sh is valid bash" bash -n "${OUT_DIR}/install.sh"

echo "load the built bundle (real Hauler), as on the air-gapped host"
bundle_dir="$(find "${DIST_DIR}" -mindepth 1 -maxdepth 1 -type d | head -n1)"
loaded="${work}/loaded-store"
( cd "${bundle_dir}" && env -u STORE_DIR -u BUILD_DIR -u DIST_DIR -u OUT_DIR STORE_DIR="${loaded}" ./aif-airgap load ) >"${work}/load.log" 2>&1 \
  && { pass=$((pass+1)); echo "  ok   load succeeds from the bundle directory"; } \
  || { fail=$((fail+1)); echo "  FAIL load succeeds from the bundle directory"; tail -8 "${work}/load.log"; }
check "load: the images and charts are in the loaded store" bash -c "'${bundle_dir}/bin/hauler' store info -s '${loaded}' 2>/dev/null | grep -q 'aif-operator'"
check "load: temporary data went into the toolkit's .tmp, not /tmp" grep -q "temporary data in ${bundle_dir}/.tmp" "${work}/load.log"
check "load: no temporary leftovers remain"               bash -c "! ls '${bundle_dir}'/.tmp/hauler* >/dev/null 2>&1"

echo "rebuild on an existing store, component without charts or files"
(
  export BUILD_DIR="${work}/b2" STORE_DIR="${work}/s2" DIST_DIR="${work}/d2"
  "${root}/aif-airgap" --config "${config}" -c extra-images build --no-archive >"${work}/rebuild1.log" 2>&1 \
    && "${root}/aif-airgap" --config "${config}" -c extra-images build --no-archive >"${work}/rebuild2.log" 2>&1
) && { pass=$((pass+1)); echo "  ok   build twice on the same store succeeds"; } \
  || { fail=$((fail+1)); echo "  FAIL build twice on the same store succeeds"; tail -5 "${work}/rebuild2.log" 2>/dev/null; }

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
((fail == 0))
