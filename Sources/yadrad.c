/*
 * yadrad — фоновый root-помощник (LaunchDaemon local.yadra.helper).
 *
 * Запускается при старте системы и читает файл состояния
 *   <supportDir>/state.conf
 * который пишет приложение «Ядра». Применяет и поддерживает:
 *   - число активных ядер (через /Library/PrivilegedHelperTools/yadra/corectl);
 *   - режим графики pmset gpuswitch (0/1/2);
 *   - режим вентиляторов: auto | curve (кривые fanN=...) | max.
 * Кривые и максимум поддерживаются постоянно (пересчёт каждые ~1.2 с).
 * При завершении (SIGTERM/SIGINT/SIGHUP) возвращает вентиляторы в авторежим.
 *
 * Аргументы: yadrad <supportDir>
 */

#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
#include <sys/sysctl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <spawn.h>
#include <fcntl.h>
#include <signal.h>
#include <time.h>
#include <unistd.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <math.h>

extern char **environ;

#define SMC_KERNEL_INDEX      2
#define SMC_CMD_READ_BYTES    5
#define SMC_CMD_WRITE_BYTES   6
#define SMC_CMD_READ_KEYINFO  9

#define MAX_FANS              12
#define MAX_POINTS            8
/* Шаг плавного регулирования оборотов, сек. */
#define CURVE_INTERVAL        0.5
#define SAFETY_TEMP_C         95.0
/* Сглаживание температуры и плавное изменение оборотов: */
#define FAN_TEMP_ALPHA          0.25   /* доля нового значения за тик (0.5 с) */
#define FAN_TARGET_DEADBAND_RPM 80.0   /* не реагируем на мелкие колебания цели */
#define FAN_RAMP_UP_RPM_S       200.0  /* плавный набор оборотов, об/мин в секунду */
#define FAN_RAMP_DOWN_RPM_S     100.0  /* плавное снижение оборотов */
#define FAN_RAMP_FAST_UP_RPM_S  900.0  /* ускоренный набор для «Максимум» и 95 °C */
#define CORECTL_PATH          "/Library/PrivilegedHelperTools/yadra/corectl"
#define TURBOTL_PATH          "/Library/PrivilegedHelperTools/yadra/turboctl"
#define KEXT_BUNDLE_ID        "com.rugarciap.DisableTurboBoost"
#define PMSET_PATH            "/usr/bin/pmset"
#define READY_PATH            "/var/run/yadra-helper.ready"

/* ------------------------------------------------------------------ */
/* AppleSMC                                                           */
/* ------------------------------------------------------------------ */

typedef struct {
    uint8_t major, minor, build, reserved[1];
    uint16_t release;
} smc_vers_t;

typedef struct {
    uint16_t version, length;
    uint32_t cpuPLimit, gpuPLimit, memPLimit;
} smc_plimit_t;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    uint8_t dataAttributes;
} smc_keyinfo_t;

typedef struct {
    uint32_t key;
    smc_vers_t vers;
    smc_plimit_t pLimitData;
    smc_keyinfo_t keyInfo;
    uint8_t result, status, data8;
    uint32_t data32;
    uint8_t bytes[32];
} smc_keydata_t;

typedef struct {
    char key[5];
    uint32_t dataSize;
    char dataType[5];
    uint8_t bytes[32];
} smc_val_t;

static io_connect_t g_smc = 0;

static uint32_t smc_str2key(const char *s)
{
    return ((uint32_t)(uint8_t)s[0] << 24) | ((uint32_t)(uint8_t)s[1] << 16) |
           ((uint32_t)(uint8_t)s[2] << 8) | (uint32_t)(uint8_t)s[3];
}

static void smc_key2str(uint32_t k, char *s)
{
    s[0] = (char)(k >> 24);
    s[1] = (char)(k >> 16);
    s[2] = (char)(k >> 8);
    s[3] = (char)k;
    s[4] = '\0';
}

static int smc_open(void)
{
    if (g_smc != 0) {
        return 0;
    }
    io_service_t svc = IOServiceGetMatchingService(kIOMasterPortDefault, IOServiceMatching("AppleSMC"));
    if (!svc) {
        return -1;
    }
    kern_return_t kr = IOServiceOpen(svc, mach_task_self(), 0, &g_smc);
    IOObjectRelease(svc);
    if (kr != KERN_SUCCESS) {
        g_smc = 0;
        return -1;
    }
    return 0;
}

static void smc_close(void)
{
    if (g_smc != 0) {
        IOServiceClose(g_smc);
        g_smc = 0;
    }
}

static int smc_call(smc_keydata_t *in, smc_keydata_t *out)
{
    size_t outSize = sizeof(smc_keydata_t);
    return IOConnectCallStructMethod(g_smc, SMC_KERNEL_INDEX, in, sizeof(smc_keydata_t), out, &outSize);
}

static int smc_read(const char *key, smc_val_t *val)
{
    smc_keydata_t in, out;
    memset(val, 0, sizeof(*val));
    strncpy(val->key, key, 4);
    val->key[4] = '\0';

    memset(&in, 0, sizeof(in));
    memset(&out, 0, sizeof(out));
    in.key = smc_str2key(key);
    in.data8 = SMC_CMD_READ_KEYINFO;
    if (smc_call(&in, &out) != kIOReturnSuccess) {
        return -1;
    }
    val->dataSize = out.keyInfo.dataSize;
    smc_key2str(out.keyInfo.dataType, val->dataType);
    if (val->dataSize == 0 || val->dataSize > sizeof(val->bytes)) {
        return -1;
    }

    memset(&in, 0, sizeof(in));
    memset(&out, 0, sizeof(out));
    in.key = smc_str2key(key);
    in.data8 = SMC_CMD_READ_BYTES;
    in.keyInfo.dataSize = val->dataSize;
    if (smc_call(&in, &out) != kIOReturnSuccess) {
        return -1;
    }
    memcpy(val->bytes, out.bytes, sizeof(val->bytes));
    return 0;
}

static int smc_decode(const smc_val_t *v, double *out)
{
    if (v->dataSize == 4 && strcmp(v->dataType, "flt ") == 0) {
        float f;
        memcpy(&f, v->bytes, sizeof(f));
        *out = f;
        return 0;
    }
    if (v->dataSize == 2 && strcmp(v->dataType, "fpe2") == 0) {
        *out = ((double)((v->bytes[0] << 8) | v->bytes[1])) / 4.0;
        return 0;
    }
    if (v->dataSize == 2 && strcmp(v->dataType, "sp78") == 0) {
        int16_t x = (int16_t)((v->bytes[0] << 8) | v->bytes[1]);
        *out = ((double)x) / 256.0;
        return 0;
    }
    if (v->dataSize == 2 && strcmp(v->dataType, "fp88") == 0) {
        *out = ((double)((v->bytes[0] << 8) | v->bytes[1])) / 256.0;
        return 0;
    }
    if (v->dataSize == 2 && strcmp(v->dataType, "ui16") == 0) {
        *out = (double)((v->bytes[0] << 8) | v->bytes[1]);
        return 0;
    }
    if (v->dataSize == 1 && strcmp(v->dataType, "ui8 ") == 0) {
        *out = (double)v->bytes[0];
        return 0;
    }
    if (v->dataSize == 1 && strcmp(v->dataType, "si8 ") == 0) {
        *out = (double)(int8_t)v->bytes[0];
        return 0;
    }
    return -1;
}

static int smc_read_double(const char *key, double *out)
{
    smc_val_t v;
    if (smc_read(key, &v) != 0) {
        return -1;
    }
    double d = 0;
    if (smc_decode(&v, &d) != 0) {
        return -1;
    }
    *out = d;
    return 0;
}

static int smc_write_raw(const char *key, const void *bytes, uint32_t size)
{
    smc_keydata_t in, out;
    if (size == 0 || size > 32) {
        return -1;
    }
    memset(&in, 0, sizeof(in));
    memset(&out, 0, sizeof(out));
    in.key = smc_str2key(key);
    in.data8 = SMC_CMD_WRITE_BYTES;
    in.keyInfo.dataSize = size;
    memcpy(in.bytes, bytes, size);
    if (smc_call(&in, &out) != kIOReturnSuccess) {
        return -1;
    }
    if (out.result != 0) {
        return -1;
    }
    return 0;
}

/* ------------------------------------------------------------------ */
/* Вентиляторы и температуры                                          */
/* ------------------------------------------------------------------ */

typedef struct {
    int index;
    double min_rpm;
    double max_rpm;
    double cur_rpm;
    double target_rpm;
    char target_type[5];
    uint32_t target_size;
} fan_t;

static fan_t g_fans[MAX_FANS];
static int g_fan_count = 0;

static double clamp_d(double v, double lo, double hi)
{
    return v < lo ? lo : (v > hi ? hi : v);
}

static int read_fan_info(int index, double *cur, double *mn, double *mx, double *tg)
{
    char key[8];
    snprintf(key, sizeof(key), "F%dAc", index);
    if (smc_read_double(key, cur) != 0) {
        return -1;
    }
    snprintf(key, sizeof(key), "F%dMn", index);
    if (smc_read_double(key, mn) != 0) {
        return -1;
    }
    snprintf(key, sizeof(key), "F%dMx", index);
    if (smc_read_double(key, mx) != 0) {
        return -1;
    }
    if (tg) {
        snprintf(key, sizeof(key), "F%dTg", index);
        if (smc_read_double(key, tg) != 0) {
            *tg = *mn;
        }
    }
    return 0;
}

static void discover_fans(void)
{
    g_fan_count = 0;
    double fnum = 0;
    if (smc_read_double("FNum", &fnum) != 0) {
        return;
    }
    int n = (int)lround(fnum);
    if (n < 0) n = 0;
    if (n > MAX_FANS) n = MAX_FANS;
    for (int i = 0; i < n; i++) {
        fan_t f;
        memset(&f, 0, sizeof(f));
        f.index = i;
        if (read_fan_info(i, &f.cur_rpm, &f.min_rpm, &f.max_rpm, &f.target_rpm) != 0) {
            continue;
        }
        char key[8];
        smc_val_t md;
        snprintf(key, sizeof(key), "F%dMd", i);
        if (smc_read(key, &md) != 0) {
            continue;
        }
        snprintf(key, sizeof(key), "F%dTg", i);
        smc_val_t tg;
        if (smc_read(key, &tg) != 0) {
            continue;
        }
        strncpy(f.target_type, tg.dataType, 4);
        f.target_type[4] = '\0';
        f.target_size = tg.dataSize;
        if (f.max_rpm <= f.min_rpm) {
            continue;
        }
        g_fans[g_fan_count++] = f;
    }
}

static int fan_set_auto(const fan_t *f)
{
    char key[8];
    snprintf(key, sizeof(key), "F%dMd", f->index);
    uint8_t zero = 0;
    return smc_write_raw(key, &zero, 1);
}

static int fan_set_forced(const fan_t *f, double rpm)
{
    rpm = clamp_d(rpm, f->min_rpm, f->max_rpm);
    char key[8];

    uint8_t bytes[8];
    uint32_t size = 0;
    memset(bytes, 0, sizeof(bytes));
    if (strcmp(f->target_type, "flt ") == 0 && f->target_size == 4) {
        float val = (float)rpm;
        memcpy(bytes, &val, 4);
        size = 4;
    } else if (strcmp(f->target_type, "fpe2") == 0 && f->target_size == 2) {
        uint32_t raw = (uint32_t)lround(rpm * 4.0);
        if (raw > 0xFFFF) raw = 0xFFFF;
        bytes[0] = (uint8_t)(raw >> 8);
        bytes[1] = (uint8_t)(raw & 0xFF);
        size = 2;
    } else {
        return -1;
    }

    snprintf(key, sizeof(key), "F%dMd", f->index);
    uint8_t one = 1;
    if (smc_write_raw(key, &one, 1) != 0) {
        return -1;
    }
    snprintf(key, sizeof(key), "F%dTg", f->index);
    if (smc_write_raw(key, bytes, size) != 0) {
        return -1;
    }
    return 0;
}

/* Состояние плавного регулятора вентиляторов. */
typedef struct {
    int active;
    double temp;
    double desired[MAX_FANS];
    double output[MAX_FANS];
    int have_desired[MAX_FANS];
} fan_ramp_state_t;

static fan_ramp_state_t g_ramp;

static void fan_ramp_reset(void)
{
    memset(&g_ramp, 0, sizeof(g_ramp));
}

static double fan_smooth_temp(double raw)
{
    if (!g_ramp.active) {
        g_ramp.temp = raw;
        g_ramp.active = 1;
    } else {
        g_ramp.temp += (raw - g_ramp.temp) * FAN_TEMP_ALPHA;
    }
    return g_ramp.temp;
}

/*
 * Плавно двигает обороты вентилятора к цели. Цель из кривой обновляется с
 * небольшим «мёртвым зазором», чтобы шум температуры не вызывал постоянные
 * скачки, а сами обороты меняются с ограничением скорости (об/мин в секунду).
 */
static double fan_ramp_rpm(int slot, const fan_t *f, double computed,
                           int fast_mode, double dt, int safety)
{
    if (slot < 0 || slot >= MAX_FANS) {
        return clamp_d(computed, f->min_rpm, f->max_rpm);
    }
    if (dt < 0.05 || dt > 3.0) {
        dt = CURVE_INTERVAL;
    }
    double target = clamp_d(computed, f->min_rpm, f->max_rpm);
    if (!g_ramp.have_desired[slot]) {
        g_ramp.desired[slot] = target;
        g_ramp.have_desired[slot] = 1;
        double cur = 0, mn = 0, mx = 0, tg = 0;
        if (read_fan_info(f->index, &cur, &mn, &mx, &tg) != 0 || cur <= 0) {
            cur = f->cur_rpm > 0 ? f->cur_rpm : target;
        }
        g_ramp.output[slot] = clamp_d(cur, f->min_rpm, f->max_rpm);
    } else if (fabs(target - g_ramp.desired[slot]) >= FAN_TARGET_DEADBAND_RPM ||
               ((safety || fast_mode) && target > g_ramp.desired[slot])) {
        g_ramp.desired[slot] = target;
    }

    double goal = g_ramp.desired[slot];
    double up = (safety || fast_mode) ? FAN_RAMP_FAST_UP_RPM_S : FAN_RAMP_UP_RPM_S;
    double delta = goal - g_ramp.output[slot];
    if (delta > 0) {
        g_ramp.output[slot] += fmin(delta, up * dt);
    } else if (delta < 0) {
        g_ramp.output[slot] -= fmin(-delta, FAN_RAMP_DOWN_RPM_S * dt);
    }
    g_ramp.output[slot] = clamp_d(g_ramp.output[slot], f->min_rpm, f->max_rpm);
    return g_ramp.output[slot];
}

static void restore_auto_all(void)
{
    for (int i = 0; i < g_fan_count; i++) {
        (void)fan_set_auto(&g_fans[i]);
    }
    fan_ramp_reset();
}

static int read_control_temp(double *out)
{
    const char *keys[] = { "TCMX", "TGDD", "TG0P", "TG1P" };
    double best = -1.0;
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        double t = 0;
        if (smc_read_double(keys[i], &t) == 0 && t > 0 && t < 130 && t > best) {
            best = t;
        }
    }
    if (best < 0) {
        return -1;
    }
    *out = best;
    return 0;
}

/* ------------------------------------------------------------------ */
/* Кривые                                                             */
/* ------------------------------------------------------------------ */

typedef struct {
    int n;
    double temp[MAX_POINTS];
    double rpm[MAX_POINTS];
} curve_t;

static int parse_curve(const char *text, curve_t *c)
{
    char buf[1024];
    strncpy(buf, text, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\0';
    c->n = 0;
    char *save = NULL;
    for (char *tok = strtok_r(buf, ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
        if (c->n >= MAX_POINTS) {
            return -1;
        }
        char *colon = strchr(tok, ':');
        if (!colon) {
            return -1;
        }
        *colon = '\0';
        char *e1 = NULL, *e2 = NULL;
        double t = strtod(tok, &e1);
        double r = strtod(colon + 1, &e2);
        if (e1 == tok || *e1 != '\0' || e2 == colon + 1 || *e2 != '\0') {
            return -1;
        }
        if (t < 0 || t > 120 || r < 0 || r > 20000) {
            return -1;
        }
        if (c->n > 0 && t <= c->temp[c->n - 1]) {
            return -1;
        }
        c->temp[c->n] = t;
        c->rpm[c->n] = r;
        c->n++;
    }
    return (c->n >= 2) ? 0 : -1;
}

static double eval_curve(const curve_t *c, const fan_t *f, double temp)
{
    double rpm;
    if (c->n < 2) {
        rpm = f->max_rpm;
    } else if (temp <= c->temp[0]) {
        rpm = c->rpm[0];
    } else if (temp >= c->temp[c->n - 1]) {
        rpm = c->rpm[c->n - 1];
    } else {
        int i = 0;
        while (i < c->n - 2 && temp > c->temp[i + 1]) {
            i++;
        }
        double dt = c->temp[i + 1] - c->temp[i];
        double k = (dt > 0) ? (temp - c->temp[i]) / dt : 0.0;
        rpm = c->rpm[i] + (c->rpm[i + 1] - c->rpm[i]) * k;
    }
    if (temp >= SAFETY_TEMP_C) {
        rpm = f->max_rpm;
    }
    return clamp_d(rpm, f->min_rpm, f->max_rpm);
}

/* ------------------------------------------------------------------ */
/* Состояние из state.conf                                            */
/* ------------------------------------------------------------------ */

enum { FAN_MODE_AUTO = 0, FAN_MODE_CURVE = 1, FAN_MODE_MAX = 2 };

typedef struct {
    int has_cores;
    int cores;
    int has_gpu;
    int gpu_mode;
    int has_turbo;
    int turbo_enabled;
    int fan_mode;
    curve_t curves[MAX_FANS];
    int curve_present[MAX_FANS];
    int restore;      /* 1 — восстанавливать настройки при старте системы */
    int revision;     /* увеличивается приложением при каждой записи */
} state_cfg_t;

static void parse_state_text(const char *text, state_cfg_t *cfg)
{
    memset(cfg, 0, sizeof(*cfg));
    cfg->fan_mode = FAN_MODE_AUTO;
    const char *p = text;
    while (p && *p) {
        const char *eol = strchr(p, '\n');
        size_t len = eol ? (size_t)(eol - p) : strlen(p);
        char line[2048];
        if (len >= sizeof(line)) {
            len = sizeof(line) - 1;
        }
        memcpy(line, p, len);
        line[len] = '\0';

        char *s = line;
        while (*s == ' ' || *s == '\t' || *s == '\r') s++;
        char *end = s + strlen(s);
        while (end > s && (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '\r')) *--end = '\0';

        if (*s && *s != '#') {
            char *eq = strchr(s, '=');
            if (eq) {
                *eq = '\0';
                char *key = s;
                char *val = eq + 1;
                if (strcmp(key, "cores") == 0) {
                    int v = atoi(val);
                    if (v >= 1 && v <= 64) {
                        cfg->has_cores = 1;
                        cfg->cores = v;
                    }
                } else if (strcmp(key, "gpu_mode") == 0) {
                    int v = atoi(val);
                    if (v >= 0 && v <= 2) {
                        cfg->has_gpu = 1;
                        cfg->gpu_mode = v;
                    }
                } else if (strcmp(key, "turbo") == 0) {
                    cfg->has_turbo = 1;
                    cfg->turbo_enabled = (atoi(val) != 0 || strcmp(val, "true") == 0);
                } else if (strcmp(key, "fan_mode") == 0) {
                    if (strcmp(val, "auto") == 0) cfg->fan_mode = FAN_MODE_AUTO;
                    else if (strcmp(val, "curve") == 0) cfg->fan_mode = FAN_MODE_CURVE;
                    else if (strcmp(val, "max") == 0) cfg->fan_mode = FAN_MODE_MAX;
                } else if (strcmp(key, "restore") == 0) {
                    cfg->restore = (atoi(val) != 0 || strcmp(val, "true") == 0);
                } else if (strcmp(key, "revision") == 0) {
                    cfg->revision = atoi(val);
                } else if (strncmp(key, "fan", 3) == 0) {
                    int idx = atoi(key + 3);
                    if (idx >= 0 && idx < MAX_FANS && parse_curve(val, &cfg->curves[idx]) == 0) {
                        cfg->curve_present[idx] = 1;
                    }
                }
            }
        }
        if (!eol) break;
        p = eol + 1;
    }
}

/* Читает state.conf. Возвращает 1, если файл прочитан, 0 — файла нет/ошибка. */
static int read_state_file(const char *path, state_cfg_t *cfg, char **raw_io, size_t *raw_cap)
{
    memset(cfg, 0, sizeof(*cfg));
    cfg->fan_mode = FAN_MODE_AUTO;
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        return 0;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 0 || st.st_size > 65536) {
        close(fd);
        return 0;
    }
    size_t size = (size_t)st.st_size;
    if (size + 1 > *raw_cap) {
        char *nb = realloc(*raw_io, size + 1);
        if (!nb) {
            close(fd);
            return 0;
        }
        *raw_io = nb;
        *raw_cap = size + 1;
    }
    size_t off = 0;
    while (off < size) {
        ssize_t n = read(fd, *raw_io + off, size - off);
        if (n > 0) {
            off += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    close(fd);
    (*raw_io)[off] = '\0';
    parse_state_text(*raw_io, cfg);
    return 1;
}

/* ------------------------------------------------------------------ */
/* Применение ядер / GPU / вентиляторов                               */
/* ------------------------------------------------------------------ */

static int run_cmd_quiet(char *const argv[])
{
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    pid_t pid = 0;
    int rc = posix_spawn(&pid, argv[0], &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0) {
        return -1;
    }
    int status = 0;
    if (waitpid(pid, &status, 0) < 0) {
        return -1;
    }
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    return -1;
}

static int current_active_cores(void)
{
    int value = 0;
    size_t len = sizeof(value);
    if (sysctlbyname("hw.physicalcpu", &value, &len, NULL, 0) != 0) {
        return -1;
    }
    return value;
}

static int max_cores_cpu(void)
{
    int value = 0;
    size_t len = sizeof(value);
    if (sysctlbyname("hw.physicalcpu_max", &value, &len, NULL, 0) != 0) {
        return 0;
    }
    return value;
}

static int apply_cores(int target, int *applied)
{
    int maxc = max_cores_cpu();
    if (maxc <= 0) {
        maxc = 64;
    }
    if (target < 1) target = 1;
    if (target > maxc) target = maxc;

    /*
     * Всегда сверяемся с фактическим числом активных ядер, а не только с
     * кэшированным appliedCores: после выхода из сна macOS снова включает все
     * ядра, и прежняя ранняя проверка «*applied == target» не давала вернуть
     * выбранное пользователем значение.
     */
    if (current_active_cores() == target) {
        *applied = target;
        return 0;
    }

    char num[16];
    snprintf(num, sizeof(num), "%d", target);
    char *argv[] = { (char *)CORECTL_PATH, "set", num, "--json", NULL };
    int rc = run_cmd_quiet(argv);
    if (rc != 0) {
        fprintf(stderr, "yadrad: corectl set %d failed (%d)\n", target, rc);
        *applied = -1; /* повторим попытку при следующей проверке/записи */
        return -1;
    }
    int now = current_active_cores();
    if (now > 0 && now != target) {
        fprintf(stderr, "yadrad: corectl set %d: фактически активно %d\n", target, now);
        *applied = -1;
        return -1;
    }
    *applied = target;
    return 0;
}

/* Текущий режим графики из pmset (последняя строка gpuswitch — раздел AC Power). */
/* 1 — Turbo Boost включён, 0 — выключен (kext загружен), -1 — неизвестно. */
static int current_turbo_enabled(void)
{
    FILE *f = popen("/usr/sbin/kextstat -l 2>/dev/null | /usr/bin/grep -q " KEXT_BUNDLE_ID, "r");
    if (!f) {
        return -1;
    }
    int status = pclose(f);
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status) == 0 ? 0 : 1;
    }
    return -1;
}

static int apply_turbo(int enabled, int *applied)
{
    int cur = current_turbo_enabled();
    if (cur == enabled) {
        *applied = enabled;
        return 0;
    }
    char *argv[] = { (char *)TURBOTL_PATH, enabled ? "on" : "off", "--json", NULL };
    int rc = run_cmd_quiet(argv);
    if (rc != 0) {
        fprintf(stderr, "yadrad: turboctl %s failed (%d)\n", enabled ? "on" : "off", rc);
        *applied = -1;
        return -1;
    }
    *applied = enabled;
    return 0;
}

static int current_gpu_mode(void)
{
    int fds[2];
    if (pipe(fds) != 0) {
        return -1;
    }
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addclose(&actions, fds[0]);
    posix_spawn_file_actions_addclose(&actions, fds[1]);
    char *argv[] = { (char *)PMSET_PATH, "-g", "custom", NULL };
    pid_t pid = 0;
    int rc = posix_spawn(&pid, argv[0], &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    close(fds[1]);
    if (rc != 0) {
        close(fds[0]);
        return -1;
    }
    char buf[4096];
    size_t total = 0;
    while (total < sizeof(buf) - 1) {
        ssize_t n = read(fds[0], buf + total, sizeof(buf) - 1 - total);
        if (n > 0) {
            total += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    close(fds[0]);
    int status = 0;
    (void)waitpid(pid, &status, 0);
    buf[total] = '\0';

    int mode = -1;
    const char *p = buf;
    while (p && *p) {
        const char *hit = strstr(p, "gpuswitch");
        if (!hit) {
            break;
        }
        hit += strlen("gpuswitch");
        while (*hit == ' ' || *hit == '\t') {
            hit++;
        }
        if (*hit >= '0' && *hit <= '2') {
            mode = *hit - '0';
        }
        p = hit;
    }
    return mode;
}

static void apply_gpu_mode(int mode, int *applied)
{
    if (mode < 0 || mode > 2) {
        return;
    }
    if (*applied == mode) {
        return;
    }
    char num[8];
    snprintf(num, sizeof(num), "%d", mode);
    char *argv[] = { (char *)PMSET_PATH, "-a", "gpuswitch", num, NULL };
    int rc = run_cmd_quiet(argv);
    if (rc != 0) {
        fprintf(stderr, "yadrad: pmset gpuswitch %d failed (%d)\n", mode, rc);
        return;
    }
    *applied = mode;
}

static int g_fan_mode = FAN_MODE_AUTO;
static int g_curve_present[MAX_FANS];
static curve_t g_curves[MAX_FANS];
static int g_fan_control_failed = 0;
static double g_next_fan_tick = 0;
static double g_last_fan_tick = 0;

static void apply_fan_config(const state_cfg_t *cfg)
{
    fan_ramp_reset();
    g_last_fan_tick = 0;
    g_fan_mode = cfg->fan_mode;
    memset(g_curve_present, 0, sizeof(g_curve_present));
    memset(g_curves, 0, sizeof(g_curves));
    for (int i = 0; i < MAX_FANS; i++) {
        if (cfg->curve_present[i]) {
            g_curve_present[i] = 1;
            g_curves[i] = cfg->curves[i];
        }
    }
    g_fan_control_failed = 0;
    g_next_fan_tick = 0;
    if (g_fan_count > 0 && g_fan_mode == FAN_MODE_AUTO) {
        restore_auto_all();
    }
}

static int curves_equal(const curve_t *a, int has_a, const curve_t *b, int has_b)
{
    if (has_a != has_b) {
        return 0;
    }
    if (!has_a) {
        return 1;
    }
    if (a->n != b->n) {
        return 0;
    }
    for (int i = 0; i < a->n; i++) {
        if (fabs(a->temp[i] - b->temp[i]) > 1e-9 || fabs(a->rpm[i] - b->rpm[i]) > 1e-9) {
            return 0;
        }
    }
    return 1;
}

/* Совпадает ли желаемая конфигурация вентиляторов с уже применяемой. */
static int fan_runtime_matches(const state_cfg_t *cfg)
{
    if (g_fan_control_failed) {
        return 0;
    }
    if (g_fan_mode != cfg->fan_mode) {
        return 0;
    }
    if (g_fan_mode == FAN_MODE_AUTO) {
        return 1;
    }
    for (int i = 0; i < MAX_FANS; i++) {
        if (cfg->curve_present[i] != g_curve_present[i]) {
            return 0;
        }
        if (cfg->curve_present[i] &&
            !curves_equal(&cfg->curves[i], 1, &g_curves[i], 1)) {
            return 0;
        }
    }
    return 1;
}

/* ------------------------------------------------------------------ */
/* Основной цикл                                                      */
/* ------------------------------------------------------------------ */

static volatile sig_atomic_t g_stop = 0;

static void on_signal(int sig)
{
    (void)sig;
    g_stop = 1;
}

static double monotonic_now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

int main(int argc, char **argv)
{
    if (geteuid() != 0) {
        fprintf(stderr, "yadrad: требуются права root\n");
        return 1;
    }
    if (argc < 2) {
        fprintf(stderr, "Использование: yadrad <supportDir>\n");
        return 64;
    }

    char statePath[1024];
    snprintf(statePath, sizeof(statePath), "%s/state.conf", argv[1]);

    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);

    if (smc_open() == 0) {
        discover_fans();
    }

    char *raw = NULL;
    size_t rawCap = 0;
    char *prev = NULL;
    state_cfg_t cfg;
    state_cfg_t prevCfg;
    memset(&cfg, 0, sizeof(cfg));
    memset(&prevCfg, 0, sizeof(prevCfg));
    cfg.fan_mode = FAN_MODE_AUTO;
    prevCfg.fan_mode = FAN_MODE_AUTO;

    int fileSeenAtStart = (access(statePath, F_OK) == 0);
    int haveState = 0;
    int signaledReady = 0;
    int appliedCores = -1;
    int appliedGpu = -1;
    int appliedTurbo = -1;
    /*
     * Число ядер, которое демон должен поддерживать в течение текущей сессии
     * (после явного выбора пользователем или восстановления при старте).
     * -1 — не удерживать (например, после перезагрузки с выключенным restore).
     */
    int heldCores = -1;
    double nextCoreCheck = 0;

    while (!g_stop) {
        if (g_smc == 0) {
            if (smc_open() == 0) {
                discover_fans();
            }
        }

        int got = read_state_file(statePath, &cfg, &raw, &rawCap);
        if (got) {
            const char *curRaw = raw ? raw : "";
            if (!haveState) {
                haveState = 1;
                int applyAll = 0;
                if (fileSeenAtStart) {
                    if (cfg.restore) {
                        applyAll = 1;
                    } else {
                        /*
                         * Файл состояния существовал на момент старта, но
                         * восстановление выключено: ничего не применяем, только
                         * запоминаем фактическое состояние как baseline.
                         */
                        appliedCores = current_active_cores();
                        if (appliedCores < 1) {
                            appliedCores = -1;
                        } else if (cfg.has_cores && appliedCores == cfg.cores) {
                            /* Демон перезапущен в середине сессии (например, при
                             * обновлении помощника): сохраняем выбранное число
                             * ядер, чтобы вернуть его после выхода из сна. */
                            heldCores = cfg.cores;
                        }
                        int gm = current_gpu_mode();
                        if (gm < 0) {
                            gm = cfg.has_gpu ? cfg.gpu_mode : -1;
                        }
                        appliedGpu = gm;
                        appliedTurbo = current_turbo_enabled();
                        g_fan_mode = FAN_MODE_AUTO;
                        g_fan_control_failed = 0;
                        g_next_fan_tick = 0;
                        memset(g_curve_present, 0, sizeof(g_curve_present));
                        memset(g_curves, 0, sizeof(g_curves));
                        /* Восстановление выключено — вентиляторы в штатный авторежим. */
                        if (g_fan_count > 0) {
                            restore_auto_all();
                        }
                    }
                } else {
                    /* Файл появился уже после старта демона — это новое действие пользователя. */
                    applyAll = 1;
                }
                if (applyAll) {
                    if (cfg.has_gpu) {
                        apply_gpu_mode(cfg.gpu_mode, &appliedGpu);
                    }
                    if (cfg.has_cores) {
                        heldCores = cfg.cores;
                        apply_cores(cfg.cores, &appliedCores);
                    }
                    if (cfg.has_turbo) {
                        apply_turbo(cfg.turbo_enabled, &appliedTurbo);
                    }
                    apply_fan_config(&cfg);
                }
                prevCfg = cfg;
                free(prev);
                prev = strdup(curRaw);
                if (!prev) {
                    prev = calloc(1, 1);
                }
            } else if (!prev || strcmp(prev, curRaw) != 0) {
                int restoreTurnedOn = cfg.restore && !prevCfg.restore;
                if (restoreTurnedOn) {
                    /* Включили автозапуск с восстановлением — применяем всё сохранённое. */
                    if (cfg.has_gpu) {
                        apply_gpu_mode(cfg.gpu_mode, &appliedGpu);
                    }
                    if (cfg.has_cores) {
                        heldCores = cfg.cores;
                        apply_cores(cfg.cores, &appliedCores);
                    }
                    if (cfg.has_turbo) {
                        apply_turbo(cfg.turbo_enabled, &appliedTurbo);
                    }
                    apply_fan_config(&cfg);
                } else {
                    /*
                     * Любая запись state.conf приложением — это намерение
                     * пользователя. Применяем то, что расходится с фактически
                     * применённым состоянием (значения могли совпасть с уже
                     * записанными в файл, важен сам факт новой ревизии).
                     * Ядра применяем всегда: apply_cores сам сверяется с
                     * фактическим состоянием (важно после сна/пробуждения).
                     */
                    if (cfg.has_gpu && cfg.gpu_mode != appliedGpu) {
                        apply_gpu_mode(cfg.gpu_mode, &appliedGpu);
                    }
                    if (cfg.has_cores) {
                        heldCores = cfg.cores;
                        apply_cores(cfg.cores, &appliedCores);
                    }
                    if (cfg.has_turbo) {
                        apply_turbo(cfg.turbo_enabled, &appliedTurbo);
                    }
                    if (!fan_runtime_matches(&cfg)) {
                        apply_fan_config(&cfg);
                    }
                }
                prevCfg = cfg;
                free(prev);
                prev = strdup(curRaw);
                if (!prev) {
                    prev = calloc(1, 1);
                }
            }
        }

        /*
         * После выхода из сна macOS снова включает все ядра. Если пользователь
         * в этой сессии уже выбрал число ядер, возвращаем его автоматически.
         * Проверка дешёвая (sysctl), поэтому раз в секунду.
         */
        if (heldCores > 0) {
            double now = monotonic_now();
            if (now >= nextCoreCheck) {
                nextCoreCheck = now + 1.0;
                if (current_active_cores() != heldCores) {
                    apply_cores(heldCores, &appliedCores);
                }
            }
        }

        if (g_fan_count > 0 && g_fan_mode != FAN_MODE_AUTO && !g_fan_control_failed &&
            monotonic_now() >= g_next_fan_tick) {
            double now = monotonic_now();
            double dt = (g_last_fan_tick > 0) ? (now - g_last_fan_tick) : CURVE_INTERVAL;
            if (dt < 0.05) dt = CURVE_INTERVAL;
            if (dt > 3.0) dt = 3.0;
            double raw_temp = 0;
            if (read_control_temp(&raw_temp) != 0) {
                raw_temp = 100.0; /* fail-safe: максимум */
            }
            double temp = fan_smooth_temp(raw_temp);
            int safety = raw_temp >= SAFETY_TEMP_C;
            int fast_mode = (g_fan_mode == FAN_MODE_MAX) || safety;
            int ok = 1;
            for (int i = 0; i < g_fan_count; i++) {
                fan_t *f = &g_fans[i];
                double computed;
                if (g_fan_mode == FAN_MODE_MAX) {
                    computed = f->max_rpm;
                } else if (g_curve_present[f->index] && g_curves[f->index].n >= 2) {
                    computed = eval_curve(&g_curves[f->index], f, temp);
                } else {
                    computed = f->max_rpm;
                }
                if (safety) {
                    computed = f->max_rpm;
                }
                double rpm = fan_ramp_rpm(i, f, computed, fast_mode, dt, safety);
                if (fan_set_forced(f, rpm) != 0) {
                    ok = 0;
                    break;
                }
            }
            if (!ok) {
                restore_auto_all();
                g_fan_control_failed = 1;
                fprintf(stderr, "yadrad: не удалось применить обороты — авторежим до изменения настроек\n");
            }
            g_last_fan_tick = now;
            g_next_fan_tick = now + CURVE_INTERVAL;
        }

        if (!signaledReady) {
            /* Сообщаем установщику, что первый цикл (baseline/применение) выполнен. */
            int fd = open(READY_PATH, O_WRONLY | O_CREAT | O_TRUNC, 0644);
            if (fd >= 0) {
                close(fd);
            }
            signaledReady = 1;
        }

        usleep(200 * 1000);
    }

    if (g_fan_count > 0) {
        restore_auto_all();
    }
    smc_close();
    free(raw);
    free(prev);
    return 0;
}
