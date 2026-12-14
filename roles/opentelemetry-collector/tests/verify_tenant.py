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


def tenant_client(url, token_file, ca_file, password_file=None):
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
    context = ssl.create_default_context(cafile=ca_file)

    def exchange(method, path, data, headers):
        with contextlib.closing(
            http.client.HTTPSConnection(location.hostname, location.port, context=context, timeout=20)
        ) as connection:
            connection.request(method, location.path.rstrip("/") + path, data, headers)
            response = connection.getresponse()
            return response.status, response.getheaders(), response.read()

    headers = {"Content-Type": "application/json"}
    if token_file:
        token = token_file.read_text().strip()
        if not token:
            raise ValueError("The service token file is empty")
        headers["X-API-Key"] = token
    else:
        form = urlencode({"username": "admin", "password": password_file.read_text().strip()})
        status, fields, _ = exchange(
            "POST", "/loginCallback", form, {"Content-Type": "application/x-www-form-urlencoded"}
        )
        cookies = http.cookies.SimpleCookie()
        for key, value in fields:
            if key.lower() == "set-cookie":
                cookies.load(value)
        if status not in (302, 303) or "pac4jCsrfToken" not in cookies:
            raise RuntimeError(f"Tenant password login did not open a session (HTTP {status})")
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
            raise RuntimeError(f"{path.split('?')[0]} returned HTTP {status}")
        return json.loads(raw)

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


def trace_identity(api, trace_id, name, namespace, cluster, pod_uid, node, start):
    end = int(time.time() * 1000)
    page = api(
        f"traces/query?start={start * 1000}&end={end}&page=0&pageSize=20",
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


def gpu_sample(api, trace_id, name, namespace, cluster, node, start):
    labels = {
        "UUID": "GPU-" + trace_id,
        "service_name": name,
        "service_namespace": namespace,
        "k8s_cluster_name": cluster,
        "k8s_node_name": node,
    }
    selector = ",".join(k + "=" + json.dumps(v) for k, v in labels.items())
    query = "DCGM_FI_DEV_GPU_UTIL{" + selector + "}"
    now = int(time.time())

    def instant(expression):
        request = {"id": "dcgm", "_type": "instant", "time": str(now), "query": expression}
        batch = api("metrics/query_batch", {"queries": [request]})
        return batch["results"][0]["data"]["data"]["result"]

    values = instant(query)
    if len(values) == 1 and float(values[0]["value"][1]) == 42:
        times = instant(f"timestamp({query})")
        if len(times) == 1:
            sample = float(times[0]["value"][1])
            if start <= sample <= now + 1:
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


def main():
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
    args = parser.parse_args()
    if args.timeout <= 0:
        parser.error("--timeout must be positive")

    api = tenant_client(args.tenant, args.service_token_file, args.ca_file, args.password_file)
    deployment = json.loads(
        kubectl(args.context, "-n", args.collector_namespace, "get", "deploy", args.collector, "-o", "json")
    )
    collector = next(
        c
        for c in deployment["spec"]["template"]["spec"]["containers"]
        if any("collector-config.yaml" in a for a in c.get("args", []))
    )
    settings = {e["name"]: e.get("value") for e in collector["env"]}
    cluster, namespace = settings["K8S_CLUSTER_NAME"], settings["GPU_NAMESPACE"]
    kubectl(args.context, "get", "namespace", namespace, "-o", "name")
    endpoint = f"http://{args.collector}.{args.collector_namespace}.svc:4318/v1/traces"
    trace_id = uuid.uuid4().hex
    name = "qa-dcgm-exporter-" + trace_id[:12]
    started = int(time.time())
    result = {
        "collectorImage": collector["image"],
        "cluster": cluster,
        "namespace": namespace,
        "service": name,
    }
    print(f"Checking {args.context}, cluster {cluster}, probe {namespace}/{name}", file=sys.stderr)
    try:
        pod = start_probe(args.context, namespace, name, trace_id, endpoint, args.image, args.timeout)
        uid, node = pod["metadata"]["uid"], pod["spec"]["nodeName"]
        result.update(pod=pod["metadata"]["name"], podUid=uid, node=node)
        checks = {
            "trace": lambda: trace_identity(api, trace_id, name, namespace, cluster, uid, node, started),
            "gpu": lambda: gpu_sample(api, trace_id, name, namespace, cluster, node, started),
            "placement": lambda: placement(api, cluster, uid, node),
        }
        deadline = time.monotonic() + args.timeout
        while time.monotonic() < deadline and checks:
            for signal, check in list(checks.items()):
                observed = check()
                if observed:
                    result[signal] = observed
                    del checks[signal]
            if checks:
                time.sleep(5)
        if checks:
            raise RuntimeError("Timed out waiting for " + ", ".join(checks))
    finally:
        selector = "suse.com/collector-test=" + trace_id
        kubectl(
            args.context,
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
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
