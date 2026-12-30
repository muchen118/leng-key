# 冷key

冷key = 自建 Android keybox 密钥池 + 手机自动同步模块。

- `pool.py` / `site/` / `.github/workflows/keypool.yml`：密钥池，每 3 小时自动收集、验证、排序并发布三绿 key。
- `module/`：Magisk / KernelSU / APatch 模块 `Keybox Auto Sync`（v1.0.10），自动从本池（或 lonixbox / rawbin / kp-keybox）拉取并校验 keybox，写入 OhMyKeymint / CustomMyKeymint / Tricky Store / TEESimulator；详见 [`module/README.md`](module/README.md)。
- 手机模块默认池地址：`https://raw.githubusercontent.com/muchen118/leng-key/main/site/latest.json`

## 许可证

MIT，见 [LICENSE](LICENSE)。

---

# KeyPool —— 自建 keybox 密钥池

把各公开源的 keybox 收集起来，逐份验证、去重、排序，然后发布成自己的
`catalog.json` / `latest.json` / `keys/*.xml`，手机端模块只认你自己这个池。

它只是“收集 + 验证 + 排序 + 发布”，不能凭空签发新硬件 key。

## 每份 keybox 做了什么检查

1. 是合法 `<AndroidAttestation>` XML：有 `NumberOfKeyboxes`、`<Key>` 块、私钥
2. **g1 证书链**：叶子 → 中间 → 根逐级验签，根自签，且根必须是 Google 官方根
   （`Key Attestation CA1` / `CA2` / `CA3` / `f92009e853b6b045`）
3. **g2 吊销**：叶证书序列号不在 Google 官方吊销列表里
   （`https://android.googleapis.com/attestation/status`，拉不到时用上次缓存）
4. **g3 有效期**：`notBefore <= 现在 < notAfter`
5. 三个都对才是 `three_green`（三绿）

额外信息：

- 老格式（静态 keybox）从 `1.3.6.1.4.1.11129.2.1.17` 扩展解析 attestation
- RKP 新格式从 `1.3.6.1.4.1.11129.2.1.30` 扩展解 CBOR map：
  - `3` = 厂商（OnePlus / Xiaomi / nubia / realme …）
  - `5.1` = `APPROVED` / `NOT_APPROVED`，`5.6` = `PHONE` / `TABLET`
  - `1` = 本批次签发数量，`7` = 日期（YYYYMMDD），`8` = 颜色
- 同一把 key（叶子序列号相同，只是换行 / 来源不同）会合并成一条，`sources` 里列出所有来源

## 数据源

| 名称 | 说明 |
|---|---|
| `lonix` | `lonixbox.xyz/kb` 的 `latest.json` + `history.json`，更新快，带 SHA-256 |
| `rawbin` | `rawbin.dpejoh.com/catalog`，TAKR 镜像，带混淆编码 |
| `kp` | `kp-keybox` GitHub 多机型仓库，按机型匹配 |
| `yuri` | `Yurii0307/yurikey` 的单个 key（通常较旧，常已过期） |

可用 `--sources lonix,rawbin,kp,yuri` 只启用其中几个。

## 输出文件

| 文件 | 内容 |
|---|---|
| `site/latest.json` | 当前最优的一份：三绿优先 → RKP 优先 → 到期最晚，含下载 `url` 和 `sha256` |
| `site/vendors/<厂商>.json` | 每个厂商各一份最佳 key（同样格式），如 `vendors/oneplus.json`、`vendors/xiaomi.json` |
| `site/vendors/index.json` | 当前池里实际有哪些厂商的索引，手机端可据此跳过不存在的厂商文件 |
| `site/green.jsonl` | 全部三绿 key，一行一个 JSON，供不认识的机型随机挑 |
| `site/status.json` | 精简状态表：按叶证书序列号列出 `status`（`OK` / `REVOKED` / `UNKNOWN`）、`three_green`、`expires`，供手机端模块核对当前 key |
| `site/catalog.json` | 全部有效 key 的列表 + 统计 + 各自的 g1/g2/g3、厂商、到期时间、来源 |
| `site/keys/<id>.xml` | 具体的 keybox 文件，`<id>` 是 SHA-256 前 10 位 |
| `site/rejected.json` | 淘汰的候选及原因、采集阶段的错误 |

## 本地运行

需要 Python 3.11+ 和 `cryptography`：

```powershell
pip install cryptography
cd keypool
python pool.py build --out site --base-url "https://raw.githubusercontent.com/<你>/<仓库>/main/site"
```

常用参数：

```powershell
python pool.py build --out site --crl-file status.json     # 用本地吊销列表（离线/测试）
python pool.py build --out site --crl-url cache            # 只用缓存的吊销列表
python pool.py build --out site --sources lonix,rawbin     # 只启用部分源
python pool.py build --out site --cache .cache --jobs 8    # 缓存目录 / 并发
```

`fake_crl.json` 是本地测试用的假吊销列表（把 `7D87C760...` 标成 REVOKED，可看到该 key 变 `g2=false`）。

## 部署到 GitHub（自动更新）

1. 在 GitHub 新建一个公开仓库（比如 `keypool`），把本目录（`pool.py`、`README.md`、`.github/`、`.gitignore`）推到 `main` 分支
2. 仓库 `Settings → Actions → General → Workflow permissions` 选 **Read and write permissions**（工作流里已写了 `permissions: contents: write`，保险起见确认一下）
3. `.github/workflows/keypool.yml` 会每 3 小时（UTC）自动跑一次，也可以到 `Actions → keypool → Run workflow` 手动触发
4. 跑完后仓库里的 `site/` 就会更新，`latest.json` 地址是：
   `https://raw.githubusercontent.com/<你>/<仓库>/main/site/latest.json`

如果你把 `keypool` 放在别的仓库的子目录里，把 workflow 里的 `site` 改成 `keypool/site`，`--base-url` 也要带上 `keypool`。

注意：GitHub 的定时任务可能延迟几分钟到几十分钟；raw.githubusercontent.com 有约 5 分钟缓存。

## 给手机模块用

在 `Keybox Auto Sync` 模块的 `/data/adb/kbauto/config` 里加一行：

```sh
POOL_LATEST_URL=https://raw.githubusercontent.com/<你>/<仓库>/main/site/latest.json
```

模块会优先从你的池拉 `latest.json`，下载对应 `keys/xxx.xml`，再校验 SHA-256、XML 合法性、序列号是否吊销，然后照常写入 Tricky Store / TEESimulator / OhMyKeymint。

按机型选 key（模块 `PREFER_VENDOR=1`，默认开）：

- 模块用 `ro.product.manufacturer` / `ro.product.brand` 生成厂商 slug（并带常见别名，如 Redmi/POCO→xiaomi、Lenovo/Moto→motorola），先试 `vendors/<slug>.json`
- 命中就装这个厂商的三绿最佳 key（如 OnePlus 设备装 `vendors/oneplus.json`）
- 没命中（不认识的机型）就从 `green.jsonl` 里随机挑 `POOL_RANDOM_PICK`（默认 3）把三绿 key 依次尝试
- 都失败才退回 `latest.json`，再不行用 lonixbox / rawbin / kp-keybox

手机连不上 `android.googleapis.com`（Google 吊销列表）时，模块会改读池子的 `status.json`：
当前 key 的序列号被标成 `REVOKED`，或 `OK` 但 `three_green=false`，就主动换一把三绿 key。
自建池地址直连失败时，模块会依次尝试配置文件里 `POOL_MIRRORS` 的镜像前缀（默认 4 个 GitHub 加速）。
选中 key 的厂商与本机 `ro.product.manufacturer` 不一致时，日志/`--status` 会给提示，不改系统属性。

## 注意

- 公开 RKP key 寿命很短（几天到几周），随时可能被 Google 吊销；池能做的就是每 3 小时重新验证、淘汰被吊销的、换上到期更晚的
- 池只按“验证通过 + 三绿 + RKP + 到期晚”排序，不代表设备指纹等其他环境项也一定过
- 三绿取决于 Google 服务端，最终以 Key Attestation 应用为准
