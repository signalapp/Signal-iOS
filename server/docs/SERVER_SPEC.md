# signalize-server 명세

| 항목 | 값 |
|---|---|
| 문서 종류 | 명세 |
| 기준일 | 2026-12-18 (KST) |
| 대상 | `server/` 크레이트 signalize-server 0.1.0, 참조 원본 Signal-Server 31b8eca |
| 상태 | 초안 |

## 1. 목적과 범위

맥미니 한 대에서 소수(가족, 지인 규모) 사용자가 쓰는 메시지 중계 서버다. 원본 Signal-Server 의 전송 계약(REST 경로, JSON 필드명, WebSocket 프레임, Envelope protobuf)을 그대로 따르되, 저장소와 운영 구조는 단일 프로세스와 SQLite 파일 하나로 줄였다.

서버는 종단간 암호문을 해석하지 않는다. 메시지 본문(`content`)과 프리키는 형식만 검사하고 그대로 보관, 전달한다. 암호화와 서명 검증은 전부 클라이언트(libsignal) 책임이다.

### 1.1 구현 범위

| 기능 | 상태 | 비고 |
|---|---|---|
| 가입(초대 코드) | 구현 | SMS 인증 대신 초대 코드 [차이] |
| 계정 조회, 삭제 | 구현 | whoami, DELETE me |
| 장치 목록 | 구현 | 주 장치(ID 1)만 존재 |
| 프리키 업로드, 개수, 번들 조회 | 구현 | EC, KEM(Kyber), last-resort |
| 메시지 전송 | 구현 | 409/410 장치 불일치 계약 포함 |
| WebSocket 수신, ack | 구현 | queue/empty 포함 |
| WebSocket 경유 REST 호출 | 구현 | 원본 클라이언트 방식 |
| 장치 연결(linking), 프로비저닝 | [미구현] | 7.1 `max_devices_per_account` 는 예약값 |
| 프로필, 스토리지 서비스, 그룹 v2 | [미구현] | 별도 서비스 규모 |
| 첨부(CDN), 백업 | [미구현] | |
| 봉인 발신자 인증서 발급, 익명 전송 | [미구현] | type 6 Envelope 중계만 가능 |
| 푸시(APNs/FCM) | [미구현] | WebSocket 상시 연결 전제 |
| 연락처 탐색(CDSI), SVR2 | [미구현] | SGX 기반이라 재현 불가 |

클라이언트별 호환 판단은 `docs/COMPATIBILITY.md`.

## 2. 구조

### 2.1 모듈

| 파일 | 책임 | 바꿀 때 같이 볼 곳 |
|---|---|---|
| `src/main.rs` | CLI(serve, invite, account, check-config), 런타임 기동 | 8장 |
| `src/lib.rs` | 라우터 조립, 공통 레이어(본문 한도, 타임아웃, 보안 헤더, CORS, 로그), 주기 작업 | 4장 |
| `src/config.rs` | 설정 구조체, 기본값, 검증, 환경변수 덮어쓰기 | 7장 |
| `src/error.rs` | `ApiError` 하나로 모든 오류 응답 생성 | 4.7 |
| `src/auth.rs` | Basic 인증 파싱, 장치 인증, 실패 IP 제한 | 6.2 |
| `src/crypto.rs` | 난수, 비밀번호 해시, 초대 코드 | 6.2 |
| `src/db.rs` | 스키마, 마이그레이션, 모든 SQL | 5장 |
| `src/ratelimit.rs` | 메모리 토큰 버킷 | 6.3 |
| `src/state.rs` | 공유 상태, WebSocket 연결 레지스트리 | 4.6 |
| `src/entities.rs` | JSON 요청/응답 타입, 키 형식 상수 | 4장 |
| `src/proto.rs` | WebSocketMessage, Envelope protobuf | 4.6 |
| `src/ids.rs` | ServiceId(ACI/PNI) 파싱, 바이너리 표현 | 3.3 |
| `src/routes/*.rs` | 엔드포인트별 핸들러 | 4장 |
| `src/ws.rs` | WebSocket 연결 루프, 큐 전달, REST 디스패치 | 4.6 |

SQL 은 `db.rs` 밖에 두지 않는다. 예외는 가입 트랜잭션(`routes/registration.rs`)과 메시지 전송 트랜잭션(`routes/messages.rs`)으로, 원자성 때문에 핸들러 안에서 트랜잭션을 연다.

### 2.2 실행 모델

1. tokio 멀티스레드 런타임, 워커 2개. 맥미니 소규모 부하 기준이며 `main.rs` 한 곳에서 바꾼다.
2. SQLite 접근은 `Db::call` 이 `spawn_blocking` 으로 감싼다. 연결은 `Mutex<Connection>` 하나다. 쓰기가 직렬화되지만 소규모에서는 병목이 아니다.
3. 상시 메모리: 기동 직후 RSS 약 7.6MB (리눅스 x86_64 release 실측, 맥은 [미확인]).

## 3. 공통 규약

### 3.1 전송

| 항목 | 값 |
|---|---|
| 형식 | JSON(UTF-8), 필드명 camelCase. 바이트열은 base64(패딩 유무 모두 허용) |
| TLS | 서버는 평문 HTTP. TLS 는 앞단(Caddy, Tailscale)이 담당 |
| 본문 한도 | `limits.max_body_bytes`, 넘으면 413 |
| 처리 시간 한도 | `server.request_timeout_secs`, 넘으면 408 (WebSocket 제외) |
| 응답 공통 헤더 | `X-Content-Type-Options: nosniff`, `Cache-Control: no-store`, `Referrer-Policy: no-referrer` |

### 3.2 인증

원본과 같은 HTTP Basic 이다. [공식] Signal-Server:`tsgcm/auth/AccountAuthenticator.java`

| 용도 | username | password |
|---|---|---|
| 가입 `POST /v1/registration` | 전화번호(E.164, 예 `+821012345678`) | 클라이언트가 만든 16~512자 토큰 |
| 그 외 모든 인증 요청 | `<ACI>` 또는 `<ACI>.<deviceId>` | 가입 때 쓴 토큰 |
| WebSocket | 위와 같음. 헤더 또는 쿼리 `?login=&password=` [추가] | |

원본은 WebSocket 인증을 `Authorization` 헤더로만 받는다 [공식] `tsgcm/websocket/WebSocketAccountAuthenticator.java`. 브라우저는 WebSocket 에 헤더를 못 붙이므로 쿼리 인증을 추가했고 `server.allow_query_auth_for_websocket` 으로 끈다.

### 3.3 식별자

| 이름 | 문자열 표현 | 바이너리 표현(Envelope) |
|---|---|---|
| ACI | UUID 그대로 | 16바이트 |
| PNI | `PNI:` + UUID | 0x01 + 16바이트 |
| deviceId | 1~127 정수 | uint32 |

[공식] libsignal ServiceId 규약을 따른다. `src/ids.rs`.

## 4. API 계약

표의 "원본" 칸은 Signal-Server 의 해당 컨트롤러다. 모든 경로는 `tsgcm/controllers/` 아래다.

### 4.1 가입

`POST /v1/registration`  원본 `RegistrationController.java`

요청 헤더 `Authorization: Basic base64("+E164:password")`. 본문:

| 필드 | 타입 | 필수 | 검사 |
|---|---|---|---|
| `sessionId` | string | 예 | 초대 코드 [차이]. 원본은 인증 세션 ID |
| `accountAttributes.registrationId` | u32 | 예 | 1..=16380 |
| `accountAttributes.pniRegistrationId` | u32 | 예 | 1..=16380 |
| `accountAttributes.fetchesMessages` | bool | 아니오 | 저장만 함 |
| `aciIdentityKey`, `pniIdentityKey` | base64 | 예 | EC 공개키 33바이트, 첫 바이트 0x05 |
| `aciSignedPreKey`, `pniSignedPreKey` | `{keyId, publicKey, signature}` | 예 | EC 33바이트, 서명 64바이트 |
| `aciPqLastResortPreKey`, `pniPqLastResortPreKey` | 같음 | 예 | KEM 1569바이트, 첫 바이트 0x08 |
| `skipDeviceTransfer` | bool | 아니오 | 무시 |

알 수 없는 필드는 무시한다(원본 클라이언트가 더 많은 필드를 보낸다).

응답 200 `AccountIdentityResponse`: `uuid`, `number`, `pni`, `usernameHash`(null), `usernameLinkHandle`(null), `storageCapable`(false), `entitlements`, `reregistration`.

| 상태 | 조건 |
|---|---|
| 401 | Authorization 없음 또는 형식 오류 |
| 403 | 초대 코드가 없거나, 만료, 소진 |
| 422 | 번호, 비밀번호 길이, registrationId, 키 형식 오류 |
| 429 | IP 당 가입 시도 초과 (`Retry-After`) |

동작:

1. 초대 코드 차감, 계정 생성, 장치 1 생성, 서명 프리키 4개 저장을 한 트랜잭션으로 처리한다.
2. 같은 번호로 다시 가입하면 ACI, PNI 는 유지하고 장치, 키, 대기 메시지를 모두 지운다. 이전 비밀번호는 즉시 무효다. 원본의 재가입 동작과 같다.

### 4.2 계정과 장치

| 메서드, 경로 | 원본 | 응답 |
|---|---|---|
| `GET /v1/accounts/whoami` | `AccountController.java` | 200 `AccountIdentityResponse`(4.1 과 같은 형식, `reregistration` 은 false) |
| `DELETE /v1/accounts/me` | `AccountController.java` | 204. 주 장치(1)만 가능, 그 외 403 |
| `GET /v1/devices` | `DeviceController.java` | 200 `{devices:[{id, lastSeen, created}]}`. `name`(암호화된 장치 이름)은 [미구현] |
| `GET /v1/keepalive` | `KeepAliveController.java` | 200 |

계정 삭제는 장치, 키, 대기 메시지를 외래키 연쇄 삭제로 함께 지운다.

### 4.3 프리키

원본 `KeysController.java`. 쿼리 `identity=aci|pni`, 생략 시 aci.

| 메서드, 경로 | 요청 | 응답 |
|---|---|---|
| `GET /v2/keys` | | 200 `{count, pqCount}` 남은 일회용 키 수 |
| `PUT /v2/keys` | `{preKeys?, signedPreKey?, pqPreKeys?, pqLastResortPreKey?}` | 200 |
| `GET /v2/keys/{serviceId}/{deviceId or *}` | | 200 `PreKeyResponse` |

`PUT` 규칙:

1. 비어 있지 않은 목록만 교체한다. 생략하거나 빈 목록이면 기존 키를 유지한다.
2. 목록당 최대 `limits.max_prekeys_per_upload` 개, 넘으면 422. 교체 방식이라 장치당 보관 개수도 이 값을 넘지 않는다.

`PreKeyResponse`:

```
{ "identityKey": b64,
  "devices": [ { "deviceId", "registrationId",
                 "signedPreKey": {keyId, publicKey, signature},
                 "preKey": {keyId, publicKey} | null,
                 "pqPreKey": {keyId, publicKey, signature} } ] }
```

1. 일회용 EC 키, 일회용 KEM 키는 keyId 가 가장 작은 것부터 하나씩 꺼내고 즉시 삭제한다.
2. 일회용 KEM 키가 없으면 KEM last-resort 키를 준다(삭제하지 않음).
3. `serviceId` 가 PNI 면 PNI 신원키, PNI registrationId, PNI 쪽 키를 준다.
4. 대상이 없으면 404. 조회한 계정 기준 분당 `rate_limits.prekey_fetch_per_minute` 초과 시 429.

### 4.4 메시지 전송

`PUT /v1/messages/{serviceId}`  원본 `MessageController.java`, `entities/IncomingMessageList.java`

요청:

| 필드 | 타입 | 비고 |
|---|---|---|
| `messages[].type` | int | 1 CIPHERTEXT, 3 PREKEY_BUNDLE, 6 UNIDENTIFIED_SENDER, 8 PLAINTEXT_CONTENT. 그 외 400 |
| `messages[].destinationDeviceId` | u8 | 같은 장치 중복 시 400 |
| `messages[].destinationRegistrationId` | u32 | |
| `messages[].content` | base64 | `limits.max_message_content_bytes` 초과 시 413 |
| `online` | bool | true 면 접속 중인 장치에만 전달하고 저장하지 않음 |
| `urgent` | bool | 기본 true. Envelope 에 실어 보냄 |
| `timestamp` | u64 | 클라이언트 시각(ms) |

응답:

| 상태 | 본문 | 조건 |
|---|---|---|
| 200 | `{needsSync}` | 저장 또는 전달 완료. 보낸 계정에 다른 장치가 있고 자기 자신에게 보낸 게 아니면 true |
| 404 | | 수신 계정 없음 |
| 409 | `{missingDevices, extraDevices}` | 보낸 장치 목록과 실제 장치 목록 불일치 |
| 410 | `{staleDevices}` | registrationId 불일치(상대가 재설치함) |
| 413 | | 본문 또는 content 크기 초과 |
| 429 | | 송신 제한 또는 수신 장치 큐가 `limits.max_queue_per_device` 도달 |

자기 자신(동기화 메시지)에게 보낼 때는 보내는 장치를 기대 목록에서 뺀다. 원본과 같다.

저장되는 Envelope(protobuf, 원본 `service/src/main/proto/TextSecure.proto`):

| 태그 | 필드 | 값 |
|---|---|---|
| 1 | type | 요청의 type |
| 5 | timestamp | 요청의 timestamp |
| 7 | sourceDevice | 보낸 장치. type 6 이면 생략 |
| 8 | content | 요청 content 그대로 |
| 10 | serverGuid | 서버가 만든 UUID 16바이트 |
| 12 | serverTimestamp | 서버 수신 시각(ms) |
| 14 | ephemeral | `online` 값 |
| 16 | urgent | |
| 18 | story | 항상 false |
| 19 | sourceServiceId | 보낸 ACI 바이너리. type 6 이면 생략 |
| 20 | destinationServiceId | 받는 ACI 또는 PNI 바이너리 |

### 4.5 WebSocket

`GET /v1/websocket/` (끝 슬래시 유무 모두)  원본 `tsgcm/websocket/WebSocketConnection.java`

인증 없는 연결은 401 로 거부한다. 원본은 익명 연결을 허용하지만 이 서버는 익명 API 가 없으므로 받지 않는다 [차이].

프레임은 바이너리 `WebSocketMessage`(protobuf, 원본 `websocket-resources/src/main/proto/WebSocketProtocol.proto`)이다.

| 방향 | 프레임 | 의미 |
|---|---|---|
| 서버→클라 | REQUEST `PUT /api/v1/message`, 헤더 `X-Signal-Timestamp:<ms>`, body Envelope | 메시지 1건 |
| 클라→서버 | RESPONSE 같은 id, status 2xx | 수신 확인. 이때 큐에서 삭제 |
| 서버→클라 | REQUEST `PUT /api/v1/queue/empty` | 접속 시점의 대기 메시지를 다 보냄. 연결당 1회 |
| 클라→서버 | REQUEST verb, path, headers, body | REST 호출(4.6) |
| 서버→클라 | RESPONSE 같은 id | REST 결과 |

규칙:

1. 큐를 100건씩 읽어 ack 를 기다리지 않고 연속으로 보낸다. 연결마다 마지막으로 보낸 `seq` 를 커서로 들고 있어 같은 연결에서 중복 전송하지 않는다. 미확인 건수는 장치 큐 상한(`limits.max_queue_per_device`)을 넘지 않는다.
2. 2xx 가 아닌 응답을 받거나 응답 없이 연결이 끊기면 삭제하지 않는다. 다음 접속 때 다시 보낸다.
3. 같은 계정, 같은 장치로 새 연결이 오면 이전 연결을 close code 4409 "Connected elsewhere" 로 닫는다. 원본과 같다.
4. `limits.websocket_ping_secs` 마다 Ping 을 보내고, 연속 4회째 Pong 이 없으면 close code 1000 으로 닫는다.

### 4.6 WebSocket 경유 REST

원본 iOS, Android 클라이언트는 대부분의 API 를 WebSocket REQUEST 로 보낸다. 서버는 이를 같은 REST 라우터에 넣어 처리한다.

1. 요청의 `Authorization` 헤더는 버리고 연결의 자격 증명을 쓴다. 다른 계정으로 가장할 수 없다.
2. 경로가 `/v1/websocket` 으로 시작하면 거부한다(재귀 방지).
3. 본문 한도, 레이트리밋은 HTTP 와 같다.

### 4.7 오류 본문

모든 오류는 `ApiError` 로 만든다. 409, 410 은 4.4 의 JSON 을 본문으로 준다. 400, 422 는 `{"code": 상태, "message": "..."}`, 그 외는 본문이 없다. 429 는 `Retry-After`(초) 헤더를 붙인다.

### 4.8 운영용 경로

| 경로 | 인증 | 응답 |
|---|---|---|
| `GET /healthz` | 없음 | 200 `ok` |

## 5. 데이터 모델

### 5.1 테이블

모든 테이블은 SQLite `STRICT` 다. 시각은 UTC epoch ms(INTEGER).

| 테이블 | 키 | 주요 열 | 비고 |
|---|---|---|---|
| `accounts` | `aci` | `pni`(UNIQUE), `number`(UNIQUE), `aci_identity_key`, `pni_identity_key`, `created_at` | |
| `devices` | (`aci`, `device_id`) | `registration_id`, `pni_registration_id`, `auth_hash`, `auth_salt`, `fetches_messages`, `created_at`, `last_seen` | `last_seen` 은 일 단위로만 갱신 |
| `signed_prekeys` | (`aci`, `device_id`, `identity`, `kind`) | `key_id`, `public_key`, `signature` | kind: `ec`, `kem_last_resort` |
| `one_time_prekeys` | (`aci`, `device_id`, `identity`, `kind`, `key_id`) | `public_key`, `signature` | kind: `ec`, `kem` |
| `messages` | `seq` AUTOINCREMENT | `aci`, `device_id`, `guid`, `envelope`, `created_at`, `expires_at` | 장치별 큐 |
| `invites` | `code_hash` | `uses_left`, `expires_at`, `created_at`, `note` | 코드 원문은 저장 안 함 |

`devices`, `signed_prekeys`, `one_time_prekeys`, `messages` 는 계정 삭제 시 연쇄 삭제된다.

### 5.2 보존

| 대상 | 보존 | 근거 |
|---|---|---|
| 대기 메시지 | ack 즉시 삭제. 미전달분은 `storage.message_ttl_days` 후 삭제 | 원본 메시지 TTL |
| 일회용 프리키 | 조회 즉시 삭제 | |
| 삭제된 행 | `PRAGMA secure_delete=ON` 으로 페이지를 0으로 덮음 | 디스크 잔존 방지 |

### 5.3 마이그레이션

1. `db.rs` 의 `MIGRATIONS` 배열이 스키마의 유일한 정의다. 항목 n 번은 `user_version` n 으로 올리는 SQL 이다.
2. 스키마를 바꿀 때는 기존 항목을 고치지 말고 새 항목을 뒤에 붙인다. 기동 시 현재 `user_version` 이후 항목만 한 트랜잭션씩 적용한다.
3. 코드보다 새로운 DB(버전이 더 큼)를 만나면 기동을 거부한다.
4. 바꾸기 전 백업: 서비스를 멈추고 `sqlite3 signalize.sqlite3 ".backup backup.sqlite3"`.

## 6. 보안 모델

### 6.1 위협 모델

| 위협 | 대응 | 남는 위험 |
|---|---|---|
| 서버 침해 시 대화 노출 | 서버는 암호문만 가짐(클라이언트가 E2EE 할 때) | 메타데이터(누가 누구에게, 언제)는 남음 |
| 무작위 가입 | 초대 코드, IP 당 가입 제한 | 초대 코드 유출 |
| 비밀번호 대입 | 클라이언트 생성 고엔트로피 토큰, IP 당 실패 제한 | |
| 계정 가장(WS 경유) | WS 내부 요청의 자격 증명 무시 | |
| 큐 채우기 공격 | 송신 제한, 장치당 큐 상한, content 크기 상한 | 가입자가 악의적이면 상대 큐를 상한까지 채울 수 있음 |
| DB 파일 탈취 | 파일 0600, 전용 계정, 디렉터리 0700 | DB 자체 암호화는 없음(8.2 FileVault 권장) |
| 로그를 통한 노출 | 경로만 기록, 쿼리, 헤더, 번호 기록 안 함. ACI 는 앞 8자만 | |

### 6.2 자격 증명 저장

1. 장치 비밀번호: 16바이트 랜덤 솔트 + SHA-256. 비교는 상수 시간(`subtle`).
2. 느린 KDF(argon2 등)를 쓰지 않는 이유: 비밀번호를 사람이 아니라 클라이언트가 고엔트로피로 생성한다는 전제다. 원본도 같은 전제로 `SaltedTokenHash`(솔트 + SHA-256)를 쓴다 [공식] `tsgcm/auth/SaltedTokenHash.java`.
3. 전제가 깨지는 경우(사람이 비밀번호를 직접 정하는 클라이언트를 붙일 때)는 `crypto::hash_password` 를 argon2id 로 바꾸고 `devices.auth_hash` 형식 버전을 마이그레이션으로 올린다.
4. 초대 코드: 대소문자, 하이픈을 정규화한 뒤 접두 문자열과 함께 SHA-256 해시만 저장한다. 코드 원문은 발급 시 한 번만 출력한다.

### 6.3 레이트리밋

프로세스 메모리 토큰 버킷이다. 재시작하면 초기화된다.

| 버킷 | 키 | 기본(분당) | 설정 키 |
|---|---|---|---|
| Registration | 클라이언트 IP | 5 | `rate_limits.registration_per_minute` |
| AuthFailure | 클라이언트 IP | 10 | `rate_limits.auth_failures_per_minute` |
| PrekeyFetch | 조회하는 계정 | 60 | `rate_limits.prekey_fetch_per_minute` |
| Messages | 보내는 계정 | 600 | `rate_limits.messages_per_minute` |

AuthFailure 가 소진된 IP 는 올바른 자격 증명이어도 429 를 받는다. 클라이언트 IP 는 `server.trust_proxy_headers` 가 true 일 때만 `X-Forwarded-For` 첫 값을 쓴다.

### 6.4 키 검증 범위

서버는 프리키 서명을 검증하지 않는다 [차이]. 원본은 업로드 시 신원키로 서명을 검증한다. 받는 쪽 libsignal 이 세션 수립 때 같은 검증을 하므로 보안 결과는 같고, 서버가 curve25519 구현에 의존하지 않아도 된다. 검사하는 것은 길이와 타입 바이트뿐이다(4.1 표).

이 결정이 틀리는 조건: libsignal 이 아닌 클라이언트가 서명 검증을 빼먹는 경우. 그때는 `routes/keys.rs` 에 검증을 추가한다.

### 6.5 네트워크 노출

1. 기본 바인드는 `127.0.0.1:8080`. 루프백이 아닌 주소로 바인드하면 기동 시 경고를 낸다.
2. 외부 접근은 8.3 의 두 방식 중 하나로만 연다. 공유기 포트포워딩으로 8080 을 직접 열지 않는다.
3. CORS 는 `server.cors_allowed_origins` 가 비어 있으면 아예 헤더를 내지 않는다.

### 6.6 개인정보

전화번호, 신원 공개키, 접속 시각(일 단위), 대기 중 암호문을 저장한다. 한국 개인정보 보호법상 지인 대상 비영리 개인 운영이라도, 타인의 전화번호를 수집, 보관하므로 이용자에게 보관 항목과 기간(5.2)을 알리고 탈퇴(`DELETE /v1/accounts/me` 또는 `account delete`) 시 즉시 지우는 운영을 권장한다. 해석 등급 [학습], 확신도 中.

## 7. 설정

TOML 파일 하나다. 모든 키에 기본값이 있어 빈 파일로도 기동된다. 모르는 키가 있으면 기동을 거부한다(오타 방지). 예시 `config.example.toml`.

| 키 | 기본 | 설명 |
|---|---|---|
| `server.bind` | `127.0.0.1:8080` | 환경변수 `SIGNALIZE_BIND` 가 우선 |
| `server.trust_proxy_headers` | false | 리버스 프록시 뒤에서만 true |
| `server.cors_allowed_origins` | `[]` | 브라우저 클라이언트 Origin |
| `server.allow_query_auth_for_websocket` | true | 3.2 |
| `server.request_timeout_secs` | 30 | |
| `storage.database_path` | `signalize.sqlite3` | 환경변수 `SIGNALIZE_DB` 가 우선 |
| `storage.message_ttl_days` | 30 | 1 이상 |
| `storage.purge_interval_secs` | 600 | 최소 10으로 보정 |
| `limits.max_body_bytes` | 1048576 | |
| `limits.max_message_content_bytes` | 262144 | `max_body_bytes` 보다 작아야 함 |
| `limits.max_queue_per_device` | 10000 | |
| `limits.max_devices_per_account` | 6 | 1..=127. 장치 연결 구현 전까지 쓰이지 않음 |
| `limits.max_prekeys_per_upload` | 100 | |
| `limits.websocket_ping_secs` | 30 | |
| `rate_limits.*` | 6.3 표 | |

### 7.1 설정 키 추가 절차

1. `config.rs` 해당 구조체에 필드와 문서 주석 추가.
2. 같은 파일 `Default` 구현에 기본값 추가. 필요하면 `validate()` 에 범위 검사.
3. `config.example.toml` 과 이 장의 표에 한 줄 추가.

## 8. 운영(맥미니)

### 8.1 빌드와 설치

```
# 맥미니에서 (rustup 으로 Rust 1.88 이상 설치 후)
cd server
cargo build --release
sudo ./deploy/macos/install.sh
```

`install.sh` 가 하는 일: 숨김 시스템 계정 `_signalize` 생성, `/usr/local/bin/signalize-server` 설치, `/usr/local/etc/signalize/config.toml`(없을 때만), 데이터 `/usr/local/var/signalize`(0700), 로그 `/usr/local/var/log/signalize`(0700), LaunchDaemon `com.signalize.server` 등록. 여러 번 실행해도 결과가 같다.

### 8.2 호스트 권장 설정

1. FileVault 켜기(DB 파일 암호화를 대신함).
2. 시스템 설정의 자동 업데이트와 잠자기 방지(디스플레이 끄기만 허용).
3. 맥 방화벽 켜기. 8080 은 루프백이라 영향 없음.

### 8.3 외부 접근

| 방식 | 장점 | 단점 | 설정 |
|---|---|---|---|
| Tailscale(권장) | 공인 포트 없음, 인증서 자동(`tailscale serve`) | 사용자 단말마다 Tailscale 설치 | `tailscale serve --bg --https=443 http://127.0.0.1:8080`, `trust_proxy_headers` 는 false 유지 |
| Caddy + 도메인 | 단말 설치 없음 | 공유기 443 포트포워딩, 공개 노출 | `deploy/Caddyfile.example`, `trust_proxy_headers = true` |

[Claude판단] 지인 규모면 Tailscale 이 공격면이 가장 작다. 틀리는 조건: 사용자 중 Tailscale 을 설치할 수 없는 단말(회사 관리 기기 등)이 있을 때.

### 8.4 일상 운영

| 작업 | 명령 |
|---|---|
| 초대 코드 발급 | `sudo -u _signalize signalize-server -c /usr/local/etc/signalize/config.toml invite create --uses 1 --days 7 --note 이름` |
| 초대 목록, 취소 | `invite list`, `invite revoke <list 의 8자리 ID 또는 코드 원문>` |
| 계정 목록, 삭제 | `account list`, `account delete <ACI>` |
| 상태 | `sudo launchctl print system/com.signalize.server` |
| 재시작 | `sudo launchctl kickstart -k system/com.signalize.server` |
| 로그 | `/usr/local/var/log/signalize/server.log`. 회전 없음, 비우려면 재시작 직전 `: > server.log` |
| 백업 | 5.3 의 `.backup` 명령 |
| 제거 | `sudo ./deploy/macos/uninstall.sh` (데이터는 남김) |

로그 회전을 두지 않은 이유: launchd 가 로그 파일을 계속 열고 있어 newsyslog 로 돌리면 재시작 전까지 옛 파일에 쓴다. info 수준에서는 가입, 정리 작업 정도만 남아 양이 적다.

## 9. 변경 가이드

| 하려는 일 | 손댈 곳 | 테스트 |
|---|---|---|
| 엔드포인트 추가 | `entities.rs` 타입, `routes/` 핸들러, `lib.rs::api_router` 한 줄, 4장 표 | `tests/api.rs` 에 시나리오 |
| 원본 계약 변경 추적 | 원본 컨트롤러와 entities 를 diff, 4장 표의 필드 갱신 | 해당 시나리오 |
| 스키마 변경 | `db.rs` `MIGRATIONS` 뒤에 추가, 5.1 표 | 빈 DB와 이전 버전 DB 둘 다로 기동 |
| 설정 추가 | 7.1 | `check-config` |
| 레이트리밋 버킷 추가 | `ratelimit.rs` `Bucket` 열거형(완전 일치 match 라 빠진 곳은 컴파일 오류로 드러남), `state.rs::per_minute`, 6.3 표 | |
| 저장소 교체(Postgres 등) | `db.rs` 만. 핸들러는 `Db::call` 클로저 안의 SQL 만 의존 | 전체 |
| 비밀번호 해시 교체 | 6.2 의 3번 | `crypto` 단위 테스트 |

### 9.1 검증 명령

```
cargo test             # 단위 7건 + 통합 4건
cargo clippy --all-targets
cargo build --release
```

통합 테스트(`tests/api.rs`)는 실제 TCP 포트로 서버를 띄우고 가입, 키, 409/410, WebSocket 전달과 ack, 실시간 푸시, 봉인 발신자, WS 경유 REST, 가장 시도, 중복 연결 4409, 재가입, 계정 삭제, 인증 실패 제한, 본문 한도를 확인한다.

## 10. 원본 대비 차이 목록

| 번호 | 항목 | 원본 | 이 서버 | 이유 |
|---|---|---|---|---|
| D1 | 가입 인증 | SMS/음성 인증 세션 | 초대 코드를 `sessionId` 에 | SMS 게이트웨이 비용, 폐쇄형 운영 |
| D2 | 저장소 | FoundationDB, DynamoDB, Redis | SQLite 파일 1개 | 경량 |
| D3 | 프리키 서명 검증 | 서버에서 검증 | 하지 않음 | 6.4 |
| D4 | 익명 WebSocket | 허용 | 거부 | 익명 API 없음 |
| D5 | WS 쿼리 인증 | 없음 | 선택 허용 | 브라우저 |
| D6 | 푸시 알림 | APNs, FCM | 없음 | 애플, 구글 개발자 계정과 인증서 필요 |
| D7 | 장치 | 최대 6, 연결 가능 | 주 장치 1 | 범위 |
| D8 | 레이트리밋 | Redis 분산 | 프로세스 메모리 | 단일 프로세스 |

## 주석

### 출처
1. Signal-Server 31b8eca (aahnz/signalize-server 미러와 동일 확인), `service/src/main/java/org/whispersystems/textsecuregcm/` 의 `controllers/RegistrationController.java`, `controllers/KeysController.java`, `controllers/MessageController.java`, `controllers/AccountController.java`, `controllers/DeviceController.java`, `controllers/KeepAliveController.java`, `websocket/WebSocketConnection.java`, `websocket/WebSocketAccountAuthenticator.java`, `auth/SaltedTokenHash.java`
2. 원본 protobuf: `service/src/main/proto/TextSecure.proto`, `websocket-resources/src/main/proto/WebSocketProtocol.proto`

### 등급 표기
본문의 [공식]은 위 원본 코드를 직접 확인한 것, [학습]은 사전 지식, [미확인]은 실측하지 못한 것이다.

### 라이선스
원본 Signal-Server 는 AGPL-3.0 이다. 이 서버는 원본의 API 계약과 protobuf 정의를 옮겼으므로 같은 AGPL-3.0-only 로 둔다(`Cargo.toml`). 네트워크로 서비스하면 이용자에게 소스 제공 의무가 생긴다. 의존 크레이트는 MIT, Apache-2.0, BSD 계열, Zlib, Unicode-3.0 로 모두 AGPL 과 양립한다. SQLite(번들)는 퍼블릭 도메인이다.

### 변경 이력
| 날짜 | 내용 |
|---|---|
| 2026-12-18 | 최초 작성 |
