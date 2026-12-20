/*
 * gpuctl — мониторинг видеокарт и переключение графики на Intel Mac с macOS 15+.
 *
 * Команды:
 *   gpuctl status [--json]       телеметрия GPU, вентиляторов, температур и режим pmset
 *   gpuctl set-mode N [--json]   установить pmset gpuswitch (0 — встроенная, 1 — дискретная,
 *                                2 — авто); требуется root
 *
 * Телеметрия читается из IOKit (IOAccelerator / PerformanceStatistics, AGCInfo)
 * и AppleSMC (вентиляторы, температуры). Режим графики хранится в pmset.
 */

#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <spawn.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <math.h>
#include <errno.h>

extern char **environ;

#define EXIT_OK 0
#define EXIT_ERR 1
#define EXIT_USAGE 64
#define EXIT_NOPERM 77

/* ------------------------------------------------------------------ */
/* AppleSMC                                                           */
/* ------------------------------------------------------------------ */

#define SMC_KERNEL_INDEX      2
#define SMC_CMD_READ_BYTES    5
#define SMC_CMD_READ_INDEX    8
#define SMC_CMD_READ_KEYINFO  9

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
    return ((uint32_t)(uint8_t)s[0] << 24) |
           ((uint32_t)(uint8_t)s[1] << 16) |
           ((uint32_t)(uint8_t)s[2] << 8) |
           (uint32_t)(uint8_t)s[3];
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

/* ------------------------------------------------------------------ */
/* IOKit: статистика IOAccelerator                                    */
/* ------------------------------------------------------------------ */

typedef struct {
    int found;
    int powered_off;
    int has_util;       int util;
    int has_core;       int core_mhz;
    int has_memclk;     int mem_mhz;
    int has_temp;       int temp_c;
    int has_power;      int power_w;
    int has_vram;       uint64_t vram_used;
    uint64_t vram_total;
} gpu_stats_t;

static CFDictionaryRef cf_dict_get(CFDictionaryRef dict, CFStringRef key)
{
    CFTypeRef v = CFDictionaryGetValue(dict, key);
    if (v && CFGetTypeID(v) == CFDictionaryGetTypeID()) {
        return (CFDictionaryRef)v;
    }
    return NULL;
}

static int cf_get_double(CFDictionaryRef dict, CFStringRef key, double *out)
{
    CFTypeRef v = CFDictionaryGetValue(dict, key);
    if (!v) {
        return 0;
    }
    if (CFGetTypeID(v) == CFNumberGetTypeID()) {
        double x = 0;
        if (CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &x)) {
            *out = x;
            return 1;
        }
    } else if (CFGetTypeID(v) == CFBooleanGetTypeID()) {
        *out = CFBooleanGetValue((CFBooleanRef)v) ? 1.0 : 0.0;
        return 1;
    }
    return 0;
}

static int cf_get_u64(CFDictionaryRef dict, CFStringRef key, uint64_t *out)
{
    CFTypeRef v = CFDictionaryGetValue(dict, key);
    if (!v || CFGetTypeID(v) != CFNumberGetTypeID()) {
        return 0;
    }
    int64_t x = 0;
    if (CFNumberGetValue((CFNumberRef)v, kCFNumberSInt64Type, &x) && x >= 0) {
        *out = (uint64_t)x;
        return 1;
    }
    return 0;
}

static void collect_gpu_stats(gpu_stats_t *amd, gpu_stats_t *intel)
{
    memset(amd, 0, sizeof(*amd));
    memset(intel, 0, sizeof(*intel));
    amd->powered_off = 1;
    intel->powered_off = 0;

    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(kIOMasterPortDefault, IOServiceMatching("IOAccelerator"), &iter) != KERN_SUCCESS) {
        return;
    }

    io_service_t svc;
    while ((svc = IOIteratorNext(iter)) != 0) {
        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
            char cls[256] = "";
            CFTypeRef clsRef = CFDictionaryGetValue(props, CFSTR("IOClass"));
            if (clsRef && CFGetTypeID(clsRef) == CFStringGetTypeID()) {
                CFStringGetCString((CFStringRef)clsRef, cls, sizeof(cls), kCFStringEncodingUTF8);
            }

            gpu_stats_t *g = NULL;
            if (strstr(cls, "AMD") != NULL) {
                g = amd;
            } else if (strcmp(cls, "IntelAccelerator") == 0) {
                g = intel;
            }

            if (g) {
                g->found = 1;
                CFDictionaryRef agc = cf_dict_get(props, CFSTR("AGCInfo"));
                if (agc) {
                    double off = 0;
                    if (cf_get_double(agc, CFSTR("poweredOffByAGC"), &off) && off == 0.0) {
                        g->powered_off = 0;
                    }
                } else if (g == intel) {
                    g->powered_off = 0;
                }

                CFDictionaryRef ps = cf_dict_get(props, CFSTR("PerformanceStatistics"));
                if (ps) {
                    double d = 0;
                    uint64_t u = 0;
                    if (cf_get_double(ps, CFSTR("Device Utilization %"), &d)) {
                        g->has_util = 1;
                        g->util = (int)lround(d);
                    }
                    if (cf_get_double(ps, CFSTR("Core Clock(MHz)"), &d)) {
                        g->has_core = 1;
                        g->core_mhz = (int)lround(d);
                    }
                    if (cf_get_double(ps, CFSTR("Memory Clock(MHz)"), &d)) {
                        g->has_memclk = 1;
                        g->mem_mhz = (int)lround(d);
                    }
                    if (cf_get_double(ps, CFSTR("Temperature(C)"), &d)) {
                        g->has_temp = 1;
                        g->temp_c = (int)lround(d);
                    }
                    if (cf_get_double(ps, CFSTR("Total Power(W)"), &d)) {
                        g->has_power = 1;
                        g->power_w = (int)lround(d);
                    }
                    if (g == amd && cf_get_u64(ps, CFSTR("inUseVidMemoryBytes"), &u)) {
                        uint64_t freeb = 0;
                        g->has_vram = 1;
                        g->vram_used = u;
                        if (cf_get_u64(ps, CFSTR("vramFreeBytes"), &freeb)) {
                            g->vram_total = u + freeb;
                        }
                    }
                }
            }
            CFRelease(props);
        }
        IOObjectRelease(svc);
    }
    IOObjectRelease(iter);
}

/* ------------------------------------------------------------------ */
/* Вентиляторы и температуры (SMC)                                    */
/* ------------------------------------------------------------------ */

typedef struct {
    int index;
    int has_rpm;    double rpm;
    int has_min;    double min_rpm;
    int has_max;    double max_rpm;
    int has_target; double target_rpm;
    int forced;
    int has_mode;
} fan_info_t;

typedef struct {
    gpu_stats_t amd;
    gpu_stats_t intel;
    fan_info_t fans[12];
    int fan_count;
    int has_gpu_temp;
    double gpu_temp_c;
    int has_cpu_temp;
    double cpu_temp_c;
    int has_control_temp;
    double control_temp_c;
    int fans_controllable;
    int battery_mode;   /* -1 если неизвестно */
    int ac_mode;        /* -1 если неизвестно */
} gpu_snapshot_t;

static void collect_fans(gpu_snapshot_t *s)
{
    double fnum = 0;
    if (smc_open() != 0 || smc_read_double("FNum", &fnum) != 0) {
        return;
    }
    int n = (int)lround(fnum);
    if (n < 0) n = 0;
    if (n > 12) n = 12;

    double force_bits = 0;
    int has_force_bits = (smc_read_double("FS! ", &force_bits) == 0);

    for (int i = 0; i < n; i++) {
        char key[8];
        fan_info_t *f = &s->fans[s->fan_count];
        memset(f, 0, sizeof(*f));
        f->index = i;

        snprintf(key, sizeof(key), "F%dAc", i);
        if (smc_read_double(key, &f->rpm) != 0) {
            continue; /* нет данных о текущих оборотах — пропускаем вентилятор */
        }
        f->has_rpm = 1;
        snprintf(key, sizeof(key), "F%dMn", i);
        f->has_min = (smc_read_double(key, &f->min_rpm) == 0);
        snprintf(key, sizeof(key), "F%dMx", i);
        f->has_max = (smc_read_double(key, &f->max_rpm) == 0);
        snprintf(key, sizeof(key), "F%dTg", i);
        f->has_target = (smc_read_double(key, &f->target_rpm) == 0);

        snprintf(key, sizeof(key), "F%dMd", i);
        double md = 0;
        if (smc_read_double(key, &md) == 0) {
            f->has_mode = 1;
            f->forced = (md >= 0.5) ? 1 : 0;
        } else if (has_force_bits) {
            f->has_mode = 1;
            long bits = (long)lround(force_bits);
            f->forced = ((bits >> i) & 1) ? 1 : 0;
        }
        s->fan_count++;
    }

    double t = 0;
    if (smc_read_double("TGDD", &t) == 0 && t > 0 && t < 150) {
        s->has_gpu_temp = 1;
        s->gpu_temp_c = t;
    }
    if (smc_read_double("TCMX", &t) == 0 && t > 0 && t < 150) {
        s->has_cpu_temp = 1;
        s->cpu_temp_c = t;
    }

    /* Управляющая температура для кривых вентиляторов: максимум из CPU/GPU. */
    double control = -1.0;
    if (s->has_gpu_temp && s->gpu_temp_c > control) {
        control = s->gpu_temp_c;
    }
    if (s->has_cpu_temp && s->cpu_temp_c > control) {
        control = s->cpu_temp_c;
    }
    const char *extra_sensors[] = { "TG0P", "TG1P" };
    for (size_t i = 0; i < sizeof(extra_sensors) / sizeof(extra_sensors[0]); i++) {
        if (smc_read_double(extra_sensors[i], &t) == 0 && t > 0 && t < 150 && t > control) {
            control = t;
        }
    }
    if (control > 0) {
        s->has_control_temp = 1;
        s->control_temp_c = control;
    }

    /*
     * Управление вентиляторами возможно, если есть датчик управляющей
     * температуры и хотя бы у одного вентилятора есть ключи F?Md и F?Tg
     * поддерживаемого типа (flt или fpe2).
     */
    s->fans_controllable = 0;
    if (s->fan_count > 0 && s->has_control_temp) {
        for (int i = 0; i < s->fan_count; i++) {
            char key[8];
            smc_val_t md, tg;
            snprintf(key, sizeof(key), "F%dMd", s->fans[i].index);
            if (smc_read(key, &md) != 0) {
                continue;
            }
            snprintf(key, sizeof(key), "F%dTg", s->fans[i].index);
            if (smc_read(key, &tg) != 0) {
                continue;
            }
            int type_ok = (strcmp(tg.dataType, "flt ") == 0 && tg.dataSize == 4) ||
                          (strcmp(tg.dataType, "fpe2") == 0 && tg.dataSize == 2);
            if (type_ok) {
                s->fans_controllable = 1;
                break;
            }
        }
    }
}

/* ------------------------------------------------------------------ */
/* pmset: режим переключения графики                                  */
/* ------------------------------------------------------------------ */

static const char *pmset_path(void)
{
    if (access("/usr/bin/pmset", X_OK) == 0) {
        return "/usr/bin/pmset";
    }
    if (access("/usr/sbin/pmset", X_OK) == 0) {
        return "/usr/sbin/pmset";
    }
    return NULL;
}

static void read_gpu_modes(int *battery, int *ac)
{
    *battery = -1;
    *ac = -1;
    const char *pmset = pmset_path();
    if (!pmset) {
        return;
    }
    char cmd[256];
    snprintf(cmd, sizeof(cmd), "%s -g custom 2>/dev/null", pmset);
    FILE *f = popen(cmd, "r");
    if (!f) {
        return;
    }
    char line[512];
    int section = 0; /* 1 = battery, 2 = ac */
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, "Battery Power:", 14) == 0) {
            section = 1;
            continue;
        }
        if (strncmp(line, "AC Power:", 9) == 0) {
            section = 2;
            continue;
        }
        char *p = strstr(line, "gpuswitch");
        if (p) {
            p += strlen("gpuswitch");
            while (*p == ' ' || *p == '\t') {
                p++;
            }
            int value = atoi(p);
            if (section == 1) {
                *battery = value;
            } else if (section == 2) {
                *ac = value;
            }
        }
    }
    pclose(f);
}

static int run_set_mode(int mode)
{
    const char *pmset = pmset_path();
    if (!pmset) {
        return -1;
    }
    char num[16];
    snprintf(num, sizeof(num), "%d", mode);
    char *argv[] = { (char *)pmset, "-a", "gpuswitch", num, NULL };
    pid_t pid = 0;
    int rc = posix_spawn(&pid, pmset, NULL, NULL, argv, environ);
    if (rc != 0) {
        return -1;
    }
    int status = 0;
    if (waitpid(pid, &status, 0) < 0) {
        return -1;
    }
    if (WIFEXITED(status) && WEXITSTATUS(status) == 0) {
        return 0;
    }
    return -1;
}

/* ------------------------------------------------------------------ */
/* Сбор снимка и JSON                                                 */
/* ------------------------------------------------------------------ */

static void collect_snapshot(gpu_snapshot_t *s)
{
    memset(s, 0, sizeof(*s));
    collect_gpu_stats(&s->amd, &s->intel);
    collect_fans(s);
    read_gpu_modes(&s->battery_mode, &s->ac_mode);
    smc_close();
}

static void print_gpu_json(const gpu_stats_t *g, const char *vendor, int *first)
{
    if (!g->found) {
        return;
    }
    if (!*first) {
        putchar(',');
    }
    *first = 0;
    printf("{\"vendor\":\"%s\",\"powered_off\":%s", vendor, g->powered_off ? "true" : "false");
    if (g->powered_off) {
        putchar('}');
        return;
    }
    if (g->has_util) {
        printf(",\"utilization_pct\":%d", g->util);
    }
    if (g->has_core) {
        printf(",\"core_clock_mhz\":%d", g->core_mhz);
    }
    if (g->has_memclk) {
        printf(",\"memory_clock_mhz\":%d", g->mem_mhz);
    }
    if (g->has_temp) {
        printf(",\"temperature_c\":%d", g->temp_c);
    }
    if (g->has_power) {
        printf(",\"power_w\":%d", g->power_w);
    }
    if (g->has_vram) {
        printf(",\"vram_used_bytes\":%llu", (unsigned long long)g->vram_used);
        if (g->vram_total > 0) {
            printf(",\"vram_total_bytes\":%llu", (unsigned long long)g->vram_total);
        }
    }
    putchar('}');
}

static void print_mode_json(const gpu_snapshot_t *s)
{
    fputs("{\"battery\":", stdout);
    if (s->battery_mode >= 0) {
        printf("%d", s->battery_mode);
    } else {
        fputs("null", stdout);
    }
    fputs(",\"ac\":", stdout);
    if (s->ac_mode >= 0) {
        printf("%d", s->ac_mode);
    } else {
        fputs("null", stdout);
    }
    putchar('}');
}

static void print_snapshot_json_body(const gpu_snapshot_t *s)
{
    fputs("\"gpus\":[", stdout);
    int first = 1;
    print_gpu_json(&s->amd, "amd", &first);
    print_gpu_json(&s->intel, "intel", &first);
    fputs("],\"fans\":[", stdout);

    for (int i = 0; i < s->fan_count; i++) {
        const fan_info_t *f = &s->fans[i];
        if (i > 0) {
            putchar(',');
        }
        printf("{\"index\":%d,\"rpm\":%.1f", f->index, f->rpm);
        if (f->has_min) {
            printf(",\"min_rpm\":%.1f", f->min_rpm);
        }
        if (f->has_max) {
            printf(",\"max_rpm\":%.1f", f->max_rpm);
        }
        if (f->has_target) {
            printf(",\"target_rpm\":%.1f", f->target_rpm);
        }
        if (f->has_mode) {
            printf(",\"mode\":\"%s\"", f->forced ? "forced" : "auto");
        }
        putchar('}');
    }
    printf("],\"fans_controllable\":%s,\"temps\":{", s->fans_controllable ? "true" : "false");
    int first_temp = 1;
    if (s->has_gpu_temp) {
        double t = floor(s->gpu_temp_c * 10.0 + 0.5) / 10.0;
        printf("\"gpu_c\":%.1f", t);
        first_temp = 0;
    }
    if (s->has_cpu_temp) {
        double t = floor(s->cpu_temp_c * 10.0 + 0.5) / 10.0;
        printf("%s\"cpu_c\":%.1f", first_temp ? "" : ",", t);
        first_temp = 0;
    }
    if (s->has_control_temp) {
        double t = floor(s->control_temp_c * 10.0 + 0.5) / 10.0;
        printf("%s\"control_c\":%.1f", first_temp ? "" : ",", t);
    }
    fputs("},\"gpu_mode\":", stdout);
    print_mode_json(s);
}

static int cmd_status(int json)
{
    gpu_snapshot_t s;
    collect_snapshot(&s);

    if (json) {
        putchar('{');
        print_snapshot_json_body(&s);
        fputs("}\n", stdout);
        return EXIT_OK;
    }

    if (s.amd.found) {
        if (s.amd.powered_off) {
            printf("AMD: выключена (AGC)\n");
        } else {
            printf("AMD: активна, загрузка %d%%, ядро %d МГц, память %d МГц, %d °C, %d Вт",
                   s.amd.util, s.amd.core_mhz, s.amd.mem_mhz, s.amd.temp_c, s.amd.power_w);
            if (s.amd.has_vram) {
                printf(", VRAM %.0f / %.0f МБ", s.amd.vram_used / 1048576.0, s.amd.vram_total / 1048576.0);
            }
            putchar('\n');
        }
    }
    if (s.intel.found) {
        if (s.intel.powered_off) {
            printf("Intel: выключена\n");
        } else {
            printf("Intel: активна, загрузка %d%%\n", s.intel.util);
        }
    }
    for (int i = 0; i < s.fan_count; i++) {
        const fan_info_t *f = &s.fans[i];
        printf("Вентилятор %d: %.0f об/мин", f->index + 1, f->rpm);
        if (f->has_min && f->has_max) {
            printf(" (мин %.0f, макс %.0f)", f->min_rpm, f->max_rpm);
        }
        if (f->has_mode) {
            printf(", режим: %s", f->forced ? "принудительный" : "авто");
        }
        putchar('\n');
    }
    if (s.has_gpu_temp) {
        printf("Температура GPU (SMC): %.1f °C\n", s.gpu_temp_c);
    }
    if (s.has_cpu_temp) {
        printf("Температура CPU (SMC): %.1f °C\n", s.cpu_temp_c);
    }
    if (s.has_control_temp) {
        printf("Управляющая температура (CPU/GPU): %.1f °C\n", s.control_temp_c);
    }
    printf("Режим графики (pmset gpuswitch): батарея=%d, сеть=%d\n", s.battery_mode, s.ac_mode);
    return EXIT_OK;
}

static int cmd_set_mode(int mode, int json)
{
    if (mode < 0 || mode > 2) {
        if (json) {
            fputs("{\"ok\":false,\"error\":\"Недопустимый режим графики (ожидается 0, 1 или 2)\"}\n", stdout);
        } else {
            fprintf(stderr, "gpuctl: недопустимый режим графики: %d\n", mode);
        }
        return EXIT_USAGE;
    }
    if (geteuid() != 0) {
        if (json) {
            fputs("{\"ok\":false,\"error\":\"Требуются права администратора\"}\n", stdout);
        } else {
            fprintf(stderr, "gpuctl: требуются права администратора\n");
        }
        return EXIT_NOPERM;
    }

    int rc = run_set_mode(mode);
    usleep(300 * 1000);

    gpu_snapshot_t s;
    collect_snapshot(&s);

    int ok = (rc == 0) && (s.battery_mode == mode) && (s.ac_mode == mode);

    if (json) {
        printf("{\"ok\":%s,\"requested_mode\":%d,", ok ? "true" : "false", mode);
        if (!ok) {
            if (rc != 0) {
                fputs("\"error\":\"pmset не смог изменить режим графики\",", stdout);
            } else {
                fputs("\"error\":\"Режим графики не подтвердился после изменения\",", stdout);
            }
        }
        fputs("\"gpu_mode\":", stdout);
        print_mode_json(&s);
        fputs(",\"status\":{", stdout);
        print_snapshot_json_body(&s);
        fputs("}}\n", stdout);
    } else if (ok) {
        printf("Режим графики изменён на %d (pmset gpuswitch)\n", mode);
    } else {
        fprintf(stderr, "gpuctl: не удалось изменить режим графики\n");
    }

    return ok ? EXIT_OK : EXIT_ERR;
}

static void usage(FILE *f)
{
    fputs(
        "gpuctl — мониторинг видеокарт и переключение графики на macOS\n"
        "\n"
        "Использование:\n"
        "  gpuctl status [--json]       телеметрия GPU, вентиляторов и режим графики\n"
        "  gpuctl set-mode N [--json]   pmset gpuswitch: 0 — встроенная, 1 — дискретная,\n"
        "                               2 — авто (нужен root)\n",
        f);
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        usage(stderr);
        return EXIT_USAGE;
    }

    const char *cmd = argv[1];
    int json = 0;
    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--json") == 0) {
            json = 1;
        }
    }

    if (strcmp(cmd, "status") == 0) {
        return cmd_status(json);
    }
    if (strcmp(cmd, "set-mode") == 0) {
        if (argc < 3) {
            if (json) {
                fputs("{\"ok\":false,\"error\":\"Не указан режим графики\"}\n", stdout);
            } else {
                usage(stderr);
            }
            return EXIT_USAGE;
        }
        char *end = NULL;
        errno = 0;
        long v = strtol(argv[2], &end, 10);
        if (errno != 0 || end == argv[2] || *end != '\0' || v < 0 || v > 2) {
            if (json) {
                fputs("{\"ok\":false,\"error\":\"Недопустимый режим графики (ожидается 0, 1 или 2)\"}\n", stdout);
            } else {
                fprintf(stderr, "gpuctl: недопустимый режим графики: %s\n", argv[2]);
            }
            return EXIT_USAGE;
        }
        return cmd_set_mode((int)v, json);
    }
    if (strcmp(cmd, "-h") == 0 || strcmp(cmd, "--help") == 0 || strcmp(cmd, "help") == 0) {
        usage(stdout);
        return EXIT_OK;
    }

    fprintf(stderr, "gpuctl: неизвестная команда: %s\n", cmd);
    usage(stderr);
    return EXIT_USAGE;
}
