"""Reconciler tests against an in-process fake of the Open WebUI admin API.

Run: python3 -m unittest discover -s charts/open-webui-ollama-filter/tests
"""

import contextlib
import hashlib
import importlib.util
import io
import json
import pathlib
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest import mock
from urllib.parse import parse_qs, urlsplit

CHART = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("reconcile", CHART / "files" / "reconcile.py")
reconcile = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reconcile)

SOURCE = (CHART / "files" / "suse_ai_ollama.py").read_text()
SHA = hashlib.sha256(SOURCE.encode()).hexdigest()
EMAIL, PASSWORD = "admin@example.invalid", "synthetic-password"


class FakeOpenWebUI:
    """Stateful subset of the 0.6.41/0.13.x routes used by the reconciler."""

    def __init__(self):
        self.functions = {}
        self.calls = []
        self.fail_signins = 0
        self.lose_create_response = False
        self.pipelines = {0: ["suse_ai_filter", "conversation_turn_limit_filter"]}
        self.lock = threading.Lock()

    def handle(self, method, path, body, token):
        url = urlsplit(path)
        route, query = url.path, parse_qs(url.query)
        self.calls.append((method, route))
        if route == "/health":
            return 200, {"status": True}
        if route == "/api/v1/auths/signin":
            if self.fail_signins:
                self.fail_signins -= 1
                return 400, {"detail": "The email or password provided is incorrect."}
            if body == {"email": EMAIL, "password": PASSWORD}:
                return 200, {"token": "synthetic-token", "role": "admin"}
            return 400, {"detail": "The email or password provided is incorrect."}
        if token != "synthetic-token":
            return 401, {"detail": "Not authenticated"}
        if route == "/api/v1/functions/":
            return 200, [{k: v for k, v in f.items() if k != "content"} for f in self.functions.values()]
        if route == "/api/v1/functions/export":
            return 200, list(self.functions.values())
        if route == "/api/v1/functions/create":
            if body["id"] in self.functions:
                return 400, {"detail": "Uh-oh! This id is already registered."}
            self.functions[body["id"]] = {"id": body["id"], "name": body["name"], "type": "filter",
                                          "content": body["content"], "meta": {"manifest": {"version": "0.2.0"}},
                                          "is_active": False, "is_global": False, "valves": None}
            if self.lose_create_response:
                self.lose_create_response = False
                return 502, {"detail": "proxy lost the response"}
            return 200, self.functions[body["id"]]
        if route.startswith("/api/v1/functions/id/"):
            fid, _, rest = route[len("/api/v1/functions/id/"):].partition("/")
            function = self.functions.get(fid)
            if function is None:
                return 401, {"detail": "We could not find what you're looking for :/"}
            if rest == "":
                return 200, function
            if rest == "update":
                function.update(name=body["name"], content=body["content"])
                return 200, function
            if rest == "toggle":
                function["is_active"] = not function["is_active"]
                return 200, function
            if rest == "toggle/global":
                function["is_global"] = not function["is_global"]
                return 200, function
            if rest == "valves":
                return 200, function["valves"]
            if rest == "valves/update":
                function["valves"] = body
                return 200, body
        if route == "/api/v1/pipelines/list":
            return 200, {"data": [{"url": "http://pipelines:9099", "idx": i} for i in self.pipelines]}
        if route == "/api/v1/pipelines/":
            idx = int(query["urlIdx"][0])
            return 200, {"data": [{"id": p, "type": "filter"} for p in self.pipelines[idx]]}
        if route == "/api/v1/pipelines/delete" and method == "DELETE":
            self.pipelines[body["urlIdx"]].remove(body["id"])
            return 200, {"status": True}
        return 404, {"detail": "Not Found"}

    def mutations(self):
        return [c for c in self.calls if c[0] in ("POST", "DELETE") and c[1] != "/api/v1/auths/signin"]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _serve(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length)) if length else None
        token = (self.headers.get("Authorization") or "").removeprefix("Bearer ")
        with self.server.fake.lock:
            status, payload = self.server.fake.handle(self.command, self.path, body, token)
        raw = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    do_GET = do_POST = do_DELETE = _serve


class FakeKube:
    def __init__(self):
        self.restarts = []

    def __call__(self, namespace):
        self.namespace = namespace
        return self


def settings(**overrides):
    base = {"id": "suse_ai_ollama", "name": "SUSE AI Ollama observability", "description": "d",
            "sha256": SHA, "active": True, "global": True,
            "valves": {"enabled": True, "priority": 0, "caller_namespace": "suse-private-ai"},
            "removePipelineIds": [], "timeoutSeconds": 60,
            "restart": {"enabled": True, "podSelector": "app=open-webui", "namespace": "ns"}}
    base.update(overrides)
    return base


class ReconcileTest(unittest.TestCase):
    def setUp(self):
        self.fake = FakeOpenWebUI()
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.fake = self.fake
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.restarts = []
        patches = [mock.patch.object(reconcile.time, "sleep", lambda s: None),
                   mock.patch.object(reconcile, "restart_workers",
                                     lambda kube, selector, deadline: self.restarts.append(selector) or 1)]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def run_once(self, cfg=None, content=SOURCE, password=PASSWORD):
        client = reconcile.Client(f"http://127.0.0.1:{self.server.server_port}")
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            result = reconcile.reconcile(client, cfg or settings(), content, EMAIL, password,
                                         kube_factory=FakeKube())
        return result, out.getvalue()

    def test_fresh_install_creates_activates_and_verifies(self):
        result, log = self.run_once()
        self.assertEqual(result["action"], "created")
        self.assertEqual(result["sha256"], SHA)
        self.assertTrue(result["is_active"] and result["is_global"] and result["valves_match"])
        self.assertEqual(result["flags_changed"], ["is_active", "is_global"])
        self.assertEqual(list(self.fake.functions), ["suse_ai_ollama"])
        self.assertEqual(self.restarts, [])
        for secret in (PASSWORD, "synthetic-token"):
            self.assertNotIn(secret, log)
        self.assertNotIn("def install(router", log)

    def test_repeat_is_a_read_only_no_op(self):
        self.run_once()
        self.fake.calls.clear()
        result, _ = self.run_once()
        self.assertEqual(result["action"], "unchanged")
        self.assertFalse(result["valves_changed"])
        self.assertEqual(result["flags_changed"], [])
        self.assertEqual(self.fake.mutations(), [])
        self.assertEqual(self.restarts, [])

    def test_source_upgrade_updates_in_place_and_restarts_workers(self):
        self.run_once()
        self.fake.functions["suse_ai_ollama"]["content"] = "# previous release\n"
        result, log = self.run_once()
        self.assertEqual(result["action"], "updated")
        self.assertEqual(result["sha256"], SHA)
        self.assertEqual(result["restarted_pods"], 1)
        self.assertEqual(self.restarts, ["app=open-webui"])
        self.assertEqual(len(self.fake.functions), 1)
        self.assertIn(hashlib.sha256(b"# previous release\n").hexdigest(), log)

    def test_rename_does_not_restart_workers(self):
        self.run_once()
        self.fake.functions["suse_ai_ollama"]["name"] = "renamed by admin"
        result, _ = self.run_once()
        self.assertEqual(result["action"], "renamed")
        self.assertEqual(self.restarts, [])
        self.assertEqual(self.fake.functions["suse_ai_ollama"]["name"], "SUSE AI Ollama observability")

    def test_restart_can_be_disabled(self):
        self.run_once()
        self.fake.functions["suse_ai_ollama"]["content"] = "# previous release\n"
        cfg = settings(restart={"enabled": False, "podSelector": "x"})
        self.assertEqual(self.run_once(cfg)[0]["restarted_pods"], 0)

    def test_valves_merge_preserves_unmanaged_keys(self):
        self.run_once()
        self.fake.functions["suse_ai_ollama"]["valves"]["caller_cluster"] = "edited-by-admin"
        self.fake.functions["suse_ai_ollama"]["valves"]["priority"] = 7
        result, _ = self.run_once()
        valves = self.fake.functions["suse_ai_ollama"]["valves"]
        self.assertTrue(result["valves_changed"])
        self.assertEqual(valves["caller_cluster"], "edited-by-admin")
        self.assertEqual(valves["priority"], 0)

    def test_admin_disable_is_reverted_and_config_can_deactivate(self):
        self.run_once()
        self.fake.functions["suse_ai_ollama"]["is_active"] = False
        self.assertEqual(self.run_once()[0]["flags_changed"], ["is_active"])
        result, _ = self.run_once(settings(active=False, **{"global": False}))
        self.assertFalse(result["is_active"] or result["is_global"])
        self.assertEqual(len(self.fake.functions), 1)

    def test_lost_create_response_is_retried_without_a_second_function(self):
        self.fake.lose_create_response = True
        result, _ = self.run_once()
        self.assertEqual(result["action"], "unchanged")
        self.assertEqual(len(self.fake.functions), 1)
        self.assertTrue(result["is_active"])

    def test_signin_waits_for_admin_account(self):
        self.fake.fail_signins = 2
        self.assertEqual(self.run_once()[0]["action"], "created")

    def test_wrong_credentials_fail_after_deadline(self):
        clock = iter(range(0, 10_000, 30))
        with mock.patch.object(reconcile.time, "monotonic", lambda: next(clock)):
            with self.assertRaises(TimeoutError):
                self.run_once(settings(timeoutSeconds=120), password="wrong")
        self.assertEqual(self.fake.functions, {})

    def test_tampered_source_is_rejected_before_any_call(self):
        with self.assertRaises(RuntimeError):
            self.run_once(content=SOURCE + "# tampered\n")
        self.assertEqual(self.fake.calls, [])

    def test_legacy_pipeline_removal_keeps_other_pipelines(self):
        result, _ = self.run_once(settings(removePipelineIds=["suse_ai_filter"]))
        self.assertEqual(result["removed_pipelines"], ["suse_ai_filter"])
        self.assertEqual(self.fake.pipelines[0], ["conversation_turn_limit_filter"])
        self.assertEqual(self.run_once(settings(removePipelineIds=["suse_ai_filter"]))[0]["removed_pipelines"], [])

    def test_other_copy_of_adapter_is_reported_not_changed(self):
        self.fake.functions["manual_copy"] = {"id": "manual_copy", "name": "x", "type": "filter",
                                              "content": SOURCE, "is_active": True, "is_global": False,
                                              "valves": None, "meta": {}}
        result, _ = self.run_once()
        self.assertEqual(result["other_copies"], ["manual_copy"])
        self.assertTrue(self.fake.functions["manual_copy"]["is_active"])


class RestartWorkersTest(unittest.TestCase):
    def test_deletes_one_pod_at_a_time_and_waits_for_replacements(self):
        def pod(name, uid, is_ready=True):
            return {"metadata": {"name": name, "uid": uid},
                    "status": {"conditions": [{"type": "Ready", "status": "True" if is_ready else "False"}]}}

        class Kube:
            namespace = "ns"

            def __init__(self):
                self.live = [pod("w-0", "a"), pod("w-1", "b")]
                self.deleted = []

            def pods(self, selector):
                return list(self.live)

            def request(self, method, path):
                name = path.rsplit("/", 1)[1]
                self.deleted.append(name)
                self.live = [p for p in self.live if p["metadata"]["name"] != name]
                self.live.append(pod(name, name + "-new"))

        kube = Kube()
        with mock.patch.object(reconcile.time, "sleep", lambda s: None):
            self.assertEqual(reconcile.restart_workers(kube, "app=x", float("inf")), 2)
        self.assertEqual(kube.deleted, ["w-0", "w-1"])


if __name__ == "__main__":
    unittest.main()
