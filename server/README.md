# 星環之塔 v0.6 五人私服骨架

零 npm 依賴，只需要 Node.js（建議 18 以上）。私服提供：邀請碼登入（5 名玩家）、玩家存檔保管、共享世界（傳送門樓層、攻略組進度、世界新聞、死亡名單、市場因子）由伺服器隨時間 tick 推進。未連線時，單機版（GitHub Pages／本機開啟 `index.html`）照常遊玩，存檔在瀏覽器 localStorage。

## 快速啟動（本機）

```bash
node server/server.js
```

開啟 `http://localhost:8787/` 即可遊玩。在遊戲左欄「私服連線」收合區輸入伺服器網址（同機可留空或填 `http://localhost:8787`）與邀請碼登入，再按「同步存檔到伺服器」或「從伺服器載入」。

## 改邀請碼（正式遊玩前必做）

預設是範例邀請碼 `CHANGE-ME-1`～`CHANGE-ME-5`，啟動時會警告。擇一設定：

1. 複製 `server/config.example.json` 為 `server/config.json`，改玩家名與邀請碼後重啟。`config.json` 已列入 `server/.gitignore`，不要 commit 真實邀請碼到公開 repo。
2. 或用環境變數：

```bash
XHT_INVITES='[{"id":"p1","name":"小烏龜","invite":"換成你的邀請碼"}]' node server/server.js
```

最多取前 5 名玩家；每名玩家一個邀請碼，對應一份伺服器存檔。

## 區網／VPS 部署

- 區網：同一 Wi-Fi 的朋友開 `http://<你的電腦區網IP>:8787/`。若連不上，檢查作業系統防火牆是否放行 8787。
- VPS：把整個專案目錄放上伺服器，`node server/server.js` 啟動；可用 `PORT=80` 改埠（Linux 低埠號可能需權限），或用 Nginx／Caddy 反向代理到 8787 並上 HTTPS。HTTPS 頁面（GitHub Pages）連 HTTP 私服會被瀏覽器擋混合內容，正式對外建議私服也上 HTTPS，或直接從私服網址開遊戲。
- 常駐執行可用 `nohup node server/server.js > server.log 2>&1 &`、systemd、pm2 等方式（非必要依賴）。

## 資料與備份

- `server/data/world.json`：共享世界（傳送門、攻略組、新聞、死亡名單、市場）。
- `server/data/save-p1.json`～`save-p5.json`：各玩家存檔（JSON，含 schemaVersion）。
- 備份就是複製整個 `server/data/` 目錄；還原時停掉伺服器、放回檔案再啟動。寫入採暫存檔＋rename，避免寫一半損壞。
- 可用 `XHT_DATA_DIR=/path/to/data` 改資料目錄、`XHT_CONFIG=/path/to/config.json` 改設定檔位置。

## API

| 方法 | 路徑 | 說明 |
| --- | --- | --- |
| GET | `/` | 遊戲本體 `index.html` |
| GET | `/api/health` | 健康檢查 |
| GET | `/api/world` | 共享世界狀態（免登入） |
| POST | `/api/login` | body `{invite}`，回傳 token、玩家、共享世界、5 人摘要 |
| GET | `/api/save` | 讀自己的存檔（需 `Authorization: Bearer <token>`） |
| PUT | `/api/save` | 上傳存檔 `{save}`，驗證 schemaVersion（支援 1～6） |
| GET | `/api/players` | 5 人狀態摘要（需登入） |

## 目前邊界（骨架階段）

- 玩家個人戰鬥、掉落、經驗仍在客戶端結算，伺服器保管存檔與共享世界；上傳存檔時，玩家親手推開的傳送門與死亡名單會同步進共享世界（取較前進者）。
- 登入 token 存在伺服器記憶體，伺服器重啟後需重新登入（存檔不受影響）。
- 尚未做：即時多人同場戰鬥、聊天、交易撮合、反作弊。

## GPT 協作交接點：權威結算待強化清單

1. 把引擎 `tick(state, dt)` 搬到伺服器權威執行：客戶端只送動作（移動、招募、購買、挑戰首領），伺服器結算後回傳 state；`index.html` 引擎已與渲染分離、資料表驅動，可直接抽出共用。
2. 140 NPC 社會改由伺服器共享一份（目前每名玩家存檔各有一份，共享的只有傳送門／攻略組進度／新聞／死亡名單／市場因子）。
3. 存檔上傳改為伺服器驗證數值合理性（等級、魂米、裝備品質上限），防改存檔。
4. 真死與繼承改伺服器判定並寫入共享死亡名單，避免客戶端回滾。
5. 離線結算改以伺服器時間為準（目前客戶端上限 1 天）。
6. 市場／拍賣改伺服器撮合，5 名真人與 140 NPC 共用同一市場。
7. 帳號安全：邀請碼雜湊儲存、token 持久化、HTTPS、登入紀錄。
