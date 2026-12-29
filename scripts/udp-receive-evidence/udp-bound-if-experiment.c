// udp-bound-if-experiment.c — XNU UDP 投递 / IP_BOUND_IF 语义对照实验（macOS；只走本机回环，隔离端口）
//
// 给 Issue #544 用：2026-12-25 真机台架上 DS 套接字发送正常、却一个应答都收不到，候选机制之一是
// 「IP_BOUND_IF 在 lo0 / 网卡之间来回改之后入站被过滤」。这个程序在与事发相同的系统构建上实测：
//   E1  通配套接字（0.0.0.0:P）能收到发往本机具体地址（经回环投递）的数据报
//   E2  第二个通配套接字不能绑定同一端口（EADDRINUSE）
//   E3  具体地址套接字（<网卡IP>:P）：不带 SO_REUSEADDR 被拒；带 SO_REUSEADDR 能绑上，并截走发往该地址的单播
//   E4  IP_BOUND_IF 不过滤入站：钉 lo0 仍收到发往网卡 IP 的包；钉网卡仍收到发往 127.0.0.1 的包
//   E5  300 轮 IP_BOUND_IF 切换（网卡 ↔ 0 ↔ lo0 ↔ 另一网卡）后 getsockopt 一致、回环零丢包
//   E6  源地址选择：钉在网卡上向 127.0.0.1 发包、钉在 lo0 上向网卡 IP 发包
//   E7  模拟器子进程模型：子进程绑 0.0.0.0:Q、从临时端口应答；子进程退出不影响 :P
//   E8  未连接 UDP 套接字向无人监听端口发包后，recvfrom 仍是 EAGAIN，不会被 ICMP 污染
//
// 结论对应 XNU 源码（bsd/netinet/in_pcb.c _inp_restricted_recv）：IP_BOUND_IF 只对蜂窝 / 昂贵 / AWDL /
// 管理接口限制收包，普通网卡与 lo0 上入站不看它。单播投递只剩两个内核丢包点：更具体的本地地址
// 套接字抢先匹配（E3），或 NECP 策略拒绝（本程序在回环上测不到，回环流量绕过 NECP）。
// 用 scripts/udp-receive-evidence/kernel-experiment.sh 编译运行；端口默认 41550 / 41110，可由参数指定。
#define _DARWIN_C_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

static uint16_t P = 41550;   /* 「DS 应答口」替身 */
static uint16_t Q = 41110;   /* 「控制口」替身 */
static char en9_ip[32] = "", en0_ip[32] = "";
static uint32_t en9_idx = 0, en0_idx = 0, lo_idx = 0;
static int failures = 0;

static void result(const char *name, int ok, const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    printf("%s %-66s ", ok ? "PASS" : "FAIL", name);
    vprintf(fmt, ap);
    printf("\n");
    va_end(ap);
    fflush(stdout);
    if (!ok) failures++;
}

static void iface_ip(const char *name, char *out, size_t n, uint32_t *idx) {
    struct ifaddrs *head = NULL;
    if (getifaddrs(&head) != 0) return;
    for (struct ifaddrs *c = head; c; c = c->ifa_next) {
        if (!c->ifa_addr || c->ifa_addr->sa_family != AF_INET) continue;
        if (strcmp(c->ifa_name, name) != 0) continue;
        struct sockaddr_in *sin = (struct sockaddr_in *)c->ifa_addr;
        if (sin->sin_addr.s_addr == 0) continue;
        inet_ntop(AF_INET, &sin->sin_addr, out, (socklen_t)n);
        *idx = if_nametoindex(name);
        break;
    }
    freeifaddrs(head);
}

static int mkudp(int reuse) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    if (reuse) (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    return fd;
}

static int bindaddr(int fd, const char *ip, uint16_t port) {
    struct sockaddr_in a; memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET; a.sin_port = htons(port);
    if (!ip || strcmp(ip, "0.0.0.0") == 0) a.sin_addr.s_addr = INADDR_ANY;
    else inet_pton(AF_INET, ip, &a.sin_addr);
    return bind(fd, (struct sockaddr *)&a, sizeof(a));
}

static int set_bound_if(int fd, uint32_t idx) {
    return setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, sizeof(idx));
}
static uint32_t get_bound_if(int fd) {
    uint32_t v = 0; socklen_t l = sizeof(v);
    if (getsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &v, &l) != 0) return 0xFFFFFFFFu;
    return v;
}

/* 发送方：bound_if 非 0 时先 IP_BOUND_IF；返回 sendto 字节数，失败返回 -errno */
static int send_to(uint32_t bound_if, const char *dst_ip, uint16_t dport, const char *payload) {
    int s = mkudp(0);
    if (s < 0) return -errno;
    if (bound_if && set_bound_if(s, bound_if) != 0) { int e = errno; close(s); return -e; }
    struct sockaddr_in a; memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET; a.sin_port = htons(dport);
    inet_pton(AF_INET, dst_ip, &a.sin_addr);
    int r = sendto(s, payload, strlen(payload), 0, (struct sockaddr *)&a, sizeof(a));
    int e = errno;
    close(s);
    return r < 0 ? -e : r;
}

/* 等待可读后 recvfrom；返回字节数（0 = 超时没收到，-errno = 出错）；记录来源 IP 与 errno */
static int recv_one(int fd, char *from_ip, int timeout_ms, int *err_out) {
    char buf[128]; struct sockaddr_in src;
    fd_set rf; struct timeval tv;
    FD_ZERO(&rf); FD_SET(fd, &rf);
    tv.tv_sec = timeout_ms / 1000; tv.tv_usec = (timeout_ms % 1000) * 1000;
    if (err_out) *err_out = 0;
    int r = select(fd + 1, &rf, NULL, NULL, &tv);
    if (r <= 0) return 0;
    socklen_t l = sizeof(src);
    ssize_t k = recvfrom(fd, buf, sizeof(buf), 0, (struct sockaddr *)&src, &l);
    if (k < 0) { if (err_out) *err_out = errno; return -errno; }
    if (from_ip) inet_ntop(AF_INET, &src.sin_addr, from_ip, INET_ADDRSTRLEN);
    return (int)k;
}
static void drain(int fd) { while (recv_one(fd, NULL, 5, NULL) > 0) {} }

/* 子进程：模拟器替身——绑 0.0.0.0:Q，收到即从临时端口回发到来源地址 */
static pid_t spawn_sim(int *ready_fd) {
    int pfd[2];
    if (pipe(pfd) != 0) return -1;
    pid_t pid = fork();
    if (pid != 0) { close(pfd[1]); *ready_fd = pfd[0]; return pid; }
    close(pfd[0]);
    int rx = mkudp(1), tx = mkudp(0);
    if (rx < 0 || tx < 0 || bindaddr(rx, "0.0.0.0", Q) != 0) { (void)!write(pfd[1], "E", 1); _exit(3); }
    (void)!write(pfd[1], "R", 1);
    close(pfd[1]);
    char buf[1024];
    for (;;) {
        struct sockaddr_in src; socklen_t l = sizeof(src);
        ssize_t n = recvfrom(rx, buf, sizeof(buf), 0, (struct sockaddr *)&src, &l);
        if (n <= 0) continue;
        (void)sendto(tx, "reply", 5, 0, (struct sockaddr *)&src, l);
    }
}

int main(int argc, char **argv) {
    if (argc >= 3) { P = (uint16_t)atoi(argv[1]); Q = (uint16_t)atoi(argv[2]); }
    signal(SIGPIPE, SIG_IGN);
    iface_ip("en9", en9_ip, sizeof(en9_ip), &en9_idx);
    iface_ip("en0", en0_ip, sizeof(en0_ip), &en0_idx);
    lo_idx = if_nametoindex("lo0");
    printf("env: en9=%s(idx %u) en0=%s(idx %u) lo0(idx %u)  P=%u Q=%u\n",
           en9_ip, en9_idx, en0_ip, en0_idx, lo_idx, P, Q);
    if (!en9_ip[0]) { printf("en9 has no IPv4 address; abort\n"); return 2; }

    /* E1/E2/E3：绑定与单播分发 */
    int w = mkudp(1);
    if (bindaddr(w, "0.0.0.0", P) != 0) { result("E1 wildcard bind 0.0.0.0:P", 0, "errno %d", errno); return 2; }
    result("E1 wildcard bind 0.0.0.0:P (SO_REUSEADDR)", 1, "fd %d", w);
    send_to(0, "127.0.0.1", P, "e1a"); int a = recv_one(w, NULL, 300, NULL);
    send_to(0, en9_ip, P, "e1b");      int b = recv_one(w, NULL, 300, NULL);
    send_to(0, en0_ip, P, "e1c");      int c = recv_one(w, NULL, 300, NULL);
    result("E1 wildcard receives unicast to 127.0.0.1 / en9-ip / en0-ip (loopback delivery)",
           a > 0 && b > 0 && c > 0, "127=%d en9=%d en0=%d", a, b, c);

    int w2 = mkudp(1); int r2 = bindaddr(w2, "0.0.0.0", P); int e2 = errno; close(w2);
    result("E2 second wildcard bind (both SO_REUSEADDR) -> EADDRINUSE", r2 != 0 && e2 == EADDRINUSE, "rc=%d errno=%d", r2, e2);
    int w3 = mkudp(0); int r3 = bindaddr(w3, "0.0.0.0", P); int e3 = errno; close(w3);
    result("E2b second wildcard bind (no SO_REUSEADDR) -> EADDRINUSE", r3 != 0 && e3 == EADDRINUSE, "rc=%d errno=%d", r3, e3);

    int x0 = mkudp(0); int r0 = bindaddr(x0, en9_ip, P); int e0 = errno; close(x0);
    result("E3 specific bind <en9-ip>:P (no SO_REUSEADDR) while wildcard holds :P -> EADDRINUSE",
           r0 != 0 && e0 == EADDRINUSE, "rc=%d errno=%d", r0, e0);
    int x = mkudp(1); int rx = bindaddr(x, en9_ip, P); int ex = errno;
    result("E3s specific bind <en9-ip>:P WITH SO_REUSEADDR while wildcard holds :P -> allowed", rx == 0, "rc=%d errno=%d", rx, ex);
    if (rx == 0) {
        drain(w); drain(x);
        send_to(0, en9_ip, P, "e3");
        int gw = recv_one(w, NULL, 300, NULL), gx = 0;
        if (gw == 0) gx = recv_one(x, NULL, 300, NULL);
        result("E3a unicast to <en9-ip>:P is delivered to the specific socket only", gx > 0 && gw == 0, "wildcard=%d specific=%d", gw, gx);
        send_to(0, "127.0.0.1", P, "e3b");
        int gw2 = recv_one(w, NULL, 300, NULL);
        result("E3b unicast to 127.0.0.1:P still delivered to wildcard while specific exists", gw2 > 0, "wildcard=%d", gw2);
        close(x); usleep(50000);
        send_to(0, en9_ip, P, "e3c");
        int gw3 = recv_one(w, NULL, 300, NULL);
        result("E3c after specific socket closed, wildcard receives <en9-ip>:P again", gw3 > 0, "wildcard=%d", gw3);
    } else close(x);

    /* E4：IP_BOUND_IF 是否过滤入站 */
    drain(w);
    int rc = set_bound_if(w, lo_idx);
    send_to(0, en9_ip, P, "e4a"); int a4 = recv_one(w, NULL, 300, NULL);
    send_to(0, "127.0.0.1", P, "e4a2"); int a4b = recv_one(w, NULL, 300, NULL);
    result("E4a IP_BOUND_IF=lo0: still receives datagrams addressed to en9-ip and 127.0.0.1",
           rc == 0 && a4 > 0 && a4b > 0, "rc=%d to_en9=%d to_127=%d", rc, a4, a4b);
    rc = set_bound_if(w, en9_idx);
    send_to(0, "127.0.0.1", P, "e4b"); int b4 = recv_one(w, NULL, 300, NULL);
    send_to(0, en9_ip, P, "e4b2"); int b4b = recv_one(w, NULL, 300, NULL);
    send_to(0, en0_ip, P, "e4b3"); int b4c = recv_one(w, NULL, 300, NULL);
    result("E4b IP_BOUND_IF=en9: still receives datagrams addressed to 127.0.0.1 / en9-ip / en0-ip",
           rc == 0 && b4 > 0 && b4b > 0 && b4c > 0, "rc=%d to_127=%d to_en9=%d to_en0=%d", rc, b4, b4b, b4c);
    uint32_t g = get_bound_if(w);
    result("E4c getsockopt(IP_BOUND_IF) echoes last set value", g == en9_idx, "get=%u expected=%u", g, en9_idx);

    /* E5：多轮切换 */
    int mismatches = 0, lost = 0, sendfail = 0, rounds = 300;
    uint32_t seq[] = { 0, 0, 0, 0 }; seq[0] = en9_idx; seq[2] = lo_idx; seq[3] = en0_idx; /* [en9, 0, lo0, en0] */
    for (int i = 0; i < rounds; i++) {
        for (int s = 0; s < 4; s++) {
            uint32_t want = seq[s];
            if (set_bound_if(w, want) != 0) mismatches++;
            if (get_bound_if(w) != want) mismatches++;
            int r127 = send_to(0, "127.0.0.1", P, "x");
            int ren9 = send_to(0, en9_ip, P, "x");
            if (r127 < 0 || ren9 < 0) sendfail++;
            int got = recv_one(w, NULL, 200, NULL) + recv_one(w, NULL, 200, NULL);
            if (got < 2) lost++;
            drain(w);
        }
    }
    result("E5 300 rounds of IP_BOUND_IF cycling en9/0/lo0/en0: state consistent, nothing lost on loopback",
           mismatches == 0 && lost == 0 && sendfail == 0, "mismatch=%d lost=%d sendfail=%d", mismatches, lost, sendfail);
    (void)set_bound_if(w, 0);

    /* E6：源地址选择 */
    {
        int r = mkudp(1);
        bindaddr(r, "127.0.0.1", Q);
        set_bound_if(w, en9_idx);
        int s1 = send_to(en9_idx, "127.0.0.1", Q, "src?");
        char from[64] = "?"; recv_one(r, from, 300, NULL);
        result("E6a sender IP_BOUND_IF=en9 -> 127.0.0.1: delivered, source address observed",
               s1 > 0 && strcmp(from, "127.0.0.1") == 0, "sendto=%d src=%s", s1, from);
        close(r);
        r = mkudp(1); bindaddr(r, en9_ip, Q);
        int s2 = send_to(lo_idx, en9_ip, Q, "src?");
        char from2[64] = "?"; recv_one(r, from2, 300, NULL);
        result("E6b sender IP_BOUND_IF=lo0 -> en9-ip:Q: sendto result and source address",
               s2 > 0, "sendto=%d src=%s", s2, from2);
        close(r);
    }
    drain(w);

    /* E7：模拟器子进程模型 */
    {
        int ready_fd = -1; char rb = 0;
        pid_t sim = spawn_sim(&ready_fd);
        if (ready_fd >= 0) { (void)!read(ready_fd, &rb, 1); close(ready_fd); }
        result("E7.0 sim child reported bound (0.0.0.0:Q)", sim > 0 && rb == 'R', "pid=%d ready=%c", (int)sim, rb ? rb : '?');
        set_bound_if(w, lo_idx);
        struct sockaddr_in qa; memset(&qa, 0, sizeof(qa)); qa.sin_family = AF_INET; qa.sin_port = htons(Q);
        inet_pton(AF_INET, "127.0.0.1", &qa.sin_addr);
        int sent = (int)sendto(w, "ctl", 3, 0, (struct sockaddr *)&qa, sizeof(qa));
        char from[64] = "?"; int n = recv_one(w, from, 500, NULL);
        result("E7a sim (child, 0.0.0.0:Q) replies to wildcard:P itself on loopback while socket bound to lo0",
               sent > 0 && n > 0 && strcmp(from, "127.0.0.1") == 0, "sent=%d reply=%d from=%s", sent, n, from);
        int st = 0; kill(sim, SIGTERM); waitpid(sim, &st, 0);
        send_to(0, "127.0.0.1", Q, "ctl");
        int n2 = recv_one(w, NULL, 400, NULL);
        result("E7b after sim exits: no reply arrives (expected), socket unaffected", n2 == 0, "reply=%d", n2);
        send_to(0, "127.0.0.1", P, "self");
        int n3 = recv_one(w, NULL, 300, NULL);
        result("E7c wildcard:P still receives after sim exit", n3 > 0, "recv=%d", n3);
    }

    /* E8：向无人监听端口发包后的 recvfrom 错误形态 */
    {
        int dead = Q + 1;
        set_bound_if(w, 0);
        int s = send_to(0, "127.0.0.1", dead, "probe");
        usleep(50000);
        int err = 0; int n = recv_one(w, NULL, 50, &err);
        send_to(0, "127.0.0.1", P, "after");
        int n2 = recv_one(w, NULL, 300, &err);
        result("E8 unconnected UDP: ICMP port-unreachable does not poison recvfrom (still receives next datagram)",
               s > 0 && n2 > 0, "sendto=%d first_recv=%d second_recv=%d errno=%d", s, n, n2, err);
    }

    close(w);
    printf("SUMMARY failures=%d\n", failures);
    return failures ? 1 : 0;
}
