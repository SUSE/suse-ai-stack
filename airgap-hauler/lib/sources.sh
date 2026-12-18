# shellcheck shell=bash
# Knowledge about upstream sources: chart repository aliases, the AIF release
# manifest, and the AIF operator chart (which bundles the default Blueprints).

# ---------------------------------------------------------------------------
# Repository aliases (repositories.conf, falling back to the release manifest)
# ---------------------------------------------------------------------------
_repo_lookup() { # <alias> <column 2|3>
  local alias="$1" col="$2"
  awk -v a="${alias}" -v c="${col}" '$1 !~ /^#/ && $1 == a { print $c; exit }' \
    "${REPOSITORIES_CONF:-${AIRGAP_ROOT}/repositories.conf}"
}

repo_url() {
  local alias="$1" url
  url="$(_repo_lookup "${alias}" 2)"
  if [[ -z "${url}" ]]; then
    url="$(A="${alias}" yq -r '.components.helm.repositories[] | select(.name == strenv(A)) | .url' \
      "$(release_manifest)" 2>/dev/null | head -n1)"
  fi
  [[ -n "${url}" ]] || die "unknown chart repository alias '${alias}' (add it to repositories.conf)"
  printf '%s' "${url%/}"
}

repo_mirror_path() {
  local alias="$1" path url
  path="$(_repo_lookup "${alias}" 3)"
  if [[ -z "${path}" ]]; then
    url="$(repo_url "${alias}")"
    case "${url}" in
      oci://*) path="${url#oci://}"; path="${path#*/}" ;;   # strip host
      *)       path="helm-charts/${alias}" ;;
    esac
  fi
  printf '%s' "${path%/}"
}

# ---------------------------------------------------------------------------
# Chart download (cached)
# ---------------------------------------------------------------------------
# pull_chart <alias> <name> <version> -> prints path of the .tgz
pull_chart() {
  local alias="$1" name="$2" version="$3" url dir tgz
  url="$(repo_url "${alias}")"
  dir="${CACHE_DIR}/charts/${alias}"
  mkdir -p "${dir}"
  tgz="$(ls "${dir}/${name}-${version}.tgz" "${dir}/${name}-${version#v}.tgz" 2>/dev/null | head -n1 || true)"
  if [[ -z "${tgz}" ]]; then
    case "${url}" in
      oci://*) helm pull "${url}/${name}" --version "${version}" -d "${dir}" >/dev/null 2>"${dir}/.err" ;;
      *)       helm pull "${name}" --repo "${url}" --version "${version}" -d "${dir}" >/dev/null 2>"${dir}/.err" ;;
    esac || {
      local reason hint=""
      reason="$(cat "${dir}/.err")"
      if [[ "${url}" == oci://* ]] && grep -qiE 'credential|unauthori[sz]ed|401|denied|authenticat' <<<"${reason}"; then
        local registry="${url#oci://}"; registry="${registry%%/*}"
        hint="
       ${registry} needs a login. Log in first (password from stdin, so it stays out of your shell history):
           ./aif-airgap login ${registry} -u <user> --password-stdin"
      fi
      die "helm pull ${alias}/${name}:${version} failed: ${reason}${hint}"
    }
    tgz="$(ls "${dir}/${name}-${version}.tgz" "${dir}/${name}-${version#v}.tgz" 2>/dev/null | head -n1)"
  fi
  printf '%s' "${tgz}"
}

# ---------------------------------------------------------------------------
# AIF release manifest (published as an OCI artifact per AIF version)
# ---------------------------------------------------------------------------
release_manifest() {
  if [[ -n "${AIF_RELEASE_MANIFEST_FILE:-}" ]]; then
    printf '%s' "${AIF_RELEASE_MANIFEST_FILE}"
    return
  fi
  local out="${CACHE_DIR}/release_manifest-${AIF_VERSION}.yaml"
  if [[ ! -s "${out}" ]]; then
    local tmp ref digest manifest layer
    tmp="$(mktemp -d)"
    ref="${AIF_RELEASE_MANIFEST_IMAGE}"
    log "fetching AIF release manifest ${ref}"
    hauler store add image "${ref}" --platform linux/amd64 -s "${tmp}/store" >/dev/null 2>"${tmp}/err" \
      || die "could not fetch ${ref}: $(cat "${tmp}/err")"
    # Read the single layer straight from hauler's OCI layout.
    digest="$(R="${ref}" yq -p json -o yaml -r \
      '.manifests[] | select(.annotations."hauler.dev/original-ref" == strenv(R)) | .digest' \
      "${tmp}/store/index.json" | head -n1)"
    manifest="${tmp}/store/blobs/sha256/${digest#sha256:}"
    layer="$(yq -p json -o yaml -r '.layers[0].digest' "${manifest}")"
    mkdir -p "$(dirname "${out}")"
    tar -xzOf "${tmp}/store/blobs/sha256/${layer#sha256:}" release_manifest.yaml > "${out}" \
      || die "release_manifest.yaml not found in ${ref}"
    rm -rf "${tmp}"
  fi
  printf '%s' "${out}"
}

# release_chart <chart> <yq-expr relative to the chart entry>
release_chart() {
  C="$1" yq -r ".components.helm.charts[] | select(.chart == strenv(C)) | $2" "$(release_manifest)"
}

release_chart_exists() {
  [[ -n "$(release_chart "$1" '.chart')" ]]
}

# ---------------------------------------------------------------------------
# AIF operator chart, unpacked (contains files/blueprints/*.yaml)
# ---------------------------------------------------------------------------
aif_operator_chart_dir() {
  local dir="${CACHE_DIR}/aif-operator-${AIF_VERSION}"
  if [[ ! -d "${dir}/aif-operator" ]]; then
    mkdir -p "${dir}"
    helm pull "${AIF_OPERATOR_CHART}" --version "${AIF_VERSION}" --untar -d "${dir}" >/dev/null 2>&1 \
      || die "helm pull ${AIF_OPERATOR_CHART}:${AIF_VERSION} failed"
  fi
  printf '%s' "${dir}/aif-operator"
}

# Prints "chartRepo<TAB>chartName<TAB>chartVersion<TAB>blueprint-file<TAB>index"
# for every component of every bundled Blueprint.
aif_blueprint_components() {
  local f dir
  dir="$(aif_operator_chart_dir)"
  for f in "${dir}"/files/blueprints/*.yaml; do
    yq -r 'select(.kind == "Blueprint") | .spec.components | to_entries[]
           | [.value.chartRepo, .value.chartName, .value.chartVersion, "'"${f}"'", .key] | @tsv' "${f}"
  done
}
