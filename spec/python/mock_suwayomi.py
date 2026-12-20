"""Small deterministic Suwayomi HTTP/GraphQL stub for emulator smoke tests."""

from __future__ import annotations

import io
import json
import re
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

from PIL import Image, ImageDraw


SOURCE_ID = "mock-source"
SOURCE = {
    "id": SOURCE_ID,
    "name": "Mock Source",
    "lang": "en",
    "displayName": "Mock Source",
    "iconUrl": "",
    "supportsLatest": True,
    "isConfigurable": False,
    "isNsfw": False,
}

COVER_COLORS = (
    ((38, 70, 120), (210, 190, 120)),
    ((110, 48, 80), (220, 205, 170)),
    ((36, 96, 86), (225, 214, 180)),
    ((92, 68, 40), (205, 220, 200)),
    ((58, 58, 110), (230, 190, 160)),
    ((20, 20, 30), (200, 120, 80)),
)

MANGAS = (
    {
        "id": 101,
        "title": "Mock Series One",
        "author": "A. Author",
        "artist": "A. Artist",
        "status": "ONGOING",
        "genres": ["Action", "Adventure"],
        "description": (
            "A deterministic mock series used by the ZenOS Manga smoke test. "
            "It has a short description so the detail screen can lay out its "
            "cover, metadata, action buttons and chapter list without network "
            "access to a real source."
        ),
    },
    {
        "id": 102,
        "title": "Mock Series Two",
        "author": "B. Author",
        "artist": "B. Artist",
        "status": "COMPLETED",
        "genres": ["Comedy", "Slice of Life"],
        "description": "The second deterministic mock series.",
    },
    {
        "id": 103,
        "title": "Mock Series Three",
        "author": "C. Author",
        "artist": "C. Artist",
        "status": "ONGOING",
        "genres": ["Fantasy"],
        "description": "The third deterministic mock series.",
    },
    {
        "id": 104,
        "title": "Mock Series Four",
        "author": "D. Author",
        "artist": "D. Artist",
        "status": "HIATUS",
        "genres": ["Drama", "Romance"],
        "description": "The fourth deterministic mock series.",
    },
    {
        "id": 105,
        "title": "Mock Series Five",
        "author": "E. Author",
        "artist": "E. Artist",
        "status": "ONGOING",
        "genres": ["Sci-Fi"],
        "description": "The fifth deterministic mock series.",
    },
    {
        "id": 106,
        "title": "Mock Series Six",
        "author": "F. Author",
        "artist": "F. Artist",
        "status": "ONGOING",
        "genres": ["Mystery"],
        "description": "The sixth deterministic mock series.",
    },
)


def _cover_png(manga_id: int) -> bytes:
    index = max(0, (manga_id - 101)) % len(COVER_COLORS)
    background, accent = COVER_COLORS[index]
    image = Image.new("RGB", (240, 360), background)
    draw = ImageDraw.Draw(image)
    draw.rectangle((0, 0, 239, 46), fill=accent)
    draw.rectangle((24, 78, 216, 206), outline=accent, width=8)
    draw.ellipse((78, 98, 162, 182), fill=accent)
    draw.rectangle((42, 238, 198, 258), fill=accent)
    draw.rectangle((64, 276, 176, 288), fill=accent)
    buffer = io.BytesIO()
    image.save(buffer, format="PNG", optimize=False)
    return buffer.getvalue()


def _page_png(chapter_id: int, page: int) -> bytes:
    accent = ((48, 72, 112), (112, 48, 64), (36, 96, 86), (92, 68, 40))[chapter_id % 4]
    image = Image.new("RGB", (600, 900), (242, 242, 240))
    draw = ImageDraw.Draw(image)
    draw.rectangle((0, 0, 599, 56), fill=accent)
    draw.rectangle((40, 96, 560, 386), outline=accent, width=10)
    draw.rectangle((70, 126, 530, 356), fill=(228, 228, 224))
    draw.rectangle((40, 430, 560, 760), outline=accent, width=10)
    draw.rectangle((70, 460, 280, 730), fill=(214, 214, 210))
    draw.rectangle((316, 460, 530, 730), fill=(230, 230, 226))
    for stripe in range(page + 1):
        draw.rectangle((40, 800 + stripe * 22, 560, 812 + stripe * 22), fill=accent)
    buffer = io.BytesIO()
    image.save(buffer, format="PNG", optimize=False)
    return buffer.getvalue()


class _Handler(BaseHTTPRequestHandler):
    mock: "MockSuwayomi"

    def log_message(self, _format, *_args):  # keep pytest output clean
        return

    def _json(self, payload: dict, status: int = 200) -> None:
        body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _png(self, data: bytes) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "image/png")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        if urlsplit(self.path).path != "/api/graphql":
            self._json({"errors": [{"message": "not found"}]}, status=404)
            return
        length = int(self.headers.get("Content-Length", "0"))
        try:
            request = json.loads(self.rfile.read(length).decode("utf-8"))
        except (OSError, ValueError):
            self._json({"errors": [{"message": "invalid request"}]}, status=400)
            return
        query = request.get("query", "")
        variables = request.get("variables") or {}
        self._json({"data": self.mock.graphql(query, variables)})

    def do_GET(self):
        path = urlsplit(self.path).path
        match = re.fullmatch(r"/api/v1/manga/(\d+)/thumbnail", path)
        if match:
            self._png(_cover_png(int(match.group(1))))
            return
        match = re.fullmatch(
            r"/api/v1/manga/(\d+)/chapter/(\d+)/page/(\d+)", path,
        )
        if match:
            self._png(_page_png(int(match.group(2)), int(match.group(3))))
            return
        self._json({"errors": [{"message": "not found"}]}, status=404)


class MockSuwayomi:
    """Serve the fixture GraphQL documents and generated cover/page images."""

    def __init__(self) -> None:
        self._server: ThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None

    @property
    def base_url(self) -> str:
        assert self._server is not None
        host, port = self._server.server_address[:2]
        return f"http://{host}:{port}"

    def start(self) -> "MockSuwayomi":
        mock = self

        class Handler(_Handler):
            def __init__(self, request, client_address, server):
                super().__init__(request, client_address, server)

        Handler.mock = self
        self._server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()
        return self

    def stop(self) -> None:
        if self._server is not None:
            self._server.shutdown()
            self._server.server_close()
            self._server = None
        if self._thread is not None:
            self._thread.join(timeout=5)
            self._thread = None

    def __enter__(self) -> "MockSuwayomi":
        return self.start()

    def __exit__(self, *_exc) -> None:
        self.stop()

    def _chapters(self, manga_id: int) -> list[dict]:
        chapters = []
        for number in range(1, 5):
            chapters.append({
                "id": manga_id * 100 + number,
                "url": f"mock-{manga_id}-{number}",
                "name": f"Ch. {number}",
                "chapterNumber": float(number),
                "scanlator": "official",
                "uploadDate": "0",
                "sourceOrder": number,
                "pageCount": 3,
                "isRead": False,
                "lastPageRead": 0,
                "lastReadAt": "0",
                "isBookmarked": False,
                "isDownloaded": False,
            })
        return chapters

    def graphql(self, query: str, variables: dict) -> dict:
        if "ZenMangaAboutServer" in query or "aboutServer" in query:
            return {"aboutServer": {"version": "v2.4.2373"}}
        if "ZenMangaSources" in query:
            return {"sources": {"nodes": [SOURCE]}}
        if "ZenMangaSourceFilters" in query:
            return {"source": {**SOURCE, "filters": []}}
        if "ZenMangaFetchSourceManga" in query:
            mangas = [
                {
                    "id": manga["id"],
                    "title": manga["title"],
                    "thumbnailUrl": f"/api/v1/manga/{manga['id']}/thumbnail",
                    "author": manga["author"],
                    "artist": manga["artist"],
                    "status": manga["status"],
                    "genre": manga["genres"],
                    "inLibrary": False,
                }
                for manga in MANGAS
            ]
            query_text = str(variables.get("query") or "").strip().lower()
            if query_text:
                mangas = [m for m in mangas if query_text in m["title"].lower()]
            if int(variables.get("page") or 1) > 1:
                mangas = []
            return {"fetchSourceManga": {"mangas": mangas, "hasNextPage": False}}
        if "ZenMangaFetchMangaAndChapters" in query:
            manga_id = int(variables.get("id") or 101)
            manga = next((item for item in MANGAS if item["id"] == manga_id), MANGAS[0])
            chapters = self._chapters(manga["id"])
            return {"fetchMangaAndChapters": {
                "manga": {
                    "id": manga["id"],
                    "title": manga["title"],
                    "author": manga["author"],
                    "artist": manga["artist"],
                    "description": manga["description"],
                    "genre": manga["genres"],
                    "status": manga["status"],
                    "thumbnailUrl": f"/api/v1/manga/{manga['id']}/thumbnail",
                    "sourceId": SOURCE_ID,
                    "realUrl": f"/mock/{manga['id']}",
                    "inLibrary": False,
                    "initialized": True,
                    "unreadCount": len(chapters),
                    "hasDuplicateChapters": False,
                    "source": SOURCE,
                    "chapters": {"totalCount": len(chapters)},
                },
                "chapters": chapters,
            }}
        if "ZenMangaFetchChapterPages" in query:
            chapter_id = int(variables.get("chapterId") or 10101)
            manga_id = chapter_id // 100
            pages = [
                f"/api/v1/manga/{manga_id}/chapter/{chapter_id}/page/{page}"
                for page in range(3)
            ]
            return {"fetchChapterPages": {
                "pages": pages,
                "chapter": {
                    "id": chapter_id,
                    "pageCount": len(pages),
                    "isRead": False,
                    "lastPageRead": 0,
                    "lastReadAt": "0",
                },
            }}
        if "ZenMangaUpdateChapters" in query:
            patch = variables.get("patch") or {}
            chapters = [
                {
                    "id": chapter_id,
                    "isRead": patch.get("isRead") is True,
                    "lastPageRead": int(patch.get("lastPageRead") or 0),
                }
                for chapter_id in (variables.get("ids") or [])
            ]
            return {"updateChapters": {"chapters": chapters}}
        return {}
