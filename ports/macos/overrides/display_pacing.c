/* Shared display pacing state: see display_pacing.h. Each value is written by
 * one thread; a torn pair costs one filtered sample, never a stall. */
#include "display_pacing.h"
#include <pthread.h>
#include <stdatomic.h>
#include <time.h>

static _Atomic uint64_t s_tick, s_period, s_flip;
static pthread_mutex_t s_frame_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t s_frame_ready = PTHREAD_COND_INITIALIZER;
static uint32_t s_frames;
static _Thread_local BlackDisplayLock s_lock;

uint64_t black_DisplayNow(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000000000ull + (uint64_t)now.tv_nsec;
}

void black_DisplaySample(uint64_t now_ns, uint64_t period_ns)
{
    atomic_store_explicit(&s_period, period_ns, memory_order_relaxed);
    atomic_store_explicit(&s_tick, now_ns, memory_order_release);
}

void black_DisplayStop(void)
{
    atomic_store_explicit(&s_tick, 0, memory_order_release);
}

void black_DisplayFlip(uint64_t now_ns)
{
    atomic_store_explicit(&s_flip, now_ns, memory_order_relaxed);
    pthread_mutex_lock(&s_frame_lock);
    s_frames++;
    pthread_cond_broadcast(&s_frame_ready);
    pthread_mutex_unlock(&s_frame_lock);
}

uint32_t black_DisplayFrames(void)
{
    pthread_mutex_lock(&s_frame_lock);
    uint32_t frames = s_frames;
    pthread_mutex_unlock(&s_frame_lock);
    return frames;
}

uint32_t black_DisplayWaitFrame(uint32_t seen, uint64_t deadline_ns)
{
    pthread_mutex_lock(&s_frame_lock);
    for (;;) {
        uint64_t now = black_DisplayNow();
        if (s_frames != seen || now >= deadline_ns) break;
        /* relative: macOS condition variables wait on the wall clock */
        uint64_t left = deadline_ns - now;
        struct timespec wait = { (time_t)(left / 1000000000ull), (long)(left % 1000000000ull) };
        pthread_cond_timedwait_relative_np(&s_frame_ready, &s_frame_lock, &wait);
    }
    uint32_t frames = s_frames;
    pthread_mutex_unlock(&s_frame_lock);
    return frames;
}

int64_t black_DisplayWorldShift(uint64_t now_ns, uint64_t step_ns)
{
    uint64_t tick = atomic_load_explicit(&s_tick, memory_order_acquire);
    uint64_t period = atomic_load_explicit(&s_period, memory_order_relaxed);
    uint64_t flip = atomic_load_explicit(&s_flip, memory_order_relaxed);
    return black_display_correction(&s_lock, flip, tick, period, now_ns, step_ns);
}
