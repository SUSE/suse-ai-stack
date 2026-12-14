# SUSE AI OpenTelemetry Collector

The Stack uses Application Collection chart `0.178.3` with the SUSE Collector image `0.165.0`. The role loads the pipelines from the image. Its OTLP exporter sends telemetry to SUSE Observability and preserves the application's service identity. The Kubernetes Agent and Collector must use the same observed cluster name. The deployment playbook uses `local` on the shared cluster and `suse-ai` on the dedicated AI cluster. [Collector release](https://github.com/SUSE/suse-ai-opentelemetry-collector/releases/tag/v0.165.0)

Set these variables in the Stack inventory when the deployment needs overrides.

| Setting | Effect |
| --- | --- |
| `otel_endpoint` | Accepts an OTLP gRPC address. `http://` selects plaintext. `https://` and a bare host and port select TLS. `otel_otlp_insecure` sets the transport explicitly. |
| `otel_ca_configmap` | Names an optional ConfigMap in the Collector namespace. Its `ca-certificates.crt` key must contain the complete PEM trust bundle for the OTLP and monitored HTTPS endpoints. |
| `otel_scrape_milvus`, `otel_scrape_qdrant` | Enable the respective native discovery profiles. Set `otel_milvus_endpoint` or `otel_qdrant_endpoint` to a `host:port` to scrape one static target for that product. |
| `otel_scrape_opensearch` | Enables the OpenSearch profile. The role uses `otel_opensearch_password` or the Stack's `opensearch_admin_password`. To supply an independently managed Secret, set `otel_opensearch_existing_secret` and `otel_opensearch_secret_key`. The default key is `ELASTICSEARCH_PASSWORD`. |
| `enable_vllm_deployment` | Enables the vLLM scrape. `otel_vllm_namespace`, `otel_vllm_release_name` and `otel_vllm_metrics_port` select its endpoints. DCGM discovery uses `otel_gpu_operator_namespace` independently. |

The role reads `API_KEY` from `otel_secret` in the Collector namespace and provisions the key when missing. It passes credentials to pods through Secret references. After rotating a referenced credential or CA bundle, rerun the role to roll the pods to the new resource version. For an air-gapped deployment, set `otel_collector_helm_repo` to the downloaded chart path and `otel_collector_image_registry` to the mirror used for the image.

The values regression checks run locally from the repository root.

```sh
ansible-playbook -i localhost, roles/opentelemetry-collector/tests/values.yml
```
