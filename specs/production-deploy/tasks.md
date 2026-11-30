# 운영 배포 작업 목록

관련 이슈: 없음(작업 목록만으로 진행) · 결정: [decisions/039](../../decisions/039-운영-배포.md), [decisions/006](../../decisions/006-개발-VM과-운영-서버.md), [decisions/022](../../decisions/022-공격-대상과-웹-터미널-연결.md), [decisions/037](../../decisions/037-버전과-릴리즈.md)

운영 서버에 클러스터와 호스트 서비스(PostgreSQL, 백엔드, nginx)를 설치하고, tag의 Release 파일로 배포하는 스크립트를 만들어 첫 버전을 올린다. 공개는 공유기 포트포워딩, HTTP로 한다(HTTPS는 #74).

## 완료 기준

- 운영 서버에 개발 VM과 같은 클러스터(kubeadm 1.35, containerd, Sysbox, Calico, 실습 정책)가 있고 [클러스터 구성 runbook](../../infra/cluster-setup.md)의 확인 단계를 통과함
- PostgreSQL 18, Java 25, nginx가 호스트에 있고 백엔드가 systemd 서비스로 돎. 재부팅 뒤에도 모두 다시 뜸
- tag를 붙이면 백엔드 jar와 fe 빌드가 GitHub Release 파일로 올라감
- 서버에서 `deploy <tag>`로 그 버전을 받아 바꾸고 재시작하며, 이전 tag로 다시 배포해 되돌릴 수 있음
- 문제 3개가 등록되고, 관리자 계정으로 승인한 학습자가 실습을 끝까지 할 수 있음(공격 대상, 터미널, 방어 IDE, 검증)
- 공유기 포트포워딩으로 학교 밖에서 플랫폼과 공격 대상에 접속됨
- 운영 runbook(`infra/production.md`)에 위 절차가 있음

## 예외 상황

- 배포 중 새 버전이 뜨지 않음: 배포 스크립트가 상태 확인에 실패하면 이전 버전으로 되돌림
- DB migration이 있는 버전: 되돌려도 DB는 되돌아가지 않음. runbook에 적고, 되돌릴 수 없는 migration이 있는 Release는 노트에 표시
- 백엔드가 꺼진 동안: nginx가 연결 실패 화면을 보여 줌(점검 화면은 v1.1 ADR 034)
- 서버 사설 IP가 바뀜(Wi-Fi에서 유선): 공유기 DHCP 예약과 포트포워딩을 새 IP로

## 작업

- [x] 1. [docs] ADR 039, 이 작업 목록 (확인: ADR 006·022·037과 맞음)
- [x] 2. [infra] 운영 서버 클러스터 설치(cluster-setup runbook 그대로, 다른 점은 runbook 고침) (확인: runbook 확인 단계, 테스트 문제 Pod) — 2026-11-30. 고정 노드 주소, htpdate, 실습 정책 확인까지. 테스트 문제 Pod는 문제 import와 함께 작업 6에서
- [x] 3. [be] tag push 때 Release에 jar 올리는 CI job (확인: 테스트 tag) — hackforge-be #84. `v1.0.0`, `v1.0.1`에 수동 실행으로 올림
- [x] 4. [fe] tag push 때 Release에 빌드 파일 올리는 CI job (확인: 테스트 tag) — hackforge-fe #44. `v1.0.0`, `v1.0.1`에 수동 실행으로 올림
- [x] 5. [infra] 호스트 구성(PostgreSQL 18, Java 25, nginx, systemd 서비스, 운영 설정 파일)과 배포 스크립트, `infra/production.md` (확인: 배포와 되돌리기, 재부팅) — hackforge-docs #114. 2026-11-30 배포·되돌리기·재부팅 확인
- [ ] 6. [infra] 첫 배포: 문제 3개 import와 등록, 첫 관리자, 실습 끝까지, 공유기 포트포워딩 (확인: 학교 밖에서 실습) — 2026-11-30 공유기 포트포워딩만 남음(서버를 유선으로 옮긴 뒤). 첫 배포 `v1.0.1`, 문제 3개, 첫 관리자, Tailscale로 실습 끝까지 확인
