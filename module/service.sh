#!/system/bin/sh
MODDIR=${0%/*}

i=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$i" -lt 120 ]; do
  sleep 5
  i=$((i + 1))
done
sleep 30

CONF=/data/adb/kbauto/config
while :; do
  [ -f "$MODDIR/remove" ] && exit 0
  [ -f "$MODDIR/disable" ] && exit 0
  INTV=30
  RETRY=5
  if [ -f "$CONF" ]; then
    _v=$(sed -n 's/^INTERVAL_MIN=//p' "$CONF" 2>/dev/null | tail -n 1)
    case "$_v" in ''|*[!0-9]*) ;; *) INTV=$_v ;; esac
    _r=$(sed -n 's/^RETRY_MIN=//p' "$CONF" 2>/dev/null | tail -n 1)
    case "$_r" in ''|*[!0-9]*) ;; *) RETRY=$_r ;; esac
  fi
  [ "$INTV" -lt 5 ] && INTV=5
  [ "$RETRY" -lt 1 ] && RETRY=1
  [ "$RETRY" -gt "$INTV" ] && RETRY=$INTV
  sh "$MODDIR/bin/kbauto.sh" </dev/null >/dev/null 2>&1
  _sl=$INTV
  [ -f /data/adb/kbauto/retry ] && _sl=$RETRY
  sleep $((_sl * 60))
done
