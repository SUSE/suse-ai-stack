"""Send one synthetic inference span and expose one DCGM series from the same pod."""

import json
import os
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer


def attributes(values):
    return [{"key": key, "value": {"stringValue": value}} for key, value in values.items()]


def emit_trace():
    now = time.time_ns()
    resource = {
        "service.name": os.environ["PROBE"],
        "service.namespace": os.environ["POD_NAMESPACE"],
        "service.instance.id": os.environ["PROBE"],
        "k8s.pod.uid": os.environ["POD_UID"],
    }
    span = {
        "traceId": os.environ["TRACE_ID"],
        "spanId": os.environ["TRACE_ID"][:16],
        "name": "synthetic-inference",
        "kind": 3,
        "startTimeUnixNano": str(now - 10_000_000),
        "endTimeUnixNano": str(now),
        "attributes": attributes({"gen_ai.provider.name": "ollama"}),
    }
    body = {
        "resourceSpans": [
            {
                "resource": {"attributes": attributes(resource)},
                "scopeSpans": [{"scope": {"name": "suse-ai-stack-qa"}, "spans": [span]}],
            }
        ]
    }
    request = urllib.request.Request(
        os.environ["TRACE_ENDPOINT"],
        data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json"},
    )
    deadline = time.monotonic() + 45
    while True:
        try:
            with urllib.request.urlopen(request, timeout=10) as response:
                if response.status != 200:
                    raise RuntimeError(f"OTLP/HTTP returned {response.status}")
                partial = json.loads(response.read() or b"{}").get("partialSuccess", {})
                if int(partial.get("rejectedSpans", 0)):
                    raise RuntimeError("The Collector rejected the test span")
            return
        except (urllib.error.URLError, TimeoutError) as error:
            if isinstance(error, urllib.error.HTTPError) and error.code not in (429, 502, 503, 504):
                raise
            if time.monotonic() >= deadline:
                raise
            time.sleep(2)


class Metrics(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/metrics":
            self.send_error(404)
            return
        labels = (
            f'UUID="GPU-{os.environ["TRACE_ID"]}",gpu="0",namespace="{os.environ["POD_NAMESPACE"]}",'
            f'pod="{os.environ["POD_NAME"]}",container="probe"'
        )
        body = f"# TYPE DCGM_FI_DEV_GPU_UTIL gauge\nDCGM_FI_DEV_GPU_UTIL{{{labels}}} 42\n".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        pass


if __name__ == "__main__":
    emit_trace()
    HTTPServer(("", 9400), Metrics).serve_forever()
