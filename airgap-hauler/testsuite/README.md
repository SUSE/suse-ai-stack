# Testsuite: testing the aif-airgap installation in the air-gap lab

This testsuite runs the **suse-ai-stack air-gap lab** (branch `suseai-882-air-gap-spike`) with
**aif-airgap as the payload**. The lab provisions a realistic AWS environment (Rancher/RKE2
clusters, a private-CA Harbor, Gitea, an nftables gate that rejects public egress) and then
installs and verifies SUSE AI Factory purely from Harbor. With this testsuite, everything in
Harbor comes from an aif-airgap bundle instead of from the lab's own skopeo/helm export, so the
lab's checks become an independent judge of aif-airgap.

```
 your machine (connected)                         AWS lab (isolated)
 ─────────────────────────                        ─────────────────────────────────────────
 hauler-lab offline   ← free: compare with the lab's own artifact list
 hauler-lab run  ──► setup_airgap_lab.sh (unchanged, from the spike branch)
                       │ mirror-export  ──► scripts/artifacts.sh export   ← aif-airgap build
                       │ provision, services (Harbor, Gitea)
                       │ transfer-import ─► scripts/artifacts.sh import   ← aif-airgap load + publish
                       │ configure, isolate     (lab: registries.yaml, fail-closed mirrors, nftables)
                       │ install                (lab: Rancher upgrade, AIF from Harbor)
                       └ suse-apps, verify      (lab: Qdrant/Ollama, positive + negative probes)
```

## How the hook works

The lab talks to its payload through one script, `airgap-lab/scripts/artifacts.sh`
(`export|import|mirror --manifest --bundle --profile`, plus environment variables for the
registries). The testsuite supplies a drop-in replacement for exactly that script
(`overlay/airgap-lab/scripts/artifacts.sh`). Nothing else in the lab is changed:

| Step | Original | With the shim |
|---|---|---|
| `export` (controller) | skopeo/helm download into a bundle | `aif-airgap build` with `lab/airgap.lab.conf`; the result is moved to the lab's bundle path and gets the lab's metadata files (`ARTIFACTS.yaml`, `METADATA`, `SOURCE-DIGESTS.txt`, `SHA256SUMS`) |
| `import` (services node) | `helm push` + `skopeo copy` | bundle's own `aif-airgap load` (checksums) + `publish --create-projects`, then every expected chart and image is checked in Harbor |

The shim is installed into a **separate, disposable git worktree** of the spike branch
(detached, pinned to a known commit). Your own checkout of the spike branch and the spike
branch itself are never modified.

The image and chart layout in Harbor is the one the lab expects (`aif-system`, `aif-appco`,
`aif-suse` for charts; `aif-images/<source host>/<repo>:<tag>` for images). It is configured in
`../lab/airgap.lab.conf` and `../lab/repositories.lab.conf`.

## Prerequisites

* An AWS account and the lab's configuration in **`extra_vars.yml`** in the repository root
  (copy `extra_vars.yml.aws.example`; keep it out of git, it already is ignored). The same file the
  spike's `setup_airgap_lab.sh` uses. The testsuite never copies it.
* Tools: `ansible-galaxy`, `ansible-playbook`, `docker`, `git`, `helm`, `jq`, `skopeo`, `tofu`,
  `yq` (mikefarah v4), `curl`, `sha256sum`, `tar`. `hauler` and the bundled `helm` are downloaded
  (pinned, checksum-verified) when needed.
* For profile `suse`: Application Collection and SUSE Registry credentials, either in
  `extra_vars.yml` or as `APPCO_USERNAME`/`APPCO_PASSWORD` and
  `SUSE_REGISTRY_USERNAME`/`SUSE_REGISTRY_PASSWORD`. The lab itself needs them too.
* Generous free disk space: `testsuite/work/` holds the stores and the bundle (the Rancher and
  application images are several GB), and the bundle is copied to the services node as well.

## Quick start

All commands are run from `airgap-hauler/` (`testsuite/bin/hauler-lab` is the entry point).

```bash
cd airgap-hauler
export PATH="$PWD/testsuite/bin:$PATH"

# 1. Free checks. No AWS resources, no cost.
hauler-lab selftest              # tests of the hook itself (quick)
hauler-lab selftest --e2e        # + export -> import round trip against a local registry (~200 MB)
hauler-lab offline               # does aif-airgap mirror everything the lab needs? (profile core)
hauler-lab --profile suse offline

# 2. Prepare the lab worktree and validate the configuration. Still no AWS resources.
hauler-lab run --prepare-only

# 3. The real run (billable AWS resources, resumable).
hauler-lab run                   # profile core
hauler-lab --profile suse run    # core + Qdrant and Ollama

# 4. Look at the result, any time.
hauler-lab run --status

# 5. Always tear it down when finished.
hauler-lab destroy
hauler-lab clean                 # optional: remove the worktree (refused while resources are tracked)
```

`hauler-lab run` re-runs `offline` first and stops if aif-airgap does not cover the lab's
artifact list, so a broken payload does not cost AWS time. `--skip-offline` skips that.
A failed run is resumed by running the same command again (the lab keeps phase markers).

### What a successful run proves

The lab's own `verify` phase collects evidence under `<worktree>/airgap-lab/generated/evidence`
(path printed at the end). In short, with artifacts delivered by aif-airgap:

* Rancher is upgraded and AIF (operator and UI extension) is installed from Harbor, in the
  lab's `combined` mode, with the private CA configured through AIF's Settings.
* Every workload image comes from Harbor (`harbor.airgap.test/aif-images/<host>/...`); nodes
  have no upstream fallback.
* Profile `suse`: Qdrant and Ollama are deployed from the mirrored charts on the management
  and the downstream cluster and answer their APIs.
* Negative probes: public egress from the nodes and pods is rejected.

When something fails the failing phase tells you which side is at fault: a missing chart or
image points to the payload (aif-airgap); a trust, DNS or Fleet problem points to the lab or AIF.

## Manual mode: hosts to try aif-airgap by hand, including a Rancher to install into

The lab above automates a whole installation. `hauler-lab manual` is the opposite: it creates the hosts of an
air-gapped workflow and leaves every aif-airgap step to you, up to and including the installation into a
Rancher.

```
 your machine ──ssh──► aif-connected  (internet: aif-airgap build)
        │                   │  scp (private network)
        │                   ▼
        ├──ssh──────► aif-airgapped (NO route to the internet: load, certs, serve, configure, install.sh)
        │                   │  kubectl / helm / registry (private network)
        └──ssh, https─► aif-rancher  (RKE2 + Rancher; cut off from the internet after its installation)
```

```bash
hauler-lab manual                  # create and provision the hosts (about 20 minutes), then print the commands
hauler-lab manual --no-rancher     # only the two hosts (cheaper, faster; no cluster to install into)
hauler-lab manual status           # print the commands again
hauler-lab manual plan             # show what would be created; read-only
hauler-lab manual login            # optional: log the connected host into Application Collection / SUSE Registry
hauler-lab manual destroy          # remove everything again
```

When it is ready it prints: **how to log in** to the hosts, **one command to transfer** the bundle that
`aif-airgap build` generated from the connected to the air-gapped host, **how to reach Rancher** (UI,
credentials, and how to hand `registries.yaml` over to the Rancher node), and **one command to destroy
everything**. Example of the printed access block:

```
ssh -F testsuite/work/manual/ssh_config aif-connected     # internet, build here
ssh -F testsuite/work/manual/ssh_config aif-airgapped     # no internet, reached through the connected host
scp ~/airgap-hauler/dist/aif-airgap-*.tar* aif-airgapped: # run on the connected host after the build
<ip> rancher.aif.test   # /etc/hosts line for the Rancher UI on your machine
hauler-lab manual destroy
```

Components that pull from Application Collection or the SUSE Registry (for example `aif-blueprints`, which is
part of the default component set) need a login on the connected host. Either log in by hand
(`read -rs T; printf '%s' "$T" | aif-airgap login dp.apps.rancher.io -u <email> --password-stdin; unset T`)
or run `hauler-lab manual login` on your machine, which does that for you with the credentials from
`extra_vars.yml` (opt-in; the password travels over stdin, is stored on the host only and disappears with it).
`aif-airgap -c aif ...` needs no login.

### Full manual validation, step by step

```bash
# 1. on aif-connected: build (pick the components and the AIF version you want to validate)
aif-airgap --aif-version 2.5.0 -c aif build            # add aif-blueprints after `hauler-lab manual login`
scp ~/airgap-hauler/dist/aif-airgap-*.tar* aif-airgapped:

# 2. on aif-airgapped: unpack, load, serve the registry (TLS is required by AIF), configure
sha256sum -c aif-airgap-*.tar.sha256 && tar xf aif-airgap-*.tar && rm aif-airgap-*.tar && cd aif-airgap-*/
./aif-airgap load
IP=$(hostname -I | awk '{print $1}')
./aif-airgap certs "$IP"                               # CA and server certificate in out/tls/
nohup ./aif-airgap serve --port 5000 > serve.log 2>&1 &   # keeps serving in the background
./aif-airgap configure "$IP:5000" --ca-file out/tls/ca.crt

# 3. hand registries.yaml to the Rancher node (printed by `hauler-lab manual`, run on aif-airgapped)
scp out/registries.yaml out/rke2-airgap-config.yaml out/tls/ca.crt aif-rancher:/tmp/
ssh aif-rancher 'sudo install -m 0600 /tmp/registries.yaml /etc/rancher/rke2/registries.yaml && \
  sudo install -m 0644 /tmp/ca.crt /etc/rancher/rke2/airgap-ca.crt && sudo systemctl restart rke2-server'

# 4. install AIF into Rancher from the registry, then look at the result
./out/install.sh
kubectl -n aif-operator get pods
```

The Rancher node has no internet access, so a gap in the mirror shows up as an `ImagePullBackOff` instead of
being hidden by a silent download from the internet. Open the Rancher UI (the `/etc/hosts` line is in the
printed block) to see the AIF extension.

What exists afterwards (all in the region of your `extra_vars.yml`, its own VPC `10.99.0.0/16`):

| | connected host | air-gapped host | Rancher host |
|---|---|---|---|
| Subnet | public, route to an internet gateway | private, **no route out**; security group allows traffic inside the VPC only | public subnet, but **cut off after the installation**: its security group allows traffic inside the VPC only |
| Reachable from | your public IP (/32) over SSH | the connected host only (your SSH config jumps through it) | your public IP (/32): SSH and the Rancher UI (443) |
| Installed | the toolkit in `~/airgap-hauler`; `yq`, `helm`, `hauler` in `~/bin` (pinned, checksum-verified); `aif-airgap` on `PATH`; `jq`, `openssl`, `rsync` | the same toolkit and tools, copied from the connected host (it cannot download anything); `kubectl` and a kubeconfig for the Rancher cluster; `rancher.aif.test` in `/etc/hosts`; SSH alias `aif-rancher` | RKE2, cert-manager and Rancher (single node, `rancher.aif.test`); versions taken from the AIF release manifest |
| OS / size | Amazon Linux 2023, `m6i.large`, 160 GB | same | Amazon Linux 2023, `m6i.xlarge`, 100 GB |

The Rancher host is installed *with* internet access (RKE2, cert-manager and Rancher come from their upstream
sources) and then isolated by switching its security group's egress to "inside the VPC only". From then on it can
only pull images from your registry. RKE2 and Rancher versions follow the AIF release you validate
(`HAULER_LAB_MANUAL_AIF_VERSION`, default: the toolkit's; e.g. AIF 2.4.0 and 2.5.0 both use Rancher 2.15.3, with RKE2
v1.36.4 and v1.36.6). Rancher's own bootstrap password is generated and printed; Rancher asks for a new one at the
first login.

The hosts are connected by dedicated keys (one from the connected to the air-gapped host, one from the air-gapped
host to the Rancher node), which is why `scp` and `ssh aif-rancher` need no password or agent forwarding. At the
end of the setup the command checks and reports: the connected host reaches the internet, the air-gapped host and
the Rancher host do **not**, all tools run, a 2 MB test file arrives intact, `kubectl get nodes` works from the
air-gapped host, and Rancher answers at `https://rancher.aif.test/ping`.

Settings (environment or `hauler-lab.conf`):

| Variable | Default | Meaning |
|---|---|---|
| `HAULER_LAB_MANUAL_RANCHER` | `true` | `false` = two hosts only (same as `--no-rancher`) |
| `HAULER_LAB_MANUAL_AIF_VERSION` | the toolkit's | AIF release whose manifest decides the Rancher, cert-manager and RKE2 versions |
| `HAULER_LAB_MANUAL_RANCHER_VERSION`, `_CERT_MANAGER_VERSION`, `_RKE2_VERSION` | from the manifest | pin a version explicitly |
| `HAULER_LAB_MANUAL_RANCHER_HOSTNAME` | `rancher.aif.test` | name of the Rancher server |
| `HAULER_LAB_MANUAL_RKE2_INGRESS` | `ingress-nginx` | ingress controller of the Rancher node: `ingress-nginx`, `traefik`, or `default` (RKE2's own choice). RKE2 v1.36 switched its default from ingress-nginx to Traefik; ingress-nginx is deprecated there and removed later, but it is the long-proven combination with Rancher. Only the Rancher UI depends on it, AIF does not. |
| `HAULER_LAB_MANUAL_INSTANCE_TYPE` / `_RANCHER_INSTANCE_TYPE` | `m6i.large` / `m6i.xlarge` | instance types |
| `HAULER_LAB_MANUAL_VOLUME_GB` | `160` | disk of the connected and air-gapped host: a full bundle of about 28 GB exists three to four times on a host while it is built or loaded |
| `HAULER_LAB_MANUAL_SUFFIX` | `man` | part of all resource names |
| `HAULER_LAB_SSH_KEY`, `AIF_AIRGAP_CONTROLLER_CIDR` | detected | private key if it cannot be found from `aws_ssh_public_key`; SSH source if your public IP cannot be detected |

The AWS settings (`aws_region`, `aws_az1`, `aws_resource_prefix`, `aws_resource_owner`, `aws_ssh_*`, credentials)
come from the same `extra_vars.yml` as the lab.

**Cost and state:** with Rancher three instances plus storage, roughly 0.6 USD per hour (two instances without,
roughly 0.3; estimates, check your region). Run `hauler-lab manual destroy` when finished; it refuses to claim
success while resources are still tracked. The OpenTofu state lives in `testsuite/work/manual/` (not in the lab
worktree, so the lab and this mode never touch each other's resources). Do not delete that directory while the
hosts exist. Like the lab, `manual` and `manual destroy` check your AWS credentials first and stop with a clear
message if they have expired.

**Running `manual` again** on an existing environment is safe: the toolkit is re-copied without touching builds,
and an installed Rancher is left alone (it cannot be reinstalled after it has been cut off) and stays isolated. On
an environment created before the Rancher host existed it adds the Rancher host. It also applies the disk size
default (160 GB), which grows the root volume of the existing hosts in AWS; the file system is only grown at the next
boot.

**Not included:** storage for workloads. RKE2 has no default StorageClass, so blueprints that need persistent
volumes need one first. The AIF operator itself does not.

## Profiles

| Profile | Components (`profiles/<name>.env`) | Lab content |
|---|---|---|
| `core` (default) | `aif`, `rancher`, `extra-images` | Rancher 2.14.3 and 2.15.3 (upgrade hops) + AIF 2.4.0 operator/UI + helper image |
| `suse` | `core` + `extra-apps` | + Qdrant (SUSE Registry) and Ollama (Application Collection); their images are discovered with the values of the lab's own Blueprints (`airgap-lab/fixtures/blueprints`) |

`chatbot`, `vendor` and `all` are refused with a clear message: they need Blueprint closures
(Open WebUI, LiteLLM, NVIDIA) that the testsuite does not model yet. GPU workers
(`num_worker_nodes_gpu > 0` in `nodes.yml`) and `AIF_SOURCE_DIR` source builds are refused too.

## Configuration

Environment variables or `testsuite/hauler-lab.conf` (shell syntax, ignored by git):

| Variable | Default | Meaning |
|---|---|---|
| `AIF_AIRGAP_PROFILE` / `--profile` | `core` | `core` or `suse` |
| `AIF_AIRGAP_BASE_VARS` | `<repo>/extra_vars.yml` | AWS and registration settings |
| `HAULER_LAB_SPIKE_REF` | commit in `SPIKE_REF` | commit or branch of the lab to check out |
| `HAULER_LAB_WORKTREE` | `<repo>.hauler-lab` (next to the repo) | where the lab checkout lives |
| `HAULER_LAB_WORK` | `testsuite/work` | stores, builds and downloads of the payload |
| `HAULER_LAB_NODES` | none | file copied to `airgap-lab/nodes.yml` (node counts/types, CPU only) |
| `AIF_AIRGAP_TOFU_WORKSPACE` | `suseai-hauler-airgap` | OpenTofu workspace |
| `AIF_AIRGAP_RESOURCE_SUFFIX` | `hlag` | suffix of AWS resource and key names |

The workspace and suffix differ from the lab's defaults (`suseai-882-airgap`, `882ag`), so this
lab never collides with one started directly from the spike checkout. All other lab settings
(`AIF_AIRGAP_INSTALL_MODE`, `AIF_AIRGAP_CA_MODE`, `AIF_AIRGAP_GITEA_TLS`, `AIF_AIRGAP_SSH_KEY`, ...)
work as described in the lab's README (`<worktree>/airgap-lab/README.md`) because `hauler-lab run`
simply starts the lab's `setup_airgap_lab.sh`.

## Important: state, cost and safety

* **Cost.** The lab creates billable AWS resources (default: one `m6i.2xlarge` and two
  `m6i.xlarge`, roughly 0.8 USD per hour on demand, plus storage; check your region's prices).
  Run `hauler-lab destroy` when you are done.
* **State lives in the worktree.** OpenTofu keeps its state below
  `<worktree>/roles/vm/terraform`. Deleting the worktree by hand loses it and orphans the AWS
  resources. `hauler-lab clean` refuses while resources are tracked.
* **Secrets.** Generated lab credentials (Harbor, Gitea, Rancher passwords, CA key) are written
  by the lab to ignored, mode-0600 files in the worktree. Source-registry credentials passed to the
  payload go into a private temporary directory, not into `~/.docker` or Helm's config. The
  Harbor password is handed to aif-airgap through a mode-0600 file.
* **The worktree is disposable.** The shim is installed there as a modification of a tracked
  file. Do not commit from it.

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| `offline` reports "In the lab but NOT mirrored" | The lab's artifact list changed or a component misses something. Fix the profile/component, or pin the spike commit in `SPIKE_REF`. |
| `offline` for `suse` fails to pull a chart | Missing Application Collection / SUSE Registry credentials. |
| `cannot resolve '<ref>'` | The spike commit is not in your clone: `git fetch origin suseai-882-air-gap-spike`. |
| "worktree has local changes besides the payload shim" | Something modified the worktree. Inspect `git -C <worktree> status`, discard, rerun `prepare`. |
| `Missing in Harbor: <repo>:<tag>` during import | The publish did not deliver that artifact. Compare with `build/components/*/hauler/` in the bundle on the services node. |
| Import fails on the services node with a checksum error | The transfer was corrupted or the bundle changed after export; re-run the `bundle-export` phase (`hauler-lab run --reset-progress` then `run`). |
| Pods cannot pull images in the lab | Compare `registries.yaml` on a node with the repository layout (`aif-images/<host>/...`). |
| A step hangs for ~15 minutes, then the run fails with "unreachable" | A long-lived SSH session stalled (observed: packets of one established flow silently dropped on the path to AWS). `hauler-lab` enables SSH keep-alives and Ansible connection retries (`ANSIBLE_SSH_ARGS`, `ANSIBLE_SSH_RETRIES` override them); rerun the same command to resume. |
| The same step hangs again after a restart | A stale SSH "master" connection from the earlier run is being reused. Find it with `ps -eo pid,cmd | grep "ssh: .*cp/"`, kill it, remove its socket in `~/.ansible/cp/`, rerun. |
| First import fails with `unknown flag: --ca-file` | Old bundle built before the fix (Hauler 2.1.2 has no such flag). Re-export. |
| `Timeout when waiting for <ip>:22` on the services node (the other nodes are fine) | Your public IP changed (VPN, other network): the lab only allows SSH to the services node from the IP it detected on the first run and reuses it afterwards. `hauler-lab controller-cidr` shows both addresses; `hauler-lab run` now adopts the new IP automatically (override with `AIF_AIRGAP_CONTROLLER_CIDR=<ip>/32`), and the lab updates the security group in place. |
| `Reopening egress ...` then `UNREACHABLE` for IPs that are not your current nodes | Leftover `generated/inventory.yml` / `discovered-vars.yml` of an earlier, destroyed lab (the lab's own destroy keeps them). `hauler-lab run` now moves them aside automatically when their hosts are not in the current OpenTofu outputs, and `destroy` renames them to `*.destroyed-<time>`. |
| `manual`: "Rancher ... does not answer" | The script prints diagnostics (ingress classes and ingresses, controller pods, listeners, Rancher's log tail) and says whether Rancher is healthy inside the cluster but not reachable through the ingress controller. Try `HAULER_LAB_MANUAL_RKE2_INGRESS=traefik` (or `ingress-nginx`) on a fresh `manual`. |
| `manual`: installing Rancher failed | The hosts exist and bill. A failed installation is not reliably repaired in place (leftover pods, half-applied charts, a damaged pod network). Run `hauler-lab manual rancher-reset` (a new Rancher host; network, keys and the other hosts stay), then `hauler-lab manual` again. The script's output shows the failing step. |
| Pods on the Rancher node end in `ImagePullBackOff` after `install.sh` | The node cannot reach the internet, by design, so an image is missing from the mirror or `registries.yaml` was not applied there. `kubectl -n <namespace> describe pod <pod>` (events) shows the image that could not be pulled; compare it with `aif-airgap info` on the air-gapped host. |
| `manual` fails while provisioning, the hosts exist | They are billing. Rerun `hauler-lab manual` (provisioning is repeatable) or `hauler-lab manual destroy`. Logs: `testsuite/work/manual/{apply,destroy,plan}.log`. |
| `ExpiredToken` / `InvalidClientTokenId` | The (temporary, `ASIA...`) credentials in `extra_vars.yml` expired. `hauler-lab run` and `destroy` check them first with a read-only STS call and stop before any download or provisioning; refresh `aws_access_key`, `aws_secret_key` and `aws_session_token` in `extra_vars.yml` (not in `airgap-lab/generated/`, which is regenerated) and rerun. Skip the check with `HAULER_LAB_SKIP_AWS_CHECK=true`. |
| Run stops with an AWS error | Fix the cause and run the same command again; completed phases are skipped. |

## Layout

```
testsuite/
├── README.md                          this document
├── SPIKE_REF                          pinned commit of the lab (suseai-882-air-gap-spike)
├── bin/hauler-lab                     entry point (offline, selftest, prepare, run, destroy, clean)
├── overlay/airgap-lab/scripts/artifacts.sh   the payload shim, copied into the worktree
├── manual/                            `hauler-lab manual`: terraform/ (VPC, 3 hosts), bootstrap-connected.sh, bootstrap-rancher.sh
├── profiles/{core,suse}.env           components per lab profile; suse.apps.list for Qdrant/Ollama
├── lib/                               login isolation, Blueprint values, manual.sh (the manual mode)
└── tests/run.sh                       tests of the hook (--e2e adds the registry round trip)
../lab/                                aif-airgap configuration for the lab layout + comparison scripts
```

## Extending

* **A new lab profile:** add `profiles/<name>.env` (components and settings). Charts the profile
  needs go into `profiles/<name>.apps.list` (`<alias> <chart> <version>`); the lab's Blueprint
  values are picked up automatically by chart name. Add the aliases to `../lab/repositories.lab.conf`
  and run `hauler-lab --profile <name> offline`: it tells you what the lab needs that is missing.
* **A new aif-airgap component** (see `../docs/ADDING-COMPONENTS.md`): add it to a profile's
  `HAULER_PROFILE_COMPONENTS`.
* **A newer lab:** set `HAULER_LAB_SPIKE_REF` (or change `SPIKE_REF`), run `selftest --e2e` and `offline`.

## What is verified, and what is not

**Verified in the real lab (first AWS run, profile `core`, 2026-12-08):** with aif-airgap as the
only payload, the lab's own phases ran to "Air-gap qualification completed successfully":
export, upload of the 6.5 GB bundle, checksum verification and import on the services node
(`aif-airgap load` + `publish --create-projects` into the private-CA Harbor, then the
per-artifact check), the lab's configure (fail-closed RKE2 mirrors), isolation (nftables
gate), Rancher upgrade to 2.15.3 and AIF 2.4.0 install from Harbor, and the verify phase. The
lab's evidence shows the operator and UI running from
`harbor.airgap.test/aif-images/ghcr.io/suse/aif-{operator,ui}:2.4.0` with the Helm releases
deployed. All 42 AWS resources were destroyed afterwards.

Bugs only the real lab could find (all fixed, with regression tests):

* `hauler store copy` has no `--ca-file` in Hauler v2.1.2, so the first import failed. `publish`
  now hands the CA to Hauler via `SSL_CERT_FILE`.
* A build whose components contain no files (e.g. `extra-images` alone) aborted silently.
* Ansible reused a dead SSH connection for ~15 minutes (see Troubleshooting); `hauler-lab` now
  enables SSH keep-alives and connection retries.

Verified without AWS (`selftest --e2e`, `offline`): the shim's argument handling and refusals;
the export in the lab's bundle format using the lab's real `run.sh mirror-export`; the import and
its verification against a local registry, including detection of a missing artifact and of a
tampered bundle; and identical image and chart sets compared with the lab's `artifacts.yml` for
`core` (38 images, 4 charts) and `suse` (41 lab images, all covered; one extra image comes from
the Ollama chart's own `helm.sh/images` annotation).

**Manual mode, verified live (2026-12-16):** `hauler-lab manual` created the 13 AWS resources, provisioned both
hosts in about two minutes, and its own checks passed (connected host online, air-gapped host offline, tools on
both, scp with checksum). Following the printed instructions by hand then worked: `aif-airgap -c aif build` on the
connected host (357 MB bundle), the printed `scp` (3 s), checksum verification, unpack and `aif-airgap load` on
the air-gapped host, whose store then listed the AIF images, charts and release manifest. All 13 resources were
destroyed afterwards. A unit test that wrongly used the real state destroyed that environment early once; the
tests now use a throwaway work directory.

**Manual mode with Rancher, verified live (2026-12-17):** all 15 AWS resources were created, the three hosts provisioned
and the environment's own checks passed (Rancher answers through the ingress, the Rancher host has no internet access
after its installation, `kubectl` works from the air-gapped host). Then the printed instructions were followed by hand:
`aif-airgap -c aif build`, the printed `scp`, unpack, `load`, `certs`, `serve`, `configure`, `registries.yaml` handed to
the Rancher node, `./out/install.sh`. Result: **AIF 2.4.0 installed into a Rancher whose node has no internet access**,
from the registry on the air-gapped host (`aif-operator` running from `<registry>/suse/aif-operator:2.4.0`, `aif-ui` and
`aif-ui-server` deployed, `InstallAIExtension` `Installed`, the `aif-ui` plugin registered in Rancher). All 15 resources
were destroyed afterwards. The live run found these problems in the environment, all fixed:

* **Amazon Linux 2023 has no `iptables`.** The CNI's port-mapping plugin needs it for every pod with a host port, so
  the ingress controller (nginx and Traefik alike) could never start: "Rancher does not answer". Each failed attempt
  also leaked a pod IP until the node's 254 addresses were gone. The script installs `iptables-nft` first.
* **RKE2 v1.36 deploys Traefik instead of ingress-nginx by default.** The environment now uses ingress-nginx by default
  (`HAULER_LAB_MANUAL_RKE2_INGRESS` selects), and waits for the ingress controller before installing Rancher (its
  admission webhook rejects Ingresses until the controller runs).
* **Rancher installs its own components (Fleet, the webhook, ...) minutes after its API answers**, and they pull images.
  The host is therefore cut off only after they have settled; otherwise the AIF operator's pre-install hook waits
  forever for the Fleet CRD.
* After `rancher-reset` the air-gapped host's `/etc/hosts` line and `aif-rancher` SSH alias still pointed at the old
  instance. They are replaced now.

One component stays unhappy by design: Rancher's *Turtles* (Cluster API support, not used by AIF) cannot pull its
images on the isolated node.

**Not yet verified:** profile `suse` in the real lab (Qdrant and Ollama deployment and probes);
the import with Harbor credentials other than the lab's admin account; chatbot/vendor/GPU
(unsupported). aif-airgap's own `configure` and `install.sh` are not exercised by this hook,
because the lab uses its own (they would need a second hook that replaces the lab's `install`
phase).

**Timing and cost of the first run** (for planning): about 1 h 50 min wall clock from first
provisioning to the end of verification, dominated by the upload of the bundle (about 35 minutes
over a ~3 MB/s uplink) and the retries described above; a clean run is shorter.
