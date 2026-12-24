# wiku_overlay <원본 Wine> <새 디렉터리>: 원본의 심볼릭 링크 복제본 (고칠 수 있는 runtime 의 바탕).
# mkWine.nix 의 runtime 과 개발용 runtime(dev-setup.sh)이 같이 쓴다.
#
# Wine 은 ntdll.so 의 실제 위치 기준으로 내장 DLL 을 WINEDLLPATH 보다 먼저 찾는다 (dlls/ntdll/unix/loader.c
# set_dll_path). 그래서 실행파일과 ntdll.so 는 링크가 아니라 복사해서 기준 디렉터리를 새 디렉터리로 옮긴다.
# store 경로를 박은 bin/wine 래퍼는 부르는 쪽이 고친다
wiku_overlay() {
    local src="$1" dst="$2" f
    cp -rs "$src/." "$dst" && chmod -R u+w "$dst" || return 1
    for f in bin/wine bin/.wine lib/wine/x86_64-unix/{wine,wine-preloader,ntdll.so}; do
        [ -e "$src/$f" ] || continue
        rm -f "$dst/$f"
        cp -L "$src/$f" "$dst/$f" || return 1
    done
}
