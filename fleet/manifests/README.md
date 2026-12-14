# Prerequisites

## Create SUSE Application Collections (a.k.a. AppCo) Helm Registry Secret

This is needed in order to pull SUSE AI Helm charts from AppCo Helm registry during deployment. And the secret type must be *generic*.

> :warning: If the deployment is for a single node, make sure to create it in the ***fleet-local*** namespace. Otherwise, create it in the same namespace as the ***GitRepo*** resource.

> :warning: The name of the secret (i.e. ***appco-helm-secret***) must match the one specified in the ***GitRepo*** resource.

For example:

```
kubectl create secret generic appco-helm-secret --from-literal=username=foo@suse.com --from-literal=password=SDFBdsdf2sSDFwbnl3YWVudWFlbGR3Z3h3bSXdakWer86d2N6bWRhaw== -n fleet-local
```

## Create SUSE Application Collections (a.k.a. AppCo) Container Registry Secret

This is needed in order to pull SUSE AI container images from AppCo container registry during deployment. And the secret type must be ***docker-registry***.

> :warning: The name of the secret (i.e. ***application-collection***) must match the ***helmSecretName*** specified ***fleet.yaml***.

> :warning: The namespace (i.e. ***suse-ai***) must match the one specified in ***fleet.yaml***. Also, if the namespace doesn't already exist, you must first create it.

For example:

```
kubectl create namespace suse-ai
kubectl create secret docker-registry application-collection --docker-server=dp.apps.rancher.io --docker-username=foo@suse.com --docker-password=SDFBdsdf2sSDFwbnl3YWVudWFlbGR3Z3h3bSXdakWer86d2N6bWRhaw== -n suse-ai
```

## Optional: Ollama telemetry Filter Function for Open WebUI

The `charts/open-webui-ollama-filter` bundle installs and activates the SUSE AI
Ollama Filter Function in the `open-webui` release through the Open WebUI admin
API. It is not part of the default GitRepo paths. Before adding it:

1. Make Open WebUI export native OTel traces and metrics to a Collector. Add the
   variables below to `open-webui-values.yaml` in the `open-webui-helm-values`
   ConfigMap. `commonEnvVars` is a separate list, so the `extraEnvVars` of the
   bundle stay in place. Set the real Collector endpoint and namespace.

   ```yaml
   commonEnvVars:
     - name: OTEL_POD_UID
       valueFrom:
         fieldRef:
           fieldPath: metadata.uid
     - name: ENABLE_OTEL
       value: "true"
     - name: ENABLE_OTEL_TRACES
       value: "true"
     - name: ENABLE_OTEL_METRICS
       value: "true"
     - name: OTEL_EXPORTER_OTLP_ENDPOINT
       value: http://opentelemetry-collector.observability.svc.cluster.local:4317
     - name: OTEL_EXPORTER_OTLP_INSECURE
       value: "true"
     - name: OTEL_SERVICE_NAME
       value: open-webui
     - name: OTEL_RESOURCE_ATTRIBUTES
       value: service.namespace=suse-ai,service.instance.id=$(OTEL_POD_UID),k8s.pod.uid=$(OTEL_POD_UID),suse.ai.product=open-webui
   ```

2. Sign up the Open WebUI admin account, then store its credentials in the
   namespace of the release. The bundle only reads this Secret.

   ```
   kubectl create secret generic open-webui-ollama-filter-admin -n suse-ai \
     --from-literal=email=<admin email> --from-literal=password=<admin password>
   ```

3. Add `./charts/open-webui-ollama-filter` to the GitRepo `paths`. Each bundle
   deployment runs the reconciliation Job; its last log line summarizes the
   Function state:

   ```
   kubectl logs -n suse-ai job/open-webui-ollama-filter --tail=1
   ```

Valves such as `caller_cluster`, `caller_namespace` and `endpoints` go under
`helm.values.function.valves` in `charts/open-webui-ollama-filter/fleet.yaml`.
See `charts/open-webui-ollama-filter/README.md`.
