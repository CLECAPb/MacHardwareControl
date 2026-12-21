/*
 * fanctl — управление вентиляторами Mac через AppleSMC.
 *
 * Команды:
 *   fanctl read   — показать температуры и вентиляторы (без root)
 *   fanctl serve  — демон для приложения (запускается от root через Authorization Services):
 *                   читает команды из stdin:
 *                     AUTO
 *                     MAX
 *                     CURVE <точки вентилятора 0> [<точки вентилятора 1> ...]
 *                   где точки — «температура:обороты,температура:обороты,...»
 *                   (температуры по возрастанию, °C; обороты — об/мин).
 *                   Отвечает строками READY / OK ... / ERR ...
 *                   При закрытии stdin (EOF), SIGTERM/SIGINT/SIGHUP возвращает
 *                   вентиляторы в автоматический режим SMC и завершается.
 *
 * Безопасность: обороты всегда ограничиваются диапазоном [F?Mn, F?Mx];
 * при управляющей температуре >= 95 °C принудительно включается максимум;
 * при ошибке записи или чтения температуры — возврат в авторежим / максимум.
 */

#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
#include <unistd.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <time.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <math.h>

#define EXIT_OK 0
#define EXIT_ERR 1
#define EXIT_USAGE 64
#define EXIT_NOPERM 77

#define SMC_KERNEL_INDEX      2
#define SMC_CMD_READ_BYTES    5
#define SMC_CMD_WRITE_BYTES   6
#define SMC_CMD_READ_KEYINFO  9

#define MAX_FANS      12
#define MAX_POINTS    8
/* Шаг плавного регулирования оборотов, сек. */
#define CURVE_INTERVAL 0.5
#define SAFETY_TEMP_C  95.0
/* Сглаживание температуры и плавное изменение оборотов: */
#define FAN_TEMP_ALPHA          0.25   /* доля нового значения за тик (0.5 с) */
#define FAN_TARGET_DEADBAND_RPM 80.0   /* не реагируем на мелкие колебания цели */
#define FAN_RAMP_UP_RPM_S       200.0  /* плавный набор оборотов, об/мин в секунду */
#define FAN_RAMP_DOWN_RPM_S     100.0  /* плавное снижение оборотов */
#define FAN_RAMP_FAST_UP_RPM_S  900.0  /* ускоренный набор для «Максимум» и 95 °C */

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
    int forced;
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
            continue; /* нет ключа режима — управление вентилятором не поддерживается */
        }
        double mdval = 0;
        if (smc_decode(&md, &mdval) == 0) {
            f.forced = (mdval >= 0.5) ? 1 : 0;
        }
        snprintf(key, sizeof(key), "F%dTg", i);
        smc_val_t tg;
        if (smc_read(key, &tg) != 0) {
            continue;
        }
        f.target_type[0] = '\0';
        strncpy(f.target_type, tg.dataType, 4);
        f.target_type[4] = '\0';
        f.target_size = tg.dataSize;
        if (f.max_rpm <= f.min_rpm) {
            continue;
        }
        g_fans[g_fan_count++] = f;
    }
}

/*
 * Важно: AppleSMC применяет запись не мгновенно — чтение сразу после записи
 * ещё возвращает старое значение (проверено на MacBookPro16,1). Поэтому
 * ориентируемся на код результата SMC (out.result == 0), а фактическое
 * состояние подтверждаем уже по оборотам/цели при следующем опросе.
 */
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

    /* Сначала принудительный режим, затем цель — как в smcFanControl для MacBookPro16,1. */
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

static curve_t g_curves[MAX_FANS];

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
    if (c->n <= 0) {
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
/* Демон                                                              */
/* ------------------------------------------------------------------ */

enum { MODE_AUTO = 0, MODE_CURVE = 1, MODE_MAX = 2 };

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

static int write_line(const char *line)
{
    size_t len = strlen(line);
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(STDOUT_FILENO, line + off, len - off);
        if (n > 0) {
            off += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return -1;
        }
    }
    return 0;
}

static int g_mode = MODE_AUTO;
static double g_next_tick = 0;
static double g_last_tick = 0;

static int apply_current_mode(double *out_temp)
{
    double raw_temp = 0;
    int have_temp = (read_control_temp(&raw_temp) == 0);
    if (!have_temp) {
        raw_temp = 100.0; /* fail-safe: максимум */
    }
    if (out_temp) {
        *out_temp = raw_temp;
    }
    double temp = fan_smooth_temp(raw_temp);
    int safety = raw_temp >= SAFETY_TEMP_C;
    int fast_mode = (g_mode == MODE_MAX) || safety;
    double now = monotonic_now();
    double dt = (g_last_tick > 0) ? (now - g_last_tick) : CURVE_INTERVAL;
    if (dt < 0.05) dt = CURVE_INTERVAL;
    if (dt > 3.0) dt = 3.0;

    for (int i = 0; i < g_fan_count; i++) {
        fan_t *f = &g_fans[i];
        double computed = (g_mode == MODE_MAX) ? f->max_rpm : eval_curve(&g_curves[i], f, temp);
        if (safety) {
            computed = f->max_rpm;
        }
        double rpm = fan_ramp_rpm(i, f, computed, fast_mode, dt, safety);
        if (fan_set_forced(f, rpm) != 0) {
            return -1;
        }
    }
    g_last_tick = now;
    return 0;
}

static void handle_command(char *line)
{
    while (*line == ' ' || *line == '\t') {
        line++;
    }
    size_t len = strlen(line);
    while (len > 0 && (line[len - 1] == '\r' || line[len - 1] == '\n' || line[len - 1] == ' ')) {
        line[--len] = '\0';
    }
    if (len == 0) {
        return;
    }

    if (strcmp(line, "AUTO") == 0) {
        restore_auto_all();
        g_mode = MODE_AUTO;
        g_last_tick = 0;
        g_next_tick = 0;
        write_line("OK AUTO\n");
        return;
    }
    if (strcmp(line, "MAX") == 0) {
        g_mode = MODE_MAX;
        fan_ramp_reset();
        g_last_tick = 0;
        if (apply_current_mode(NULL) != 0) {
            restore_auto_all();
            g_mode = MODE_AUTO;
            g_last_tick = 0;
            write_line("ERR не удалось установить максимальные обороты\n");
            return;
        }
        g_next_tick = monotonic_now() + CURVE_INTERVAL;
        write_line("OK MAX\n");
        return;
    }
    if (strncmp(line, "CURVE ", 6) == 0) {
        char *save = NULL;
        char *tok = strtok_r(line + 6, " ", &save);
        curve_t parsed[MAX_FANS];
        memset(parsed, 0, sizeof(parsed));
        int count = 0;
        while (tok && count < g_fan_count) {
            if (parse_curve(tok, &parsed[count]) != 0) {
                write_line("ERR некорректная кривая\n");
                return;
            }
            count++;
            tok = strtok_r(NULL, " ", &save);
        }
        if (count < g_fan_count) {
            write_line("ERR недостаточно кривых для вентиляторов\n");
            return;
        }
        for (int i = 0; i < g_fan_count; i++) {
            g_curves[i] = parsed[i];
        }
        g_mode = MODE_CURVE;
        fan_ramp_reset();
        g_last_tick = 0;
        if (apply_current_mode(NULL) != 0) {
            restore_auto_all();
            g_mode = MODE_AUTO;
            g_last_tick = 0;
            write_line("ERR не удалось применить кривую\n");
            return;
        }
        g_next_tick = monotonic_now() + CURVE_INTERVAL;
        write_line("OK CURVE\n");
        return;
    }
    write_line("ERR неизвестная команда\n");
}

static int cmd_serve(void)
{
    if (geteuid() != 0) {
        fprintf(stderr, "fanctl: для serve нужны права root\n");
        return EXIT_NOPERM;
    }
    if (smc_open() != 0) {
        fprintf(stderr, "fanctl: не удалось открыть AppleSMC\n");
        return EXIT_ERR;
    }
    discover_fans();
    if (g_fan_count == 0) {
        fprintf(stderr, "fanctl: управляемые вентиляторы не найдены\n");
        smc_close();
        return EXIT_ERR;
    }

    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);

    int flags = fcntl(STDIN_FILENO, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(STDIN_FILENO, F_SETFL, flags | O_NONBLOCK);
    }

    write_line("READY\n");

    char linebuf[4096];
    size_t linelen = 0;
    int eof = 0;

    while (!g_stop && !eof) {
        struct pollfd pfd;
        pfd.fd = STDIN_FILENO;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, 150);
        if (pr > 0 && (pfd.revents & (POLLIN | POLLHUP | POLLERR))) {
            char buf[1024];
            ssize_t n = read(STDIN_FILENO, buf, sizeof(buf));
            if (n > 0) {
                for (ssize_t i = 0; i < n; i++) {
                    char c = buf[i];
                    if (c == '\n') {
                        linebuf[linelen] = '\0';
                        handle_command(linebuf);
                        linelen = 0;
                    } else if (linelen + 1 < sizeof(linebuf)) {
                        linebuf[linelen++] = c;
                    }
                }
            } else if (n == 0) {
                eof = 1;
            } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                eof = 1;
            }
        }

        if (g_mode != MODE_AUTO && monotonic_now() >= g_next_tick) {
            if (apply_current_mode(NULL) != 0) {
                restore_auto_all();
                g_mode = MODE_AUTO;
                g_last_tick = 0;
                if (write_line("ERR не удалось обновить обороты вентиляторов\n") != 0) {
                    eof = 1;
                }
            }
            g_next_tick = monotonic_now() + CURVE_INTERVAL;
        }
    }

    restore_auto_all();
    smc_close();
    return EXIT_OK;
}

static int cmd_read(void)
{
    if (smc_open() != 0) {
        fprintf(stderr, "fanctl: не удалось открыть AppleSMC\n");
        return EXIT_ERR;
    }
    discover_fans();
    double gpu = 0, cpu = 0, control = 0;
    if (smc_read_double("TGDD", &gpu) == 0) {
        printf("GPU: %.1f °C\n", gpu);
    }
    if (smc_read_double("TCMX", &cpu) == 0) {
        printf("CPU: %.1f °C\n", cpu);
    }
    if (read_control_temp(&control) == 0) {
        printf("Управляющая температура: %.1f °C\n", control);
    }
    for (int i = 0; i < g_fan_count; i++) {
        fan_t *f = &g_fans[i];
        char key[8];
        double cur = f->cur_rpm, tg = f->target_rpm, md = 0;
        snprintf(key, sizeof(key), "F%dAc", f->index);
        (void)smc_read_double(key, &cur);
        snprintf(key, sizeof(key), "F%dTg", f->index);
        (void)smc_read_double(key, &tg);
        snprintf(key, sizeof(key), "F%dMd", f->index);
        (void)smc_read_double(key, &md);
        printf("Вентилятор %d: %.0f об/мин (мин %.0f, макс %.0f, цель %.0f, режим %s)\n",
               f->index + 1, cur, f->min_rpm, f->max_rpm, tg, md >= 0.5 ? "принудительный" : "авто");
    }
    smc_close();
    return EXIT_OK;
}

static void usage(FILE *f)
{
    fputs(
        "fanctl — управление вентиляторами Mac через AppleSMC\n"
        "\n"
        "Использование:\n"
        "  fanctl read    показать температуры и вентиляторы (без root)\n"
        "  fanctl serve   демон управления (root; команды AUTO/MAX/CURVE из stdin)\n",
        f);
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        usage(stderr);
        return EXIT_USAGE;
    }
    if (strcmp(argv[1], "read") == 0) {
        return cmd_read();
    }
    if (strcmp(argv[1], "serve") == 0) {
        return cmd_serve();
    }
    if (strcmp(argv[1], "-h") == 0 || strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "help") == 0) {
        usage(stdout);
        return EXIT_OK;
    }
    fprintf(stderr, "fanctl: неизвестная команда: %s\n", argv[1]);
    usage(stderr);
    return EXIT_USAGE;
}
