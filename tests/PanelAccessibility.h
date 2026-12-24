#import <AppKit/AppKit.h>

// Unlike an external AX client, the fixture has to tell its own NSApplication
// that a client is present before SwiftUI materializes its accessibility tree.
static inline void exposePanelAccessibility(void) {
    for (NSString *key in @[@"AXEnhancedUserInterface", @"AXManualAccessibility"]) {
        if ([NSApp accessibilityIsAttributeSettable:key]) [NSApp accessibilitySetValue:@YES forAttribute:key];
    }
}

// The panel owns these objects. Use AppKit's in-process accessibility methods,
// not cross-application permissions, for the same attributes the AX client reads.
static inline id _Nullable panelAttribute(NSObject * _Nonnull element, NSString * _Nonnull key) {
    id<NSAccessibility> node = (id)element;
    if ([key isEqual:@"AXChildren"] && [element respondsToSelector:@selector(accessibilityChildren)]) return node.accessibilityChildren;
    if ([key isEqual:@"AXFrame"] && [element respondsToSelector:@selector(accessibilityFrame)]) return [NSValue valueWithRect:node.accessibilityFrame];
    if ([key isEqual:@"AXRole"] && [element respondsToSelector:@selector(accessibilityRole)]) return node.accessibilityRole;
    if ([key isEqual:@"AXSubrole"] && [element respondsToSelector:@selector(accessibilitySubrole)]) return node.accessibilitySubrole;
    if ([key isEqual:@"AXTitle"] && [element respondsToSelector:@selector(accessibilityTitle)]) return node.accessibilityTitle;
    if ([key isEqual:@"AXDescription"] && [element respondsToSelector:@selector(accessibilityLabel)]) return node.accessibilityLabel;
    if ([key isEqual:@"AXValue"] && [element respondsToSelector:@selector(accessibilityValue)]) return node.accessibilityValue;
    if ([key isEqual:@"AXEnabled"] && [element respondsToSelector:@selector(isAccessibilityEnabled)]) return @(node.accessibilityEnabled);
    if ([key isEqual:@"AXPlaceholderValue"] && [element respondsToSelector:@selector(accessibilityPlaceholderValue)]) return node.accessibilityPlaceholderValue;
    return nil;
}

static inline BOOL pressPanelControl(NSObject * _Nonnull element) {
    return [element respondsToSelector:@selector(accessibilityPerformPress)] && [(id<NSAccessibility>)element accessibilityPerformPress];
}
