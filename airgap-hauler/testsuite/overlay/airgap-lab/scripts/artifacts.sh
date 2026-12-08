#!/usr/bin/env bash
# aif-airgap payload shim: drop-in replacement for airgap-lab/scripts/artifacts.sh.
#
# The air-gap lab (suse-ai-stack, branch suseai-882-air-gap-spike) talks to its payload through
# exactly this script: `artifacts.sh export|import|mirror --manifest M --bundle B --profile P`.
# This version fills the bundle and Harbor with aif-airgap (Hauler) instead of skopeo/helm, so the
# lab's own configure, isolate, install, suse-apps and verify phases judge the aif-airgap output.
#
#   export  (controller, connected)  aif-airgap build -> bundle directory in the lab's format
#   import  (services node, inside the VPC)  aif-airgap load + publish into Harbor, then verify
#   mirror  export + import
#
# Installed into a *disposable worktree* of the spike branch by `testsuite/bin/hauler-lab prepare`.
# Never edit the spike checkout itself. Do not use this file without that worktree.
#
# Environment (same names as the original script):
#   HARBOR_REGISTRY, HARBOR_USERNAME, HARBOR_PASSWORD, HARBOR_CA_FILE
#   APPCO_USERNAME/PASSWORD, SUSE_REGISTRY_USERNAME/PASSWORD, NGC_USERNAME/PASSWORD, DOCKERHUB_USERNAME/PASSWORD
# Additional:
#   HAULER_TOOLKIT_DIR      airgap-hauler/ directory (export only; the bundle carries its own copy)
#   HAULER_LAB_WORK         work directory for stores and builds (default: $HAULER_TOOLKIT_DIR/testsuite/work)
#   HAULER_LAB_CACHE        download cache for charts and tools (default: $HAULER_LAB_WORK/cache)
#   HAULER_LAB_COMPONENTS   override the profile's component list (tests)
#   HAULER_LAB_PLAIN_HTTP=true, HAULER_LAB_CREATE_PROJECTS=false   (tests against a plain local registry)
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
lab_dir="$(cd "${script_dir}/.." && pwd)"
operation="${1:-}"
shift || true
case "${operation}" in -h|--help|help) operation=help ;; esac

manifest="${lab_dir}/artifacts.yml"
bundle="${lab_dir}/bundles/current"
profile="suse"
profile_was_set=false

usage() {
  printf '%s\n' \
    "Usage: $0 <export|import|mirror> [--manifest FILE] [--bundle DIR] [--profile core|suse]" \
    "" \
    "aif-airgap payload (see testsuite/README.md). Profiles chatbot, vendor and all are not supported." \
    "Destination variables: HARBOR_REGISTRY, HARBOR_USERNAME, HARBOR_PASSWORD; optional HARBOR_CA_FILE" \
    "Source variables: APPCO_USERNAME/PASSWORD, SUSE_REGISTRY_USERNAME/PASSWORD, NGC_*, DOCKERHUB_*" \
    "Export needs HAULER_TOOLKIT_DIR (the airgap-hauler directory)."
}

fail() { printf 'artifacts.sh (aif-airgap payload): %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --manifest) manifest=$2; shift 2 ;;
    --bundle) bundle=$2; shift 2 ;;
    --profile) profile=$2; profile_was_set=true; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
done
[[ "${operation}" != help ]] || { usage; exit 0; }
[[ "${operation}" == export || "${operation}" == import || "${operation}" == mirror ]] || { usage >&2; exit 2; }
case "${profile}" in
  core|suse) ;;
  chatbot|vendor|all) fail "profile '${profile}' is not supported by the aif-airgap payload (supported: core, suse)" ;;
  *) printf 'Unsupported profile: %s\n' "${profile}" >&2; exit 2 ;;
esac
for command_name in sha256sum yq curl; do
  command -v "${command_name}" >/dev/null || fail "required command not found: ${command_name}"
done

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

# ---------------------------------------------------------------------------------------------
# export
# ---------------------------------------------------------------------------------------------
export_bundle() {
  : "${HAULER_TOOLKIT_DIR:?Set HAULER_TOOLKIT_DIR to the airgap-hauler directory}"
  local toolkit="${HAULER_TOOLKIT_DIR}"
  [[ -x "${toolkit}/aif-airgap" ]] || fail "aif-airgap not found in ${toolkit}"
  [[ -f "${manifest}" ]] || fail "manifest not found: ${manifest}"
  command -v helm >/dev/null || fail "required command not found: helm"

  # The lab can build AIF from a source checkout (docker-daemon images). Hauler cannot.
  if [[ "$(yq -r '[.spec.images[]? | select((.sourceTransport // "docker") == "docker-daemon")] | length' "${manifest}")" != 0 ]]; then
    fail "the manifest builds images from an AIF source checkout (AIF_SOURCE_DIR); the aif-airgap payload only mirrors published releases"
  fi

  local profile_env="${toolkit}/testsuite/profiles/${profile}.env"
  [[ -f "${profile_env}" ]] || fail "no profile definition: ${profile_env}"
  # HAULER_PROFILE_DIR is read by the profile file (see profiles/suse.env).
  # shellcheck disable=SC2034
  local HAULER_PROFILE_DIR="${toolkit}/testsuite/profiles" HAULER_PROFILE_COMPONENTS=""
  set -a
  # shellcheck disable=SC1090
  source "${profile_env}"
  set +a
  local components="${HAULER_LAB_COMPONENTS:-${HAULER_PROFILE_COMPONENTS}}"
  # Discover application images with the values of the lab's own Blueprints.
  # shellcheck disable=SC1091
  source "${toolkit}/testsuite/lib/fixture-values.sh"
  fixture_values "${lab_dir}/fixtures/blueprints" "${tmp}/fixture-values"
  export EXTRA_APPS_VALUES_DIR="${tmp}/fixture-values"
  [[ -n "${components}" ]] || fail "profile ${profile} defines no components"

  local work="${HAULER_LAB_WORK:-${toolkit}/testsuite/work}"
  mkdir -p "${work}"
  export BUILD_DIR="${work}/build-${profile}" STORE_DIR="${work}/store-${profile}" \
         DIST_DIR="${work}/dist-${profile}" CACHE_DIR="${HAULER_LAB_CACHE:-${work}/cache}"
  mkdir -p "${CACHE_DIR}"

  # Source registry credentials go into a private config directory, not into the user's own.
  # shellcheck disable=SC1091
  source "${toolkit}/testsuite/lib/source-logins.sh"
  source_logins "${toolkit}" "${tmp}"

  printf 'aif-airgap export: profile %s, components %s\n' "${profile}" "${components}"
  rm -rf "${DIST_DIR}"
  "${toolkit}/aif-airgap" --config "${toolkit}/lab/airgap.lab.conf" -c "${components}" build --no-archive

  # The lab expects its own bundle layout around the payload: move ours into place and add the
  # metadata files the lab's playbooks and setup script look for.
  local built
  built="$(find "${DIST_DIR}" -mindepth 1 -maxdepth 1 -type d | head -n1)"
  [[ -n "${built}" ]] || fail "aif-airgap produced no bundle directory in ${DIST_DIR}"
  rm -rf "${bundle}"
  mkdir -p "$(dirname "${bundle}")"
  mv "${built}" "${bundle}"
  cp -- "${manifest}" "${bundle}/ARTIFACTS.yaml"
  {
    printf 'profile=%s\n' "${profile}"
    printf 'manifest_sha256=%s\n' "$(sha256sum "${manifest}" | awk '{print $1}')"
    printf 'payload=aif-airgap\n'
    printf 'components=%s\n' "${components}"
  } > "${bundle}/METADATA"
  printf '# aif-airgap payload: images are verified by Hauler; no per-source digest list.\n' > "${bundle}/SOURCE-DIGESTS.txt"
  (cd "${bundle}" && rm -f SHA256SUMS && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
  printf 'Export complete: %s\n' "${bundle}"
}

# ---------------------------------------------------------------------------------------------
# import
# ---------------------------------------------------------------------------------------------
# Every chart and image the bundle should have published, as "<repository> <tag>" lines.
expected_artifacts() {
  local f
  for f in "${bundle}"/build/components/*/hauler/charts.yaml; do
    [[ -f "${f}" ]] || continue
    yq -r '.spec.charts[] | .rewrite + " " + .version' "${f}"
  done
  for f in "${bundle}"/build/components/*/hauler/images.yaml; do
    [[ -f "${f}" ]] || continue
    # With IMAGE_PREFIX every image has a rewrite (the repository in the mirror).
    yq -r '.spec.images[] | (.rewrite // .name) | sub(":([^:/]+)$"; " $1") | select(test(" "))' "${f}"
  done
}

import_bundle() {
  : "${HARBOR_REGISTRY:?Set HARBOR_REGISTRY to the Harbor host[:port]}"
  : "${HARBOR_USERNAME:?Set HARBOR_USERNAME}"
  : "${HARBOR_PASSWORD:?Set HARBOR_PASSWORD}"
  local ca="${HARBOR_CA_FILE:-${lab_dir}/generated/pki/ca.crt}" scheme=https
  [[ "${HAULER_LAB_PLAIN_HTTP:-false}" == true ]] && scheme=http
  [[ "${scheme}" == http || -f "${ca}" ]] || fail "Harbor CA not found: ${ca}"
  [[ -f "${bundle}/SHA256SUMS" && -x "${bundle}/aif-airgap" ]] || fail "not an aif-airgap bundle: ${bundle}"

  local bundled_profile
  bundled_profile="$(awk -F= '$1 == "profile" {print $2}' "${bundle}/METADATA")"
  case "${bundled_profile}" in core|suse) ;; *) fail "bundle has an invalid or missing profile: ${bundled_profile}" ;; esac
  if [[ "${profile_was_set}" == true && "${profile}" != "${bundled_profile}" ]]; then
    fail "requested profile ${profile} does not match bundled profile ${bundled_profile}"
  fi

  export PATH="${bundle}/bin:${PATH}"
  local pwfile="${tmp}/harbor-password"
  ( umask 077; printf '%s' "${HARBOR_PASSWORD}" > "${pwfile}" )
  # The credentials hauler stores must not end up in the root user's own ~/.docker.
  export DOCKER_CONFIG="${tmp}/docker"; mkdir -p "${DOCKER_CONFIG}"

  "${bundle}/aif-airgap" load   # verifies SHA256SUMS first
  local publish=(publish "${HARBOR_REGISTRY}" --registry-user "${HARBOR_USERNAME}" --registry-password-file "${pwfile}")
  if [[ "${scheme}" == http ]]; then publish+=(--plain-http); else publish+=(--ca-file "${ca}"); fi
  [[ "${HAULER_LAB_CREATE_PROJECTS:-true}" == false ]] || publish+=(--create-projects)
  "${bundle}/aif-airgap" "${publish[@]}"

  # Same idea as the original digest check: prove every expected chart and image is in Harbor.
  local repo tag code missing=0 accept
  local curl_opts=(-s -o /dev/null -w '%{http_code}' -u "${HARBOR_USERNAME}:${HARBOR_PASSWORD}")
  [[ "${scheme}" == https ]] && curl_opts+=(--cacert "${ca}")
  accept='application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json'
  while read -r repo tag; do
    [[ -n "${repo}" ]] || continue
    code="$(curl "${curl_opts[@]}" -H "Accept: ${accept}" \
      "${scheme}://${HARBOR_REGISTRY}/v2/${repo}/manifests/${tag}")" || code=000
    if [[ "${code}" != 200 ]]; then
      printf 'Missing in Harbor: %s:%s (HTTP %s)\n' "${repo}" "${tag}" "${code}" >&2
      missing=$((missing + 1))
    fi
  done < <(expected_artifacts | sort -u)
  ((missing == 0)) || fail "${missing} artifact(s) not found in ${HARBOR_REGISTRY} after publishing"
  printf 'Import complete: %s\n' "${HARBOR_REGISTRY}"
}

case "${operation}" in
  export) export_bundle ;;
  import) import_bundle ;;
  mirror) export_bundle; import_bundle ;;
esac
