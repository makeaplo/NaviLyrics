# NaviLyrics 自托管埋点与异常诊断接收服务（QNAP NAS）

零第三方依赖，单文件 Python 3 服务，约占 15MB 内存。接收 NaviLyrics iOS 端上报的 UI 交互埋点、精细听歌会话账本和异常诊断日志，并持久化到 SQLite 与每日 JSONL 文件中。

## 1. 部署到 QNAP Container Station（3 步）

1. 将本目录的 `server.py`、`muse_pack.py` 与 `dashboard.html` 放到你在 QNAP NAS 建好的文件夹（例如 `/share/Container/navilyrics-analytics/`）。
2. 打开 **Container Station → 应用程序 → 创建**，粘贴 `docker-compose.yml` 的内容，并将 `volumes` 左侧路径改为你实际存放 `server.py` 的**绝对目录路径**（例如 `- /share/Container/navilyrics-analytics:/app`，不要使用相对路径 `./server.py`，否则 Docker 找不到文件会自动建一个名为 `server.py` 的空文件夹导致报 `can't find '__main__' module`）。
3. 点击创建启动（`data/` 目录会自动在同目录下生成）。服务监听在 `8787` 端口，可通过局域网 IP 或 Tailscale IP（如 `http://100.124.22.25:8787/health`）访问。

## 2. 在 NaviLyrics App 中开启（连点 5 次版本号）

1. 打开 App → **设置**，滑到页面最底部找到版本号（`NaviLyrics v0.5.0`）。
2. **连续点击版本号 5 次**：
   - 首次会弹出隐藏的「自动上报与诊断」配置页（已自动根据你的 Navidrome 服务器 IP 预填 `http://<NAS_IP>:8787`），点 **「测试连接」** 验证通过后即自动开启后台上报并立即上报一次。
   - 后续再连点 5 次版本号，会直接触发一次立即上报（埋点 + 异常日志）并弹出状态管理页。

## 3. 查看收集到的数据与个人看板

- **可视化数据看板（浏览器直接打开）**：`http://<NAS_IP>:8787/dashboard`（访问根路径 `/` 同样进入看板）
  - 包含 5 个模块：听歌画像（24 小时作息、歌手/歌曲/流派/格式与流水）、推荐效果对照（按版本/引擎对比完播率、早跳率与相邻同歌手率）、播放健康与排障（Crossfade 退场、ALAC 缓存、歌词命中、报错明细）、曲库异常销项台（一键关闭手机标记的 `track_issues`）、**AudioMuse 声学库**（上传/导入 AudioMuse 官方 `.sql` 备份，自动产出精简声学包并提供相似歌检视器）。
  - 零外网 CDN 依赖，局域网 / Tailscale 离线秒开；升级部署时把 `server.py`、`muse_pack.py` 与 `dashboard.html` 一起放入 `/share/Container/navilyrics-analytics/` 并重启容器即可。
- 聚合看板接口：`GET http://<NAS_IP>:8787/api/v1/dashboard?days=all&build=all`
- AudioMuse 声学包接口：`GET /api/v1/muse/manifest`、`/tracks`、`/vectors`、`/search`、`/similar`，导入接口：`POST /api/v1/muse/import`（支持直接上传 `.sql` 或扫描 `data/muse_import/` 目录）
- 健康检查：`GET http://<NAS_IP>:8787/health`
- 统计摘要：`GET http://<NAS_IP>:8787/api/v1/summary`
- 异常待办：`GET http://<NAS_IP>:8787/api/v1/issues?status=open`
- 原始文件：`data/analytics.db`（SQLite）和 `data/logs/YYYY-MM-DD.jsonl`（可直接发给 AI 分析）
