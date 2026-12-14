#pragma once
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif
bool keyboardStart(void);
bool keyboardReady(void);
bool keyboardPost(uint16_t usage, uint8_t modifiers, bool function);
#ifdef __cplusplus
}
#endif
