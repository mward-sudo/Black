/* Preserve the pinned presenter, but include rendering time in its 60 Hz
 * period. Sleeping a full 16.67 ms AFTER every frame reduced presentation to
 * about 51-53 Hz even when the game produced 60 flips/s. This changes only
 * host presentation pacing, not the Xbox vblank/game clock.
 * License: same as the included runtime source. */
#include <time.h>
#include <stdint.h>
#include <stdlib.h>
#include <errno.h>
#include <string.h>
#include <stdatomic.h>
#include "frame_trace.h"
#include "frame_stats.h"
#include "display_pacing.h"
#include "frame_wait.h"
#import <QuartzCore/QuartzCore.h>
#include "smaa_metal.h"
#include "upscale_metal.h"
static int black_SmaaWanted(void)
{
    static int wanted = -1;
    if (wanted < 0) {
        const char *aa = getenv("RECOMP_AA");
        wanted = aa && !strcmp(aa, "smaa");
    }
    return wanted;
}
static int black_UpscaleWanted(void)
{
    static int wanted = -1;
    if (wanted < 0) {
        const char *upscale = getenv("RECOMP_UPSCALE");
        wanted = upscale && !strcmp(upscale, "metalfx");
    }
    return wanted;
}
static id<MTLTexture> black_PostProcess(id<MTLCommandBuffer> command, id<MTLTexture> source,
    id<CAMetalDrawable> drawable);
static int update_pixels(void);
static void render_frame(void);
static int black_StableFrameAvailable(void);
static id<MTLTexture> black_GammaTexture(void);
extern unsigned xnv2a_flip_count(void) __attribute__((weak));

/* The presenter's pacing, chosen once: by default the display link on a
 * fixed-refresh screen and each guest frame on a timed grid on an
 * adaptive-sync one (display_pacing.h); the display link everywhere with
 * BLACK_DISPLAY_LINK_ONLY; a steady 60 Hz deadline with BLACK_TIMER_PACING;
 * the upstream sleep after every frame with BLACK_LEGACY_PACING.
 * black_PresenterSleep replaces the presenter's end-of-frame sleep
 * (cmake/BlackGraphicsTrace.cmake). Defined after the presenter source, which
 * they need. */
typedef enum { BLACK_PACING_DISPLAY, BLACK_PACING_LINK, BLACK_PACING_TIMER, BLACK_PACING_LEGACY } BlackPacing;
static BlackPacing black_Pacing(void)
{
    static int mode = -1;
    if (mode < 0)
        mode = getenv("BLACK_LEGACY_PACING") ? BLACK_PACING_LEGACY
             : getenv("BLACK_TIMER_PACING") ? BLACK_PACING_TIMER
             : getenv("BLACK_DISPLAY_LINK_ONLY") ? BLACK_PACING_LINK : BLACK_PACING_DISPLAY;
    return (BlackPacing)mode;
}
static int black_PresenterSleep(const struct timespec *request, struct timespec *remaining);
static id<CAMetalDrawable> black_NextDrawable(void);
static void black_PresentDrawable(id<MTLCommandBuffer> command, id<CAMetalDrawable> drawable);

static int black_TimerSleep(const struct timespec *request)
{
    static _Thread_local uint64_t deadline;
    uint64_t period = (uint64_t)request->tv_sec * 1000000000ull + request->tv_nsec;
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    uint64_t ns = (uint64_t)now.tv_sec * 1000000000ull + now.tv_nsec;
    if (!deadline)
        deadline = ns;
    deadline += period;
    if (deadline <= ns) {
        /* A slow frame must not trigger a burst of catch-up presentations. */
        if (ns - deadline >= period)
            deadline = ns;
        return 0;
    }
    struct timespec delay = {
        .tv_sec = (time_t)((deadline - ns) / 1000000000ull),
        .tv_nsec = (long)((deadline - ns) % 1000000000ull)
    };
    int result;
    do {
        result = nanosleep(&delay, &delay);
    } while (result && errno == EINTR);
    return result;
}

#define xbox_FramebufferWindowStart black_OriginalFramebufferWindowStart
#define xbox_FramebufferWindowStop black_OriginalFramebufferWindowStop
#include BLACK_PRESENTER_SOURCE
#undef xbox_FramebufferWindowStart
#undef xbox_FramebufferWindowStop
#include "port_menu.h"
#include "flash_menu.h"
#include "display_gamma.h"
#include "slot_info.h"

/* Display link pacing. The presenter thread owns the link and runs it on its
 * own run loop, so each callback arrives inside the presenter's wait and the
 * frame after it is rendered into the drawable the callback carries, which
 * the display shows at the next refresh the link chose. No sleep timer is left
 * to drift against the panel's refresh.
 *
 * The rate follows the guest: 30 Hz while it flips about 30 times a second
 * (every frame sampled once), 60 Hz otherwise. A panel that cannot refresh at
 * a multiple of 30 (a fixed 165 Hz one) gets the next faster rate it offers
 * (black_link_rate); the world timer's phase lock then stays off
 * (black_display_lockable).
 *
 * An adaptive-sync screen gets no display link: the link keeps the panel at
 * fixed divisors of its maximum rate. The presenter waits for each guest frame
 * and presents it at a time on a steady grid instead (black_vrr_target), which
 * the panel follows. */
@interface BlackDisplayLinkTarget : NSObject <CAMetalDisplayLinkDelegate>
@end
static CAMetalDisplayLinkUpdate *s_link_update;
static int s_link_running;
@implementation BlackDisplayLinkTarget
- (void)metalDisplayLink:(CAMetalDisplayLink *)link needsUpdate:(CAMetalDisplayLinkUpdate *)update
{
    (void)link;
    [s_link_update release];
    s_link_update = [update retain];
}
@end

/* The guest's frame rate over the last half second or more, as the 30 or
 * 60 Hz both presenter paths pace at; returns 1 when it changes. */
static unsigned s_guest_rate = 60;
static int black_GuestRate(void)
{
    static uint64_t since;
    static uint32_t frames_then;
    uint64_t now = black_DisplayNow();
    uint32_t frames = black_DisplayFrames();
    if (!since) {
        since = now;
        frames_then = frames;
        return 0;
    }
    if (now - since < 500000000ull) return 0;
    double per_second = (double)(frames - frames_then) * 1e9 / (double)(now - since);
    since = now;
    frames_then = frames;
    unsigned wanted = black_display_rate(s_guest_rate, per_second);
    if (wanted == s_guest_rate) return 0;
    s_guest_rate = wanted;
    fprintf(stderr, "[PACING] presenting at %u Hz (guest %.1f fps)\n", wanted, per_second);
    return 1;
}

/* The window's screen, read on the main thread about once a second (the
 * window can move between screens): its nominal refresh, and whether it has
 * adaptive sync with a range that includes 60 Hz. */
static _Atomic int s_vrr_screen;
static _Atomic double s_screen_hz;
static _Atomic uint32_t s_screen_id;
static void black_ScreenPoll(void)
{
    static uint64_t polled;
    uint64_t now = black_DisplayNow();
    if (now - polled < 1000000000ull) return;
    polled = now;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSScreen *screen = s_window.screen;
        const double sixty = 1.0 / 60.0, slack = 1e-4;
        int vrr = screen && screen.maximumRefreshInterval > screen.minimumRefreshInterval * 1.1 &&
            screen.minimumRefreshInterval <= sixty + slack && screen.maximumRefreshInterval >= sixty - slack;
        /* the nominal whole rate: 1 / minimumRefreshInterval reads 60.002 Hz
         * here, and a link asked for half of that ran at 15 Hz */
        atomic_store(&s_screen_hz, screen ? (double)screen.maximumFramesPerSecond : 0.0);
        atomic_store(&s_screen_id, [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue]);
        if (vrr != atomic_load(&s_vrr_screen)) {
            atomic_store(&s_vrr_screen, vrr);
            fprintf(stderr, "[PACING] %s screen\n", vrr ? "adaptive sync" : "fixed refresh");
        }
    });
}

/* Whether to pace on the grid: display pacing on an adaptive-sync screen. */
static int black_VrrWanted(void)
{
    black_ScreenPoll();
    return black_Pacing() == BLACK_PACING_DISPLAY && atomic_load(&s_vrr_screen);
}

static CAMetalDisplayLink *s_link;
/* The link's drawables shown and never shown (counted from their presented
 * handlers), and the screen on which display pacing gave the link up for the
 * steady timer, plus one (0 for none). */
static _Atomic uint32_t s_link_shown, s_link_dropped;
static uint32_t s_link_failed_screen;
static void black_DisplayLinkEnd(void)
{
    [s_link invalidate];
    [s_link release];
    s_link = nil;
    [s_link_update release];
    s_link_update = nil;
    s_link_running = 0;
    black_DisplayStop();
}

static int black_DisplayLinkWait(void)
{
    static BlackDisplayLinkTarget *target;
    static CFTimeInterval last_target;
    static uint64_t period;
    static double requested;
    static BlackDropWatch watch;
    black_GuestRate();
    double rate = black_link_rate(s_guest_rate, atomic_load(&s_screen_hz));
    if (!s_link) {
        if (!target) target = [[BlackDisplayLinkTarget alloc] init];
        s_link = [[CAMetalDisplayLink alloc] initWithMetalLayer:s_layer];
        s_link.delegate = target;
        s_link.preferredFrameLatency = 1.0f;
        [s_link addToRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
        s_link_running = 1;
        requested = 0;
        watch.started = 0;
    }
    if (rate != requested) {
        s_link.preferredFrameRateRange = CAFrameRateRangeMake((float)rate, (float)rate, (float)rate);
        requested = rate;
        last_target = 0;
        period = 0;
    }
    /* an update the last frame did not use is stale */
    [s_link_update release];
    s_link_update = nil;
    /* While the link is paused (the window hidden) keep checking for the
     * presenter's end, which joins this thread, and for a move to an
     * adaptive-sync screen. */
    while (!s_link_update && s_running && !black_VrrWanted()) {
        @autoreleasepool {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        }
        if (!s_link_update) black_DisplayStop();
    }
    if (!s_link_update) {
        black_DisplayLinkEnd();
        return 0;
    }
    /* the sample grid for the world timer: this instant, and the interval
     * between the refreshes the link targets, low-pass filtered */
    CFTimeInterval target_time = s_link_update.targetPresentationTimestamp;
    double interval = last_target > 0 ? (target_time - last_target) * 1e9 : 0;
    last_target = target_time;
    if (interval > 2e6 && interval < 1e8)
        period = period ? period + (int64_t)((int64_t)interval - (int64_t)period) / 8 : (uint64_t)interval;
    if (period) black_DisplaySample(black_DisplayNow(), period);
    if (black_Pacing() == BLACK_PACING_DISPLAY &&
        black_link_dropping(&watch, atomic_load(&s_link_shown), atomic_load(&s_link_dropped), black_DisplayNow())) {
        fprintf(stderr, "[PACING] display link losing frames on this screen: steady timer instead\n");
        s_link_failed_screen = atomic_load(&s_screen_id) + 1;
        black_DisplayLinkEnd();
    }
    return 0;
}

/* Adaptive sync: wait for the next finished guest frame (at most 50 ms, so a
 * paused guest still repaints), then present it on the grid
 * (display_pacing.h). A 30 fps frame is presented again half a step later: an
 * adaptive-sync range starts above 30 Hz (48 Hz here), and a panel left longer
 * than its longest interval falls back to fixed refresh, so the grid runs at
 * 60 Hz. Cleared when the presenter changes path. */
#define BLACK_VRR_MARGIN_NS 3000000ull /* submission to the GPU's last pass */
static struct {
    uint32_t seen;        /* the latest guest frame taken for presentation */
    int new_frame;        /* this present shows it for the first time */
    uint64_t last_target; /* the grid: the latest new frame's time, 0 for none */
    uint64_t repeat_at;   /* when to show it again, 0 for never */
    uint64_t present_at;  /* this present's time when it is the repeat */
} s_vrr;

static int black_VrrWait(void)
{
    black_GuestRate();
    s_vrr.new_frame = 0;
    s_vrr.present_at = 0;
    uint64_t deadline = black_DisplayNow() + 50000000ull;
    if (s_vrr.repeat_at && s_vrr.repeat_at - BLACK_VRR_MARGIN_NS < deadline)
        deadline = s_vrr.repeat_at - BLACK_VRR_MARGIN_NS;
    uint32_t frames = black_DisplayWaitFrame(s_vrr.seen, deadline);
    if (frames != s_vrr.seen) {
        s_vrr.seen = frames;
        s_vrr.new_frame = 1;
    } else if (s_vrr.repeat_at && black_DisplayNow() + BLACK_VRR_MARGIN_NS >= s_vrr.repeat_at) {
        s_vrr.present_at = s_vrr.repeat_at;
        s_vrr.repeat_at = 0;
    } else {
        s_vrr.last_target = 0; /* no frame for 50 ms: the next one starts a new grid */
    }
    return 0;
}

static void black_PresentDrawable(id<MTLCommandBuffer> command, id<CAMetalDrawable> drawable)
{
    uint64_t now = black_DisplayNow(), at = s_vrr.present_at;
    if (s_vrr.new_frame) {
        uint64_t step = 1000000000ull / s_guest_rate;
        at = black_vrr_target(s_vrr.last_target, now, step, BLACK_VRR_MARGIN_NS);
        s_vrr.last_target = at;
        s_vrr.repeat_at = s_guest_rate == 30 ? at + step / 2 : 0;
    }
    s_vrr.new_frame = 0;
    s_vrr.present_at = 0;
    /* A timed present (presentDrawable:atTime:) keeps the panel on fixed
     * refresh; an immediate one at the grid time lets it follow. */
    if (at > now + BLACK_VRR_MARGIN_NS) black_frame_wait(at - BLACK_VRR_MARGIN_NS - now, 0);
    if (s_link_running)
        [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
            atomic_fetch_add(shown.presentedTime > 0 ? &s_link_shown : &s_link_dropped, 1);
        }];
    [command presentDrawable:drawable];
}

static int black_PresenterSleep(const struct timespec *request, struct timespec *remaining)
{
    static int was_vrr = -1;
    switch (black_Pacing()) {
    case BLACK_PACING_LEGACY: return nanosleep(request, remaining);
    case BLACK_PACING_TIMER: return black_TimerSleep(request);
    case BLACK_PACING_DISPLAY:
    case BLACK_PACING_LINK: break;
    }
    if (!s_layer) return black_TimerSleep(request);
    int vrr = black_VrrWanted();
    if (vrr != was_vrr) {
        /* a move between screens: each path starts afresh */
        if (s_link) black_DisplayLinkEnd();
        memset(&s_vrr, 0, sizeof s_vrr);
        was_vrr = vrr;
    }
    if (vrr) return black_VrrWait();
    /* a screen where the link lost frames keeps the steady timer */
    if (black_Pacing() == BLACK_PACING_DISPLAY && s_link_failed_screen == atomic_load(&s_screen_id) + 1)
        return black_TimerSleep(request);
    return black_DisplayLinkWait();
}

/* The drawable for the presenter's next frame: the display link's, which the
 * link then presents at the refresh it targets, or the layer's own before the
 * link starts (the presenter's first frame comes before its first wait). */
static id<CAMetalDrawable> black_NextDrawable(void)
{
    if (s_link_running) {
        id<CAMetalDrawable> drawable = [[s_link_update.drawable retain] autorelease];
        [s_link_update release];
        s_link_update = nil;
        return drawable;
    }
    return [s_layer nextDrawable];
}

/* The DAC table as a 256x1 lookup for the scaling pass, with the player's
 * display brightness and gamma composed after it (display_gamma.h); 16-bit,
 * so that curve adds no banding, and uploaded only when the game's table or
 * those settings change. BLACK_GAMMA=off keeps identity in place of the
 * game's table for A/B; the player's curve still applies over it. */
static id<MTLTexture> black_GammaTexture(void)
{
    static id<MTLTexture> texture;
    static uint32_t uploaded = UINT32_MAX;
    static int uploaded_brightness = INT32_MIN, uploaded_gamma = INT32_MIN;
    static int disabled = -1;
    if (disabled < 0) {
        const char *mode = getenv("BLACK_GAMMA");
        disabled = mode && !strcmp(mode, "off");
    }
    if (!texture) {
        MTLTextureDescriptor *desc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Unorm
                                         width:BLACK_GAMMA_ENTRIES height:1 mipmapped:NO];
        texture = [s_device newTextureWithDescriptor:desc];
    }
    uint8_t rgb[BLACK_GAMMA_ENTRIES * 3];
    uint32_t version = black_GammaSnapshot(rgb);
    if (disabled) {
        version = 0;
        for (unsigned i = 0; i < BLACK_GAMMA_ENTRIES; ++i)
            rgb[i * 3] = rgb[i * 3 + 1] = rgb[i * 3 + 2] = (uint8_t)i;
    }
    int brightness = black_SettingsDisplayBrightness(), gamma = black_SettingsDisplayGamma();
    if (texture && (version != uploaded || brightness != uploaded_brightness || gamma != uploaded_gamma)) {
        uint16_t composed[BLACK_GAMMA_ENTRIES * 3], rgba[BLACK_GAMMA_ENTRIES * 4];
        black_GammaCompose(rgb, brightness, gamma, composed);
        for (unsigned i = 0; i < BLACK_GAMMA_ENTRIES; ++i) {
            rgba[i * 4] = composed[i * 3];
            rgba[i * 4 + 1] = composed[i * 3 + 1];
            rgba[i * 4 + 2] = composed[i * 3 + 2];
            rgba[i * 4 + 3] = 65535;
        }
        [texture replaceRegion:MTLRegionMake2D(0, 0, BLACK_GAMMA_ENTRIES, 1)
                   mipmapLevel:0 withBytes:rgba bytesPerRow:sizeof rgba];
        uploaded = version;
        uploaded_brightness = brightness;
        uploaded_gamma = gamma;
    }
    return texture;
}

/* SMAA on the frame as rendered, then MetalFX to the exact size of the area
 * the presentation pass fills (the same fit as its viewport), which then
 * samples it 1:1 instead of stretching. */
static id<MTLTexture> black_PostProcess(id<MTLCommandBuffer> command, id<MTLTexture> source,
    id<CAMetalDrawable> drawable)
{
    if (black_trace_enabled()) {
        /* GPU time of the whole presentation buffer: SMAA, MetalFX, the
         * scaling pass. Ends at completion, on the trace's own clock. */
        uint32_t frame = (uint32_t)s_fb_frames_presented;
        [command addCompletedHandler:^(id<MTLCommandBuffer> done) {
            double gpu = done.GPUEndTime - done.GPUStartTime;
            uint64_t now = black_trace_ns();
            if (gpu > 0 && gpu < 1) black_trace(BLACK_TRACE_GPU, frame, now - (uint64_t)(gpu * 1e9), now, 0, 0);
        }];
    }
    /* A picture of the mission for the Saves page (slot_info.h): the frame
     * as the game drew it, copied with this buffer and reduced once the GPU
     * is done, off this thread's way. Every few seconds of play only. */
    {
        struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
        double now = t.tv_sec + t.tv_nsec / 1e9;
        if (source.pixelFormat == MTLPixelFormatBGRA8Unorm && !pvideo_active() && black_SlotInfoWantsFrame(now)) {
            NSUInteger w = source.width, h = source.height;
            id<MTLBuffer> copy = [s_device newBufferWithLength:w * h * 4 options:MTLResourceStorageModeShared];
            if (copy) {
                id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
                [blit copyFromTexture:source sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                           sourceSize:MTLSizeMake(w, h, 1) toBuffer:copy destinationOffset:0
                  destinationBytesPerRow:w * 4 destinationBytesPerImage:w * h * 4];
                [blit endEncoding];
                double aspect = display_aspect();
                [command addCompletedHandler:^(id<MTLCommandBuffer> done) {
                    if (done.status == MTLCommandBufferStatusCompleted)
                        black_SlotInfoFrame(copy.contents, (uint32_t)w, (uint32_t)h, w * 4, aspect, now);
                }];
                [copy release]; /* the handler keeps its own reference */
            }
        }
    }
    if (black_SmaaWanted()) source = black_SmaaApply(s_device, command, source);
    if (black_UpscaleWanted()) {
        double tw = (double)drawable.texture.width, th = (double)drawable.texture.height;
        double aspect = display_aspect(), vw = tw, vh = tw / aspect;
        if (vh > th) { vh = th; vw = th * aspect; }
        source = black_UpscaleApply(s_device, command, source, (NSUInteger)floor(vw), (NSUInteger)floor(vh));
    }
    return source;
}

/* The host pumps Cocoa itself rather than running NSApplication's main loop.
 * Explicitly exit on the main thread, flushing stdio/atexit and releasing the
 * captured pointer. Do not wait forever for a blocked guest thread. */
void black_AudioFadeOut(void);
void black_HostQuit(void)
{
    /* Before exit: ending the process mid-buffer clicked in the speakers. */
    black_AudioFadeOut();
    black_WindowStateFlush();
    xek_capture_mouse(NO);
    xbox_KeyboardReleaseAll();
    xbox_MouseReleaseAll();
    fprintf(stderr, "[HOST] Quit BLACK requested; exiting normally\n");
    exit(0);
}

static int black_StableFrameAvailable(void)
{
    if (!getenv("BLACK_STABLE_FRAMES") || !xnv2a_hires_acquire || pvideo_active()) return 0;
    uint64_t seq;
    uint32_t w, h, stride;
    const uint8_t *px = xnv2a_hires_acquire(&seq, &w, &h, &stride);
    if (!px) return 0;
    xnv2a_hires_release();
    return seq && w && h;
}

static int update_pixels(void)
{
    uint64_t start = black_trace_ns();
    int result;
    if (black_StableFrameAvailable()) {
        /* The source will be the immutable completed GPU snapshot below.
         * Do not race downloads into guest RAM or select a historical buffer. */
        pthread_mutex_lock(&s_pixels_lock);
        result = ensure_pixels();
        pthread_mutex_unlock(&s_pixels_lock);
    } else result = black_OriginalUpdatePixels();
    black_trace(BLACK_TRACE_PIXELS, (uint32_t)s_fb_frames_presented, start, black_trace_ns(),
        xnv2a_flip_count ? xnv2a_flip_count() : 0, result);
    return result;
}

static void render_frame(void)
{
    uint64_t start = black_trace_ns();
    black_FrameStatsPresent((uint32_t)s_fb_frames_presented, black_FrameStatsNow());
    uint32_t before = xnv2a_flip_count ? xnv2a_flip_count() : 0;
    black_OriginalRenderFrame();
    black_trace(BLACK_TRACE_PRESENT, (uint32_t)s_fb_frames_presented, start, black_trace_ns(),
        before, xnv2a_flip_count ? xnv2a_flip_count() : 0);
}

static void black_MenuCapture(int opening)
{
    extern void black_AudioSetMenuOpen(int);
    black_AudioSetMenuOpen(opening);
    static int restore_mouse;
    if (opening) {
        restore_mouse = s_mouse_captured;
        xbox_KeyboardReleaseAll();
        xbox_MouseReleaseAll();
        memset(s_keycode_slot, 0xFF, sizeof s_keycode_slot);
        xek_capture_mouse(NO);
    } else if (restore_mouse && black_InputKeyboardActive() && !black_GameMenuActive() &&
               NSApp.active && s_window.keyWindow) xek_capture_mouse(YES);
}

/* A click on the Dock icon sends the running app a reopen Apple event, and
 * Quit in the Dock menu, log out, restart and shut down send it a quit one.
 * The host pumps events itself and never runs -[NSApplication
 * finishLaunching], which installs AppKit's handlers, so the click did
 * nothing (Cmd+Tab, activation by the window server, worked) and the quit
 * was ignored. Reopen brings the game window back, into its full-screen
 * space if it has one; quit takes the same path as Cmd+Q. */
@interface BlackReopenHandler : NSObject
@end
@implementation BlackReopenHandler
- (void)reopen:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)reply
{
    (void)event; (void)reply;
    if (!s_window) return;
    if (NSApp.hidden) [NSApp unhide:nil];
    if (s_window.miniaturized) [s_window deminiaturize:nil];
    [NSApp activate];
    [s_window makeKeyAndOrderFront:nil];
}
- (void)quit:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)reply
{
    (void)event; (void)reply;
    void black_HostQuit(void);
    black_HostQuit();
}
@end

static void black_InstallReopenHandler(void)
{
    static BlackReopenHandler *handler;
    if (handler) return;
    /* What NSApplication's run does first, and SDL's own Cocoa loop too:
     * check in with the system as a launched app. Its default Apple event
     * handlers are replaced right after. */
    [NSApp finishLaunching];
    handler = [[BlackReopenHandler alloc] init];
    [[NSAppleEventManager sharedAppleEventManager] setEventHandler:handler
        andSelector:@selector(reopen:reply:) forEventClass:'aevt' andEventID:'rapp'];
    [[NSAppleEventManager sharedAppleEventManager] setEventHandler:handler
        andSelector:@selector(quit:reply:) forEventClass:'aevt' andEventID:'quit'];
}

/* GPU flip paths also request lazy window startup. Suppress those in a
 * headless run, not just the main host's initial startup call. */
void xbox_FramebufferWindowStart(void)
{
    if (!getenv("BLACK_HEADLESS")) {
        black_OriginalFramebufferWindowStart();
        if ([NSThread isMainThread] && s_window) {
            black_MenuAttach(s_window, black_MenuCapture);
            black_InstallReopenHandler();
        }
    }
}

void xbox_FramebufferWindowStop(void)
{
    black_MenuDetach();
    black_OriginalFramebufferWindowStop();
}

#include "mouse_capture.h"
/* Main-thread pointer mode follows both the page and the selected device. */
void black_HostInputPump(void)
{
    if(!s_window)return;
    static int was_menu;
    static BlackMouseCapture capture;
    int menu=black_GameMenuActive(),active=NSApp.active&&s_window.keyWindow;
    black_InputFocusChanged(active);
    int wanted=black_mouse_capture(&capture,black_InputKeyboardActive(),menu,
        black_MenuIsOpen(),active,getenv("RECOMP_BACKGROUND")!=NULL);
    if(wanted>=0)xek_capture_mouse(wanted);
    /* Seed a newly entered menu only. Event locations are authoritative:
     * polling the global cursor here can overwrite a queued click before the
     * guest consumes it (remote/assisted pointer events need not warp it). */
    if(menu&&!was_menu){
        NSPoint p=[s_window.contentView convertPoint:s_window.mouseLocationOutsideOfEventStream fromView:nil];
        float x=0,y=0;int inside=black_FramePointer(p.x,p.y,s_window.contentView.bounds.size.width,
            s_window.contentView.bounds.size.height,(float)display_aspect(),&x,&y);
        black_GamePointerPosition(x,y,inside&&active&&!black_MenuIsOpen()&&!getenv("RECOMP_BACKGROUND"));
    }
    was_menu=menu;
}
