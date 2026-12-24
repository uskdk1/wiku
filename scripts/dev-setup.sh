# 패치셋 저장소의 개발 환경을 <루트> 에 만든다. mkWine 결과의 passthru.devSetup 이 아래 값을 정하고 부른다:
#   NAME(변형 이름) RUNTIME(배포용 runtime) WIKU(변형 패키지) CONFIG(그 설정 JSON) WIKU_PATH OVERLAY(overlay.sh)
#
#   <루트>/runtime/              고칠 수 있는 runtime. 배포용 runtime 의 링크 복제본이고, 그 위에 override/ 를
#                                wiku 가 실행할 때 덮어쓴다. override/ 가 비어 있으면 배포판과 같은 Wine 이다
#   <루트>/.cache/wiku-dev       개발용 설정으로 wiku 를 부르는 실행기 (개발 셸 밖에서도 된다. 앱 메뉴도 이걸 부른다)
#   <루트>/.cache/wiku-dev.json  배포용 설정에서 wine 은 runtime/, prefix 는 <루트>/prefix, override/ 반영을 켠 것
#   <루트>/.gcroots/             배포용 runtime 과 wiku 를 가비지 컬렉션에서 보호
# 여러 번 불러도 된다. 배포용 runtime 이 바뀌었을 때만 runtime/ 을 다시 만든다.
set -o pipefail
[ $# -eq 1 ] && [ -d "$1" ] || { echo "사용법: wiku-dev-setup <저장소 루트>" >&2; exit 1; }
root=$(cd "$1" && pwd) || exit 1
rt="$root/runtime" dev="$root/.cache/wiku-dev"
export PATH="$WIKU_PATH:$PATH"
. "$OVERLAY"

if [ "$(cat "$rt/.base" 2>/dev/null)" != "$RUNTIME" ]; then
    if [ -e "$rt" ]; then
        [ -f "$rt/.base" ] || { echo "$rt 는 wiku 가 만든 runtime 이 아니라서 지우지 않음" >&2; exit 1; }
        [ -x "$rt/bin/wineserver" ] && "$rt/bin/wineserver" -k 2>/dev/null
        rm -rf "$rt"
    fi
    mkdir -p "$rt"
    echo "만드는 중" > "$rt/.base"
    wiku_overlay "$RUNTIME" "$rt" || exit 1
    # bin/wine 은 배포용 runtime 경로를 박은 셸 래퍼 (rewrap.py) -> runtime/ 으로
    if head -c 9 "$rt/bin/wine" | grep -q '^#!/bin/sh'; then
        sed -i "s|$RUNTIME|$rt|g" "$rt/bin/wine" || exit 1
    fi
    echo "$RUNTIME" > "$rt/.base"
fi

gcroot() {
    [ "$(readlink "$root/.gcroots/$1" 2>/dev/null)" = "$2" ] && return 0
    mkdir -p "$root/.gcroots"
    nix-store --add-root "$root/.gcroots/$1" --realise "$2" >/dev/null
}
gcroot runtime "$RUNTIME"
gcroot wiku "$WIKU"

mkdir -p "$root/.cache"
jq --arg n "$NAME" --arg rt "$rt" --arg p "$root/prefix" --arg o "$root/override" '
    .wines[$n].runtime = $rt
    | .prefixes[$n].path = $p
    | .prefixes[$n].override = $o' "$CONFIG" > "$dev.json.new" && mv -f "$dev.json.new" "$dev.json" || exit 1
cat > "$dev.new" <<EOF
#!/bin/sh
# wiku-dev-setup 이 만든다: 개발용 설정으로 wiku 실행
export PATH="$WIKU_PATH:\$PATH"
export WIKU_CONFIG="$dev.json"
export WIKU_USER_CONFIG="$dev-user.json"
export WIKU_TEMPLATES="$root/.cache/templates"
export WIKU_SELF="$dev"
exec "$WIKU/libexec/wiku" "\$@"
EOF
chmod +x "$dev.new" && mv -f "$dev.new" "$dev"
