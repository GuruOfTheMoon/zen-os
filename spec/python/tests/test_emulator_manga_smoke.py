"""Manga tab smoke coverage against a deterministic local Suwayomi stub."""

import os
import platform
import tempfile
import time
from pathlib import Path

import pytest

from mock_suwayomi import MockSuwayomi
from zen_driver import (
    ZenDriver,
    launch,
    stop,
    update_or_compare_golden,
    wait_for_socket,
)


pytestmark = pytest.mark.skipif(
    os.environ.get("ZEN_UI_RUN_EMULATOR") != "1",
    reason="set ZEN_UI_RUN_EMULATOR=1 to run a real KOReader emulator",
)


def _golden_root() -> Path:
    default_dir = "macos-1200x1600" if platform.system() == "Darwin" else "linux-800x600"
    return Path(os.environ.get(
        "ZEN_UI_GOLDEN_DIR",
        Path(__file__).parents[2] / "goldens" / "v2026.07" / default_dir,
    ))


def _artifact_path(name: str) -> Path:
    path = Path(__file__).parents[2] / ".artifacts" / "goldens" / name
    path.parent.mkdir(parents=True, exist_ok=True)
    return path


def _assert_golden(actual: Path, name: str) -> None:
    if platform.system() == "Darwin" and "ZEN_UI_GOLDEN_DIR" not in os.environ \
            and os.environ.get("ZEN_UI_UPDATE_GOLDENS") != "1":
        return
    expected = _golden_root() / name
    if not expected.exists() and os.environ.get("ZEN_UI_UPDATE_GOLDENS") != "1":
        return
    update_or_compare_golden(
        actual,
        expected,
        _artifact_path(f"{actual.stem}.diff.png"),
        os.environ.get("ZEN_UI_UPDATE_GOLDENS") == "1",
    )


def _texts(driver: ZenDriver) -> list[dict]:
    response = driver.command("ui_texts")
    texts = response.get("texts", [])
    return texts if isinstance(texts, list) else []


def _visible_texts(driver: ZenDriver) -> list[dict]:
    return [
        item for item in _texts(driver)
        if int(item.get("width", 0)) > 0 and int(item.get("height", 0)) > 0
    ]


def _wait_for_text(driver: ZenDriver, predicate, timeout: float = 30) -> dict:
    deadline = time.monotonic() + timeout
    latest: list[dict] = []
    while time.monotonic() < deadline:
        latest = _visible_texts(driver)
        for item in latest:
            if predicate(str(item.get("text", ""))):
                return item
        time.sleep(0.2)
    raise AssertionError(f"text did not appear: {latest}")


def _tap_text(driver: ZenDriver, predicate, timeout: float = 30) -> dict:
    item = _wait_for_text(driver, predicate, timeout=timeout)
    x = float(item.get("x", 0)) + float(item.get("width", 0)) / 2
    y = float(item.get("y", 0)) + float(item.get("height", 0)) / 2
    result = driver.command("tap_xy", x=x, y=y)
    assert result.get("ok") is True, result
    return item


def _wait_for_picker(driver: ZenDriver, timeout: float = 30) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if driver.command("menu_picker_state").get("available") is True:
            return
        time.sleep(0.2)
    raise AssertionError("Manga source picker did not open")


def _wait_for_chapter_rows(driver: ZenDriver, timeout: float = 30) -> list[dict]:
    deadline = time.monotonic() + timeout
    latest: list[dict] = []
    while time.monotonic() < deadline:
        response = driver.command("manga_chapter_rows")
        latest = response.get("rows", []) if isinstance(response, dict) else []
        if latest:
            return latest
        time.sleep(0.2)
    raise AssertionError(f"chapter rows did not appear: {latest}")


def _open_manga_tab(driver: ZenDriver) -> None:
    for _attempt in range(3):
        tapped = driver.command("tap_navbar_tab", label="Manga", id="manga")
        assert tapped.get("ok") is True, tapped
        try:
            _wait_for_picker(driver, timeout=8)
            return
        except AssertionError:
            time.sleep(1)
    raise AssertionError("Manga tab did not reach the source picker")


def test_manga_smoke_captures_source_browse_detail_chapters_and_reader() -> None:
    runtime = Path(os.environ["KOREADER_DIR"])
    width, height = (1200, 1600) if platform.system() == "Darwin" else (800, 600)
    env_overrides = {}
    if os.environ.get("ZEN_UI_SDL_VIDEODRIVER"):
        env_overrides["SDL_VIDEODRIVER"] = os.environ["ZEN_UI_SDL_VIDEODRIVER"]
    with MockSuwayomi() as mock, tempfile.TemporaryDirectory(prefix="zen-ui-manga-") as temporary:
        root = Path(temporary)
        ko_home, library = root / "home", root / "library"
        ko_home.mkdir()
        library.mkdir()
        socket_path = root / "driver.sock"
        config = """return {
  updater = { update_auto_check = false },
  _meta = { quickstart_completed = true, quickstart_shown_for_version = "4.4.1" },
  features = { status_bar = false, reader_top_status_bar = false },
  navbar = {
    tab_order = { "books", "authors", "series", "languages", "home", "manga", "favorites" },
    show_tabs = { manga = true, continue = false },
    manga_action = "online",
  },
  manga = {
    server = {
      base_url = %s, auth_mode = "none", username = "", language = "en",
      show_nsfw = true, push_read_state = false,
    },
    reader = { mode = "paged", direction = "rtl", fit = "width", auto_advance = false },
    preload_pages = 0,
  },
}
""" % repr(mock.base_url)
        process = launch(
            runtime,
            ko_home,
            socket_path,
            library,
            zen_config_source=config,
            language="en",
            screen_size=(width, height),
            env_overrides=env_overrides or None,
        )
        try:
            wait_for_socket(socket_path, timeout=40)
            driver = ZenDriver(socket_path)
            time.sleep(3)
            _open_manga_tab(driver)
            time.sleep(2)
            driver.screenshot(_artifact_path("manga-sources.png"))
            _assert_golden(_artifact_path("manga-sources.png"), "manga-sources.png")
            selected = driver.command("menu_picker_select", index=2)
            assert selected.get("ok") is True, selected

            _wait_for_text(driver, lambda text: text == "Mock Series One", timeout=40)
            driver.screenshot(_artifact_path("manga-browse.png"))
            _assert_golden(_artifact_path("manga-browse.png"), "manga-browse.png")

            _tap_text(driver, lambda text: text == "Mock Series One")
            _wait_for_text(driver, lambda text: text.startswith("Chapters ("), timeout=40)
            driver.screenshot(_artifact_path("manga-detail.png"))
            _assert_golden(_artifact_path("manga-detail.png"), "manga-detail.png")

            _tap_text(driver, lambda text: text.startswith("Chapters ("))
            rows = _wait_for_chapter_rows(driver)
            assert rows[0]["title"] == "Ch. 4", rows
            driver.screenshot(_artifact_path("manga-chapters.png"))
            _assert_golden(_artifact_path("manga-chapters.png"), "manga-chapters.png")

            opened = driver.command("manga_chapter_tap", index=1)
            assert opened.get("ok") is True, opened
            _wait_for_text(driver, lambda text: text.startswith("Next"), timeout=40)
            _wait_for_text(driver, lambda text: "Mock Series One" in text, timeout=40)
            time.sleep(3)
            driver.screenshot(_artifact_path("manga-reader.png"))
            _assert_golden(_artifact_path("manga-reader.png"), "manga-reader.png")
        finally:
            stop(process)
