#import "CalenorWLGeometry.h"
#import <math.h>
#include <string.h>

static simd_float4x4 CalenorWLPerspective(float aspect) {
    const float focal = 1.0f / tanf(0.88f * 0.5f);
    const float nearZ = 0.05f, farZ = 120.0f;
    const float z = farZ / (nearZ - farZ);
    return (simd_float4x4){ .columns = {
        {focal / fmaxf(aspect, 0.01f), 0, 0, 0}, {0, focal, 0, 0},
        {0, 0, z, -1}, {0, 0, z * nearZ, 0}
    }};
}

CalenorWLCamera CalenorWLMakeLocalCamera(float yaw, float pitch, float aspect) {
    simd_quatf rotation = simd_mul(simd_quaternion(yaw, (simd_float3){0, 1, 0}),
                                   simd_quaternion(pitch, (simd_float3){1, 0, 0}));
    return (CalenorWLCamera){simd_matrix4x4(rotation), CalenorWLPerspective(aspect)};
}

static BOOL finite4(simd_float4 v) {
    return isfinite(v.x) && isfinite(v.y) && isfinite(v.z) && isfinite(v.w);
}

BOOL CalenorWLIsValidCamera(CalenorWLCamera camera) {
    const simd_float4x4 pose = camera.cameraToWorld, proj = camera.projection;
    for (int i = 0; i < 4; ++i) {
        if (!finite4(pose.columns[i]) || !finite4(proj.columns[i])) return NO;
    }
    simd_float3 r = pose.columns[0].xyz, u = pose.columns[1].xyz, b = pose.columns[2].xyz;
    const float tolerance = 0.02f;
    if (fabsf(pose.columns[0].w) > tolerance || fabsf(pose.columns[1].w) > tolerance ||
        fabsf(pose.columns[2].w) > tolerance || fabsf(pose.columns[3].w - 1) > tolerance ||
        fabsf(simd_length_squared(r) - 1) > tolerance || fabsf(simd_length_squared(u) - 1) > tolerance ||
        fabsf(simd_length_squared(b) - 1) > tolerance || fabsf(simd_dot(r, u)) > tolerance ||
        fabsf(simd_dot(r, b)) > tolerance || fabsf(simd_dot(u, b)) > tolerance ||
        simd_dot(simd_cross(r, u), b) < 1 - tolerance) return NO;
    return proj.columns[0].x > 0 && proj.columns[1].y > 0 && proj.columns[2].w < 0;
}

BOOL CalenorWLMakeCameraFromGameFrame(const float origin[3], const float view[16],
                                    float fovX, float fovY, CalenorWLCamera *output) {
    *output = (CalenorWLCamera){0};
    if (!isfinite(fovX) || !isfinite(fovY) || fovX <= 0 || fovY <= 0) return NO;
    for (NSUInteger i = 0; i < 3; i++) if (!isfinite(origin[i])) return NO;
    for (NSUInteger i = 0; i < 16; i++) if (!isfinite(view[i])) return NO;
    if (fabsf(view[3]) > .02f || fabsf(view[7]) > .02f || fabsf(view[11]) > .02f ||
        fabsf(view[15] - 1) > .02f) return NO;

    // Invert the rigid camera-relative view without losing its translation:
    // R * (world - origin) + t == R * (world - (origin - transpose(R) * t)).
    simd_float3x3 inverse = {.columns = {
        {view[0], view[4], view[8]}, {view[1], view[5], view[9]}, {view[2], view[6], view[10]}
    }};
    simd_float3 eye = (simd_float3){origin[0], origin[1], origin[2]} -
        simd_mul(inverse, (simd_float3){view[12], view[13], view[14]});
    const float nearZ = .05f, farZ = 4096;
    const float z = farZ / (nearZ - farZ);
    CalenorWLCamera converted = {
        .cameraToWorld = {.columns = {
            simd_make_float4(inverse.columns[0], 0), simd_make_float4(inverse.columns[1], 0),
            simd_make_float4(inverse.columns[2], 0), simd_make_float4(eye, 1)
        }},
        .projection = {.columns = {
            {fovX, 0, 0, 0}, {0, fovY, 0, 0}, {0, 0, z, -1}, {0, 0, nearZ * z, 0}
        }}
    };
    if (!CalenorWLIsValidCamera(converted)) return NO;
    *output = converted;
    return YES;
}

BOOL CalenorWLPlacePlane(CalenorWLPlane *plane, CalenorWLCamera camera,
                         simd_float3 cameraOffset, float paneYaw, float follow, float dt) {
    (void)follow;
    (void)dt;
    if (plane->placed) {
        // LH1 world lock: after placement, center and orientation stay fixed. Do not compute
        // the current-camera billboard rotation or slerp toward it on later frames.
        return NO;
    }
    simd_float4x4 pose = camera.cameraToWorld;
    simd_float3x3 basis = {.columns = {pose.columns[0].xyz, pose.columns[1].xyz, pose.columns[2].xyz}};
    simd_quatf rotation = simd_mul(simd_quaternion(basis), simd_quaternion(paneYaw, (simd_float3){0, 1, 0}));
    simd_float3 target = simd_mul(pose, simd_make_float4(cameraOffset, 1)).xyz;
    *plane = (CalenorWLPlane){target, rotation, YES};
    return NO;
}

static const simd_float2 CalenorWLSlotBlockOffsets[7] = {
    {-6.0f,  4.0f},  // 0 left-up
    { 6.0f,  4.0f},  // 1 right-up
    {-6.0f,  0.0f},  // 2 left-middle
    { 6.0f,  0.0f},  // 3 right-middle
    { 0.0f,  4.0f},  // 4 center-up
    {-6.0f, -4.0f},  // 5 left-down
    { 6.0f, -4.0f},  // 6 right-down
};

simd_float3 CalenorWLSidePlacement(CGSize canvas, float desiredUnits, float distance,
                                  CalenorWLCamera camera, float offX, float offY,
                                  BOOL randomSpawn, float randomRange,
                                  NSInteger slot, uint32_t sample, float *units) {
    float fx = fmaxf(camera.projection.columns[0].x, 1e-3f);
    float fy = fmaxf(camera.projection.columns[1].y, 1e-3f);
    const float invFx = 1.0f / fx;
    const float invFy = 1.0f / fy;
    float centerX, centerY;
    if (!randomSpawn) {
        float lx = fmaxf(-6.0f, fminf(6.0f, offX));
        float ly = fmaxf(-6.0f, fminf(6.0f, offY));
        centerX = lx * fx / distance;
        centerY = ly * fy / distance;
    } else {
        float range = isfinite(randomRange) ? fmaxf(0, fminf(1, randomRange)) : .5f;
        NSInteger slotIndex = slot >= 0 && slot < 7 ? slot : 0;
        simd_float2 block = CalenorWLSlotBlockOffsets[slotIndex];
        const float heatNDC = 0.30f;
        float minXBlock = heatNDC * distance * invFx;
        float jitterX = 2.0f * ((float)(sample & 0xFFFF) / 65535.0f - .5f);
        float jitterY = 2.0f * ((float)(sample >> 16) / 65535.0f - .5f);
        float jitterXBlock = .30f * range * jitterX;
        float jitterYBlock = .30f * range * jitterY;
        float lx;
        if (block.x == 0) {
            lx = jitterXBlock;
        } else {
            float sign = block.x < 0 ? -1 : 1;
            float absX = fabsf(block.x);
            lx = sign * (minXBlock + range * (absX - minXBlock)) + jitterXBlock;
        }
        float randomY = fmaxf(-4.0f, fminf(4.0f, range * block.y + jitterYBlock));
        float manualY = fmaxf(-6.0f, fminf(6.0f, offY));
        lx = fmaxf(-6.0f, fminf(6.0f, lx + fmaxf(-6.0f, fminf(6.0f, offX))));
        float ly = fmaxf(-8.0f, fminf(8.0f, randomY + manualY));
        centerX = lx * fx / distance;
        centerY = ly * fy / distance;
    }
    // Reserve room for breath scaling and lift; keep a positive floor for offscreen slots.
    float width = fmaxf(.001f, 2 * (.95f - fabsf(centerX)) * distance * invFx / fmaxf(1, (float)canvas.width));
    float height = fmaxf(.001f, 2 * (.90f - fabsf(centerY)) * distance * invFy / fmaxf(1, (float)canvas.height));
    *units = fminf(CalenorWLFitUnits(canvas, desiredUnits, distance, camera), fminf(width, height)) / 1.018f;
    return (simd_float3){centerX * distance * invFx, centerY * distance * invFy, -distance};
}

float CalenorWLFitUnits(CGSize canvas, float desiredUnits, float distance, CalenorWLCamera camera) {
    if (canvas.width <= 0 || canvas.height <= 0 || desiredUnits <= 0 || distance <= 0) return 0;
    // 86% of the horizontal and 62% of the vertical frustum at the placement distance.
    float widthLimit = 2.20f * distance / camera.projection.columns[0].x / (float)canvas.width;
    float heightLimit = 1.55f * distance / camera.projection.columns[1].y / (float)canvas.height;
    return fminf(desiredUnits, fminf(widthLimit, heightLimit));
}

static simd_float3 cameraVector(simd_float4x4 pose, simd_float3 v) {
    return (simd_float3){simd_dot(pose.columns[0].xyz, v), simd_dot(pose.columns[1].xyz, v),
                         simd_dot(pose.columns[2].xyz, v)};
}

BOOL CalenorWLProjectPlane(CalenorWLPlane plane, CalenorWLCamera camera, CGSize viewport,
                          CGSize canvas, float worldUnitsPerPoint, float lift,
                          CATransform3D *transform, float *depth) {
    if (!plane.placed || viewport.width <= 1 || viewport.height <= 1 ||
        canvas.width <= 0 || canvas.height <= 0 || !isfinite(worldUnitsPerPoint) || worldUnitsPerPoint <= 0) return NO;
    simd_float4x4 pose = camera.cameraToWorld;
    simd_float3 right = simd_act(plane.orientation, (simd_float3){1, 0, 0});
    simd_float3 down = simd_act(plane.orientation, (simd_float3){0, -1, 0});
    simd_float3 relative = plane.center - pose.columns[3].xyz + (simd_float3){0, lift, 0};
    if (simd_dot(simd_cross(down, right), -relative) <= 0.001f) return NO;

    // A planar layer's homogeneous coordinates vary linearly in local x/y. Projecting its
    // center and two basis vectors directly avoids fitting a quadrilateral/homography each frame.
    simd_float3 center = cameraVector(pose, relative);
    simd_float4 o = simd_mul(camera.projection, simd_make_float4(center, 1));
    simd_float4 x = simd_mul(camera.projection, simd_make_float4(cameraVector(pose, right * worldUnitsPerPoint), 0));
    simd_float4 y = simd_mul(camera.projection, simd_make_float4(cameraVector(pose, down * worldUnitsPerPoint), 0));
    if (!finite4(o) || !finite4(x) || !finite4(y) || o.w <= 0.0001f) return NO;
    simd_float4 dx = x * ((float)canvas.width * 0.5f), dy = y * ((float)canvas.height * 0.5f);
    simd_float4 corners[4] = {o - dx - dy, o + dx - dy, o + dx + dy, o - dx + dy};
    BOOL left = YES, rightOf = YES, below = YES, above = YES;
    for (int i = 0; i < 4; ++i) {
        simd_float4 c = corners[i];
        if (!finite4(c) || c.w <= 0.0001f || c.z < 0 || c.z > c.w) return NO;
        left &= c.x < -c.w; rightOf &= c.x > c.w;
        below &= c.y < -c.w; above &= c.y > c.w;
    }
    if (left || rightOf || below || above) return NO;

    CGFloat px = viewport.width * 0.5 / o.w, py = viewport.height * 0.5 / o.w;
    CATransform3D t = CATransform3DIdentity;
    t.m11 = (x.w + x.x) * px; t.m12 = (x.w - x.y) * py; t.m14 = x.w / o.w;
    t.m21 = (y.w + y.x) * px; t.m22 = (y.w - y.y) * py; t.m24 = y.w / o.w;
    t.m41 = (o.w + o.x) * px; t.m42 = (o.w - o.y) * py;
    *transform = t;
    if (depth) *depth = -center.z;
    return YES;
}
