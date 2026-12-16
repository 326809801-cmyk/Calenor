#include "CalenorGameCameraCore.h"
#include <math.h>
#include <string.h>

// Source: Replace 3.10.10 / SequoiaPort/BaseAddr_3_10_10.h.
// UUID and these three prologues were also checked against the supplied original
// minecraftpe_3.10_ios (SHA256 adec9746...c7b323b). RVAs use the loaded Mach-O header.
const CalenorGameCameraProfile CalenorGameCamera31010 = {
    .version = "3.10.10.301428",
    .uuid = {0xFF,0xF6,0xC3,0x1F,0xD0,0x57,0x3D,0x25,0xB8,0xD7,0xD1,0xC2,0x98,0xB2,0xCF,0x74},
    .gamePointer = 0xFA6F608, .primaryPlayer = 0xE75EC8,
    .clientInstance = 0x1FE24A8, .level = 0x6CC906C,
    .minecraftMember = 0x1A0, .matrixMember = 0x538,
    .fovXMember = 0x578, .fovYMember = 0x58C, .originMember = 0x5B8,
    .primaryPlayerCode = {0xFF,0x03,0x01,0xD1,0xF4,0x4F,0x02,0xA9,0xFD,0x7B,0x03,0xA9,0xFD,0xC3,0x00,0x91},
    .clientInstanceCode = {0x00,0xCC,0x4C,0xF9,0xC0,0x03,0x5F,0xD6},
    .levelCode = {0xF4,0x4F,0xBE,0xA9,0xFD,0x7B,0x01,0xA9,0xFD,0x43,0x00,0x91,0x13,0x58,0x40,0xF9},
};

static bool readAt(CalenorGameCameraIO io, uintptr_t base, uintptr_t offset, void *out, size_t size) {
    return base && offset <= UINTPTR_MAX - base && size <= UINTPTR_MAX - (base + offset) &&
        io.read && io.read(io.context, base + offset, out, size);
}

static bool readableObject(CalenorGameCameraIO io, uintptr_t object) {
    uintptr_t table = 0, first = 0;
    return !(object & (sizeof(uintptr_t) - 1)) && readAt(io, object, 0, &table, sizeof(table)) &&
        readAt(io, table, 0, &first, sizeof(first)) && first != 0;
}

CalenorGameCameraStatus CalenorGameCameraVerify(CalenorGameCameraIO io, uintptr_t imageBase,
                                               const uint8_t uuid[16]) {
    const CalenorGameCameraProfile *p = &CalenorGameCamera31010;
    if (!uuid || memcmp(uuid, p->uuid, sizeof(p->uuid))) return CalenorGameCameraUnsupportedImage;
    uint8_t code[16];
    if (!readAt(io, imageBase, p->primaryPlayer, code, sizeof(p->primaryPlayerCode)) ||
        memcmp(code, p->primaryPlayerCode, sizeof(p->primaryPlayerCode)) ||
        !readAt(io, imageBase, p->clientInstance, code, sizeof(p->clientInstanceCode)) ||
        memcmp(code, p->clientInstanceCode, sizeof(p->clientInstanceCode)) ||
        !readAt(io, imageBase, p->level, code, sizeof(p->levelCode)) ||
        memcmp(code, p->levelCode, sizeof(p->levelCode))) return CalenorGameCameraInvalidCode;
    return CalenorGameCameraReady;
}

CalenorGameCameraStatus CalenorGameCameraCapture(CalenorGameCameraIO io, uintptr_t imageBase,
                                                CalenorGameCameraFrame *output) {
    if (!output) return CalenorGameCameraReadFailed;
    memset(output, 0, sizeof(*output));
    const CalenorGameCameraProfile *p = &CalenorGameCamera31010;
    uintptr_t game = 0, player = 0, client = 0, minecraft = 0, level = 0, check = 0;
    if (!io.call || !readAt(io, imageBase, p->gamePointer, &game, sizeof(game))) return CalenorGameCameraReadFailed;
    if (!game) return CalenorGameCameraNoWorld;
    if (!readableObject(io, game) ||
        !io.call(io.context, imageBase + p->primaryPlayer, game, &player)) return CalenorGameCameraReadFailed;
    if (!player) return CalenorGameCameraNoWorld;
    if (!readableObject(io, player) ||
        !io.call(io.context, imageBase + p->clientInstance, player, &client)) return CalenorGameCameraReadFailed;
    if (!client) return CalenorGameCameraNoWorld;
    if (!readableObject(io, client) ||
        !readAt(io, client, p->minecraftMember, &minecraft, sizeof(minecraft))) return CalenorGameCameraReadFailed;
    if (!minecraft) return CalenorGameCameraNoWorld;
    if (!readableObject(io, minecraft) ||
        !io.call(io.context, imageBase + p->level, minecraft, &level)) return CalenorGameCameraReadFailed;
    if (!level) return CalenorGameCameraNoWorld;
    if (!readableObject(io, level)) return CalenorGameCameraReadFailed;

    // Matrix, both FOV factors, and origin are one 140-byte snapshot, not four
    // independent memory reads separated by render work.
    unsigned char camera[0x8C];
    if (!readAt(io, client, p->matrixMember, camera, sizeof(camera)) ||
        !readAt(io, imageBase, p->gamePointer, &check, sizeof(check)) || check != game ||
        !readAt(io, client, p->minecraftMember, &check, sizeof(check)) || check != minecraft)
        return CalenorGameCameraReadFailed;
    CalenorGameCameraFrame frame = {0};
    memcpy(frame.view, camera, sizeof(frame.view));
    memcpy(&frame.fovX, camera + (p->fovXMember - p->matrixMember), sizeof(float));
    memcpy(&frame.fovY, camera + (p->fovYMember - p->matrixMember), sizeof(float));
    memcpy(frame.origin, camera + (p->originMember - p->matrixMember), sizeof(frame.origin));
    for (size_t i = 0; i < 16; i++) if (!isfinite(frame.view[i])) return CalenorGameCameraInvalidFrame;
    for (size_t i = 0; i < 3; i++) if (!isfinite(frame.origin[i])) return CalenorGameCameraInvalidFrame;
    if (!isfinite(frame.fovX) || !isfinite(frame.fovY) || frame.fovX <= 0 || frame.fovY <= 0)
        return CalenorGameCameraInvalidFrame;
    frame.world = level;
    frame.client = client;
    frame.player = player;
    *output = frame;
    return CalenorGameCameraReady;
}
