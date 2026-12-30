# Homelab Agent — 운영 메모

기준일 2026-12-31. 전체 이력은 [Decision 운영 인벤토리](DGX_Inventory_Decision.md)에 통합했다. 최초 2026-12-23 구축 결과, 2026-12-27 이미지/영상 수정, 2026-12-28 Qwen 컨텍스트 정정과 2026-12-29 장기 세션 진단 및 v2 배포를 모두 포함한다.

## 운영 토폴로지

| 노드 | 역할 | 주소 |
|---|---|---|
| gx10 | 제어 노드, Nemotron Decision 8B Q8_0, Qwen4 35B A3B | 192.168.0.130:11434 |
| gx10-2 | DeepSeek V4.1 1214 EXL3 TensorFold | 192.168.0.131:8089 |
| CT112 | LiteLLM, Decision Router, Redis | 192.168.0.112:4000 |

직접 QSFP 연결은 idle 전력 절감을 위해 제거한 운영 상태이며 관리 LAN을 사용한다. 양 GB10 드라이버 580.196.07, 커널 7.0.0-1028-nvidia. gx10 CUDA 13.5.79, llama-server build 5024 (7eac9b583), llama-swap v263. gx10-2 spark-attic 0.1.9의 580.196.07 heap 검증 상태는 해당 노드에서 관리한다.

## Decision policy v2.1

- 일반 질의·검색·포맷·일반 이미지 인식은 Qwen instruct 우선.
- 국소 코드 수정·도구 작업은 난도 ≤2.5에서 Qwen opencode, 2.5 초과~3.0 미만에서는 task confidence ≥0.7일 때 후보.
- 중간 추론 Qwen thinking, 높은 난도/설계/반복 실패 DeepSeek high, 복잡 디버깅 및 난도 ≥3.5 DeepSeek max.
- 새 사용자 입력, 새 이미지, compaction 추정, 도구 종류 변화, 8개 신규 요청 주기, 실제 컨텍스트 오류, 연속 실패 2회에서 재판정. 일반 전환 이후 4 cycle 안정화 조건. 도구 변경 재판정은 마지막 판정 후 최소 4 cycle. Nemotron 4개 질문, 5초 timeout. 판정 실패 시 기존 호환 모델 유지.
- 명시 모델 요청과 이미지/영상/추론 호환성, 입력·출력 예산 우선 적용. Qwen으로 자동 전환할 때 soft 320K, Qwen hard input 491,520 / output 32,768. 512K 공유 KV 풀과 8개 슬롯은 동적으로 공유되며 per-slot 고정 제한은 제거했다. DeepSeek input 917,504 / output 131,072.
- Qwen 영상 전용 capability, 일반 이미지 Qwen 우선. 이미지당 8192 토큰 추정 여유와 실제 상류 검증 병행.
- DCP DeepSeek agent 200K/300K, Qwen agent 200K/300K. OpenCode DeepSeek 입력 운영 한도 409,600, buffer 15%, 자동 압축 348,160.

## 검증 및 남은 항목

| 항목 | 결과 |
|---|---|
| 합성 classifier 및 격리 callback | 20 route assertion 및 context/output/failure 검사 성공 |
| 두 agent 실서비스 | 텍스트, 이미지 Blue, 국소 코드 수정 beta, tool 왕복 성공 |
| 실제 Qwen tokenizer | 192,022 / 232,022 토큰에서 DeepSeek 전환 확인 |
| LiteLLM 및 OpenCode | 프록시 재시작 정상, gx10 설정 reload 성공 |
| ComfyUI 동시 부하 | 동일 4문항 유휴 1.818초, 생성 중 3.222–4.071초, 3/3 5초 이내 |

기존 장기 세션 전체 재실행, 이미지 인식 상대 정확도/latency, 자동 체크포인트 및 서브에이전트 자동 위임은 추가 검증·구현 항목이다. 짧은 512 output budget에서는 xhigh Qwen OpenCode의 reasoning이 한도를 소진한 사례가 있었고 8192 budget으로 재시험은 성공했다.

## 복구 및 기록

- gx10 노드 변경은 기존 framework-update.sh wrapper를 사용한다. 노드별 override 우선, generated yaml 직접 수정 금지.
- gx10-2는 현재 TensorFold 활성 서빙이다. [upstream patch와 서비스 설정](../nodes/gx10-2/)을 적용할 때 상류 체크포인트, 준비 데이터, spark-attic 검증 및 모델 상태를 확인한다.
- LiteLLM 변경 전 callback과 config 파일을 보존하고 실제 요청이 idle이면 재시작한다. Redis shadow mode에서 시험 후 0으로 활성화할 수 있다.
- OpenCode 공유 설정은 CIFS watcher 제약으로 reload가 필요할 수 있다. 실제 실행 중 세션 보호 후 해당 클라이언트/서버를 갱신한다.
- 데이터베이스·모델 원본·키·인증정보를 이 저장소 외부에서 관리한다. 모델 배치는 [manifest](../models/manifest.json)를 사용한다. 실제 운영 백업 위치는 상세 인벤토리에 기록되어 있다.

## OpenCode delegation policy (2026-12-31)

The custom explore/general/reviewer/summary and Build/Plan delegation overrides were introduced on 2026-12-21, before Nemotron routing on 2026-12-23. The shared configuration returned to the original title-only agent override and denies the subagent tool globally. Existing tasks may complete normally; the primary agent uses the Decision alias for dynamic routing. Built-in OpenCode agents remain available as internal definitions, with subagent invocation denied.

## Dynamic Qwen context (2026-12-31)

The two active OpenCode sessions were stopped by the operator before maintenance. Qwen now exposes eight slots at 524,288 tokens, with a single shared KV pool and default preemption behavior. LiteLLM and OpenCode advertise input 491,520, output 32,768. Actual native tokenizer guard tests passed: 320,022 tokens selected Qwen; 332,022 exceeded the automatic switch threshold and selected DeepSeek; 492,022 exceeded the Qwen hard input limit. Both agent text/image/edit/tool smoke tests passed. Build and Plan subagent deny was verified against the reloaded OpenCode runtime. Longer multi-slot pool saturation remains untested.
