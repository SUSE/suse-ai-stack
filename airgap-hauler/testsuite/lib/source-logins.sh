# shellcheck shell=bash
# source_logins <toolkit-dir> <private-config-dir>
# Logs aif-airgap (Hauler and Helm) into the source registries for which the lab's variable
# names are set. The credentials go into a private directory, never the user's own ~/.docker.
# With none of them set this does nothing and the user's existing logins are used.
source_logins() {
  local toolkit="$1" private="$2" registry user pass
  # Without credentials in the environment keep whatever the user is already logged into.
  if [[ -z "${APPCO_USERNAME:-}${SUSE_REGISTRY_USERNAME:-}${NGC_USERNAME:-}${DOCKERHUB_USERNAME:-}" ]]; then
    return 0
  fi
  export DOCKER_CONFIG="${private}/docker" HELM_REGISTRY_CONFIG="${private}/helm-registry.json"
  mkdir -p "${DOCKER_CONFIG}"; chmod 700 "${DOCKER_CONFIG}"
  while read -r registry user pass; do
    [[ -n "${user}" && -n "${pass}" ]] || continue
    printf '%s' "${pass}" | "${toolkit}/aif-airgap" login "${registry}" -u "${user}" --password-stdin
  done <<LOGINS
dp.apps.rancher.io ${APPCO_USERNAME:-} ${APPCO_PASSWORD:-}
registry.suse.com ${SUSE_REGISTRY_USERNAME:-} ${SUSE_REGISTRY_PASSWORD:-}
nvcr.io ${NGC_USERNAME:-} ${NGC_PASSWORD:-}
docker.io ${DOCKERHUB_USERNAME:-} ${DOCKERHUB_PASSWORD:-}
LOGINS
}
