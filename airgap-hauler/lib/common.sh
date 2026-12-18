# shellcheck shell=bash
# Common helpers: logging, configuration, templating.
# Sourced by aif-airgap and by component generators.

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
if [[ -t 2 ]]; then
  _C_RED=$'\e[31m' _C_YEL=$'\e[33m' _C_BLU=$'\e[34m' _C_GRN=$'\e[32m' _C_OFF=$'\e[0m'
else
  _C_RED='' _C_YEL='' _C_BLU='' _C_GRN='' _C_OFF=''
fi

log()  { printf '%s==>%s %s\n' "${_C_BLU}" "${_C_OFF}" "$*" >&2; }
ok()   { printf '%s ok%s %s\n' "${_C_GRN}" "${_C_OFF}" "$*" >&2; }
warn() { printf '%sWARN%s %s\n' "${_C_YEL}" "${_C_OFF}" "$*" >&2; }
die()  { printf '%sERROR%s %s\n' "${_C_RED}" "${_C_OFF}" "$*" >&2; exit 1; }

need() {
  local cmd
  for cmd in "$@"; do
    command -v "${cmd}" >/dev/null 2>&1 || die "required command not found: ${cmd}"
  done
}

need_yq() {
  need yq
  yq --version 2>/dev/null | grep -q 'mikefarah' \
    || die "yq v4 from https://github.com/mikefarah/yq is required (found a different yq)"
}

# ---------------------------------------------------------------------------
# Global defaults. Everything can be overridden in airgap.conf or by flags.
# ---------------------------------------------------------------------------
load_defaults() {
  : "${AIF_VERSION:=2.4.0}"
  : "${AIF_RELEASE_MANIFEST_IMAGE:=ghcr.io/suse/aif-uc-release-manifest:${AIF_VERSION}}"
  : "${AIF_OPERATOR_CHART:=oci://ghcr.io/suse/chart/aif-operator}"
  : "${AIF_UI_CHART:=oci://ghcr.io/suse/chart/aif-ui}"

  : "${HAULER_VERSION:=2.1.2}"
  : "${HELM_VERSION:=4.3.1}"
  : "${PLATFORM:=linux/amd64}"
  : "${COMPONENTS:=}"            # empty = all components with DEFAULT=true
  : "${EXCLUDE_EXTRAS:=false}"   # true = skip cosign signatures/SBOMs/attestations
  # Artifacts downloaded in parallel. Hauler's default is 5 (plus up to 16 blob writers), which gets
  # rate-limited (HTTP 429) by Application Collection. 1 = one at a time.
  : "${SYNC_CONCURRENCY:=3}"
  # Image references (extended regular expressions, separated by spaces or newlines) that are not
  # mirrored, for every component. Also settable with the global option --exclude-image.
  : "${EXCLUDE_IMAGES:=}"
  # Hauler unpacks a haul into a temporary directory first. The OS default, /tmp, is often a RAM disk
  # (Amazon Linux: a few GB) that a multi-GB haul cannot fit into. Keep temporary data on the same disk
  # as the toolkit. TMPDIR is what Hauler (a Go program) and the other tools honour.
  : "${AIF_TMPDIR:=${AIRGAP_ROOT}/.tmp}"
  export TMPDIR="${AIF_TMPDIR}"
  : "${CHUNK_SIZE:=}"            # e.g. 4G to split the haul for removable media
  : "${HAUL_NAME:=aif-airgap-${AIF_VERSION}}"

  : "${BUILD_DIR:=${AIRGAP_ROOT}/build}"
  : "${STORE_DIR:=${AIRGAP_ROOT}/store}"
  : "${DIST_DIR:=${AIRGAP_ROOT}/dist}"
  : "${CACHE_DIR:=${BUILD_DIR}/.cache}"
  : "${OUT_DIR:=${AIRGAP_ROOT}/out}"

  # Where images live in the mirror (see docs/AWS-LAB.md):
  #   flat           <registry>/<repo>:<tag>            (default; host dropped)
  #   host-prefixed  <registry>/<IMAGE_PREFIX>/<host>/<repo>:<tag>
  # IMAGE_PREFIX (e.g. a Harbor project such as "aif-images") is prepended to every
  # image path. Required for host-prefixed: its first element must not look like a
  # registry host, or Hauler would strip it.
  : "${MIRROR_LAYOUT:=flat}"
  : "${IMAGE_PREFIX:=}"
  IMAGE_PREFIX="${IMAGE_PREFIX%/}"
  : "${REPOSITORIES_CONF:=${AIRGAP_ROOT}/repositories.conf}"
  case "${MIRROR_LAYOUT}" in flat|host-prefixed) ;; *) die "MIRROR_LAYOUT must be flat or host-prefixed" ;; esac
  if [[ "${MIRROR_LAYOUT}" == host-prefixed && -z "${IMAGE_PREFIX}" ]]; then
    die "MIRROR_LAYOUT=host-prefixed requires IMAGE_PREFIX (e.g. aif-images)"
  fi
  if [[ -n "${IMAGE_PREFIX}" ]]; then
    local first="${IMAGE_PREFIX%%/*}"
    if [[ "${first}" == *.* || "${first}" == *:* || "${first}" == localhost ]]; then
      die "IMAGE_PREFIX '${IMAGE_PREFIX}': first element must not look like a registry host"
    fi
  fi

  TARGET_OS="${PLATFORM%%/*}"
  TARGET_ARCH="${PLATFORM#*/}"
  TARGET_ARCH="${TARGET_ARCH%%/*}"

  export AIF_VERSION AIF_RELEASE_MANIFEST_IMAGE AIF_OPERATOR_CHART AIF_UI_CHART \
    HAULER_VERSION HELM_VERSION PLATFORM COMPONENTS EXCLUDE_EXTRAS SYNC_CONCURRENCY EXCLUDE_IMAGES AIF_TMPDIR CHUNK_SIZE HAUL_NAME \
    MIRROR_LAYOUT IMAGE_PREFIX REPOSITORIES_CONF BUILD_DIR STORE_DIR DIST_DIR CACHE_DIR OUT_DIR TARGET_OS TARGET_ARCH AIRGAP_ROOT
}

load_config() {
  local file="$1"
  if [[ -n "${file}" ]]; then
    [[ -f "${file}" ]] || die "config file not found: ${file}"
    file="$(readlink -f "${file}")"
  elif [[ -f "${AIRGAP_ROOT}/airgap.conf" ]]; then
    file="${AIRGAP_ROOT}/airgap.conf"
  else
    return 0
  fi
  # Export everything the file sets: component settings (RANCHER_IMAGES_TXT,
  # GPU_DRIVER_KERNELS, ...) must reach the component processes.
  set -a
  # shellcheck disable=SC1090
  source "${file}"
  set +a
}

# ---------------------------------------------------------------------------
# Hauler binary: use the one on PATH if it matches HAULER_VERSION, otherwise
# download the pinned release (checksum-verified) into the cache.
# ---------------------------------------------------------------------------
hauler_bin() {
  if [[ -n "${HAULER:-}" ]]; then
    printf '%s' "${HAULER}"
    return
  fi
  local bundled="${AIRGAP_ROOT}/bin/hauler" path
  if [[ -x "${bundled}" ]]; then
    HAULER="${bundled}"
  elif path="$(type -P hauler)" && "${path}" version 2>/dev/null | grep -q "v${HAULER_VERSION}"; then
    # type -P: the binary only. `command -v` would also match the hauler() function below.
    HAULER="${path}"
  else
    local host_arch
    host_arch="$(uname -m)"; host_arch="${host_arch/x86_64/amd64}"; host_arch="${host_arch/aarch64/arm64}"
    HAULER="$(fetch_hauler "linux" "${host_arch}" "${CACHE_DIR}/hauler-${HAULER_VERSION}-${host_arch}")/hauler"
  fi
  export HAULER
  printf '%s' "${HAULER}"
}

# fetch_hauler <os> <arch> <dest-dir> -> prints dest-dir
fetch_hauler() {
  local os="$1" arch="$2" dest="$3"
  if [[ -x "${dest}/hauler" ]]; then
    printf '%s' "${dest}"; return
  fi
  need curl sha256sum tar
  local base="https://github.com/hauler-dev/hauler/releases/download/v${HAULER_VERSION}"
  local tgz="hauler_${HAULER_VERSION}_${os}_${arch}.tar.gz"
  local tmp; tmp="$(mktemp -d)"
  log "downloading hauler v${HAULER_VERSION} (${os}/${arch})"
  curl -sSfL -o "${tmp}/${tgz}" "${base}/${tgz}"
  curl -sSfL -o "${tmp}/checksums.txt" "${base}/hauler_${HAULER_VERSION}_checksums.txt"
  (cd "${tmp}" && grep " ${tgz}\$" checksums.txt | sha256sum -c --quiet) \
    || die "checksum verification failed for ${tgz}"
  mkdir -p "${dest}"
  tar -xzf "${tmp}/${tgz}" -C "${dest}" hauler
  rm -rf "${tmp}"
  printf '%s' "${dest}"
}

# fetch_helm <os> <arch> <dest-dir> -> prints dest-dir
fetch_helm() {
  local os="$1" arch="$2" dest="$3"
  if [[ -x "${dest}/helm" ]]; then
    printf '%s' "${dest}"; return
  fi
  need curl sha256sum tar
  local tgz="helm-v${HELM_VERSION}-${os}-${arch}.tar.gz"
  local tmp; tmp="$(mktemp -d)"
  log "downloading helm v${HELM_VERSION} (${os}/${arch})"
  curl -sSfL -o "${tmp}/${tgz}" "https://get.helm.sh/${tgz}"
  curl -sSfL -o "${tmp}/${tgz}.sha256sum" "https://get.helm.sh/${tgz}.sha256sum"
  (cd "${tmp}" && sha256sum -c --quiet "${tgz}.sha256sum") \
    || die "checksum verification failed for ${tgz}"
  mkdir -p "${dest}"
  tar -xzf "${tmp}/${tgz}" -C "${tmp}"
  mv "${tmp}/${os}-${arch}/helm" "${dest}/helm"
  rm -rf "${tmp}"
  printf '%s' "${dest}"
}

hauler() { "$(hauler_bin)" "$@"; }

# ---------------------------------------------------------------------------
# Templates
#
# Files rendered at *build* time may contain ${VAR} references to any exported
# variable (envsubst semantics, but only for variables that are actually set).
#
# Files rendered at *configure* time (air-gapped side) only resolve
# ${AIRGAP_*} variables, so build-time rendering leaves them untouched.
# ---------------------------------------------------------------------------

# render_build_template <file>: substitute ${VAR} for every set variable that
# is not AIRGAP_* (those are resolved later by `configure`).
render_build_template() {
  local file="$1" line out="" var
  local re='\$\{([A-Za-z_][A-Za-z0-9_]*)\}'
  while IFS= read -r line || [[ -n "${line}" ]]; do
    local rest="${line}" res=""
    while [[ "${rest}" =~ ${re} ]]; do
      var="${BASH_REMATCH[1]}"
      res+="${rest%%"${BASH_REMATCH[0]}"*}"
      if [[ "${var}" != AIRGAP_* && -n "${!var+x}" ]]; then
        res+="${!var}"
      else
        res+="${BASH_REMATCH[0]}"
      fi
      rest="${rest#*"${BASH_REMATCH[0]}"}"
    done
    out+="${res}${rest}"$'\n'
  done < "${file}"
  printf '%s' "${out}"
}

# render_airgap_template <file>: substitute ${AIRGAP_*}; fail on unset ones.
render_airgap_template() {
  local file="$1" line out="" var missing=()
  local re='\$\{(AIRGAP_[A-Za-z0-9_]*)\}'
  while IFS= read -r line || [[ -n "${line}" ]]; do
    local rest="${line}" res=""
    while [[ "${rest}" =~ ${re} ]]; do
      var="${BASH_REMATCH[1]}"
      res+="${rest%%"${BASH_REMATCH[0]}"*}"
      if [[ -n "${!var+x}" ]]; then
        res+="${!var}"
      else
        missing+=("${var}")
        res+="${BASH_REMATCH[0]}"
      fi
      rest="${rest#*"${BASH_REMATCH[0]}"}"
    done
    out+="${res}${rest}"$'\n'
  done < "${file}"
  if ((${#missing[@]})); then
    die "$(basename "${file}"): unset variable(s): $(printf '%s\n' "${missing[@]}" | sort -u | tr '\n' ' ')
       set them in airgap.conf or the environment (see README, 'configure')"
  fi
  printf '%s' "${out}"
}

# Split a comma/space separated list into one item per line.
split_list() { tr ', ' '\n\n' <<<"$*" | sed '/^$/d'; }

# ---------------------------------------------------------------------------
# Disk space
# ---------------------------------------------------------------------------
# free_bytes <path>: bytes available on the filesystem that holds <path> (or its nearest existing parent).
free_bytes() {
  local p="$1"
  while [[ ! -e "${p}" ]]; do p="$(dirname "${p}")"; done
  df --output=avail -B1 "${p}" | tail -n1 | tr -d ' '
}

# fs_id <path>: identifies the filesystem (device) of <path> or its nearest existing parent.
fs_id() {
  local p="$1"
  while [[ ! -e "${p}" ]]; do p="$(dirname "${p}")"; done
  stat -c %d "${p}"
}

# gb <bytes> -> "12.3 GB"
gb() { awk -v b="$1" 'BEGIN { printf "%.1f GB", b / 1073741824 }'; }

# require_free_space <path> <bytes> <what>: dies with a readable message when <path>'s filesystem has
# less than <bytes> available. <what> completes "needs about N GB free to ...".
require_free_space() {
  local path="$1" need="$2" what="$3" have
  have="$(free_bytes "${path}")"
  if ((have < need)); then
    die "not enough disk space: ${what} needs about $(gb "${need}") free on the disk of ${path}, but only $(gb "${have}") is available."
  fi
}
