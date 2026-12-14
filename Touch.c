#include "Touch.h"
#include <dlfcn.h>
#include <stddef.h>

typedef struct {
    int frame;
    double timestamp;
    int identifier, state, finger, hand;
    float horizontal, vertical, velocity[2], size;
    int unused;
    float angle, major, minor, absolute[4];
    int reserved[2];
    float density;
} Contact;

static Receiver deliver;
static void *device;
static bool (*running)(void *);
static int receive(void *source, Contact *contacts, int count, double timestamp, int frame) {
    if (count == 1 && contacts && contacts->state == 4)
        deliver(1, contacts->identifier, contacts->horizontal, contacts->vertical);
    else deliver(count > 1 ? 2 : 0, 0, 0, 0);
    return 0;
}

bool touchRunning(void) { return device && running && running(device); }
bool startTouch(Receiver receiver) {
    void *library = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW);
    if (!library) return false;
    void *(*create)(void) = dlsym(library, "MTDeviceCreateDefault");
    void (*subscribe)(void *, __typeof__(&receive)) = dlsym(library, "MTRegisterContactFrameCallback");
    void (*start)(void *, int) = dlsym(library, "MTDeviceStart");
    running = dlsym(library, "MTDeviceIsRunning");
    if (!create || !subscribe || !start || !running) return false;
    if (!device) {
        device = create();
        if (!device) return false;
        deliver = receiver;
        subscribe(device, receive);
    }
    start(device, 0);
    return touchRunning();
}
