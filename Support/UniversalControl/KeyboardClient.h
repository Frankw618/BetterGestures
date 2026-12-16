#pragma once
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif
bool keyboardStart(void);
bool keyboardReady(void);
bool keyboardPost(uint16_t usage, uint8_t modifiers, bool function,
                  bool (^afterFn)(void) __attribute__((noescape)));
void enableFocusPointer(bool enabled);
bool focusPointerReady(void);
bool requestKeyboardFocus(void);
#ifdef __cplusplus
}
#endif
