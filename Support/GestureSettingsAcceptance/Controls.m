#import "Controls.h"

// Walk only this fixture's in-process accessibility tree. No AX trust or global events are needed.
static id findControl(id node, NSString *identifier, NSHashTable *seen) {
    if (!node || [seen containsObject:node]) return nil;
    [seen addObject:node];
    if ([node respondsToSelector:@selector(accessibilityIdentifier)] &&
        [[node accessibilityIdentifier] isEqualToString:identifier]) return node;
    if ([node respondsToSelector:@selector(accessibilityChildren)]) {
        for (id child in [node accessibilityChildren]) {
            id result = findControl(child, identifier, seen);
            if (result) return result;
        }
    }
    return nil;
}

static id control(NSWindow *window, NSString *identifier) {
    return findControl(window, identifier, [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality]);
}

BOOL BGHasControl(NSWindow *window, NSString *identifier) {
    return control(window, identifier) != nil;
}

static void collectText(id element, NSMutableArray<NSString *> *text, NSHashTable *seen) {
    if (!element || [seen containsObject:element]) return;
    [seen addObject:element];
    for (id value in @[
        [element respondsToSelector:@selector(accessibilityLabel)] ? [element accessibilityLabel] ?: @"" : @"",
        [element respondsToSelector:@selector(accessibilityValue)] ? [element accessibilityValue] ?: @"" : @""
    ]) {
        NSString *s = [value isKindOfClass:NSAttributedString.class] ? [value string] : value;
        if ([s isKindOfClass:NSString.class] && s.length) [text addObject:s];
    }
    if ([element respondsToSelector:@selector(accessibilityChildren)]) {
        for (id child in [element accessibilityChildren]) collectText(child, text, seen);
    }
}

NSArray<NSString *> *BGControlText(NSWindow *window, NSString *identifier) {
    NSMutableArray<NSString *> *text = [NSMutableArray array];
    collectText(control(window, identifier), text, [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality]);
    return text;
}

static void dumpControls(id element, NSHashTable *seen) {
    if (!element || [seen containsObject:element]) return;
    [seen addObject:element];
    NSLog(@"control %@ %@ %@ %@", [element class],
          [element respondsToSelector:@selector(accessibilityRole)] ? [element accessibilityRole] : nil,
          [element respondsToSelector:@selector(accessibilityIdentifier)] ? [element accessibilityIdentifier] : nil,
          [element respondsToSelector:@selector(accessibilityLabel)] ? [element accessibilityLabel] : nil);
    if ([element respondsToSelector:@selector(accessibilityChildren)])
        for (id child in [element accessibilityChildren]) dumpControls(child, seen);
}

BOOL BGPressControl(NSWindow *window, NSString *identifier) {
    id element = control(window, identifier);
    if ([element respondsToSelector:@selector(accessibilityPerformPress)] && [element accessibilityPerformPress]) return YES;
    dumpControls(window, [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality]);
    return NO;
}
