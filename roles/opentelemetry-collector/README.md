# SUSE AI OpenTelemetry Collector

The Stack uses Application Collection chart `0.178.3` with the SUSE Collector image `0.165.0`. The role loads the pipelines from the image. Its OTLP exporter sends telemetry to SUSE Observability and preserves the application's service identity. The Kubernetes Agent and Collector must use the same observed cluster name. The deployment playbook uses `local` on the shared cluster and `suse-ai` on the dedicated AI cluster. [Collector release](https://github.com/SUSE/suse-ai-opentelemetry-collector/releases/tag/v0.165.0)

Set these variables in the Stack inventory when the deployment needs overrides.

| Setting | Effect |
| --- | --- |
| `otel_endpoint` | Accepts an OTLP gRPC address as `http://host[:port]` for plaintext or `https://host[:port]` for TLS. The scheme's port defaults to 80 or 443. A `host:port` without a scheme also needs `otel_otlp_insecure: true` or `false`. |
| `otel_ca_configmap` | Names an optional ConfigMap in the Collector namespace. Each data key holds PEM certificates that the Collector trusts in addition to the image's public roots, for the OTLP endpoint and monitored HTTPS endpoints. The role mounts it at `otel_ca_mount_path`, `/etc/suse-ai/ca` by default. |
| `otel_scrape_milvus`, `otel_scrape_qdrant` | Enable the respective native discovery profiles. Set `otel_milvus_endpoint` or `otel_qdrant_endpoint` to a `host:port` to scrape one static target for that product. |
| `otel_scrape_opensearch` | Enables the OpenSearch profile. The role uses `otel_opensearch_password` or the Stack's `opensearch_admin_password`. To supply an independently managed Secret, set `otel_opensearch_existing_secret` and `otel_opensearch_secret_key`. The default key is `ELASTICSEARCH_PASSWORD`. |
| `enable_vllm_deployment` | Enables the vLLM scrape. `otel_vllm_namespace`, `otel_vllm_release_name` and `otel_vllm_metrics_port` select its endpoints. DCGM discovery uses `otel_gpu_operator_namespace` independently. |

### OTLP transport

Earlier Stack releases sent every `otel_endpoint` in plaintext, including a bare `host:port`. The role now rejects a bare address unless `otel_otlp_insecure` states the transport, so an upgrade neither switches to TLS nor stays in plaintext without a decision. It also rejects an `otel_otlp_insecure` value that contradicts the scheme, a path, user information, an unknown scheme and ports outside 1 to 65535. The deployment playbook's default endpoints already carry `http://`.

To keep an existing plaintext gRPC receiver, write the scheme:

```yaml
otel_endpoint: http://suse-observability-otel-collector.suse-observability.svc.cluster.local:4317
```

To send to a TLS receiver, use `https://` and, for a private CA, `otel_ca_configmap`:

```yaml
otel_endpoint: https://otlp.observability.example.com:443
otel_ca_configmap: observability-ca
```

### Credentials

The Stack writes `API_KEY` to `otel_secret` from `suse_observability_api_key` and marks the Secret with the annotation `suse.com/collector-api-key: stack`. On a rerun it replaces a managed key only when the supplied value changes. For Secrets without the annotation, the role also recognizes the earlier field manager `suse-ai-stack-collector` when it owns `data.API_KEY`. An unmarked key equal to the supplied key gains the annotation during the upgrade without changing its value.

The role preserves a different, externally managed key and issues an Ansible warning. If the Collector reports HTTP 401, update the external key or add the `suse.com/collector-api-key: stack` annotation to let the Stack replace it on the next run. An explicit `suse.com/collector-api-key: external` annotation keeps the key under external management even when the keys match. The role leaves unrelated data in the Secret intact.

Pods receive credentials and the CA bundle through Secret and ConfigMap references. Their template records the resource versions, so the role rolls the pods only after a referenced Secret or the CA ConfigMap has changed. After rotating an externally managed credential or the CA bundle, rerun the role to load it. The Collector reads its trust store when it starts.

### Upgrading an earlier Stack

The validated combination is chart `0.178.3` from `oci://dp.apps.rancher.io/charts/opentelemetry-collector` with image `registry.suse.com/ai/containers/suse/suse-ai-opentelemetry-collector:0.165.0`. An existing release of chart and image `0.149.0` upgraded in place on K3s and kept its Deployment. Before upgrading, remove inventory overrides from earlier releases:

- `otel_collector_image_repository: ai/containers/suse-ai-opentelemetry-collector`. The image moved to `ai/containers/suse/suse-ai-opentelemetry-collector`.
- `otel_collector_image_tag` below `0.165.0` and `otel_collector_helm_version` below `0.178.3`. The role stops with a message for these pins because older images lack the packaged profiles.
- `otel_topology_ep` and `otel_topology_endpoint`. The packaged configuration derives topology from the telemetry. The role warns about either setting and ignores it.
- `otel_milvus_endpoint` and `otel_qdrant_endpoint` set to the in-cluster Services. Leaving them empty selects pod discovery. A value keeps a static target.
- A bare `otel_endpoint`, as described above.

### Disconnected installation

`air-gapped-install/SUSE-AI-get-images.sh` downloads the charts in `charts.txt` and adds the Collector image selected by the role. The values regression checks that the script, `charts.txt` and the role defaults name the same versions. Before running the script, log in to both registries on the connected host:

```sh
helm registry login dp.apps.rancher.io -u "$APPCO_USER_EMAIL" --password-stdin <<<"$APPCO_USER_TOKEN"
docker login dp.apps.rancher.io -u "$APPCO_USER_EMAIL" --password-stdin <<<"$APPCO_USER_TOKEN"
docker login registry.suse.com -u regcode --password-stdin <<<"$SUSE_AI_REGISTRATION_CODE"
```

The script stops when it cannot pull the Collector image. In the disconnected inventory, set `otel_collector_helm_repo` to the downloaded `opentelemetry-collector-0.178.3.tgz` and `otel_collector_image_registry` to the mirror that holds the image under the same repository path.

### Local checks

Run these checks from the repository root without a cluster. Use ansible-core 2.16 or later for the playbooks. The unit tests and `verify_tenant.py` require Python 3.7 or later. On hosts where `python3` is Python 3.6, use a newer interpreter such as `python3.11`.

```sh
ansible-playbook -i localhost, roles/opentelemetry-collector/tests/values.yml
ansible-playbook -i localhost, roles/opentelemetry-collector/tests/simulate.yml
python3 -m unittest discover -s roles/opentelemetry-collector/tests
```

`values.yml` renders the values for each supported setting. It checks that the role and the standalone template reject invalid endpoints with the same diagnostic. Run it with ansible-core 2.16 and 2.19 or later when changing endpoint handling.

With `-e otel_packaged_config_dir=DIR`, pointing at the `/otelcol` files extracted from the image, it also checks that the custom vLLM overlay keeps every receiver of the packaged `metrics/prometheus` pipeline, including DCGM, and leaves the Milvus and Qdrant pipelines alone. With `-e otel_chart_archive=FILE` it renders the Deployment with `helm template`. Repeat both checks when the image or chart changes. `simulate.yml` runs the role against recording `kubectl` and `helm` doubles to check key provisioning, rotation, external keys and unchanged reruns.

## Verify an installed Stack

After `setup_private_ai_stack.sh` completes with Observability enabled, run the following from the Stack checkout. Select the AI workload cluster's kubeconfig context and the HTTPS URL of its Observability tenant. Use the password file generated by setup and, for a private CA, the PEM bundle that validates the tenant endpoint. An existing service token with read access to traces, metrics and topology can also be supplied via `--service-token-file`. [Service token authentication](https://documentation.suse.com/cloudnative/suse-observability/latest/en/use/security/k8s-service-tokens.html)

```sh
python3 roles/opentelemetry-collector/tests/verify_tenant.py \
  --context "$QA_KUBE_CONTEXT" --tenant "$QA_TENANT_URL" \
  --password-file suse_observability_admin_password.txt --ca-file "$QA_CA_FILE"
```

The check reads the installed Collector's cluster and GPU namespace settings. It starts a uniquely labeled Job and Service in the GPU namespace. The test pod sends an OTLP trace and serves a synthetic DCGM utilization sample. The tenant must return the submitted trace ID and original service, instance and provider, a fresh value of 42 for the test GPU, and the pod's actual `scheduled_on` relation to the same Kubernetes node. The command prints the matched IDs and sample as JSON, exits nonzero on a failure, and deletes the test resources. The Job also has a deadline and automatic cleanup if the client disconnects. A rejected token, password or tenant certificate stops the check at once. Connection errors and HTTP 408, 425, 429 and 5xx responses are retried until `--timeout`, and a timeout names the last error for each missing signal. `--clock-skew`, 120 seconds by default, widens the trace and sample time windows for a host clock that differs from the tenant's.

If both the check and cleanup fail, the command reports the cleanup problem on stderr and preserves the original error. A cleanup failure alone also makes the command exit nonzero.

The configured GPU namespace must exist. On a new CPU-only QA Stack, set `otel_gpu_operator_namespace: observability` in the inventory before setup to use the Collector namespace for this test. Use `--collector-namespace` and `--collector` for a custom release, or `--image` to select a mirrored Python 3.7 or later image in a disconnected deployment.
