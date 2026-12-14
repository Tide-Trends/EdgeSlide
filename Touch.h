#include <stdbool.h>
typedef void (*Receiver)(int count, int identifier, float horizontal, float vertical);
bool startTouch(Receiver receiver);
bool touchRunning(void);
