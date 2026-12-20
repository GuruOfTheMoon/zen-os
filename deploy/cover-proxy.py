#!/usr/bin/env python3
"""ZenOS cover proxy for Suwayomi.

Runs behind the nginx front proxy (``deploy/nginx-cover-proxy.conf``) and handles
manga thumbnail requests (``/api/v1/manga/<id>/thumbnail``).  Suwayomi serves
Atsumaru covers as ``image/avif``, which KOReader cannot decode, and Suwayomi's
``serveConversions`` only converts page images.  This service:

1. forwards the thumbnail request to Suwayomi with the client's ``Authorization``
   (and the other end-to-end request headers),
2. if Suwayomi answers ``200`` with ``image/avif``, posts the bytes as the
   multipart field ``image`` to the official ``suwayomi-converter`` service and
   returns the converted bytes as ``image/jpeg``,
3. passes every other response through unchanged (401/404, non-AVIF covers,
   upstream errors) and falls back to the original AVIF response when the
   converter fails or returns something that is not JPEG.

Stdlib only, so it runs in the stock ``python:3.12-alpine`` image without a
custom build step.  Every setting comes from the environment (see ``ProxyConfig``).
"""

from __future__ import annotations

import dataclasses
import http.client
import logging
import os
import re
import secrets
import sys
import time
import urllib.parse
from email.utils import formatdate
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOGGER = logging.getLogger("cover_proxy")

DEFAULT_UPSTREAM_URL = "http://suwayomi:4567"
# Must stay in sync with the serveConversions target configured in
# deploy/suwayomi-bootstrap.sh.
DEFAULT_CONVERTER_URL = 'http://suwayomi-converter:5678/?out=jpeg&format=(%22quality%22:85)'

# Only manga thumbnails are converted; Suwayomi handles page conversion itself.
THUMBNAIL_PATH_RE = re.compile(r"^/api/v1/manga/[0-9]+/thumbnail/?$")

# RFC 9110 hop-by-hop headers, plus the framing headers we recompute ourselves.
HOP_BY_HOP_HEADERS = frozenset(
    {
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "te",
        "trailer",
        "transfer-encoding",
        "upgrade",
    }
)

# Request headers forwarded to Suwayomi.  Everything else (notably
# Accept-Encoding and Range, which would break AVIF conversion) is dropped.
FORWARD_REQUEST_HEADERS = (
    "host",
    "authorization",
    "cookie",
    "user-agent",
    "accept",
    "accept-language",
    "content-type",
    "if-none-match",
    "if-modified-since",
    "x-forwarded-for",
    "x-forwarded-proto",
)

# Upstream headers that describe the AVIF representation and therefore must not
# be reused for the converted JPEG.  Cache-Control/Last-Modified/Vary are kept.
CONVERTED_DROP_HEADERS = (
    "content-type",
    "content-length",
    "content-encoding",
    "etag",
)

JPEG_MAGIC = b"\xff\xd8"


class ConversionError(RuntimeError):
    """The converter did not return a usable JPEG."""


class UpstreamError(RuntimeError):
    """Suwayomi could not be reached or answered non-HTTP garbage."""


class BadRequestError(RuntimeError):
    """The client request could not be forwarded safely."""


@dataclasses.dataclass(frozen=True)
class ProxyConfig:
    upstream_url: str = DEFAULT_UPSTREAM_URL
    converter_url: str = DEFAULT_CONVERTER_URL
    listen_host: str = "0.0.0.0"
    listen_port: int = 5679
    upstream_timeout: float = 30.0
    convert_timeout: float = 60.0
    max_image_bytes: int = 32 * 1024 * 1024

    @classmethod
    def from_env(cls) -> "ProxyConfig":
        def _float(name: str, default: str) -> float:
            return float(os.environ.get(name, default))

        def _int(name: str, default: str) -> int:
            return int(os.environ.get(name, default))

        return cls(
            upstream_url=os.environ.get("UPSTREAM_URL", DEFAULT_UPSTREAM_URL),
            converter_url=os.environ.get("CONVERTER_URL", DEFAULT_CONVERTER_URL),
            listen_host=os.environ.get("LISTEN_HOST", "0.0.0.0"),
            listen_port=_int("LISTEN_PORT", "5679"),
            upstream_timeout=_float("UPSTREAM_TIMEOUT", "30"),
            convert_timeout=_float("CONVERT_TIMEOUT", "60"),
            max_image_bytes=_int("MAX_IMAGE_BYTES", str(32 * 1024 * 1024)),
        )


@dataclasses.dataclass(frozen=True)
class UpstreamResponse:
    status: int
    headers: list[tuple[str, str]]
    body: bytes


def media_type(content_type: str | None) -> str:
    """Return the lowercased media type of a Content-Type value."""
    return (content_type or "").split(";", 1)[0].strip().lower()


def is_avif(content_type: str | None) -> bool:
    return media_type(content_type) == "image/avif"


def header_value(headers: list[tuple[str, str]], name: str) -> str | None:
    wanted = name.lower()
    for key, value in headers:
        if key.lower() == wanted:
            return value
    return None


def build_multipart(field: str, filename: str, content_type: str, data: bytes) -> tuple[bytes, str]:
    """Build a one-field multipart/form-data body for the converter."""
    boundary = f"----zenos-cover-{secrets.token_hex(16)}"
    head = (
        f"--{boundary}\r\n"
        f'Content-Disposition: form-data; name="{field}"; filename="{filename}"\r\n'
        f"Content-Type: {content_type}\r\n\r\n"
    ).encode("utf-8")
    tail = f"\r\n--{boundary}--\r\n".encode("utf-8")
    return head + data + tail, boundary


def _connection_for(url: str, timeout: float) -> tuple[http.client.HTTPConnection, str, str]:
    """Return (connection, base_path, target) for an absolute backend URL.

    ``base_path`` is the URL path without a trailing slash (used to prefix
    request targets); ``target`` is path + query exactly as configured.
    """
    parts = urllib.parse.urlsplit(url)
    if parts.scheme not in ("http", "https") or not parts.hostname:
        raise ValueError(f"unsupported backend URL: {url!r}")
    port = parts.port or (443 if parts.scheme == "https" else 80)
    conn_cls = http.client.HTTPSConnection if parts.scheme == "https" else http.client.HTTPConnection
    try:
        connection = conn_cls(parts.hostname, port, timeout=timeout)
    except (OSError, ValueError) as exc:  # pragma: no cover - config error
        raise UpstreamError(f"cannot create connection to {url}: {exc}") from exc
    target = parts.path or "/"
    if parts.query:
        target = f"{target}?{parts.query}"
    return connection, parts.path.rstrip("/"), target


def _join_target(base_path: str, request_target: str) -> str:
    if not request_target.startswith("/"):
        request_target = "/" + request_target
    if not base_path or base_path == "/":
        return request_target
    return base_path + request_target


def _filter_response_headers(
    headers: list[tuple[str, str]],
    *,
    keep_content_length: bool = False,
    drop: tuple[str, ...] = (),
) -> list[tuple[str, str]]:
    drop_lower = {name.lower() for name in drop}
    result: list[tuple[str, str]] = []
    for name, value in headers:
        lower = name.lower()
        if lower in HOP_BY_HOP_HEADERS or lower in drop_lower:
            continue
        if lower == "content-length" and not keep_content_length:
            continue
        result.append((name, value))
    return result


class CoverProxyHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "ZenOSCoverProxy/1.0"
    sys_version = ""

    _response_started = False

    # -- plumbing ---------------------------------------------------------

    @property
    def config(self) -> ProxyConfig:
        return self.server.config  # type: ignore[attr-defined]

    def log_message(self, fmt: str, *args: object) -> None:
        # nginx already writes access logs; keep Python logs for conversions only.
        LOGGER.debug("%s - %s", self.address_string(), fmt % args)

    def _handle(self) -> None:
        self._response_started = False
        method = self.command
        request_target = self.path
        try:
            path = urllib.parse.urlsplit(request_target).path
            # A GET/HEAD with an unexpected request body cannot be drained
            # safely; close the connection after responding so keep-alive never
            # desynchronises on the leftover bytes.
            if method in ("GET", "HEAD") and self.headers.get("Content-Length") not in (None, "0"):
                self.close_connection = True
            if method in ("GET", "HEAD") and THUMBNAIL_PATH_RE.match(path):
                self._handle_thumbnail(method, request_target)
            else:
                self._handle_passthrough(method, request_target)
        except BadRequestError as exc:
            self.close_connection = True
            self._send_simple(400, str(exc))
        except UpstreamError as exc:
            LOGGER.error("upstream request failed for %s %s: %s", method, request_target, exc)
            self._send_simple(502, "suwayomi upstream unavailable")
        except (BrokenPipeError, ConnectionResetError):
            LOGGER.debug("client disconnected during %s %s", method, request_target)
        except Exception:  # pragma: no cover - defensive catch-all
            LOGGER.exception("unhandled error for %s %s", method, request_target)
            self._send_simple(502, "cover proxy error")

    def do_GET(self) -> None:
        self._handle()

    def do_HEAD(self) -> None:
        self._handle()

    def do_POST(self) -> None:
        self._handle()

    def do_PUT(self) -> None:
        self._handle()

    def do_PATCH(self) -> None:
        self._handle()

    def do_DELETE(self) -> None:
        self._handle()

    def do_OPTIONS(self) -> None:
        self._handle()

    # -- request helpers --------------------------------------------------

    def _forward_request_headers(self) -> dict[str, str]:
        headers: dict[str, str] = {}
        for name in FORWARD_REQUEST_HEADERS:
            value = self.headers.get(name)
            if value is not None:
                headers[name] = value
        return headers

    def _read_request_body(self) -> bytes:
        encoding = (self.headers.get("Transfer-Encoding") or "").lower()
        if "chunked" in encoding:
            raise BadRequestError("chunked request bodies are not supported")
        raw_length = self.headers.get("Content-Length")
        if raw_length is None:
            return b""
        try:
            length = int(raw_length)
        except ValueError as exc:
            raise BadRequestError("invalid Content-Length") from exc
        if length < 0:
            raise BadRequestError("invalid Content-Length")
        if length > self.config.max_image_bytes:
            raise BadRequestError("request body too large")
        body = self.rfile.read(length)
        if len(body) != length:
            raise BadRequestError("incomplete request body")
        return body

    # -- upstream / converter calls --------------------------------------

    def _exchange_upstream(
        self,
        method: str,
        request_target: str,
        body: bytes | None,
        headers: dict[str, str],
    ) -> UpstreamResponse:
        config = self.config
        conn, base_path, _ = _connection_for(config.upstream_url, config.upstream_timeout)
        target = _join_target(base_path, request_target)
        try:
            conn.request(method, target, body=body, headers=headers)
            response = conn.getresponse()
            status = response.status
            response_headers = response.getheaders()
            if method == "HEAD":
                response_body = b""
            else:
                response_body = response.read(config.max_image_bytes + 1)
        except (OSError, http.client.HTTPException) as exc:
            raise UpstreamError(f"{type(exc).__name__}: {exc}") from exc
        finally:
            conn.close()
        if len(response_body) > config.max_image_bytes:
            raise UpstreamError(
                f"upstream response exceeds MAX_IMAGE_BYTES ({config.max_image_bytes} bytes)"
            )
        return UpstreamResponse(status=status, headers=response_headers, body=response_body)

    def _convert_avif_to_jpeg(self, avif_bytes: bytes) -> bytes:
        config = self.config
        multipart_body, boundary = build_multipart(
            "image", "cover.avif", "image/avif", avif_bytes
        )
        conn, _, target = _connection_for(config.converter_url, config.convert_timeout)
        headers = {
            "Content-Type": f"multipart/form-data; boundary={boundary}",
            "Content-Length": str(len(multipart_body)),
            "Accept": "*/*",
            "User-Agent": "ZenOSCoverProxy/1.0",
        }
        try:
            conn.request("POST", target, body=multipart_body, headers=headers)
            response = conn.getresponse()
            status = response.status
            response_type = response.getheader("Content-Type", "")
            payload = response.read(config.max_image_bytes + 1)
        except (OSError, http.client.HTTPException) as exc:
            raise ConversionError(f"converter unreachable ({type(exc).__name__}: {exc})") from exc
        finally:
            conn.close()
        if status != 200:
            raise ConversionError(f"converter answered HTTP {status}")
        if not payload:
            # suwayomi-converter returns 200 with an empty body when the input
            # cannot be decoded, so an empty payload is always a failure.
            raise ConversionError("converter returned an empty body")
        if len(payload) > config.max_image_bytes:
            raise ConversionError("converter returned more bytes than MAX_IMAGE_BYTES")
        if not payload.startswith(JPEG_MAGIC):
            raise ConversionError(
                f"converter returned non-JPEG data (content-type {response_type or 'unknown'})"
            )
        return payload

    # -- request flows ----------------------------------------------------

    def _handle_thumbnail(self, method: str, request_target: str) -> None:
        started = time.monotonic()
        config = self.config
        headers = self._forward_request_headers()
        # Fetch with GET even for HEAD: the converted representation's length
        # and content type can only be known after conversion.
        upstream = self._exchange_upstream("GET", request_target, None, headers)
        content_type = header_value(upstream.headers, "Content-Type")
        content_encoding = header_value(upstream.headers, "Content-Encoding")

        convertible = (
            upstream.status == 200
            and is_avif(content_type)
            and (content_encoding or "").lower() in ("", "identity")
        )
        if not convertible:
            LOGGER.debug(
                "thumbnail passthrough %s (status=%s content-type=%s)",
                request_target,
                upstream.status,
                content_type or "none",
            )
            self._relay_upstream(upstream, method)
            return

        try:
            jpeg = self._convert_avif_to_jpeg(upstream.body)
        except Exception as exc:  # noqa: BLE001 - any converter failure falls back
            LOGGER.warning(
                "cover conversion failed for %s (%s); returning original %s (%d bytes)",
                request_target,
                exc,
                content_type,
                len(upstream.body),
            )
            self._relay_upstream(upstream, method)
            return

        elapsed_ms = (time.monotonic() - started) * 1000
        LOGGER.info(
            "converted cover %s: avif %d B -> jpeg %d B in %.0f ms",
            request_target,
            len(upstream.body),
            len(jpeg),
            elapsed_ms,
        )
        response_headers = _filter_response_headers(
            upstream.headers,
            keep_content_length=False,
            drop=CONVERTED_DROP_HEADERS,
        )
        response_headers.append(("Content-Type", "image/jpeg"))
        response_headers.append(("Content-Length", str(len(jpeg))))
        self._write_response(upstream.status, response_headers, b"" if method == "HEAD" else jpeg)

    def _handle_passthrough(self, method: str, request_target: str) -> None:
        body = None if method in ("GET", "HEAD") else self._read_request_body()
        headers = self._forward_request_headers()
        upstream = self._exchange_upstream(method, request_target, body, headers)
        self._relay_upstream(upstream, method)

    def _relay_upstream(self, upstream: UpstreamResponse, client_method: str) -> None:
        head_only = client_method == "HEAD"
        headers = _filter_response_headers(upstream.headers, keep_content_length=head_only)
        if not head_only and upstream.status not in (204, 304):
            headers.append(("Content-Length", str(len(upstream.body))))
        body = b"" if head_only else upstream.body
        self._write_response(upstream.status, headers, body)

    # -- response helpers -------------------------------------------------

    def _write_response(self, status: int, headers: list[tuple[str, str]], body: bytes) -> None:
        if self._response_started:
            self.close_connection = True
            raise RuntimeError("response already started")
        self._response_started = True
        self.send_response_only(status)
        for name, value in headers:
            self.send_header(name, value)
        if self.close_connection:
            self.send_header("Connection", "close")
        self.end_headers()
        if body:
            self.wfile.write(body)
            self.wfile.flush()

    def _send_simple(self, status: int, message: str) -> None:
        if self._response_started:
            self.close_connection = True
            return
        payload = (message.rstrip("\n") + "\n").encode("utf-8")
        headers = [
            ("Server", self.server_version),
            ("Date", formatdate(usegmt=True)),
            ("Content-Type", "text/plain; charset=utf-8"),
            ("Content-Length", str(len(payload))),
        ]
        self._write_response(status, headers, b"" if self.command == "HEAD" else payload)


class CoverProxyServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, address: tuple[str, int], config: ProxyConfig) -> None:
        self.config = config
        super().__init__(address, CoverProxyHandler)


def create_server(config: ProxyConfig) -> CoverProxyServer:
    return CoverProxyServer((config.listen_host, config.listen_port), config)


def main() -> int:
    logging.basicConfig(
        level=os.environ.get("LOG_LEVEL", "INFO").upper(),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
        stream=sys.stderr,
    )
    try:
        config = ProxyConfig.from_env()
        server = create_server(config)
    except (ValueError, OSError) as exc:
        LOGGER.error("cannot start cover proxy: %s", exc)
        return 1

    LOGGER.info(
        "cover proxy listening on %s:%d (upstream=%s, converter=%s)",
        config.listen_host,
        config.listen_port,
        config.upstream_url,
        config.converter_url,
    )
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
