"""Tests for deploy/cover-proxy.py (Suwayomi AVIF cover conversion proxy).

These tests are stdlib-only besides pytest: they run the real proxy handler from
deploy/cover-proxy.py against a local mock Suwayomi and a local mock
suwayomi-converter, so CI does not need Docker or the converter image.
"""

from __future__ import annotations

import base64
import http.client
import importlib.util
import json
import socket
import sys
import threading
import time
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import ModuleType
from urllib.parse import urlsplit

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
COVER_PROXY_PATH = REPO_ROOT / "deploy" / "cover-proxy.py"
CONVERTER_TARGET = "/?out=jpeg&format=(%22quality%22:85)"

AUTH_HEADER = "Basic " + base64.b64encode(b"zenos:secret").decode()
WRONG_AUTH = "Basic " + base64.b64encode(b"zenos:wrong").decode()

AVIF_BYTES = b"\x00\x00\x00\x1cftypavif" + b"fake-avif-payload"
JPEG_SOURCE = b"\xff\xd8\xff\xe0source-jpeg\xff\xd9"
FAKE_JPEG = b"\xff\xd8\xff\xe0\x00\x10JFIF\x00" + b"converted-by-mock" + b"\xff\xd9"


@pytest.fixture(scope="session")
def cover_proxy_module() -> ModuleType:
    spec = importlib.util.spec_from_file_location("cover_proxy_under_test", COVER_PROXY_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def _echo_payload(handler: BaseHTTPRequestHandler) -> bytes:
    return json.dumps(
        {
            "method": handler.command,
            "path": handler.path,
            "headers": {key.lower(): value for key, value in handler.headers.items()},
            "body": handler.body.decode("utf-8", "replace"),
        }
    ).encode("utf-8")


class MockUpstreamHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args: object) -> None:
        pass

    def _handle(self) -> None:
        parsed = urlsplit(self.path)
        length = int(self.headers.get("Content-Length") or 0)
        self.body = self.rfile.read(length) if length else b""
        self.server.calls.append(  # type: ignore[attr-defined]
            {
                "method": self.command,
                "path": self.path,
                "headers": {key.lower(): value for key, value in self.headers.items()},
                "body": self.body,
            }
        )
        expected_auth = self.server.expected_auth  # type: ignore[attr-defined]
        if expected_auth and parsed.path.startswith("/api/") and self.headers.get("Authorization") != expected_auth:
            self._respond(401, {"Content-Type": "text/plain", "WWW-Authenticate": 'Basic realm="Suwayomi"'}, b"Unauthorized")
            return
        route = self.server.routes.get(parsed.path)  # type: ignore[attr-defined]
        if route is None:
            self._respond(404, {"Content-Type": "text/plain"}, b"mock: not found")
            return
        status, headers, body = route
        if callable(body):
            body = body(self)
        self._respond(status, headers, body)

    def _respond(self, status: int, headers: dict[str, str], body: bytes) -> None:
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD" and body:
            self.wfile.write(body)

    def do_GET(self) -> None:
        self._handle()

    def do_HEAD(self) -> None:
        self._handle()

    def do_POST(self) -> None:
        self._handle()


class MockConverterHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args: object) -> None:
        pass

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)
        self.server.calls.append(  # type: ignore[attr-defined]
            {
                "method": self.command,
                "path": self.path,
                "headers": {key.lower(): value for key, value in self.headers.items()},
                "body": body,
            }
        )
        mode = self.server.mode  # type: ignore[attr-defined]
        if mode == "ok":
            self._respond(200, "application/octet-stream", FAKE_JPEG)
        elif mode == "empty":
            self._respond(200, "application/octet-stream", b"")
        elif mode == "error":
            self._respond(500, "text/plain", b"converter exploded")
        elif mode == "notjpeg":
            self._respond(200, "application/octet-stream", b"GIF89a-not-a-jpeg")
        elif mode == "slow":
            time.sleep(1.0)
            self._respond(200, "application/octet-stream", FAKE_JPEG)
        else:  # pragma: no cover - test bug
            raise AssertionError(f"unknown converter mode {mode!r}")

    def _respond(self, status: int, content_type: str, body: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)


@contextmanager
def running_stack(
    module: ModuleType,
    *,
    converter_mode: str = "ok",
    convert_timeout: float = 3.0,
    expected_auth: str | None = AUTH_HEADER,
    upstream_url: str | None = None,
):
    converter = ThreadingHTTPServer(("127.0.0.1", 0), MockConverterHandler)
    converter.daemon_threads = True
    converter.mode = converter_mode  # type: ignore[attr-defined]
    converter.calls = []  # type: ignore[attr-defined]
    converter_thread = threading.Thread(
        target=lambda server=converter: server.serve_forever(poll_interval=0.02), daemon=True
    )
    converter_thread.start()

    upstream = ThreadingHTTPServer(("127.0.0.1", 0), MockUpstreamHandler)
    upstream.daemon_threads = True
    upstream.expected_auth = expected_auth  # type: ignore[attr-defined]
    upstream.calls = []  # type: ignore[attr-defined]
    upstream.routes = {  # type: ignore[attr-defined]
        "/": (200, {"Content-Type": "text/html; charset=utf-8"}, b"<html>Suwayomi WebUI</html>"),
        "/api/v1/manga/1/thumbnail": (
            200,
            {"Content-Type": "image/avif", "Cache-Control": "max-age=86400", "ETag": '"avif-etag"'},
            AVIF_BYTES,
        ),
        "/api/v1/manga/2/thumbnail": (
            200,
            {"Content-Type": "image/jpeg", "Cache-Control": "max-age=86400", "ETag": '"jpeg-etag"'},
            JPEG_SOURCE,
        ),
        "/api/v1/manga/3/thumbnail": (404, {"Content-Type": "text/plain"}, b"manga not found"),
        "/api/v1/manga/4/thumbnail": (
            401,
            {"Content-Type": "text/plain", "WWW-Authenticate": 'Basic realm="Suwayomi"'},
            b"Unauthorized",
        ),
        "/api/v1/manga/5/thumbnail": (
            200,
            {"Content-Type": "image/avif", "Cache-Control": "max-age=60"},
            b"not-an-avif",
        ),
        "/api/graphql": (200, {"Content-Type": "application/json"}, _echo_payload),
    }
    upstream_thread = threading.Thread(
        target=lambda server=upstream: server.serve_forever(poll_interval=0.02), daemon=True
    )
    upstream_thread.start()

    upstream_port = upstream.server_address[1]
    converter_port = converter.server_address[1]
    config = module.ProxyConfig(
        upstream_url=upstream_url or f"http://127.0.0.1:{upstream_port}",
        converter_url=f"http://127.0.0.1:{converter_port}{CONVERTER_TARGET}",
        listen_host="127.0.0.1",
        listen_port=0,
        upstream_timeout=2.0,
        convert_timeout=convert_timeout,
    )
    proxy = module.create_server(config)
    proxy_thread = threading.Thread(
        target=lambda server=proxy: server.serve_forever(poll_interval=0.02), daemon=True
    )
    proxy_thread.start()
    try:
        yield {
            "proxy_url": f"http://127.0.0.1:{proxy.server_address[1]}",
            "upstream": upstream,
            "converter": converter,
        }
    finally:
        for server, thread in (
            (proxy, proxy_thread),
            (upstream, upstream_thread),
            (converter, converter_thread),
        ):
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)


def http_request(
    url: str,
    *,
    method: str = "GET",
    headers: dict[str, str] | None = None,
    body: bytes | None = None,
) -> tuple[int, dict[str, list[str]], bytes]:
    parts = urlsplit(url)
    conn = http.client.HTTPConnection(parts.hostname, parts.port, timeout=10)
    target = parts.path + (f"?{parts.query}" if parts.query else "")
    try:
        conn.request(method, target, body=body, headers=headers or {})
        response = conn.getresponse()
        payload = response.read()
        response_headers: dict[str, list[str]] = {}
        for name, value in response.getheaders():
            response_headers.setdefault(name.lower(), []).append(value)
        return response.status, response_headers, payload
    finally:
        conn.close()


def header(headers: dict[str, list[str]], name: str) -> str | None:
    values = headers.get(name.lower())
    return values[0] if values else None


def closed_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def test_helpers(cover_proxy_module: ModuleType) -> None:
    assert cover_proxy_module.is_avif("image/avif")
    assert cover_proxy_module.is_avif("IMAGE/AVIF; charset=binary")
    assert not cover_proxy_module.is_avif("image/jpeg")
    assert not cover_proxy_module.is_avif(None)
    body, boundary = cover_proxy_module.build_multipart("image", "cover.avif", "image/avif", b"xyz")
    assert boundary.encode() in body
    assert b'name="image"; filename="cover.avif"' in body
    assert body.endswith(b"\r\n--" + boundary.encode() + b"--\r\n")


def test_avif_thumbnail_is_converted_to_jpeg_with_auth_forwarded(cover_proxy_module: ModuleType) -> None:
    with running_stack(cover_proxy_module) as stack:
        status, headers, body = http_request(
            stack["proxy_url"] + "/api/v1/manga/1/thumbnail",
            headers={
                "Authorization": AUTH_HEADER,
                "User-Agent": "ZenOS/0.1 (KOReader)",
                "Accept-Encoding": "gzip",
            },
        )

        assert status == 200
        assert header(headers, "content-type") == "image/jpeg"
        assert header(headers, "cache-control") == "max-age=86400"
        # The AVIF representation's ETag must not label the JPEG bytes.
        assert header(headers, "etag") is None
        assert header(headers, "content-length") == str(len(FAKE_JPEG))
        assert body == FAKE_JPEG

        upstream_calls = stack["upstream"].calls
        assert len(upstream_calls) == 1
        upstream_call = upstream_calls[0]
        assert upstream_call["method"] == "GET"
        assert upstream_call["path"] == "/api/v1/manga/1/thumbnail"
        assert upstream_call["headers"]["authorization"] == AUTH_HEADER
        assert upstream_call["headers"]["user-agent"] == "ZenOS/0.1 (KOReader)"
        # The client's "gzip" must not be negotiated: compressed bytes cannot be
        # inspected/converted.  http.client's implicit "identity" is fine.
        assert upstream_call["headers"].get("accept-encoding") in (None, "identity")

        converter_calls = stack["converter"].calls
        assert len(converter_calls) == 1
        converter_call = converter_calls[0]
        assert converter_call["method"] == "POST"
        assert converter_call["path"] == CONVERTER_TARGET
        content_type = converter_call["headers"]["content-type"]
        assert content_type.startswith("multipart/form-data; boundary=")
        multipart = converter_call["body"]
        assert b'name="image"; filename="cover.avif"' in multipart
        assert b"Content-Type: image/avif" in multipart
        assert AVIF_BYTES in multipart


def test_non_avif_thumbnail_passes_through_unchanged(cover_proxy_module: ModuleType) -> None:
    with running_stack(cover_proxy_module) as stack:
        status, headers, body = http_request(
            stack["proxy_url"] + "/api/v1/manga/2/thumbnail",
            headers={"Authorization": AUTH_HEADER},
        )

        assert status == 200
        assert header(headers, "content-type") == "image/jpeg"
        assert header(headers, "cache-control") == "max-age=86400"
        assert header(headers, "etag") == '"jpeg-etag"'
        assert header(headers, "content-length") == str(len(JPEG_SOURCE))
        assert body == JPEG_SOURCE
        assert stack["converter"].calls == []


def test_error_statuses_and_www_authenticate_pass_through(cover_proxy_module: ModuleType) -> None:
    with running_stack(cover_proxy_module) as stack:
        status, headers, body = http_request(
            stack["proxy_url"] + "/api/v1/manga/4/thumbnail",
            headers={"Authorization": AUTH_HEADER},
        )
        assert status == 401
        assert header(headers, "www-authenticate") == 'Basic realm="Suwayomi"'
        assert body == b"Unauthorized"

        status, headers, body = http_request(
            stack["proxy_url"] + "/api/v1/manga/3/thumbnail",
            headers={"Authorization": AUTH_HEADER},
        )
        assert status == 404
        assert body == b"manga not found"

        # Wrong credentials are forwarded as-is and the 401 is relayed.
        status, headers, body = http_request(
            stack["proxy_url"] + "/api/v1/manga/1/thumbnail",
            headers={"Authorization": WRONG_AUTH},
        )
        assert status == 401
        assert header(headers, "www-authenticate") == 'Basic realm="Suwayomi"'
        assert stack["upstream"].calls[-1]["headers"]["authorization"] == WRONG_AUTH
        assert stack["converter"].calls == []


def test_missing_authorization_is_forwarded_and_401_relayed(cover_proxy_module: ModuleType) -> None:
    with running_stack(cover_proxy_module) as stack:
        status, headers, body = http_request(stack["proxy_url"] + "/api/v1/manga/1/thumbnail")
        assert status == 401
        assert header(headers, "www-authenticate") == 'Basic realm="Suwayomi"'
        assert "authorization" not in stack["upstream"].calls[-1]["headers"]
        assert stack["converter"].calls == []


@pytest.mark.parametrize(
    ("mode", "path", "expected_body"),
    [
        ("empty", "/api/v1/manga/1/thumbnail", AVIF_BYTES),
        ("error", "/api/v1/manga/1/thumbnail", AVIF_BYTES),
        ("notjpeg", "/api/v1/manga/1/thumbnail", AVIF_BYTES),
        ("empty", "/api/v1/manga/5/thumbnail", b"not-an-avif"),
    ],
    ids=["empty-body", "converter-500", "not-jpeg", "undecodable-avif"],
)
def test_converter_failure_falls_back_to_original_response(
    cover_proxy_module: ModuleType, mode: str, path: str, expected_body: bytes
) -> None:
    with running_stack(cover_proxy_module, converter_mode=mode) as stack:
        status, headers, body = http_request(
            stack["proxy_url"] + path,
            headers={"Authorization": AUTH_HEADER},
        )

        assert status == 200
        assert header(headers, "content-type") == "image/avif"
        assert body == expected_body
        assert header(headers, "content-length") == str(len(expected_body))
        assert len(stack["converter"].calls) == 1


def test_converter_timeout_falls_back_to_original_response(cover_proxy_module: ModuleType) -> None:
    with running_stack(cover_proxy_module, converter_mode="slow", convert_timeout=0.25) as stack:
        status, headers, body = http_request(
            stack["proxy_url"] + "/api/v1/manga/1/thumbnail",
            headers={"Authorization": AUTH_HEADER},
        )

        assert status == 200
        assert header(headers, "content-type") == "image/avif"
        assert body == AVIF_BYTES
        assert len(stack["converter"].calls) == 1


def test_head_thumbnail_reports_converted_headers_without_body(cover_proxy_module: ModuleType) -> None:
    with running_stack(cover_proxy_module) as stack:
        status, headers, body = http_request(
            stack["proxy_url"] + "/api/v1/manga/1/thumbnail",
            method="HEAD",
            headers={"Authorization": AUTH_HEADER},
        )

        assert status == 200
        assert header(headers, "content-type") == "image/jpeg"
        assert header(headers, "content-length") == str(len(FAKE_JPEG))
        assert header(headers, "cache-control") == "max-age=86400"
        assert body == b""


def test_query_string_and_conditional_headers_are_forwarded(cover_proxy_module: ModuleType) -> None:
    with running_stack(cover_proxy_module) as stack:
        status, headers, body = http_request(
            stack["proxy_url"] + "/api/v1/manga/1/thumbnail?opds=true",
            headers={
                "Authorization": AUTH_HEADER,
                "If-None-Match": '"cached-avif"',
                "Cookie": "session=abc",
                "Range": "bytes=0-99",
            },
        )

        assert status == 200
        assert header(headers, "content-type") == "image/jpeg"
        upstream_call = stack["upstream"].calls[-1]
        assert upstream_call["path"] == "/api/v1/manga/1/thumbnail?opds=true"
        assert upstream_call["headers"]["if-none-match"] == '"cached-avif"'
        assert upstream_call["headers"]["cookie"] == "session=abc"
        # Range would make Suwayomi return a partial AVIF that cannot be decoded.
        assert "range" not in upstream_call["headers"]


def test_non_thumbnail_requests_pass_through_with_body_and_headers(cover_proxy_module: ModuleType) -> None:
    with running_stack(cover_proxy_module) as stack:
        status, headers, body = http_request(
            stack["proxy_url"] + "/api/graphql?foo=bar",
            method="POST",
            headers={
                "Authorization": AUTH_HEADER,
                "Content-Type": "application/json",
                "User-Agent": "ZenOS/0.1 (KOReader)",
            },
            body=b'{"query":"{ sources { nodes { name } } }"}',
        )

        assert status == 200
        assert header(headers, "content-type") == "application/json"
        echo = json.loads(body)
        assert echo["method"] == "POST"
        assert echo["path"] == "/api/graphql?foo=bar"
        assert echo["headers"]["authorization"] == AUTH_HEADER
        assert echo["headers"]["content-type"] == "application/json"
        assert echo["body"] == '{"query":"{ sources { nodes { name } } }"}'
        assert stack["converter"].calls == []

        # A thumbnail-looking path with an extra segment is not converted here.
        status, headers, body = http_request(
            stack["proxy_url"] + "/api/v1/manga/1/thumbnail/extra",
            headers={"Authorization": AUTH_HEADER},
        )
        assert status == 404
        assert stack["converter"].calls == []

        # Unauthenticated non-API paths (WebUI) pass through without conversion.
        status, headers, body = http_request(stack["proxy_url"] + "/")
        assert status == 200
        assert header(headers, "content-type") == "text/html; charset=utf-8"
        assert body == b"<html>Suwayomi WebUI</html>"


def test_unreachable_upstream_returns_502(cover_proxy_module: ModuleType) -> None:
    with running_stack(
        cover_proxy_module, upstream_url=f"http://127.0.0.1:{closed_port()}"
    ) as stack:
        status, headers, body = http_request(
            stack["proxy_url"] + "/api/v1/manga/1/thumbnail",
            headers={"Authorization": AUTH_HEADER},
        )

        assert status == 502
        assert header(headers, "content-type") == "text/plain; charset=utf-8"
        assert b"upstream unavailable" in body
        assert stack["converter"].calls == []
