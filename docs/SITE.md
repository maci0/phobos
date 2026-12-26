# Website

<https://maci0.github.io/phobos/> is static HTML, CSS, and JS modules in `site/` (no framework, bundler, or external hosts). `tools/site/build.py` uses Python stdlib only.

- `index.html`: overview and memory footprint.
- `install.html`: installation guide.
- `install.sh`: Forge-X installer/updater/remover (piped to `sh` on the printer, so pushes to `main` affect live runs).
- `api.html`: searchable/filterable API list (plain list without JS).
- `404.html`: depth-independent via `<base>`.

Brand specs: [BRAND.md](BRAND.md).

## Build and preview

```sh
python3 tools/site/build.py --serve 8000
```

Builds into `.scratch/site` (replaces `--out DIR`; re-run after edits) and serves at <http://127.0.0.1:8000/phobos/> with GitHub Pages-style `404.html` fallback.

Copies `site/` and expands every `{{ name }}` from `site/partials/name.html` or repo data (unknown names fail the build):

| Value | Source |
| --- | --- |
| Version | `build.zig.zon` |
| Calls, components, Moonraker source links | `api/api_surface.json` |
| Timelapse calls | `api/forge_x_surface.json` |
| Moonraker behavioral diffs | `docs/api/API_COVERAGE.md` |
| Client usage matrix | `docs/api/CLIENT_API_COVERAGE.md` |
| Commit/date in API browser | `git log` (omitted outside git repo) |

`api/` and `docs/api/` are generated ([DEVELOPMENT.md](../DEVELOPMENT.md) §6; `tools/client_api_scanner/`). `FIXED_ROUTES` in `build.py` manually lists routes handled directly by `src/transport/http.zig`. `{{ head }}` injects icons and Open Graph image if `site/social.png` exists.

## Check

```sh
biome lint --error-on-warnings site
uv run --locked python -m pytest tools/site/tests --basetemp=.scratch/site-tests
```

Tests build the site and validate placeholders, links, fragments, assets, API-baseline parity, and zero external hosts (`scripts/check.sh` runs pytest, not Biome).

## Deploy

`.github/workflows/pages.yml` builds and deploys on `main` pushes touching site, tooling, or data files, or manual dispatch from `main` ([CI.md](CI.md#publish-the-website)). Repository Pages source must be "GitHub Actions".

## The moon

`site/moon.js` renders Phobos in WebGL from `site/moon/radius.bin` (HRSC DEM shape) and `site/moon/surface.webp` (HRSC slopes + SRC mosaic brightness), both public-domain USGS Astrogeology datasets ([model](https://astrogeology.usgs.gov/search/map/phobos_mars_express_hrsc_dem_global_100m), [mosaic](https://astrogeology.usgs.gov/search/map/phobos_mars_express_src_global_mosaic_12m); citations in [NOTICE](../NOTICE)). Regenerate with `tools/site/moon.py` (URLs at top of script; SciPy/tifffile kept out of project deps):

```sh
uv run --no-project --python 3.12 --with numpy --with scipy --with tifffile \
  --with pillow python tools/site/moon.py DEM.tif MOSAIC.tif site/moon
```
