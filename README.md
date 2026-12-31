# wiku

여러 Wine 변형과 여러 prefix를 Nix로 관리하고, prefix마다 정해진 Wine으로 실행하는 도구.

- **변형(wine)**: 패치셋 저장소가 `wiku.lib.mkWine`으로 만든다. 패치가 건드리는 모듈만 빌드하고, DXVK와 prefix에 넣을 레지스트리·폰트를 함께 묶는다.
  예: [winemiku](https://github.com/uskdk1/winemiku).
- **prefix**: 어떤 변형을 쓸지 prefix마다 정한다. home.nix에 선언하거나 `wiku add`로 추가.
- **실행**: `wiku <prefix> app.exe` 하나로. prefix 생성·템플릿·Wine 갱신·앱 메뉴는 알아서.

Nix 전용이다 (x86_64-linux).

## 사용

```bash
wiku app.exe                     # 기본 prefix
wiku kakao app.exe               # kakao prefix
wiku kakao "C:\\...\\앱.lnk"     # 설치한 앱 (바로가기 .lnk 또는 .exe)
wiku kakao --reset [app.exe]     # 초기화 (+ 바로 실행)
wiku kakao --kill                # 이 prefix 의 Wine 프로세스 전부 종료 (트레이에 숨은 앱 포함)
wiku kakao --menus               # 앱 메뉴 다시 만들기 (보통은 실행이 끝날 때 알아서)
wiku --kill-all                  # 설정된 Wine 들로 뜬 모든 prefix 종료
WIKU_LANG=ja_JP.UTF-8 wiku ...   # 이번만 로캘 바꾸기
WIKU_LOG=0 wiku ...              # 이번만 Wine 로그를 남기지 않기 (아래 표). 변형·prefix env 에 넣으면 늘 꺼진다

wiku-crash                       # 프로그램이 죽었을 때 모아 둔 기록 목록 (아래 "크래시 기록")
wiku-crash show [폴더]           # 죽은 원인: 백트레이스, 덤프, 치명적 예외
wiku-crash save <prefix>         # 지금 바로 모으기 (방금 죽었는데 목록에 없을 때)

wiku list                        # prefix 목록 (* 기본, home/user, ! 설정에 없는 데이터)
wiku wines                       # 변형 목록 (버전, 기본값, 쓰는 prefix)
wiku add game staging --wayland on --locale ja_JP.UTF-8 --env FOO=bar
wiku set game --dxvk off         # add 로 만든 prefix 만 (home.nix 것은 home.nix 에서)
wiku rm game [-y]                # prefix 데이터·메뉴 항목 삭제 (add 로 만든 것은 설정도)
```

| 위치 | 내용 |
|---|---|
| `$XDG_DATA_HOME/wiku/<이름>` | prefix (`path`로 바꿀 수 있다) |
| `$XDG_DATA_HOME/applications/wiku/<이름>/` | 이 prefix의 앱 메뉴 (`카카오톡 (kakao)`) |
| `$XDG_CACHE_HOME/wiku/templates/<key>` | 깨끗한 prefix 템플릿. Wine+설정이 같은 prefix끼리 공유, 안 쓰는 것은 자동 삭제 |
| `$XDG_CONFIG_HOME/wiku/prefixes.json` | `wiku add/set`으로 만든 prefix |
| `$XDG_STATE_HOME/wiku/logs/<이름>/` | 실행마다 남기는 Wine 로그 (`<시각>-<pid>.log`, 최근 `WIKU_LOG_KEEP`=10개, `WIKU_LOG=0`이면 끔). Wine 메시지에 시각·프로세스·예외를 남기고(`WINEDEBUG=+timestamp,+pid,+seh`, 따로 정한 `WINEDEBUG`가 이긴다), `DXVK_LOG_LEVEL`을 정하지 않았으면 `warn`. 위치는 `WIKU_LOG_DIR`로 바꿀 수 있다 |
| `$XDG_STATE_HOME/wiku/crashes/<이름>/` | 크래시 기록 (`<시각>/`, 최근 `WIKU_CRASH_KEEP`=10개). 위치는 `WIKU_CRASH_DIR`로 바꿀 수 있다 |

(XDG 변수가 없으면 `~/.local/share`, `~/.cache`, `~/.config`, `~/.local/state`)

### prefix 설정

| 설정 | 내용 |
|---|---|
| `wine` | 쓸 변형 |
| `locale` | `LANG`/`LC_ALL` |
| `wayland` | Wayland 전용: `DISPLAY` 제거 + 레지스트리 `Graphics=wayland` |
| `dxvk` | 변형의 DXVK를 prefix에 설치 (system32/syswow64 + DllOverrides) |
| `fileAssoc` | 이 prefix의 앱으로 파일 열기(Wine 파일 연결)도 만들기. 기본은 끔 |
| `features.<기능>` | 변형이 정의한 기능 켜고 끄기 (`wiku wines`로 목록, 명령은 `--feature <기능>=on\|off\|default`). 끌 때는 그 prefix에서 켠 적이 있을 때만 되돌린다 |
| `sandbox` | 격리해서 실행 (아래 [샌드박스](#샌드박스)). 기본은 끔 |
| `net`, `audio` | 샌드박스에서 네트워크, 소리(마이크 포함). 기본은 켬 |
| `pipewire` | 샌드박스에서 PipeWire 직접 접속 (rustasio 등). 제한이 없어 PipeWire에 있는 카메라도 보인다. 기본은 끔 |
| `share` | 샌드박스에서 보일 디렉터리 (`--share <디렉터리>[:ro]`, `--unshare <디렉터리>`) |
| `env` | 추가 환경 변수 |
| `path` | prefix 경로 |

지정하지 않으면 변형의 기본값(`mkWine`의 `defaults`)이다.

### prefix 생성과 갱신

- prefix가 없으면 템플릿에서 reflink로 복사해서 거의 즉시 만든다. 템플릿이 없으면 한 번 만든다 (약 20초).
- Wine이 바뀌면 `wineboot -u`로 prefix를 갱신한다. Nix store는 mtime이 항상 1이라 Wine이 스스로 못 한다.
- 변형의 레지스트리(`prefix.reg`)를 먼저, wiku 토글(`wiku.reg`)을 그다음에 적용한다. 토글이 이긴다.
- 안전장치: wiku가 만든 prefix(`.wiku-prefix` 표시)만 지운다.

### 샌드박스

Wine은 보안 경계가 아니라서, 기본 상태의 Windows 프로그램은 내 계정으로 읽고 쓸 수 있는 모든 것에 닿는다.

```bash
wiku set game --sandbox on --wayland on --net off --share ~/Games/installers:ro
```

| | 샌드박스 안에서 |
|---|---|
| 파일 | prefix, `--share` 디렉터리, `/nix/store`와 최소한의 시스템 파일만. 홈은 비어 있다. **`/nix/store` 전체가 읽기 전용으로 보인다** (home-manager 결과물 등 내 설정으로 만든 파일 포함. store에 비밀을 두지 말 것) |
| `/sys` | 읽기 전용. DMI(제품명·제조사)와 호스트 네트워크 장치(MAC 주소)는 가린다 |
| 화면 | Wayland만 (security-context: 화면 캡처·가상 키보드 등은 컴포지터가 막는다). X11 없음 |
| 네트워크 | 별도 네임스페이스 + `pasta`. 호스트의 localhost 서비스는 안 보인다. **LAN과 인터넷은 열려 있다** (`--net off`로 끔) |
| 소리 | 샌드박스마다 따로 띄우는 pipewire-pulse로만 (모듈 로드 금지, 다른 앱의 스트림·기본 장치는 못 바꾼다). **마이크와 다른 앱이 내는 소리를 녹음할 수 있고, 소리를 내는 다른 앱 이름과 재생 중인 제목이 보인다** (`--audio off`로 끔). 호스트가 PipeWire가 아니면 소리 없음 |
| PipeWire | 기본은 없음. `--pipewire on`이면 직접 접속 (rustasio 등). 위의 제한이 없다: **오디오 연결과 다른 앱의 스트림을 바꿀 수 있고, PipeWire에 있는 카메라(WirePlumber가 만드는 V4L2/libcamera 노드)의 영상도 가져올 수 있다** |
| 장치 | GPU만. 게임패드·카메라는 안 됨 (단 `--pipewire on`이면 PipeWire를 거쳐 카메라가 보인다) |
| D-Bus | 없음 (알림, 트레이, 파일 선택 창 연동 없음) |
| 커널 | 호스트와 같이 쓴다. seccomp로 쓰지 않는 시스템 호출(`io_uring`, `bpf`, `perf_event_open`, `keyctl`, 마운트 등)과 유닉스·IPv4/6·netlink 말고의 소켓을 막는다 |

- rustasio: `--pipewire on --share ~/.local/share/rustasio:ro --share ~/.config/rustasio:ro`. `WINEDLLPATH`는 그대로 쓴다
  (설정 디렉터리를 안 열면 안에서는 기본 설정으로 돈다).
  `--pipewire on`이면 카메라도 열리니, 필요 없으면 WirePlumber의 카메라 감시(v4l2/libcamera)를 끄면 PipeWire에서 카메라 노드가 사라진다.
- 컴포지터가 `wp_security_context_v1`을 지원해야 한다 (niri, sway 등).
- 사용자 폴더(문서, 다운로드 등)의 홈 링크는 prefix 안의 실제 폴더로 바뀐다.
- 안의 홈은 샌드박스가 내려가면 비워진다. 캐시(셰이더 등, `XDG_CACHE_HOME`)는 prefix 안 `.wiku-cache`에 남는다.
- 앱 메뉴는 새로 만들지 않는다 (격리 전에 만든 것은 그대로 쓸 수 있다). `--env`, `--menus`는 안 된다.
- prefix마다 샌드박스 하나를 같이 쓰고, 이 prefix의 Wine(wineserver)과 이 prefix를 실행 중인 wiku가 모두 끝나면 내려간다.
  안의 프로그램이 띄운 Linux 프로세스도 이때 같이 끝난다. Wine 프로세스가 남아 있으면 샌드박스도 남는다 (`--kill`).
- 설정을 바꾸면 다음 샌드박스부터 적용된다 (실행 중이면 `--kill` 후에).
- 커널은 호스트와 같이 쓴다. 악성코드를 일부러 돌릴 때는 VM을 쓸 것.
- 믿지 못할 것을 돌린 prefix는 격리를 끄기 전에 `--reset` 먼저.

### 크래시 기록

앱을 띄우면 prefix마다 감시(`wiku-crash --watch`)가 하나 같이 돌다가 그 prefix의 Wine이 끝나면 끝난다. 어떤 프로그램인지는 가리지 않는다.
죽은 흔적을 보면 덤프·Wine 로그·journal을 `crashes/<이름>/<시각>/`에 묶는다.

| 어떻게 죽나 | 남는 것 |
|---|---|
| 처리기가 없는 프로그램의 예외 | Wine 디버거의 백트레이스. 레지스트리 `AeDebug`로 출력을 파일에 받는다 (기본값은 GUI 프로그램이면 버려진다) |
| 스스로 처리하는 프로그램 (Sentry, Crashpad, Breakpad …) | `*.dmp`, `*.mdmp`, 이름에 `crash`가 든 파일. 곧 지우는 일이 많아 생기는 순간 하드링크로 잡는다 |
| Wine의 `.so`나 wineserver가 죽음 | 리눅스 코어덤프의 스택 (systemd-coredump가 있을 때) |
| Wine에 없는 함수를 부름 | 어느 DLL의 어떤 함수인지 (Wine 로그). 프로그램이 예외를 처리하고 조용히 끝나도 잡는다 |
| 스스로 처리하고 덤프도 안 남김 | 자동으로 모으지 못한다. Wine 로그에 예외가 난 곳(`+seh`)은 있으므로 `wiku-crash save <prefix>` |

- 덤프에는 프로그램이 쓰던 메모리(대화 내용, 토큰 등)가 들어 있을 수 있다. 이 컴퓨터에만 남고, 남에게 줄 때는 조심할 것.
- 예외 기록(`+seh`)은 예외 하나에 약 40µs·2KB다. 예외를 쏟아내는 프로그램이면 prefix env에 `WINEDEBUG=-seh`.
- 로그 하나가 `WIKU_LOG_MAX`(64MB)를 넘으면 앞부분을 버린다. 같은 곳에서 죽은 기록은 최근 2개만 둔다.
- 끄기: `WIKU_CRASH=0`.

### 앱 메뉴

Wine의 winemenubuilder는 모든 prefix의 바로가기를 같은 경로에 써서 서로 덮어쓰므로 꺼 둔다.
대신 wiku로 띄운 프로그램(설치기 등)이 끝나면 prefix의 시작 메뉴 바로가기(.lnk)로 `applications/wiku/<이름>/`에 메뉴를 만든다.
이름에 `(prefix)`를 붙이고, 실행은 `env WINEPREFIX=… wiku …`.

- 설치기가 먼저 끝나고 자식 프로세스가 나중에 바로가기를 만드는 경우를 위해, 그 뒤에도 5초마다 바로가기 목록을 본다
  (그 prefix의 Wine이 모두 끝나거나 10분이 지나면 멈춤).
- 아이콘을 못 뽑은 항목이 있으면(exe를 바로가기보다 늦게 복사하는 설치기) 3번까지 다시 만든다.
- 지운 앱의 항목은 다음에 만들 때 사라진다. `wiku rm`·`--reset`은 이 디렉터리를 지운다.
- 변형에 따로 패치가 필요 없다.

## home-manager

```nix
# flake inputs: wiku.url = "github:uskdk1/wiku";  winemiku.url = "github:uskdk1/winemiku";
imports = [ inputs.wiku.homeManagerModules.default ];

programs.wiku = {
  enable = true;
  wines.miku = inputs.winemiku.packages.x86_64-linux.default;
  wines.staging = inputs.wiku.packages.x86_64-linux.staging;   # 패치 없는 nixpkgs wine-staging
  prefixes.kakao.wine = "miku";
  prefixes.test = { wine = "staging"; wayland = true; };
  defaultPrefix = "kakao";
};
```

`wiku add`로 고를 수 있는 wine은 여기 `wines`에 등록한 것뿐이다.
home-manager 없이 변형 하나·prefix 하나만 쓰려면 `nix run <변형 flake> -- app.exe` (변형 패키지가 그대로 wiku 실행기다).

## 변형 만들기 (패치셋 저장소)

wiku는 "어떻게"만 안다: 패치된 모듈만 빌드, runtime 오버레이, DXVK 빌드, prefix에 적용.
"무엇을"(패치, 레지스트리, 폰트, env)은 변형이 넘긴다.

```nix
wiku.lib.mkWine {
  inherit pkgs;
  name = "miku";
  base = pkgs.wineWow64Packages.stagingFull;      # 기본값. nixpkgs 캐시에 있는 것이면 패치된 모듈만 빌드
  patches = wiku.lib.patchesIn ./patches;         # *.patch 이름순
  dxvkPatches = wiku.lib.patchesIn ./patches/dxvk;
  dxvk = other.dxvk;                              # 또는 다른 변형의 DXVK 를 그대로 (dxvkPatches 무시)
  prefix.reg = ./prefix.reg;                      # regedit /S 로 적용 (wiku 토글이 그 다음)
  prefix.fonts = [ fontsDir otherFontsDir ];      # drive_c/windows/Fonts 에 링크 (등록은 reg 가)
  runtimeHook = "rm -f $out/share/wine/fonts/tahoma.ttf";   # runtime 을 만든 뒤 ($out = runtime)
  env = { dxvk, runtime }: { MY_VAR = "${dxvk.x64}"; };     # 실행 시 export (attrs 도 됨)
  defaults = { locale = "ko_KR.UTF-8"; wayland = true; dxvk = true; };
  # prefix 마다 켜고 끄는 기능. 켜면 on.reg, 켠 적이 있는 prefix 를 끄면 off.reg (prefix.reg 다음, wiku 토글 전)
  features.webview = { description = "가짜 WebView2 런타임"; default = false; on.reg = ./webview-on.reg; off.reg = ./webview-off.reg;
    requires = [ webviewRuntime ]; };                       # 켠 prefix 에만 필요한 패키지 (아래)
}
```

`requires`의 패키지는 기능을 켠 사람만 받는다. home.nix에서 켠 prefix가 있으면 wiku 패키지가 의존하고,
`wiku add`/`set`으로 켠 prefix는 처음 실행할 때 바이너리 캐시에서 받아 `~/.local/state/wiku/gcroots/`에 링크를 둔다 (GC 보호).
`.reg`는 모두가 받으니, 그 안에 이 패키지의 경로를 적을 때는 `builtins.unsafeDiscardStringContext`로 의존성을 뗀다.

결과는 그대로 실행할 수 있는 wiku 패키지(prefix `<name>` 하나)이고 `passthru`에 다음이 있다.

| `passthru` | 내용 |
|---|---|
| `wiku` | 변형 정보 (HM 모듈이 읽는다) |
| `wine-full` | 패치된 Wine 전체 (약 1시간, 확인용) |
| `modules` | 패치가 건드리는 모듈만 빌드한 결과. `diff --git a/` 경로에서 `dlls/<이름>`, `programs/<이름>`, `server`를 뽑는다. `<모듈>/unix/`만 고친 모듈은 `.so`만 빌드한다. 컴파일(`modules.build`)과 배치를 나눠서, 배치 규칙만 고치면 다시 컴파일하지 않는다 |
| `runtime` | 실행용 Wine: base의 심볼릭 링크 복제본 + `modules` 덮어쓰기 (컴파일 없음) |
| `dxvk` | (패치된) DXVK. `x64/`, `x32/` |
| `config`, `path` | 실행기가 쓰는 설정 JSON과 PATH (패치셋 개발 셸용) |
| `devSetup` | 패치셋 개발 환경을 만드는 스크립트 (`devSetup <저장소 루트>`): 고칠 수 있는 `runtime/`, 개발용 실행기 `.cache/wiku-dev`, `.gcroots/` |

runtime을 이렇게 만드는 이유: Wine은 `ntdll.so`의 실제 위치 기준으로 내장 DLL을 찾고 `WINEDLLPATH`로는 덮어쓸 수 없다.
그래서 실행파일과 `ntdll.so`만 복사하고, store 경로를 박은 `bin/wine` 래퍼는 `scripts/rewrap.py`로 다시 만든다.

### 패치셋 개발 셸

패치셋 저장소의 개발 셸은 prefix 준비를 wiku에 맡기고 wine은 직접 띄울 수 있다 (winemiku의 `scripts/dev.sh` 참고).

```bash
eval "$(wiku miku --env)" && "$WIKU_WINE" app.exe
```

`--env`는 prefix를 만들거나 갱신하고, `override`를 반영한 뒤, 실행 환경(`WIKU_WINE`, `WINEPREFIX`, 로캘, `DISPLAY` 제거, 변형 env)을 셸 코드로 출력한다.
앱 메뉴 갱신 같은 부가 동작은 하지 않는다.

개발 셸이 바꿔 쓰는 것:

| 환경 변수 / 설정 | 내용 |
|---|---|
| `WIKU_CONFIG` | 설정 JSON (`passthru.config`를 jq로 고쳐서 넘긴다) |
| `.wines.<이름>.runtime` | 쓰기 가능한 runtime 복제본 경로 |
| `.prefixes.<이름>.path`, `.override` | 개발 prefix 경로, `override/<경로>`를 runtime에 덮어쓸 디렉터리 |
| `WIKU_USER_CONFIG`, `WIKU_TEMPLATES` | 사용자 설정과 템플릿 위치 (개발용 것만 쓰게) |
| `WIKU_SELF` | 앱 메뉴 `Exec=`에 넣을 실행기 (기본 `wiku`) |

## CI

`.github/workflows/build.yml`은 패치셋 저장소가 부르는 재사용 워크플로다. flake 패키지를 빌드해서 cachix에 올린다.
cache.nixos.org에 이미 있는 경로(vanilla wine 등)는 올리지 않는다. PR(포크)에는 시크릿이 없으므로 빌드만 한다.

```yaml
jobs:
  build:
    uses: uskdk1/wiku/.github/workflows/build.yml@master
    with:
      cachix: winemiku
      packages: winemiku winemiku-unpatched wine-miku-modules
    secrets:
      CACHIX_AUTH_TOKEN: ${{ secrets.CACHIX_AUTH_TOKEN }}
```
