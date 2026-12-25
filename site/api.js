// The API browser: search, filters, keyboard, copy buttons. The list itself is in the page.

const $ = (selector) => document.querySelector(selector);
const q = $("#q");
const picks = { kind: $("#kind"), component: $("#component"), status: $("#status") };
const clients = [...document.querySelectorAll(".names button")];
const found = $("#found");
const empty = $(".empty");
const wide = matchMedia("(min-width: 62rem)");

/** Paths and method names are the same words with other separators. */
const plain = (text) => text.toLowerCase().replace(/[\s/.]+/g, ".");

const calls = [...document.querySelectorAll(".call")].map((el, place) => {
  const [name, other] = [...el.querySelectorAll("summary code")].map((code) => plain(code.textContent));
  const component = el.querySelector(".component").textContent;
  return {
    el,
    place,
    home: el.parentElement,
    summary: el.firstElementChild,
    names: [name, other ?? plain(el.dataset.method ?? name)],
    kind: el.parentElement.dataset.kind,
    component,
    status: el.dataset.status,
    by: el.dataset.by.split(" "),
    verb: el.querySelector(".verb")?.textContent.toLowerCase() ?? "",
    rest: plain(`${component} ${el.querySelector(".verdict").textContent} ${el.querySelector(".verdict + p")?.textContent ?? ""}`),
  };
});
const homes = new Set(calls.map((call) => call.home));
const total = calls.length;
const RANKED = 60;
let shown = calls;
let client = "";

/** The call that a fragment stands for. */
const named = (fragment) => calls.find(({ el }) => el.id === fragment || encodeURI(el.id) === fragment);

/** The method in a JSON-RPC message or a G-code macro. */
const METHOD = /(?:\bmethod\\?["']?\s*:|action_call_remote_method\()\s*\\?["']([^"'\\]+)/;

/** Words to look for. Takes everything the page offers to copy, and a pasted URL or request line. */
function words(text) {
  const linked = named(/api\.html\S*#(\S+)/.exec(text)?.[1]);
  if (linked) return [linked.names[1].replace(/^\./, "")];
  let line = METHOD.exec(text)?.[1] ?? text;
  if (/^\s*curl\s/.test(line)) {
    const verb = /\s(?:-X|--request)[\s=]*["']?(\w+)/.exec(line)?.[1] ?? "";
    const url = /["']?(\w+:\/\/[^\s"']+)/.exec(line)?.[1] ?? "";
    line = `${verb} ${url}`;
  }
  return line
    .replace(/\w+:\/\/[^/\s]+/, "")
    .replace(/[?#]\S*/, "")
    .replace(/["'`]/g, "")
    .split(/\s+/)
    .map((word) => plain(word).replace(/^\.+|\.+$/g, ""))
    .filter(Boolean);
}

/** Lower is better, Infinity is no match. */
function rank(call, sought) {
  let sum = 0;
  for (const word of sought) {
    const scores = call.names.map((name) => {
      const at = name.indexOf(word);
      if (at < 0) return Infinity;
      if (name.length - word.length <= 1) return 0;
      if (name.endsWith(`.${word}`)) return 1;
      return at === 0 || name[at - 1] === "." ? 2 : 3;
    });
    let best = Math.min(...scores);
    if (best === Infinity && call.verb.split(" ").includes(word)) best = 2;
    if (best === Infinity && call.rest.includes(word)) best = 9;
    sum += best;
  }
  // Among equals, the calls that more clients use come first. An exact name keeps the order of
  // the list, where GET comes before POST.
  return sum && sum - call.by.filter(Boolean).length / 10;
}

const passes = (call, skip) =>
  Object.entries(picks).every(([key, { value }]) => key === skip || !value || call[key] === value) &&
  (!client || call.by.includes(client));

function mark(sought) {
  if (!CSS.highlights) return;
  const ranges = [];
  for (const { summary } of sought.length ? shown : []) {
    for (const code of summary.parentElement.querySelectorAll("summary code, .verdict + p")) {
      const text = document.createTreeWalker(code, NodeFilter.SHOW_TEXT);
      const [nodes, starts] = [[], []];
      let whole = "";
      while (text.nextNode()) {
        nodes.push(text.currentNode);
        starts.push(whole.length);
        whole += text.currentNode.data;
      }
      const hay = whole.toLowerCase().replace(/[\s/]/g, ".");
      for (const word of sought) {
        const at = hay.indexOf(word);
        if (at < 0) continue;
        const spot = (offset) => {
          const i = starts.findLastIndex((start) => start <= offset);
          return [nodes[i], offset - starts[i]];
        };
        const range = new Range();
        range.setStart(...spot(at));
        const [node, offset] = spot(at + word.length - 1);
        range.setEnd(node, offset + 1);
        ranges.push(range);
      }
    }
  }
  CSS.highlights.set("found", new Highlight(...ranges));
}

const opened = () => calls.find((call) => call.el.open);

let saving;
/** Safari allows 100 address changes in 30 seconds, so wait for a pause. */
function save() {
  clearTimeout(saving);
  saving = setTimeout(() => {
    const state = new URLSearchParams();
    const text = q.value.trim();
    if (text) state.set("q", text);
    for (const [key, { value }] of Object.entries(picks)) if (value) state.set(key, value);
    if (client) state.set("client", client);
    const search = state.size ? `?${state}` : "";
    const call = opened();
    history.replaceState(null, "", `${location.pathname}${search}${call ? `#${encodeURI(call.el.id)}` : ""}`);
  }, 250);
}

function show() {
  const sought = words(q.value);
  const matching = calls.map((call) => [rank(call, sought), call]).filter(([score]) => score < Infinity);
  const passing = matching.filter(([, call]) => passes(call));
  // A short result is one list, best match first. A long one keeps its sections.
  const ranked = sought.length > 0 && passing.length <= RANKED;
  if (ranked) passing.sort(([a, x], [b, y]) => a - b || x.place - y.place);
  shown = passing.map(([, call]) => call);

  const visible = new Set(shown);
  for (const call of calls) call.el.hidden = !visible.has(call);
  for (const home of homes) {
    const own = calls.filter((call) => call.home === home);
    if (own.some((call) => !home.contains(call.el))) home.append(...own.map((call) => call.el));
    home.hidden = ranked || !own.some((call) => visible.has(call));
  }
  if (ranked) found.append(...shown.map((call) => call.el));
  found.hidden = !ranked;

  let last;
  for (const call of shown) {
    call.el.classList.toggle("first", ranked || call.component !== last);
    last = call.component;
  }

  const some = shown.length < total;
  $("#count").textContent = some ? `${shown.length} of ${total} calls` : `${total} calls`;
  empty.hidden = shown.length > 0;
  if (!shown.length) {
    const others = matching.length;
    empty.querySelector("p").textContent = others
      ? `With these filters, nothing matches “${q.value.trim()}”.`
      : `The list has every call that Moonraker or phobos registers. None of them matches “${q.value.trim()}”.`;
    empty.querySelector("button").textContent = others ? `Search without filters (${others})` : `Show all ${total} calls`;
  }
  mark(sought);
  return ranked;
}

/** Open one call, or none. */
function open(call) {
  for (const other of calls) if (other !== call) other.el.open = false;
  if (call) call.el.open = true;
}

function search() {
  const ranked = show();
  open(ranked && (wide.matches || shown.length === 1) ? shown[0] : null);
  scrollTo({ top: Math.min(scrollY, $(".ask").offsetTop) });
  save();
}

function clear() {
  for (const pick of Object.values(picks)) pick.value = "";
  press("");
}

function press(value) {
  client = value;
  for (const button of clients) button.setAttribute("aria-pressed", button.value === value);
}

/** Buttons are made when a call opens: they need this script, and there are hundreds. */
function equip(el) {
  if (el.querySelector(".take")) return;
  for (const dd of el.querySelectorAll(".copy dd")) {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "take";
    button.textContent = "Copy";
    button.setAttribute("aria-label", `Copy ${dd.previousElementSibling.textContent}`);
    button.addEventListener("click", async () => {
      const link = dd.querySelector("a");
      const page = location.href.replace(/[?#].*/, "");
      try {
        await navigator.clipboard.writeText(link ? page + link.hash : dd.querySelector("code").textContent);
        button.textContent = "Copied";
      } catch {
        getSelection().selectAllChildren(dd.querySelector("code"));
        button.textContent = "Selected";
      }
      setTimeout(() => (button.textContent = "Copy"), 1500);
    });
    dd.append(button);
  }
}

// The address stays in this browser. A shared link must not put a host into a shell command.
const address = $("#address");
const refused = $("#refused");
let printer = address.placeholder;

/** A printer's address with Moonraker's port, from whatever part of it was typed. */
function locate(text) {
  const [, scheme = "http", host, port] =
    /^(?:(https?):\/\/)?(\[[\da-f:]+\]|[a-z\d][\w.-]*)(?::(\d+))?(?:\/\S*)?$/i.exec(text.trim()) ?? [];
  // A browser reads a lone number as an address too: 192 is 0.0.0.192.
  if (!host || !/\D/.test(host)) return null;
  const secure = scheme.toLowerCase() === "https";
  const url = `${secure ? "https" : "http"}://${host}${port ? `:${port}` : secure ? "" : ":7125"}`;
  return URL.canParse(url) ? url : null;
}

function point(url) {
  for (const host of document.querySelectorAll(".copy code > span")) host.textContent = url;
}

/** Take the address, or say why not. */
function settle() {
  const text = address.value.trim();
  const url = text ? locate(text) : address.placeholder;
  if (url) printer = url;
  point(printer);
  address.setAttribute("aria-invalid", !url);
  refused.textContent = url ? "" : `This is not an address. curl still goes to ${printer}.`;
  if (url && text) localStorage.setItem("printer", text);
  else if (!text) localStorage.removeItem("printer");
}

/** Go to a call, but keep the filters in view if it is on the first screen. */
function visit({ summary }) {
  summary.focus({ preventScroll: true });
  if (summary.getBoundingClientRect().bottom + scrollY < innerHeight) scrollTo(0, 0);
  else summary.scrollIntoView();
}

function follow() {
  const call = named(location.hash.slice(1));
  if (!call) return open(null);
  if (call.el.hidden) {
    q.value = "";
    clear();
    show();
  }
  open(call);
  visit(call);
}

for (const call of calls) {
  const { el, summary } = call;
  // Browsers search the whole group each time a named one moves. The click does its job.
  el.removeAttribute("name");
  summary.addEventListener("click", (event) => {
    if (!el.open) open(null);
    // The search and the arrows open entries beside the list. Enter must not close them.
    else if (wide.matches) event.preventDefault();
  });
  el.addEventListener("toggle", () => {
    if (el.open) {
      equip(el);
      // Closing a call above moves this one up, under the search on a phone.
      if (summary.getBoundingClientRect().top < $(".ask").offsetHeight) summary.scrollIntoView();
    }
    save();
  });
}

q.addEventListener("input", search);
q.form.addEventListener("submit", (event) => {
  event.preventDefault();
  if (!shown.length) return;
  open(shown[0]);
  shown[0].summary.focus();
});
for (const pick of Object.values(picks)) pick.addEventListener("change", search);
for (const button of clients) {
  button.addEventListener("click", () => {
    press(button.value === client ? "" : button.value);
    search();
  });
}
empty.querySelector("button").addEventListener("click", () => {
  const others = calls.some((call) => rank(call, words(q.value)) < Infinity);
  if (!others) q.value = "";
  clear();
  search();
  q.focus();
});
address.form.addEventListener("submit", (event) => event.preventDefault());
let settling;
address.addEventListener("input", () => {
  // Every address starts out wrong, so complain only after a pause.
  const url = locate(address.value);
  if (url) point(url);
  clearTimeout(settling);
  settling = setTimeout(settle, 900);
});
address.addEventListener("change", settle);
addEventListener("popstate", () => {
  restore();
  show();
  follow();
});
addEventListener("hashchange", follow);

addEventListener("keydown", (event) => {
  if (event.ctrlKey || event.metaKey || event.altKey) return;
  const at = shown.findIndex((call) => call.summary === document.activeElement);
  const typing = event.target.matches("input, select");
  if (event.key === "/" && !typing) {
    event.preventDefault();
    q.focus();
    q.select();
  } else if (event.key === "Escape" && event.target === q) {
    q.value = "";
    search();
  } else if (event.key === "Escape" && !typing) {
    q.focus();
    q.select();
  } else if ((event.key === "ArrowDown" || event.key === "ArrowUp") && (at >= 0 || event.target === q)) {
    event.preventDefault();
    const from = at >= 0 ? at : shown.findIndex((call) => call.el.open);
    const down = event.key === "ArrowDown";
    const next = shown[down ? from + 1 : from - 1] ?? (down && at < 0 ? shown[from] : undefined);
    if (next) {
      next.summary.focus();
      if (wide.matches) open(next);
    } else if (event.key === "ArrowUp") q.focus();
  }
});

function restore() {
  const asked = new URLSearchParams(location.search);
  q.value = asked.get("q") ?? "";
  for (const [key, pick] of Object.entries(picks)) {
    const value = asked.get(key) ?? "";
    pick.value = [...pick.options].some((option) => option.value === value) ? value : "";
  }
  press(clients.some((button) => button.value === asked.get("client")) ? asked.get("client") : "");
}

restore();
address.value = localStorage.getItem("printer") ?? "";
settle();
if (location.search) show();
follow();
addEventListener("load", () => {
  requestAnimationFrame(() => {
    const call = opened();
    if (!call || ![document.body, call.summary].includes(document.activeElement)) return;
    // The browser has jumped to the address by now. Leave a visitor who scrolled on alone.
    const gap = call.summary.getBoundingClientRect().top - $(".ask").offsetHeight;
    if (Math.abs(gap) < 2) visit(call);
  });
});
