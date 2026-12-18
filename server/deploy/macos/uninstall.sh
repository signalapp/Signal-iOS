#!/bin/bash
# 서비스만 내린다. 데이터(/usr/local/var/signalize)와 계정은 지우지 않는다. 지우려면 안내대로 직접 실행
set -euo pipefail
[[ $(id -u) -eq 0 ]] || { echo "sudo 로 실행해야 함" >&2; exit 1; }
PLIST=/Library/LaunchDaemons/com.signalize.server.plist
launchctl bootout system "$PLIST" 2>/dev/null || true
rm -f "$PLIST" /usr/local/bin/signalize-server
echo "서비스 제거됨. 남은 것: /usr/local/etc/signalize, /usr/local/var/signalize, /usr/local/var/log/signalize, 계정 _signalize"
echo "완전 삭제: sudo rm -rf /usr/local/etc/signalize /usr/local/var/signalize /usr/local/var/log/signalize && sudo dscl . -delete /Users/_signalize && sudo dscl . -delete /Groups/_signalize"
