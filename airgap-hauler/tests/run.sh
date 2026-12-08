#!/usr/bin/env bash
# Tests for the aif-airgap library. Offline by default; ONLINE=1 also runs
# tests that pull the (public) aif-operator chart from ghcr.io.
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
