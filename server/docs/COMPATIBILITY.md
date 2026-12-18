# 클라이언트 호환성 점검

| 항목 | 값 |
|---|---|
| 문서 종류 | 보고서 |
| 기준일 | 2026-12-18 (KST) |
| 대상 | signalize-server 0.1.0, `web/` 프로토타입, Signal-iOS 8bbac78 (aahnz/signalize) |
| 상태 | 초안 |

## 1. 결론

| 클라이언트 | 지금 붙는가 | 붙이려면 | 확신도 |
|---|---|---|---|
| `web/` 프로토타입 | 아니오. 네트워크 코드가 없는 IndexedDB 목업 | 전송 어댑터 추가(3장). 프로토콜 수준 장애물은 없음 | 上 |
| signalize iOS 앱(무수정) | 아니오 | libsignal 포크, 서버 주소, 인증서 핀, 가입 흐름 수정 필요(4장) | 上 |
| Signal 공식 앱(iOS, Android, Desktop) | 아니오 | 위와 같음. 배포판은 수정 불가 | 上 |
| 직접 만든 최소 클라이언트 | 예 | 통합 테스트(`tests/api.rs`)가 그 예 | 上 |

[Claude판단] 실사용 경로는 "웹 프로토타입에 전송 어댑터 + 브라우저 E2EE" 다. iOS 포크는 범위가 서버 미구현 영역(프로필, 그룹, 첨부, 스토리지)까지 번져 홈서버 규모를 넘는다. 이 판단이 틀리는 조건: libsignal 공식 WASM 빌드가 나오거나, iOS 앱의 해당 기능들을 끄는 빌드 플래그를 감수할 수 있을 때.

## 2. 서버가 보장하는 호환 범위

원본 Signal-Server 와 바이트 단위로 같게 맞춘 부분이다. 근거는 `docs/SERVER_SPEC.md` 4장과 통합 테스트.

| 계층 | 맞춘 것 | 검증 |
|---|---|---|
| WebSocket 프레임 | `WebSocketMessage` protobuf 필드 번호, REQUEST/RESPONSE 의미 | `full_flow` 테스트 |
| 메시지 전달 | `PUT /api/v1/message`, `X-Signal-Timestamp`, `PUT /api/v1/queue/empty`, 2xx ack | 같음 |
| Envelope | 필드 번호 1, 5, 7, 8, 10, 12, 14, 16, 18, 19, 20 | 같음 |
| 전송 응답 | 200 `needsSync`, 409 `missingDevices/extraDevices`, 410 `staleDevices` | 같음 |
| 프리키 | `PreKeyResponse` 필드명, 소비 규칙, KEM last-resort 대체 | 같음 |
| 인증 | Basic `aci[.device]:password`, 가입 시 `+E164:password` | `auth_failures_are_rate_limited`, 단위 테스트 |
| 중복 연결 | close 4409 | `full_flow` |

## 3. web 프로토타입

### 3.1 현재 상태

`web/src/store/appStore.ts` 의 `AppStore` 가 모든 상태 변경을 맡는다. 전송, 수신 확인, 상대 응답은 타이머로 흉내 낸다. 서버 호출은 없다.

### 3.2 연결 시 대응표

| `AppStore` 동작 | 서버 호출 | 상태 |
|---|---|---|
| 최초 실행 | `POST /v1/registration` (초대 코드 입력 화면 필요) | 서버 준비됨, UI 없음 |
| `sendMessage` | 수신자 `GET /v2/keys/{id}/*` 후 `PUT /v1/messages/{id}` | 서버 준비됨 |
| 상태 sending→sent | 200 응답 | 서버 준비됨 |
| 상태 delivered, read | 상대 클라이언트가 보내는 수신 확인 메시지(Envelope) | 서버는 중계만. 클라이언트 구현 필요 |
| `resend` | 409/410 처리 후 재전송 | 서버 준비됨 |
| `receiveMessage` | WebSocket `PUT /api/v1/message` | 서버 준비됨 |
| 입력 중 표시 | `online: true` 메시지 | 서버 준비됨 |
| 사라지는 메시지 | 클라이언트 처리. 서버는 TTL 만 | 해당 없음 |
| 그룹 | 원본은 그룹 v2 서버 필요 | [미구현]. 대안: 멤버 각자에게 개별 전송(클라이언트 팬아웃) |
| 연락처 | 원본은 CDSI | [미구현]. 대안: 상대 ACI 를 직접 교환(QR) |
| 프로필 이름, 사진 | 원본은 `/v1/profile` | [미구현] |
| 반응, 답장 | 메시지 본문 안의 구조 | 서버 무관 |

### 3.3 막히는 지점

1. 종단간 암호화: libsignal 은 공식 브라우저(WASM) 빌드가 없다 [학습] 中. 선택지는 표와 같다.

| 선택지 | 서버가 보는 것 | Signal 앱과 상호운용 | 작업량 |
|---|---|---|---|
| 평문(type 8 로 그대로) | 대화 내용 전부 | 없음 | 작음 |
| WebCrypto(X25519 + AES-GCM) 자체 구현 | 암호문 | 없음 | 중간 |
| libsignal Rust 를 직접 WASM 빌드 | 암호문 | 있음(프로토콜 수준) | 큼, 빌드 유지비 |

[Claude판단] 홈서버 지인용이면 WebCrypto 자체 구현이 균형점이다. 틀리는 조건: 나중에 iOS 포크와 같은 서버를 공유해야 할 때(그때는 WASM 빌드가 필요).

2. 브라우저 WebSocket 은 헤더를 못 붙인다. 서버의 `allow_query_auth_for_websocket`(기본 true)로 해결돼 있다. 쿼리 문자열은 서버 로그에 남지 않는다. 앞단 Caddy 는 기본적으로 접근 로그를 쓰지 않지만 `log` 지시어를 켜면 쿼리(비밀번호)가 남으므로, 켤 때는 쿼리를 지우는 필터를 같이 건다.
3. 브라우저 Origin 이 서버와 다르면 `cors_allowed_origins` 에 등록한다. 같은 Caddy 에서 `web/dist` 를 함께 서빙하면 필요 없다.
4. 비밀번호(장치 토큰)는 브라우저가 `crypto.getRandomValues` 로 만들고 IndexedDB 에 둔다. 브라우저 저장소가 지워지면 재가입(새 초대 코드)이 필요하다.

## 4. signalize iOS 앱(Signal-iOS 미러)

### 4.1 무수정으로 못 붙는 이유

| 번호 | 막는 것 | 위치 | 등급 |
|---|---|---|---|
| I1 | 서버 주소가 상수 | `SignalServiceKit/Environment/TSConstants.swift:182` `mainServiceURL = "https://chat.signal.org"`, 184 CDN, 186 storage | [공식] |
| I2 | 채팅 연결을 libsignal 이 직접 맺고, 환경은 `.production`/`.staging` 둘뿐 | `SignalServiceKit/Environment/AppSetup.swift:220`, `SignalServiceKit/Network/OWSChatConnection.swift:1082` | [공식] |
| I3 | 인증서 핀 고정 | `SignalServiceKit/Network/HttpSecurityPolicy.swift:23` `signalCaPinned` | [공식] |
| I4 | 가입 전에 SMS 인증 세션 필수 | `SignalServiceKit/Network/API/Requests/Registration/RegistrationRequestFactory.swift:22` `v1/verification/session` | [공식] |
| I5 | 메시지 전송이 libsignal chat API(`sendMessage`) 경유 | `SignalServiceKit/Messages/MessageSender.swift:1845` | [공식] |

I2 와 I5 때문에 iOS 쪽 Swift 만 고쳐서는 안 되고 libsignal(Rust)의 환경 정의(호스트, 인증서, 연결 방식)까지 포크해야 한다.

### 4.2 iOS 가 호출하는 API 와 서버 구현 현황

iOS 소스에서 추출한 REST 경로 81개(경로 변수 정규화 후)를 기능별로 묶었다. 추출은 정규식이라 libsignal 내부 호출은 빠져 있다.

| 기능 묶음 | 대표 경로 | 서버 |
|---|---|---|
| 가입 | `v1/registration` | 구현(초대 코드 방식, [차이]) |
| 인증 세션 | `v1/verification/session` | [미구현] |
| 계정 | `v1/accounts/*`, `v2/accounts/*` | whoami, me 삭제만 |
| 장치 | `v1/devices`, `v1/devices/link`, `v1/devices/provisioning`, `v1/provisioning/*` | 목록만 |
| 프리키 | `v2/keys`, `v2/keys/signed` | `v2/keys` 구현, `v2/keys/signed` [미구현] |
| 메시지 | libsignal 경유 `PUT /v1/messages` | 구현 |
| 수신 | WebSocket | 구현 |
| 봉인 발신자 | `v1/certificate/delivery` | [미구현] |
| 프로필 | `v1/profile/*` | [미구현] |
| 스토리지 서비스 | `v1/storage/*` | [미구현] |
| 그룹 v2 | `v2/groups/*`, `v1/certificate/auth` | [미구현] |
| 첨부, 백업 | `v1/archives/*`, CDN | [미구현] |
| 원격 설정 | `v2/config` | [미구현] |
| PIN 백업(SVR2) | `v2/svr/auth`, `v1/accounts/pin` | [미구현], SGX 필요 |
| 연락처 탐색 | `v2/directory/auth` | [미구현], SGX 필요 |
| 통화 | `v2/calling/relays`, `v1/call-link/*` | [미구현], TURN 서버 필요 |
| 결제, 후원, GIF, 디바이스체크 | `v1/payments`, `v1/subscription`, `v1/gifs`, `v1/devicecheck` | 범위 밖 |

전체 목록은 `docs/ios_api_paths.txt`, 추출 스크립트는 `tools/extract_ios_paths.py`.

### 4.3 포크한다면 최소 작업

1. libsignal 포크: 환경에 홈서버 호스트, 인증서(또는 핀 해제) 추가. iOS 는 SwiftPM 바이너리 대신 소스 빌드.
2. `TSConstants` 에 세 번째 환경 추가, `AppSetup.swift:220` 분기 확장.
3. 가입 화면을 초대 코드 입력으로 교체(I4 우회가 아니라 이 서버의 정식 흐름).
4. 서버에 `v2/keys/signed`, `v2/config`(빈 설정), `v1/certificate/delivery`, `v1/profile` 최소 구현 추가.
5. 앱이 실패를 치명적으로 처리하는 기능(스토리지 서비스, SVR2)을 끄는 원격 설정값 확인. [미확인]

## 5. 법, 약관 관련

1. Signal 운영 서버에 서드파티 클라이언트로 붙는 것은 이 작업 범위가 아니다. 이 서버는 자체 서버이며 Signal 의 서비스, 상표, 인증서를 쓰지 않는다.
2. iOS 포크를 배포(TestFlight 포함)하면 AGPL-3.0 에 따라 소스를 공개해야 하고, 앱 이름, 아이콘에서 Signal 상표를 빼야 한다 [학습] 中.

## 주석

### 출처
1. Signal-iOS 8bbac78 (aahnz/signalize), 4.1 표의 파일과 줄 번호
2. Signal-Server 31b8eca (aahnz/signalize-server), `tsgcm/websocket/WebSocketAccountAuthenticator.java` (WebSocket 은 헤더 인증만)

### iOS 경로 재추출 명령
```
python3 -I server/tools/extract_ios_paths.py <Signal-iOS 루트> > server/docs/ios_api_paths.txt
```

### 변경 이력
| 날짜 | 내용 |
|---|---|
| 2026-12-18 | 최초 작성 |
