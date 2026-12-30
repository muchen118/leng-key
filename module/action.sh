#!/system/bin/sh
MODDIR=${0%/*}

if [ ! -f "$MODDIR/bin/kbauto.sh" ]; then
  echo "找不到 bin/kbauto.sh"
  exit 1
fi

sh "$MODDIR/bin/kbauto.sh" --status
echo ""
echo ">>> 立即检查并同步 ..."
sh "$MODDIR/bin/kbauto.sh"
rc=$?
echo ""
sh "$MODDIR/bin/kbauto.sh" --status
exit $rc