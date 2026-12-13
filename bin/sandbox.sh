# wiku 샌드박스 (bin/wiku 가 source 한다)
#
# 구조: prefix 마다 샌드박스 하나를 띄워 두고, 실행할 때마다 nsenter 로 들어가 그 안에서 wiku 를 다시 실행한다.
# - 같은 prefix 의 실행들이 wineserver 하나를 같이 쓴다 (PID·마운트·/tmp 가 같아야 한다).
# - prefix 를 고치는 일은 전부 안에서 한다. 샌드박스의 앱이 prefix 에 심어 둔 심볼릭 링크를
#   밖의 wiku 가 따라가 호스트 파일을 덮어쓰지 않게.
# 프로세스: owner(user+net 네임스페이스) <- pasta(인터넷) / bwrap(그 안의 파일·PID 격리) / wl-secctx(Wayland)
# 상태: $XDG_RUNTIME_DIR/wiku/sandbox/<prefix 경로 해시>/ (샌드박스 안에서는 안 보인다)

SB_ROOT="${XDG_RUNTIME_DIR:-/run/user/$UID}/wiku/sandbox"

sb_dir() { local h; h=$(printf '%s' "$PREFIX" | sha256sum); echo "$SB_ROOT/${h:0:16}"; }

sb_start_time() { awk '{ print $22 }' "/proc/$1/stat" 2>/dev/null; }
# pid 파일("pid 시작시각")의 프로세스가 아직 그 프로세스인지
sb_pid_alive() {
    local pid t
    read -r pid t 2>/dev/null < "$1" && [ -n "$t" ] && [ "$(sb_start_time "$pid")" = "$t" ]
}
sb_save_pid() { echo "$2 $(sb_start_time "$2")" > "$1"; }
sb_alive() { sb_pid_alive "$1/owner" && sb_pid_alive "$1/init"; }

# 0,1,2 말고는 모두 닫는다: 부른 쪽이 열어 둔 파일·디렉터리가 샌드박스로 넘어가지 않게 (subshell 에서)
sb_close_fds() {
    local f n
    for f in /proc/"$BASHPID"/fd/*; do
        n="${f##*/}"
        [ "$n" -gt 2 ] && [ "$n" != 255 ] && eval "exec $n>&-" 2>/dev/null
    done
    return 0
}

# 뒤에 남는 프로세스 띄우기: sb_daemon <출력 파일> 명령... -> SB_PID
sb_daemon() {
    local out="$1"; shift
    ( sb_close_fds; exec setsid "$@" </dev/null >"$out" 2>&1 ) &
    SB_PID=$!
}

# 샌드박스 안에서 실행: sb_enter <상태 디렉터리> <환경 배열 이름> 명령...
# 새 세션(setsid): 터미널(/dev/tty)에 손대지 못하게
sb_enter() {
    local d="$1" o c; local -n _env="$2"; shift 2
    read -r o _ < "$d/owner"; read -r c _ < "$d/init"
    exec env -i "${_env[@]}" nsenter -t "$o" -U -n --preserve-credentials -- \
        nsenter -t "$c" -U -m -p -i -u --preserve-credentials -- \
        setsid -w setpriv --no-new-privs -- "$@"
}

# 샌드박스 내리기 (안의 프로세스는 모두 끝난다)
sb_stop() {
    local d="$1" f pid
    [ -d "$d" ] || return 0
    if sb_alive "$d"; then
        # 레지스트리를 저장하고 끝나게 wineserver 부터
        local e=("PATH=$PATH" "WINEPREFIX=$(cat "$d/prefix")")
        ( sb_close_fds; sb_enter "$d" e timeout 15 bash -c '"$1" -k; "$1" -w' _ "$(cat "$d/server")" ) </dev/null >/dev/null 2>&1
    fi
    for f in init owner wayland.pid; do
        sb_pid_alive "$d/$f" && { read -r pid _ < "$d/$f"; kill -KILL "$pid" 2>/dev/null; }
    done
    rm -rf "$d"
}

# 다른 wiku 가 띄우는 중이면 다 띄운 뒤에 내린다
sb_stop_locked() {
    [ -d "$1" ] || return 0
    ( flock -w 120 9; sb_stop "$1" ) 9>"$1.lock"
}

sb_stop_all() {
    local d n=0
    for d in "$SB_ROOT"/*/; do
        [ -d "$d" ] || continue
        d="${d%/}"
        say "샌드박스 종료: $(cat "$d/prefix" 2>/dev/null)"
        sb_stop_locked "$d"; n=$((n + 1))
    done
    [ $n -gt 0 ]
}

# 공유 항목 "경로[:ro]" -> SB_PATH, SB_RO
sb_parse_share() {
    SB_PATH="$1" SB_RO=0
    [[ "$SB_PATH" = *:ro ]] && { SB_PATH="${SB_PATH%:ro}"; SB_RO=1; }
    [[ "$SB_PATH" = "~" || "$SB_PATH" = "~/"* ]] && SB_PATH="$HOME${SB_PATH:1}"
    SB_PATH="${SB_PATH%/}"
}

# 열어 주면 샌드박스가 뜻이 없어지는 경로 (/, 홈, 그 위)
sb_too_wide() {
    local p home
    p=$(realpath -m -- "$1") home=$(realpath -m -- "$HOME")
    [ "$p" = / ] || [ "$home" = "$p" ] || [[ "$home/" = "$p"/* ]]
}

# bwrap 인자 -> SB_ARGS
sb_bwrap_args() {
    local d="$1" rt="${XDG_RUNTIME_DIR:-/run/user/$UID}" p s dev
    SB_ARGS=(--unshare-user --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try
        --disable-userns --hostname wiku --clearenv
        --proc /proc --dev /dev --tmpfs /tmp
        --ro-bind /nix/store /nix/store)
    # 시스템: 라이브러리 경로, 폰트, 시간대, 인증서, 이름 풀이만
    for p in /run/current-system /run/opengl-driver /run/opengl-driver-32 /bin /usr/bin \
        /etc/static /etc/fonts /etc/localtime /etc/zoneinfo /etc/ssl /etc/pki /etc/resolv.conf \
        /etc/hosts /etc/nsswitch.conf /etc/passwd /etc/group /sys; do
        SB_ARGS+=(--ro-bind-try "$p" "$p")
    done
    for dev in /dev/dri /dev/nvidia*; do
        SB_ARGS+=(--dev-bind-try "$dev" "$dev")
    done
    SB_ARGS+=(--tmpfs "$HOME" --perms 0700 --dir "$rt" --ro-bind "$d/ro" "$d/ro")
    [ -e "$d/wayland" ] && SB_ARGS+=(--ro-bind "$d/wayland" "$rt/wayland-0")
    [ "$AUDIO" = true ] && SB_ARGS+=(--ro-bind-try "$rt/pulse/native" "$rt/pulse/native")
    # PipeWire 직접 접속 (rustasio 등). PulseAudio 소켓보다 할 수 있는 것이 많다
    if [ "$PIPEWIRE" = true ]; then
        SB_ARGS+=(--ro-bind-try "$rt/pipewire-0" "$rt/pipewire-0" --ro-bind-try /etc/pipewire /etc/pipewire)
    fi
    # 개발용: store 밖의 wiku / runtime
    case "$SB_SELF" in /nix/store/*) ;; *) SB_ARGS+=(--ro-bind "${SB_SELF%/*}" "${SB_SELF%/*}") ;; esac
    case "$RT" in /nix/store/*) ;; *) SB_ARGS+=(--ro-bind "$RT" "$RT") ;; esac
    SB_ARGS+=(--bind "$PREFIX" "$PREFIX")
    while IFS= read -r s; do
        [ -n "$s" ] || continue
        sb_parse_share "$s"
        [[ "$SB_PATH" = /* ]] || die "공유 경로는 절대 경로나 ~/ 로: $s"
        sb_too_wide "$SB_PATH" && die "너무 넓은 공유 경로라서 거부: $s"
        if [ $SB_RO = 1 ]; then
            [ -e "$SB_PATH" ] && SB_ARGS+=(--ro-bind "$SB_PATH" "$SB_PATH") || say "공유 경로가 없음: $SB_PATH"
        else
            mkdir -p "$SB_PATH" 2>/dev/null
            SB_ARGS+=(--bind-try "$SB_PATH" "$SB_PATH")
        fi
    done <<<"$SHARES"
    [ "${WIKU_LOG:-0}" = 1 ] && { mkdir -p "$SB_LOGDIR"; SB_ARGS+=(--bind "$SB_LOGDIR" "$SB_LOGDIR"); }
}

# 안에서 쓸 환경 -> SB_ENV (부른 쪽 환경은 로캘·Wine·그래픽 관련만 넘긴다)
sb_env() {
    local d="$1" rt="${XDG_RUNTIME_DIR:-/run/user/$UID}" v p path=""
    local IFS_OLD="$IFS"
    IFS=:
    for p in $PATH; do [[ "$p" = /nix/store/* || "$p" = /run/current-system/* ]] && path+="${path:+:}$p"; done
    IFS="$IFS_OLD"
    SB_ENV=("HOME=$HOME" "USER=${USER:-$(id -un)}" "LOGNAME=${USER:-$(id -un)}" "PATH=$path"
        "XDG_RUNTIME_DIR=$rt" "WAYLAND_DISPLAY=wayland-0" "XDG_SESSION_TYPE=wayland")
    for v in $(awk 'BEGIN { for (v in ENVIRON) if (v ~ /^[A-Za-z_][A-Za-z0-9_]*$/) print v }'); do
        case "$v" in
            WINEPREFIX|WINESERVER|WINELOADER) ;;
            LANG|LANGUAGE|LC_*|LOCALE_ARCHIVE|TZ|TZDIR|TERM|WINE*|DXVK_*|VKD3D_*|VK_*|MESA_*|__GL*|PIPEWIRE_LATENCY|PIPEWIRE_QUANTUM|RUSTASIO_*|WIKU_LANG|WIKU_LOG*)
                SB_ENV+=("$v=${!v}") ;;
        esac
    done
    SB_ENV+=("WIKU_IN_SANDBOX=1" "WIKU_CONFIG=$d/ro/config.json" "WIKU_USER_CONFIG=/dev/null"
        "WIKU_TEMPLATES=/tmp/wiku-templates" "WIKU_SELF=wiku")
    [ "${WIKU_LOG:-0}" = 1 ] && SB_ENV+=("WIKU_LOG_DIR=${SB_LOGDIR%/*}")
}

# 이 prefix 의 샌드박스를 띄운다 (설정이 같은 것이 이미 떠 있으면 그대로)
sb_up() {
    local d="$1" lock sig o i init
    mkdir -p "$SB_ROOT" && chmod 700 "$SB_ROOT" || die "$SB_ROOT 를 만들 수 없음"
    exec {lock}>"$d.lock"
    flock -w 120 "$lock" || die "샌드박스 잠금 실패"
    mkdir -p "$d/ro"
    sig=$(printf '%s\n' "$PREFIX" "$NET" "$AUDIO" "$PIPEWIRE" "$SHARES" "$RT" "$SB_SELF" "${WIKU_LOG:-0}" "${WAYLAND_DISPLAY:-}" |
        sha256sum | cut -d' ' -f1)
    if sb_alive "$d"; then
        if [ "$(cat "$d/sig" 2>/dev/null)" = "$sig" ] && sb_pid_alive "$d/wayland.pid"; then
            exec {lock}>&-; return 0
        fi
        local e=("PATH=$PATH")
        if ( sb_close_fds; sb_enter "$d" e pgrep -x wineserver ) </dev/null >/dev/null 2>&1; then
            say "샌드박스 설정이 바뀌었지만 실행 중이라 그대로 씀. 적용하려면: wiku $NAME --kill"
            exec {lock}>&-; return 0
        fi
    fi
    sb_stop "$d"
    server_alive && die "샌드박스 밖에서 이 prefix 가 실행 중. 먼저: wiku --kill-all"
    mkdir -p "$d/ro"
    echo "$PREFIX" > "$d/prefix"
    echo "$WINESERVER" > "$d/server"

    sb_daemon /dev/null unshare --user --map-current-user --net sleep infinity
    o=$SB_PID
    # unshare 가 uid 매핑까지 마치고 sleep 을 exec 할 때까지. (comm 을 sleep 과 비교하지 않는다:
    # nix 의 coreutils 는 프로세스 이름이 다르다)
    for ((i = 0; i < 100; i++)); do
        case "$(cat "/proc/$o/comm" 2>/dev/null)" in
            bash|setsid|unshare|'') ;;
            *) break ;;
        esac
        sleep 0.05
    done
    sb_save_pid "$d/owner" "$o"
    if [ "$NET" = true ]; then
        # 별도 네트워크 + 인터넷만: 호스트의 추상 유닉스 소켓(X11 등)과 localhost 서비스는 안 보인다
        ( sb_close_fds; exec pasta --config-net -q -t none -u none -T none -U none --no-map-gw "$o" ) </dev/null >"$d/pasta.log" 2>&1 ||
            { cat "$d/pasta.log" >&2; sb_stop "$d"; die "샌드박스 네트워크 설정 실패 (끄려면 --net off)"; }
    fi
    sb_daemon "$d/wayland.log" wl-secctx "$d/wayland" "wiku.$NAME"
    sb_save_pid "$d/wayland.pid" "$SB_PID"
    for ((i = 0; i < 100; i++)); do
        grep -qx ready "$d/wayland.log" 2>/dev/null && break
        sb_pid_alive "$d/wayland.pid" || break
        sleep 0.05
    done
    grep -qx ready "$d/wayland.log" || { cat "$d/wayland.log" >&2; sb_stop "$d"; die "샌드박스 Wayland 소켓을 만들 수 없음"; }

    sb_bwrap_args "$d"
    # env -i: 안에서 /proc/1/environ 으로 호스트 환경 변수가 보이지 않게
    ( sb_close_fds
      exec setsid env -i "$(command -v nsenter)" -t "$o" -U -n --preserve-credentials -- \
          "$(command -v bwrap)" "${SB_ARGS[@]}" --info-fd 3 -- "$(command -v sleep)" infinity \
          3>"$d/info" </dev/null >"$d/bwrap.log" 2>&1 ) &
    local bpid=$!
    init=""
    for ((i = 0; i < 200; i++)); do
        init=$(sed -n 's/.*"child-pid": *\([0-9]*\).*/\1/p' "$d/info" 2>/dev/null)
        [ -n "$init" ] && break
        kill -0 "$bpid" 2>/dev/null || break
        sleep 0.05
    done
    [ -n "$init" ] || { cat "$d/bwrap.log" >&2; sb_stop "$d"; die "샌드박스를 만들 수 없음"; }
    sb_save_pid "$d/init" "$init"
    # 마운트가 끝나 sleep 이 뜬 뒤에 들어간다
    for ((i = 0; i < 200; i++)); do
        pgrep -P "$init" >/dev/null 2>&1 && break
        kill -0 "$bpid" 2>/dev/null || { cat "$d/bwrap.log" >&2; sb_stop "$d"; die "샌드박스를 만들 수 없음"; }
        sleep 0.05
    done
    echo "$sig" > "$d/sig"
    exec {lock}>&-
}

# 샌드박스 prefix 의 실행 (bin/wiku 의 main 에서). 끝나면 exit
sb_main() {
    local d rc=0 pid child key sig_name
    d=$(sb_dir)
    SB_SELF=$(readlink -f "${BASH_SOURCE[1]}")
    SB_LOGDIR="${WIKU_LOG_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/wiku/logs}/$NAME"
    case "$1" in
        --kill) sb_stop_locked "$d"; say "종료: $PREFIX"; exit 0 ;;
        --env) die "--env 는 샌드박스 prefix 에서 쓸 수 없음 (wine 을 밖에서 띄우게 됨)" ;;
        --menus) die "샌드박스 prefix 는 앱 메뉴를 만들지 않음 (prefix 안의 내용으로 호스트 파일을 만들지 않게)" ;;
    esac
    [ "$WAYLAND" = true ] || die "샌드박스는 Wayland 전용 (X11 은 격리가 안 됨): --wayland on"
    [ -n "${WAYLAND_DISPLAY:-}" ] || die "WAYLAND_DISPLAY 가 없음"
    sb_too_wide "$PREFIX" && die "prefix 경로가 너무 넓어 샌드박스로 열 수 없음: $PREFIX"
    if [ "$1" = --reset ]; then
        sb_stop_locked "$d"
        delete_prefix
        clean_menus
        say "prefix 초기화: $PREFIX"
        shift
        [ $# -gt 0 ] || set -- --prepare
    fi
    # 상대 경로는 절대 경로로. 안에서 안 보이는 파일이면 미리 알린다
    if [[ "${1:-}" == */* && -e "${1:-}" ]]; then
        set -- "$(realpath -s -- "$1")" "${@:2}"
        local s seen=0
        case "$(realpath -- "$1")" in "$(realpath -m -- "$PREFIX")"/*|/nix/store/*) seen=1 ;; esac
        while IFS= read -r s; do
            [ -n "$s" ] || continue
            sb_parse_share "$s"
            case "$(realpath -- "$1")" in "$(realpath -m -- "$SB_PATH")"|"$(realpath -m -- "$SB_PATH")"/*) seen=1 ;; esac
        done <<<"$SHARES"
        [ $seen = 1 ] || die "샌드박스 안에서 안 보이는 파일: $1 (공유 폴더에 넣고 실행: wiku set $NAME --share <디렉터리>)"
    fi
    # 새 prefix 는 템플릿이 있으면 복사 (아직 없는 디렉터리라 밖에서 해도 안전)
    if [ ! -e "$PREFIX" ]; then
        key=$(prefix_key)
        mkdir -p "$(dirname "$PREFIX")"
        if [ -f "$TEMPLATES/$key/.wiku-prefix" ]; then
            cp -a --reflink=auto "$TEMPLATES/$key" "$PREFIX" || die "템플릿 복사 실패"
        else
            mkdir -p "$PREFIX"
        fi
    fi
    sb_up "$d"
    jq -c --arg n "$NAME" --arg dir "$PREFIX" '(.prefixes[$n] + { path: $dir }) as $p
        | { default: $n, wines: { ($p.wine): .wines[$p.wine] }, prefixes: { ($n): $p } }' <<<"$CONF" \
        > "$d/ro/config.json.tmp" && mv -f "$d/ro/config.json.tmp" "$d/ro/config.json" || die "설정 쓰기 실패"
    sb_env "$d"
    # 터미널은 넘기지 않는다: 입력은 /dev/null, 출력은 파이프로
    (
        [ -t 1 ] && exec > >(cat)
        [ -t 2 ] && exec 2> >(cat >&2)
        sb_close_fds
        sb_enter "$d" SB_ENV "$BASH" "$SB_SELF" "$NAME" "$@" </dev/null
    ) &
    pid=$!
    # 새 세션이라 터미널의 Ctrl-C 가 안 닿으므로 넘겨 준다
    for sig_name in INT TERM HUP; do
        trap "for child in \$(pgrep -P $pid); do pkill -$sig_name -s \$child; done" "$sig_name"
    done
    wait "$pid"; rc=$?
    while kill -0 "$pid" 2>/dev/null; do wait "$pid"; rc=$?; done
    exit $rc
}
