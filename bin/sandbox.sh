# wiku 샌드박스 (bin/wiku 가 source 한다)
#
# 구조: prefix 마다 샌드박스 하나를 띄워 두고, 실행할 때마다 nsenter 로 들어가 그 안에서 wiku 를 다시 실행한다.
# - 같은 prefix 의 실행들이 wineserver 하나를 같이 쓴다 (PID·마운트·/tmp 가 같아야 한다).
# - prefix 를 고치는 일은 전부 안에서 한다. 샌드박스의 앱이 prefix 에 심어 둔 심볼릭 링크를
#   밖의 wiku 가 따라가 호스트 파일을 덮어쓰지 않게.
# - 안에서는 /, /etc, /run, 홈(tmpfs)을 앱이 쓸 수 있다. 그래서 들어가서 실행하는 것은 모두 /nix/store 의
#   절대 경로로, PATH 는 읽기 전용인 곳만 (sb_bin, sb_safe_path). 들어갈 때마다 no_new_privs + seccomp (wiku-sbexec).
# - 이 prefix 의 wineserver 와 이 샌드박스를 쓰는 wiku 실행이 모두 없으면 내린다 (sb_reaper).
# 프로세스: owner(user+net 네임스페이스) <- pasta(인터넷) / bwrap(그 안의 파일·PID 격리) / wl-secctx(Wayland)
#           / pipewire(샌드박스용 pipewire-pulse) / sb_reaper(정리)
# 상태: $XDG_RUNTIME_DIR/wiku/sandbox/<prefix 경로 해시>/ (샌드박스 안에서는 안 보인다)
#       옆의 <해시>.lock(띄우고 내리기), .use(실행 중인 wiku 들이 공유 잠금), .reap(정리 프로세스 하나만)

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

# PATH 에서 샌드박스 안에서도 읽기 전용인 곳만 (/nix/store, 호스트에 있으면 /run/current-system)
sb_safe_path() {
    local p out="" IFS=:
    for p in $PATH; do
        case "$p" in
            /nix/store/*) ;;
            /run/current-system/*) [ -d /run/current-system ] || continue ;;
            *) continue ;;
        esac
        out+="${out:+:}$p"
    done
    echo "$out"
}

# 샌드박스 안에서 실행할 파일의 /nix/store 절대 경로 (이름이면 sb_safe_path 에서 찾는다)
sb_bin() {
    local p
    case "$1" in /*) p="$1" ;; *) p=$(PATH=$(sb_safe_path); command -v -- "$1") ;; esac
    p=$(readlink -f -- "$p" 2>/dev/null)
    [[ "$p" = /nix/store/* && -x "$p" ]] || die "샌드박스에서 쓸 $1 을 /nix/store 에서 찾을 수 없음"
    echo "$p"
}

# 샌드박스 안에서 실행: sb_enter <상태 디렉터리> <환경 배열 이름> <절대 경로> 인자...
# 새 세션(setsid): 터미널(/dev/tty)에 손대지 못하게. wiku-sbexec: no_new_privs + seccomp
# (nsenter 로 들어온 프로세스는 bwrap 이 건 필터를 물려받지 않는다)
sb_enter() {
    local d="$1" o c ns ss sx; local -n _env="$2"; shift 2
    read -r o _ < "$d/owner"; read -r c _ < "$d/init"
    ns=$(sb_bin nsenter) && ss=$(sb_bin setsid) && sx=$(sb_bin wiku-sbexec) || exit 1
    exec env -i "${_env[@]}" "$ns" -t "$o" -U -n --preserve-credentials -- \
        "$ns" -t "$c" -U -m -p -i -u --preserve-credentials -- \
        "$ss" -w "$sx" "$@"
}

# 이 샌드박스 안에서 이 prefix 의 Wine 으로 뜬 wineserver 들 (호스트에서 본 pid). 이름만 같은 것은 세지 않는다
sb_wineservers() {
    local d="$1" init ns server pid
    read -r init _ 2>/dev/null < "$d/init" || return 0
    ns=$(readlink "/proc/$init/ns/pid" 2>/dev/null) || return 0
    server=$(readlink -f "$(cat "$d/server" 2>/dev/null)") || return 0
    for pid in $(pgrep -x wineserver); do
        [ "$(readlink "/proc/$pid/ns/pid" 2>/dev/null)" = "$ns" ] &&
            [ "$(readlink -f "/proc/$pid/exe" 2>/dev/null)" = "$server" ] && echo "$pid"
    done
    return 0
}

# 샌드박스 내리기 (안의 프로세스는 모두 끝난다)
sb_stop() {
    local d="$1" f pid
    [ -d "$d" ] || return 0
    if sb_alive "$d"; then
        # 레지스트리를 저장하고 끝나게 wineserver 부터
        local e=("PATH=$(sb_safe_path)" "WINEPREFIX=$(cat "$d/prefix")")
        ( sb_close_fds; sb_enter "$d" e "$(sb_bin timeout)" 15 "$(sb_bin "$BASH")" -c '"$1" -k; "$1" -w' _ "$(cat "$d/server")" ) \
            </dev/null >/dev/null 2>&1
    fi
    for f in init owner wayland.pid pulse.pid; do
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

# 정리: 이 prefix 의 wineserver 가 없고 이 샌드박스를 쓰는 wiku 실행(.use 공유 잠금)도 없으면 내린다.
# 앱이 끝났는데 안의 프로그램이 띄운 Linux 프로세스가 남아 돌지 않게. 샌드박스마다 하나 (.reap 잠금)
sb_reaper() {
    local d="$1" r u ws
    exec {r}>"$d.reap"
    flock -n "$r" || return 0
    while sb_alive "$d"; do
        ws=$(sb_wineservers "$d" | head -1)
        if [ -n "$ws" ]; then
            tail --pid="$ws" -f /dev/null
            continue
        fi
        exec {u}>"$d.use"
        if flock -n -x "$u" && [ -z "$(sb_wineservers "$d")" ]; then
            ( flock -w 120 9; sb_stop "$d" ) 9>"$d.lock"
            return 0
        fi
        exec {u}>&-
        sleep 5
    done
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

# 샌드박스용 pipewire-pulse 설정. 호스트의 PulseAudio 소켓을 그대로 넘기면 안의 앱이 모듈을 로드해서
# (호스트 프로세스가 실행한다) --net off 를 우회하거나 호스트 아무 곳에 파일을 만들 수 있다.
# 여기서는 모듈 로드를 끄고 "restricted" 로 붙인다 (WirePlumber 가 읽기·실행만 준다: 다른 앱의 스트림,
# 기본 장치는 못 바꾼다. 녹음과 다른 앱 이름 보기는 된다)
sb_pulse_conf() {
    cat <<EOF
context.properties = { log.level = 1 }
context.spa-libs = {
    audio.convert.* = audioconvert/libspa-audioconvert
    support.*       = support/libspa-support
}
context.modules = [
    { name = libpipewire-module-protocol-native }
    { name = libpipewire-module-client-node }
    { name = libpipewire-module-adapter }
    { name = libpipewire-module-metadata }
    { name = libpipewire-module-protocol-pulse }
]
pulse.cmd = [ ]
pulse.properties = {
    server.address = [ { address = "unix:$1" client.access = "restricted" } ]
    server.dbus-name = ""
    pulse.allow-module-loading = false
}
EOF
}

# 샌드박스용 pipewire-pulse 띄우기 ($d/pulse/native. 샌드박스에는 디렉터리를 넘겨서 다시 띄워도 보인다)
sb_pulse_start() {
    local d="$1" rt="${XDG_RUNTIME_DIR:-/run/user/$UID}" i
    if [ ! -S "$rt/pipewire-0" ]; then
        say "PipeWire 가 없어 샌드박스는 소리 없이 실행 (PulseAudio 소켓을 그대로 넘기면 격리가 뚫린다)"
        return 0
    fi
    mkdir -p "$d/pulse" && rm -f "$d/pulse/native"
    sb_pulse_conf "$d/pulse/native" > "$d/pulse.conf"
    sb_daemon "$d/pulse.log" pipewire -c "$d/pulse.conf"
    sb_save_pid "$d/pulse.pid" "$SB_PID"
    for ((i = 0; i < 100; i++)); do
        [ -S "$d/pulse/native" ] && return 0
        sb_pid_alive "$d/pulse.pid" || break
        sleep 0.05
    done
    cat "$d/pulse.log" >&2
    sb_pid_alive "$d/pulse.pid" && { read -r i _ < "$d/pulse.pid"; kill "$i" 2>/dev/null; }
    rm -f "$d/pulse.pid"
    say "샌드박스용 소리 서버를 띄울 수 없어 소리 없이 실행"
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
    # /sys 의 호스트 지문은 가린다: DMI(제품명·제조사), 호스트 네트워크 장치(MAC 주소.
    # 안은 다른 네트워크 네임스페이스라 어차피 호스트 장치가 아니다)
    if [ -d /sys/devices ]; then
        [ -d /sys/devices/virtual/dmi ] && SB_ARGS+=(--tmpfs /sys/devices/virtual/dmi)
        for p in /sys/class/net/*; do
            p=$(realpath -e -- "$p" 2>/dev/null) && [[ "$p" = /sys/devices/* ]] && SB_ARGS+=(--tmpfs "$p")
        done
        [ -d /sys/class/net ] && SB_ARGS+=(--tmpfs /sys/class/net)
    fi
    for dev in /dev/dri /dev/nvidia*; do
        SB_ARGS+=(--dev-bind-try "$dev" "$dev")
    done
    SB_ARGS+=(--tmpfs "$HOME" --perms 0700 --dir "$rt" --ro-bind "$d/ro" "$d/ro")
    [ -e "$d/wayland" ] && SB_ARGS+=(--ro-bind "$d/wayland" "$rt/wayland-0")
    # 소리: 샌드박스용 pipewire-pulse 의 디렉터리 ($rt/pulse 는 libpulse 가 직접 만들고 권한을 맞춰야 해서 다른 이름으로.
    # 소켓 파일이 아니라 디렉터리라서 다시 띄운 소켓도 보인다. 안에서는 PULSE_SERVER 로 찾는다)
    [ -d "$d/pulse" ] && SB_ARGS+=(--ro-bind "$d/pulse" "$rt/wiku-pulse")
    # PipeWire 직접 접속 (rustasio 등). 샌드박스용 pipewire-pulse 와 달리 제한이 없다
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
    local d="$1" rt="${XDG_RUNTIME_DIR:-/run/user/$UID}" v
    SB_ENV=("HOME=$HOME" "USER=${USER:-$(id -un)}" "LOGNAME=${USER:-$(id -un)}" "PATH=$(sb_safe_path)"
        "XDG_RUNTIME_DIR=$rt" "WAYLAND_DISPLAY=wayland-0" "XDG_SESSION_TYPE=wayland")
    for v in $(awk 'BEGIN { for (v in ENVIRON) if (v ~ /^[A-Za-z_][A-Za-z0-9_]*$/) print v }'); do
        case "$v" in
            WINEPREFIX|WINESERVER|WINELOADER) ;;
            LANG|LANGUAGE|LC_*|LOCALE_ARCHIVE|TZ|TZDIR|TERM|WINE*|DXVK_*|VKD3D_*|VK_*|MESA_*|__GL*|PIPEWIRE_LATENCY|PIPEWIRE_QUANTUM|RUSTASIO_*|WIKU_LANG|WIKU_LOG*)
                SB_ENV+=("$v=${!v}") ;;
        esac
    done
    # 캐시(Mesa 셰이더, fontconfig 등)는 prefix 안에: 홈은 tmpfs 라 샌드박스가 내려가면 사라진다.
    # 앱이 쓴 데이터라 prefix 와 같이 다루고 (--reset 이면 지워짐), 밖의 wiku 는 손대지 않는다
    SB_ENV+=("XDG_CACHE_HOME=$PREFIX/.wiku-cache")
    SB_ENV+=("WIKU_IN_SANDBOX=1" "WIKU_CONFIG=$d/ro/config.json" "WIKU_USER_CONFIG=/dev/null"
        "WIKU_TEMPLATES=/tmp/wiku-templates" "WIKU_SELF=wiku")
    [ -d "$d/pulse" ] && SB_ENV+=("PULSE_SERVER=unix:$rt/wiku-pulse/native")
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
            # 호스트의 PipeWire 가 다시 떠서 샌드박스용 pipewire-pulse 가 끝났으면 그것만 다시
            [ -f "$d/pulse.pid" ] && ! sb_pid_alive "$d/pulse.pid" && sb_pulse_start "$d"
            exec {lock}>&-; return 0
        fi
        if [ -n "$(sb_wineservers "$d")" ]; then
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
    [ "$AUDIO" = true ] && sb_pulse_start "$d"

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
    local d rc=0 pid child key sig_name use sh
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
    sh=$(sb_bin "$BASH") || exit 1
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
    # 실행하는 동안 공유 잠금: 정리 프로세스가 이 실행 도중에 샌드박스를 내리지 않게
    mkdir -p "$SB_ROOT" && chmod 700 "$SB_ROOT" || die "$SB_ROOT 를 만들 수 없음"
    exec {use}>"$d.use"
    flock -s "$use" || die "샌드박스 잠금 실패"
    sb_up "$d"
    ( sb_close_fds; trap '' HUP INT; sb_reaper "$d" ) </dev/null >/dev/null 2>&1 &
    disown 2>/dev/null
    jq -c --arg n "$NAME" --arg dir "$PREFIX" '(.prefixes[$n] + { path: $dir }) as $p
        | { default: $n, wines: { ($p.wine): .wines[$p.wine] }, prefixes: { ($n): $p } }' <<<"$CONF" \
        > "$d/ro/config.json.tmp" && mv -f "$d/ro/config.json.tmp" "$d/ro/config.json" || die "설정 쓰기 실패"
    sb_env "$d"
    # 터미널은 넘기지 않는다: 입력은 /dev/null, 출력은 파이프로
    (
        [ -t 1 ] && exec > >(cat)
        [ -t 2 ] && exec 2> >(cat >&2)
        sb_close_fds
        sb_enter "$d" SB_ENV "$sh" "$SB_SELF" "$NAME" "$@" </dev/null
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
