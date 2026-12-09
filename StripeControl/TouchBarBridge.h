#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

BOOL SCRegisterControlStripItem(NSTouchBarItem *item);
void SCRefreshControlStripItem(NSTouchBarItem *item);
void SCRemoveControlStripItem(NSTouchBarItem *item);
void SCPresentTouchBar(NSTouchBar *bar, NSTouchBarItemIdentifier identifier);
void SCMinimizeTouchBar(NSTouchBar *bar);
void SCDismissTouchBar(NSTouchBar *bar);

NS_ASSUME_NONNULL_END
