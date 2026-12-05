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

/* The presenter's waits: by default on the display link, or for each guest
 * frame on an adaptive-sync screen (display_pacing.h); on a steady 60 Hz
 * deadline with BLACK_TIMER_PACING, or the upstream sleep after every frame
 * with BLACK_LEGACY_PACING. Defined after the presenter source, which they
 * need. */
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

#define nanosleep black_PresenterSleep
#define xbox_FramebufferWindowStart black_OriginalFramebufferWindowStart
#define xbox_FramebufferWindowStop black_OriginalFramebufferWindowStop
#include BLACK_PRESENTER_SOURCE
#undef nanosleep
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
 * a multiple of 30 (a fixed 165 Hz one) gets the nearest rate it offers; the
 * world timer's phase lock then stays off (black_display_lockable).
 *
 * An adaptive-sync screen gets no display link: the link keeps the panel at
 * fixed divisors of its maximum rate. The presenter waits for each guest frame
 * and presents it at a time on a steady grid instead (black_vrr_target), which
 * the panel follows; BLACK_DISPLAY_LINK_ONLY keeps the link there too. */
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

static int black_DisplayLinkWanted(void)
{
    static int wanted = -1;
    if (wanted < 0) wanted = !getenv("BLACK_LEGACY_PACING") && !getenv("BLACK_TIMER_PACING");
    return wanted;
}

/* The guest's flip rate over the last half second or more, as the 30 or
 * 60 Hz the presenter paces at; returns 1 when the rate changes. */
static int black_GuestRate(unsigned *rate)
{
    static uint64_t since;
    static unsigned flips_then;
    uint64_t now = black_DisplayNow();
    unsigned flips = xnv2a_flip_count ? xnv2a_flip_count() : 0;
    if (!since) {
        since = now;
        flips_then = flips;
        return 0;
    }
    if (now - since < 500000000ull) return 0;
    double per_second = (double)(flips - flips_then) * 1e9 / (double)(now - since);
    since = now;
    flips_then = flips;
    unsigned wanted = black_display_rate(*rate, per_second);
    if (wanted == *rate) return 0;
    *rate = wanted;
    fprintf(stderr, "[PACING] presenting at %u Hz (guest %.1f fps)\n", wanted, per_second);
    return 1;
}

/* Whether the window's screen has adaptive sync, read on the main thread
 * about once a second (the window can move between screens). */
static _Atomic int s_vrr_screen;
static int black_VrrActive(void)
{
    static int allowed = -1;
    static uint64_t polled;
    if (allowed < 0) allowed = !getenv("BLACK_DISPLAY_LINK_ONLY");
    if (!allowed) return 0;
    uint64_t now = black_DisplayNow();
    if (now - polled >= 1000000000ull) {
        polled = now;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSScreen *screen = s_window.screen;
            int vrr = screen && screen.maximumRefreshInterval > screen.minimumRefreshInterval * 1.1;
            if (vrr != atomic_load(&s_vrr_screen)) {
                atomic_store(&s_vrr_screen, vrr);
                fprintf(stderr, "[PACING] %s\n", vrr ? "adaptive sync screen: frames on a timed grid"
                                                     : "fixed refresh screen: presenter on the display link");
            }
        });
    }
    return atomic_load(&s_vrr_screen);
}

static CAMetalDisplayLink *s_link;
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
    static unsigned rate;
    static CFTimeInterval last_target;
    static uint64_t period;
    if (!s_link) {
        if (!target) target = [[BlackDisplayLinkTarget alloc] init];
        s_link = [[CAMetalDisplayLink alloc] initWithMetalLayer:s_layer];
        s_link.delegate = target;
        s_link.preferredFrameLatency = 1.0f;
        rate = 60;
        s_link.preferredFrameRateRange = CAFrameRateRangeMake(60.0f, 60.0f, 60.0f);
        [s_link addToRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
        s_link_running = 1;
        last_target = 0;
        period = 0;
    }
    /* an update the last frame did not use is stale */
    [s_link_update release];
    s_link_update = nil;
    if (black_GuestRate(&rate))
        s_link.preferredFrameRateRange = CAFrameRateRangeMake((float)rate, (float)rate, (float)rate);
    /* While the link is paused (the window hidden) keep checking for the
     * presenter's end, which joins this thread, and for a move to an
     * adaptive-sync screen. */
    while (!s_link_update && s_running && !black_VrrActive()) {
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
    return 0;
}

/* Adaptive sync: wait for the next guest flip (at most 50 ms, so a paused
 * guest still repaints), then present it on the grid (display_pacing.h). A
 * 30 fps frame is presented again half a step later: an adaptive-sync range
 * starts above 30 Hz (48 Hz here), and a panel left longer than its longest
 * interval falls back to fixed refresh, so the grid runs at 60 Hz. */
static unsigned s_vrr_rate = 60;
static int s_vrr_new_frame;
static uint64_t s_vrr_last_target, s_vrr_repeat_at, s_vrr_present_at;
#define BLACK_VRR_MARGIN_NS 3000000ull /* submission to the GPU's last pass */
static int black_VrrWait(void)
{
    static uint32_t seen;
    black_GuestRate(&s_vrr_rate);
    uint64_t start = black_DisplayNow();
    s_vrr_new_frame = 0;
    s_vrr_present_at = 0;
    while (s_running) {
        uint32_t flips = xnv2a_flip_count ? xnv2a_flip_count() : 0;
        uint64_t now = black_DisplayNow();
        if (flips != seen) {
            seen = flips;
            s_vrr_new_frame = 1;
            break;
        }
        if (s_vrr_repeat_at && now + BLACK_VRR_MARGIN_NS >= s_vrr_repeat_at) {
            s_vrr_present_at = s_vrr_repeat_at;
            s_vrr_repeat_at = 0;
            break;
        }
        if (now - start > 50000000ull) break;
        struct timespec poll = {0, 500000};
        nanosleep(&poll, NULL);
    }
    if (!s_vrr_new_frame && !s_vrr_present_at) s_vrr_last_target = 0;
    return 0;
}

static void black_PresentDrawable(id<MTLCommandBuffer> command, id<CAMetalDrawable> drawable)
{
    uint64_t now = black_DisplayNow(), at = s_vrr_present_at;
    if (s_vrr_new_frame && !s_link_running) {
        uint64_t step = 1000000000ull / s_vrr_rate;
        at = black_vrr_target(s_vrr_last_target, now, step, BLACK_VRR_MARGIN_NS);
        s_vrr_last_target = at;
        s_vrr_repeat_at = s_vrr_rate == 30 ? at + step / 2 : 0;
    }
    s_vrr_new_frame = 0;
    s_vrr_present_at = 0;
    /* A timed present (presentDrawable:atTime:) keeps the panel on fixed
     * refresh; an immediate one at the grid time lets it follow. */
    if (at > now + BLACK_VRR_MARGIN_NS) black_frame_wait(at - BLACK_VRR_MARGIN_NS - now, 0);
    [command presentDrawable:drawable];
}

static int black_PresenterSleep(const struct timespec *request, struct timespec *remaining)
{
    static int legacy = -1;
    if (legacy < 0)
        legacy = getenv("BLACK_LEGACY_PACING") != NULL;
    if (legacy)
        return nanosleep(request, remaining);
    if (black_DisplayLinkWanted() && s_layer) {
        if (!black_VrrActive()) return black_DisplayLinkWait();
        if (s_link) black_DisplayLinkEnd();
        return black_VrrWait();
    }
    return black_TimerSleep(request);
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
