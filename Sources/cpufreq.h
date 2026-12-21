#ifndef CPUFREQ_H
#define CPUFREQ_H

#ifdef __cplusplus
extern "C" {
#endif

typedef struct cpufreq_ctx cpufreq_ctx_t;

/* Создаёт IOReport-подписку на MSR-счётчики ACNT/MCNT (APERF/MPERF).
 * Возвращает NULL, если IOReport или каналы недоступны. */
cpufreq_ctx_t *cpufreq_create(void);
void cpufreq_destroy(cpufreq_ctx_t *ctx);

/* Замеряет среднюю/мин/макс частоту активных логических потоков (МГц)
 * между текущим и предыдущим вызовом. Возвращает 1 при успехе. */
int cpufreq_sample(cpufreq_ctx_t *ctx, double *avg_mhz, double *min_mhz,
                   double *max_mhz, int *active_threads);

double cpufreq_base_mhz(void);
double cpufreq_max_mhz(void);

#ifdef __cplusplus
}
#endif

#endif
