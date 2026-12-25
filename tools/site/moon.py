"""Build the moon that the website draws, from public elevation and image data.

Inputs (USGS Astrogeology, public domain; Mars Express HRSC team, ESA/DLR/FU Berlin):
  https://planetarymaps.usgs.gov/mosaic/Phobos_ME_HRSC_DEM_Global_2ppd.tif
  https://planetarymaps.usgs.gov/mosaic/Phobos_ME_SRC_Mosaic_Global_16ppd.tif

Outputs:
  radius.bin    GRID_H x GRID_W little-endian uint16: metres above RADIUS_FLOOR,
                rows north to south, columns west to east from longitude -180
  surface.webp  one gray image, three 1024x512 maps stacked: eastward slope,
                northward slope (128 = level, 1 step = 1/84), brightness

Arguments: DEM.tif MOSAIC.tif OUTPUT_DIR. docs/SITE.md has the full command.
"""

from __future__ import annotations

import sys
from pathlib import Path

import numpy as np
import tifffile
from PIL import Image
from scipy import ndimage

MEAN_RADIUS = 11100.0
RADIUS_FLOOR = 8000.0
GRID_W, GRID_H = 129, 65
MAP_W, MAP_H = 1024, 512
SLOPE_SCALE = 84.0


DEM_PIXEL = 100.0
DEM_WEST, DEM_NORTH = -34900.0, 17435.84
# The outermost columns of the DEM are up to 250 m off their neighbours. The columns
# next to them meet across longitude 180, so the gap is read from those.
DEM_EDGE = slice(2, -3)


def periodic(dem: np.ndarray) -> np.ndarray:
    """Put the DEM on columns that divide the full circle, so that it can wrap."""
    width = dem.shape[1]
    lon = np.rad2deg((DEM_WEST + (np.arange(width) + 0.5) * DEM_PIXEL) / MEAN_RADIUS)
    even = -180 + np.arange(width) * 360 / width
    lines = [np.interp(even, lon[DEM_EDGE], row[DEM_EDGE], period=360) for row in dem]
    return np.array(lines)


def sample(dem: np.ndarray, lat: np.ndarray, lon: np.ndarray) -> np.ndarray:
    """Read the output of periodic() at degrees."""
    rows = (DEM_NORTH - np.deg2rad(lat) * MEAN_RADIUS) / DEM_PIXEL - 0.5
    margin = 8
    cols = (lon + 180) * dem.shape[1] / 360 + margin
    wrapped = np.pad(dem, ((0, 0), (margin, margin)), mode="wrap")
    return ndimage.map_coordinates(wrapped, [rows, cols], order=3, mode="nearest")


def blur(values: np.ndarray, sigma: float) -> np.ndarray:
    return ndimage.gaussian_filter(values, sigma, mode=("nearest", "wrap"))


def main() -> None:
    dem_path, mosaic_path, out = sys.argv[1], sys.argv[2], Path(sys.argv[3])
    out.mkdir(parents=True, exist_ok=True)
    radius = blur(MEAN_RADIUS + periodic(tifffile.imread(dem_path).astype(float)), 0.8)

    lat, lon = np.meshgrid(
        np.linspace(90, -90, GRID_H), np.linspace(-180, 180, GRID_W), indexing="ij"
    )
    grid = sample(radius, lat, lon)
    grid[0], grid[-1] = grid[0].mean(), grid[-1].mean()
    grid[:, -1] = grid[:, 0]
    packed = np.clip(np.rint(grid - RADIUS_FLOOR), 0, 65535).astype("<u2")
    (out / "radius.bin").write_bytes(packed.tobytes())

    lat, lon = np.meshgrid(
        90 - (np.arange(MAP_H) + 0.5) * 180 / MAP_H,
        -180 + (np.arange(MAP_W) + 0.5) * 360 / MAP_W,
        indexing="ij",
    )
    fine = sample(radius, lat, lon)
    fine = ndimage.gaussian_filter(fine, (1.6, 1.0), mode=("nearest", "wrap"))
    step = np.deg2rad(360 / MAP_W)
    east = (np.roll(fine, -1, 1) - np.roll(fine, 1, 1)) / (2 * step)
    east /= fine * np.maximum(np.cos(np.deg2rad(lat)), 0.05)
    north = -np.gradient(fine, step, axis=0) / fine
    # Longitude lines meet at the poles, so eastward slopes there are noise.
    east *= np.clip((86 - np.abs(lat)) / 10, 0, 1)

    mosaic = tifffile.imread(mosaic_path)

    def shrink(image: np.ndarray) -> np.ndarray:
        size = (MAP_W, MAP_H)
        small = Image.fromarray(image).resize(size, Image.Resampling.BOX)
        return np.asarray(small, dtype=float)

    # Zero means no image. Weigh those pixels out, or their edges show as lines.
    known = shrink((mosaic > 0).astype("u1") * 255) / 255
    photo = shrink(mosaic) / np.maximum(known, 1e-3)
    known = np.where(known > 0.5, known, 0.0)

    def mean(values: np.ndarray, sigma: float) -> np.ndarray:
        # The photos that meet at longitude 180 differ in exposure: do not mix them.
        weight = ndimage.gaussian_filter(known, sigma, mode="nearest")
        total = ndimage.gaussian_filter(values * known, sigma, mode="nearest")
        return total / np.maximum(weight, 1e-3)

    # Keep the photo's texture, not its shading: the page lights the moon itself.
    detail = photo - mean(photo, 24)
    texture = known * detail / (np.sqrt(mean(detail**2, 40)) + 6)
    # Let the two sides meet halfway. The photo ends a few columns short of the seam.
    last = MAP_W - 5
    left = texture[:, :3].mean(1)[:, None]
    right = texture[:, last - 2 : last + 1].mean(1)[:, None]
    texture[:, last + 1 :] = right
    column = np.arange(MAP_W)
    texture += (right - left) / 2 * np.clip(1 - column / 24, 0, 1)
    texture += (left - right) / 2 * np.clip(1 - (last - column) / 24, 0, 1)
    texture += texture - blur(texture, 1.4)
    hollow = blur(fine, 14) - fine
    bright = 150 + 26 * np.clip(texture, -2.6, 2.6)
    bright -= 34 * np.clip(hollow / 220, -0.6, 1.6)

    layers = [128 + SLOPE_SCALE * np.clip(east, -1.5, 1.5)]
    layers += [128 + SLOPE_SCALE * np.clip(north, -1.5, 1.5), bright]
    atlas = np.clip(np.rint(np.vstack(layers)), 0, 255).astype("u1")
    Image.fromarray(atlas).convert("RGB").save(
        out / "surface.webp", quality=76, method=6
    )


if __name__ == "__main__":
    main()
