/*
 * yadrasetup — установка/удаление фонового помощника local.yadra.helper (root).
 *
 * Команды:
 *   yadrasetup install <stagedDir> <supportDir>
 *   yadrasetup uninstall
 *
 * install: копирует yadrad и corectl в /Library/PrivilegedHelperTools/yadra/,
 *          создаёт LaunchDaemon /Library/LaunchDaemons/local.yadra.helper.plist
 *          и загружает его через launchctl bootstrap system.
 * uninstall: выгружает LaunchDaemon и удаляет установленные файлы.
 *
 * Ответ — JSON {"ok":true} или {"ok":false,"error":"..."}.
 */

#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

#define HELPER_DIR "/Library/PrivilegedHelperTools/yadra"
#define YADRAD_PATH HELPER_DIR "/yadrad"
#define CORECTL_PATH HELPER_DIR "/corectl"
#define YADRASETUP_PATH HELPER_DIR "/yadrasetup"
#define TURBOTL_PATH HELPER_DIR "/turboctl"
#define KEXT_DIR HELPER_DIR "/DisableTurboBoost.64bits.kext"
#define VERSION_PATH HELPER_DIR "/version"
/* Должна совпадать с LaunchManager.bundledHelperVersion в приложении. */
#define HELPER_VERSION "2"
#define KEXT_BUNDLE_ID "com.rugarciap.DisableTurboBoost"
#define RM_PATH "/bin/rm"
#define CP_PATH "/bin/cp"
#define KEXTUNLOAD_PATH "/sbin/kextunload"
#define KMUTIL_PATH "/usr/bin/kmutil"
#define DAEMON_LABEL "local.yadra.helper"
#define DAEMON_PLIST "/Library/LaunchDaemons/local.yadra.helper.plist"
#define LAUNCHCTL "/bin/launchctl"
#define READY_PATH "/var/run/yadra-helper.ready"

static void json_escape_print(const char *s)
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

static int fail_json(const char *message)
{
    fputs("{\"ok\":false,\"error\":", stdout);
    json_escape_print(message);
    fputs("}\n", stdout);
    return 1;
}

static int run_cmd(char *const argv[])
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

static int copy_file(const char *src, const char *dst, mode_t mode)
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
    if (chmod(dst, mode) != 0) {
        return -1;
    }
    if (chown(dst, 0, 0) != 0) {
        return -1;
    }
    return 0;
}

static char *xml_escape(const char *s)
{
    size_t len = strlen(s);
    char *out = malloc(len * 6 + 1);
    if (!out) {
        return NULL;
    }
    char *p = out;
    for (const char *q = s; *q; q++) {
        switch (*q) {
        case '&': memcpy(p, "&amp;", 5); p += 5; break;
        case '<': memcpy(p, "&lt;", 4); p += 4; break;
        case '>': memcpy(p, "&gt;", 4); p += 4; break;
        case '"': memcpy(p, "&quot;", 6); p += 6; break;
        case '\'': memcpy(p, "&apos;", 6); p += 6; break;
        default: *p++ = *q; break;
        }
    }
    *p = '\0';
    return out;
}

static int write_daemon_plist(const char *supportDir)
{
    char *escaped = xml_escape(supportDir);
    if (!escaped) {
        return -1;
    }
    char plist[8192];
    int n = snprintf(plist, sizeof(plist),
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        "<plist version=\"1.0\">\n"
        "<dict>\n"
        "    <key>Label</key>\n"
        "    <string>" DAEMON_LABEL "</string>\n"
        "    <key>ProgramArguments</key>\n"
        "    <array>\n"
        "        <string>" YADRAD_PATH "</string>\n"
        "        <string>%s</string>\n"
        "    </array>\n"
        "    <key>RunAtLoad</key>\n"
        "    <true/>\n"
        "    <key>KeepAlive</key>\n"
        "    <true/>\n"
        "</dict>\n"
        "</plist>\n", escaped);
    free(escaped);
    if (n <= 0 || (size_t)n >= sizeof(plist)) {
        return -1;
    }
    int out = open(DAEMON_PLIST, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (out < 0) {
        return -1;
    }
    size_t off = 0;
    size_t total = (size_t)n;
    int ok = 0;
    while (off < total) {
        ssize_t w = write(out, plist + off, total - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            ok = -1;
            break;
        }
        off += (size_t)w;
    }
    close(out);
    if (ok != 0) {
        unlink(DAEMON_PLIST);
        return -1;
    }
    if (chmod(DAEMON_PLIST, 0644) != 0 || chown(DAEMON_PLIST, 0, 0) != 0) {
        return -1;
    }
    return 0;
}

static int write_version_file(void)
{
    int fd = open(VERSION_PATH, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        return -1;
    }
    const char *text = HELPER_VERSION "\n";
    size_t len = strlen(text);
    ssize_t n = write(fd, text, len);
    close(fd);
    if (n != (ssize_t)len) {
        unlink(VERSION_PATH);
        return -1;
    }
    if (chmod(VERSION_PATH, 0644) != 0 || chown(VERSION_PATH, 0, 0) != 0) {
        unlink(VERSION_PATH);
        return -1;
    }
    return 0;
}

static int cmd_install(const char *stagedDir, const char *supportDir)
{
    char srcYadrad[1024];
    char srcCorectl[1024];
    char srcSetup[1024];
    char srcTurboctl[1024];
    char srcKext[1024];
    snprintf(srcYadrad, sizeof(srcYadrad), "%s/yadrad", stagedDir);
    snprintf(srcCorectl, sizeof(srcCorectl), "%s/corectl", stagedDir);
    snprintf(srcSetup, sizeof(srcSetup), "%s/yadrasetup", stagedDir);
    snprintf(srcTurboctl, sizeof(srcTurboctl), "%s/turboctl", stagedDir);
    snprintf(srcKext, sizeof(srcKext), "%s/DisableTurboBoost.64bits.kext", stagedDir);

    if (access(srcYadrad, R_OK) != 0 || access(srcCorectl, R_OK) != 0) {
        return fail_json("Во временной папке нет компонентов yadrad/corectl");
    }
    if (access(srcSetup, R_OK) != 0) {
        return fail_json("Во временной папке нет установщика yadrasetup");
    }
    if (access(srcTurboctl, R_OK) != 0 || access(srcKext, R_OK) != 0) {
        return fail_json("Во временной папке нет компонентов Turbo Boost");
    }
    struct stat st;
    if (stat(supportDir, &st) != 0 || !S_ISDIR(st.st_mode)) {
        return fail_json("Папка состояния приложения не найдена");
    }

    /*
     * Сначала останавливаем старый демон: при обновлении поверх работающего
     * yadrad нельзя перезаписать исполняемый файл (ETXTBSY).
     */
    char *bootout[] = { LAUNCHCTL, "bootout", "system/" DAEMON_LABEL, NULL };
    (void)run_cmd(bootout);
    usleep(250 * 1000);

    if (mkdir(HELPER_DIR, 0755) != 0 && errno != EEXIST) {
        return fail_json("Не удалось создать /Library/PrivilegedHelperTools/yadra");
    }
    if (chmod(HELPER_DIR, 0755) != 0 || chown(HELPER_DIR, 0, 0) != 0) {
        return fail_json("Не удалось выставить права на папку помощника");
    }

    if (copy_file(srcYadrad, YADRAD_PATH, 0755) != 0) {
        return fail_json("Не удалось установить yadrad");
    }
    if (copy_file(srcCorectl, CORECTL_PATH, 0755) != 0) {
        return fail_json("Не удалось установить corectl");
    }
    /* Копия установщика в каталоге помощника — для ручного удаления:
     * sudo /Library/PrivilegedHelperTools/yadra/yadrasetup uninstall */
    if (copy_file(srcSetup, YADRASETUP_PATH, 0755) != 0) {
        return fail_json("Не удалось установить yadrasetup");
    }
    if (copy_file(srcTurboctl, TURBOTL_PATH, 0755) != 0) {
        return fail_json("Не удалось установить turboctl");
    }
    {
        char *rmKext[] = { (char *)RM_PATH, "-rf", (char *)KEXT_DIR, NULL };
        (void)run_cmd(rmKext);
        char *cpKext[] = { (char *)CP_PATH, "-R", srcKext, (char *)KEXT_DIR, NULL };
        if (run_cmd(cpKext) != 0) {
            return fail_json("Не удалось установить расширение Turbo Boost");
        }
        char *chownKext[] = { "/usr/sbin/chown", "-R", "root:wheel", (char *)KEXT_DIR, NULL };
        (void)run_cmd(chownKext);
    }
    if (write_version_file() != 0) {
        return fail_json("Не удалось записать версию помощника");
    }
    if (write_daemon_plist(supportDir) != 0) {
        return fail_json("Не удалось записать LaunchDaemon plist");
    }

    char *enable[] = { LAUNCHCTL, "enable", "system/" DAEMON_LABEL, NULL };
    (void)run_cmd(enable);

    unlink(READY_PATH);
    int rc = -1;
    char *bootstrap[] = { LAUNCHCTL, "bootstrap", "system", DAEMON_PLIST, NULL };
    for (int attempt = 0; attempt < 5; attempt++) {
        rc = run_cmd(bootstrap);
        if (rc == 0) {
            break;
        }
        (void)run_cmd(bootout);
        usleep(300 * 1000);
    }
    if (rc != 0) {
        unlink(DAEMON_PLIST);
        return fail_json("launchctl bootstrap не смог загрузить фоновый помощник");
    }

    /*
     * Ждём, пока yadrad выполнит первый цикл (прочитает state.conf и
     * зафиксирует baseline). Только после этого приложение запишет первое
     * действие пользователя — демон гарантированно увидит его как изменение.
     */
    for (int i = 0; i < 80; i++) {
        if (access(READY_PATH, F_OK) == 0) {
            break;
        }
        usleep(100 * 1000);
    }
    unlink(READY_PATH);

    fputs("{\"ok\":true}\n", stdout);
    return 0;
}

static int cmd_uninstall(void)
{
    char *bootout[] = { LAUNCHCTL, "bootout", "system/" DAEMON_LABEL, NULL };
    (void)run_cmd(bootout);
    usleep(400 * 1000); /* даём yadrad вернуть вентиляторы в авторежим */

    /* Возвращаем штатный Turbo Boost: выгружаем расширение, если оно активно. */
    {
        char *unload[] = { (char *)KEXTUNLOAD_PATH, "-b", (char *)KEXT_BUNDLE_ID, NULL };
        if (run_cmd(unload) != 0) {
            char *km[] = { (char *)KMUTIL_PATH, "unload", "-b", (char *)KEXT_BUNDLE_ID, NULL };
            (void)run_cmd(km);
        }
    }

    unlink(DAEMON_PLIST);
    {
        char *rmHelper[] = { (char *)RM_PATH, "-rf", (char *)HELPER_DIR, NULL };
        (void)run_cmd(rmHelper);
    }
    unlink(READY_PATH);

    fputs("{\"ok\":true}\n", stdout);
    return 0;
}

int main(int argc, char **argv)
{
    if (geteuid() != 0) {
        return fail_json("Требуются права администратора");
    }
    if (argc < 2) {
        return fail_json("Не указана команда (install или uninstall)");
    }
    if (strcmp(argv[1], "install") == 0) {
        if (argc < 4) {
            return fail_json("Использование: yadrasetup install <stagedDir> <supportDir>");
        }
        return cmd_install(argv[2], argv[3]);
    }
    if (strcmp(argv[1], "uninstall") == 0) {
        return cmd_uninstall();
    }
    return fail_json("Неизвестная команда");
}
