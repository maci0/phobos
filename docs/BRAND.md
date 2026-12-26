# Brand

![The word phobos standing on the horizon of Mars. Behind it the moon Phobos crosses the Sun.](../assets/banner.png)

From the ground on Mars you can watch the moon Phobos cross the Sun: a small, lumpy, black shape on
a large bright disc. That is also what phobos does, a small program in the place of a big one. The
sky in the picture is blue because sunsets on Mars are blue. By day the sky there is tan.

The program is `phobos`, always lowercase. Phobos with a capital is the moon.

## To scale

The disc is Moonraker's idle memory, the moon is that of phobos. The moon always has 16.65% of the
area of its disc: 6,096 KiB of 36,608 KiB, measured on a FlashForge Adventurer 5M on 2026-12-26 with
phobos v0.15.0 ([MEMORY.md](MEMORY.md)). Name the version and the date wherever the numbers appear.
The page that phobos shows at `/` has only the date, because it must not tell visitors without access a
version.

`tools/site/mark.py` holds the two numbers and stops if a drawn moon is more than 0.02 percentage
points off. `site/moon.js` takes the radius of a disc with the moon's area, so the share stays true
at every angle.

## The mark

![Left: the symbol, a pale disc of 36,608 KiB with a black moon of 6,096 KiB. Right: the wordmark. Dashed lines show the clear space around both.](../assets/brand/mark.png)

The outline is that of Phobos seen from Mars, turned 14 degrees counterclockwise. One outline serves
all sizes. Every round letter of the wordmark is a disc with the moon in transit: it enters low in
the p and leaves high in the last o. In the h it stands on the baseline, and the opening runs down
from its widest points. The s is a disc with two level cuts.

- **Clear space:** half the height of an o around the wordmark, a quarter of its width around the
  symbol. The dashed lines show both.
- **Smallest size:** wordmark 64 px wide, symbol 16 px.

| File | Use |
| --- | --- |
| [`wordmark.svg`](../assets/brand/wordmark.svg), [`symbol.svg`](../assets/brand/symbol.svg) | One color, basalt: on white, sun, sky and dust. |
| [`wordmark-on-dark.svg`](../assets/brand/wordmark-on-dark.svg), [`symbol-on-dark.svg`](../assets/brand/symbol-on-dark.svg) | One color, sun: on night, basalt and other dark grounds. |
| [`symbol-color.svg`](../assets/brand/symbol-color.svg) | Sun disc and basalt moon: on sky, dust and night. |
| [`favicon.svg`](../site/favicon.svg), [`icon-180.png`](../site/icon-180.png) | Browser tab and home screen, with their own sky ground. |
| [`banner.png`](../assets/banner.png) | Head of the README. |
| [`social.png`](../site/social.png) | Link previews. For GitHub, upload it under Settings, Social preview. |

The moons in the one-color files are holes, so the ground shows through.

## Colors

![The eight colors as flat fields with their hex values, each with the version of the mark that belongs on it.](../assets/brand/colors.png)

| Token | Hex | What it is |
| --- | --- | --- |
| `--sky` | `#7db0dc` | Sky at sunset, the main ground |
| `--sun` | `#fff6dc` | The disc, and text on dark grounds |
| `--dust` | `#d9a77f` | The ground and the sky by day |
| `--night` | `#12234f` | Sky at night |
| `--basalt` | `#14110f` | The moon, and text on light grounds |
| `--sky-deep` | `#3f78ad` | Sky higher up |
| `--dust-deep` | `#8a4f2c` | Ground in shade |
| `--night-low` | `#22407f` | Night sky near the horizon |

They are defined in [`site/tokens.css`](../site/tokens.css). Use them as flat fields with hard edges.

| Text | Ground and contrast |
| --- | --- |
| Basalt | sun 17.4, dust 8.8, sky 8.2 |
| Sun | basalt 17.4, night 14.1, night low 9.2, dust deep 6.0 |
| Night | sun 14.1, dust 7.1, sky 6.6 |
| Sky | basalt 8.2, night 6.6 |
| Dust | basalt 8.8, night 7.1, night low 4.6 |

Body text needs 4.5 to 1, which all of these reach. Sun on sky deep has 4.3 and basalt on sky deep
4.0: only for text from 24 px, or bold from 19 px. Sun on sky (2.1), sun on dust (2.0) and sky
against dust (1.1) are for large shapes that carry no information of their own.

## Type

[Geologica](https://github.com/monokromskriftforlag/geologisk) for everything, headings at weight 800
and set tight. [Martian Mono](https://github.com/evilmartians/mono) for code, paths and commands.
Both are under the SIL Open Font License 1.1. The subsets in `site/fonts/` contain Latin letters,
digits and common punctuation; the license texts are beside them. The wordmark is drawn, not set in
a typeface.

## Do not

- change the size of the moon against its disc, or draw it as a circle
- turn, mirror, stretch or outline the mark, or give it a shadow, glow or gradient
- set the name in a typeface where the wordmark belongs
- put the one-color basalt mark on night, or the one-color sun mark on sky or dust
- make it rust red
- combine the mark with those of Moonraker or Klipper: phobos is an independent project

## Redraw

```sh
python3 tools/site/mark.py             # SVG files and the wordmark of the website
python3 tools/site/mark.py --check     # exit 1 if one of them differs from the script
python3 tools/site/mark.py --pictures  # also the PNG files, needs Chromium
```

The script needs Python 3.12 or later and no packages. It reads the shape of the moon from
`site/moon/radius.bin`, which `tools/site/moon.py` makes from the elevation model. The layout of the
PNG files is in `assets/brand/pictures.html`; set `CHROMIUM` if the browser is not on the `PATH`.

## Credit for the moon

Shape and surface come from the Mars Express HRSC team (ESA, DLR, FU Berlin). The USGS publishes the
[elevation model](https://astrogeology.usgs.gov/search/map/phobos_mars_express_hrsc_dem_global_100m)
in the public domain and asks to cite the authors:

> Willner, K., Oberst, J., Hussmann, H., Giese, B., Hoffmann, H., Matz, K.-D., Roatsch, T., and
> Duxbury, T. (2010). Phobos control point network, rotation, and shape. Earth and Planetary Science
> Letters 294, 541-546. <https://doi.org/10.1016/j.epsl.2009.07.033>
