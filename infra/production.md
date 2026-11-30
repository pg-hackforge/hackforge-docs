# 운영 runbook

운영 서버의 호스트 구성(PostgreSQL, Java, nginx, 백엔드 서비스)과 배포, 되돌리기, 공유기 설정 절차다. 클러스터는 [클러스터 구성 runbook](cluster-setup.md)을 먼저 끝낸 뒤 한다.

- 결정: [ADR 039](../decisions/039-운영-배포.md)(운영 배포), [ADR 037](../decisions/037-버전과-릴리즈.md)(버전과 tag), [ADR 022](../decisions/022-공격-대상과-웹-터미널-연결.md)(공격 대상 포트)
- 파일: [production/](production/) — systemd unit, 설정 예시, nginx 설정, 배포 스크립트. 서버 파일을 바꾸면 이 폴더도 같은 PR에서 고친다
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
- `HACKFORGE_LAB_MAX_CONCURRENT`는 미정(실측 후 결정). 메모리 15GB에서 실습 여러 개를 띄워 잰 뒤 정한다
- `SERVER_SERVLET_SESSION_COOKIE_SECURE`는 HTTP로 공개하는 동안 `false`, HTTPS(#74) 뒤 `true`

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
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1/api/auth/me     # 401(nginx 거쳐 백엔드)
curl -s http://127.0.0.1/ | grep -o '<title>[^<]*'                         # fe
sudo ss -tlnp | grep -E ':(80|8080|8081|5432) '                            # 80·8081 모든 interface, 8080·5432 127.0.0.1
journalctl -u hackforge -n 50 --no-pager
```

재부팅 뒤에도 위가 같아야 한다.
