/*
 * gz302ea-sched — GZ302EA (ROG Flow Z13 / Ryzen AI MAX+ 395) 标准控制接口常驻后端
 *
 * V1 = 接口翻译层：把 gz302ea-ctrl.sh 的全部硬件控制能力转成标准 JSON-lines
 * 协议（Unix socket），供上层（CLI / agent / 脚本 / 未来 Web）调用。
 *
 * 设计原则（详见 docs/api.md 与仓库 README）：
 *  - 瘦后端：硬件写入全部复用 gz302ea-ctrl.sh 子命令（保留写后校验闭环）；
 *    遥测直接读 sysfs，不解析脚本输出。
 *  - 红线守卫：GPU CO [-26,0] / CPU CO [-60,0] / Tctl [80,100] / PPT [5,150]；
 *    gpu_busy_percent 超 SCHED_BUSY_THRESHOLD 时拒绝改 CO 与含 CO 的整体操作
 *    （profile / apply / reset / platform-profile）。
 *  - 配置独立：/etc/gz302ea-sched.conf（不与 /etc/gz302ea-ctrl.conf 混用，
 *    因为菜单 save_conf() 按固定键列表整文件重写，未知键会被吃掉）。
 *  - 单写者：暂不加锁；人工脚本/TUI 与 daemon last-writer-wins（README 已注明）。
 *  - 日志走 journald；遥测采样文件在 SCHED_STATE_DIR/telemetry.jsonl。
 *
 * 构建：gcc -O2 -std=c11 -Wall -Wextra [-static] -o gz302ea-sched gz302ea-sched.c
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <stdarg.h>
#include <unistd.h>
#include <errno.h>
#include <fcntl.h>
#include <time.h>
#include <signal.h>
#include <syslog.h>
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/select.h>
#include <dirent.h>

#define PROTOCOL_VERSION 1
#define MAXREQ           8192
#define SMU_DIR          "/sys/kernel/ryzen_smu_drv"
#define ASUS_WMI         "/sys/devices/platform/asus-nb-wmi"
#define PLATFORM_PROFILE "/sys/firmware/acpi/platform_profile"

/* PM table（float32）偏移，与 gz302ea-ctrl.sh 一致 */
#define PM_STAPM_LIMIT   0x000
#define PM_STAPM_VALUE   0x004
#define PM_FAST_LIMIT    0x008
#define PM_SLOW_LIMIT    0x010
#define PM_APU_SLOW      0x018
#define PM_TCTL_LIMIT    0x048
#define PM_VDDGFX        0x54C
#define PM_GFXTEMP       0x550
#define PM_GFXCLK        0x558

/* ---------------- 动态字符串缓冲 ---------------- */
struct sbuf { char *p; size_t len; size_t cap; };

static void sb_init(struct sbuf *b)
{
    b->cap = 512;
    b->p = malloc(b->cap);
    if (!b->p) { fprintf(stderr, "gz302ea-sched: out of memory\n"); exit(2); }
    b->p[0] = '\0';
    b->len = 0;
}

static void sb_addn(struct sbuf *b, const char *s, size_t n)
{
    if (b->len + n + 1 > b->cap) {
        while (b->len + n + 1 > b->cap) b->cap *= 2;
        char *np = realloc(b->p, b->cap);
        if (!np) { fprintf(stderr, "gz302ea-sched: out of memory\n"); exit(2); }
        b->p = np;
    }
    memcpy(b->p + b->len, s, n);
    b->len += n;
    b->p[b->len] = '\0';
}

static void sb_add(struct sbuf *b, const char *s) { sb_addn(b, s, strlen(s)); }

static void sb_addf(struct sbuf *b, const char *fmt, ...)
{
    char tmp[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(tmp, sizeof tmp, fmt, ap);
    va_end(ap);
    sb_addn(b, tmp, strlen(tmp));
}

static void sb_add_json_str(struct sbuf *b, const char *s)
{
    sb_add(b, "\"");
    const unsigned char *c;
    for (c = (const unsigned char *)s; *c; c++) {
        unsigned char ch = *c;
        if (ch == '"' || ch == '\\') { char t[3]; t[0]='\\'; t[1]=(char)ch; t[2]='\0'; sb_add(b, t); }
        else if (ch == '\n') sb_add(b, "\\n");
        else if (ch == '\r') sb_add(b, "\\r");
        else if (ch == '\t') sb_add(b, "\\t");
        else if (ch < 0x20)  sb_addf(b, "\\u%04X", (unsigned)ch);
        else { char t[2]; t[0]=(char)ch; t[1]='\0'; sb_add(b, t); }
    }
    sb_add(b, "\"");
}

/* ---------------- 请求 JSON 解析（平面结构） ---------------- */
static const char *jfind(const char *s, const char *key)
{
    char pat[80];
    snprintf(pat, sizeof pat, "\"%s\"", key);
    const char *p = strstr(s, pat);
    return p ? p + strlen(pat) : NULL;
}

static void jskip(const char **v)
{
    while (**v && (isspace((unsigned char)**v) || **v == ':')) (*v)++;
}

static int jget_str(const char *s, const char *key, char *out, size_t n)
{
    const char *v = jfind(s, key);
    if (!v) return 0;
    jskip(&v);
    if (*v != '"') return 0;
    v++;
    size_t i = 0;
    while (*v && *v != '"' && i + 1 < n) {
        if (*v == '\\' && v[1]) { v++; out[i++] = *v++; }
        else out[i++] = *v++;
    }
    out[i] = '\0';
    return 1;
}

static int jget_int(const char *s, const char *key, long *out)
{
    const char *v = jfind(s, key);
    if (!v) return 0;
    jskip(&v);
    char *end;
    long x = strtol(v, &end, 10);
    if (end == v) return 0;
    *out = x;
    return 1;
}

static int jget_bool(const char *s, const char *key, int *out)
{
    const char *v = jfind(s, key);
    if (!v) return 0;
    jskip(&v);
    if (!strncmp(v, "true", 4))  { *out = 1; return 1; }
    if (!strncmp(v, "false", 5)) { *out = 0; return 1; }
    return 0;
}

/* ---------------- 文件与 sysfs 读取 ---------------- */
static int read_file(const char *path, char *out, size_t n)
{
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    size_t r = fread(out, 1, n - 1, f);
    fclose(f);
    out[r] = '\0';
    char *e = out + r;
    while (e > out && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ' || e[-1] == '\t')) { e--; *e = '\0'; }
    return 1;
}

static int read_file_long(const char *path, long *out)
{
    char b[64];
    if (!read_file(path, b, sizeof b)) return 0;
    char *end;
    long v = strtol(b, &end, 10);
    if (end == b) return 0;
    *out = v;
    return 1;
}

/* KEY=VALUE 文件查值（去引号/空白）；用于 /etc/gz302ea-ctrl.conf 与 state.conf */
static int conf_lookup(const char *path, const char *key, char *out, size_t n)
{
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    char line[512];
    int found = 0;
    while (fgets(line, sizeof line, f)) {
        char *s = line;
        while (isspace((unsigned char)*s)) s++;
        if (*s == '#' || *s == '\n' || *s == '\0') continue;
        char *eq = strchr(s, '=');
        if (!eq) continue;
        *eq = '\0';
        char *k = s;
        char *e = k + strlen(k);
        while (e > k && isspace((unsigned char)e[-1])) { e--; *e = '\0'; }
        char *v = eq + 1;
        while (*v && isspace((unsigned char)*v)) v++;
        e = v + strlen(v);
        while (e > v && isspace((unsigned char)e[-1])) { e--; *e = '\0'; }
        size_t vl = strlen(v);
        if (vl >= 2 && ((v[0] == '"' && v[vl - 1] == '"') || (v[0] == '\'' && v[vl - 1] == '\''))) {
            v[vl - 1] = '\0';
            v++;
        }
        if (!strcmp(k, key)) { snprintf(out, n, "%s", v); found = 1; }
    }
    fclose(f);
    return found;
}

static int conf_lookup_long(const char *path, const char *key, long *out)
{
    char b[256];
    if (!conf_lookup(path, key, b, sizeof b)) return 0;
    char *end;
    long v = strtol(b, &end, 10);
    if (end == b) return 0;
    *out = v;
    return 1;
}

/* ---------------- SMU mailbox（与脚本 smu()/get_gpu_co() 同协议） ---------------- */
static int smu_available(void)
{
    struct stat st;
    return stat(SMU_DIR "/smu_args", &st) == 0;
}

static int write_bytes(const char *path, const unsigned char *b, size_t n)
{
    int fd = open(path, O_WRONLY);
    if (fd < 0) return 0;
    ssize_t w = write(fd, b, n);
    close(fd);
    return w == (ssize_t)n;
}

static int smu_call(unsigned cmd, long arg0, const char *ch, unsigned *rsp)
{
    unsigned char args[24];
    memset(args, 0, sizeof args);
    args[0] = (unsigned char)(arg0 & 0xFF);
    args[1] = (unsigned char)((arg0 >> 8) & 0xFF);
    args[2] = (unsigned char)((arg0 >> 16) & 0xFF);
    args[3] = (unsigned char)((arg0 >> 24) & 0xFF);
    char p[160];
    if (!write_bytes(SMU_DIR "/smu_args", args, 24)) return 0;
    snprintf(p, sizeof p, SMU_DIR "/%s_cmd", ch);
    unsigned char c[4] = { (unsigned char)(cmd & 0xFF), 0, 0, 0 };
    if (!write_bytes(p, c, 4)) return 0;
    usleep(300000);
    int fd = open(p, O_RDONLY);
    if (fd < 0) return 0;
    unsigned char r[4];
    memset(r, 0, sizeof r);
    ssize_t rd = read(fd, r, 4);
    close(fd);
    if (rd < 0) return 0;
    if (rsp)
        *rsp = (unsigned)r[0] | ((unsigned)r[1] << 8) | ((unsigned)r[2] << 16) | ((unsigned)r[3] << 24);
    return 1;
}

static int get_gpu_co(int *out)
{
    if (!smu_available()) return 0;
    unsigned rsp;
    if (!smu_call(0x20, 0, "rsmu", &rsp)) return 0;
    unsigned char b[4];
    int fd = open(SMU_DIR "/smu_args", O_RDONLY);
    if (fd < 0) return 0;
    ssize_t rd = read(fd, b, 4);
    close(fd);
    if (rd < 4) return 0;
    unsigned raw = (unsigned)b[0] | ((unsigned)b[1] << 8) | ((unsigned)b[2] << 16) | ((unsigned)b[3] << 24);
    if (raw > 0x7FFFFFFFu) {
        *out = (int)raw; /* 等价于脚本的 raw - 0x100000000 */
    } else {
        unsigned low = raw & 0xFFFFu;
        *out = (low >= 0x8000u) ? (int)(short)(unsigned short)low : (int)low;
    }
    return 1;
}

/* ---------------- PM table（float32 → 毫单位，与脚本 pm_milli 一致） ---------------- */
static int pm_read_u32(long off, unsigned *out)
{
    int fd = open(SMU_DIR "/pm_table", O_RDONLY);
    if (fd < 0) return 0;
    unsigned char b[4];
    ssize_t r = pread(fd, b, 4, (off_t)off);
    close(fd);
    if (r != 4) return 0;
    *out = (unsigned)b[0] | ((unsigned)b[1] << 8) | ((unsigned)b[2] << 16) | ((unsigned)b[3] << 24);
    return 1;
}

/* 返回毫单位（mW / m°C）；-1 = 不可读 */
static long pm_milli(long off)
{
    unsigned bits;
    if (!pm_read_u32(off, &bits)) return -1;
    int exp = (int)((bits >> 23) & 0xFFu);
    long mant = (long)(bits & 0x7FFFFFu);
    if (exp == 0) return 0;
    long m = (1L << 23) | mant;
    int shift = 150 - exp;
    if (shift >= 0) return (m * 1000) >> shift;
    return (m * 1000) << (-shift);
}

/* ---------------- hwmon 与杂项读取 ---------------- */
static int find_hwmon(const char *name, char *out, size_t n)
{
    DIR *d = opendir("/sys/class/hwmon");
    if (!d) return 0;
    struct dirent *e;
    int found = 0;
    while ((e = readdir(d)) != NULL) {
        if (strncmp(e->d_name, "hwmon", 5) != 0) continue;
        char p[320], nm[64];
        snprintf(p, sizeof p, "/sys/class/hwmon/%s/name", e->d_name);
        if (read_file(p, nm, sizeof nm) && !strcmp(nm, name)) {
            snprintf(out, n, "/sys/class/hwmon/%s", e->d_name);
            found = 1;
            break;
        }
    }
    closedir(d);
    return found;
}

static int gpu_busy_percent(void)
{
    char p[128];
    long v;
    int i;
    for (i = 0; i < 16; i++) {
        snprintf(p, sizeof p, "/sys/class/drm/card%d/device/gpu_busy_percent", i);
        if (read_file_long(p, &v)) return (int)v;
    }
    return -1;
}

/* ---------------- 配置 ---------------- */
static char g_socket[256]      = "/run/gz302ea-sched/sock";
static int  g_socket_mode      = 0666;
static char g_script[256]      = "/usr/local/sbin/gz302ea-ctrl.sh";
static char g_conf[256]        = "/etc/gz302ea-ctrl.conf";
static int  g_busy_threshold   = 30;    /* 0 = 关闭带载守卫 */
static int  g_telemetry_intval = 0;     /* 秒；0 = 关闭后台采样 */
static char g_state_dir[256]   = "/var/lib/gz302ea-ctrl";
static long g_telemetry_max    = 4L * 1024 * 1024;

static void cfg_apply_line(char *k, char *v)
{
    if (!strcmp(k, "SCHED_SOCKET"))             snprintf(g_socket, sizeof g_socket, "%s", v);
    else if (!strcmp(k, "SCHED_SOCKET_MODE"))  g_socket_mode = (int)strtol(v, NULL, 8);
    else if (!strcmp(k, "SCHED_CTRL_SCRIPT"))  snprintf(g_script, sizeof g_script, "%s", v);
    else if (!strcmp(k, "SCHED_CONF"))         snprintf(g_conf, sizeof g_conf, "%s", v);
    else if (!strcmp(k, "SCHED_BUSY_THRESHOLD"))    g_busy_threshold = (int)strtol(v, NULL, 10);
    else if (!strcmp(k, "SCHED_TELEMETRY_INTERVAL_S")) g_telemetry_intval = (int)strtol(v, NULL, 10);
    else if (!strcmp(k, "SCHED_STATE_DIR"))    snprintf(g_state_dir, sizeof g_state_dir, "%s", v);
    else if (!strcmp(k, "SCHED_TELEMETRY_MAX_BYTES")) g_telemetry_max = strtol(v, NULL, 10);
}

static void cfg_load(const char *path)
{
    FILE *f = fopen(path, "r");
    if (!f) return; /* 缺省值即可运行 */
    char line[512];
    while (fgets(line, sizeof line, f)) {
        char *s = line;
        while (isspace((unsigned char)*s)) s++;
        if (*s == '#' || *s == '\n' || *s == '\0') continue;
        char *eq = strchr(s, '=');
        if (!eq) continue;
        *eq = '\0';
        char *k = s, *e = k + strlen(k);
        while (e > k && isspace((unsigned char)e[-1])) { e--; *e = '\0'; }
        char *v = eq + 1;
        while (*v && isspace((unsigned char)*v)) v++;
        e = v + strlen(v);
        while (e > v && isspace((unsigned char)e[-1])) { e--; *e = '\0'; }
        size_t vl = strlen(v);
        if (vl >= 2 && ((v[0] == '"' && v[vl - 1] == '"') || (v[0] == '\'' && v[vl - 1] == '\''))) {
            v[vl - 1] = '\0'; v++;
        }
        cfg_apply_line(k, v);
    }
    fclose(f);
}

/* CPU CO 无 SMU 读回；取脚本记录的最近写入值（state.conf） */
static int read_state_cpu_co(long *out)
{
    char p[320];
    snprintf(p, sizeof p, "%s/state.conf", g_state_dir);
    return conf_lookup_long(p, "CPU_CO", out);
}

/* GPU CO 期望值（state.conf 记录的最近写入）。与 0x20 运行态读回背离即「SMU 回默认」
 * 信号——2026-12-28 取证：回默认由两条路径触发（开机固件默认推送竞态 / GPU fault
 * reinit），常伴随 crucible 侧 GPU 异常，应作为告警而非静默回写对象。 */
static int read_state_gpu_co(long *out)
{
    char p[320];
    snprintf(p, sizeof p, "%s/state.conf", g_state_dir);
    return conf_lookup_long(p, "GPU_CO", out);
}

/* 当前档位期望 fPPT/sPPT：按 MODE 解析档位前缀后读 g_conf 的 *_WATTS——
 * 供「固化温度墙=固件默认 95」时改用 PPT 签名判别回默认（2026-12-30 TCTL=95 固化适配） */
static int conf_expect_ppt(const char *suffix, long *out)
{
    char mode[64] = "performance", key[80];
    conf_lookup(g_conf, "MODE", mode, sizeof mode);
    switch (mode[0]) {
        case 'b': case 'B': snprintf(key, sizeof key, "BAL_%s", suffix); break;
        case 'q': case 'Q': snprintf(key, sizeof key, "QUIET_%s", suffix); break;
        default:            snprintf(key, sizeof key, "PERF_%s", suffix); break;
    }
    return conf_lookup_long(g_conf, key, out);
}

/* ---------------- vm.* 参数看门狗（vm.* 命名空间 395AI-性能调优 独管，2026-12-29 引擎处理会签） ----------------
 * 期望值每心跳从 VM_EXPECT_CONF 现读（管理员改文件即生效，无需重启 daemon）；
 * 运行态≠期望 → LOG_WARNING「vm-drift: …」（journald grep "vm-drift" 可订阅，
 * 引擎处理按此过滤接收告警），恢复一致 → LOG_INFO 解除。
 * 与 vm-boot-snapshot.service（开机瞬间定格运行值与 cmdline 声明）配合，
 * 分辨「boot 即默认」vs「boot 后被写」。2026-12-29 swappiness=1/vfs=50 静默漂移事故的监护闭环。 */
#define VM_EXPECT_CONF "/etc/sysctl.d/98-perf-tuning.conf"
struct vm_knob {
    const char *key;
    const char *path;
    int init;
    int drift;
};
static struct vm_knob g_vm_knobs[] = {
    { "vm.swappiness",             "/proc/sys/vm/swappiness",             0, 0 },
    { "vm.vfs_cache_pressure",     "/proc/sys/vm/vfs_cache_pressure",     0, 0 },
    { "vm.min_free_kbytes",        "/proc/sys/vm/min_free_kbytes",        0, 0 },
    { "vm.watermark_scale_factor", "/proc/sys/vm/watermark_scale_factor", 0, 0 },
    { "vm.page-cluster",           "/proc/sys/vm/page-cluster",           0, 0 },
};
static void vm_watch_tick(void)
{
    size_t i;
    for (i = 0; i < sizeof g_vm_knobs / sizeof g_vm_knobs[0]; i++) {
        struct vm_knob *k = &g_vm_knobs[i];
        long expv, cur;
        if (!conf_lookup_long(VM_EXPECT_CONF, k->key, &expv)) continue; /* 配置缺失/未声明：静默不误报 */
        if (!read_file_long(k->path, &cur)) continue;
        int d = (cur != expv);
        if (!k->init) {
            k->init = 1; k->drift = d;
            if (d)
                syslog(LOG_WARNING, "vm-drift: %s 运行态=%ld 期望=%ld（%s）——开机即偏，"
                       "对照 vm-boot-snapshot 快照归因；vm.* 管辖=395AI-性能调优",
                       k->key, cur, expv, VM_EXPECT_CONF);
            continue;
        }
        if (d && !k->drift) {
            k->drift = 1;
            syslog(LOG_WARNING, "vm-drift: %s 运行态=%ld 期望=%ld（%s）——被改写过，"
                   "vm-boot-snapshot 时刻与本时刻之间找写入方；vm.* 管辖=395AI-性能调优",
                   k->key, cur, expv, VM_EXPECT_CONF);
        } else if (!d && k->drift) {
            k->drift = 0;
            syslog(LOG_INFO, "vm-drift 解除: %s 运行态恢复=%ld", k->key, cur);
        }
    }
}

/* 标识符白名单（governor/epp 等会进 shell 命令行的自由文本） */
static int safe_token(const char *s)
{
    if (!s || !*s) return 0;
    for (const char *p = s; *p; p++)
        if (!isalnum((unsigned char)*p) && *p != '_' && *p != '-' && *p != '.') return 0;
    return 1;
}

/* ---------------- 遥测 ---------------- */
static void sb_add_num_or_null(struct sbuf *b, long milli)
{
    if (milli < 0) sb_add(b, "null");
    else sb_addf(b, "%.1f", (double)milli / 1000.0);
}

static void sb_add_curve_array(struct sbuf *b, const char *hwmon, int fan, const char *field)
{
    char p[320];
    sb_add(b, "[");
    int i;
    for (i = 1; i <= 8; i++) {
        snprintf(p, sizeof p, "%s/pwm%d_auto_point%d_%s", hwmon, fan, i, field);
        long v;
        if (i > 1) sb_add(b, ",");
        if (read_file_long(p, &v)) sb_addf(b, "%ld", v);
        else sb_add(b, "null");
    }
    sb_add(b, "]");
}

static void collect_telemetry(struct sbuf *b)
{
    char prof[64] = "", gov[64] = "", epp[64] = "";
    char curve[320] = "", asus[320] = "", k10[320] = "";
    char p[384];
    long v;
    int i;

    read_file(PLATFORM_PROFILE, prof, sizeof prof);
    if (read_file("/sys/devices/system/cpu/cpufreq/policy0/scaling_governor", gov, sizeof gov)) {
        read_file("/sys/devices/system/cpu/cpufreq/policy0/energy_performance_preference", epp, sizeof epp);
    }
    find_hwmon("asus_custom_fan_curve", curve, sizeof curve);
    find_hwmon("asus", asus, sizeof asus);
    find_hwmon("k10temp", k10, sizeof k10);

    long cur = pm_milli(PM_STAPM_VALUE);
    long fast = pm_milli(PM_FAST_LIMIT), slow = pm_milli(PM_SLOW_LIMIT);
    long apu = pm_milli(PM_APU_SLOW), tctl = pm_milli(PM_TCTL_LIMIT);
    long vgfx = pm_milli(PM_VDDGFX), gtemp = pm_milli(PM_GFXTEMP), gclk = pm_milli(PM_GFXCLK);
    long stapm = pm_milli(PM_STAPM_LIMIT);
    /* SPL 以 asus-wmi 读回为准（整数瓦，反映写入值）；STAPM_LIMIT 随皮肤温度
     * 动态漂移（写 80 可读 94.7），只作参考单列，不作 SPL 判据。 */
    long spl_wmi = -1;
    {
        char wv[16];
        char *wend;
        long wx;
        if (read_file(ASUS_WMI "/ppt_pl1_spl", wv, sizeof wv)) {
            wx = strtol(wv, &wend, 10);
            if (wend != wv) spl_wmi = wx;
        }
    }

    int have_smu = smu_available();
    int gco = 0; int have_gco = have_smu && get_gpu_co(&gco);
    long cpu_co = 0; int have_cpu_co = read_state_cpu_co(&cpu_co);
    long gpu_exp = 0; int have_gpu_exp = read_state_gpu_co(&gpu_exp);
    int revert_suspect = (have_gco && have_gpu_exp && (long)gco != gpu_exp);
    int busy = gpu_busy_percent();

    sb_add(b, "{");
    /* 时间戳 */
    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    char ts[40];
    strftime(ts, sizeof ts, "%Y-%m-%dT%H:%M:%S%z", &tmv);
    sb_addf(b, "\"ts\":"); sb_add_json_str(b, ts); sb_add(b, ",");

    sb_addf(b, "\"platform_profile\":"); sb_add_json_str(b, prof); sb_add(b, ",");
    sb_addf(b, "\"ttp\":"); if (read_file_long(ASUS_WMI "/throttle_thermal_policy", &v)) sb_addf(b, "%ld", v); else sb_add(b, "null"); sb_add(b, ",");
    sb_addf(b, "\"governor\":"); sb_add_json_str(b, gov); sb_add(b, ",");
    sb_addf(b, "\"epp\":"); sb_add_json_str(b, epp); sb_add(b, ",");

    sb_addf(b, "\"cpu_co_written\":"); if (have_cpu_co) sb_addf(b, "%ld", cpu_co); else sb_add(b, "null"); sb_add(b, ",");
    sb_addf(b, "\"gpu_co\":"); if (have_gco) sb_addf(b, "%d", gco); else sb_add(b, "null"); sb_add(b, ",");
    sb_addf(b, "\"expected_gpu_co\":"); if (have_gpu_exp) sb_addf(b, "%ld", gpu_exp); else sb_add(b, "null"); sb_add(b, ",");
    sb_addf(b, "\"revert_suspect\":%s,", revert_suspect ? "true" : "false");

    sb_addf(b, "\"tctl_limit_c\":"); sb_add_num_or_null(b, tctl); sb_add(b, ",");

    sb_add(b, "\"ppt_w\":{");
    sb_add(b, "\"spl\":");
    if (spl_wmi >= 0) sb_addf(b, "%ld", spl_wmi); else sb_add(b, "null");
    sb_add(b, ",\"fppt\":"); sb_add_num_or_null(b, fast); sb_add(b, ",");
    sb_add(b, "\"sppt\":"); sb_add_num_or_null(b, slow); sb_add(b, ",");
    sb_add(b, "\"apu\":"); sb_add_num_or_null(b, apu); sb_add(b, ",");
    sb_add(b, "\"stapm\":"); sb_add_num_or_null(b, stapm); sb_add(b, ",");
    sb_add(b, "\"current\":"); sb_add_num_or_null(b, cur);
    sb_add(b, "},");

    sb_add(b, "\"gpu\":{");
    sb_add(b, "\"vddgfx_v\":"); sb_add_num_or_null(b, vgfx); sb_add(b, ",");
    sb_add(b, "\"gfxclk_mhz\":"); sb_add_num_or_null(b, gclk); sb_add(b, ",");
    sb_add(b, "\"gfxtemp_c\":"); sb_add_num_or_null(b, gtemp); sb_add(b, ",");
    sb_addf(b, "\"busy_percent\":"); if (busy >= 0) sb_addf(b, "%d", busy); else sb_add(b, "null");
    sb_add(b, "},");

    /* CPU 温度（k10temp，毫摄氏度） */
    sb_addf(b, "\"cpu_temp_c\":");
    if (k10[0] && read_file_long((snprintf(p, sizeof p, "%s/temp1_input", k10), p), &v))
        sb_addf(b, "%.1f", (double)v / 1000.0);
    else sb_add(b, "null");
    sb_add(b, ",");

    sb_add(b, "\"fan_rpm\":{");
    sb_add(b, "\"cpu\":");
    if (asus[0] && read_file_long((snprintf(p, sizeof p, "%s/fan1_input", asus), p), &v)) sb_addf(b, "%ld", v); else sb_add(b, "null");
    sb_add(b, ",\"gpu\":");
    if (asus[0] && read_file_long((snprintf(p, sizeof p, "%s/fan2_input", asus), p), &v)) sb_addf(b, "%ld", v); else sb_add(b, "null");
    sb_add(b, "},");

    sb_add(b, "\"pwm_enable\":[");
    for (i = 1; i <= 2; i++) {
        if (i > 1) sb_add(b, ",");
        snprintf(p, sizeof p, "%s/pwm%d_enable", curve, i);
        if (curve[0] && read_file_long(p, &v)) sb_addf(b, "%ld", v); else sb_add(b, "null");
    }
    sb_add(b, "],");

    sb_add(b, "\"fan_curve\":{");
    if (curve[0]) {
        sb_add(b, "\"cpu_t\":"); sb_add_curve_array(b, curve, 1, "temp"); sb_add(b, ",");
        sb_add(b, "\"cpu_p\":"); sb_add_curve_array(b, curve, 1, "pwm"); sb_add(b, ",");
        sb_add(b, "\"gpu_t\":"); sb_add_curve_array(b, curve, 2, "temp"); sb_add(b, ",");
        sb_add(b, "\"gpu_p\":"); sb_add_curve_array(b, curve, 2, "pwm");
    } else {
        sb_add(b, "\"cpu_t\":null,\"cpu_p\":null,\"gpu_t\":null,\"gpu_p\":null");
    }
    sb_add(b, "},");

    sb_addf(b, "\"smu_ready\":%s", have_smu ? "true" : "false");
    sb_add(b, "}");
}

/* ---------------- 调用 gz302ea-ctrl.sh ---------------- */
struct exec_result { int code; struct sbuf out; };

/* args 为已校验的子命令与参数；命令行形如：
 *   <script> [--dry-run] --config <conf> <sub> [args...]
 * （--config 必须位于子命令词之前，脚本 main() 才解析得到） */
static struct exec_result run_script(int dry, char **args, int nargs)
{
    struct exec_result r;
    r.code = -1;
    sb_init(&r.out);
    struct sbuf cmd;
    sb_init(&cmd);
    sb_addf(&cmd, "'%s'%s", g_script, dry ? " --dry-run" : "");
    sb_addf(&cmd, " --config '%s'", g_conf);
    int i;
    for (i = 0; i < nargs; i++) sb_addf(&cmd, " '%s'", args[i]);
    sb_addf(&cmd, " 2>&1");

    FILE *pp = popen(cmd.p, "r");
    free(cmd.p);
    if (!pp) { r.code = -1; sb_add(&r.out, "popen failed"); return r; }
    char buf[4096];
    ssize_t n;
    while ((n = fread(buf, 1, sizeof buf, pp)) > 0) sb_addn(&r.out, buf, (size_t)n);
    int st = pclose(pp);
    r.code = WIFEXITED(st) ? WEXITSTATUS(st) : -1;
    return r;
}

/* 从脚本输出提取错误信息：优先最后一条 ERROR: 行，否则最后一行非空文本 */
static void extract_error(const struct sbuf *out, char *msg, size_t n)
{
    const char *p = out->p ? out->p : "";
    const char *q, *last = NULL;
    while ((q = strstr(p, "ERROR:")) != NULL) { last = q; p = q + 6; }
    if (!last) {
        /* 最后一行非空文本 */
        const char *end = out->p + out->len;
        const char *line_start = end;
        while (line_start > out->p && line_start[-1] != '\n') line_start--;
        while (line_start < end && (*line_start == ' ' || *line_start == '\t')) line_start++;
        const char *line_end = end;
        while (line_end > line_start && (line_end[-1] == '\n' || line_end[-1] == '\r' || line_end[-1] == ' ')) line_end--;
        if (line_end > line_start) {
            size_t l = (size_t)(line_end - line_start);
            if (l >= n) l = n - 1;
            snprintf(msg, n, "%.*s", (int)l, line_start);
            return;
        }
        snprintf(msg, n, "script failed without output");
        return;
    }
    const char *line_end = last;
    while (*line_end && *line_end != '\n') line_end++;
    size_t l = (size_t)(line_end - last);
    if (l >= n) l = n - 1;
    snprintf(msg, n, "%.*s", (int)l, last);
}

/* ---------------- 守卫 ---------------- */
static int load_guard_active(void)
{
    if (g_busy_threshold <= 0) return 0;
    int b = gpu_busy_percent();
    if (b < 0) return 0; /* 读不到 → 放行（fail-open，文档注明） */
    return b > g_busy_threshold;
}

static int in_range(long v, long lo, long hi) { return v >= lo && v <= hi; }

/* ---------------- 响应构造 ---------------- */
/* resp_ok 接管 data 的所有权（复制后释放） */
static void resp_ok(struct sbuf *resp, const char *cmd, struct sbuf *data)
{
    sb_init(resp);
    sb_addf(resp, "{\"ok\":true,\"cmd\":");
    sb_add_json_str(resp, cmd);
    sb_add(resp, ",\"data\":");
    if (data && data->p) sb_addn(resp, data->p, data->len);
    else sb_add(resp, "{}");
    sb_add(resp, "}");
    if (data) { free(data->p); data->p = NULL; data->len = 0; }
}

static void resp_err(struct sbuf *resp, const char *cmd, const char *type, const char *msg)
{
    sb_init(resp);
    sb_addf(resp, "{\"ok\":false,\"cmd\":");
    sb_add_json_str(resp, cmd);
    sb_addf(resp, ",\"error_type\":");
    sb_add_json_str(resp, type);
    sb_add(resp, ",\"error\":");
    sb_add_json_str(resp, msg);
    sb_add(resp, "}");
}

/* 遥测 JSON 片段（用于写操作后的 data） */
static void telemetry_data(struct sbuf *data)
{
    sb_init(data);
    collect_telemetry(data);
}

/* ---------------- 档位值提取 ---------------- */
struct tier_vals {
    long spl, fppt, sppt, apu;
    char ct[96], cp[96], gt[96], gp[96];
};

static int tier_prefix(const char *tier, char *pfx, size_t n)
{
    if (!strcmp(tier, "performance")) snprintf(pfx, n, "PERF");
    else if (!strcmp(tier, "balanced")) snprintf(pfx, n, "BAL");
    else if (!strcmp(tier, "quiet")) snprintf(pfx, n, "QUIET");
    else return 0;
    return 1;
}

static int load_tier(const char *tier, struct tier_vals *t)
{
    char pfx[8], key[48];
    if (!tier_prefix(tier, pfx, sizeof pfx)) return 0;
    long v;
    int ok = 1;
#define LOOKUP_L(sfx, field) do { \
        snprintf(key, sizeof key, "%s_%s", pfx, sfx); \
        if (conf_lookup_long(g_conf, key, &v)) t->field = v; else ok = 0; \
    } while (0)
#define LOOKUP_S(sfx, field) do { \
        snprintf(key, sizeof key, "%s_%s", pfx, sfx); \
        if (!conf_lookup(g_conf, key, t->field, sizeof t->field)) ok = 0; \
    } while (0)
    LOOKUP_L("SPL_WATTS", spl);
    LOOKUP_L("FPPT_WATTS", fppt);
    LOOKUP_L("SPPT_WATTS", sppt);
    LOOKUP_L("APU_PPT_WATTS", apu);
    LOOKUP_S("FAN_CPU_T", ct);
    LOOKUP_S("FAN_CPU_P", cp);
    LOOKUP_S("FAN_GPU_T", gt);
    LOOKUP_S("FAN_GPU_P", gp);
#undef LOOKUP_L
#undef LOOKUP_S
    return ok;
}

/* ---------------- 校验工具 ---------------- */
/* 校验 "n n n n n n n n" 形式的 8 点曲线；pwm 限制 0..255 */
static int valid_curve(const char *s, int is_pwm)
{
    int count = 0;
    const char *p = s;
    while (*p) {
        while (*p == ' ') p++;
        if (!*p) break;
        if (!isdigit((unsigned char)*p) && *p != '-') return 0;
        char *end;
        long v = strtol(p, &end, 10);
        if (end == p) return 0;
        if (is_pwm && (v < 0 || v > 255)) return 0;
        if (!is_pwm && (v < 0 || v > 255)) return 0;
        count++;
        p = end;
    }
    return count == 8;
}

/* ---------------- 命令处理 ---------------- */
static void handle_help(struct sbuf *resp)
{
    struct sbuf d;
    sb_init(&d);
    sb_addf(&d, "{\"protocol\":%d,\"commands\":[", PROTOCOL_VERSION);
    sb_add(&d, "\"status|telemetry — 只读遥测（sysfs 直读）\",");
    sb_add(&d, "\"profile <performance|balanced|quiet> — 整套切档（profile+PPT+风扇曲线；带载拒绝）\",");
    sb_add(&d, "\"set gpu-co <v> — GPU CO [-26,0]（带载拒绝；SMU 0x20 读回）\",");
    sb_add(&d, "\"set cpu-co <v> — CPU CO [-60,0]（带载拒绝；无 SMU 读回，记录于 state.conf）\",");
    sb_add(&d, "\"set tctl <v> — 温度墙 [80,100]（PM table 读回）\",");
    sb_add(&d, "\"set ppt <spl> <fppt> <sppt> — 功率墙 [5,150]W\",");
    sb_add(&d, "\"set apu-ppt <w> — APU slow [5,150]W\",");
    sb_add(&d, "\"set platform-profile <quiet|balanced|performance>（带载拒绝）\",");
    sb_add(&d, "\"set governor <g> [epp] — cpufreq 调度器\",");
    sb_add(&d, "\"set fan-curve <cpu_t> <cpu_p> <gpu_t> <gpu_p> — 8 点曲线（空格分隔）\",");
    sb_add(&d, "\"fan full|restore — 全速 / 恢复出厂曲线\",");
    sb_add(&d, "\"apply — 按 /etc/gz302ea-ctrl.conf 整套应用（带载拒绝）\",");
    sb_add(&d, "\"reset — 恢复安全默认（带载拒绝）\",");
    sb_add(&d, "\"help — 本列表\"");
    sb_add(&d, "],\"notes\":[\"所有命令支持 \\\"dry\\\":true\",\"写命令响应 data 含读回值\",\"错误类型 bad_request|out_of_range|under_load|not_ready|exec_failed|internal\"]}");
    resp_ok(resp, "help", &d);
}

static void handle_request(const char *req, struct sbuf *resp)
{
    char cmd[32] = "", what[32] = "", tier[32] = "", epp[32] = "", action[16] = "";
    char ct[128] = "", cp[128] = "", gt[128] = "", gp[128] = "";
    long value = 0, spl = 0, fppt = 0, sppt = 0;
    int dry = 0;
    int has_value = 0, has_spl = 0, has_fppt = 0, has_sppt = 0;

    jget_str(req, "cmd", cmd, sizeof cmd);
    jget_str(req, "what", what, sizeof what);
    jget_str(req, "tier", tier, sizeof tier);
    jget_str(req, "epp", epp, sizeof epp);
    jget_str(req, "action", action, sizeof action);
    jget_str(req, "cpu-t", ct, sizeof ct);
    jget_str(req, "cpu-p", cp, sizeof cp);
    jget_str(req, "gpu-t", gt, sizeof gt);
    jget_str(req, "gpu-p", gp, sizeof gp);
    has_value = jget_int(req, "value", &value);
    has_spl = jget_int(req, "spl", &spl);
    has_fppt = jget_int(req, "fppt", &fppt);
    has_sppt = jget_int(req, "sppt", &sppt);
    jget_bool(req, "dry", &dry);

    char err[512];
    struct exec_result er;
    struct sbuf data;
    char *args[8];
    int nargs;

    if (!cmd[0]) { resp_err(resp, "", "bad_request", "missing \"cmd\""); return; }

    if (!strcmp(cmd, "help")) { handle_help(resp); return; }

    if (!strcmp(cmd, "status") || !strcmp(cmd, "telemetry")) {
        telemetry_data(&data);
        resp_ok(resp, cmd, &data);
        return;
    }

    /* ---- profile <tier>：platform_profile + PPT 四件套 + 风扇曲线 ---- */
    if (!strcmp(cmd, "profile")) {
        if (strcmp(tier, "performance") && strcmp(tier, "balanced") && strcmp(tier, "quiet")) {
            resp_err(resp, cmd, "bad_request", "tier 须为 performance|balanced|quiet");
            return;
        }
        if (load_guard_active()) {
            resp_err(resp, cmd, "under_load", "GPU 带载（busy > 阈值），拒绝切档；等待空闲或调整 SCHED_BUSY_THRESHOLD");
            return;
        }
        struct tier_vals t;
        if (!load_tier(tier, &t)) {
            snprintf(err, sizeof err, "配置文件 %s 缺少 PERF/BAL/QUIET 档位值", g_conf);
            resp_err(resp, cmd, "not_ready", err);
            return;
        }
        char a1[32], a2[32], a3[32], a4[32];
        snprintf(a1, sizeof a1, "%ld", t.spl);
        snprintf(a2, sizeof a2, "%ld", t.fppt);
        snprintf(a3, sizeof a3, "%ld", t.sppt);
        snprintf(a4, sizeof a4, "%ld", t.apu);

        /* 第 1/4 步：platform_profile */
        args[0] = (char *)"profile"; args[1] = tier;
        er = run_script(dry, args, 2);
        if (er.code != 0) { extract_error(&er.out, err, sizeof err); resp_err(resp, cmd, er.code < 0 ? "internal" : "exec_failed", err); free(er.out.p); return; }
        free(er.out.p);
        /* 第 2/4 步：PPT 三件套（SPL/fPPT/sPPT） */
        args[0] = (char *)"smu"; args[1] = (char *)"ppt"; args[2] = a1; args[3] = a2; args[4] = a3;
        er = run_script(dry, args, 5);
        if (er.code != 0) { extract_error(&er.out, err, sizeof err); resp_err(resp, cmd, er.code < 0 ? "internal" : "exec_failed", err); free(er.out.p); return; }
        free(er.out.p);
        /* 第 3/4 步：APU slow */
        args[0] = (char *)"smu"; args[1] = (char *)"apu-ppt"; args[2] = a4;
        er = run_script(dry, args, 3);
        if (er.code != 0) { extract_error(&er.out, err, sizeof err); resp_err(resp, cmd, er.code < 0 ? "internal" : "exec_failed", err); free(er.out.p); return; }
        free(er.out.p);
        /* 第 4/4 步：风扇曲线 */
        args[0] = (char *)"fan"; args[1] = (char *)"set-curve";
        args[2] = t.ct; args[3] = t.cp; args[4] = t.gt; args[5] = t.gp;
        er = run_script(dry, args, 6);
        if (er.code != 0) { extract_error(&er.out, err, sizeof err); resp_err(resp, cmd, er.code < 0 ? "internal" : "exec_failed", err); free(er.out.p); return; }
        free(er.out.p);

        telemetry_data(&data);
        resp_ok(resp, cmd, &data);
        return;
    }

    /* ---- set <what> ---- */
    if (!strcmp(cmd, "set")) {
        if (!strcmp(what, "gpu-co")) {
            if (!has_value) { resp_err(resp, cmd, "bad_request", "missing value"); return; }
            if (!in_range(value, -26, 0)) { snprintf(err, sizeof err, "gpu-co=%ld 超出 [-26,0]", value); resp_err(resp, cmd, "out_of_range", err); return; }
            if (load_guard_active()) { resp_err(resp, cmd, "under_load", "GPU 带载，拒绝改 CO"); return; }
            if (!smu_available()) { resp_err(resp, cmd, "not_ready", "ryzen_smu sysfs 缺失"); return; }
            char v[16]; snprintf(v, sizeof v, "%ld", value);
            args[0] = (char *)"smu"; args[1] = (char *)"gpu-co"; args[2] = v;
            er = run_script(dry, args, 3);
            if (er.code != 0) { extract_error(&er.out, err, sizeof err); resp_err(resp, cmd, "exec_failed", err); free(er.out.p); return; }
            free(er.out.p);
            sb_init(&data);
            int rb = 0;
            sb_add(&data, "{\"gpu_co\":");
            if (!dry && get_gpu_co(&rb)) sb_addf(&data, "%d", rb); else sb_add(&data, "null");
            if (dry) { sb_add(&data, ",\"dry_run\":true"); }
            sb_add(&data, "}");
            resp_ok(resp, cmd, &data);
            return;
        }
        if (!strcmp(what, "cpu-co")) {
            if (!has_value) { resp_err(resp, cmd, "bad_request", "missing value"); return; }
            if (!in_range(value, -60, 0)) { snprintf(err, sizeof err, "cpu-co=%ld 超出 [-60,0]", value); resp_err(resp, cmd, "out_of_range", err); return; }
            if (load_guard_active()) { resp_err(resp, cmd, "under_load", "GPU 带载，拒绝改 CO"); return; }
            if (!smu_available()) { resp_err(resp, cmd, "not_ready", "ryzen_smu sysfs 缺失"); return; }
            char v[16]; snprintf(v, sizeof v, "%ld", value);
            args[0] = (char *)"smu"; args[1] = (char *)"cpu-co"; args[2] = v;
            er = run_script(dry, args, 3);
            if (er.code != 0) { extract_error(&er.out, err, sizeof err); resp_err(resp, cmd, "exec_failed", err); free(er.out.p); return; }
            free(er.out.p);
            sb_init(&data);
            sb_addf(&data, "{\"written\":%ld,\"readback\":\"none (state.conf 由脚本更新）\",", value);
            if (dry) sb_add(&data, "\"dry_run\":true,");
            sb_add(&data, "\"note\":\"CPU CO 无专用 SMU 读回命令\"}");
            resp_ok(resp, cmd, &data);
            return;
        }
        if (!strcmp(what, "tctl")) {
            if (!has_value) { resp_err(resp, cmd, "bad_request", "missing value"); return; }
            if (!in_range(value, 80, 100)) { snprintf(err, sizeof err, "tctl=%ld 超出 [80,100]", value); resp_err(resp, cmd, "out_of_range", err); return; }
            char v[16]; snprintf(v, sizeof v, "%ld", value);
            args[0] = (char *)"smu"; args[1] = (char *)"tctl"; args[2] = v;
            er = run_script(dry, args, 3);
            if (er.code != 0) { extract_error(&er.out, err, sizeof err); resp_err(resp, cmd, "exec_failed", err); free(er.out.p); return; }
            free(er.out.p);
            sb_init(&data);
            long rb = pm_milli(PM_TCTL_LIMIT);
            sb_add(&data, "{\"tctl_limit_c\":");
            sb_add_num_or_null(&data, rb);
            if (dry) sb_add(&data, ",\"dry_run\":true");
            sb_add(&data, "}");
            resp_ok(resp, cmd, &data);
            return;
        }
        if (!strcmp(what, "ppt")) {
            if (!has_spl || !has_fppt || !has_sppt) { resp_err(resp, cmd, "bad_request", "ppt 需要 spl/fppt/sppt 三个值"); return; }
            if (!in_range(spl, 5, 150) || !in_range(fppt, 5, 150) || !in_range(sppt, 5, 150)) {
                resp_err(resp, cmd, "out_of_range", "ppt 值须 ∈ [5,150]W");
                return;
            }
            char v1[16], v2[16], v3[16];
            snprintf(v1, sizeof v1, "%ld", spl); snprintf(v2, sizeof v2, "%ld", fppt); snprintf(v3, sizeof v3, "%ld", sppt);
            args[0] = (char *)"smu"; args[1] = (char *)"ppt"; args[2] = v1; args[3] = v2; args[4] = v3;
            er = run_script(dry, args, 5);
            if (er.code != 0) { extract_error(&er.out, err, sizeof err); resp_err(resp, cmd, "exec_failed", err); free(er.out.p); return; }
            free(er.out.p);
            sb_init(&data);
            long s = pm_milli(PM_STAPM_LIMIT), f = pm_milli(PM_FAST_LIMIT), p = pm_milli(PM_SLOW_LIMIT);
            sb_add(&data, "{\"spl\":"); sb_add_num_or_null(&data, s);
            sb_add(&data, ",\"fppt\":"); sb_add_num_or_null(&data, f);
            sb_add(&data, ",\"sppt\":"); sb_add_num_or_null(&data, p);
            if (dry) sb_add(&data, ",\"dry_run\":true");
            sb_add(&data, "}");
            resp_ok(resp, cmd, &data);
            return;
        }
        if (!strcmp(what, "apu-ppt")) {
            if (!has_value) { resp_err(resp, cmd, "bad_request", "missing value"); return; }
            if (!in_range(value, 5, 150)) { resp_err(resp, cmd, "out_of_range", "apu-ppt 须 ∈ [5,150]W"); return; }
            char v[16]; snprintf(v, sizeof v, "%ld", value);
            args[0] = (char *)"smu"; args[1] = (char *)"apu-ppt"; args[2] = v;
            er = run_script(dry, args, 3);
            if (er.code != 0) { extract_error(&er.out, err, sizeof err); resp_err(resp, cmd, "exec_failed", err); free(er.out.p); return; }
            free(er.out.p);
            sb_init(&data);
            long rb = pm_milli(PM_APU_SLOW);
            sb_add(&data, "{\"apu_w\":"); sb_add_num_or_null(&data, rb);
            if (dry) sb_add(&data, ",\"dry_run\":true");
            sb_add(&data, "}");
            resp_ok(resp, cmd, &data);
            return;
        }
        if (!strcmp(what, "platform-profile")) {
            char sv[32];
            if (!jget_str(req, "value", sv, sizeof sv)) {
                resp_err(resp, cmd, "bad_request", "value 须为 quiet|balanced|performance");
                return;
            }
            if (strcmp(sv, "quiet") && strcmp(sv, "balanced") && strcmp(sv, "performance")) {
                resp_err(resp, cmd, "bad_request", "platform-profile 须为 quiet|balanced|performance");
                return;
            }
            if (load_guard_active()) { resp_err(resp, cmd, "under_load", "GPU 带载，拒绝切 platform_profile"); return; }
            args[0] = (char *)"profile"; args[1] = sv;
            er = run_script(dry, args, 2);
            if (er.code != 0) { extract_error(&er.out, err, sizeof err); resp_err(resp, cmd, er.code < 0 ? "internal" : "exec_failed", err); free(er.out.p); return; }
            free(er.out.p);
            sb_init(&data);
            char cur[32]; cur[0] = '\0';
            read_file(PLATFORM_PROFILE, cur, sizeof cur);
            sb_add(&data, "{\"platform_profile\":"); sb_add_json_str(&data, cur);
            if (dry) sb_add(&data, ",\"dry_run\":true");
            sb_add(&data, "}");
            resp_ok(resp, cmd, &data);
            return;
        }
        if (!strcmp(what, "governor")) {
            char gv[32];
            if (!jget_str(req, "value", gv, sizeof gv) || !safe_token(gv)) {
                resp_err(resp, cmd, "bad_request", "value 须为合法 governor 名（如 performance/powersave/schedutil）");
                return;
            }
            char ep[32]; ep[0] = '\0';
            if (jget_str(req, "epp", ep, sizeof ep) && !safe_token(ep)) {
                resp_err(resp, cmd, "bad_request", "epp 须为合法名（如 performance/balance_performance/powersave）");
                return;
            }
            if (ep[0]) { args[0] = (char *)"cpufreq"; args[1] = gv; args[2] = ep; nargs = 3; }
            else { args[0] = (char *)"cpufreq"; args[1] = gv; nargs = 2; }
            er = run_script(dry, args, nargs);
            if (er.code != 0) { extract_error(&er.out, err, sizeof err); resp_err(resp, cmd, "exec_failed", err); free(er.out.p); return; }
            free(er.out.p);
            sb_init(&data);
            char g2[64] = "", e2[64] = "";
            read_file("/sys/devices/system/cpu/cpufreq/policy0/scaling_governor", g2, sizeof g2);
            read_file("/sys/devices/system/cpu/cpufreq/policy0/energy_performance_preference", e2, sizeof e2);
            sb_add(&data, "{\"governor\":"); sb_add_json_str(&data, g2);
            sb_add(&data, ",\"epp\":"); sb_add_json_str(&data, e2);
            if (dry) sb_add(&data, ",\"dry_run\":true");
            sb_add(&data, "}");
            resp_ok(resp, cmd, &data);
            return;
        }
        if (!strcmp(what, "fan-curve")) {
            if (!ct[0] || !cp[0] || !gt[0] || !gp[0]) { resp_err(resp, cmd, "bad_request", "需要 cpu-t/cpu-p/gpu-t/gpu-p 四个 8 点曲线"); return; }
            if (!valid_curve(ct, 0) || !valid_curve(cp, 1) || !valid_curve(gt, 0) || !valid_curve(gp, 1)) {
                resp_err(resp, cmd, "bad_request", "曲线须为 8 个空格分隔整数；pwm ∈ [0,255]");
                return;
            }
            args[0] = (char *)"fan"; args[1] = (char *)"set-curve";
            args[2] = ct; args[3] = cp; args[4] = gt; args[5] = gp;
            er = run_script(dry, args, 6);
            if (er.code != 0) { extract_error(&er.out, err, sizeof err); resp_err(resp, cmd, "exec_failed", err); free(er.out.p); return; }
            free(er.out.p);
            telemetry_data(&data);
            resp_ok(resp, cmd, &data);
            return;
        }
        resp_err(resp, cmd, "bad_request", "what 须为 gpu-co|cpu-co|tctl|ppt|apu-ppt|platform-profile|governor|fan-curve");
        return;
    }

    /* ---- fan full|restore ---- */
    if (!strcmp(cmd, "fan")) {
        if (!strcmp(action, "full") || !strcmp(action, "restore")) {
            args[0] = (char *)"fan"; args[1] = action;
            er = run_script(dry, args, 2);
            if (er.code != 0) { extract_error(&er.out, err, sizeof err); resp_err(resp, cmd, "exec_failed", err); free(er.out.p); return; }
            free(er.out.p);
            telemetry_data(&data);
            resp_ok(resp, cmd, &data);
            return;
        }
        resp_err(resp, cmd, "bad_request", "action 须为 full|restore");
        return;
    }

    /* ---- apply / reset ---- */
    if (!strcmp(cmd, "apply") || !strcmp(cmd, "reset")) {
        if (load_guard_active()) {
            resp_err(resp, cmd, "under_load", "GPU 带载，拒绝（apply/reset 含 CO 写入）");
            return;
        }
        args[0] = cmd;
        er = run_script(dry, args, 1);
        if (er.code != 0) { extract_error(&er.out, err, sizeof err); resp_err(resp, cmd, "exec_failed", err); free(er.out.p); return; }
        free(er.out.p);
        telemetry_data(&data);
        resp_ok(resp, cmd, &data);
        return;
    }

    snprintf(err, sizeof err, "未知命令 %s", cmd);
    resp_err(resp, cmd, "bad_request", err);
}

/* ---------------- 连接处理 ---------------- */
static void handle_conn(int fd)
{
    char buf[MAXREQ + 1];
    size_t len = 0;
    ssize_t n;
    while (len < MAXREQ) {
        n = read(fd, buf + len, MAXREQ - len);
        if (n <= 0) break;
        len += (size_t)n;
        if (memchr(buf, '\n', len)) break;
    }
    buf[len] = '\0';
    /* 去掉尾部换行 */
    while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r')) buf[--len] = '\0';
    if (len == 0) return;

    struct sbuf resp;
    handle_request(buf, &resp);
    size_t off = 0;
    while (off < resp.len) {
        ssize_t w = write(fd, resp.p + off, resp.len - off);
        if (w <= 0) break;
        off += (size_t)w;
    }
    free(resp.p);
}

/* ---------------- 遥测采样 ---------------- */
static void sample_telemetry(void)
{
    char p[320];
    snprintf(p, sizeof p, "%s/telemetry.jsonl", g_state_dir);
    struct stat st;
    if (stat(p, &st) == 0 && st.st_size > g_telemetry_max) {
        FILE *f = fopen(p, "w"); /* 超限清空（保留最新） */
        if (f) fclose(f);
    }
    struct sbuf b;
    sb_init(&b);
    collect_telemetry(&b);
    sb_add(&b, "\n");
    FILE *f = fopen(p, "a");
    if (f) { fwrite(b.p, 1, b.len, f); fclose(f); }
    free(b.p);
}

/* ---------------- 主循环 ---------------- */
static volatile sig_atomic_t g_stop = 0;
static void on_term(int sig) { (void)sig; g_stop = 1; }

static void mkdir_p(const char *path)
{
    char tmp[256];
    snprintf(tmp, sizeof tmp, "%s", path);
    char *s = tmp;
    while (*s) {
        if (*s == '/') {
            *s = '\0';
            mkdir(tmp, 0755);
            *s = '/';
        }
        s++;
    }
    mkdir(tmp, 0755);
}

static void usage(void)
{
    fprintf(stderr,
        "用法: gz302ea-sched [--config /etc/gz302ea-sched.conf]\n"
        "GZ302EA 标准控制接口常驻后端（Unix socket + JSON lines）。\n"
        "客户端: gz302ea-ctl（/usr/local/bin）\n");
}

int main(int argc, char **argv)
{
    const char *cfgpath = "/etc/gz302ea-sched.conf";
    int i;
    for (i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--config") && i + 1 < argc) cfgpath = argv[++i];
        else if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) { usage(); return 0; }
    }
    cfg_load(cfgpath);

    openlog("gz302ea-sched", LOG_PID, LOG_USER);
    signal(SIGPIPE, SIG_IGN);
    signal(SIGINT, on_term);
    signal(SIGTERM, on_term);

    struct stat st;
    if (stat(g_script, &st) != 0)
        syslog(LOG_WARNING, "gz302ea-ctrl.sh 不存在: %s（写命令将失败）", g_script);
    if (!smu_available())
        syslog(LOG_WARNING, "ryzen_smu sysfs 缺失，GPU CO 相关命令将返回 not_ready");

    /* socket 目录 */
    char dircopy[256];
    snprintf(dircopy, sizeof dircopy, "%s", g_socket);
    char *slash = strrchr(dircopy, '/');
    if (slash) { *slash = '\0'; if (dircopy[0]) mkdir_p(dircopy); }

    unlink(g_socket);
    int ls = socket(AF_UNIX, SOCK_STREAM, 0);
    if (ls < 0) { syslog(LOG_ERR, "socket: %s", strerror(errno)); return 1; }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    size_t sl = strlen(g_socket);
    if (sl >= sizeof addr.sun_path) {
        syslog(LOG_ERR, "SCHED_SOCKET 路径过长（%zu ≥ %zu）", sl, sizeof addr.sun_path);
        close(ls);
        return 1;
    }
    memcpy(addr.sun_path, g_socket, sl + 1);
    if (bind(ls, (struct sockaddr *)&addr, sizeof addr) < 0) {
        syslog(LOG_ERR, "bind %s: %s", g_socket, strerror(errno));
        close(ls);
        return 1;
    }
    if (chmod(g_socket, (mode_t)g_socket_mode) < 0)
        syslog(LOG_WARNING, "chmod socket: %s", strerror(errno));
    if (listen(ls, 8) < 0) {
        syslog(LOG_ERR, "listen: %s", strerror(errno));
        close(ls);
        return 1;
    }
    syslog(LOG_INFO, "gz302ea-sched 启动：socket=%s busy_threshold=%d telemetry_interval=%ds protocol=%d",
           g_socket, g_busy_threshold, g_telemetry_intval, PROTOCOL_VERSION);

    time_t last_sample = time(NULL);
    time_t last_revert_check = 0;
    int last_suspect = -1;
    while (!g_stop) {
        fd_set rf;
        FD_ZERO(&rf);
        FD_SET(ls, &rf);
        struct timeval tv;
        tv.tv_sec = 1;
        tv.tv_usec = 0;
        int r = select(ls + 1, &rf, NULL, NULL, &tv);
        if (r < 0) {
            if (errno == EINTR) continue;
            syslog(LOG_ERR, "select: %s", strerror(errno));
            break;
        }
        if (r > 0) {
            int c = accept(ls, NULL, NULL);
            if (c >= 0) {
                handle_conn(c);
                close(c);
            }
        }
        time_t now = time(NULL);
        if (g_telemetry_intval > 0 && now - last_sample >= g_telemetry_intval) {
            sample_telemetry();
            last_sample = now;
        }
        if (now - last_revert_check >= 60) {
            last_revert_check = now;
            vm_watch_tick();
            /* 回默认告警心跳（2026-12-29 去噪；2026-12-30 PPT 签名适配）：0x20 运行态读回
             * ≠ state.conf 期望值时交叉验证，成立才 WARNING。签名一 = PM TCTL≈固件默认 95
             * （2026-12-28 双路径取证），但固化目标墙本身=95 时该签名恒真、失去判别力
             * （TCTL 现固化 95），此时判别完全落到签名二 = PPT 签名：PM fPPT/sPPT 任一项
             * 偏离档位期望 >3W（真回默认是成组事件、PPT 同动，2026-12-28 取证；
             * power-gating 不动 PPT，2026-12-29 单签名自愈 ×4 实证）。
             * 签名成立 → WARNING 立即；无签名 → 疑似 power-gating 记 INFO，连续两心跳
             * 持续才升级。只报警不自动回写：负载期盲写 CO 是红线。 */
            long gexp = 0;
            int gco2 = 0;
            int susp = 0;
            long tctl_m = -1;
            if (smu_available() && read_state_gpu_co(&gexp) && get_gpu_co(&gco2) && (long)gco2 != gexp) {
                susp = 1;
                tctl_m = pm_milli(PM_TCTL_LIMIT);
            }
            int tctl_def = (tctl_m >= 0 && labs(tctl_m - 95000) <= 1500);
            /* 目标墙≈默认 95 → TCTL 签名失去判别力（2026-12-30 TCTL=95 固化适配） */
            long exp_t = -1;
            conf_lookup_long(g_conf, "TCTL", &exp_t);
            int tctl_sig_ok = (exp_t < 0 || labs(exp_t * 1000 - 95000) > 1500);
            int ppt_moved = 0;
            if (susp) {
                long ef = 0, es = 0, pf = pm_milli(PM_FAST_LIMIT), ps = pm_milli(PM_SLOW_LIMIT);
                if (conf_expect_ppt("FPPT_WATTS", &ef) && ef > 0 && pf >= 0 && labs(pf - ef * 1000) > 3000)
                    ppt_moved = 1;
                if (conf_expect_ppt("SPPT_WATTS", &es) && es > 0 && ps >= 0 && labs(ps - es * 1000) > 3000)
                    ppt_moved = 1;
            }
            int sig = (tctl_def && tctl_sig_ok) || ppt_moved;
            char tctl_str[24];
            if (tctl_m >= 0)
                snprintf(tctl_str, sizeof tctl_str, "%.1f°C", (double)tctl_m / 1000.0);
            else
                snprintf(tctl_str, sizeof tctl_str, "未读到");
            if (last_suspect < 0) {
                /* 首拍静默初始化（含开机固件默认推送窗内的初始背离，交沉降/apply 处理） */
                last_suspect = susp ? (sig ? 2 : 1) : 0;
            } else if (susp && last_suspect == 0) {
                if (sig) {
                    const char *sig_desc = (tctl_def && tctl_sig_ok)
                        ? (ppt_moved ? "TCTL+PPT" : "TCTL") : "PPT";
                    syslog(LOG_WARNING, "SMU 回默认（签名成立:%s）: GPU CO 运行态=%d 期望=%ld，Tctl=%s——"
                           "查 dmesg amdgpu fault/reset；负载期勿盲写 CO", sig_desc, gco2, gexp, tctl_str);
                    last_suspect = 2;
                } else {
                    syslog(LOG_INFO, "SMU 回默认疑似（无签名，疑 power-gating）: GPU CO 运行态=%d "
                           "期望=%ld，Tctl=%s、PPT 未动——下一心跳复核", gco2, gexp, tctl_str);
                    last_suspect = 1;
                }
            } else if (susp && last_suspect == 1) {
                syslog(LOG_WARNING, "SMU 回默认疑似连续两心跳: GPU CO 运行态=%d 期望=%ld，Tctl=%s——"
                       "power-gating 罕见持续如此长，按真异常排查；负载期勿盲写 CO", gco2, gexp, tctl_str);
                last_suspect = 2;
            } else if (!susp && last_suspect >= 1) {
                if (last_suspect == 2)
                    syslog(LOG_INFO, "SMU 回默认告警解除: GPU CO 运行态=%d 与期望=%ld 一致", gco2, gexp);
                else
                    syslog(LOG_INFO, "power-gating 疑似解除: GPU CO 运行态=%d 与期望=%ld 一致", gco2, gexp);
                last_suspect = 0;
            }
        }
    }
    syslog(LOG_INFO, "gz302ea-sched 退出");
    unlink(g_socket);
    close(ls);
    closelog();
    return 0;
}