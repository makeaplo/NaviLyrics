# NaviLyrics 可选自托管看板与 AudioMuse 特征包服务

> **可选组件声明**：本服务为 NaviLyrics 的**可选自托管辅助组件**。NaviLyrics iOS 端默认关闭自动上报（`analyticsAutoReportEnabled = false`），**不部署本服务完全不影响播放、歌词、收藏、歌单、AI 赏析与基础推荐等全部核心功能**。

零第三方依赖，单文件 Python 3 服务，约占 15 MB 内存。可用于在家庭 NAS 上接收你自己设备上报的听歌会话与异常诊断日志（SQLite + 每日 JSONL），提供离线可视化听歌看板，并支持导入 AudioMuse 官方 `.sql` 备份为 iOS 端下发精简 200 维本地声学特征包。

## 1. 部署到 Docker / NAS（3 步）

1. 将本目录的 `server.py`、`muse_pack.py`、`vault_store.py` 与 `dashboard.html` 放到 NAS 宿主机文件夹（例如 `/share/Container/navilyrics-analytics/`）。
2. 参考 `docker-compose.yml` 创建容器，并将 `volumes` 左侧路径修改为宿主机上的**绝对目录路径**（例如 `- /share/Container/navilyrics-analytics:/app`）。
3. 启动容器（`data/` 目录会自动在同级生成）。服务默认监听 `8787` 端口，可通过局域网或私有组网地址访问（如 `http://<NAS_IP>:8787/health`）。

## 2. 在 NaviLyrics App 中开启（按需）

1. 打开 App → 右上角 **个人中心** → **存储、隐私与诊断** → **NAS 数据看板与自动上报**（或在个人中心底部**连续点击版本号 5 次**直达）。
2. 填写你的私有服务地址（如 `http://<NAS_IP>:8787`）与可选 Token，点 **「测试连接」** 验证通过后开启自动上报即可。

## 3. 看板与常用接口

- **可视化数据看板（浏览器直接打开）**：`http://<NAS_IP>:8787/dashboard`（访问根路径 `/` 同样进入看板）
  - 含 6 个模块：听歌画像、推荐效果对照、**影子模式评测**（逐轮对比现网与候选策略的替换曲目、声学顺滑度、自动反事实避坑/预言战绩与人工统一打分）、播放健康与排障、曲库异常销项台、**AudioMuse 声学库**（上传/导入 AudioMuse 官方 `.sql` 备份，产出精简声学包供 App 离线同步）。
  - 零外网 CDN 依赖，局域网离线秒开。
- 聚合看板接口：`GET http://<NAS_IP>:8787/api/v1/dashboard?days=all&build=all`
- 影子模式评测接口：`GET /api/v1/shadow?days=all&build=all&experiment=all`、`POST /api/v1/shadow/verdict`
- AudioMuse 声学包接口：`GET /api/v1/muse/manifest`、`/tracks`、`/vectors`、`/search`、`/similar`；导入接口：`POST /api/v1/muse/import`
- 个人数据保险箱（NAS 双向非破坏性备份与恢复，支持内外网双通道账号槽位绑定与损坏自动从快照自愈）：`GET /api/v1/vault/manifest?accountHash=...&userSlotKey=...`、`GET /api/v1/vault/download?accountHash=...&userSlotKey=...`、`POST /api/v1/vault/sync`（压缩存储于 `data/vault/<hash>/vault.json.gz`，每次变更自动保留最近 10 份历史快照，不包含任何密码或 API Key）
- 健康检查：`GET http://<NAS_IP>:8787/health`
- 统计摘要：`GET http://<NAS_IP>:8787/api/v1/summary`
- 异常待办：`GET http://<NAS_IP>:8787/api/v1/issues?status=open`
- 数据落盘与自维护：`data/analytics.db`（SQLite WAL 模式，自动定期截断压缩）和 `data/logs/YYYY-MM-DD.jsonl`（自动保留最近 30 天）
