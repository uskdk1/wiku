# wine 목록 + prefix 목록 -> wiku 명령.
#
#   wines.<이름>    = 변형 (mkWine 결과 패키지 또는 그 passthru.wiku)
#   prefixes.<이름> = {           # 선언한 prefix (home.nix). wiku add 로 만든 것은 ~/.config/wiku 에
#     wine     = "<wines 의 이름>";
#     locale / wayland / dxvk / fileAssoc = 변형 defaults 덮어쓰기 (null 이면 기본값);
#     features = { <기능> = true/false/null; } (변형이 정의한 기능, null·없음이면 그 기능의 기본값);
#     env      = 추가 환경 변수;
#     path     = prefix 경로 (기본: ~/.local/share/wiku/<이름>);
#     override = (개발용) 쓰기 가능한 runtime 에 반영할 빌드 결과 디렉터리;
#   };
#   default  = 기본 prefix 이름 (null 이면 ~/.config/wiku 의 기본값, 그것도 없으면 prefix 이름 필수)
#   launcher = 앱 바로가기(.desktop)가 부를 명령 (null 이면 이 패키지의 store 경로)
#
# 설정 JSON 은 store 에 박는다. prefix 의 토글(wayland, dxvk)을 명령으로 바꿔도 빌드가
# 필요 없게 wine 마다 토글 조합 4가지의 share 를 미리 만들어 둔다 (작은 링크 디렉터리).
# (fileAssoc 는 실행기가 앱 메뉴를 만들 때만 보므로 share 와 무관)
{ lib }:
{ pkgs
, wines
, prefixes ? { }
, default ? null
, launcher ? null
, name ? "wiku"
, passthru ? { }
}:
let
  bools = [ true false ];
  key = w: d: "${lib.boolToString w}-${lib.boolToString d}";

  wineEntry = n: pkg:
    let
      v = pkg.wiku or pkg;
      # 선언한 prefix 중에 이 기능을 켠 것이 있나
      enabled = f: feat: lib.any
        (p: p.wine == n && (
          let set = (p.features or { }).${f} or null;
          in if set == null then feat.default else set))
        (lib.attrValues prefixes);
    in {
      version = v.version;
      runtime = "${v.runtime}";
      defaults = v.defaults;
      env = v.env;
      # requires: 켠 prefix 가 선언돼 있을 때만 진짜 의존성으로 남겨 함께 받게 한다. 아니면 경로 글자만
      # 적어 두고, wiku add/set 으로 켠 prefix 를 실행할 때 bin/wiku 의 fetch_features 가 캐시에서 받는다
      features = lib.mapAttrs
        (f: feat: feat // {
          requires = map
            (r: if enabled f feat then "${r}" else builtins.unsafeDiscardStringContext "${r}")
            (feat.requires or [ ]);
        })
        (v.features or { });
      # "<wayland>-<dxvk>" -> share
      shares = lib.listToAttrs (lib.concatMap
        (w: map (d: lib.nameValuePair (key w d) "${v.share { wayland = w; dxvk = d; }}") bools)
        bools);
    };

  prefixEntry = n: p:
    assert lib.assertMsg (wines ? ${p.wine}) "wiku: prefix '${n}' 의 wine '${p.wine}' 가 wines 에 없음";
    {
      inherit (p) wine;
      locale = p.locale or null;
      wayland = p.wayland or null;
      dxvk = p.dxvk or null;
      fileAssoc = p.fileAssoc or null;
      sandbox = p.sandbox or null;
      net = p.net or null;
      audio = p.audio or null;
      pipewire = p.pipewire or null;
      share = p.share or [ ];
      features = p.features or { };
      env = p.env or { };
      path = p.path or null;
      override = p.override or null;
    };

  # 샌드박스용 Wayland security-context 소켓 (tools/wl-secctx.c)
  wlSecctx = pkgs.runCommandCC "wl-secctx"
    {
      nativeBuildInputs = [ pkgs.pkg-config pkgs.wayland-scanner ];
      buildInputs = [ pkgs.wayland ];
    } ''
    xml=${pkgs.wayland-protocols}/share/wayland-protocols/staging/security-context/security-context-v1.xml
    wayland-scanner client-header $xml security-context-v1.h
    wayland-scanner private-code $xml security-context-v1.c
    mkdir -p $out/bin
    $CC -O2 -I. -o $out/bin/wl-secctx ${../tools/wl-secctx.c} security-context-v1.c \
      $(pkg-config --cflags --libs wayland-client)
  '';

  # 샌드박스에 들어가는 실행에 no_new_privs + seccomp 를 건다 (tools/wiku-sbexec.c)
  sbExec = pkgs.runCommandCC "wiku-sbexec"
    {
      nativeBuildInputs = [ pkgs.pkg-config ];
      buildInputs = [ pkgs.libseccomp ];
    } ''
    mkdir -p $out/bin
    $CC -O2 -Wall -o $out/bin/wiku-sbexec ${../tools/wiku-sbexec.c} $(pkg-config --cflags --libs libseccomp)
  '';

  # 실행기가 쓰는 명령들
  # (desktop-file-utils, shared-mime-info: 파일 연결을 만들 때 데이터베이스 갱신)
  path = lib.makeBinPath (with pkgs; [
    coreutils findutils gnugrep gnused gawk procps util-linux diffutils jq
    desktop-file-utils shared-mime-info
    bubblewrap passt pipewire # 샌드박스 (pipewire: 샌드박스용 pipewire-pulse)
    inotify-tools breakpad # 크래시 기록 (bin/wiku-crash)
  ] ++ [ wlSecctx sbExec ]);

  config = pkgs.writeText "wiku-config.json" (builtins.toJSON {
    inherit default;
    wines = lib.mapAttrs wineEntry wines;
    prefixes = lib.mapAttrs prefixEntry prefixes;
  });
in
assert lib.assertMsg (default == null || prefixes ? ${default})
  "wiku: 기본 prefix '${toString default}' 가 prefixes 에 없음";
pkgs.runCommand name
{
  nativeBuildInputs = [ pkgs.makeWrapper ];
  meta.mainProgram = "wiku";
  # config: 설정 JSON, path: 실행기용 PATH (libexec/wiku 를 다른 설정으로 직접 부를 때)
  passthru = passthru // { inherit config path; };
} ''
  install -Dm755 ${../bin/wiku} $out/libexec/wiku
  install -m644 ${../bin/sandbox.sh} $out/libexec/sandbox.sh
  install -m755 ${../bin/wiku-crash} $out/libexec/wiku-crash
  patchShebangs $out/libexec/wiku $out/libexec/wiku-crash
  makeWrapper $out/libexec/wiku-crash $out/bin/wiku-crash --prefix PATH : ${path}
  makeWrapper $out/libexec/wiku $out/bin/wiku \
    --prefix PATH : ${path} \
    --set WIKU_CONFIG ${config} \
    --set WIKU_SELF ${if launcher == null then "$out/bin/wiku" else lib.escapeShellArg launcher}
''
