# open-webui-ollama-filter

Installs, updates and activates the SUSE AI Ollama observability Filter
Function in an existing Open WebUI release. The Function is an in-process Open
WebUI filter that records one GenAI CLIENT span and the GenAI duration and token
metrics per Ollama `/api/chat` call, using Open WebUI's native OpenTelemetry
providers. Its contract and limits are documented with its source in
[suse-ai-observability-extension `integrations/open-webui`](https://github.com/SUSE/suse-ai-observability-extension/tree/10c4375318e05ca6392f7feef5b94deab1e39b04/integrations/open-webui).

The Ansible role installs this chart when `openwebui_ollama_filter_enabled` is
true. Fleet installs it as an opt-in bundle; see `fleet/manifests/README.md`.

## Source

`files/suse_ai_ollama.py` is a verbatim copy of the Function at the pinned commit
in `Chart.yaml` (`suse.ai/function-source`). `suse.ai/function-sha256` pins its
SHA-256: rendering fails if the file differs, and the Job checks the mounted
file again before it calls Open WebUI. To update it, copy the file from a newer
merged commit, update both annotations, `appVersion` and the chart `version`,
and run the tests below. The Function supports Open WebUI 0.6.41 and 0.13.x.

## Reconciliation

A `post-install,post-upgrade` hook Job runs `files/reconcile.py` with the Open
WebUI image, so every `helm upgrade`, including a re-apply of the same values,
re-checks the Function. Through the admin API and the in-cluster Service it:

1. waits for `/health` and signs in with the admin account from
   `admin.existingSecret` (keys `email` and `password`), retrying slowly so the
   account can be created after the install;
2. creates Function `function.id` (`suse_ai_ollama`) when absent, or updates
   its name and source when the stored source has another SHA-256;
3. merges `function.valves` over the stored valves, keeping other keys;
4. reads `is_active` and `is_global` and toggles only the ones that differ;
5. removes the legacy Pipelines filters listed in `removePipelineIds`;
6. after a source update, deletes the Open WebUI pods one at a time and waits for
   their replacements. A worker keeps the first wrapper it installed, so new
   source only takes effect after a restart;
7. reads the Function back and fails unless its type, SHA-256, flags and valves
   match. The last log line is a JSON summary without credentials or source.

A retry after a lost create response finds the Function and continues, so the
ID stays unique. Other Functions that contain the same adapter are reported in
the summary and left unchanged. Uninstalling the chart leaves the Function in
Open WebUI; set `function.active: false` to deactivate it declaratively.

The Function only emits telemetry when Open WebUI exports OTel traces and
metrics (`ENABLE_OTEL`, `ENABLE_OTEL_TRACES`, `ENABLE_OTEL_METRICS` and an OTLP
endpoint). The Ansible role sets them with the filter; the Fleet README shows
the values for the Open WebUI bundle.

## Values

| Value | Default | Purpose |
| --- | --- | --- |
| `openWebUI.url` | `http://open-webui:80` | Open WebUI Service in the release namespace |
| `openWebUI.podSelector` | component and instance `open-webui` | Pods restarted after a source update |
| `openWebUI.restartOnSourceUpdate` | `true` | Restart pods after a source update; also controls the pod RBAC |
| `admin.existingSecret` | `open-webui-ollama-filter-admin` | Existing Secret with an admin `email` and `password` |
| `function.id` | `suse_ai_ollama` | Stable Function ID |
| `function.active`, `function.global` | `true`, `true` | Desired Function flags. A global filter applies to every model |
| `function.valves` | `enabled`, `priority` | Managed valves, for example `caller_cluster`, `caller_namespace` and `endpoints` |
| `removePipelineIds` | `[]` | Legacy Pipelines filters to remove, such as `suse_ai_filter` |
| `image.*` | AppCo Open WebUI 0.6.41 | Any image with `python3` |
| `job.timeoutSeconds` | `600` | Deadline for readiness, sign-in and restarts |

## Tests

```bash
helm lint charts/open-webui-ollama-filter
python3 -m unittest discover -s charts/open-webui-ollama-filter/tests
```
