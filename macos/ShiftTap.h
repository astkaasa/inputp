#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>

typedef struct {
    NSEventModifierFlags flags;
    BOOL armed;
    unsigned short keyCode;
} FluxShiftTap;

enum {
    FluxShiftShortcuts = NSEventModifierFlagCommand | NSEventModifierFlagControl |
                         NSEventModifierFlagOption | NSEventModifierFlagFunction,
    FluxShiftFlags = FluxShiftShortcuts | NSEventModifierFlagShift | NSEventModifierFlagCapsLock,
};

static inline void FluxShiftInterrupt(FluxShiftTap *tap, NSEventModifierFlags flags) {
    tap->armed = NO;
    tap->flags = flags & FluxShiftFlags;
}

static inline BOOL FluxOtherModifierKey(unsigned short keyCode) {
    switch (keyCode) {
        case kVK_Command:
        case kVK_RightCommand:
        case kVK_Control:
        case kVK_RightControl:
        case kVK_Option:
        case kVK_RightOption:
        case kVK_CapsLock:
        case kVK_Function:
            return YES;
        default:
            return NO;
    }
}

static inline BOOL FluxShiftChanged(FluxShiftTap *tap, unsigned short keyCode, NSEventModifierFlags flags) {
    flags &= FluxShiftFlags;
    NSEventModifierFlags changed = tap->flags ^ flags;
    tap->flags = flags;
    BOOL shiftKey = keyCode == kVK_Shift || keyCode == kVK_RightShift;
    BOOL otherModifier = FluxOtherModifierKey(keyCode);
    if (!changed) {
        if ((shiftKey && keyCode != tap->keyCode) || otherModifier) tap->armed = NO;
        return NO;
    }
    // A lone Shift transition also identifies events without a recognized key code.
    if (changed != NSEventModifierFlagShift || (flags & FluxShiftShortcuts) || otherModifier) {
        tap->armed = NO;
        return NO;
    }
    if (flags & NSEventModifierFlagShift) {
        tap->armed = YES;
        tap->keyCode = shiftKey ? keyCode : 0;
        return NO;
    }
    BOOL toggles = tap->armed && (!shiftKey || !tap->keyCode || keyCode == tap->keyCode);
    tap->armed = NO;
    return toggles;
}
