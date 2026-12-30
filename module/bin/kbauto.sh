#!/system/bin/sh
# Keybox Auto Sync - 自动拉取并安装最新的有效 keybox
# 用法: sh kbauto.sh [--force] [--status] [--rollback]

MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR=.
MODDIR=${MODDIR%/*}

DATA=/data/adb/kbauto
CONF=$DATA/config
STATE=$DATA/state
LOG=$DATA/kbauto.log
BAK=$DATA/backups
WORK=$DATA/work
CACHE_DIR=$DATA/cache
RETRY_FILE=$DATA/retry

TS_FILE=/data/adb/tricky_store/keybox.xml
TEESIM_FILE=/data/adb/teesim/keybox.xml
OMK_MISC=/data/misc/keystore/omk/keybox.xml
OMK_DATA=/data/adb/omk/omkdata/keybox.xml

LONIX_BASE=https://lonixbox.xyz/kb
RAWIN_BASE=https://rawbin.dpejoh.com
KP_REPOS="https://raw.githubusercontent.com/wangyishanjiadao/kp-keybox/main https://raw.githubusercontent.com/brunorezende923758934-coder/kp-keybox/main"
KP_PROXIES="https://gh-proxy.com/ https://gh-proxy.org/ https://githubproxy.cc/ https://gh.llkk.cc/"
CRL_URL=https://android.googleapis.com/attestation/status
CRL_MAX_AGE=21600

# rawbin.dpejoh.com 的混淆表（与它的官方脚本一致）
S1='PD94bWwgdmVyc2lvj0iMSIBNZGuzRLTKCEtXakH6r3ex5YAFJhO18+UoQnspq'
S2='vWGFVYOt8pPw0BshKj+3lydrmciS5UCxgnXfkMa/LEbDJH1oqz67uTINA2RQ9'

PATH=/data/adb/magisk:/data/adb/ksu/bin:/data/adb/ap/bin:/system/bin:/system/xbin:/vendor/bin:$PATH

FORCE=0
MODE=sync
for a in "$@"; do
  case "$a" in
    --force|-f) FORCE=1 ;;
    --status) MODE=status ;;
    --rollback) MODE=rollback ;;
  esac
done

mkdir -p "$DATA" "$BAK" "$WORK" "$CACHE_DIR" 2>/dev/null
chmod 700 "$DATA" "$BAK" "$WORK" "$CACHE_DIR" 2>/dev/null

# ---------- 配置 ----------
# 自建池镜像前缀（直连失败时依次尝试；留空 = 只直连）
POOL_MIRRORS="https://gh-proxy.com/ https://gh-proxy.org/ https://githubproxy.cc/ https://gh.llkk.cc/"
# 自建池地址是 raw.githubusercontent.com 时优先走镜像（1=镜像优先，失败再直连；0=先直连）
POOL_MIRROR_FIRST=1
# 池 status.json 缓存分钟数（0=每次都重新下载）
POOL_STATUS_TTL_MIN=60
# 手机连不上 Google 吊销列表时，用自建池 status.json 判断当前 key 是否已失效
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
[ -f "$CONF" ] && . "$CONF"
: "${SRC_LONIX:=1}"
: "${SRC_RAWIN:=1}"
: "${SRC_KP:=1}"
: "${SRC_POOL:=1}"
: "${POOL_LATEST_URL:=}"
: "${PREFER_VENDOR:=1}"
: "${POOL_RANDOM_PICK:=3}"
: "${CHECK_CRL:=1}"
: "${MARGIN_HOURS:=12}"
: "${PREFER_TEE:=1}"
: "${TARGET:=auto}"
: "${KEEP_BACKUPS:=5}"
: "${INTERVAL_MIN:=30}"

# ---------- 小工具 ----------
log() {
  printf '%s %s\n' "$(date -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$LOG" 2>/dev/null
  printf '%s\n' "$*"
}

rotate_log() {
  [ -f "$LOG" ] || return 0
  _sz=$(wc -c < "$LOG" 2>/dev/null)
  case "$_sz" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$_sz" -gt 300000 ]; then
    tail -n 400 "$LOG" > "$LOG.tmp" 2>/dev/null && mv -f "$LOG.tmp" "$LOG"
  fi
}

numgt() { awk -v a="$1" -v b="$2" 'BEGIN{exit !((a+0)>(b+0))}'; }

norm12() { printf '%s' "$1" | tr -cd '0-9' | cut -c1-12; }

fmt12() {
  e=$1
  printf '%s-%s-%s %s:%s' "$(printf '%s' "$e" | cut -c1-4)" "$(printf '%s' "$e" | cut -c5-6)" "$(printf '%s' "$e" | cut -c7-8)" "$(printf '%s' "$e" | cut -c9-10)" "$(printf '%s' "$e" | cut -c11-12)"
}

epoch_of() {
  _s=$(date -u -d "$(fmt12 "$1"):00" +%s 2>/dev/null)
  case "$_s" in ''|*[!0-9]*) _s=$(busybox date -u -d "$(fmt12 "$1"):00" +%s 2>/dev/null) ;; esac
  case "$_s" in ''|*[!0-9]*) _s="" ;; esac
  printf '%s' "$_s"
}

dl_t() {
  _url=$1
  _out=$2
  _mt=${3:-25}
  [ -n "$_url" ] || return 1
  rm -f "$_out"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --connect-timeout 5 --max-time "$_mt" "$_url" -o "$_out" 2>/dev/null
  elif command -v wget >/dev/null 2>&1; then
    wget -q -T "$_mt" -O "$_out" "$_url" 2>/dev/null
  elif command -v busybox >/dev/null 2>&1; then
    busybox wget -q -T "$_mt" -O "$_out" "$_url" 2>/dev/null
  else
    toybox wget -q -O "$_out" "$_url" 2>/dev/null
  fi
  [ -s "$_out" ]
}

dl() { dl_t "$1" "$2" 25; }

json_str() {
  sed -n 's/.*"'"$1"'": *"\([^"]*\)".*/\1/p' "$2" 2>/dev/null | head -n 1
}

dev_vendor() {
  _dv=$(getprop ro.product.manufacturer 2>/dev/null)
  [ -n "$_dv" ] || _dv=$(getprop ro.product.brand 2>/dev/null)
  printf '%s' "$_dv" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9'
}

vendor_warn() {
  [ -n "$1" ] || return 0
  _vw_dev=$(dev_vendor)
  [ -n "$_vw_dev" ] || return 0
  _vw_key=$(printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9')
  [ -n "$_vw_key" ] || return 0
  [ "$_vw_key" = "$_vw_dev" ] && return 0
  log "提示：key 厂商 $1 与本机 $_vw_dev 不一致（不影响三绿；可把 PIF/系统厂商设为 $1 保持一致）"
}

iso_epoch() {
  _ie=$(printf '%s' "$1" | sed 's/T/ /;s/Z$//')
  case "$_ie" in ????-??-??*) [ "${#_ie}" -ge 19 ] || return 1 ;; *) return 1 ;; esac
  _is=$(date -u -d "$_ie" +%s 2>/dev/null)
  case "$_is" in ''|*[!0-9]*) _is=$(busybox date -u -d "$_ie" +%s 2>/dev/null) ;; esac
  case "$_is" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$_is"
}

notify() {
  [ "${NOTIFY:-1}" = 1 ] || return 0
  command -v cmd >/dev/null 2>&1 || return 0
  cmd notification post -S bigtext -t "Keybox Auto Sync" kbauto "$*" >/dev/null 2>&1
}

notify_fail() {
  [ "${NOTIFY:-1}" = 1 ] || return 0
  _nf_now=$(date -u +%s 2>/dev/null)
  _nf_ts=$(cat "$DATA/notify.fail.ts" 2>/dev/null)
  case "$_nf_ts" in ''|*[!0-9]*) _nf_ts=0 ;; esac
  if [ -n "$_nf_now" ] && [ $((_nf_now - _nf_ts)) -lt 1800 ]; then return 0; fi
  date -u +%s > "$DATA/notify.fail.ts" 2>/dev/null
  notify "$1"
}

pool_base() {
  printf '%s' "${POOL_LATEST_URL%/*}"
}

# 自建池专用下载：先直连，失败再依次走镜像前缀（GitHub 加速）
dl_pool() {
  _dp_url=$1
  _dp_out=$2
  _dp_to=${3:-15}
  [ -n "$_dp_url" ] || return 1
  _dp_mf=0
  case "$_dp_url" in
    https://raw.githubusercontent.com/*|https://github.com/*) _dp_mf=${POOL_MIRROR_FIRST:-1} ;;
  esac
  if [ "$_dp_mf" = 1 ]; then
    for _dp_p in $POOL_MIRRORS; do
      [ -n "$_dp_p" ] || continue
      if dl_t "${_dp_p}${_dp_url}" "$_dp_out" "$_dp_to"; then
        log "  （已走镜像 ${_dp_p}）"
        return 0
      fi
    done
    dl_t "$_dp_url" "$_dp_out" "$_dp_to" && return 0
    return 1
  fi
  if dl_t "$_dp_url" "$_dp_out" "$_dp_to"; then return 0; fi
  for _dp_p in $POOL_MIRRORS; do
    [ -n "$_dp_p" ] || continue
    if dl_t "${_dp_p}${_dp_url}" "$_dp_out" "$_dp_to"; then
      log "  （直连失败，已走镜像 ${_dp_p}）"
      return 0
    fi
  done
  return 1
}

# ---------- keybox 校验 ----------
validate_xml() {
  f=$1
  [ -s "$f" ] || return 1
  grep -q '<AndroidAttestation' "$f" 2>/dev/null || return 1
  grep -q '<NumberOfKeyboxes' "$f" 2>/dev/null || return 1
  n=$(grep -c 'BEGIN CERTIFICATE' "$f" 2>/dev/null)
  [ "${n:-0}" -ge 2 ] || return 1
  grep -q 'BEGIN PRIVATE KEY' "$f" 2>/dev/null \
    || grep -q 'BEGIN EC PRIVATE KEY' "$f" 2>/dev/null \
    || grep -q 'BEGIN RSA PRIVATE KEY' "$f" 2>/dev/null \
    || return 1
  return 0
}

leaf_has_tee() {
  awk '/-----BEGIN CERTIFICATE-----/{f=1;next} /-----END CERTIFICATE-----/{if(f)exit} f{gsub(/[ \t\r]/,"");printf "%s",$0}' "$1" 2>/dev/null \
    | base64 -d 2>/dev/null | grep -a -q 'TEE'
}

device_id() {
  sed -n 's/.*DeviceID="\([^"]*\)".*/\1/p' "$1" 2>/dev/null | head -n 1
}

# 从叶证书 DER 中解析序列号（用于对照 Google 吊销列表）
leaf_serial() {
  leaf_b64() { awk '/-----BEGIN CERTIFICATE-----/{f=1;next} /-----END CERTIFICATE-----/{if(f)exit} f{gsub(/[ \t\r]/,"");printf "%s",$0}' "$1" 2>/dev/null; }
  leaf_b64 "$1" | base64 -d 2>/dev/null | od -An -tx1 -v 2>/dev/null | awk '
    function hd(c){ return index("0123456789abcdef", tolower(c)) - 1 }
    function h2d(s,   i, v){ v = 0; for (i = 1; i <= length(s); i++) v = v * 16 + hd(substr(s, i, 1)); return v }
    function tlv(   b, n){
      TG = h2d(substr(H, P * 2 - 1, 2)); P++
      b = h2d(substr(H, P * 2 - 1, 2)); P++
      if (b < 128) { TL = b } else { n = b - 128; TL = h2d(substr(H, P * 2 - 1, n * 2)); P += n }
      TV = P; P = P + TL
    }
    { H = H $0 }
    END {
      gsub(/[ \t\r\n]/, "", H)
      if (length(H) < 40) exit 1
      P = 1; tlv(); if (TG != 48) exit 1
      P = TV; tlv(); if (TG != 48) exit 1
      P = TV; tlv()
      if (TG == 160) tlv()
      if (TG != 2) exit 1
      s = substr(H, TV * 2 - 1, TL * 2)
      sub(/^0+/, "", s)
      if (s == "") s = "0"
      print toupper(s)
    }' 2>/dev/null
}

# ---------- 吊销列表 ----------
crl_prepare() {
  [ "$CHECK_CRL" = 1 ] || return 1
  CRL_FILE=$DATA/status.json
  _now=$(date -u +%s 2>/dev/null)
  case "$_now" in ''|*[!0-9]*) return 1 ;; esac
  _ts=$(cat "$DATA/status.ts" 2>/dev/null)
  case "$_ts" in ''|*[!0-9]*) _ts=0 ;; esac
  _age=$((_now - _ts))
  if [ -s "$CRL_FILE" ] && [ "$_age" -ge 0 ] && [ "$_age" -lt "$CRL_MAX_AGE" ]; then
    return 0
  fi
  # 上次拉取失败过：30 分钟内不再重试
  _fts=$(cat "$DATA/status.fail.ts" 2>/dev/null)
  case "$_fts" in ''|*[!0-9]*) _fts=0 ;; esac
  _fage=$((_now - _fts))
  if [ "$_fage" -ge 0 ] && [ "$_fage" -lt 1800 ]; then
    [ -s "$CRL_FILE" ] && return 0
    return 1
  fi
  if dl_t "$CRL_URL" "$WORK/status.tmp" 10; then
    mv -f "$WORK/status.tmp" "$CRL_FILE"
    date -u +%s > "$DATA/status.ts" 2>/dev/null
    rm -f "$DATA/status.fail.ts"
    return 0
  fi
  rm -f "$WORK/status.tmp"
  date -u +%s > "$DATA/status.fail.ts" 2>/dev/null
  [ -s "$CRL_FILE" ]
}

crl_revoked() {
  _s=$1
  [ -n "$_s" ] && [ -s "${CRL_FILE:-$DATA/status.json}" ] || return 1
  case "$_s" in *[!0-9a-fA-F]*) return 1 ;; esac
  _u=$(printf '%s' "$_s" | tr 'a-f' 'A-F')
  _u2=$(printf '%s' "$_u" | sed 's/^0*//')
  for _k in "$_u" "$_u2"; do
    [ -n "$_k" ] || continue
    if grep -Eq "\"$_k\":\{[^}]*\"status\":\"(REVOKED|SUSPENDED)\"" "${CRL_FILE:-$DATA/status.json}" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

# 查自建池的 status.json：当前序列号是否已被吊销 / 掉了三绿
pool_status_bad() {
  [ "$SRC_POOL" = 1 ] || return 1
  [ -n "$POOL_LATEST_URL" ] || return 1
  [ -n "$ST_SER" ] || return 1
  _ps_cache=$DATA/pool_status.json
  _ps_ts=$DATA/pool_status.ts
  _ps_use=""
  _ps_state=0
  _ps_now=$(date -u +%s 2>/dev/null)
  _ps_ttl=${POOL_STATUS_TTL_MIN:-60}
  case "$_ps_ttl" in ''|*[!0-9]*) _ps_ttl=60 ;; esac
  if [ -s "$_ps_cache" ]; then
    _ps_use=$_ps_cache
    _ps_have=$(cat "$_ps_ts" 2>/dev/null)
    case "$_ps_have" in ''|*[!0-9]*) _ps_have=0 ;; esac
    if [ "$_ps_ttl" -gt 0 ] && [ -n "$_ps_now" ] && [ $((_ps_now - _ps_have)) -ge 0 ] && [ $((_ps_now - _ps_have)) -lt $((_ps_ttl * 60)) ]; then
      _ps_state=2
    else
      _ps_state=1
    fi
  fi
  if [ "$_ps_state" != 2 ]; then
    _pb=$(pool_base)
    if dl_pool "$_pb/status.json" "$WORK/pool_status.json" 12; then
      cp -f "$WORK/pool_status.json" "$_ps_cache" 2>/dev/null
      date -u +%s > "$_ps_ts" 2>/dev/null
      chmod 600 "$_ps_cache" "$_ps_ts" 2>/dev/null
      _ps_use=$_ps_cache
    elif [ "$_ps_state" = 1 ]; then
      log "自建池状态：拉取失败，继续用旧缓存"
      _ps_use=$_ps_cache
    fi
  fi
  [ -n "$_ps_use" ] && [ -s "$_ps_use" ] || return 1
  _ps_gen=$(sed -n 's/.*"generated_at":"\([^"]*\)".*/\1/p' "$_ps_use" 2>/dev/null | head -n 1)
  _ps_ge=$(iso_epoch "$_ps_gen")
  if [ -n "$_ps_ge" ] && [ -n "$_ps_now" ]; then
    _ps_ageh=$(( (_ps_now - _ps_ge) / 3600 ))
    _ps_stale_h=${POOL_STALE_HOURS:-24}
    case "$_ps_stale_h" in ''|*[!0-9]*) _ps_stale_h=24 ;; esac
    if [ "$_ps_ageh" -ge "$_ps_stale_h" ]; then
      log "警告：自建池 status.json 约 ${_ps_ageh} 小时未更新（检查 GitHub Actions 是否正常）"
    fi
  fi
  _ps_u=$(printf '%s' "$ST_SER" | tr 'a-f' 'A-F')
  _ps_u2=$(printf '%s' "$_ps_u" | sed 's/^0*//')
  _ps_ent=""
  for _ps_k in "$_ps_u" "$_ps_u2"; do
    [ -n "$_ps_k" ] || continue
    _ps_ent=$(sed -n 's/.*"'"$_ps_k"'":{\([^}]*\)}.*/\1/p' "$_ps_use" 2>/dev/null | head -n 1)
    [ -n "$_ps_ent" ] && break
  done
  [ -n "$_ps_ent" ] || return 1
  case "$_ps_ent" in
    *'"status":"REVOKED"'*|*'"status":"SUSPENDED"'*)
      log "自建池状态：序列号 $_ps_u 已被 Google 吊销"
      return 0 ;;
  esac
  case "$_ps_ent" in
    *'"status":"OK"'*)
      case "$_ps_ent" in
        *'"three_green":false'*)
          log "自建池状态：序列号 $_ps_u 已不是三绿"
          return 0 ;;
      esac
      ;;
  esac
  return 1
}

# ---------- 写入目标 ----------
detect_targets() {
  T_LIST=""
  case "$TARGET" in
    auto)
      if [ -d /data/adb/tricky_store ] || [ -d /data/adb/modules/tricky_store ] || [ -d /data/adb/modules_update/tricky_store ] \
        || [ -d /data/adb/modules/teesimulator-rs ] || [ -d /data/adb/modules_update/teesimulator-rs ] \
        || [ -d /data/adb/modules/tricky_store_oss ] || [ -d /data/adb/modules_update/tricky_store_oss ] \
        || [ -d /data/adb/modules/trickystoreoss ] || [ -d /data/adb/modules_update/trickystoreoss ]; then
        T_LIST="$T_LIST ts"
      fi
      if [ -d /data/adb/teesim ] || [ -d /data/adb/modules/teesim ]; then
        T_LIST="$T_LIST teesim"
      fi
      if [ -d /data/adb/omk ] || [ -d /data/misc/keystore/omk ] \
        || [ -d /data/adb/modules/oh_my_keymint ] || [ -d /data/adb/modules_update/oh_my_keymint ] \
        || [ -d /data/adb/modules/custom_my_keymint ] || [ -d /data/adb/modules_update/custom_my_keymint ]; then
        T_LIST="$T_LIST omk"
      fi
      ;;
    ts|teesim|omk) T_LIST="$TARGET" ;;
    *) T_LIST="" ;;
  esac
  T_LIST=$(printf '%s' "$T_LIST" | sed 's/^ *//;s/ *$//')
}

target_file() {
  case "$1" in
    ts) printf '%s' "$TS_FILE" ;;
    teesim) printf '%s' "$TEESIM_FILE" ;;
    omk) printf '%s' "$OMK_MISC" ;;
  esac
}

# Tricky Store: 把已装的第三方应用和 GMS/Play 商店补进 target.txt，让新装应用也自动套用当前 key
ts_target_sync() {
  [ "${TS_AUTO_TARGET:-1}" = 1 ] || return 0
  case " $T_LIST " in *" ts "*) ;; *) return 0 ;; esac
  [ -d /data/adb/tricky_store ] || return 0
  _tt=/data/adb/tricky_store/target.txt
  pm list packages -3 2>/dev/null | sed 's/^package://' | tr -d '\r' | sort -u > "$WORK/ts_list.txt"
  [ -s "$WORK/ts_list.txt" ] || return 0
  pm list packages 2>/dev/null | sed 's/^package://' | tr -d '\r' | sort -u > "$WORK/ts_all.txt"
  for _gp in com.google.android.gms com.google.android.gms.unstable com.android.vending; do
    grep -Fxq "$_gp" "$WORK/ts_all.txt" && printf '%s\n' "$_gp" >> "$WORK/ts_list.txt"
  done
  sort -u -o "$WORK/ts_list.txt" "$WORK/ts_list.txt"
  : > "$WORK/ts_have.txt"
  if [ -f "$_tt" ]; then
    sed 's/[ \t\r]*$//;s/^[ \t]*//' "$_tt" 2>/dev/null | grep -v '^#' | grep -v '^$' | sed 's/[!?]$//' | grep -v '^$' | sort -u > "$WORK/ts_have.txt"
  fi
  if [ -s "$WORK/ts_have.txt" ]; then
    grep -Fxv -f "$WORK/ts_have.txt" "$WORK/ts_list.txt" > "$WORK/ts_add.txt"
  else
    cp -f "$WORK/ts_list.txt" "$WORK/ts_add.txt"
  fi
  [ -s "$WORK/ts_add.txt" ] || return 0
  if [ -f "$_tt" ]; then
    _tb="$BAK/ts-target-$(date +%Y%m%d-%H%M%S).txt"
    cp -f "$_tt" "$_tb" 2>/dev/null
    _tn=$(ls "$BAK/ts-target-"*.txt 2>/dev/null | wc -l)
    _tk=${KEEP_BACKUPS:-5}
    [ "$_tn" -gt "$_tk" ] && ls -t "$BAK/ts-target-"*.txt 2>/dev/null | tail -n +$((_tk + 1)) | while IFS= read -r _to; do rm -f "$_to"; done
  else
    printf '# Tricky Store target.txt（由 Keybox Auto Sync 自动维护）\n' > "$_tt"
  fi
  if [ -s "$_tt" ] && [ -n "$(tail -c 1 "$_tt" 2>/dev/null)" ]; then
    printf '\n' >> "$_tt"
  fi
  cat "$WORK/ts_add.txt" >> "$_tt"
  chown 0:0 "$_tt" 2>/dev/null
  chmod 600 "$_tt" 2>/dev/null
  _tan=$(wc -l < "$WORK/ts_add.txt" 2>/dev/null | tr -d ' ')
  log "TS target: 自动添加了 ${_tan:-0} 个应用（立即生效）"
}

omk_bin() {
  # 顺序与 OhMyKeymint / CustomMyKeymint 的 daemon 里 find_module_keymint 一致
  for c in \
    /data/adb/omk/keymint \
    /data/adb/modules/oh_my_keymint/keymint \
    /data/adb/modules/oh_my_keymint/libs/arm64-v8a/keymint \
    /data/adb/modules/oh_my_keymint/libs/x86_64/keymint \
    /data/adb/modules/custom_my_keymint/keymint \
    /data/adb/modules/custom_my_keymint/libs/arm64-v8a/keymint \
    /data/adb/modules/custom_my_keymint/libs/x86_64/keymint \
    /data/adb/modules_update/oh_my_keymint/keymint \
    /data/adb/modules_update/oh_my_keymint/libs/arm64-v8a/keymint \
    /data/adb/modules_update/oh_my_keymint/libs/x86_64/keymint \
    /data/adb/modules_update/custom_my_keymint/keymint \
    /data/adb/modules_update/custom_my_keymint/libs/arm64-v8a/keymint \
    /data/adb/modules_update/custom_my_keymint/libs/x86_64/keymint; do
    [ -x "$c" ] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

backup_one() {
  _t=$1
  _f=$2
  mkdir -p "$BAK" 2>/dev/null
  _b="$BAK/${_t}-$(date +%Y%m%d-%H%M%S).xml"
  cp -f "$_f" "$_b" 2>/dev/null || return 0
  _keep=${KEEP_BACKUPS:-5}
  _n=$(ls "$BAK/${_t}-"*.xml 2>/dev/null | wc -l)
  if [ "$_n" -gt "$_keep" ]; then
    ls -t "$BAK/${_t}-"*.xml 2>/dev/null | tail -n +$((_keep + 1)) | while IFS= read -r _old; do rm -f "$_old"; done
  fi
}

load_state() {
  ST_VER=""; ST_SRC=""; ST_EXP=""; ST_SHA=""; ST_SER=""; ST_DID=""; ST_VENDOR=""; ST_TARGETS=""; ST_INSTALLED=""
  [ -f "$STATE" ] && . "$STATE"
}

save_state() {
  {
    printf "ST_VER='%s'\n" "$(printf '%s' "$CHOSEN_VER" | tr -d "'")"
    printf "ST_SRC='%s'\n" "$(printf '%s' "$CHOSEN_SRC" | tr -d "'")"
    printf "ST_EXP='%s'\n" "$CHOSEN_EXP"
    printf "ST_SHA='%s'\n" "$CHOSEN_SHA"
    printf "ST_SER='%s'\n" "$(printf '%s' "$CHOSEN_SER" | tr -d "'")"
    printf "ST_DID='%s'\n" "$(printf '%s' "$CHOSEN_DID" | tr -d "'")"
    printf "ST_VENDOR='%s'\n" "$(printf '%s' "$CHOSEN_VENDOR" | tr -d "'")"
    printf "ST_TARGETS='%s'\n" "$(printf '%s' "$T_LIST" | tr ' ' ',')"
    printf "ST_INSTALLED='%s'\n" "$(date -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
  } > "$STATE.tmp" && mv -f "$STATE.tmp" "$STATE"
  chmod 600 "$STATE" 2>/dev/null
}

# ---------- 候选来源 ----------
gather_lonix() {
  [ "$SRC_LONIX" = 1 ] || return 0
  _ok=0
  if dl "$LONIX_BASE/latest.json" "$WORK/lonix_latest.json"; then
    lv=$(json_str version "$WORK/lonix_latest.json")
    lu=$(json_str url "$WORK/lonix_latest.json")
    lh=$(json_str sha256 "$WORK/lonix_latest.json")
    le=$(norm12 "$(json_str expires "$WORK/lonix_latest.json")")
    if [ -n "$lv" ] && [ -n "$lu" ] && [ -n "$le" ]; then
      printf '%s|lonix|%s|plain|%s|%s\n' "$le" "$lv" "$lu" "$lh" >> "$WORK/c_lonix"
      log "源 lonix: latest=$lv 到期 $(fmt12 "$le") UTC"
      numgt "$le" "$NOW12" && _ok=1
    fi
  else
    log "源 lonix: latest.json 拉取失败"
  fi
  if [ "$_ok" = 0 ]; then
    if dl "$LONIX_BASE/history.json" "$WORK/lonix_history.json"; then
      awk '
        function val(s){ sub(/^[^:]*: */,"",s); sub(/^"/,"",s); sub(/",?[ \r]*$/,"",s); return s }
        /^      "version":/ { v=val($0); next }
        /^      "file":/    { f=val($0); next }
        /^      "sha256":/  { h=val($0); next }
        /^      "expires":/ { e=val($0); if (v!="" && f!="" && h!="" && e!="") { print e "|" v "|" f "|" h; v=f=h=e="" } }
      ' "$WORK/lonix_history.json" 2>/dev/null | head -n 8 | while IFS='|' read -r ev evr ef eh; do
        e12=$(norm12 "$ev")
        [ -n "$e12" ] || continue
        printf '%s|lonix|%s|plain|%s/%s|%s\n' "$e12" "$evr" "$LONIX_BASE" "$ef" "$eh" >> "$WORK/c_lonix"
      done
      log "源 lonix: 已取历史列表兜底"
    fi
  fi
}

gather_pool() {
  [ "$SRC_POOL" = 1 ] || return 0
  [ -n "$POOL_LATEST_URL" ] || return 0
  _pp_base=$(pool_base)
  _pp_got=0
  _pp_hit=""
  _pp_idx="$WORK/pool_vendors_index.json"
  _pp_has_idx=0
  if dl_pool "$_pp_base/vendors/index.json" "$_pp_idx" 10; then
    _pp_has_idx=1
  fi
  if [ "${PREFER_VENDOR:-1}" = 1 ]; then
    for _pp_vs in $(vendor_slugs | awk '!a[$0]++'); do
      if [ "$_pp_has_idx" = 1 ] && ! grep -Fq "$_pp_vs" "$_pp_idx" 2>/dev/null; then
        continue
      fi
      if dl_pool "$_pp_base/vendors/$_pp_vs.json" "$WORK/pool_vendor.json" 12; then
        _pp_v=$(json_str version "$WORK/pool_vendor.json")
        if _pool_emit "$WORK/pool_vendor.json" "$_pp_vs/$_pp_v" 1; then
          _pp_got=1
          _pp_hit=$_pp_vs
          log "源自建池: 命中厂商 $_pp_vs（$_pp_v）"
          break
        fi
      fi
    done
    if [ -z "$_pp_hit" ] && dl_pool "$_pp_base/green.jsonl" "$WORK/pool_green.jsonl" 15; then
      _pp_n=$(wc -l < "$WORK/pool_green.jsonl" 2>/dev/null)
      if [ "${_pp_n:-0}" -gt 0 ]; then
        awk -v seed="$(date +%s)$$" 'BEGIN{srand(seed)} {print rand() "\t" $0}' "$WORK/pool_green.jsonl" \
          | sort -n | cut -f2- > "$WORK/pool_green_shuf"
        _pp_rc=0
        while IFS= read -r _pp_line; do
          _pp_id=$(printf '%s' "$_pp_line" | sed -n 's/.*"id": *"\([^"]*\)".*/\1/p')
          _pp_u=$(printf '%s' "$_pp_line" | sed -n 's/.*"url": *"\([^"]*\)".*/\1/p')
          _pp_h=$(printf '%s' "$_pp_line" | sed -n 's/.*"sha256": *"\([^"]*\)".*/\1/p')
          _pp_e=$(norm12 "$(printf '%s' "$_pp_line" | sed -n 's/.*"expires": *"\([^"]*\)".*/\1/p')")
          _pp_vend=$(printf '%s' "$_pp_line" | sed -n 's/.*"vendor": *"\([^"]*\)".*/\1/p')
          [ -n "$_pp_h" ] && [ -n "$_pp_vend" ] && printf '%s|%s\n' "$_pp_h" "$_pp_vend" >> "$WORK/pool_meta"
          [ -n "$_pp_u" ] && [ -n "$_pp_e" ] || continue
          [ -n "$ST_SHA" ] && [ "$_pp_h" = "$ST_SHA" ] && continue
          printf '%s|pool|random/%s|plain|%s|%s|1\n' "$_pp_e" "$_pp_id" "$_pp_u" "$_pp_h" >> "$WORK/c_lonix"
          _pp_rc=$((_pp_rc + 1))
          [ "$_pp_rc" -ge "${POOL_RANDOM_PICK:-3}" ] && break
        done < "$WORK/pool_green_shuf"
        if [ "$_pp_rc" -gt 0 ]; then
          _pp_got=1
          log "源自建池: 没命中厂商，从 $_pp_n 把三绿里随机挑了 $_pp_rc 把"
        fi
      fi
    fi
  fi
  if dl_pool "$POOL_LATEST_URL" "$WORK/pool_latest.json" 15; then
    _pp_v=$(json_str version "$WORK/pool_latest.json")
    if _pool_emit "$WORK/pool_latest.json" "latest/$_pp_v" ""; then
      _pp_got=1
      [ -n "$_pp_hit" ] || log "源自建池: latest=$_pp_v"
    fi
  fi
  [ "$_pp_got" = 1 ] || log "源自建池: 拉取失败"
}

# 把一份池子 JSON（latest.json / vendors/xxx.json）转成候选行
_pool_emit() {
  _pe_f=$1
  _pe_tag=$2
  _pe_force=$3
  _pe_v=$(json_str version "$_pe_f")
  _pe_u=$(json_str url "$_pe_f")
  _pe_h=$(json_str sha256 "$_pe_f")
  _pe_vend=$(json_str vendor "$_pe_f")
  [ -n "$_pe_vend" ] && [ -n "$_pe_h" ] && printf '%s|%s\n' "$_pe_h" "$_pe_vend" >> "$WORK/pool_meta"
  _pe_e=$(norm12 "$(json_str expires "$_pe_f")")
  [ -n "$_pe_u" ] && [ -n "$_pe_e" ] || return 1
  printf '%s|pool|%s|plain|%s|%s|%s\n' "$_pe_e" "$_pe_tag" "$_pe_u" "$_pe_h" "$_pe_force" >> "$WORK/c_lonix"
  return 0
}

# 按当前设备属性给出可能匹配的厂商 slug（对应池子 vendors/<slug>.json）
vendor_slugs() {
  _vs_p=$(printf '%s %s %s %s' \
    "$(getprop ro.product.manufacturer 2>/dev/null)" \
    "$(getprop ro.product.brand 2>/dev/null)" \
    "$(getprop ro.product.device 2>/dev/null)" \
    "$(getprop ro.product.model 2>/dev/null)" | tr 'A-Z' 'a-z')
  for _vs_k in ro.product.manufacturer ro.product.brand; do
    _vs_v=$(getprop "$_vs_k" 2>/dev/null | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9')
    [ -n "$_vs_v" ] && printf '%s\n' "$_vs_v"
  done
  case "$_vs_p" in *xiaomi*|*redmi*|*poco*|*blackshark*) echo xiaomi ;; esac
  case "$_vs_p" in *oneplus*) echo oneplus ;; esac
  case "$_vs_p" in *realme*) echo realme ;; esac
  case "$_vs_p" in *oppo*) echo oppo ;; esac
  case "$_vs_p" in *vivo*|*iqoo*) echo vivo ;; esac
  case "$_vs_p" in *nubia*|*redmagic*) echo nubia ;; esac
  case "$_vs_p" in *motorola*|*moto*|*lenovo*) echo motorola ;; esac
  case "$_vs_p" in *samsung*) echo samsung ;; esac
  case "$_vs_p" in *google*|*pixel*) echo google ;; esac
  case "$_vs_p" in *sony*) echo sony ;; esac
  case "$_vs_p" in *honor*) echo honor ;; esac
  case "$_vs_p" in *huawei*) echo huawei ;; esac
  case "$_vs_p" in *meizu*) echo meizu ;; esac
  case "$_vs_p" in *zte*) echo zte ;; esac
  case "$_vs_p" in *asus*) echo asus ;; esac
  case "$_vs_p" in *nothing*) echo nothing ;; esac
}

gather_rawin() {
  [ "$SRC_RAWIN" = 1 ] || return 0
  dl "$RAWIN_BASE/catalog" "$WORK/rawin.json" || { log "源 rawin: catalog 拉取失败"; return 0; }
  sed 's/},{/}\n{/g' "$WORK/rawin.json" 2>/dev/null \
    | grep '"rkp":true' | grep '"revoked":false' | grep '"softbanned":false' \
    | while IFS= read -r line; do
        src=$(printf '%s' "$line" | sed -n 's/.*"source":"\([^"]*\)".*/\1/p')
        ver=$(printf '%s' "$line" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')
        exp=$(printf '%s' "$line" | sed -n 's/.*"expires_at":"\([^"]*\)".*/\1/p')
        [ -n "$src" ] && [ -n "$ver" ] && [ -n "$exp" ] || continue
        e12=$(norm12 "$exp")
        [ -n "$e12" ] || continue
        printf '%s|rawin|%s/%s|rawin|%s/key/%s/%s|\n' "$e12" "$src" "$ver" "$RAWIN_BASE" "$src" "$ver" >> "$WORK/c_other"
      done
  _n=$(wc -l < "$WORK/c_other" 2>/dev/null)
  log "源 rawin: ${_n:-0} 个未吊销候选"
}

gather_kp() {
  [ "$SRC_KP" = 1 ] || return 0
  KP_ACTIVE=""
  KP_PREFIX=""
  for repo in $KP_REPOS; do
    for prefix in "" $KP_PROXIES; do
      if dl_t "${prefix}${repo}/index.txt" "$WORK/kp_index.txt" 12; then
        KP_ACTIVE=$repo
        KP_PREFIX=$prefix
        break 2
      fi
    done
  done
  [ -n "$KP_ACTIVE" ] || { log "源 kp: index.txt 拉取失败"; return 0; }
  dev=$(printf '%s %s %s %s' "$(getprop ro.product.manufacturer 2>/dev/null)" "$(getprop ro.product.brand 2>/dev/null)" "$(getprop ro.product.model 2>/dev/null)" "$(getprop ro.product.device 2>/dev/null)" | tr 'A-Z' 'a-z')
  def=$(sed -n 's/^default=//p' "$WORK/kp_index.txt" | head -n 1)
  matched=""
  fallback=""
  while IFS='|' read -r id label aliases keyrel metarel ver exp serial; do
    case "$id" in ''|'#'*) continue ;; esac
    hit=0
    case "$dev" in *"$id"*) hit=1 ;; esac
    if [ "$hit" = 0 ] && [ -n "$aliases" ]; then
      _oifs=$IFS; IFS=,
      for a in $aliases; do
        IFS=$_oifs
        case "$a" in ''|*[!a-z0-9]*) continue ;; esac
        case "$dev" in *"$a"*) hit=1 ;; esac
        [ "$hit" = 1 ] && break
        IFS=,
      done
      IFS=$_oifs
    fi
    if [ "$hit" = 1 ]; then matched="$id|$keyrel|$ver|$exp|$serial"; break; fi
    if [ "$id" = "$def" ]; then fallback="$id|$keyrel|$ver|$exp|$serial"; fi
  done < "$WORK/kp_index.txt"
  row=${matched:-$fallback}
  if [ -n "$row" ]; then
    _oifs=$IFS; IFS='|'
    set -- $row
    IFS=$_oifs
    kid=$1; kkey=$2; kver=$3; kexp=$4; kser=$5
    ke12=$(norm12 "$kexp")
    if [ -n "$kkey" ] && [ -n "$kver" ] && [ -n "$ke12" ]; then
      printf '%s|kp|%s|b64|%s%s|%s\n' "$ke12" "$kver" "${KP_PREFIX}${KP_ACTIVE}/${kkey}" "" >> "$WORK/c_other"
      log "源 kp: 机型 $kid，版本 $kver，到期 $(fmt12 "$ke12") UTC"
    fi
  fi
}

# 把刚安装成功的 key 缓存到本地，断网时兜底
cache_save() {
  mkdir -p "$CACHE_DIR" 2>/dev/null
  chmod 700 "$CACHE_DIR" 2>/dev/null
  [ -n "$CHOSEN_SHA" ] && [ -f "$WORK/chosen.xml" ] || return 0
  cp -f "$WORK/chosen.xml" "$CACHE_DIR/$CHOSEN_SHA.xml" 2>/dev/null || return 0
  {
    printf 'exp=%s\n' "$CHOSEN_EXP"
    printf 'src=%s\n' "$(printf '%s' "$CHOSEN_SRC" | tr -d '\n')"
    printf 'ver=%s\n' "$(printf '%s' "$CHOSEN_VER" | tr -d '\n')"
    printf 'ser=%s\n' "$(printf '%s' "$CHOSEN_SER" | tr -d '\n')"
    printf 'vendor=%s\n' "$(printf '%s' "$CHOSEN_VENDOR" | tr -d '\n')"
  } > "$CACHE_DIR/$CHOSEN_SHA.meta"
  chmod 600 "$CACHE_DIR/$CHOSEN_SHA.xml" "$CACHE_DIR/$CHOSEN_SHA.meta" 2>/dev/null
  _ck=${CACHE_KEEP:-8}
  case "$_ck" in ''|*[!0-9]*) _ck=8 ;; esac
  [ "$_ck" -lt 1 ] && _ck=1
  _cn=$(ls "$CACHE_DIR"/*.xml 2>/dev/null | wc -l)
  if [ "${_cn:-0}" -gt "$_ck" ]; then
    ls -t "$CACHE_DIR"/*.xml 2>/dev/null | tail -n +$((_ck + 1)) | while IFS= read -r _co; do rm -f "$_co" "${_co%.xml}.meta"; done
  fi
}

# 网络源全失败时，把本地缓存转成候选行
gather_cache() {
  [ "${CACHE_FALLBACK:-1}" = 1 ] || return 0
  [ -d "$CACHE_DIR" ] || return 0
  : > "$WORK/c_cache"
  for _cf in "$CACHE_DIR"/*.xml; do
    [ -f "$_cf" ] || continue
    _cs=${_cf##*/}
    _csha=${_cs%.xml}
    _cm=${_cf%.xml}.meta
    _cexp=""; _csrc=cache; _cver=""; _cvend=""
    if [ -f "$_cm" ]; then
      _cexp=$(sed -n 's/^exp=//p' "$_cm" 2>/dev/null | head -n 1)
      _csrc=$(sed -n 's/^src=//p' "$_cm" 2>/dev/null | head -n 1)
      _cver=$(sed -n 's/^ver=//p' "$_cm" 2>/dev/null | head -n 1)
      _cvend=$(sed -n 's/^vendor=//p' "$_cm" 2>/dev/null | head -n 1)
    fi
    [ -n "$_csrc" ] || _csrc=cache
    [ -n "$_cver" ] || _cver=${_csha%"${_csha#??????????}"}
    [ -n "$_cexp" ] || continue
    printf '%s|cache|%s/%s|plain|%s|%s|1|%s\n' "$_cexp" "$_csrc" "$_cver" "$_cf" "$_csha" "$_cvend" >> "$WORK/c_cache"
  done
  [ -s "$WORK/c_cache" ] && sort -t'|' -k1,1r -o "$WORK/c_cache" "$WORK/c_cache"
  _ccn=$(wc -l < "$WORK/c_cache" 2>/dev/null)
  [ "${_ccn:-0}" -gt 0 ] && log "本地缓存兜底: 找到 ${_ccn} 把可用 key"
}

# ---------- 选候选 ----------
try_candidates() {
  pass=$1
  while IFS='|' read -r cexp csrc cver ckind curl_ csha cforce cvend; do
    [ -n "$curl_" ] || continue
    [ -n "$cexp" ] || continue
    if ! numgt "$cexp" "$NOW12"; then
      log "  跳过 $csrc $cver：已过期（$(fmt12 "$cexp")）"
      continue
    fi
    if [ "$cur_bad" = 0 ] && [ "$cforce" != "1" ] && [ -n "$ST_EXP" ] && ! numgt "$cexp" "$ST_EXP"; then
      log "  跳过 $csrc $cver：不比当前的新"
      continue
    fi
    log "  尝试 $csrc $cver（到期 $(fmt12 "$cexp") UTC）"
    _dlok=0
    if [ "$csrc" = "cache" ]; then
      cp -f "$curl_" "$WORK/dl" && _dlok=1
    elif [ "$csrc" = "pool" ]; then
      dl_pool "$curl_" "$WORK/dl" 25 && _dlok=1
    else
      dl "$curl_" "$WORK/dl" && _dlok=1
    fi
    if [ "$_dlok" = 0 ]; then
      log "    下载失败"
      continue
    fi
    case "$ckind" in
      plain) cp -f "$WORK/dl" "$WORK/xml" ;;
      b64)   tr -d ' \t\r\n' < "$WORK/dl" | base64 -d > "$WORK/xml" 2>/dev/null ;;
      rawin) tr "$S2" "$S1" < "$WORK/dl" | tr -d ' \t\r\n' | base64 -d > "$WORK/xml" 2>/dev/null ;;
      *)     continue ;;
    esac
    rm -f "$WORK/dl"
    if ! validate_xml "$WORK/xml"; then
      log "    不是有效的 keybox.xml"
      continue
    fi
    if [ "$pass" = 1 ] && ! leaf_has_tee "$WORK/xml"; then
      log "    叶证书不带 O=TEE（留到第二轮再试）"
      continue
    fi
    got=$(sha256sum "$WORK/xml" 2>/dev/null | awk '{print $1}')
    [ -n "$got" ] || { log "    无法计算 SHA256"; continue; }
    if [ -n "$csha" ] && [ "$got" != "$csha" ]; then
      log "    SHA256 与元数据不符"
      continue
    fi
    if [ -n "$ST_SHA" ] && [ "$got" = "$ST_SHA" ]; then
      log "    与当前 keybox 相同"
      continue
    fi
    did=$(device_id "$WORK/xml")
    ser=$(leaf_serial "$WORK/xml")
    [ -n "$ser" ] || ser=$did
    if [ "$CHECK_CRL" = 1 ] && crl_revoked "$ser"; then
      log "    序列号 $ser 在吊销列表中"
      continue
    fi
    CHOSEN_VENDOR=""
    if [ -n "$cvend" ]; then
      CHOSEN_VENDOR=$cvend
    elif [ -s "$WORK/pool_meta" ]; then
      CHOSEN_VENDOR=$(awk -F'|' -v s="$got" '$1==s{print $2; exit}' "$WORK/pool_meta" 2>/dev/null)
    fi
    cp -f "$WORK/xml" "$WORK/chosen.xml"
    CHOSEN_XML=$WORK/chosen.xml
    CHOSEN_EXP=$cexp
    CHOSEN_SRC=$csrc
    CHOSEN_VER=$cver
    CHOSEN_SHA=$got
    CHOSEN_SER=$ser
    CHOSEN_DID=$did
    return 0
  done < "$WORK/cands"
  return 1
}

# ---------- 安装 ----------
install_omk() {
  OMK_PID_BEFORE=$(pidof keymint 2>/dev/null)
  OBAK=""
  if [ -f "$OMK_MISC" ]; then
    backup_one omk "$OMK_MISC"
    OBAK=$(ls -t "$BAK/omk-"*.xml 2>/dev/null | head -n 1)
  fi
  _installed=0
  _ob=$(omk_bin)
  if [ -n "$_ob" ]; then
    _b64=$(base64 "$CHOSEN_XML" 2>/dev/null | tr -d '\r\n')
    if [ -n "$_b64" ] && "$_ob" --webui-install-keybox "$_b64" >/dev/null 2>&1; then
      _installed=1
    fi
  fi
  if [ "$_installed" = 0 ]; then
    mkdir -p "${OMK_MISC%/*}" 2>/dev/null
    if cp -f "$CHOSEN_XML" "$OMK_MISC.tmp" && mv -f "$OMK_MISC.tmp" "$OMK_MISC"; then
      chown keystore:keystore "$OMK_MISC" 2>/dev/null
      chmod 600 "$OMK_MISC" 2>/dev/null
      _installed=1
    fi
    if [ -d "${OMK_DATA%/*}" ]; then
      cp -f "$CHOSEN_XML" "$OMK_DATA.tmp" && mv -f "$OMK_DATA.tmp" "$OMK_DATA"
      chmod 600 "$OMK_DATA" 2>/dev/null
    fi
  fi
  [ "$_installed" = 1 ] || return 1
  log "已写入 omk: $OMK_MISC"
  return 0
}

install_all() {
  for t in $T_LIST; do
    case "$t" in
      ts|teesim)
        f=$(target_file "$t")
        mkdir -p "${f%/*}" 2>/dev/null
        if [ -f "$f" ]; then backup_one "$t" "$f"; fi
        if cp -f "$CHOSEN_XML" "$f.tmp" && mv -f "$f.tmp" "$f"; then
          chmod 600 "$f" 2>/dev/null
          chown 0:0 "$f" 2>/dev/null
          log "已写入 $t: $f（配置立即生效）"
        else
          log "写入 $t 失败"
          rm -f "$f.tmp"
          return 1
        fi
        ;;
      omk)
        if ! install_omk; then
          log "写入 omk 失败"
          return 1
        fi
        ;;
    esac
  done

  # OMK 需要重启 keymint 生效，失败则回滚
  case " $T_LIST " in
    *" omk "*)
      touch /data/adb/omk/restart.keymint /data/adb/omk/restart.injector 2>/dev/null
      sleep 3
      _alive=0
      _i=0
      while [ "$_i" -lt 15 ]; do
        if pidof keymint >/dev/null 2>&1; then _alive=1; break; fi
        sleep 1
        _i=$((_i + 1))
      done
      if [ -n "$OMK_PID_BEFORE" ] && [ "$_alive" = 0 ]; then
        log "keymint 重启失败，回滚 OMK 旧 keybox"
        if [ -n "$OBAK" ] && [ -f "$OBAK" ]; then
          cp -f "$OBAK" "$OMK_MISC"
          chown keystore:keystore "$OMK_MISC" 2>/dev/null
          chmod 600 "$OMK_MISC" 2>/dev/null
          [ -d "${OMK_DATA%/*}" ] && cp -f "$OBAK" "$OMK_DATA"
          touch /data/adb/omk/restart.keymint /data/adb/omk/restart.injector 2>/dev/null
        fi
        return 1
      fi
      ;;
  esac
  return 0
}

do_rollback() {
  detect_targets
  [ -n "$T_LIST" ] || { log "回滚：未检测到写入目标"; return 1; }
  _any=0
  for t in $T_LIST; do
    src=$(ls -t "$BAK/${t}-"*.xml 2>/dev/null | head -n 1)
    if [ -z "$src" ]; then
      log "回滚：$t 没有备份"
      continue
    fi
    case "$t" in
      ts|teesim)
        f=$(target_file "$t")
        mkdir -p "${f%/*}" 2>/dev/null
        cp -f "$src" "$f" && chmod 600 "$f" 2>/dev/null
        log "回滚 $t <- ${src##*/}"
        _any=1
        ;;
      omk)
        cp -f "$src" "$OMK_MISC" && chown keystore:keystore "$OMK_MISC" 2>/dev/null && chmod 600 "$OMK_MISC" 2>/dev/null
        [ -d "${OMK_DATA%/*}" ] && cp -f "$src" "$OMK_DATA"
        touch /data/adb/omk/restart.keymint /data/adb/omk/restart.injector 2>/dev/null
        log "回滚 omk <- ${src##*/}"
        _any=1
        ;;
    esac
  done
  if [ "$_any" = 1 ]; then rm -f "$STATE"; return 0; fi
  return 1
}

print_status() {
  load_state
  detect_targets
  echo "===== Keybox Auto Sync ====="
  if [ -z "$T_LIST" ]; then
    echo "写入目标: 未检测到（需要 Tricky Store / TEESimulator / OhMyKeymint）"
  else
    echo "写入目标: $(printf '%s' "$T_LIST" | tr ' ' ',')"
  fi
  if [ -z "$ST_SHA" ]; then
    echo "状态: 尚未通过本模块安装过 keybox"
  else
    echo "来源: $ST_SRC"
    echo "版本: $ST_VER"
    _ee=$(epoch_of "$ST_EXP")
    _rem=""
    if [ -n "$_ee" ]; then
      _d=$(( (_ee - $(date -u +%s)) / 3600 ))
      if [ "$_d" -ge 0 ]; then _rem="  （约剩 ${_d} 小时）"; else _rem="  （已过期）"; fi
    fi
    echo "到期: $(fmt12 "$ST_EXP") UTC$_rem"
    if [ -n "$_d" ] && [ "$_d" -ge 0 ] && [ "$_d" -lt 24 ]; then
      echo "提示: 距到期不足 24 小时，下次检查会自动换新"
    fi
    echo "序列号: $ST_SER"
    echo "DeviceID: $ST_DID"
    if [ -n "$ST_VENDOR" ]; then
      _vv=$(dev_vendor)
      _vk=$(printf '%s' "$ST_VENDOR" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9')
      if [ -n "$_vv" ] && [ "$_vk" != "$_vv" ]; then
        echo "厂商: $ST_VENDOR  （与本机 $_vv 不一致，不影响三绿）"
      else
        echo "厂商: $ST_VENDOR"
      fi
    fi
    echo "SHA256: $ST_SHA"
    echo "安装时间: $ST_INSTALLED UTC"
  fi
  if [ -f "$RETRY_FILE" ]; then
    echo "重试: 当前 key 失效且上次替换失败，${RETRY_MIN:-5} 分钟后自动重试"
  fi
  if [ -s "$DATA/pool_status.json" ]; then
    _ss_gen=$(sed -n 's/.*"generated_at":"\([^"]*\)".*/\1/p' "$DATA/pool_status.json" 2>/dev/null | head -n 1)
    _ss_ge=$(iso_epoch "$_ss_gen")
    _ss_now=$(date -u +%s 2>/dev/null)
    if [ -n "$_ss_ge" ] && [ -n "$_ss_now" ]; then
      _ss_h=$(( (_ss_now - _ss_ge) / 3600 ))
      _ss_lim=${POOL_STALE_HOURS:-24}
      case "$_ss_lim" in ''|*[!0-9]*) _ss_lim=24 ;; esac
      if [ "$_ss_h" -ge "$_ss_lim" ]; then
        echo "警告: 自建池 status.json 约 ${_ss_h} 小时未更新（检查 GitHub Actions）"
      fi
    fi
  fi
  for t in $T_LIST; do
    f=$(target_file "$t")
    if [ -f "$f" ]; then
      echo "现有 ${t} 文件: $f  (SHA256 $(sha256sum "$f" 2>/dev/null | awk '{print $1}'))"
    else
      echo "现有 ${t} 文件: 不存在 ($f)"
    fi
  done
  echo "配置: $CONF"
  echo "日志: $LOG"
  [ -f "$LOG" ] && { echo "--- 最近 6 行日志 ---"; tail -n 6 "$LOG" 2>/dev/null; }
}

# ---------- 主流程 ----------
rotate_log
NOW12=$(date -u +%Y%m%d%H%M)
NOW_S=$(date -u +%s)

detect_targets
case "$MODE" in
  status) print_status; exit 0 ;;
  rollback) log "== 回滚 =="; do_rollback; exit $? ;;
esac

if [ -z "$T_LIST" ]; then
  log "没有检测到写入目标（需要 Tricky Store / TEESimulator / OhMyKeymint 之一）"
  exit 3
fi

ts_target_sync
load_state
first_t=$(printf '%s' "$T_LIST" | awk '{print $1}')
fcur=$(target_file "$first_t")
cur_sha=""
[ -f "$fcur" ] && cur_sha=$(sha256sum "$fcur" 2>/dev/null | awk '{print $1}')
if [ -n "$cur_sha" ] && [ "$cur_sha" = "$ST_SHA" ]; then tracked=1; else tracked=0; fi

need=0
cur_bad=0
if [ "$FORCE" = 1 ]; then need=1; cur_bad=1; fi
if [ "$tracked" = 0 ]; then need=1; cur_bad=1; fi
if [ -n "$ST_EXP" ]; then
  if ! numgt "$ST_EXP" "$NOW12"; then
    need=1
    cur_bad=1
  fi
fi

if [ "$need" = 0 ] && [ -n "$ST_EXP" ] && [ "$MARGIN_HOURS" -gt 0 ]; then
  _ee=$(epoch_of "$ST_EXP")
  if [ -n "$_ee" ]; then
    _rem=$((_ee - NOW_S))
    if [ "$_rem" -le $((MARGIN_HOURS * 3600)) ]; then
      log "当前 keybox 距到期不足 ${MARGIN_HOURS} 小时，提前换新"
      need=1
    fi
  fi
fi

if [ "$need" = 0 ] && [ "$CHECK_CRL" = 1 ] && crl_prepare; then
  if crl_revoked "$ST_SER"; then
    log "当前 keybox（序列号 $ST_SER）已被 Google 吊销"
    need=1
    cur_bad=1
  fi
fi

if [ "$need" = 0 ] && [ "$CHECK_POOL_STATUS" = 1 ]; then
  if pool_status_bad; then
    log "当前 keybox 已被自建池标记失效，主动更换"
    need=1
    cur_bad=1
  fi
fi

if [ "$need" = 0 ]; then
  rm -f "$RETRY_FILE" 2>/dev/null
  _ee=$(epoch_of "$ST_EXP")
  if [ -n "$_ee" ] && [ $((_ee - NOW_S)) -lt 86400 ]; then
    log "提示：当前 keybox 距到期不足 24 小时（$(fmt12 "$ST_EXP") UTC），到期前会自动换新"
  fi
  log "当前 keybox 可用：$ST_SRC $ST_VER，到期 $(fmt12 "$ST_EXP") UTC，无需更换"
  exit 0
fi

log "== 开始查找可用 keybox（目标：$T_LIST）=="
crl_prepare >/dev/null 2>&1 || true
rm -f "$WORK/c_lonix" "$WORK/c_other" "$WORK/c_cache" "$WORK/cands" "$WORK/xml" "$WORK/dl" "$WORK/pool_meta" "$WORK/pool_status.json" "$WORK/pool_vendors_index.json"
gather_pool
gather_lonix
gather_rawin
gather_kp
cat "$WORK/c_lonix" "$WORK/c_other" 2>/dev/null | head -n 12 > "$WORK/cands"

CHOSEN_XML=""
CHOSEN_EXP=""
CHOSEN_SRC=""
CHOSEN_VER=""
CHOSEN_SHA=""
CHOSEN_SER=""
CHOSEN_DID=""
CHOSEN_VENDOR=""
ok=0
if [ -s "$WORK/cands" ]; then
  if [ "$PREFER_TEE" = 1 ]; then
    try_candidates 1 && ok=1
  fi
  if [ "$ok" = 0 ]; then
    try_candidates 2 && ok=1
  fi
fi
if [ "$ok" = 0 ]; then
  gather_cache
  if [ -s "$WORK/c_cache" ]; then
    cp -f "$WORK/c_cache" "$WORK/cands"
    if [ "$PREFER_TEE" = 1 ]; then
      try_candidates 1 && ok=1
    fi
    if [ "$ok" = 0 ]; then
      try_candidates 2 && ok=1
    fi
  fi
fi
if [ "$ok" = 0 ] || [ -z "$CHOSEN_XML" ]; then
  log "没有候选通过校验，保留现有文件"
  touch "$RETRY_FILE" 2>/dev/null
  notify_fail "换 key 失败：没有候选通过校验，保留现有 key（约 ${RETRY_MIN:-5} 分钟后重试）"
  exit 4
fi
log "选中：$CHOSEN_SRC $CHOSEN_VER，到期 $(fmt12 "$CHOSEN_EXP") UTC，SHA256 $CHOSEN_SHA"
vendor_warn "$CHOSEN_VENDOR"

if ! install_all; then
  log "写入失败，状态未更新"
  touch "$RETRY_FILE" 2>/dev/null
  notify_fail "换 key 失败：写入或重启 keymint 失败，已保留/回滚旧 key"
  exit 5
fi
cache_save
rm -f "$RETRY_FILE" 2>/dev/null
save_state
log "完成：已安装 $CHOSEN_SRC $CHOSEN_VER（序列号 $CHOSEN_SER）"
notify "已更换 keybox：$CHOSEN_SRC $CHOSEN_VER，到期 $(fmt12 "$CHOSEN_EXP") UTC"
rm -f "$WORK/xml" "$WORK/chosen.xml"
exit 0
