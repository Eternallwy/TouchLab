#pragma once
#include <stdint.h>
// action=0 only constructs and reads events. action=1 requires explicit UI opt-in.
int tl_swipe(int axis, int stage, double progress, double speed, int action);
// A Quartz global point belongs to the selected display for the entire swipe.
int tl_swipe_at(int axis, int stage, double progress, double speed, int action, double x, double y);
int tl_modern(void);
