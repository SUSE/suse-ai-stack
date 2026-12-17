"""Verify the installed Stack Collector with a run-scoped pod, trace and DCGM series."""

import argparse
import contextlib
import http.client
import http.cookies
import json
import ssl
import subprocess
import sys
import time
import uuid
from pathlib import Path
from urllib.parse import urlencode, urlsplit

# Statuses that a gateway or a restarting tenant returns briefly.
TRANSIENT_STATUSES = {408, 425, 429, 500, 502, 503, 504}


class TenantRejected(RuntimeError):
    """The tenant refused the credentials or the request. Retrying cannot help."""


class TenantUnavailable(RuntimeError):
    """The tenant could not answer now. The check retries until its deadline."""


def classify(path, status):
    if status in (401, 403):
        return TenantRejected(
            f"{path} was rejected with HTTP {status}; check the token, password or permissions"
        )
    if status in TRANSIENT_STATUSES:
        return TenantUnavailable(f"{path} returned HTTP {status}")
    return RuntimeError(f"{path} returned HTTP {status}")


def retry_unavailable(action, deadline, interval=5, sleep=None, clock=None):
    """Run action until it succeeds, retrying only TenantUnavailable before the deadline."""
    sleep, clock = sleep or time.sleep, clock or time.monotonic
    while True:
        try:
            return action()
        except TenantUnavailable as error:
            if clock() + interval >= deadline:
                raise RuntimeError(f"Tenant still unavailable at the deadline: {error}") from error
            print(f"Retrying after a transient tenant error: {error}", file=sys.stderr)
            sleep(interval)


def tenant_client(url, token_file, ca_file, password_file=None, deadline=None, connection_factory=None):
    location = urlsplit(url)
    if (
        location.scheme != "https"
        or not location.hostname
        or location.username
        or location.password
        or location.query
        or location.fragment
    ):
        raise ValueError("Use the HTTPS base URL of the QA tenant")
    if connection_factory is None:
        context = ssl.create_default_context(cafile=ca_file)

        def connection_factory():
            return http.client.HTTPSConnection(location.hostname, location.port, context=context, timeout=20)

    def exchange(method, path, data, headers):
        try:
            with contextlib.closing(connection_factory()) as connection:
                connection.request(method, location.path.rstrip("/") + path, data, headers)
                response = connection.getresponse()
                return response.status, response.getheaders(), response.read()
        except ssl.SSLCertVerificationError as error:
            raise TenantRejected(
                f"The tenant certificate was not trusted; supply --ca-file ({error})"
            ) from error
        except (OSError, http.client.HTTPException) as error:
            raise TenantUnavailable(f"{path.split('?')[0]} could not be reached: {error}") from error

    headers = {"Content-Type": "application/json"}
    if token_file:
        token = token_file.read_text().strip()
        if not token:
            raise ValueError("The service token file is empty")
        headers["X-API-Key"] = token
    else:
        form = urlencode({"username": "admin", "password": password_file.read_text().strip()})

        def login():
            status, fields, _ = exchange(
                "POST", "/loginCallback", form, {"Content-Type": "application/x-www-form-urlencoded"}
            )
            if status not in (302, 303):
                raise classify("Tenant password login", status)
            return status, fields

        status, fields = retry_unavailable(login, deadline or time.monotonic() + 60)
        cookies = http.cookies.SimpleCookie()
        for key, value in fields:
            if key.lower() == "set-cookie":
                cookies.load(value)
        if "pac4jCsrfToken" not in cookies:
            raise TenantRejected(
                f"Tenant password login did not open a session (HTTP {status}); check the password"
            )
        headers.update(
            {
                "Origin": f"https://{location.netloc}",
                "X-Sts-Token": cookies["pac4jCsrfToken"].value,
                "Cookie": "; ".join(k + "=" + v.value for k, v in cookies.items()),
            }
        )

    def request(path, body=None):
        data = json.dumps(body).encode() if body is not None else None
        status, _, raw = exchange("POST" if data is not None else "GET", "/api/" + path, data, headers)
        if status != 200:
            raise classify(path.split("?")[0], status)
        try:
            return json.loads(raw)
        except ValueError as error:
            raise TenantUnavailable(f"{path.split('?')[0]} returned a body that is not JSON") from error

    return request


def kubectl(context, *args, manifest=None):
    result = subprocess.run(
        ["kubectl", "--context", context, *args],
        text=True,
        check=True,
        input=json.dumps(manifest) if manifest is not None else None,
        stdout=subprocess.PIPE,
        timeout=150,
    )
    return result.stdout


@contextlib.contextmanager
def probe_cleanup(context, namespace, trace_id):
    """Always delete the probe, preserving any error from startup or verification."""
    selector = "suse.com/collector-test=" + trace_id
    completed = False
    try:
        yield
        completed = True
    finally:
        try:
            kubectl(
                context,
                "-n",
                namespace,
                "delete",
                "service,job",
                "-l",
                selector,
                "--cascade=foreground",
                "--ignore-not-found",
                "--timeout=60s",
            )
        except (OSError, subprocess.SubprocessError) as error:
            if completed:
                raise
            print(f"Could not clean up the probe in {namespace} ({selector}): {error}", file=sys.stderr)


def start_probe(context, namespace, name, trace_id, endpoint, image, timeout):
    label = {"suse.com/collector-test": trace_id}
    meta = {"name": name, "namespace": namespace, "labels": label}
    env = [
        {"name": key, "value": value}
        for key, value in {"PROBE": name, "TRACE_ID": trace_id, "TRACE_ENDPOINT": endpoint}.items()
    ]
    env += [
        {"name": key, "valueFrom": {"fieldRef": {"fieldPath": field}}}
        for key, field in {
            "POD_UID": "metadata.uid",
            "POD_NAMESPACE": "metadata.namespace",
            "POD_NAME": "metadata.name",
        }.items()
    ]
    script = Path(__file__).with_name("tenant_probe.py").read_text()
    container = {
        "name": "probe",
        "image": image,
        "command": ["python3", "-c", script],
        "env": env,
        "readinessProbe": {"httpGet": {"path": "/metrics", "port": 9400}},
        "resources": {"requests": {"cpu": "10m", "memory": "32Mi"}, "limits": {"memory": "64Mi"}},
        "securityContext": {
            "allowPrivilegeEscalation": False,
            "readOnlyRootFilesystem": True,
            "capabilities": {"drop": ["ALL"]},
        },
    }
    spec = {
        "containers": [container],
        "restartPolicy": "Never",
        "automountServiceAccountToken": False,
        "securityContext": {
            "runAsNonRoot": True,
            "runAsUser": 65532,
            "seccompProfile": {"type": "RuntimeDefault"},
        },
    }
    job_spec = {
        "backoffLimit": 0,
        "activeDeadlineSeconds": timeout + 180,
        "ttlSecondsAfterFinished": 60,
        "template": {"metadata": {"labels": label}, "spec": spec},
    }
    job = json.loads(
        kubectl(
            context,
            "create",
            "-f",
            "-",
            "-o",
            "json",
            manifest={"apiVersion": "batch/v1", "kind": "Job", "metadata": meta, "spec": job_spec},
        )
    )
    owner = {"apiVersion": "batch/v1", "kind": "Job", "name": name, "uid": job["metadata"]["uid"]}
    service = {
        "apiVersion": "v1",
        "kind": "Service",
        "metadata": {**meta, "ownerReferences": [owner]},
        "spec": {"selector": label, "ports": [{"name": "metrics", "port": 9400}]},
    }
    kubectl(context, "create", "-f", "-", manifest=service)
    kubectl(
        context, "-n", namespace, "wait", "--for=jsonpath={.status.active}=1", "--timeout=60s", "job/" + name
    )
    selector = "suse.com/collector-test=" + trace_id
    kubectl(
        context, "-n", namespace, "wait", "--for=condition=Ready", "--timeout=120s", "pod", "-l", selector
    )
    pods = json.loads(kubectl(context, "-n", namespace, "get", "pod", "-l", selector, "-o", "json"))["items"]
    return next(
        p
        for p in pods
        if p["status"]["phase"] == "Running"
        and any(ref["uid"] == owner["uid"] for ref in p["metadata"]["ownerReferences"])
    )


def trace_identity(api, trace_id, name, namespace, cluster, pod_uid, node, start, skew=0):
    # Widen the window by the tolerated difference between this host's and the tenant's clocks.
    begin, end = (start - skew) * 1000, int((time.time() + skew) * 1000)
    page = api(
        f"traces/query?start={begin}&end={end}&page=0&pageSize=20",
        {
            "primarySpanFilter": {"attributes": {"service.name": [name], "service.namespace": [namespace]}},
            "secondarySpanFilter": {"attributes": {}},
            "sortBy": [],
        },
    )
    if not any(trace["traceId"].lower() == trace_id for trace in page["traces"]):
        return None
    trace = api("traces/" + trace_id)
    expected = {
        "service.name": name,
        "service.namespace": namespace,
        "service.instance.id": name,
        "k8s.cluster.name": cluster,
        "k8s.pod.uid": pod_uid,
        "k8s.node.name": node,
        "gen_ai.provider.name": "ollama",
    }
    for span in trace["spans"]:
        if span["spanName"] == "synthetic-inference" and span["serviceName"] == name:
            resource = trace["resources"][span["resourceId"]]
            if all(resource.get(k) == v for k, v in expected.items()):
                return {"id": trace_id, **expected}
    raise RuntimeError("The stored trace has incorrect application or Kubernetes identity")


def gpu_sample(api, trace_id, name, namespace, cluster, node, start, skew=0, clock=None):
    labels = {
        "UUID": "GPU-" + trace_id,
        "service_name": name,
        "service_namespace": namespace,
        "k8s_cluster_name": cluster,
        "k8s_node_name": node,
    }
    selector = ",".join(k + "=" + json.dumps(v) for k, v in labels.items())
    query = "DCGM_FI_DEV_GPU_UTIL{" + selector + "}"
    # The unique fixture UUID identifies the sample, so the time bounds only reject stale
    # data. Evaluate at the latest time the tenant clock may show.
    now = int((clock or time.time)()) + skew

    def instant(expression):
        request = {"id": "dcgm", "_type": "instant", "time": str(now), "query": expression}
        batch = api("metrics/query_batch", {"queries": [request]})
        return batch["results"][0]["data"]["data"]["result"]

    values = instant(query)
    if len(values) == 1 and float(values[0]["value"][1]) == 42:
        times = instant(f"timestamp({query})")
        if len(times) == 1:
            sample = float(times[0]["value"][1])
            if start - skew <= sample <= now + 1:
                return {"source": "synthetic DCGM", "value": 42, "sampleUnixSeconds": sample, **labels}
    return None


def placement(api, cluster, uid, node):
    pod_id = f"urn:kubernetes:/{cluster}/pod/{uid}"
    node_id = f"urn:kubernetes:/{cluster}:node/{node}"
    metadata = {
        "autoGrouping": False,
        "connectedComponents": False,
        "groupedByDomain": False,
        "groupedByLayer": False,
        "groupedByRelation": False,
        "groupingEnabled": False,
        "minGroupSize": 0,
        "neighboringComponents": False,
        "showFullComponent": True,
        "showIndirectRelations": False,
    }
    graph = api(
        "snapshot",
        {
            "query": f"identifier IN ({json.dumps(pod_id)}, {json.dumps(node_id)})",
            "metadata": metadata,
            "queryVersion": "0.0.1",
        },
    )["viewSnapshotResponse"]
    ids = {urn: c["id"] for c in graph["components"] for urn in c["identifiers"]}
    if (
        pod_id in ids
        and node_id in ids
        and any(
            r["source"] == ids[pod_id]
            and r["target"] == ids[node_id]
            and r["typeIdentifier"].endswith(":scheduled_on")
            for r in graph["relations"]
        )
    ):
        return {"podComponent": ids[pod_id], "nodeComponent": ids[node_id]}
    return None


def poll(checks, deadline, interval=5, sleep=None, clock=None):
    """Run each check until it returns a result. Transient tenant errors are retried."""
    sleep, clock = sleep or time.sleep, clock or time.monotonic
    results, pending, last_error = {}, dict(checks), {}
    while pending:
        for signal, check in list(pending.items()):
            try:
                observed = check()
            except TenantUnavailable as error:
                last_error[signal] = str(error)
                continue
            if observed:
                results[signal] = observed
                del pending[signal]
                last_error.pop(signal, None)
        if not pending:
            break
        if clock() + interval >= deadline:
            details = "; ".join(f"{s}: {last_error[s]}" for s in pending if s in last_error)
            raise RuntimeError(
                "Timed out waiting for "
                + ", ".join(pending)
                + (f" (last error {details})" if details else "")
            )
        sleep(interval)
    return results


def collector_settings(deployment, namespace, name):
    """Return the image and environment of the Collector container in the Deployment."""
    containers = deployment["spec"]["template"]["spec"]["containers"]
    collector = next(
        (c for c in containers if any("collector-config.yaml" in a for a in c.get("args", []))), None
    )
    if collector is None:
        found = ", ".join(c["name"] for c in containers) or "none"
        raise RuntimeError(
            f"Deployment {namespace}/{name} has no container started with collector-config.yaml "
            f"(containers: {found}). Select the Stack Collector with --collector-namespace and --collector."
        )
    settings = {e["name"]: e.get("value") for e in collector.get("env", [])}
    missing = [k for k in ("K8S_CLUSTER_NAME", "GPU_NAMESPACE") if not settings.get(k)]
    if missing:
        raise RuntimeError(
            f"Container {collector['name']} in {namespace}/{name} does not set {', '.join(missing)}; "
            "deploy it with the Stack Collector role"
        )
    return collector["image"], settings


def main():
    if not hasattr(ssl, "SSLCertVerificationError"):
        raise SystemExit("verify_tenant.py requires Python 3.7 or later")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--context", required=True, help="kubectl context for the observed QA cluster")
    parser.add_argument("--tenant", required=True, help="SUSE Observability HTTPS base URL")
    auth = parser.add_mutually_exclusive_group(required=True)
    auth.add_argument("--service-token-file", type=Path, help="tenant read token")
    auth.add_argument("--password-file", type=Path, help="admin password file created by the Stack setup")
    parser.add_argument("--ca-file", help="PEM bundle for a private tenant CA")
    parser.add_argument("--collector-namespace", default="observability")
    parser.add_argument(
        "--collector", default="opentelemetry-collector", help="Collector Deployment and Service name"
    )
    parser.add_argument(
        "--image", default="registry.suse.com/bci/python:3.12", help="Python 3 probe image or local mirror"
    )
    parser.add_argument("--timeout", type=int, default=360, help="seconds to wait for tenant data")
    parser.add_argument(
        "--clock-skew",
        type=int,
        default=120,
        help="tolerated seconds between this host's and the tenant's clocks",
    )
    args = parser.parse_args()
    if args.timeout <= 0:
        parser.error("--timeout must be positive")
    if args.clock_skew < 0:
        parser.error("--clock-skew must not be negative")

    api = tenant_client(
        args.tenant,
        args.service_token_file,
        args.ca_file,
        args.password_file,
        time.monotonic() + args.timeout,
    )
    try:
        deployment = json.loads(
            kubectl(
                args.context, "-n", args.collector_namespace, "get", "deploy", args.collector, "-o", "json"
            )
        )
    except subprocess.CalledProcessError as error:
        raise SystemExit(
            f"Cannot read Deployment {args.collector_namespace}/{args.collector} in context {args.context}"
        ) from error
    image, settings = collector_settings(deployment, args.collector_namespace, args.collector)
    cluster, namespace = settings["K8S_CLUSTER_NAME"], settings["GPU_NAMESPACE"]
    kubectl(args.context, "get", "namespace", namespace, "-o", "name")
    endpoint = f"http://{args.collector}.{args.collector_namespace}.svc:4318/v1/traces"
    trace_id = uuid.uuid4().hex
    name = "qa-dcgm-exporter-" + trace_id[:12]
    started = int(time.time())
    result = {
        "collectorImage": image,
        "cluster": cluster,
        "namespace": namespace,
        "service": name,
    }
    print(f"Checking {args.context}, cluster {cluster}, probe {namespace}/{name}", file=sys.stderr)
    with probe_cleanup(args.context, namespace, trace_id):
        pod = start_probe(args.context, namespace, name, trace_id, endpoint, args.image, args.timeout)
        uid, node = pod["metadata"]["uid"], pod["spec"]["nodeName"]
        result.update(pod=pod["metadata"]["name"], podUid=uid, node=node)
        skew = args.clock_skew
        checks = {
            "trace": lambda: trace_identity(
                api, trace_id, name, namespace, cluster, uid, node, started, skew
            ),
            "gpu": lambda: gpu_sample(api, trace_id, name, namespace, cluster, node, started, skew),
            "placement": lambda: placement(api, cluster, uid, node),
        }
        result.update(poll(checks, time.monotonic() + args.timeout))
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
