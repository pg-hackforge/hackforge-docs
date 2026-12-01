# 운영 runbook

운영 서버의 호스트 구성(PostgreSQL, Java, nginx, 백엔드 서비스)과 배포, 되돌리기, 공유기 설정 절차다. 클러스터는 [클러스터 구성 runbook](cluster-setup.md)을 먼저 끝낸 뒤 한다.

- 결정: [ADR 039](../decisions/039-운영-배포.md)(운영 배포), [ADR 037](../decisions/037-버전과-릴리즈.md)(버전과 tag), [ADR 022](../decisions/022-공격-대상과-웹-터미널-연결.md)(공격 대상 포트)
- 파일: [production/](production/) — systemd unit(백엔드, CPU 전원 설정), 설정 예시, nginx 설정, 배포 스크립트. 서버 파일을 바꾸면 이 폴더도 같은 PR에서 고친다
- 기준(2026-11-30): Ubuntu 24.04.5, PostgreSQL 18.7(PGDG), OpenJDK 25.0.5(Ubuntu), nginx 1.24

> DB 비밀번호, kubeconfig, token은 커밋하지 않고 화면에 출력하지 않는다. 이 문서에는 경로만 적는다.

## 구성

```
인터넷 ─ 공유기 ─┬─ :80   → nginx ─┬─ /        fe 정적 파일(/opt/hackforge/current/web)
                 │                  └─ /api/    백엔드 127.0.0.1:8080 (웹 터미널 WebSocket 포함)
                 └─ :8081 → 백엔드 공격 대상 포트(모든 interface, nginx 거치지 않음)
백엔드 ─ PostgreSQL 127.0.0.1:5432
       └─ Kubernetes API https://10.200.0.1:6443 (실습 Pod)
```

| 경로 | 내용 | 권한 |
|---|---|---|
| `/opt/hackforge/releases/<tag>/` | `hackforge-be.jar`, `web/`(fe 빌드) | root, 읽기 공개 |
| `/opt/hackforge/current` | 지금 버전 링크 | root |
| `/etc/hackforge/hackforge.env` | 백엔드 설정(DB 비밀번호 포함) | root:hackforge 640 |
| `/etc/hackforge/kubeconfig` | 백엔드 kubeconfig(만료 없는 token) | root:hackforge 640 |
| `/etc/systemd/system/hackforge.service` | 백엔드 서비스. 실행 계정 `hackforge` | root 644 |
| `/etc/nginx/sites-available/hackforge` | nginx 설정, `sites-enabled`에 링크 | root 644 |
| `/usr/local/bin/hackforge-deploy` | 배포 스크립트 | root 755 |

## 1. 패키지

```bash
sudo apt-get install -y openjdk-25-jre-headless nginx postgresql-common
sudo /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y     # PostgreSQL 공식 apt
sudo apt-get install -y postgresql-18
java -version; nginx -v; psql --version
sudo -u postgres psql -Atc "show listen_addresses"                  # localhost
```

CPU 전원 설정을 `performance`로 고정한다. 기본값 `powersave`에서는 실습 생성이 약 3배 느리다(2절 실측). 재부팅 때마다 적용되도록 서비스로 둔다.

```bash
sudo install -m 644 production/cpu-performance.service /etc/systemd/system/cpu-performance.service
sudo systemctl enable --now cpu-performance
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor             # performance
```

## 2. 실행 계정, DB, 설정 파일

```bash
sudo useradd --system --home-dir /opt/hackforge --shell /usr/sbin/nologin hackforge
sudo install -d -o root -g root -m 755 /opt/hackforge /opt/hackforge/releases
sudo install -d -o root -g hackforge -m 750 /etc/hackforge

pw=$(openssl rand -base64 32 | tr -d '/+=' | cut -c1-32)
sudo -u postgres psql -q -v ON_ERROR_STOP=1 -v pw="$pw" <<'SQL'
SELECT format('CREATE ROLE hackforge LOGIN PASSWORD %L', :'pw') \gexec
CREATE DATABASE hackforge OWNER hackforge;
SQL
sed "s|<DB 비밀번호>|$pw|" production/hackforge.env.example | sudo tee /etc/hackforge/hackforge.env >/dev/null
unset pw
sudo chown root:hackforge /etc/hackforge/hackforge.env && sudo chmod 640 /etc/hackforge/hackforge.env
```

설정 값은 [hackforge.env.example](production/hackforge.env.example)의 주석을 본다. 바꾼 뒤에는 `sudo systemctl restart hackforge`.

- `HACKFORGE_LAB_WEB_PORT`, `HACKFORGE_LAB_TARGET_PORT`는 공유기에서 받는 포트 번호와 같아야 한다. 백엔드가 이 번호로 공격 대상 주소와 `frame-ancestors`를 만든다
- `HACKFORGE_LAB_CPU` 500m, `HACKFORGE_LAB_MAX_CONCURRENT` 20, `HACKFORGE_LAB_START_TIMEOUT` 3m. 메모리는 기본값 512Mi. 근거는 아래 실측. CPU 전원 설정 performance가 전제다(1절)
- `SERVER_SERVLET_SESSION_COOKIE_SECURE`는 HTTP로 공개하는 동안 `false`, HTTPS(#74) 뒤 `true`

### 실습 자원 실측 (2026-12-01)

실습 Pod와 같은 spec(Sysbox, user namespace, requests=limits, emptyDir 2Gi)으로 Pod만 따로 띄워 READY까지 쟀다. `sqli-login:1.1.0`(서비스 이미지 `images.tar` 414MB) 기준이다. 정원을 최대로 두는 것이 목표다.

1개만 띄웠을 때(전체 / 이미지 load):

| CPU | `powersave` | `performance` |
|---|---|---|
| 500m | 197초 / 146초 | 63초 / 38초 |
| 750m | 113초 / 85초 | 42초 / 24초 |
| 1 | 63초 / 42초 | 33초 / 18초 |
| 1.5 | 39초 / 20초 | 28초 / 11초 |
| 2 | 29초 / 12초 | 25초 / 9초 |

- 느린 원인은 CPU 제한과 CPU 전원 설정이다. 메모리를 2Gi로 올려도 그대로였다(500m, 219초). 서버 기본값 `powersave`는 낮은 CPU 제한에서 특히 느리다
- 여러 개 동시 시작(`performance`): 500m 10개 70~78초, 500m 20개 78~95초, 1 CPU 13개 45~51초(다시 재면 85~89초). 20개 때 디스크 쓰기 최대 1GB/s, I/O pressure 5% 이하, CPU 온도 최고 78°C
- 동시 시작 실패: 20개 중 1개가 이미지 load 뒤 Compose에서 멈췄고, 13개 중 1개가 Sysbox 오류(`failed to pre-register with sysbox-fs`)로 시작하지 못했다. 백엔드가 생성 제한 시간 뒤 1회 다시 만든다
- 메모리(READY 뒤): `sqli-login`은 실제 사용(anon) 233Mi와 파일 cache 184Mi로 512Mi 상한에 닿지만 cache는 회수되는 메모리라 OOM kill은 0이다. `idor-memo` 최대 374Mi, `cmdi-ping` 최대 210Mi
- 정원: CPU requests는 노드 16에서 시스템 Pod 2.85를 빼면 500m짜리 26개. 메모리는 15.3GB에서 호스트(백엔드, DB, nginx, Kubernetes가 계산하지 않음) 약 3GB와 시스템 Pod 0.75GB를 빼면 512Mi짜리 약 23개. 실측한 20개로 둔다

## 3. 백엔드 kubeconfig

개발 PC용([cluster-setup.md](cluster-setup.md) 8.3)은 30일짜리 token이지만, 운영 백엔드는 계속 돌아야 해서 만료 없는 service account token(Secret)을 쓴다. 서버에서 실행하고 token은 출력하지 않는다. 클러스터 주소는 고정 노드 주소다.

```bash
kubectl apply -f - <<'Y'
apiVersion: v1
kind: Secret
metadata:
  name: hackforge-backend-token
  namespace: hackforge
  annotations:
    kubernetes.io/service-account.name: hackforge-backend
type: kubernetes.io/service-account-token
Y
t=$(kubectl -n hackforge get secret hackforge-backend-token -o jsonpath='{.data.token}')
K=$(mktemp); CA=$(mktemp)
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > $CA
kubectl --kubeconfig $K config set-cluster prod --server=https://10.200.0.1:6443 --certificate-authority=$CA --embed-certs=true
kubectl --kubeconfig $K config set-credentials hackforge-backend --token="$(echo "$t" | base64 -d)"
kubectl --kubeconfig $K config set-context hackforge-backend --cluster=prod --user=hackforge-backend
kubectl --kubeconfig $K config use-context hackforge-backend
unset t; rm -f $CA
sudo install -o root -g hackforge -m 640 $K /etc/hackforge/kubeconfig; rm -f $K
sudo -u hackforge kubectl --kubeconfig /etc/hackforge/kubeconfig auth whoami -o jsonpath='{.status.userInfo.username}'
#   system:serviceaccount:hackforge:hackforge-backend
```

token이 새어 나갔으면 Secret을 지우고 같은 절차로 다시 만든다(지우면 그 token은 바로 무효).

## 4. 서비스, nginx, 배포 스크립트

```bash
sudo install -m 644 production/hackforge.service /etc/systemd/system/hackforge.service
sudo systemctl daemon-reload && sudo systemctl enable hackforge
sudo install -m 644 production/nginx-hackforge.conf /etc/nginx/sites-available/hackforge
sudo ln -sfn /etc/nginx/sites-available/hackforge /etc/nginx/sites-enabled/hackforge
sudo rm -f /etc/nginx/sites-enabled/default
sudo nginx -t && sudo systemctl reload nginx
sudo install -m 755 production/hackforge-deploy.sh /usr/local/bin/hackforge-deploy
```

백엔드는 첫 배포 전까지 jar가 없어서 시작하지 않는다(정상).

## 5. 배포와 되돌리기

릴리즈 순서는 ADR 037이다. 세 저장소에 같은 tag의 Release를 publish하면 CI(`release` workflow)가 `hackforge-be-<tag>.jar`와 `hackforge-fe-<tag>.tar.gz`(각각 `.sha256`)를 Release 파일로 올린다. 그다음 서버에서:

```bash
sudo hackforge-deploy v1.0.1     # 받기 → sha256 확인 → releases/<tag> → current 바꿈 → 재시작 → 상태 확인
sudo hackforge-deploy --list     # 설치된 버전과 current
```

- 상태 확인: `http://127.0.0.1:8080/api/auth/me`가 2분 안에 401(로그인 전)이면 정상. 실패하면 이전 버전으로 되돌리고 실패로 끝난다
- 되돌리기: 이전 tag로 다시 배포한다(`sudo hackforge-deploy v1.0.0`). 이미 받은 버전은 다시 받지 않는다
- DB migration은 되돌아가지 않는다. 이전 버전의 entity가 새 컬럼을 몰라도 동작하는지는 Release마다 다르다. 되돌릴 수 없는 migration이 있는 Release는 노트에 적는다
- 최근 5개 버전만 남긴다
- fe는 `current` 링크가 바뀌는 순간 새 화면이 나간다. 백엔드가 재시작하는 몇 초 동안 `/api`는 502다

Release 파일이 없는 tag(CI를 넣기 전에 publish한 Release)는 GitHub Actions에서 `release` workflow를 수동 실행(tag 입력)해 올린다.

## 문제 넣기와 등록

문제 이미지는 개발과 같이 노드에 import한다(ADR 039, 2026-12-01 사람이 결정. ADR 014 "빌드와 등록"). 문제 저장소에서 `sh build.sh <tag>`로 만든 `challenge-<slug>-<tag>.tar`를 서버로 옮겨 import하고, 관리 PC에서 `register.sh`로 운영 DB에 등록한다. import와 DB 접속에는 sudo가 필요해서 사람이 하거나 그때만 임시 sudo를 연다.

```bash
# 관리 PC
scp challenge-<slug>-<tag>.tar <운영 서버>:challenges/
# 서버
sudo ctr -n k8s.io images import ~/challenges/challenge-<slug>-<tag>.tar
sudo ctr -n k8s.io images ls -q | grep hackforge/challenge
```

`register.sh`의 `PSQL`은 운영 DB의 psql을 SSH로 부르는 명령이다. `-v` 값(설명, 해답, 스크립트)에 공백과 따옴표가 있어서 SSH 명령줄에 그대로 넘기면 원격 셸이 값을 쪼갠다. 인자를 하나씩 quote하는 wrapper를 쓴다.

```bash
# 관리 PC의 prod-psql
#!/bin/bash
exec ssh <운영 서버> "sudo -u postgres psql -d hackforge $(printf '%q ' "$@")"

PSQL="bash prod-psql" sh register.sh <tag>      # 문제 저장소에서
```

등록은 백엔드가 한 번 떠서 migration이 끝난 뒤에 한다.

## 첫 관리자

개발과 같은 방법이다(ADR 039, 2026-12-01 사람이 결정. [계정 운영 runbook](account-operations.md)). 사람이 화면에서 가입하고, 그 계정을 SQL로 관리자로 올린다.

```bash
sudo -u postgres psql -d hackforge -c "update users set role='ADMIN', status='APPROVED' where email='<가입한 이메일>' returning id, role, status"
```

그 뒤의 가입 승인과 역할 변경은 관리 화면에서 한다.

## sudo

설치가 끝나면 임시 sudo NOPASSWD(`/etc/sudoers.d/90-hackforge-setup`)를 지우고, 배포 스크립트만 비밀번호 없이 쓰게 둔다(ADR 039, 2026-12-01 사람이 결정).

```bash
echo 'ubuntu ALL=(root) NOPASSWD: /usr/local/bin/hackforge-deploy' | sudo tee /etc/sudoers.d/80-hackforge-deploy
sudo chmod 440 /etc/sudoers.d/80-hackforge-deploy && sudo visudo -c
sudo rm -f /etc/sudoers.d/90-hackforge-setup
sudo -n true                       # 비밀번호 요구(정상)
sudo -n hackforge-deploy --list    # 비밀번호 없이 됨
```

## 6. 공유기

공유기에서 서버로 두 포트를 넘긴다. 서버는 유선으로 운영하므로 유선 연결 뒤 공유기에서 유선 IP를 고정(DHCP 예약)하고 그 주소로 넘긴다(ADR 039).

| 외부 포트 | 서버 포트 | 용도 |
|---|---|---|
| 80 | 80 | 플랫폼(nginx) |
| 8081 | 8081 | 공격 대상(백엔드) |

- 외부와 서버 포트 번호를 같게 둔다. 다르면 2절의 두 포트 설정을 외부 번호로 바꾼다
- 6443(Kubernetes API), 22(SSH), 5432는 넘기지 않는다. 관리는 Tailscale로 한다
- 미정(결정 필요): 학교 안에서 공인 IP로 접속되는지(hairpin NAT). 안 되면 학교 안에서는 사설 IP로 접속한다

## 7. 확인

```bash
systemctl is-active postgresql nginx hackforge kubelet htpdate     # active ×5
cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor          # performance
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1/api/auth/me     # 401(nginx 거쳐 백엔드)
curl -s http://127.0.0.1/ | grep -o '<title>[^<]*'                         # fe
sudo ss -tlnp | grep -E ':(80|8080|8081|5432) '                            # 80·8081 모든 interface, 8080·5432 127.0.0.1
journalctl -u hackforge -n 50 --no-pager
```

재부팅 뒤에도 위가 같아야 한다.

## 첫 배포 기록 (2026-11-30)

- `v1.0.1` 첫 배포 47초(받기 포함), migration 14개. `v1.0.0`으로 되돌리고 다시 `v1.0.1`로 배포해 fe 빌드와 백엔드가 바뀌는 것을 확인. 재부팅 뒤 서비스 7개(postgresql, nginx, hackforge, kubelet, htpdate, containerd, sysbox)와 node Ready, `current` 유지
- 문제 3개 import(sqli-login 1.1.0 9초, idor-memo 1.0.0 3초, cmdi-ping 1.0.0 3초)와 등록
- 임시 학습자로 nginx와 공격 대상 포트를 거친 실습: 가입·승인·로그인, `sqli-login` 실습 생성, 공격 대상 GET·POST, 주소창 경로 기록, 웹 터미널 WebSocket 101, 공격 검증(공격 없이 FAIL), 종료와 정리. 임시 계정은 지움
- 실습 생성(READY까지) 194~214초. 개발 VM은 71초. 단계별로 Pod 시작에서 Pod 안 dockerd까지 11초, Pod 안 이미지 load(`images.tar`) 141초(개발 44초), Compose와 DB healthy 31초. 원인은 Pod CPU 제한 `500m`과 CPU 전원 설정 `powersave`였다. `performance`로 바꾸고 CPU 500m, 정원 20으로 정했다(2절 실측, 2026-12-01)
