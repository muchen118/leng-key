# Keybox Auto Sync (v1.0.10)

Root 后自动追新 keybox 的 Magisk / KernelSU / APatch 模块：定期从多个社区源挑一份**未过期、未被吊销**的 keybox，校验后写入 Tricky Store / TEESimulator / OhMyKeymint，写坏自动回滚。

## 支持的后端（自动探测）

| 后端 | 写入路径 |
|---|---|
| Tricky Store / TEESimulator-RS | `/data/adb/tricky_store/keybox.xml` |
| TEESimulator | `/data/adb/teesim/keybox.xml` |
| OhMyKeymint / CustomMyKeymint | 优先调它的 `keymint --webui-install-keybox`（自动找热更新二进制 `/data/adb/omk/keymint`、模块根目录或 `libs/<abi>/keymint`），否则写 `/data/misc/keystore/omk/keybox.xml`（及 `/data/adb/omk/omkdata/keybox.xml`），再 touch `/data/adb/omk/restart.keymint` 并等待 keymint 重启回来 |

说明：CustomMyKeymint 与 OhMyKeymint 共用 `oh_my_keymint` 模块 ID、`/data/adb/omk` 状态目录和 `/data/misc/keystore/omk/keybox.xml`。它自己的 keymint 会 watch `keybox.xml` 自动重载，本模块写完后仍会触发一次重启确保立即生效；如果 `/data/misc/keystore/omk/keybox_strongbox.xml` 存在（独立 StrongBox keybox），本模块不动它。

Tricky Store 同样支持热更新：本模块写好 `/data/adb/tricky_store/keybox.xml` 后配置立即生效，不用重启。并且当 `TS_AUTO_TARGET=1`（默认）时，每次检查都会把当前已装的第三方应用以及 `com.google.android.gms`、`com.android.vending` 等补进 `/data/adb/tricky_store/target.txt`（保留原有条目、注释和 `!`/`?` 后缀，改前备份到 `backups/ts-target-*.txt`），这样新下载的软件下次检查时也会自动套用当前 keybox。

至少装一个后端再刷本模块。多个后端同时存在时会全部写入（`TARGET=auto`）。

## 数据源（按优先级）

1. **自建池**（可选，填 `POOL_LATEST_URL` 后启用）：读你自己部署的池。先读 `vendors/index.json` 看池里实际有哪些厂商，再用 `ro.product.manufacturer/brand` 匹配 `vendors/<厂商>.json`（三绿、RKP 优先、到期最晚的同厂商 key），池里没有的厂商直接跳过、不再白等 404；没命中就从 `green.jsonl`（全部三绿 key）里随机挑几把；都失败再用 `latest.json`。`raw.githubusercontent.com` 地址默认先走 `POOL_MIRRORS` 里的 GitHub 加速镜像、失败再直连；还会读池子的 `status.json`（默认缓存 `POOL_STATUS_TTL_MIN` 分钟）核对当前 key 是否已被吊销或掉三绿，避免手机连不上 Google 吊销列表时一直用坏 key
2. **lonixbox**（`lonixbox.xyz/kb`）：`latest.json` + `history.json`，目前更新最快，带 SHA-256
3. **TAKR 镜像**（`rawbin.dpejoh.com/catalog`）：过滤 `rkp=true`、未 `revoked`、未 `softbanned`，按到期时间倒序
4. **kp-keybox**（GitHub 多机型仓库，带 gh-proxy 加速线路）：按机型匹配

另外会用 Google 官方吊销列表（`android.googleapis.com/attestation/status`）核对候选和当前 keybox 的叶证书序列号；拉不到时自动跳过，30 分钟内不重试。

## 每份候选的校验

- 是合法 `<AndroidAttestation>`，含 `NumberOfKeyboxes`、至少 2 张证书、含私钥
- 未过期（按源给的到期时间，UTC）
- 元数据带 SHA-256 时必须一致
- 序列号不在 Google 吊销列表
- 第一轮只收叶证书带 `O=TEE` 的链（避开会被 Maple 等检测器报“非 TEE 链”的 5 证 RKP 链），第一轮全失败才放宽

## 同步策略

- 开机 30 秒后跑一次，之后每 `INTERVAL_MIN`（默认 30）分钟检查一次
- 当前 keybox 被跟踪、未过期、未吊销、距到期超过 `MARGIN_HOURS` → 什么都不做（不下载也不换）
- 使用 Tricky Store 时，即使 key 不需要更换，每次检查也会维护 `target.txt`（把新装应用补进去）；刚装的应用最多等下一次检查（默认 30 分钟），想立刻生效可点“操作”或运行脚本
- **主动换新**：当前 key 在自建池 `status.json` 里被标成 `REVOKED` / `SUSPENDED`，或 `OK` 但 `three_green=false`（例如已过期）时，不等临期也立刻换（允许换成到期更早的三绿 key）
- **本地缓存兜底**：每次安装成功的 key 会缓存到 `/data/adb/kbauto/cache/`（默认保留最近 `CACHE_KEEP` 把）；网络源全部失败或候选都没通过校验时，自动从本地缓存里挑一把可用 key 顶上
- **失效快速重试**：当前 key 已失效但没换成（断网/写入失败）时写 `/data/adb/kbauto/retry`，后台循环改成每 `RETRY_MIN`（默认 5）分钟重试一次，换好后恢复 `INTERVAL_MIN`
- **提醒**：换 key 成功/失败会发状态栏通知（失败通知 30 分钟内不重复）；`status.json` 超过 `POOL_STALE_HOURS`（默认 24）小时未更新、或当前 key 距到期不足 24 小时、或正在等待重试，日志/`--status` 会提示
- 否则按优先级逐个尝试候选，选中第一个通过全部校验的；写入前备份到 `/data/adb/kbauto/backups/`（保留最近 `KEEP_BACKUPS` 份）
- 换新只接受“到期时间比当前更晚”的候选（被吊销 / 过期 / `--force` 除外）
- 选中的 key 厂商与本机 `ro.product.manufacturer` 不一致时，日志/状态里会给出提示（不改系统属性；想让指纹厂商一致可把 PIF 的厂商设成该 key 的厂商）
- 写入失败或 keymint 重启失败 → 回滚旧文件，状态不变

## 使用

- **刷入即用**：`customize.sh` 刷完会在后台立刻同步一次，不用重启也不用点按钮；开机后 `service.sh` 在系统启动完成后 30 秒自动同步一次，之后每 `INTERVAL_MIN`（默认 30）分钟检查一次
- **模块页“操作”按钮**（可选）：只是手动触发一次，显示状态 → 立即同步 → 再显示状态
- 终端命令（root）：

```sh
sh /data/adb/modules/kb_auto_sync/bin/kbauto.sh            # 正常同步
sh /data/adb/modules/kb_auto_sync/bin/kbauto.sh --status   # 查看状态
sh /data/adb/modules/kb_auto_sync/bin/kbauto.sh --force    # 强制换一份不同的
sh /data/adb/modules/kb_auto_sync/bin/kbauto.sh --rollback # 回滚到最近备份
```

- 日志：`/data/adb/kbauto/kbauto.log`；状态：`/data/adb/kbauto/state`

## 配置 `/data/adb/kbauto/config`

| 键 | 默认 | 说明 |
|---|---|---|
| `SRC_LONIX` | 1 | 启用 lonixbox 源 |
| `SRC_RAWIN` | 1 | 启用 rawbin(TAKR 镜像) 源 |
| `SRC_KP` | 1 | 启用 kp-keybox 源 |
| `SRC_POOL` | 1 | 启用自建密钥池源（填了 `POOL_LATEST_URL` 才生效） |
| `POOL_LATEST_URL` | `https://raw.githubusercontent.com/muchen118/leng-key/main/site/latest.json` | 自建池 `latest.json` 地址；新装的默认配置已填好，换池时改这里 |
| `POOL_MIRRORS` | 4 个 GitHub 加速前缀 | 自建池直连失败时依次尝试的镜像前缀，空格分隔；留空 = 只直连 |
| `POOL_MIRROR_FIRST` | 1 | `raw.githubusercontent.com` / `github.com` 地址优先走镜像，失败再直连；0 = 先直连再走镜像 |
| `POOL_STATUS_TTL_MIN` | 60 | 自建池 `status.json` 缓存分钟数，期间直接用本地缓存；0 = 每次都重新下载 |
| `CHECK_POOL_STATUS` | 1 | 用自建池 `status.json` 检查当前 key 是否被吊销/掉三绿，是就主动更换 |
| `TS_AUTO_TARGET` | 1 | Tricky Store：1 = 自动把新装第三方应用/GMS/Play 商店加进 `target.txt`；0 = 不碰 |
| `RETRY_MIN` | 5 | 当前 key 失效且替换失败时的重试间隔（分钟） |
| `CACHE_KEEP` | 8 | 本地缓存多少把校验通过的 key |
| `CACHE_FALLBACK` | 1 | 1 = 网络源全失败时用本地缓存兜底；0 = 不用 |
| `NOTIFY` | 1 | 换 key 成功/失败时发状态栏通知 |
| `POOL_STALE_HOURS` | 24 | 自建池 `status.json` 多少小时未更新就警告 |
| `PREFER_VENDOR` | 1 | 1 = 按当前机型厂商优先选 key，不认识的机型从三绿里随机挑；0 = 只用 `latest.json` |
| `POOL_RANDOM_PICK` | 3 | 不认识的机型一次随机挑几把三绿候选（按顺序试到通过为止） |
| `CHECK_CRL` | 1 | 用 Google 吊销列表检查序列号 |
| `MARGIN_HOURS` | 12 | 到期前多少小时提前换新，0 关闭 |
| `PREFER_TEE` | 1 | 1 = 优先 `O=TEE` 叶证书；0 = 不挑 |
| `TARGET` | auto | `auto` / `ts` / `teesim` / `omk` |
| `KEEP_BACKUPS` | 5 | 每个目标保留备份份数 |
| `INTERVAL_MIN` | 30 | 后台检查间隔（分钟） |

改完保存即生效（下一次检查），不用重启。

## 注意

- keybox 只是“没被 Google 吊销的泄露件”，公开源的 key 随时可能被 softban / 吊销，本模块能做的只是及时换成新的；能否三绿最终取决于 Google 和你的系统环境（指纹、bootloader 状态等）。
- 换 keybox 后个别应用可能需要重新登录。
- 卸载本模块会删除 `/data/adb/kbauto`（含备份和日志），当前 keybox 文件保留不动。
