// A sky with an exact number of stars, and a dark body that hides an exact number of them.
//
// The stars behind the small outline, those between the outline and the disc, and those
// beside the disc are placed as three separate groups of the wanted size. The disc's area
// is its share of the sky, so the three groups are equally dense.
//
// This file is also the worker that does the painting, away from the scrolling page.

export const TOTAL = 110404;
export const DISC = 37536;
export const MOON = 4512;

const TURN = 2 * Math.PI;
const MAX_PIXELS = 9e6;
const TINTS = [[255, 246, 220], [255, 255, 255], [214, 230, 255], [176, 208, 255], [255, 214, 168]];

function random(seed) {
  let a = seed;
  return () => {
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/** Smooth noise from 0 to 1. */
function clouds(next) {
  const size = 64;
  const grid = Float32Array.from({ length: size * size }, next);
  const at = (x, y) => grid[(y & (size - 1)) * size + (x & (size - 1))];
  const layer = (x, y) => {
    const [i, j] = [Math.floor(x), Math.floor(y)];
    const [u, v] = [x - i, y - j].map((t) => t * t * (3 - 2 * t));
    const top = at(i, j) * (1 - u) + at(i + 1, j) * u;
    return top * (1 - v) + (at(i, j + 1) * (1 - u) + at(i + 1, j + 1) * u) * v;
  };
  return (x, y) => (layer(x, y) * 8 + layer(x * 2.1, y * 2.1) * 4 + layer(x * 4.3, y * 4.3) * 2 + layer(x * 8.9, y * 8.9)) / 15;
}

/** Distance from the outline's center to its edge by direction, for an area of pi. */
export function outlineReach(path, steps = 720) {
  const length = path.getTotalLength();
  const around = [];
  for (let i = 0; i < steps * 2; i++) {
    const p = path.getPointAtLength((length * i) / (steps * 2));
    around.push([(Math.atan2(p.y, p.x) / TURN + 1) % 1, Math.hypot(p.x, p.y)]);
  }
  around.sort((a, b) => a[0] - b[0]);
  const reach = new Float32Array(steps);
  let sum = 0;
  for (let i = 0, k = 0; i < steps; i++) {
    const turn = i / steps;
    while (k < around.length && around[k][0] < turn) k++;
    const [a, b] = [around.at(k - 1), around[k % around.length]];
    const gap = (b[0] - a[0] + 1) % 1 || 1;
    reach[i] = a[1] + ((b[1] - a[1]) * ((turn - a[0] + 1) % 1)) / gap;
    sum += reach[i] ** 2;
  }
  const scale = 1 / Math.sqrt(sum / steps);
  return reach.map((r) => r * scale);
}

/**
 * Paints a sky of `width` by `height` CSS pixels. `land` is ground that no star may stand
 * on: { top, right, slope }, its right edge leaning out by `slope` towards the bottom.
 * Returns the pixels, and for each star between disc and outline the moment (0 to 1) at
 * which a body that shrinks from one to the other uncovers it, in order.
 */
export function makeSky({ width, height, x, y, radius, reach, land, paper, density }) {
  const next = random(1877);
  const scale = Math.min(density, 3, Math.sqrt(MAX_PIXELS / (width * height)));
  const [w, h] = [Math.round(width * scale), Math.round(height * scale)];
  const data = new Uint8ClampedArray(w * h * 4);
  new Uint32Array(data.buffer).fill(((255 << 24) | (paper[2] << 16) | (paper[1] << 8) | paper[0]) >>> 0);

  const taken = new Uint8Array(w * h);
  const small = radius * Math.sqrt(MOON / DISC);
  const edge = (angle) => small * reach[Math.floor((angle / TURN + 1) * reach.length) % reach.length];
  const noise = clouds(next);
  const span = Math.hypot(width, height);
  const tilt = width > height ? -0.5 : -0.95;
  const [across, along] = [[-Math.sin(tilt), Math.cos(tilt)], [Math.cos(tilt), Math.sin(tilt)]];

  // The Milky Way: the number of stars per area stays even, the bright ones gather.
  function glow(px, py) {
    const u = ((px - x) * along[0] + (py - y) * along[1]) / span;
    const v = ((px - x) * across[0] + (py - y) * across[1]) / span;
    const wander = v + 0.09 * (noise(u * 5 + 9, 3) - 0.5);
    const core = Math.exp(-((u * 1.7) ** 2));
    const band = Math.exp(-((wander / (0.085 + 0.05 * core)) ** 2)) * (0.62 + 0.5 * core);
    const dust = Math.exp(-(((wander - 0.012) / 0.03) ** 2)) * noise(u * 13, v * 26 + 5);
    const patch = noise(px / 90 + 20, py / 90);
    return Math.max(0, band * (0.55 + 0.9 * patch) - 1.15 * dust * (0.4 + core)) + 0.16 * patch;
  }

  function blend(k, tint, amount) {
    for (let c = 0; c < 3; c++) data[k + c] += (tint[c] - data[k + c]) * amount;
  }

  function star(px, py) {
    const near = glow(px, py);
    // Ten times as many stars for every two magnitudes fainter, as in the real sky.
    const magnitude = 10.09 + 2 * Math.log10(1 - next()) - 2.1 * near;
    const pick = next();
    const tint = TINTS[pick < 0.4 ? 0 : pick < 0.62 ? 1 : pick < 0.8 ? 2 : pick < 0.92 ? 3 : 4];
    const [i, j] = [Math.min(w - 1, Math.floor(px * scale)), Math.min(h - 1, Math.floor(py * scale))];
    taken[j * w + i] = 1;
    // Light spread over an area: dim stars are one dim pixel, bright ones a small disc.
    const light = magnitude > 8 ? 0.8 * 10 ** (-0.36 * (magnitude - 8)) : 0.8 + 0.62 * (8 - magnitude) ** 1.75;
    const area = light * scale * scale;
    if (area < 1.6) {
      blend((j * w + i) * 4, tint, Math.min(1, Math.max(0.12, area)));
      return;
    }
    const r = Math.sqrt(area / Math.PI);
    const reachPx = Math.ceil(r + 0.5);
    for (let row = Math.max(0, j - reachPx); row <= Math.min(h - 1, j + reachPx); row++) {
      for (let col = Math.max(0, i - reachPx); col <= Math.min(w - 1, i + reachPx); col++) {
        const cover = r + 0.5 - Math.hypot(col - i, row - j);
        if (cover > 0) blend((row * w + col) * 4, tint, Math.min(1, cover));
      }
    }
  }

  const free = (px, py) => !taken[Math.min(h - 1, Math.floor(py * scale)) * w + Math.min(w - 1, Math.floor(px * scale))];
  const rim = 0.75;
  const grounded = (px, py) =>
    land !== null && py >= land.top && px <= land.right - (land.slope * (height - py)) / (height - land.top);

  for (let n = 0; n < TOTAL - DISC; ) {
    const [px, py] = [next() * width, next() * height];
    if (Math.hypot(px - x, py - y) < radius + rim || grounded(px, py) || !free(px, py)) continue;
    star(px, py);
    n++;
  }

  const openings = new Float32Array(DISC - MOON);
  for (let behind = 0, between = 0; behind < MOON || between < openings.length; ) {
    const [angle, away] = [(next() - 0.5) * TURN, (radius - rim) * Math.sqrt(next())];
    const [px, py] = [x + away * Math.cos(angle), y + away * Math.sin(angle)];
    const limb = edge(angle);
    if (Math.abs(away - limb) < rim || !free(px, py)) continue;
    if (away < limb) {
      if (behind === MOON) continue;
      behind++;
    } else {
      if (between === openings.length) continue;
      openings[between++] = (radius - away) / (radius - limb);
    }
    star(px, py);
  }
  return { data, w, h, openings: openings.sort() };
}

/** How many stars stand behind the body at one moment of its shrinking. */
export function hiddenAt(openings, moment) {
  let [low, high] = [0, openings.length];
  while (low < high) {
    const middle = (low + high) >> 1;
    if (openings[middle] < moment) low = middle + 1;
    else high = middle;
  }
  return MOON + openings.length - low;
}

if (typeof document === "undefined") {
  addEventListener("message", ({ data: { id, view } }) => {
    const sky = makeSky(view);
    postMessage({ id, sky }, [sky.data.buffer, sky.openings.buffer]);
  });
}
