#pragma once
#include <stdint.h>
// action=0 only constructs and reads events. action=1 requires explicit UI opt-in.
int tl_swipe(int axis, int stage, double progress, double speed, int action);
int tl_modern(void);
