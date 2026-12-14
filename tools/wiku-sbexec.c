// wiku-sbexec 명령 [인자...]: no_new_privs 를 켜고 seccomp 필터를 건 뒤 명령을 실행한다.
// 샌드박스에 들어가는 실행은 모두 nsenter 로 밖에서 들어오므로 bwrap 이 건 필터를 물려받지 않는다:
// 들어갈 때마다 이것으로 건다 (bin/sandbox.sh 의 sb_enter).
// 막는 것: Wine·그래픽·소리에 쓰지 않으면서 커널 공격에 자주 쓰이는 시스템 호출 (flatpak 의 목록을 참고).
// 64비트 Linux 프로세스가 기본이고, 32비트 Linux 쪽이 있는 Wine 변형을 위해 x86 도 같은 목록으로 막는다.
#include <errno.h>
#include <seccomp.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <unistd.h>

#ifndef AF_NETLINK
#define AF_NETLINK 16
#endif

static const struct { const char *name; int err; } blocked[] = {
    // 커널 공격면
    { "io_uring_setup", ENOSYS }, { "io_uring_enter", ENOSYS }, { "io_uring_register", ENOSYS },
    { "bpf", EPERM }, { "perf_event_open", EPERM },
    { "add_key", EPERM }, { "keyctl", EPERM }, { "request_key", EPERM },
    // 네임스페이스·마운트 (권한이 없어 어차피 실패하지만 커널 코드에 닿지 않게)
    { "unshare", EPERM }, { "setns", EPERM },
    { "mount", EPERM }, { "umount", EPERM }, { "umount2", EPERM }, { "pivot_root", EPERM }, { "chroot", EPERM },
    { "open_tree", EPERM }, { "move_mount", EPERM }, { "fsopen", EPERM }, { "fsconfig", EPERM },
    { "fsmount", EPERM }, { "fspick", EPERM }, { "mount_setattr", EPERM },
    // 시스템 관리
    { "kexec_load", EPERM }, { "kexec_file_load", EPERM },
    { "init_module", EPERM }, { "finit_module", EPERM }, { "delete_module", EPERM },
    { "syslog", EPERM }, { "acct", EPERM }, { "quotactl", EPERM }, { "swapon", EPERM }, { "swapoff", EPERM },
    { "reboot", EPERM }, { "uselib", EPERM }, { "vhangup", EPERM },
};

// 아키텍처 하나의 필터. 이 아키텍처에 없는 시스템 호출은 건너뛴다
static int add_rules(scmp_filter_ctx ctx, int native)
{
    for (size_t i = 0; i < sizeof(blocked) / sizeof(*blocked); i++) {
        int nr = seccomp_syscall_resolve_name(blocked[i].name);
        if (nr == __NR_SCMP_ERROR) continue;
        int r = seccomp_rule_add(ctx, SCMP_ACT_ERRNO(blocked[i].err), nr, 0);
        if (r && r != -EDOM) return r; // -EDOM: 이 아키텍처에는 없음
    }
    // 터미널에 입력 넣기 (ioctl 번호는 int: 위 32비트만 본다)
    unsigned long tty_cmds[] = { TIOCSTI, TIOCLINUX };
    for (size_t i = 0; i < 2; i++) {
        int r = seccomp_rule_add(ctx, SCMP_ACT_ERRNO(EPERM), SCMP_SYS(ioctl), 1,
                                 SCMP_A1(SCMP_CMP_MASKED_EQ, 0xffffffffUL, tty_cmds[i]));
        if (r) return r;
    }
    if (!native) return 0; // x86 의 socketcall 은 인자를 메모리로 받아서 걸러낼 수 없다
    // 소켓: 유닉스, IPv4/6, netlink (Wine 의 네트워크 정보) 말고는 없는 것처럼
    for (int f = 0; f < 64; f++) {
        if (f == AF_UNIX || f == AF_INET || f == AF_INET6 || f == AF_NETLINK) continue;
        int r = seccomp_rule_add(ctx, SCMP_ACT_ERRNO(EAFNOSUPPORT), SCMP_SYS(socket), 1, SCMP_A0(SCMP_CMP_EQ, f));
        if (r) return r;
    }
    // 64 이상 (위 32비트를 채워 넘기는 것 포함)
    return seccomp_rule_add(ctx, SCMP_ACT_ERRNO(EAFNOSUPPORT), SCMP_SYS(socket), 1, SCMP_A0(SCMP_CMP_GE, 64));
}

int main(int argc, char **argv)
{
    if (argc < 2) { fprintf(stderr, "사용법: wiku-sbexec 명령 [인자...]\n"); return 2; }
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0)) { perror("wiku-sbexec: no_new_privs"); return 1; }

    scmp_filter_ctx ctx = seccomp_init(SCMP_ACT_ALLOW), ctx32 = seccomp_init(SCMP_ACT_ALLOW);
    int r = !ctx || !ctx32 ? -ENOMEM : 0;
    if (!r) r = add_rules(ctx, 1);
    if (!r && seccomp_arch_native() == SCMP_ARCH_X86_64) {
        if (!(r = seccomp_arch_remove(ctx32, SCMP_ARCH_NATIVE)) && !(r = seccomp_arch_add(ctx32, SCMP_ARCH_X86))
            && !(r = add_rules(ctx32, 0)))
            r = seccomp_merge(ctx, ctx32), ctx32 = NULL; // merge 가 ctx32 를 가져간다
    }
    if (!r) r = seccomp_load(ctx);
    if (r) { fprintf(stderr, "wiku-sbexec: seccomp 필터를 걸 수 없음: %s\n", strerror(-r)); return 1; }
    seccomp_release(ctx);
    if (ctx32) seccomp_release(ctx32);

    execvp(argv[1], argv + 1);
    fprintf(stderr, "wiku-sbexec: %s: %s\n", argv[1], strerror(errno));
    return 127;
}
