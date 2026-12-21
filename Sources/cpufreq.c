/*
 * cpufreq.c — актуальная частота процессора на Intel Mac без root.
 *
 * Использует IOReport (группа pmtelemetry_cpu, подгруппа msr), откуда macOS
 * отдаёт аппаратные счётчики MSR_IA32_ACNT и MSR_IA32_MCNT (аналоги
 * IA32_APERF/IA32_MPERF). Отношение ACNT/MCNT за интервал, умноженное на
 * номинальную частоту, даёт фактическую среднюю частоту каждого потока,
 * включая Turbo Boost.
 */

#include "cpufreq.h"

#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

typedef void *IOReportSubscriptionRef;
typedef CFDictionaryRef (*fn_copy_channels)(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t);
typedef IOReportSubscriptionRef (*fn_create_subscription)(void *, CFMutableDictionaryRef,
                                                          CFMutableDictionaryRef *, uint64_t, CFTypeRef);
typedef CFDictionaryRef (*fn_create_samples)(IOReportSubscriptionRef, CFMutableDictionaryRef, CFTypeRef);
typedef CFDictionaryRef (*fn_create_delta)(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
typedef CFStringRef (*fn_channel_get_name)(CFDictionaryRef);
typedef CFTypeRef (*fn_channel_get_group)(CFDictionaryRef);
typedef CFTypeRef (*fn_channel_get_subgroup)(CFDictionaryRef);

struct cpufreq_ctx {
    void *lib;
    fn_copy_channels copy_channels;
    fn_create_subscription create_subscription;
    fn_create_samples create_samples;
    fn_create_delta create_delta;
    fn_channel_get_name get_channel_name;
    fn_channel_get_group get_channel_group;
    fn_channel_get_subgroup get_channel_subgroup;
    CFMutableDictionaryRef channels;
    IOReportSubscriptionRef subscription;
    CFDictionaryRef previous;
};

static int sysctl_int_value(const char *name, int *out)
{
    int value = 0;
    size_t len = sizeof(value);
    if (sysctlbyname(name, &value, &len, NULL, 0) != 0) {
        return -1;
    }
    *out = value;
    return 0;
}

double cpufreq_base_mhz(void)
{
    long long freq = 0;
    size_t len = sizeof(freq);
    if (sysctlbyname("hw.cpufrequency", &freq, &len, NULL, 0) != 0 || freq <= 0) {
        return 0.0;
    }
    return (double)freq / 1000000.0;
}

double cpufreq_max_mhz(void)
{
    double base = cpufreq_base_mhz();
    int ratio = 0;
    if (sysctl_int_value("machdep.xcpm.hard_plimit_max_100mhz_ratio", &ratio) != 0 || ratio <= 0) {
        if (sysctl_int_value("machdep.xcpm.soft_plimit_max_100mhz_ratio", &ratio) != 0) {
            ratio = 0;
        }
    }
    double max_mhz = (double)ratio * 100.0;
    if (max_mhz < base) {
        max_mhz = base;
    }
    return max_mhz;
}

static CFDictionaryRef take_sample(cpufreq_ctx_t *ctx)
{
    if (!ctx || !ctx->subscription) {
        return NULL;
    }
    return ctx->create_samples(ctx->subscription, ctx->channels, NULL);
}

static int parse_delta(cpufreq_ctx_t *ctx, CFDictionaryRef delta,
                       double *avg_mhz, double *min_mhz, double *max_mhz, int *active)
{
    if (!delta) {
        return 0;
    }
    CFArrayRef items = (CFArrayRef)CFDictionaryGetValue(delta, CFSTR("IOReportChannels"));
    if (!items || CFGetTypeID(items) != CFArrayGetTypeID()) {
        return 0;
    }
    int64_t acnt[64];
    int64_t mcnt[64];
    memset(acnt, 0, sizeof(acnt));
    memset(mcnt, 0, sizeof(mcnt));

    CFIndex count = CFArrayGetCount(items);
    for (CFIndex i = 0; i < count; i++) {
        CFDictionaryRef item = (CFDictionaryRef)CFArrayGetValueAtIndex(items, i);
        if (!item || CFGetTypeID(item) != CFDictionaryGetTypeID()) {
            continue;
        }
        CFStringRef nameRef = ctx->get_channel_name ? ctx->get_channel_name(item) : NULL;
        if (!nameRef) {
            continue;
        }
        char name[128];
        name[0] = '\0';
        if (!CFStringGetCString(nameRef, name, sizeof(name), kCFStringEncodingUTF8)) {
            continue;
        }
        int idx = -1;
        int is_acnt = (sscanf(name, "MSR_IA32_ACNT %d", &idx) == 1);
        int is_mcnt = 0;
        if (!is_acnt) {
            is_mcnt = (sscanf(name, "MSR_IA32_MCNT %d", &idx) == 1);
        }
        if ((!is_acnt && !is_mcnt) || idx < 0 || idx >= 64) {
            continue;
        }
        CFDataRef raw = (CFDataRef)CFDictionaryGetValue(item, CFSTR("RawElements"));
        if (!raw || CFGetTypeID(raw) != CFDataGetTypeID() || CFDataGetLength(raw) < 40) {
            continue;
        }
        const uint8_t *bytes = CFDataGetBytePtr(raw);
        int64_t value = 0;
        memcpy(&value, bytes + 32, sizeof(value));
        if (is_acnt) {
            acnt[idx] = value;
        } else {
            mcnt[idx] = value;
        }
    }

    double base = cpufreq_base_mhz();
    double max_limit = cpufreq_max_mhz();
    if (base <= 0.0) {
        return 0;
    }
    if (max_limit < base) {
        max_limit = base;
    }
    double sum = 0.0;
    double lo = 1e9, hi = 0.0;
    int n = 0;
    for (int i = 0; i < 64; i++) {
        if (mcnt[i] <= 0 || acnt[i] <= 0) {
            continue;
        }
        double freq = ((double)acnt[i] / (double)mcnt[i]) * base;
        if (freq < 200.0 || freq > max_limit * 1.15 + 100.0) {
            continue;
        }
        if (freq < lo) lo = freq;
        if (freq > hi) hi = freq;
        sum += freq;
        n++;
    }
    if (n == 0) {
        return 0;
    }
    if (avg_mhz) *avg_mhz = sum / (double)n;
    if (min_mhz) *min_mhz = lo;
    if (max_mhz) *max_mhz = hi;
    if (active) *active = n;
    return 1;
}

cpufreq_ctx_t *cpufreq_create(void)
{
    cpufreq_ctx_t *ctx = (cpufreq_ctx_t *)calloc(1, sizeof(*ctx));
    if (!ctx) {
        return NULL;
    }
    ctx->lib = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW);
    if (!ctx->lib) {
        free(ctx);
        return NULL;
    }
    *(void **)(&ctx->copy_channels) = dlsym(ctx->lib, "IOReportCopyChannelsInGroup");
    *(void **)(&ctx->create_subscription) = dlsym(ctx->lib, "IOReportCreateSubscription");
    *(void **)(&ctx->create_samples) = dlsym(ctx->lib, "IOReportCreateSamples");
    *(void **)(&ctx->create_delta) = dlsym(ctx->lib, "IOReportCreateSamplesDelta");
    *(void **)(&ctx->get_channel_name) = dlsym(ctx->lib, "IOReportChannelGetChannelName");
    if (!ctx->copy_channels || !ctx->create_subscription || !ctx->create_samples || !ctx->create_delta) {
        cpufreq_destroy(ctx);
        return NULL;
    }

    CFStringRef group = CFStringCreateWithCString(NULL, "pmtelemetry_cpu", kCFStringEncodingUTF8);
    CFStringRef subgroup = CFStringCreateWithCString(NULL, "msr", kCFStringEncodingUTF8);
    CFDictionaryRef base = ctx->copy_channels(group, subgroup, 0, 0, 0);
    CFRelease(group);
    CFRelease(subgroup);
    if (!base) {
        cpufreq_destroy(ctx);
        return NULL;
    }
    CFIndex count = CFDictionaryGetCount(base);
    ctx->channels = CFDictionaryCreateMutableCopy(NULL, count, base);
    CFRelease(base);
    if (!ctx->channels) {
        cpufreq_destroy(ctx);
        return NULL;
    }

    CFMutableDictionaryRef outDict = NULL;
    ctx->subscription = ctx->create_subscription(NULL, ctx->channels, &outDict, 0, NULL);
    if (outDict) {
        CFRelease(outDict);
    }
    if (!ctx->subscription) {
        cpufreq_destroy(ctx);
        return NULL;
    }
    ctx->previous = take_sample(ctx);
    if (!ctx->previous) {
        cpufreq_destroy(ctx);
        return NULL;
    }
    return ctx;
}

void cpufreq_destroy(cpufreq_ctx_t *ctx)
{
    if (!ctx) {
        return;
    }
    if (ctx->previous) {
        CFRelease(ctx->previous);
        ctx->previous = NULL;
    }
    if (ctx->subscription) {
        /* IOReportSubscriptionRef освобождается через IOReportDestroySubscription,
         * если символ доступен; иначе оставляем до завершения процесса. */
        typedef void (*fn_destroy)(IOReportSubscriptionRef);
        fn_destroy destroy_fn = ctx->lib ? (fn_destroy)dlsym(ctx->lib, "IOReportDestroySubscription") : NULL;
        if (destroy_fn) {
            destroy_fn(ctx->subscription);
        }
        ctx->subscription = NULL;
    }
    if (ctx->channels) {
        CFRelease(ctx->channels);
        ctx->channels = NULL;
    }
    if (ctx->lib) {
        dlclose(ctx->lib);
        ctx->lib = NULL;
    }
    free(ctx);
}

int cpufreq_sample(cpufreq_ctx_t *ctx, double *avg_mhz, double *min_mhz,
                   double *max_mhz, int *active_threads)
{
    if (!ctx || !ctx->previous) {
        return 0;
    }
    CFDictionaryRef next = take_sample(ctx);
    if (!next) {
        return 0;
    }
    CFDictionaryRef delta = ctx->create_delta(ctx->previous, next, NULL);
    CFRelease(ctx->previous);
    ctx->previous = next;
    if (!delta) {
        return 0;
    }
    int ok = parse_delta(ctx, delta, avg_mhz, min_mhz, max_mhz, active_threads);
    CFRelease(delta);
    return ok;
}
