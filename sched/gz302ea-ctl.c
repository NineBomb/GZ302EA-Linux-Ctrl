/*
 * gz302ea-ctl — gz302ea-sched 标准接口瘦客户端
 *
 * 把命令行映射为 JSON-lines 请求发往 Unix socket，读回响应并美化打印。
 * 退出码：0 = ok:true；1 = ok:false（业务错误）；2 = 连接/用法错误。
 *
 * 用法:
 *   gz302ea-ctl [--socket PATH] [--dry-run] COMMAND [ARGS...]
 *
 * 命令:
 *   status | telemetry                     只读遥测
 *   profile <performance|balanced|quiet>   整套切档（带载拒绝）
 *   set gpu-co <v>                         GPU CO [-26,0]（带载拒绝）
 *   set cpu-co <v>                         CPU CO [-60,0]（带载拒绝）
 *   set tctl <v>                           温度墙 [80,100]
 *   set ppt <spl> <fppt> <sppt>            功率墙 [5,150]W
 *   set apu-ppt <w>                        APU slow [5,150]W
 *   set platform-profile <p>              quiet|balanced|performance（带载拒绝）
 *   set governor <g> [epp]                cpufreq 调度器
 *   set fan-curve <cpu_t> <cpu_p> <gpu_t> <gpu_p>   8 点曲线（空格分隔字符串）
 *   fan full | restore                    全速 / 恢复出厂曲线
 *   apply | reset                         整套应用 / 安全默认（带载拒绝）
 *   help                                  命令列表
 *   raw '<json>'                          原样发送 JSON 请求
 *
 * 构建：gcc -O2 -std=c11 -Wall -Wextra [-static] -o gz302ea-ctl gz302ea-ctl.c
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/un.h>

#define MAXRESP (320 * 1024)
#define DEFAULT_SOCKET "/run/gz302ea-sched/sock"

/* ---------------- JSON 字符串转义 ---------------- */
static void json_escape(const char *s, char *out, size_t n)
{
    size_t o = 0;
    for (const unsigned char *p = (const unsigned char *)s; *p && o + 8 < n; p++) {
        unsigned char c = *p;
        if (c == '"' || c == '\\') { out[o++] = '\\'; out[o++] = (char)c; }
        else if (c == '\n') { out[o++] = '\\'; out[o++] = 'n'; }
        else if (c == '\r') { out[o++] = '\\'; out[o++] = 'r'; }
        else if (c == '\t') { out[o++] = '\\'; out[o++] = 't'; }
        else if (c < 0x20) o += (size_t)snprintf(out + o, n - o, "\\u%04X", (unsigned)c);
        else out[o++] = (char)c;
    }
    out[o] = '\0';
}

/* ---------------- 美化打印 ---------------- */
static void print_indent(int d) { int i; for (i = 0; i < d; i++) putchar(' '); }

static void pretty_print(const char *s)
{
    int depth = 0, in_str = 0;
    const char *p = s;
    while (*p) {
        char c = *p;
        if (in_str) {
            if (c == '\\' && p[1]) { putchar(c); putchar(*++p); p++; continue; }
            if (c == '"') in_str = 0;
            putchar(c); p++; continue;
        }
        if (c == '"') { in_str = 1; putchar(c); p++; continue; }
        if (c == '{' || c == '[') {
            const char *q = p + 1;
            while (*q == ' ' || *q == '\n' || *q == '\t' || *q == '\r') q++;
            char closer = (c == '{') ? '}' : ']';
            if (*q == closer) { putchar(c); putchar(*q); p = q + 1; continue; }
            putchar(c); depth++; putchar('\n'); print_indent(depth);
            p++; continue;
        }
        if (c == '}' || c == ']') {
            if (depth > 0) depth--;
            putchar('\n'); print_indent(depth);
            putchar(c); p++; continue;
        }
        if (c == ':') { putchar(':'); putchar(' '); p++; continue; }
        if (c == ',') { putchar(','); putchar('\n'); print_indent(depth); p++; continue; }
        if (c == ' ' || c == '\n' || c == '\t' || c == '\r') { p++; continue; }
        putchar(c); p++;
    }
    if (depth > 0) putchar('\n');
}

/* ---------------- 用法 ---------------- */
static void usage(void)
{
    fprintf(stderr,
"用法: gz302ea-ctl [--socket PATH] [--dry-run] COMMAND [ARGS...]\n"
"\n"
"命令:\n"
"  status | telemetry                     只读遥测\n"
"  profile <performance|balanced|quiet>   整套切档（带载拒绝）\n"
"  set gpu-co <v>                         GPU CO [-26,0]（带载拒绝，SMU 读回）\n"
"  set cpu-co <v>                         CPU CO [-60,0]（带载拒绝，无 SMU 读回）\n"
"  set tctl <v>                           温度墙 [80,100]（PM table 读回）\n"
"  set ppt <spl> <fppt> <sppt>            功率墙 [5,150]W（PM table 读回）\n"
"  set apu-ppt <w>                        APU slow [5,150]W\n"
"  set platform-profile <p>              quiet|balanced|performance（带载拒绝）\n"
"  set governor <g> [epp]                cpufreq 调度器\n"
"  set fan-curve <cpu_t> <cpu_p> <gpu_t> <gpu_p>  8 点曲线（空格分隔字符串）\n"
"  fan full | restore                    全速 / 恢复出厂曲线\n"
"  apply | reset                         整套应用 / 安全默认（带载拒绝）\n"
"  help                                  命令列表\n"
"  raw '<json>'                          原样发送 JSON 请求\n"
"\n"
"--dry-run  透传给后端（写操作只演练不落地）\n"
"退出码: 0=成功 1=业务错误 2=连接/用法错误\n");
}

/* 整数参数校验 */
static int parse_int(const char *s, long *out)
{
    char *end;
    long v = strtol(s, &end, 10);
    if (end == s || *end) return 0;
    *out = v;
    return 1;
}

int main(int argc, char **argv)
{
    const char *sock = DEFAULT_SOCKET;
    int dry = 0;
    int i, first = -1;

    for (i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--socket") && i + 1 < argc) { sock = argv[++i]; }
        else if (!strcmp(argv[i], "--dry-run")) { dry = 1; }
        else if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) { usage(); return 0; }
        else break;
    }
    if (i >= argc) { usage(); return 2; }
    first = i;

    const char *cmd = argv[first];
    char req[MAXRESP];
    char esc[512];
    long v;
    int nargs = argc - first - 1;

    req[0] = '\0';

    if (!strcmp(cmd, "status") || !strcmp(cmd, "telemetry")) {
        if (nargs != 0) { fprintf(stderr, "%s 不接受参数\n", cmd); return 2; }
        snprintf(req, sizeof req, "{\"cmd\":\"%s\"}", cmd);
    } else if (!strcmp(cmd, "profile")) {
        if (nargs != 1) { fprintf(stderr, "用法: profile <performance|balanced|quiet>\n"); return 2; }
        json_escape(argv[first + 1], esc, sizeof esc);
        snprintf(req, sizeof req, "{\"cmd\":\"profile\",\"tier\":\"%s\"%s}", esc, dry ? ",\"dry\":true" : "");
    } else if (!strcmp(cmd, "set")) {
        if (nargs < 1) { fprintf(stderr, "用法: set <what> <value...>\n"); return 2; }
        const char *what = argv[first + 1];
        if (!strcmp(what, "gpu-co") || !strcmp(what, "cpu-co") || !strcmp(what, "tctl") || !strcmp(what, "apu-ppt")) {
            if (nargs != 2) { fprintf(stderr, "用法: set %s <value>\n", what); return 2; }
            if (!parse_int(argv[first + 2], &v)) { fprintf(stderr, "set %s: %s 不是整数\n", what, argv[first + 2]); return 2; }
            json_escape(what, esc, sizeof esc);
            snprintf(req, sizeof req, "{\"cmd\":\"set\",\"what\":\"%s\",\"value\":%ld%s}", esc, v, dry ? ",\"dry\":true" : "");
        } else if (!strcmp(what, "ppt")) {
            long a, b, c;
            if (nargs != 4 || !parse_int(argv[first + 2], &a) || !parse_int(argv[first + 3], &b) || !parse_int(argv[first + 4], &c)) {
                fprintf(stderr, "用法: set ppt <spl> <fppt> <sppt>（三个整数）\n"); return 2;
            }
            snprintf(req, sizeof req, "{\"cmd\":\"set\",\"what\":\"ppt\",\"spl\":%ld,\"fppt\":%ld,\"sppt\":%ld%s}", a, b, c, dry ? ",\"dry\":true" : "");
        } else if (!strcmp(what, "platform-profile")) {
            if (nargs != 2) { fprintf(stderr, "用法: set platform-profile <quiet|balanced|performance>\n"); return 2; }
            json_escape(argv[first + 2], esc, sizeof esc);
            snprintf(req, sizeof req, "{\"cmd\":\"set\",\"what\":\"platform-profile\",\"value\":\"%s\"%s}", esc, dry ? ",\"dry\":true" : "");
        } else if (!strcmp(what, "governor")) {
            if (nargs != 2 && nargs != 3) { fprintf(stderr, "用法: set governor <governor> [epp]\n"); return 2; }
            json_escape(argv[first + 2], esc, sizeof esc);
            if (nargs == 3) {
                char esc2[512];
                json_escape(argv[first + 3], esc2, sizeof esc2);
                snprintf(req, sizeof req, "{\"cmd\":\"set\",\"what\":\"governor\",\"value\":\"%s\",\"epp\":\"%s\"%s}", esc, esc2, dry ? ",\"dry\":true" : "");
            } else {
                snprintf(req, sizeof req, "{\"cmd\":\"set\",\"what\":\"governor\",\"value\":\"%s\"%s}", esc, dry ? ",\"dry\":true" : "");
            }
        } else if (!strcmp(what, "fan-curve")) {
            if (nargs != 5) { fprintf(stderr, "用法: set fan-curve <cpu_t> <cpu_p> <gpu_t> <gpu_p>\n"); return 2; }
            char e1[256], e2[256], e3[256], e4[256];
            json_escape(argv[first + 2], e1, sizeof e1);
            json_escape(argv[first + 3], e2, sizeof e2);
            json_escape(argv[first + 4], e3, sizeof e3);
            json_escape(argv[first + 5], e4, sizeof e4);
            snprintf(req, sizeof req,
                     "{\"cmd\":\"set\",\"what\":\"fan-curve\",\"cpu-t\":\"%s\",\"cpu-p\":\"%s\",\"gpu-t\":\"%s\",\"gpu-p\":\"%s\"%s}",
                     e1, e2, e3, e4, dry ? ",\"dry\":true" : "");
        } else {
            fprintf(stderr, "未知 set 项: %s（gpu-co|cpu-co|tctl|ppt|apu-ppt|platform-profile|governor|fan-curve）\n", what);
            return 2;
        }
    } else if (!strcmp(cmd, "fan")) {
        if (nargs != 1) { fprintf(stderr, "用法: fan <full|restore>\n"); return 2; }
        json_escape(argv[first + 1], esc, sizeof esc);
        snprintf(req, sizeof req, "{\"cmd\":\"fan\",\"action\":\"%s\"%s}", esc, dry ? ",\"dry\":true" : "");
    } else if (!strcmp(cmd, "apply") || !strcmp(cmd, "reset") || !strcmp(cmd, "help")) {
        if (nargs != 0) { fprintf(stderr, "%s 不接受参数\n", cmd); return 2; }
        snprintf(req, sizeof req, "{\"cmd\":\"%s\"%s}", cmd,
                 (dry && strcmp(cmd, "help")) ? ",\"dry\":true" : "");
    } else if (!strcmp(cmd, "raw")) {
        if (nargs != 1) { fprintf(stderr, "用法: raw '<json>'\n"); return 2; }
        snprintf(req, sizeof req, "%s", argv[first + 1]);
    } else {
        fprintf(stderr, "未知命令: %s（gz302ea-ctl --help 查看用法）\n", cmd);
        return 2;
    }

    /* 发送 */
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) { perror("socket"); return 2; }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path, sizeof addr.sun_path, "%s", sock);
    if (connect(fd, (struct sockaddr *)&addr, sizeof addr) < 0) {
        fprintf(stderr, "无法连接 %s（gz302ea-sched 在跑吗？systemctl status gz302ea-sched）\n", sock);
        close(fd);
        return 2;
    }
    size_t len = strlen(req), off = 0;
    while (off < len) {
        ssize_t w = write(fd, req + off, len - off);
        if (w <= 0) { perror("write"); close(fd); return 2; }
        off += (size_t)w;
    }
    /* 发送换行终结符 */
    ssize_t w = write(fd, "\n", 1);
    (void)w;

    /* 读响应（单行） */
    char *resp = malloc(MAXRESP);
    if (!resp) { close(fd); return 2; }
    size_t rlen = 0;
    ssize_t n;
    while (rlen < MAXRESP - 1 && (n = read(fd, resp + rlen, MAXRESP - 1 - rlen)) > 0) {
        rlen += (size_t)n;
        if (memchr(resp, '\n', rlen)) break;
    }
    close(fd);
    resp[rlen] = '\0';
    if (rlen == 0) {
        fprintf(stderr, "后端无响应\n");
        free(resp);
        return 2;
    }

    pretty_print(resp);
    putchar('\n');
    int ok = strstr(resp, "\"ok\":true") != NULL;
    free(resp);
    return ok ? 0 : 1;
}