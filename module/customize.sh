#!/system/bin/sh

ui_print "- 安装 Keybox Auto Sync"

mkdir -p /data/adb/kbauto/backups /data/adb/kbauto/work 2>/dev/null
chmod 700 /data/adb/kbauto /data/adb/kbauto/backups /data/adb/kbauto/work 2>/dev/null

if [ ! -f /data/adb/kbauto/config ]; then
  cat > /data/adb/kbauto/config <<'EOF'
# Keybox Auto Sync 配置（保存后下次运行生效）
# 数据源开关
SRC_LONIX=1
SRC_RAWIN=1
SRC_KP=1
# 自建密钥池：填 latest.json 地址后优先从你的池拉取（留空 = 不用）
SRC_POOL=1
POOL_LATEST_URL=https://raw.githubusercontent.com/muchen118/leng-key/main/site/latest.json
# 自建池镜像前缀（直连 raw.githubusercontent.com 失败时依次走这些 GitHub 加速；留空 = 只直连）
POOL_MIRRORS="https://gh-proxy.com/ https://gh-proxy.org/ https://githubproxy.cc/ https://gh.llkk.cc/"
# raw.githubusercontent.com 地址优先走镜像（1=镜像优先，失败再直连；0=先直连）
POOL_MIRROR_FIRST=1
# 池 status.json 缓存分钟数（0=每次都重新下载）
POOL_STATUS_TTL_MIN=60
# 用自建池 status.json 检查当前 key 是否已吊销/掉三绿（手机连不上 Google 吊销列表时有用）
CHECK_POOL_STATUS=1
# Tricky Store: 自动把新装的第三方应用加进 target.txt（1=开，0=关）
TS_AUTO_TARGET=1
# 当前 key 失效且替换失败时，提前重试的间隔（分钟）
RETRY_MIN=5
# 本地最多缓存几把校验通过的 key（断网/源全挂时兜底）
CACHE_KEEP=8
# 1 = 网络源全失败时用本地缓存兜底
CACHE_FALLBACK=1
# 换 key 成功/失败时发状态栏通知
NOTIFY=1
# 自建池 status.json 超过多少小时未更新就警告
POOL_STALE_HOURS=24
# 按当前机型厂商优先选 key；不认识的机型从三绿里随机挑
PREFER_VENDOR=1
# 随机挑几把三绿候选（按顺序尝试）
POOL_RANDOM_PICK=3
# 是否用 Google 吊销列表检查 DeviceID
CHECK_CRL=1
# 到期前多少小时就提前换新
MARGIN_HOURS=12
# 1 = 优先选叶证书带 O=TEE 的链，没有再退回其它 RKP 链
PREFER_TEE=1
# 写入目标: auto | ts | teesim | omk
TARGET=auto
# 每个目标保留几份备份
KEEP_BACKUPS=5
# 后台检查间隔（分钟）
INTERVAL_MIN=30
EOF
  chmod 600 /data/adb/kbauto/config
fi

if [ -d /data/adb/tricky_store ] || [ -d /data/adb/modules/tricky_store ] || [ -d /data/adb/modules/teesimulator-rs ] || [ -d /data/adb/modules/tricky_store_oss ]; then
  ui_print "- 检测到 Tricky Store / TEESimulator-RS"
fi
if [ -d /data/adb/teesim ] || [ -d /data/adb/modules/teesim ]; then
  ui_print "- 检测到 TEESimulator"
fi
if [ -d /data/adb/omk ] || [ -d /data/misc/keystore/omk ] || [ -d /data/adb/modules/oh_my_keymint ] || [ -d /data/adb/modules/custom_my_keymint ]; then
  ui_print "- 检测到 OhMyKeymint / CustomMyKeymint"
fi

chmod 755 "$MODPATH/bin/kbauto.sh" "$MODPATH/action.sh" "$MODPATH/service.sh" "$MODPATH/uninstall.sh" 2>/dev/null

# 刷完立刻在后台执行一次同步，不用重启也不用点“操作”
if [ "${BOOTMODE:-true}" != false ] && [ -f "$MODPATH/bin/kbauto.sh" ]; then
  ( sh "$MODPATH/bin/kbauto.sh" </dev/null >/dev/null 2>&1 & ) 2>/dev/null
  ui_print "- 已在后台自动同步 keybox，无需点“操作”"
fi
ui_print "- 开机后后台每 30 分钟自动检查一次（日志 /data/adb/kbauto/kbauto.log）"
