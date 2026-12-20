/*
 * corectl — управление числом активных ядер Intel CPU в macOS без перезагрузки.
 *
 * Использует штатные Mach-вызовы XNU processor_exit()/processor_start()
 * (доступны на x86_64 начиная с macOS 15). Для изменения состояния нужны
 * права root; команда status работает от обычного пользователя.
 *
 * Команды:
 *   corectl status [--json]   — текущее состояние (JSON или текст)
 *   corectl list              — состояние каждого логического CPU (нужен root)
 *   corectl set N [--json]    — оставить N физических ядер (нужен root)
 *   corectl reset [--json]    — включить все ядра (нужен root)
 */

#include <mach/mach.h>
#include <mach/mach_error.h>
#include <mach/host_priv.h>
#include <mach/host_special_ports.h>
#include <mach/processor.h>
#include <mach/processor_info.h>
#include <sys/sysctl.h>
#include <sys/utsname.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <stdbool.h>

#define EXIT_OK 0
#define EXIT_ERR 1
#define EXIT_USAGE 64
#define EXIT_NOPERM 77

/* ------------------------------------------------------------------ */
/* Вспомогательные функции                                            */
/* ------------------------------------------------------------------ */

static int sysctl_int(const char *name, int *value)
{
    int v = 0;
    size_t len = sizeof(v);
    if (sysctlbyname(name, &v, &len, NULL, 0) != 0) {
        return -1;
    }
    *value = v;
    return 0;
}

static int sysctl_int_def(const char *name, int defval)
{
    int v = defval;
    if (sysctl_int(name, &v) != 0) {
        return defval;
    }
    return v;
}

static void json_print_string(const char *s)
{
    putchar('"');
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        switch (*p) {
        case '"':  fputs("\\\"", stdout); break;
        case '\\': fputs("\\\\", stdout); break;
        case '\n': fputs("\\n", stdout); break;
        case '\r': fputs("\\r", stdout); break;
        case '\t': fputs("\\t", stdout); break;
        default:
            if (*p < 0x20) {
                printf("\\u%04x", *p);
            } else {
                putchar(*p);
            }
        }
    }
    putchar('"');
}

/*
 * Возвращает число потоков на физическое ядро (обычно 2 при Hyper-Threading).
 * Опирается на статические значения CPUID (machdep.cpu.core_count/thread_count),
 * которые не меняются при отключении ядер.
 */
static int threads_per_core(void)
{
    int cores = sysctl_int_def("machdep.cpu.core_count", 0);
    int threads = sysctl_int_def("machdep.cpu.thread_count", 0);
    if (cores <= 0 || threads <= 0 || threads % cores != 0) {
        return 0;
    }
    return threads / cores;
}

static int max_cores(void)
{
    return sysctl_int_def("machdep.cpu.core_count", 0);
}

static int max_threads(void)
{
    return sysctl_int_def("machdep.cpu.thread_count", 0);
}

static int kernel_supported(void)
{
    struct utsname u;
    if (uname(&u) != 0) {
        return 0;
    }
    /* Darwin 24 = macOS 15 (Sequoia), где появились processor_exit/start из user space. */
    int major = atoi(u.release);
    int tpc = threads_per_core();
    return (major >= 24 && tpc >= 1) ? 1 : 0;
}

static void print_status_json_body(void)
{
    int tpc = threads_per_core();
    int cores_max = max_cores();
    int threads_max = max_threads();
    int active_cores = sysctl_int_def("hw.physicalcpu", 0);
    int active_threads = sysctl_int_def("hw.logicalcpu", 0);
    int smt = sysctl_int_def("kern.sched_enable_smt", 1);
    long long l3 = 0;
    size_t l3len = sizeof(l3);
    if (sysctlbyname("hw.l3cachesize", &l3, &l3len, NULL, 0) != 0 || l3 < 0) {
        l3 = 0;
    }
    int l3_mb = (int)((l3 + 512LL * 1024LL) / (1024LL * 1024LL));

    fputs("{", stdout);
    printf("\"max_cores\":%d,", cores_max);
    printf("\"max_threads\":%d,", threads_max);
    printf("\"threads_per_core\":%d,", tpc);
    printf("\"active_cores\":%d,", active_cores);
    printf("\"active_threads\":%d,", active_threads);
    printf("\"l3_cache_mb\":%d,", l3_mb);
    printf("\"smt_sysctl\":%d,", smt);
    printf("\"supported\":%s", kernel_supported() ? "true" : "false");
    fputs("}", stdout);
}

typedef struct {
    int max_cores;
    int max_threads;
    int tpc;
    int active_cores;
    int active_threads;
    int smt_sysctl;
} topo_t;

static int read_topo(topo_t *t)
{
    memset(t, 0, sizeof(*t));
    t->max_cores = max_cores();
    t->max_threads = max_threads();
    t->tpc = threads_per_core();
    t->active_cores = sysctl_int_def("hw.physicalcpu", 0);
    t->active_threads = sysctl_int_def("hw.logicalcpu", 0);
    t->smt_sysctl = sysctl_int_def("kern.sched_enable_smt", 1);
    if (t->max_cores <= 0 || t->max_threads <= 0 || t->tpc <= 0 ||
        t->max_cores * t->tpc != t->max_threads) {
        return -1;
    }
    return 0;
}

/* ------------------------------------------------------------------ */
/* Доступ к Mach-портам процессоров                                   */
/* ------------------------------------------------------------------ */

typedef struct {
    host_priv_t host_priv;
    processor_array_t procs;
    mach_msg_type_number_t count;
} mach_procs_t;

static int mach_procs_open(mach_procs_t *mp, char *errbuf, size_t errlen)
{
    memset(mp, 0, sizeof(*mp));
    mp->host_priv = MACH_PORT_NULL;
    mp->procs = NULL;
    mp->count = 0;

    if (geteuid() != 0) {
        snprintf(errbuf, errlen, "Требуются права администратора");
        return KERN_NO_ACCESS;
    }

    mach_port_t self_host = mach_host_self();
    kern_return_t kr = host_get_host_priv_port(self_host, &mp->host_priv);
    if (kr != KERN_SUCCESS || mp->host_priv == MACH_PORT_NULL) {
        snprintf(errbuf, errlen, "Не удалось получить привилегированный порт хоста: %s (код %d)",
                 mach_error_string(kr), kr);
        return kr ? kr : KERN_FAILURE;
    }

    kr = host_processors(mp->host_priv, &mp->procs, &mp->count);
    if (kr != KERN_SUCCESS || mp->procs == NULL) {
        snprintf(errbuf, errlen, "host_processors: %s (код %d)", mach_error_string(kr), kr);
        return kr ? kr : KERN_FAILURE;
    }
    return KERN_SUCCESS;
}

static int proc_is_running(processor_t port, int expected_slot, bool *running)
{
    processor_basic_info_data_t info;
    mach_msg_type_number_t count = PROCESSOR_BASIC_INFO_COUNT;
    host_t host = MACH_PORT_NULL;

    memset(&info, 0, sizeof(info));
    kern_return_t kr = processor_info(port, PROCESSOR_BASIC_INFO, &host,
                                      (processor_info_t)&info, &count);
    if (host != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), host);
    }
    if (kr != KERN_SUCCESS) {
        return kr;
    }
    if (expected_slot >= 0 && info.slot_num != expected_slot) {
        return KERN_FAILURE;
    }
    *running = info.running ? true : false;
    return KERN_SUCCESS;
}

static void print_kr_error(const char *krname, int code)
{
    printf("\"error_code\":%d,\"kern_return\":%d,\"kern_name\":", code, code);
    json_print_string(krname ? krname : "UNKNOWN");
}

/* ------------------------------------------------------------------ */
/* Команды                                                            */
/* ------------------------------------------------------------------ */

static int cmd_status(int json)
{
    if (json) {
        print_status_json_body();
        putchar('\n');
        return EXIT_OK;
    }

    int tpc = threads_per_core();
    int cores_max = max_cores();
    int active_cores = sysctl_int_def("hw.physicalcpu", 0);
    int active_threads = sysctl_int_def("hw.logicalcpu", 0);

    printf("Ядер активно: %d из %d\n", active_cores, cores_max);
    printf("Потоков активно: %d из %d (потоков на ядро: %d)\n",
           active_threads, max_threads(), tpc);
    printf("Поддержка hotplug: %s\n", kernel_supported() ? "да" : "нет");
    return EXIT_OK;
}

static int cmd_list(void)
{
    char err[512];
    mach_procs_t mp;
    int kr = mach_procs_open(&mp, err, sizeof(err));
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "corectl: %s\n", err);
        return (kr == KERN_NO_ACCESS) ? EXIT_NOPERM : EXIT_ERR;
    }

    topo_t topo;
    if (read_topo(&topo) != 0) {
        fprintf(stderr, "corectl: не удалось определить топологию CPU\n");
        return EXIT_ERR;
    }

    printf("Логических CPU в host_processors: %u (ожидалось %d)\n", mp.count, topo.max_threads);
    for (mach_msg_type_number_t i = 0; i < mp.count; i++) {
        bool running = false;
        int r = proc_is_running(mp.procs[i], (int)i, &running);
        if (r != KERN_SUCCESS) {
            printf("cpu %2u: ошибка processor_info: %s (%d)\n", i, mach_error_string(r), r);
            continue;
        }
        int core = (int)i / topo.tpc;
        int thread = (int)i % topo.tpc;
        printf("cpu %2u  core %d  thread %d  %s  port=%u\n",
               i, core, thread, running ? "ONLINE " : "offline", mp.procs[i]);
    }
    return EXIT_OK;
}

typedef struct {
    int cpu;
    bool online;
} cpu_state_t;

static int query_all_states(mach_procs_t *mp, cpu_state_t *states, int n)
{
    for (int i = 0; i < n; i++) {
        bool running = false;
        int r = proc_is_running(mp->procs[i], i, &running);
        if (r != KERN_SUCCESS) {
            return r;
        }
        states[i].cpu = i;
        states[i].online = running;
    }
    return KERN_SUCCESS;
}

/*
 * Установить число активных физических ядер.
 * Ядро c (0-based) состоит из логических CPU [c*tpc, c*tpc + tpc).
 * Ядро 0 (CPU 0..tpc-1) всегда остаётся онлайн.
 * Возвращает 0 при успехе; при ошибке заполняет error_* и делает rollback.
 */
static int apply_target(int target, char *errbuf, size_t errlen, int *err_kr)
{
    char local_err[512];
    if (!errbuf) {
        errbuf = local_err;
    }
    if (errlen == 0) {
        errlen = sizeof(local_err);
    }
    errbuf[0] = '\0';
    *err_kr = KERN_SUCCESS;

    topo_t topo;
    if (read_topo(&topo) != 0) {
        snprintf(errbuf, errlen, "Не удалось определить топологию процессора");
        *err_kr = KERN_FAILURE;
        return -1;
    }
    if (target < 1 || target > topo.max_cores) {
        snprintf(errbuf, errlen, "Недопустимое число ядер: %d (можно от 1 до %d)", target, topo.max_cores);
        *err_kr = KERN_INVALID_ARGUMENT;
        return -1;
    }
    if (!kernel_supported()) {
        snprintf(errbuf, errlen, "Эта версия macOS/CPU не поддерживает отключение ядер на лету");
        *err_kr = KERN_NOT_SUPPORTED;
        return -1;
    }
    if (topo.smt_sysctl == 0) {
        snprintf(errbuf, errlen, "Hyper-Threading отключён через sysctl kern.sched_enable_smt=0. "
                                 "Включите его командой: sudo sysctl -w kern.sched_enable_smt=1");
        *err_kr = KERN_FAILURE;
        return -1;
    }

    mach_procs_t mp;
    int kr = mach_procs_open(&mp, errbuf, errlen);
    if (kr != KERN_SUCCESS) {
        *err_kr = kr;
        return -1;
    }
    if ((int)mp.count != topo.max_threads) {
        snprintf(errbuf, errlen, "Ядро вернуло %u процессоров, ожидалось %d",
                 mp.count, topo.max_threads);
        *err_kr = KERN_FAILURE;
        return -1;
    }

    int n = topo.max_threads;
    cpu_state_t before[256];
    cpu_state_t current[256];
    if (n > (int)(sizeof(before) / sizeof(before[0]))) {
        snprintf(errbuf, errlen, "Слишком много логических CPU (%d)", n);
        *err_kr = KERN_FAILURE;
        return -1;
    }
    kr = query_all_states(&mp, before, n);
    if (kr != KERN_SUCCESS) {
        snprintf(errbuf, errlen, "Не удалось опросить процессоры: %s (код %d)",
                 mach_error_string(kr), kr);
        *err_kr = kr;
        return -1;
    }
    memcpy(current, before, sizeof(cpu_state_t) * (size_t)n);

    bool desired[256];
    for (int i = 0; i < n; i++) {
        desired[i] = (i < target * topo.tpc);
    }

    int stopped[256];
    int n_stopped = 0;
    int started[256];
    int n_started = 0;
    int failed_cpu = -1;
    char fail_msg[256] = "";

    /* 1. Отключаем всё, что должно уйти offline: от старших ядер к младшим,
     *    внутри ядра — сначала вторичные потоки (HT), затем основные. */
    for (int i = n - 1; i >= 0 && failed_cpu < 0; i--) {
        if (current[i].online && !desired[i]) {
            kr = processor_exit(mp.procs[i]);
            if (kr == KERN_SUCCESS) {
                current[i].online = false;
                stopped[n_stopped++] = i;
            } else if (kr == KERN_NODE_DOWN) {
                current[i].online = false;
            } else {
                failed_cpu = i;
                *err_kr = kr;
                snprintf(fail_msg, sizeof(fail_msg),
                         "Не удалось отключить CPU %d: %s (код %d)",
                         i, mach_error_string(kr), kr);
            }
        }
    }

    /* 2. Включаем всё, что должно стать online: от младших ядер к старшим,
     *    внутри ядра — сначала основные потоки, затем вторичные (HT). */
    for (int i = 0; i < n && failed_cpu < 0; i++) {
        if (!current[i].online && desired[i]) {
            kr = processor_start(mp.procs[i]);
            if (kr == KERN_SUCCESS) {
                bool now_running = false;
                int rr = proc_is_running(mp.procs[i], i, &now_running);
                if (rr != KERN_SUCCESS || !now_running) {
                    failed_cpu = i;
                    *err_kr = (rr != KERN_SUCCESS) ? rr : KERN_FAILURE;
                    snprintf(fail_msg, sizeof(fail_msg),
                             "CPU %d не запустился после processor_start", i);
                    continue;
                }
                current[i].online = true;
                started[n_started++] = i;
            } else {
                bool now_running = false;
                /* KERN_FAILURE здесь часто означает «уже онлайн» — перепроверим. */
                if (proc_is_running(mp.procs[i], i, &now_running) == KERN_SUCCESS && now_running) {
                    current[i].online = true;
                } else {
                    failed_cpu = i;
                    *err_kr = kr;
                    snprintf(fail_msg, sizeof(fail_msg),
                             "Не удалось включить CPU %d: %s (код %d)",
                             i, mach_error_string(kr), kr);
                }
            }
        }
    }

    if (failed_cpu >= 0) {
        snprintf(errbuf, errlen, "%s", fail_msg);
        /* Rollback: сначала гасим то, что успели запустить (в обратном порядке),
         * затем возвращаем то, что успели погасить (в обратном порядке). */
        for (int k = n_started - 1; k >= 0; k--) {
            processor_exit(mp.procs[started[k]]);
        }
        for (int k = n_stopped - 1; k >= 0; k--) {
            processor_start(mp.procs[stopped[k]]);
        }
        return -1;
    }

    /* 3. Проверяем итоговое состояние. */
    kr = query_all_states(&mp, current, n);
    if (kr != KERN_SUCCESS) {
        snprintf(errbuf, errlen, "Не удалось проверить итоговое состояние: %s (код %d)",
                 mach_error_string(kr), kr);
        *err_kr = kr;
        return -1;
    }

    bool ok = true;
    for (int i = 0; i < n; i++) {
        if (current[i].online != desired[i]) {
            ok = false;
        }
    }
    if (!ok) {
        snprintf(errbuf, errlen, "Итоговое состояние не совпало с ожидаемым");
        *err_kr = KERN_FAILURE;
        /* Пытаемся вернуть как было. */
        for (int i = n - 1; i >= 0; i--) {
            if (current[i].online && !before[i].online) {
                processor_exit(mp.procs[i]);
            }
        }
        for (int i = 0; i < n; i++) {
            if (!current[i].online && before[i].online) {
                processor_start(mp.procs[i]);
            }
        }
        return -1;
    }

    return 0;
}

static int cmd_set(int target, int json)
{
    /* Небольшая пауза не нужна: processor_exit/start синхронны. */
    topo_t topo;
    if (read_topo(&topo) != 0) {
        if (json) {
            fputs("{\"ok\":false,", stdout);
            print_kr_error("TOPOLOGY", KERN_FAILURE);
            fputs(",\"error\":\"Не удалось определить топологию процессора\"}\n", stdout);
        } else {
            fprintf(stderr, "corectl: не удалось определить топологию процессора\n");
        }
        return EXIT_ERR;
    }

    char err[512];
    int kr = KERN_SUCCESS;
    int rc = apply_target(target, err, sizeof(err), &kr);

    topo_t after;
    read_topo(&after);

    if (json) {
        fputs("{", stdout);
        printf("\"ok\":%s,", rc == 0 ? "true" : "false");
        printf("\"requested_cores\":%d,", target);
        printf("\"active_cores\":%d,", after.active_cores);
        printf("\"active_threads\":%d,", after.active_threads);
        printf("\"max_cores\":%d,", topo.max_cores);
        printf("\"max_threads\":%d,", topo.max_threads);
        printf("\"threads_per_core\":%d,", topo.tpc);
        if (rc == 0) {
            fputs("\"status\":", stdout);
            print_status_json_body();
        } else {
            print_kr_error(mach_error_string(kr), kr);
            fputs(",\"error\":", stdout);
            json_print_string(err);
        }
        fputs("}\n", stdout);
    } else if (rc == 0) {
        printf("Готово: активно ядер %d из %d, потоков %d из %d\n",
               after.active_cores, topo.max_cores, after.active_threads, topo.max_threads);
    } else {
        fprintf(stderr, "corectl: %s\n", err);
    }

    if (rc == 0) {
        return EXIT_OK;
    }
    return (kr == KERN_NO_ACCESS) ? EXIT_NOPERM : EXIT_ERR;
}

static void usage(FILE *f)
{
    fputs(
        "corectl — отключение/включение ядер CPU в macOS без перезагрузки\n"
        "\n"
        "Использование:\n"
        "  corectl status [--json]   текущее состояние (без root)\n"
        "  corectl list              состояние каждого логического CPU (root)\n"
        "  corectl set N [--json]    оставить N физических ядер (root, 1..max)\n"
        "  corectl reset [--json]    вернуть все ядра (root)\n",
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
    if (strcmp(cmd, "list") == 0) {
        return cmd_list();
    }
    if (strcmp(cmd, "reset") == 0) {
        topo_t topo;
        if (read_topo(&topo) != 0) {
            fprintf(stderr, "corectl: не удалось определить топологию процессора\n");
            return EXIT_ERR;
        }
        return cmd_set(topo.max_cores, json);
    }
    if (strcmp(cmd, "set") == 0) {
        if (argc < 3) {
            if (json) {
                fputs("{\"ok\":false,\"error\":\"Не указано число ядер\"}\n", stdout);
            } else {
                usage(stderr);
            }
            return EXIT_USAGE;
        }
        char *end = NULL;
        errno = 0;
        long v = strtol(argv[2], &end, 10);
        if (errno != 0 || end == argv[2] || *end != '\0' || v < 1 || v > 256) {
            if (json) {
                fputs("{\"ok\":false,\"error\":\"Некорректное число ядер\"}\n", stdout);
            } else {
                fprintf(stderr, "corectl: некорректное число ядер: %s\n", argv[2]);
            }
            return EXIT_USAGE;
        }
        return cmd_set((int)v, json);
    }
    if (strcmp(cmd, "-h") == 0 || strcmp(cmd, "--help") == 0 || strcmp(cmd, "help") == 0) {
        usage(stdout);
        return EXIT_OK;
    }

    fprintf(stderr, "corectl: неизвестная команда: %s\n", cmd);
    usage(stderr);
    return EXIT_USAGE;
}
