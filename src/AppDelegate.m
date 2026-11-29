/*
 * SPDX-FileCopyrightText: Copyright 2026 Todd Schulman
 *
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#import "AppDelegate.h"
#import <notify.h>
#import <servers/bootstrap.h>

static NSString *const kBundleID = @BD_BUNDLE_ID;
static NSString *const kSuiteName = @"blackoutd";
static NSString *const kAutoBlackoutKey = @"autoBlackoutOnExternalConnect";
static NSString *const kBlackoutActiveKey = @"blackoutActive";
static NSString *const kAgentLabel = @BD_BUNDLE_ID;

// Localization helper.  Searches for a blackoutd.bundle resource bundle
// at the installed location first, then next to the running binary
// (development), and falls back to mainBundle (returns the English key).
static NSBundle *BDResourceBundle(void) {
  static NSBundle *bundle;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    bundle = [NSBundle bundleWithPath:@BD_RESOURCES_BUNDLE];
    if (!bundle) {
      NSString *execDir = [NSProcessInfo.processInfo.arguments
                               .firstObject stringByDeletingLastPathComponent];
      bundle = [NSBundle bundleWithPath:[execDir stringByAppendingPathComponent:
                                                     @"blackoutd.bundle"]];
    }
    if (!bundle)
      bundle = [NSBundle mainBundle];
  });
  return bundle;
}

#define BDLocalizedString(key)                                                 \
  NSLocalizedStringFromTableInBundle((key), nil, BDResourceBundle(), @"")

@implementation AppDelegate {
  DisplayController *_displayController;
  NSStatusItem *_statusItem;
  NSMenuItem *_toggleItem;
  NSMenuItem *_autoItem;
  NSUserDefaults *_defaults;
  dispatch_source_t _sigusr1Source;
  dispatch_source_t _sigusr2Source;
  dispatch_source_t _sighupSource;
  dispatch_source_t _sigtermSource;
  dispatch_source_t _sigintSource;
  // Receive right for the named Mach service, obtained from launchd via
  // bootstrap_check_in(). Held for the lifetime of the daemon as the
  // foundation for v1.0 Mach IPC. The v0.2 CLI does NOT use this port for
  // presence detection — see ADR 0002 (sysctl-based daemon presence).
  mach_port_t _machServicePort;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
  [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];

  // Check in with launchd to claim the receive right for the named Mach
  // service. Held for the lifetime of the daemon as the foundation for
  // v1.0 Mach IPC. The v0.2 CLI uses sysctl-based process enumeration,
  // not bootstrap_look_up(), to detect whether the daemon is running
  // (see ADR 0002).
  _machServicePort = MACH_PORT_NULL;
  kern_return_t kr = bootstrap_check_in(bootstrap_port, kBundleID.UTF8String,
                                        &_machServicePort);
  if (kr != KERN_SUCCESS) {
    NSLog(@"[startup] — bootstrap_check_in: %d (not running under launchd?)",
          kr);
    _machServicePort = MACH_PORT_NULL;
  }

  _defaults = [[NSUserDefaults alloc] initWithSuiteName:kSuiteName];

  _displayController = [[DisplayController alloc] init];
  _displayController.delegate = self;

  [self reloadPreferences];
  NSLog(@"[startup] — verbosityLevel=%ld recoveryStrategy=%@",
        (long)_displayController.verbosityLevel,
        _displayController.recoveryStrategy);
  [self setupMenuBar];
  [self setupSignalHandlers];
  [self setupSleepWakeObservers];
  [self waitForWindowServerThenRestoreState];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
  NSLog(@"[quit] — stopping");
  [_displayController disableBlackout];
  if (_machServicePort != MACH_PORT_NULL) {
    // mach_port_destroy() is deprecated as inherently unsafe. For a privately
    // held receive right, mach_port_mod_refs(..., RECEIVE, -1) is the
    // documented modern equivalent.
    mach_port_mod_refs(mach_task_self(), _machServicePort,
                       MACH_PORT_RIGHT_RECEIVE, -1);
    _machServicePort = MACH_PORT_NULL;
  }
}

// MARK: - WindowServer Readiness

- (void)waitForWindowServerThenRestoreState {
  // CGMainDisplayID returns non-zero only when the WindowServer connection
  // is already established. If so, restore state immediately rather than
  // waiting for a notification that may already have fired.
  if (CGMainDisplayID() != 0) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self restorePersistedState];
    });
    return;
  }
  int __block token = 0;
  notify_register_dispatch("com.apple.windowserver.active", &token,
                           dispatch_get_main_queue(), ^(int t) {
                             notify_cancel(t);
                             [self restorePersistedState];
                           });
}

// MARK: - State Restoration

- (void)restorePersistedState {
  if (![_displayController builtInIsOnline]) {
    if (_displayController.allowedExternals &&
        ![_displayController hasActiveExternalDisplay]) {
      NSLog(@"blackoutd: built-in offline at startup with no allowed "
            @"external — not adopting blackout");
      return;
    }
    NSLog(@"blackoutd: built-in already offline at startup — adopting state");
    [_displayController adoptBlackedOutState];
    [self updateMenuBarIcon];
    return;
  }

  // Attempt blackout if persisted intent or auto-blackout is enabled.
  // enableBlackout checks for an active external display internally.
  if ([_defaults boolForKey:kBlackoutActiveKey] ||
      _displayController.autoBlackoutOnExternalConnect) {
    [_displayController enableBlackout];
  }
}

// MARK: - Preferences

- (void)reloadPreferences {
  [_defaults synchronize];
  BOOL autoOn = [_defaults objectForKey:kAutoBlackoutKey] != nil
                    ? [_defaults boolForKey:kAutoBlackoutKey]
                    : YES;
  _displayController.autoBlackoutOnExternalConnect = autoOn;
  _displayController.allowedExternals =
      BDAllowedExternalsFromDefaults(_defaults, NULL);
  if (_autoItem) {
    _autoItem.state = autoOn ? NSControlStateValueOn : NSControlStateValueOff;
  }
  NSInteger verbosity = [_defaults objectForKey:@"verbosityLevel"] != nil
                            ? [_defaults integerForKey:@"verbosityLevel"]
                            : 1;
  _displayController.verbosityLevel = verbosity;
  NSString *recovery =
      [_defaults stringForKey:@"recoveryStrategy"] ?: @"displaysleep";
  _displayController.recoveryStrategy = recovery;
}

- (void)handlePreferencesSignal {
  BOOL autoBefore = _displayController.autoBlackoutOnExternalConnect;
  NSArray<NSString *> *allowedBefore = _displayController.allowedExternals;
  [self reloadPreferences];
  NSArray<NSString *> *allowed = _displayController.allowedExternals;
  BOOL allowedChanged =
      allowed != allowedBefore && ![allowed isEqualToArray:allowedBefore];
  if (_displayController.autoBlackoutOnExternalConnect != autoBefore)
    [_displayController applyAutoBlackoutPolicy];
  else if (allowedChanged)
    [_displayController reevaluateAllowedExternals];
}

// MARK: - Quitting

- (void)bootoutAndQuit {
  NSString *domain =
      [NSString stringWithFormat:@"gui/%d/%@", getuid(), kAgentLabel];
  NSTask *task = [[NSTask alloc] init];
  task.executableURL = [NSURL fileURLWithPath:@"/bin/launchctl"];
  task.arguments = @[ @"bootout", domain ];
  [task launch];
}

// MARK: - Menu Bar

- (void)setupMenuBar {
  _statusItem = [NSStatusBar.systemStatusBar
      statusItemWithLength:NSVariableStatusItemLength];
  [self updateMenuBarIcon];

  NSMenu *menu = [[NSMenu alloc] init];

  _toggleItem = [[NSMenuItem alloc] initWithTitle:[self toggleItemTitle]
                                           action:@selector(toggleBlackout:)
                                    keyEquivalent:@""];
  _toggleItem.target = self;
  [menu addItem:_toggleItem];

  [menu addItem:NSMenuItem.separatorItem];

  _autoItem = [[NSMenuItem alloc]
      initWithTitle:BDLocalizedString(@"Auto-blackout on External Connect")
             action:@selector(toggleAutoBlackout:)
      keyEquivalent:@""];
  _autoItem.target = self;
  _autoItem.state = _displayController.autoBlackoutOnExternalConnect
                        ? NSControlStateValueOn
                        : NSControlStateValueOff;
  [menu addItem:_autoItem];

  [menu addItem:NSMenuItem.separatorItem];

  NSMenuItem *quitItem =
      [[NSMenuItem alloc] initWithTitle:BDLocalizedString(@"Quit blackoutd")
                                 action:@selector(bootoutAndQuit)
                          keyEquivalent:@"q"];
  quitItem.target = self;
  [menu addItem:quitItem];

  _statusItem.menu = menu;
}

- (NSString *)toggleItemTitle {
  return _displayController.isBlackedOut
             ? BDLocalizedString(@"Restore Built-in Display")
             : BDLocalizedString(@"Black Out Built-in Display");
}

- (void)updateMenuBarIcon {
  NSString *symbol =
      _displayController.isBlackedOut ? @"macbook.slash" : @"macbook";
  NSImage *image = [NSImage imageWithSystemSymbolName:symbol
                             accessibilityDescription:nil];
  image.template = YES;
  _statusItem.button.image = image;
  _toggleItem.title = [self toggleItemTitle];
}

- (void)toggleBlackout:(id)sender {
  if (_displayController.isBlackedOut)
    [_displayController disableBlackout];
  else
    [_displayController enableBlackout];
}

- (void)toggleAutoBlackout:(id)sender {
  BOOL newValue = !_displayController.autoBlackoutOnExternalConnect;
  _displayController.autoBlackoutOnExternalConnect = newValue;
  [_defaults setBool:newValue forKey:kAutoBlackoutKey];
  _autoItem.state = newValue ? NSControlStateValueOn : NSControlStateValueOff;
  [_displayController applyAutoBlackoutPolicy];
}

// MARK: - DisplayControllerDelegate

- (void)displayController:(DisplayController *)controller
     blackoutStateChanged:(BOOL)isBlackedOut {
  [_defaults setBool:isBlackedOut forKey:kBlackoutActiveKey];
  dispatch_async(dispatch_get_main_queue(), ^{
    [self updateMenuBarIcon];
  });
}

// MARK: - Sleep / Wake

- (void)setupSleepWakeObservers {
  NSNotificationCenter *nc = NSWorkspace.sharedWorkspace.notificationCenter;
  [nc addObserver:self
         selector:@selector(systemWillSleep:)
             name:NSWorkspaceWillSleepNotification
           object:nil];
  [nc addObserver:self
         selector:@selector(systemDidWake:)
             name:NSWorkspaceDidWakeNotification
           object:nil];
}

- (void)systemWillSleep:(NSNotification *)note {
  NSLog(@"[sleep] — ignoring display changes");
  _displayController.systemSleeping = YES;
}

- (void)systemDidWake:(NSNotification *)note {
  // Clear stale in-process state. If a hardware external disconnect was
  // observed during sleep, restore the built-in now — the display system
  // is still settling at wake time so a live hardware query is unreliable.
  NSLog(@"[wake] — resuming display change monitoring");
  _displayController.systemSleeping = NO;
  BOOL externalUnplugged = [_displayController invalidateDisplayState];
  if (externalUnplugged) {
    // Immediate safety restore so the user has a usable built-in now. Do NOT
    // return: the wake-settle flow below must still run on this path so the
    // post-settle recommit and the auto-blackout re-check happen. Without it,
    // a successful restore here leaves the external un-recommitted and the
    // built-in un-blacked-out with the external present (see P28).
    NSLog(@"[wake] — external disconnected during sleep — disabling blackout");
    [_defaults setBool:NO forKey:kBlackoutActiveKey];
    [_displayController disableBlackout];
  }

  // Arm the post-wake settle timer (always, both paths). The timer resets on
  // each display callback and fires when the pipeline has been quiet for 2
  // seconds. On fire it issues a no-op CGConfig recommit (P2 / ADR 0003) and
  // re-checks the safety invariant / re-applies auto-blackout (P0).
  [_displayController handleSystemWake];
}

// MARK: - Signal Handling

- (void)setupSignalHandlers {
  signal(SIGUSR1, SIG_IGN);
  signal(SIGUSR2, SIG_IGN);
  signal(SIGHUP, SIG_IGN);
  signal(SIGTERM, SIG_IGN);
  signal(SIGINT, SIG_IGN);
  signal(SIGPIPE, SIG_IGN);

  _sigusr1Source =
      [self dispatchSourceForSignal:SIGUSR1
                            handler:^{
                              [self->_displayController enableBlackout];
                            }];
  _sigusr2Source =
      [self dispatchSourceForSignal:SIGUSR2
                            handler:^{
                              [self->_displayController disableBlackout];
                            }];
  _sighupSource = [self dispatchSourceForSignal:SIGHUP
                                        handler:^{
                                          [self handlePreferencesSignal];
                                        }];
  _sigtermSource = [self dispatchSourceForSignal:SIGTERM
                                         handler:^{
                                           [NSApp terminate:nil];
                                         }];
  _sigintSource = [self dispatchSourceForSignal:SIGINT
                                        handler:^{
                                          [NSApp terminate:nil];
                                        }];
}

- (dispatch_source_t)dispatchSourceForSignal:(int)sig
                                     handler:(dispatch_block_t)handler {
  dispatch_source_t source = dispatch_source_create(
      DISPATCH_SOURCE_TYPE_SIGNAL, sig, 0, dispatch_get_main_queue());
  dispatch_source_set_event_handler(source, handler);
  dispatch_resume(source);
  return source;
}

@end
