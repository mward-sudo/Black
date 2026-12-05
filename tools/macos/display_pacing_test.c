#include "../../ports/macos/overrides/display_pacing.h"
#include "../../ports/macos/overrides/game_clock.h"
#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>

/* A 30 fps guest whose flips land a jittered 14-22 ms after each world
 * deadline, sampled by a presenter on a grid of about one sample per guest
 * frame. Returns how many samples
 * showed no new frame or more than one (a held or skipped frame) after the
 * first two seconds; with the lock off the guest runs on its own clock. */
static int simulate(uint64_t sample_period, int lock_on, unsigned seconds, uint64_t start_phase)
{
    const uint64_t step = 33333333, start = 1000000000;
    BlackConsolePacer pacer = {0};
    BlackDisplayLock lock = {0};
    srand(7);
    black_console_wait(&pacer, 0, start, step);
    uint64_t now = start, tick = start + start_phase;
    uint32_t shown = 0, flips = 0, frame = 0;
    int bad = 0;
    while (now < start + (uint64_t)seconds * 1000000000ull) {
        /* the guest: work, flip, then the world timer's wait for the next step */
        uint64_t work = 14000000 + (uint64_t)(rand() % 8000000);
        uint64_t flip_at = now + work;
        /* the presenter samples every tick before this flip lands */
        while (tick <= flip_at) {
            uint32_t advanced = flips - shown;
            if (tick > start + 2000000000ull && advanced != 1) bad++;
            shown = flips;
            tick += sample_period;
        }
        flips++;
        now = flip_at;
        frame++;
        if (lock_on)
            pacer.deadline_ns += (uint64_t)black_display_correction(&lock, flip_at,
                tick - sample_period, sample_period, now, step);
        now += black_console_wait(&pacer, frame, now, step);
    }
    return bad;
}

/* Variable refresh: a 30 fps guest whose frames finish a jittered 14-22 ms
 * into each step, presented on the grid. Returns how many on-screen intervals
 * after the first two seconds differ from the step by more than 1 ms (with grid off, each frame
 * is shown as soon as it is ready, as an immediate present does). */
static int simulate_vrr(int grid, unsigned seconds)
{
    const uint64_t step = 33333333, margin = 2000000;
    uint64_t last = 0, shown_before = 0;
    int bad = 0;
    srand(11);
    for (uint64_t deadline = 0; deadline < (uint64_t)seconds * 1000000000ull; deadline += step) {
        uint64_t ready = deadline + 14000000 + (uint64_t)(rand() % 8000000);
        uint64_t shown = grid ? black_vrr_target(last, ready, step, margin) : ready + margin;
        last = shown;
        int64_t error = (int64_t)(shown - shown_before) - (int64_t)step;
        if (deadline > 2000000000ull && (error > 1000000 || error < -1000000)) bad++;
        shown_before = shown;
    }
    return bad;
}

/* Flips straddling a sample instant, alternately 1 ms before it and 0.5 ms
 * after: the offsets sit either side of the wrap, so the filter must average
 * around the circle. Returns the sum of the shifts over 40 flips. */
static int64_t straddle_shift_sum(void)
{
    const uint64_t period = 33333333, tick = 1000000000;
    BlackDisplayLock lock = {0};
    int64_t sum = 0;
    for (int i = 0; i < 40; i++) {
        uint64_t flip = tick + period + (i & 1 ? 500000 : (uint64_t)-1000000);
        sum += black_display_correction(&lock, flip, tick, period, flip, period);
    }
    return sum;
}

static void *flip_later(void *unused)
{
    (void)unused;
    struct timespec delay = {0, 20000000};
    nanosleep(&delay, NULL);
    black_DisplayFlip(black_DisplayNow());
    return NULL;
}

int main(void)
{
    /* the offset is centred and wraps */
    if (black_display_offset(1000, 1000, 100) != -50) return 1;
    if (black_display_offset(1050, 1000, 100) != 0) return 2;
    if (black_display_offset(1099, 1000, 100) != 49) return 3;
    if (black_display_offset(950, 1000, 100) != 0) return 4;
    /* 30 fps locks on 30, 60 and 29.97 Hz grids, not on 33 Hz (165 / 5) or 41.25 Hz */
    if (!black_display_lockable(33333333, 33333333) || !black_display_lockable(33333333, 16666667) ||
        !black_display_lockable(33333333, 33366700)) return 5;
    if (black_display_lockable(33333333, 30303030) || black_display_lockable(33333333, 24242424)) return 6;
    /* nor on 29.5 Hz: a 1.7% slip, more than the bounded correction can hold */
    if (black_display_lockable(33333333, 33898305)) return 21;
    /* the filter averages offsets across the wrap: one steady direction */
    int64_t straddle = straddle_shift_sum();
    if (straddle > -30 * BLACK_DISPLAY_MAX_SHIFT_NS && straddle < 30 * BLACK_DISPLAY_MAX_SHIFT_NS) {
        printf("straddling flips: summed shift %lld\n", (long long)straddle);
        return 22;
    }
    /* the presenter waits for the next finished frame, or until its deadline */
    uint32_t frames = black_DisplayFrames();
    uint64_t before = black_DisplayNow();
    if (black_DisplayWaitFrame(frames, before + 5000000) != frames ||
        black_DisplayNow() - before < 4000000) return 23;
    pthread_t thread;
    pthread_create(&thread, NULL, flip_later, NULL);
    before = black_DisplayNow();
    uint32_t woke = black_DisplayWaitFrame(frames, before + 1000000000);
    pthread_join(thread, NULL);
    if (woke != frames + 1 || black_DisplayNow() - before > 500000000) return 24;
    /* stale inputs never steer */
    BlackDisplayLock lock = {0};
    if (black_display_correction(&lock, 0, 1000, 33333333, 2000, 33333333)) return 7;
    if (black_display_correction(&lock, 1000, 1000, 33333333, 1000 + 5 * 33333333ull, 33333333)) return 8;
    if (black_display_correction(&lock, 1000, 1000, 30303030, 2000, 33333333)) return 9;
    /* one correction is bounded */
    if (black_display_correction(&lock, 1000 + 33333333 - 1, 1000, 33333333, 1000 + 33333333, 33333333) !=
        -BLACK_DISPLAY_MAX_SHIFT_NS) return 10;
    /* rate hysteresis */
    if (black_display_rate(60, 30.0) != 30 || black_display_rate(60, 40.0) != 60 ||
        black_display_rate(30, 40.0) != 30 || black_display_rate(30, 59.0) != 60 ||
        black_display_rate(60, 10.0) != 60) return 11;
    /* the link rate: the slowest whole divisor of the panel at or above the guest */
    if (black_link_rate(30, 165.0) != 33.0 || black_link_rate(60, 165.0) != 82.5 ||
        black_link_rate(30, 60.0) != 30.0 || black_link_rate(30, 120.0) != 30.0 ||
        black_link_rate(30, 59.94) != 29.97 || black_link_rate(60, 50.0) != 50.0 ||
        black_link_rate(30, 0.0) != 30.0) return 25;
    /* the link gives way once over 5% of its frames go unshown in 2 s */
    BlackDropWatch watch = {0};
    if (black_link_dropping(&watch, 0, 0, 1000000000ull)) return 26;     /* starts the window */
    if (black_link_dropping(&watch, 30, 15, 2000000000ull)) return 27;   /* 1 s: too soon */
    if (!black_link_dropping(&watch, 100, 20, 3100000000ull)) return 28; /* 17% over 2.1 s */
    watch = (BlackDropWatch){0};
    black_link_dropping(&watch, 0, 0, 0);
    if (black_link_dropping(&watch, 117, 3, 2000000000ull)) return 29;   /* 2.5% */
    if (black_link_dropping(&watch, 120, 10, 4000000000ull)) return 30;  /* too few presents */
    if (!black_link_dropping(&watch, 230, 20, 6000000000ull)) return 31; /* 8% in the next window */
    /* a 59.94 Hz panel sampled every other refresh: the free-running guest
     * drifts across the samples and judders; the locked one does not */
    int worst_free = 0;
    for (uint64_t phase = 0; phase < 33366700; phase += 4170000) {
        int free_bad = simulate(33366700, 0, 60, phase);
        int locked_bad = simulate(33366700, 1, 60, phase);
        if (free_bad > worst_free) worst_free = free_bad;
        if (locked_bad) {
            printf("phase %llu: %d held or skipped frames with the lock\n", (unsigned long long)phase, locked_bad);
            return 12;
        }
    }
    if (!worst_free) return 13; /* the simulation must reproduce the judder */
    /* an exact 30 Hz grid too */
    if (simulate(33333333, 1, 30, 0) || simulate(33333333, 1, 30, 16000000)) return 14;
    /* the grid: first and late frames go at once, early ones wait, the grid creeps */
    if (black_vrr_target(0, 1000, 100000, 50) != 1050) return 15;
    if (black_vrr_target(1000, 200000, 100000, 50) != 200050) return 16;
    if (black_vrr_target(100000, 160000, 100000, 50) != 200000 - BLACK_VRR_PULL_NS) return 17;
    if (black_vrr_target(100000, 120000, 100000, 50) != 150000) return 20;
    if (black_vrr_target(100000, 199990, 100000, 50) != 200040) return 18;
    int vrr_free = simulate_vrr(0, 60), vrr_grid = simulate_vrr(1, 60);
    if (!vrr_free || vrr_grid > 5) {
        printf("variable refresh: %d uneven intervals immediate, %d on the grid\n", vrr_free, vrr_grid);
        return 19;
    }
    printf("Variable refresh: immediate %d uneven intervals in 60 s, grid %d\n", vrr_free, vrr_grid);
    printf("Display pacing: offsets, lock range, bounds, rate hysteresis; "
           "free-running worst %d held/skipped frames in 60 s, locked 0: PASS\n", worst_free);
    return 0;
}
