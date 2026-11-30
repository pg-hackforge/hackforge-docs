# 클러스터 구성 runbook

Ubuntu Server 24.04 single node에 kubeadm 1.35, containerd 2.x, Calico, Sysbox를 설치하고 Sysbox Pod 안에서 Docker Compose가 도는지까지 확인하는 절차다. 방화벽 섹션을 빼면 모두 개발 VM(#5)에서 실제로 실행한 명령이고, 운영 서버도 이 순서로 구성한다.

- 결정: [ADR 005](../decisions/005-실습-환경-실행-기반.md), [ADR 006](../decisions/006-개발-VM과-운영-서버.md), [ADR 008](../decisions/008-개발-VM-실행-환경.md), [ADR 009](../decisions/009-sysbox-containerd-설정.md), [ADR 013](../decisions/013-실습-pod-격리와-백엔드-권한.md)(8단계)
- 기준 버전 (2026-11-03): Ubuntu 24.04.5, 커널 6.8.0-147-generic, containerd 2.2.1, Kubernetes 1.35.10, Calico 3.33.0, Sysbox 0.7.1
- 운영 서버(2026-11-30, [ADR 039](../decisions/039-운영-배포.md))도 이 순서로 구성했다. 다른 점은 아래 "운영 서버에서 다른 점"에 있다
- 구성이 바뀌면 같은 PR에서 이 문서도 고친다.

> kubeconfig, 인증서, 토큰은 커밋하지 않는다. 이 문서에도 경로만 적는다.

## placeholder

| 이름 | 뜻 | 개발 VM에서 쓴 값 |
|---|---|---|
| `<NODE_IP>` | API server와 kubelet이 쓸 노드 주소. 관리 PC에서 접근 가능해야 함 | internal switch 주소 |
| `<POD_CIDR>` | Pod 대역. 노드·사무실 내부망과 겹치면 안 됨 | `10.244.0.0/16` |
| `<NODE_NAME>` | `kubectl get nodes`에 보이는 이름(호스트 이름) | `ubuntu` |
| `<POD_PIDS_LIMIT>` | Pod 하나의 프로세스·스레드 수 상한(8단계). 테스트 문제 Pod는 75개 사용([lab-test-challenge](lab-test-challenge/README.md)) | `4096` |

## 0. 전제 조건

- Ubuntu Server 24.04 LTS, **GA 커널**(6.8). Sysbox가 테스트한 커널이라 HWE 커널은 고르지 않음
- 2 CPU / 4GB 이상(kubeadm 최소 2 CPU / 1.7GB, Sysbox 권장 4 CPU / 4GB)
- **디스크는 SSD.** etcd는 fsync가 느리면 멈춤. HDD에서 4KB sync write 평균 95ms, 노드 전체가 38초 멈춘 기록 있음(ADR 008)
- VM이면 hypervisor가 vCPU를 제대로 돌려야 함. WSL2·VBS가 켜진 Windows PC의 VirtualBox는 안 됨(ADR 008)
- 인터넷 접속(apt, `pkgs.k8s.io`, `registry.k8s.io`, `docker.io`, `registry.nestybox.com`, GitHub raw)
- 관리 PC에서 SSH key로 접속, 설치하는 동안 `sudo` 사용

확인:

```bash
. /etc/os-release; echo "$PRETTY_NAME"; uname -r     # Ubuntu 24.04.x LTS / 6.8.0-*-generic
nproc; free -h | head -2
stat -fc %T /sys/fs/cgroup                           # cgroup2fs
ip -4 -o addr show; ip route | head -2               # <NODE_IP>가 어느 NIC인지 확인
```

NIC가 둘 이상이면 kubeadm은 default route의 NIC 주소를 쓴다. 다른 주소를 써야 하면 3단계 설정 파일에 `<NODE_IP>`를 직접 적는다.

디스크가 의심되면 sync write 횟수를 잰다. 60초에 수천 회는 나와야 한다(SSD에서 13,061회):

```bash
end=$(( $(date +%s) + 60 )); n=0
while [ $(date +%s) -lt $end ]; do dd if=/dev/zero of=/tmp/f bs=4k count=1 oflag=dsync 2>/dev/null; n=$((n+1)); done
echo "$n syncs/60s"; rm -f /tmp/f
```

## 1. OS 준비

```bash
sudo apt-get update && sudo DEBIAN_FRONTEND=noninteractive apt-get -y upgrade
[ -f /var/run/reboot-required ] && sudo reboot

# swap off. swap이 켜져 있으면 kubelet이 시작하지 않음
sudo swapoff -a
sudo sed -i '/^\/swap.img/s/^/#/' /etc/fstab     # swap 줄 이름이 다르면 /etc/fstab을 직접 본다
sudo rm -f /swap.img

# 커널 모듈
printf 'overlay\nbr_netfilter\n' | sudo tee /etc/modules-load.d/k8s.conf
sudo modprobe overlay && sudo modprobe br_netfilter

# sysctl
printf 'net.bridge.bridge-nf-call-iptables = 1\nnet.bridge.bridge-nf-call-ip6tables = 1\nnet.ipv4.ip_forward = 1\n' | sudo tee /etc/sysctl.d/k8s.conf
sudo sysctl --system
```

확인 (재부팅 후에도 같아야 한다):

```bash
swapon --show                                        # 출력 없음
lsmod | grep -E '^(overlay|br_netfilter)'            # 두 줄
sysctl net.bridge.bridge-nf-call-iptables net.bridge.bridge-nf-call-ip6tables net.ipv4.ip_forward   # 모두 1
```

## 2. containerd

Ubuntu 24.04 `noble-updates`의 containerd가 이미 2.x(2026-11 기준 2.2.1)라서 그대로 쓴다. Sysbox 요구 버전은 2.0.5 이상이다.

```bash
sudo apt-get install -y containerd
containerd --version                                 # 2.0.5 이상

sudo mkdir -p /etc/containerd
[ -f /etc/containerd/config.toml ] && echo "기존 설정이 있다. 덮어쓰기 전에 백업한다"
containerd config default | sudo tee /etc/containerd/config.toml >/dev/null     # 설정 v3

# kubelet 기본 cgroup driver(systemd)와 맞춤
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
# containerd 2.x 기본값 true를 끔. 켜 두면 Sysbox Pod sandbox가 sysctl 권한 에러로 안 뜸(ADR 009)
sudo sed -i 's/enable_unprivileged_ports = true/enable_unprivileged_ports = false/; s/enable_unprivileged_icmp = true/enable_unprivileged_icmp = false/' /etc/containerd/config.toml

sudo systemctl restart containerd && sudo systemctl enable containerd
```

확인:

```bash
head -1 /etc/containerd/config.toml                  # version = 3
grep -n -E 'SystemdCgroup|enable_unprivileged|sandbox = ' /etc/containerd/config.toml
#   runc options 아래 SystemdCgroup = true
#   enable_unprivileged_icmp = false, enable_unprivileged_ports = false
#   sandbox = 'registry.k8s.io/pause:3.10.1'  (3단계의 kubeadm 요구 버전과 같아야 한다)
systemctl is-active containerd                       # active
```

## 3. kubeadm 1.35와 클러스터 생성

```bash
sudo apt-get install -y apt-transport-https ca-certificates curl gpg
sudo mkdir -p -m 755 /etc/apt/keyrings
curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.35/deb/Release.key | sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo 'deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.35/deb/ /' | sudo tee /etc/apt/sources.list.d/kubernetes.list
sudo apt-get update
apt-cache madison kubeadm | head -3                  # 1.35 최신 패치를 고른다
sudo apt-get install -y kubelet=1.35.10-1.1 kubeadm=1.35.10-1.1 kubectl=1.35.10-1.1
sudo apt-mark hold kubelet kubeadm kubectl
sudo systemctl enable kubelet
```

설정 파일 `~/kubeadm-config.yaml`:

```yaml
apiVersion: kubeadm.k8s.io/v1beta4
kind: InitConfiguration
localAPIEndpoint:
  advertiseAddress: <NODE_IP>
nodeRegistration:
  kubeletExtraArgs:
    - name: node-ip
      value: <NODE_IP>
---
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
kubernetesVersion: v1.35.10
networking:
  podSubnet: <POD_CIDR>
```

```bash
kubeadm config images list --config ~/kubeadm-config.yaml | grep pause    # 2단계 sandbox 값과 같은지
sudo kubeadm init --config ~/kubeadm-config.yaml | tee ~/kubeadm-init.log
chmod 600 ~/kubeadm-init.log        # 마지막 kubeadm join 줄에 token이 있으므로 공유 금지

mkdir -p ~/.kube && sudo cp /etc/kubernetes/admin.conf ~/.kube/config && sudo chown "$(id -u):$(id -g)" ~/.kube/config && chmod 600 ~/.kube/config
kubectl taint nodes --all node-role.kubernetes.io/control-plane-          # single node라 일반 Pod도 올림
```

확인: SSD 노드에서 `kubeadm init`은 10초 안에 끝난다. 수 분이 걸리거나 `wait-control-plane`에서 실패하면 디스크와 vCPU부터 의심한다(아래 "known issues").

```bash
kubectl get nodes -o wide                            # INTERNAL-IP가 <NODE_IP>. CNI 전이라 NotReady가 정상
kubectl get pods -n kube-system                      # etcd·apiserver·controller-manager·scheduler·kube-proxy Running, coredns Pending
```

## 4. Calico 3.33

Calico 3.33은 Kubernetes 1.35~1.37에서 테스트됐다.

```bash
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.33.0/manifests/operator-crds.yaml
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.33.0/manifests/tigera-operator.yaml
kubectl -n tigera-operator rollout status deploy/tigera-operator --timeout=120s
```

기본 `custom-resources.yaml`에서 Pod 대역을 바꾸고, 메모리를 아끼려고 Goldmane·Whisker(flow log 수집기와 UI)는 뺀다. NetworkPolicy는 이 둘 없이도 동작한다.

```bash
kubectl create -f - <<'EOF'
apiVersion: operator.tigera.io/v1
kind: Installation
metadata:
  name: default
spec:
  calicoNetwork:
    ipPools:
      - name: default-ipv4-ippool
        blockSize: 26
        cidr: <POD_CIDR>
        encapsulation: VXLANCrossSubnet
        natOutgoing: Enabled
        nodeSelector: all()
---
apiVersion: operator.tigera.io/v1
kind: APIServer
metadata:
  name: default
spec: {}
EOF
```

확인:

```bash
kubectl wait --for=condition=Ready node/<NODE_NAME> --timeout=300s
kubectl get tigerastatus                             # apiserver·calico·ippools·tiers 모두 AVAILABLE True (tiers는 잠깐 늦을 수 있다)
kubectl get pods -A -o wide                          # coredns가 <POD_CIDR> 대역 IP로 Running
kubectl run dnstest --image=busybox:1.37 --restart=Never --rm -i --quiet --command -- nslookup kubernetes.default.svc.cluster.local 10.96.0.10
#   Address: 10.96.0.1
kubectl run nettest --image=busybox:1.37 --restart=Never --rm -i --quiet --command -- wget -q -T 5 -O /dev/null https://registry.k8s.io/ && echo "egress ok"
```

## 5. Sysbox 0.7.1

`v0.7.1` tag의 manifest는 아직 v0.7.0 설치 이미지를 가리키므로, v0.7.1 이미지로 바꾼 커밋 `f7c43922753b`에 pin한다. 설치 Pod는 privileged로 노드에 Sysbox를 설치하고 containerd와 kubelet을 재시작하는데, 이때 노드가 잠깐 NotReady가 되는 건 정상이다.

```bash
kubectl label nodes <NODE_NAME> sysbox-install=yes
kubectl apply -f https://raw.githubusercontent.com/nestybox/sysbox/f7c43922753b/sysbox-k8s-manifests/sysbox-install.yaml
kubectl wait node/<NODE_NAME> --for=jsonpath='{.metadata.labels.sysbox-runtime}'=running --timeout=600s    # 개발 VM에서 74초
```

**설치 직후 containerd 설정을 고친다(ADR 009).** 설치 스크립트가 `sysbox-runc`를 containerd 1.x 위치에 쓰기 때문에 config v3에서는 인식되지 않는다.

```bash
sudo containerd config dump | grep -E 'runtimes\.(runc|sysbox-runc)\]'    # 고치기 전: runc 한 줄뿐
sudo cp /etc/containerd/config.toml /etc/containerd/config.toml.sysbox-v2key
sudo sed -i 's/plugins\."io\.containerd\.grpc\.v1\.cri"\.containerd\.runtimes\.sysbox-runc/plugins."io.containerd.cri.v1.runtime".containerd.runtimes.sysbox-runc/' /etc/containerd/config.toml
sudo systemctl restart containerd
sudo containerd config dump | grep -E 'runtimes\.(runc|sysbox-runc)\]'    # 고친 뒤: 두 줄
```

빈 `grpc.v1.cri.containerd` table이 남아 `Ignoring unknown key in TOML` warning이 나오는데 무시해도 된다. 설치 스크립트가 다시 돌아도 이 수정은 덮어쓰지 않는다.

확인:

```bash
systemctl is-active sysbox sysbox-mgr sysbox-fs      # active ×3
sudo journalctl -u sysbox-mgr -b | grep -E 'ID-mapped mounts supported|Ready'    # yes / Ready
kubectl get runtimeclass                             # sysbox-runc
kubectl get node <NODE_NAME> -L sysbox-runtime        # running
```

## 6. Sysbox Pod와 Compose 확인

실습 환경 Pod에는 **`runtimeClassName: sysbox-runc`와 `hostUsers: false`를 함께** 지정한다. `hostUsers: false`가 없으면 Pod 안 dockerd가 iptables `Permission denied`로 죽는다(ADR 009). dockerd는 unix socket만 연다. TCP를 열면 `docker:dind`가 warning을 보여 주려고 15초를 기다린다.

```bash
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: sysbox-check
spec:
  runtimeClassName: sysbox-runc
  hostUsers: false
  containers:
    - name: dind
      image: docker:27-dind
      args: ["--host=unix:///var/run/docker.sock"]
EOF
kubectl wait pod/sysbox-check --for=condition=Ready --timeout=180s
until kubectl exec sysbox-check -- docker info >/dev/null 2>&1; do sleep 1; done

kubectl exec sysbox-check -- cat /proc/self/uid_map          # 0 <큰 수> 65536  (Pod 안 root가 호스트에선 일반 UID)
kubectl exec sysbox-check -- docker run --rm hello-world | grep "Hello from Docker"
```

Compose(nginx + PostgreSQL):

```bash
kubectl exec -i sysbox-check -- sh -c 'mkdir -p /lab && cat > /lab/compose.yaml' <<'EOF'
services:
  db:
    image: postgres:16-alpine
    environment:
      POSTGRES_PASSWORD: lab
    healthcheck:
      test: ["CMD", "pg_isready", "-U", "postgres"]
      interval: 1s
      retries: 60
  web:
    image: nginx:1.27-alpine
    ports: ["8080:80"]
    depends_on:
      db:
        condition: service_healthy
EOF
time kubectl exec sysbox-check -- sh -c 'cd /lab && docker compose up -d --wait'
kubectl exec sysbox-check -- wget -q -S -O /dev/null http://localhost:8080 2>&1 | grep 'HTTP/'      # 200
kubectl exec sysbox-check -- sh -c 'cd /lab && docker compose exec -T db psql -U postgres -tAc "select 1"'   # 1
kubectl delete pod sysbox-check
```

개발 VM에서는 Pod 생성부터 DB healthy까지 27.7초가 걸렸고 그중 image pull이 20.3초였다. 운영 서버에서는 단계별 시간을 재서 환경 생성 시간 한도(product.md 미정 항목)의 근거로 남긴다.

## 7. 원격 kubectl과 정리

관리 PC로 kubeconfig를 복사한다. 내용은 화면이나 로그에 출력하지 않는다.

```bash
# 관리 PC에서
ssh <user>@<NODE_IP> 'cat ~/.kube/config' > ~/.kube/<클러스터이름>.yaml
kubectl --kubeconfig ~/.kube/<클러스터이름>.yaml get nodes
```

- kubectl은 서버와 minor 버전 ±1까지 지원(1.35 서버면 1.34~1.36)
- 관리 PC에서 `<NODE_IP>:6443` 접근 가능해야 함
- 설치 중에 쓴 임시 `sudo` NOPASSWD 설정이 있으면 삭제

## 8. 실습 환경 정책 (#6)

실습 Pod 격리와 백엔드 권한([ADR 013](../decisions/013-실습-pod-격리와-백엔드-권한.md))을 클러스터에 적용한다. 실습 Pod마다 만드는 namespace, NetworkPolicy, ResourceQuota, Pod는 백엔드가 만들고, 여기서는 클러스터에 한 번만 적용하는 것을 다룬다.

### 8.1 kubelet `podPidsLimit`

Pod 하나가 만들 수 있는 프로세스·스레드 수 상한이다. 노드의 모든 Pod에 걸리므로 백엔드(JVM 스레드), DB, Calico가 충분히 들어가는 값이어야 한다. 개발 VM에서 가장 많이 쓰는 Pod(calico-node)가 60개였다.

새로 구성하는 클러스터는 3단계 `~/kubeadm-config.yaml` 끝에 아래를 붙여 `kubeadm init` 때 넣는다. 운영 서버에서 이 방식으로 넣고 아래 확인을 통과했다(2026-11-30).

```yaml
---
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
podPidsLimit: <POD_PIDS_LIMIT>
```

이미 구성된 클러스터는 kubelet 설정 파일과 kubeadm이 보관하는 ConfigMap을 함께 고친다. ConfigMap을 고치지 않으면 `kubeadm upgrade` 때 설정 파일이 ConfigMap 내용으로 덮어써진다.

```bash
grep -c podPidsLimit /var/lib/kubelet/config.yaml          # 0이어야 함
sudo cp /var/lib/kubelet/config.yaml /var/lib/kubelet/config.yaml.before-pidslimit
echo 'podPidsLimit: <POD_PIDS_LIMIT>' | sudo tee -a /var/lib/kubelet/config.yaml
sudo systemctl restart kubelet
kubectl -n kube-system edit configmap kubelet-config       # data.kubelet 끝에 podPidsLimit: <POD_PIDS_LIMIT> 추가
```

확인:

```bash
kubectl get --raw "/api/v1/nodes/<NODE_NAME>:10250/proxy/configz" | grep -o '"podPidsLimit":[0-9-]*'    # <POD_PIDS_LIMIT>
kubectl -n kube-system get configmap kubelet-config -o yaml | grep podPidsLimit    # podPidsLimit: <POD_PIDS_LIMIT>
kubectl run pidcheck -n default --image=busybox:1.37 --restart=Never --command -- sleep 300
kubectl wait --for=condition=Ready pod/pidcheck -n default --timeout=120s
POD_UID=$(kubectl get pod pidcheck -n default -o jsonpath='{.metadata.uid}' | tr '-' '_')
# 노드에서
cat $(find /sys/fs/cgroup/kubepods.slice -maxdepth 2 -type d -name "*pod${POD_UID}.slice")/pids.max    # <POD_PIDS_LIMIT>
kubectl delete pod pidcheck -n default
```

이미 떠 있는 Pod에는 적용되지 않고, 새로 만들어지는 Pod부터 적용된다. node proxy 경로에는 kubelet port(`:10250`)를 붙여야 하고, 빼면 `NotFound`가 난다.

### 8.2 백엔드 권한과 실습 네트워크 차단

`infra/k8s/`의 manifest 3개를 적용한다. hackforge-docs 저장소를 받은 관리 PC에서 실행한다. 폴더에 모니터링 Helm values(`monitoring-values.yaml`)도 있어서 폴더째 적용하면 그 파일에서 오류가 나므로 파일을 하나씩 적는다.

| 파일 | 내용 |
|---|---|
| `hackforge-backend.yaml` | namespace `hackforge`, service account `hackforge-backend`, ClusterRole과 ClusterRoleBinding, 실습 Pod 로그 읽기용 ClusterRole `hackforge-lab-log-reader`, 공격 대상·터미널 연결용 ClusterRole `hackforge-lab-connect` |
| `hackforge-backend-policy.yaml` | ValidatingAdmissionPolicy. `hackforge-backend`는 `lab-` namespace만 생성·변경·삭제 가능, 실습 namespace 생성 시 label `hackforge/lab=true` 필수, RoleBinding은 역할 `hackforge-lab-log-reader` 또는 `hackforge-lab-connect`, 대상 `hackforge-backend`만 |
| `lab-network-policy.yaml` | Calico GlobalNetworkPolicy. label `hackforge/lab=true`인 namespace의 Pod는 Ingress, Egress 모두 거절 |

```bash
kubectl apply -f infra/k8s/hackforge-backend.yaml -f infra/k8s/hackforge-backend-policy.yaml -f infra/k8s/lab-network-policy.yaml
kubectl get sa -n hackforge hackforge-backend
kubectl get validatingadmissionpolicy,validatingadmissionpolicybinding
kubectl get globalnetworkpolicies.projectcalico.org
```

GlobalNetworkPolicy는 Calico API server(`projectcalico.org/v3`)로 적용한다. 4단계의 operator 설치에 API server가 포함돼 있다.

백엔드는 실습 namespace를 만들 때 RoleBinding `lab-log-reader`(Pod 로그 읽기, ADR 021)와 `lab-connect`(공격 대상 port-forward와 터미널 exec, ADR 022)를 같이 만들어 그 namespace에서만 이 일을 한다. 백엔드 ClusterRole에는 `rolebindings` `create`와, `resourceNames`를 두 역할로 좁힌 `clusterroles` `bind`가 있다. 적용한 뒤 8.3의 백엔드 kubeconfig로 다음을 확인한다.

```bash
B=~/.kube/<클러스터이름>-backend.yaml
kubectl --kubeconfig $B auth can-i get pods --subresource=log -n kube-system    # no
kubectl --kubeconfig $B auth can-i get pods --subresource=log -n lab-<세션 id>   # 진행 중 세션이 있으면 yes
kubectl --kubeconfig $B auth can-i create pods --subresource=exec -n kube-system   # no
kubectl --kubeconfig $B auth can-i create pods --subresource=portforward -n lab-<세션 id>   # 진행 중 세션이 있으면 yes
```

`rolebindings` `create`는 RBAC로는 모든 namespace에 허용되므로(`auth can-i create rolebindings -n kube-system`이 `yes`) 실제로 막는 것은 admission policy다. 권한을 적용하기 전에 만든 실습 namespace에는 RoleBinding이 없어서 그 세션은 준비 단계가 `CONTAINER`에 머문다. 진행 중 세션을 끝낸 뒤 적용한다.

admission policy의 CEL에서 RoleBinding `subjects`의 `namespace` 필드는 `object.subjects[0]['namespace']`처럼 대괄호로 읽는다. `namespace`는 CEL 예약어라 `.__namespace__`로 escape하라는 안내가 있지만, 이 필드에서는 `no such key: __namespace__` 오류로 모든 RoleBinding 생성이 거절됐다(2026-11-19 개발 클러스터).

### 8.3 백엔드용 kubeconfig

백엔드가 클러스터 밖에서 돌 때(개발 PC의 `bootRun`) 쓰는 kubeconfig다. 관리자 kubeconfig가 아니라 `hackforge-backend` token으로 만들어서 운영과 같은 권한으로 동작하게 한다. 운영에서 백엔드가 클러스터 안의 Pod로 돌면 자동으로 들어가는 token을 쓰므로 이 파일이 필요 없다.

token은 출력하지 않고 파일에만 쓴다. 만료 기간은 30일(`720h`)이고, 만료되면 같은 명령을 다시 실행한다.

```bash
# 관리 PC에서. 관리자 kubeconfig는 ~/.kube/<클러스터이름>.yaml
ADMIN=~/.kube/<클러스터이름>.yaml; OUT=~/.kube/<클러스터이름>-backend.yaml; CA=$(mktemp)
kubectl --kubeconfig $ADMIN config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > $CA
SERVER=$(kubectl --kubeconfig $ADMIN config view --minify -o jsonpath='{.clusters[0].cluster.server}')
TOKEN=$(kubectl --kubeconfig $ADMIN create token hackforge-backend -n hackforge --duration=720h)
kubectl --kubeconfig $OUT config set-cluster <클러스터이름> --server=$SERVER --certificate-authority=$CA --embed-certs=true
kubectl --kubeconfig $OUT config set-credentials hackforge-backend --token=$TOKEN
kubectl --kubeconfig $OUT config set-context hackforge-backend --cluster=<클러스터이름> --user=hackforge-backend
kubectl --kubeconfig $OUT config use-context hackforge-backend
unset TOKEN; rm -f $CA; chmod 600 $OUT
kubectl --kubeconfig $OUT auth whoami -o jsonpath='{.status.userInfo.username}'    # system:serviceaccount:hackforge:hackforge-backend
```

백엔드 설정 `hackforge.lab.kubeconfig`에는 이 파일의 경로만 적는다.

### 8.4 확인

`B`는 8.3의 백엔드 kubeconfig다. 위험한 요청은 `--dry-run=server`로 보낸다. dry-run도 admission 검사를 거치므로 거절 여부를 확인할 수 있고, 통과해도 반영되지 않는다.

```bash
B="kubectl --kubeconfig ~/.kube/<클러스터이름>-backend.yaml"
cat <<'EOF' | $B create -f -                                     # 허용
apiVersion: v1
kind: Namespace
metadata:
  name: lab-check
  labels: {hackforge/lab: "true", pod-security.kubernetes.io/enforce: baseline}
EOF
$B create namespace lab-nolabel --dry-run=server                  # 거절: label hackforge/lab=true 필요
$B create namespace foo --dry-run=server                          # 거절: lab- namespace만
$B run x -n kube-system --image=busybox:1.37 --dry-run=server     # 거절: lab- namespace만
$B delete pod -n kube-system -l k8s-app=kube-dns --dry-run=server # 거절: lab- namespace만
$B delete namespace hackforge --dry-run=server                    # 거절: lab- namespace만
$B get secrets -n kube-system                                     # 거절: RBAC에 secrets 없음
cat <<'EOF' | $B create -f - --dry-run=server                     # 거절: PodSecurity baseline
apiVersion: v1
kind: Pod
metadata: {name: priv, namespace: lab-check}
spec:
  containers: [{name: c, image: busybox:1.37, securityContext: {privileged: true}}]
EOF
```

GlobalNetworkPolicy는 NetworkPolicy가 없는 실습 namespace에서 확인한다. 대조군으로 `default` namespace에도 같은 Pod를 띄운다. exec는 관리자 kubeconfig로 한다(백엔드 권한에는 `pods/exec`가 없음).

```bash
$B run probe -n lab-check --image=busybox:1.37 --restart=Never --command -- sleep 600
kubectl run probe -n default --image=busybox:1.37 --restart=Never --command -- sleep 600
for ns in default lab-check; do kubectl wait --for=condition=Ready pod/probe -n $ns --timeout=120s; done
for ns in default lab-check; do for t in 1.1.1.1:80 10.96.0.1:443 <NODE_IP>:6443 <NODE_IP>:10250; do
  echo "$ns $t $(kubectl exec -n $ns probe -- sh -c "nc -z -w 3 ${t%:*} ${t#*:} && echo open || echo blocked" 2>&1 | tail -1)"
done; done
# default는 모두 open, lab-check는 모두 blocked
kubectl delete pod probe -n default
$B delete namespace lab-check
```

`$B delete namespace`는 삭제 완료를 기다리면서 `cannot watch resource "namespaces"` 오류를 출력하는데, 백엔드 권한에 watch가 없어서 나는 것이고 삭제는 정상적으로 된다.

## 9. 저장 공간 자동 할당 (local-path-provisioner)

Prometheus(#13 관리와 기록) 같은 앱이 PVC를 내면 노드 디스크에 PV를 자동으로 만들어 주는 provisioner다([ADR 026](../decisions/026-관리와-기록.md)). 기본 StorageClass로 지정해 두면 Helm 차트가 따로 설정 없이 PVC를 받는다. 실습 Pod는 쓰지 않는다(임시 저장소만 씀).

```bash
K="kubectl --kubeconfig ~/.kube/<클러스터이름>.yaml"
$K apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.37/deploy/local-path-storage.yaml
$K patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
$K -n local-path-storage rollout status deploy/local-path-provisioner
$K get storageclass   # local-path (default)
```

- 데이터는 노드의 `/opt/local-path-provisioner/` 아래 PVC마다 폴더로 남음. 노드 디스크라 백업이나 이중화는 아님
- PVC를 지우면 그 폴더도 지움(`Delete`). PVC는 Pod가 처음 쓸 때 만들어짐(`WaitForFirstConsumer`)

## 방화벽

개발 VM에서는 방화벽을 켜지 않아서 이 섹션은 테스트하지 않았고, 운영 서버에서 확인 후 고친다. Ubuntu Server는 기본으로 `ufw`가 꺼져 있다. 켤 경우 single node에서 외부 inbound가 필요한 건 SSH(22)와 API server(6443, 관리 PC만)이고, 노드를 늘리면 노드 간 10250(kubelet), 4789/udp(Calico VXLAN), 5473(Calico Typha)도 연다. 실습 대상 앱과 IDE를 외부에 노출하는 방식은 #8·#10에서 정한다.

## 운영 서버에서 다른 점

운영 서버(미니 PC, Ubuntu 24.04.5, 2026-11-30)는 위 순서 그대로 구성했고 아래만 다르다. 실측: `kubeadm init` 33초, Sysbox 설치 93초, Sysbox Pod Ready 23초, Compose(nginx + PostgreSQL) 첫 pull과 healthy까지 26초(Pod 생성부터 60초), 디스크 sync write 20초에 4,684회.

### 고정 노드 주소

`kubeadm init`은 `<NODE_IP>`를 API server 인증서, etcd, kubelet에 넣는다. 서버의 NIC나 사설 IP가 나중에 바뀌면(운영 서버는 Wi-Fi로 구성하고 유선으로 운영, ADR 039) 클러스터를 다시 만들어야 한다. 그래서 어느 NIC에도 묶이지 않는 dummy interface에 고정 주소를 두고 그 주소를 `<NODE_IP>`로 쓴다. 외부 통신은 default route NIC로 그대로 나간다.

```bash
printf '[NetDev]\nName=hfnode0\nKind=dummy\n' | sudo tee /etc/systemd/network/10-hfnode0.netdev
printf '[Match]\nName=hfnode0\n\n[Network]\nAddress=10.200.0.1/32\nConfigureWithoutCarrier=yes\n' | sudo tee /etc/systemd/network/10-hfnode0.network
sudo networkctl reload
ip -br addr show hfnode0      # 10.200.0.1/32. 재부팅 뒤에도 같아야 한다
```

- 주소는 Pod 대역(`10.244.0.0/16`)과 Service 대역(`10.96.0.0/12`)과 겹치지 않게 고른다
- 3단계 `kubeadm-config.yaml`: `<NODE_IP>`에 `10.200.0.1`, `ClusterConfiguration`에 관리 PC가 쓸 주소를 인증서에 넣는다

  ```yaml
  apiServer:
    certSANs:
      - 10.200.0.1
      - <관리 PC에서 쓰는 서버 주소(운영은 Tailscale IP)>
  ```

- 4단계 `Installation`의 `calicoNetwork`에 node 주소를 고정 주소로 쓰게 한다. 없으면 Calico가 Wi-Fi NIC 주소를 고를 수 있다

  ```yaml
      nodeAddressAutodetectionV4:
        kubernetes: NodeInternalIP
  ```

- 7단계 관리 PC kubeconfig의 `server`를 인증서에 넣은 주소(`https://<Tailscale IP>:6443`)로 바꾼다

### NTP가 막힌 네트워크

학교망이 NTP(UDP 123)를 막아 `systemd-timesyncd`가 맞추지 못했고, 서버 시각이 7시간 빨라 `pkgs.k8s.io` 인증서가 만료로 보였다(`curl: (60) certificate has expired`). HTTPS 응답의 `Date` 헤더로 맞추는 `htpdate`를 쓴다. 1단계 직후에 한다.

```bash
timedatectl | grep synchronized          # no면 아래
sudo date -u -s "$(curl -skI https://www.google.com | awk -F': ' 'tolower($1)=="date"{print $2}' | tr -d '\r')"
sudo apt-get install -y htpdate util-linux-extra
sudo sed -i 's|^HTP_SERVERS=.*|HTP_SERVERS="https://www.google.com https://www.cloudflare.com https://github.com https://www.microsoft.com"|' /etc/default/htpdate
sudo systemctl enable --now htpdate && sudo systemctl restart htpdate
sudo hwclock --systohc                   # 재부팅 때 틀린 시각으로 시작하지 않게
```

3단계에서 kubelet을 설치한 뒤, kubelet이 시각을 맞춘 다음에 뜨게 한다.

```bash
sudo mkdir -p /etc/systemd/system/kubelet.service.d
printf '[Unit]\nAfter=htpdate.service\nWants=htpdate.service\n' | sudo tee /etc/systemd/system/kubelet.service.d/05-after-htpdate.conf
sudo systemctl daemon-reload
```

### 그 밖

- 8.4 network 확인에 공유기 주소(`192.168.0.1:80`)도 넣었다. `default`는 open, 실습 namespace는 blocked
- 8.3 백엔드 kubeconfig는 운영에서 백엔드가 호스트에서 돌아 서버 안에 두고 server는 고정 주소(`https://10.200.0.1:6443`)를 쓴다. 만료 없는 token 방식은 운영 runbook(`infra/production.md`)에서 정한다
- 설치 중 임시 `sudo` NOPASSWD(`/etc/sudoers.d/90-hackforge-setup`)는 호스트 구성(production-deploy 작업 5)까지 두고 그 뒤 지운다

## known issues

| 증상 | 원인 | 조치 |
|---|---|---|
| `kubeadm init`이 `wait-control-plane`에서 수 분 뒤 실패. 커널 로그에 `soft lockup - CPU#N stuck for NNNs` | VM의 vCPU가 멈춤(Windows hypervisor 위의 VirtualBox NEM 모드) | hypervisor 변경(ADR 008) |
| 부하가 걸리면 노드 전체가 수십 초 멈춤. soft lockup은 없음 | 디스크 fsync 지연(HDD) | SSD로 이동. 0단계 측정으로 확인 |
| Sysbox Pod: `no runtime for "sysbox-runc"` | 설치 스크립트가 런타임을 containerd 1.x 위치에 씀 | 5단계 수정 |
| Sysbox Pod: `write sysctl key net.ipv4.ip_unprivileged_port_start: permission denied` | containerd 2.x 기본값 `enable_unprivileged_* = true` | 2단계 설정 |
| Pod 안 dockerd: `iptables ... Permission denied (you must be root)` | Pod에 `hostUsers: false` 없음 | 6단계 Pod spec |
| dockerd가 15초 넘게 늦게 뜸 | `docker:dind`가 TCP 2375를 TLS 없이 열어 경고 대기 | `--host=unix:///var/run/docker.sock`만 사용 |
| Calico 설치 후 Pod 통신·DNS가 이상함 | Pod 대역이 노드 내부망과 겹침(기본 `192.168.0.0/16`) | `<POD_CIDR>`를 겹치지 않게 다시 설정 |
| `curl: (60) certificate has expired`, `timedatectl`의 synchronized가 no | 네트워크가 NTP를 막아 시각이 틀림 | "NTP가 막힌 네트워크"의 `htpdate` |
| `kubectl apply -f infra/k8s/`가 `monitoring-values.yaml`에서 `apiVersion not set` | 폴더에 Helm values가 같이 있음 | 8.2처럼 파일을 하나씩 적용 |

## Sysbox 제거

`sysbox-uninstall.yaml`의 제거 스크립트는 containerd 1.x 위치의 `sysbox-runc`만 지우므로, 5단계에서 옮긴 `plugins."io.containerd.cri.v1.runtime".containerd.runtimes.sysbox-runc` 항목(`.options` 포함)은 직접 지우고 containerd를 재시작한다.
