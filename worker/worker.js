// Cloudflare Worker: asks MusicallyDown for a TikTok video's HD (pre-compression) link.
// Usage: GET https://<your-worker>.workers.dev/?url=<tiktok link>
// Returns JSON: { ok, hd, direct, proxied, filename } or { ok: false, error, debug }

const MUSICALDOWN = "https://musicaldown.com";
const USER_AGENT =
  "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
  "Access-Control-Allow-Headers": "*",
};

function json(body, status = 200) {
  return new Response(JSON.stringify(body, null, 2), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8", ...CORS },
  });
}

// every attribute of one HTML tag, as an object
function attributes(tag) {
  const out = {};
  const re = /([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*(?:=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+)))?/g;
  let m;
  const inner = tag.replace(/^<\s*[a-zA-Z]+/, "").replace(/\/?>$/, "");
  while ((m = re.exec(inner))) out[m[1].toLowerCase()] = m[2] ?? m[3] ?? m[4] ?? "";
  return out;
}

function decodeEntities(s) {
  return s
    .replace(/&amp;/g, "&")
    .replace(/&quot;/g, '"')
    .replace(/&#0?39;/g, "'")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">");
}

// the hidden + visible inputs of the form that posts to /download
function formFields(html) {
  const form = html.match(/<form[^>]*action=["'][^"']*\/download[^"']*["'][^>]*>([\s\S]*?)<\/form>/i);
  if (!form) return null;
  return (form[1].match(/<input\b[^>]*>/gi) || []).map(attributes).filter((a) => a.name);
}

// download buttons, keyed by their data-event (hd_download_click, mp4_download_click, ...)
function buttons(html) {
  const out = {};
  for (const tag of html.match(/<a\b[^>]*>/gi) || []) {
    const a = attributes(tag);
    if (a["data-event"] && a.href) out[a["data-event"]] = decodeEntities(a.href);
  }
  return out;
}

function jwtPayload(token) {
  let part = token.split(".")[1].replace(/-/g, "+").replace(/_/g, "/");
  part += "=".repeat((4 - (part.length % 4)) % 4);
  return JSON.parse(atob(part));
}

function cookiesFrom(response) {
  const list = response.headers.getSetCookie ? response.headers.getSetCookie() : [];
  return list.map((c) => c.split(";")[0]).join("; ");
}

function mergeCookies(old, response) {
  const jar = {};
  for (const part of (old || "").split("; ").filter(Boolean)) { const k = part.split("=")[0]; jar[k] = part; }
  for (const part of cookiesFrom(response).split("; ").filter(Boolean)) { const k = part.split("=")[0]; jar[k] = part; }
  return Object.values(jar).join("; ");
}

// MusicallyDown (since Dec 2026): get a token from /verify, swap it plus the link for a ticket,
// then post url + lang + ticket + token to /download. Older pages had random field names instead.
async function musicaldown(videoUrl) {
  const debug = {};
  const base = { "User-Agent": USER_AGENT, "Accept-Language": "en-US,en;q=0.9" };

  const page = await fetch(MUSICALDOWN + "/en", { headers: base });
  debug.formStatus = page.status;
  const pageHtml = await page.text();
  let cookie = cookiesFrom(page);
  const fields = formFields(pageHtml);
  if (!fields || !fields.length) {
    debug.pageStart = pageHtml.slice(0, 300);
    return { ok: false, error: "MusicallyDown's form was not found (it may be blocking Cloudflare)", debug };
  }

  const headers = () => ({
    ...base, "Content-Type": "application/x-www-form-urlencoded", Origin: MUSICALDOWN,
    Referer: MUSICALDOWN + "/en", ...(cookie ? { Cookie: cookie } : {}),
  });
  let body;
  if (fields.some((f) => f.name === "ticket")) {
    const verify = async (params) => {
      const r = await fetch(MUSICALDOWN + "/verify", {
        method: "POST", body: new URLSearchParams(params), headers: { ...headers(), "X-Requested-With": "XMLHttpRequest" },
      });
      cookie = mergeCookies(cookie, r);
      let j = {};
      try { j = await r.json(); } catch (e) {}
      return { status: r.status, ...j };
    };
    const t = await verify({ action: "token", lang: "en" });
    debug.tokenStatus = t.status;
    if (!t.token) return { ok: false, error: "MusicallyDown gave no token", debug };
    let s = await verify({ action: "submit", url: videoUrl, lang: "en", token: t.token });
    let token = t.token;
    if (!s.ticket && s.status === 403) {
      const t2 = await verify({ action: "token", lang: "en", retry: "1" });
      if (t2.token) { token = t2.token; s = await verify({ action: "submit", url: videoUrl, lang: "en", token }); }
    }
    debug.submitStatus = s.status;
    if (!s.ticket) return { ok: false, error: "MusicallyDown refused the link" + (s.error ? ` (${s.error})` : ""), debug };
    body = new URLSearchParams({ url: videoUrl, lang: "en", ticket: s.ticket, token });
  } else {
    // old page: field names are randomized per visit; the visible text input takes the link
    body = new URLSearchParams();
    for (const f of fields) body.append(f.name, (f.type || "text") === "text" ? videoUrl : f.value || "");
  }

  const result = await fetch(MUSICALDOWN + "/download", { method: "POST", body, headers: headers() });
  debug.downloadStatus = result.status;
  const resultHtml = await result.text();
  const links = buttons(resultHtml);
  const hd = links["hd_download_click"];
  const proxied = hd || links["mp4_download_click"];
  if (!proxied) {
    debug.buttonsFound = Object.keys(links);
    debug.resultStart = resultHtml.slice(0, 300);
    return { ok: false, error: "MusicallyDown gave no video link (private/deleted video, or blocked)", debug };
  }

  // the button goes through MusicallyDown's proxy; the real file URL is inside its token
  let direct = proxied;
  let filename = null;
  const token = proxied.match(/[?&]token=([^&]+)/);
  if (token) {
    try {
      const payload = jwtPayload(decodeURIComponent(token[1]));
      direct = payload.url || proxied;
      filename = payload.filename || null;
    } catch (e) {}
  }
  return { ok: true, type: "video", hd: Boolean(hd), direct, proxied, filename, debug };
}

// ---------- photo posts (MusicallyDown can't do these) ----------

// full-size JPEG first, webp/heic last
function jpegFirst(list) {
  const score = (u) => (/jpe?g/i.test(u) ? 0 : /webp|heic|avif/i.test(u) ? 2 : 1);
  return [...(list || [])].sort((a, b) => score(a) - score(b));
}

function findItemStruct(o, depth = 0) {
  if (!o || typeof o !== "object" || depth > 8) return null;
  if (o.itemStruct && typeof o.itemStruct === "object") return o.itemStruct;
  for (const k of Object.keys(o)) {
    const found = findItemStruct(o[k], depth + 1);
    if (found) return found;
  }
  return null;
}

// read the post straight from TikTok's page
async function tiktokPost(link) {
  for (const ua of [IPAD_USER_AGENT, USER_AGENT]) {
    try {
      const r = await fetch(link, { headers: { "User-Agent": ua, "Accept-Language": "en-US,en;q=0.9", Referer: TIKTOK + "/" } });
      const html = await r.text();
      const m = html.match(/<script[^>]+id="__UNIVERSAL_DATA_FOR_REHYDRATION__"[^>]*>([\s\S]*?)<\/script>/);
      if (!m) continue;
      const item = findItemStruct(JSON.parse(m[1]));
      if (item) return item;
    } catch (e) {}
  }
  return null;
}

// free backup: tikwm's public API
async function tikwmPost(link) {
  const r = await fetch("https://www.tikwm.com/api/", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded", "User-Agent": USER_AGENT },
    body: new URLSearchParams({ url: link, hd: "1" }),
  });
  const body = await r.json();
  if (body.code !== 0 || !body.data) return null;
  return body.data;
}

async function photoPost(link) {
  const item = await tiktokPost(link);
  if (item && item.imagePost && (item.imagePost.images || []).length) {
    return {
      ok: true, type: "photo", source: "tiktok", id: item.id,
      author: item.author && item.author.uniqueId,
      images: item.imagePost.images.map((im) => jpegFirst((im.imageURL && im.imageURL.urlList) || [])),
    };
  }
  if (item && !item.imagePost) return null; // it's a video after all
  const data = await tikwmPost(link).catch(() => null);
  if (data && Array.isArray(data.images) && data.images.length) {
    return {
      ok: true, type: "photo", source: "tikwm", id: data.id,
      author: data.author && data.author.unique_id,
      images: data.images.map((u) => [u]),
    };
  }
  return null;
}

// ---------- whole profiles ----------

const TIKTOK = "https://www.tiktok.com";
const IPAD_USER_AGENT =
  "Mozilla/5.0 (iPad; CPU OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1";

function randomDeviceId() {
  return "72" + Array.from({ length: 17 }, () => Math.floor(Math.random() * 10)).join("");
}

// find the profile and its secUid (needed to list its posts)
async function profileInfo(username) {
  const tried = [];
  for (const ua of [IPAD_USER_AGENT, USER_AGENT]) {
    const r = await fetch(`${TIKTOK}/@${encodeURIComponent(username)}`, {
      headers: { "User-Agent": ua, "Accept-Language": "en-US,en;q=0.9", Referer: TIKTOK + "/" },
    });
    const html = await r.text();
    tried.push(r.status);
    const m = html.match(/<script[^>]+id="__UNIVERSAL_DATA_FOR_REHYDRATION__"[^>]*>([\s\S]*?)<\/script>/);
    if (!m) continue;
    const scope = JSON.parse(m[1]).__DEFAULT_SCOPE__ || {};
    const detail = scope["webapp.user-detail"] || {};
    const info = detail.userInfo || {};
    const secUid = info.user && info.user.secUid;
    if (!secUid) {
      if (detail.statusCode === 10222) return { ok: false, error: `@${username} is a private account` };
      return { ok: false, error: `could not find @${username} (check the username)` };
    }
    return {
      ok: true,
      username,
      nickname: info.user.nickname || username,
      userId: info.user.id || null,
      count: (info.stats && info.stats.videoCount) ?? null,
      secUid,
      cookie: cookiesFrom(r),
      device: randomDeviceId(),
      cursor: Date.now(),
    };
  }
  return { ok: false, error: "TikTok is blocking the profile page right now, try again in a minute", debug: { tried } };
}

// one page (about 15 posts) of a profile, walking back in time like the Python script
async function profilePage(p) {
  const query = new URLSearchParams({
    aid: "1988", app_language: "en", app_name: "tiktok_web", browser_language: "en-US",
    browser_name: "Mozilla", browser_online: "true", browser_platform: "Win32",
    browser_version: "5.0 (Windows)", channel: "tiktok_web", cookie_enabled: "true",
    count: "15", cursor: String(p.cursor), device_id: p.device, device_platform: "web_pc",
    focus_state: "true", from_page: "user", history_len: "2", is_fullscreen: "false",
    is_page_visible: "true", language: "en", os: "windows", priority_region: "",
    referer: "", region: "US", screen_height: "1080", screen_width: "1920",
    secUid: p.secUid, type: "1", tz_name: "UTC",
    verifyFp: "verify_" + Math.random().toString(16).slice(2, 9), webcast_language: "en",
  });
  const r = await fetch(`${TIKTOK}/api/creator/item_list/?${query}`, {
    headers: {
      "User-Agent": USER_AGENT, "Accept-Language": "en-US,en;q=0.9", Referer: TIKTOK + "/",
      ...(p.cookie ? { Cookie: p.cookie } : {}),
    },
  });
  const body = await r.text();
  let page = {};
  try { page = body.trim() ? JSON.parse(body) : {}; } catch (e) {
    return { ok: false, error: "TikTok answered with something unexpected", debug: { status: r.status, start: body.slice(0, 200) } };
  }
  const list = page.itemList || [];
  const items = list.filter((i) => i.id).map((i) => {
    const photo = Boolean(i.imagePost);
    return {
      id: i.id,
      time: Number(i.createTime || 0),
      photo,
      desc: (i.desc || "").slice(0, 120),
      cover: (i.video && (i.video.cover || i.video.originCover)) ||
        (photo && i.imagePost.cover && i.imagePost.cover.imageURL && i.imagePost.cover.imageURL.urlList[0]) || null,
      images: photo ? (i.imagePost.images || []).map((im) => (im.imageURL && im.imageURL.urlList) || []) : [],
    };
  });

  let next = list.length ? Number(list[list.length - 1].createTime || 0) * 1000 : 0;
  if (!next || next === Number(p.cursor)) next = Number(p.cursor) - 7 * 86400000; // empty stretch: jump back a week
  const done = next < 1472706000000 || !page.hasMorePrevious;
  return { ok: true, items, cursor: next, done };
}


// a profile's current stories (TikTok's web story list, the same one gallery-dl uses)
async function storyPage(p) {
  const query = new URLSearchParams({
    aid: "1988", app_language: "en", app_name: "tiktok_web", browser_language: "en-US",
    browser_name: "Mozilla", browser_online: "true", browser_platform: "Win32",
    browser_version: "5.0 (Windows)", channel: "tiktok_web", cookie_enabled: "true",
    device_id: p.device, device_platform: "web_pc", focus_state: "true", from_page: "user",
    history_len: "2", is_fullscreen: "false", is_page_visible: "true", language: "en", os: "windows",
    priority_region: "", referer: "", region: "US", screen_height: "1080", screen_width: "1920",
    tz_name: "UTC", webcast_language: "en", authorId: p.authorId, loadBackward: "false", count: "5",
    cursor: String(p.cursor || 0),
  });
  const r = await fetch(`${TIKTOK}/api/story/item_list/?${query}`, {
    headers: {
      "User-Agent": USER_AGENT, "Accept-Language": "en-US,en;q=0.9", Referer: TIKTOK + "/",
      ...(p.cookie ? { Cookie: p.cookie } : {}),
    },
  });
  const body = await r.text();
  let page = {};
  try { page = body.trim() ? JSON.parse(body) : {}; } catch (e) {
    return { ok: false, error: "TikTok's story list answered with something unexpected", debug: { status: r.status, start: body.slice(0, 200) } };
  }
  const list = page.itemList || page.ItemList || [];
  const items = list.filter((i) => i.id).map((i) => {
    const photo = Boolean(i.imagePost);
    const v = i.video || {};
    // best bitrate first, then the normal play address (both are watermark-free)
    const rates = (v.bitrateInfo || []).slice().sort((a, b) => (b.Bitrate || 0) - (a.Bitrate || 0));
    const videoUrls = [];
    for (const b of rates) for (const u of (b.PlayAddr && b.PlayAddr.UrlList) || []) videoUrls.push(u);
    if (v.playAddr) videoUrls.push(v.playAddr);
    return {
      id: i.id,
      time: Number(i.createTime || 0),
      photo,
      story: true,
      desc: (i.desc || "").slice(0, 120),
      cover: v.cover || v.originCover ||
        (photo && i.imagePost.cover && i.imagePost.cover.imageURL && i.imagePost.cover.imageURL.urlList[0]) || null,
      images: photo ? (i.imagePost.images || []).map((im) => (im.imageURL && im.imageURL.urlList) || []) : [],
      videoUrls: photo ? [] : [...new Set(videoUrls)],
    };
  });
  const more = page.HasMoreAfter ?? page.hasMoreAfter ?? page.hasMore ?? false;
  const cursor = page.MaxCursor ?? page.maxCursor ?? page.cursor ?? 0;
  return { ok: true, items, cursor, done: !more || !items.length, cookie: cookiesFrom(r) || undefined };
}

// stream a TikTok / MusicallyDown file back with CORS, so the page can save it with a proper name
const FILE_HOSTS = /(^|\.)(tiktokcdn\.com|tiktokcdn-us\.com|tiktokcdn-eu\.com|tokcdn\.com|muscdn\.app|ibyteimg\.com|tiktok\.com|byteoversea\.com|musicaldown\.com|tikwm\.com)$/i;

async function proxyFile(fileUrl, name, cookie) {
  let host;
  try { host = new URL(fileUrl).hostname; } catch (e) { return json({ ok: false, error: "bad file link" }, 400); }
  if (!FILE_HOSTS.test(host)) return json({ ok: false, error: "that host is not allowed" }, 400);
  let sendCookie = cookie && /(^|\.)tiktok\.com$/i.test(host);
  // follow redirects by hand, so a redirect can't lead to a host outside the list (or carry the cookie there)
  let r;
  for (let hop = 0; ; hop++) {
    r = await fetch(fileUrl, { redirect: "manual", headers: { "User-Agent": USER_AGENT, Referer: TIKTOK + "/", ...(sendCookie ? { Cookie: cookie } : {}) } });
    const next = r.status >= 300 && r.status < 400 && r.headers.get("Location");
    if (!next) break;
    if (hop >= 5) return json({ ok: false, error: "too many redirects" }, 502);
    let to;
    try { to = new URL(next, fileUrl); } catch (e) { return json({ ok: false, error: "bad redirect" }, 502); }
    if (!/^https?:$/.test(to.protocol) || !FILE_HOSTS.test(to.hostname)) return json({ ok: false, error: "that host is not allowed" }, 400);
    fileUrl = to.href;
    sendCookie = cookie && /(^|\.)tiktok\.com$/i.test(to.hostname);
  }
  const type = r.headers.get("Content-Type") || "application/octet-stream";
  if (!r.ok || type.includes("html")) return json({ ok: false, error: `file server said ${r.status}` }, 502);
  const headers = { ...CORS, "Content-Type": type, "Access-Control-Expose-Headers": "Content-Length" };
  const length = r.headers.get("Content-Length");
  if (length) headers["Content-Length"] = length;
  if (name) headers["Content-Disposition"] = `attachment; filename="${name.replace(/[^\w.\-]/g, "_")}"`;
  return new Response(r.body, { headers });
}

// ---------- download log (Cloudflare D1 database bound as DB) ----------

let tableReady = false;
async function ensureTable(db) {
  if (tableReady) return;
  await db.prepare(
    "CREATE TABLE IF NOT EXISTS logs (id INTEGER PRIMARY KEY AUTOINCREMENT, ts INTEGER NOT NULL, kind TEXT, link TEXT, profile TEXT, hd INTEGER, device TEXT, ua TEXT)"
  ).run();
  tableReady = true;
}

const clip = (v, n) => (v == null ? null : String(v).slice(0, n));

async function addLog(request, env) {
  if (!env.DB) return json({ ok: false, error: "no database connected" }, 200);
  let body = {};
  try { body = JSON.parse((await request.text()).slice(0, 4000)); } catch (e) { return json({ ok: false, error: "bad log" }, 400); }
  if (!body || typeof body !== "object") return json({ ok: false, error: "bad log" }, 400);
  await ensureTable(env.DB);
  await env.DB.prepare("INSERT INTO logs (ts, kind, link, profile, hd, device, ua) VALUES (?, ?, ?, ?, ?, ?, ?)")
    .bind(Date.now(), clip(body.kind, 20), clip(body.link, 300), clip(body.profile, 60),
      body.hd == null ? null : (body.hd ? 1 : 0), clip(body.device, 80), clip(request.headers.get("User-Agent"), 250))
    .run();
  return json({ ok: true });
}

async function readLogs(request, env, params) {
  if (!env.LOG_PASSWORD) return json({ ok: false, error: "no LOG_PASSWORD set on the helper yet" }, 500);
  if (request.headers.get("X-Password") !== env.LOG_PASSWORD) return json({ ok: false, error: "wrong password" }, 401);
  if (!env.DB) return json({ ok: false, error: "no database connected" }, 500);
  await ensureTable(env.DB);
  const limit = Math.min(Number(params.get("limit")) || 200, 1000);
  const before = Number(params.get("before")) || Number.MAX_SAFE_INTEGER;
  const { results } = await env.DB.prepare("SELECT id, ts, kind, link, profile, hd, device FROM logs WHERE id < ? ORDER BY id DESC LIMIT ?")
    .bind(before, limit).all();
  const total = await env.DB.prepare("SELECT COUNT(*) AS n FROM logs").first("n");
  return json({ ok: true, rows: results, total });
}

export default {
  async fetch(request, env) {
    if (request.method === "OPTIONS") return new Response(null, { headers: CORS });
    const params = new URL(request.url).searchParams;
    try {
      if (params.has("log") && request.method === "POST") return await addLog(request, env);
      if (params.has("logs")) return await readLogs(request, env, params);
      if (params.get("file")) return await proxyFile(params.get("file"), params.get("name"), params.get("cookie"));
      if (params.get("stories")) {
        return json(await storyPage({
          authorId: params.get("stories"),
          cursor: params.get("cursor") || 0,
          device: params.get("device") || randomDeviceId(),
          cookie: params.get("cookie") || "",
        }));
      }
      if (params.get("profile")) {
        const username = params.get("profile").trim().replace(/^.*tiktok\.com\/@/i, "").replace(/^@/, "").replace(/[/?#].*$/, "");
        if (!/^[\w.]{1,40}$/.test(username)) return json({ ok: false, error: "that doesn't look like a username" }, 400);
        if (!params.get("secUid")) return json(await profileInfo(username));
        return json(await profilePage({
          secUid: params.get("secUid"),
          cursor: params.get("cursor") || Date.now(),
          device: params.get("device") || randomDeviceId(),
          cookie: params.get("cookie") || "",
        }));
      }
    } catch (e) {
      return json({ ok: false, error: String(e) }, 502);
    }
    const url = params.get("url");
    if (!url) return json({ ok: false, error: "add ?url=<tiktok link> or ?profile=<username> to the address" }, 400);
    if (!/^https?:\/\/([a-z0-9-]+\.)*tiktok\.com\//i.test(url))
      return json({ ok: false, error: "that is not a TikTok link" }, 400);
    let result;
    try {
      result = await musicaldown(url);
    } catch (e) {
      result = { ok: false, error: String(e) };
    }
    if (result.ok) return json(result);
    // MusicallyDown failed: maybe it's a photo post
    try {
      const photos = await photoPost(url);
      if (photos) return json(photos);
    } catch (e) {}
    return json(result);
  },
};
