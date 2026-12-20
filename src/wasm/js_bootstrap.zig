//! Wasm / Static SSG `@tauri-apps/api` v2 Bootstrap Generator (`src/wasm/js_bootstrap.zig`).
//!
//! Injects a drop-in compatible `window.__TAURI_INTERNALS__`, `window.__ZTS_IPC__`, and
//! `window.__TAURI_EVENT_PLUGIN_INTERNALS__` shim backed directly by a local `.wasm` module
//! instead of native OS WebView custom schemes (`ipc://`) or HTTP servers (`BridgeServer`).
//!
//! Key guarantees:
//! - **Subpath-proof static hosting**: Computes relative URLs (`./_zts/app.wasm` at `/index.html`,
//!   `../../_zts/app.wasm` at `/chapters/prologue/index.html`) so the exported `dist/` folder works
//!   unchanged at domain root (`https://app.example.com/`) OR nested GitHub Pages paths
//!   (`https://user.github.io/my-vn-demo/`).
//! - **Segment-preserving `convertFileSrc`**: Encodes each path segment individually while keeping
//!   `/` directory separators intact so `fetch(convertFileSrc("audio/voice_clip.bin"))` hits real
//!   static CDN files (`./_zts/assets/audio/voice_clip.bin`) with native CDN `206 Partial Content`.
//! - **Supports both streaming HTTP Wasm load AND preloaded `globalThis.__ZTS_WASM_BYTES__`** (for
//!   single-file offline `.html` bundles and zero-server Node `WebAssembly.instantiate` E2E tests!).

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const foundation = @import("zts_foundation");
const html_escape = foundation.html_escape;

/// URLs the in-browser `window.__TAURI_INTERNALS__` needs: where the `.wasm` lives and where
/// `convertFileSrc()` should resolve assets. All relative, so `dist/` can be served from any subpath.
pub const WasmBootstrapOptions = struct {
    /// Window / WebView label exposed to `@tauri-apps/api`.
    label: []const u8 = "main",
    /// Relative URL from this HTML page to the compiled `.wasm` binary (e.g. `"./_zts/app.wasm"`).
    wasm_url: []const u8 = "./_zts/app.wasm",
    /// Relative URL prefix for `convertFileSrc(...)` static assets (e.g. `"./_zts/assets/"`).
    asset_base_url: []const u8 = "./_zts/assets/",
    /// POSIX path conventions inside virtualized browser runtime (`"/"` / `":"`).
    sep: []const u8 = "/",
    /// `PATH` delimiter inside the virtualized runtime (`:`).
    delimiter: []const u8 = ":",
};

/// Writes `<script>...</script>` initializing `window.__TAURI_INTERNALS__` over WebAssembly.
pub fn writeInlineHtmlTag(writer: *std.Io.Writer, opts: WasmBootstrapOptions) std.Io.Writer.Error!void {
    try writer.writeAll("<script>");
    try writeScript(writer, opts);
    try writer.writeAll("</script>");
}

/// `writeInlineHtmlTag` into a fresh buffer — the form `zts_ssg` uses when it injects the bootstrap
/// into a prerendered page.
pub fn renderInlineHtmlTagAlloc(allocator: Allocator, opts: WasmBootstrapOptions) Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    writeInlineHtmlTag(&aw.writer, opts) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// Writes just the JavaScript (no `<script>` tags) that installs `window.__TAURI_INTERNALS__` for the
/// WebAssembly runtime. Safe to call twice: the script returns early when already installed.
pub fn writeScript(writer: *std.Io.Writer, opts: WasmBootstrapOptions) std.Io.Writer.Error!void {
    try writer.writeAll("(() => { if (typeof window === \"undefined\" && typeof globalThis !== \"undefined\") { globalThis.window = globalThis; } if (window.__TAURI_INTERNALS__ && window.__TAURI_INTERNALS__.__ztsReady) return;\n");
    try writer.writeAll("const LABEL=");
    try html_escape.writeJsonString(writer, opts.label, true);
    try writer.writeAll(",WASM_URL=");
    try html_escape.writeJsonString(writer, opts.wasm_url, true);
    try writer.writeAll(",ASSET_BASE=");
    try html_escape.writeJsonString(writer, opts.asset_base_url, true);
    try writer.writeAll(",SEP=");
    try html_escape.writeJsonString(writer, opts.sep, true);
    try writer.writeAll(",DELIM=");
    try html_escape.writeJsonString(writer, opts.delimiter, true);
    try writer.writeAll(";\n");
    try writer.writeAll(wasm_runtime_js_body);
}

/// Writes the shared, route-independent `@tauri-apps/api` WebAssembly runtime script (`_zts/bootstrap.js`).
/// Reads per-page options (`label`, `wasmUrl`, `assetBase`, `sep`, `delim`) from `window.__ZTS_BOOT__`.
pub fn writeSharedRuntimeScript(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(
        "(() => { if (typeof window === \"undefined\" && typeof globalThis !== \"undefined\") { globalThis.window = globalThis; } if (window.__TAURI_INTERNALS__ && window.__TAURI_INTERNALS__.__ztsReady) return;\n" ++
            "const __cfg=window.__ZTS_BOOT__??{};const LABEL=__cfg.label??\"main\",WASM_URL=__cfg.wasmUrl??\"./_zts/app.wasm\",ASSET_BASE=__cfg.assetBase??\"./_zts/assets/\",SEP=__cfg.sep??\"/\",DELIM=__cfg.delim??\":\";\n",
    );
    try writer.writeAll(wasm_runtime_js_body);
}

/// Writes a compact per-page `window.__ZTS_BOOT__` config `<script>` followed by `<script src="...">`
/// referencing the shared external runtime script (`bootstrap_url`).
pub fn writeExternalHtmlTags(
    writer: *std.Io.Writer,
    opts: WasmBootstrapOptions,
    bootstrap_url: []const u8,
) std.Io.Writer.Error!void {
    try writer.writeAll("<script>window.__ZTS_BOOT__={\"label\":");
    try html_escape.writeJsonString(writer, opts.label, true);
    try writer.writeAll(",\"wasmUrl\":");
    try html_escape.writeJsonString(writer, opts.wasm_url, true);
    try writer.writeAll(",\"assetBase\":");
    try html_escape.writeJsonString(writer, opts.asset_base_url, true);
    try writer.writeAll(",\"sep\":");
    try html_escape.writeJsonString(writer, opts.sep, true);
    try writer.writeAll(",\"delim\":");
    try html_escape.writeJsonString(writer, opts.delimiter, true);
    try writer.writeAll("};</script><script src=\"");
    try html_escape.writeHtmlText(writer, bootstrap_url);
    try writer.writeAll("\"></script>");
}

const wasm_runtime_js_body =
    \\const callbacks = new Map();
    \\let nextId = 1;
    \\const eventRegistry = Object.create(null);
    \\const directListeners = new Map();
    \\const enc = new TextEncoder();
    \\const dec = new TextDecoder();
    \\let wasmExports = null;
    \\let wasmInitPromise = null;
    \\const TO_IPC_KEY = "__TAURI_TO_IPC_KEY__";
    \\function currentOrigin() {
    \\  if (globalThis.location && typeof globalThis.location.origin === "string" && globalThis.location.origin && globalThis.location.origin !== "null") {
    \\    return globalThis.location.origin;
    \\  }
    \\  return "";
    \\}
    \\function checkedWasmSlice(exp, ptr, len) {
    \\  const p = ptr >>> 0;
    \\  const n = len >>> 0;
    \\  const buf = exp && exp.memory && exp.memory.buffer;
    \\  if (!buf) throw new RangeError("Wasm memory unavailable");
    \\  if (n === 0) return new Uint8Array(buf, 0, 0);
    \\  if (p === 0 || p > buf.byteLength || n > buf.byteLength - p) {
    \\    throw new RangeError("Wasm ABI span out of bounds");
    \\  }
    \\  return new Uint8Array(buf, p, n);
    \\}
    \\function parseUintStrict(s) {
    \\  if (!/^(0|[1-9][0-9]*)$/.test(s)) return -1;
    \\  const n = Number(s);
    \\  return Number.isSafeInteger(n) ? n : -1;
    \\}
    \\function scanJsonEnd(str, start) {
    \\  if (start >= str.length) return -1;
    \\  const first = str[start];
    \\  if (first === '"') {
    \\    let i = start + 1;
    \\    while (i < str.length) {
    \\      const ch = str[i];
    \\      if (ch === "\\") { i += 2; continue; }
    \\      if (ch === '"') return i + 1;
    \\      i++;
    \\    }
    \\    return -1;
    \\  }
    \\  if (first === "{" || first === "[") {
    \\    const stack = [];
    \\    let inStr = false;
    \\    for (let i = start; i < str.length; i++) {
    \\      const ch = str[i];
    \\      if (inStr) {
    \\        if (ch === "\\") { i++; continue; }
    \\        if (ch === '"') inStr = false;
    \\        continue;
    \\      }
    \\      if (ch === '"') inStr = true;
    \\      else if (ch === "{") stack.push("}");
    \\      else if (ch === "[") stack.push("]");
    \\      else if (ch === "}" || ch === "]") {
    \\        if (stack.pop() !== ch) return -1;
    \\        if (stack.length === 0) return i + 1;
    \\      }
    \\    }
    \\    return -1;
    \\  }
    \\  let i = start;
    \\  while (i < str.length) {
    \\    const ch = str[i];
    \\    if (ch === "," || ch === ";" || ch === ")" || ch === "}" || ch === "]" || ch === " " || ch === "\t" || ch === "\n" || ch === "\r") break;
    \\    i++;
    \\  }
    \\  return i > start ? i : -1;
    \\}
    \\function dispatchHostScript(code) {
    \\  if (typeof code !== "string" || code.length === 0) return;
    \\  const RUN_CB = "window.__TAURI_INTERNALS__.runCallback(";
    \\  const BATCH_PFX = "(function(){const p=";
    \\  const REG_EV = "window.__ztsRegisterEvent&&window.__ztsRegisterEvent(";
    \\  const CH_FETCH = "window.__TAURI_INTERNALS__.channelFetch(";
    \\  const TITLE_PFX = 'if(typeof document!=="undefined"){document.title=';
    \\  const QUIT_STR = 'if(typeof window!=="undefined"&&window.__ZTS_ON_QUIT__){window.__ZTS_ON_QUIT__();}';
    \\  const PANIC_PFX = 'console.error("Z-TS WASM PANIC: ';
    \\  const NOTIF_PFX = 'window.dispatchEvent(new CustomEvent("zts:event",{detail:{event:"notification",payload:{id:';
    \\  if (code === QUIT_STR) {
    \\    if (typeof window !== "undefined" && window.__ZTS_ON_QUIT__) window.__ZTS_ON_QUIT__();
    \\    return;
    \\  }
    \\  let action = null;
    \\  try {
    \\    if (code.startsWith(RUN_CB) && code.endsWith(");")) {
    \\      const pos = RUN_CB.length;
    \\      const comma = code.indexOf(",", pos);
    \\      if (comma <= pos) return;
    \\      const cbId = parseUintStrict(code.slice(pos, comma));
    \\      if (cbId < 0) return;
    \\      const jsonStart = comma + 1;
    \\      const jsonEnd = scanJsonEnd(code, jsonStart);
    \\      if (jsonEnd !== code.length - 2) return;
    \\      const data = JSON.parse(code.slice(jsonStart, jsonEnd));
    \\      action = () => runCallback(cbId, data);
    \\    } else if (code.startsWith(BATCH_PFX) && code.endsWith("})();")) {
    \\      let pos = BATCH_PFX.length;
    \\      const pEnd = scanJsonEnd(code, pos);
    \\      if (pEnd <= pos || code[pEnd] !== ";") return;
    \\      const p = JSON.parse(code.slice(pos, pEnd));
    \\      pos = pEnd + 1;
    \\      const endPos = code.length - 5;
    \\      const calls = [];
    \\      while (pos < endPos) {
    \\        if (!code.startsWith(RUN_CB, pos)) return;
    \\        pos += RUN_CB.length;
    \\        const comma = code.indexOf(",", pos);
    \\        if (comma <= pos || comma >= endPos) return;
    \\        const handlerId = parseUintStrict(code.slice(pos, comma));
    \\        if (handlerId < 0) return;
    \\        pos = comma + 1;
    \\        if (!code.startsWith('{"event":', pos)) return;
    \\        pos += 9;
    \\        if (pos >= endPos || code[pos] !== '"') return;
    \\        const evEnd = scanJsonEnd(code, pos);
    \\        if (evEnd <= pos || evEnd > endPos) return;
    \\        const evName = JSON.parse(code.slice(pos, evEnd));
    \\        if (typeof evName !== "string") return;
    \\        pos = evEnd;
    \\        if (!code.startsWith(',"id":', pos)) return;
    \\        pos += 6;
    \\        const idComma = code.indexOf(",", pos);
    \\        if (idComma <= pos || idComma >= endPos) return;
    \\        const evId = parseUintStrict(code.slice(pos, idComma));
    \\        if (evId < 0) return;
    \\        pos = idComma + 1;
    \\        if (!code.startsWith('"payload":p});', pos)) return;
    \\        pos += 14;
    \\        calls.push({ handlerId, evName, evId });
    \\      }
    \\      if (calls.length === 0 || pos !== endPos) return;
    \\      action = () => {
    \\        for (const c of calls) runCallback(c.handlerId, { event: c.evName, id: c.evId, payload: p });
    \\      };
    \\    } else if (code.startsWith(REG_EV) && code.endsWith(",null);")) {
    \\      let pos = REG_EV.length;
    \\      if (pos >= code.length || code[pos] !== '"') return;
    \\      const evEnd = scanJsonEnd(code, pos);
    \\      if (evEnd <= pos || code[evEnd] !== ",") return;
    \\      const evName = JSON.parse(code.slice(pos, evEnd));
    \\      if (typeof evName !== "string") return;
    \\      pos = evEnd + 1;
    \\      const c1 = code.indexOf(",", pos);
    \\      if (c1 <= pos) return;
    \\      const evId = parseUintStrict(code.slice(pos, c1));
    \\      if (evId < 0) return;
    \\      pos = c1 + 1;
    \\      const tailStart = code.length - 7;
    \\      if (pos >= tailStart) return;
    \\      const handlerId = parseUintStrict(code.slice(pos, tailStart));
    \\      if (handlerId < 0) return;
    \\      if (code.slice(tailStart) !== ",null);") return;
    \\      action = () => registerEventListener(evName, evId, handlerId, null);
    \\    } else if (code.startsWith(CH_FETCH) && code.endsWith(");")) {
    \\      let pos = CH_FETCH.length;
    \\      const c1 = code.indexOf(",", pos);
    \\      if (c1 <= pos) return;
    \\      const channelId = parseUintStrict(code.slice(pos, c1));
    \\      if (channelId < 0) return;
    \\      pos = c1 + 1;
    \\      const c2 = code.indexOf(",", pos);
    \\      if (c2 <= pos) return;
    \\      const index = parseUintStrict(code.slice(pos, c2));
    \\      if (index < 0) return;
    \\      pos = c2 + 1;
    \\      const c3 = code.indexOf(",", pos);
    \\      if (c3 <= pos) return;
    \\      const fetchId = parseUintStrict(code.slice(pos, c3));
    \\      if (fetchId < 0) return;
    \\      const kindTail = code.slice(c3 + 1);
    \\      if (kindTail !== '"json");' && kindTail !== '"bytes");') return;
    \\      const kind = kindTail === '"json");' ? "json" : "bytes";
    \\      action = () => channelFetch(channelId, index, fetchId, kind);
    \\    } else if (code.startsWith(TITLE_PFX) && code.endsWith(";}")) {
    \\      const start = TITLE_PFX.length;
    \\      if (start >= code.length - 2 || code[start] !== '"') return;
    \\      const end = scanJsonEnd(code, start);
    \\      if (end !== code.length - 2) return;
    \\      const title = JSON.parse(code.slice(start, end));
    \\      if (typeof title !== "string") return;
    \\      action = () => { if (typeof document !== "undefined") document.title = title; };
    \\    } else if (code.startsWith(PANIC_PFX) && code.endsWith('");')) {
    \\      if (scanJsonEnd(code, 14) !== code.length - 2) return;
    \\      const msg = JSON.parse(code.slice(14, -2));
    \\      if (typeof msg !== "string") return;
    \\      action = () => console.error(msg);
    \\    } else if (code.startsWith(NOTIF_PFX) && code.endsWith("}}}));")) {
    \\      let pos = NOTIF_PFX.length;
    \\      const tMarker = ",title:";
    \\      const c1 = code.indexOf(tMarker, pos);
    \\      if (c1 <= pos) return;
    \\      const notifId = parseUintStrict(code.slice(pos, c1));
    \\      if (notifId < 0) return;
    \\      pos = c1 + tMarker.length;
    \\      if (pos >= code.length || code[pos] !== '"') return;
    \\      const tEnd = scanJsonEnd(code, pos);
    \\      if (tEnd <= pos) return;
    \\      const title = JSON.parse(code.slice(pos, tEnd));
    \\      if (typeof title !== "string") return;
    \\      pos = tEnd;
    \\      if (!code.startsWith(",body:", pos)) return;
    \\      pos += 6;
    \\      if (pos >= code.length || code[pos] !== '"') return;
    \\      const bEnd = scanJsonEnd(code, pos);
    \\      if (bEnd !== code.length - 6) return;
    \\      const body = JSON.parse(code.slice(pos, bEnd));
    \\      if (typeof body !== "string") return;
    \\      action = () => {
    \\        if (typeof window !== "undefined" && typeof window.dispatchEvent === "function") {
    \\          const detail = { event: "notification", payload: { id: notifId, title, body } };
    \\          window.dispatchEvent(typeof CustomEvent === "function" ? new CustomEvent("zts:event", { detail }) : { type: "zts:event", detail });
    \\        }
    \\      };
    \\    }
    \\  } catch {
    \\    return;
    \\  }
    \\  if (action) action();
    \\}
    \\function transformCallback(cb, once = false) {
    \\  const id = nextId++;
    \\  callbacks.set(id, (data) => {
    \\    if (once) callbacks.delete(id);
    \\    return cb && cb(data);
    \\  });
    \\  return id;
    \\}
    \\function unregisterCallback(id) { callbacks.delete(id); }
    \\function runCallback(id, data) {
    \\  const fn = callbacks.get(id);
    \\  if (fn) fn(data);
    \\}
    \\function serializePayload(data) {
    \\  if (data instanceof ArrayBuffer) return { bytes: new Uint8Array(data), isBin: 1 };
    \\  if (ArrayBuffer.isView(data)) return { bytes: new Uint8Array(data.buffer, data.byteOffset, data.byteLength), isBin: 1 };
    \\  if (Array.isArray(data) && data.length > 0 && data.every((n) => typeof n === "number" && Number.isInteger(n) && n >= 0 && n <= 255)) {
    \\    return { bytes: new Uint8Array(data), isBin: 1 };
    \\  }
    \\  const json = JSON.stringify(data === undefined ? {} : data, (_k, v) => {
    \\    if (v && typeof v === "object" && typeof v[TO_IPC_KEY] === "function") return v[TO_IPC_KEY]();
    \\    if (typeof v === "bigint") return v.toString();
    \\    if (v instanceof Uint8Array) {
    \\      let s = "";
    \\      for (let i = 0; i < v.length; i++) s += String.fromCharCode(v[i]);
    \\      return btoa(s);
    \\    }
    \\    return v;
    \\  });
    \\  return { bytes: enc.encode(json), isBin: 0 };
    \\}
    \\function ensureWasm() {
    \\  if (wasmExports) return Promise.resolve(wasmExports);
    \\  if (wasmInitPromise) return wasmInitPromise;
    \\  const imports = {
    \\    zts_host: {
    \\      zts_host_eval_js(ptr, len) {
    \\        if (!wasmExports) return;
    \\        const code = dec.decode(checkedWasmSlice(wasmExports, ptr, len));
    \\        dispatchHostScript(code);
    \\      },
    \\      zts_host_fill_random(ptr, len) {
    \\        if (!wasmExports) return;
    \\        const view = checkedWasmSlice(wasmExports, ptr, len);
    \\        if (view.length === 0) return;
    \\        if (globalThis.crypto && typeof globalThis.crypto.getRandomValues === "function") {
    \\          const MAX_CHUNK = 65536;
    \\          for (let off = 0; off < view.length; off += MAX_CHUNK) {
    \\            globalThis.crypto.getRandomValues(view.subarray(off, Math.min(off + MAX_CHUNK, view.length)));
    \\          }
    \\        } else {
    \\          for (let i = 0; i < view.length; i++) view[i] = (Math.random() * 256) | 0;
    \\        }
    \\      },
    \\      zts_host_now_ms() {
    \\        return typeof performance !== "undefined" ? performance.now() : Date.now();
    \\      }
    \\    }
    \\  };
    \\  wasmInitPromise = (async () => {
    \\    let inst;
    \\    if (globalThis.__ZTS_WASM_BYTES__) {
    \\      const res = await WebAssembly.instantiate(globalThis.__ZTS_WASM_BYTES__, imports);
    \\      inst = res.instance || res;
    \\    } else if (typeof WebAssembly.instantiateStreaming === "function") {
    \\      try {
    \\        const res = await WebAssembly.instantiateStreaming(fetch(WASM_URL), imports);
    \\        inst = res.instance;
    \\      } catch {
    \\        const resp = await fetch(WASM_URL);
    \\        const buf = await resp.arrayBuffer();
    \\        const res = await WebAssembly.instantiate(buf, imports);
    \\        inst = res.instance;
    \\      }
    \\    } else {
    \\      const resp = await fetch(WASM_URL);
    \\      const buf = await resp.arrayBuffer();
    \\      const res = await WebAssembly.instantiate(buf, imports);
    \\      inst = res.instance;
    \\    }
    \\    wasmExports = inst.exports;
    \\    if (typeof wasmExports.zts_wasm_init === "function") {
    \\      const rc = wasmExports.zts_wasm_init();
    \\      if (rc !== 0) throw new Error("zts_wasm_init failed with code " + rc);
    \\    }
    \\    if (typeof wasmExports.zts_wasm_set_origin === "function") {
    \\      const origBytes = enc.encode(currentOrigin());
    \\      const origPtr = origBytes.length > 0 ? wasmExports.zts_wasm_alloc(origBytes.length) : 0;
    \\      if (origBytes.length > 0 && !origPtr) throw new Error("Wasm OOM allocating origin buffer");
    \\      try {
    \\        if (origBytes.length > 0) checkedWasmSlice(wasmExports, origPtr, origBytes.length).set(origBytes);
    \\        const orc = wasmExports.zts_wasm_set_origin(origPtr, origBytes.length);
    \\        if (orc !== 0) throw new Error("zts_wasm_set_origin failed with code " + orc);
    \\      } finally {
    \\        if (origPtr) wasmExports.zts_wasm_free(origPtr, origBytes.length);
    \\      }
    \\    }
    \\    globalThis.__ZTS_WASM_EXPORTS__ = wasmExports;
    \\    return wasmExports;
    \\  })();
    \\  return wasmInitPromise;
    \\}
    \\async function callWasmRaw(cmd, args) {
    \\  const exp = await ensureWasm();
    \\  const cmdBytes = enc.encode(cmd);
    \\  const { bytes: bodyBytes, isBin } = serializePayload(args);
    \\  const hasOriginFn = typeof exp.zts_wasm_invoke_with_origin === "function";
    \\  const originBytes = hasOriginFn ? enc.encode(currentOrigin()) : null;
    \\  const cmdPtr = cmdBytes.length > 0 ? exp.zts_wasm_alloc(cmdBytes.length) : 0;
    \\  const bodyPtr = bodyBytes.length > 0 ? exp.zts_wasm_alloc(bodyBytes.length) : 0;
    \\  const originPtr = hasOriginFn && originBytes.length > 0 ? exp.zts_wasm_alloc(originBytes.length) : 0;
    \\  if ((cmdBytes.length > 0 && !cmdPtr) || (bodyBytes.length > 0 && !bodyPtr) || (hasOriginFn && originBytes.length > 0 && !originPtr)) {
    \\    if (cmdPtr) exp.zts_wasm_free(cmdPtr, cmdBytes.length);
    \\    if (bodyPtr) exp.zts_wasm_free(bodyPtr, bodyBytes.length);
    \\    if (originPtr) exp.zts_wasm_free(originPtr, originBytes.length);
    \\    throw new Error("Wasm OOM allocating IPC buffers");
    \\  }
    \\  let status;
    \\  try {
    \\    if (cmdBytes.length > 0) checkedWasmSlice(exp, cmdPtr, cmdBytes.length).set(cmdBytes);
    \\    if (bodyBytes.length > 0) checkedWasmSlice(exp, bodyPtr, bodyBytes.length).set(bodyBytes);
    \\    if (originPtr) checkedWasmSlice(exp, originPtr, originBytes.length).set(originBytes);
    \\    status = hasOriginFn
    \\      ? exp.zts_wasm_invoke_with_origin(cmdPtr, cmdBytes.length, bodyPtr, bodyBytes.length, originPtr, originBytes.length, isBin)
    \\      : exp.zts_wasm_invoke(cmdPtr, cmdBytes.length, bodyPtr, bodyBytes.length, isBin);
    \\  } finally {
    \\    if (cmdPtr) exp.zts_wasm_free(cmdPtr, cmdBytes.length);
    \\    if (bodyPtr) exp.zts_wasm_free(bodyPtr, bodyBytes.length);
    \\    if (originPtr) exp.zts_wasm_free(originPtr, originBytes.length);
    \\  }
    \\  if (status === -2) throw new Error("Reentrant Wasm invoke rejected");
    \\  if (status < 0) throw new Error("Wasm invoke failed with status " + status);
    \\  const rPtr = exp.zts_wasm_response_ptr() >>> 0;
    \\  const rLen = exp.zts_wasm_response_len() >>> 0;
    \\  const rKind = exp.zts_wasm_response_kind() >>> 0;
    \\  let out;
    \\  try {
    \\    const rView = checkedWasmSlice(exp, rPtr, rLen);
    \\    if (rKind === 1) {
    \\      out = rLen > 0 ? rView.slice().buffer : new ArrayBuffer(0);
    \\    } else {
    \\      const txt = rLen > 0 ? dec.decode(rView) : "";
    \\      if (rKind === 0) out = txt.length > 0 ? JSON.parse(txt) : null;
    \\      else out = txt;
    \\    }
    \\  } finally {
    \\    exp.zts_wasm_response_dispose();
    \\  }
    \\  return { ok: status === 1, data: out };
    \\}
    \\function sendIpcMessage(message) {
    \\  const { cmd, callback, error, payload } = message;
    \\  callWasmRaw(cmd, payload).then(
    \\    (res) => runCallback(res.ok ? callback : error, res.data),
    \\    (err) => runCallback(error, err instanceof Error ? err.message : String(err))
    \\  );
    \\}
    \\function invoke(cmd, args = {}, options) {
    \\  return new Promise((resolve, reject) => {
    \\    const isListen = cmd === "plugin:event|listen" && args && typeof args.event === "string" && typeof args.handler === "number";
    \\    const callback = transformCallback((val) => {
    \\      if (isListen) registerEventListener(args.event, val, args.handler, args.target);
    \\      resolve(val);
    \\      unregisterCallback(error);
    \\    }, true);
    \\    const error = transformCallback((err) => {
    \\      reject(err);
    \\      unregisterCallback(callback);
    \\    }, true);
    \\    sendIpcMessage({ cmd, callback, error, payload: args, options });
    \\  });
    \\}
    \\function channelFetch(channelId, index, fetchId, kind) {
    \\  return invoke("plugin:__TAURI_CHANNEL__|fetch", { id: fetchId }).then((buf) => {
    \\    const bytes = buf instanceof ArrayBuffer
    \\      ? new Uint8Array(buf)
    \\      : ArrayBuffer.isView(buf)
    \\        ? new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength)
    \\        : new Uint8Array(buf || []);
    \\    const message = kind === "json" ? JSON.parse(dec.decode(bytes)) : bytes;
    \\    runCallback(channelId, { index, message });
    \\  });
    \\}
    \\function convertFileSrc(filePath, _protocol = "asset") {
    \\  const raw = String(filePath ?? "");
    \\  if (/[\x00-\x1f\x7f]/.test(raw)) throw new Error("Invalid asset path");
    \\  const clean = raw.replace(/\\/g, "/").replace(/^\/+/, "");
    \\  const out = [];
    \\  for (const seg of clean.split("/")) {
    \\    if (!seg || seg === ".") continue;
    \\    let decoded;
    \\    try {
    \\      decoded = decodeURIComponent(seg);
    \\    } catch {
    \\      throw new Error("Invalid asset path");
    \\    }
    \\    if (
    \\      seg === ".." ||
    \\      decoded === ".." ||
    \\      decoded === "." ||
    \\      decoded.includes("/") ||
    \\      decoded.includes("\\") ||
    \\      /[\x00-\x1f\x7f]/.test(decoded)
    \\    ) {
    \\      throw new Error("Invalid asset path");
    \\    }
    \\    if (out.length === 0 && (/^[A-Za-z]:/.test(seg) || /^[A-Za-z]:/.test(decoded))) {
    \\      throw new Error("Invalid asset path");
    \\    }
    \\    out.push(encodeURIComponent(seg));
    \\  }
    \\  return ASSET_BASE + out.join("/");
    \\}
    \\function registerEventListener(eventName, eventId, handlerId, target) {
    \\  let table = eventRegistry[eventName];
    \\  if (!table) { table = Object.create(null); eventRegistry[eventName] = table; }
    \\  table[eventId] = { handlerId, target };
    \\}
    \\function deliverEvent(eventName, payload, targetLabel) {
    \\  if (targetLabel && targetLabel !== LABEL) return;
    \\  const set = directListeners.get(eventName);
    \\  if (set) { for (const fn of set) { try { fn(payload); } catch {} } }
    \\  const table = eventRegistry[eventName];
    \\  if (!table) return;
    \\  for (const key of Object.keys(table)) {
    \\    const id = Number(key);
    \\    const entry = table[id];
    \\    if (entry) runCallback(entry.handlerId, { event: eventName, id, payload });
    \\  }
    \\}
    \\const internals = {
    \\  __ztsReady: true,
    \\  __ztsMode: "wasm",
    \\  ensureWasm,
    \\  invoke,
    \\  transformCallback,
    \\  unregisterCallback,
    \\  runCallback,
    \\  channelFetch,
    \\  callbacks,
    \\  convertFileSrc,
    \\  postMessage: sendIpcMessage,
    \\  ipc: Object.freeze((msg) => sendIpcMessage(msg)),
    \\  metadata: {
    \\    currentWindow: { label: LABEL },
    \\    currentWebview: { label: LABEL, windowLabel: LABEL }
    \\  },
    \\  plugins: {
    \\    path: { sep: SEP, delimiter: DELIM }
    \\  },
    \\  onEvent(eventName, fn) {
    \\    let set = directListeners.get(eventName);
    \\    if (!set) { set = new Set(); directListeners.set(eventName, set); }
    \\    set.add(fn);
    \\    return () => set.delete(fn);
    \\  }
    \\};
    \\window.isTauri = true;
    \\window.__ztsRegisterEvent = registerEventListener;
    \\window.__ztsDeliverEvent = deliverEvent;
    \\Object.defineProperty(window, "__TAURI_INTERNALS__", { value: internals, configurable: true });
    \\Object.defineProperty(window, "__ZTS_IPC__", { value: internals, configurable: true });
    \\Object.defineProperty(window, "__TAURI_EVENT_PLUGIN_INTERNALS__", {
    \\  value: {
    \\    unregisterListener(eventName, eventId) {
    \\      const table = eventRegistry[eventName];
    \\      if (table && table[eventId]) {
    \\        unregisterCallback(table[eventId].handlerId);
    \\        delete table[eventId];
    \\      }
    \\    }
    \\  },
    \\  configurable: true
    \\});
    \\const ATTR = "data-tauri-drag-region";
    \\const CLICKABLE = new Set(["A", "BUTTON", "INPUT", "SELECT", "TEXTAREA", "LABEL", "SUMMARY"]);
    \\const ROLES = new Set(["button", "link", "menuitem", "tab", "checkbox", "radio", "switch", "option"]);
    \\function isClickable(el) {
    \\  return (
    \\    CLICKABLE.has(el.tagName) ||
    \\    (el.hasAttribute("contenteditable") && el.getAttribute("contenteditable") !== "false") ||
    \\    (el.hasAttribute("tabindex") && el.getAttribute("tabindex") !== "-1") ||
    \\    ROLES.has(el.getAttribute("role"))
    \\  );
    \\}
    \\function isDragTarget(path) {
    \\  for (const el of path) {
    \\    if (!(el instanceof HTMLElement)) continue;
    \\    if (el.getAttribute(ATTR) === "false") return false;
    \\    if (isClickable(el) && el.getAttribute(ATTR) === null) return false;
    \\    const attr = el.getAttribute(ATTR);
    \\    if (attr === null) continue;
    \\    if (attr === "deep") return true;
    \\    if (attr === "" || attr === "true") return el === path[0];
    \\  }
    \\  return false;
    \\}
    \\if (typeof document !== "undefined" && typeof document.addEventListener === "function") {
    \\  document.addEventListener("mousedown", (e) => {
    \\    if (e.button === 0 && (e.detail === 1 || e.detail === 2) && isDragTarget(e.composedPath())) {
    \\      e.preventDefault();
    \\      e.stopImmediatePropagation();
    \\      const cmd = e.detail === 2 ? "internal_toggle_maximize" : "start_dragging";
    \\      invoke("plugin:window|" + cmd);
    \\    }
    \\  });
    \\}
    \\})();
;

test "Wasm bootstrap escapes hostile strings and preserves subpath relative URLs" {
    const html = try renderInlineHtmlTagAlloc(testing.allocator, .{
        .label = "demo</script>",
        .wasm_url = "../../_zts/app.wasm",
        .asset_base_url = "../../_zts/assets/",
    });
    defer testing.allocator.free(html);

    const inner = html["<script>".len .. html.len - "</script>".len];
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, inner, "</script>"));
    try testing.expect(std.mem.indexOf(u8, inner, "\"../../_zts/app.wasm\"") != null);
    try testing.expect(std.mem.indexOf(u8, inner, "\"../../_zts/assets/\"") != null);
}

test "external Wasm bootstrap splits tiny config tag from shared runtime script and escapes XSS" {
    var tags_aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer tags_aw.deinit();

    try writeExternalHtmlTags(&tags_aw.writer, .{
        .label = "demo</script><script>alert(1)",
        .wasm_url = "../../_zts/app.wasm",
        .asset_base_url = "../../_zts/assets/",
    }, "../../_zts/bootstrap.js?x=\"<y>");
    const tags = tags_aw.written();

    try testing.expect(tags.len < 512);
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, tags, "ensureWasm"));
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, tags, "<script>alert(1)"));
    try testing.expect(std.mem.indexOf(u8, tags, "window.__ZTS_BOOT__={") != null);
    try testing.expect(std.mem.indexOf(u8, tags, "\"../../_zts/app.wasm\"") != null);
    try testing.expect(std.mem.indexOf(u8, tags, "\"../../_zts/assets/\"") != null);
    try testing.expect(std.mem.indexOf(u8, tags, "src=\"../../_zts/bootstrap.js?x=&quot;&lt;y&gt;\"") != null);

    var rt_aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer rt_aw.deinit();

    try writeSharedRuntimeScript(&rt_aw.writer);
    const rt = rt_aw.written();

    try testing.expect(std.mem.indexOf(u8, rt, "window.__ZTS_BOOT__??{}") != null);
    try testing.expect(std.mem.indexOf(u8, rt, "__cfg.label??\"main\"") != null);
    try testing.expect(std.mem.indexOf(u8, rt, "__cfg.assetBase??\"./_zts/assets/\"") != null);
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, rt, "__cfg.label||"));
    try testing.expect(std.mem.indexOf(u8, rt, "function ensureWasm(") != null);
    try testing.expect(std.mem.indexOf(u8, rt, "__TAURI_INTERNALS__") != null);
}

test "Wasm bootstrap forbids eval and embeds ABI bounds, origin, chunked RNG, channelFetch, and path traversal guards" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try writeScript(&aw.writer, .{});
    const script = aw.written();

    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, script, "(0, eval)"));
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, script, "eval("));
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, script, "new Function"));

    try testing.expect(std.mem.indexOf(u8, script, "function checkedWasmSlice(") != null);
    try testing.expect(std.mem.indexOf(u8, script, "function dispatchHostScript(") != null);
    try testing.expect(std.mem.indexOf(u8, script, "function scanJsonEnd(") != null);
    try testing.expect(std.mem.indexOf(u8, script, "function channelFetch(") != null);
    try testing.expect(std.mem.indexOf(u8, script, "function currentOrigin(") != null);
    try testing.expect(std.mem.indexOf(u8, script, "zts_wasm_set_origin") != null);
    try testing.expect(std.mem.indexOf(u8, script, "zts_wasm_invoke_with_origin") != null);
    try testing.expect(std.mem.indexOf(u8, script, "MAX_CHUNK = 65536") != null);
    try testing.expect(std.mem.indexOf(u8, script, "Reentrant Wasm invoke rejected") != null);
    try testing.expect(std.mem.indexOf(u8, script, "Invalid asset path") != null);
    try testing.expect(std.mem.indexOf(u8, script, "  channelFetch,\n") != null);
}
