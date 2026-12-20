# Linux 800x600 framebuffer goldens

Generate these only from the pinned stable KOReader runtime under Linux/Xvfb at
800×600:

```sh
ZEN_UI_RUN_EMULATOR=1 xvfb-run -s '-screen 0 800x600x24' ./spec/run update-goldens
```

In GitHub Actions, run the `Generate Linux Goldens` workflow manually and
download its `linux-goldens` artifact. Review and commit the result; the
workflow deliberately does not push to the repository.

Normal emulator runs compare any committed golden exactly and retain current
images plus RGB diffs under `spec/.artifacts/goldens/`. Do not generate or
review goldens from a host display with a different resolution or font stack.

`fixture-library.png` and `fixture-reader.png` come from the fixture corpus in
`spec/fixtures/library`. The Manga shots come from
`spec/python/tests/test_emulator_manga_smoke.py`, which runs the real emulator
against the deterministic local Suwayomi stub in
`spec/python/mock_suwayomi.py`. The committed set is `fixture-library.png`,
`fixture-reader.png`, and the five Manga shots below, generated from the pinned
stable runtime:

- `manga-sources.png` — source picker (Downloads row + Mock Source)
- `manga-browse.png` — cover grid with the browse toolbar
- `manga-detail.png` — series details, favorite/read actions and chapter button
- `manga-chapters.png` — grouped chapter rows with download indicators
- `manga-reader.png` — paged reader HUD and page 1 of 3
