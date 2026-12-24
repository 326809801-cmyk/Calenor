
// Camera/plane math shared by the world overlay, its preview and the host tests.
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <simd/simd.h>

NS_ASSUME_NONNULL_BEGIN

/// Column-major, right-handed rigid pose; camera looks down local -Z, +Y is up.
/// The projection maps camera space to a Metal-style clip volume (0 <= z <= w).
typedef struct {
    simd_float4x4 cameraToWorld;
    simd_float4x4 projection;
} CalenorWLCamera;

typedef struct {
    simd_float3 center;
    simd_quatf orientation;
    BOOL placed;
} CalenorWLPlane;

CalenorWLCamera CalenorWLMakeLocalCamera(float yaw, float pitch, float aspect);
BOOL CalenorWLIsValidCamera(CalenorWLCamera camera);
/// Replace camera convention: view * (world - origin), then fovX/fovY scale x/-z/y/-z.
/// FOV inputs are projection factors, not degrees or radians.
BOOL CalenorWLMakeCameraFromGameFrame(const float *origin, const float *view,
                                    float fovX, float fovY, CalenorWLCamera *output);

/// LH1: place once, then lock both center and orientation. The initial rotation is the
/// placement-time camera basis times paneYaw; afterwards the plane never re-billboards.
BOOL CalenorWLPlacePlane(CalenorWLPlane *plane, CalenorWLCamera camera,
                         simd_float3 cameraOffset, float paneYaw, float follow, float dt);

/// Deterministic centered placement by default; when randomSpawn is enabled, the selected
/// seven-slot block-space offset is scaled by randomRange and locked for that line's lifetime.
simd_float3 CalenorWLSidePlacement(CGSize canvas, float desiredUnits, float distance,
                                  CalenorWLCamera camera, float offX, float offY,
                                  BOOL randomSpawn, float randomRange,
                                  NSInteger slot, uint32_t sample, float *units);

/// Limit the projected size of wide/multiline lyrics at their nominal distance. Preserves aspect ratio.
float CalenorWLFitUnits(CGSize canvas, float desiredUnits, float distance, CalenorWLCamera camera);

/// Projects a centered CALayer with position == CGPointZero. Rejects backfaces, near-plane
/// crossings, and wholly offscreen planes. No scene depth texture is consulted.
BOOL CalenorWLProjectPlane(CalenorWLPlane plane, CalenorWLCamera camera, CGSize viewport,
                          CGSize canvas, float worldUnitsPerPoint, float lift,
                          CATransform3D *transform, float * _Nullable depth);

NS_ASSUME_NONNULL_END



---

# 附录 C 补充 3：3D歌词拖尾/动画/模型/字体完整源码

