# shellcheck shell=bash
# Registry helpers used by `publish` (kept out of the CLI so they can be tested).

# store_projects <registry-path-prefix>: top-level repository paths (= Harbor projects)
# needed in the registry. With a path prefix on the target, that is its first element.
store_projects() {
  local prefix="$1" ref host
  if [[ -n "${prefix}" ]]; then printf '%s\n' "${prefix%%/*}"; return; fi
  "$(hauler_bin)" store info -s "${STORE_DIR}" -o json 2>/dev/null \
    | yq -p json -o yaml -r '.artifacts[] | select(.type == "image" or .type == "chart" or .type == "file") | .reference' \
    | while IFS= read -r ref; do
        # Stored refs carry the source host unless IMAGE_PREFIX moved it (see image_store_ref).
        if _has_registry "${ref}"; then ref="${ref#*/}"; fi
        printf '%s\n' "${ref%%/*}"
      done | sort -u
}

# create_harbor_projects <registry host> <user> <password> <ca-file|""> <scheme> <project...>
create_harbor_projects() {
  local host="$1" user="$2" pass="$3" ca="$4" scheme="$5" project code
  shift 5
  need curl
  for project in "$@"; do
    code="$(curl -sS -o /dev/null -w '%{http_code}' ${ca:+--cacert "${ca}"} -u "${user}:${pass}" \
      -H 'Content-Type: application/json' -X POST "${scheme}://${host}/api/v2.0/projects" \
      -d "{\"project_name\":\"${project}\",\"public\":false}")" || die "cannot reach Harbor at ${host}"
    case "${code}" in
      201) ok "Harbor project created: ${project}" ;;
      409) log "Harbor project exists: ${project}" ;;
      *)   die "creating Harbor project '${project}' failed (HTTP ${code}); is ${host} a Harbor and are the credentials an admin?" ;;
    esac
  done
}

# Reads a password from a file (never from the command line) without a trailing newline.
read_secret_file() { [[ -f "$1" ]] || die "file not found: $1"; tr -d '\r\n' < "$1"; }

# registry_has_login <host>: is there a stored login for the registry (Helm or Docker/Hauler config)?
# Credential helpers (credsStore) cannot be inspected: treated as "unknown", i.e. logged in.
registry_has_login() {
  local host="$1" f
  for f in "${HELM_REGISTRY_CONFIG:-${XDG_CONFIG_HOME:-${HOME}/.config}/helm/registry/config.json}" \
           "${DOCKER_CONFIG:-${HOME}/.docker}/config.json"; do
    [[ -f "${f}" ]] || continue
    H="${host}" yq -p json -e '(.auths // {}) | has(strenv(H))' "${f}" >/dev/null 2>&1 && return 0
    yq -p json -e '(.credsStore // "") != ""' "${f}" >/dev/null 2>&1 && return 0
  done
  return 1
}

# explain_sync_failure <hauler sync log> <build dir>
# Turns the retry noise of a failed `hauler store sync` into a short explanation: which images do not
# exist (MANIFEST_UNKNOWN) or were refused, which chart / blueprint values name them, what to do.
# Returns 0 when it recognised the failure, 1 otherwise (the caller then shows the raw log).
explain_sync_failure() {
  local logfile="$1" build="$2" image tsv comp found=0 first_comp="" regex
  local -a missing=()
  if grep -q '429 Too Many Requests' "${logfile}" 2>/dev/null; then
    local limited
    limited="$(grep -oE 'GET https://[^/]+' "${logfile}" | sed 's#GET https://##' | sort -u | tr '\n' ' ')"
    cat >&2 <<EOF

  The registry (${limited}) is rate-limiting: HTTP 429 Too Many Requests, even after waiting and
  retrying with one download at a time. Finished downloads are kept, so the build can simply continue:
    - wait a few minutes and run the same command again (without --clean), or
    - reduce the load permanently:  SYNC_CONCURRENCY=1  and  EXCLUDE_EXTRAS=true  (airgap.conf or environment;
      the second skips the per-image lookups for cosign signatures, attestations, SBOMs and OCI referrers:
      a few small requests per image, and under 1% of the data).
EOF
    return 0
  fi
  mapfile -t missing < <(grep -E 'MANIFEST_UNKNOWN|manifest unknown' "${logfile}" 2>/dev/null \
    | grep -oE 'for "[^"]+"' | sed -E 's/^for "//; s/"$//' | sort -u)
  for image in "${missing[@]}"; do
    [[ -n "${image}" ]] || continue
    found=1
    printf '\n  %s\n      does not exist in the registry (MANIFEST_UNKNOWN)\n' "${image}" >&2
    for tsv in "${build}"/components/*/image-sources.tsv; do
      [[ -f "${tsv}" ]] || continue
      comp="$(basename "$(dirname "${tsv}")")"
      awk -F'\t' -v i="${image}" -v c="${comp}" '$1 == i {print "      named by:  " $2 "   [component " c "]"}' "${tsv}" >&2
      if [[ -z "${first_comp}" ]] && grep -qF "${image}" "${tsv}"; then first_comp="${comp}"; fi
    done
  done
  if ((found)); then
    regex="${missing[0]#*/}"
    regex="$(sed -E 's/[.+*?()|{}^$\[]/\\&/g' <<<"${regex}")\$"
    cat >&2 <<EOF

  The image is not available upstream, so it cannot be mirrored. Options:
    - use a tag that exists: for blueprint values this is a fix in the blueprint; ask its owner, or
    - skip it, by running the same command again with this option:
          --exclude-image '${regex}'
      (or put the pattern into EXCLUDE_IMAGES in airgap.conf, or one per line into
       components/${first_comp:-<component>}/exclude-images.txt). Anything that deploys the image will then
      fail to pull it.
EOF
    return 0
  fi
  if grep -qE 'UNAUTHORIZED|authentication required|DENIED|unauthorized' "${logfile}" 2>/dev/null; then
    local hosts
    hosts="$(grep -oE 'GET https://[^/]+' "${logfile}" | sed 's#GET https://##' | sort -u | tr '\n' ' ')"
    printf '\n  The registry refused the credentials (%s).\n  Log in (password from stdin): ./aif-airgap login <registry> -u <user> --password-stdin\n  and check that the account may pull these images.\n' "${hosts}" >&2
    return 0
  fi
  return 1
}
