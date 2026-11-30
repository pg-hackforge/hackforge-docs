#!/bin/sh
# 운영 배포(ADR 039). /usr/local/bin/hackforge-deploy, root 755
# 사용: sudo hackforge-deploy <tag>        예) sudo hackforge-deploy v1.0.1
#       sudo hackforge-deploy --list       설치된 버전과 지금 버전
# GitHub Release의 백엔드 jar와 fe 빌드를 받아 /opt/hackforge/releases/<tag>에 풀고,
# current 링크를 바꿔 백엔드를 재시작한다. 상태 확인에 실패하면 이전 버전으로 되돌린다.
# DB migration은 되돌리지 않는다(되돌릴 수 없는 migration이 있는 Release는 노트에 적는다)
set -eu

BASE=/opt/hackforge
REPO_BE=pg-hackforge/hackforge-be
REPO_FE=pg-hackforge/hackforge-fe
KEEP=5
HEALTH_URL=http://127.0.0.1:8080/api/auth/me   # 로그인 전이라 401이면 정상
HEALTH_WAIT=120

die() { echo "hackforge-deploy: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "sudo로 실행해야 함"
tag=${1:?사용: sudo hackforge-deploy <tag> | --list}

if [ "$tag" = --list ]; then
	ls -1 "$BASE/releases" 2>/dev/null || true
	echo "current -> $(readlink "$BASE/current" 2>/dev/null || echo 없음)"
	exit 0
fi
case "$tag" in v[0-9]*.[0-9]*.[0-9]*) ;; *) die "tag 형식이 아님: $tag" ;; esac

dir="$BASE/releases/$tag"
prev=$(readlink "$BASE/current" 2>/dev/null || true)

if [ ! -f "$dir/hackforge-be.jar" ] || [ ! -f "$dir/web/index.html" ]; then
	tmp=$(mktemp -d)
	trap 'rm -rf "$tmp"' EXIT
	fetch() { curl -fsSL --retry 3 -o "$tmp/$2" "https://github.com/$1/releases/download/$tag/$2" || die "받지 못함: $1 $2"; }
	fetch "$REPO_BE" "hackforge-be-$tag.jar"
	fetch "$REPO_BE" "hackforge-be-$tag.jar.sha256"
	fetch "$REPO_FE" "hackforge-fe-$tag.tar.gz"
	fetch "$REPO_FE" "hackforge-fe-$tag.tar.gz.sha256"
	(cd "$tmp" && sha256sum -c --quiet "hackforge-be-$tag.jar.sha256" "hackforge-fe-$tag.tar.gz.sha256") || die "sha256이 맞지 않음"
	rm -rf "$dir.new" && mkdir -p "$dir.new/web"
	cp "$tmp/hackforge-be-$tag.jar" "$dir.new/hackforge-be.jar"
	tar -xzf "$tmp/hackforge-fe-$tag.tar.gz" -C "$dir.new/web"
	[ -f "$dir.new/web/index.html" ] || die "fe 빌드에 index.html이 없음"
	chown -R root:root "$dir.new" && chmod -R a+rX "$dir.new"
	rm -rf "$dir" && mv "$dir.new" "$dir"
fi

switch() { ln -sfn "$1" "$BASE/current.new" && mv -T "$BASE/current.new" "$BASE/current"; }
healthy() {
	i=0
	while [ "$i" -lt "$HEALTH_WAIT" ]; do
		code=$(curl -s -o /dev/null -w '%{http_code}' "$HEALTH_URL" || true)
		[ "$code" = 401 ] && return 0
		sleep 2; i=$((i + 2))
	done
	return 1
}

echo "배포: ${prev:+$(basename "$prev") -> }$tag"
switch "$dir"
systemctl restart hackforge
if healthy; then
	echo "정상: $tag"
else
	journalctl -u hackforge -n 40 --no-pager >&2 || true
	if [ -n "$prev" ] && [ "$prev" != "$dir" ]; then
		echo "상태 확인 실패. 이전 버전으로 되돌림: $(basename "$prev")" >&2
		switch "$prev"
		systemctl restart hackforge
		healthy && echo "되돌림 정상: $(basename "$prev")" >&2
	fi
	die "$tag 배포 실패"
fi

# 오래된 버전 정리(지금 버전과 최근 KEEP개만 남김)
ls -1t "$BASE/releases" | tail -n +$((KEEP + 1)) | while read -r old; do
	[ "$BASE/releases/$old" = "$(readlink "$BASE/current")" ] || rm -rf "$BASE/releases/$old"
done
