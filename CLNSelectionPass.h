#pragma once
#include <stddef.h>
#include <stdint.h>
#include <math.h>
// Contract for a verified renderer adapter. This is not a game ABI.
// Return true only after encoding the entire replacement. The caller must
// draw vanilla exactly once on false. No cached frame pointers or UI layers.
typedef struct { float x,y,z; } CLNVertex;
typedef struct { CLNVertex a,b; int frontA,frontB; } CLNEdge;
typedef struct {
    uint64_t frame, shapeFrame;
    int selectionOnly, sharesDepth, matchesViewport, canReplace, verified;
    const void *nativeMesh;
    const CLNEdge *uniqueEdges; size_t edgeCount;
    float pixelsPerPoint;
    void *encoder;
    int (*encodeNative)(void *,const void *,uint32_t,float);
    int (*encodeVisible)(void *,const CLNEdge *,size_t,uint32_t,float);
} CLNSelectionPass;
static inline int CLNSelectionEncode(const CLNSelectionPass *p,int mode3D,
                                     uint32_t rgba,float points) {
    if (!p || !p->verified || !p->selectionOnly || !p->sharesDepth ||
        !p->matchesViewport || !p->canReplace || !p->encoder || p->shapeFrame!=p->frame ||
        !isfinite(p->pixelsPerPoint) || p->pixelsPerPoint<=0 || !isfinite(points)) return 0;
    float px=fminf(12,fmaxf(1,points*p->pixelsPerPoint));
    if (mode3D) return p->nativeMesh && p->encodeNative &&
        p->encodeNative(p->encoder,p->nativeMesh,rgba,px);
    if (!p->encodeVisible || !p->uniqueEdges || !p->edgeCount || p->edgeCount>96) return 0;
    // Only boundary edges with a front-facing incident face. The adapter
    // supplies deduplicated shape edges, not triangle diagonals or box seams.
    CLNEdge visible[96]; size_t n=0;
    for(size_t i=0;i<p->edgeCount;++i) {
        CLNEdge e=p->uniqueEdges[i];
        if(!isfinite(e.a.x)||!isfinite(e.a.y)||!isfinite(e.a.z)||
           !isfinite(e.b.x)||!isfinite(e.b.y)||!isfinite(e.b.z)) return 0;
        if(e.frontA || e.frontB) visible[n++]=e;
    }
    return n && p->encodeVisible(p->encoder,visible,n,rgba,px);
}
