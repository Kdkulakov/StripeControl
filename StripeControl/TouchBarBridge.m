#import "TouchBarBridge.h"
#import <dlfcn.h>

// These selectors are supplied by AppKit on supported macOS versions.
@interface NSTouchBarItem (StripeControlSystemTray)
+ (void)addSystemTrayItem:(NSTouchBarItem *)item;
+ (void)removeSystemTrayItem:(NSTouchBarItem *)item;
@end

@interface NSTouchBar (StripeControlSystemModal)
+ (void)presentSystemModalTouchBar:(NSTouchBar *)bar
                        placement:(long long)placement
         systemTrayItemIdentifier:(NSTouchBarItemIdentifier)identifier;
+ (void)minimizeSystemModalTouchBar:(NSTouchBar *)bar;
+ (void)dismissSystemModalTouchBar:(NSTouchBar *)bar;
@end

typedef void (*StripPresenceFunction)(NSTouchBarItemIdentifier, BOOL);

static StripPresenceFunction StripPresence(void) {
    static StripPresenceFunction function;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *handle = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation",
                             RTLD_LAZY | RTLD_LOCAL);
        if (handle != NULL) {
            function = (StripPresenceFunction)dlsym(handle, "DFRElementSetControlStripPresenceForIdentifier");
            if (function == NULL) {
                dlclose(handle);
            }
        }
    });
    return function;
}

BOOL SCRegisterControlStripItem(NSTouchBarItem *item) {
    if (![NSTouchBarItem respondsToSelector:@selector(addSystemTrayItem:)] ||
        ![NSTouchBarItem respondsToSelector:@selector(removeSystemTrayItem:)] ||
        ![NSTouchBar respondsToSelector:@selector(presentSystemModalTouchBar:placement:systemTrayItemIdentifier:)] ||
        ![NSTouchBar respondsToSelector:@selector(minimizeSystemModalTouchBar:)] ||
        ![NSTouchBar respondsToSelector:@selector(dismissSystemModalTouchBar:)] ||
        StripPresence() == NULL) {
        return NO;
    }

    [NSTouchBarItem addSystemTrayItem:item];
    SCRefreshControlStripItem(item);
    return YES;
}

void SCRefreshControlStripItem(NSTouchBarItem *item) {
    StripPresence()(item.identifier, YES);
}

void SCRemoveControlStripItem(NSTouchBarItem *item) {
    StripPresence()(item.identifier, NO);
    [NSTouchBarItem removeSystemTrayItem:item];
}

void SCPresentTouchBar(NSTouchBar *bar, NSTouchBarItemIdentifier identifier) {
    [NSTouchBar presentSystemModalTouchBar:bar placement:1 systemTrayItemIdentifier:identifier];
}

void SCMinimizeTouchBar(NSTouchBar *bar) {
    [NSTouchBar minimizeSystemModalTouchBar:bar];
}

void SCDismissTouchBar(NSTouchBar *bar) {
    [NSTouchBar dismissSystemModalTouchBar:bar];
}
