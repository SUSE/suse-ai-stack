#!/usr/bin/env bash
# Tests for the lab-side hook (testsuite/). No AWS involved.
#
#   testsuite/tests/run.sh          quick tests: syntax, argument handling, fixtures, refusals
#   testsuite/tests/run.sh --e2e    + shim export -> import round trip against a local registry
#                                     (network, ~200 MB, a few minutes)
set -euo pipefail

suite_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
toolkit="$(cd -- "${suite_dir}/.." && pwd)"
repo="$(git -C "${toolkit}" rev-parse --show-toplevel)"
shim="${suite_dir}/overlay/airgap-lab/scripts/artifacts.sh"
e2e=false
[[ "${1:-}" == --e2e ]] && e2e=true

tmp="$(mktemp -d)"
reg_pid=""
cleanup() { [[ -z "${reg_pid}" ]] || kill "${reg_pid}" 2>/dev/null || true; rm -rf "${tmp}"; }
trap cleanup EXIT

pass=0 fail=0
check() { local d="$1"; shift; if "$@" >"${tmp}/last.log" 2>&1; then pass=$((pass+1)); printf '  ok   %s\n' "${d}"; else fail=$((fail+1)); printf '  FAIL %s\n' "${d}"; sed 's/^/         /' "${tmp}/last.log" | tail -5; fi; }
not() { ! "$@"; }
# fails_with <pattern> <command...>: the command must fail and its output must match the pattern.
fails_with() {
  local pattern="$1" out; shift
  if out="$("$@" 2>&1)"; then echo "command succeeded unexpectedly"; return 1; fi
  grep -qEi -- "${pattern}" <<<"${out}" || { echo "output does not match '${pattern}':"; echo "${out}" | tail -3; return 1; }
}
eq() { [[ "$1" == "$2" ]] || { echo "expected '$2', got '$1'"; return 1; }; }

# A stand-in for the lab checkout: the real manifest and fixtures of the pinned spike commit.
spike="$(grep -v '^#' "${suite_dir}/SPIKE_REF" | head -n1)"
lab="${tmp}/lab/airgap-lab"
mkdir -p "${lab}/scripts"
git -C "${repo}" show "${spike}:airgap-lab/artifacts.yml" > "${lab}/artifacts.yml"
git -C "${repo}" archive "${spike}" airgap-lab/fixtures/blueprints | tar -x -C "${tmp}/lab"
cp "${shim}" "${lab}/scripts/artifacts.sh"
lab_shim="${lab}/scripts/artifacts.sh"

echo "syntax"
for f in "${suite_dir}"/bin/hauler-lab "${suite_dir}"/lib/*.sh "${shim}" "${suite_dir}"/tests/run.sh; do
  check "bash -n ${f#"${suite_dir}/"}" bash -n "${f}"
done
if command -v shellcheck >/dev/null; then
  check "shellcheck" shellcheck -x -S warning "${suite_dir}"/bin/hauler-lab "${suite_dir}"/lib/*.sh "${shim}"
fi

echo "profiles"
for p in "${suite_dir}"/profiles/*.env; do
  name="$(basename "${p}" .env)"
  check "profile ${name} defines components" bash -c "HAULER_PROFILE_DIR='${suite_dir}/profiles'; source '${p}'; [[ -n \"\${HAULER_PROFILE_COMPONENTS}\" ]]"
done
check "suse apps list names the lab's charts"  bash -c "grep -q 'qdrant' '${suite_dir}/profiles/suse.apps.list' && grep -q 'ollama' '${suite_dir}/profiles/suse.apps.list'"
check "every profile component exists"          bash -c "for p in '${suite_dir}'/profiles/*.env; do HAULER_PROFILE_DIR=x; source \"\$p\"; for c in \${HAULER_PROFILE_COMPONENTS//,/ }; do [[ -f '${toolkit}/components/'\$c/component.env ]] || { echo missing \$c; exit 1; }; done; done"

echo "fixture values (from the lab's Blueprints)"
source "${suite_dir}/lib/fixture-values.sh"
fixture_values "${lab}/fixtures/blueprints" "${tmp}/fv"
check "Qdrant values extracted"                 test -f "${tmp}/fv/suse-ai-registry--qdrant.yaml"
check "Ollama values extracted"                 test -f "${tmp}/fv/application-collection--ollama.yaml"
check "Qdrant test-hook image is pinned there"  grep -q 'bci-base:15.7' "${tmp}/fv/suse-ai-registry--qdrant.yaml"

echo "shim: argument handling and refusals"
check "help works"                              bash "${lab_shim}" --help
check "no operation is an error"                not bash "${lab_shim}"
check "profile vendor is refused with a reason" fails_with 'not supported' bash "${lab_shim}" export --profile vendor --manifest "${lab}/artifacts.yml"
check "profile chatbot is refused"              not bash "${lab_shim}" export --profile chatbot --manifest "${lab}/artifacts.yml"
check "unknown profile is refused"              not bash "${lab_shim}" export --profile bogus --manifest "${lab}/artifacts.yml"
check "export needs HAULER_TOOLKIT_DIR"         fails_with 'HAULER_TOOLKIT_DIR' env -u HAULER_TOOLKIT_DIR bash "${lab_shim}" export --profile core --manifest "${lab}/artifacts.yml" --bundle "${tmp}/b0"
cat > "${tmp}/source-build.yml" <<'YAML'
spec:
  images:
    - id: built-from-source
      sourceTransport: docker-daemon
      source: ghcr.io/suse/aif-operator:dev
YAML
check "source builds (docker-daemon) are refused" fails_with 'AIF_SOURCE_DIR' env HAULER_TOOLKIT_DIR="${toolkit}" bash "${lab_shim}" export --profile core --manifest "${tmp}/source-build.yml" --bundle "${tmp}/b1"
mkdir -p "${tmp}/empty"; echo ca > "${tmp}/ca.crt"
check "import rejects a non-bundle directory"   fails_with 'not an aif-airgap bundle' env HARBOR_REGISTRY=h HARBOR_USERNAME=u HARBOR_PASSWORD=p HARBOR_CA_FILE="${tmp}/ca.crt" bash "${lab_shim}" import --bundle "${tmp}/empty" --profile core

echo "hauler-lab"
check "help lists the commands"                 bash -c "'${suite_dir}/bin/hauler-lab' help | grep -q 'offline'"
check "unknown command fails"                   not "${suite_dir}/bin/hauler-lab" frobnicate
check "run rejects '--prepare only' before doing any work" fails_with 'Did you mean --prepare-only' "${suite_dir}/bin/hauler-lab" run --prepare only
check "run rejects unknown flags before doing any work"      fails_with 'unknown option' "${suite_dir}/bin/hauler-lab" run --bogus
check "run rejects extra arguments"                          fails_with 'too many arguments' "${suite_dir}/bin/hauler-lab" run --status --reset-progress
check "STS check: missing credentials is 'could not check'" bash -c "env -u AWS_ACCESS_KEY_ID python3 -I '${suite_dir}/lib/aws-sts-check.py' >/dev/null 2>&1; [[ \$? == 2 ]]"
# controller-cidr: stub curl so the test needs no network
mkdir -p "${tmp}/cidrbin"; printf '#!/bin/sh\necho "$FAKE_IP"\n' > "${tmp}/cidrbin/curl"; chmod +x "${tmp}/cidrbin/curl"
printf 'airgap_services: {controller_cidr: 10.1.1.1/32}\n' > "${tmp}/sv-old.yml"
printf 'airgap_services: {controller_cidr: 10.2.2.2/32}\n' > "${tmp}/sv-same.yml"
cidr() { env PATH="${tmp}/cidrbin:${PATH}" FAKE_IP="$1" HAULER_LAB_STACK_VARS="$2" "${suite_dir}/bin/hauler-lab" controller-cidr; }
check "controller-cidr: changed IP is detected"       eq "$(cidr 10.2.2.2 "${tmp}/sv-old.yml")"  "current=10.2.2.2 recorded=10.1.1.1/32 action=update"
check "controller-cidr: same IP needs no change"      eq "$(cidr 10.2.2.2 "${tmp}/sv-same.yml")" "current=10.2.2.2 recorded=10.2.2.2/32 action=none"
check "controller-cidr: unknown IP is not acted on"   eq "$(cidr oops "${tmp}/sv-old.yml")"      "current=unknown recorded=10.1.1.1/32 action=none"
# stale inventory detection
printf 'all:\n  hosts:\n    a: {ansible_host: 1.1.1.1}\n    b: {ansible_host: 2.2.2.2}\n' > "${tmp}/inv.yml"
printf '{"x":{"value":"1.1.1.1"},"y":{"value":"2.2.2.2"},"z":{"value":"10.0.0.1"}}' > "${tmp}/out-fresh.json"
printf '{"x":{"value":"1.1.1.1"},"y":{"value":"9.9.9.9"}}' > "${tmp}/out-changed.json"
printf '{}' > "${tmp}/out-empty.json"
check "inventory matching the infrastructure is fresh"  bash -c "! '${suite_dir}/bin/hauler-lab' inventory-stale '${tmp}/inv.yml' '${tmp}/out-fresh.json'"
check "inventory with a replaced host is stale"          "${suite_dir}/bin/hauler-lab" inventory-stale "${tmp}/inv.yml" "${tmp}/out-changed.json"
check "inventory without any infrastructure is stale"    "${suite_dir}/bin/hauler-lab" inventory-stale "${tmp}/inv.yml" "${tmp}/out-empty.json"
check "unsupported profile is refused"          fails_with 'unsupported profile' "${suite_dir}/bin/hauler-lab" --profile vendor offline

if ${e2e}; then
  echo "AWS credential check (network, read-only STS call with bogus credentials)"
  check "bogus credentials are rejected with the AWS error code" fails_with 'InvalidClientTokenId|SignatureDoesNotMatch|UnrecognizedClient' \
    env AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY AWS_REGION=eu-central-1 python3 -I "${suite_dir}/lib/aws-sts-check.py"

  echo "shim round trip: export -> import into a local registry (profile core, components aif + extra-images)"
  export HAULER_TOOLKIT_DIR="${toolkit}" HAULER_LAB_WORK="${tmp}/work" HAULER_LAB_CACHE="${AIRGAP_CACHE_DIR:-${suite_dir}/work/cache}"
  export HAULER_LAB_COMPONENTS="aif,extra-images"
  mkdir -p "${HAULER_LAB_CACHE}"
  bundle="${tmp}/bundles/aif-test-core"
  if bash "${lab_shim}" export --manifest "${lab}/artifacts.yml" --bundle "${bundle}" --profile core >"${tmp}/export.log" 2>&1; then
    pass=$((pass+1)); echo "  ok   export succeeds"
  else
    fail=$((fail+1)); echo "  FAIL export succeeds"; tail -15 "${tmp}/export.log"
  fi
  for f in ARTIFACTS.yaml METADATA SHA256SUMS SOURCE-DIGESTS.txt aif-airgap bin/hauler bin/helm; do
    check "bundle has ${f}" test -e "${bundle}/${f}"
  done
  check "ARTIFACTS.yaml is the lab manifest"        cmp "${lab}/artifacts.yml" "${bundle}/ARTIFACTS.yaml"
  check "METADATA carries the profile"              eq "$(awk -F= '$1=="profile"{print $2}' "${bundle}/METADATA")" core
  check "METADATA carries the manifest digest"      eq "$(awk -F= '$1=="manifest_sha256"{print $2}' "${bundle}/METADATA")" "$(sha256sum "${lab}/artifacts.yml" | awk '{print $1}')"
  check "SHA256SUMS covers the lab metadata files"  grep -q 'ARTIFACTS.yaml' "${bundle}/SHA256SUMS"
  check "bundle checksums verify"                   bash -c "cd '${bundle}' && sha256sum -c --quiet SHA256SUMS"
  check "no credentials in the bundle"              bash -c "! grep -rIl -e 'HARBOR_PASSWORD' -e 'password:' '${bundle}/build' 2>/dev/null | grep -q ."

  port=$((20000 + RANDOM % 20000))
  hauler="${bundle}/bin/hauler"
  echo placeholder > "${tmp}/placeholder.txt"
  "${hauler}" store add file "${tmp}/placeholder.txt" -s "${tmp}/dest" >/dev/null 2>&1
  "${hauler}" store serve registry -s "${tmp}/dest" --port "${port}" --readonly=false --directory "${tmp}/reg" >"${tmp}/serve.log" 2>&1 &
  reg_pid=$!
  up=false; for _ in $(seq 1 30); do curl -sf "http://localhost:${port}/v2/" >/dev/null 2>&1 && { up=true; break; }; sleep 1; done
  ${up} || { echo "registry did not start"; tail -5 "${tmp}/serve.log"; exit 1; }

  import_env=(HARBOR_REGISTRY="localhost:${port}" HARBOR_USERNAME=admin HARBOR_PASSWORD=s3cret HAULER_LAB_PLAIN_HTTP=true HAULER_LAB_CREATE_PROJECTS=false)
  check "import refuses a mismatching profile"      fails_with 'does not match' env "${import_env[@]}" bash "${lab_shim}" import --bundle "${bundle}" --profile suse
  if env "${import_env[@]}" bash "${lab_shim}" import --bundle "${bundle}" --profile core >"${tmp}/import.log" 2>&1; then
    pass=$((pass+1)); echo "  ok   import succeeds"
  else
    fail=$((fail+1)); echo "  FAIL import succeeds"; tail -15 "${tmp}/import.log"
  fi
  catalog="$(curl -s "http://localhost:${port}/v2/_catalog")"
  for repo in aif-system/aif-operator aif-system/aif-ui aif-images/ghcr.io/suse/aif-operator \
              aif-images/ghcr.io/suse/aif-ui aif-images/registry.suse.com/suse/kubectl aif-images/registry.suse.com/bci/bci-busybox; do
    check "Harbor layout: ${repo}"                  grep -q "\"${repo}\"" <<<"${catalog}"
  done
  check "import verified every expected artifact"   grep -q 'Import complete' "${tmp}/import.log"
  check "credentials are not written to the log"    bash -c "! grep -q s3cret '${tmp}/import.log'"

  # A missing artifact must fail the import's verification (here: a chart that was never published).
  yq -i '.spec.charts += [{"name":"ghost","repoURL":"x","version":"9.9.9","rewrite":"aif-system/ghost"}]' "${bundle}/build/components/aif/hauler/charts.yaml"
  (cd "${bundle}" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
  check "import fails when an expected artifact is missing" fails_with 'Missing in Harbor: aif-system/ghost' env "${import_env[@]}" bash "${lab_shim}" import --bundle "${bundle}" --profile core
  printf 'x' >> "$(ls "${bundle}"/haul/*.tar.zst | head -n1)"   # corrupt the haul after SHA256SUMS was written
  check "import fails on a tampered bundle"         fails_with 'FAILED|checksum' env "${import_env[@]}" bash "${lab_shim}" import --bundle "${bundle}" --profile core
fi

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
((fail == 0))
