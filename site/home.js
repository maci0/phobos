import { createMoon } from "./moon.js";
import { DISC, hiddenAt, makeSky, MOON, outlineReach, TOTAL } from "./stars.js";

const page = document.documentElement;
page.dataset.ready = "yes";
const find = (selector) => document.querySelector(selector);
const clamp = (value, low = 0, high = 1) => Math.min(high, Math.max(low, value));
const mix = (a, b, t) => a + (b - a) * t;
const smooth = (t) => t * t * (3 - 2 * t);
const step = (a, b, value) => smooth(clamp((value - a) / (b - a)));
const format = new Intl.NumberFormat("en-US").format;

const reduced = matchMedia("(prefers-reduced-motion: reduce)");
const flat = matchMedia(page.dataset.still);
const portrait = matchMedia("(max-aspect-ratio: 1/1)");
const outline = find("#moon");

/** Calls `work` once per frame while it returns true; `wake()` starts it again. */
function loop(work) {
  let queued = 0;
  const run = (now) => {
    queued = 0;
    if (work(now)) wake();
  };
  const wake = () => {
    if (queued === 0) queued = requestAnimationFrame(run);
  };
  return wake;
}

/* The pass: one moon from the first frame down to the ground. */

const REST = { yaw: -0.85, pitch: 0.12, roll: 0.1, light: [-0.75, 0.42, 0.45] };
const SUNLIGHT = { day: [1.5, 1.4, 1.25], relief: 1.5 };

async function startPass() {
  const hero = find(".hero");
  const sun = find(".hero .sun");
  const sunTag = find(".sun-tag");
  const moonTag = find(".moon-tag");
  const outlineInHero = find(".hero .rock");
  const track = find(".moon-track");
  const pin = find(".moon-pin");
  const slot = find(".slot");
  const picture = find(".slot-pic");
  const turner = find(".turn");
  const slider = find(".turn input");

  const box = document.createElement("div");
  box.className = "moon";
  const canvas = document.createElement("canvas");
  box.append(canvas);
  picture.append(box);

  // On a slow connection show the drawn moon, and leave out the entrance.
  const slow = setTimeout(() => page.classList.add("late"), 1800);
  let moon = null;
  try {
    moon = await createMoon(canvas);
  } catch (error) {
    console.error(error);
  }
  clearTimeout(slow);
  if (!moon) {
    box.remove();
    page.classList.remove("moving");
    return;
  }
  picture.querySelector(".rock").style.visibility = "hidden";
  turner.hidden = false;
  box.classList.add("free");

  const turned = { yaw: 0, pitch: 0, spin: 0 };
  let place;
  let entry = 0;
  let started = 0;
  let scroll = window.scrollY;
  let onScreen = true;

  function measure() {
    page.classList.toggle("moving", !flat.matches);
    // Text that needs more than one screen, as with wide spacing, must not be pinned.
    const moving = !flat.matches && hero.offsetHeight <= Math.ceil(Number.parseFloat(getComputedStyle(hero).minHeight));
    page.classList.toggle("moving", moving);
    (moving ? pin : picture).append(box);
    const middle = (element, from) => {
      const [a, b] = [element.getBoundingClientRect(), from.getBoundingClientRect()];
      return { x: a.left - b.left + a.width / 2, y: a.top - b.top + a.height / 2, r: a.width / 2 };
    };
    const [width, height] = [hero.clientWidth, window.innerHeight];
    const restRadius = middle(picture, slot).r / 1.3;
    const side = Math.ceil(restRadius * 2.6);
    box.style.setProperty("--moon-box", `${side}px`);
    place = { moving, side, restRadius };
    if (moving) {
      const upright = portrait.matches;
      const settled = middle(outlineInHero, hero);
      const disc = middle(sun, hero);
      const inSlot = middle(picture, slot);
      const pass = find(".pass").getBoundingClientRect();
      const ground = find(".ground").getBoundingClientRect().top - pass.top;
      const rest = upright ? { x: inSlot.x, y: height * 0.3 } : inSlot;
      rest.x = middle(picture, hero).x;
      Object.assign(place, {
        settled,
        disc,
        rest,
        radius: (settled.r * 2) / 2.601,
        out: upright ? { x: width * 0.7, y: height * 0.21 } : { x: width * 0.825, y: height * 0.29 },
        low: upright ? { x: disc.x - width * 0.1, y: disc.y + height * 0.42 } : { x: disc.x - width * 0.15, y: disc.y + height * 0.42 },
        from: pass.top + window.scrollY,
        across: ground - pin.clientHeight,
        height: pin.clientHeight,
      });
      place.docked = upright ? ground + inSlot.y - rest.y : ground;
      track.style.height = upright ? `${place.docked + place.height}px` : "";
      track.style.bottom = upright ? "auto" : "";
    } else {
      sun.style.transform = "";
      sunTag.style.opacity = "";
      moonTag.style.transform = "";
      moonTag.style.opacity = "";
      track.style.height = "";
    }
    wake();
  }

  function pose() {
    const { side } = place;
    if (!place.moving) {
      const yaw = REST.yaw + turned.yaw;
      return { x: side / 2, y: side / 2, left: 0, top: place.restRadius * -0.2, radius: place.restRadius, ...SUNLIGHT, ...REST, yaw, pitch: REST.pitch + turned.pitch };
    }
    const { settled, disc, out, low, rest, radius } = place;
    const across = clamp((scroll - place.from) / place.across);
    const down = smooth(clamp((scroll - place.from - place.across) / (place.docked - place.across) / 0.92));
    const late = (1 - entry) ** 3;

    const sunAt = { x: mix(disc.x, low.x, across), y: mix(disc.y, low.y, across ** 1.15) };
    let x = mix(settled.x, out.x, across);
    let y = mix(settled.y, out.y, across) - Math.sin(across * Math.PI) * radius * 0.2;
    x = mix(x, -radius * 1.4, late);
    y -= radius * 0.12 * late;
    x = mix(x, rest.x, down);
    y = mix(y, rest.y, down);

    // The sun is far behind the moon: only when they part does its light come round.
    const [dx, dy] = [sunAt.x - x, y - sunAt.y];
    const apart = Math.hypot(dx, dy) / (disc.r + radius);
    const toward = mix(-1, 0.5, step(0.5, 1.45, apart));
    const side2 = Math.sqrt(1 - toward ** 2) / Math.max(Math.hypot(dx, dy), 1);
    const light = [dx * side2, dy * side2, toward].map((v, i) => mix(v, REST.light[i], down));

    const wide = mix(radius, place.restRadius, down);
    return {
      x: side / 2,
      y: side / 2,
      left: x - side / 2,
      top: y - side / 2,
      radius: wide,
      ...SUNLIGHT,
      yaw: mix(-0.9 * late - 0.3 * across, REST.yaw, down) + turned.yaw * down,
      pitch: mix(0, REST.pitch, down) + turned.pitch * down,
      roll: mix(0.24 - 0.2 * late, REST.roll, down),
      light,
      sunAt,
      across,
      down,
      shift: [x - settled.x, y - settled.y],
    };
  }

  const wake = loop((now) => {
    if (!place) return false;
    let busy = false;
    if (place.moving) {
      const target = window.scrollY;
      scroll = Math.abs(target - scroll) < 0.4 ? target : mix(scroll, target, 0.22);
      busy = scroll !== target;
      if (entry < 1) {
        started ||= now;
        entry = clamp((now - started) / 2300);
        busy = true;
      }
    }
    if (turned.spin) {
      turned.yaw += turned.spin;
      turned.spin = Math.abs(turned.spin) < 0.0015 ? 0 : turned.spin * 0.94;
      busy ||= turned.spin !== 0;
      showTurn();
    }
    const view = pose();
    box.style.transform = `translate(${view.left}px, ${view.top}px)`;
    if (place.moving) {
      const { sunAt, across, down } = view;
      sun.style.transform = `translate(${sunAt.x - place.disc.x}px, ${sunAt.y - place.disc.y}px)`;
      sunTag.style.transform = sun.style.transform;
      sunTag.style.opacity = 1 - (portrait.matches ? clamp(across * 6) : step(0.28, 0.42, across));
      moonTag.style.opacity = down ? 1 - clamp(down * 9) : "";
      moonTag.style.transform = `translate(${view.shift[0]}px, ${view.shift[1]}px)`;
      page.classList.toggle("arrived", entry > 0.72);
      box.classList.toggle("free", down === 1);
    }
    if (onScreen) moon.draw(view);
    return busy && onScreen;
  });

  /* Turning it: drag, or the slider for the keyboard. */

  const toDegrees = (yaw) => ((((yaw * 180) / Math.PI + 180) % 360) + 360) % 360 - 180;

  function showTurn() {
    slider.value = Math.round(toDegrees(REST.yaw + turned.yaw));
    describeTurn();
  }

  function describeTurn() {
    const degrees = Number(slider.value);
    const side = degrees === 0 ? "the side that faces Mars" : `longitude ${Math.abs(degrees)}° ${degrees < 0 ? "west" : "east"}`;
    slider.setAttribute("aria-valuetext", side);
  }

  slider.addEventListener("input", () => {
    turned.spin = 0;
    turned.yaw = (Number(slider.value) * Math.PI) / 180 - REST.yaw;
    describeTurn();
    wake();
  });

  let grip = null;
  canvas.addEventListener("pointerdown", (event) => {
    if (event.button !== 0) return;
    grip = { x: event.clientX, y: event.clientY };
    turned.spin = 0;
    canvas.setPointerCapture(event.pointerId);
  });
  canvas.addEventListener("pointermove", (event) => {
    if (!grip) return;
    const [dx, dy] = [event.clientX - grip.x, event.clientY - grip.y];
    grip = { x: event.clientX, y: event.clientY };
    turned.yaw -= dx / place.restRadius;
    turned.pitch = clamp(turned.pitch + dy / place.restRadius, -1.4, 1.2);
    grip.spin = -dx / place.restRadius;
    showTurn();
    wake();
  });
  const release = () => {
    if (grip && !reduced.matches) turned.spin = clamp(grip.spin ?? 0, -0.12, 0.12);
    grip = null;
    wake();
  };
  canvas.addEventListener("pointerup", release);
  canvas.addEventListener("pointercancel", release);

  new IntersectionObserver((entries) => {
    onScreen = entries.at(-1).isIntersecting;
    wake();
  }).observe(find(".pass"));
  window.addEventListener("scroll", wake, { passive: true });
  new ResizeObserver(measure).observe(document.body);
  flat.addEventListener("change", measure);
  if (window.scrollY > 40 || page.classList.contains("late")) entry = 1;
  page.classList.remove("late");
  // The pinned sky counts as visible even where the ground covers it.
  for (const part of [hero, find(".top")]) {
    part.addEventListener("focusin", (event) => {
      if (place.moving && window.scrollY > place.across && event.target.matches(":focus-visible")) window.scrollTo(0, 0);
    });
  }
  measure();
  showTurn();
}

/* Night. */

function startNight() {
  const sky = find(".sky");
  const canvas = find(".stars");
  const mesa = find(".mesa");
  const body = find(".body");
  const [who, count] = find(".hidden-count").children;
  const label = find(".hidden-count");
  const back = find(".back");
  const status = find(".mesa [role=status]");
  const swap = find(".swap");
  const choices = [...document.querySelectorAll(".swap input")];
  const reach = outlineReach(outline);

  let shape;
  let openings = null;
  let worker = null;
  let asked = 0;
  let painted = "";
  let opening = 0;
  let goal = 0;
  let began = 0;
  let from = 0;
  let touched = false;

  function plan() {
    const [width, height] = [sky.clientWidth, sky.clientHeight];
    const upright = portrait.matches;
    const [left, top] = [mesa.offsetLeft, mesa.offsetTop];
    const slope = upright ? 0 : Number.parseFloat(getComputedStyle(mesa).getPropertyValue("--slope"));
    const right = left + mesa.offsetWidth;
    const open = upright ? top : height;
    const land = upright ? null : { top, right, slope };
    const landArea = upright ? 0 : (right - left - slope / 2) * (height - top);
    const radius = Math.sqrt(((width * open - landArea) * DISC) / TOTAL / Math.PI);
    const x = upright ? width / 2 : (right - slope + width) / 2;
    return { width, height: open, x, y: open / 2, radius, land };
  }

  function drawBody() {
    const { x, y, radius } = shape;
    const small = radius * Math.sqrt(MOON / DISC);
    let d = "";
    const steps = 240;
    for (let i = 0; i < steps; i++) {
      const angle = (i / steps) * 2 * Math.PI;
      const limb = mix(radius, small * reach[Math.floor((i / steps) * reach.length)], opening);
      d += `${i ? "L" : "M"}${(x + limb * Math.cos(angle)).toFixed(2)} ${(y + limb * Math.sin(angle)).toFixed(2)}`;
    }
    body.querySelector("path").setAttribute("d", `${d}Z`);
    label.style.setProperty("--body-x", `${x}px`);
    label.style.setProperty("--body-y", `${y}px`);
    label.style.setProperty("--body-r", `${mix(radius, small * 1.34, opening)}px`);
    who.textContent = opening < 0.5 ? "Moonraker" : "phobos";
    count.textContent = format(opening === 0 ? DISC : openings ? hiddenAt(openings, opening) : MOON);
  }

  function show({ data, w, h, openings: found }) {
    [canvas.width, canvas.height] = [w, h];
    canvas.getContext("2d", { alpha: false }).putImageData(new ImageData(data, w, h), 0, 0);
    openings = found;
  }

  function paint() {
    const next = plan();
    const key = [next.width, next.height, window.devicePixelRatio, Math.round(next.radius)].join();
    if (key === painted) return;
    painted = key;
    shape = next;
    canvas.style.height = `${next.height}px`;
    drawBody();
    const paper = getComputedStyle(sky).backgroundColor.match(/\d+/g).map(Number);
    const view = { ...shape, reach, paper, density: window.devicePixelRatio || 1 };
    const id = ++asked;
    if (!worker) {
      show(makeSky(view));
      return;
    }
    worker.onmessage = ({ data }) => data.id === asked && show(data.sky);
    worker.onerror = () => {
      worker = null;
      show(makeSky(view));
    };
    worker.postMessage({ id, view });
  }

  const wake = loop((now) => {
    began ||= now;
    const t = reduced.matches ? 1 : clamp((now - began) / 1700);
    opening = mix(from, goal, t < 0.5 ? 4 * t ** 3 : 1 - (2 - 2 * t) ** 3 / 2);
    drawBody();
    return t < 1;
  });

  function choose(name) {
    goal = name === "phobos" ? 1 : 0;
    from = opening;
    began = 0;
    back.textContent = goal ? `${format(DISC - MOON)} stars come back.` : "";
    wake();
  }

  for (const choice of choices) {
    choice.addEventListener("change", () => {
      choose(choice.value);
      status.textContent = goal
        ? `phobos hides ${format(MOON)} stars, ${format(DISC - MOON)} fewer than Moonraker.`
        : `Moonraker hides ${format(DISC)} stars.`;
    });
  }
  for (const kind of ["pointerdown", "focusin", "change"]) {
    swap.addEventListener(kind, () => {
      touched = true;
    });
  }

  // Paint shortly before the sky comes into view, and again when its size changes.
  const near = new IntersectionObserver(
    (entries) => {
      if (!entries.at(-1).isIntersecting) return;
      near.disconnect();
      try {
        worker = new Worker(new URL("./stars.js", import.meta.url), { type: "module" });
      } catch {
        worker = null;
      }
      let settle = 0;
      new ResizeObserver(() => {
        clearTimeout(settle);
        settle = setTimeout(paint, painted ? 160 : 0);
      }).observe(sky);
    },
    { rootMargin: "100% 0px" },
  );
  near.observe(sky);

  // Once, let the visitor see the stars come back. Nothing is announced for it.
  let wait = 0;
  const seen = new IntersectionObserver(
    (entries) => {
      clearTimeout(wait);
      if (touched || reduced.matches) return seen.disconnect();
      if (!entries.at(-1).isIntersecting) return;
      wait = setTimeout(() => {
        seen.disconnect();
        if (touched) return;
        choices[1].checked = true;
        choose("phobos");
      }, 2200);
    },
    { threshold: 0.7 },
  );
  seen.observe(sky);
}

/* Close: the four moons of the wordmark cross their letters as the page ends. */

function startClose() {
  const mark = find(".mark");
  const moons = [...mark.querySelectorAll(".moons use")];
  let at = -1;
  let lean = 0;
  const wake = loop(() => {
    const box = mark.getBoundingClientRect();
    const seen = clamp((window.innerHeight - box.top) / (box.height * 1.25));
    const goal = (seen - 1) * 150 + lean;
    at = Math.abs(goal - at) < 0.05 ? goal : mix(at, goal, 0.12);
    for (const moon of moons) moon.setAttribute("transform", `translate(${at.toFixed(2)} ${(-at * 0.41).toFixed(2)})`);
    return at !== goal && box.bottom > 0 && box.top < window.innerHeight;
  });
  if (reduced.matches) return;
  at = -150;
  window.addEventListener("scroll", wake, { passive: true });
  mark.addEventListener("pointermove", (event) => {
    const box = mark.getBoundingClientRect();
    lean = ((event.clientX - box.left) / box.width - 0.5) * 90;
    wake();
  });
  mark.addEventListener("pointerleave", () => {
    lean = 0;
    wake();
  });
  wake();
}

startNight();
startClose();
startPass();
