# Website

<https://maci0.github.io/phobos/> is made of static HTML, CSS and JavaScript modules in `site/`. It uses
no framework and no bundler, and it loads nothing from other hosts. `tools/site/build.py` needs only
Python's standard library.

- `index.html` says what phobos is and shows its memory use.
- `install.html` describes the installation.
- `install.sh` installs phobos on Forge-X, updates it and goes back to Moonraker. The command in the guide
  pipes it to `sh` on the printer, so a push to `main` changes what users run.
- `api.html` lists every call, with search and filters. Without JavaScript it is a plain list.
- `404.html` can be served at any depth, so it has a `<base>`.

Colors, type and the mark are in [BRAND.md](BRAND.md).

## Build and preview

```sh
python3 tools/site/build.py --serve 8000
```

This builds the site into `.scratch/site` and serves it at <http://127.0.0.1:8000/phobos/>. Like GitHub
Pages, it answers with `404.html` when a page does not exist. `--out DIR` chooses another directory. The
build replaces that directory. Run it again after each change.

The build copies `site/` and fills in every `{{ name }}` in the HTML files. A name stands for a partial,
`site/partials/name.html`, or for a value from the repository. An unknown name fails the build.

| Value | Source |
|---|---|
| Version | `build.zig.zon` |
| Calls, components, links into Moonraker's source | `api/api_surface.json` |
| Timelapse calls | `api/forge_x_surface.json` |
| Differences from Moonraker | `docs/api/API_COVERAGE.md` |
| Clients that use a call | `docs/api/CLIENT_API_COVERAGE.md` |
| Commit and date in the API browser | `git log`; left out where there is no repository |

The files in `api/` and `docs/api/` are generated. [DEVELOPMENT.md](../DEVELOPMENT.md) §6 says how, and
`tools/client_api_scanner/` makes the client table. `FIXED_ROUTES` in `build.py` is written by hand. It
lists the routes that `src/transport/http.zig` answers itself.

`{{ head }}` adds the icons, and the Open Graph image if `site/social.png` exists.

## Check

```sh
biome lint --error-on-warnings site
uv run --locked python -m pytest tools/site/tests --basetemp=.scratch/site-tests
```

The tests build the site. They check its fields, links, fragments and assets, compare the calls with the
API baseline, and make sure that nothing loads from another host. `scripts/check.sh` runs the tests, but
not Biome.

## Deploy

`.github/workflows/pages.yml` builds and deploys the site on each push to `main` that changes the site,
its tool or its data. You can also start it by hand from `main`. The details are in
[CI.md](CI.md#publish-the-website). In the settings of the repository, the source under Pages must be
"GitHub Actions".

## The moon

`site/moon.js` draws the moon Phobos with WebGL from two files in `site/moon/`:

- `radius.bin` has the shape, from the Mars Express HRSC elevation model.
- `surface.webp` has the slopes from the same model, and the brightness from the Mars Express SRC image
  mosaic.

USGS Astrogeology publishes the [model](https://astrogeology.usgs.gov/search/map/phobos_mars_express_hrsc_dem_global_100m)
and the [mosaic](https://astrogeology.usgs.gov/search/map/phobos_mars_express_src_global_mosaic_12m) in the
public domain and asks to cite the authors, which [NOTICE](../NOTICE) does. `tools/site/moon.py` makes the
two files. The download addresses are at the top of that script.

```sh
uv run --no-project --python 3.12 --with numpy --with scipy --with tifffile \
  --with pillow python tools/site/moon.py DEM.tif MOSAIC.tif site/moon
```

SciPy and tifffile are not dependencies of the project, because they are needed only when the moon changes.
