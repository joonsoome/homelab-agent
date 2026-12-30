# DGX Inventory — Decision Routing 및 OpenCode 하네스

최종 갱신: 2026-12-31 (KST)

공개용 사본이다. 개인 세션·프로젝트 식별자 및 클라이언트 키 이름을 익명화했다. 실측 수치와 결정 정책은 유지했다.

기준 클러스터 인벤토리: `AGENT-DGX-INVENTORY.md`

Nemotron Decision, LiteLLM 모델 선택, OpenCode 컨텍스트 및 서브에이전트 위임의 운영 이력과 검증 결과를 관리한다. 과거 기록의 수치와 정책은 당시 상태다.

## 1. 현재 운영 스냅샷

| 구성 | 2026-12-29 확인값 |
|---|---|
| Nemotron | gx10 resident nemotron-decision-8b, context 8192, parallel 1, /v1/systemone |
| LiteLLM | CT112 /root/litellm/decision_router.py, agent aliases 두 개, shadow mode 0 |
| DeepSeek agent | quality-first, 기본 fallback high |
| Qwen agent | speed-first, 기본 fallback opencode |
| DeepSeek native / LiteLLM | context 1,048,576 / input 917,504 / output 131,072 |
| DeepSeek OpenCode | input 409,600, output 131,072, buffer 15%, 자동 압축 348,160 |
| Qwen | shared KV 524,288, dynamic per-request context up to 524,288, LiteLLM input 491,520 / output 32,768 |
| DCP | direct flash/high 및 DeepSeek agent min 200,000 / max 300,000, Qwen agent min 200,000 / max 300,000 |
| Decision | v2.1 (policy version 3), 4 questions/5s, stage ≥4 cycles, periodic ≥8 cycles, 4-cycle cooldown, session TTL 3600s/cache TTL 300s/CB 3 failures per 60s |
| OpenCode context | decision-context plugin, skill/namespace/MCP instructions 필터링 |

## 2026-12-29 — Decision policy v2 실제 적용

- 사용자 승인으로 CT112 Decision Router를 두 agent alias에 적용했다. direct alias DB 설정, 모델 서버 및 모델 파라미터는 기존 값 유지. 서비스 변경 전 DeepSeek live connections/waiting 0, Qwen 8 slots idle, gx10 OpenCode busy session 0 확인. LiteLLM 컨테이너 1회 재시작(준비까지 약 1분 20초), health/liveliness HTTP 200 복귀. 공유 DCP 변경 및 gx10 OpenCode reload 성공.
- 재판정: 초기/명시 모델/새 사용자/새 이미지/메시지 감소(compaction 추정)/연속 실패 2회/실제 context error/도구 종류 변화/8개 신규 요청 주기. 모델 전환 후 일반 주기/도구 변화 재판정은 4 cycle 유지. 기존 Redis state의 policy version 불일치 시 첫 요청에서 재판정한다. 동일 메시지 반복은 cycle 중복 집계하지 않는다. 기존 도구 결과를 유지하는 경로에서도 capability, 호환성 및 context guard를 적용한다.
- 난도: 기존 direct DeepSeek instruct 우선 분기 제거. 단순 QA·검색·포맷 및 일반 이미지 인식 Qwen instruct, 국소 코드 수정·tool flow 난도 ≤2.5 Qwen opencode (2.5 초과~3.0 미만은 task confidence ≥0.7), 중간 추론 Qwen thinking, 설계/실패/높은 난도 DeepSeek high, 복잡 디버깅 또는 ≥3.5 max. 새 이미지 저난도는 Qwen 우선, reasoning history가 있으면 Qwen opencode 등 호환 모델 유지. 영상 Qwen 강제 및 사용자 명시 모델 선택 유지(호환성/하드 context 한도 적용).
- 예산: Qwen 전환 soft 180,000, hard 229,376; DeepSeek native tokenizer /v1/tokenize로 대형 텍스트 요청의 input 917,504 검사. Qwen template/tokenize 실패 시 DeepSeek로 fallback(영상은 명시적 압축 오류). 이미지당 8192 토큰의 보수적 추정 여유를 사용하며 실제 이미지/영상 토큰은 상류가 결정한다. 두 max token 필드가 함께 있으면 같은 값으로 정렬하고 route 출력 최대 32,768/131,072 적용. 작은 요청은 tokenizer 호출 생략.
- 실패: 구조화된 tool status/exit code 및 제한된 실패 prefix로 판정, 동일 batch 중복 집계 방지, 실제 proxy post-call outcome을 request ID별로 기록해 오래된 결과가 새 요청을 덮지 않게 함. 실제 non-stream 성공이 다음 호출에 적용되는 것 확인. 스트리밍은 성공 hook 기록이 없는 경우 새 메시지 진행을 성공의 간접 신호로 사용한다. 실제 provider failure 및 context error 복구는 격리 mock 검증.
- DCP: DeepSeek agent 200K/300K, Qwen agent 120K/170K(다른 모델 값 보존), JSON semantic 확인 및 설치된 DCP의 모델별 숫자 schema 검사. 강제 compaction은 기존 OpenCode 정책을 따른다. 다른 호스트의 기존 OpenCode 런타임은 새 설정을 로드하기 위해 해당 프로세스에서 reload가 필요할 수 있다.

### 검증 결과

| 검증 | 결과 |
|---|---|
| 격리 callback | route assertion 20건 및 context/output/failure 검사 PASS |
| 실제 Nemotron 분류 | read 0.90 → Qwen instruct, edit 0.98 → Qwen opencode, image 0.97 → Qwen instruct, complex debug 3.45 → DeepSeek max |
| DeepSeek agent 실제 API | text stream READY, image Blue, 국소 코드 수정 beta, tool call/result 왕복 PASS |
| Qwen agent 실제 API | 동일 4종 PASS |
| 실제 Redis | 두 alias 일반 text/image Qwen instruct, 편집/tool Qwen opencode; tool 결과 재호출은 previous_outcome=success 및 failure_count=0 |
| Native tokenizer | Qwen 192,022 tokens → 전환 soft guard DeepSeek high, 232,022 → hard guard DeepSeek high (실제 생성 없음) |
| 런타임 | LiteLLM health 200, DeepSeek health OK, callback SHA-256 후보/배포 동일, shadow mode 0 유지 |

처음 소형 편집 시험에서 Qwen opencode의 512 tokens 출력 한도로 content가 비었다. 기존 xhigh reasoning 프로필의 제약이며, 8192 출력 예산의 단일 라인 수정 재시험에서 두 agent 모두 정상 완료했다. 해당 direct model reasoning 설정은 이번 변경 범위에서 유지했다.

아직 실제 기존 장기 세션의 전체 성공률 및 컨텍스트 오류 재발 여부, 이미지 인식 정확도/latency 비교, 1M DeepSeek 경계 부하, 작업 checkpoint 자동 생성 및 Qwen 서브에이전트 자동 위임은 미검증/후속 구현 항목이다. 주기 재판정 및 context recovery는 mock 테스트에서 검증했고 장기 실제 세션 결과 관찰이 필요하다.

### 백업 및 롤백

- CT112 /root/litellm/backups/decision-agent-20261229/decision_router.before.py, config.before.yaml. 원본 callback 복원 후 LiteLLM 재시작. 재시작 전 active 요청 확인.
- gx10 /home/bear8203/backups/decision-agent-20261229/의 dcp.before.jsonc, decision_router.before.py, decision_router.candidate.py, test_candidate.py, smoke.py, tool-smoke.py 및 결과 로그. DCP 변경된 agent 두 모델 항목만 원복해 후속 설정 변경 보존, 안전한 시점에 OpenCode reload.
- Redis key는 삭제하지 않았다. policy version으로 이전 세션 상태를 재판정하며 TTL 이후 자연 만료된다.

## 2. 2026-12-29 — 장기 세션 진단 및 임계값 검토

대상 long-horizon visual validation session ([session-id-redacted], [project-redacted], deepseek-v4-flash-agent). DB v2 및 Redis 라우팅 로그 읽기 전용 조사.

- 입력 peak 347,836 tokens(캐시 포함), 10:49 auto compaction 및 19:04 manual compaction 완료. DCP compress 성공 24회, 주입 ID 불일치 오류 1회(초기 조사 시점).
- 최근 tool calling 정상. DB와 TensorFold/LiteLLM 로그에서 사용자 보고 context length 오류 원문 미확보. 실제 실패 요청 및 재시도 이벤트가 없어 직접 원인 미확정.
- 파일 읽기 결과 최대 약 256KB(저장된 tool part 크기), 동일 대형 읽기 반복 확인.

### 라우팅 편중 (후속 조회)

| 실제 라우팅 | 건수 | 비율 |
|---|---:|---:|
| DeepSeek high | 419 | 78.3% |
| DeepSeek max | 116 | 21.7% |
| Qwen | 0 | 0% |
| 합계 | 535 | 100% |

| Decision source | 건수 |
|---|---:|
| session_keep | 518 (96.8%) |
| nemotron_failure_fallback | 13 |
| nemotron | 4 |

trigger는 tool_flow_keep 514, repeated_failure 13, continuation_keep 4, initial 4. failure_count 최대 58.

533개 사용량 기록이 있는 assistant 호출을 DeepSeek tokenizer 기준으로 분류했다.

| 입력 토큰 | 호출 수 |
|---|---:|
| ≤180,000 | 202 |
| 180,001–200,000 | 38 |
| 200,001–229,376 | 77 |
| >229,376 | 216 |

180K 이하 구간에서 read 174, shell 106, edit 47, grep 4, write 2 등 도구 호출이 관찰됐다. 한 요청에 여러 도구가 포함될 수 있다. Qwen tokenizer 실측과 작업 성공률은 별도 검증이 필요하다.

실제 초기 사례는 08:41:48 입력 24,316에서 read 2회, 08:41:53 25,999에서 read 3회, 08:44:17 42,842에서 read 3회, 08:47:07 93,062에서 read 3회다. Qwen으로 재판정할 기회가 있었다.

### 현행 난도 및 confidence 기준

| 조건 | DeepSeek agent | Qwen agent |
|---|---|---|
| 단순 수정, 난도 ≤1.5, needs_tools=false | DeepSeek instruct | Qwen opencode (≤2.5) |
| 포맷/반복 수정 | DeepSeek instruct | 모델 판정 또는 기존 정책 |
| coding/tool, 난도 ≤2.5 | Qwen opencode | Qwen opencode |
| 일반 QA/other, 난도 ≤1.5, reasoning=false | Qwen instruct | Qwen instruct |
| 중간 reasoning | Qwen thinking 후보 없음 | Qwen thinking (2.0–2.5) |
| 복잡 디버깅 또는 반복 실패 | DeepSeek max | DeepSeek high |
| 높은 난도 | ≥3.5 DeepSeek max | ≥3.0 high, ≥4.0 max |
| 모델 confidence | ≥0.6 (정책 override 다음) | ≥0.6 (정책 override 다음) |

현행 코드는 최신 사용자 요청을 분류하고 latest assistant content만 제공한다. tool_calls 이름/인자 및 작업 단계가 분류기에 직접 전달되지 않는다. 마지막 메시지가 tool result이면 tool_flow_keep가 우선되어 재판정하지 않는다. stage_change는 파싱하지만 target 선택에 사용하지 않는다. 텍스트 정규식 기반 실패 검사는 일반 파일 내용의 error/failure/exception도 포함하며 누적 카운터를 성공 시 초기화하지 않는다. DeepSeek agent의 단순 수정·포맷 정책이 Qwen 선택보다 우선하고 Qwen thinking은 후보 목록에 없다.

### Nemotron 개별 작업 판정 실측

실제 /v1/systemone에 합성 작업 4개를 개별로 보내고 현행 callback의 파싱 및 선택 함수를 로컬에서 실행했다. 기존 세션 및 Redis 상태를 변경하지 않았다.

| 작업 | difficulty | task_type | 현행 target |
|---|---:|---|---|
| 알려진 파일 탐색 및 validation 함수 찾기 | 0.252 | other | Qwen instruct |
| 승인된 국소 수정 및 집중 테스트 | 0.509 | simple_code_edit | DeepSeek instruct |
| 기존 screenshot capture 실행·판정 | 0.629 | tool_calling | Qwen opencode |
| 여러 모듈의 복잡한 간헐적 regression 진단 | 3.254 | complex_debugging | DeepSeek max |

판정 wall time 0.648–0.659초. 분류기 단독 시험이며 실제 Qwen 생성이나 전체 장기 작업 품질 시험은 하지 않았다. 국소 수정의 난도가 낮아도 현재 hard-coded 정책 때문에 DeepSeek로 선택됐다.

## 3. 제안 — 작업 단계별 재판정 및 난도 정책

### 재판정 조건 (최우선)

- 기존 tool call/result 쌍이 끝난 경계에서 실제 다음 작업을 판정한다. 최근 도구 이름, 입력 요약, 종료 상태, 실패 유형, 계획의 현재 단계를 Nemotron에 전달한다.
- 초기, 사용자 목표 변경, compaction 완료, 작업 단계 변경, 연속 실패 2회, 최대 8 assistant/tool cycle 경과 시 재판정 후보로 삼는다. 모델 변경 후 4 cycle 유지 조건을 두되 context/capability 오류 및 명시 모델 요청은 즉시 처리한다.
- DeepSeek에서 Qwen으로 history 전달 전 Qwen native template/tokenizer 기준 입력 검사. 제안 soft limit 180,000, hard input 229,376, 출력 32,768 및 비전 토큰 여유 고려. 180K 초과에서는 독립된 제한 컨텍스트의 Qwen 서브에이전트 우선, hard limit 초과는 DeepSeek 또는 compaction.
- 승인된 국소 구현, 파일 검색, 반복 작업, 테스트 실행, 로그/스크린샷 수집을 Qwen에 배정한다. 여러 단계 작업은 현재 단계 난도를 평가한다.
- 실패 카운터를 실제 provider 오류 및 구조화된 tool exit status 기반 연속 실패로 변경하고 성공 시 초기화한다. 같은 실패 결과 재전송은 중복 집계하지 않는다. 실제 실행 결과와 pending/actual target을 구별하여 기록한다.

### 초기 난도 후보 (shadow 검증 필요)

| 작업 유형 / 조건 | 제안 모델 |
|---|---|
| 명확한 읽기, 검색, 포맷, 반복 변환, 단순 QA (difficulty ≤1.5) | Qwen instruct |
| 승인된 국소 코드 수정, test 실행, tool flow (≤2.5) | Qwen opencode |
| 경계가 명확한 중간 난도 코딩 (2.5 초과~3.0, task confidence ≥0.7, 미해결 실패 없음) | Qwen opencode 시험 |
| 중간 추론 (2.0–2.5, 추론 중심) | Qwen thinking 후보 추가 후 시험 |
| 모호한 설계, 복합 통합, 실제 반복 실패 | DeepSeek high |
| 원인 불명 복잡 디버깅 또는 난도 ≥3.5 | DeepSeek max |

현재 2.5 coding cutoff 자체가 주요 원인이라는 근거는 없다. 단계 재판정과 간단한 작업을 DeepSeek instruct에 우선 배정하는 분기를 먼저 수정하고 3.0 확장은 별도 비교 실험에서 결정한다. 명시 모델, reasoning history 호환성, 영상 capability, token budget은 모든 정책보다 우선한다. Qwen max_tokens 및 max_completion_tokens를 동일 실제 예산으로 정규화한다.

### 이미지 인식 및 시각 검증 — Qwen 우선 정책

2026-12-29 사용자 선호를 반영해 이미지 인식 단계는 일반적으로 Qwen을 우선 후보로 평가한다. 2026-12-27 기존 합성 이미지/영상 smoke에서 양쪽 모델의 이미지 인식 및 Qwen 영상 처리가 정상임을 확인했다. 일반 이미지 인식의 상대적 속도 및 정확도는 실사용 데이터셋으로 비교 검증할 예정이다.

| 작업 | 우선 모델 |
|---|---|
| 일반 이미지 분류, 객체·색상·위치 식별, OCR, UI 스크린샷 읽기 | Qwen instruct |
| 스크린샷의 정해진 체크리스트 검증, UI 요소 확인 및 관련 도구 호출 | Qwen opencode |
| 여러 이미지 비교, 복합 시각 추론 | Qwen thinking 후보, 필요 시 DeepSeek high |
| 시각 증거와 코드/아키텍처의 복합 원인 분석, 판정 불일치·불명확한 이미지 | DeepSeek high/max |
| 영상 인식 | Qwen 비전 경로 (현행 영상 호환성 정책) |

후속 Redis 조회 시 해당 세션 548건 중 has_image=true 66건(DeepSeek max 36, high 30, Qwen 0), has_video=true 0건. has_image는 이전 첨부도 포함하므로 66건 모두 새로운 이미지 인식 요청임을 의미하지는 않는다.

현행 VISION_CAPABLE 집합에는 DeepSeek와 Qwen이 모두 포함된다. 이미지가 들어와도 기존 DeepSeek target을 계속 유지할 수 있으며, has_image는 과거 history 첨부까지 포괄한다. 따라서 **새 이미지·새 시각 검증 단계**에서 재판정을 촉발하고 이전 이미지 존재 여부만으로 모든 후속 단계를 Qwen으로 전환하지 않는다. Nemotron에는 이미지의 실제 내용 대신 인식 목적, 새 첨부 수, OCR/체크리스트 여부, 비교 및 추론 요구 수준을 전달한다.

장기 세션은 필요한 이미지·질문·판정 기준을 Qwen 서브에이전트에 전달하고 구조화된 관찰 결과(객체, 텍스트, 위치, 체크리스트, 불확실 항목)를 주 에이전트에 반환한다. 이미지의 실제 시각 토큰과 전체 입력 예산을 계산하여 context 한도를 준수하고 명시 모델 요청을 존중한다. 스크린샷 반복 수집·판정 시 이미지 원본의 반복 누적을 줄이며 원본 파일을 필요 시 다시 참조할 수 있도록 한다.

검증은 동일 이미지와 프롬프트, 출력 예산에서 OCR 정확도·객체/위치 판정·UI 체크리스트 정확도, 텍스트/이미지 혼합 장문, TTFT 및 전체 응답 시간을 측정한다. 명확한 일반 인식 Qwen 우선 배정과 복합 추론의 escalation을 shadow/E2E에서 검증한다. 현행 서비스 및 설정 변경 없음.

### 컨텍스트 및 복구 정책

| 기준 | 권장 동작 |
|---|---|
| 200K | agent DCP 압축 권유 적용 |
| 300K | 적극적 DCP 압축 및 작업 checkpoint |
| 340K | 선제 Compaction 후보 |
| 348,160 | 현재 OpenCode 자동 Compaction |
| provider context 오류 | 실제 입력 재계산, 압축 또는 독립 subtask, 동일 오류 재시도 제한 |

Checkpoint에 목표/완료 조건, 단계, 변경 파일 및 완료 목록, 검증 결과, 미해결 문제, 다음 단계를 보존한다. 제한된 Qwen 작업에는 필요한 파일·검증·작업 제약을 제공하고 주 에이전트가 결과를 검토한다.

### 검증 순서

1. DCP agent 기준과 단계별 telemetry 추가 검토.
2. 실제 세션 재판정 후보를 shadow 방식으로 재생하고 현재 정책과 비교. Qwen native 입력, context-compatible 비율, 예상 모델별 호출 및 전환 빈도 기록.
3. 읽기/검색, 국소 수정, 테스트, 복합 디버깅, 중간 구현의 격리 E2E 및 오류 주입으로 tool-call/response 정합성, 작업 성공, latency, cache hit, 반복 오류 여부 비교.
4. 단계 재판정 및 Qwen 단순 작업 정책 우선 적용 후 난도 cutoff 2.5/3.0 비교. 장기 세션에서 호출과 시간, token throughput, 작업 품질 측정. 특정 Qwen 비율 강제 목표는 설정하지 않는다.
5. 적용 전 CT112 callback/config 및 공유 OpenCode/DCP 백업, 격리 시험 후 안전한 시점에 restart/reload.

이번 작업은 Decision 관련 이력 15개 섹션 이관, Qwen 공유 KV/라우팅 복합 이력 1개 섹션 참조 복제, 최초 구축 보고서 통합, 읽기 전용 세션 조사 및 Nemotron 합성 분류 실측까지 완료했다. 이관 전 두 인벤토리 백업은 /home/bear8203/backups/decision-inventory-20261229/에 보존했다. 라우터·OpenCode 설정, 기존 세션 혹은 서비스 재시작은 수행하지 않았다.

## 4. 이전 운영 변경 이력

### 2026-12-19 — OpenCode 1M 자동 압축 임계점 점검

- 사용자의 확인 요청으로 OpenCode v2.6.4의 실제 모델 API `/api/model`을 조회한 결과 DeepSeek 3개 모두 `limit.context=1048576`, `limit.output=262144`, 별도 `limit.input` 없음. 전역 `compaction.auto=true`, `buffer=8000`이다. v2.6.4 `packages/core/src/session/compaction.ts`의 `inputWindow`/`calculateCeiling`에 따르면 현재 설정의 자동 압축 임계 추정치는 1040576토큰(1048576-8000)이다. 추정치는 모델 API 응답 및 해당 버전 소스 계산 결과이며 실제 1M 부하/압축 시험을 한 것은 아니다.
- 직전 독립 echo 시험에서 OpenCode가 `max_completion_tokens=256000`, LiteLLM이 `max_tokens=131072`를 함께 보냈고 TensorFold는 `max_tokens`를 우선했다. 그 조합 그대로의 요청은 입력+출력 예약 기준 917504토큰 초과 시 1M을 넘길 가능성이 있어, OpenCode의 1040576 압축 임계 이전에 context_length 오류/복구 압축이 필요해질 수 있다. 실제 1M 경계에서 재현하지 않았으며 요청별 설정/서버 동작에 따라 달라진다.
- 판단: 8K reserve는 현재 131072 출력 예산과 비교해 작다. 15% reserve라면 DeepSeek 임계 약 891290토큰이며 소형 모델에는 비율로 달리 작동한다. 전역 공유 설정이므로 변경 전 타 모델 및 긴 출력 영향 검토가 필요하다. 사용자 진행 중 high 세션 및 설정/서비스는 변경하지 않았다.

### 2026-12-19 — OpenCode DeepSeek 출력·자동 압축 및 DCP 기준 조정

- 사용자 요청으로 공유 `/prox-data/opencode/opencode.json`의 `compaction.buffer`를 8000에서 `15%`로 변경하고 DeepSeek 3개 alias의 `limit.output`을 262144에서 실제 LiteLLM 출력 기본값인 131072로 정렬했다. context 1048576, 기본 모델, timeout 900000, 기존 provider/플러그인은 유지했다. 15%는 전역 OpenCode 자동 압축에 적용되므로 Qwen 등 다른 모델도 모델 크기의 15% 여유를 두게 된다. DeepSeek 모델에 별도 input limit이 없으면 자동 압축은 약 891290 토큰에서 시작한다.
- LiteLLM 3개 DeepSeek 모델의 `model_info.max_tokens`/`max_output_tokens`를 131072, `max_input_tokens`를 917504로 정렬했다. `litellm_params.max_tokens=131072`, top_p 0.95 및 실제 추론 서버 context와 parallel은 유지했다. 이는 모델 광고값이며 별도의 하드 상한 보장으로 간주하지 않는다. `max_tokens`와 `max_completion_tokens`가 동시에 전송되는 기존 변환은 변경하지 않았다.
- DCP 3.2.2 (`@tarquinen/opencode-dcp@latest`, 기존 서버 active)의 공유 `/prox-data/opencode/dcp.jsonc`에 DeepSeek 3개 별칭만 `compress.modelMinLimits=50%`, `compress.modelMaxLimits=70%`를 설정했다. 각각 약 524288/734003토큰 기준의 완만/강한 압축 권유이며 강제 압축 지점이 아니다. DCP의 summaryBuffer 및 기타 기본값과 다른 모델 DCP 50000/100000 기본값을 보존했다. 기존 사용된 DCP `compress` 도구와 OpenCode 내장 자동 압축은 별도 기능이다.
- 검증: JSON 파싱 및 이전 파일과 비교해 의도한 필드만 변경, 공개 DCP JSON schema 통과. 독립 `opencode run --standalone` echo에서 high `max_completion_tokens=131072`를 전송하며 DCP 플러그인 로드, LiteLLM `/model/info` 및 `/v1/models` 3개 alias metadata 일치, LiteLLM 기본 채팅 HTTP 200, TensorFold health 정상. 실제 1M 경계/자동 압축/DCP nudge 발동은 미시험이다. echo 시험은 임시 archived OpenCode 세션을 생성했다.
- 공유 CIFS 설정의 inotify 감시가 실패하는 환경이다. 진행 중인 사용자의 high 요청을 보호하기 위해 기존 OpenCode background/standalone 프로세스에 location reload/재시작을 하지 않았다. 파일은 저장됐고 새 standalone 인스턴스에서 검증됐지만 기존 프로세스는 이전 설정을 계속 가질 수 있다. 사용자 작업 완료 후 `opencode reload`로 background server의 모든 location을 재구축해야 한다(대기 중인 permission/form 취소, 실행 세션은 다음 단계 경계에서 새 서비스 사용). 기존 standalone 프로세스는 별도 재시작이 필요할 수 있으며 DCP 문서는 설정 변경 후 OpenCode 재시작을 안내한다.
- 백업: gx10 `/home/bear8203/backups/opencode-compaction-20261219/{opencode.before.json,dcp.before.jsonc,litellm.before.json}` (0600, directory 0700). 롤백은 공유 파일 두 개를 백업에서 복원하고 LiteLLM 3개 ID의 model_info 토큰 3필드를 백업값으로 PATCH, 안전한 시점에 OpenCode reload. TensorFold 및 LiteLLM 재시작은 하지 않았다.

### 2026-12-21 — OpenCode DeepSeek/Qwen 에이전트 위임 구성

- 사용자 요청으로 공유 `/prox-data/opencode/opencode.json`에 DeepSeek high의 `build` 및 신규 읽기 전용 primary `ask`와 Qwen4 OpenCode의 `explore`, `general`, `reviewer`, `summary`를 구성했다. 기존 `title`의 Qwen instruct 및 전역 기본 모델·provider·MCP 등은 유지했다. `ask`는 explore/reviewer에만 위임, explore/reviewer는 읽기 도구만, general 및 나머지 서브에이전트는 재위임을 금지했다. 파일별 권한 규칙은 공유 전역 허용 규칙 뒤에 적용된다.
- 공유 `/prox-data/opencode/AGENTS.md`에 사용자 제안의 역할·최대 2개 동시 위임(지침이며 강제 제한 아님)·파일 소유권·실패 대응·검증 및 한국어 응답 지침을 추가했다. 다른 호스트의 공유 설정에도 영향이 있다. 기존 프로세스에는 watcher 한계로 반영이 보장되지 않는다. 진행 중 사용자 세션 보호를 위해 reload/restart는 하지 않았다.
- 검증: JSON semantic 비교에서 agents만 변경; `opencode debug agents --standalone`으로 모델·에이전트·권한 규칙 로드 확인. 격리된 archived `ask` 실호출에서 explore 위임 및 README 첫 제목을 정답으로 반환했다. 격리된 archived `build` 실호출에서 general에 파일 생성 위임과 지정 파일의 바이트 확인을 수행했다. 전체 처리 속도 개선, 자동 위임 빈도, 강제 동시성, 모든 권한 우회 가능성은 검증하지 않았다. 테스트 로그 `/tmp/opencode-orchestration-{ask,build}-20261221.jsonl`, 테스트 파일 `/tmp/opencode-orchestration-check-20261221/`.
- 백업: `/home/bear8203/backups/opencode-orchestration-20261221/{opencode.before.json,AGENTS.before.md}`. 롤백은 후속 변경을 확인하며 해당 두 파일의 변경 부분을 복원하고 안전한 시점에 OpenCode location reload 또는 관련 standalone 재시작. 서비스 자체 재시작 없음.

### 2026-12-21 — OpenCode ask를 기존 plan으로 정정

- 사용자 정정에 따라 직전 오케스트레이션 구성의 신규 `ask`를 제거하고 기존 primary `plan`을 DeepSeek high에 지정했다. plan은 Qwen `explore`와 `reviewer`에만 위임하며 일반 편집 및 shell을 거부하고 기존 plan 파일 예외를 위한 권한 패턴을 설정했다. 내장 Plan system instructions는 유지했다. 전역 AGENTS의 ask 설명도 plan으로 정정했다. build 및 Qwen subagent 구성은 유지했다.
- 검증: `opencode debug agents --standalone`에서 ask 부재, plan primary/DeepSeek 모델, 내장 instructions 및 후순위 권한 규칙 로드 확인. 격리된 archived plan 실호출에서 explore에 README 첫 제목 탐색을 위임하고 정확한 결과를 반환했다(`/tmp/opencode-orchestration-plan-20261221.jsonl`). plan 파일 예외의 실제 쓰기 및 모든 권한 동작은 별도 시험하지 않았다.
- 공유 설정 변경 전 백업: `/home/bear8203/backups/opencode-plan-correction-20261221/{opencode.before.json,AGENTS.before.md}`. 진행 중 작업 보호를 위해 reload/restart는 하지 않았으며 기존 서버와 standalone은 별도 반영 필요. 롤백은 이후 변경을 확인해 관련 부분만 복원하고 안전한 시점에 reload한다.

### 2026-12-21 — OpenCode build 위임 지침 강화

- 사용자 요청으로 공유 `/prox-data/opencode/AGENTS.md` 상단에 build 전용 위임 기준을 추가했다. 비단순 다중 파일 조사 시작 시 `subagent` 도구로 explore 실행, 독립 구현·검증은 general, 중대한 변경 검토는 reviewer 사용을 구체화하고, Craft Anything 적용, 최대 2개, 파일 단독 소유, 중복 작업 회피, 사용자 제약 및 지연·실패 시 복구를 명시했다. 모델 및 agent 설정은 변경하지 않았다. 공유 설정을 이용하는 호스트의 새 OpenCode 세션에 영향이 있다.
- 검증: 단순 3파일 탐색 실험은 명시적 위임 요청 없이 직접 파일을 읽고 Qwen을 호출하지 않았다. 별도 다중 파일 조사·계획 실험은 명시적 위임 요청 없이 explore 서브에이전트를 호출했으나 주 에이전트도 중복해서 파일을 조사했다. 자동 위임 강제 또는 속도 개선은 보장되지 않으며, Craft Anything 실제 작업에서의 자동 위임은 미검증이다. 테스트 로그 `/tmp/opencode-delegation-auto{,2}-20261221.jsonl`; 격리 테스트용 파일 `/tmp/opencode-delegation-auto-20261221/`.
- 백업: `/home/bear8203/backups/opencode-build-delegation-20261221/AGENTS.before.md`. 진행 중 Craft Anything 작업 보호를 위해 프로세스 재시작·reload는 하지 않았다. 이미 실행 중인 standalone의 지침 반영 여부는 보장되지 않으며, 안전한 시점에 새 세션/프로세스가 필요할 수 있다. 롤백은 후속 변경을 확인하며 추가한 build 지침과 수정한 기존 행만 복원한다.

### 2026-12-21 — OpenCode Build 위임 기준 통합

공유 opencode.json의 agents.build.system에 새 작업과 재개 시 광범위한 검색 전 explore 호출, 중복 조사 방지, general 구현과 reviewer 검토 기준을 지정했다. 공유 AGENTS.md의 중복을 줄이고 Plan 및 공통 지침을 유지했다. standalone debug agents에서 system 일치와 모델 배정을 확인했고 JSON은 해당 system 외 백업과 동일하다. 추론 시험 및 기존 프로세스 reload 없음. 공유 호스트의 새 인스턴스에 적용된다. 롤백 시 /home/bear8203/backups/opencode-build-system-20261221-tytlswv8/ 두 파일에서 해당 변경만 복원한다.

### 2026-12-22 — OpenCode DeepSeek 조기 compaction 설정

- 두 개의 장시간 작업을 위한 사용자 요청으로 공유 `/prox-data/opencode/opencode.json`의 `litellm/deepseek-v4-flash` 및 `-high` 모델에만 `limit.input=409600`을 추가했다. 기존 context 1048576, output 131072, 전역 `compaction.buffer=15%`는 유지했으며 자동 compaction 추정 시점은 348160 tokens다. 공유 `/prox-data/opencode/dcp.jsonc`의 두 모델 압축 권유 min/max는 50%/70%에서 절대값 200000/300000으로 변경했다. DCP 권유는 강제 compaction이 아니다.
- 영향: 공유 설정을 사용하는 새 OpenCode 인스턴스의 DeepSeek 두 모델에 적용된다. 진행 중인 요청을 보호하기 위해 기존 background/standalone 프로세스를 reload 또는 재시작하지 않았다. CIFS 감시가 되지 않는 기존 환경상 해당 프로세스들은 안전한 시점의 `opencode reload` 또는 standalone 재시작이 필요할 수 있다. reload는 대기 중 승인·입력 양식을 취소할 수 있다. TensorFold/LiteLLM 설정 및 서비스는 변경하지 않았다.
- 검증: 두 JSON 파싱 및 변경 필드만 semantic 비교, 새 `opencode debug config --standalone`에서 두 모델 input 409600과 buffer 15% 확인, DCP 설치 코드에서 숫자 기준 허용 확인, TensorFold health OK (활성 연결 2). 실제 348k 자동 압축, DCP nudge, 동시 장시간 부하 및 기존 실패 세션 복구는 검증하지 않았다.
- 백업: `/home/bear8203/backups/opencode-deepseek-early-compaction-20261222-161937/` (0700, 파일 0600). 롤백은 DeepSeek 두 모델의 input 필드 및 DCP 두 모델의 min/max만 백업값으로 복원하여 이후 공유 설정 변경을 보존하고 안전한 시점에 OpenCode reload/standalone 재시작한다.

### 2026-12-23 Hermes-agent(192.168.0.113) — 프로필별 모델 alias를 신규 agent alias로 치환
- 변경: 사용자 요청으로 Hermes-agent 메인 및 프로필별 셋업의 모델 alias를 치환했다. 대상 활성 설정 파일: `/root/.hermes/config.yaml`, `/root/.hermes/profiles/{collaborator,developer,ops,planner,researcher}/config.yaml`, `/root/.hermes/profiles/planner/cron/jobs.json`, `/root/.hermes/profiles/researcher/cron/jobs.json`. 모든 `deepseek-v4-*` alias를 `deepseek-v4-flash-agent`로, 모든 `qwen4-*` alias를 `qwen4-35b-a3b-agent`로 치환했다(default, auxiliary vision/title_generation, MoA reference/aggregator, cron job model 포함). 메인/프로필 기본 모델 결과: default/collaborator/developer/planner/researcher = `deepseek-v4-flash-agent`, ops = `qwen4-35b-a3b-agent`. 백업/로그/세션/캐시/문서 파일은 변경하지 않았다.
- 영향: Hermes-agent의 메인 및 5개 프로필 설정과 planner/researcher cron 예약 작업 모델 참조가 신규 LiteLLM agent alias로 전환되어 Decision Router 경유로 라우팅된다. 기존 direct alias 설정은 미변경. Hermes 서비스 재시작으로 런타임 설정 반영.
- 백업: `/root/.hermes/backups/alias-agent-20261223/` (메인 config.yaml, 5개 프로필 config.yaml, planner/researcher cron/jobs.json 원본 보존).
- 검증: 치환 후 활성 설정 파일에서 잔존 `deepseek-v4-flash-high`/`deepseek-v4-flash-max`/`deepseek-v4-flash`/`qwen4-35b-a3b-instruct`/`qwen4-35b-a3b-thinking`/`qwen4-35b-a3b-opencode` 없음 확인. 모든 config.yaml YAML 파싱 및 cron jobs.json JSON 파싱 통과. `hermes-gateway`/`hermes-dashboard` 재시작 후 둘 모두 active 확인, dashboard `HERMES_DASHBOARD_READY port=9119` 및 9119 리스너 확인. 런타임 `hermes --profile <p> config get model.default` 결과 default/collaborator/developer/planner/researcher = `deepseek-v4-flash-agent`, ops = `qwen4-35b-a3b-agent` 확인.
- 롤백: `/root/.hermes/backups/alias-agent-20261223/` 원본 파일을 각 대상 경로로 복원 후 `systemctl restart hermes-gateway hermes-dashboard`.

### 2026-12-23 gx10 — NVIDIA Nemotron 3.5 Decision 8B 도입 + LiteLLM Decision Router + OpenCode decision-context 플러그인
- 변경:
  1. Nemotron 3.5 Decision 8B Q8_0 설치·서빙: 모델 `/home/bear8203/llama.cpp/models/nemotron-decision-8b-q8/NVIDIA-Nemotron-3.5-Decision-8B-Q8_0.gguf` (SHA-256 `fb6abf6cfa38b364c35c4ed1ef931d01cbc45c50d3c7823ac87d8d0fbfb6e4a7`). llama-swap override에 `nemotron-decision-8b` route 추가, `resident-local` 및 `on_startup.preload`에 포함. 최종 ctx 8192 선택(4096/8192/16384 실측 비교; 8192는 16384와 동일 latency이며 ~0.87GB RSS / ~4Gi MemAvailable 절약). 옵션: ctx 8192, parallel 1, batch/ubatch 8192, cache-ram 0, flash-attn on, jinja, no-ui, load-mode none, threads 12/12/2, poll 50, sleep-idle-seconds -1.
  2. LiteLLM Decision Router callback 구현: `/root/litellm/decision_router.py`를 컨테이너 `/app/decision_router.py`로 마운트, `/root/litellm/config.yaml`에 `decision_router.proxy_handler_instance` 등록. `deepseek-v4-flash-agent`와 `qwen4-35b-a3b-agent`만 intercept하며 기존 direct alias는 미변경. 신규 agent alias를 LiteLLM DB에 등록(`/model/new` + PATCH `/model/{id}/update`), 키 `[client-key-label-redacted]` 모델 목록 갱신. Shadow mode 검증 후 실제 routing 활성화(`decision_router:shadow_mode=0`). Redis 키: `decision_router:session:*` TTL 3600, `decision_router:decision:*` TTL 300, `decision_router:shadow_log`, `decision_router:latency`, `decision_router:shadow_mode`.
  3. OpenCode context 최적화 플러그인 구현: `/home/bear8203/.local/share/opencode-plugins/decision-context` (`@opencode/plugin` 2.2.7), `/home/bear8203/.config/opencode/opencode.json`에 `{package:..., options:{mode:"filter", dump:true}}` 등록. 키워드 기반 후보 축소 후 Nemotron `noul`로 skill/namespace 선택; `<available_skills>`, `## Namespaces`, `<mcp_instructions>`만 필터링하며 AGENTS.md/permissions 및 `event.tools`는 유지. `find-skills` 항상 유지, blender 요청 시 `blender-core` 강제 포함, 명시 요청 skill/namespace 강제 유지. 캐시 `sessionID:taskHash` max 1000, circuit breaker 3 failures/60s, timeout 2s, Nemotron 실패 시 원본 context fallback. CraftAnything builder는 OpenCode agent_cli를 사용하므로 동일 플러그인이 적용됨(별도 CraftAnything client 수정 불필요).
- 영향: 신규 agent alias만 decision routing 적용; 기존 direct alias와 기존 사용자 작업 무변경. Nemotron은 Qwen4/embeddinggemma-2/reranker와 co-resident로 유지(불필요한 unload 없음). ComfyUI active 상태 유지 및 메모리 contention 없음 확인. OpenCode/CraftAnything 초기 Skill/MCP context 축소.
- 백업: `/home/bear8203/llama.cpp/backups/llama-swap.gx10.overrides.yaml.before-nemotron-20261223`, `/home/bear8203/llama.cpp/backups/llama-swap.yaml.before-nemotron-20261223`, `/root/litellm/backups/config.yaml.before-decision-router-20261223`, `/root/litellm/backups/docker-compose.yml.before-decision-router-20261223`, `/root/litellm/backups/model_info.before-decision-router-20261223.json`, `/home/bear8203/.config/opencode/opencode.json.bak-decision-context-20261223`, `/home/bear8203/.config/opencode/opencode.json.bak-decision-context-filter-20261223`.
- 검증:
  - Nemotron `/v1/systemone` warm latency 0.243–0.250s (3회 실측), choice/noul/score 응답 정상.
  - LiteLLM router decision latency 28 samples: min 709.96ms, max 764.39ms, avg 736.87ms, p50 737.66ms, p95 755.08ms (<1s 목표 충족).
  - Shadow mode 검증 후 actual routing 검증 완료; agent alias 요청 200 OK 및 실제 target routing 확인. Circuit breaker fallback 검증: `cb_open` 강제 시 `circuit_breaker_fallback`/`nemotron_failure_default`로 default target(deepseek-v4-flash-high / qwen4-35b-a3b-opencode) 확인 후 키 삭제. Shadow rollback 검증: `shadow_mode=1`에서 응답 model alias 유지 및 shadow=true 기록 확인 후 `shadow_mode=0` 복원.
  - OpenCode baseline prompt tokens 20804 → filtered 14091 (32.3% 감소), Skill/MCP chars 21142+2796+3053 → 484+196+0 (일반 prompt). Blender prompt selected `["find-skills","blender-core","blender-export-pipelines"]`, latency 317ms, filtered prompt tokens 14346 vs baseline 20804. CraftAnything builder selected namespace `craft-anything`, filtered skills 1519 vs 21142, namespace 212 vs 2813, MCP instructions 1042 vs 4059, latency 811ms; CraftAnything chat 및 MCP tool 호출 정상 확인.
  - A/B/C/D benchmark (3회/조건): general_query avg elapsed A 1.020s / B 0.261s / C 0.469s / D 0.102s, success 100% all; simple_code_edit A 0.853s / B 0.260s / C 0.914s / D 0.061s, success 100%; multi_file_feature A 2.298s / B 1.207s / C 1.312s(success 0%, reasoning max_tokens 소진) / D 0.107s, success A/B/D 100%; complex_debugging A 5.127s(success 0%) / B 2.743s / C 2.859s(success 0%) / D 0.182s, success B/D 100%; tool_calling A 0.446s / B 0.208s / C 0.037s / D 0.037s, success 100%; test_failure_recovery A 2.509s / B 2.333s / C 1.379s(success 0%) / D 0.098s, success A/B/D 100%; multi_turn_tool_calling A 0.453s / B 0.255s / C 0.074s / D 0.076s, success 100%. Reasoning tokens: A 대비 B/D 대부분 0 또는 낮은 수준; C(thinking xhigh)는 max_tokens 소진으로 content 미생성.
  - Selection ratio(actual 56 entries): qwen agent → qwen4-35b-a3b-instruct 13, qwen4-35b-a3b-opencode 12, deepseek-v4-flash-high 3; deepseek agent → qwen4-35b-a3b-instruct 13, qwen4-35b-a3b-opencode 9, deepseek-v4-flash-max 3, deepseek-v4-flash 3.
  - GX10 메모리/성능: Nemotron RSS ~1.71GB, Qwen4 RSS ~13.5GB, ComfyUI MemoryCurrent ~4.3GB, MemAvailable ~39Gi, swap used ~39Gi. Qwen4 co-resident short prompt warm TTFT ~93–97ms / total ~107–117ms, cold ~553–591ms; ComfyUI `/system_stats` ram_free ~42.66GB, no contention/OOM 확인.
  - Auto-start 검증: llama-swap user service `enabled` + `Linger=yes`, generated config preload에 nemotron 포함; LiteLLM container restart policy `unless-stopped`, callback mount `/root/litellm/decision_router.py -> /app/decision_router.py` 유지; OpenCode plugin config 유지.
- 롤백: 백업 복원 → LiteLLM config.yaml/compose에서 callback 제거 후 LiteLLM 재시작; Redis `decision_router:shadow_mode=1` 설정 또는 관련 키 삭제; `opencode.json`에서 decision-context plugin 항목 제거 후 reload; llama-swap override 복원 후 config 재생성 및 안전한 시점에 llama-swap 재시작. 상세 백업 경로는 위 목록 참조.
- 최종 보고 저장: `/home/bear8203/261223-DECISION-MODEL-RESULT.md` (128 lines, 11037 bytes).

### 2026-12-23 gx10 — OpenCode 기본 모델을 deepseek-v4-flash-agent로 전환
- 변경: 사용자 요청으로 OpenCode 전역 설정 `/home/bear8203/.config/opencode/opencode.json`의 기본 모델 `"model"`을 `litellm/deepseek-v4-flash-high` → `litellm/deepseek-v4-flash-agent`로 전환. 프로바이더 `litellm.models`에 `deepseek-v4-flash-agent` 항목 추가(tools true, reasoning supported true, context 1048576 / input 409600 / output 131072). 에이전트별 모델(`title`/`build`/`explore`/`general`/`reviewer`/`summary`/`plan`)은 미변경 — 기본 모델만 전환.
- 영향: 새 OpenCode 세션의 기본 모델이 `deepseek-v4-flash-agent`(LiteLLM Decision Router 경유)로 변경. 기존 진행 중 세션과 에이전트별 모델 지정은 유지. LiteLLM DB 등록 및 키 허용 목록은 이미 완료된 상태(변경 없음).
- 백업: `/home/bear8203/.config/opencode/opencode.json.bak-default-model-agent-20261223`.
- 검증: 설정 JSON 파싱 및 `model`/모델 항목 확인. `opencode api post /api/location/reload` 후 `opencode models`에 `litellm/deepseek-v4-flash-agent` 노출 확인. 실제 세션 실행(`opencode run`)에서 build 에이전트가 `deepseek-v4-flash-agent`를 기본으로 사용하고 LiteLLM 라우팅이 `deepseek-v4-flash`로 동작 확인(응답 200).

### 2026-12-23 — OpenCode Build / Plan 개별 모델 초기화

- 사용자 요청으로 공유 `/prox-data/opencode/opencode.json`의 `agents.build.model`과 `agents.plan.model` (`litellm/deepseek-v4-flash-high`)을 제거했다. 두 primary agent는 전역 기본 모델 `litellm/deepseek-v4-flash-agent`를 따르며, 전역 기본값과 다른 agent의 모델·지침·권한은 유지했다. 공유 설정을 사용하는 다른 호스트에도 영향을 준다.
- 검증: 변경 전 JSON과 semantic 비교하여 두 필드 외 변경이 없음을 확인했고, `opencode debug agents --standalone`에서 Build와 Plan이 primary이며 개별 모델이 없음을 확인했다. 실제 추론 호출은 하지 않았다.
- 기존 작업 보호를 위해 실행 중인 OpenCode 서버나 standalone 프로세스를 reload/재시작하지 않았다. 공유 CIFS 감시 제약으로 실행 중 프로세스는 이전 설정을 유지할 수 있으므로 안전한 시점에 `opencode reload` 또는 해당 standalone 재시작이 필요할 수 있다. 기존 세션의 모델 선택도 별도일 수 있다.
- 백업: `/home/bear8203/backups/opencode-agent-model-reset-20261223-oWUsQ1/opencode.before.json`. 롤백은 이후 설정 변경을 보존하면서 해당 두 model 필드만 백업값으로 복원한다.

### 2026-12-27 — LiteLLM Decision Router 이미지 처리 점검

- 읽기 전용 설정·소스 점검과 합성 빨간 이미지 1회 API smoke를 수행했다. LiteLLM callback 활성, Redis shadow_mode=0, Nemotron 및 Qwen4 vision route loaded, Qwen4 mmproj 활성 확인. `deepseek-v4-flash-agent`의 새 세션에서 multimodal=true, Qwen4 instruct 선택, HTTP 200 `Red` 확인. 짧은 추론과 표준 status 로그가 생성됐으며 서비스·설정 변경이나 재시작은 없다.
- 라우터는 전체 messages의 image_url/image 등 첨부를 감지하지만 Nemotron에는 이미지 대신 [image] 및 multimodal 여부만 전달한다. 이미지 필요 여부를 묻는 별도 질문은 없다. 비전 강제는 Nemotron 결과 선택 분기에만 있어 session_keep, explicit_model, Nemotron 실패 및 예외 fallback에서는 우회되며 reasoning compatibility 재조정도 비전 선택을 덮을 수 있다. 오디오도 같은 multimodal로 묶여 Qwen vision으로 향할 수 있다. 각 우회 경로의 실제 요청 재현은 수행하지 않았다.
- `/model/info`에서 `deepseek-v4-flash-agent` supports_vision=false, `qwen4-35b-a3b-agent` true. 공유 OpenCode agent 모델 설정에는 이미지 capability 명시가 없다. 클라이언트별 이미지 업로드 및 전체 멀티턴은 미검증이며 capability 전파 동작은 확인되지 않았다. 변경 적용 없이 후속 수정 및 검증 필요.

### 2026-12-27 — Decision Router 양쪽 이미지 경로 및 capability 정정

- 사용자 요청에 따라 DeepSeek V4.1 TensorFold 직접 LiteLLM `deepseek-v4-flash`에 파란 PNG를 보내 HTTP 200 `Blue`를 확인했다. gx10 Qwen4의 BF16 projector 활성 및 이미지 응답도 확인했다. 이전 점검의 DeepSeek 비전 미지원 추정은 잘못됐으며, 현재 DeepSeek 1214 TensorFold Native CUDA Vision은 동작한다.
- CT112 `/root/litellm/decision_router.py`의 vision 후보에 DeepSeek instruct/high/max를 추가해 두 모델군 모두 이미지에 대해 정상 선택되도록 했다. 이미지 검사와 멀티모달 표식을 분리하고, 이미지 호환성 검사를 세션 유지·명시 선택·Decision 실패 및 reasoning 보정 이후의 공통 경로로 이동했다. 예외 기본 대상도 양쪽 모두 비전 지원이다. 오디오 지원을 광고하거나 오디오를 이미지로 처리하지 않는다. 자동 선택 정책, 모델 파라미터와 기존 세션 상태는 유지했다.
- LiteLLM 네 DeepSeek 배포(`deepseek-v4-flash`, `-high`, `-max`, `-agent`) `model_info.supports_vision=true`로 PATCH; Qwen agent는 이미 true. 5개 배포 비교에서 지정 필드 이외 모델 정보와 litellm_params 불변. 공유 OpenCode `/prox-data/opencode/opencode.json`의 두 agent에 input `[text,image]`, output `[text]` capability 설정; 기존에 없던 Qwen agent catalog 항목을 추가했다. 공유 설정을 사용하는 새 클라이언트에 영향; 기존 인스턴스 반영 여부 미확인.
- 영향: LiteLLM callback 반영을 위해 CT112 LiteLLM 컨테이너를 한 차례 재시작했고 초기화 중 약 1분 이상 프록시 연결이 중단됐다. 모델 서버와 Redis는 재시작하지 않았다. 원래 서비스 복귀 및 shadow_mode=0 확인. 재시작 중 발생한 연결 거부 2차례 시험은 준비 완료 후 재시험했다.
- 검증: 각 agent에서 DeepSeek instruct 또는 Qwen instruct를 지정한 텍스트 대화 후 동일 세션에 파란 PNG를 추가한 4개 조합 모두 HTTP 200 `Blue`; Redis 기록에서 각각 선택 모델 유지와 `has_image=true` 확인. 별도 신규 자동 결정 두 agent도 HTTP 200 `Blue`. 격리 테스트에서 Nemotron 실패 시 DeepSeek/Qwen 각 기본 모델로 이미지 호환 유지, 오디오는 이미지로 오인하지 않음 확인. OpenCode v2.6.7 `debug config --standalone`에 두 agent의 이미지 input 표시. 실제 OpenCode UI 첨부, 도구 이미지 반환, reasoning/high/max, 장문과 장애 상황의 실서비스 재현은 미검증.
- 백업/롤백: CT112 `/root/litellm/backups/decision-vision-20261227/decision_router.before.py`, `models.before.json` (민감 정보 포함 가능), gx10 `/home/bear8203/backups/decision-vision-20261227/opencode.before.json`. 후속 변경을 보존하여 callback 원복 후 LiteLLM 재시작, 각 DeepSeek 배포의 이전 supports_vision만 PATCH, 공유 OpenCode의 각 capability와 신규 Qwen 항목만 이전 상태로 복원한다. 재시작은 전체 프록시에 서비스 중단을 유발한다. 코드/시험 및 결과는 gx10 동일 백업 디렉터리에 보관.
- 남은 주의: 두 agent가 작은 Qwen과 큰 DeepSeek 사이를 전환하지만 DeepSeek agent의 기존 context/output 광고는 DeepSeek 기준으로 남아 있다. 긴 요청을 Qwen으로 전환할 때 한도 불일치 위험은 별도 검증이 필요하며 이번 이미지 작업에서 한도를 변경하지 않았다.

### 2026-12-27 — Decision Router 영상 입력 지원

- Qwen4 실제 /props vision/video=true, audio=false. DeepSeek TensorFold Native Vision 활성(TF_DSV41_VISION_NATIVE=1), 현재 video_url에 필요한 legacy sidecar 미사용. Qwen4 직접 MP4 input_video 및 LiteLLM video_url 합성 파란 영상 HTTP 200 Blue 확인. LiteLLM 직접 input_video는 500으로 거부됨.
- CT112 decision_router.py에 video_url/input_video 및 data:video MIME 감지, input_video를 video_url로 정규화, 영상 요청에 Qwen4 비전 경로 호환성 강제(명시 선택/세션 유지/Decision 실패/예외 포함) 추가. 두 agent와 Qwen instruct/thinking/opencode LiteLLM supports_video_input=true PATCH, 공유 OpenCode 두 agent 및 기존 Qwen 직접 카탈로그 항목 video capability 추가. 오디오/PDF native 광고는 하지 않음.
- 영향: LiteLLM 컨테이너 재시작으로 프록시 약 1분 이상 중단 후 복귀. 모델 서버 재시작 없음. 검증: 두 agent 각각 video_url/input_video 파란 MP4로 HTTP 200 Blue, 명시 DeepSeek 선택 시에도 Qwen video 경로로 전환. OpenCode debug config에서 두 agent video 입력 확인. 실제 UI 영상 첨부, 영상 음성, 긴 영상 및 PDF/음성 변환 경로는 미검증.
- 백업 및 복구: CT112 /root/litellm/backups/decision-video-20261227/{decision_router.before.py,models.before.json}, gx10 /home/bear8203/backups/decision-video-20261227/opencode.before.json. 후속 변경 보존하여 callback 복원 후 LiteLLM 재시작, supports_video_input만 복원, OpenCode의 해당 input capability 복원. gx10 동일 백업에 합성 MP4와 smoke 결과 보관.

### 2026-12-28 — Qwen4 512K 공유 컨텍스트 및 LiteLLM 컨텍스트 라우팅

- GX10 Qwen4 override에서 공유 KV 풀 262144 → 524288, `--parallel 8 --kv-unified --kv-unified-per-slot 262144` 적용. Q8 K/V, 12 GiB prompt cache, 기존 MTP/LoRA/vision 유지. 표준 framework wrapper로 config 생성·재시작. 변경 시 Qwen 슬롯 8개 모두 idle.
- CT112 LiteLLM DB의 Qwen instruct/thinking/opencode/agent 네 alias를 input 229376, output/max_tokens 32768로 PATCH. 기존 속성과 파라미터 보존 확인. DeepSeek 라우트의 입력/출력 설정은 유지. `router_settings.enable_pre_call_checks=true`, Qwen 4개 그룹의 context_window_fallbacks를 DeepSeek direct 그룹으로 구성. Decision callback은 큰 입력의 실제 Qwen apply-template/tokenize 결과를 사용하고 224K 초과 시 영상 제외 DeepSeek direct로 전환하며, Qwen 출력 요청을 32K로 제한한다. 영상의 실제 시각 토큰은 상류 서버가 계산한다.
- 공유 OpenCode `/prox-data/opencode/opencode.json`의 Qwen 4개 limit을 context/input/output 262144/229376/32768으로 정정. GX10 로컬 파일과 동일 inode 확인. 실행 중 OpenCode 프로세스 강제 reload 없음. 프록시 컨테이너 재시작 1회, GX10 모델 재시작 1회; gx10-2 모델 서버 재시작 없음.
- 검증: wrapper status와 `/running`, `/props`, `/slots` 모두 건강, 8개 슬롯 262144, Qwen 실제 args 524288/8/262144. 반복 raw chat READY (0.213/0.096 s, prompt cached 13/23 tokens). GX10 메모리 available 50 GiB, swap used 32 MiB. LiteLLM /model/info와 /router/settings 활성값 확인, 두 agent와 Qwen instruct 실제 READY HTTP 200, 두 agent 영상 Blue HTTP 200. 실제 Qwen tokenizer가 230022 토큰으로 센 합성 입력을 양쪽 agent callback에 넣어 DeepSeek high로 전환 확인(추론 실행 없음). 설치된 LiteLLM의 별도 mock router로 pre-call context fallback 확인. 512K KV 풀 포화 동시 부하와 230K 토큰 생성 실측은 하지 않음.
- 복구: GX10 `/home/bear8203/backups/qwen4-context-20261228/{override.before.yaml,generated.before.yaml,opencode.before.json}`, CT112 `/root/litellm/backups/qwen4-context-20261228/{config.before.yaml,decision_router.before.py,models.before.json}`. 이후 변경을 보존하면서 해당 설정과 모델 메타데이터/출력 한도를 복원하고 해당 서비스 재시작. GX10 로그 `/home/bear8203/llama.cpp/logs/update-20261228-185609.log`.

### 2026-12-29 — OpenCode 장기 세션 Decision 하네스 진단

- gx10 활성 `long-horizon visual validation session` (`[session-id-redacted]`, [project-redacted], deepseek-v4-flash-agent) v2 DB 및 CT112 Redis 라우팅 기록 읽기 전용 조사. 21:29 무렵 assistant 500회 이상, 입력 peak 347836(캐시 포함), 10:49 auto compaction과 19:04 manual compaction 완료, DCP compress 성공 24회/ID 불일치 오류 1회. 최근 응답은 tool-calls 정상, 저장된 provider context-length 오류 및 해당일 TensorFold/LiteLLM 로그에서 동일 오류 미확인. 실제 실패 요청 원문/재시도 이벤트 미확보로 원인 확정 불가.
- CT112 해당 세션의 조회된 508건 중 DeepSeek high 393건/max 116건 수준(조회 중 계속 갱신), Qwen 전환 없음. DeepSeek native 1048576 및 LiteLLM input 917504/output 131072, OpenCode input 409600/buffer 15%(348160 임계) 확인. DCP modelMin/MaxLimits 200000/300000은 direct flash/high에만 설정되어 agent 별칭 누락. Decision failure_count 누적 증가 및 tool_flow_keep 우선 처리, Qwen 전용 context guard, pre-call 시점 target persistence 확인.
- 개선 검토: agent 별칭 DCP 기준 명시, tool output/파일 중복 읽기 제한과 검증 가능한 작업 checkpoint, 모든 route 실제 입력·출력 예산 검사 및 영상 토큰 여유, compaction 후 route 재평가, provider 실제 결과 기반 consecutive failure counter/동일 오류 재시도 제한, 요청 ID와 입력 토큰/선택 route/오류 유형 telemetry. 실제 세션과 설정, 서비스 변경 및 재시작 없음.

## 5. 최초 구축 보고서 (2026-12-23, 당시 상태)

### 최종 보고 — DGX Spark Dual-Model Decision Routing 구축

작성일: 2026-12-23 KST

#### 1. 실제 아키텍처

```mermaid
flowchart LR
  OC[OpenCode / CraftAnything builder] --> PLG[decision-context plugin]
  PLG --> NEM[Nemotron Decision 8B<br/>gx10 llama-swap :11434/v1/systemone]
  PLG --> CTX[Filtered skills/namespaces/MCP context]
  OC --> LL[LiteLLM :4000]
  LL --> CB[Decision Router callback]
  CB --> NEM
  CB --> TGT[기존 direct alias<br/>deepseek/qwen4]
  TGT --> LS[gx10 llama-swap :11434]
```

- **Nemotron 3.5 Decision 8B Q8_0**: gx10 llama-swap route `nemotron-decision-8b`, resident/preload, ctx **8192**, parallel 1, batch/ubatch 8192, cache-ram 0, flash-attn on, threads 12/12/2, sleep-idle-seconds -1.
- **LiteLLM Decision Router**: `/root/litellm/decision_router.py` → container `/app/decision_router.py`, callback `decision_router.proxy_handler_instance`. Agent alias만 intercept하며 기존 direct alias는 미변경.
- **OpenCode context plugin**: `/home/bear8203/.local/share/opencode-plugins/decision-context`, `opencode.json`에 `mode:"filter"` 등록. 키워드 후보 축소 후 Nemotron `noul`로 skill/namespace 선택; `<available_skills>`, `## Namespaces`, `<mcp_instructions>`만 필터링하고 AGENTS.md/permissions/`event.tools`는 유지.
- **CraftAnything**: builder가 OpenCode `agent_cli`를 사용하므로 동일 플러그인이 적용됨. 별도 CraftAnything client 수정 불필요. CraftAnything builder 세션에서 `craft-anything` namespace가 실제 노출되며 필터링 정상 동작 확인.

#### 2. 신규 LiteLLM alias 및 사용법

| Alias | 정책 | 실제 사용 |
|---|---|---|
| `deepseek-v4-flash-agent` | quality-first | `/v1/chat/completions`의 `model` 필드로 호출; Nemotron 판정 후 기존 direct alias로 deterministic routing |
| `qwen4-35b-a3b-agent` | speed-first | 동일 방식; 기존 direct alias로 routing |

- 기존 direct alias(`deepseek-v4-flash-high`, `deepseek-v4-flash-max`, `deepseek-v4-flash`, `qwen4-35b-a3b-opencode`, `qwen4-35b-a3b-instruct`, `qwen4-35b-a3b-thinking`)는 미변경.
- 신규 alias는 LiteLLM DB에 등록(`/model/new` + PATCH `/model/{id}/update`)하고 키 `[client-key-label-redacted]` 모델 허용 목록 갱신. API 키/토큰 값은 보고서에 미기재.
- Shadow mode 검증 후 실제 routing 활성화(`decision_router:shadow_mode=0`). 현재 Redis `shadow_mode=0`, circuit breaker 키 없음 확인.

#### 3. Nemotron 메모리/응답 속도

- 모델 파일: `/home/bear8203/llama.cpp/models/nemotron-decision-8b-q8/NVIDIA-Nemotron-3.5-Decision-8B-Q8_0.gguf`
- SHA-256: `fb6abf6cfa38b364c35c4ed1ef931d01cbc45c50d3c7823ac87d8d0fbfb6e4a7`
- ctx 비교: 4096/8192/16384 실측 후 **8192 선택** — 16384와 동일 latency이며 약 **0.87GB RSS / 4Gi MemAvailable 절약**.
- Nemotron RSS: 약 **1.71GB**
- `/v1/systemone` warm latency: **0.243–0.250s** (3회 실측)
- Router decision latency (28 samples): min 709.96ms, max 764.39ms, avg **736.87ms**, **p50 737.66ms**, **p95 755.08ms** (<1s 목표 충족)
- GX10 메모리 동시 상태: MemAvailable 약 **39Gi**, Qwen4 RSS 약 **13.5GB**, ComfyUI MemoryCurrent 약 **4.3GB**, swap used 약 **39Gi**. ComfyUI `/system_stats` ram_free 약 **42.66GB**, contention/OOM 없음 확인.
- Qwen4 co-resident 실측: warm TTFT 약 **93–97ms**, total 약 **107–117ms**; cold 약 **553–591ms**. Nemotron 추가 전 OpenCode 세션 로그의 warm TTFT는 약 30ms였으나 prompt/cache 조건이 달라 절대 비교는 제한적이며, 동시 서빙에서 메모리 contention 없음 확인.

#### 4. 모델 선택 정책 및 실제 선택 사례

정책 요약:
- `deepseek-v4-flash-agent`(quality-first): 복잡 디버깅/반복 실패/고난도 → `deepseek-v4-flash-max`; format/repetitive/simple edit → `deepseek-v4-flash`; code edit/tool-centric 저난도 → `qwen4-35b-a3b-opencode`; 독립 저난도 general → `qwen4-35b-a3b-instruct`; 불확실 → `deepseek-v4-flash-high`.
- `qwen4-35b-a3b-agent`(speed-first): 매우 고난도 → `deepseek-v4-flash-max`; 복잡 디버깅/planning/반복 실패/난도≥3 → `deepseek-v4-flash-high`; coding 저난도 → `qwen4-35b-a3b-opencode`; 단순 general → `qwen4-35b-a3b-instruct`; 중간 reasoning → `qwen4-35b-a3b-thinking`.
- 세션 유지: tool flow/repeat/continuation은 기존 target 유지; goal change/repeated failure만 재판정. 명시 모델 요청 우선. multimodal는 vision-capable로 fallback, reasoning_content 호환성 검증 후 fallback. Nemotron 실패 시 default target 즉시 fallback + circuit breaker(3 failures/60s).
- 후보 제한 + deterministic fallback으로 무한 retry/model ping-pong 방지.

실제 selection ratio (actual 56 entries):
- `qwen4-35b-a3b-agent`: `qwen4-35b-a3b-instruct` 13, `qwen4-35b-a3b-opencode` 12, `deepseek-v4-flash-high` 3
- `deepseek-v4-flash-agent`: `qwen4-35b-a3b-instruct` 13, `qwen4-35b-a3b-opencode` 9, `deepseek-v4-flash-max` 3, `deepseek-v4-flash` 3

실제 선택 사례:
- CraftAnything builder: namespace `craft-anything` 선택, skill `craft-anything` + `find-skills` 선택.
- Blender GLB 요청: `["find-skills","blender-core","blender-export-pipelines"]` 선택, latency 317ms.
- 일반/도구 요청: 저난도 general → qwen instruct; coding/tool → qwen opencode; 복잡 디버깅/반복 실패 → deepseek high/max.

#### 5. Before/After Benchmark (A/B/C/D, 3회/조건)

| Task | A DeepSeek low | B DeepSeek Agent (new) | C Qwen OpenCode (lora-xhigh) | D Qwen Agent (new) |
|---|---:|---:|---:|---:|
| general_query | 1.020s / 100% | 0.261s / 100% | 0.469s / 100% | **0.102s / 100%** |
| simple_code_edit | 0.853s / 100% | 0.260s / 100% | 0.914s / 100% | **0.061s / 100%** |
| multi_file_feature | 2.298s / 100% | 1.207s / 100% | 1.312s / 0%* | **0.107s / 100%** |
| complex_debugging | 5.127s / 0% | 2.743s / 100% | 2.859s / 0%* | **0.182s / 100%** |
| tool_calling | 0.446s / 100% | 0.208s / 100% | 0.037s / 100% | 0.037s / 100% |
| test_failure_recovery | 2.509s / 100% | 2.333s / 100% | 1.379s / 0%* | **0.098s / 100%** |
| multi_turn_tool_calling | 0.453s / 100% | 0.255s / 100% | 0.074s / 100% | 0.076s / 100% |

\* C(`qwen4-35b-a3b-opencode`, thinking xhigh)는 제한된 `max_tokens`에서 reasoning token이 한도를 소진해 content가 비어 성공 판정 0. Agent alias D는 정책상 instruct/opencode로 routing해 성공 확보.

추가 측정:
- TTFT: general A 0.786s / B 0.179s / C 0.135s / D 0.081s; simple edit A 0.267s / B 0.138s / C 0.511s / D 0.026s; complex A null(0%) / B 0.114s / C null(0%) / D 0.035s.
- First tool call: tool_calling A 0.324s / B 0.133s / C 0.024s / D 0.027s; multi-turn A 0.028s / B 0.031s / C 0.024s / D 0.025s.
- Reasoning tokens: general A 63 / B 0 / C 19 / D 0; multi_file A 87 / B 0 / C 251 / D 0; complex A 512 / B 0 / C 495 / D 0; test_failure A 82 / B 91 / C 249 / D 82.
- Prefix cache hit: general B/C/D 91.1%, A 0%; simple edit B/C/D 92.5%, A 0%; tool_calling B/C/D 97.9%, A 0%; multi-turn B/C/D 97.1%, A 0%.
- Tool calls: tool_calling 및 multi-turn 모두 avg 1.0; retries 없음(전 요청 HTTP 200).
- Prompt/completion tokens: B/D 대체로 A와 유사하거나 낮은 prompt token(예 general 45 vs A 47; multi_file 58 vs A 61), completion은 max_tokens cap에 도달하는 경우 존재.

#### 6. Skill/MCP 초기 Context 절감 실측

- 일반 OpenCode baseline prompt tokens: **20804** → filtered **14091** (**32.3% 감소**)
- Skill/MCP chars: **21142 + 2796 + 3053 = 26991** → **484 + 196 + 0 = 680** (**97.5% 감소**)
- Blender prompt: filtered prompt tokens **14346** vs baseline **20804**; selected skills `find-skills`, `blender-core`, `blender-export-pipelines`; latency 317ms.
- CraftAnything builder: skills **21142 → 1519**, namespace **2813 → 212**, MCP instructions **4059 → 1042** (총 **28014 → 2773**, 약 **90.1% 감소**), selection latency **811ms**; CraftAnything chat 및 MCP tool 호출 정상 확인.
- 플러그인 캐시(`sessionID:taskHash`, max 1000), circuit breaker(3 failures/60s), timeout 2s, Nemotron 실패 시 원본 context fallback 구현·검증.

#### 7. 운영 검증 및 Auto-start

- Shadow mode 검증 후 actual routing 검증 완료; agent alias 요청 200 OK 및 실제 target routing 확인.
- Circuit breaker fallback 검증: `cb_open` 강제 시 `circuit_breaker_fallback` / `nemotron_failure_default`로 default target 확인 후 키 삭제.
- Shadow rollback 검증: `shadow_mode=1`에서 응답 model alias 유지 및 `shadow=true` 기록 확인 후 `shadow_mode=0` 복원.
- Auto-start 검증:
  - llama-swap user service `enabled` + `Linger=yes`, generated config preload에 `nemotron-decision-8b` 포함.
  - LiteLLM container restart policy `unless-stopped`, callback mount `/root/litellm/decision_router.py -> /app/decision_router.py` 유지.
  - OpenCode plugin config 유지.
- 백업 목록:
  - `/home/bear8203/llama.cpp/backups/llama-swap.gx10.overrides.yaml.before-nemotron-20261223`
  - `/home/bear8203/llama.cpp/backups/llama-swap.yaml.before-nemotron-20261223`
  - `/root/litellm/backups/config.yaml.before-decision-router-20261223`
  - `/root/litellm/backups/docker-compose.yml.before-decision-router-20261223`
  - `/root/litellm/backups/model_info.before-decision-router-20261223.json`
  - `/home/bear8203/.config/opencode/opencode.json.bak-decision-context-20261223`
  - `/home/bear8203/.config/opencode/opencode.json.bak-decision-context-filter-20261223`

#### 8. 미해결 제약 및 롤백 방법

미해결 제약:
1. `qwen4-35b-a3b-opencode`(thinking xhigh)는 제한된 `max_tokens`에서 reasoning token이 한도를 소진해 content가 비어질 수 있음. Agent alias 정책이 instruct/opencode로 우회하지만 direct alias 사용 시 동일 제약 존재.
2. OpenCode context selection latency은 긴 prompt에서 관측 **1051ms**(>1s)였고, 짧은 prompt는 186–330ms, CraftAnything builder는 811ms. Router decision latency p95는 755ms로 <1s 목표 충족하지만 context selection은 긴 입력에서 1s 초과 가능. timeout 2s 및 fallback으로 안전 동작.
3. CraftAnything namespace는 CraftAnything builder 세션에서만 노출됨(일반 OpenCode 세션 namespace 목록에 없음). Builder 세션 필터링은 정상 확인.
4. MemAvailable 약 39Gi 및 swap used 약 39Gi로 동시 서빙 여유는 존재하나 장기 부하 모니터링 필요.

롤백 방법:
1. 백업 복원: llama-swap override/config, LiteLLM config/compose/model_info, OpenCode `opencode.json`.
2. LiteLLM: `config.yaml`/compose에서 callback 제거 후 LiteLLM 재시작.
3. Redis: `decision_router:shadow_mode=1` 설정 또는 관련 `decision_router:*` 키 삭제.
4. OpenCode: `opencode.json`에서 decision-context plugin 항목 제거 후 reload.
5. llama-swap: override 복원 후 config 재생성 및 안전한 시점에 llama-swap 재시작.

인벤토리 갱신 완료:
- `/home/bear8203/AGENT-DGX-INVENTORY.md` Current Snapshot 및 2026-12-23 Change Log 항목 추가.
- `/home/bear8203/MODEL-INVENTORY.md` Nemotron Decision 8B 및 신규 agent alias 항목 추가.


## 2026-12-31 — Decision v2.1 operational update

A long-horizon session exhibited 51 Nemotron failures and 11 circuit-breaker fallbacks in 120 routing records. Replaying three representative stages with a longer diagnostic deadline found that the original seven-question v2 took 3.217–4.331s. Four questions preserved the task-type decisions and reduced the latency to 1.887–2.541s. A single question used at most 2,460 tokens in the tested state, within the 8,192-token Decision slot; aggregate usage across seven independent questions was 15,943.

- Four classifier questions, five-second timeout. Actual tool and consecutive failure signals are derived from request state.
- Tool-stage re-evaluation requires at least four new cycles since the last decision, periodic re-evaluation remains at eight. Model switch cooldown remains four. Capability and context guards still apply. Model timeouts or circuit-breaker state preserve compatible existing targets, with Qwen preferred for fresh images.
- Context recovery and actual repeated failures use deterministic recovery. Identical retried DeepSeek context-length errors request compaction. New telemetry records question count, error type and HTTP status.
- gx10 OpenCode context plugin timeout aligned to five seconds. Nemotron context, model server configurations and DCP thresholds unchanged.

| Verification | Result |
|---|---|
| Isolated callback | 30 route assertions and context/output/failure checks passed |
| Both agent aliases | Text stream, image recognition, localized edit, tool-call round trip passed |
| Shared GPU test | Four-question Decision idle 1.818s; during one Ideogram generation 3.222s, 4.047s, 4.071s; post-generation idle 1.819s |
| Services | LiteLLM health OK, both model servers healthy, OpenCode reload successful |

The synthetic concurrency test used a fixed state with 6,777 aggregate prompt tokens and one existing ComfyUI workflow. All three concurrent calls completed within five seconds, and the image generation finished successfully. These observations are limited to the tested workload. Long-horizon production stability and contention with other diffusion workloads remain to be measured.

### 2026-12-31 — OpenCode delegation reset

The custom delegation setup predated Decision routing (2026-12-21 versus 2026-12-23). Restored the title-only agent configuration and removed automatic delegation instructions; global subagent permission is deny. Isolated agent inspection verified the deny rule for Build, Plan and the remaining built-in agents. Live shared config was saved, with reload deferred until existing child work ends.


### 2026-12-31 — Dynamic Qwen 512K shared context activated

The explicit per-slot limit was removed, leaving the existing 524,288-token unified KV pool and eight concurrent slots. The live API reports 524,288 for each slot; capacity is dynamically shared across requests. The four Qwen aliases now advertise a 491,520-token input and a 32,768-token output budget. Decision automatic DeepSeek-to-Qwen switch guard is 327,680 tokens. Qwen agent DCP thresholds are 200,000/300,000.

| Verification | Result |
|---|---|
| Runtime | Eight 524,288-token slots |
| Native tokenizer, automatic switch | 320,022 → Qwen; 332,022 → DeepSeek |
| Native tokenizer, hard input | 492,022 → DeepSeek |
| Both aliases | Text, image, edit, tool-call roundtrip passed |
| OpenCode | Reload successful; Build/Plan subagent invocation denied |

Both active OpenCode sessions had ended before the queued maintenance began. The gx10 llama-swap and CT112 LiteLLM services were restarted; gx10-2 and ComfyUI were retained. Long-context generation at saturation and concurrent multi-slot workloads remain untested.
