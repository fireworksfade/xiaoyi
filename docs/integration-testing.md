# 前后端联调

在仓库根目录配置 `.env` 中的 Text2SQL / 诊断模型、主 Embedding / Reranker API 和本地兜底服务。聊天主模型沿用前端“设置”保存的配置。真实 API 密钥只放在服务端配置中。

```powershell
wsl docker compose -f compose.yaml -f compose.retrieval-api-fallback.yaml up -d
python packages/backend/scripts/bootstrap_local_mcp.py
npm run dev
```

本机的 Docker Engine 运行在 WSL 发行版中，所以 PowerShell 中的 `docker` 命令前要加 `wsl`，见 [README](../README.md#windows-上的-docker-engine)。

前端地址为 `http://127.0.0.1:3000`，通过 `/api/backend` 代理访问后端。确认前端 `packages/frontend/.env.local` 中的 `BACKEND_BASE_URL=http://127.0.0.1:8000`。

聊天首页提供“查询节点历史数据”。也可输入“统计过去24小时各节点平均温度和有效样本数”，展开 `query_iot_data` 查看表格、设备范围、时间范围、指标口径、截断提示及 SQL/绑定参数。无数据时显示空结果，不把空采样当成正常状态。工具失败、需要澄清及仍在运行分别显示对应状态。

展开 `search_knowledge` 可以查看引用来源和实际使用的向量检索/重排服务；发生降级时显示“已使用兜底”。对话消息 API 从已有运行事件恢复工具输出和工件引用，因此刷新、切换对话或加载更早消息后仍能展开结果；完整工件仍受现有访问控制和保留期限制。

## 检查命令

```powershell
npm run typecheck
npm run lint
npm test
npm run build
npm run test:e2e -- --workers=1
```

默认浏览器回归使用模拟网络，不调用付费模型。真实联调需要正在运行的服务、有效聊天模型和诊断模型配置，以及三套现有索引：

```powershell
$env:E2E_IOT_LIVE='1'
npm run test:e2e -- --workers=1 e2e/iot-live.spec.ts
```

真实联调检查自然语言历史查询、SQL 表格与刷新恢复、API 主检索引用及状态、无掉线事件口径时的澄清。另通过知识文档界面上传一个唯一临时文档、使用相同 ID 替换内容、删除文档，并直接检查 API（1024 维）、Qwen（512 维）、hash（384 维）三个 Qdrant 集合的内容与索引。测试只清理自己创建的临时文档，保留查询对话供查看。

若集合改名，按 API、本地、hash 顺序设置 `E2E_QDRANT_COLLECTIONS`（逗号分隔）。本机默认使用 `iot_diagnosis_dashscope_qwen37_flash_1024,iot_diagnosis_qwen3_512,iot_diagnosis_portable`。不同浏览器测试进程应使用不同的 `--output` 目录，避免互相清理 trace。

Text2SQL 计划格式错误（包括无法解析的模型 JSON）最多纠正一次，仍须经过相同白名单和只读执行校验；设备范围冲突和业务口径不明确直接要求澄清。设置 `MCP_AGENT_TIMEOUT_SECONDS` 时须覆盖两次 `DIAGNOSIS_LLM_TIMEOUT_SECONDS` 加数据库执行/通信时间；单次模型超时 90 秒时可设为 210 秒。模型服务可能有波动，失败会明确展示，不执行未经校验的 SQL。

本地模型写入失败后，hash 仍继续更新；本地恢复后的索引补齐沿用 [重建说明](retrieval-api.md)，不会由前端自动触发重建。

## 六种修复动作联调

`e2e/iot-actions-live.spec.ts` 覆盖 MQTT 重连、WiFi 重连、传感器校准、上报间隔调整、设备重启和固件升级。需要上述服务（含 `toxiproxy` 与已构建的 `xiaoyi-esp32-node:local` 镜像）及有效聊天/诊断模型配置；测试会调用已配置的模型 API。

在仓库根目录执行：

```powershell
$env:E2E_IOT_ACTIONS_LIVE='1'
npm run test:e2e -- --workers=1 e2e/iot-actions-live.spec.ts
Remove-Item Env:E2E_IOT_ACTIONS_LIVE
```

每项测试通过 `docker compose run esp32-node` 启动一台唯一命名的 QEMU ESP32，运行真实 xiaoyi-node 固件，并为它单独创建一个 Toxiproxy 代理。故障均为真实发生：`mqtt_timeout` 通过 Toxiproxy 双向黑洞让设备 Keep Alive 超时（`No PING_RESP`），设备断开后 Toxiproxy 同步关闭 Broker 一侧连接；传感器、内存泄漏和看门狗由固件 `inject_fault` 演练产生。随后通过真实页面发送请求，让 Agent 调用诊断与修复 MCP 工具。四种低风险动作直接执行；两个高风险动作先检查待审批时没有命令，再点击页面“批准执行”。随后确认设备回执、`device_acked` 和最终 `verify_status=succeeded`，并验证刷新后的工具输出与审批卡片恢复。

测试用 `docker` 命令启动和停止设备。Windows 上 PATH 中没有 `docker.exe`（Docker Engine 装在 WSL 中）时，改用 `wsl --exec docker`：参数原样传入，仓库目录映射为 `/mnt/d/last-work`。设置 `E2E_DOCKER_WSL=1` 或 `0` 可以强制选择其中一种。

`reconnect_wifi` 在 QEMU 中跳过：QEMU 没有 WiFi 射频，该动作在 Wokwi 中验证（见 [ESP32 设备仿真](../packages/esp32-node/README.md)）。

测试使用真实 MQTT Broker 和服务的完整观察窗口，通过只读查询控制库核对结果；不伪造回执或验证状态，也不提前推进验证时间。测试结束停止自己启动的设备、删除其代理和 flash 镜像，保留联调对话、诊断和命令记录。截图、工具输出、命令证据和设备串口日志保存在 Playwright 输出目录中。

## 2026-11-29 验证结果（开发面板与容器正常停止）

新增 Windows 开发面板 `scripts/dev-panel.ps1`（用法见 README「Windows 开发面板」）。测试面板时发现 `docker compose stop` 总要等满 10 秒：backend 和 iot-mcp 的主进程是没有 `exec` 的 `sh -c`，esp32-ota 的主进程 `python3 -m http.server` 没有处理 SIGTERM。容器的 1 号进程会忽略它没有设置处理函数的信号，Docker 只能等满 10 秒后强制结束这三个容器。现在 backend 的 `CMD` 和 iot-mcp 的 `command` 用 `exec` 启动服务；esp32-ota 加了 `init: true`，由 Docker 的 init 进程当 1 号进程并把 SIGTERM 转给 `http.server`。

迁移到 Docker Engine 后构建缓存是空的，从 Docker Hub 拉取基础镜像只有约 50 KB/s，所以这次没有完整重建 backend 镜像，而是以原镜像为基础只替换 `CMD`。原镜像保留为 `last-work-backend:pre-exec`，可以回退。

| 检查 | 结果 |
| --- | --- |
| backend 镜像 | 12 个文件系统层和 `CMD` 以外的配置与原镜像相同，58 个 Python 包版本一致；`CMD` 与 `packages/backend/Dockerfile` 一致 |
| 容器主进程 | backend 为 uvicorn，主进程环境中有 `DB_AUTO_UPGRADE=false`；iot-mcp 为 `python -m iot_mcp.server`；两者 `/ready` 返回 200。esp32-ota 的 1 号进程是 `docker-init`，`http.server` 是它的子进程，仍列出 6 个固件文件 |
| 停止 backend 和 iot-mcp | 用时 2.3 秒，退出码 0，日志以 uvicorn 的 `Application shutdown complete` 结束（修复前要等满 10 秒） |
| 停止 esp32-ota | 用时 0.8 秒，退出码 143，即收到 SIGTERM 后退出（修复前要等满 10 秒） |
| 面板全部启动 | WSL 已运行、容器全部停止时，点「全部启动」56 秒后 16 个容器在运行、4 项健康检查通过，前端 3000 端口有响应 |
| 面板全部停止 | 16 个容器 4 秒内全部停止，约 6 秒时 WSL 发行版关闭，7.5 秒时面板显示已停止（修复前 15.6 秒） |

backend 镜像里的 `seed/ops_memories.json` 比仓库中的版本旧。Compose 没有挂载 `seed` 目录，只有在容器里运行 `python -m scripts.seed_ops_memories` 时才会读取这个文件；下次完整重建镜像后两者一致。

## 2026-11-27 验证结果（迁移到 WSL 中的 Docker Engine）

本机不能再使用 Docker Desktop，但可以使用 Docker Engine。为此新建了 WSL 2 发行版 Ubuntu 24.04（`D:\WSL\Ubuntu-24.04`，启用 systemd），安装 Docker Engine 29.10.1（containerd 镜像存储）、Compose v5.8.0 和 NVIDIA Container Toolkit 1.20.2。旧数据盘 `docker_data.vhdx` 以只读方式挂载，镜像和数据卷直接从中迁移，没有重建镜像，也没有重新导入知识库。迁移完成后卸载了 Docker Desktop。

| 检查 | 结果 |
| --- | --- |
| 镜像 | 7 个镜像从旧盘的 containerd 导出后导入，镜像 ID 与迁移前一致 |
| 数据卷 | 6 个命名卷用 rsync 复制，按校验和逐文件比对 0 差异；Qdrant 的稀疏文件复制后仍是稀疏文件 |
| 服务就绪 | backend、iot-mcp、Qdrant、retrieval-models 均为 healthy，retrieval-models 在容器内使用 GPU（RTX 3060 Laptop）；在 Windows 上访问 8000、9000、6333、9010、8070、8474 端口均返回 HTTP 200 |
| 发行版重启 | WSL 空闲时停止发行版，再次启动后 systemd 拉起 dockerd，16 个容器自动恢复；backend、iot-mcp、Qdrant、MQTT 和 retrieval-models 本次启动后的日志中没有错误 |
| 按需启动 | `%USERPROFILE%\.wslconfig` 设置 `[general] instanceIdleTimeout=-1` 后，启动命令退出 75 秒后发行版仍在运行（原来约 10 秒就停止）；执行 `wsl --shutdown` 后全部停止，再运行 `wsl docker compose … ps`，18 秒内返回，16 个容器已自动启动 |
| Compose 机群 9 台 | 随 dockerd 同时启动，全部连上 MQTT；没有看门狗复位、断电重启或 panic |
| 业务数据 | 三个 SQLite 库都能以只读方式打开：对话 76、记忆 134、诊断记录 58、控制命令 42 |
| 外部 API | 在 iot-mcp 容器内访问 DashScope（Embedding）和 DeepSeek（诊断模型）的接口地址，均有 HTTP 响应 |
| 时钟 | WSL 与 Windows 时钟相差在 0.25 秒以内；Windows 对 `ntp.aliyun.com` 单次采样偏差 +0.24 秒，都小于平台的 5 秒容差 |

六种修复动作的浏览器测试原来直接调用 Windows 上的 `docker`，现在 PATH 中没有 `docker.exe` 时改用 `wsl --exec docker`。已单独验证这种调用能原样传递多行代码、空格和 JSON 参数，仓库目录映射为 `/mnt/d/last-work`；类型检查、lint 和格式检查通过。这次没有重跑完整的浏览器测试，因为它会调用付费模型。

## 2026-11-26 验证结果（Docker Desktop 重装后）

Docker Desktop 由 4.92.0（管理员安装）卸载后重装为 4.100.1（按用户安装）。卸载程序删除了 `%APPDATA%\Docker\settings-store.json`，其中记录的数据盘位置 `D:\DockerDesktopWSL` 随之丢失；新版本在默认位置新建了空数据盘，镜像、容器和数据卷因此看似全部消失。原数据盘 `D:\DockerDesktopWSL\disk\docker_data.vhdx` 并未删除。先备份该文件，再在 `settings-store.json` 中把 `CustomWslDistroDir` 设回 `D:\DockerDesktopWSL` 并重启，原有镜像、数据卷和 16 个容器全部恢复，无需重建镜像或重新导入知识库。

| 检查 | 结果 |
| --- | --- |
| 服务就绪 | backend、iot-mcp、retrieval-models（CUDA、离线缓存）、Qdrant、Toxiproxy、OTA 与同源代理 `/api/backend/ready` 均为 HTTP 200 |
| 运行中容器与 compose 配置 | `docker compose --dry-run ... up -d --remove-orphans` 显示无需重建 |
| Compose 机群 9 台 | 同时启动，各启动一次，无误报看门狗；esp32-08 按设计进入看门狗演练 |
| MCP 注册 | `bootstrap_local_mcp.py` 连接成功，19 个工具，按策略启用 17 个 |
| 真实历史查询、知识检索、澄清及刷新恢复 | 1 通过 |
| 真实知识文档上传、替换、删除 | 1 通过，API、Qwen、hash 三套索引同步 |
| 六种修复动作浏览器端到端测试 | 5 通过、1 跳过（`reconnect_wifi`）；其中 3 项首轮因主机时钟偏差判为 `inconclusive`，校时后重跑通过，见下文 |
| MCP 测试 | 308 通过 |
| 后端测试（一次性容器） | 163 通过、1 跳过 |
| 前端单元测试、类型检查、lint | 60 通过；类型检查与 lint 通过 |

回答改为 Markdown 渲染（d6d22fd）后，模型回答中的表格同样带“有效样本数”表头，`iot-live.spec.ts` 的表头断言匹配到两个元素而失败。断言现已限定在工具结果面板内，“引用来源”断言也限定在 `search_knowledge` 卡片内。

`reconnect_mqtt`、`calibrate_sensor`、`set_reporting_interval` 三项均收到设备回执 `applied`，但观察窗口内没有记录到任何状态证据。原因是主机时钟比标准时间慢 5.5 秒（Windows Time 服务未运行，对 `ntp.aliyun.com` 实测 +5.518 s），Docker 虚拟机沿用主机时钟，而 QEMU 固件通过 SNTP 对时，设备时间戳因此超前平台 5.5 秒。`iot_control` 丢弃超前 5 秒以上的状态样本，三项验证均判为 `inconclusive`。重启和升级两项通过，是因为设备重启后 SNTP 尚未对时，首条状态不带时间戳，平台按接收时间记录。

校时后（Windows Time 服务已运行并设为自动启动），主机和 iot-mcp 容器对 `ntp.aliyun.com` 的偏差均在 0.011 秒以内，设备上报的时间戳比 Broker 接收时间早约 35 毫秒。三项重跑全部通过，用时 6.0 分钟，验证结果均为 `succeeded`：`reconnect_mqtt`（`CMD_20261126_B00784C7`）、`calibrate_sensor`（`CMD_20261126_61C76537`）、`set_reporting_interval`（`CMD_20261126_DD2788DE`），设备回执时间比平台记录早 0.10～0.15 秒。平台丢弃超前样本的 5 秒容差保持不变。两轮的临时设备在测试后已从设备表和 Broker 的 retained 消息中清除，诊断与命令记录保留。

## 2026-11-12 验证结果（QEMU 真实固件）

设备端换成 QEMU 中运行的 xiaoyi-node 固件（ESP-IDF v5.5.4）后重新联调。

| 检查 | 结果 |
| --- | --- |
| 六种修复动作浏览器端到端测试 | 5 通过、1 跳过（`reconnect_wifi`，QEMU 无 WiFi 射频），约 10.4 分钟 |
| 固件编译 | QEMU 与 Wokwi 两个变体均编译通过，0 警告；Wokwi 变体未在 Wokwi 中运行 |
| `restart_device` | 回执 `applied`，重启后 `reset_reason=SW`，持久会话 `session_present=1` |
| OTA 1.3.1 → 1.4.0 | 下载 601 KB 写入 `ota_1`，重启后连上 Broker 即确认有效 |
| OTA 回滚 1.4.0 → 1.4.1-rc1 | 自检失败并 `abort()`，引导程序回滚到 1.4.0，上报 `panic_reset` 与 `ota_rollback` 两条故障 |
| `inject_fault` panic | `reset_reason=PANIC`，core dump 摘要含任务 `panic_drill`、`EXCCAUSE 29` 与回溯 |
| `inject_fault` watchdog_reset | `reset_reason=TASK_WDT`，故障含 panic 原因“IDLE0 (CPU 0) 未按时喂狗”与回溯 |
| Compose 机群 9 台 | 全部在线；esp32-04 堆泄漏、esp32-08 看门狗崩溃循环、esp32-09 传感器失效、esp32-10 每 4 分钟断开重连均真实发生 |
| MCP 测试 | 288 通过 |

## 2026-11-12 运维问题复现（记忆种子来源）

为整理记忆种子（`packages/backend/seed/ops_memories.json`），在 QEMU 中用 `OPS_*` 临时设备逐一复现能出现的运维问题。每台设备单独使用一个 Toxiproxy 代理。故障来源只有三种：Toxiproxy 网络故障、固件 `inject_fault` 演练、真实的 Broker 或电源操作。诊断和命令都通过 IoT MCP 下发，没有伪造回执。下表的诊断与命令记录保留在平台库中，可以按 ID 查询。

| 问题 | 设备 | 处置与结果 |
| --- | --- | --- |
| 升级 1.4.0 后看门狗崩溃循环 | OPS_WDT | `rollback_firmware` 回到 1.3.1，验证成功（`CMD_20261112_454D1E30`） |
| 出厂固件看门狗崩溃循环 | OPS_WDT2 | 另一分区没有旧固件，回退被拒绝。在线时下发升级，下载中途被复位打断。改在设备刚复位时下发，升级成功（`CMD_20261112_EA436C63`，回执约 43 秒） |
| 1.2.0 慢速内存泄漏（约 51 B/s） | OPS_LEAK | 重启只能推迟；升级到 1.3.1 后堆内存保持平稳 |
| 传感器读取超时 | OPS_SENSOR | 校准后恢复，重新上电后复发，升级后解决 |
| 升级到不存在的版本 9.9.9 | OPS_OTA | 设备日志显示 HTTP 404，回执 `ESP_FAIL` |
| 候选版本 1.4.1-rc1 自检失败 | OPS_OTA | 引导程序自动回滚，升级命令验证失败 |
| 单次 StoreProhibited panic | OPS_OTA | 只诊断不处置，设备自行恢复 |
| 上行中断 / 断电 2 分钟 | OPS_NET | 离线期间的命令在平台记为超时，恢复后被设备执行 |
| 链路每 4 分钟被对端断开 | ESP32_10 | `reconnect_mqtt` 回执成功，但验证失败，需要交给网络侧处理 |
| 4–8 秒延迟导致 `No PING_RESP` | OPS_LAT | 新动作 `set_mqtt_keepalive` 把 Keep Alive 从 10 秒改为 60 秒，之后不再出现 |
| 两台设备使用同一 ID | OPS_DUP | 3 分钟内重连 12 次，Broker 日志显示 `session taken over`，在现场停用重复设备 |
| 上报间隔 300 秒导致误判离线 | OPS_INT | `set_reporting_interval` 改回 30 秒 |
| 以太网节点执行 `reconnect_wifi` | OPS_INT | 只能重启网口，验证结果不明 |
| Broker 停机 2 分钟 | 全机群 | Broker 恢复后 27 个客户端会话全部恢复 |

复现过程中修复了以下问题：

- 升级命令的回执超时延长到 300 秒，其余动作仍是 30 秒。
- 以太网节点不再沿用旧的 RSSI 和 WiFi 状态。
- OTA 下载中断后，写了一半的分区不再作为 `rollback_version` 上报。
- 诊断规则不再把普通的“MQTT + 超时”当作 Keep Alive 问题，同时补充了看门狗、panic、内存不足和传感器读取失败的规则。
- 平台收到长度为 0 的 retained 清除消息时不再报错。

新增修复动作 `set_mqtt_keepalive`（低风险）和 `rollback_firmware`（高风险，仅当状态带 `rollback_version` 时可用），协议见 [设备协议](device-protocol.md)。复现结束时 MCP 测试 308 项通过，后端测试 161 项通过、1 项跳过。

### Wokwi 复现

WiFi 断开原因码和 NTC 开路/短路只能在 Wokwi 中复现。场景配置在 `packages/esp32-node/wokwi/`（见 [ESP32 设备仿真](../packages/esp32-node/README.md)），在 VS Code 的 Wokwi 扩展中运行，设备 ID 为 `ESP32_06`。串口通过 RFC2217 开放在本机 4000 端口，可以用脚本直接读取。

| 场景 | 设备表现 | 平台诊断与处置 |
| --- | --- | --- |
| `ntc-open`（GPIO34 接 GND） | 每 10 秒报 `NTC reading at rail (raw=0)`，`sensor_valid=false`，上报 `sensor_read_failed` | `DIA_20261112_B614B370` 判定 NTC 开路/短路；`calibrate_sensor`（`CMD_20261112_5129ACAF`）回执 failed |
| `ntc-short`（GPIO34 接 3V3） | 每 10 秒报 `raw=4095` | `DIA_20261112_B433C8A8` 判定 ADC 读数触顶；`calibrate_sensor`（`CMD_20261112_2F95C6A3`）回执 failed |
| `no-ap`（SSID 为 `Wokwi-MISSING`） | 串口报 `reason=201 (NO_AP_FOUND), rssi=-128`，重试间隔翻倍到 32 秒封顶；平台只收到遗嘱 `client_lost` | 修正前 `DIA_20261112_7FAEDB06` 无法判断；修正后 `DIA_20261112_4547EAA1` 判定 WiFi/MQTT 连接未建立，提示查串口原因码 |

Wokwi 复现中修复了三个问题：

- 固件原来没等 DHCP 分到 IP 就连接 MQTT，第一次连接因 DNS 失败（getaddrinfo 202）报错。现在最多等 30 秒 IP。
- 传感器失效后固件不再上报温度，平台却一直沿用上一次的读数。现在 `sensor_valid=false` 时温度清空。
- 设备离线后，平台还保留着断线前的“WiFi/MQTT 已连接”，误导了诊断。现在离线状态把 MQTT 记为断开、WiFi 记为未知，RSSI 保留最后一次读数。

Wokwi 上报的 RSSI 会在 -69 到 -98 dBm 之间自行波动。这是仿真器的行为，不能据此判断信号弱。复现结果已写入记忆种子：原来两条待确认经验已转为确认，并链接到三条 Wokwi 案例。

### RAG 评测集

`packages/mcp-services/evals/rag_router.jsonl` 已改为 21 条用例，相关文档指向新的官方文档 ID。用例中的日志取自真实固件和 Mosquitto 的输出，覆盖 Keep Alive、对端重置、认证、看门狗、panic、堆内存、OTA 回滚、SNTP、WiFi 原因码和 ADC 校准。确定性档位（hash embedding + weighted 重排，不调用模型）的结果如下：

| 指标 | 结果 |
| --- | --- |
| 命中率 / recall@5 / MRR | 0.95 / 0.71 / 0.52 |
| 路由准确率 / 来源选择准确率 | 1.0 / 0.95 |
| 诊断类型 / 诊断名称准确率 | 1.0 / 1.0 |

为让评测符合真实日志，诊断规则做了三处修正：

- `Connection reset by peer` 不再被当作设备复位。
- Mosquitto 的 `has exceeded timeout` 归为 Keep Alive 超时。
- 新增“新固件自检失败已回滚”规则，放在 panic 规则之前。

路由原型补充了 PINGRESP、TLS、panic、回滚、HTTP 404 和 SNTP 等词。在 `packages/mcp-services` 中运行评测：先用 `python scripts/ingest_recommended_documents.py --database <临时库>` 导入文档，再执行 `python scripts/evaluate_rag.py --database <临时库>`。

## 2026-10-08 验证结果

本轮恢复既有 Docker 服务与宿主机前端，刷新 MCP 工具目录，使用已配置的真实聊天/诊断模型和检索服务完成联调。六种动作分别使用独立临时模拟设备，未操作既有机群设备。

| 检查 | 结果 |
| --- | --- |
| 六种修复动作浏览器端到端测试 | 6 通过，约 21 分钟，包含模型请求与完整观察窗口 |
| `reconnect_mqtt` | 设备回执 `applied`、投递 `device_acked`、验证 `succeeded` |
| `reconnect_wifi` | 设备回执 `applied`、投递 `device_acked`、验证 `succeeded` |
| `calibrate_sensor` | 设备回执 `applied`、投递 `device_acked`、验证 `succeeded` |
| `set_reporting_interval` | `seconds=3`，设备状态确认 3 秒，最终验证 `succeeded` |
| `restart_device` | 审批前无命令；页面批准后执行，运行时长降低，最终验证 `succeeded` |
| `update_firmware` | 审批前无命令；页面批准后执行，目标版本 `1.3.9`，最终验证 `succeeded` |
| 高风险审批卡片刷新恢复 | 两项均显示“设备已恢复，验证通过”，批准按钮不再出现 |
| 真实历史查询、知识检索、澄清及刷新恢复 | 1 通过 |
| 真实知识文档上传、替换、删除 | 1 通过，API/Qwen/hash 三套索引同步，临时文档已删除 |
| 基础聊天浏览器流程 | 1 通过，使用模拟网络 |
| 前端单元测试 | 55 通过 |
| 后端审批、诊断关联、工具执行、结果状态和能力路由测试 | 独立 Docker 测试容器内 20 通过 |
| MCP 控制、验收、模拟器、工具 schema 与参数校验测试 | 75 通过 |
| 前端类型检查、lint、生产构建 | 通过 |
| 前端、后端 `/ready`、MCP `/ready`、同源代理 `/api/backend/ready` | 均为 HTTP 200 |

历史查询首次刷新检查受到同账号另一联调进程新建对话的影响。测试已改为给自身对话设置唯一名称，并在刷新后明确重新选择该对话；重新运行通过。

本机验证证据保存在 `output/integration-20261008/`：`action-evidence.json` 包含六个命令、诊断关联与运行工具事件；六张按动作命名的 PNG 包含工具详情或已恢复的审批卡片。前端保留六个“2026-10-08 联调验证”对话供查看。该输出目录属于本机产物，不提交到 Git。

验证范围为真实软件服务与模拟设备的端到端链路。固件升级在模拟器中更新版本字段，传感器校准更新模拟状态；真实 ESP32 固件的命令执行、物理校准与 OTA 镜像下载安装仍需硬件验收。

## 2026-10-07 验证结果

| 检查 | 结果 |
| --- | --- |
| 前端单元回归 | 54 通过 |
| 后端完整回归 | 158 通过，1 跳过 |
| MCP 完整回归 | 263 通过 |
| 浏览器基础聊天流程 | 1 通过 |
| 真实 IoT / 知识文档浏览器联调 | 2 通过 |
| 前端类型检查、lint、生产构建 | 通过 |
| 历史温度查询 | 返回 12 个节点；表格、有效样本数和刷新恢复通过 |
| 真实检索切换 | API、本地 Qwen、hash/weighted、API 恢复四种路径通过 |
| 临时知识文档新增、同 ID 替换、删除 | 三套内容与向量索引均同步；测试文档已清理 |

检索异常通过独立验证进程内的 HTTP 调用拦截模拟，正常 API、本地模型与 Qdrant 均实际调用；未关闭或修改共享服务的网络。验证对话保留在当前项目中，可查看查询和引用结果。
