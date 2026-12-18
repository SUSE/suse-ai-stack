#!/usr/bin/env bash
# Runs ON the connected host (piped over SSH by `hauler-lab manual`). The toolkit is already in
# ~/airgap-hauler. Installs what aif-airgap needs and leaves the pinned, checksum-verified tools in
# ~/bin, from where they are also copied to the air-gapped host (which has no internet access).
set -euo pipefail

# yq: https://github.com/mikefarah/yq/releases/tag/v4.53.3 (sha256 taken from the release's checksums file)
YQ_VERSION=v4.53.3
YQ_SHA256=fa52a4e758c63d38299163fbdd1edfb4c4963247918bf9c1c5d31d84789eded4

# The first SSH login can happen while cloud-init is still running package tasks.
sudo cloud-init status --wait >/dev/null 2>&1 || true

echo "==> installing packages"
sudo dnf -y -q install jq openssl tar gzip rsync >/dev/null

mkdir -p "${HOME}/bin" "${HOME}/.cache/aif-airgap"

echo "==> yq ${YQ_VERSION}"
curl -sSfL -o "${HOME}/bin/yq.download" \
  "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_amd64"
echo "${YQ_SHA256}  ${HOME}/bin/yq.download" | sha256sum -c --quiet
chmod 0755 "${HOME}/bin/yq.download"
mv -f "${HOME}/bin/yq.download" "${HOME}/bin/yq"

echo "==> hauler and helm (pinned versions of the toolkit, checksum-verified)"
cd "${HOME}/airgap-hauler"
AIRGAP_ROOT="${PWD}" CACHE_DIR="${HOME}/.cache/aif-airgap" bash -c '
  set -euo pipefail
  source lib/common.sh
  load_defaults
  install -m 0755 "$(fetch_hauler linux amd64 "${CACHE_DIR}/hauler-${HAULER_VERSION}")/hauler" "${HOME}/bin/hauler"
  install -m 0755 "$(fetch_helm linux amd64 "${CACHE_DIR}/helm-${HELM_VERSION}")/helm" "${HOME}/bin/helm"
'
ln -sf "${HOME}/airgap-hauler/aif-airgap" "${HOME}/bin/aif-airgap"

# Tools on PATH for login shells and for `ssh host command`.
if ! grep -q 'aif-airgap manual test environment' "${HOME}/.bashrc" 2>/dev/null; then
  printf '\n# aif-airgap manual test environment\nexport PATH="$HOME/bin:$PATH"\n' >> "${HOME}/.bashrc"
fi
echo "==> connected host ready"
