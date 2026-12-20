#ifndef PrivilegedRunner_h
#define PrivilegedRunner_h

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Дополнительные коды ошибок (OSStatus лежит в диапазоне -60000..0). */
#define CT_ERR_TOOL_MISSING 9001
#define CT_ERR_PIPE         9002
#define CT_ERR_MEMORY       9003

/*
 * Запускает toolPath с правами root через Authorization Services
 * (стандартный диалог ввода пароля администратора).
 *
 * args — массив аргументов командной строки (без argv[0]), argc — их число.
 * prompt — текст в системном диалоге (UTF-8); NULL или "" — текст по умолчанию.
 *
 * Возвращает 0, если процесс удалось запустить и дождаться его завершения;
 * stdout инструмента кладётся в *outOutput (malloc, освобождать ct_free).
 * При ошибке авторизации/запуска возвращает код ошибки и текст в *outError.
 */
int ct_run_privileged(const char *toolPath,
                      const char *const *args,
                      int argc,
                      const char *prompt,
                      char **outOutput,
                      char **outError);

void ct_free(void *ptr);

/*
 * Долгоживущая root-сессия с помощником через двусторонний канал (stdin/stdout
 * запущенного инструмента). Нужна для демона вентиляторов: приложение шлёт
 * команды, помощник отвечает строками; при закрытии канала (EOF) помощник
 * восстанавливает авторежим и завершается.
 */
int ct_session_open(const char *toolPath,
                    const char *const *args,
                    int argc,
                    const char *prompt,
                    void **outHandle,
                    char **outError);
int ct_session_send(void *handle, const char *data, size_t len);
/* Блокирующее чтение: >0 — прочитано байт, 0 — EOF (помощник завершился), -1 — ошибка. */
long ct_session_read(void *handle, char *buf, size_t maxlen);
/* Закрывает канал (помощник получает EOF); память не освобождает. Идемпотентна. */
void ct_session_shutdown(void *handle);
/* Освобождает ресурсы; вызывать только когда читающий поток уже завершился. */
void ct_session_free(void *handle);

#ifdef __cplusplus
}
#endif

#endif /* PrivilegedRunner_h */
