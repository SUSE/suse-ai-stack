#!/usr/bin/env bash
# Tests for the lab-side hook (testsuite/). No AWS involved.
#
#   testsuite/tests/run.sh          quick tests: syntax, argument handling, fixtures, refusals
#   testsuite/tests/run.sh --e2e    + shim export -> import round trip against a local registry
#                                     (network, ~200 MB, a few minutes)
# shellcheck disable=SC2154  # manual_state, manual_cfg etc. are set by manual_init in the sourced lib/manual.sh
set -euo pipefail

suite_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
toolkit="$(cd -- "${suite_dir}/.." && pwd)"
repo="$(git -C "${toolkit}" rev-parse --show-toplevel)"
shim="${suite_dir}/overlay/airgap-lab/scripts/artifacts.sh"
e2e=false
[[ "${1:-}" == --e2e ]] && e2e=true

tmp="$(mktemp -d)"
reg_pid=""
cleanup() { [[ -z "${reg_pid}" ]] || kill "${reg_pid}" 2>/dev/null || true; rm -rf "${tmp}"; }
trap cleanup EXIT

pass=0 fail=0
check() { local d="$1"; shift; if "$@" >"${tmp}/last.log" 2>&1; then pass=$((pass+1)); printf '  ok   %s\n' "${d}"; else fail=$((fail+1)); printf '  FAIL %s\n' "${d}"; sed 's/^/         /' "${tmp}/last.log" | tail -5; fi; }
not() { ! "$@"; }
# fails_with <pattern> <command...>: the command must fail and its output must match the pattern.
fails_with() {
  local pattern="$1" out; shift
  if out="$("$@" 2>&1)"; then echo "command succeeded unexpectedly"; return 1; fi
  grep -qEi -- "${pattern}" <<<"${out}" || { echo "output does not match '${pattern}':"; echo "${out}" | tail -3; return 1; }
}
eq() { [[ "$1" == "$2" ]] || { echo "expected '$2', got '$1'"; return 1; }; }

# A stand-in for the lab checkout: the real manifest and fixtures of the pinned spike commit.
spike="$(grep -v '^#' "${suite_dir}/SPIKE_REF" | head -n1)"
lab="${tmp}/lab/airgap-lab"
mkdir -p "${lab}/scripts"
git -C "${repo}" show "${spike}:airgap-lab/artifacts.yml" > "${lab}/artifacts.yml"
git -C "${repo}" archive "${spike}" airgap-lab/fixtures/blueprints | tar -x -C "${tmp}/lab"
cp "${shim}" "${lab}/scripts/artifacts.sh"
lab_shim="${lab}/scripts/artifacts.sh"

echo "syntax"
for f in "${suite_dir}"/bin/hauler-lab "${suite_dir}"/lib/*.sh "${shim}" "${suite_dir}"/tests/run.sh; do
  check "bash -n ${f#"${suite_dir}/"}" bash -n "${f}"
done
if command -v shellcheck >/dev/null; then
  check "shellcheck" shellcheck -x -S warning "${suite_dir}"/bin/hauler-lab "${suite_dir}"/lib/*.sh "${shim}"
fi

echo "profiles"
for p in "${suite_dir}"/profiles/*.env; do
  name="$(basename "${p}" .env)"
  check "profile ${name} defines components" bash -c "HAULER_PROFILE_DIR='${suite_dir}/profiles'; source '${p}'; [[ -n \"\${HAULER_PROFILE_COMPONENTS}\" ]]"
done
check "suse apps list names the lab's charts"  bash -c "grep -q 'qdrant' '${suite_dir}/profiles/suse.apps.list' && grep -q 'ollama' '${suite_dir}/profiles/suse.apps.list'"
check "every profile component exists"          bash -c "for p in '${suite_dir}'/profiles/*.env; do HAULER_PROFILE_DIR=x; source \"\$p\"; for c in \${HAULER_PROFILE_COMPONENTS//,/ }; do [[ -f '${toolkit}/components/'\$c/component.env ]] || { echo missing \$c; exit 1; }; done; done"

echo "fixture values (from the lab's Blueprints)"
source "${suite_dir}/lib/fixture-values.sh"
fixture_values "${lab}/fixtures/blueprints" "${tmp}/fv"
check "Qdrant values extracted"                 test -f "${tmp}/fv/suse-ai-registry--qdrant.yaml"
check "Ollama values extracted"                 test -f "${tmp}/fv/application-collection--ollama.yaml"
check "Qdrant test-hook image is pinned there"  grep -q 'bci-base:15.7' "${tmp}/fv/suse-ai-registry--qdrant.yaml"

echo "shim: argument handling and refusals"
check "help works"                              bash "${lab_shim}" --help
check "no operation is an error"                not bash "${lab_shim}"
check "profile vendor is refused with a reason" fails_with 'not supported' bash "${lab_shim}" export --profile vendor --manifest "${lab}/artifacts.yml"
check "profile chatbot is refused"              not bash "${lab_shim}" export --profile chatbot --manifest "${lab}/artifacts.yml"
check "unknown profile is refused"              not bash "${lab_shim}" export --profile bogus --manifest "${lab}/artifacts.yml"
check "export needs HAULER_TOOLKIT_DIR"         fails_with 'HAULER_TOOLKIT_DIR' env -u HAULER_TOOLKIT_DIR bash "${lab_shim}" export --profile core --manifest "${lab}/artifacts.yml" --bundle "${tmp}/b0"
cat > "${tmp}/source-build.yml" <<'YAML'
spec:
  images:
    - id: built-from-source
      sourceTransport: docker-daemon
      source: ghcr.io/suse/aif-operator:dev
YAML
check "source builds (docker-daemon) are refused" fails_with 'AIF_SOURCE_DIR' env HAULER_TOOLKIT_DIR="${toolkit}" bash "${lab_shim}" export --profile core --manifest "${tmp}/source-build.yml" --bundle "${tmp}/b1"
mkdir -p "${tmp}/empty"; echo ca > "${tmp}/ca.crt"
check "import rejects a non-bundle directory"   fails_with 'not an aif-airgap bundle' env HARBOR_REGISTRY=h HARBOR_USERNAME=u HARBOR_PASSWORD=p HARBOR_CA_FILE="${tmp}/ca.crt" bash "${lab_shim}" import --bundle "${tmp}/empty" --profile core

echo "hauler-lab"
check "help lists the commands"                 bash -c "'${suite_dir}/bin/hauler-lab' help | grep -q 'offline'"
check "unknown command fails"                   not "${suite_dir}/bin/hauler-lab" frobnicate
check "run rejects '--prepare only' before doing any work" fails_with 'Did you mean --prepare-only' "${suite_dir}/bin/hauler-lab" run --prepare only
check "run rejects unknown flags before doing any work"      fails_with 'unknown option' "${suite_dir}/bin/hauler-lab" run --bogus
check "run rejects extra arguments"                          fails_with 'too many arguments' "${suite_dir}/bin/hauler-lab" run --status --reset-progress
check "STS check: missing credentials is 'could not check'" bash -c "env -u AWS_ACCESS_KEY_ID python3 -I '${suite_dir}/lib/aws-sts-check.py' >/dev/null 2>&1; [[ \$? == 2 ]]"
# controller-cidr: stub curl so the test needs no network
mkdir -p "${tmp}/cidrbin"; printf '#!/bin/sh\necho "$FAKE_IP"\n' > "${tmp}/cidrbin/curl"; chmod +x "${tmp}/cidrbin/curl"
printf 'airgap_services: {controller_cidr: 10.1.1.1/32}\n' > "${tmp}/sv-old.yml"
printf 'airgap_services: {controller_cidr: 10.2.2.2/32}\n' > "${tmp}/sv-same.yml"
cidr() { env PATH="${tmp}/cidrbin:${PATH}" FAKE_IP="$1" HAULER_LAB_STACK_VARS="$2" "${suite_dir}/bin/hauler-lab" controller-cidr; }
check "controller-cidr: changed IP is detected"       eq "$(cidr 10.2.2.2 "${tmp}/sv-old.yml")"  "current=10.2.2.2 recorded=10.1.1.1/32 action=update"
check "controller-cidr: same IP needs no change"      eq "$(cidr 10.2.2.2 "${tmp}/sv-same.yml")" "current=10.2.2.2 recorded=10.2.2.2/32 action=none"
check "controller-cidr: unknown IP is not acted on"   eq "$(cidr oops "${tmp}/sv-old.yml")"      "current=unknown recorded=10.1.1.1/32 action=none"
# stale inventory detection
printf 'all:\n  hosts:\n    a: {ansible_host: 1.1.1.1}\n    b: {ansible_host: 2.2.2.2}\n' > "${tmp}/inv.yml"
printf '{"x":{"value":"1.1.1.1"},"y":{"value":"2.2.2.2"},"z":{"value":"10.0.0.1"}}' > "${tmp}/out-fresh.json"
printf '{"x":{"value":"1.1.1.1"},"y":{"value":"9.9.9.9"}}' > "${tmp}/out-changed.json"
printf '{}' > "${tmp}/out-empty.json"
check "inventory matching the infrastructure is fresh"  bash -c "! '${suite_dir}/bin/hauler-lab' inventory-stale '${tmp}/inv.yml' '${tmp}/out-fresh.json'"
check "inventory with a replaced host is stale"          "${suite_dir}/bin/hauler-lab" inventory-stale "${tmp}/inv.yml" "${tmp}/out-changed.json"
check "inventory without any infrastructure is stale"    "${suite_dir}/bin/hauler-lab" inventory-stale "${tmp}/inv.yml" "${tmp}/out-empty.json"
check "unsupported profile is refused"          fails_with 'unsupported profile' "${suite_dir}/bin/hauler-lab" --profile vendor offline

echo "manual mode (no AWS)"
# The library expects the logging helpers and settings of bin/hauler-lab.
log() { :; }; ok() { :; }; warn() { :; }; die() { echo "$*" >&2; exit 1; }
# shellcheck disable=SC2034  # read by lib/manual.sh, which is sourced below
work="${tmp}/mwork"; toolkit_dir="${toolkit}"; base_vars="${tmp}/mvars.yml"
source "${suite_dir}/lib/manual.sh"
manual_init
mkdir -p "${tmp}/home/.ssh"
printf 'k1' > "${tmp}/home/.ssh/id_a"; printf 'ssh-ed25519 AAAAWANTED laptop\n' > "${tmp}/home/.ssh/id_a.pub"
printf 'k2' > "${tmp}/home/.ssh/id_b"; printf 'ssh-ed25519 AAAAOTHER other\n' > "${tmp}/home/.ssh/id_b.pub"
printf 'aws_ssh_public_key: "ssh-ed25519 AAAAWANTED some-comment"\n' > "${base_vars}"
check "ssh key: the private key matching aws_ssh_public_key is chosen" eq "$( (HOME="${tmp}/home"; manual_ssh_key) )" "${tmp}/home/.ssh/id_a"
printf 'aws_ssh_public_key: "ssh-ed25519 AAAANOMATCH x"\n' > "${base_vars}"
check "ssh key: no match is an error that names the override" fails_with 'HAULER_LAB_SSH_KEY' bash -c "source '${suite_dir}/lib/manual.sh'; work='${tmp}/mwork'; base_vars='${base_vars}'; die() { echo \"\$*\" >&2; exit 1; }; HOME='${tmp}/home' manual_ssh_key"
# shellcheck disable=SC2034  # HAULER_LAB_SSH_KEY is read by manual_ssh_key in the subshell
check "ssh key: explicit HAULER_LAB_SSH_KEY wins"             eq "$( (HAULER_LAB_SSH_KEY="${tmp}/home/.ssh/id_b"; manual_ssh_key) )" "${tmp}/home/.ssh/id_b"

cfg="${tmp}/manual-ssh_config"
manual_write_ssh_config "${cfg}" /k/key 3.3.3.3 10.99.2.5 "${tmp}/kh"
check "ssh config: connected host address"      grep -q 'HostName 3.3.3.3' "${cfg}"
check "ssh config: air-gapped is reached through the connected host" grep -q 'ProxyCommand ssh -F .* -W %h:%p aif-connected' "${cfg}"
check "ssh config: air-gapped private address"  grep -q 'HostName 10.99.2.5' "${cfg}"
check "ssh config: key, no connection sharing, keep-alive" bash -c "grep -q 'IdentityFile /k/key' '${cfg}' && grep -q 'ControlMaster no' '${cfg}' && grep -q 'ServerAliveInterval 15' '${cfg}'"
check "ssh config: silences the post-quantum warning (and tolerates old clients)" bash -c "grep -q 'IgnoreUnknown WarnWeakCrypto' '${cfg}' && grep -q 'WarnWeakCrypto no' '${cfg}'"
check "ssh config: private known_hosts, not the user's"      grep -q "UserKnownHostsFile ${tmp}/kh" "${cfg}"
check "ssh config: is mode 0600"                eq "$(stat -c %a "${cfg}")" 600

out="$(manual_print_access /x/ssh_config 3.3.3.3 10.99.2.5 /x/hauler-lab)"
check "output: ssh command for the connected host"   grep -q 'ssh -F /x/ssh_config aif-connected' <<<"${out}"
check "output: ssh command for the air-gapped host"  grep -q 'ssh -F /x/ssh_config aif-airgapped' <<<"${out}"
check "output: transfer command between the hosts"   grep -q 'scp ~/airgap-hauler/dist/aif-airgap-\*.tar\* aif-airgapped:' <<<"${out}"
check "output: destroy command"                      grep -q '/x/hauler-lab manual destroy' <<<"${out}"

# --- Rancher host
check "rke2 version from the platform image"          eq "$(manual_rke2_version registry.suse.com/elemental/rke2/rke2-manifest:1.36.4-13.1)" "v1.36.4+rke2r1"
check "rke2 version from a bare tag"                  eq "$(manual_rke2_version 1.36.6-2.1)" "v1.36.6+rke2r1"
check "rke2 version: garbage is refused"              not manual_rke2_version "latest"
cfg2="${tmp}/ssh_config_rancher"
manual_write_ssh_config "${cfg2}" /k/key 3.3.3.3 10.99.2.5 "${tmp}/kh" 4.4.4.4
check "ssh config: Rancher host entry with its public IP"      bash -c "grep -A2 '^Host aif-rancher\$' '${cfg2}' | grep -q 'HostName 4.4.4.4'"
check "ssh config: the Rancher host shares the common options" bash -c "grep -q '^Host aif-connected aif-airgapped aif-rancher\$' '${cfg2}'"
check "ssh config: no Rancher entry without a Rancher host"    bash -c "! grep -q '^Host aif-rancher\$' '${cfg}'"
out2="$(manual_print_access /x/ssh_config 3.3.3.3 10.99.2.5 /x/hauler-lab 4.4.4.4 rancher.aif.test s3cretpw)"
check "output with Rancher: counts three hosts"                grep -q '3 hosts' <<<"${out2}"
check "output with Rancher: /etc/hosts line for your machine"  grep -q '^ *4.4.4.4 rancher.aif.test$' <<<"${out2}"
check "output with Rancher: login"                             grep -q 'admin / s3cretpw' <<<"${out2}"
check "output with Rancher: how to hand over registries.yaml"  grep -q 'scp out/registries.yaml .*aif-rancher:/tmp/' <<<"${out2}"
check "output with Rancher: restart of rke2 after applying"    grep -q 'systemctl restart rke2-server' <<<"${out2}"
check "output with Rancher: destroy is the fourth item"        grep -q ' 4) DESTROY EVERYTHING' <<<"${out2}"
printf '%s\n' "${out}" > "${tmp}/out-plain.txt"
check "output without Rancher: says two hosts"                 grep -q '2 hosts' "${tmp}/out-plain.txt"
check "output without Rancher: destroy is the third item"      grep -q ' 3) DESTROY EVERYTHING' "${tmp}/out-plain.txt"
check "output without Rancher: no Rancher section"             bash -c "! grep -q 'RANCHER' '${tmp}/out-plain.txt'"
# manual_env: an isolated Rancher host stays isolated when `manual` is run again
printf 'aws_access_key: A\naws_secret_key: S\naws_region: eu-central-1\naws_az1: eu-central-1a\naws_resource_owner: o@x\naws_resource_prefix: pre\naws_ssh_key_name: k\naws_ssh_public_key: "ssh-ed25519 AAAA c"\n' > "${base_vars}"
iso() { ( manual_env; echo "${TF_VAR_rancher_isolated:-unset}/${TF_VAR_with_rancher}" ); }
rm -f "${manual_dir}/rancher-isolated"
check "env: Rancher is on by default and not isolated yet"     eq "$(iso)" "unset/true"
touch "${manual_dir}/rancher-isolated"
check "env: after isolation, a rerun keeps the host isolated"  eq "$(iso)" "true/true"
rm -f "${manual_dir}/rancher-isolated"
check "env: --no-rancher is passed to OpenTofu"                eq "$( (HAULER_LAB_MANUAL_RANCHER=false; iso) )" "unset/false"
# cmd_manual option parsing (manual_up is replaced by a probe)
probe() { ( manual_up() { echo "up rancher=${HAULER_LAB_MANUAL_RANCHER:-default}"; }; cmd_manual "$@" ); }
check "cmd: plain 'manual' means up with Rancher"              eq "$(probe)" "up rancher=default"
check "cmd: --no-rancher alone means up without Rancher"       eq "$(probe --no-rancher)" "up rancher=false"
check "cmd: 'up --no-rancher' works too"                       eq "$(probe up --no-rancher)" "up rancher=false"
check "cmd: unknown options are refused"                       fails_with "unknown option '--bogus'" bash -c "$(declare -f die); source '${suite_dir}/lib/manual.sh'; cmd_manual --bogus"

# manual_provision_rancher against a fake ssh: what is sent where
mkdir -p "${tmp}/sshbin2" "${tmp}/mprov"
cat > "${tmp}/sshbin2/ssh" <<'FAKESSH'
#!/usr/bin/env bash
# records every call and whatever arrives on stdin (for `bash -s` that is the script)
printf '%s\n' "$*" >> "${FAKE_SSH_LOG}"
cat >> "${FAKE_SSH_STDIN}"
FAKESSH
chmod +x "${tmp}/sshbin2/ssh"
run_provision() { # <name of the run>: everything it sends is recorded under mprov/<name>.{log,stdin}
  export PATH="${tmp}/sshbin2:${PATH}" FAKE_SSH_LOG="${tmp}/mprov/$1.log" FAKE_SSH_STDIN="${tmp}/mprov/$1.stdin"
  : > "${FAKE_SSH_LOG}"; : > "${FAKE_SSH_STDIN}"
  manual_output() { case "$1" in rancher_private_ip) echo 10.99.1.50 ;; rancher_public_ip) echo 3.3.3.3 ;; esac; }
  manual_platform_versions() { [[ -z "${FAKE_VERSIONS_FAIL:-}" ]] || return 1; printf '2.15.3\nv1.21.0\nv1.36.4+rke2r1\n'; }
  manual_wait_ssh() { :; }
  log() { :; }
  manual_provision_rancher
}
( run_provision default ) </dev/null >/dev/null 2>&1 || true
check "rancher: the bootstrap gets versions, name, addresses and the default ingress (ingress-nginx)" grep -q "aif-rancher bash -s v1.36.4+rke2r1 2.15.3 v1.21.0 rancher.aif.test 10.99.1.50 3.3.3.3 ingress-nginx" "${tmp}/mprov/default.log"
check "rancher: the marker is set after success"             test -f "${manual_dir}/rancher-installed"
check "rancher: the password is generated, mode 0600"        bash -c "[[ -s '${manual_dir}/rancher-password' && \$(stat -c %a '${manual_dir}/rancher-password') == 600 ]]"
check "rancher: the password goes over stdin, never onto a command line" bash -c "pw=\$(cat '${manual_dir}/rancher-password'); grep -q \"\$pw\" '${tmp}/mprov/default.stdin' && ! grep -q \"\$pw\" '${tmp}/mprov/default.log'"
check "rancher: the script waits for the ingress controller before it installs Rancher" bash -c "a=\$(grep -n 'waiting for the ingress controller' '${suite_dir}/manual/bootstrap-rancher.sh' | head -1 | cut -d: -f1); b=\$(grep -n '^install_rancher()' '${suite_dir}/manual/bootstrap-rancher.sh' | head -1 | cut -d: -f1); [[ -n \$a && -n \$b && \$a -lt \$b ]]"
check "rancher: iptables is installed before RKE2 is installed and started" bash -c "f='${suite_dir}/manual/bootstrap-rancher.sh'; a=\$(grep -n 'install iptables-nft' \"\$f\" | head -1 | cut -d: -f1); b=\$(grep -n 'INSTALL_RKE2_METHOD=tar' \"\$f\" | head -1 | cut -d: -f1); c=\$(grep -n 'enable --now rke2-server' \"\$f\" | head -1 | cut -d: -f1); [[ -n \$a && -n \$b && -n \$c && \$a -lt \$b && \$b -lt \$c ]]"
check "rancher: the host is only declared ready after Rancher's own components settled" bash -c "f='${suite_dir}/manual/bootstrap-rancher.sh'; a=\$(grep -n 'finish installing its own components' \"\$f\" | head -1 | cut -d: -f1); b=\$(grep -n 'echo \"==> Rancher host ready\"' \"\$f\" | head -1 | cut -d: -f1); [[ -n \$a && -n \$b && \$a -lt \$b ]]"
check "rancher: the bootstrap script itself is piped in"     grep -q 'waiting for the Rancher API' "${tmp}/mprov/default.stdin"
rm -f "${manual_dir}/rancher-installed"
( HAULER_LAB_MANUAL_RKE2_INGRESS=traefik run_provision traefik ) </dev/null >/dev/null 2>&1 || true
check "rancher: the ingress controller can be chosen"        grep -q "ingress-nginx\|2.15.3 v1.21.0 rancher.aif.test 10.99.1.50 3.3.3.3 traefik" "${tmp}/mprov/traefik.log"
check "rancher: ... and traefik is what is passed on"        bash -c "grep -q ' 3.3.3.3 traefik\$' '${tmp}/mprov/traefik.log'"
rm -f "${manual_dir}/rancher-installed"
( FAKE_VERSIONS_FAIL=1 run_provision broken ) </dev/null >/dev/null 2>&1 && broken_rc=0 || broken_rc=$?
check "rancher: no marker and a failure when the versions cannot be determined" bash -c "[[ ${broken_rc} != 0 && ! -f '${manual_dir}/rancher-installed' ]]"
rm -f "${manual_dir}/rancher-installed" "${manual_dir}/rancher-password"

fake="${tmp}/faketk"; mkdir -p "${fake}"/{lib,components/a,testsuite/work,build,dist,out,registry,store-core,.docker,.claude,.git}
for f in aif-airgap lib/x.sh components/a/c testsuite/work/s build/b dist/d out/o registry/r store-core/s .docker/c .claude/c airgap.conf .git/h README.md; do echo x > "${fake}/${f}"; done
# shellcheck disable=SC2034  # toolkit_dir is read by manual_toolkit_tar in the subshell
listing="$( (toolkit_dir="${fake}"; manual_toolkit_tar) | tar -t )"
check "toolkit copy: includes the toolkit itself"    bash -c "grep -q 'aif-airgap' <<<'${listing}' && grep -q 'lib/x.sh' <<<'${listing}' && grep -q 'components/a/c' <<<'${listing}'"
check "toolkit copy: leaves out build output, stores, credentials and the testsuite" bash -c "! grep -qE 'testsuite|(^|/)build|dist|out/|registry|store-core|\.docker|\.claude|airgap\.conf|\.git' <<<'${listing}'"

# shellcheck disable=SC2154  # manual_state / manual_cfg are set by manual_init (lib/manual.sh)
printf '{"resources":[{"mode":"managed","type":"aws_instance"},{"mode":"managed","type":"aws_vpc"},{"mode":"data","type":"aws_ami"}]}' > "${manual_state}"
check "resource count ignores data sources"          eq "$(manual_resource_count)" 2
rm -f "${manual_state}"
check "resource count without a state is 0"          eq "$(manual_resource_count)" 0
# manual login: stub ssh records the command and what arrives on stdin; credentials come from a temp vars file
mkdir -p "${tmp}/sshbin"
cat > "${tmp}/sshbin/ssh" <<'FAKESSH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_SSH_LOG}"
cat >> "${FAKE_SSH_STDIN}"
printf '\n' >> "${FAKE_SSH_STDIN}"
FAKESSH
chmod +x "${tmp}/sshbin/ssh"
# shellcheck disable=SC2154  # set by manual_init
printf '{"resources":[{"mode":"managed","type":"aws_vpc"}]}' > "${manual_state}"; : > "${manual_cfg}"
printf 'application_collection_user_email: me@example.com\napplication_collection_user_token: TOKEN-APPCO\nsuse_ai_registration_code: CODE-SUSE\n' > "${base_vars}"
: > "${tmp}/ssh.log"; : > "${tmp}/ssh.stdin"
( PATH="${tmp}/sshbin:${PATH}" FAKE_SSH_LOG="${tmp}/ssh.log" FAKE_SSH_STDIN="${tmp}/ssh.stdin" manual_login ) >/dev/null 2>&1 || true
check "manual login: Application Collection login on the connected host" grep -q "aif-connected.*aif-airgap login dp.apps.rancher.io -u 'me@example.com' --password-stdin" "${tmp}/ssh.log"
check "manual login: SUSE Registry login uses the registration code"       grep -q "aif-airgap login registry.suse.com -u 'regcode' --password-stdin" "${tmp}/ssh.log"
check "manual login: passwords arrive on stdin"                              bash -c "grep -qx 'TOKEN-APPCO' '${tmp}/ssh.stdin' && grep -qx 'CODE-SUSE' '${tmp}/ssh.stdin'"
check "manual login: passwords never appear on a command line"               bash -c "! grep -q -e 'TOKEN-APPCO' -e 'CODE-SUSE' '${tmp}/ssh.log'"
rm -f "${manual_state}" "${manual_cfg}"
check "manual login without an environment says what to do"                  fails_with "run '.*manual' first" bash -c "$(declare -f die log ok warn need manual_init manual_resource_count manual_login); source '${suite_dir}/lib/manual.sh'; work='${tmp}/mwork'; base_vars='${base_vars}'; die() { echo \"\$*\" >&2; exit 1; }; manual_login"

# registry_has_login (aif-airgap)
printf '{"auths":{"dp.apps.rancher.io":{"auth":"x"}}}' > "${tmp}/helm-reg.json"
check "registry_has_login: stored login is found"      env HELM_REGISTRY_CONFIG="${tmp}/helm-reg.json" DOCKER_CONFIG="${tmp}/nodocker" bash -c "source '${toolkit}/lib/registry.sh'; registry_has_login dp.apps.rancher.io"
check "registry_has_login: other registry is not"      env HELM_REGISTRY_CONFIG="${tmp}/helm-reg.json" DOCKER_CONFIG="${tmp}/nodocker" bash -c "source '${toolkit}/lib/registry.sh'; ! registry_has_login registry.suse.com"
check "registry_has_login: no config at all is not"    env HELM_REGISTRY_CONFIG="${tmp}/none.json" DOCKER_CONFIG="${tmp}/nodocker" bash -c "source '${toolkit}/lib/registry.sh'; ! registry_has_login dp.apps.rancher.io"

# SAFETY: these run the real hauler-lab as a subprocess. They must use a throwaway work directory;
# with the default one, `manual destroy` would destroy a real environment (this happened once).
isolated_lab() { env HAULER_LAB_WORK="${tmp}/mwork" "${suite_dir}/bin/hauler-lab" "$@"; }
check "isolation: the tests' state is not the real one" bash -c "[[ '${tmp}/mwork' != '${suite_dir}/work'* ]]"
check "destroy without resources is a harmless no-op" bash -c "$(declare -f isolated_lab); suite_dir='${suite_dir}'; tmp='${tmp}'; isolated_lab manual destroy 2>&1 | grep -q 'nothing to destroy'"
check "status without resources says so"             bash -c "$(declare -f isolated_lab); suite_dir='${suite_dir}'; tmp='${tmp}'; isolated_lab manual status 2>&1 | grep -q 'no manual test environment'"
check "unknown manual command is refused"            fails_with 'unknown manual command' env HAULER_LAB_WORK="${tmp}/mwork" "${suite_dir}/bin/hauler-lab" manual bogus

if ${e2e}; then
  echo "manual mode: OpenTofu configuration (network: downloads the AWS provider once)"
  mkdir -p "${suite_dir}/work/tf-plugin-cache"
  export TF_PLUGIN_CACHE_DIR="${suite_dir}/work/tf-plugin-cache"
  check "tofu init"      env TF_DATA_DIR="${tmp}/tfdata" tofu -chdir="${suite_dir}/manual/terraform" init -input=false -no-color
  check "tofu validate"  env TF_DATA_DIR="${tmp}/tfdata" tofu -chdir="${suite_dir}/manual/terraform" validate -no-color
  check "tofu fmt"       tofu -chdir="${suite_dir}/manual/terraform" fmt -check -no-color
  echo "AWS credential check (network, read-only STS call with bogus credentials)"
  check "bogus credentials are rejected with the AWS error code" fails_with 'InvalidClientTokenId|SignatureDoesNotMatch|UnrecognizedClient' \
    env AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY AWS_REGION=eu-central-1 python3 -I "${suite_dir}/lib/aws-sts-check.py"

  echo "shim round trip: export -> import into a local registry (profile core, components aif + extra-images)"
  export HAULER_TOOLKIT_DIR="${toolkit}" HAULER_LAB_WORK="${tmp}/work" HAULER_LAB_CACHE="${AIRGAP_CACHE_DIR:-${suite_dir}/work/cache}"
  export HAULER_LAB_COMPONENTS="aif,extra-images"
  mkdir -p "${HAULER_LAB_CACHE}"
  bundle="${tmp}/bundles/aif-test-core"
  if bash "${lab_shim}" export --manifest "${lab}/artifacts.yml" --bundle "${bundle}" --profile core >"${tmp}/export.log" 2>&1; then
    pass=$((pass+1)); echo "  ok   export succeeds"
  else
    fail=$((fail+1)); echo "  FAIL export succeeds"; tail -15 "${tmp}/export.log"
  fi
  for f in ARTIFACTS.yaml METADATA SHA256SUMS SOURCE-DIGESTS.txt aif-airgap bin/hauler bin/helm; do
    check "bundle has ${f}" test -e "${bundle}/${f}"
  done
  check "ARTIFACTS.yaml is the lab manifest"        cmp "${lab}/artifacts.yml" "${bundle}/ARTIFACTS.yaml"
  check "METADATA carries the profile"              eq "$(awk -F= '$1=="profile"{print $2}' "${bundle}/METADATA")" core
  check "METADATA carries the manifest digest"      eq "$(awk -F= '$1=="manifest_sha256"{print $2}' "${bundle}/METADATA")" "$(sha256sum "${lab}/artifacts.yml" | awk '{print $1}')"
  check "SHA256SUMS covers the lab metadata files"  grep -q 'ARTIFACTS.yaml' "${bundle}/SHA256SUMS"
  check "bundle checksums verify"                   bash -c "cd '${bundle}' && sha256sum -c --quiet SHA256SUMS"
  check "no credentials in the bundle"              bash -c "! grep -rIl -e 'HARBOR_PASSWORD' -e 'password:' '${bundle}/build' 2>/dev/null | grep -q ."

  port=$((20000 + RANDOM % 20000))
  hauler="${bundle}/bin/hauler"
  echo placeholder > "${tmp}/placeholder.txt"
  "${hauler}" store add file "${tmp}/placeholder.txt" -s "${tmp}/dest" >/dev/null 2>&1
  "${hauler}" store serve registry -s "${tmp}/dest" --port "${port}" --readonly=false --directory "${tmp}/reg" >"${tmp}/serve.log" 2>&1 &
  reg_pid=$!
  up=false; for _ in $(seq 1 30); do curl -sf "http://localhost:${port}/v2/" >/dev/null 2>&1 && { up=true; break; }; sleep 1; done
  ${up} || { echo "registry did not start"; tail -5 "${tmp}/serve.log"; exit 1; }

  import_env=(HARBOR_REGISTRY="localhost:${port}" HARBOR_USERNAME=admin HARBOR_PASSWORD=s3cret HAULER_LAB_PLAIN_HTTP=true HAULER_LAB_CREATE_PROJECTS=false)
  check "import refuses a mismatching profile"      fails_with 'does not match' env "${import_env[@]}" bash "${lab_shim}" import --bundle "${bundle}" --profile suse
  if env "${import_env[@]}" bash "${lab_shim}" import --bundle "${bundle}" --profile core >"${tmp}/import.log" 2>&1; then
    pass=$((pass+1)); echo "  ok   import succeeds"
  else
    fail=$((fail+1)); echo "  FAIL import succeeds"; tail -15 "${tmp}/import.log"
  fi
  catalog="$(curl -s "http://localhost:${port}/v2/_catalog")"
  for repo in aif-system/aif-operator aif-system/aif-ui aif-images/ghcr.io/suse/aif-operator \
              aif-images/ghcr.io/suse/aif-ui aif-images/registry.suse.com/suse/kubectl aif-images/registry.suse.com/bci/bci-busybox; do
    check "Harbor layout: ${repo}"                  grep -q "\"${repo}\"" <<<"${catalog}"
  done
  check "import verified every expected artifact"   grep -q 'Import complete' "${tmp}/import.log"
  check "credentials are not written to the log"    bash -c "! grep -q s3cret '${tmp}/import.log'"

  # A missing artifact must fail the import's verification (here: a chart that was never published).
  yq -i '.spec.charts += [{"name":"ghost","repoURL":"x","version":"9.9.9","rewrite":"aif-system/ghost"}]' "${bundle}/build/components/aif/hauler/charts.yaml"
  (cd "${bundle}" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
  check "import fails when an expected artifact is missing" fails_with 'Missing in Harbor: aif-system/ghost' env "${import_env[@]}" bash "${lab_shim}" import --bundle "${bundle}" --profile core
  printf 'x' >> "$(ls "${bundle}"/haul/*.tar.zst | head -n1)"   # corrupt the haul after SHA256SUMS was written
  check "import fails on a tampered bundle"         fails_with 'FAILED|checksum' env "${import_env[@]}" bash "${lab_shim}" import --bundle "${bundle}" --profile core
fi

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
((fail == 0))
