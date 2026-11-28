// VoiceForge — live voice changer for calls.
//
// One dylib, three roles:
//   SpringBoard          reads the Settings pane, watches calls (CallKit) and publishes a
//                        64-bit state word + a target word through notify(3); saves voices
//                        picked from the in-call menu.
//   audiomxd/mediaserverd hooks the public AudioToolbox render/process entry points and runs
//                        the VFDSP engine on the microphone stream while a call is active.
//   InCallService        draws the in-call button and voice menu.
#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CallKit/CallKit.h>
#import <AVFoundation/AVFoundation.h>
#import <notify.h>
#import <os/log.h>
#include <stdlib.h>
#include <unistd.h>
#include <string.h>
#include "VFDSP.h"

#define VF_PREFS_DOMAIN   CFSTR("com.voiceforge.prefs")
#define VF_PREFS_CHANGED  "com.voiceforge/prefs"
#define VF_STATE_NAME     "com.voiceforge.state"
#define VF_TARGET_NAME    "com.voiceforge.target"
#define VF_SELECT_PREFIX  "com.voiceforge.select."  // in-call menu -> SpringBoard ("preset.N" / "pitch.N")

// state word
#define VF_ST_PRESET(s)   ((int)((s) & 0xff))
#define VF_ST_ENABLED     (1ULL << 8)
#define VF_ST_INCALL      (1ULL << 9)
#define VF_ST_DEBUG       (1ULL << 10)
#define VF_ST_ALWAYS      (1ULL << 11)
#define VF_ST_HIDE_BUTTON (1ULL << 12)   // hide the in-call button (unset = shown, so a failed read still shows it)
#define VF_ST_PITCH(s)    ((float)(((s) >> 16) & 0xff) / 100.0f)
#define VF_ST_FORMANT(s)  ((float)(((s) >> 24) & 0xff) / 100.0f)

// target word: [0..31] component subtype (0 = auto), [32..35] function (0 = any), [36..43] bus (0xff = any)
enum { VF_FN_ANY = 0, VF_FN_RENDER = 1, VF_FN_PROCESS = 2, VF_FN_PROCESS_MULTI = 3 };
#define VF_TG_SUBTYPE(t)  ((OSType)((t) & 0xffffffffULL))
#define VF_TG_FN(t)       ((int)(((t) >> 32) & 0xf))
#define VF_TG_BUS(t)      ((int)(((t) >> 36) & 0xff))

#define VFLog(fmt, ...) os_log_error(OS_LOG_DEFAULT, "VoiceForge: " fmt, ##__VA_ARGS__)

#define VF_VERSION "0.9.6"

// Diagnostics: the audio server reports events as two 64-bit words through a ring of notify
// names ("com.voiceforge.diag.N" + ".a"/".b"); SpringBoard writes them to a text file.
//   word b: [0..3] kind, [4..7] fn, [8..15] bus/preset/input kHz, [16..23] channels,
//           [24..43] sample rate, 44 float, 45 non-interleaved, [46..51] bits, 52 audio-side inCall,
//           53 target match, 54 wants processing, 55 mediaserverd, [56..63] frames/16
#define VF_DIAG_PREFIX    "com.voiceforge.diag."
#define VF_DIAG_SLOTS     16
#define VF_DIAG_PATH      @"/var/mobile/Documents/VoiceForge-diagnostics.txt"
enum { VF_DIAG_LOAD = 1, VF_DIAG_UNIT = 2, VF_DIAG_CONVERTER = 3, VF_DIAG_PROCESSING = 4, VF_DIAG_VOICED = 5 };

// =====================================================================================
// SpringBoard side
// =====================================================================================

static int sSBStateToken = -1, sSBTargetToken = -1;
static BOOL sInCall;
static BOOL sIncomingCall;   // at least one live call is incoming (only those can be hidden by CallHider)

static dispatch_queue_t sSBDiagQueue;
static int sSBDiagA[VF_DIAG_SLOTS], sSBDiagB[VF_DIAG_SLOTS];
static uint64_t sLastPublished = ~0ULL;

static void vf_diag_write(NSString *line) {
    if (!sSBDiagQueue) return;
    static NSDateFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [NSDateFormatter new];
        fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
    });
    NSString *stamped = [NSString stringWithFormat:@"[%@] %@\n", [fmt stringFromDate:[NSDate date]], line];
    dispatch_async(sSBDiagQueue, ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *path = VF_DIAG_PATH, *old = [VF_DIAG_PATH stringByAppendingString:@".old"];
        if ([[fm attributesOfItemAtPath:path error:nil] fileSize] > 512 * 1024) {
            [fm removeItemAtPath:old error:nil];
            [fm moveItemAtPath:path toPath:old error:nil];
        }
        if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
        NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
        [h seekToEndOfFile];
        [h writeData:[stamped dataUsingEncoding:NSUTF8StringEncoding]];
        [h closeFile];
    });
}

static NSString *vf_cc(uint32_t v) {
    char b[5];
    for (int i = 0; i < 4; i++) {
        char c = (char)((v >> (24 - 8 * i)) & 0xff);
        b[i] = (c >= 32 && c < 127) ? c : '?';
    }
    b[4] = 0;
    return [NSString stringWithUTF8String:b];
}

static NSString *vf_diag_describe(uint64_t a, uint64_t b) {
    int kind = (int)(b & 0xf), fn = (int)((b >> 4) & 0xf), bus = (int)((b >> 8) & 0xff);
    int ch = (int)((b >> 16) & 0xff), bits = (int)((b >> 46) & 0x3f), frames = (int)((b >> 56) & 0xff) * 16;
    unsigned rate = (unsigned)((b >> 24) & 0xfffff);
    BOOL isFloat = (b >> 44) & 1, nonInt = (b >> 45) & 1, inCall = (b >> 52) & 1, match = (b >> 53) & 1, want = (b >> 54) & 1;
    NSString *proc = ((b >> 55) & 1) ? @"mediaserverd" : @"audiomxd";
    NSString *fmt = [NSString stringWithFormat:@"%uHz ch=%d %@%d%@", rate, ch, isFloat ? @"float" : @"int", bits,
                     nonInt ? @" non-interleaved" : @""];
    NSArray *fns = @[ @"any", @"render", @"process", @"multi" ];
    NSString *fnName = fn < (int)fns.count ? fns[fn] : @"?";
    switch (kind) {
        case VF_DIAG_LOAD:
            return [NSString stringWithFormat:@"%@ loaded VoiceForge: settings %@, read state=0x%llx (enabled=%d preset=%d inCall=%d)",
                    proc, bus ? @"READABLE" : @"NOT READABLE", a, (int)((a >> 8) & 1), (int)(a & 0xff), (int)((a >> 9) & 1)];
        case VF_DIAG_UNIT:
            return [NSString stringWithFormat:@"%@ unit %@/%@ %@ bus=%d %@ frames~%d | audio-inCall=%d target-match=%d wants-processing=%d",
                    proc, vf_cc((uint32_t)(a >> 32)), vf_cc((uint32_t)a), fnName, bus, fmt, frames, inCall, match, want];
        case VF_DIAG_PROCESSING:
            return [NSString stringWithFormat:@"%@ PROCESSING %@/%@ %@ %@ with preset %d",
                    proc, vf_cc((uint32_t)(a >> 32)), vf_cc((uint32_t)a), fnName, fmt, bus];
        case VF_DIAG_CONVERTER:
            return [NSString stringWithFormat:@"%@ converter %@ -> %@ (%@) in=%dkHz out=%@ frames~%d | audio-inCall=%d",
                    proc, vf_cc((uint32_t)(a >> 32)), vf_cc((uint32_t)a), fn == 1 ? @"convert" : @"fill", bus, fmt, frames, inCall];
        case VF_DIAG_VOICED:
            return [NSString stringWithFormat:@"%@ voice tracking on %@/%@: pitch found in %d%% of speech over the last ~10 s%@",
                    proc, vf_cc((uint32_t)(a >> 32)), vf_cc((uint32_t)a), bus,
                    bus < 30 ? @"  <-- LOW: the engine is barely changing the voice" : @""];
        default:
            return [NSString stringWithFormat:@"%@ unknown event 0x%llx 0x%llx", proc, a, b];
    }
}

static void vf_diag_received(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef info) {
    NSString *name = (__bridge NSString *)n;
    int i = [name substringFromIndex:strlen(VF_DIAG_PREFIX)].intValue;
    if (i < 0 || i >= VF_DIAG_SLOTS) return;
    uint64_t a = 0, b = 0;
    notify_get_state(sSBDiagA[i], &a);
    notify_get_state(sSBDiagB[i], &b);
    vf_diag_write([vf_diag_describe(a, b) stringByAppendingFormat:@" | SpringBoard-inCall=%d", sInCall ? 1 : 0]);
}

static void vf_diag_springboard_init(void) {
    sSBDiagQueue = dispatch_queue_create("com.voiceforge.diagfile", DISPATCH_QUEUE_SERIAL);
    for (int i = 0; i < VF_DIAG_SLOTS; i++) {
        sSBDiagA[i] = sSBDiagB[i] = -1;
        notify_register_check([NSString stringWithFormat:@VF_DIAG_PREFIX "%d.a", i].UTF8String, &sSBDiagA[i]);
        notify_register_check([NSString stringWithFormat:@VF_DIAG_PREFIX "%d.b", i].UTF8String, &sSBDiagB[i]);
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, vf_diag_received,
                                        (__bridge CFStringRef)[NSString stringWithFormat:@VF_DIAG_PREFIX "%d", i],
                                        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    vf_diag_write(@"===== SpringBoard loaded VoiceForge " VF_VERSION " =====");
}

static id vf_pref(NSString *key) {
    return CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, VF_PREFS_DOMAIN));
}

static double vf_pref_double(NSString *key, double def) {
    id v = vf_pref(key);
    return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : def;
}

static BOOL vf_pref_bool(NSString *key, BOOL def) {
    id v = vf_pref(key);
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : def;
}

static OSType vf_fourcc(NSString *s) {
    const char *c = s.UTF8String;
    if (!c || strlen(c) != 4) return 0;
    return ((OSType)c[0] << 24) | ((OSType)c[1] << 16) | ((OSType)c[2] << 8) | (OSType)c[3];
}

// "auto", or "<fn>:<subtype>[:<bus>]" e.g. "render:vpio:1", "process:vp4 ", "any:auvp:*"
static uint64_t vf_parse_target(NSString *spec) {
    NSArray<NSString *> *parts = [[spec stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet]
                                  componentsSeparatedByString:@":"];
    if (parts.count < 2) return 0;
    NSDictionary *fns = @{ @"any": @(VF_FN_ANY), @"render": @(VF_FN_RENDER),
                           @"process": @(VF_FN_PROCESS), @"multi": @(VF_FN_PROCESS_MULTI) };
    NSNumber *fn = fns[parts[0].lowercaseString];
    OSType subtype = vf_fourcc(parts[1]);
    if (!fn || !subtype) return 0;
    uint64_t bus = 0xff;
    if (parts.count > 2 && ![parts[2] isEqualToString:@"*"]) bus = (uint64_t)(parts[2].intValue & 0xff);
    return (uint64_t)subtype | ((uint64_t)fn.intValue << 32) | (bus << 36);
}

// ---- Sweep mode: Target = "sweep". During a call SpringBoard cycles the published target through
// every plausible voice stage, a few seconds each, and writes the step times to the diagnostics
// file. Listening back (e.g. a voicemail greeting recorded on speaker) shows which step changed the
// voice, which names the stage for that audio route. Nothing on the audio side changes.
static const char *kSweepStages[] = {
    "egt3", "nnet", "vlc2", "dees", "ldnm", "vrq2", "amsk", "clsl", "gltc", "vben", "firf", "cngn",
    "dydk", "sfcl", "lkir", "buzk", "mstk", "cfrk", "tmst", "sdly", "lec5", "dspg", "sila", "nbeq",
};
#define VF_SWEEP_COUNT ((int)(sizeof kSweepStages / sizeof *kSweepStages))
#define VF_SWEEP_SECONDS 5.0
static int sSweepStep = -1;
static NSTimer *sSweepTimer;
static NSTimer *sRouteTimer;
static NSString *sLastRoute;

static BOOL vf_sweep_requested(void) {
    id spec = vf_pref(@"targetSpec");
    return [spec isKindOfClass:NSString.class] && [[spec lowercaseString] isEqualToString:@"sweep"];
}

static uint64_t vf_sweep_target(void) {
    if (sSweepStep < 0) return 0;
    const char *c = kSweepStages[sSweepStep % VF_SWEEP_COUNT];
    OSType sub = ((OSType)c[0] << 24) | ((OSType)c[1] << 16) | ((OSType)c[2] << 8) | (OSType)c[3];
    return (uint64_t)sub | ((uint64_t)VF_FN_ANY << 32) | (0xffULL << 36);   // any fn, any bus
}

static void vf_publish(void);

static void vf_update_call_timers(void);

// Puts Target back to "auto" so a sweep can never outlive the test it was meant for.
static void vf_sweep_finish(NSString *why) {
    CFPreferencesSetAppValue(CFSTR("targetSpec"), CFSTR("auto"), VF_PREFS_DOMAIN);
    CFPreferencesAppSynchronize(VF_PREFS_DOMAIN);
    vf_diag_write([NSString stringWithFormat:@"SWEEP finished (%@): Target reset to auto", why]);
    vf_update_call_timers();
}

static void vf_sweep_tick(void) {
    sSweepStep = sSweepStep < 0 ? 0 : sSweepStep + 1;
    if (sSweepStep >= VF_SWEEP_COUNT) {
        vf_sweep_finish(@"all stages tried");
        return;
    }
    vf_diag_write([NSString stringWithFormat:@"SWEEP step %d/%d: now changing stage '%s'",
                   sSweepStep + 1, VF_SWEEP_COUNT, kSweepStages[sSweepStep]]);
    vf_publish();
}

static NSString *vf_current_route(void) {
    NSMutableArray *parts = [NSMutableArray array];
    for (AVAudioSessionPortDescription *port in AVAudioSession.sharedInstance.currentRoute.outputs)
        [parts addObject:port.portType ?: @"?"];
    return parts.count ? [parts componentsJoinedByString:@"+"] : @"none";
}

static void vf_route_tick(void) {
    NSString *r = vf_current_route();
    if ([r isEqualToString:sLastRoute]) return;
    sLastRoute = r;
    vf_diag_write([NSString stringWithFormat:@"ROUTE: output now %@", r]);
}

// Called on the main queue whenever the call state or the preferences change.
static void vf_update_call_timers(void) {
    BOOL sweep = sInCall && vf_sweep_requested();
    if (sweep && !sSweepTimer) {
        sSweepStep = -1;
        vf_diag_write([NSString stringWithFormat:@"SWEEP started: %d stages, %.0f s each", VF_SWEEP_COUNT, VF_SWEEP_SECONDS]);
        vf_sweep_tick();
        sSweepTimer = [NSTimer scheduledTimerWithTimeInterval:VF_SWEEP_SECONDS repeats:YES block:^(NSTimer *t) { vf_sweep_tick(); }];
    } else if (!sweep && sSweepTimer) {
        [sSweepTimer invalidate];
        sSweepTimer = nil;
        sSweepStep = -1;
        vf_diag_write(@"SWEEP stopped");
        vf_publish();
        // a sweep cut short by the call ending must not carry over to the next call
        if (!sInCall && vf_sweep_requested()) vf_sweep_finish(@"call ended");
    }
    if (sInCall && !sRouteTimer) {
        sLastRoute = nil;
        vf_route_tick();
        sRouteTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) { vf_route_tick(); }];
    } else if (!sInCall && sRouteTimer) {
        [sRouteTimer invalidate];
        sRouteTimer = nil;
    }
}

static void vf_publish(void) {
    CFPreferencesAppSynchronize(VF_PREFS_DOMAIN);
    uint64_t s = 0;
    int preset = (int)vf_pref_double(@"preset", 0);
    if (preset < 0 || preset >= VF_PRESET_COUNT) preset = 0;
    s |= (uint64_t)preset;
    if (vf_pref_bool(@"enabled", YES)) s |= VF_ST_ENABLED;
    if (sInCall) s |= VF_ST_INCALL;
    if (vf_pref_bool(@"debugLog", NO)) s |= VF_ST_DEBUG;
    if (vf_pref_bool(@"alwaysOn", NO)) s |= VF_ST_ALWAYS;
    if (!vf_pref_bool(@"inCallButton", YES)) s |= VF_ST_HIDE_BUTTON;
    uint64_t pitch = (uint64_t)lround(fmin(fmax(vf_pref_double(@"customPitch", 1.3), 0.5), 2.5) * 100);
    uint64_t formant = (uint64_t)lround(fmin(fmax(vf_pref_double(@"customFormant", 1.1), 0.5), 2.5) * 100);
    s |= pitch << 16 | formant << 24;

    id spec = vf_pref(@"targetSpec");
    uint64_t target = sSweepStep >= 0 ? vf_sweep_target()
                    : [spec isKindOfClass:NSString.class] ? vf_parse_target(spec) : 0;

    notify_set_state(sSBTargetToken, target);
    notify_set_state(sSBStateToken, s);
    notify_post(VF_TARGET_NAME);
    notify_post(VF_STATE_NAME);

    if (s != sLastPublished) {
        sLastPublished = s;
        vf_diag_write([NSString stringWithFormat:@"SpringBoard published: enabled=%d preset=%d (%s) inCall=%d custom pitch=%.2f formant=%.2f target=%@",
                       (s & VF_ST_ENABLED) ? 1 : 0, preset, vf_preset_name((VFPreset)preset), sInCall ? 1 : 0,
                       pitch / 100.0, formant / 100.0, [spec isKindOfClass:NSString.class] ? spec : @"auto"]);
    }
}

@interface VFInCallUI : NSObject
+ (instancetype)shared;
- (void)callStateChanged;
- (void)refreshFromPrefs;
@end

// 1 = the current call is with a number not in Contacts, 0 = a saved contact, -1 = can't tell yet
static int vf_classify_current_call(void);
static void vf_apply_selection(int preset, int pitchX100);

@interface VFCallWatcher : NSObject <CXCallObserverDelegate>
@property (nonatomic, strong) NSMutableDictionary<NSUUID *, NSNumber *> *decided;   // call -> classification applied
@end
@interface VFCallWatcher ()
- (void)applyDefaultVoiceFor:(CXCall *)call;
@property (nonatomic, strong) CXCallObserver *observer;
@end

@implementation VFCallWatcher
- (instancetype)init {
    if ((self = [super init])) {
        _observer = [CXCallObserver new];
        [_observer setDelegate:self queue:dispatch_get_main_queue()];
        [self update];
    }
    return self;
}
- (void)callObserver:(CXCallObserver *)observer callChanged:(CXCall *)call {
    [self update];
}
// At the start of a call: unknown number -> the default voice chosen in Settings, saved
// contact -> voice off. The user can still change it from the button during the call.
- (void)applyDefaultVoiceFor:(CXCall *)call {
    if (!vf_pref_bool(@"autoUnknown", YES)) return;
    if (!self.decided) self.decided = [NSMutableDictionary dictionary];
    NSNumber *prev = self.decided[call.UUID];
    if (prev && prev.intValue >= 0) return;                    // already decided for this call
    if (prev && call.hasConnected == NO) return;                // undetermined: retry once it connects
    int cls = vf_classify_current_call();
    self.decided[call.UUID] = @(cls);
    if (cls < 0) {
        vf_diag_write(@"CALL start: caller not identifiable yet, leaving the voice as it is");
        return;
    }
    int preset = 0;
    if (cls == 1) {
        preset = (int)vf_pref_double(@"unknownPreset", VF_PRESET_FEMALE);
        if (preset < 0 || preset >= VF_PRESET_COUNT) preset = VF_PRESET_FEMALE;
    }
    vf_apply_selection(preset, 0);
    vf_diag_write([NSString stringWithFormat:@"CALL start: %@ -> voice %s", cls == 1 ? @"unknown number" : @"saved contact",
                   vf_preset_name((VFPreset)preset)]);
}

- (void)update {
    BOOL active = NO, incoming = NO;
    NSMutableSet<NSUUID *> *live = [NSMutableSet set];
    for (CXCall *call in self.observer.calls) {
        if (call.hasEnded) continue;
        active = YES;
        [live addObject:call.UUID];
        if (!call.isOutgoing) incoming = YES;
        [self applyDefaultVoiceFor:call];
    }
    // Calls that have ended: if the voice was switched on automatically for an unknown
    // number, switch it off again so it does not carry into the next call. Calls with saved
    // contacts (or undetermined ones) are left exactly as the user had them.
    BOOL turnOff = NO;
    for (NSUUID *uuid in [self.decided.allKeys copy]) {
        if ([live containsObject:uuid]) continue;
        if (self.decided[uuid].intValue == 1) turnOff = YES;
        [self.decided removeObjectForKey:uuid];
    }
    if (turnOff && !active) {
        vf_apply_selection(VF_PRESET_NORMAL, 0);
        vf_diag_write(@"CALL ended: unknown-number voice switched off");
    }
    sInCall = active;
    sIncomingCall = incoming;
    vf_publish();
    vf_update_call_timers();
    [[VFInCallUI shared] callStateChanged];
}
@end

static VFCallWatcher *sCallWatcher;

static void vf_prefs_changed(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef info) {
    vf_publish();
    dispatch_async(dispatch_get_main_queue(), ^{ vf_update_call_timers(); });
    [[VFInCallUI shared] refreshFromPrefs];
}

// The in-call menu posts one Darwin notification per choice ("preset.N" or "pitch.N", pitch x100),
// so the sandboxed call screen only needs notify_post and no shared state.
static const int kSelectPitches[] = { 70, 80, 90, 110, 120, 130, 140, 150, 160, 170, 180, 190, 200 };

static void vf_select_changed(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef info) {
    NSString *name = (__bridge NSString *)n;
    if (![name hasPrefix:@VF_SELECT_PREFIX]) return;
    NSString *arg = [name substringFromIndex:strlen(VF_SELECT_PREFIX)];
    if ([arg hasPrefix:@"preset."]) {
        int preset = [arg substringFromIndex:7].intValue;
        if (preset < 0 || preset >= VF_PRESET_COUNT) return;
        CFPreferencesSetAppValue(CFSTR("preset"), (__bridge CFNumberRef)@(preset), VF_PREFS_DOMAIN);
    } else if ([arg hasPrefix:@"pitch."]) {
        int p = [arg substringFromIndex:6].intValue;
        if (p < 50 || p > 250) return;
        // formants follow the pitch at a cube-root rate (1.7 -> 1.19, 0.8 -> 0.93), which keeps it natural
        double pitch = p / 100.0, formant = round(pow(pitch, 0.33) * 100) / 100;
        CFPreferencesSetAppValue(CFSTR("preset"), (__bridge CFNumberRef)@(VF_PRESET_CUSTOM), VF_PREFS_DOMAIN);
        CFPreferencesSetAppValue(CFSTR("customPitch"), (__bridge CFNumberRef)@(pitch), VF_PREFS_DOMAIN);
        CFPreferencesSetAppValue(CFSTR("customFormant"), (__bridge CFNumberRef)@(formant), VF_PREFS_DOMAIN);
    } else {
        return;
    }
    CFPreferencesSetAppValue(CFSTR("enabled"), kCFBooleanTrue, VF_PREFS_DOMAIN);
    CFPreferencesAppSynchronize(VF_PREFS_DOMAIN);
    vf_publish();
}

static void vf_observe_select(NSString *suffix) {
    NSString *name = [@VF_SELECT_PREFIX stringByAppendingString:suffix];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, vf_select_changed,
                                    (__bridge CFStringRef)name, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
}

static void vf_springboard_init(void) {
    vf_diag_springboard_init();
    notify_register_check(VF_STATE_NAME, &sSBStateToken);
    notify_register_check(VF_TARGET_NAME, &sSBTargetToken);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, vf_prefs_changed,
                                    CFSTR(VF_PREFS_CHANGED), NULL, CFNotificationSuspensionBehaviorCoalesce);
    for (int i = 0; i < VF_PRESET_COUNT; i++) vf_observe_select([NSString stringWithFormat:@"preset.%d", i]);
    for (size_t i = 0; i < sizeof kSelectPitches / sizeof *kSelectPitches; i++)
        vf_observe_select([NSString stringWithFormat:@"pitch.%d", kSelectPitches[i]]);
    dispatch_async(dispatch_get_main_queue(), ^{
        sCallWatcher = [VFCallWatcher new];
        // TUCallCenter names the caller a moment after CallKit announces the call; the
        // overlay waits for that before it decides whether to show (see CallHider integration).
        for (NSString *name in @[ @"TUCallCenterCallStatusChangedNotification", @"TUCallCenterVideoCallStatusChangedNotification" ]) {
            [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
                                                        usingBlock:^(NSNotification *note) { [[VFInCallUI shared] callStateChanged]; }];
        }
    });
}

// =====================================================================================
// Audio server side
// =====================================================================================

#define VF_MAX_SLOTS 256
#define VF_STALE_TICKS 50000   // a unit unseen for this many hook calls may give up its slot
#define VF_CHUNK 4096

typedef struct {
    void *volatile unit;                 // claim key
    volatile int ready;                  // fields below are initialised
    int fn;
    UInt32 bus;
    AudioComponentDescription desc;
    AudioStreamBasicDescription fmt;
    int fmtValid;
    uint32_t fmtAge;
    uint32_t seenGen;                    // log / params generation last applied
    uint32_t reportedGen;                // diagnostics generation last reported
    uint32_t callsSinceReport;
    uint32_t lastSeen;                   // sTick when the unit was last handled
    uint32_t procCalls;                  // buffers processed since the last voicing report
    VFEngine *engine;
    float *scratch;
} VFSlot;

static VFSlot sSlots[VF_MAX_SLOTS];
static int sAudioStateToken = -1, sAudioTargetToken = -1;
static uint64_t sState, sTarget;
static volatile uint32_t sGen = 1;
static volatile uint32_t sTick;

static dispatch_queue_t sDiagQueue;
static int sDiagA[VF_DIAG_SLOTS], sDiagB[VF_DIAG_SLOTS];
static BOOL sIsMediaserverd;

// rare events only (new units, state changes); never called per buffer
static void vf_diag_send(uint64_t a, uint64_t b) {
    if (!sDiagQueue) return;
    if (sIsMediaserverd) b |= 1ULL << 55;
    dispatch_async(sDiagQueue, ^{
        static int next;
        int i = next++ % VF_DIAG_SLOTS;
        if (sDiagA[i] < 0 || sDiagB[i] < 0) return;
        notify_set_state(sDiagA[i], a);
        notify_set_state(sDiagB[i], b);
        char name[64];
        snprintf(name, sizeof name, VF_DIAG_PREFIX "%d", i);
        notify_post(name);
        usleep(15000);   // let SpringBoard read the slot before the ring wraps
    });
}

static uint64_t vf_diag_fmt(const AudioStreamBasicDescription *f) {
    uint64_t b = (uint64_t)(f->mChannelsPerFrame & 0xff) << 16;
    b |= (uint64_t)((uint32_t)f->mSampleRate & 0xfffff) << 24;
    if (f->mFormatFlags & kAudioFormatFlagIsFloat) b |= 1ULL << 44;
    if (f->mFormatFlags & kAudioFormatFlagIsNonInterleaved) b |= 1ULL << 45;
    b |= (uint64_t)(f->mBitsPerChannel & 0x3f) << 46;
    return b;
}

static uint64_t vf_diag_word(int kind, int fn, UInt32 field, const AudioStreamBasicDescription *f, UInt32 frames,
                             BOOL match, BOOL want) {
    uint64_t b = (uint64_t)kind | (uint64_t)(fn & 0xf) << 4 | (uint64_t)(field & 0xff) << 8 | vf_diag_fmt(f);
    if (sState & VF_ST_INCALL) b |= 1ULL << 52;
    if (match) b |= 1ULL << 53;
    if (want) b |= 1ULL << 54;
    b |= (uint64_t)(frames / 16 > 255 ? 255 : frames / 16) << 56;
    return b;
}

static void vf_refresh_state(void) {
    int changed = 0;
    if (sAudioStateToken >= 0 && notify_check(sAudioStateToken, &changed) == NOTIFY_STATUS_OK && changed) {
        uint64_t s = 0;
        notify_get_state(sAudioStateToken, &s);
        sState = s;
        __atomic_add_fetch(&sGen, 1, __ATOMIC_RELAXED);
    }
    changed = 0;
    if (sAudioTargetToken >= 0 && notify_check(sAudioTargetToken, &changed) == NOTIFY_STATUS_OK && changed) {
        uint64_t t = 0;
        notify_get_state(sAudioTargetToken, &t);
        sTarget = t;
        __atomic_add_fetch(&sGen, 1, __ATOMIC_RELAXED);
    }
}

static const char *vf_fn_name(int fn) {
    switch (fn) {
        case VF_FN_RENDER: return "render";
        case VF_FN_PROCESS: return "process";
        case VF_FN_PROCESS_MULTI: return "multi";
        default: return "any";
    }
}

static void vf_fourcc_str(OSType v, char out[5]) {
    for (int i = 0; i < 4; i++) {
        char c = (char)((v >> (24 - 8 * i)) & 0xff);
        out[i] = (c >= 32 && c < 127) ? c : '?';
    }
    out[4] = 0;
}

static void vf_slot_init(VFSlot *s, AudioUnit unit, int fn, UInt32 bus, uint32_t tick) {
    s->fn = fn;
    s->bus = bus;
    s->fmtValid = 0;
    s->fmtAge = 0;
    s->seenGen = 0;
    s->reportedGen = 0;
    s->callsSinceReport = 0;
    s->lastSeen = tick;
    memset(&s->desc, 0, sizeof s->desc);
    AudioComponent comp = AudioComponentInstanceGetComponent(unit);
    if (comp) AudioComponentGetDescription(comp, &s->desc);
    __atomic_store_n(&s->ready, 1, __ATOMIC_RELEASE);
}

static VFSlot *vf_slot(AudioUnit unit, int fn, UInt32 bus) {
    uint32_t tick = __atomic_add_fetch(&sTick, 1, __ATOMIC_RELAXED);
    for (int i = 0; i < VF_MAX_SLOTS; i++) {
        VFSlot *s = &sSlots[i];
        if (s->unit == unit && __atomic_load_n(&s->ready, __ATOMIC_ACQUIRE) && s->fn == fn && s->bus == bus) {
            s->lastSeen = tick;
            return s;
        }
    }
    for (int i = 0; i < VF_MAX_SLOTS; i++) {
        VFSlot *s = &sSlots[i];
        void *expected = NULL;
        if (!s->unit && __atomic_compare_exchange_n(&s->unit, &expected, (void *)unit, false,
                                                    __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
            vf_slot_init(s, unit, fn, bus, tick);
            return s;
        }
    }
    // Table full (e.g. the call route changed and the old units were never disposed):
    // take over the slot unseen for longest, if it has been idle a while and owns no engine.
    VFSlot *oldest = NULL;
    for (int i = 0; i < VF_MAX_SLOTS; i++) {
        VFSlot *s = &sSlots[i];
        if (s->engine || tick - s->lastSeen < VF_STALE_TICKS) continue;
        if (!oldest || (int32_t)(s->lastSeen - oldest->lastSeen) < 0) oldest = s;
    }
    if (!oldest) return NULL;
    void *expected = oldest->unit;
    __atomic_store_n(&oldest->ready, 0, __ATOMIC_RELEASE);
    if (!__atomic_compare_exchange_n(&oldest->unit, &expected, (void *)unit, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
        return NULL;
    vf_slot_init(oldest, unit, fn, bus, tick);
    return oldest;
}

static void vf_refresh_format(VFSlot *s, AudioUnit unit) {
    if (s->fmtValid && ++s->fmtAge < 1000) return;
    s->fmtAge = 0;
    AudioStreamBasicDescription f;
    UInt32 size = sizeof f;
    AudioUnitElement element = s->fn == VF_FN_RENDER ? s->bus : 0;
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, element, &f, &size) == noErr) {
        s->fmt = f;
        s->fmtValid = 1;
    }
}

// 'egt3' is a mono audio-effect unit in mediaserverd's uplink voice chain (iOS 15-18) that,
// on test devices, carries the mic going to the caller; changing it reaches the other side.
// This is the auto default; other stages can be chosen with the Target setting.
#define kVFSubtypeVoiceStage 'egt3'

static BOOL vf_target_matches(const VFSlot *s) {
    uint64_t t = sTarget;
    OSType subtype = VF_TG_SUBTYPE(t);
    if (!subtype) {
        // auto: the uplink voice stage in mediaserverd (what carries the mic on this device),
        // or the microphone side of a voice-processing I/O unit on setups that use one.
        // (Plain RemoteIO is deliberately excluded: the camera and recording apps use it too.)
        if (s->desc.componentSubType == kVFSubtypeVoiceStage && s->fn != VF_FN_RENDER) return YES;
        return s->fn == VF_FN_RENDER && s->bus == 1 && s->desc.componentType == kAudioUnitType_Output &&
               s->desc.componentSubType == kAudioUnitSubType_VoiceProcessingIO;
    }
    if (s->desc.componentSubType != subtype) return NO;
    if (VF_TG_FN(t) != VF_FN_ANY && VF_TG_FN(t) != s->fn) return NO;
    if (VF_TG_BUS(t) != 0xff && (UInt32)VF_TG_BUS(t) != s->bus) return NO;
    return YES;
}

static void vf_log_slot(const VFSlot *s, UInt32 frames, BOOL match) {
    char type[5], sub[5], manu[5], fmtid[5];
    vf_fourcc_str(s->desc.componentType, type);
    vf_fourcc_str(s->desc.componentSubType, sub);
    vf_fourcc_str(s->desc.componentManufacturer, manu);
    vf_fourcc_str(s->fmt.mFormatID, fmtid);
    VFLog("seen fn=%{public}s unit=%p comp=%{public}s/%{public}s/%{public}s bus=%u frames=%u "
          "fmt=%{public}s %.0fHz ch=%u bits=%u flags=0x%x inCall=%d target=%{public}s",
          vf_fn_name(s->fn), s->unit, type, sub, manu, (unsigned)s->bus, (unsigned)frames, fmtid,
          s->fmt.mSampleRate, (unsigned)s->fmt.mChannelsPerFrame, (unsigned)s->fmt.mBitsPerChannel,
          (unsigned)s->fmt.mFormatFlags, (sState & VF_ST_INCALL) ? 1 : 0, match ? "MATCH" : "-");
}

static BOOL vf_prepare_engine(VFSlot *s) {
    double rate = s->fmt.mSampleRate;
    if (s->engine && vf_sample_rate(s->engine) != rate) {
        vf_destroy(s->engine);
        s->engine = NULL;
    }
    if (!s->engine) {
        s->engine = vf_create(rate);
        if (!s->engine) return NO;
        s->seenGen = 0;
    }
    if (!s->scratch && !(s->scratch = malloc(VF_CHUNK * sizeof(float)))) return NO;
    return YES;
}

static void vf_process_abl(VFSlot *s, AudioBufferList *abl, UInt32 frames) {
    const AudioStreamBasicDescription *f = &s->fmt;
    if (!abl || abl->mNumberBuffers == 0 || f->mFormatID != kAudioFormatLinearPCM) return;
    BOOL isFloat = (f->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    BOOL nonInterleaved = (f->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 bits = f->mBitsPerChannel;
    if (!(isFloat ? bits == 32 : (bits == 16 || bits == 32))) return;
    UInt32 stride = nonInterleaved ? 1 : (f->mChannelsPerFrame ? f->mChannelsPerFrame : 1);
    UInt32 bps = bits / 8;
    AudioBuffer *b0 = &abl->mBuffers[0];
    if (!b0->mData) return;
    UInt32 avail = b0->mDataByteSize / (bps * stride);
    if (frames > avail) frames = avail;
    UInt32 fracBits = (f->mFormatFlags & kLinearPCMFormatFlagsSampleFractionMask) >> kLinearPCMFormatFlagsSampleFractionShift;
    float fullScale = isFloat ? 1.0f : (float)(fracBits ? (1u << fracBits) : (1u << (bits - 1)));

    for (UInt32 done = 0; done < frames;) {
        UInt32 n = frames - done < VF_CHUNK ? frames - done : VF_CHUNK;
        float *x = s->scratch;
        for (UInt32 i = 0; i < n; i++) {
            UInt32 idx = (done + i) * stride;
            x[i] = isFloat ? ((float *)b0->mData)[idx]
                 : bits == 16 ? ((SInt16 *)b0->mData)[idx] / fullScale
                 : ((SInt32 *)b0->mData)[idx] / fullScale;
        }
        vf_process(s->engine, x, (int)n);
        for (UInt32 bi = 0; bi < abl->mNumberBuffers; bi++) {
            AudioBuffer *b = &abl->mBuffers[bi];
            if (!b->mData || b->mDataByteSize / (bps * stride) < done + n) continue;
            for (UInt32 i = 0; i < n; i++) {
                for (UInt32 c = 0; c < stride; c++) {
                    UInt32 idx = (done + i) * stride + c;
                    if (isFloat) ((float *)b->mData)[idx] = x[i];
                    else if (bits == 16) ((SInt16 *)b->mData)[idx] = (SInt16)fmaxf(-32768.0f, fminf(32767.0f, x[i] * fullScale));
                    else ((SInt32 *)b->mData)[idx] = (SInt32)fmax(-2147483648.0, fmin(2147483647.0, (double)x[i] * fullScale));
                }
            }
            if (!nonInterleaved) break;
        }
        done += n;
    }
}

static void vf_handle(AudioUnit unit, int fn, UInt32 bus, UInt32 frames, AudioBufferList *abl) {
    if (!unit || !abl) return;
    vf_refresh_state();
    uint64_t st = sState;
    // The audio server also runs the camera, music, Siri and recording. Outside a call (unless
    // "Process outside calls" is on) do nothing at all, so those are never touched.
    if (!(st & (VF_ST_INCALL | VF_ST_ALWAYS))) return;
    BOOL debug = (st & VF_ST_DEBUG) != 0;
    BOOL wantProcess = (st & VF_ST_ENABLED) && VF_ST_PRESET(st) != VF_PRESET_NORMAL;
    if (!wantProcess && !debug) return;

    VFSlot *s = vf_slot(unit, fn, bus);
    if (!s) return;
    BOOL match = vf_target_matches(s);
    // Only the unit being changed is ever queried; querying others from their own render thread
    // can stall them. Discovery logging lifts this to report every unit.
    if (!match && !debug) return;
    vf_refresh_format(s, unit);
    if (!s->fmtValid) return;

    uint32_t gen = __atomic_load_n(&sGen, __ATOMIC_RELAXED);
    if (debug && (s->reportedGen != gen || ++s->callsSinceReport >= 4000)) {
        s->reportedGen = gen;
        s->callsSinceReport = 0;
        vf_diag_send(((uint64_t)s->desc.componentType << 32) | s->desc.componentSubType,
                     vf_diag_word(VF_DIAG_UNIT, fn, bus, &s->fmt, frames, match, wantProcess));
        vf_log_slot(s, frames, match);
    }
    if (!match || !wantProcess) {
        s->seenGen = gen;
        return;
    }
    if (!vf_prepare_engine(s)) return;
    if (s->seenGen != gen) {
        vf_set_params(s->engine, vf_preset_params((VFPreset)VF_ST_PRESET(st), VF_ST_PITCH(st), VF_ST_FORMANT(st)));
        s->seenGen = gen;
        vf_diag_send(((uint64_t)s->desc.componentType << 32) | s->desc.componentSubType,
                     vf_diag_word(VF_DIAG_PROCESSING, fn, (UInt32)VF_ST_PRESET(st), &s->fmt, frames, match, wantProcess));
    }
    vf_process_abl(s, abl, frames);
    // every ~10 s of processing, report how much of the speech the engine is tracking
    if (++s->procCalls >= 1000) {
        s->procCalls = 0;
        vf_diag_send(((uint64_t)s->desc.componentType << 32) | s->desc.componentSubType,
                     vf_diag_word(VF_DIAG_VOICED, fn, (UInt32)vf_voiced_percent(s->engine), &s->fmt, frames, match, wantProcess));
    }
}

static void vf_release_unit(AudioComponentInstance unit) {
    for (int i = 0; i < VF_MAX_SLOTS; i++) {
        VFSlot *s = &sSlots[i];
        if (s->unit != unit) continue;
        VFEngine *e = s->engine;
        float *scratch = s->scratch;
        s->engine = NULL;
        s->scratch = NULL;
        __atomic_store_n(&s->ready, 0, __ATOMIC_RELEASE);
        __atomic_store_n(&s->unit, NULL, __ATOMIC_RELEASE);
        vf_destroy(e);
        free(scratch);
    }
}

%group VFAudio

%hookf(OSStatus, AudioUnitRender, AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *ioData) {
    OSStatus r = %orig;
    if (r == noErr) vf_handle(unit, VF_FN_RENDER, bus, frames, ioData);
    return r;
}

%hookf(OSStatus, AudioUnitProcess, AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 frames, AudioBufferList *ioData) {
    OSStatus r = %orig;
    if (r == noErr) vf_handle(unit, VF_FN_PROCESS, 0, frames, ioData);
    return r;
}

%hookf(OSStatus, AudioUnitProcessMultiple, AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 frames, UInt32 numInputs, const AudioBufferList **inputs, UInt32 numOutputs, AudioBufferList **outputs) {
    OSStatus r = %orig;
    if (r == noErr && numOutputs > 0 && outputs) vf_handle(unit, VF_FN_PROCESS_MULTI, 0, frames, outputs[0]);
    return r;
}

%hookf(OSStatus, AudioComponentInstanceDispose, AudioComponentInstance unit) {
    vf_release_unit(unit);
    return %orig;
}

%end

static void vf_audio_init(void) {
    sIsMediaserverd = !strcmp(getprogname(), "mediaserverd");
    for (int i = 0; i < VF_DIAG_SLOTS; i++) {
        char name[64];
        sDiagA[i] = sDiagB[i] = -1;
        snprintf(name, sizeof name, VF_DIAG_PREFIX "%d.a", i);
        notify_register_check(name, &sDiagA[i]);
        snprintf(name, sizeof name, VF_DIAG_PREFIX "%d.b", i);
        notify_register_check(name, &sDiagB[i]);
    }
    sDiagQueue = dispatch_queue_create("com.voiceforge.diag", DISPATCH_QUEUE_SERIAL);

    uint32_t r = notify_register_check(VF_STATE_NAME, &sAudioStateToken);
    notify_register_check(VF_TARGET_NAME, &sAudioTargetToken);
    uint32_t g = notify_get_state(sAudioStateToken, &sState);
    notify_get_state(sAudioTargetToken, &sTarget);
    BOOL readable = r == NOTIFY_STATUS_OK && g == NOTIFY_STATUS_OK && sAudioStateToken >= 0;
    VFLog("loaded into %{public}s, state=0x%llx target=0x%llx readable=%d", getprogname(), sState, sTarget, readable);
    vf_diag_send(sState, VF_DIAG_LOAD | (readable ? 1ULL << 8 : 0));
}

// =====================================================================================
// In-call overlay (SpringBoard): floating button + voice menu, shown over any active
// call (cellular and VoIP such as WhatsApp or FaceTime).
// =====================================================================================

// A window and a root view that let touches fall through to whatever is underneath,
// except on our own button and menu, so the overlay never blocks the call or the app below.
@interface VFPassthroughView : UIView
@end
@implementation VFPassthroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return v == self ? nil : v;
}
@end

@interface VFOverlayWindow : UIWindow
@end
@implementation VFOverlayWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return v == self ? nil : v;
}
@end

static const int kMenuPresets[] = { VF_PRESET_NORMAL, VF_PRESET_FEMALE, VF_PRESET_FEMALE_YOUNG, VF_PRESET_FEMALE_MATURE,
                                    VF_PRESET_FEMALE_SENIOR, VF_PRESET_NARRATOR, VF_PRESET_DARK_LORD, VF_PRESET_TENOR,
                                    VF_PRESET_SMURF, VF_PRESET_CHIPMUNK, VF_PRESET_CUSTOM };
static NSString *const kMenuTitles[] = { @"Off", @"Female", @"Young F", @"Mature F",
                                         @"Senior F", @"Narrator", @"Dark Lord", @"Tenor",
                                         @"Smurf", @"Chipmunk", @"Custom" };
static const int kMenuCount = 11;
static const int kLowPitches[] = { 70, 80, 90 };
static const int kHighPitches[] = { 110, 120, 130, 140, 150, 160, 170, 180, 190, 200 };

// The overlay runs in SpringBoard, so it writes the chosen voice straight to preferences
// and republishes to the audio server (no cross-process notification needed).
static void vf_apply_selection(int preset, int pitchX100) {
    CFPreferencesSetAppValue(CFSTR("preset"), (__bridge CFNumberRef)@(preset), VF_PREFS_DOMAIN);
    CFPreferencesSetAppValue(CFSTR("enabled"), kCFBooleanTrue, VF_PREFS_DOMAIN);
    if (pitchX100 > 0) {
        double pitch = pitchX100 / 100.0, formant = round(pow(pitch, 0.33) * 100) / 100;
        CFPreferencesSetAppValue(CFSTR("customPitch"), (__bridge CFNumberRef)@(pitch), VF_PREFS_DOMAIN);
        CFPreferencesSetAppValue(CFSTR("customFormant"), (__bridge CFNumberRef)@(formant), VF_PREFS_DOMAIN);
    }
    CFPreferencesAppSynchronize(VF_PREFS_DOMAIN);
    vf_publish();
}

static NSString *vf_short_title(int preset) {
    for (int i = 0; i < kMenuCount; i++)
        if (kMenuPresets[i] == preset) return kMenuTitles[i];
    return @"Voice";
}

// --- CallHider integration ---------------------------------------------------
// Don't show the in-call overlay for callers CallHider is hiding. We ask
// TUCallCenter for the live calls and match each incoming one's handle/contact
// against CallHider's shared hidden list (com.cobradarsh.callhider).
//
// CallKit announces a new call a moment before SpringBoard's TUCallCenter can
// name the caller (every ring logs "caller not identifiable yet"). Asked at that
// instant, the answer is "can't tell", so the overlay is held back until
// TUCallCenter names the caller (its status notification asks again) or a short
// grace period runs out.
@interface VFTUHandle : NSObject
@property (nonatomic, readonly, copy) NSString *value;
@end
@interface VFTUCall : NSObject
@property (nonatomic, readonly, getter=isOutgoing) BOOL outgoing;
@property (nonatomic, readonly) int status;
@property (nonatomic, readonly) VFTUHandle *handle;
@property (nonatomic, readonly, copy) NSString *contactIdentifier;
@end
@interface VFTUCallCenter : NSObject
+ (instancetype)sharedInstance;
- (NSArray *)currentCalls;
@end

static NSString *vf_last10(NSString *raw) {
    if (![raw isKindOfClass:NSString.class] || raw.length == 0) return nil;
    NSMutableString *d = [NSMutableString string];
    for (NSUInteger i = 0; i < raw.length; i++) { unichar c = [raw characterAtIndex:i]; if (c >= '0' && c <= '9') [d appendFormat:@"%C", c]; }
    if (d.length == 0) return nil;
    return d.length > 10 ? [d substringFromIndex:d.length - 10] : d;
}

static int vf_classify_current_call(void) {
    Class ccCls = NSClassFromString(@"TUCallCenter");
    id center = [ccCls respondsToSelector:@selector(sharedInstance)] ? [ccCls sharedInstance] : nil;
    if (!center || ![center respondsToSelector:@selector(currentCalls)]) return -1;
    for (VFTUCall *call in [center currentCalls]) {
        @try {
            NSString *cid = [call respondsToSelector:@selector(contactIdentifier)] ? call.contactIdentifier : nil;
            if (cid.length) return 0;                                   // resolved to a Contacts entry
            NSString *num = [call respondsToSelector:@selector(handle)] ? call.handle.value : nil;
            if (num.length) return 1;                                   // a number, no contact behind it
        } @catch (__unused NSException *e) {}
    }
    return -1;
}

static BOOL vf_entry_matches(NSDictionary *entry, NSString *cid, NSString *num) {
    if (![entry isKindOfClass:NSDictionary.class]) return NO;
    id eid = entry[@"id"];
    if (cid.length && [eid isKindOfClass:NSString.class] && [eid isEqualToString:cid]) return YES;
    NSArray *numbers = entry[@"numbers"];
    if (!num.length || ![numbers isKindOfClass:NSArray.class]) return NO;
    for (NSString *n in numbers)
        if ([n isKindOfClass:NSString.class] && n.length && ([num hasSuffix:n] || [n hasSuffix:num])) return YES;
    return NO;
}

enum {
    VF_HIDDEN_UNKNOWN = -1,   // an incoming call exists, but TUCallCenter cannot name its caller yet
    VF_HIDDEN_NO = 0,         // there is a call the user can see (or CallHider is off / has no list)
    VF_HIDDEN_YES = 1,        // the only live calls are from callers CallHider hides
};

static int vf_calls_hidden_by_callhider(void) {
    CFStringRef dom = CFSTR("com.cobradarsh.callhider");
    CFPreferencesAppSynchronize(dom);
    id en = (__bridge_transfer id)CFPreferencesCopyValue(CFSTR("enabled"), dom, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (en != nil && ![en boolValue]) return VF_HIDDEN_NO;
    NSArray *hidden = (__bridge_transfer NSArray *)CFPreferencesCopyValue(CFSTR("hiddenContacts"), dom, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (![hidden isKindOfClass:NSArray.class] || hidden.count == 0) return VF_HIDDEN_NO;

    Class ccCls = NSClassFromString(@"TUCallCenter");
    id center = [ccCls respondsToSelector:@selector(sharedInstance)] ? [ccCls sharedInstance] : nil;
    if (!center || ![center respondsToSelector:@selector(currentCalls)]) return VF_HIDDEN_NO;
    BOOL sawHidden = NO;
    for (VFTUCall *call in [center currentCalls]) {
        @try {
            int st = [call respondsToSelector:@selector(status)] ? call.status : 0;
            if (st == 5 || st == 6) continue;                    // disconnecting / disconnected: not a live call
            if (call.isOutgoing) return VF_HIDDEN_NO;            // a call the user placed
            NSString *cid = call.contactIdentifier;
            NSString *num = vf_last10(call.handle.value);
            if (!cid.length && !num.length) continue;            // not named yet (or a withheld number)
            BOOL match = NO;
            for (NSDictionary *entry in hidden)
                if (vf_entry_matches(entry, cid, num)) { match = YES; break; }
            if (!match) return VF_HIDDEN_NO;                     // an incoming call from someone who is not hidden
            sawHidden = YES;
        } @catch (__unused NSException *e) {}
    }
    return sawHidden ? VF_HIDDEN_YES : VF_HIDDEN_UNKNOWN;
}

// How long an incoming call may stay unnamed before the overlay is shown anyway.
#define VF_NAME_GRACE_SECONDS 2.0

@implementation VFInCallUI {
    VFOverlayWindow *_window;
    UIView *_host;         // the overlay window's root view (full screen)
    UIButton *_button;
    UIControl *_backdrop;
    UIVisualEffectView *_panel;
    UILabel *_subtitle;
    NSMutableArray<UIButton *> *_presetButtons;
    NSMutableArray<UIButton *> *_pitchButtons;
    BOOL _customOpen;
    int _shownPreset;
    int _shownPitch;   // x100
    BOOL _enabled;
    CFAbsoluteTime _unnamedSince;   // when the current incoming call was first found unnamed (0 = not waiting)
    BOOL _recheckPending;
    int _overlayNote;               // last overlay decision written to the diagnostics file
}

+ (instancetype)shared {
    static VFInCallUI *ui;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ ui = [VFInCallUI new]; });
    return ui;
}

- (instancetype)init {
    if ((self = [super init])) {
        _presetButtons = [NSMutableArray array];
        _pitchButtons = [NSMutableArray array];
        [self readState];
    }
    return self;
}

- (void)readState {
    _shownPreset = (int)vf_pref_double(@"preset", 0);
    if (_shownPreset < 0 || _shownPreset >= VF_PRESET_COUNT) _shownPreset = 0;
    _shownPitch = (int)lround(fmin(fmax(vf_pref_double(@"customPitch", 1.3), 0.5), 2.5) * 100);
    _enabled = vf_pref_bool(@"enabled", YES);
}

// called by the call watcher whenever any call starts or ends, and whenever
// TUCallCenter learns more about a call
- (void)callStateChanged {
    dispatch_async(dispatch_get_main_queue(), ^{ [self decide]; });
}

// one diagnostics line per change of decision
- (void)note:(int)decision text:(NSString *)text {
    if (decision == _overlayNote) return;
    _overlayNote = decision;
    if (text) vf_diag_write(text);
}

// main queue
- (void)decide {
    if (!sInCall || !vf_pref_bool(@"inCallButton", YES)) {
        _unnamedSince = 0;
        [self note:0 text:nil];
        [self hide];
        return;
    }
    // only an incoming call can be one CallHider hides
    int hidden = sIncomingCall ? vf_calls_hidden_by_callhider() : VF_HIDDEN_NO;
    if (hidden == VF_HIDDEN_UNKNOWN) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (_unnamedSince == 0) _unnamedSince = now;
        if (now - _unnamedSince < VF_NAME_GRACE_SECONDS) {
            // Leave the screen as it is and ask again shortly; TUCallCenter's own
            // notification usually gets here first.
            [self note:1 text:@"OVERLAY held back: waiting for the caller's identity"];
            if (!_recheckPending) {
                _recheckPending = YES;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    self->_recheckPending = NO;
                    [self decide];
                });
            }
            return;
        }
        hidden = VF_HIDDEN_NO;   // never named (e.g. a withheld number): treat it like any other call
    }
    _unnamedSince = 0;
    if (hidden == VF_HIDDEN_YES) {
        [self note:2 text:@"OVERLAY not shown: the caller is hidden by CallHider"];
        [self hide];
    } else {
        [self note:3 text:@"OVERLAY shown"];
        [self show];
    }
}

- (void)refreshFromPrefs {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_window && !self->_window.hidden) {
            [self readState];
            [self refresh];
        }
    });
}

- (void)ensureWindow {
    if (_window) return;
    VFOverlayWindow *w = nil;
    if (@available(iOS 13.0, *)) {
        UIWindowScene *best = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            if (scene.activationState == UISceneActivationStateForegroundActive) { best = (UIWindowScene *)scene; break; }
            if (!best) best = (UIWindowScene *)scene;
        }
        if (best) w = [[VFOverlayWindow alloc] initWithWindowScene:best];
    }
    if (!w) w = [[VFOverlayWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    w.windowLevel = UIWindowLevelAlert + 1000;
    w.backgroundColor = UIColor.clearColor;
    w.hidden = YES;
    UIViewController *vc = [UIViewController new];
    VFPassthroughView *root = [[VFPassthroughView alloc] initWithFrame:w.bounds];
    root.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    root.backgroundColor = UIColor.clearColor;
    vc.view = root;
    w.rootViewController = vc;
    _window = w;
    _host = root;
    if (!_button) _button = [self makeButton];
    [_host addSubview:_button];
    [self updateButton];
    [self positionButton];
    VFLog("overlay window created (scene=%d)", _window.windowScene != nil);
}

- (void)positionButton {
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:@"VoiceForgeButtonCenter.v2"];
    CGPoint c = saved ? CGPointFromString(saved)
                      : CGPointMake(_host.bounds.size.width - 16 - _button.bounds.size.width / 2,
                                    _host.safeAreaInsets.top + 205);
    _button.center = [self clamp:c];
}

- (void)show {
    [self ensureWindow];
    [self readState];
    _window.hidden = NO;
    [_host bringSubviewToFront:_button];
    [self updateButton];
    [self positionButton];
    [self refresh];
}

- (void)hide {
    [self closeMenu];
    if (_window) _window.hidden = YES;
}

// ------------------------------------------------------------------ button

- (UIButton *)makeButton {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.layer.cornerRadius = 20;
    b.layer.borderWidth = 1;
    b.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.25].CGColor;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightBold];
    [b setImage:[UIImage systemImageNamed:@"waveform" withConfiguration:cfg] forState:UIControlStateNormal];
    b.tintColor = UIColor.whiteColor;
    b.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    b.contentEdgeInsets = UIEdgeInsetsMake(0, 14, 0, 20);
    b.titleEdgeInsets = UIEdgeInsetsMake(0, 6, 0, -6);
    [b addTarget:self action:@selector(toggleMenu) forControlEvents:UIControlEventTouchUpInside];
    [b addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)]];
    b.accessibilityLabel = @"VoiceForge voice changer";
    return b;
}

// title shows the current voice; purple while a voice is active
- (void)updateButton {
    if (!_button) return;
    BOOL active = _enabled && _shownPreset != VF_PRESET_NORMAL;
    NSString *title = !active ? @"Voice"
                    : _shownPreset == VF_PRESET_CUSTOM ? [NSString stringWithFormat:@"Custom %.1f", _shownPitch / 100.0]
                    : vf_short_title(_shownPreset);
    [_button setTitle:title forState:UIControlStateNormal];
    _button.backgroundColor = active ? [UIColor colorWithRed:0.45 green:0.32 blue:0.98 alpha:0.95]
                                     : [UIColor colorWithWhite:0.18 alpha:0.9];
    CGPoint c = _button.center;
    CGSize size = [_button sizeThatFits:CGSizeMake(400, 40)];
    _button.bounds = CGRectMake(0, 0, ceil(size.width) + 6, 40);
    _button.center = c;
}

- (CGPoint)clamp:(CGPoint)p {
    UIView *host = _host;
    UIEdgeInsets s = host.safeAreaInsets;
    CGFloat rx = _button.bounds.size.width / 2 + 8, ry = _button.bounds.size.height / 2 + 8;
    p.x = fmax(rx, fmin(host.bounds.size.width - rx, p.x));
    p.y = fmax(s.top + ry, fmin(host.bounds.size.height - s.bottom - ry, p.y));
    return p;
}

- (void)drag:(UIPanGestureRecognizer *)g {
    UIView *host = _host;
    if (!host) return;
    CGPoint t = [g translationInView:host];
    _button.center = CGPointMake(_button.center.x + t.x, _button.center.y + t.y);
    [g setTranslation:CGPointZero inView:host];
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        _button.center = [self clamp:_button.center];
        [NSUserDefaults.standardUserDefaults setObject:NSStringFromCGPoint(_button.center) forKey:@"VoiceForgeButtonCenter.v2"];
    }
}

// ------------------------------------------------------------------ menu

- (void)toggleMenu {
    if (_panel) [self closeMenu];
    else [self openMenu];
}

- (void)openMenu {
    UIView *host = _host;
    if (!host) return;
    [self readState];
    _customOpen = _shownPreset == VF_PRESET_CUSTOM;

    _backdrop = [[UIControl alloc] initWithFrame:host.bounds];
    _backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _backdrop.backgroundColor = [UIColor colorWithWhite:0 alpha:0.25];
    [_backdrop addTarget:self action:@selector(closeMenu) forControlEvents:UIControlEventTouchUpInside];
    [host addSubview:_backdrop];

    _panel = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    _panel.layer.cornerRadius = 24;
    _panel.clipsToBounds = YES;
    [host addSubview:_panel];
    [self buildPanel];

    _backdrop.alpha = 0;
    _panel.alpha = 0;
    _panel.transform = CGAffineTransformMakeScale(0.92, 0.92);
    [UIView animateWithDuration:0.22 animations:^{
        self->_backdrop.alpha = 1;
        self->_panel.alpha = 1;
        self->_panel.transform = CGAffineTransformIdentity;
    }];
}

- (void)closeMenu {
    UIView *panel = _panel, *backdrop = _backdrop;
    _panel = nil;
    _backdrop = nil;
    _subtitle = nil;
    [_presetButtons removeAllObjects];
    [_pitchButtons removeAllObjects];
    if (!panel) return;
    [UIView animateWithDuration:0.18 animations:^{
        panel.alpha = 0;
        backdrop.alpha = 0;
    } completion:^(BOOL finished) {
        [panel removeFromSuperview];
        [backdrop removeFromSuperview];
    }];
}

- (UILabel *)labelWithFrame:(CGRect)frame text:(NSString *)text size:(CGFloat)size alpha:(CGFloat)alpha {
    UILabel *l = [[UILabel alloc] initWithFrame:frame];
    l.text = text;
    l.font = [UIFont systemFontOfSize:size weight:UIFontWeightSemibold];
    l.textColor = [UIColor colorWithWhite:1 alpha:alpha];
    return l;
}

- (UIButton *)chipWithFrame:(CGRect)frame title:(NSString *)title tag:(NSInteger)tag action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = frame;
    b.tag = tag;
    b.layer.cornerRadius = frame.size.height / 2;
    b.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    b.titleLabel.minimumScaleFactor = 0.7;
    [b setTitle:title forState:UIControlStateNormal];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)layoutPitchRow:(const int *)values count:(int)n y:(CGFloat)y width:(CGFloat)W diameter:(CGFloat)d gap:(CGFloat)gap in:(UIView *)c {
    CGFloat rowW = n * d + (n - 1) * gap, x = (W - rowW) / 2;
    for (int i = 0; i < n; i++) {
        NSString *t = [NSString stringWithFormat:@"%.1f", values[i] / 100.0];
        UIButton *b = [self chipWithFrame:CGRectMake(x + i * (d + gap), y, d, d) title:t tag:values[i] action:@selector(pitchTapped:)];
        [c addSubview:b];
        [_pitchButtons addObject:b];
    }
}

- (void)buildPanel {
    UIView *host = _host;
    UIView *c = _panel.contentView;
    for (UIView *v in [c.subviews copy]) [v removeFromSuperview];
    [_presetButtons removeAllObjects];
    [_pitchButtons removeAllObjects];

    CGFloat W = fmin(host.bounds.size.width - 32, 420), pad = 16, gap = 8, y = 16;
    [c addSubview:[self labelWithFrame:CGRectMake(pad, y, W - 2 * pad, 18) text:@"Voice changer" size:14 alpha:0.6]];
    y += 20;
    _subtitle = [self labelWithFrame:CGRectMake(pad, y, W - 2 * pad, 22) text:@"" size:17 alpha:0.95];
    [c addSubview:_subtitle];
    y += 22 + 14;

    CGFloat cw = (W - 2 * pad - 3 * gap) / 4, ch = 42;
    for (int i = 0; i < kMenuCount; i++) {
        CGRect f = CGRectMake(pad + (i % 4) * (cw + gap), y + (i / 4) * (ch + gap), cw, ch);
        UIButton *b = [self chipWithFrame:f title:kMenuTitles[i] tag:kMenuPresets[i] action:@selector(presetTapped:)];
        [c addSubview:b];
        [_presetButtons addObject:b];
    }
    int rows = (kMenuCount + 3) / 4;
    y += rows * ch + (rows - 1) * gap;

    if (_customOpen) {
        y += 18;
        [c addSubview:[self labelWithFrame:CGRectMake(pad, y, W - 2 * pad, 16) text:@"Custom pitch" size:13 alpha:0.6]];
        y += 24;
        CGFloat d = fmin(52, (W - 2 * pad - 4 * gap) / 5);
        [self layoutPitchRow:kLowPitches count:3 y:y width:W diameter:d gap:gap in:c];
        y += d + 14;
        UIView *line = [[UIView alloc] initWithFrame:CGRectMake(pad + 12, y, W - 2 * pad - 24, 1)];
        line.backgroundColor = [UIColor colorWithWhite:1 alpha:0.5];
        [c addSubview:line];
        y += 15;
        [self layoutPitchRow:kHighPitches count:5 y:y width:W diameter:d gap:gap in:c];
        y += d + gap;
        [self layoutPitchRow:kHighPitches + 5 count:5 y:y width:W diameter:d gap:gap in:c];
        y += d;
    }
    y += pad + 4;

    CGFloat top = fmax(host.safeAreaInsets.top + 60, (host.bounds.size.height - y) / 2 - 40);
    _panel.frame = CGRectMake((host.bounds.size.width - W) / 2, top, W, y);
    [self refresh];
}

- (void)styleChip:(UIButton *)b selected:(BOOL)selected {
    b.backgroundColor = selected ? [UIColor colorWithWhite:1 alpha:0.92] : [UIColor colorWithWhite:1 alpha:0.12];
    [b setTitleColor:selected ? UIColor.blackColor : UIColor.whiteColor forState:UIControlStateNormal];
}

- (void)refresh {
    [self updateButton];
    for (UIButton *b in _presetButtons) [self styleChip:b selected:b.tag == _shownPreset];
    for (UIButton *b in _pitchButtons)
        [self styleChip:b selected:_shownPreset == VF_PRESET_CUSTOM && labs((long)b.tag - _shownPitch) <= 1];
    NSString *name = [NSString stringWithUTF8String:vf_preset_name((VFPreset)_shownPreset)];
    if (!_enabled) name = @"Off (disabled in Settings)";
    else if (_shownPreset == VF_PRESET_CUSTOM) name = [NSString stringWithFormat:@"Custom · pitch %.2f", _shownPitch / 100.0];
    _subtitle.text = name;
}

- (void)presetTapped:(UIButton *)b {
    int preset = (int)b.tag;
    _enabled = YES;
    _shownPreset = preset;
    if (preset == VF_PRESET_CUSTOM) {
        if (_shownPitch < 50) _shownPitch = 130;
        vf_apply_selection(preset, _shownPitch);
        _customOpen = YES;
        [self buildPanel];
        return;
    }
    vf_apply_selection(preset, 0);
    if (_customOpen) {
        _customOpen = NO;
        [self buildPanel];
    } else {
        [self refresh];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self closeMenu];
    });
}

- (void)pitchTapped:(UIButton *)b {
    _enabled = YES;
    _shownPreset = VF_PRESET_CUSTOM;
    _shownPitch = (int)b.tag;
    vf_apply_selection(VF_PRESET_CUSTOM, _shownPitch);
    [self refresh];
}

@end

%ctor {
    const char *name = getprogname();
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier;
    if (!strcmp(name, "audiomxd") || !strcmp(name, "mediaserverd")) {
        vf_audio_init();
        %init(VFAudio);
    } else if ([bundleID isEqualToString:@"com.apple.springboard"]) {
        vf_springboard_init();
    }
}
