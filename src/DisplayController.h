/*
 * SPDX-FileCopyrightText: Copyright 2026 Todd Schulman
 *
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class DisplayController;

FOUNDATION_EXPORT NSString *const BDAllowedExternalsKey;

BOOL displayIsHardwareBacked(CGDirectDisplayID displayID);
NSString *BDDisplayKey(CGDirectDisplayID displayID);
BOOL BDDisplayIsAllowed(CGDirectDisplayID displayID,
                        NSArray<NSString *> *_Nullable allowed);
NSString *_Nullable BDCanonicalDisplayKey(NSString *key);
NSArray<NSString *> *_Nullable BDAllowedExternalsFromDefaults(
    NSUserDefaults *defaults, NSUInteger *_Nullable ignoredCount);

@protocol DisplayControllerDelegate <NSObject>
- (void)displayController:(DisplayController *)controller
     blackoutStateChanged:(BOOL)isBlackedOut;
@end

@interface DisplayController : NSObject

@property(nonatomic, weak, nullable) id<DisplayControllerDelegate> delegate;
@property(nonatomic, readonly) BOOL isBlackedOut;
@property(nonatomic, assign) BOOL autoBlackoutOnExternalConnect;
@property(nonatomic, copy, nullable) NSArray<NSString *> *allowedExternals;

/// Verbosity level for logging. 1 = semantic (default), 2 = verbose (adds
/// [verbose=2]-tagged lines with raw flags and connectivity details).
/// Reload at runtime via SIGHUP without restarting the daemon:
///
///   defaults write blackoutd verbosityLevel -int 2
///   killall -HUP blackoutd
///
/// Reset to default:
///
///   defaults delete blackoutd verbosityLevel
///   killall -HUP blackoutd
@property(nonatomic, assign) NSInteger verbosityLevel;

/// Post-wake automatic recovery for the cursor-on-black failure
/// (technical-debt.md P20/P29). At wake-settle time, when the WindowServer
/// hotplug-coalescing marker is present in this wake's unified-log window,
/// the daemon runs the configured recovery. Values: "none" (disabled) or
/// "displaysleep" (display-sleep cycle; the default). Unknown values fall
/// back to "none". Set via `blackoutd recovery <none|displaysleep>` or
/// reload via SIGHUP like verbosityLevel.
@property(nonatomic, copy) NSString *recoveryStrategy;

/// Set to YES during system sleep. Display change events are still logged
/// but state changes are not acted on until wake.
@property(nonatomic, assign) BOOL systemSleeping;

- (BOOL)enableBlackout;
- (BOOL)disableBlackout;
- (void)applyAutoBlackoutPolicy;
- (void)reevaluateAllowedExternals;
- (BOOL)hasActiveExternalDisplay;
- (BOOL)builtInIsOnline;

/// Adopt blacked-out state without issuing a CGS call — for use when the
/// built-in is already offline at startup.
- (void)adoptBlackedOutState;

/// Clear in-process display state without touching hardware. Call before
/// re-applying state after a sleep/wake cycle to treat ivar state as stale.
/// Returns YES if a hardware external display disconnect was observed during
/// sleep — the caller should restore the built-in in that case.
- (BOOL)invalidateDisplayState;

/// Arm the post-wake display-settle timer. Call on every system wake when the
/// external was NOT disconnected during sleep.
///
/// The timer resets on each CGDisplay reconfiguration callback and fires when
/// the display pipeline has been quiet for 2 seconds. On fire:
///   - Issues a no-op CGConfig recommit (P2: USB-C Alt Mode wake recovery).
///   - Re-applies auto-blackout if external is present and not blacked out
///     (P0: wake auto-blackout).
- (void)handleSystemWake;

// Called by the CGDisplay reconfiguration callback — not for external use.
- (void)handleReconfiguration:(CGDirectDisplayID)displayID
                        flags:(CGDisplayChangeSummaryFlags)flags;

@end

NS_ASSUME_NONNULL_END
