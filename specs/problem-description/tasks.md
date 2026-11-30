# 문제 설명 형식과 정보 칸 작업 목록

관련 이슈: 없음(작업 목록만으로 진행) · 결정: [decisions/038](../../decisions/038-문제-설명-형식과-정보-칸.md), [decisions/014](../../decisions/014-challenge-형식과-등록.md), [decisions/019](../../decisions/019-화면-문구-말투와-용어.md)

문제 설명을 정해진 제목(상황, 목표, 고친 뒤에도 되어야 하는 것, 시작 정보)과 해요체로 바꾸고, 등록할 때 형식을 검사한다. 실습 화면 문제 탭에 분류 줄과 정보 칸을 둔다.

## 완료 기준

- 문제 template의 `meta/description.md`가 새 형식 예시이고, `register.sh`와 `check.sh`가 형식이 맞지 않으면 무엇이 빠졌는지 알려 주고 거절함
- 공개 문제 3개의 설명이 새 형식과 해요체이고 개발 DB에 다시 등록됨
- 실습 화면 문제 탭에 분류·난이도·예상 시간 줄, 설명 옆 정보 칸(방어 검증 시도, 힌트 공개 수, 시작 시각)이 보이고, 설명의 제목이 구역으로 보임
- 문제 상세 화면도 같은 설명이 구역으로 보임
- 라이트·다크와 mock 모드에서 확인할 수 있음

## 예외 상황

- `## 시작 정보`가 없는 문제: 그 구역 없이 보임
- 형식 검사에 걸린 문제: 등록되지 않고 빠진 제목이나 줄을 알려 줌. 이미 등록된 내용은 그대로
- 예정 문제(설명 없음): 지금처럼 설명 자리에 준비 중 안내
- 좁은 화면: 정보 칸이 설명 아래로 내려감

## 작업

- [x] 1. [docs] ADR 038, 이 작업 목록 (확인: ADR 014·019·035와 맞음)
- [x] 2. [challenge] template: `meta/description.md` 예시, `register.sh`·`check.sh` 형식 검사, README (테스트: 형식이 틀린 설명으로 거절, CI) — hackforge-challenge-template #8
- [x] 3. [challenge] `sqli-login`, `idor-memo`, `cmdi-ping`: 설명 새 형식, 형식 검사, 개발 DB 다시 등록 (확인: CI, 개발 DB 문제 상세 API) — sqli #6, idor-memo #3, cmdi-ping #2. 2026-12-01 개발 DB에 같은 이미지로 다시 등록
- [x] 4. [fe] 문제 탭 분류 줄과 정보 칸, 설명 제목 모양, mock 설명 (테스트: 화면 테스트, mock 캡처) — hackforge-fe #42

같은 PR들로 문제 저장소도 `suhodang` 비공개 사본에 자동 동기화한다(template `mirror.yml`의 `if`를 `pg-hackforge` 저장소 전체로, 2026-11-30 사람이 요청).
