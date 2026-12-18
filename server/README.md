# signalize-server

| 항목 | 값 |
|---|---|
| 문서 종류 | 안내 |
| 기준일 | 2026-12-18 (KST) |
| 대상 | signalize-server 0.1.0 (Rust 1.88 이상) |
| 상태 | 초안 |

## 1. 무엇인가

Signal-Server 의 메시지 전송 계약을 따르는 경량 홈서버다. 단일 바이너리(release 약 5.3MB), SQLite 파일 하나, 기동 직후 RSS 약 7.6MB(리눅스 실측). 초대 코드로만 가입할 수 있다.

## 2. 빠른 시작

```
cargo build --release
./target/release/signalize-server check-config                  # 설정 없이 기본값 확인
./target/release/signalize-server invite create --uses 1 --days 7
./target/release/signalize-server serve                          # 127.0.0.1:8080
```

설정 파일을 쓰려면 `config.example.toml` 을 복사해 `--config` 로 넘긴다. 맥미니 상시 운영은 `deploy/macos/install.sh`.

## 3. 문서

| 문서 | 내용 |
|---|---|
| `docs/SERVER_SPEC.md` | API 계약, 데이터 모델, 보안 모델, 설정, 운영, 변경 가이드 |
| `docs/COMPATIBILITY.md` | web 프로토타입, iOS 앱과의 호환성 점검 |
| `docs/ios_api_paths.txt` | iOS 소스에서 뽑은 REST 경로 목록 |
| `../docs/STYLE.md` | 문서 서식 규칙 |

## 4. 검증

```
cargo test                   # 단위 7 + 통합 4
cargo clippy --all-targets   # 경고 0
```

## 주석

### 라이선스
AGPL-3.0-only. 원본 Signal-Server(AGPL-3.0)의 API 계약과 protobuf 정의를 옮겼기 때문이다. 의존 크레이트 라이선스는 `docs/SERVER_SPEC.md` 주석부.

### 변경 이력
| 날짜 | 내용 |
|---|---|
| 2026-12-18 | 최초 작성 |
