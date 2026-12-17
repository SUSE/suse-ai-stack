"""Local tests for verify_tenant.py. Run: python3 -m unittest discover -s roles/opentelemetry-collector/tests"""

import io
import ssl
import subprocess
import unittest
from contextlib import redirect_stderr
from unittest.mock import patch

import verify_tenant as vt


class FakeConnection:
    """Replays scripted responses. An exception in the script is raised by request()."""

    def __init__(self, script, calls):
        self.script, self.calls = script, calls

    def request(self, method, path, data, headers):
        self.calls.append((method, path))
        step = self.script.pop(0)
        if isinstance(step, BaseException):
            raise step
        self.response = step

    def getresponse(self):
        status, headers, body = self.response
        return type("R", (), {"status": status, "getheaders": lambda _: headers, "read": lambda _: body})()

    def close(self):
        pass


def client(script, calls=None, token="token", password=None, deadline=None):
    calls = [] if calls is None else calls
    token_file = password_file = None
    if token:
        token_file = type("F", (), {"read_text": lambda _: token})()
    if password:
        password_file = type("F", (), {"read_text": lambda _: password})()
    return vt.tenant_client(
        "https://tenant.example",
        token_file,
        None,
        password_file,
        deadline,
        connection_factory=lambda: FakeConnection(script, calls),
    )


class Clock:
    def __init__(self, start=1000.0):
        self.now = start

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class RequestClassification(unittest.TestCase):
    def test_rejections_are_definitive(self):
        for status in (401, 403):
            api = client([(status, [], b"")])
            with self.assertRaises(vt.TenantRejected):
                api("metrics/query_batch", {})

    def test_gateway_and_rate_limits_are_transient(self):
        for status in (429, 502, 503, 504):
            api = client([(status, [], b"")])
            with self.assertRaises(vt.TenantUnavailable):
                api("metrics/query_batch", {})

    def test_connection_failures_are_transient(self):
        for error in (ConnectionResetError("reset"), TimeoutError("timed out")):
            api = client([error])
            with self.assertRaises(vt.TenantUnavailable):
                api("snapshot", {})

    def test_untrusted_certificate_is_definitive(self):
        api = client([ssl.SSLCertVerificationError("self-signed")])
        with self.assertRaisesRegex(vt.TenantRejected, "--ca-file"):
            api("snapshot", {})

    def test_other_client_errors_are_definitive(self):
        api = client([(404, [], b"")])
        with self.assertRaises(RuntimeError) as raised:
            api("snapshot", {})
        self.assertNotIsInstance(raised.exception, (vt.TenantUnavailable, vt.TenantRejected))

    def test_password_login_retries_then_rejects_a_bad_password(self):
        calls = []
        script = [(503, [], b""), (302, [("Set-Cookie", "other=1")], b"")]
        with self.assertRaisesRegex(vt.TenantRejected, "check the password"):
            original_sleep = vt.time.sleep
            vt.time.sleep = lambda _: None
            try:
                client(script, calls, token=None, password="wrong", deadline=vt.time.monotonic() + 30)
            finally:
                vt.time.sleep = original_sleep
        self.assertEqual([c[1] for c in calls], ["/loginCallback", "/loginCallback"])

    def test_password_login_rejection_is_not_retried(self):
        calls = []
        with self.assertRaises(vt.TenantRejected):
            client([(401, [], b"")], calls, token=None, password="wrong", deadline=vt.time.monotonic() + 30)
        self.assertEqual(len(calls), 1)


class Polling(unittest.TestCase):
    def test_transient_errors_are_retried_until_data_arrives(self):
        clock = Clock()
        answers = iter([vt.TenantUnavailable("HTTP 503"), None, {"value": 42}])

        def check():
            answer = next(answers)
            if isinstance(answer, Exception):
                raise answer
            return answer

        result = vt.poll({"gpu": check}, clock() + 60, sleep=clock.sleep, clock=clock)
        self.assertEqual(result, {"gpu": {"value": 42}})
        self.assertEqual(clock(), 1010.0)

    def test_rejection_stops_polling_immediately(self):
        clock = Clock()

        def check():
            raise vt.TenantRejected("HTTP 401")

        with self.assertRaises(vt.TenantRejected):
            vt.poll({"trace": check}, clock() + 60, sleep=clock.sleep, clock=clock)
        self.assertEqual(clock(), 1000.0)

    def test_timeout_reports_the_last_transient_error(self):
        clock = Clock()

        def check():
            raise vt.TenantUnavailable("snapshot returned HTTP 502")

        with self.assertRaisesRegex(RuntimeError, "placement: snapshot returned HTTP 502"):
            vt.poll(
                {"placement": check, "trace": lambda: {"id": 1}}, clock() + 12, sleep=clock.sleep, clock=clock
            )


class GpuSampleClock(unittest.TestCase):
    def api_for(self, sample_time, seen):
        def api(path, body):
            query = body["queries"][0]
            seen.append(int(query["time"]))
            value = sample_time if query["query"].startswith("timestamp(") else 42
            return {"results": [{"data": {"data": {"result": [{"value": [0, str(value)]}]}}}]}

        return api

    def test_sample_stamped_by_a_tenant_clock_ahead_is_accepted(self):
        seen = []
        local = 2000
        sample = self.call(local, local + 90, 120, seen)
        self.assertEqual(sample["sampleUnixSeconds"], local + 90)
        self.assertEqual(seen, [local + 120, local + 120])

    def test_sample_stamped_by_a_tenant_clock_behind_is_accepted(self):
        self.assertIsNotNone(self.call(2000, 1900, 120, []))

    def test_stale_sample_is_rejected(self):
        self.assertIsNone(self.call(2000, 1700, 120, []))

    def test_without_tolerance_a_clock_ahead_is_rejected(self):
        self.assertIsNone(self.call(2000, 2090, 0, []))

    def call(self, local, sample_time, skew, seen):
        started = local - 60
        return vt.gpu_sample(
            self.api_for(sample_time, seen),
            "ab" * 16,
            "svc",
            "ns",
            "c",
            "n",
            started,
            skew,
            clock=lambda: local,
        )


class ProbeCleanup(unittest.TestCase):
    def test_cleanup_preserves_the_original_error(self):
        for error in (
            subprocess.CalledProcessError(1, "kubectl"),
            subprocess.TimeoutExpired("kubectl", 60),
            FileNotFoundError("kubectl"),
        ):
            with self.subTest(error=error), patch.object(vt, "kubectl", side_effect=error):
                stderr = io.StringIO()
                rejected = self.assertRaisesRegex(vt.TenantRejected, "HTTP 401")
                with redirect_stderr(stderr), rejected, vt.probe_cleanup("qa", "gpu", "abc"):
                    raise vt.TenantRejected("HTTP 401")
                self.assertIn("gpu (suse.com/collector-test=abc)", stderr.getvalue())
                self.assertIn(str(error), stderr.getvalue())

    @patch.object(vt, "kubectl", side_effect=subprocess.CalledProcessError(1, "kubectl"))
    def test_cleanup_alone_fails_the_check(self, kubectl):
        with self.assertRaises(subprocess.CalledProcessError), vt.probe_cleanup("qa", "gpu", "abc"):
            pass
        kubectl.assert_called_once()

    def test_success_deletes_only_this_probe(self):
        with patch.object(vt, "kubectl") as kubectl:
            with vt.probe_cleanup("qa", "gpu", "abc"):
                kubectl.assert_not_called()
            kubectl.assert_called_once()
            args = kubectl.call_args[0]
            self.assertEqual(
                args[:7], ("qa", "-n", "gpu", "delete", "service,job", "-l", "suse.com/collector-test=abc")
            )


class CollectorSelection(unittest.TestCase):
    def deployment(self, containers):
        return {"spec": {"template": {"spec": {"containers": containers}}}}

    def test_selects_the_collector_container(self):
        collector = {
            "name": "opentelemetry-collector",
            "image": "registry.suse.com/ai/containers/suse/suse-ai-opentelemetry-collector:0.165.0",
            "args": ["--config=/otelcol/collector-config.yaml"],
            "env": [
                {"name": "K8S_CLUSTER_NAME", "value": "local"},
                {"name": "GPU_NAMESPACE", "value": "gpu"},
            ],
        }
        image, settings = vt.collector_settings(self.deployment([{"name": "sidecar"}, collector]), "o", "c")
        self.assertTrue(image.endswith(":0.165.0"))
        self.assertEqual(settings["GPU_NAMESPACE"], "gpu")

    def test_names_the_containers_when_the_collector_is_missing(self):
        upstream = {"name": "opentelemetry-collector", "args": ["--config=/conf/relay.yaml"]}
        with self.assertRaisesRegex(
            RuntimeError,
            r"no container started with collector-config.yaml \(containers: opentelemetry-collector\)",
        ):
            vt.collector_settings(self.deployment([upstream]), "observability", "opentelemetry-collector")

    def test_reports_missing_settings(self):
        collector = {
            "name": "otel",
            "image": "i",
            "args": ["--config=/otelcol/collector-config.yaml"],
            "env": [],
        }
        with self.assertRaisesRegex(RuntimeError, "K8S_CLUSTER_NAME, GPU_NAMESPACE"):
            vt.collector_settings(self.deployment([collector]), "o", "c")


if __name__ == "__main__":
    unittest.main()
