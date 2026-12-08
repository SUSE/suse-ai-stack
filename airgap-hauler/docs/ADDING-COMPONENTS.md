# Adding components

A component is a directory under `components/`. The CLI finds it automatically:
there is no central registry to edit.

```
components/<name>/
├── component.env        required: metadata + default settings
├── generate             optional: executable that describes the content
├── values.yaml          optional: install values (merged over release-manifest values)
├── images.txt           optional: extra images, one per line
├── exclude-images.txt   optional: regexes for discovered images to drop
├── *.hauler.yaml        optional: plain Hauler manifests, included as-is
└── NOTES.md             optional: shown after `configure`
```

## component.env

```bash
DESCRIPTION="One line shown by './aif-airgap components'"
DEFAULT=false            # included when no -c/--components is given
ORDER=40                 # install order (lower first): rke2 0, cert-manager 10,
                         # storage 15, rancher 20, gpu-operator 30, aif 50+
REGISTRY_LOGINS="dp.apps.rancher.io"   # informational: shown before a build
RELEASE_CHART=           # set to a chart name from the AIF release manifest
                         # to get chart + images + install step with no generator
TEMPLATE_ARGS=""         # extra `helm template` args for image discovery
: "${MY_SETTING:=default}"   # user-overridable settings (airgap.conf / env)
```

Every variable in `component.env` is exported to the generator and to build-time
templates.

## Three ways to describe content

### 1. Static Hauler manifest (no code)

Put any Hauler manifest in `components/<name>/<anything>.hauler.yaml`. It is
rendered with `${VAR}` substitution and synced as-is.

```yaml
# components/my-tools/tools.hauler.yaml
apiVersion: content.hauler.cattle.io/v1
kind: Images
metadata:
  name: my-tools
spec:
  images:
    - name: registry.suse.com/bci/bci-base:16.0
```

`images.txt` is the same for plain image lists.

### 2. A chart from the AIF release manifest (one line)

```bash
# components/cert-manager/component.env
RELEASE_CHART=cert-manager
```

The chart, its version, namespace and values come from the AIF release manifest
for `AIF_VERSION`. `values.yaml` in the component directory is merged over them.

### 3. A generator

`generate` is any executable. Bash generators source the helper API:

```bash
#!/usr/bin/env bash
set -euo pipefail
source "${AIRGAP_ROOT}/lib/generator.sh"

add_chart application-collection milvus 5.0.22 "${COMPONENT_DIR}/milvus-values.yaml"
add_image registry.suse.com/bci/bci-busybox:16.0
install_chart milvus milvus application-collection milvus 5.0.22 "${COMPONENT_DIR}/milvus-values.yaml"
install_registry_endpoints application-collection
```

| Helper | Purpose |
|---|---|
| `add_chart <alias> <name> <version> [values…]` | Mirror a chart. Images are found by rendering it with the values. |
| `add_chart_only <alias> <name> <version>` | Mirror a chart, no image discovery |
| `add_image <ref…>` | Mirror images |
| `add_images_from <file\|url> [registry]` | Image list; `registry` prefixes unqualified entries |
| `add_file <url\|path> [name]` | Mirror a file (extract with `aif-airgap extract`) |
| `values_from_release <chart>` | Release-manifest values (+ `values.yaml`), returns a path |
| `release_chart_component <chart>` | What `RELEASE_CHART` does |
| `add_blueprint_charts <alias-regex>` | Charts of AIF's bundled Blueprints, with their values |
| `install_chart <release> <ns> <alias> <name> <version> [values]` | `helm upgrade --install` from the mirror |
| `chart_aliases` | Unique aliases of the charts added so far |
| `install_registry_endpoints <alias…>` | Point AIF Settings `registryEndpoints` at the mirror |
| `install_step <shell>` | Raw line in the install script |
| `release_manifest`, `release_chart <chart> <yq>` | Read the AIF release manifest |
| `pull_chart <alias> <name> <version>` | Local `.tgz` (cached) |
| `log`, `warn`, `die` | Logging |

Generators in other languages write the state files directly (same result):

| File | Format |
|---|---|
| `$COMPONENT_OUT/.state/charts.tsv` | `alias  name  version  yes\|no  values,comma,separated` |
| `$COMPONENT_OUT/.state/images.lst` | one image reference per line |
| `$COMPONENT_OUT/.state/files.tsv` | `url-or-path  name` |
| `$COMPONENT_OUT/install.sh` | install fragment (bash, see below) |
| `$COMPONENT_OUT/values/*.yaml` | values copied to `out/values/` by `configure` |

Environment for generators: `AIRGAP_ROOT`, `COMPONENT_NAME`, `COMPONENT_DIR`,
`COMPONENT_OUT`, `AIF_VERSION`, `PLATFORM`, `TARGET_OS`, `TARGET_ARCH`,
`CACHE_DIR`, plus everything from `component.env` and `airgap.conf`.

## Chart repositories

Charts are referenced by alias (`application-collection`, `nvidia`, …). Add new
aliases to `repositories.conf`:

```
# alias          upstream URL                        mirror path
my-charts        https://charts.example.com/stable   helm-charts/my-charts
```

Without an entry, aliases from the AIF release manifest work as well: OCI
repositories keep their path, HTTP repositories go to `helm-charts/<alias>`.

## Image discovery and review

For every `add_chart`, the core renders the chart (`helm template` with the
given values) and reads its `helm.sh/images` annotation. This is the same
approach as Hauler's `add-images`, with one addition: references are
**validated** before they reach a manifest. Untagged names and template
leftovers (e.g. gpu-operator's `image: driver`) are rejected and logged in
`build/components/<name>/images.rejected`.

Operators that build image names at runtime (such as the GPU Operator's
`ClusterPolicy`) need a generator that derives the images. See
`components/gpu-operator/generate`.

Always review `build/components/*/images.lst` after `render`. This is the exact
list of images that will be transferred.

## Install fragments and `${AIRGAP_*}` variables

Build-time templates (`values.yaml`, `images.txt`, `*.hauler.yaml`) substitute
`${VAR}` for every set variable **except** `${AIRGAP_*}`. Those stay in place
until `configure` runs on the air-gapped side, where the registry address is
known:

| Variable | Set by |
|---|---|
| `AIRGAP_REGISTRY` | `configure <registry[/path]>` |
| `AIRGAP_CA_FILE`, `AIRGAP_PLAIN_HTTP` | `configure --ca-file / --plain-http` (install script only) |
| `AIRGAP_RANCHER_HOSTNAME` | `configure --rancher-hostname` |
| any other `AIRGAP_*` | `airgap.conf` or environment. `configure` fails if one is missing. |

Install fragments (`$COMPONENT_OUT/install.sh`) are plain bash, concatenated in
`ORDER` into `out/install.sh`. They run after `out/airgap.env` is sourced and can
use the `helm_install`, `aif_prepare_namespace`, `aif_ca_args` and
`aif_registry_endpoint` functions from `lib/install-header.sh`.

## Checklist

1. `mkdir components/<name>` and write `component.env`
2. Add content (static manifest, `RELEASE_CHART`, or `generate`)
3. `./aif-airgap -c <name> render` and review `build/components/<name>/`
4. `./tests/run.sh`
