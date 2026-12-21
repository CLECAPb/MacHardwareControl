/*
 * turboctl — управление Intel Turbo Boost на macOS через DisableTurboBoost.kext.
 *
 * Команды:
 *   turboctl status [--json]                — состояние (без root)
 *   turboctl on [--json]                    — включить Turbo Boost (выгрузить kext, root)
 *   turboctl off [--json] [--source <dir>]  — отключить Turbo Boost (загрузить kext, root)
 *
 * При выключении Turbo Boost расширение ядра загружается из
 * /Library/PrivilegedHelperTools/yadra/DisableTurboBoost.64bits.kext.
 * Для режима «спрашивать пароль» без установленного помощника можно передать
 * --source <каталог с DisableTurboBoost.64bits.kext>: turboctl скопирует его
 * в служебный каталог helper'а.
 */

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

#define EXIT_OK 0
#define EXIT_ERR 1
#define EXIT_USAGE 64
#define EXIT_NOPERM 77

#define KEXT_BUNDLE_ID "com.rugarciap.DisableTurboBoost"
#define HELPER_DIR "/Library/PrivilegedHelperTools/yadra"
#define KEXT_DST_DIR HELPER_DIR "/DisableTurboBoost.64bits.kext"

#define KEXTUTIL_PATH "/usr/bin/kextutil"
#define KEXTUNLOAD_PATH "/sbin/kextunload"
#define KMUTIL_PATH "/usr/bin/kmutil"
#define KEXTSTAT_PATH "/usr/sbin/kextstat"

static void json_string(const char *s)
{
    putchar('"');
    for (const unsigned char *p = (const unsigned char *)s; p && *p; p++) {
        switch (*p) {
        case '"': fputs("\\\"", stdout); break;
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

static long long sysctl_ll(const char *name)
{
    long long v = 0;
    size_t len = sizeof(v);
    if (sysctlbyname(name, &v, &len, NULL, 0) != 0) {
        return 0;
    }
    return v;
}

/* Запуск процесса с захватом stdout+stderr в буфер. */
static int run_capture(char *const argv[], char *out, size_t outcap)
{
    if (out && outcap > 0) {
        out[0] = '\0';
    }
    int fds[2];
    if (pipe(fds) != 0) {
        return -1;
    }
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, fds[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&actions, fds[0]);
    posix_spawn_file_actions_addclose(&actions, fds[1]);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, argv[0], &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    close(fds[1]);
    if (rc != 0) {
        close(fds[0]);
        return -1;
    }

    size_t total = 0;
    char buf[4096];
    for (;;) {
        ssize_t n = read(fds[0], buf, sizeof(buf));
        if (n > 0) {
            if (out && outcap > 1 && total < outcap - 1) {
                size_t room = outcap - 1 - total;
                size_t take = ((size_t)n < room) ? (size_t)n : room;
                memcpy(out + total, buf, take);
                total += take;
            }
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    close(fds[0]);
    if (out && outcap > 0) {
        out[total] = '\0';
    }
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            return -1;
        }
    }
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    return -1;
}

static int is_arm_mac(void)
{
    int arm = 0;
    if (sysctl_int("hw.optional.arm64", &arm) == 0 && arm != 0) {
        return 1;
    }
    return 0;
}

/*
 * Возвращает 1, если состояние удалось определить; loaded — загружен ли kext
 * (загруженный kext = Turbo Boost отключён).
 */
static int kext_loaded(int *loaded)
{
    *loaded = 0;
    char out[1 << 20];
    char *ks[] = { (char *)KEXTSTAT_PATH, "-l", NULL };
    int rc = run_capture(ks, out, sizeof(out));
    if (rc == 0 && out[0] != '\0') {
        *loaded = strstr(out, KEXT_BUNDLE_ID) != NULL;
        return 1;
    }
    char *km[] = { (char *)KMUTIL_PATH, "showloaded", "--list-only", NULL };
    rc = run_capture(km, out, sizeof(out));
    if (rc == 0) {
        *loaded = strstr(out, KEXT_BUNDLE_ID) != NULL;
        return 1;
    }
    return 0;
}

static void print_status_fields(void)
{
    int arm = is_arm_mac();
    long long freq = sysctl_ll("hw.cpufrequency");
    int base_mhz = (int)(freq / 1000000LL);
    if (base_mhz <= 0) {
        int mhz = 0;
        if (sysctl_int("hw.cpufrequency_min", &mhz) == 0) {
            base_mhz = mhz / 1000000;
        }
    }
    int ratio = 0;
    if (sysctl_int("machdep.xcpm.hard_plimit_max_100mhz_ratio", &ratio) != 0 || ratio <= 0) {
        sysctl_int("machdep.xcpm.soft_plimit_max_100mhz_ratio", &ratio);
    }
    int base_ratio = (base_mhz + 99) / 100;
    int max_mhz = ratio * 100;
    if (max_mhz < base_mhz) {
        max_mhz = base_mhz;
    }
    int loaded = 0;
    int known = kext_loaded(&loaded);
    int supported = (!arm && base_mhz > 0 && max_mhz > base_mhz) ? 1 : 0;
    int dst_exists = access(KEXT_DST_DIR, R_OK) == 0 ? 1 : 0;
    (void)base_ratio;

    printf("\"supported\":%s,", supported ? "true" : "false");
    printf("\"known\":%s,", known ? "true" : "false");
    printf("\"kext_loaded\":%s,", loaded ? "true" : "false");
    if (known) {
        printf("\"turbo_enabled\":%s,", loaded ? "false" : "true");
    } else {
        fputs("\"turbo_enabled\":null,", stdout);
    }
    printf("\"kext_installed\":%s,", dst_exists ? "true" : "false");
    printf("\"base_mhz\":%d,", base_mhz);
    printf("\"max_mhz\":%d,", max_mhz);
    printf("\"arm\":%s", arm ? "true" : "false");
}

static int cmd_status(int json)
{
    if (json) {
        fputs("{", stdout);
        print_status_fields();
        fputs("}\n", stdout);
        return EXIT_OK;
    }
    int loaded = 0;
    int known = kext_loaded(&loaded);
    if (!known) {
        printf("Состояние Turbo Boost: неизвестно\n");
        return EXIT_ERR;
    }
    printf("Turbo Boost: %s\n", loaded ? "выключен" : "включён");
    return EXIT_OK;
}

/* ------------------------------------------------------------------ */
/* Копирование kext в служебный каталог                               */
/* ------------------------------------------------------------------ */

static int rm_rf(const char *path)
{
    struct stat st;
    if (lstat(path, &st) != 0) {
        return errno == ENOENT ? 0 : -1;
    }
    if (S_ISDIR(st.st_mode)) {
        DIR *d = opendir(path);
        if (!d) {
            return -1;
        }
        struct dirent *ent;
        int ok = 0;
        while ((ent = readdir(d)) != NULL) {
            if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) {
                continue;
            }
            char child[2048];
            snprintf(child, sizeof(child), "%s/%s", path, ent->d_name);
            if (rm_rf(child) != 0) {
                ok = -1;
            }
        }
        closedir(d);
        if (rmdir(path) != 0) {
            ok = -1;
        }
        return ok;
    }
    return unlink(path);
}

static int copy_file_raw(const char *src, const char *dst, mode_t mode)
{
    int in = open(src, O_RDONLY);
    if (in < 0) {
        return -1;
    }
    int out = open(dst, O_WRONLY | O_CREAT | O_TRUNC, mode);
    if (out < 0) {
        close(in);
        return -1;
    }
    char buf[65536];
    ssize_t n;
    int ok = 0;
    while ((n = read(in, buf, sizeof(buf))) > 0) {
        ssize_t off = 0;
        while (off < n) {
            ssize_t w = write(out, buf + off, (size_t)(n - off));
            if (w < 0) {
                if (errno == EINTR) continue;
                ok = -1;
                break;
            }
            off += w;
        }
        if (ok != 0) break;
    }
    if (n < 0) ok = -1;
    close(in);
    close(out);
    if (ok != 0) {
        unlink(dst);
        return -1;
    }
    if (chmod(dst, mode) != 0 || chown(dst, 0, 0) != 0) {
        return -1;
    }
    return 0;
}

static int copy_tree(const char *src, const char *dst)
{
    struct stat st;
    if (lstat(src, &st) != 0) {
        return -1;
    }
    if (S_ISDIR(st.st_mode)) {
        if (mkdir(dst, 0755) != 0 && errno != EEXIST) {
            return -1;
        }
        if (chmod(dst, 0755) != 0 || chown(dst, 0, 0) != 0) {
            return -1;
        }
        DIR *d = opendir(src);
        if (!d) {
            return -1;
        }
        struct dirent *ent;
        int ok = 0;
        while ((ent = readdir(d)) != NULL) {
            if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) {
                continue;
            }
            char sChild[2048];
            char dChild[2048];
            snprintf(sChild, sizeof(sChild), "%s/%s", src, ent->d_name);
            snprintf(dChild, sizeof(dChild), "%s/%s", dst, ent->d_name);
            if (copy_tree(sChild, dChild) != 0) {
                ok = -1;
                break;
            }
        }
        closedir(d);
        return ok;
    }
    if (S_ISREG(st.st_mode)) {
        mode_t mode = (st.st_mode & S_IXUSR) ? 0755 : 0644;
        return copy_file_raw(src, dst, mode);
    }
    return -1;
}

static int install_kext_from(const char *sourceDir)
{
    if (mkdir(HELPER_DIR, 0755) != 0 && errno != EEXIST) {
        return -1;
    }
    if (rm_rf(KEXT_DST_DIR) != 0) {
        return -1;
    }
    return copy_tree(sourceDir, KEXT_DST_DIR);
}

static void fail_json(const char *code, const char *message)
{
    fputs("{\"ok\":false", stdout);
    if (code) {
        fputs(",\"error_code\":", stdout);
        json_string(code);
    }
    fputs(",\"error\":", stdout);
    json_string(message);
    fputs("}\n", stdout);
}

static void print_status_json_object(void)
{
    fputs("\"status\":{", stdout);
    print_status_fields();
    fputs("}", stdout);
}

static int cmd_on(int json)
{
    char out[4096];
    char *unload[] = { (char *)KEXTUNLOAD_PATH, "-b", (char *)KEXT_BUNDLE_ID, NULL };
    int rc = run_capture(unload, out, sizeof(out));
    if (rc != 0) {
        char *km[] = { (char *)KMUTIL_PATH, "unload", "-b", (char *)KEXT_BUNDLE_ID, NULL };
        char out2[4096];
        rc = run_capture(km, out2, sizeof(out2));
        if (out2[0] != '\0') {
            snprintf(out, sizeof(out), "%s", out2);
        }
    }
    int loaded = 0;
    int known = kext_loaded(&loaded);
    int ok = (known && !loaded) ? 1 : 0;
    if (json) {
        fputs("{", stdout);
        printf("\"ok\":%s", ok ? "true" : "false");
        if (!ok) {
            fputs(",\"error_code\":\"kext_unload_failed\",\"error\":", stdout);
            json_string(out[0] ? out : "Не удалось включить Turbo Boost (выгрузить расширение)");
        }
        fputs(",", stdout);
        print_status_json_object();
        fputs("}\n", stdout);
    } else if (ok) {
        printf("Turbo Boost включён\n");
    } else {
        fprintf(stderr, "turboctl: не удалось включить Turbo Boost%s%s\n",
                out[0] ? ": " : "", out[0] ? out : "");
    }
    return ok ? EXIT_OK : EXIT_ERR;
}

static int cmd_off(int json, const char *sourceDir)
{
    char err[2048];
    err[0] = '\0';

    if (sourceDir && sourceDir[0]) {
        if (install_kext_from(sourceDir) != 0) {
            snprintf(err, sizeof(err), "Не удалось скопировать расширение Turbo Boost в служебный каталог (%s)",
                     strerror(errno));
            if (json) {
                fail_json("kext_copy_failed", err);
            } else {
                fprintf(stderr, "turboctl: %s\n", err);
            }
            return EXIT_ERR;
        }
    }

    int loaded = 0;
    int known = kext_loaded(&loaded);
    if (known && loaded) {
        if (json) {
            fputs("{\"ok\":true,", stdout);
            print_status_json_object();
            fputs("}\n", stdout);
        } else {
            printf("Turbo Boost уже выключен\n");
        }
        return EXIT_OK;
    }

    if (access(KEXT_DST_DIR, R_OK) != 0) {
        snprintf(err, sizeof(err), "Расширение Turbo Boost не установлено (%s)", KEXT_DST_DIR);
        if (json) {
            fail_json("kext_missing", err);
        } else {
            fprintf(stderr, "turboctl: %s\n", err);
        }
        return EXIT_ERR;
    }

    char out[4096];
    out[0] = '\0';
    char *load[] = { (char *)KEXTUTIL_PATH, (char *)KEXT_DST_DIR, NULL };
    int rc = run_capture(load, out, sizeof(out));
    if (rc != 0) {
        char *km[] = { (char *)KMUTIL_PATH, "load", "-p", (char *)KEXT_DST_DIR, NULL };
        char out2[4096];
        rc = run_capture(km, out2, sizeof(out2));
        if (out2[0] != '\0') {
            snprintf(out, sizeof(out), "%s", out2);
        }
    }
    loaded = 0;
    known = kext_loaded(&loaded);
    int ok = (known && loaded) ? 1 : 0;
    if (json) {
        fputs("{", stdout);
        printf("\"ok\":%s", ok ? "true" : "false");
        if (!ok) {
            fputs(",\"error_code\":\"kext_load_failed\",\"detail\":", stdout);
            json_string(out);
            fputs(",\"error\":\"Не удалось загрузить расширение Turbo Boost. Разрешите его в «Системные настройки» → «Конфиденциальность и безопасность» и перезагрузите Mac.\"", stdout);
        }
        fputs(",", stdout);
        print_status_json_object();
        fputs("}\n", stdout);
    } else if (ok) {
        printf("Turbo Boost выключен\n");
    } else {
        fprintf(stderr, "turboctl: не удалось выключить Turbo Boost%s%s\n",
                out[0] ? ": " : "", out[0] ? out : "");
    }
    return ok ? EXIT_OK : EXIT_ERR;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        fputs("Использование: turboctl status|on|off [--json] [--source <dir>]\n", stderr);
        return EXIT_USAGE;
    }
    int json = 0;
    const char *source = NULL;
    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--json") == 0) {
            json = 1;
        } else if (strcmp(argv[i], "--source") == 0 && i + 1 < argc) {
            source = argv[++i];
        }
    }
    if (strcmp(argv[1], "status") == 0) {
        return cmd_status(json);
    }
    if (strcmp(argv[1], "on") == 0 || strcmp(argv[1], "off") == 0) {
        if (geteuid() != 0) {
            if (json) {
                fail_json("no_root", "Требуются права администратора");
            } else {
                fputs("turboctl: требуются права администратора\n", stderr);
            }
            return EXIT_NOPERM;
        }
        if (strcmp(argv[1], "on") == 0) {
            return cmd_on(json);
        }
        return cmd_off(json, source);
    }
    fputs("Неизвестная команда\n", stderr);
    return EXIT_USAGE;
}
