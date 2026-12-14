#!/usr/bin/env python3
"""Reconcile the SUSE AI Ollama Filter Function in Open WebUI.

The script is idempotent and safe to repeat after a partial failure. It reads
the desired state from a JSON settings file and the pinned Function source,
then converges Open WebUI through its admin API:

* create the Function when its ID is absent, or update name/content when the
  stored source differs from the pinned SHA-256;
* merge the managed valves over the stored valves;
* read ``is_active`` and ``is_global`` before each toggle and verify them after;
* optionally remove legacy Pipelines filters that export the same telemetry;
* restart Open WebUI workers, one pod at a time, after a source update, because
  the Function keeps its first installed wrapper until the worker restarts.

Only the standard library is used, so the Open WebUI image can run it. No
credential, token or Function content is written to the log.
"""

import hashlib
import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

MARKER = 'SCOPE = "suse.ai.open_webui.ollama"'
SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"


def log(event, **fields):
    print(json.dumps({"event": event, **fields}, sort_keys=True), flush=True)


class NotAdmin(Exception):
    pass


class HTTPError(Exception):
    def __init__(self, status, detail):
        super().__init__(f"HTTP {status}: {detail}")
        self.status = status
        self.detail = detail


class Client:
    """Minimal JSON client for the Open WebUI REST API."""

    def __init__(self, base_url, timeout=30, opener=None):
        self.base_url = base_url.rstrip("/")
        self.timeout = timeout
        self.token = None
        self.opener = opener or urllib.request.build_opener()

    def request(self, method, path, body=None, auth=True):
        data = None
        headers = {"Accept": "application/json"}
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        if auth and self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        req = urllib.request.Request(self.base_url + path, data=data,
                                     headers=headers, method=method)
        try:
            with self.opener.open(req, timeout=self.timeout) as resp:
                raw = resp.read()
        except urllib.error.HTTPError as error:
            raw = error.read()
            try:
                detail = json.loads(raw).get("detail", "")
            except Exception:
                detail = raw[:200].decode(errors="replace")
            raise HTTPError(error.code, detail) from None
        if not raw:
            return None
        return json.loads(raw)


def sha256(text):
    return hashlib.sha256(text.encode()).hexdigest()


def retry(action, what, deadline, delay=5, retry_on=(), max_delay=30):
    """Retry transport errors and listed HTTP statuses until the deadline."""
    attempt = 0
    while True:
        attempt += 1
        try:
            return action()
        except HTTPError as error:
            if error.status not in retry_on and error.status < 500:
                raise
            reason = f"HTTP {error.status}"
        except (urllib.error.URLError, ConnectionError, TimeoutError, OSError) as error:
            reason = type(error).__name__
        if time.monotonic() + delay > deadline:
            raise TimeoutError(f"{what} did not succeed before the deadline ({reason})")
        log("retry", step=what, attempt=attempt, reason=reason, delay=delay)
        time.sleep(delay)
        delay = min(delay * 2, max_delay)


def wait_ready(client, deadline):
    def probe():
        client.request("GET", "/health", auth=False)
        return True
    retry(probe, "health", deadline, delay=5)


def signin(client, email, password, deadline):
    # Open WebUI rate-limits sign-in attempts per email (15 per 3 minutes in
    # 0.13). Wrong or not-yet-created credentials are retried slowly so an
    # operator can create the admin account first without hitting that limit.
    def attempt():
        result = client.request("POST", "/api/v1/auths/signin",
                                {"email": email, "password": password}, auth=False)
        if not result or result.get("role") != "admin":
            raise NotAdmin("the configured account is not an Open WebUI admin")
        client.token = result["token"]
    retry(attempt, "signin", deadline, delay=20, retry_on=(400, 401, 403, 429), max_delay=60)


def find_function(client, function_id):
    for item in client.request("GET", "/api/v1/functions/") or []:
        if item.get("id") == function_id:
            return client.request("GET", f"/api/v1/functions/id/{function_id}")
    return None


def other_copies(client, function_id):
    """IDs of other Functions that contain this adapter."""
    try:
        exported = client.request("GET", "/api/v1/functions/export") or []
    except HTTPError as error:
        log("warning", step="duplicate-check", reason=f"HTTP {error.status}")
        return []
    return sorted(f["id"] for f in exported
                  if f.get("id") != function_id and MARKER in (f.get("content") or ""))


def converge_function(client, settings, content):
    fid = settings["id"]
    form = {"id": fid, "name": settings["name"], "content": content,
            "meta": {"description": settings.get("description", "")}}
    current = find_function(client, fid)
    if current is None:
        try:
            client.request("POST", "/api/v1/functions/create", form)
            log("function", id=fid, action="created")
            return "created"
        except HTTPError as error:
            # A retried Job can race a create that already reached the
            # database. Fall through to the update comparison in that case.
            if error.status != 400:
                raise
            current = find_function(client, fid)
            if current is None:
                raise
    if sha256(current.get("content") or "") == settings["sha256"] and \
            current.get("name") == settings["name"]:
        log("function", id=fid, action="unchanged")
        return "unchanged"
    previous = sha256(current.get("content") or "")
    action = "updated" if previous != settings["sha256"] else "renamed"
    client.request("POST", f"/api/v1/functions/id/{fid}/update", form)
    log("function", id=fid, action=action, previous_sha256=previous)
    return action


def converge_valves(client, fid, desired):
    current = client.request("GET", f"/api/v1/functions/id/{fid}/valves") or {}
    merged = {**current, **desired}
    if merged == current:
        log("valves", id=fid, action="unchanged", keys=sorted(desired))
        return False
    client.request("POST", f"/api/v1/functions/id/{fid}/valves/update", merged)
    log("valves", id=fid, action="updated", keys=sorted(desired))
    return True


def converge_flag(client, fid, field, path, desired):
    current = client.request("GET", f"/api/v1/functions/id/{fid}")
    if bool(current.get(field)) == desired:
        return False
    client.request("POST", f"/api/v1/functions/id/{fid}/{path}")
    log("flag", id=fid, field=field, value=desired)
    return True


def remove_legacy_pipelines(client, ids):
    if not ids:
        return []
    removed = []
    try:
        servers = (client.request("GET", "/api/v1/pipelines/list") or {}).get("data", [])
    except HTTPError as error:
        log("warning", step="pipelines-list", reason=f"HTTP {error.status}")
        return removed
    for server in servers:
        idx = server.get("idx")
        try:
            listed = client.request("GET", f"/api/v1/pipelines/?urlIdx={idx}") or {}
        except HTTPError as error:
            log("warning", step="pipelines-get", url_idx=idx, reason=f"HTTP {error.status}")
            continue
        for pipeline in listed.get("data", []):
            if pipeline.get("id") in ids:
                client.request("DELETE", "/api/v1/pipelines/delete",
                               {"id": pipeline["id"], "urlIdx": idx})
                removed.append(pipeline["id"])
                log("pipeline", id=pipeline["id"], url_idx=idx, action="removed")
    return removed


class Kube:
    """In-cluster Kubernetes API access with the Job's service account."""

    def __init__(self, namespace=None):
        with open(f"{SA_DIR}/token") as handle:
            self.token = handle.read().strip()
        self.namespace = namespace or open(f"{SA_DIR}/namespace").read().strip()
        host = os.environ["KUBERNETES_SERVICE_HOST"]
        port = os.environ.get("KUBERNETES_SERVICE_PORT", "443")
        if ":" in host:
            host = f"[{host}]"
        self.base = f"https://{host}:{port}"
        self.ctx = ssl.create_default_context(cafile=f"{SA_DIR}/ca.crt")

    def request(self, method, path):
        req = urllib.request.Request(self.base + path, method=method,
                                     headers={"Authorization": f"Bearer {self.token}"})
        with urllib.request.urlopen(req, context=self.ctx, timeout=30) as resp:
            return json.loads(resp.read())

    def pods(self, selector):
        query = urllib.parse.urlencode({"labelSelector": selector})
        return self.request("GET", f"/api/v1/namespaces/{self.namespace}/pods?{query}")["items"]


def ready(pod):
    if pod["metadata"].get("deletionTimestamp"):
        return False
    return any(c["type"] == "Ready" and c["status"] == "True"
               for c in pod.get("status", {}).get("conditions", []))


def restart_workers(kube, selector, deadline):
    """Delete each matching pod and wait for an equal number of new ready pods."""
    pods = kube.pods(selector)
    expected = len(pods)
    replaced = set()
    for pod in pods:
        name, uid = pod["metadata"]["name"], pod["metadata"]["uid"]
        kube.request("DELETE", f"/api/v1/namespaces/{kube.namespace}/pods/{name}")
        replaced.add(uid)
        log("restart", pod=name, action="deleted")
        while True:
            current = [p for p in kube.pods(selector) if p["metadata"]["uid"] not in replaced]
            if sum(ready(p) for p in current) >= expected:
                break
            if time.monotonic() > deadline:
                raise TimeoutError(f"Open WebUI pods did not become ready after deleting {name}")
            time.sleep(5)
    return expected


def verify(client, settings):
    fid = settings["id"]
    function = find_function(client, fid)
    if function is None:
        raise RuntimeError(f"Function {fid} is missing after reconciliation")
    valves = client.request("GET", f"/api/v1/functions/id/{fid}/valves") or {}
    state = {
        "id": fid,
        "type": function.get("type"),
        "version": ((function.get("meta") or {}).get("manifest") or {}).get("version"),
        "sha256": sha256(function.get("content") or ""),
        "is_active": bool(function.get("is_active")),
        "is_global": bool(function.get("is_global")),
        "valves_match": all(valves.get(k) == v for k, v in settings["valves"].items()),
    }
    problems = []
    if state["type"] != "filter":
        problems.append("type")
    if state["sha256"] != settings["sha256"]:
        problems.append("sha256")
    if state["is_active"] != settings["active"]:
        problems.append("is_active")
    if state["is_global"] != settings["global"]:
        problems.append("is_global")
    if not state["valves_match"]:
        problems.append("valves")
    if problems:
        raise RuntimeError(f"Function {fid} differs after reconciliation: {problems}")
    return state


def reconcile(client, settings, content, email, password, kube_factory=Kube):
    deadline = time.monotonic() + settings.get("timeoutSeconds", 600)
    if sha256(content) != settings["sha256"]:
        raise RuntimeError("Function source does not match the pinned SHA-256")
    wait_ready(client, deadline)
    signin(client, email, password, deadline)
    fid = settings["id"]

    action = retry(lambda: converge_function(client, settings, content), "function", deadline)
    valves_changed = retry(lambda: converge_valves(client, fid, settings["valves"]), "valves", deadline)
    flags_changed = []
    for field, path, desired in (("is_active", "toggle", settings["active"]),
                                 ("is_global", "toggle/global", settings["global"])):
        if retry(lambda: converge_flag(client, fid, field, path, desired), field, deadline):
            flags_changed.append(field)
    removed = retry(lambda: remove_legacy_pipelines(client, settings.get("removePipelineIds", [])),
                    "pipelines", deadline)
    duplicates = other_copies(client, fid)
    if duplicates:
        log("warning", step="duplicate-check", other_function_ids=duplicates,
            reason="another Function contains this adapter; disable or delete it")

    restarted = 0
    restart = settings.get("restart", {})
    if action == "updated" and restart.get("enabled", True):
        restarted = restart_workers(kube_factory(restart.get("namespace") or None),
                                    restart["podSelector"], deadline)
        wait_ready(client, deadline)
        signin(client, email, password, deadline)

    state = verify(client, settings)
    summary = {**state, "action": action, "valves_changed": valves_changed,
               "flags_changed": flags_changed, "removed_pipelines": removed,
               "other_copies": duplicates, "restarted_pods": restarted}
    log("result", **summary)
    return summary


def main():
    config_dir = os.environ.get("FILTER_CONFIG_DIR", "/config")
    with open(os.path.join(config_dir, "settings.json")) as handle:
        settings = json.load(handle)
    with open(os.path.join(config_dir, "function.py")) as handle:
        content = handle.read()
    client = Client(os.environ["OPEN_WEBUI_URL"])
    try:
        reconcile(client, settings, content,
                  os.environ["OPEN_WEBUI_ADMIN_EMAIL"], os.environ["OPEN_WEBUI_ADMIN_PASSWORD"])
    except Exception as error:
        log("error", reason=str(error), type=type(error).__name__)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
