#!/bin/bash
# signalize-server 맥미니 설치 스크립트. 여러 번 실행해도 결과가 같다(멱등).
# 사용: cargo build --release 후 저장소의 server 디렉터리에서  sudo ./deploy/macos/install.sh
# 하는 일: 전용 시스템 계정 _signalize 생성, 바이너리/설정/데이터/로그 배치, launchd 등록
# 하지 않는 일: 방화벽 개방, TLS, 포트포워딩(문서 8장 참고)
set -euo pipefail

[[ $(id -u) -eq 0 ]] || { echo "sudo 로 실행해야 함" >&2; exit 1; }
[[ $(uname -s) == Darwin ]] || { echo "macOS 전용" >&2; exit 1; }

SVC_USER=_signalize
BIN_SRC=target/release/signalize-server
BIN=/usr/local/bin/signalize-server
ETC=/usr/local/etc/signalize
DATA=/usr/local/var/signalize
LOGDIR=/usr/local/var/log/signalize
PLIST=/Library/LaunchDaemons/com.signalize.server.plist
HERE=$(cd "$(dirname "$0")" && pwd)

[[ -x $BIN_SRC ]] || { echo "$BIN_SRC 없음. 먼저 cargo build --release" >&2; exit 1; }

# 1. 전용 계정(로그인 불가, 홈 없음). 200~400 사이 빈 ID 사용
if ! dscl . -read "/Users/$SVC_USER" >/dev/null 2>&1; then
  id_free() { ! dscl . -list /Users UniqueID | awk '{print $2}' | grep -qx "$1" && ! dscl . -list /Groups PrimaryGroupID | awk '{print $2}' | grep -qx "$1"; }
  NEW_ID=""
  for i in $(seq 200 400); do if id_free "$i"; then NEW_ID=$i; break; fi; done
  [[ -n $NEW_ID ]] || { echo "빈 UID 없음" >&2; exit 1; }
  dscl . -create "/Groups/$SVC_USER"
  dscl . -create "/Groups/$SVC_USER" PrimaryGroupID "$NEW_ID"
  dscl . -create "/Groups/$SVC_USER" RealName "signalize server"
  dscl . -create "/Users/$SVC_USER"
  dscl . -create "/Users/$SVC_USER" UniqueID "$NEW_ID"
  dscl . -create "/Users/$SVC_USER" PrimaryGroupID "$NEW_ID"
  dscl . -create "/Users/$SVC_USER" UserShell /usr/bin/false
  dscl . -create "/Users/$SVC_USER" NFSHomeDirectory /var/empty
  dscl . -create "/Users/$SVC_USER" RealName "signalize server"
  dscl . -create "/Users/$SVC_USER" IsHidden 1
  echo "계정 $SVC_USER 생성 (id $NEW_ID)"
fi

# 로그 회전은 두지 않는다. launchd 가 파일을 계속 열고 있어 newsyslog 로 돌리면 재시작 전까지
# 옛 파일에 계속 쓰기 때문. info 수준 로그는 하루 수 KB 수준이라 필요 시 재시작과 함께 비운다(문서 8.4).

# 2. 디렉터리와 권한. 데이터/로그는 서비스 계정만 접근
install -d -m 0755 -o root -g wheel /usr/local/bin /usr/local/etc /usr/local/var /usr/local/var/log
install -d -m 0750 -o root -g "$SVC_USER" "$ETC"
install -d -m 0700 -o "$SVC_USER" -g "$SVC_USER" "$DATA" "$LOGDIR"

# 3. 바이너리 교체
install -m 0755 -o root -g wheel "$BIN_SRC" "$BIN"

# 4. 설정은 없을 때만 복사(기존 설정 보존)
if [[ ! -f $ETC/config.toml ]]; then
  install -m 0640 -o root -g "$SVC_USER" config.example.toml "$ETC/config.toml"
  echo "$ETC/config.toml 생성. 필요하면 수정"
fi
sudo -u "$SVC_USER" "$BIN" --config "$ETC/config.toml" check-config

# 5. launchd 등록(이미 떠 있으면 재시작)
install -m 0644 -o root -g wheel "$HERE/com.signalize.server.plist" "$PLIST"
launchctl bootout system "$PLIST" 2>/dev/null || true
launchctl bootstrap system "$PLIST"
launchctl enable system/com.signalize.server
echo "기동 완료. 상태: sudo launchctl print system/com.signalize.server | head"
echo "초대 코드: sudo -u $SVC_USER $BIN --config $ETC/config.toml invite create --uses 1"
