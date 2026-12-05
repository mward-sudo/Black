#ifndef BLACK_DISPLAY_PACING_H
#define BLACK_DISPLAY_PACING_H
/* Presentation paced by the display, and the guest's world timer kept in phase
 * with it.
 *
 * The presenter samples the newest finished guest frame once per display link
 * callback. A 30 fps guest on a 30 Hz sample grid shows every frame for exactly
 * one sample only while its flips stay clear of the sample instants: a flip
 * that drifts onto one is shown for one sample in one place and three in the
 * next, the judder of two unrelated clocks. The world timer therefore takes a
 * small, bounded correction each guest frame that moves the flips towards the
 * middle of the sample interval. The guest keeps its fixed step; only the
 * instant a frame starts moves, by at most BLACK_DISPLAY_MAX_SHIFT_NS a frame.
 *
 * The inline functions are pure and take explicit clock values (a test feeds
 * exact ones); display_pacing.c holds the shared, thread-safe state. */
#include <stdint.h>

#define BLACK_DISPLAY_MAX_SHIFT_NS 300000ll /* 0.3 ms: 0.9% of a 30 fps step */

/* Offset of t from the midpoint between two samples of the grid
 * tick + n * period, in [-period/2, period/2). Zero is the safest instant for
 * a flip: as far as possible from the samples on both sides. */
static inline int64_t black_display_offset(uint64_t t, uint64_t tick, uint64_t period)
{
    int64_t p = (int64_t)period;
    int64_t d = (int64_t)(t - tick) % p;
    if (d < 0) d += p;
    return d - p / 2;
}

/* The phase lock applies only when the guest step is a whole number of sample
 * periods, within 0.5% (the bounded correction holds about 0.9%): 30 fps on a
 * 30, 60 or 29.97 Hz grid, not 30 fps on 33 Hz (a fixed 165 Hz panel divided
 * by five), where locking would change game speed. */
static inline int black_display_lockable(uint64_t step, uint64_t period)
{
    if (!step || !period) return 0;
    uint64_t k = (step + period / 2) / period;
    if (!k) return 0;
    uint64_t whole = k * period;
    uint64_t error = whole > step ? whole - step : step - whole;
    return error * 200 <= step;
}

/* d brought into [-period/2, period/2): offsets are phases on a circle. */
static inline int64_t black_display_wrap(int64_t d, int64_t period)
{
    d %= period;
    if (d < -period / 2) d += period;
    else if (d >= period / 2) d -= period;
    return d;
}

typedef struct {
    int64_t smoothed; /* flip offset from the sample midpoint, low-pass filtered */
    int initialized;
} BlackDisplayLock;

/* The shift to add to the world timer's next deadline (negative: earlier).
 * flip: when the latest guest flip finished; tick, period: the presenter's
 * latest sample and its interval; now: the current time; step: the guest's
 * fixed frame step. Stale or unrelated inputs return 0 and reset the filter,
 * so a paused display link or a loading stall never steers the game. */
static inline int64_t black_display_correction(BlackDisplayLock *lock, uint64_t flip,
    uint64_t tick, uint64_t period, uint64_t now, uint64_t step)
{
    if (!flip || !tick || !black_display_lockable(step, period) ||
        now < tick || now - tick > 4 * period || now < flip || now - flip > 2 * step) {
        lock->initialized = 0;
        return 0;
    }
    int64_t offset = black_display_offset(flip, tick, period);
    if (!lock->initialized) {
        lock->smoothed = offset;
        lock->initialized = 1;
    } else {
        /* around the circle: flips straddling a sample (offsets near +P/2
         * and -P/2) average to the sample, not to the safe midpoint */
        int64_t p = (int64_t)period;
        lock->smoothed = black_display_wrap(lock->smoothed + black_display_wrap(offset - lock->smoothed, p) / 4, p);
    }
    int64_t shift = -lock->smoothed / 4;
    if (shift > BLACK_DISPLAY_MAX_SHIFT_NS) shift = BLACK_DISPLAY_MAX_SHIFT_NS;
    if (shift < -BLACK_DISPLAY_MAX_SHIFT_NS) shift = -BLACK_DISPLAY_MAX_SHIFT_NS;
    return shift;
}

/* The display link rate for the guest's flip rate, with hysteresis so a frame
 * rate near the boundary does not switch every second: 30 Hz while the guest
 * produces about 30 frames a second, 60 Hz otherwise (menus, films). */
static inline unsigned black_display_rate(unsigned current, double flips_per_second)
{
    if (current == 30) return flips_per_second > 42.0 ? 60 : 30;
    return flips_per_second < 36.0 && flips_per_second > 20.0 ? 30 : 60;
}

/* The display link rate for the guest's rate on a panel refreshing at up to
 * panel_hz: the slowest whole divisor of the panel's rate at or above the
 * guest's, within the phase lock's 0.5% (165 Hz: 33 Hz for 30, 82.5 for 60;
 * 59.94 Hz: 29.97 for 30). A link asked for a rate the panel cannot divide runs
 * at a slower divisor, and drops frames: 30 Hz on 165 Hz ran at 27.5. */
static inline double black_link_rate(unsigned guest, double panel_hz)
{
    if (panel_hz <= 0) return guest;
    unsigned n = (unsigned)(panel_hz / guest * 1.005);
    return n ? panel_hz / n : panel_hz;
}

/* Whether the display link is losing frames: given the running counts of its
 * drawables shown and never shown, 1 when over 5% of at least 60 presents in
 * a window of 2 s or more went unshown. Measured on a built-in 60 Hz screen
 * the window server scales to the panel: one link frame in three or four
 * was never shown, though each was ready 12 ms early; the steady timer lost
 * none there. */
typedef struct {
    int started;
    uint64_t since_ns;
    uint32_t shown, dropped;
} BlackDropWatch;

static inline int black_link_dropping(BlackDropWatch *watch, uint32_t shown, uint32_t dropped, uint64_t now_ns)
{
    if (watch->started && now_ns - watch->since_ns < 2000000000ull) return 0;
    uint32_t new_shown = shown - watch->shown, new_dropped = dropped - watch->dropped;
    int was_started = watch->started;
    *watch = (BlackDropWatch){1, now_ns, shown, dropped};
    uint32_t total = new_shown + new_dropped;
    return was_started && total >= 60 && new_dropped * 20 > total;
}

/* Variable refresh (adaptive sync). An adaptive-sync panel refreshes when a
 * frame is presented, but a display link only offers fixed divisors of its
 * maximum rate (165 Hz: 55, 41.25, 33 Hz), never 30 or 60. There the presenter
 * shows each new guest frame at an explicit time on a steady grid of the guest
 * step instead, so a frame that finished early or late in its step still
 * appears exactly one step after the last. The grid sits just after the latest
 * recent finish: a late frame moves it later at once, and it creeps back by
 * BLACK_VRR_PULL_NS a frame so latency stays low (half a step at once when a
 * frame is ready before the half-step repeat, see fb_present_posix.m).
 *
 * last: the previous target (0: none); now: when this frame is ready to
 * submit; margin: the time the presentation needs from submission. Monotonic
 * nanoseconds; returns this frame's target. */
#define BLACK_VRR_PULL_NS 20000ll /* 0.6 ms a second at 30 fps */
static inline uint64_t black_vrr_target(uint64_t last, uint64_t now, uint64_t step, uint64_t margin)
{
    uint64_t earliest = now + margin;
    uint64_t target = last + step;
    /* late, or a first or resumed frame: show it as soon as possible */
    if (!last || target <= earliest || target > earliest + step) return earliest;
    uint64_t slack = target - earliest;
    /* ready more than half a step early (the guest got faster): the grid
     * moves half a step earlier, into the slot of the frame's repeat */
    if (slack > step / 2) return last + step / 2 > earliest ? last + step / 2 : earliest;
    return target - (slack < (uint64_t)BLACK_VRR_PULL_NS ? slack : (uint64_t)BLACK_VRR_PULL_NS);
}

/* Shared state: the presenter publishes its samples, the renderer its flips,
 * the world timer reads both. Monotonic nanoseconds (CLOCK_MONOTONIC). */
uint64_t black_DisplayNow(void);
void black_DisplaySample(uint64_t now_ns, uint64_t period_ns);
void black_DisplayStop(void);
void black_DisplayFlip(uint64_t now_ns);
/* Finished guest frames, counted when the frame's snapshot is ready to show. */
uint32_t black_DisplayFrames(void);
/* Waits until the count differs from seen or until deadline_ns; returns it. */
uint32_t black_DisplayWaitFrame(uint32_t seen, uint64_t deadline_ns);
/* The shift for the world timer's next deadline; 0 unless display pacing runs. */
int64_t black_DisplayWorldShift(uint64_t now_ns, uint64_t step_ns);
#endif
