# aif-airgap: SUSE AI Factory in air-gapped environments with Hauler

[SUSE AI Factory](https://github.com/SUSE/aif) (AIF) normally pulls everything
from the internet at install time and at run time:

| What | Where from |
|---|---|
| Operator + UI extension images and charts | `ghcr.io/suse` |
| Blueprint charts and images | `dp.apps.rancher.io` (Application Collection), `registry.suse.com/ai` |
| NVIDIA Blueprints, GPU Operator | `helm.ngc.nvidia.com`, `nvcr.io` |
| Partner Blueprint catalog | `github.com/suse/partner-blueprints` (Fleet GitRepo) |
| Platform (Rancher, cert-manager, storage, RKE2) | various |

`aif-airgap` uses [Hauler](https://docs.hauler.dev) to collect all of this on a
connected machine into **one transferable bundle**. It then sets up the
air-gapped cluster to use it, without any manual image lists.

```
 connected host                         │  air-gapped network
                                        │
 aif-airgap build                       │  aif-airgap load
   ├─ AIF release manifest  ─┐          │  aif-airgap publish <harbor>   (or: serve)
   ├─ aif-operator chart     ├─ render  │  aif-airgap configure <registry>
   │   └─ bundled Blueprints ┘   │      │     ├─ out/registries.yaml   → every node
   ├─ hauler store sync  ◄───────┘      │     ├─ out/values/*.yaml
   └─ dist/aif-airgap-<v>.tar ──────────┼──►  └─ out/install.sh       → helm + AIF Settings
       (haul + hauler + helm + toolkit) │
```

## Design

* **Derived, not hand-maintained.** Chart versions, Blueprint charts and their
  values come from the AIF release itself: the `aif-uc-release-manifest` OCI
  artifact and the Blueprints bundled in the `aif-operator` chart. Upgrading
  AIF means changing `AIF_VERSION` and rebuilding.
* **Reviewable.** `render` writes plain Hauler manifests and an `images.lst` per
  component *before* anything is downloaded. Security reviewers approve exactly
  what crosses the air gap.
* **Validated image discovery.** Hauler's `add-images` scans rendered charts for
  `image:` lines. For operator charts this produces bogus references (e.g.
  gpu-operator's `image: driver` becomes `docker.io/library/driver`), and the
  sync fails. `aif-airgap` validates every reference and derives operator
  images explicitly.
* **Mirror layout matches AIF's model.** Charts are stored under the paths that
  AIF's `Settings.spec.registryEndpoints` expect (`charts/`, `ai/charts/`, one
  aggregate NVIDIA path). Blueprints keep their `chartRepo` references.
  Images keep their repository paths, so containerd mirrors (`registries.yaml`)
  redirect them transparently. AIF does not rewrite workload image references.
* **Pluggable components.** Each component is a folder with a `component.env`
  and either a one-line `RELEASE_CHART=`, a static Hauler manifest, or a
  generator. See [docs/ADDING-COMPONENTS.md](docs/ADDING-COMPONENTS.md).

## Requirements

| Side | Needs |
|---|---|
| Connected | bash, curl, tar, sha256sum, [helm](https://helm.sh), [yq v4](https://github.com/mikefarah/yq). Hauler is downloaded (pinned, checksum-verified) if not installed. Credentials for the registries your components use. |
| Air-gapped | bash, kubectl with access to the cluster, openssl (only for `certs`). `hauler` and `helm` ship in the bundle. |
| Cluster | For AIF: Rancher (AIF is a Rancher extension). Nodes using RKE2/K3s for `registries.yaml`. |

## Quick start

### 1. Connected host: build the bundle

```bash
cp airgap.conf.example airgap.conf     # optional: versions, components, platform
./aif-airgap components                # what is available / selected

# Application Collection + SUSE Registry credentials (Blueprint charts and images)
./aif-airgap login dp.apps.rancher.io -u <user> --password-stdin <<<"$APPCO_TOKEN"
./aif-airgap login registry.suse.com  -u <user> --password-stdin <<<"$SCC_TOKEN"

./aif-airgap -c aif,aif-blueprints render   # optional: review build/components/*/images.lst
./aif-airgap -c aif,aif-blueprints build
# -> dist/aif-airgap-2.4.0.tar + .sha256
```

Transfer `dist/aif-airgap-<version>.tar` (and its `.sha256`) into the air-gapped network.

### 2. Air-gapped host: load and provide a registry

```bash
sha256sum -c aif-airgap-2.4.0.tar.sha256
tar xf aif-airgap-2.4.0.tar && cd aif-airgap-2.4.0
./aif-airgap load                                # verifies SHA256SUMS, loads the haul
```

Then **either** push everything into an existing registry (recommended):

```bash
bin/hauler login harbor.example.internal -u admin
./aif-airgap publish harbor.example.internal/aif --ca-file /path/to/ca.crt
```

**or** serve the bundle with Hauler's built-in registry (labs, small sites):

```bash
./aif-airgap certs registry.example.internal 10.0.0.10   # CA + cert in out/tls/
./aif-airgap serve --port 5000                           # uses out/tls/ automatically
```

> AIF pulls the UI extension and Blueprint charts **in the cluster** and only
> supports HTTPS registries for that. Use TLS (`certs`) even in a lab.

### 3. Configure the cluster and install

```bash
./aif-airgap configure harbor.example.internal/aif --ca-file /path/to/ca.crt
```

This writes `out/`:

| File | Use |
|---|---|
| `registries.yaml` | Copy to `/etc/rancher/rke2/registries.yaml` (or k3s) on **every** node and restart RKE2. It mirrors every upstream registry used by the bundle (`ghcr.io`, `dp.apps.rancher.io`, `nvcr.io`, …) to your registry, with a path `rewrite` when you use a prefix. |
| `values/*.yaml` | Helm values per component with the mirror filled in |
| `install.sh` | Ordered `helm upgrade --install` from the mirror. Creates the CA Secret and points AIF's `Settings.spec.registryEndpoints` (+ CA bundle) at the mirror. |

```bash
export KUBECONFIG=...
less out/install.sh        # review
./out/install.sh
```

## Components

| Component | Default | Content |
|---|---|---|
| `aif` | ✔ | aif-operator + aif-ui charts and images, AIF release manifest. Install values set `global.imageRegistry`, the UI extension `chartURL`, and disable the GitHub partner catalog. |
| `aif-blueprints` | ✔ | Charts of the bundled SUSE Blueprints (Application Collection, SUSE Registry) plus the images they deploy, discovered with each Blueprint's own values. Sets `registryEndpoints.applicationCollection/suseRegistry`. |
| `aif-blueprints-nvidia` | | NVIDIA Blueprints (RAG, AI-Q) from NGC. Very large, needs `nvcr.io` login. Sets `registryEndpoints.nvidia`. |
| `ollama-models` | | Ollama model cache: pulls `OLLAMA_MODELS` (needs docker/podman), loads them into a ReadWriteMany PVC at install time and writes the blueprint values snippet (`models.pull: []`, existing claim) |
| `extra-images` | | Extra images from `EXTRA_IMAGES` / `EXTRA_IMAGES_FILE` (helper images that are not part of any chart) |
| `extra-apps` | | Additional catalog apps from `components/extra-apps/apps.list` |
| `cert-manager` | | from the AIF release manifest |
| `rancher` | | Rancher Prime chart + `rancher-images.txt` (~875 images, use `RANCHER_IMAGES_TXT` to trim; `RANCHER_EXTRA_VERSIONS` adds upgrade hops). Needs `--rancher-hostname`. |
| `gpu-operator` | | GPU Operator and its operand images. Precompiled driver images via `GPU_DRIVER_KERNELS`. |
| `local-path-provisioner`, `suse-storage` | | Storage, from the AIF release manifest |
| `rke2` | | RKE2 install script, tarball, checksums, core images (`aif-airgap extract rke2 <dir>`) |

Full stack on an empty network:

```bash
./aif-airgap -c rke2,cert-manager,local-path-provisioner,rancher,gpu-operator,aif,aif-blueprints build
# air-gapped:
./aif-airgap configure registry.example.internal:5000 --ca-file out/tls/ca.crt \
  --rancher-hostname rancher.example.internal
```

## Commands

```
./aif-airgap help
```

| Command | Side | Description |
|---|---|---|
| `components` | both | List components (`[selected]` marks the current selection) |
| `login <registry>` | connected | Log in Hauler **and** Helm (Helm pulls charts for discovery) |
| `render` | connected | Generate manifests in `build/`, nothing large is downloaded |
| `build [--clean]` | connected | render + `hauler store sync` + save + bundle. The store is reused (resumable). `build` refuses to bundle stale content from deselected components; `--clean` starts fresh. |
| `load [haul…]` | air-gapped | Verify checksums, `hauler store load` (chunked hauls supported) |
| `certs <name…>` | air-gapped | Self-signed CA + server certificate for `serve` |
| `serve` | air-gapped | `hauler store serve registry` (foreground) |
| `publish <reg[/path]>` | air-gapped | `hauler store copy registry://…` |
| `configure <reg[/path]>` | air-gapped | Write `out/` |
| `extract <component> <dir>` | air-gapped | Extract files (e.g. RKE2 tarball) |
| `info` | both | `hauler store info` |

Global options: `-c/--components`, `--aif-version`, `--platform`, `--config`.

## Upgrading AIF

```bash
./aif-airgap --aif-version 2.5.0 -c aif,aif-blueprints build --clean
```

Everything version-specific (chart versions, Blueprint charts and their images,
platform chart versions) is re-derived from the new release. Transfer, `load`,
`publish`, `configure` and re-run `out/install.sh`. It uses `helm upgrade --install`.

## Registries with projects and authentication (Harbor)

Harbor needs projects and credentials, and it is easiest to keep the source registry in the
image path (`<harbor>/aif-images/ghcr.io/suse/aif-ui`). That avoids collisions between
registries (e.g. docker.io and registry.rancher.com) and matches the test lab in
[docs/AWS-LAB.md](docs/AWS-LAB.md):

```bash
# connected side (airgap.conf or env)
MIRROR_LAYOUT=host-prefixed IMAGE_PREFIX=aif-images ./aif-airgap build

# air-gapped side
./aif-airgap publish harbor.example.internal --ca-file ca.crt --create-projects \
    --registry-user admin --registry-password-file ./harbor-pass
./aif-airgap configure harbor.example.internal --ca-file ca.crt \
    --registry-user admin --registry-password-file ./harbor-pass
```

`configure` then also writes `out/rke2-airgap-config.yaml` (`disable-default-registry-endpoint: true`,
so a missing image fails instead of silently going upstream), puts the credentials into the
node mirror configuration (mode 0600) and creates the pull and chart-pull Secrets in
`install.sh`. Chart destinations are set per repository alias in `repositories.conf`
(`REPOSITORIES_CONF` selects another file), so charts can go to different projects.

## Relationship to the official SUSE guide

This project automates the workflow of SUSE's
[air-gapped deployment guide](https://documentation.suse.com/suse-ai-factory/latest/html/AI-Factory-deployment-airgapped/ai-factory-deployment-airgapped-considerations.html)
with Hauler. Where the guide is manual, the toolkit generates the artifacts.

| Guide | Here |
|---|---|
| 2.1 Connected staging environment | `build` on the connected host |
| 2.2 OCI registries, production TLS, one-to-one mirroring, repository paths preserved (prefix allowed) | `publish` to Harbor etc. Images keep their paths, charts keep the upstream path (HTTP repos go below `helm-charts/<alias>`). `certs`/`serve` are for labs: use certificates from your organization's CA in production. |
| 2.3 RWX storage for the model cache | `ollama-models` creates a `ReadWriteMany` PVC. Provide Longhorn/NFS yourself (`suse-storage` component for Longhorn). |
| 2.4 Mirroring tooling (regsync, skopeo, crane, helm, docker) | Replaced by Hauler (`store sync` / `save` / `load` / `copy`). The result is the same OCI layout, so Skopeo/crane work on the published registry too. |
| 2.5 / 2.6 NIM puller, Hugging Face CLI | Not automated. Follow NVIDIA's air-gap documentation and copy the models into a PVC. |
| 3.1-3.4 Download, transfer, registries, upload | `build` → transfer → `load` → `publish` (with checksum verification) |
| 3.5 / 3.8 RKE2 private registries, one entry per mirror, rewrite for prefixes, all nodes | `configure` writes `registries.yaml` with one mirror per upstream registry (including `nvcr.io`, which the NVIDIA chart endpoint does **not** redirect) and the prefix `rewrite` |
| 3.6 / 3.7 Model cache PVC and charts | `ollama-models` (PVC, loader Pod, values snippet). The NVIDIA Blueprint RAG does not support an existing PVC. |
| Settings endpoints + private CA Secret for Application Collection / SUSE Registry / NVIDIA | `install.sh` patches `Settings.spec.registryEndpoints` and the matching `caBundleSecretRef` (Secret `airgap-registry-ca` in `aif-operator`) |
| UI extension chart from a TLS registry with the private CA, `manager.allowedRegistryHosts` | `aif` values set `aiExtension.source.helm` chart URL, CA Secret reference and `allowedRegistryHosts` = your registry host |
| `global.imageRegistry` / `imagePullSecrets`, mirror the kubectl images (`crds.image`, `global.kubectl.image`) | Set by the `aif` values. The kubectl images are listed explicitly, in addition to the chart's `helm.sh/images` annotation. Pull Secrets: add `global.imagePullSecrets` to `components/aif/values.yaml` if your registry requires authentication. |
| Partner blueprint catalog | Disabled (`partnerBlueprints.enabled=false`). Re-enable with an internal Git mirror. |
| Pin `:latest`, find images charts pull by default | `render` rejects `latest`/`stable`/`main`/... and untagged images (`images.rejected`). Images are discovered from the chart defaults **and** each Blueprint's own values. |
| Application catalog, catalog logos, custom repositories | Not touched: keep the built-in catalog (`useStaticCatalog: true`, the default). Partner logos must be `data:` URIs. Add private chart repositories on the Settings page, after saving the settings, before testing them. |
| Bundled blueprint dependencies (PyPI/npm, `git-sync`) | Not mirrored. Bundle them into custom images or run internal mirrors. |

The guide also recommends the `SUSE-AI-get-images.sh` / `SUSE-AI-load-images.sh`
scripts for SUSE AI images. This project covers the same ground for AIF and its
blueprints, derived from the release instead of from static lists.

## What `EXCLUDE_EXTRAS` skips

With `EXCLUDE_EXTRAS=true` (Hauler's `--exclude-extras`) the build does not look for or store the artifacts that
registries attach to an image next to it. Hauler classifies them as:

| Kind | What it is | Where it lives in the registry |
|---|---|---|
| signatures (`sigs`) | cosign signature of the image: proof of who published it | tag `sha256-<image digest>.sig` |
| attestations (`atts`) | in-toto / SLSA statements, for example build provenance | tag `sha256-<image digest>.att` |
| SBOMs (`sboms`) | the image's software bill of materials | tag `sha256-<image digest>.sbom` |
| OCI referrers (`referrers`) | the same kind of artifacts in the newer OCI 1.1 style (cosign v3 bundles), found through the registry's referrers API | manifests that point at the image digest |

The container image itself, its layers and the charts are **not** affected. The extras matter only if somebody
verifies them later: `cosign verify` against the mirror, or an admission policy (Kyverno, Kubewarden, ...)
that requires signed images in the air-gapped cluster. Running the workloads does not need them, and aif-airgap
itself never reads them. Many images have none at all: the build still asks for each one.

Measured in a real bundle (38 images, 6.5 GB: Rancher, AIF and helper images): 12 extras existed
(2 signatures, 2 attestations, 8 referrers), together 9.8 MB, well under 1% of the data. The saving is therefore
in *requests* (about three to four small lookups per image), not in size.

## Notes and limitations

* **Partner Blueprints** (`github.com/suse/partner-blueprints`) are disabled.
  To keep them, mirror the repo to an internal Git server and add it as a
  `blueprintCatalogs` entry. See AIF's
  [air-gap doc](https://github.com/SUSE/aif/blob/main/docs/air-gap/operator-private-sources.md).
  Hauler can carry Git repositories (`kind: Git`), but its Git server is
  experimental.
* **Registry layout:** Hauler drops the source registry host when copying, so
  the same `repo:tag` from two registries is stored once. `render` lists these
  in `build/mirror-collisions.txt`. With `rke2` + `rancher` this is expected:
  `registry.rancher.com/rancher/*` mirrors `docker.io/rancher/*`.
* **GPU driver images** are kernel-specific. Set `GPU_DRIVER_KERNELS` to the
  kernels of your GPU nodes, otherwise the driver image is not mirrored.
* **Plain HTTP** (`--plain-http`) works for Helm and containerd but not for
  AIF's in-cluster chart pulls.
* Workload images are redirected by containerd mirrors. Clusters without
  `registries.yaml` support need another redirection mechanism.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `helm pull … failed: unauthorized` during render | `./aif-airgap login <registry>` (logs in Helm and Hauler) |
| `component X failed` | The error above it comes from the generator. Re-run `render -c X`. |
| `images.rejected` warning | Review the file. Add real images via `images.txt`, known noise via `exclude-images.txt`. |
| `load` fails with `no space left on device` while writing to `/tmp/hauler...` | Hauler unpacks the haul into a temporary directory first, and `/tmp` is often a RAM disk of a few GB. The toolkit now keeps temporary data in `<toolkit>/.tmp` (`AIF_TMPDIR` changes it) and checks the free disk space before it starts. Loading needs about **twice the haul's size** free on the disk; the transferred archive (`aif-airgap-*.tar`, the same size again) can be deleted once it is unpacked. With an older toolkit copy: `TMPDIR=$HOME/tmp ./aif-airgap load`. |
| `build` shows `429 Too Many Requests` | The registry (Application Collection in particular) rate-limits parallel pulls. The build already pulls 3 artifacts at a time (`SYNC_CONCURRENCY`, Hauler's own default is 5) and, on a 429, waits and continues with one at a time, up to 4 attempts. If it still fails: run the same command again in a few minutes (finished downloads are kept, do not use `--clean`), or set `SYNC_CONCURRENCY=1` and `EXCLUDE_EXTRAS=true` (what that drops: see "What `EXCLUDE_EXTRAS` skips" below). |
| `build` fails with `MANIFEST_UNKNOWN` for an image | The image or tag does not exist in the registry (the registry removed it, or a chart/blueprint pins a tag that never existed). The build now says which image and which chart or blueprint values name it. Fix the reference upstream, or skip the image: run the same command with `--exclude-image 'containers/vllm-openai:0\.19\.0$'` (repeatable; or `EXCLUDE_IMAGES` in `airgap.conf`, or one pattern per line in `components/<component>/exclude-images.txt`). The pull errors for *other* images that follow it (`context canceled`) are collateral of the first failure. |
| `build` refuses: store contains artifacts … | A component was deselected: `build --clean` |
| `configure`: unset variable(s) `AIRGAP_…` | Set it in `airgap.conf`/environment or with the matching flag |
| Pods pull from the internet / `ImagePullBackOff` | `registries.yaml` missing on that node or RKE2 not restarted. Check the CA path. |
| UI extension not installed | `kubectl -n aif-operator describe installaiextension`: chart URL/CA. See `out/values/aif-operator.yaml`. |

## Testing in a realistic air-gapped environment

[testsuite/](testsuite/README.md) runs the suse-ai-stack air-gap lab (AWS, private-CA Harbor, an
isolated Rancher/RKE2 cluster) with aif-airgap as the payload, so the lab's own install and
verification phases judge the aif-airgap output. Start with the free checks:

```bash
testsuite/bin/hauler-lab selftest --e2e   # hook tests incl. a local export -> import round trip
testsuite/bin/hauler-lab offline          # same images and charts as the lab expects?
testsuite/bin/hauler-lab manual           # AWS: connected host, air-gapped host and a Rancher to install into, to try aif-airgap by hand
```

## Tests

```bash
./tests/run.sh             # offline unit tests
ONLINE=1 ./tests/run.sh    # + Blueprint extraction from the real aif-operator chart
./tests/e2e-local.sh       # build, publish to a local registry, configure, render (network, ~200 MB)
```
