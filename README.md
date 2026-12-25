# NaviLyrics

**让私藏的歌，逐字亮起来。**

NaviLyrics 是一款零第三方依赖的原生 iOS / iPadOS **Navidrome / OpenSubsonic** 无损音乐播放器，专注于接近 Apple Music 的逐字同步歌词、无损串流体验、本地声学心动推荐与可选的四层 DeepSeek 音乐赏析。

> 🌐 **在线交互式逐字歌词试听与项目官网**：[https://makeapp.top/navilyrics/](https://makeapp.top/navilyrics/)

> ⚠️ **使用边界与维护声明**
> - **产品语言**：仅支持简体中文界面。
> - **安装方式**：个人开源自用项目，未上架 App Store；需使用 Mac + Xcode 自签安装，或通过脚本构建无签名 IPA 配合 [LiveContainer](README-MAC.md) 运行。
> - **使用定位**：以家庭 NAS / 自托管服务器在线串流为主，**不支持离线歌曲库下载**、多音乐源或社交云同步。
> - **维护状态**：核心功能已完整收官，当前处于**个人自用按需维护（Maintenance Mode）**，欢迎学习借鉴与提交高质量 PR。

---

## 界面一览（真机实拍）

<table>
  <tr>
    <td align="center" width="25%">
      <img src="docs/screenshots/lyrics.jpg" alt="全屏逐字同步歌词" width="100%" /><br />
      <sub><b>逐字同步歌词</b><br />景深模糊 · 动态流光 · 无损徽章</sub>
    </td>
    <td align="center" width="25%">
      <img src="docs/screenshots/cover.jpg" alt="封面聚焦与黑胶唱片套" width="100%" /><br />
      <sub><b>黑胶唱片套聚焦</b><br />半抽出旋转黑胶 · 歌曲 AI 赏析</sub>
    </td>
    <td align="center" width="25%">
      <img src="docs/screenshots/artist.jpg" alt="艺人详情与 AI 艺人档案" width="100%" /><br />
      <sub><b>AI 艺人档案</b><br />歌手脉络 · 风格标签 · 专辑目录</sub>
    </td>
    <td align="center" width="25%">
      <img src="docs/screenshots/album.jpg" alt="专辑详情与 AI 专辑导赏" width="100%" /><br />
      <sub><b>AI 专辑导赏</b><br />创作背景 · FLAC 码率 · 灵动迷你条</sub>
    </td>
  </tr>
</table>

---

## 项目概览

| 项目 | 当前状态 |
| --- | --- |
| 当前版本 | `0.9.1` |
| 最低系统 | iOS / iPadOS 18.0（已适配 iOS 26 Liquid Glass） |
| 开发环境 | Xcode 26 或更新版本 · Swift 6 严格并发 |
| 技术栈 | SwiftUI、Observation、AVFoundation、Accelerate（**0 第三方运行时依赖**） |
| 服务端协议 | Navidrome / OpenSubsonic API `1.16.1` |
| 自动化测试 | 240 项 iOS 单元测试 + 7 项 NAS 伴侣服务单测全部通过（0 编译警告） |
| 开源协议 | [GNU GPLv3](LICENSE) |

---

## 核心特性

### 1. 无损串流、可靠网络与专业听感
- **FLAC 无损转封装 ALAC 本地缓冲**：在设备端将流式 FLAC 无损重封装为带完整采样表的本地 ALAC（`.m4a`，自动 LRU 保留最近 5 首），附带下载完整性校验与尾帧容错，彻底消除 iOS `AVPlayer` 直接拖动原始 HTTP FLAC 进度条时的歌词与音频漂移，保持 100% 位级无损音质。
- **切歌羽化过渡（Crossfade）**：等功率正余弦曲线平滑淡出/淡入，手动切歌附带微羽化消音爆；支持「同专辑连续曲目保持无缝」保护概念专辑原版衔接。
- **账号身份与内外网双通道解耦**：支持同时配置主服务器（如公网域名 / Tailscale）与局域网加速地址。在家连接 Wi-Fi 时优先 1.5 秒内直连内网 NAS，出门自动切换远端通道并支持 5G 弱网断流自动恢复；**同一账号在内外网无缝共享同一份收藏、历史、歌词、AI 档案与数据备份**。
- **网络与音质策略**：Wi-Fi 默认原格式无损；蜂窝网络支持无损原格式、AAC 320k/192k、MP3 320k 与暂停后台 FLAC 预下载。

### 2. Apple Music 级逐字同步歌词
- **多来源自动接力**：本机持久化缓存 → OpenSubsonic `getLyricsBySongId` 结构化逐字歌词 → 传统 `getLyrics` → 可选公开 **LRCLIB** 在线匹配（支持在播放页对比挑选候选版本并持久化保护、支持一键导出 `.lrc`）。
- **逐字动效与完整自定义**：支持 Enhanced LRC（`<mm:ss.xx>`）与网易云 YRC 逐字时间解析、普通逐行歌词模拟逐字、辉光与长音强调、间奏倒计时、点击歌词跳转、翻译/罗马音显示模式、蓝牙耳机全局提前量校准，并在「歌词与显示」页提供实时预览。

### 3. 无边框杂志画廊、唱片套视觉与无缝启动
- **Apple Music 风格无边框界面**：重构首页（心动主角卡 + 2 页横滑「为你推荐」+ 近期加权「最常循环」+ 带相对时间「最近播放」）、艺人海报大图页、专辑封面氛围页与喜爱歌单，彻底告别传统设置框风格。
- **日夜双主题与无缝冷启动**：支持跟随系统、浅色「唱片套（象牙纸 + 朱红）」与深色「深夜余晖（黑曜石 + 暖珊瑚）」，配套三套 App 图标与自适应主题启动画布，已登录用户冷启动零登录页闪烁直进首页。
- **沉浸播放交互**：全屏播放页支持封面取色 `MeshGradient` 动态流光背景、顶部居中下滑优雅收起、半抽出旋转黑胶唱片套聚焦模式；支持 iOS 26 Liquid Glass 悬浮迷你播放器与锁屏/灵动岛媒体控制。

### 4. 声学心动推荐、实时转向与影子评测
- **纯本机经验推荐引擎（v3）**：按账号隔离记录播放历史、完播质量比、真实时段作息与 30 天不推荐屏蔽列表，融合语种连贯与柔化节奏过渡，无需云端账号即可生成首页「为你推荐」与周/月听歌回顾。
- **AudioMuse 本地声学心动（local-v3）与四档实时转向**：配合可选自托管服务离线同步 200 维声音特征包（BPM / 能量 / 声学向量），在设备端零延迟完成「心动模式」连续同频续播（严格保留手动「下一首」插播），并可在播放队列中一键切换 **「顺着当前 / 深夜舒缓 / 能量律动 / 多点新面孔」** 四档转向。
- **特斯拉式后台影子评测（可选）**：开启自托管数据看板时，可在后台最低优先级线程以完全相同的输入快照静默并行评测候选推荐策略，零干扰实际播放，并在 NAS 看板自动统计歌手多样性、声学顺滑度、反事实避坑/预言战绩与人工统一打分。

### 5. 统一个人中心、数据安全保险箱与四层 DeepSeek AI 助手（完全可选）
- **统一个人中心与 NAS 数据保险箱**：聚合账号与双通道状态、听歌报告、外观与默认播放视图、30 天屏蔽管理、缓存清理；配合可选 NAS 伴侣服务支持**非破坏性双向个人数据备份与换机/重装无损恢复**（自动保留 10 份滚动快照与损坏自愈，永不包含密码或 API Key）。
- **可选接入 DeepSeek**（支持 `deepseek-chat` / 任意 OpenAI 兼容接口；API Key 仅保存在本机 Keychain，不上传至 Navidrome）：
  - **四层独立自动开关**：外语歌词意境翻译、歌曲赏析、专辑导赏、艺人档案均可按需单独开关，结果永久缓存本机绝不重复扣费。
  - **一键四层全库补全与记录中心**：可勾选任意维度按「歌手 → 专辑 → 歌曲 → 外语歌词」断点续传批量补全（收藏与常听优先，中文歌/已有译文自动跳过 0 消耗），并可在记录中心分类查阅、重读或单条清理。
  - **AI 氛围歌单**：按自然语言描述心情或场景，严格从你自己的 NAS 曲库中挑选真实存在的曲目生成歌单。

---

## 快速开始

### 方式一：Xcode 直接安装到 iPhone / iPad（推荐）
1. 克隆本仓库并用 **Xcode 26 或更新版本**打开 `NaviLyrics.xcodeproj`。
2. 在 `NaviLyrics` target → **Signing & Capabilities** 中选择你自己的 Apple 开发者 Team（如有 Bundle ID 冲突可自行修改）。
3. 连接 iPhone / iPad（iOS 18.0+）点击运行。
4. 首次打开后在登录页填写你的 Navidrome 服务器地址（如 `http://192.168.1.10:4533` 或 `https://music.example.com`）、用户名和密码即可开始听歌。

### 方式二：构建无签名 IPA（用于 LiveContainer）
详细步骤、签名说明及模拟器测试命令请参见 [Mac、真机与 LiveContainer 说明](README-MAC.md)。

```bash
chmod +x build_ios_unsigned.sh
./build_ios_unsigned.sh
```

---

## 可选自托管组件：`Tools/AnalyticsServer/`

仓库中的 [`Tools/AnalyticsServer/`](Tools/AnalyticsServer/README.md) 是一个**完全可选的、零依赖 Python 3 伴侣服务**，适合希望在个人 NAS 上查看可视化听歌数据看板、开启个人数据保险箱备份、运行推荐影子评测或下发 AudioMuse 本地声学特征包的进阶玩家：
- **默认完全关闭**：App 端 `analyticsAutoReportEnabled` 默认为 `false`，未部署、未开启时不会向 8787 端口发起任何请求，**完全不影响播放器任何核心功能**。
- 如需部署（支持 Docker Compose / QNAP Container Station），详见 [`Tools/AnalyticsServer/README.md`](Tools/AnalyticsServer/README.md)。

---

## 隐私与安全说明

- **密码、API Key 与看板令牌仅存本机 Keychain**：Navidrome 密码、可选 DeepSeek API Key 与可选 NAS 看板令牌均存储在 iOS 系统 Keychain，不会明文写入偏好设置或上传给第三方。
- **不收集任何中心化遥测**：所有听歌历史、推荐计算、歌词缓存与 AI 赏析均按账号隔离保存在本机设备；开启可选自托管上报时，数据也只发送到你自己填写的私有 NAS 地址。
- **历史内部归档**：早期开发阶段的内部审计、验收记录与旧版路线图已归档至 [`docs/archive/`](docs/archive/)，仅作历史参考，不代表对外功能承诺。

---

## 开源协议

本项目基于 [GNU General Public License v3.0 (GPL-3.0)](LICENSE) 开源。你可以自由学习、自编译、修改与分享，但若分发修改后的版本或衍生作品，须同样遵循 GPLv3 协议开源源代码。
