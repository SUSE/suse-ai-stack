# Testing aif-airgap in the suse-ai-stack air-gap lab

Findings from reading `~/dev/suse-ai-stack`, branch `suseai-882-air-gap-spike`
(`setup_airgap_lab.sh` and `airgap-lab/`). Nothing was run: the lab provisions
billable AWS resources. Everything below comes from reading the scripts, plus one
local check (marked *verified*).

## What the lab gives us

`./setup_airgap_lab.sh` provisions on AWS (OpenTofu workspace `suseai-882-airgap`):

```
seed/controller (your machine)
  │ SSH/rsync, only before isolation
  ▼
services VM (RKE2): Harbor (private-CA TLS, auth) + Gitea     ← the "air-gapped host" of aif-airgap
  ▲ 443                       ▲ 443
management RKE2 (Rancher+AIF)   downstream RKE2          ← nftables-isolated, fail-closed RKE2 mirrors
```

It then runs, in order (each phase resumable via markers in `airgap-lab/generated/state/`):

| Lab phase | What it does | aif-airgap equivalent |
|---|---|---|
| `mirror-export` (`scripts/artifacts.sh export`, from `artifacts.yml`) | skopeo/helm download into a checksummed bundle | `build` |
| `transfer-import` (`01-import-bundle.yml`, `artifacts.sh import`) | rsync bundle to services VM, `helm push` + `skopeo copy` into Harbor | transfer, `load`, `publish` |
| `configure` | Harbor CA, `registries.yaml`, `disable-default-registry-endpoint: true` | `configure` (`registries.yaml`) |
| `isolate` | nftables host+pod egress rejection | not our job |
| `install` (`03-install-aif.yml`) | Rancher upgrade hops + AIF from Harbor with a values template | `out/install.sh` |
| `suse-apps`, `verify` | deploys Qdrant/Ollama, positive and negative probes | the actual acceptance test |

Profiles: `core` (Rancher + AIF), `suse` (+ Qdrant, Ollama), `chatbot`, `vendor`, `all`.
Local prerequisites (`ansible-*`, `docker`, `helm`, `jq`, `skopeo`, `tofu`, `yq`) are all
present on this machine and `extra_vars.yml` exists. Cost is roughly 0.8 USD/hour on
demand for `m6i.2xlarge` + 2x `m6i.xlarge` (list-price estimate, check your region),
plus EBS. `./destroy_airgap_lab.sh` tears it down.

## Recommendation: replace only export + import, keep the lab's verification

(Status: the aif-airgap side and the lab-side hook ([`testsuite/`](../testsuite/README.md)) are done and tested locally; the first run against AWS is outstanding.)

The lab's `configure`, `isolate`, `install` and `verify` phases already assert the
important things: pods run images from Harbor, charts install from Harbor, the
catalog indexes the mirror, public egress is rejected. If aif-airgap fills Harbor in
the layout those phases expect, the lab becomes an independent judge of our
artifacts, with no changes to its install logic.

Lab layout that our output must match:

| Artifact | Lab location in Harbor |
|---|---|
| AIF/Rancher charts | project `aif-system`: `harbor/aif-system/aif-operator` |
| App Collection / SUSE Registry / NVIDIA charts | projects `aif-appco`, `aif-suse`, `aif-nvidia` |
| Images | project `aif-images`, **source host kept in the path**: `harbor/aif-images/ghcr.io/suse/aif-operator:<tag>` |
| Node mirror | per source host: `rewrite "^(.*)" → "aif-images/<host>/$1"` |

### Status of the aif-airgap side

Implemented here (offline tests plus a local end-to-end test, no AWS needed):

| Gap found by reading the lab | Now |
|---|---|
| Host-prefixed image layout | `MIRROR_LAYOUT=host-prefixed` + `IMAGE_PREFIX=aif-images` (Hauler `rewrite` per image). A first attempt (repeating the host in the rewrite) did not survive `store copy`; baking the project into the path does. `registries.yaml` rewrites `^(.*)$` to `<prefix>/<host>/$1`. |
| Per-repo chart projects | `REPOSITORIES_CONF` (`lab/repositories.lab.conf`) maps aliases to the lab's projects (`aif-system`, `aif-appco`, `aif-suse`, `aif-nvidia`) |
| Registry authentication | `publish`/`configure` take `--registry-user` + `--registry-password-file`: `hauler login`, `auth` in `registries.yaml` (0600), `helm registry login`, pull Secret, chart-pull credentials and Settings secret references. The password is never on a command line or in `airgap.env`. |
| Harbor projects | `publish --create-projects` (Harbor API; 201/409 are fine) |
| Fail-closed mirrors | `configure` writes `rke2-airgap-config.yaml` (`disable-default-registry-endpoint: true`) |
| Rancher hops | `RANCHER_EXTRA_VERSIONS` and a curated image list (`RANCHER_IMAGES_TXT`) |
| Lab helper image | generic `extra-images` component (`EXTRA_IMAGES`) |

Measured against the lab (`lab/compare-with-lab.sh <artifacts.yml> core`): the image set for
profile `core` is identical (38 images, no differences either way). The AIF images
(operator, UI, kubectl) are derived independently from the charts. The Rancher list is a
snapshot taken from the lab, so that part is not independent evidence.

Local end-to-end (`tests/e2e-local.sh`, 14 checks): build with the lab config, publish to a
local Hauler registry, `configure`, then render the mirrored `aif-operator` chart. Every
workload image resolves to `<registry>/aif-images/<source host>/<repo>`, charts install from
`aif-system`, the UI extension chart URL points to `aif-system`.

Things the work turned up that are independent of the lab:

* Variables set in `airgap.conf` never reached the component processes (only environment
  variables did). Fixed.
* The published AIF 2.4.0 release manifest pins Rancher **2.15.3** with the RKE2 1.36 core
  platform. An earlier note here and in the README (Rancher 2.14.3 vs RKE2 1.36) came from
  the `rc.1` manifest in git and was wrong; removed, and the `rke2` default now follows 1.36.
* Hauler's `rewrite` cannot find an image again once it has been renamed, so the same image
  listed twice (different spelling, or in two components) broke the build. References are now
  canonicalised and de-duplicated across components.
* `build-info.env` is read from `BUILD_DIR`, not from a fixed path.

### What is still open

1. **The lab-side hook** now exists: [`../testsuite/`](../testsuite/README.md). It installs a
   drop-in replacement for the lab's `artifacts.sh` into a disposable worktree of the spike branch,
   so `setup_airgap_lab.sh` runs unchanged with aif-airgap as the payload. Verified without AWS
   (round trip against a local registry, the lab's real `run.sh mirror-export`, profile coverage
   compared with the lab's `artifacts.yml`). The first real run against AWS is still outstanding.
2. **Two stages of coverage.** With the hook, the lab's own `configure`, `install` and
   `verify` phases judge our *artifacts* (stage A). Our `configure`/`install.sh` are not
   exercised there. Stage B swaps the lab's `install` for `out/install.sh` on the management
   node and diffs our `registries.yaml` against the lab's.
3. **Not tested against a real Harbor:** `--create-projects` (stubbed `curl` in tests),
   the authenticated paths (fixture only), the `suse`/`chatbot` profiles, and the nvidia charts.
4. **shellcheck** is clean for the toolkit, the lab config scripts and the testsuite.

### Alternatives considered

* **Use the lab as-is, then `publish` into its Harbor afterwards.** Cheap to try
  (publish to `aif-images` with the host-prefixed layout and `helm upgrade` AIF from
  there), but it tests only publish and layout, not our `configure`/`install.sh`, and
  needs the layout gap closed first anyway.
* **Skip the lab, use the local k3s test.** Already done for cert-manager. It cannot
  test private-CA Harbor auth, nftables isolation, Rancher, or Fleet.

## Open points

* The lab's scripts, templates and the `core`/`suse` profile coverage were checked; not every role
  (for example the full `verify` assertions) was read, and the lab itself has not been run with
  this payload. Expect small adjustments on the first AWS run.
* The testsuite changes nothing on the spike branch. It works in a separate, disposable worktree.
