#import <Foundation/Foundation.h>
#import <Security/Authorization.h>
#import <Security/AuthorizationTags.h>
#import "PrivilegedRunner.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static char *ct_strdup(const char *s)
{
    if (!s) {
        return NULL;
    }
    size_t n = strlen(s) + 1;
    char *p = malloc(n);
    if (p) {
        memcpy(p, s, n);
    }
    return p;
}

static void set_error(char **outError, NSString *message)
{
    if (outError) {
        *outError = ct_strdup(message.UTF8String);
    }
}

void ct_free(void *ptr)
{
    free(ptr);
}

static BOOL ct_use_english(void)
{
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    id value = [defaults objectForKey:@"useEnglishV1"];
    if (!value) {
        return YES;
    }
    return [defaults boolForKey:@"useEnglishV1"];
}

static NSString *ct_L(NSString *ru, NSString *en)
{
    return ct_use_english() ? en : ru;
}

static NSString *auth_error_message(OSStatus st)
{
    switch (st) {
    case errAuthorizationCanceled:
        return ct_L(@"Авторизация отменена — изменения не применены.",
                    @"Authorization was canceled — no changes were made.");
    case errAuthorizationDenied:
        return ct_L(@"В доступе отказано.", @"Access denied.");
    case errAuthorizationInteractionNotAllowed:
        return ct_L(@"Ввод пароля администратора сейчас недоступен.",
                    @"Administrator password entry is currently unavailable.");
    default:
        return ct_L([NSString stringWithFormat:@"Не удалось получить права администратора (код %d).", (int)st],
                    [NSString stringWithFormat:@"Couldn’t obtain administrator rights (code %d).", (int)st]);
    }
}

int ct_run_privileged(const char *toolPath,
                      const char *const *args,
                      int argc,
                      const char *prompt,
                      char **outOutput,
                      char **outError)
{
    if (outOutput) {
        *outOutput = NULL;
    }
    if (outError) {
        *outError = NULL;
    }

    if (!toolPath || access(toolPath, X_OK) != 0) {
        set_error(outError, ct_L(@"Вспомогательная программа не найдена в приложении.",
                                 @"The helper tool is missing from the app bundle."));
        return CT_ERR_TOOL_MISSING;
    }
    if (argc < 0 || (argc > 0 && !args)) {
        set_error(outError, ct_L(@"Некорректные аргументы запуска.", @"Invalid launch arguments."));
        return CT_ERR_TOOL_MISSING;
    }

    AuthorizationRef auth = NULL;
    OSStatus st = AuthorizationCreate(NULL, kAuthorizationEmptyEnvironment,
                                      kAuthorizationFlagDefaults, &auth);
    if (st != errAuthorizationSuccess || auth == NULL) {
        set_error(outError, auth_error_message(st));
        return (int)st;
    }

    AuthorizationItem right = { kAuthorizationRightExecute, strlen(toolPath), (void *)toolPath, 0 };
    AuthorizationRights rights = { 1, &right };

    NSString *defaultPromptNS = ct_L(@"«Hardware Control» запрашивает права администратора, чтобы изменить настройки. "
                                     "Введите пароль администратора, чтобы продолжить.",
                                     @"Hardware Control is requesting administrator rights to change settings. "
                                     "Enter your administrator password to continue.");
    const char *defaultPrompt = defaultPromptNS.UTF8String;
    const char *effectivePrompt = (prompt && prompt[0] != '\0') ? prompt : defaultPrompt;
    AuthorizationItem envItems[] = {
        { kAuthorizationEnvironmentPrompt, strlen(effectivePrompt), (void *)effectivePrompt, 0 }
    };
    AuthorizationEnvironment env = { 1, envItems };

    st = AuthorizationCopyRights(auth, &rights, &env,
                                 kAuthorizationFlagInteractionAllowed |
                                 kAuthorizationFlagExtendRights |
                                 kAuthorizationFlagPreAuthorize,
                                 NULL);
    if (st != errAuthorizationSuccess) {
        set_error(outError, auth_error_message(st));
        AuthorizationFree(auth, kAuthorizationFlagDefaults);
        return (int)st;
    }

    char **cargs = calloc((size_t)argc + 1, sizeof(char *));
    if (!cargs) {
        AuthorizationFree(auth, kAuthorizationFlagDefaults);
        set_error(outError, ct_L(@"Недостаточно памяти.", @"Out of memory."));
        return CT_ERR_MEMORY;
    }
    for (int i = 0; i < argc; i++) {
        cargs[i] = (char *)args[i];
    }
    cargs[argc] = NULL;

    FILE *pipe = NULL;
    st = AuthorizationExecuteWithPrivileges(auth, toolPath, kAuthorizationFlagDefaults,
                                            cargs, &pipe);
    free(cargs);
    if (st != errAuthorizationSuccess || pipe == NULL) {
        set_error(outError, ct_L([NSString stringWithFormat:
                                  @"Не удалось запустить помощник с правами администратора (код %d).",
                                  (int)st],
                                 [NSString stringWithFormat:
                                  @"Couldn’t launch the helper with administrator rights (code %d).",
                                  (int)st]));
        AuthorizationFree(auth, kAuthorizationFlagDefaults);
        return (int)st;
    }

    size_t cap = 4096;
    size_t len = 0;
    char *buf = malloc(cap);
    if (!buf) {
        fclose(pipe);
        AuthorizationFree(auth, kAuthorizationFlagDefaults);
        set_error(outError, ct_L(@"Недостаточно памяти.", @"Out of memory."));
        return CT_ERR_MEMORY;
    }

    for (;;) {
        if (len + 4096 + 1 > cap) {
            size_t newcap = cap * 2;
            char *nb = realloc(buf, newcap);
            if (!nb) {
                free(buf);
                fclose(pipe);
                AuthorizationFree(auth, kAuthorizationFlagDefaults);
                set_error(outError, ct_L(@"Недостаточно памяти.", @"Out of memory."));
                return CT_ERR_MEMORY;
            }
            buf = nb;
            cap = newcap;
        }
        size_t r = fread(buf + len, 1, cap - len - 1, pipe);
        len += r;
        if (r == 0) {
            break;
        }
    }
    buf[len] = '\0';

    fclose(pipe);
    AuthorizationFree(auth, kAuthorizationFlagDefaults);

    if (outOutput) {
        *outOutput = buf;
    } else {
        free(buf);
    }
    return 0;
}

/* ------------------------------------------------------------------ */
/* Долгоживущая root-сессия                                           */
/* ------------------------------------------------------------------ */

typedef struct {
    int rfd;
    int wfd;
    AuthorizationRef auth;
} ct_session_t;

int ct_session_open(const char *toolPath,
                    const char *const *args,
                    int argc,
                    const char *prompt,
                    void **outHandle,
                    char **outError)
{
    if (outHandle) {
        *outHandle = NULL;
    }
    if (outError) {
        *outError = NULL;
    }
    if (!toolPath || access(toolPath, X_OK) != 0) {
        set_error(outError, ct_L(@"Вспомогательная программа не найдена в приложении.",
                                 @"The helper tool is missing from the app bundle."));
        return CT_ERR_TOOL_MISSING;
    }
    if (argc < 0 || (argc > 0 && !args)) {
        set_error(outError, ct_L(@"Некорректные аргументы запуска.", @"Invalid launch arguments."));
        return CT_ERR_TOOL_MISSING;
    }

    AuthorizationRef auth = NULL;
    OSStatus st = AuthorizationCreate(NULL, kAuthorizationEmptyEnvironment,
                                      kAuthorizationFlagDefaults, &auth);
    if (st != errAuthorizationSuccess || auth == NULL) {
        set_error(outError, auth_error_message(st));
        return (int)st;
    }

    AuthorizationItem right = { kAuthorizationRightExecute, strlen(toolPath), (void *)toolPath, 0 };
    AuthorizationRights rights = { 1, &right };
    NSString *defaultPromptNS = ct_L(@"«Hardware Control» запрашивает права администратора, чтобы изменить настройки. "
                                     "Введите пароль администратора, чтобы продолжить.",
                                     @"Hardware Control is requesting administrator rights to change settings. "
                                     "Enter your administrator password to continue.");
    const char *defaultPrompt = defaultPromptNS.UTF8String;
    const char *effectivePrompt = (prompt && prompt[0] != '\0') ? prompt : defaultPrompt;
    AuthorizationItem envItems[] = {
        { kAuthorizationEnvironmentPrompt, strlen(effectivePrompt), (void *)effectivePrompt, 0 }
    };
    AuthorizationEnvironment env = { 1, envItems };

    st = AuthorizationCopyRights(auth, &rights, &env,
                                 kAuthorizationFlagInteractionAllowed |
                                 kAuthorizationFlagExtendRights |
                                 kAuthorizationFlagPreAuthorize,
                                 NULL);
    if (st != errAuthorizationSuccess) {
        set_error(outError, auth_error_message(st));
        AuthorizationFree(auth, kAuthorizationFlagDefaults);
        return (int)st;
    }

    char **cargs = calloc((size_t)argc + 1, sizeof(char *));
    if (!cargs) {
        AuthorizationFree(auth, kAuthorizationFlagDefaults);
        set_error(outError, ct_L(@"Недостаточно памяти.", @"Out of memory."));
        return CT_ERR_MEMORY;
    }
    for (int i = 0; i < argc; i++) {
        cargs[i] = (char *)args[i];
    }
    cargs[argc] = NULL;

    FILE *pipe = NULL;
    st = AuthorizationExecuteWithPrivileges(auth, toolPath, kAuthorizationFlagDefaults,
                                            cargs, &pipe);
    free(cargs);
    if (st != errAuthorizationSuccess || pipe == NULL) {
        set_error(outError, ct_L([NSString stringWithFormat:
                                  @"Не удалось запустить помощник с правами администратора (код %d).",
                                  (int)st],
                                 [NSString stringWithFormat:
                                  @"Couldn’t launch the helper with administrator rights (code %d).",
                                  (int)st]));
        AuthorizationFree(auth, kAuthorizationFlagDefaults);
        return (int)st;
    }

    int fd = fileno(pipe);
    int rfd = (fd >= 0) ? dup(fd) : -1;
    int wfd = (fd >= 0) ? dup(fd) : -1;
    fclose(pipe);
    if (rfd < 0 || wfd < 0) {
        if (rfd >= 0) close(rfd);
        if (wfd >= 0) close(wfd);
        AuthorizationFree(auth, kAuthorizationFlagDefaults);
        set_error(outError, ct_L(@"Не удалось создать канал связи с помощником.",
                                 @"Couldn’t create a communication channel with the helper."));
        return CT_ERR_PIPE;
    }

    ct_session_t *s = calloc(1, sizeof(ct_session_t));
    if (!s) {
        close(rfd);
        close(wfd);
        AuthorizationFree(auth, kAuthorizationFlagDefaults);
        set_error(outError, ct_L(@"Недостаточно памяти.", @"Out of memory."));
        return CT_ERR_MEMORY;
    }
    s->rfd = rfd;
    s->wfd = wfd;
    s->auth = auth;
    if (outHandle) {
        *outHandle = s;
    }
    return 0;
}

int ct_session_send(void *handle, const char *data, size_t len)
{
    ct_session_t *s = (ct_session_t *)handle;
    if (!s || s->wfd < 0 || !data) {
        return -1;
    }
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(s->wfd, data + off, len - off);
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

long ct_session_read(void *handle, char *buf, size_t maxlen)
{
    ct_session_t *s = (ct_session_t *)handle;
    if (!s || s->rfd < 0 || !buf || maxlen == 0) {
        return -1;
    }
    for (;;) {
        ssize_t n = read(s->rfd, buf, maxlen);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        return (long)n;
    }
}

void ct_session_shutdown(void *handle)
{
    ct_session_t *s = (ct_session_t *)handle;
    if (!s) {
        return;
    }
    if (s->wfd >= 0) {
        (void)shutdown(s->wfd, SHUT_WR);
        close(s->wfd);
        s->wfd = -1;
    }
    if (s->rfd >= 0) {
        (void)shutdown(s->rfd, SHUT_RD);
        close(s->rfd);
        s->rfd = -1;
    }
}

void ct_session_free(void *handle)
{
    ct_session_t *s = (ct_session_t *)handle;
    if (!s) {
        return;
    }
    if (s->wfd >= 0) {
        (void)shutdown(s->wfd, SHUT_WR);
        close(s->wfd);
        s->wfd = -1;
    }
    if (s->rfd >= 0) {
        (void)shutdown(s->rfd, SHUT_RD);
        close(s->rfd);
        s->rfd = -1;
    }
    if (s->auth) {
        AuthorizationFree(s->auth, kAuthorizationFlagDefaults);
        s->auth = NULL;
    }
    free(s);
}

#pragma clang diagnostic pop
