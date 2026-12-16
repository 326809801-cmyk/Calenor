// The narrow native camera chain used by Replace's Folia renderer.
// No UIKit, game SDK, hooks, or mutable game state are needed here.
#ifndef CalenorGameCameraCore_h
#define CalenorGameCameraCore_h
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef enum {
    CalenorGameCameraReady,
    CalenorGameCameraUnsupportedImage,
    CalenorGameCameraInvalidCode,
    CalenorGameCameraNoWorld,
    CalenorGameCameraReadFailed,
    CalenorGameCameraInvalidFrame,
} CalenorGameCameraStatus;

typedef struct {
    const char *version;
    uint8_t uuid[16];
    uintptr_t gamePointer, primaryPlayer, clientInstance, level;
    size_t minecraftMember, matrixMember, fovXMember, fovYMember, originMember;
    uint8_t primaryPlayerCode[16], clientInstanceCode[8], levelCode[16];
} CalenorGameCameraProfile;

typedef struct {
    void *context;
    bool (*read)(void *context, uintptr_t address, void *output, size_t size);
    bool (*call)(void *context, uintptr_t function, uintptr_t object, uintptr_t *output);
} CalenorGameCameraIO;

typedef struct {
    float origin[3], view[16], fovX, fovY;
    uintptr_t world, client, player;
} CalenorGameCameraFrame;

extern const CalenorGameCameraProfile CalenorGameCamera31010;

// Must succeed before any native getter is called.
CalenorGameCameraStatus CalenorGameCameraVerify(CalenorGameCameraIO io, uintptr_t imageBase,
                                               const uint8_t uuid[16]);
// Runs game -> local player -> client -> Minecraft -> level -> contiguous camera copy.
CalenorGameCameraStatus CalenorGameCameraCapture(CalenorGameCameraIO io, uintptr_t imageBase,
                                                CalenorGameCameraFrame *output);
#endif
