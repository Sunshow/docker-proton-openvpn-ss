# docker-proton-openvpn-ss

将 ProtonVPN（OpenVPN 协议）转换为 Shadowsocks 代理服务，内置多级 `healthz` 健康检测、**Google IP“送中”识别**与**自动重连换 IP** 能力。

## 什么是“送中”及检测原理

共享 VPN 出口 IP（明明公开 WHOIS / MaxMind 归属地在美国、日本、欧洲等地）有时会因历史使用者的定位关联，被 Google 私有 GeoIP 库标记为中国大陆（`CN`），俗称**“送中”**（表现为 Google 搜索底部显示中国、YouTube Premium 报错不可用、Gemini 地区受限等）。

本项目通过 VPN 隧道（强制绑定 `tun0`）对 Google 多项特征进行交叉验证，精准识别送中且**不会误伤香港（`HK`）等正常海外节点**：

1. **Google Geo 接口 (`ccm_geo`)**：请求轻量无状态接口 `https://www.google.com/ccm/geo`（约 75 字节 JSON，无 `/sorry/` 验证码风控风险），检查返回国家代码是否为 `"CN"`。
2. **YouTube Premium 区域检测 (`youtube`)**：携带 `SOCS` 合规 Cookie 访问 `https://www.youtube.com/premium`，检查是否出现 `www.google.cn` 标识，或 `contentRegion` / `INNERTUBE_CONTEXT_GL` 是否为 `"CN"`。
3. **Google 服务条款国家版本 (`terms`)**：请求 `https://policies.google.com/terms?hl=en`，解析 `Country version` 是否被识别为 `China`。
4. **Google Gemini / AI 解锁检测 (`gemini` 模式可选)**：请求 `https://gemini.google.com/app` 与 `https://notebooklm.google.com/`，校验是否落入 `CHN` / `location=unsupported` 或触发 HTTP 429 `/sorry/` 验证拦截。

> 为避免高频请求触发 Google 频控，连接建立时会立即执行一次全量检测；稳定连接期间每次巡检实时校验进程、`tun0` 与轻量 `ccm_geo`，并对重量级页面结果按隧道 IP 缓存（默认 `HEALTHZ_GEO_CACHE_TTL=300` 秒）。

---

## 支持的 `healthz` 检测模式（`HEALTHZ_MODE`）

| 模式 | 检测内容 | 适用场景 |
| :--- | :--- | :--- |
| `process` | 仅检查 `openvpn` 与 `ssserver` 进程存活 | 最低开销进程存活检查 |
| `tun` | `process` + 检查 `tun0` 网卡处于 `UP` 且已分配 IPv4 | 仅关注 VPN 隧道建立状态 |
| `connectivity` | `tun` + 通过 `tun0` 访问 `generate_204` 验证外网连通 | 基础联网检测，不关心 Google 归属地 |
| `google_cn` | `connectivity` + **Google 防送中检测**（判定为 `CN` 则不健康） | **默认推荐**，自动规避送中 IP |
| `gemini` | `google_cn` + 验证 Google Gemini / NotebookLM 在当前区域可用 | 需要稳定使用 Gemini 等 Google AI 服务 |
| `custom` | `tun` + 请求自定义 URL 并校验状态码/匹配或排除正则 | 自定义业务可达性检测 |

---

## 快速开始

### 1. 准备配置文件

- 将 ProtonVPN 的 `.ovpn` 配置放到 `./conf/openvpn/openvpn.ovpn`（推荐下载带多个 `remote` 节点的国家配置，或在 `./conf/openvpn/` 放入多个 `.ovpn` 文件并开启 `OPENVPN_RANDOM_CONFIG=true`，以便重连时顺利切换到新 IP）。
- 将 OpenVPN 账号密码（两行：用户名、密码）写入 `./conf/openvpn/pass.txt`。
- 按需修改 `./conf/shadowsocks/config.json`。

### 2. 拉取或构建镜像

```shell
# 直接从 Docker Hub 拉取
docker pull sunshow/proton-openvpn-ss:latest

# 或本地构建镜像
docker build -t sunshow/proton-openvpn-ss:latest .
```

### 3. 启动服务

```shell
docker compose up -d
```

---

## 查看健康状态与手动/HTTP 探测

### 1. CLI 命令行检测

```shell
# 按容器当前配置的默认模式输出 JSON 结果
docker exec proton-openvpn-ss healthz --json

# 指定模式并强制跳过缓存实时检测是否送中 / Gemini 是否可用
docker exec proton-openvpn-ss healthz --mode google_cn --fresh --verbose
docker exec proton-openvpn-ss healthz --mode gemini --fresh --json
```

### 2. HTTP `/healthz` 接口（默认容器内 `8080`，Compose 映射 `127.0.0.1:5163`）

健康时返回 `HTTP 200 OK`，不健康（例如重连中或检测到送中）返回 `HTTP 503 Service Unavailable`：

```shell
# 默认模式检测
curl -i http://127.0.0.1:5163/healthz

# 按需调用不同检测能力
curl -s http://127.0.0.1:5163/healthz/tun
curl -s http://127.0.0.1:5163/healthz/connectivity
curl -s "http://127.0.0.1:5163/healthz/google_cn?fresh=1"
curl -s "http://127.0.0.1:5163/healthz/gemini?fresh=1"
```

返回 JSON 示例：

```json
{
  "status": "healthy",
  "mode": "google_cn",
  "reason": "ok",
  "detail": "Healthy (exit_ip=149.x.x.x, public_cc=US, google_cc=US)",
  "vpn_state": "connected",
  "reconnect_count": 1,
  "tun_iface": "tun0",
  "tun_ip": "10.8.0.6",
  "exit_ip": "149.x.x.x",
  "public_country": "US",
  "google_country": "US",
  "ccm_country": "US",
  "youtube_region": "US",
  "terms_country": "US",
  "gemini_region": "",
  "gemini_status": "",
  "sent_to_cn": false,
  "cached": false
}
```

---

## 环境变量说明

| 变量名 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `HEALTHZ_MODE` | `google_cn` | 默认健康检查模式：`process` / `tun` / `connectivity` / `google_cn` / `gemini` / `custom` |
| `POST_CONNECT_CHECK` | `true` | VPN 建立隧道后是否立即执行一次健康/防送中校验 |
| `POST_CONNECT_HEALTHZ_MODE` | 同 `HEALTHZ_MODE` | 可单独指定连接建立瞬间的检测模式 |
| `AUTO_RECONNECT` | `true` | 连接后或运行期检测不健康（如已送中）时，是否自动断开并重连 OpenVPN |
| `HEALTHZ_CHECK_INTERVAL` | `30` | 运行期巡检间隔（秒） |
| `HEALTHZ_FAIL_THRESHOLD` | `2` | 运行期连续多少次不健康后触发自动重连 |
| `RECONNECT_DELAY` | `5` | 重连初始等待秒数（连续建连失败时按指数退避至 `RECONNECT_MAX_DELAY`） |
| `RECONNECT_MAX_DELAY` | `60` | 重连最大退避等待秒数 |
| `MAX_RECONNECT_ATTEMPTS` | `0` | 最大连续重连次数（`0` 表示不限制） |
| `HEALTHZ_GOOGLE_CN_METHODS` | `ccm_geo,youtube,terms` | 防送中启用的检测源（逗号分隔） |
| `HEALTHZ_BLOCK_COUNTRIES` | `CN` | Google 识别为这些国家/地区代码时判定为不健康（如 `CN` 或 `CN,HK`） |
| `HEALTHZ_ALLOW_COUNTRIES` | 空（不限） | 若设置（如 `US,JP`），仅允许 Google 识别为白名单地区的 IP |
| `HEALTHZ_GEO_CACHE_TTL` | `300` | 深度地区探测结果缓存秒数（`0` 为禁用缓存） |
| `HEALTHZ_HTTP_ENABLE` | `true` | 是否启动内置 HTTP `/healthz` 服务 |
| `HEALTHZ_PORT` | `8080` | 容器内 HTTP `/healthz` 监听端口 |
| `VPN_INTERFACE` | `tun0` | VPN 虚拟网卡名（可设为 `auto` 自动识别首个 `tun*`） |
| `SS_BIND_INTERFACE` | `true` | 强制 `ssserver` 出站绑定 `VPN_INTERFACE`，防止重连期间泄露宿主机真实 IP |
| `OPENVPN_RANDOM_CONFIG` | `false` | 设为 `true` 时从 `/data/conf/openvpn/*.ovpn` 随机挑选不同配置文件连接 |
| `OPENVPN_REMOTE_RANDOM` | `true` | 为 OpenVPN 附加 `--remote-random` 随机打乱多节点列表 |
| `HEALTHZ_CUSTOM_URL` | 空 | `custom` 模式下探测的 URL |
| `HEALTHZ_CUSTOM_EXPECT_CODES` | `200,204` | `custom` 模式期望的 HTTP 状态码列表 |
| `HEALTHZ_CUSTOM_EXPECT_REGEX` | 空 | `custom` 模式响应体必须匹配的正则 |
| `HEALTHZ_CUSTOM_FORBID_REGEX` | 空 | `custom` 模式响应体禁止匹配的正则 |
