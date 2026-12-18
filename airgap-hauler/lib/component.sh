# shellcheck shell=bash
# Component API.
#
# A component is a directory below components/ (see docs/ADDING-COMPONENTS.md).
# Generators describe *what* to mirror by calling the helpers below. The core
# then pulls charts, discovers and validates images, and writes plain Hauler
# manifests to build/components/<name>/hauler/.
#
# State files (language-agnostic: a generator may also append to them directly):
#   $COMPONENT_OUT/.state/charts.tsv  alias  name  version  discover(yes|no)  values(comma-separated)
#   $COMPONENT_OUT/.state/images.lst  one image reference per line
#   $COMPONENT_OUT/.state/files.tsv   url-or-path  name
#   $COMPONENT_OUT/install.sh         install fragment (may use ${AIRGAP_*})
#   $COMPONENT_OUT/values/*.yaml      values used for discovery and install

# ---------------------------------------------------------------------------
# Helpers for generators
# ---------------------------------------------------------------------------

# add_chart <alias> <name> <version> [values-file ...]
#   Mirror a chart. Images are discovered by rendering it with the given values.
add_chart() {
  local alias="$1" name="$2" version="$3"; shift 3
  local values=""
  if (($#)); then values="$(IFS=,; echo "$*")"; fi
  printf '%s\t%s\t%s\t%s\t%s\n' "${alias}" "${name}" "${version}" "yes" "${values}" \
    >> "${COMPONENT_OUT}/.state/charts.tsv"
}

# add_chart_only <alias> <name> <version>
#   Mirror a chart without image discovery.
add_chart_only() {
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "no" "" >> "${COMPONENT_OUT}/.state/charts.tsv"
}

# add_image <ref> [ref ...]
add_image() { printf '%s\n' "$@" >> "${COMPONENT_OUT}/.state/images.lst"; }

# add_images_from <file|url> [default-registry]
#   Add an image list (one reference per line, '#' comments allowed). A
#   default registry is prepended to entries that do not name one.
add_images_from() {
  local src="$1" registry="${2:-}" content
  case "${src}" in
    http://*|https://*) content="$(curl -sSfL "${src}")" || die "cannot download ${src}" ;;
    *)                  content="$(cat "${src}")" ;;
  esac
  sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' <<<"${content}" | while IFS= read -r ref; do
    if [[ -n "${registry}" ]] && ! _has_registry "${ref}"; then
      ref="${registry}/${ref}"
    fi
    printf '%s\n' "${ref}"
  done >> "${COMPONENT_OUT}/.state/images.lst"
}

# add_file <url-or-path> [name]
add_file() { printf '%s\t%s\n' "$1" "${2:-}" >> "${COMPONENT_OUT}/.state/files.tsv"; }

# values_from_release <chart> -> path of a values file holding the release
#   manifest values for <chart>, merged with components/<name>/values.yaml
#   (if present). ${AIRGAP_*} references are kept for `configure`.
values_from_release() {
  local chart="$1"
  local out="${COMPONENT_OUT}/values/${chart}.yaml"
  mkdir -p "${COMPONENT_OUT}/values"
  release_chart "${chart}" '.values // {}' > "${out}.base"
  if [[ -f "${COMPONENT_DIR}/values.yaml" ]]; then
    render_build_template "${COMPONENT_DIR}/values.yaml" > "${out}.overlay"
    yq -P eval-all '. as $item ireduce ({}; . * $item)' "${out}.base" "${out}.overlay" > "${out}"
    rm -f "${out}.overlay"
  else
    mv "${out}.base" "${out}"
  fi
  rm -f "${out}.base"
  printf '%s' "${out}"
}

# install_chart <release> <namespace> <alias> <name> <version> [values-file]
#   Emit a `helm upgrade --install` step pulling from the air-gapped registry.
install_chart() {
  local release="$1" ns="$2" alias="$3" name="$4" version="$5" values="${6:-}"
  local path; path="$(repo_mirror_path "${alias}")/${name}"
  [[ -n "${values}" ]] && values="values/$(basename "${values}")"
  printf 'helm_install %q %q %q %q %q\n' "${release}" "${ns}" "${path}" "${version}" "${values}" \
    >> "${COMPONENT_OUT}/install.sh"
}

# install_step <shell line>  -- append a raw line to the install fragment.
install_step() { printf '%s\n' "$*" >> "${COMPONENT_OUT}/install.sh"; }

# Convenience for components that mirror one chart from the AIF release manifest.
release_chart_component() {
  local chart="$1" alias version ns values release
  release_chart_exists "${chart}" || die "chart '${chart}' not found in AIF release manifest ${AIF_VERSION}"
  alias="$(release_chart "${chart}" '.repository')"
  version="$(release_chart "${chart}" '.version')"
  ns="$(release_chart "${chart}" '.namespace')"
  release="${RELEASE_NAME:-${chart}}"
  values="$(values_from_release "${chart}")"
  add_chart "${alias}" "${chart}" "${version}" "${values}"
  install_chart "${release}" "${ns}" "${alias}" "${chart}" "${version}" "${values}"
}

# ---------------------------------------------------------------------------
# Image reference validation
# ---------------------------------------------------------------------------
_has_registry() { # first path element contains '.' or ':' or is localhost
  local first="${1%%/*}"
  [[ "$1" == */* && ( "${first}" == *.* || "${first}" == *:* || "${first}" == localhost ) ]]
}

# normalize_image <ref> -> "<host> <repo-path>:<tag|@digest>" (Docker Hub gets docker.io, library/).
normalize_image() {
  local ref="$1" host path
  if _has_registry "${ref}"; then host="${ref%%/*}"; path="${ref#*/}"
  else host=docker.io; path="${ref}"; [[ "${path}" == */* ]] || path="library/${path}"; fi
  [[ "${host}" == index.docker.io ]] && host=docker.io
  printf '%s %s' "${host}" "${path}"
}

# canonical_image <ref> -> host/path[:tag|@digest]
canonical_image() { local host path; read -r host path <<<"$(normalize_image "$1")"; printf '%s/%s' "${host}" "${path}"; }

# write_images_manifest: hauler/images.yaml from $COMPONENT_OUT/images.lst (removed when empty).
write_images_manifest() {
  local ref out="${COMPONENT_OUT}/hauler/images.yaml"
  rm -f "${out}"
  [[ -s "${COMPONENT_OUT}/images.lst" ]] || return 0
  {
    printf 'apiVersion: content.hauler.cattle.io/v1\nkind: Images\nmetadata:\n  name: %s-images\nspec:\n  images:\n' "${COMPONENT_NAME}"
    while IFS= read -r ref; do
      printf '    - name: "%s"\n' "${ref}"
      if [[ -n "${IMAGE_PREFIX:-}" ]]; then printf '      rewrite: "%s"\n' "$(image_store_ref "${ref}")"; fi
    done < "${COMPONENT_OUT}/images.lst"
  } > "${out}"
}

# dedupe_images_across_components <component...>: an image belongs to the first
# component (in install order) that lists it.
dedupe_images_across_components() {
  local c seen="${BUILD_DIR}/.seen-images" tmp
  : > "${seen}"
  for c in "$@"; do
    export COMPONENT_NAME="${c}" COMPONENT_OUT="${BUILD_DIR}/components/${c}"
    [[ -f "${COMPONENT_OUT}/images.lst" ]] || continue
    tmp="${COMPONENT_OUT}/images.lst.new"
    grep -vxFf "${seen}" "${COMPONENT_OUT}/images.lst" > "${tmp}" || true
    cat "${tmp}" >> "${seen}"
    mv "${tmp}" "${COMPONENT_OUT}/images.lst"
    write_images_manifest
  done
  rm -f "${seen}"
}

# image_store_ref <ref> -> the reference the image has in the Hauler store and in the mirror.
# Unchanged unless IMAGE_PREFIX is set (see MIRROR_LAYOUT in lib/common.sh).
image_store_ref() {
  local host path
  [[ -n "${IMAGE_PREFIX:-}" ]] || { printf '%s' "$1"; return; }
  read -r host path <<<"$(normalize_image "$1")"
  if [[ "${MIRROR_LAYOUT:-flat}" == host-prefixed ]]; then
    printf '%s/%s/%s' "${IMAGE_PREFIX}" "${host}" "${path}"
  else
    printf '%s/%s' "${IMAGE_PREFIX}" "${path}"
  fi
}

# exclude_patterns <component dir>: extended regular expressions, one per line, for images that must
# not be mirrored. Sources: <component dir>/exclude-images.txt (comments allowed), and the
# EXCLUDE_IMAGES setting / --exclude-image option (patterns separated by spaces or newlines).
exclude_patterns() {
  local dir="$1"
  { [[ ! -f "${dir}/exclude-images.txt" ]] || sed -e 's/#.*//' "${dir}/exclude-images.txt"
    printf '%s\n' "${EXCLUDE_IMAGES:-}" | tr -s '[:space:]' '\n'
  } | sed -E -e 's/^[[:space:]]+//' -e 's/[[:space:]]+$//' -e '/^$/d'
}

# Prints a reason and returns 1 if <ref> is not a usable, pinned reference.
validate_image_ref() {
  local ref="$1" last
  [[ "${ref}" =~ ^[A-Za-z0-9._/:@-]+$ ]] || { echo "invalid characters"; return 1; }
  if [[ "${ref}" == *@sha256:* ]]; then
    [[ -z "${IMAGE_PREFIX:-}" ]] || { echo "digest references are not supported with IMAGE_PREFIX (use a tag)"; return 1; }
    return 0
  fi
  last="${ref##*/}"
  [[ "${last}" == *:* ]] || { echo "no tag (refusing to mirror an implicit :latest)"; return 1; }
  [[ -n "${last#*:}" ]] || { echo "empty tag"; return 1; }
  # Moving tags make the mirror non-reproducible (SUSE guide: pin or use digests).
  case "${last#*:}" in latest|stable|main|master|edge|nightly) echo "moving tag '${last#*:}' (pin a version or digest)"; return 1 ;; esac
  return 0
}

# discover_images <chart.tgz> [values ...] -> unique image refs on stdout.
# Same sources Hauler uses (rendered templates + helm.sh/images annotation),
# minus `helm test` hook pods (never run on install), plus validation so that operator-style values (e.g. `image: driver`) do not
# end up as bogus docker.io/library/* references.
discover_images() {
  local tgz="$1"; shift
  local args=() v rendered
  for v in "$@"; do args+=(-f "${v}"); done
  # shellcheck disable=SC2206
  local extra=(${TEMPLATE_ARGS:-})
  if ! rendered="$(helm template aif-airgap "${tgz}" --namespace aif-airgap --skip-tests "${args[@]}" "${extra[@]}" 2>&1)"; then
    warn "$(basename "${tgz}"): helm template failed, using chart annotations only: ${rendered:0:300}"
    rendered=""
  fi
  {
    grep -E '^[[:space:]-]*image:[[:space:]]*[^[:space:]]' <<<"${rendered}" \
      | sed -E 's/^[[:space:]-]*image:[[:space:]]*//; s/[[:space:]]*#.*$//; s/^["'"'"']//; s/["'"'"'][[:space:]]*$//' || true
    helm show chart "${tgz}" 2>/dev/null \
      | yq -r '.annotations."helm.sh/images" // "[]" | from_yaml | .[]?.image' 2>/dev/null || true
  } | sed -e 's#^/##' -e '/^$/d' | sort -u
}

# ---------------------------------------------------------------------------
# Core: run one component
# ---------------------------------------------------------------------------

# component_meta <dir> <VAR> -> value of VAR in the component's component.env
component_meta() {
  ( set +u
    unset DESCRIPTION DEFAULT ORDER REGISTRY_LOGINS RELEASE_CHART
    # shellcheck disable=SC1091
    source "$1/component.env"; printf '%s' "${!2:-}" )
}

build_component() {
  local name="$1"
  [[ -f "${AIRGAP_ROOT}/components/${name}/component.env" ]] \
    || die "unknown component '${name}' (see './aif-airgap components')"
  log "component ${name}"
  # A separate process: `set -e` is ignored inside `( ... ) || die`.
  bash "${AIRGAP_ROOT}/lib/run-component.sh" "${name}" || die "component ${name} failed"
}

# Called by lib/run-component.sh
run_component() {
  local name="$1"
  local dir="${AIRGAP_ROOT}/components/${name}"
  export COMPONENT_NAME="${name}" COMPONENT_DIR="${dir}" COMPONENT_OUT="${BUILD_DIR}/components/${name}"
  rm -rf "${COMPONENT_OUT}"
  mkdir -p "${COMPONENT_OUT}/.state" "${COMPONENT_OUT}/hauler" "${COMPONENT_OUT}/values"
  : > "${COMPONENT_OUT}/.state/charts.tsv"
  : > "${COMPONENT_OUT}/.state/images.lst"
  : > "${COMPONENT_OUT}/.state/files.tsv"

  # component.env may set defaults (`: "${FOO:=bar}"`); export them all so
  # generators and templates can use them.
  set -a
  # shellcheck disable=SC1090
  source "${dir}/component.env"
  set +a
  export TEMPLATE_ARGS="${TEMPLATE_ARGS:-}"

  # 1) Generator (custom script) or generic release-manifest chart.
  if [[ -x "${dir}/generate" ]]; then
    # Bash generators `source "${AIRGAP_ROOT}/lib/generator.sh"` for the
    # helper API; other languages can write the .state files directly.
    "${dir}/generate"
  elif [[ -n "${RELEASE_CHART:-}" ]]; then
    release_chart_component "${RELEASE_CHART}"
  fi

  # 2) Static extras.
  if [[ -f "${dir}/images.txt" ]]; then
    render_build_template "${dir}/images.txt" > "${COMPONENT_OUT}/.state/static-images.txt"
    add_images_from "${COMPONENT_OUT}/.state/static-images.txt"
  fi
  local m
  for m in "${dir}"/*.hauler.yaml; do
    [[ -e "${m}" ]] || continue
    render_build_template "${m}" > "${COMPONENT_OUT}/hauler/static-$(basename "${m}")"
  done

  _finalize_component
}

_finalize_component() {
  local state="${COMPONENT_OUT}/.state"
  local alias name version discover values url mirror tgz vf
  local -a vfiles

  # Charts -> pull, discover images, write Charts manifest.
  if [[ -s "${state}/charts.tsv" ]]; then
    {
      printf 'apiVersion: content.hauler.cattle.io/v1\nkind: Charts\nmetadata:\n  name: %s-charts\nspec:\n  charts:\n' "${COMPONENT_NAME}"
      sort -u "${state}/charts.tsv" | cut -f1-3 | sort -u | while IFS=$'\t' read -r alias name version; do
        url="$(repo_url "${alias}")"
        mirror="$(repo_mirror_path "${alias}")"
        printf '    - name: %s\n      repoURL: "%s"\n      version: "%s"\n      rewrite: "%s/%s"\n' \
          "${name}" "${url}" "${version}" "${mirror}" "${name}"
      done
    } > "${COMPONENT_OUT}/hauler/charts.yaml"

    while IFS=$'\t' read -r alias name version discover values; do
      tgz="$(pull_chart "${alias}" "${name}" "${version}")"
      [[ "${discover}" == "yes" ]] || continue
      vfiles=()
      if [[ -n "${values}" ]]; then
        IFS=, read -r -a vfiles <<<"${values}"
        for vf in "${vfiles[@]}"; do
          # Discover the *upstream* images: drop install-time ${AIRGAP_*}
          # overrides (e.g. global.imageRegistry) so chart defaults apply.
          yq 'del(.. | select(tag == "!!str" and test("\$\{AIRGAP_")))' "${vf}" > "${vf}.discover"
        done
        vfiles=("${vfiles[@]/%/.discover}")
      fi
      local found origin img
      found="$(discover_images "${tgz}" "${vfiles[@]}")"
      [[ -z "${found}" ]] || printf '%s\n' "${found}" >> "${state}/images.lst"
      # Provenance, so a missing image can be traced to the chart / blueprint values that name it.
      origin="chart ${name} ${version}"
      [[ -z "${values}" ]] || origin+=", values ${values%%,*}"
      origin="${origin/${COMPONENT_OUT}\/values\//}"
      while IFS= read -r img; do
        [[ -z "${img}" ]] || printf '%s\t%s\n' "$(canonical_image "${img}")" "${origin}" >> "${COMPONENT_OUT}/image-sources.tsv"
      done <<<"${found}"
      for vf in "${vfiles[@]}"; do rm -f "${vf}"; done
    done < <(sort -u "${state}/charts.tsv")
  fi

  # Images -> validate, apply excludes, write Images manifest + review list.
  local ref reason
  : > "${COMPONENT_OUT}/images.lst"
  : > "${COMPONENT_OUT}/images.rejected"
  exclude_patterns "${COMPONENT_DIR}" > "${COMPONENT_OUT}/.state/exclude-patterns"
  # Canonical spelling (host/path:tag, docker.io for short names), so the same image
  # is never listed twice under different names: Hauler's rewrite cannot find an image
  # again once it has been renamed.
  sort -u "${state}/images.lst" | sed '/^$/d' | while IFS= read -r ref; do ref="$(canonical_image "${ref}")"; printf '%s\n' "${ref}"; done \
    | sort -u | while IFS= read -r ref; do
    if [[ -s "${COMPONENT_OUT}/.state/exclude-patterns" ]] \
        && grep -qE -f "${COMPONENT_OUT}/.state/exclude-patterns" <<<"${ref}"; then
      printf '%s\t%s\n' "${ref}" "excluded by exclude-images.txt or --exclude-image" >> "${COMPONENT_OUT}/images.rejected"
      continue
    fi
    if reason="$(validate_image_ref "${ref}")"; then
      printf '%s\n' "${ref}" >> "${COMPONENT_OUT}/images.lst"
    else
      printf '%s\t%s\n' "${ref}" "${reason}" >> "${COMPONENT_OUT}/images.rejected"
    fi
  done
  local unexpected
  unexpected="$(grep -vc $'\texcluded by' "${COMPONENT_OUT}/images.rejected" || true)"
  if ((unexpected > 0)); then
    warn "${COMPONENT_NAME}: ${unexpected} image reference(s) rejected, see ${COMPONENT_OUT#"${AIRGAP_ROOT}/"}/images.rejected"
  fi
  local excluded
  excluded="$(grep -c $'\texcluded by' "${COMPONENT_OUT}/images.rejected" || true)"
  if ((excluded > 0)); then
    log "${COMPONENT_NAME}: ${excluded} image(s) skipped by an exclusion (listed in images.rejected)"
  fi
  write_images_manifest

  # Files.
  if [[ -s "${state}/files.tsv" ]]; then
    {
      printf 'apiVersion: content.hauler.cattle.io/v1\nkind: Files\nmetadata:\n  name: %s-files\nspec:\n  files:\n' "${COMPONENT_NAME}"
      sort -u "${state}/files.tsv" | while IFS=$'\t' read -r url name; do
        printf '    - path: "%s"\n' "${url}"
        if [[ -n "${name}" ]]; then printf '      name: "%s"\n' "${name}"; fi
      done
    } > "${COMPONENT_OUT}/hauler/files.yaml"
  fi

  # Copy component post-install notes, if any.
  if [[ -f "${COMPONENT_DIR}/NOTES.md" ]]; then cp "${COMPONENT_DIR}/NOTES.md" "${COMPONENT_OUT}/NOTES.md"; fi

  ok "${COMPONENT_NAME}: $(grep -c . "${COMPONENT_OUT}/images.lst" || true) image(s), $(cut -f1-3 "${state}/charts.tsv" | sort -u | grep -c . || true) chart(s), $(grep -c . "${state}/files.tsv" || true) file(s)"
}

# ---------------------------------------------------------------------------
# AIF specific helpers
# ---------------------------------------------------------------------------

# add_blueprint_charts <alias-regex>
#   Mirror every chart referenced by the Blueprints bundled in the AIF operator
#   chart whose chartRepo matches <alias-regex>. Each Blueprint component's
#   embedded values are used for image discovery, so the images that AIF will
#   actually deploy are mirrored (not just the chart defaults).
add_blueprint_charts() {
  local regex="$1" alias name version file idx vf list
  # Not via `< <(...)`: failures in process substitutions are ignored.
  list="${COMPONENT_OUT}/.state/blueprint-components.tsv"
  aif_blueprint_components > "${list}"
  [[ -s "${list}" ]] || die "no Blueprints found in aif-operator ${AIF_VERSION}"
  while IFS=$'\t' read -r alias name version file idx; do
    [[ "${alias}" =~ ${regex} ]] || continue
    vf="${COMPONENT_OUT}/values/$(basename "${file}" .yaml)--${idx}-${name}.yaml"
    I="${idx}" yq '.spec.components[env(I)].values // {}' "${file}" > "${vf}"
    add_chart "${alias}" "${name}" "${version}" "${vf}"
  done < "${list}"
}

# chart_aliases -> unique repository aliases of the charts added so far.
chart_aliases() { cut -f1 "${COMPONENT_OUT}/.state/charts.tsv" | sort -u; }

# Maps a chart repository alias to the AIF Settings section that owns it.
settings_section_for_alias() {
  case "$1" in
    application-collection) echo applicationCollection ;;
    suse-ai-registry)       echo suseRegistry ;;
    nvidia|nvidia-*)        echo nvidia ;;
    *)                      echo "" ;;
  esac
}

# install_registry_endpoints <alias ...>
#   Emit an install step that points AIF's Settings.spec.registryEndpoints at
#   the air-gapped registry for the given aliases (and wires the CA bundle).
install_registry_endpoints() {
  local alias section
  local -A done_=()
  for alias in "$@"; do
    section="$(settings_section_for_alias "${alias}")"
    [[ -n "${section}" && -z "${done_[${section}]:-}" ]] || continue
    done_["${section}"]=1
    install_step "aif_registry_endpoint $(printf '%q %q' "${section}" "$(repo_mirror_path "${alias}")")"
  done
}
