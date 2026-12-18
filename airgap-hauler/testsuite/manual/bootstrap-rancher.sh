#!/usr/bin/env bash
# Runs ON the Rancher host (piped over SSH by `hauler-lab manual`), while the host can still reach the
# internet: installs a single-node RKE2, cert-manager and Rancher. Afterwards `hauler-lab manual`
# cuts the host off (security group egress limited to the VPC), so everything AIF brings later has to
# come from the registry on the air-gapped host.
#
#   bootstrap-rancher.sh <rke2 version> <rancher version> <cert-manager version> <hostname> <private ip> <public ip> [ingress]
#
# ingress: ingress-nginx (default here), traefik, or "default" for whatever RKE2 deploys. RKE2 v1.36 switched its
# default from ingress-nginx to Traefik (ingress-nginx is deprecated there and removed later); the older, long
# proven combination of RKE2 and Rancher is the safer base for a test environment. Rancher's UI is the only
# thing that depends on it: AIF itself does not use the ingress controller.
#
# The bootstrap password is read from /tmp/.rancher-bootstrap-password (and the file is removed).
# `helm` is expected in ~/bin (copied from the connected host).
set -euo pipefail

RKE2_VERSION="${1:?rke2 version, e.g. v1.36.4+rke2r1}"
RANCHER_VERSION="${2:?rancher version, e.g. 2.15.3}"
CERT_MANAGER_VERSION="${3:?cert-manager version, e.g. v1.21.3}"
RANCHER_HOSTNAME="${4:?rancher hostname}"
PRIVATE_IP="${5:?private ip}"
PUBLIC_IP="${6:?public ip}"
INGRESS="${7:-ingress-nginx}"
PW_FILE=/tmp/.rancher-bootstrap-password
[[ -f "${PW_FILE}" ]] || { echo "missing ${PW_FILE}" >&2; exit 1; }
BOOTSTRAP_PASSWORD="$(cat "${PW_FILE}")"
rm -f "${PW_FILE}"

export PATH="${HOME}/bin:/var/lib/rancher/rke2/bin:${PATH}"
export KUBECONFIG=/etc/rancher/rke2/rke2.yaml

sudo cloud-init status --wait >/dev/null 2>&1 || true
command -v helm >/dev/null || { echo "helm is missing in ~/bin" >&2; exit 1; }

# Amazon Linux 2023 has no iptables. The CNI's port-mapping plugin needs it for every pod with a host port,
# i.e. for the ingress controller (nginx as well as Traefik): without it that pod can never start, and
# every failed attempt leaks a pod IP until the node's range is used up. (Found by a live run.)
iptables_installed_now=false
if ! command -v iptables >/dev/null 2>&1; then
  echo "==> installing iptables (iptables-nft)"
  sudo dnf -y -q install iptables-nft >/dev/null
  iptables_installed_now=true
fi

echo "==> name resolution for ${RANCHER_HOSTNAME}"
grep -q " ${RANCHER_HOSTNAME}\$" /etc/hosts || echo "${PRIVATE_IP} ${RANCHER_HOSTNAME}" | sudo tee -a /etc/hosts >/dev/null

echo "==> RKE2 ${RKE2_VERSION}"
sudo mkdir -p /etc/rancher/rke2
new_config="$(mktemp)"
cat > "${new_config}" <<EOF
# aif-airgap manual test environment: single node, kubeconfig readable for the ec2-user
write-kubeconfig-mode: "0644"
node-name: rancher
tls-san:
  - ${PRIVATE_IP}
  - ${PUBLIC_IP}
  - ${RANCHER_HOSTNAME}
EOF
case "${INGRESS}" in
  default) ;;
  ingress-nginx|traefik) echo "ingress-controller: ${INGRESS}" >> "${new_config}" ;;
  *) echo "unknown ingress '${INGRESS}' (ingress-nginx, traefik, default)" >&2; exit 1 ;;
esac
# A rerun after a failed attempt: RKE2 may already be running with an older configuration.
config_changed=false
sudo cmp -s "${new_config}" /etc/rancher/rke2/config.yaml 2>/dev/null || config_changed=true
sudo install -m 0600 "${new_config}" /etc/rancher/rke2/config.yaml
rm -f "${new_config}"
# The install script of exactly this release (the tag), not the moving get.rke2.io. It verifies the
# checksum of the tarball it downloads. Tarball method: no RPM repository, no SELinux package.
curl -sfL "https://raw.githubusercontent.com/rancher/rke2/${RKE2_VERSION//+/%2B}/install.sh" -o /tmp/rke2-install.sh
sudo INSTALL_RKE2_VERSION="${RKE2_VERSION}" INSTALL_RKE2_METHOD=tar sh /tmp/rke2-install.sh >/dev/null
rm -f /tmp/rke2-install.sh
if systemctl is-active --quiet rke2-server.service && { ${config_changed} || ${iptables_installed_now}; }; then
  echo "==> RKE2 was already running with an older setup: stopping it and clearing the pod network state"
  sudo systemctl stop rke2-server.service
  sudo /usr/local/bin/rke2-killall.sh >/dev/null 2>&1 || true
  sudo rm -rf /var/lib/cni/networks/* /var/lib/cni/results/* 2>/dev/null || true   # leaked pod addresses
  sudo systemctl start rke2-server.service
else
  sudo systemctl enable --now rke2-server.service >/dev/null 2>&1
fi

echo "==> waiting for the node to become Ready"
for _ in $(seq 1 90); do
  kubectl get nodes 2>/dev/null | grep -q ' Ready ' && break
  sleep 10
done
kubectl get nodes 2>/dev/null | grep -q ' Ready ' || { echo "RKE2 did not become ready" >&2; sudo journalctl -u rke2-server --no-pager | tail -20 >&2; exit 1; }

echo "==> cert-manager ${CERT_MANAGER_VERSION}"
helm repo add jetstack https://charts.jetstack.io >/dev/null
helm repo add rancher-stable https://releases.rancher.com/server-charts/stable >/dev/null
helm repo update >/dev/null
helm upgrade --install cert-manager jetstack/cert-manager --namespace cert-manager --create-namespace \
  --version "${CERT_MANAGER_VERSION}" --set crds.enabled=true --wait --timeout 10m >/dev/null

# The node being Ready does not mean the ingress controller is: RKE2 deploys it asynchronously, and
# ingress-nginx rejects every Ingress (admission webhook) until its pod runs.
echo "==> waiting for the ingress controller"
for _ in $(seq 1 60); do
  kubectl -n kube-system get ds -o name 2>/dev/null | grep -qE 'ingress-nginx|traefik' && break
  sleep 5
done
for ds in $(kubectl -n kube-system get ds -o name 2>/dev/null | grep -E 'ingress-nginx|traefik'); do
  kubectl -n kube-system rollout status "${ds}" --timeout=10m
done

echo "==> Rancher ${RANCHER_VERSION}"
# useBundledSystemChart: the system charts come with the Rancher image (no git.rancher.io access later).
install_rancher() {
  helm upgrade --install rancher rancher-stable/rancher --namespace cattle-system --create-namespace \
    --version "${RANCHER_VERSION#v}" --set hostname="${RANCHER_HOSTNAME}" --set replicas=1 \
    --set bootstrapPassword="${BOOTSTRAP_PASSWORD}" --set useBundledSystemChart=true --timeout 15m >/dev/null
}
for attempt in 1 2 3; do
  if install_rancher; then break; fi
  [[ "${attempt}" -lt 3 ]] || { echo "installing Rancher failed three times" >&2; exit 1; }
  echo "installing Rancher failed (attempt ${attempt} of 3), retrying in 30 s" >&2
  sleep 30
done
kubectl -n cattle-system rollout status deploy/rancher --timeout=15m

# Diagnostics: if Rancher does not answer, say why instead of a bare failure.
diagnose() {
  {
    echo "---- diagnostics ($(date -u +%T)) ----"
    echo "== ingress classes (one of them should be the default):"; kubectl get ingressclass -o wide 2>&1
    echo "== ingresses:"; kubectl get ingress -A 2>&1
    echo "== ingress controller pods and services (kube-system):"; kubectl -n kube-system get pods,svc 2>&1 | grep -iE "NAME|traefik|nginx|ingress"
    echo "== rancher pods:"; kubectl -n cattle-system get pods 2>&1
    echo "== listeners on 80/443:"; sudo ss -ltnp 2>/dev/null | grep -E ":(80|443) " || echo "(nothing listens on 80/443)"
    echo "== probes: through the Rancher service inside the cluster, and through the ingress on the node address:"
    echo "service: $(kubectl get --raw '/api/v1/namespaces/cattle-system/services/http:rancher:80/proxy/ping' 2>&1 | head -c 200)"
    echo "ingress: $(curl -skS -m 10 -o /dev/null -w '%{http_code}' --resolve "${RANCHER_HOSTNAME}:443:${PRIVATE_IP}" "https://${RANCHER_HOSTNAME}/ping" 2>&1)"
    echo "== rancher log (tail):"; kubectl -n cattle-system logs deploy/rancher --tail=15 2>&1
  } >&2
}

# The same path real clients use: the node's private address, name and port 443 (not 127.0.0.1, which
# host-port traffic does not reliably reach).
ping_ingress() { curl -sk -m 10 --resolve "${RANCHER_HOSTNAME}:443:${PRIVATE_IP}" "https://${RANCHER_HOSTNAME}/ping" 2>/dev/null; }
ping_service() { kubectl get --raw '/api/v1/namespaces/cattle-system/services/http:rancher:80/proxy/ping' 2>/dev/null; }

echo "==> waiting for the Rancher API (ingress controller: ${INGRESS})"
for _ in $(seq 1 60); do
  [[ "$(ping_ingress)" == pong ]] && break
  sleep 10
done
if [[ "$(ping_ingress)" != pong ]]; then
  if [[ "$(ping_service)" == pong ]]; then
    echo "Rancher itself is healthy (it answers inside the cluster), but not through the ingress controller (${INGRESS}) at ${PRIVATE_IP}:443." >&2
  else
    echo "Rancher does not answer, not even inside the cluster." >&2
  fi
  diagnose
  exit 1
fi

# Rancher installs its own components (Fleet, the webhook, the UI plugin operator, ...) minutes AFTER its API
# answers, and they pull images. Once the host is cut off that no longer works, and the missing Fleet CRD makes
# the AIF operator's pre-install hook wait forever. (Found by a live run.) So wait until they have settled.
rancher_settled() {
  kubectl get crd gitrepos.fleet.cattle.io >/dev/null 2>&1 || return 1
  kubectl -n cattle-fleet-system rollout status deploy/fleet-controller --timeout=5s >/dev/null 2>&1 || return 1
  kubectl -n cattle-system rollout status deploy/rancher-webhook --timeout=5s >/dev/null 2>&1 || return 1
  # nothing in a Rancher namespace may still wait for an image
  ! kubectl get pods -A --no-headers 2>/dev/null | grep -E '^(cattle|fleet)[a-z-]* ' | grep -qE 'ContainerCreating|Init:|PodInitializing|Pending|ImagePull|ErrImage'
}
echo "==> waiting for Rancher to finish installing its own components (Fleet, webhook, ...)"
stable=0
for _ in $(seq 1 120); do
  if rancher_settled; then stable=$((stable + 1)); else stable=0; fi
  [[ "${stable}" -ge 3 ]] && break
  sleep 10
done
if [[ "${stable}" -lt 3 ]]; then
  echo "Rancher did not finish installing its components within 20 minutes" >&2
  diagnose
  kubectl get pods -A 2>&1 | grep -E 'cattle|fleet' >&2 || true
  exit 1
fi

# Everything the later phases need is now cached on the node.
echo "==> Rancher host ready"
