#!/usr/bin/env bash
# Tests for the aif-airgap library. Offline by default; ONLINE=1 also runs
# tests that pull the (public) aif-operator chart from ghcr.io.
# shellcheck disable=SC2034  # the tests set variables that the sourced or eval-ed code under test reads
set -euo pipefail

AIRGAP_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
export AIRGAP_ROOT
# shellcheck source=../lib/common.sh
source "${AIRGAP_ROOT}/lib/common.sh"
# shellcheck source=../lib/sources.sh
source "${AIRGAP_ROOT}/lib/sources.sh"
# shellcheck source=../lib/component.sh
source "${AIRGAP_ROOT}/lib/component.sh"
# shellcheck source=../lib/registry.sh
source "${AIRGAP_ROOT}/lib/registry.sh"

TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
export BUILD_DIR="${TMP}/build" CACHE_DIR="${AIRGAP_CACHE_DIR:-${TMP}/cache}"
load_defaults

pass=0 fail=0
check() { # <description> <command...>
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then pass=$((pass + 1)); printf '  ok   %s\n' "${desc}"
  else fail=$((fail + 1)); printf '  FAIL %s\n' "${desc}"; fi
}
not() { ! "$@"; }
# fails_with <pattern> <command...>: the command must fail and its output must match the pattern.
fails_with() {
  local pattern="$1" out; shift
  if out="$("$@" 2>&1)"; then echo "command succeeded unexpectedly"; return 1; fi
  grep -qEi -- "${pattern}" <<<"${out}" || { echo "output does not match '${pattern}':"; echo "${out}" | tail -3; return 1; }
}
eq() { [[ "$1" == "$2" ]] || { echo "expected '$2', got '$1'" >&2; return 1; }; }

echo "syntax"
for f in "${AIRGAP_ROOT}/aif-airgap" "${AIRGAP_ROOT}"/lib/*.sh "${AIRGAP_ROOT}"/components/*/generate; do
  check "bash -n ${f#"${AIRGAP_ROOT}/"}" bash -n "${f}"
done
if command -v shellcheck >/dev/null; then
  check "shellcheck" shellcheck -x -S warning "${AIRGAP_ROOT}/aif-airgap" "${AIRGAP_ROOT}"/lib/*.sh
fi

echo "image reference validation"
check "registry/repo:tag"            validate_image_ref ghcr.io/suse/aif-operator:2.4.0
check "registry:port/repo:tag"       validate_image_ref harbor.local:5000/a/b:1
check "digest"                       validate_image_ref "nvcr.io/nvidia/x@sha256:$(printf 'a%.0s' {1..64})"
check "docker hub short name"        validate_image_ref rancher/rancher:v2.14.3
check "reject bare word"             not validate_image_ref driver
check "reject untagged"              not validate_image_ref nvcr.io/nvidia/gpu-operator
check "reject untagged with port"    not validate_image_ref harbor.local:5000/a/b
check "reject template leftovers"    not validate_image_ref '{{ .Values.image }}'
check "reject empty tag"             not validate_image_ref quay.io/x/y:
check "reject :latest"               not validate_image_ref ghcr.io/hauler-dev/library/busybox:latest
check "reject :stable"               not validate_image_ref ghcr.io/x/y:stable

echo "templates"
printf 'a: ${FOO}\nb: "${AIRGAP_REGISTRY}"\nc: ${UNSET_VAR_X}\n' > "${TMP}/t.yaml"
export FOO=bar
check "build template substitutes set vars"   eq "$(render_build_template "${TMP}/t.yaml" | sed -n 1p)" "a: bar"
check "build template keeps AIRGAP_*"         eq "$(render_build_template "${TMP}/t.yaml" | sed -n 2p)" 'b: "${AIRGAP_REGISTRY}"'
check "build template keeps unset vars"       eq "$(render_build_template "${TMP}/t.yaml" | sed -n 3p)" 'c: ${UNSET_VAR_X}'
printf 'r: "${AIRGAP_REGISTRY}/x"\n' > "${TMP}/a.yaml"
check "airgap template substitutes"           eq "$(AIRGAP_REGISTRY=reg.local/p render_airgap_template "${TMP}/a.yaml")" 'r: "reg.local/p/x"'
check "airgap template fails on unset vars"   not bash -c "source '${AIRGAP_ROOT}/lib/common.sh'; unset AIRGAP_REGISTRY; render_airgap_template '${TMP}/a.yaml'"

echo "discovery ignores install-time overrides"
printf 'global:\n  imageRegistry: "${AIRGAP_REGISTRY}"\n  other: keep\n' > "${TMP}/v.yaml"
out="$(yq 'del(.. | select(tag == "!!str" and test("\$\{AIRGAP_")))' "${TMP}/v.yaml")"
check "AIRGAP_* keys removed"  not grep -q imageRegistry <<<"${out}"
check "other keys kept"        grep -q 'other: keep' <<<"${out}"

echo "repository aliases"
cat > "${TMP}/rm.yaml" <<'EOF'
components:
  helm:
    repositories:
      - {name: some-oci, url: "oci://registry.example.com/team/charts"}
      - {name: some-http, url: "https://charts.example.com/stable"}
EOF
export AIF_RELEASE_MANIFEST_FILE="${TMP}/rm.yaml"
check "app collection keeps upstream path"    eq "$(repo_mirror_path application-collection)" charts
check "suse registry keeps upstream path"     eq "$(repo_mirror_path suse-ai-registry)" ai/charts
check "nvidia sources share one mirror path"  eq "$(repo_mirror_path nvidia-blueprints)" "$(repo_mirror_path nvidia)"
check "unknown OCI alias: path without host"  eq "$(repo_mirror_path some-oci)" team/charts
check "unknown HTTP alias: helm-charts/<alias>" eq "$(repo_mirror_path some-http)" helm-charts/some-http
check "unknown alias fails"                   not bash -c "source '${AIRGAP_ROOT}/lib/common.sh'; source '${AIRGAP_ROOT}/lib/sources.sh'; repo_url does-not-exist"
check "settings section mapping"              eq "$(settings_section_for_alias nvidia-blueprints)" nvidia
unset AIF_RELEASE_MANIFEST_FILE

echo "image layouts"
check "flat: ref unchanged"                    eq "$(IMAGE_PREFIX='' image_store_ref ghcr.io/suse/aif-ui:2.4.0)" ghcr.io/suse/aif-ui:2.4.0
check "flat + prefix: host dropped"            eq "$(IMAGE_PREFIX=aif-images MIRROR_LAYOUT=flat image_store_ref ghcr.io/suse/aif-ui:2.4.0)" aif-images/suse/aif-ui:2.4.0
check "host-prefixed: host kept"               eq "$(IMAGE_PREFIX=aif-images MIRROR_LAYOUT=host-prefixed image_store_ref ghcr.io/suse/aif-ui:2.4.0)" aif-images/ghcr.io/suse/aif-ui:2.4.0
check "host-prefixed: docker hub short name"   eq "$(IMAGE_PREFIX=aif-images MIRROR_LAYOUT=host-prefixed image_store_ref rancher/rancher:v2.15.3)" aif-images/docker.io/rancher/rancher:v2.15.3
check "host-prefixed: docker hub library"      eq "$(IMAGE_PREFIX=aif-images MIRROR_LAYOUT=host-prefixed image_store_ref busybox:1.37)" aif-images/docker.io/library/busybox:1.37
check "host-prefixed: index.docker.io"         eq "$(IMAGE_PREFIX=aif-images MIRROR_LAYOUT=host-prefixed image_store_ref index.docker.io/rancher/shell:v1)" aif-images/docker.io/rancher/shell:v1
check "host-prefixed: registry with port"      eq "$(IMAGE_PREFIX=p MIRROR_LAYOUT=host-prefixed image_store_ref harbor.local:5000/a/b:1)" p/harbor.local:5000/a/b:1
digest_ref="a.io/x@sha256:$(printf 'a%.0s' {1..64})"
check "digest refs rejected with a prefix"     not env IMAGE_PREFIX=aif-images bash -c "source '${AIRGAP_ROOT}/lib/common.sh'; source '${AIRGAP_ROOT}/lib/component.sh'; validate_image_ref '${digest_ref}'"
check "digest refs accepted without a prefix"  validate_image_ref "${digest_ref}"
chk_defaults() { bash -c "AIRGAP_ROOT='${AIRGAP_ROOT}'; source '${AIRGAP_ROOT}/lib/common.sh'; $1; load_defaults"; }
check "host-prefixed needs IMAGE_PREFIX"       not chk_defaults 'export MIRROR_LAYOUT=host-prefixed IMAGE_PREFIX='
check "IMAGE_PREFIX must not look like a host" not chk_defaults 'export MIRROR_LAYOUT=host-prefixed IMAGE_PREFIX=ghcr.io/x'
check "unknown layout rejected"                not chk_defaults 'export MIRROR_LAYOUT=weird'
check "valid layout accepted"                  chk_defaults 'export MIRROR_LAYOUT=host-prefixed IMAGE_PREFIX=aif-images'

echo "harbor projects"
hauler() { # stub for `hauler store info -o json`
  [[ "$*" == *"store info"* ]] || return 1
  cat <<'JSON'
{"artifacts":[
 {"reference":"ghcr.io/aif-images/ghcr.io/suse/aif-ui:2.4.0","type":"image"},
 {"reference":"aif-system/aif-operator:2.4.0","type":"chart"},
 {"reference":"hauler/aif-release-manifest-2.4.0.yaml:latest","type":"file"},
 {"reference":"ghcr.io/suse/aif-operator:2.4.0","type":"image"},
 {"reference":"aif-images/ghcr.io/suse/aif-ui:2.4.0","type":"sigs"}]}
JSON
}
hauler_bin() { echo hauler; }
export STORE_DIR="${TMP}/store"
check "projects: first path elements (prefixed/flat/chart/file)" eq "$(store_projects '' | tr '\n' ' ')" "aif-images aif-system hauler suse "
check "projects: registry path prefix wins"    eq "$(store_projects 'aif/sub' | tr '\n' ' ')" "aif "
unset -f hauler hauler_bin
calls="${TMP}/curl.calls"; : > "${calls}"
curl() { printf '%s\n' "$*" >> "${calls}"; case "$*" in *'"aif-system"'*) printf 409 ;; *) printf 201 ;; esac; }
check "create projects: 201 and 409 are fine"  create_harbor_projects harbor.test admin s3cret /tmp/ca https aif-images aif-system
check "create projects: authenticated POST"    grep -q -- '-u admin:s3cret .*https://harbor.test/api/v2.0/projects' "${calls}"
check "create projects: private + CA"          grep -q -- '--cacert /tmp/ca .*"public":false' "${calls}"
curl() { printf 403; }
check "create projects: other codes fail"      not bash -c "source '${AIRGAP_ROOT}/lib/common.sh'; source '${AIRGAP_ROOT}/lib/registry.sh'; $(declare -f curl); create_harbor_projects h u p '' https x"
unset -f curl

echo "publish with a private CA"
fakebin="${TMP}/fakebin"; mkdir -p "${fakebin}"
cat > "${fakebin}/hauler" <<'FAKE'
#!/usr/bin/env bash
# records the arguments and the CA variable of `store copy`
case "$*" in *"store copy"*) printf 'ARGS=%s\nSSL_CERT_FILE=%s\n' "$*" "${SSL_CERT_FILE:-}" >> "${FAKE_LOG}" ;; esac
exit 0
FAKE
chmod +x "${fakebin}/hauler"
echo ca > "${TMP}/pub-ca.crt"
export FAKE_LOG="${TMP}/fake-hauler.log"; : > "${FAKE_LOG}"
env HAULER="${fakebin}/hauler" STORE_DIR="${TMP}/pub-store" AIRGAP_ROOT="${AIRGAP_ROOT}" \
  "${AIRGAP_ROOT}/aif-airgap" publish harbor.test --ca-file "${TMP}/pub-ca.crt" >/dev/null 2>&1 || true
check "publish: CA goes in via SSL_CERT_FILE"    grep -q "SSL_CERT_FILE=${TMP}/pub-ca.crt" "${FAKE_LOG}"
check "publish: no unsupported --ca-file flag"   bash -c "! grep -q -- '--ca-file' '${FAKE_LOG}'"
check "publish: copies to registry://harbor.test" grep -q 'registry://harbor.test' "${FAKE_LOG}"

echo "rate-limit handling (fake hauler)"
rl="${TMP}/rl"; mkdir -p "${rl}"
cat > "${rl}/hauler" <<'FAKE'
#!/usr/bin/env bash
# behaviour: FAKE_MODE=once429 (first call is rate-limited), always429, broken, ok
n=$(( $(cat "${FAKE_DIR}/n" 2>/dev/null || echo 0) + 1 )); echo "${n}" > "${FAKE_DIR}/n"
printf 'call %s: %s\n' "${n}" "$*" >> "${FAKE_DIR}/calls"
case "${FAKE_MODE}" in
  once429) if ((n == 1)); then echo 'ERR GET https://dp.apps.rancher.io/v2/x: unexpected status code 429 Too Many Requests' >&2; exit 1; fi ;;
  always429) echo 'ERR GET https://dp.apps.rancher.io/v2/x: unexpected status code 429 Too Many Requests' >&2; exit 1 ;;
  broken) echo 'ERR something else entirely' >&2; exit 1 ;;
esac
echo 'INF processing completed successfully' >&2
FAKE
chmod +x "${rl}/hauler"
eval "$(sed -n '/^sync_manifest() {/,/^}/p' "${AIRGAP_ROOT}/aif-airgap")"
run_sync() { # <mode> -> runs sync_manifest against the fake; prints exit status
  rm -f "${rl}/n" "${rl}/calls" "${rl}/sleeps"
  (
    export FAKE_DIR="${rl}" FAKE_MODE="$1"
    # shellcheck disable=SC2034  # read by sync_manifest, which was eval'd from aif-airgap
    BUILD_DIR="${rl}/b"; STORE_DIR="${rl}/s"; PLATFORM=linux/amd64; SYNC_CONCURRENCY=3; SYNC_ARGS=(--exclude-extras)
    mkdir -p "${BUILD_DIR}"; : > "${BUILD_DIR}/sync.log"
    hauler_bin() { echo "${rl}/hauler"; }; warn() { :; }; sleep() { echo "$1" >> "${rl}/sleeps"; }
    sync_manifest "${rl}/m.yaml" >/dev/null 2>&1; echo $?
  )
}
check "rate limit: a single 429 is survived"                  eq "$(run_sync once429)" 0
check "rate limit: first attempt uses SYNC_CONCURRENCY (-j 3)" grep -q 'call 1:.* -j 3 ' "${rl}/calls"
check "rate limit: the retry drops to one download (-j 1)"     grep -q 'call 2:.* -j 1 ' "${rl}/calls"
check "rate limit: waited 30 s before the retry"               eq "$(cat "${rl}/sleeps")" 30
check "rate limit: extra arguments are passed on"              grep -q 'call 2:.*--exclude-extras' "${rl}/calls"
check "rate limit: persistent 429 gives up after 4 attempts"   eq "$(run_sync always429)" 1
check "rate limit: ... having made exactly 4 calls"            eq "$(wc -l < "${rl}/calls")" 4
check "rate limit: ... waiting 30, 60 and 90 seconds"          eq "$(tr '\n' ' ' < "${rl}/sleeps")" "30 60 90 "
check "other failures are not retried"                         eq "$(run_sync broken)" 1
check "... they fail after a single call, without waiting"     bash -c "[[ \$(wc -l < '${rl}/calls') == 1 && ! -s '${rl}/sleeps' ]]"
check "success needs no retry"                                 eq "$(run_sync ok)" 0

echo "sync failure explanation"
sf="${TMP}/sf"; mkdir -p "${sf}/components/aif-blueprints"
printf 'dp.apps.rancher.io/containers/vllm-openai:0.19.0\tchart vllm 0.1.10, values simple-chatbot-with-rag-vllm-1.0.0--0-vllm.yaml\n' > "${sf}/components/aif-blueprints/image-sources.tsv"
cat > "${sf}/missing.log" <<'LOG'
2026-12-16 12:16:39 ERR error (attempt 1/3)... fetching descriptor for "dp.apps.rancher.io/containers/vllm-openai:0.19.0": GET https://dp.apps.rancher.io/v2/containers/vllm-openai/manifests/0.19.0: MANIFEST_UNKNOWN: manifest unknown image=dp.apps.rancher.io/containers/vllm-openai:0.19.0
2026-12-16 12:16:50 ERR error (attempt 1/3)... context canceled image=dp.apps.rancher.io/containers/vllm-openai:0.13.0-5.3
Error: operation unsuccessful after 3 attempts: fetching descriptor for "dp.apps.rancher.io/containers/vllm-openai:0.19.0": GET https://dp.apps.rancher.io/v2/containers/vllm-openai/manifests/0.19.0: MANIFEST_UNKNOWN: manifest unknown
LOG
explained="$(explain_sync_failure "${sf}/missing.log" "${sf}" 2>&1)" && rc=0 || rc=$?
check "explain: recognises a missing image"                eq "${rc}" 0
check "explain: names the missing image"                   grep -q 'vllm-openai:0.19.0$' <<<"${explained}"
check "explain: ignores the collateral 'context canceled' image" bash -c "! grep -q '0.13.0-5.3' <<<'${explained}'"
check "explain: names the blueprint values that pin it"    grep -q 'simple-chatbot-with-rag-vllm-1.0.0' <<<"${explained}"
check "explain: names the component to put the exclusion in" grep -q 'components/aif-blueprints/exclude-images.txt' <<<"${explained}"
pattern="$(grep -oE "exclude-image '[^']+'" <<<"${explained}" | head -n1 | sed -E "s/^exclude-image '(.*)'$/\1/")"
check "explain: the suggested pattern excludes exactly that image" bash -c "grep -qE '${pattern}' <<<'dp.apps.rancher.io/containers/vllm-openai:0.19.0' && ! grep -qE '${pattern}' <<<'dp.apps.rancher.io/containers/vllm-openai:0.19.0-5.20'"
printf '2026 ERR error ... GET https://dp.apps.rancher.io/v2/x/manifests/1: UNAUTHORIZED: authentication required\n' > "${sf}/auth.log"
check "explain: credential refusal points to login"        bash -c "source '${AIRGAP_ROOT}/lib/registry.sh'; explain_sync_failure '${sf}/auth.log' '${sf}' 2>&1 | grep -q 'aif-airgap login'"
printf '%s\n' '2026-12-16 ERR error (attempt 3/3)... fetching descriptor for "dp.apps.rancher.io/containers/minio:1": GET https://dp.apps.rancher.io/v2/containers/minio/manifests/1: unexpected status code 429 Too Many Requests' > "${sf}/429.log"
check "explain: rate limit is recognised and says what to do" bash -c "source '${AIRGAP_ROOT}/lib/registry.sh'; out=\$(explain_sync_failure '${sf}/429.log' '${sf}' 2>&1); grep -q 'rate-limiting' <<<\"\$out\" && grep -q 'SYNC_CONCURRENCY=1' <<<\"\$out\" && grep -q 'dp.apps.rancher.io' <<<\"\$out\""
check "explain: a 429 is not reported as a missing image"   bash -c "source '${AIRGAP_ROOT}/lib/registry.sh'; ! explain_sync_failure '${sf}/429.log' '${sf}' 2>&1 | grep -q 'does not exist'"
printf 'something unrelated broke\n' > "${sf}/other.log"
check "explain: unknown failures are left to the raw log"  bash -c "source '${AIRGAP_ROOT}/lib/registry.sh'; ! explain_sync_failure '${sf}/other.log' '${sf}' >/dev/null 2>&1"

echo "disk space and temp directory"
check "tmp: temporary data goes next to the toolkit, not into /tmp" eq "$(env -u AIF_TMPDIR -u TMPDIR bash -c "AIRGAP_ROOT=/opt/tk; source '${AIRGAP_ROOT}/lib/common.sh'; load_defaults; echo \"\${TMPDIR}\"")" /opt/tk/.tmp
check "tmp: AIF_TMPDIR overrides it"                          eq "$(bash -c "AIRGAP_ROOT=/opt/tk; AIF_TMPDIR=/big/disk; source '${AIRGAP_ROOT}/lib/common.sh'; load_defaults; echo \"\${TMPDIR}\"")" /big/disk
check "disk: free_bytes returns a number for an existing path" bash -c "source '${AIRGAP_ROOT}/lib/common.sh'; [[ \$(free_bytes '${TMP}') =~ ^[0-9]+\$ ]]"
check "disk: free_bytes works for a path that does not exist yet" bash -c "source '${AIRGAP_ROOT}/lib/common.sh'; [[ \$(free_bytes '${TMP}/not/yet/there') =~ ^[0-9]+\$ ]]"
check "disk: a small requirement passes"                      bash -c "source '${AIRGAP_ROOT}/lib/common.sh'; require_free_space '${TMP}' 1024 'a test'"
check "disk: an impossible requirement is refused, with numbers" fails_with 'needs about .* GB free .* only .* GB is available' bash -c "source '${AIRGAP_ROOT}/lib/common.sh'; require_free_space '${TMP}' 99999999999999999 'loading this haul'"
check "disk: gb formats bytes"                                eq "$(bash -c "source '${AIRGAP_ROOT}/lib/common.sh'; gb 30064771072")" "28.0 GB"
check "disk: fs_id is the same for a path and its parent"     eq "$(bash -c "source '${AIRGAP_ROOT}/lib/common.sh'; fs_id '${TMP}/x/y'")" "$(bash -c "source '${AIRGAP_ROOT}/lib/common.sh'; fs_id '${TMP}'")"

echo "image exclusion"
ex="${TMP}/ex"; mkdir -p "${ex}/comp"
printf '# comment\nfrom-file\\.pattern$   # trailing comment\n\n' > "${ex}/comp/exclude-images.txt"
check "exclusion: file patterns lose comments and blank lines" eq "$(exclude_patterns "${ex}/comp" | tr '\n' ' ')" 'from-file\.pattern$ '
check "exclusion: EXCLUDE_IMAGES adds space- and newline-separated patterns" eq "$(EXCLUDE_IMAGES=$'a\\.b$ c\nd' exclude_patterns "${ex}/comp" | tr '\n' ' ')" 'from-file\.pattern$ a\.b$ c d '
check "exclusion: nothing configured gives no patterns"       eq "$(exclude_patterns "${ex}/none" | wc -l)" 0
run_render() { # <extra aif-airgap args...> -> images.lst of extra-images, offline
  env -u HAULER BUILD_DIR="${ex}/b" CACHE_DIR="${TMP}/exc-cache" EXTRA_IMAGES='dp.apps.rancher.io/containers/vllm-openai:0.19.0,dp.apps.rancher.io/containers/vllm-openai:0.19.0-5.20,registry.suse.com/bci/bci-base:15.7' \
    "${AIRGAP_ROOT}/aif-airgap" "$@" -c extra-images render >/dev/null 2>&1; cat "${ex}/b/components/extra-images/images.lst"
}
check "exclusion: no option, nothing skipped"                 eq "$(run_render | wc -l)" 3
check "exclusion: --exclude-image skips exactly the matching image" eq "$(run_render --exclude-image 'containers/vllm-openai:0\.19\.0$' | tr '\n' ' ')" 'dp.apps.rancher.io/containers/vllm-openai:0.19.0-5.20 registry.suse.com/bci/bci-base:15.7 '
check "exclusion: ... and records why"                        grep -q 'vllm-openai:0.19.0	excluded by' "${ex}/b/components/extra-images/images.rejected"
check "exclusion: the option can be repeated"                 eq "$(run_render --exclude-image 'bci-base' --exclude-image '0\.19\.0$' | tr '\n' ' ')" 'dp.apps.rancher.io/containers/vllm-openai:0.19.0-5.20 '
check "exclusion: --exclude-image needs a pattern"            fails_with 'needs a pattern' env -u HAULER "${AIRGAP_ROOT}/aif-airgap" --exclude-image
explained_flag="$(explain_sync_failure "${sf}/missing.log" "${sf}" 2>&1 | grep -F -e "--exclude-image 'containers/vllm-openai:0\.19\.0\$'" || true)"
check "exclusion: the explanation suggests the option"        test -n "${explained_flag}"

echo "configure (fixture build)"
fx="${TMP}/fx"; mkdir -p "${fx}/build/components/demo/values" "${fx}/ca"
printf 'demo\n' > "${fx}/build/components.txt"
printf 'ghcr.io\nregistry.suse.com\ndocker.io\n' > "${fx}/build/upstream-registries.txt"
cat > "${fx}/build/components/demo/values/demo.yaml" <<'YAML'
global:
  imageRegistry: "${AIRGAP_IMAGE_REGISTRY}"
host: "${AIRGAP_REGISTRY_HOST}"
YAML
printf 'helm_install demo demo-ns charts/demo 1.0.0 values/demo.yaml\n' > "${fx}/build/components/demo/install.sh"
echo dummy-ca > "${fx}/ca/ca.crt"; printf 'topsecret\n' > "${fx}/pass.txt"
conf() { # <name> <layout> <prefix> <registry> [extra args...]
  local name="$1" layout="$2" prefix="$3" registry="$4"; shift 4
  env AIRGAP_ROOT="${AIRGAP_ROOT}" BUILD_DIR="${fx}/build" OUT_DIR="${fx}/out-${name}" MIRROR_LAYOUT="${layout}" IMAGE_PREFIX="${prefix}" \
    "${AIRGAP_ROOT}/aif-airgap" configure "${registry}" "$@"
}
conf lab host-prefixed aif-images harbor.test --ca-file "${fx}/ca/ca.crt" --registry-user admin --registry-password-file "${fx}/pass.txt" >/dev/null 2>&1 || true
o="${fx}/out-lab"
check "lab: configure succeeds"                test -f "${o}/registries.yaml"
check "lab: ghcr mirror rewrites to prefix/host" grep -qF '"^(.*)$": "aif-images/ghcr.io/$1"' "${o}/registries.yaml"
check "lab: docker.io mirror keeps its host"   grep -qF '"^(.*)$": "aif-images/docker.io/$1"' "${o}/registries.yaml"
check "lab: registry auth in registries.yaml"  grep -q 'username: "admin"' "${o}/registries.yaml"
check "lab: CA in registries.yaml"             grep -q 'ca_file: "/etc/rancher/rke2/airgap-ca.crt"' "${o}/registries.yaml"
check "lab: registries.yaml is 0600"           eq "$(stat -c %a "${o}/registries.yaml")" 600
check "lab: registry-auth.env is 0600"         eq "$(stat -c %a "${o}/registry-auth.env")" 600
check "lab: password not in airgap.env"        not grep -q topsecret "${o}/airgap.env"
check "lab: password not in install.sh"        not grep -q topsecret "${o}/install.sh"
check "lab: fail-closed config written"        grep -q '^disable-default-registry-endpoint: true' "${o}/rke2-airgap-config.yaml"
check "lab: values get the image registry"     grep -q 'imageRegistry: "harbor.test/aif-images"' "${o}/values/demo.yaml"
check "lab: install.sh is valid bash"          bash -n "${o}/install.sh"
conf flatpath flat '' harbor.test/aif >/dev/null 2>&1 || true
check "flat + path prefix: rewrite to prefix"  grep -qF '"^(.*)$": "aif/$1"' "${fx}/out-flatpath/registries.yaml"
check "flat + path prefix: image registry"     grep -q 'imageRegistry: "harbor.test/aif"' "${fx}/out-flatpath/values/demo.yaml"
check "no credentials: no auth env file"       test ! -e "${fx}/out-flatpath/registry-auth.env"
conf flat flat '' harbor.test >/dev/null 2>&1 || true
check "flat, no prefix: no rewrite"            not grep -q rewrite "${fx}/out-flat/registries.yaml"
conf both flat aif-images harbor.test/proj >/dev/null 2>&1 || true
check "flat + prefix + path: both applied"     grep -qF '"^(.*)$": "proj/aif-images/$1"' "${fx}/out-both/registries.yaml"
check "user without password file is rejected" not conf bad flat '' harbor.test --registry-user admin

if [[ "${ONLINE:-0}" == "1" ]]; then
  echo "blueprints from aif-operator ${AIF_VERSION} (online)"
  export COMPONENT_OUT="${TMP}/comp" COMPONENT_DIR="${TMP}"
  mkdir -p "${COMPONENT_OUT}/.state" "${COMPONENT_OUT}/values"
  : > "${COMPONENT_OUT}/.state/charts.tsv"
  add_blueprint_charts '^(application-collection|suse-ai-registry)$'
  check "aliases collected"                   eq "$(chart_aliases | tr '\n' ' ')" "application-collection suse-ai-registry "
  check "ollama chart collected"              grep -qP '^application-collection\tollama\t' "${COMPONENT_OUT}/.state/charts.tsv"
  check "litellm from SUSE registry"          grep -qP '^suse-ai-registry\tlitellm\t' "${COMPONENT_OUT}/.state/charts.tsv"
  check "no NVIDIA charts in SUSE set"        not grep -q '^nvidia' "${COMPONENT_OUT}/.state/charts.tsv"
  check "blueprint values carry the image"    grep -rq 'containers/ollama' "${COMPONENT_OUT}/values"
fi

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
((fail == 0))
