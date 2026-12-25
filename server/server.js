"use strict";
/*
 * 星環之塔 v0.6 五人私服骨架
 * 零 npm 依賴：只用 Node.js 內建 http/fs/path/crypto。
 * 啟動：node server/server.js
 *
 * 目前定位：邀請制登入、玩家存檔保管、共享世界（傳送門／攻略組／新聞／
 * 死亡名單／市場）由伺服器 tick 推進。玩家個人戰鬥仍在客戶端結算，
 * 權威結算強化清單見 server/README.md（GPT 協作交接點）。
 */
const http = require("http");
const fs = require("fs");
const path = require("path");
const crypto = require("crypto");

const ROOT = path.resolve(__dirname, "..");
const DATA_DIR = process.env.XHT_DATA_DIR
  ? path.resolve(process.env.XHT_DATA_DIR)
  : path.join(__dirname, "data");
const PORT = Number(process.env.PORT || 8787);
const HOST = process.env.HOST || "0.0.0.0";
const MAX_BODY_BYTES = 2 * 1024 * 1024;
const TOKEN_TTL_MS = 7 * 24 * 60 * 60 * 1000;
const SUPPORTED_SCHEMA = [1, 2, 3, 4, 5, 6];

/* 樓層主題／首領名稱（與 index.html FLOORS 表一致） */
const FLOORS = [["初環草原", "草原守望者"], ["微風丘陵", "風語者"], ["溪流谷地", "溪流巨蛙"], ["蘑菇森林", "蘑菇王"], ["石橋峽谷", "石橋巨人"], ["螢火洞窟", "螢火母蟲"], ["野花平原", "花粉女王"], ["古樹林地", "古樹守衛"], ["霧氣沼澤", "霧沼巨鱷"], ["初環之門", "初環門衛"], ["翠冠森林", "翠冠鹿王"], ["藤蔓迷宮", "藤蔓女王"], ["毒霧叢林", "毒霧蜘蛛"], ["古木祭壇", "古木祭司"], ["螢光地穴", "地穴蠕蟲"], ["瀑布深潭", "深潭蛟龍"], ["風鳴山谷", "風鳴鷹王"], ["岩壁棲地", "岩壁巨蜥"], ["星塵高原", "星塵獸王"], ["翠冠之門", "翠冠門衛"], ["熔火地帶", "熔火巨獸"], ["灰燼荒原", "灰燼騎士"], ["熔岩洞窟", "熔岩魔像"], ["硫磺溫泉", "硫磺巨蛇"], ["火山坡地", "火山巨鳥"], ["黑曜石林", "黑曜守衛"], ["烈焰祭壇", "烈焰祭司"], ["熔核深處", "熔核之心"], ["灰燼城堡", "灰燼領主"], ["熔火之門", "熔火門衛"], ["霜凍高原", "霜凍巨人"], ["冰封湖面", "冰湖巨魚"], ["雪原荒野", "雪原狼王"], ["冰晶洞窟", "冰晶女王"], ["寒風山脊", "寒風鷹王"], ["凍土墓地", "凍土亡靈"], ["冰封城堡", "冰封騎士"], ["極光天幕", "極光精靈"], ["永凍深淵", "永凍巨龍"], ["霜凍之門", "霜凍門衛"], ["雷鳴山脈", "雷鳴巨獸"], ["電磁荒原", "電磁魔像"], ["風暴高原", "風暴領主"], ["雷雲之巔", "雷雲巨鳥"], ["磁石洞窟", "磁石守衛"], ["閃電峽谷", "閃電騎士"], ["雷神祭壇", "雷神祭司"], ["天雷深淵", "天雷巨龍"], ["風暴城堡", "風暴女王"], ["雷鳴之門", "雷鳴門衛"], ["深海遺跡", "深海巨獸"], ["珊瑚迷宮", "珊瑚女王"], ["沉船墓地", "沉船船長"], ["潮汐洞窟", "潮汐巨蟹"], ["海底火山", "海底熔獸"], ["珍珠淺灘", "珍珠守衛"], ["人魚王庭", "人魚女王"], ["深淵海溝", "深淵巨魷"], ["失落神殿", "神殿守衛"], ["深海之門", "深海門衛"], ["暗影森林", "暗影領主"], ["幽冥墓地", "幽冥騎士"], ["詛咒城堡", "詛咒女王"], ["亡靈荒原", "亡靈君王"], ["暗月祭壇", "暗月祭司"], ["影子迷宮", "影子刺客"], ["死靈深淵", "死靈巨龍"], ["幽魂小鎮", "幽魂鎮長"], ["暗影王座", "暗影君王"], ["暗影之門", "暗影門衛"], ["天空之城", "天空守衛"], ["浮島群落", "浮島領主"], ["雲端花園", "雲端精靈"], ["星辰觀測台", "星辰守衛"], ["天空競技場", "競技冠軍"], ["風之迴廊", "風之騎士"], ["彩虹橋", "彩虹守衛"], ["天空圖書館", "圖書館長"], ["星環外環", "外環守衛"], ["天空之門", "天空門衛"], ["星環內環", "內環守衛"], ["星塵迷宮", "星塵領主"], ["時空裂隙", "時空守衛"], ["星核熔爐", "星核巨獸"], ["命運織機", "命運織者"], ["星環圖書館", "星環館長"], ["諸神競技場", "諸神冠軍"], ["星環王庭", "王庭騎士"], ["終焉前廳", "終焉守衛"], ["星環之門", "星環門衛"], ["終焉荒原", "終焉騎士"], ["世界盡頭", "盡頭守衛"], ["命運深淵", "命運巨龍"], ["諸神黃昏", "黃昏領主"], ["星環核心", "核心守衛"], ["時間盡頭", "時間守衛"], ["虛無之地", "虛無領主"], ["創世祭壇", "創世祭司"], ["星環之巔", "星環守望者"], ["星環之塔頂層", "塔之主人"]];

const DEV_PLAYERS = [
  { id: "p1", name: "玩家一", invite: "CHANGE-ME-1" },
  { id: "p2", name: "玩家二", invite: "CHANGE-ME-2" },
  { id: "p3", name: "玩家三", invite: "CHANGE-ME-3" },
  { id: "p4", name: "玩家四", invite: "CHANGE-ME-4" },
  { id: "p5", name: "玩家五", invite: "CHANGE-ME-5" }
];

function loadPlayers() {
  if (process.env.XHT_INVITES) {
    try {
      const parsed = JSON.parse(process.env.XHT_INVITES);
      if (Array.isArray(parsed) && parsed.length) return { players: normalizePlayers(parsed), source: "XHT_INVITES 環境變數" };
    } catch (e) {
      console.error("[星環私服] XHT_INVITES 不是有效 JSON，改用其他設定來源。");
    }
  }
  const configPath = process.env.XHT_CONFIG
    ? path.resolve(process.env.XHT_CONFIG)
    : path.join(__dirname, "config.json");
  if (fs.existsSync(configPath)) {
    try {
      const parsed = JSON.parse(fs.readFileSync(configPath, "utf8"));
      const list = Array.isArray(parsed) ? parsed : parsed.players;
      if (Array.isArray(list) && list.length) return { players: normalizePlayers(list), source: configPath };
    } catch (e) {
      console.error("[星環私服] config.json 讀取失敗：" + e.message);
    }
  }
  return { players: DEV_PLAYERS.slice(), source: "內建範例（尚未設定）" };
}
function normalizePlayers(list) {
  return list.slice(0, 5).map(function (p, i) {
    return {
      id: String(p.id || ("p" + (i + 1))).replace(/[^a-zA-Z0-9_-]/g, "") || ("p" + (i + 1)),
      name: String(p.name || ("玩家" + (i + 1))).slice(0, 24),
      invite: String(p.invite || p.code || "")
    };
  }).filter(function (p) { return p.invite; });
}
const loaded = loadPlayers();
const PLAYERS = loaded.players;
const usingDevInvites = PLAYERS.some(function (p) { return p.invite.indexOf("CHANGE-ME") === 0; });

/* ---------- 檔案存取（原子寫入） ---------- */
function ensureDataDir() { fs.mkdirSync(DATA_DIR, { recursive: true }); }
function readJson(file, fallback) {
  try { return JSON.parse(fs.readFileSync(file, "utf8")); }
  catch (e) { return fallback; }
}
function writeJsonAtomic(file, value) {
  ensureDataDir();
  const tmp = file + ".tmp-" + process.pid + "-" + crypto.randomBytes(4).toString("hex");
  fs.writeFileSync(tmp, JSON.stringify(value, null, 2), "utf8");
  fs.renameSync(tmp, file);
}
function worldFile() { return path.join(DATA_DIR, "world.json"); }
function saveFile(playerId) { return path.join(DATA_DIR, "save-" + playerId + ".json"); }

/* ---------- 共享世界 ---------- */
function raidNeeded(floor) { return 14400 + floor * 1800; } // 與單機版公式一致
function bossName(floor) {
  const row = FLOORS[Math.max(1, Math.min(100, floor)) - 1];
  return row ? row[1] : "第" + floor + "層首領";
}
function defaultWorld(nowMs) {
  return {
    schemaVersion: 1,
    worldTimeSec: 0,
    lastTickMs: nowMs,
    portalFloor: 1,
    clearedFloor: 0,
    raid: { targetFloor: 1, progress: 0, needed: raidNeeded(1) },
    news: [{ t: 0, msg: "星環之塔私服開啟，攻略組開始向首領房推進。" }],
    deathList: [],
    market: { factor: 1.0, lastUpdateSec: 0 }
  };
}
let world = readJson(worldFile(), null);
if (!world || typeof world !== "object" || !world.raid) world = defaultWorld(Date.now());
world.news = Array.isArray(world.news) ? world.news : [];
world.deathList = Array.isArray(world.deathList) ? world.deathList : [];
world.market = world.market || { factor: 1.0, lastUpdateSec: 0 };
if (!world.lastTickMs) world.lastTickMs = Date.now();

function pushWorldNews(msg) {
  world.news.unshift({ t: Math.floor(world.worldTimeSec), msg: msg });
  if (world.news.length > 120) world.news.length = 120;
}
function tickWorld(nowMs) {
  let elapsed = Math.floor((nowMs - world.lastTickMs) / 1000);
  if (elapsed <= 0) return false;
  world.lastTickMs = nowMs;
  // 伺服器停機太久時最多補算 30 天，避免一次迴圈過長；正常運行每 5 秒 tick。
  elapsed = Math.min(elapsed, 30 * 86400);
  let remaining = elapsed;
  while (remaining > 0) {
    const step = Math.min(3600, remaining);
    remaining -= step;
    world.worldTimeSec += step;
    if (world.worldTimeSec - world.market.lastUpdateSec >= 600) {
      world.market.lastUpdateSec = world.worldTimeSec;
      const drift = (1 - world.market.factor) * 0.06 + (Math.random() - 0.5) * 0.14;
      world.market.factor = Math.max(0.7, Math.min(1.5, world.market.factor + drift));
    }
    if (world.clearedFloor < 100) {
      // 簡化版攻略組速率：與單機 rate 下限 0.5 同方向，隨樓層略升。
      const rate = Math.max(0.5, Math.min(1.6, 0.55 + world.raid.targetFloor * 0.006));
      world.raid.progress += step * rate;
      while (world.clearedFloor < 100 && world.raid.progress >= world.raid.needed) {
        const f = world.raid.targetFloor;
        world.raid.progress -= world.raid.needed;
        world.clearedFloor = Math.max(world.clearedFloor, f);
        world.portalFloor = Math.min(100, f + 1);
        if (f >= 100) pushWorldNews("【世界公告】攻略組首通第 100 層，擊敗「" + bossName(100) + "」！星環之塔已被登頂。");
        else pushWorldNews("【攻略組】擊敗第 " + f + " 層首領「" + bossName(f) + "」，傳送門開啟至第 " + world.portalFloor + " 層！");
        world.raid.targetFloor = Math.min(101, f + 1);
        world.raid.needed = raidNeeded(world.raid.targetFloor);
      }
    }
  }
  writeJsonAtomic(worldFile(), world);
  return true;
}
function publicWorld() {
  tickWorld(Date.now());
  return {
    schemaVersion: world.schemaVersion,
    worldTimeSec: Math.floor(world.worldTimeSec),
    portalFloor: world.portalFloor,
    clearedFloor: world.clearedFloor,
    raid: world.raid,
    news: world.news.slice(0, 40),
    deathList: world.deathList.slice(0, 30),
    market: world.market,
    serverTimeMs: Date.now()
  };
}
function mergeWorldFromSave(save) {
  // 玩家親手推開的傳送門與死亡／新聞同步進共享世界（取較前進者）。
  // 注意：骨架階段信任客戶端存檔；權威結算見 README 交接清單。
  let changed = false;
  const portal = Number(save.portalFloor) || 1;
  const cleared = Number(save.clearedFloor) || 0;
  if (cleared > world.clearedFloor) { world.clearedFloor = Math.min(100, cleared); changed = true; }
  if (portal > world.portalFloor) { world.portalFloor = Math.min(100, portal); changed = true; }
  if (world.raid.targetFloor <= world.clearedFloor && world.clearedFloor < 100) {
    world.raid.targetFloor = world.clearedFloor + 1;
    world.raid.progress = 0;
    world.raid.needed = raidNeeded(world.raid.targetFloor);
    changed = true;
  }
  if (Array.isArray(save.deathList)) {
    const seen = new Set(world.deathList.map(function (d) { return d.name + "|" + d.cause + "|" + d.t; }));
    save.deathList.forEach(function (d) {
      const key = d.name + "|" + d.cause + "|" + d.t;
      if (d && d.name && !seen.has(key)) { world.deathList.unshift(d); seen.add(key); changed = true; }
    });
    world.deathList = world.deathList.slice(0, 60);
  }
  if (changed) writeJsonAtomic(worldFile(), world);
}

/* ---------- 登入 ---------- */
const tokens = new Map(); // token -> {playerId, expiresMs}
const loginAttempts = new Map(); // ip -> {count, resetMs}
function safeEqual(a, b) {
  const ba = Buffer.from(String(a)), bb = Buffer.from(String(b));
  if (ba.length !== bb.length) return false;
  return crypto.timingSafeEqual(ba, bb);
}
function issueToken(player) {
  const token = crypto.randomBytes(24).toString("hex");
  tokens.set(token, { playerId: player.id, expiresMs: Date.now() + TOKEN_TTL_MS });
  return token;
}
function authPlayer(req) {
  const header = req.headers.authorization || "";
  const token = header.indexOf("Bearer ") === 0 ? header.slice(7) : "";
  const rec = tokens.get(token);
  if (!rec || rec.expiresMs < Date.now()) { tokens.delete(token); return null; }
  return PLAYERS.find(function (p) { return p.id === rec.playerId; }) || null;
}
function loginRateLimited(ip) {
  const now = Date.now();
  let rec = loginAttempts.get(ip);
  if (!rec || rec.resetMs < now) { rec = { count: 0, resetMs: now + 10 * 60 * 1000 }; loginAttempts.set(ip, rec); }
  rec.count++;
  return rec.count > 30;
}

/* ---------- HTTP 輔助 ---------- */
function sendJson(res, status, value) {
  const body = JSON.stringify(value);
  res.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Content-Length": Buffer.byteLength(body),
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Headers": "Content-Type, Authorization",
    "Access-Control-Allow-Methods": "GET, PUT, POST, OPTIONS"
  });
  res.end(body);
}
function readBody(req) {
  return new Promise(function (resolve, reject) {
    const chunks = [];
    let size = 0;
    req.on("data", function (chunk) {
      size += chunk.length;
      if (size > MAX_BODY_BYTES) { reject(new Error("body too large")); req.destroy(); return; }
      chunks.push(chunk);
    });
    req.on("end", function () {
      const text = Buffer.concat(chunks).toString("utf8");
      if (!text) return resolve({});
      try { resolve(JSON.parse(text)); }
      catch (e) { reject(new Error("invalid json")); }
    });
    req.on("error", reject);
  });
}
function validateSave(save) {
  if (!save || typeof save !== "object" || Array.isArray(save)) return "存檔不是 JSON 物件";
  if (SUPPORTED_SCHEMA.indexOf(save.schemaVersion) < 0) {
    return "不支援的 schemaVersion：" + save.schemaVersion + "（支援 " + SUPPORTED_SCHEMA.join("/") + "）";
  }
  if (save.player !== null && save.player !== undefined && typeof save.player !== "object") return "player 欄位格式錯誤";
  if (save.npcs !== undefined && !Array.isArray(save.npcs)) return "npcs 欄位格式錯誤";
  if (save.portalFloor !== undefined && !(Number(save.portalFloor) >= 1 && Number(save.portalFloor) <= 100)) return "portalFloor 超出範圍";
  return null;
}
function playerSummary(player) {
  const save = readJson(saveFile(player.id), null);
  const p = save && save.player;
  return {
    id: player.id,
    name: player.name,
    hasSave: !!save,
    characterName: p ? p.name : null,
    level: p ? p.level : null,
    floor: p ? p.floor : null,
    zone: p ? p.zone : null,
    gold: p ? p.gold : null,
    dead: !!(save && save.deadInfo && !p),
    portalFloor: save ? save.portalFloor : null,
    schemaVersion: save ? save.schemaVersion : null,
    updatedAtMs: save && save._serverUpdatedAtMs ? save._serverUpdatedAtMs : null
  };
}

const STATIC_FILES = {
  "/": { file: path.join(ROOT, "index.html"), type: "text/html; charset=utf-8" },
  "/index.html": { file: path.join(ROOT, "index.html"), type: "text/html; charset=utf-8" },
  "/README.md": { file: path.join(ROOT, "README.md"), type: "text/markdown; charset=utf-8" }
};

const server = http.createServer(async function (req, res) {
  try {
    const url = new URL(req.url, "http://localhost");
    const pathname = url.pathname;
    if (req.method === "OPTIONS") {
      res.writeHead(204, {
        "Access-Control-Allow-Origin": "*",
        "Access-Control-Allow-Headers": "Content-Type, Authorization",
        "Access-Control-Allow-Methods": "GET, PUT, POST, OPTIONS"
      });
      return res.end();
    }

    if (pathname === "/api/health" && req.method === "GET") {
      return sendJson(res, 200, { ok: true, game: "星環之塔", version: "0.6", players: PLAYERS.length });
    }
    if (pathname === "/api/world" && req.method === "GET") {
      return sendJson(res, 200, { ok: true, world: publicWorld() });
    }
    if (pathname === "/api/login" && req.method === "POST") {
      const ip = req.socket.remoteAddress || "unknown";
      if (loginRateLimited(ip)) return sendJson(res, 429, { ok: false, error: "登入嘗試太頻繁，請稍後再試" });
      const body = await readBody(req);
      const invite = String(body.invite || body.code || "");
      const player = PLAYERS.find(function (p) { return invite && safeEqual(p.invite, invite); });
      if (!player) return sendJson(res, 401, { ok: false, error: "邀請碼錯誤" });
      return sendJson(res, 200, {
        ok: true,
        token: issueToken(player),
        player: { id: player.id, name: player.name },
        world: publicWorld(),
        players: PLAYERS.map(playerSummary)
      });
    }

    if (pathname === "/api/save" || pathname === "/api/players") {
      const player = authPlayer(req);
      if (!player) return sendJson(res, 401, { ok: false, error: "尚未登入或登入已過期，請重新輸入邀請碼" });
      if (pathname === "/api/players" && req.method === "GET") {
        return sendJson(res, 200, { ok: true, players: PLAYERS.map(playerSummary), world: publicWorld() });
      }
      if (pathname === "/api/save" && req.method === "GET") {
        const save = readJson(saveFile(player.id), null);
        return sendJson(res, 200, { ok: true, player: { id: player.id, name: player.name }, save: save, world: publicWorld() });
      }
      if (pathname === "/api/save" && req.method === "PUT") {
        const body = await readBody(req);
        const save = body && body.save ? body.save : body;
        const err = validateSave(save);
        if (err) return sendJson(res, 400, { ok: false, error: err });
        save._serverPlayerId = player.id;
        save._serverUpdatedAtMs = Date.now();
        writeJsonAtomic(saveFile(player.id), save);
        mergeWorldFromSave(save);
        return sendJson(res, 200, {
          ok: true,
          savedAtMs: save._serverUpdatedAtMs,
          world: publicWorld(),
          players: PLAYERS.map(playerSummary)
        });
      }
      return sendJson(res, 405, { ok: false, error: "不支援的方法" });
    }

    if (pathname.indexOf("/api/") === 0) return sendJson(res, 404, { ok: false, error: "找不到這個 API" });

    const staticFile = STATIC_FILES[pathname];
    if (staticFile && (req.method === "GET" || req.method === "HEAD")) {
      fs.readFile(staticFile.file, function (err, data) {
        if (err) { res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8" }); return res.end("找不到檔案"); }
        res.writeHead(200, { "Content-Type": staticFile.type, "Content-Length": data.length, "Cache-Control": "no-cache" });
        res.end(req.method === "HEAD" ? undefined : data);
      });
      return;
    }
    res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8" });
    res.end("找不到頁面");
  } catch (e) {
    const status = e.message === "body too large" ? 413 : e.message === "invalid json" ? 400 : 500;
    sendJson(res, status, { ok: false, error: e.message === "invalid json" ? "JSON 格式錯誤" : e.message });
  }
});

ensureDataDir();
tickWorld(Date.now());
setInterval(function () { tickWorld(Date.now()); }, 5000).unref();
server.listen(PORT, HOST, function () {
  console.log("[星環私服] 星環之塔 v0.6 私服骨架已啟動");
  console.log("[星環私服] 本機開啟：http://localhost:" + PORT + "/");
  console.log("[星環私服] 區網/VPS 請用伺服器 IP 或網域加埠號 " + PORT + "（或反向代理到此埠）");
  console.log("[星環私服] 邀請碼來源：" + loaded.source + "，共 " + PLAYERS.length + " 名玩家");
  if (usingDevInvites) {
    console.log("[星環私服] ⚠ 目前使用範例邀請碼（CHANGE-ME-*），正式遊玩前務必改掉：複製 server/config.example.json 為 server/config.json 並修改，或設定 XHT_INVITES 環境變數。");
  }
  console.log("[星環私服] 存檔與共享世界資料目錄：" + DATA_DIR);
});
