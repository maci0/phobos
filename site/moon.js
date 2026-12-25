// Phobos, drawn from its measured shape. See tools/site/moon.py for the data.
//
// const moon = await createMoon(canvas);
// moon.draw({ x, y, radius, yaw, pitch, roll, light, glow });
//
// Lengths are CSS pixels from the canvas's top left. `radius` is that of a disc with
// the same area as the outline, so areas on the page stay true however the moon turns.

const GRID_W = 129;
const GRID_H = 65;
const RADIUS_FLOOR = 8000;
const MEAN_RADIUS = 11100;

const VERTEX = `#version 300 es
in vec3 at;
in vec2 uv;
uniform mat3 turn;
uniform vec4 place;
out vec2 map;
out vec3 ball;
void main() {
  map = uv;
  ball = at;
  vec3 p = turn * at;
  gl_Position = vec4(place.xy + p.xy * place.zw, -p.z * 0.4, 1.0);
}`;

const FRAGMENT = `#version 300 es
precision highp float;
in vec2 map;
in vec3 ball;
uniform sampler2D atlas;
uniform mat3 turn;
uniform vec3 light;
uniform vec3 night;
uniform vec3 day;
uniform float relief;
out vec4 color;
float layer(float row) {
  float v = clamp(map.y, 0.002, 0.998);
  return texture(atlas, vec2(map.x, (row + v) / 3.0)).r;
}
void main() {
  vec3 up = normalize(ball);
  float flat_ = max(length(up.xy), 1e-3);
  vec3 east = vec3(-up.y, up.x, 0.0) / flat_;
  vec3 north = cross(up, east);
  vec2 slope = (vec2(layer(0.0), layer(1.0)) * 255.0 - 128.0) / 84.0 * relief;
  vec3 n = normalize(turn * normalize(up - slope.x * east - slope.y * north));
  vec3 smooth_ = normalize(turn * up);
  float sun = max(dot(n, light), 0.0);
  float eye = max(n.z, 0.0);
  // Lommel-Seeliger: dark, dusty bodies stay bright towards the edge.
  float seen = sun / (sun + eye + 0.08) * 0.72 + sun * 0.34;
  seen *= smoothstep(-0.12, 0.16, dot(smooth_, light));
  float tone = layer(2.0);
  tone = pow(tone / 0.59, 1.7);
  vec3 lit = 1.0 - exp(-1.5 * seen * tone * day);
  color = vec4(night * (0.75 + 0.5 * tone * eye) + lit * 0.9, 1.0);
}`;

function compile(gl, type, source) {
  const shader = gl.createShader(type);
  gl.shaderSource(shader, source);
  gl.compileShader(shader);
  if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) {
    throw new Error(gl.getShaderInfoLog(shader) || "shader did not compile");
  }
  return shader;
}

function buildMesh(heights) {
  const points = new Float32Array(GRID_W * GRID_H * 5);
  const triangles = new Uint16Array((GRID_W - 1) * (GRID_H - 1) * 6);
  for (let row = 0, k = 0; row < GRID_H; row++) {
    const v = row / (GRID_H - 1);
    const lat = Math.PI * (0.5 - v);
    for (let col = 0; col < GRID_W; col++, k += 5) {
      const u = col / (GRID_W - 1);
      const lon = Math.PI * (2 * u - 1);
      const r = (heights[row * GRID_W + col] + RADIUS_FLOOR) / MEAN_RADIUS;
      points[k] = r * Math.cos(lat) * Math.cos(lon);
      points[k + 1] = r * Math.cos(lat) * Math.sin(lon);
      points[k + 2] = r * Math.sin(lat);
      points[k + 3] = u;
      points[k + 4] = v;
    }
  }
  for (let row = 0, k = 0; row < GRID_H - 1; row++) {
    for (let col = 0; col < GRID_W - 1; col++) {
      const a = row * GRID_W + col;
      triangles.set([a, a + GRID_W, a + 1, a + 1, a + GRID_W, a + GRID_W + 1], k);
      k += 6;
    }
  }
  return { points, triangles };
}

/** Column-major rotation from the moon's axes to the screen. All zero is the view from Mars. */
export function turnMatrix(yaw = 0, pitch = 0, roll = 0) {
  const [cy, sy, cp, sp, cr, sr] = [yaw, pitch, roll].flatMap((a) => [Math.cos(a), Math.sin(a)]);
  // x points at Mars, y east, z north. The screen has x right, y up, z to the reader.
  const right = [-sy, cy, 0];
  const front = [cy * cp, sy * cp, sp];
  const top = [-cy * sp, -sy * sp, cp];
  const m = new Float32Array(9);
  for (let i = 0; i < 3; i++) {
    m[i * 3] = right[i] * cr - top[i] * sr;
    m[i * 3 + 1] = right[i] * sr + top[i] * cr;
    m[i * 3 + 2] = front[i];
  }
  return m;
}

const BINS = 128;
const reach = new Float32Array(BINS);

/** Radius of the disc with the same area as the outline, in mesh units. */
function outlineRadius(points, m) {
  reach.fill(0);
  for (let k = 0; k < points.length; k += 5) {
    const x = m[0] * points[k] + m[3] * points[k + 1] + m[6] * points[k + 2];
    const y = m[1] * points[k] + m[4] * points[k + 1] + m[7] * points[k + 2];
    const bin = Math.floor((Math.atan2(y, x) / (2 * Math.PI) + 1) * BINS) % BINS;
    reach[bin] = Math.max(reach[bin], x * x + y * y);
  }
  let sum = 0;
  for (const squared of reach) sum += squared;
  return Math.sqrt(sum / BINS);
}

/** Resolves to null where WebGL 2 is missing: keep the drawn outline then. */
export async function createMoon(canvas, base = new URL("./moon/", import.meta.url)) {
  const gl = canvas.getContext("webgl2", { alpha: true, antialias: true, premultipliedAlpha: true });
  if (!gl) return null;
  const [heights, image] = await Promise.all([
    fetch(new URL("radius.bin", base))
      .then((r) => (r.ok ? r.arrayBuffer() : Promise.reject(new Error(`radius.bin: ${r.status}`))))
      .then((bytes) => new Uint16Array(bytes)),
    new Promise((resolve, reject) => {
      const img = new Image();
      img.onload = () => resolve(img);
      img.onerror = () => reject(new Error("surface.webp did not load"));
      img.src = new URL("surface.webp", base).href;
    }),
  ]);

  const { points, triangles } = buildMesh(heights);
  let program;
  let at;

  function setup() {
    program = gl.createProgram();
    gl.attachShader(program, compile(gl, gl.VERTEX_SHADER, VERTEX));
    gl.attachShader(program, compile(gl, gl.FRAGMENT_SHADER, FRAGMENT));
    gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(program));
    gl.useProgram(program);
    at = Object.fromEntries(
      ["turn", "place", "light", "night", "day", "relief"].map((n) => [n, gl.getUniformLocation(program, n)]),
    );
    gl.bindVertexArray(gl.createVertexArray());
    gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
    gl.bufferData(gl.ARRAY_BUFFER, points, gl.STATIC_DRAW);
    for (const [name, size, offset] of [["at", 3, 0], ["uv", 2, 12]]) {
      const slot = gl.getAttribLocation(program, name);
      gl.enableVertexAttribArray(slot);
      gl.vertexAttribPointer(slot, size, gl.FLOAT, false, 20, offset);
    }
    gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, gl.createBuffer());
    gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, triangles, gl.STATIC_DRAW);
    gl.bindTexture(gl.TEXTURE_2D, gl.createTexture());
    gl.pixelStorei(gl.UNPACK_COLORSPACE_CONVERSION_WEBGL, gl.NONE);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.R8, gl.RED, gl.UNSIGNED_BYTE, image);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.enable(gl.DEPTH_TEST);
    gl.enable(gl.CULL_FACE);
    gl.clearColor(0, 0, 0, 0);
  }
  setup();

  let last = null;
  canvas.addEventListener("webglcontextlost", (event) => event.preventDefault());
  canvas.addEventListener("webglcontextrestored", () => {
    setup();
    if (last) draw(last);
  });

  function draw(view) {
    last = view;
    const { x, y, radius, yaw = 0, pitch = 0, roll = 0, light = [0, 0, 1], relief = 1 } = view;
    const { night = [0.05, 0.045, 0.05], day = [1, 0.95, 0.87] } = view;
    const width = canvas.clientWidth;
    const height = canvas.clientHeight;
    const scale = Math.min(window.devicePixelRatio || 1, 2);
    const [w, h] = [Math.round(width * scale), Math.round(height * scale)];
    if (canvas.width !== w || canvas.height !== h) {
      canvas.width = w;
      canvas.height = h;
    }
    gl.viewport(0, 0, w, h);
    gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
    const turn = turnMatrix(yaw, pitch, roll);
    const size = radius / outlineRadius(points, turn);
    const length = Math.hypot(...light) || 1;
    gl.uniformMatrix3fv(at.turn, false, turn);
    gl.uniform4f(at.place, (2 * x) / width - 1, 1 - (2 * y) / height, (2 * size) / width, (2 * size) / height);
    gl.uniform3f(at.light, light[0] / length, light[1] / length, light[2] / length);
    gl.uniform3f(at.night, ...night);
    gl.uniform3f(at.day, ...day);
    gl.uniform1f(at.relief, relief);
    gl.drawElements(gl.TRIANGLES, triangles.length, gl.UNSIGNED_SHORT, 0);
  }

  return { draw };
}
