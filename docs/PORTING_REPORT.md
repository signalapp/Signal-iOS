# signalize 분석 및 포팅 보고서

| 항목 | 값 |
|---|---|
| 문서 종류 | 보고서 |
| 기준일 | 2026-12-18 (KST) |
| 대상 | aahnz/signalize (Signal-iOS 8bbac78), aahnz/signalize-server (Signal-Server 31b8eca), 산출물 `web/`, `server/` |
| 상태 | 초안 |

## 1. 결론

1. 두 저장소 모두 원본 그대로인 미러다. signalize 는 Signal-iOS 8bbac78 과 파일 차이 0건, signalize-server 는 Signal-Server HEAD 31b8eca 와 같은 커밋이다 [공식].
2. iOS 앱 전체를 웹으로 옮기는 것은 현실적이지 않다. 코어가 libsignal(Rust), RingRTC, SQLCipher 에 묶여 있고 공식 브라우저 빌드가 없다. 그래서 화면 구조와 흐름, 표시 규칙만 옮긴 UI 프로토타입(`web/`)을 만들었다.
3. 서버는 Java, FoundationDB, DynamoDB, Redis 구성을 Rust 단일 프로세스와 SQLite 로 줄인 `server/` 를 만들었다. 메시지 중계에 필요한 계약만 원본과 같게 맞췄다.
4. 무수정 iOS 앱은 이 서버에 붙지 않는다. 자세한 이유는 `server/docs/COMPATIBILITY.md`.

## 2. 원본 분석

### 2.1 Signal-iOS

| 모듈 | Swift 줄 수(약) | 역할 |
|---|---|---|
| `Signal/` | 284,000 | 앱 화면(ViewController, 대화 화면 CV*) |
| `SignalServiceKit/` | 372,000 | 저장(GRDB, SQLCipher), 네트워크, 메시지 처리 |
| `SignalUI/` | 96,000 | 공용 UI 컴포넌트 |

주요 의존성: libsignal 0.109.2, RingRTC 2.78.0, GRDB(signal 포크), SQLCipher, MobileCoin, swift-protobuf, Lottie, SDWebImage. 라이선스 AGPL-3.0.

### 2.2 Signal-Server

Java 파일 1,256개. 저장소는 FoundationDB, DynamoDB, Redis 클러스터를 쓴다. 메시지 수신은 WebSocket 으로만 하며 REST 로 메시지를 가져오는 경로는 없다.

## 3. 웹 포팅(`web/`)

### 3.1 옮긴 것

| 영역 | 옮긴 규칙 | 근거 원본 |
|---|---|---|
| 대화 목록 | 고정 최대 4개, 고정하면 보관 해제, 보관하면 고정 해제, 안 읽음 필터 | `PinnedThreadManager`, RemoteConfig 기본값 |
| 대화 화면 | 3분 이내 말풍선 묶음, 반응 있으면 묶지 않음, 날짜 헤더, 안 읽음 구분선 | `CVItemViewState.swift` |
| 날짜 | 오늘, 어제, 요일, 6개월 기준 표기 | `DateUtil.swift`, `DateUtilTest.swift` 사례 이식 |
| 전송 상태 | 보내는 중 > 대기 > 실패 > 보냄, 열람 > 읽음 > 전달 > 보냄 | `TSMessage+RecipientState.swift` |
| 사라지는 메시지 | 7개 프리셋, 읽은 시점부터 타이머 | `DisappearingMessagesConfigurationRecord` |
| 문자열 | 한국어 번역을 원본 키 그대로 | `ko.lproj/Localizable.strings` |

### 3.2 옮기지 않은 것

| 항목 | 이유 |
|---|---|
| 종단간 암호화 | libsignal 브라우저 빌드 없음 |
| 통화 | RingRTC 와 TURN 서버 필요 |
| 스토리 | 화면 자리만 둠 |
| 첨부, 미디어 | 서버 CDN 없음 |
| 장치 연결 | 서버 프로비저닝 없음 |
| 프로필 사진, 이름 동기화 | 서버 프로필 없음 |
| 본문 서식(굵게 등), 메시지 편집 | 범위 축소 |
| 결제 | MobileCoin, 범위 밖 |

### 3.3 검증

| 항목 | 결과 |
|---|---|
| 단위 테스트(vitest) | 37/37 통과 |
| 타입 검사(`tsc -b`, strict, noUncheckedIndexedAccess, exactOptionalPropertyTypes) | 오류 0 |
| 브라우저 e2e(Playwright, 데스크톱과 모바일) | 27/27 통과, 런타임 오류 0 |
| oxlint | 경고 2건 남음(react-refresh only-export-components, 개발 중 HMR 에만 영향) |

## 4. 서버(`server/`)

명세는 `server/docs/SERVER_SPEC.md`. 요약 수치:

| 항목 | 값 |
|---|---|
| 코드 | Rust 약 3,600줄(테스트 포함) |
| release 바이너리 | 약 5.3MB |
| 기동 직후 RSS | 약 7.6MB (리눅스 x86_64) |
| 테스트 | 단위 7, 통합 4, 모두 통과 |
| clippy | 경고 0 |

## 5. 남은 일

| 우선 | 일 | 위치 |
|---|---|---|
| 1 | 웹에 전송 어댑터와 초대 코드 가입 화면 추가 | `web/src/store/` |
| 2 | 브라우저 E2EE 방식 결정(WebCrypto 자체 구현 또는 libsignal WASM) | `server/docs/COMPATIBILITY.md` 3.3 |
| 3 | 맥미니 실기 설치 검증(`install.sh`, launchd) | `server/deploy/macos/` |
| 4 | 필요 시 프로필, 첨부 등 서버 기능 확장 | `server/docs/SERVER_SPEC.md` 9장 |

## 주석

### 출처
1. Signal-iOS 8bbac78, Signal-Server 31b8eca (각 미러와 대조)

### 라이선스
두 원본 모두 AGPL-3.0 이므로 `web/`, `server/` 도 AGPL-3.0 을 따른다. 데모 데이터는 가상 인물이며 Signal 상표, 로고는 쓰지 않았다.

### 변경 이력
| 날짜 | 내용 |
|---|---|
| 2026-12-18 | 최초 작성 |
