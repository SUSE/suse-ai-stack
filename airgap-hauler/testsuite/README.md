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
| `ExpiredToken` / `InvalidClientTokenId` | The (temporary, `ASIA...`) credentials in `extra_vars.yml` expired. `hauler-lab run` and `destroy` check them first with a read-only STS call and stop before any download or provisioning; refresh `aws_access_key`, `aws_secret_key` and `aws_session_token` in `extra_vars.yml` (not in `airgap-lab/generated/`, which is regenerated) and rerun. Skip the check with `HAULER_LAB_SKIP_AWS_CHECK=true`. |
| Run stops with an AWS error | Fix the cause and run the same command again; completed phases are skipped. |

## Layout

```
testsuite/
├── README.md                          this document
├── SPIKE_REF                          pinned commit of the lab (suseai-882-air-gap-spike)
├── bin/hauler-lab                     entry point (offline, selftest, prepare, run, destroy, clean)
├── overlay/airgap-lab/scripts/artifacts.sh   the payload shim, copied into the worktree
├── profiles/{core,suse}.env           components per lab profile; suse.apps.list for Qdrant/Ollama
├── lib/                               login isolation, extraction of the lab's Blueprint values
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

**Not yet verified:** profile `suse` in the real lab (Qdrant and Ollama deployment and probes);
the import with Harbor credentials other than the lab's admin account; chatbot/vendor/GPU
(unsupported). aif-airgap's own `configure` and `install.sh` are not exercised by this hook,
because the lab uses its own (they would need a second hook that replaces the lab's `install`
phase).

**Timing and cost of the first run** (for planning): about 1 h 50 min wall clock from first
provisioning to the end of verification, dominated by the upload of the bundle (about 35 minutes
over a ~3 MB/s uplink) and the retries described above; a clean run is shorter.
