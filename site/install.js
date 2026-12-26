// The install guide: which guide is open, the printer's address, ticks, copying,
// the processor helper, and the moon that shows how far down the steps you are.

const STORE = "phobos-install";
const LAST_CONTACT = 118;
const FIRST_CONTACT = -90;

const page = document.querySelector("main");
const pick = document.querySelector(".pick");
const here = document.querySelector(".here");
const said = document.querySelector(".said");
const guides = [...document.querySelectorAll(".guide")];
const choices = [...document.querySelectorAll(".choices a")];
const plainTitle = document.title;

// Steps that a choice has taken off the page do not count. An open guide only.
const stepsOf = (guide) => [...guide.querySelectorAll(".step")].filter((step) => step.offsetParent);
const titleOf = (step) => step.querySelector("h4").lastChild.textContent.trim();

function say(text) {
  said.textContent = "";
  requestAnimationFrame(() => {
    said.textContent = text;
  });
}

// What this browser remembers: ticked steps of this version, the two switches and the
// printer's address.

function recall() {
  const fresh = { version: page.dataset.version, ticks: [], from: "", os: "", address: "" };
  try {
    const kept = JSON.parse(localStorage.getItem(STORE));
    if (!kept || typeof kept !== "object") return fresh;
    const { from, os } = kept;
    const address = typeof kept.address === "string" ? kept.address : "";
    const ticks = kept.version === fresh.version && Array.isArray(kept.ticks) ? kept.ticks : [];
    return { ...fresh, ticks, from, os, address };
  } catch {
    return fresh;
  }
}

const memory = recall();

function remember() {
  try {
    localStorage.setItem(STORE, JSON.stringify(memory));
  } catch {
    // Storage is off or full: the page works, it only forgets.
  }
}

// Choosing a printer. The URL's fragment names a guide or a step in one.

let open = null;

function show() {
  const guide = document.getElementById(location.hash.slice(1))?.closest(".guide") ?? null;
  if (guide === open) return;
  open = guide;
  for (const other of guides) other.toggleAttribute("data-open", other === guide);
  for (const link of choices) {
    if (guide && link.hash === `#${guide.id}`) link.setAttribute("aria-current", "true");
    else link.removeAttribute("aria-current");
  }
  for (const printer of document.querySelectorAll(".printer")) {
    printer.toggleAttribute("data-on", Boolean(guide) && printer.dataset.for.split(" ").includes(guide.id));
  }
  if (!guide) {
    delete pick.dataset.chosen;
    here.hidden = true;
    document.title = plainTitle;
    return;
  }
  pick.dataset.chosen = guide.id;
  document.title = `${guide.querySelector("h2").textContent}: install phobos`;
  setStart(guide);
  openPanel(guide);
}

/** The button leads to the first step without a tick, and at the start to the introduction with its warnings. */
function setStart(guide) {
  const steps = stepsOf(guide);
  const next = guide.dataset.build === "" ? steps[0] : steps.find((step) => !memory.ticks.includes(step.id));
  const start = document.querySelector(".start");
  const number = steps.indexOf(next) + 1;
  start.href = `#${(number > 1 ? next : guide).id}`;
  start.textContent = number > 1 ? `Go on with step ${number}` : next ? "Start the guide" : "All steps are done";
}

for (const link of guides.flatMap((guide) => [...document.querySelectorAll(`a[href="#${guide.id}"]:not(.start)`)])) {
  link.addEventListener("click", (event) => {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    if (location.hash !== link.hash) history.pushState(null, "", link.hash);
    show();
    document.querySelector(".bench").scrollIntoView({ block: "nearest" });
    say(`${open.querySelector("h2").textContent}: ${marks.length === 1 ? "1 step" : `${marks.length} steps`}, below.`);
  });
}
window.addEventListener("popstate", show);

// Where you are

let marks = [];

function listSteps(guide) {
  const list = here.querySelector("ol");
  marks = stepsOf(guide).map((step) => {
    const item = document.createElement("li");
    const link = document.createElement("a");
    link.href = `#${step.id}`;
    link.textContent = titleOf(step);
    item.append(link);
    return { step, item, link };
  });
  list.replaceChildren(...marks.map((mark) => mark.item));
  here.querySelector(".at span").textContent = `of ${marks.length}`;
  showTicks();
  follow();
}

function openPanel(guide) {
  guide.querySelector(".work").prepend(here);
  here.hidden = false;
  fold(false);
  listSteps(guide);
}

const more = here.querySelector(".more");

function fold(out) {
  more.setAttribute("aria-expanded", String(out));
  more.textContent = out ? "Close" : "Steps";
}

more.addEventListener("click", () => fold(more.getAttribute("aria-expanded") !== "true"));
here.querySelector("ol").addEventListener("click", () => fold(false));
here.addEventListener("keydown", (event) => {
  if (event.key !== "Escape" || more.getAttribute("aria-expanded") !== "true") return;
  fold(false);
  more.focus();
});
// Unfolded, it would lie over the control that has the focus next.
here.addEventListener("focusout", (event) => {
  if (event.relatedTarget && !here.contains(event.relatedTarget)) fold(false);
});

let current = null;

function follow() {
  if (!open || marks.length === 0) return;
  const line = innerHeight * 0.4;
  const first = marks[0].step.getBoundingClientRect().top;
  const last = marks.at(-1).step.getBoundingClientRect().bottom;
  const way = Math.min(Math.max((line - first) / (last - first), 0), 1);
  here.style.setProperty("--at", `${FIRST_CONTACT + way * (LAST_CONTACT - FIRST_CONTACT)}px`);
  const mark = marks.findLast(({ step }) => step.getBoundingClientRect().top <= line) ?? marks[0];
  if (mark === current) return;
  current?.link.removeAttribute("aria-current");
  current = mark;
  mark.link.setAttribute("aria-current", "step");
  here.querySelector(".at b").textContent = marks.indexOf(mark) + 1;
  here.querySelector(".now").textContent = titleOf(mark.step);
}

let waiting = false;

function soon() {
  if (waiting) return;
  waiting = true;
  requestAnimationFrame(() => {
    waiting = false;
    follow();
  });
}

window.addEventListener("scroll", soon, { passive: true });
window.addEventListener("resize", soon, { passive: true });

// Ticks

function showTicks() {
  for (const { step, item, link } of marks) {
    const done = memory.ticks.includes(step.id);
    item.classList.toggle("ticked", done);
    if (done) link.setAttribute("aria-label", `${titleOf(step)}, done`);
    else link.removeAttribute("aria-label");
  }
}

for (const box of document.querySelectorAll(".done input")) {
  const { id } = box.closest(".step");
  box.autocomplete = "off";
  box.checked = memory.ticks.includes(id);
  box.addEventListener("change", () => {
    memory.ticks = memory.ticks.filter((tick) => tick !== id);
    if (box.checked) memory.ticks.push(id);
    remember();
    showTicks();
    setStart(open);
  });
}

// Switches

function setSwitch(kind, value) {
  for (const radio of document.querySelectorAll(`.switch input[name^="${kind}"]`)) {
    radio.autocomplete = "off";
    radio.checked = radio.value === value;
  }
}

if (["moonraker", "phobos"].includes(memory.from)) setSwitch("from", memory.from);
if (["linux", "macos"].includes(memory.os)) setSwitch("os", memory.os);
else if (navigator.platform.startsWith("Mac")) setSwitch("os", "macos");

for (const radio of document.querySelectorAll(".switch input")) {
  radio.addEventListener("change", () => {
    const kind = radio.name.split("-")[0];
    memory[kind] = radio.value;
    setSwitch(kind, radio.value);
    remember();
    soon();
  });
}

// The printer's address. It is written into the shown commands as text, and kept in this browser.

const field = document.querySelector("#address");
const complaint = document.querySelector("#address-error");
const IPV4 = /^(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?:\.(?!$)|$)){4}$/;
const NAME = /^(?=.{1,253}$)(?:[a-z\d](?:[a-z\d-]{0,61}[a-z\d])?(?:\.(?!$)|$))+$/i;
const NUMBER_LAST = /(?:^|\.)\d+$/;

/** The address in what was typed or pasted, or null. */
function readAddress(typed) {
  const bare = typed
    .trim()
    .replace(/^https?:\/\//i, "")
    .replace(/^(?:ssh )?root@/, "")
    .replace(/\/.*$/, "")
    .replace(/:\d+$/, "");
  if (IPV4.test(bare)) return bare;
  return NAME.test(bare) && !NUMBER_LAST.test(bare) ? bare : null;
}

let address = field.defaultValue;

function useAddress() {
  const read = readAddress(field.value);
  if (!read) return false;
  if (read !== address) {
    address = read;
    memory.address = read;
    remember();
  }
  for (const place of document.querySelectorAll(".host")) place.textContent = read;
  field.removeAttribute("aria-invalid");
  complaint.textContent = "";
  return true;
}

function judgeAddress() {
  if (useAddress()) {
    field.value = address;
    return;
  }
  field.setAttribute("aria-invalid", "true");
  complaint.textContent = `This is not an IPv4 address or a host name. The commands still use ${address}.`;
}

field.addEventListener("input", useAddress);
field.addEventListener("change", judgeAddress);
field.form.addEventListener("submit", (event) => {
  event.preventDefault();
  judgeAddress();
});
if (readAddress(memory.address)) field.value = memory.address;
useAddress();

// Copying

/** Which commands a Copy button is for: the heading above them and where they run. */
function nameOf(figure) {
  const part = figure.closest(".step, .quick, .login, .columns > div");
  const when = figure.closest("[data-when]")?.dataset.when;
  const headings = [...part.querySelectorAll("h4, .quick h3")];
  const heading = headings.find((other) => other.dataset.when === when) ?? headings[0];
  const title = heading?.lastChild.textContent.trim() ?? "Log in";
  const place = figure.querySelector("figcaption").textContent;
  const alike = [...part.querySelectorAll(".run")].filter(
    (other) => other.closest("[data-when]")?.dataset.when === when && other.querySelector("figcaption").textContent === place,
  );
  return `${title}, ${place}${alike.length > 1 ? `, ${alike.indexOf(figure) + 1} of ${alike.length}` : ""}`;
}

for (const text of document.querySelectorAll(".run pre")) {
  const button = document.createElement("button");
  button.type = "button";
  button.className = "copy";
  button.textContent = "Copy";
  button.setAttribute("aria-label", `Copy: ${nameOf(text.parentElement)}`);
  let timer = 0;
  button.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(text.textContent);
      button.textContent = "Copied";
      say("Copied");
    } catch {
      getSelection().selectAllChildren(text);
      button.textContent = "Selected";
      say("The browser did not allow copying. The text is selected.");
    }
    button.toggleAttribute("data-copied", true);
    clearTimeout(timer);
    timer = setTimeout(() => {
      button.textContent = "Copy";
      button.removeAttribute("data-copied");
    }, 2000);
  });
  text.before(button);
  // Safari does not let the keyboard scroll a block without this.
  text.tabIndex = 0;
}

// Which build fits a processor. docs/BUILDS.md has the requirements.

const words = (text, label) =>
  [...text.matchAll(new RegExp(`^${label}\\s*:(.*)$`, "gim"))].map((match) => match[1].trim().toLowerCase().split(/\s+/));

const SLOW = "Klipper’s own FAQ advises against hosts of this class, because they can stall a print.";

function chooseArm32(text, machine) {
  const [features] = words(text, "Features");
  if (!features) {
    return {
      build: "armv7-soft",
      why: `uname says ${machine}, but the answer of /proc/cpuinfo is missing. This file needs no floating-point unit, so it is the careful choice. Paste both answers to see whether another one fits better.`,
    };
  }
  const has = (...names) => names.every((name) => features.includes(name));
  const parts = words(text, "CPU part").flat();
  if (parts.length > 0 && parts.every((part) => part === "0xc07") && has("neon", "vfpv4")) {
    return {
      build: "cortex-a7-hardfp",
      why: `uname says ${machine}, and part 0xc07 is a Cortex-A7. It has the NEON and VFPv4 units that this file needs.`,
    };
  }
  if (has("vfpv3") || has("vfpv3d16") || has("vfpv4")) {
    return {
      build: "armv7-hardfp",
      why: `uname says ${machine}, and the processor lists a VFPv3 or VFPv4 floating-point unit. That is all this file needs.`,
    };
  }
  return {
    build: "armv7-soft",
    why: `uname says ${machine}, and the processor lists no VFPv3 floating-point unit. This file works without one.`,
  };
}

function chooseBuild(text) {
  const machine = text.match(
    /\b(?:x86_64|amd64|aarch64(?:_be)?|arm64|armv\d+\w*|i[3-6]86|riscv\d+|mips\w*|ppc\w*|loongarch\w*|s390x?)\b/,
  )?.[0];
  if (!machine) return { why: "The answer of uname -m is missing. It is one word, for example aarch64. Paste both answers." };
  if (machine === "arm64" || machine === "amd64") {
    return { why: `Linux never answers ${machine}, but a Mac or BSD does. Ask the machine that runs Klipper, not your computer.` };
  }
  if (machine === "x86_64") return { build: "x86_64", why: "uname says x86_64. This file fits any such processor." };
  const [features] = words(text, "Features");
  if (machine === "aarch64") {
    if (features && !(features.includes("fp") && features.includes("asimd"))) {
      return { why: "This 64-bit ARM processor lists no floating point or no Advanced SIMD. No build fits it." };
    }
    return { build: "aarch64", why: "uname says aarch64, so the kernel is 64-bit ARM. A 32-bit system on top of it does not matter." };
  }
  if (/^armv(?:7|8)l$/.test(machine)) return chooseArm32(text, machine);
  if (machine === "armv6l") {
    if (features && !features.includes("vfp")) return { why: "This ARMv6 processor lists no floating-point unit. No build fits it." };
    return { build: "armv6-hardfp", why: `uname says armv6l. This file needs the VFPv2 unit. ${SLOW}` };
  }
  if (machine.startsWith("mips")) {
    return { why: "The only MIPS build is the one for the FlashForge AD5X. Choose AD5X with Z-Mod at the top of the page if you have one." };
  }
  return { why: `uname says ${machine}. None of the eight builds fits it.` };
}

const other = document.querySelector("#other");
const cpu = document.querySelector("#cpu");
const board = document.querySelector("#board");
const answer = document.querySelector(".answer");
const unasked = answer.querySelector(".why").textContent;
const DEFAULT_BUILD = other.dataset.build;

function useBuild({ build = "", why }) {
  other.dataset.build = build;
  answer.querySelector(".why").textContent = why;
  if (build) {
    const name = other.querySelector(`tr[data-build="${build}"] code`).textContent;
    answer.querySelector(".found").textContent = name;
    for (const place of other.querySelectorAll(".run .file")) place.textContent = name;
  }
  listSteps(other);
  setStart(other);
}

cpu.autocomplete = "off";
cpu.addEventListener("input", () => {
  board.selectedIndex = 0;
  const text = cpu.value.trim();
  useBuild(text ? chooseBuild(text) : { build: DEFAULT_BUILD, why: unasked });
});

board.addEventListener("change", () => {
  cpu.value = "";
  const { value, text } = board.selectedOptions[0];
  if (!value) {
    useBuild({ build: DEFAULT_BUILD, why: unasked });
    return;
  }
  const slow = value === "armv6-hardfp" || text.startsWith("Early") ? ` ${SLOW}` : "";
  const machine = other.querySelector(`tr[data-build="${value}"] td code`).textContent;
  useBuild({
    build: value,
    why: `The file for ${text}. It fits if uname -m answers ${machine} there. If not, paste both answers and this page finds the right one.${slow}`,
  });
});

document.documentElement.classList.add("ready");
show();
