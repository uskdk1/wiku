// wl-secctx <소켓 경로> <app-id>: Wayland security-context 소켓을 만들고 끝날 때까지 기다린다.
// 이 소켓으로 붙은 클라이언트에는 컴포지터가 특권 프로토콜(화면 캡처, 가상 키보드, 클립보드 관리 등)을 숨긴다.
// 준비되면 "ready" 를 출력한다. 이 프로세스가 끝나면(close_fd 가 닫히면) 새 연결을 받지 않는다.
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <wayland-client.h>
#include "security-context-v1.h"

static struct wp_security_context_manager_v1 *manager;

static void global(void *data, struct wl_registry *reg, uint32_t name, const char *iface, uint32_t ver)
{
    if (!strcmp(iface, wp_security_context_manager_v1_interface.name))
        manager = wl_registry_bind(reg, name, &wp_security_context_manager_v1_interface, 1);
}
static void global_remove(void *data, struct wl_registry *reg, uint32_t name) {}
static const struct wl_registry_listener listener = { global, global_remove };

int main(int argc, char **argv)
{
    struct sockaddr_un addr = { .sun_family = AF_UNIX };
    int sock, pipefd[2];

    if (argc != 3 || strlen(argv[1]) >= sizeof(addr.sun_path)) return 2;
    struct wl_display *display = wl_display_connect(NULL);
    if (!display) { fprintf(stderr, "wl-secctx: Wayland 에 연결할 수 없음\n"); return 1; }
    struct wl_registry *registry = wl_display_get_registry(display);
    wl_registry_add_listener(registry, &listener, NULL);
    wl_display_roundtrip(display);
    if (!manager) { fprintf(stderr, "wl-secctx: 컴포지터가 security-context 를 지원하지 않음\n"); return 1; }

    strcpy(addr.sun_path, argv[1]);
    unlink(argv[1]);
    sock = socket(AF_UNIX, SOCK_STREAM, 0);
    if (sock < 0 || bind(sock, (struct sockaddr *)&addr, sizeof(addr)) || listen(sock, 64) || pipe(pipefd)) {
        perror("wl-secctx");
        return 1;
    }
    struct wp_security_context_v1 *ctx =
        wp_security_context_manager_v1_create_listener(manager, sock, pipefd[0]);
    wp_security_context_v1_set_sandbox_engine(ctx, "org.wiku");
    wp_security_context_v1_set_app_id(ctx, argv[2]);
    wp_security_context_v1_set_instance_id(ctx, argv[2]);
    wp_security_context_v1_commit(ctx);
    wp_security_context_v1_destroy(ctx);
    if (wl_display_roundtrip(display) < 0) { fprintf(stderr, "wl-secctx: 컴포지터가 거부함\n"); return 1; }
    close(sock);
    close(pipefd[0]);
    wl_display_disconnect(display);
    puts("ready");
    fflush(stdout);
    for (;;) pause(); // pipefd[1] 을 열어 둔 채로
}
