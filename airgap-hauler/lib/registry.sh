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
