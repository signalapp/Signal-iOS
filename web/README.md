# signalize web

| 항목 | 값 |
|---|---|
| 문서 종류 | 안내 |
| 기준일 | 2026-12-18 (KST) |
| 대상 | `web/` React 19 + TypeScript 7 + Vite 8 |
| 상태 | 프로토타입 |

## 1. 무엇인가

Signal-iOS 의 화면 구조와 흐름(대화 목록, 대화, 설정)을 브라우저로 옮긴 UI 프로토타입이다. 서버 대신 브라우저 IndexedDB 에 저장하는 목업 백엔드로 동작한다. 데모 데이터는 모두 가상 인물이다.

## 2. 실행

```
npm install
npm run dev            # 개발 서버
npm test               # 단위 테스트 (vitest)
npm run build          # dist/ 빌드
npm run build:single   # HTML 한 파일로 빌드 (dist/index.html)
npm run lint           # oxlint
```

## 3. 구조

| 경로 | 내용 | 원본(Signal-iOS) |
|---|---|---|
| `src/model/types.ts` | 스레드, 메시지, 수신 상태 타입(판별 유니온) | `TSThread`, `TSMessage`, `TSOutgoingMessageRecipientState` |
| `src/logic/dateUtil.ts` | 날짜 표시 규칙 | `SignalServiceKit/Util/DateUtil.swift` |
| `src/logic/receiptStatus.ts` | 전송 상태 우선순위 | `SignalServiceKit/Messages/Interactions/TSMessage+RecipientState.swift`, `SignalUI/Utils/MessageRecipientStatusUtils.swift` |
| `src/logic/itemViewState.ts` | 말풍선 묶음, 날짜 헤더, 안 읽음 표시 | `Signal/ConversationView/Loading/CVItemViewState.swift` |
| `src/logic/chatList.ts` | 고정(최대 4), 보관, 검색 | `Signal/src/ViewControllers/HomeView/Chat List/`, `SignalServiceKit/PinnedThreadManager/` |
| `src/logic/disappearing.ts` | 사라지는 메시지 시간 프리셋 | `SignalServiceKit/Contacts/DisappearingMessagesConfigurationRecord.swift` |
| `src/i18n/ko.ts` | 한국어 문자열(원본 키 유지) | `Signal/translations/ko.lproj` |
| `src/store/` | IndexedDB 저장, 목업 백엔드 | 해당 없음 |
| `src/ui/` | React 화면 | `Signal/` 각 ViewController |

## 4. 목업 백엔드 동작

| 동작 | 흉내 내는 방식 |
|---|---|
| 전송 상태 | 보냄 0.6초, 전달됨 1.6초, 읽음 3.6초(읽음 확인 설정이 꺼지면 생략) |
| 상대 응답 | 4.2초에 입력 중 표시 후 자동 답장 |
| 전송 실패 | 설정의 "네트워크 실패 흉내" 켜면 실패, 다시 보내기 가능 |
| 사라지는 메시지 | 읽은 시점부터 타이머, 1초마다 만료분 삭제 |

실제 서버 연결 방법은 `server/docs/COMPATIBILITY.md` 3장.

## 주석

### 라이선스
원본 Signal-iOS 는 AGPL-3.0 이다. 이 코드는 원본의 로직을 옮겼고 한국어 문자열을 원본 번역에서 가져왔으므로 AGPL-3.0 을 따른다. Signal 이름, 로고, 아이콘은 쓰지 않았다.

### 변경 이력
| 날짜 | 내용 |
|---|---|
| 2026-12-18 | 최초 작성 |
