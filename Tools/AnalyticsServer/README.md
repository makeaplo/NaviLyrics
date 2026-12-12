# NaviLyrics 自托管埋点与异常诊断接收服务（QNAP NAS）

零第三方依赖，单文件 Python 3 服务，约占 15MB 内存。接收 NaviLyrics iOS 端上报的 UI 交互埋点、精细听歌会话账本和异常诊断日志，并持久化到 SQLite 与每日 JSONL 文件中。

## 1. 部署到 QNAP Container Station（3 步）

1. 将本目录的 `server.py` 放到你在 QNAP NAS 建好的文件夹（例如 `/share/Container/navilyrics-analytics/server.py`）。
2. 打开 **Container Station → 应用程序 → 创建**，粘贴 `docker-compose.yml` 的内容，并将 `volumes` 左侧路径改为你实际存放 `server.py` 的**绝对目录路径**（例如 `- /share/Container/navilyrics-analytics:/app`，不要使用相对路径 `./server.py`，否则 Docker 找不到文件会自动建一个名为 `server.py` 的空文件夹导致报 `can't find '__main__' module`）。
3. 点击创建启动（`data/` 目录会自动在同目录下生成）。服务监听在 `8787` 端口，可通过局域网 IP 或 Tailscale IP（如 `http://100.124.22.25:8787/health`）访问。

## 2. 在 NaviLyrics App 中开启（连点 5 次版本号）

1. 打开 App → **设置**，滑到页面最底部找到版本号（`NaviLyrics v0.5.0`）。
2. **连续点击版本号 5 次**：
   - 首次会弹出隐藏的「自动上报与诊断」配置页（已自动根据你的 Navidrome 服务器 IP 预填 `http://<NAS_IP>:8787`），点 **「测试连接」** 验证通过后即自动开启后台上报并立即上报一次。
   - 后续再连点 5 次版本号，会直接触发一次立即上报（埋点 + 异常日志）并弹出状态管理页。

## 3. 查看收集到的数据

- 健康检查：`GET http://<NAS_IP>:8787/health`
- 统计摘要：`GET http://<NAS_IP>:8787/api/v1/summary`
- 原始文件：`data/analytics.db`（SQLite）和 `data/logs/YYYY-MM-DD.jsonl`（可直接发给 AI 分析）
