# Website

<https://maci0.github.io/phobos/> is static HTML, CSS and JavaScript modules in `site/`, without a framework, a bundler or requests to other hosts. `tools/site/build.py` needs only Python's standard library.

- `index.html`: what phobos is, and its memory use
- `install.html`: installation
- `api.html`: every call, with search and filters; works without JavaScript as a plain list
- `404.html`: served at any depth, so it has a `<base>`

Colours, type and the mark are in [BRAND.md](BRAND.md).

## Build and preview

```sh
python3 tools/site/build.py --serve 8000
```

This builds into `.scratch/site` (`--out DIR` changes that; the directory is replaced) and serves it at <http://127.0.0.1:8000/phobos/>, with `404.html` for missing pages, as GitHub Pages does. Rebuild after each change.

The build copies `site/` and replaces `{{ name }}` in the HTML files with a partial, `site/partials/name.html`, or a value from the repository. An unknown name fails the build.

| Value | Source |
|---|---|
| Version | `build.zig.zon` |
| Calls, components, links into Moonraker's source | `api/api_surface.json` |
| Timelapse calls | `api/forge_x_surface.json` |
| Differences from Moonraker | `docs/api/API_COVERAGE.md` |
| Clients that use a call | `docs/api/CLIENT_API_COVERAGE.md` |

The files in `api/` and `docs/api/` are generated: see [DEVELOPMENT.md](../DEVELOPMENT.md) §6, and `tools/client_api_scanner/` for the client table. `FIXED_ROUTES` in `build.py` is written by hand: the routes that `src/transport/http.zig` answers itself.

`{{ head }}` adds the icons, and the Open Graph image if `site/social.png` exists.

## Check

```sh
biome lint --error-on-warnings site
uv run --locked python -m pytest tools/site/tests --basetemp=.scratch/site-tests
```

The tests build the site and check its fields, links, fragments and assets, that nothing loads from another host, and the calls against the API baseline. `scripts/check.sh` runs them; it does not run Biome.

## Deploy

`.github/workflows/pages.yml` builds and deploys on each push to `main` that changes the site, its tool or its data, and on manual dispatch from `main`. The repository's Pages source must be "GitHub Actions" (Settings, Pages).

## The moon

`site/moon.js` draws Phobos with WebGL from two files in `site/moon/`:

- `radius.bin`: the shape, from the Mars Express HRSC elevation model
- `surface.webp`: slopes from the same model, and brightness from the Mars Express SRC image mosaic

USGS Astrogeology publishes the [model](https://astrogeology.usgs.gov/search/map/phobos_mars_express_hrsc_dem_global_100m) and the [mosaic](https://astrogeology.usgs.gov/search/map/phobos_mars_express_src_global_mosaic_12m) in the public domain and asks to cite the authors; [NOTICE](../NOTICE) does. `tools/site/moon.py` makes the files; its header has the two download addresses.

```sh
uv run --no-project --python 3.12 --with numpy --with scipy --with tifffile \
  --with pillow python tools/site/moon.py DEM.tif MOSAIC.tif site/moon
```

SciPy and tifffile are not project dependencies: the site needs them only when the moon changes.
