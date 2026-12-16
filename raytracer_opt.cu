// raytracer_opt.cu: same rendering math as raytracer.cu (DRAEM scene), restructured for speed.
//
// What is kept bit-for-bit from raytracer.cu:
//   - primary ray generation, Moller-Trumbore (mtTri), the slab test, shading, shadow-ray setup,
//     the bounce direction (hash, mirror + rnd*roughness, reflect-above-surface), throughput, kFinalize
//   - the BVH: same nodes, same children, same leaves, same triangle ranges (bvh4_draem.txt)
//   - camera and lights (hardcoded, as in raytracer.cu)
//
// What changes (none of it changes a computed value; see notes in the code):
//   1. Wavefront: one kernel per bounce over a compacted queue of live rays instead of one
//      megakernel where lanes that miss sit idle until the warp's last ray finishes bounce 3.
//   2. Persistent threads with per-warp dynamic work fetch (load balancing).
//   3. Nearest-first closest-hit traversal: children visited in order of slab entry distance, and
//      a popped node is skipped if its entry distance is no longer < the current best hit.
//      Exact here because every child box lies inside its parent box (checked on bvh4_draem.txt).
//   4. Node layout: 128-byte Node4 (bounds of the 4 children as float4 SoA + int4 child + int4 count),
//      triangles as (v0, e1, e2) float4 with e1 = v1-v0, e2 = v2-v0 precomputed (same IEEE subtraction).
//   5. Shadow rays: --mode inline traces them in the bounce kernel (no 2.65 GB shadow buffer, no memset,
//      no sort); --mode queue / sorted use a compacted per-bounce queue (sorted = Morton order, as before).
//   6. kernel=refill: Aila-Laine style lane refill (resumable traversal, idle lanes refetch work).
//   7. bvh=sah: binned-SAH BVH2 built on the host (ct = traversal cost, leaf = max leaf size), collapsed to BVH4.
//      bvh=draem keeps DRAEM's BVH. Configs are given as --cfg key=val,... and run after one scene load.

#ifndef __CUDACC_RTC__
#include <cuda_runtime.h>
#include <cub/cub.cuh>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cmath>
#include <cfloat>
#include <cstdint>
#include <vector>
#include <algorithm>
#include <string>
#include <chrono>
#else
typedef unsigned int uint32_t;
#define FLT_MAX 3.402823466e+38F
#endif

#define CUDA_CHECK(call)                                                      \
    do {                                                                      \
        cudaError_t _e = (call);                                              \
        if (_e != cudaSuccess) {                                              \
            fprintf(stderr, "CUDA error %s:%d: %s\n",                        \
                    __FILE__, __LINE__, cudaGetErrorString(_e));              \
            std::exit(1);                                                     \
        }                                                                     \
    } while (0)

#define BVH4_STACK_SIZE 64
#define MAX_LIGHTS      3
#define MAX_BOUNCES     4
#define DEFAULT_SPP     1
#define MAX_SPP         1024
#define SHADOW_EPS      1e-1f
#define FULL_MASK       0xffffffffu
#define BLOCK           256
// LB_B / LB_S = minimum resident 256-thread blocks per SM for the bounce / shadow kernels; caps
// registers at 65536/(256*n) (4 -> 64, 5 -> 51, 6 -> 42). 0 = no cap. Set with -DLB_B=n -DLB_S=n.
#ifndef LB_B
#define LB_B 0
#endif
#ifndef LB_S
#define LB_S 0
#endif
#if LB_B > 0
#define LBB __launch_bounds__(BLOCK, LB_B)
#else
#define LBB __launch_bounds__(BLOCK)
#endif
#if LB_S > 0
#define LBS __launch_bounds__(BLOCK, LB_S)
#else
#define LBS __launch_bounds__(BLOCK)
#endif

// counter layout in dCnt
#define CNT_RAYS   0    // [b]   rays entering bounce b (b >= 1)
#define CNT_SHAD   8    // [8+b] shadow queries emitted at bounce b
#define CNT_FETCHB 16   // [16+b] work fetch counter for kBounce b
#define CNT_FETCHS 24   // [24+b] work fetch counter for kShadowQ b
#define CNT_TOTAL  32

struct Vec3 { float x, y, z; };

__host__ __device__ inline Vec3 operator+(Vec3 a, Vec3 b){ return {a.x+b.x,a.y+b.y,a.z+b.z}; }
__host__ __device__ inline Vec3 operator-(Vec3 a, Vec3 b){ return {a.x-b.x,a.y-b.y,a.z-b.z}; }
__host__ __device__ inline Vec3 operator*(Vec3 a, float s){ return {a.x*s,a.y*s,a.z*s}; }
__host__ __device__ inline Vec3 operator-(Vec3 a)         { return {-a.x,-a.y,-a.z}; }
__host__ __device__ inline float dot(Vec3 a, Vec3 b)      { return a.x*b.x+a.y*b.y+a.z*b.z; }
__host__ __device__ inline Vec3 cross(Vec3 a, Vec3 b) {
    return {a.y*b.z-a.z*b.y, a.z*b.x-a.x*b.z, a.x*b.y-a.y*b.x};
}
__host__ __device__ inline Vec3 normalize(Vec3 a) {
    float n = sqrtf(dot(a,a));
    return (n > 0.f) ? a*(1.f/n) : a;
}

__device__ inline uint32_t hash_u32(uint32_t a, uint32_t b, uint32_t c, uint32_t d)
{
    uint32_t h = a * 0x9E3779B1u;
    h ^= (b + 0x9E3779B9u + (h<<6) + (h>>2));
    h ^= (c + 0x9E3779B9u + (h<<6) + (h>>2));
    h ^= (d + 0x9E3779B9u + (h<<6) + (h>>2));
    h ^= h>>16; h *= 0x85EBCA6Bu;
    h ^= h>>13; h *= 0xC2B2AE35u;
    h ^= h>>16;
    return h;
}
__device__ inline float u32_to_float(uint32_t h){
    return (float)((h>>8)&0xFFFFFFu)*(1.f/16777216.f);
}

// Same body as raytracer.cu's mtTri, with e1 = v1-v0 and e2 = v2-v0 already computed.
__device__ __forceinline__ float mtTri(Vec3 ro, Vec3 rd, Vec3 v0, Vec3 e1, Vec3 e2)
{
    Vec3  h  = cross(rd,e2);
    float a  = dot(e1,h);
    if (fabsf(a) < 1e-8f) return -1.f;
    float f  = 1.f/a;
    Vec3  s  = ro-v0;
    float u  = f*dot(s,h);
    if (u<0.f||u>1.f) return -1.f;
    Vec3  q  = cross(s,e1);
    float v  = f*dot(rd,q);
    if (v<0.f||u+v>1.f) return -1.f;
    return f*dot(e2,q);
}

#define T_INF __int_as_float(0x7f800000)

// Same arithmetic and pass condition as raytracer.cu's slabHit. Returns the entry distance
// tmin if the child is valid and passes, +inf otherwise (a passing tmin is always < cap <= FLT_MAX).
__device__ __forceinline__ float slabT(Vec3 ro, Vec3 inv,
                                       float bminx, float bminy, float bminz,
                                       float bmaxx, float bmaxy, float bmaxz,
                                       float tMaxCap, int cnt)
{
    float tx0=(bminx-ro.x)*inv.x, tx1=(bmaxx-ro.x)*inv.x;
    float tmin=fminf(tx0,tx1), tmax=fmaxf(tx0,tx1);
    float ty0=(bminy-ro.y)*inv.y, ty1=(bmaxy-ro.y)*inv.y;
    tmin=fmaxf(tmin,fminf(ty0,ty1)); tmax=fminf(tmax,fmaxf(ty0,ty1));
    float tz0=(bminz-ro.z)*inv.z, tz1=(bmaxz-ro.z)*inv.z;
    tmin=fmaxf(tmin,fminf(tz0,tz1)); tmax=fminf(tmax,fmaxf(tz0,tz1));
    bool hit = tmax >= fmaxf(tmin,0.f) && tmin < tMaxCap;
    return (hit && cnt != -2) ? tmin : T_INF;
}

// 128-byte node: the 4 children's boxes as SoA float4, child index, and count
// (cnt >= 0: leaf with cnt triangles starting at child; -1: internal; -2: empty slot)
struct __align__(16) Node4 {
    float4 lox, loy, loz, hix, hiy, hiz;
    int4   child;
    int4   cnt;
};

__device__ __forceinline__ int sel4(int4 v, int c) { return c==0 ? v.x : c==1 ? v.y : c==2 ? v.z : v.w; }

#define CSWAP(a,b) { if (k##b < k##a) { float tk=k##a; k##a=k##b; k##b=tk; int ti=i##a; i##a=i##b; i##b=ti; } }

__device__ __forceinline__ void loadTri(const float4* __restrict__ tg, int i, Vec3& v0, Vec3& e1, Vec3& e2)
{
    float4 a = __ldg(tg + 3*i + 0), b = __ldg(tg + 3*i + 1), c = __ldg(tg + 3*i + 2);
    v0 = {a.x,a.y,a.z}; e1 = {b.x,b.y,b.z}; e2 = {c.x,c.y,c.z};
}

__device__ int closestHitO(Vec3 ro, Vec3 rd, Vec3 inv,
                           const Node4* __restrict__ nodes,
                           const float4* __restrict__ tg,
                           float& tOut)
{
    tOut = FLT_MAX;
    int bestTri = -1;
    int   stN[BVH4_STACK_SIZE];
    float stT[BVH4_STACK_SIZE];
    int top = 0;
    int nidx = 0;

    for (;;) {
        const Node4* nd = nodes + nidx;
        float4 lx = __ldg(&nd->lox), ly = __ldg(&nd->loy), lz = __ldg(&nd->loz);
        float4 hx = __ldg(&nd->hix), hy = __ldg(&nd->hiy), hz = __ldg(&nd->hiz);
        int4   ch = __ldg(&nd->child), ct = __ldg(&nd->cnt);

        float k0 = slabT(ro,inv, lx.x,ly.x,lz.x, hx.x,hy.x,hz.x, tOut, ct.x);
        float k1 = slabT(ro,inv, lx.y,ly.y,lz.y, hx.y,hy.y,hz.y, tOut, ct.y);
        float k2 = slabT(ro,inv, lx.z,ly.z,lz.z, hx.z,hy.z,hz.z, tOut, ct.z);
        float k3 = slabT(ro,inv, lx.w,ly.w,lz.w, hx.w,hy.w,hz.w, tOut, ct.w);
        int i0 = 0, i1 = 1, i2 = 2, i3 = 3;
        CSWAP(0,1) CSWAP(2,3) CSWAP(0,2) CSWAP(1,3) CSWAP(1,2)   // ascending entry distance

        // leaves, nearest first (each shrinks tOut for the ones after it)
        #pragma unroll
        for (int j = 0; j < 4; ++j) {
            float t = j==0 ? k0 : j==1 ? k1 : j==2 ? k2 : k3;
            int   c = j==0 ? i0 : j==1 ? i1 : j==2 ? i2 : i3;
            int cnt = sel4(ct, c);
            if (cnt >= 0 && t < tOut) {
                int first = sel4(ch, c);
                for (int i = first; i < first + cnt; ++i) {
                    Vec3 v0, e1, e2; loadTri(tg, i, v0, e1, e2);
                    float th = mtTri(ro, rd, v0, e1, e2);
                    if (th > 1e-4f && th < tOut) { tOut = th; bestTri = i; }
                }
            }
        }
        // internal children, farthest pushed first so the nearest is popped next
        #pragma unroll
        for (int j = 3; j >= 0; --j) {
            float t = j==0 ? k0 : j==1 ? k1 : j==2 ? k2 : k3;
            int   c = j==0 ? i0 : j==1 ? i1 : j==2 ? i2 : i3;
            if (sel4(ct, c) == -1 && t < tOut && top < BVH4_STACK_SIZE) {
                stN[top] = sel4(ch, c); stT[top] = t; ++top;
            }
        }
        // pop, skipping nodes whose entry distance is no longer < tOut
        for (;;) {
            if (top == 0) return bestTri;
            --top;
            if (stT[top] < tOut) { nidx = stN[top]; break; }
        }
    }
}

__device__ bool anyHitO(Vec3 ro, Vec3 rd, Vec3 inv, float tMax,
                        const Node4* __restrict__ nodes,
                        const float4* __restrict__ tg)
{
    int st[BVH4_STACK_SIZE];
    int top = 0;
    int nidx = 0;
    for (;;) {
        const Node4* nd = nodes + nidx;
        float4 lx = __ldg(&nd->lox), ly = __ldg(&nd->loy), lz = __ldg(&nd->loz);
        float4 hx = __ldg(&nd->hix), hy = __ldg(&nd->hiy), hz = __ldg(&nd->hiz);
        int4   ch = __ldg(&nd->child), ct = __ldg(&nd->cnt);
        float k[4];
        k[0] = slabT(ro,inv, lx.x,ly.x,lz.x, hx.x,hy.x,hz.x, tMax, ct.x);
        k[1] = slabT(ro,inv, lx.y,ly.y,lz.y, hx.y,hy.y,hz.y, tMax, ct.y);
        k[2] = slabT(ro,inv, lx.z,ly.z,lz.z, hx.z,hy.z,hz.z, tMax, ct.z);
        k[3] = slabT(ro,inv, lx.w,ly.w,lz.w, hx.w,hy.w,hz.w, tMax, ct.w);
        #pragma unroll
        for (int c = 0; c < 4; ++c) {
            int cnt = sel4(ct, c);
            if (cnt >= 0 && k[c] < T_INF) {
                int first = sel4(ch, c);
                for (int i = first; i < first + cnt; ++i) {
                    Vec3 v0, e1, e2; loadTri(tg, i, v0, e1, e2);
                    float th = mtTri(ro, rd, v0, e1, e2);
                    if (th > 1e-4f && th < tMax) return true;
                }
            }
        }
        #pragma unroll
        for (int c = 0; c < 4; ++c)
            if (sel4(ct, c) == -1 && k[c] < T_INF && top < BVH4_STACK_SIZE) st[top++] = sel4(ch, c);
        if (top == 0) return false;
        nidx = st[--top];
    }
}

__constant__ float cLightData[MAX_LIGHTS * 7];
__constant__ int   cNumLights;

// warp-aggregated append; every lane of the warp must call it
__device__ __forceinline__ int warpAppend(int* counter, bool want)
{
    unsigned m = __ballot_sync(FULL_MASK, want);
    int lane = threadIdx.x & 31;
    int base = 0;
    if (m) {
        int leader = __ffs(m) - 1;
        if (lane == leader) base = atomicAdd(counter, __popc(m));
        base = __shfl_sync(FULL_MASK, base, leader);
    }
    return base + __popc(m & ((1u << lane) - 1u));
}

struct BounceArgs {
    const Node4*  nodes;
    const float4* tg;
    const float4* tm;      // M.xyz, metallic
    const float*  trough;  // roughness
    const float4* inO; const float4* inD; const float4* inT;
    float4* outO; float4* outD; float4* outT;
    float4* sqA; float4* sqB; float4* sqC;   // shadow queue: (o, tmax), (d, pixel), (contribution, 0)
    float* accR; float* accG; float* accB;
    int*   cnt;
    Vec3 camPos, camF, camR, camU;
    float tanHalfFov, aspect;
    int width, height, tilesX, n0;
    int skipZero;
};

// MODE 0: shadow rays traced inline; MODE 1: shadow rays appended to the queue
template<int MODE>
__global__ void LBB kBounce(BounceArgs A, int bounce, int sample)
{
    const int lane = threadIdx.x & 31;
    const int n = (bounce == 0) ? A.n0 : A.cnt[CNT_RAYS + bounce];
    int* fetch = A.cnt + CNT_FETCHB + bounce;

    for (;;) {
        int base = 0;
        if (lane == 0) base = atomicAdd(fetch, 32);
        base = __shfl_sync(FULL_MASK, base, 0);
        if (base >= n) break;
        const int item = base + lane;
        bool valid = item < n;

        Vec3 ro, rd, throughput;
        int pixel = 0, px = 0, py = 0;
        if (bounce == 0) {
            // same pixel -> lane mapping as raytracer.cu's 16x16 blocks
            int tile = item >> 8, l = item & 255;
            px = (tile % A.tilesX) * 16 + (l & 15);
            py = (tile / A.tilesX) * 16 + (l >> 4);
            valid = valid && px < A.width && py < A.height;
            pixel = py * A.width + px;
            const float u = (2.0f * (px + 0.5f) / (float)A.width  - 1.0f) * A.aspect * A.tanHalfFov;
            const float v = (1.0f - 2.0f * (py + 0.5f) / (float)A.height) * A.tanHalfFov;
            rd = normalize(A.camF + A.camR * u + A.camU * v);
            ro = A.camPos;
            throughput = {1.f, 1.f, 1.f};
        } else if (valid) {
            float4 o = A.inO[item], d = A.inD[item], t = A.inT[item];
            ro = {o.x,o.y,o.z}; rd = {d.x,d.y,d.z}; throughput = {t.x,t.y,t.z};
            pixel = __float_as_int(o.w);
            px = pixel % A.width; py = pixel / A.width;
        }

        bool  emitL[MAX_LIGHTS] = {false,false,false};
        Vec3  Poff = {0,0,0}, nextDir = {0,0,0};
        Vec3  LdirA[MAX_LIGHTS]; float distA[MAX_LIGHTS]; Vec3 cA[MAX_LIGHTS];
        bool  cont = false;

        if (valid) {
            Vec3 invRd = {1.f/rd.x, 1.f/rd.y, 1.f/rd.z};
            float bestT;
            int bestTri = closestHitO(ro, rd, invRd, A.nodes, A.tg, bestT);
            if (bestTri >= 0) {
                Vec3 v0, e1, e2; loadTri(A.tg, bestTri, v0, e1, e2);
                float4 mm = __ldg(A.tm + bestTri);
                Vec3  M = {mm.x, mm.y, mm.z};
                float metallic  = mm.w;
                float roughness = __ldg(A.trough + bestTri);

                Vec3 P = ro + rd * bestT;
                Vec3 N = normalize(cross(e1, e2));
                if (dot(N, rd) > 0.0f) N = -N;
                Poff = {P.x + N.x * SHADOW_EPS,
                        P.y + N.y * SHADOW_EPS,
                        P.z + N.z * SHADOW_EPS};
                float diffuseWeight = 1.0f - metallic;

                float aR = 0.f, aG = 0.f, aB = 0.f; bool touched = false;
                int numL = cNumLights;
                for (int l = 0; l < numL; ++l) {
                    const float* L = cLightData + l * 7;
                    Vec3  Lpos  = {L[0], L[1], L[2]};
                    Vec3  Lcol  = {L[3], L[4], L[5]};
                    float Lint  = L[6];
                    Vec3  toL   = Lpos - Poff;
                    float distL = sqrtf(dot(toL, toL));
                    if (distL < 1e-6f) continue;
                    Vec3  Ldir  = toL * (1.0f / distL);
                    float ndotL = dot(N, Ldir);
                    if (ndotL <= 0.0f) continue;
                    // same products as raytracer.cu: wt = throughput*M*Lcol*diffuseWeight, k = intensity*ndotL, add wt*k
                    float wtx = throughput.x * M.x * Lcol.x * diffuseWeight;
                    float wty = throughput.y * M.y * Lcol.y * diffuseWeight;
                    float wtz = throughput.z * M.z * Lcol.z * diffuseWeight;
                    float k   = Lint * ndotL;
                    Vec3 c = {__fmul_rn(wtx, k), __fmul_rn(wty, k), __fmul_rn(wtz, k)};
                    if (A.skipZero && c.x == 0.f && c.y == 0.f && c.z == 0.f) continue;
                    if (MODE == 0) {
                        Vec3 invL = {1.f/Ldir.x, 1.f/Ldir.y, 1.f/Ldir.z};
                        if (!anyHitO(Poff, Ldir, invL, distL, A.nodes, A.tg)) {
                            if (!touched) { aR = A.accR[pixel]; aG = A.accG[pixel]; aB = A.accB[pixel]; touched = true; }
                            // one pixel appears at most once per bounce kernel: a plain read-add-write,
                            // equal to the original's atomicAdds performed in (bounce, light) order
                            aR = __fadd_rn(aR, c.x); aG = __fadd_rn(aG, c.y); aB = __fadd_rn(aB, c.z);
                        }
                    } else {
                        emitL[l] = true; LdirA[l] = Ldir; distA[l] = distL; cA[l] = c;
                    }
                }
                if (MODE == 0 && touched) { A.accR[pixel] = aR; A.accG[pixel] = aG; A.accB[pixel] = aB; }

                if (bounce != MAX_BOUNCES - 1) {
                    uint32_t seed_b = (uint32_t)bounce * 65536u + (uint32_t)sample;
                    uint32_t h1 = hash_u32((uint32_t)px, (uint32_t)py, seed_b, 0u);
                    uint32_t h2 = hash_u32((uint32_t)px, (uint32_t)py, seed_b, 1u);
                    uint32_t h3 = hash_u32((uint32_t)px, (uint32_t)py, seed_b, 2u);
                    Vec3 rnd = {u32_to_float(h1) - 0.5f,
                                u32_to_float(h2) - 0.5f,
                                u32_to_float(h3) - 0.5f};
                    float rdN = dot(rd, N);
                    Vec3 mirrorDir = {rd.x - 2.0f*rdN*N.x,
                                      rd.y - 2.0f*rdN*N.y,
                                      rd.z - 2.0f*rdN*N.z};
                    nextDir = normalize(mirrorDir + rnd * roughness);
                    float chk = dot(nextDir, N);
                    if (chk < 0.0f) nextDir = nextDir - N * (2.0f * chk);
                    throughput.x *= M.x;
                    throughput.y *= M.y;
                    throughput.z *= M.z;
                    cont = true;
                }
            }
        }

        if (MODE == 1) {
            #pragma unroll
            for (int l = 0; l < MAX_LIGHTS; ++l) {
                int j = warpAppend(A.cnt + CNT_SHAD + bounce, emitL[l]);
                if (emitL[l]) {
                    A.sqA[j] = make_float4(Poff.x, Poff.y, Poff.z, distA[l]);
                    A.sqB[j] = make_float4(LdirA[l].x, LdirA[l].y, LdirA[l].z, __int_as_float(pixel));
                    A.sqC[j] = make_float4(cA[l].x, cA[l].y, cA[l].z, 0.f);
                }
            }
        }
        if (bounce != MAX_BOUNCES - 1) {
            int j = warpAppend(A.cnt + CNT_RAYS + bounce + 1, cont);
            if (cont) {
                A.outO[j] = make_float4(Poff.x, Poff.y, Poff.z, __int_as_float(pixel));
                A.outD[j] = make_float4(nextDir.x, nextDir.y, nextDir.z, 0.f);
                A.outT[j] = make_float4(throughput.x, throughput.y, throughput.z, 0.f);
            }
        }
    }
}

template<bool SORTED>
__global__ void LBS kShadowQ(
        const float4* __restrict__ sqA, const float4* __restrict__ sqB, const float4* __restrict__ sqC,
        const int* __restrict__ order,
        const Node4* __restrict__ nodes, const float4* __restrict__ tg,
        float* accR, float* accG, float* accB, int* cnt, int bounce)
{
    const int lane = threadIdx.x & 31;
    const int n = cnt[CNT_SHAD + bounce];
    int* fetch = cnt + CNT_FETCHS + bounce;
    for (;;) {
        int base = 0;
        if (lane == 0) base = atomicAdd(fetch, 32);
        base = __shfl_sync(FULL_MASK, base, 0);
        if (base >= n) break;
        int i = base + lane;
        if (i >= n) continue;
        int j = SORTED ? order[i] : i;
        float4 a = sqA[j], b = sqB[j];
        Vec3 ro  = {a.x, a.y, a.z};
        Vec3 rd  = {b.x, b.y, b.z};
        Vec3 inv = {1.f/rd.x, 1.f/rd.y, 1.f/rd.z};
        if (anyHitO(ro, rd, inv, a.w, nodes, tg)) continue;
        float4 c = sqC[j];
        int p = __float_as_int(b.w);
        atomicAdd(&accR[p], c.x);
        atomicAdd(&accG[p], c.y);
        atomicAdd(&accB[p], c.z);
    }
}

__global__ void kFinalize(
        const float* __restrict__ accumR,
        const float* __restrict__ accumG,
        const float* __restrict__ accumB,
        uchar3* __restrict__ img,
        int numPixels, float invSpp)
{
    int p = blockIdx.x*blockDim.x + threadIdx.x;
    if (p >= numPixels) return;
    auto clamp01 = [](float x){ return fminf(fmaxf(x,0.f),1.f); };
    auto toByte = [&](float x){ return (unsigned char)fminf(floorf(clamp01(x*invSpp)*256.f), 255.f); };
    img[p] = { toByte(accumR[p]), toByte(accumG[p]), toByte(accumB[p]) };
}

__host__ __device__ static inline uint32_t expandBitsHost(uint32_t v)
{
    v = (v * 0x00010001u) & 0xFF0000FFu;
    v = (v * 0x00000101u) & 0x0F00F00Fu;
    v = (v * 0x00000011u) & 0xC30C30C3u;
    v = (v * 0x00000005u) & 0x49249249u;
    return v;
}

__host__ __device__ static uint32_t mortonCode(float ox, float oy, float oz,
                           float3 sceneMin, float3 sceneExtentInv)
{
    float nx = (ox - sceneMin.x) * sceneExtentInv.x;
    float ny = (oy - sceneMin.y) * sceneExtentInv.y;
    float nz = (oz - sceneMin.z) * sceneExtentInv.z;
    nx = fminf(fmaxf(nx, 0.f), 1.f);
    ny = fminf(fmaxf(ny, 0.f), 1.f);
    nz = fminf(fmaxf(nz, 0.f), 1.f);
    uint32_t ix = (uint32_t)(nx * 1023.f);
    uint32_t iy = (uint32_t)(ny * 1023.f);
    uint32_t iz = (uint32_t)(nz * 1023.f);
    return (expandBitsHost(ix) << 2) | (expandBitsHost(iy) << 1) | expandBitsHost(iz);
}

__global__ void kMortonKeysQ(const float4* __restrict__ sqA, const int* __restrict__ cnt, int bounce,
                             float3 sceneMin, float3 sceneExtentInv,
                             uint32_t* __restrict__ keys, int* __restrict__ idx)
{
    int n = cnt[CNT_SHAD + bounce];
    int i = blockIdx.x*blockDim.x + threadIdx.x;
    if (i >= n) return;
    float4 a = sqA[i];
    keys[i] = mortonCode(a.x, a.y, a.z, sceneMin, sceneExtentInv);
    idx[i]  = i;
}


// ======================= lane-refill (Aila-Laine style) kernels =======================
// Traversal is split into resumable steps (one node visit each). A warp keeps going until enough
// lanes are idle, then refills just those lanes with new rays, so a lane that finishes early picks
// up new work instead of waiting for the slowest ray in its warp.

struct CH { int nidx, top, best; float tOut; };

// One node visit of closestHitO (same work, same order). Returns true when traversal is finished.
__device__ __forceinline__ bool chStep(CH& s, int* stN, float* stT, Vec3 ro, Vec3 rd, Vec3 inv,
                                       const Node4* __restrict__ nodes, const float4* __restrict__ tg)
{
    const Node4* nd = nodes + s.nidx;
    float4 lx = __ldg(&nd->lox), ly = __ldg(&nd->loy), lz = __ldg(&nd->loz);
    float4 hx = __ldg(&nd->hix), hy = __ldg(&nd->hiy), hz = __ldg(&nd->hiz);
    int4   ch = __ldg(&nd->child), ct = __ldg(&nd->cnt);
    float tOut = s.tOut;
    float k0 = slabT(ro,inv, lx.x,ly.x,lz.x, hx.x,hy.x,hz.x, tOut, ct.x);
    float k1 = slabT(ro,inv, lx.y,ly.y,lz.y, hx.y,hy.y,hz.y, tOut, ct.y);
    float k2 = slabT(ro,inv, lx.z,ly.z,lz.z, hx.z,hy.z,hz.z, tOut, ct.z);
    float k3 = slabT(ro,inv, lx.w,ly.w,lz.w, hx.w,hy.w,hz.w, tOut, ct.w);
    int i0 = 0, i1 = 1, i2 = 2, i3 = 3;
    CSWAP(0,1) CSWAP(2,3) CSWAP(0,2) CSWAP(1,3) CSWAP(1,2)
    int best = s.best;
    #pragma unroll
    for (int j = 0; j < 4; ++j) {
        float t = j==0 ? k0 : j==1 ? k1 : j==2 ? k2 : k3;
        int   c = j==0 ? i0 : j==1 ? i1 : j==2 ? i2 : i3;
        int cnt = sel4(ct, c);
        if (cnt >= 0 && t < tOut) {
            int first = sel4(ch, c);
            for (int i = first; i < first + cnt; ++i) {
                Vec3 v0, e1, e2; loadTri(tg, i, v0, e1, e2);
                float th = mtTri(ro, rd, v0, e1, e2);
                if (th > 1e-4f && th < tOut) { tOut = th; best = i; }
            }
        }
    }
    int top = s.top;
    #pragma unroll
    for (int j = 3; j >= 0; --j) {
        float t = j==0 ? k0 : j==1 ? k1 : j==2 ? k2 : k3;
        int   c = j==0 ? i0 : j==1 ? i1 : j==2 ? i2 : i3;
        if (sel4(ct, c) == -1 && t < tOut && top < BVH4_STACK_SIZE) {
            stN[top] = sel4(ch, c); stT[top] = t; ++top;
        }
    }
    s.tOut = tOut; s.best = best;
    for (;;) {
        if (top == 0) { s.top = 0; return true; }
        --top;
        if (stT[top] < tOut) { s.nidx = stN[top]; s.top = top; return false; }
    }
}

struct AH { int nidx, top; };

// One node visit of anyHitO. Returns 0 = keep going, 1 = occluded, 2 = not occluded.
__device__ __forceinline__ int ahStep(AH& s, int* st, Vec3 ro, Vec3 rd, Vec3 inv, float tMax,
                                      const Node4* __restrict__ nodes, const float4* __restrict__ tg)
{
    const Node4* nd = nodes + s.nidx;
    float4 lx = __ldg(&nd->lox), ly = __ldg(&nd->loy), lz = __ldg(&nd->loz);
    float4 hx = __ldg(&nd->hix), hy = __ldg(&nd->hiy), hz = __ldg(&nd->hiz);
    int4   ch = __ldg(&nd->child), ct = __ldg(&nd->cnt);
    float k[4];
    k[0] = slabT(ro,inv, lx.x,ly.x,lz.x, hx.x,hy.x,hz.x, tMax, ct.x);
    k[1] = slabT(ro,inv, lx.y,ly.y,lz.y, hx.y,hy.y,hz.y, tMax, ct.y);
    k[2] = slabT(ro,inv, lx.z,ly.z,lz.z, hx.z,hy.z,hz.z, tMax, ct.z);
    k[3] = slabT(ro,inv, lx.w,ly.w,lz.w, hx.w,hy.w,hz.w, tMax, ct.w);
    #pragma unroll
    for (int c = 0; c < 4; ++c) {
        int cnt = sel4(ct, c);
        if (cnt >= 0 && k[c] < T_INF) {
            int first = sel4(ch, c);
            for (int i = first; i < first + cnt; ++i) {
                Vec3 v0, e1, e2; loadTri(tg, i, v0, e1, e2);
                float th = mtTri(ro, rd, v0, e1, e2);
                if (th > 1e-4f && th < tMax) return 1;
            }
        }
    }
    int top = s.top;
    #pragma unroll
    for (int c = 0; c < 4; ++c)
        if (sel4(ct, c) == -1 && k[c] < T_INF && top < BVH4_STACK_SIZE) st[top++] = sel4(ch, c);
    if (top == 0) { s.top = 0; return 2; }
    s.nidx = st[--top]; s.top = top;
    return 0;
}

// Shading at a closest hit, identical to kBounce<1>'s: fills the shadow queries and the next ray.
__device__ __forceinline__ void shadeHit(const BounceArgs& A, int bounce, int sample,
        Vec3 ro, Vec3 rd, Vec3& throughput, int bestTri, float bestT, int pixel,
        bool* emitL, Vec3* LdirA, float* distA, Vec3* cA, Vec3& Poff, Vec3& nextDir, bool& cont)
{
    int px = pixel % A.width, py = pixel / A.width;
    Vec3 v0, e1, e2; loadTri(A.tg, bestTri, v0, e1, e2);
    float4 mm = __ldg(A.tm + bestTri);
    Vec3  M = {mm.x, mm.y, mm.z};
    float metallic  = mm.w;
    float roughness = __ldg(A.trough + bestTri);

    Vec3 P = ro + rd * bestT;
    Vec3 N = normalize(cross(e1, e2));
    if (dot(N, rd) > 0.0f) N = -N;
    Poff = {P.x + N.x * SHADOW_EPS,
            P.y + N.y * SHADOW_EPS,
            P.z + N.z * SHADOW_EPS};
    float diffuseWeight = 1.0f - metallic;

    int numL = cNumLights;
    for (int l = 0; l < numL; ++l) {
        const float* L = cLightData + l * 7;
        Vec3  Lpos  = {L[0], L[1], L[2]};
        Vec3  Lcol  = {L[3], L[4], L[5]};
        float Lint  = L[6];
        Vec3  toL   = Lpos - Poff;
        float distL = sqrtf(dot(toL, toL));
        if (distL < 1e-6f) continue;
        Vec3  Ldir  = toL * (1.0f / distL);
        float ndotL = dot(N, Ldir);
        if (ndotL <= 0.0f) continue;
        float wtx = throughput.x * M.x * Lcol.x * diffuseWeight;
        float wty = throughput.y * M.y * Lcol.y * diffuseWeight;
        float wtz = throughput.z * M.z * Lcol.z * diffuseWeight;
        float k   = Lint * ndotL;
        Vec3 c = {__fmul_rn(wtx, k), __fmul_rn(wty, k), __fmul_rn(wtz, k)};
        emitL[l] = true; LdirA[l] = Ldir; distA[l] = distL; cA[l] = c;
    }

    if (bounce != MAX_BOUNCES - 1) {
        uint32_t seed_b = (uint32_t)bounce * 65536u + (uint32_t)sample;
        uint32_t h1 = hash_u32((uint32_t)px, (uint32_t)py, seed_b, 0u);
        uint32_t h2 = hash_u32((uint32_t)px, (uint32_t)py, seed_b, 1u);
        uint32_t h3 = hash_u32((uint32_t)px, (uint32_t)py, seed_b, 2u);
        Vec3 rnd = {u32_to_float(h1) - 0.5f,
                    u32_to_float(h2) - 0.5f,
                    u32_to_float(h3) - 0.5f};
        float rdN = dot(rd, N);
        Vec3 mirrorDir = {rd.x - 2.0f*rdN*N.x,
                          rd.y - 2.0f*rdN*N.y,
                          rd.z - 2.0f*rdN*N.z};
        nextDir = normalize(mirrorDir + rnd * roughness);
        float chk = dot(nextDir, N);
        if (chk < 0.0f) nextDir = nextDir - N * (2.0f * chk);
        throughput.x *= M.x;
        throughput.y *= M.y;
        throughput.z *= M.z;
        cont = true;
    }
}

__global__ void LBB kBounceRefill(BounceArgs A, int bounce, int sample, int stepN, int refillMin)
{
    const int lane = threadIdx.x & 31;
    const unsigned ltMask = (1u << lane) - 1u;
    const int n = (bounce == 0) ? A.n0 : A.cnt[CNT_RAYS + bounce];
    int* fetch = A.cnt + CNT_FETCHB + bounce;

    bool has = false, exhausted = false;
    Vec3 ro = {0,0,0}, rd = {0,0,1}, inv = {0,0,0}, thr = {0,0,0};
    int pixel = 0;
    CH s; s.nidx = 0; s.top = 0; s.best = -1; s.tOut = FLT_MAX;
    int   stN[BVH4_STACK_SIZE];
    float stT[BVH4_STACK_SIZE];

    for (;;) {
        unsigned need = __ballot_sync(FULL_MASK, !has);
        int nNeed = __popc(need);
        if (!exhausted && nNeed >= refillMin) {
            int base = 0;
            if (lane == 0) base = atomicAdd(fetch, nNeed);
            base = __shfl_sync(FULL_MASK, base, 0);
            if (base + nNeed >= n) exhausted = true;
            if (!has) {
                int item = base + __popc(need & ltMask);
                if (item < n) {
                    if (bounce == 0) {
                        int tile = item >> 8, l = item & 255;
                        int px = (tile % A.tilesX) * 16 + (l & 15);
                        int py = (tile / A.tilesX) * 16 + (l >> 4);
                        if (px < A.width && py < A.height) {
                            pixel = py * A.width + px;
                            const float u = (2.0f * (px + 0.5f) / (float)A.width  - 1.0f) * A.aspect * A.tanHalfFov;
                            const float v = (1.0f - 2.0f * (py + 0.5f) / (float)A.height) * A.tanHalfFov;
                            rd = normalize(A.camF + A.camR * u + A.camU * v);
                            ro = A.camPos;
                            thr = {1.f, 1.f, 1.f};
                            has = true;
                        }
                    } else {
                        float4 o = A.inO[item], d = A.inD[item], t = A.inT[item];
                        ro = {o.x,o.y,o.z}; rd = {d.x,d.y,d.z}; thr = {t.x,t.y,t.z};
                        pixel = __float_as_int(o.w);
                        has = true;
                    }
                    if (has) {
                        inv = {1.f/rd.x, 1.f/rd.y, 1.f/rd.z};
                        s.nidx = 0; s.top = 0; s.best = -1; s.tOut = FLT_MAX;
                    }
                }
            }
        }
        if (__ballot_sync(FULL_MASK, has) == 0) { if (exhausted) break; continue; }

        bool done = false;
        if (has) {
            for (int k = 0; k < stepN; ++k)
                if (chStep(s, stN, stT, ro, rd, inv, A.nodes, A.tg)) { done = true; break; }
        }
        if (__ballot_sync(FULL_MASK, done)) {
            bool  emitL[MAX_LIGHTS] = {false,false,false};
            Vec3  LdirA[MAX_LIGHTS]; float distA[MAX_LIGHTS]; Vec3 cA[MAX_LIGHTS];
            Vec3  Poff = {0,0,0}, nextDir = {0,0,0};
            bool  cont = false;
            if (done && s.best >= 0)
                shadeHit(A, bounce, sample, ro, rd, thr, s.best, s.tOut, pixel,
                         emitL, LdirA, distA, cA, Poff, nextDir, cont);
            #pragma unroll
            for (int l = 0; l < MAX_LIGHTS; ++l) {
                int j = warpAppend(A.cnt + CNT_SHAD + bounce, emitL[l]);
                if (emitL[l]) {
                    A.sqA[j] = make_float4(Poff.x, Poff.y, Poff.z, distA[l]);
                    A.sqB[j] = make_float4(LdirA[l].x, LdirA[l].y, LdirA[l].z, __int_as_float(pixel));
                    A.sqC[j] = make_float4(cA[l].x, cA[l].y, cA[l].z, 0.f);
                }
            }
            if (bounce != MAX_BOUNCES - 1) {
                int j = warpAppend(A.cnt + CNT_RAYS + bounce + 1, cont);
                if (cont) {
                    A.outO[j] = make_float4(Poff.x, Poff.y, Poff.z, __int_as_float(pixel));
                    A.outD[j] = make_float4(nextDir.x, nextDir.y, nextDir.z, 0.f);
                    A.outT[j] = make_float4(thr.x, thr.y, thr.z, 0.f);
                }
            }
            if (done) has = false;
        }
    }
}

__global__ void LBS kShadowRefill(
        const float4* __restrict__ sqA, const float4* __restrict__ sqB, const float4* __restrict__ sqC,
        const Node4* __restrict__ nodes, const float4* __restrict__ tg,
        float* accR, float* accG, float* accB, int* cnt, int bounce, int stepN, int refillMin)
{
    const int lane = threadIdx.x & 31;
    const unsigned ltMask = (1u << lane) - 1u;
    const int n = cnt[CNT_SHAD + bounce];
    int* fetch = cnt + CNT_FETCHS + bounce;

    bool has = false, exhausted = false;
    Vec3 ro = {0,0,0}, rd = {0,0,1}, inv = {0,0,0};
    float tMax = 0.f; int j = 0;
    AH s; s.nidx = 0; s.top = 0;
    int st[BVH4_STACK_SIZE];

    for (;;) {
        unsigned need = __ballot_sync(FULL_MASK, !has);
        int nNeed = __popc(need);
        if (!exhausted && nNeed >= refillMin) {
            int base = 0;
            if (lane == 0) base = atomicAdd(fetch, nNeed);
            base = __shfl_sync(FULL_MASK, base, 0);
            if (base + nNeed >= n) exhausted = true;
            if (!has) {
                int item = base + __popc(need & ltMask);
                if (item < n) {
                    j = item;
                    float4 a = sqA[j], b = sqB[j];
                    ro = {a.x, a.y, a.z}; rd = {b.x, b.y, b.z}; tMax = a.w;
                    inv = {1.f/rd.x, 1.f/rd.y, 1.f/rd.z};
                    s.nidx = 0; s.top = 0;
                    has = true;
                }
            }
        }
        if (__ballot_sync(FULL_MASK, has) == 0) { if (exhausted) break; continue; }
        if (has) {
            for (int k = 0; k < stepN; ++k) {
                int r = ahStep(s, st, ro, rd, inv, tMax, nodes, tg);
                if (r == 0) continue;
                if (r == 2) {
                    float4 c = sqC[j];
                    int p = __float_as_int(sqB[j].w);
                    atomicAdd(&accR[p], c.x);
                    atomicAdd(&accG[p], c.y);
                    atomicAdd(&accB[p], c.z);
                }
                has = false;
                break;
            }
        }
    }
}


// ======================= postponed leaves + shared-memory short stack =======================
// POST=1: Aila-Laine leaf postponing. A lane that reaches a leaf parks it and keeps walking inner
//   nodes; the warp tests triangles together once at most pthresh lanes are still searching.
//   Leaves are pushed on the stack like inner nodes (encoded negative) and popped nearest-first.
// SS>0: the first SS stack entries of each thread live in shared memory (column per thread),
//   deeper entries spill to a local-memory array.
// Box test, triangle test and their order of operations are the same functions as above.

#define STKX 96   // total stack entries for these kernels (leaves are pushed too)

template<int SS>
struct XStack {
    int*   sN; float* sT;                 // this thread's shared-memory column (stride BLOCK)
    int    lN[STKX - SS]; float lT[STKX - SS];
    int    top;
    __device__ __forceinline__ void push(int n, float t) {
        if (top < SS) { sN[top*BLOCK] = n; sT[top*BLOCK] = t; ++top; }
        else if (top < STKX) { lN[top-SS] = n; lT[top-SS] = t; ++top; }
    }
    __device__ __forceinline__ void pop(int& n, float& t) {
        --top;
        if (top < SS) { n = sN[top*BLOCK]; t = sT[top*BLOCK]; }
        else          { n = lN[top-SS];    t = lT[top-SS]; }
    }
};

__device__ __forceinline__ int leafCode(int first, int cnt) { return -1 - ((first << 6) | cnt); }

template<int POST, int SS>
__device__ __forceinline__ int closestHitX(bool active, Vec3 ro, Vec3 rd, Vec3 inv,
        const Node4* __restrict__ nodes, const float4* __restrict__ tg, float& tOut,
        int* sN, float* sT, int pthresh)
{
    tOut = FLT_MAX;
    int best = -1;
    XStack<SS> st; st.sN = sN; st.sT = sT; st.top = 0;

    auto visit = [&](int nidx, bool leavesNow) {
        const Node4* nd = nodes + nidx;
        float4 lx = __ldg(&nd->lox), ly = __ldg(&nd->loy), lz = __ldg(&nd->loz);
        float4 hx = __ldg(&nd->hix), hy = __ldg(&nd->hiy), hz = __ldg(&nd->hiz);
        int4   ch = __ldg(&nd->child), ct = __ldg(&nd->cnt);
        float k0 = slabT(ro,inv, lx.x,ly.x,lz.x, hx.x,hy.x,hz.x, tOut, ct.x);
        float k1 = slabT(ro,inv, lx.y,ly.y,lz.y, hx.y,hy.y,hz.y, tOut, ct.y);
        float k2 = slabT(ro,inv, lx.z,ly.z,lz.z, hx.z,hy.z,hz.z, tOut, ct.z);
        float k3 = slabT(ro,inv, lx.w,ly.w,lz.w, hx.w,hy.w,hz.w, tOut, ct.w);
        int i0 = 0, i1 = 1, i2 = 2, i3 = 3;
        CSWAP(0,1) CSWAP(2,3) CSWAP(0,2) CSWAP(1,3) CSWAP(1,2)
        if (leavesNow) {   // same as closestHitO: leaves tested at once, nearest first
            #pragma unroll
            for (int j = 0; j < 4; ++j) {
                float t = j==0 ? k0 : j==1 ? k1 : j==2 ? k2 : k3;
                int   c = j==0 ? i0 : j==1 ? i1 : j==2 ? i2 : i3;
                int cnt = sel4(ct, c);
                if (cnt >= 0 && t < tOut) {
                    int first = sel4(ch, c);
                    for (int i = first; i < first + cnt; ++i) {
                        Vec3 v0, e1, e2; loadTri(tg, i, v0, e1, e2);
                        float th = mtTri(ro, rd, v0, e1, e2);
                        if (th > 1e-4f && th < tOut) { tOut = th; best = i; }
                    }
                }
            }
        }
        #pragma unroll
        for (int j = 3; j >= 0; --j) {
            float t = j==0 ? k0 : j==1 ? k1 : j==2 ? k2 : k3;
            int   c = j==0 ? i0 : j==1 ? i1 : j==2 ? i2 : i3;
            int cnt = sel4(ct, c);
            if (t < tOut) {
                if (cnt == -1) st.push(sel4(ch, c), t);
                else if (!leavesNow && cnt >= 0) st.push(leafCode(sel4(ch, c), cnt), t);
            }
        }
    };
    auto testLeaf = [&](int code) {
        int e = -1 - code, first = e >> 6, cnt = e & 63;
        for (int i = first; i < first + cnt; ++i) {
            Vec3 v0, e1, e2; loadTri(tg, i, v0, e1, e2);
            float th = mtTri(ro, rd, v0, e1, e2);
            if (th > 1e-4f && th < tOut) { tOut = th; best = i; }
        }
    };

    if (POST == 0) {
        if (!active) return -1;
        int nidx = 0;
        for (;;) {
            visit(nidx, true);
            for (;;) {
                if (st.top == 0) return best;
                int n; float t; st.pop(n, t);
                if (t < tOut) { nidx = n; break; }
            }
        }
    } else {
        bool done = !active, exhausted = !active, hasP = false;
        int node = active ? 0 : -1, pend = 0; float pendT = 0.f;
        while (__any_sync(FULL_MASK, !done)) {
            for (;;) {
                bool searching = !done && !hasP && !exhausted;
                int nSearch = __popc(__ballot_sync(FULL_MASK, searching));
                // stop early only if some lane holds a leaf to test; otherwise keep searching (else no progress)
                if (nSearch == 0 || (nSearch <= pthresh && __any_sync(FULL_MASK, hasP))) break;
                if (searching) {
                    if (node >= 0) { visit(node, false); node = -1; }
                    else {
                        bool got = false;
                        while (st.top > 0) {
                            int n; float t; st.pop(n, t);
                            if (!(t < tOut)) continue;
                            if (n >= 0) node = n; else { pend = n; pendT = t; hasP = true; }
                            got = true; break;
                        }
                        if (!got) exhausted = true;
                    }
                }
            }
            if (hasP) { hasP = false; if (pendT < tOut) testLeaf(pend); }
            if (exhausted && node < 0) done = true;
        }
        return best;
    }
}

template<int POST, int SS>
__device__ __forceinline__ bool anyHitX(bool active, Vec3 ro, Vec3 rd, Vec3 inv, float tMax,
        const Node4* __restrict__ nodes, const float4* __restrict__ tg,
        int* sN, float* sT, int pthresh)
{
    XStack<SS> st; st.sN = sN; st.sT = sT; st.top = 0;
    bool hit = false;
    auto visit = [&](int nidx, bool leavesNow) -> bool {   // returns true if a leaf test hit (leavesNow only)
        const Node4* nd = nodes + nidx;
        float4 lx = __ldg(&nd->lox), ly = __ldg(&nd->loy), lz = __ldg(&nd->loz);
        float4 hx = __ldg(&nd->hix), hy = __ldg(&nd->hiy), hz = __ldg(&nd->hiz);
        int4   ch = __ldg(&nd->child), ct = __ldg(&nd->cnt);
        float k[4];
        k[0] = slabT(ro,inv, lx.x,ly.x,lz.x, hx.x,hy.x,hz.x, tMax, ct.x);
        k[1] = slabT(ro,inv, lx.y,ly.y,lz.y, hx.y,hy.y,hz.y, tMax, ct.y);
        k[2] = slabT(ro,inv, lx.z,ly.z,lz.z, hx.z,hy.z,hz.z, tMax, ct.z);
        k[3] = slabT(ro,inv, lx.w,ly.w,lz.w, hx.w,hy.w,hz.w, tMax, ct.w);
        if (leavesNow) {
            #pragma unroll
            for (int c = 0; c < 4; ++c) {
                int cnt = sel4(ct, c);
                if (cnt >= 0 && k[c] < T_INF) {
                    int first = sel4(ch, c);
                    for (int i = first; i < first + cnt; ++i) {
                        Vec3 v0, e1, e2; loadTri(tg, i, v0, e1, e2);
                        float th = mtTri(ro, rd, v0, e1, e2);
                        if (th > 1e-4f && th < tMax) return true;
                    }
                }
            }
        }
        #pragma unroll
        for (int c = 0; c < 4; ++c) {
            int cnt = sel4(ct, c);
            if (k[c] < T_INF) {
                if (cnt == -1) st.push(sel4(ch, c), 0.f);
                else if (!leavesNow && cnt >= 0) st.push(leafCode(sel4(ch, c), cnt), 0.f);
            }
        }
        return false;
    };
    auto testLeaf = [&](int code) -> bool {
        int e = -1 - code, first = e >> 6, cnt = e & 63;
        for (int i = first; i < first + cnt; ++i) {
            Vec3 v0, e1, e2; loadTri(tg, i, v0, e1, e2);
            float th = mtTri(ro, rd, v0, e1, e2);
            if (th > 1e-4f && th < tMax) return true;
        }
        return false;
    };

    if (POST == 0) {
        if (!active) return false;
        int nidx = 0;
        for (;;) {
            if (visit(nidx, true)) return true;
            if (st.top == 0) return false;
            float t; st.pop(nidx, t);
        }
    } else {
        bool done = !active, exhausted = !active, hasP = false;
        int node = active ? 0 : -1, pend = 0;
        while (__any_sync(FULL_MASK, !done)) {
            for (;;) {
                bool searching = !done && !hasP && !exhausted;
                int nSearch = __popc(__ballot_sync(FULL_MASK, searching));
                // stop early only if some lane holds a leaf to test; otherwise keep searching (else no progress)
                if (nSearch == 0 || (nSearch <= pthresh && __any_sync(FULL_MASK, hasP))) break;
                if (searching) {
                    if (node >= 0) { visit(node, false); node = -1; }
                    else if (st.top > 0) {
                        int n; float t; st.pop(n, t);
                        if (n >= 0) node = n; else { pend = n; hasP = true; }
                    } else exhausted = true;
                }
            }
            if (hasP) { hasP = false; if (testLeaf(pend)) { hit = true; done = true; } }
            if (!done && exhausted && node < 0) done = true;
        }
        return hit;
    }
}

template<int POST, int SS>
__global__ void LBB kBounceX(BounceArgs A, int bounce, int sample, int pthresh)
{
    __shared__ int   shN[SS > 0 ? SS*BLOCK : 1];
    __shared__ float shT[SS > 0 ? SS*BLOCK : 1];
    const int lane = threadIdx.x & 31;
    const int n = (bounce == 0) ? A.n0 : A.cnt[CNT_RAYS + bounce];
    int* fetch = A.cnt + CNT_FETCHB + bounce;

    for (;;) {
        int base = 0;
        if (lane == 0) base = atomicAdd(fetch, 32);
        base = __shfl_sync(FULL_MASK, base, 0);
        if (base >= n) break;
        const int item = base + lane;
        bool valid = item < n;

        Vec3 ro = {0,0,0}, rd = {0,0,1}, thr = {0,0,0};
        int pixel = 0;
        if (bounce == 0) {
            int tile = item >> 8, l = item & 255;
            int px = (tile % A.tilesX) * 16 + (l & 15);
            int py = (tile / A.tilesX) * 16 + (l >> 4);
            valid = valid && px < A.width && py < A.height;
            pixel = py * A.width + px;
            const float u = (2.0f * (px + 0.5f) / (float)A.width  - 1.0f) * A.aspect * A.tanHalfFov;
            const float v = (1.0f - 2.0f * (py + 0.5f) / (float)A.height) * A.tanHalfFov;
            rd = normalize(A.camF + A.camR * u + A.camU * v);
            ro = A.camPos;
            thr = {1.f, 1.f, 1.f};
        } else if (valid) {
            float4 o = A.inO[item], d = A.inD[item], t = A.inT[item];
            ro = {o.x,o.y,o.z}; rd = {d.x,d.y,d.z}; thr = {t.x,t.y,t.z};
            pixel = __float_as_int(o.w);
        }
        Vec3 invRd = {1.f/rd.x, 1.f/rd.y, 1.f/rd.z};
        float bestT;
        int bestTri = closestHitX<POST,SS>(valid, ro, rd, invRd, A.nodes, A.tg, bestT,
                                           shN + (SS ? threadIdx.x : 0), shT + (SS ? threadIdx.x : 0), pthresh);

        bool  emitL[MAX_LIGHTS] = {false,false,false};
        Vec3  LdirA[MAX_LIGHTS]; float distA[MAX_LIGHTS]; Vec3 cA[MAX_LIGHTS];
        Vec3  Poff = {0,0,0}, nextDir = {0,0,0};
        bool  cont = false;
        if (valid && bestTri >= 0)
            shadeHit(A, bounce, sample, ro, rd, thr, bestTri, bestT, pixel,
                     emitL, LdirA, distA, cA, Poff, nextDir, cont);
        #pragma unroll
        for (int l = 0; l < MAX_LIGHTS; ++l) {
            int j = warpAppend(A.cnt + CNT_SHAD + bounce, emitL[l]);
            if (emitL[l]) {
                A.sqA[j] = make_float4(Poff.x, Poff.y, Poff.z, distA[l]);
                A.sqB[j] = make_float4(LdirA[l].x, LdirA[l].y, LdirA[l].z, __int_as_float(pixel));
                A.sqC[j] = make_float4(cA[l].x, cA[l].y, cA[l].z, 0.f);
            }
        }
        if (bounce != MAX_BOUNCES - 1) {
            int j = warpAppend(A.cnt + CNT_RAYS + bounce + 1, cont);
            if (cont) {
                A.outO[j] = make_float4(Poff.x, Poff.y, Poff.z, __int_as_float(pixel));
                A.outD[j] = make_float4(nextDir.x, nextDir.y, nextDir.z, 0.f);
                A.outT[j] = make_float4(thr.x, thr.y, thr.z, 0.f);
            }
        }
    }
}

template<int POST, int SS>
__global__ void LBS kShadowX(
        const float4* __restrict__ sqA, const float4* __restrict__ sqB, const float4* __restrict__ sqC,
        const Node4* __restrict__ nodes, const float4* __restrict__ tg,
        float* accR, float* accG, float* accB, int* cnt, int bounce, int pthresh)
{
    __shared__ int   shN[SS > 0 ? SS*BLOCK : 1];
    __shared__ float shT[SS > 0 ? SS*BLOCK : 1];
    const int lane = threadIdx.x & 31;
    const int n = cnt[CNT_SHAD + bounce];
    int* fetch = cnt + CNT_FETCHS + bounce;
    for (;;) {
        int base = 0;
        if (lane == 0) base = atomicAdd(fetch, 32);
        base = __shfl_sync(FULL_MASK, base, 0);
        if (base >= n) break;
        int i = base + lane;
        bool valid = i < n;
        float4 a = make_float4(0,0,0,0), b = make_float4(0,0,1,0);
        if (valid) { a = sqA[i]; b = sqB[i]; }
        Vec3 ro  = {a.x, a.y, a.z};
        Vec3 rd  = {b.x, b.y, b.z};
        Vec3 inv = {1.f/rd.x, 1.f/rd.y, 1.f/rd.z};
        bool hit = anyHitX<POST,SS>(valid, ro, rd, inv, a.w, nodes, tg,
                                    shN + (SS ? threadIdx.x : 0), shT + (SS ? threadIdx.x : 0), pthresh);
        if (valid && !hit) {
            float4 c = sqC[i];
            int p = __float_as_int(b.w);
            atomicAdd(&accR[p], c.x);
            atomicAdd(&accG[p], c.y);
            atomicAdd(&accB[p], c.z);
        }
    }
}

#ifndef __CUDACC_RTC__

// ---------------- host: loaders copied from raytracer.cu ----------------

static bool loadScene(const std::string& path, std::vector<float>& out, int& n)
{
    FILE* fp = std::fopen(path.c_str(),"r");
    if (!fp){ std::perror(path.c_str()); return false; }
    if (std::fscanf(fp,"%d",&n)!=1){ std::fclose(fp); return false; }
    out.resize((size_t)n*14);
    int ch;
    while ((ch = std::fgetc(fp)) != EOF && ch != '\n') {}
    char line[1024];
    for (int i = 0; i < n; ++i) {
        if (!std::fgets(line, sizeof line, fp)) { std::fclose(fp); return false; }
        float* t = out.data() + (size_t)i*14;
        float metal = 0.0f, rough = 1.0f;
        int got = std::sscanf(line, "%f %f %f %f %f %f %f %f %f %f %f %f %f %f",
                              t+0,t+1,t+2,t+3,t+4,t+5,t+6,t+7,t+8,t+9,t+10,t+11,
                              &rough, &metal);
        if (got < 12) {
            std::fprintf(stderr, "[host] scene.txt: triangle %d has only %d floats (need 12+)\n", i, got);
            std::fclose(fp);
            return false;
        }
        t[12] = metal;
        t[13] = rough;
    }
    std::fclose(fp);
    std::printf("[host] loaded %d triangles (14 floats each: pos9 + col3 + metallic + roughness)\n",n);
    return true;
}

static bool loadBVH4(const std::string& path,
                     std::vector<float>& bounds, std::vector<int>& meta, int& numNodes)
{
    FILE* fp = std::fopen(path.c_str(),"r");
    if (!fp){ std::perror(path.c_str()); return false; }
    if (std::fscanf(fp,"%d",&numNodes)!=1){ std::fclose(fp); return false; }
    bounds.resize((size_t)numNodes*24);
    meta.resize((size_t)numNodes*13);
    for (int i=0;i<numNodes;++i){
        int nc;
        if (std::fscanf(fp,"%d",&nc)!=1){ std::fclose(fp); return false; }
        meta[(size_t)i*13] = nc;
        for (int c=0;c<4;++c){
            float* b = bounds.data()+(size_t)i*24+c*6;
            int*   m = meta.data()+(size_t)i*13+1+c*3;
            if (std::fscanf(fp,"%f%f%f%f%f%f%d%d%d",
                            b+0,b+1,b+2,b+3,b+4,b+5,m+0,m+1,m+2)!=9)
            { std::fclose(fp); return false; }
        }
    }
    std::fclose(fp);
    std::printf("[host] loaded %d BVH4 nodes\n",numNodes);
    return true;
}

struct Camera { Vec3 pos,dir,up; float fov; int W,H; };

static bool writePPM(const std::string& path, const std::vector<uchar3>& img, int W, int H)
{
    FILE* fp = std::fopen(path.c_str(),"wb");
    if (!fp){ std::perror(path.c_str()); return false; }
    std::fprintf(fp,"P6\n%d %d\n255\n",W,H);
    std::fwrite(img.data(),3,(size_t)W*H,fp);
    std::fclose(fp);
    std::printf("[host] wrote %s (%dx%d)\n",path.c_str(),W,H);
    return true;
}


static long long compareRef(const std::string& path, const std::vector<uchar3>& img, int W, int H, bool verbose)
{
    FILE* fp = std::fopen(path.c_str(),"rb");
    if (!fp){ std::printf("[cmp] cannot open %s\n", path.c_str()); return -1; }
    int w=0,h=0,mx=0; char magic[3]={0};
    if (std::fscanf(fp,"%2s %d %d %d",magic,&w,&h,&mx)!=4 || w!=W || h!=H){ std::printf("[cmp] header mismatch\n"); std::fclose(fp); return -1; }
    std::fgetc(fp);
    std::vector<unsigned char> ref((size_t)W*H*3);
    size_t got = std::fread(ref.data(),1,ref.size(),fp); std::fclose(fp);
    if (got != ref.size()){ std::printf("[cmp] short read\n"); return -1; }
    const unsigned char* a = (const unsigned char*)img.data();
    long long diffPix = 0, diffBytes = 0, sumAbs = 0; int maxAbs = 0;
    for (size_t p = 0; p < (size_t)W*H; ++p) {
        bool d = false;
        for (int c = 0; c < 3; ++c) {
            int x = (int)a[p*3+c] - (int)ref[p*3+c];
            if (x) { d = true; ++diffBytes; int ax = x<0?-x:x; sumAbs += ax; if (ax>maxAbs) maxAbs=ax; }
        }
        diffPix += d;
    }
    if (verbose)
        std::printf("[cmp] vs %s: %lld of %d pixels differ (%lld channel bytes, max |diff| %d, sum |diff| %lld)\n",
                    path.c_str(), diffPix, W*H, diffBytes, maxAbs, sumAbs);
    return diffPix;
}

// ---------------- device-side scene (one per BVH) ----------------
struct Scene {
    Node4* nodes = nullptr; float4* tg = nullptr; float4* tm = nullptr; float* trough = nullptr;
    int numNodes = 0;
};

static Scene uploadScene(const std::vector<Node4>& nodes, const std::vector<float>& tris, int numTris,
                         const std::vector<int>* perm)
{
    // perm[p] = original triangle stored at position p (nullptr: identity)
    std::vector<float4> tg((size_t)numTris*3), tm(numTris);
    std::vector<float>  trough(numTris);
    for (int p = 0; p < numTris; ++p) {
        int i = perm ? (*perm)[p] : p;
        const float* t = tris.data() + (size_t)i*14;
        // e1 = v1 - v0, e2 = v2 - v0: one IEEE single subtraction each, same as on the device
        volatile float e1x = t[3]-t[0], e1y = t[4]-t[1], e1z = t[5]-t[2];
        volatile float e2x = t[6]-t[0], e2y = t[7]-t[1], e2z = t[8]-t[2];
        tg[(size_t)p*3+0] = make_float4(t[0], t[1], t[2], 0.f);
        tg[(size_t)p*3+1] = make_float4(e1x, e1y, e1z, 0.f);
        tg[(size_t)p*3+2] = make_float4(e2x, e2y, e2z, 0.f);
        tm[p] = make_float4(t[9], t[10], t[11], t[12]);
        trough[p] = t[13];
    }
    Scene S; S.numNodes = (int)nodes.size();
    CUDA_CHECK(cudaMalloc(&S.nodes,  sizeof(Node4)*nodes.size()));
    CUDA_CHECK(cudaMalloc(&S.tg,     sizeof(float4)*tg.size()));
    CUDA_CHECK(cudaMalloc(&S.tm,     sizeof(float4)*tm.size()));
    CUDA_CHECK(cudaMalloc(&S.trough, sizeof(float)*trough.size()));
    CUDA_CHECK(cudaMemcpy(S.nodes, nodes.data(), sizeof(Node4)*nodes.size(), cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMemcpy(S.tg, tg.data(), sizeof(float4)*tg.size(), cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMemcpy(S.tm, tm.data(), sizeof(float4)*tm.size(), cudaMemcpyHostToDevice));
    CUDA_CHECK(cudaMemcpy(S.trough, trough.data(), sizeof(float)*trough.size(), cudaMemcpyHostToDevice));
    return S;
}

static void setNode(Node4& n, const float lo[3][4], const float hi[3][4], const int cv[4], const int ct[4])
{
    n.lox = make_float4(lo[0][0],lo[0][1],lo[0][2],lo[0][3]);
    n.loy = make_float4(lo[1][0],lo[1][1],lo[1][2],lo[1][3]);
    n.loz = make_float4(lo[2][0],lo[2][1],lo[2][2],lo[2][3]);
    n.hix = make_float4(hi[0][0],hi[0][1],hi[0][2],hi[0][3]);
    n.hiy = make_float4(hi[1][0],hi[1][1],hi[1][2],hi[1][3]);
    n.hiz = make_float4(hi[2][0],hi[2][1],hi[2][2],hi[2][3]);
    n.child = make_int4(cv[0],cv[1],cv[2],cv[3]);
    n.cnt   = make_int4(ct[0],ct[1],ct[2],ct[3]);
}

static std::vector<Node4> draemNodes(const std::vector<float>& bvh4Bounds, const std::vector<int>& bvh4Meta, int numNodes)
{
    std::vector<Node4> nodes(numNodes);
    for (int i = 0; i < numNodes; ++i) {
        int nc = bvh4Meta[(size_t)i*13];
        float lo[3][4], hi[3][4]; int chv[4], ctv[4];
        for (int c = 0; c < 4; ++c) {
            const float* b = bvh4Bounds.data() + (size_t)i*24 + c*6;
            const int*   m = bvh4Meta.data()   + (size_t)i*13 + 1 + c*3;
            bool v = c < nc;
            for (int a = 0; a < 3; ++a) { lo[a][c] = v ? b[a] : 0.f; hi[a][c] = v ? b[3+a] : 0.f; }
            chv[c] = v ? m[0] : 0;
            ctv[c] = !v ? -2 : (m[2] ? m[1] : -1);
        }
        setNode(nodes[i], lo, hi, chv, ctv);
    }
    return nodes;
}

// ---------------- binned SAH BVH2 -> BVH4 (host) ----------------
struct B2 { float lo[3], hi[3]; int l, r, first, count; };

static inline float halfArea(const float* lo, const float* hi)
{
    float dx = std::max(hi[0]-lo[0], 0.f), dy = std::max(hi[1]-lo[1], 0.f), dz = std::max(hi[2]-lo[2], 0.f);
    return dx*dy + dy*dz + dz*dx;
}

static void buildSAH(const std::vector<float>& tris, int N, int maxLeaf, double ct, std::vector<B2>& nodes, std::vector<int>& idx)
{
    std::vector<float> blo((size_t)3*N), bhi((size_t)3*N), cen((size_t)3*N);
    for (int i = 0; i < N; ++i) {
        const float* t = tris.data() + (size_t)i*14;
        for (int a = 0; a < 3; ++a) {
            float lo = std::min(t[a], std::min(t[3+a], t[6+a]));
            float hi = std::max(t[a], std::max(t[3+a], t[6+a]));
            blo[(size_t)i*3+a] = lo; bhi[(size_t)i*3+a] = hi;
            cen[(size_t)i*3+a] = 0.5f*lo + 0.5f*hi;
        }
    }
    idx.resize(N);
    for (int i = 0; i < N; ++i) idx[i] = i;
    nodes.clear(); nodes.reserve((size_t)2*N);
    nodes.push_back(B2{});
    struct Task { int node, b, e; };
    std::vector<Task> st; st.push_back({0, 0, N});
    const int NB = 16;
    while (!st.empty()) {
        Task t = st.back(); st.pop_back();
        int b = t.b, e = t.e, n = e - b;
        float lo[3] = {FLT_MAX,FLT_MAX,FLT_MAX}, hi[3] = {-FLT_MAX,-FLT_MAX,-FLT_MAX};
        float clo[3] = {FLT_MAX,FLT_MAX,FLT_MAX}, chi[3] = {-FLT_MAX,-FLT_MAX,-FLT_MAX};
        for (int k = b; k < e; ++k) {
            int i = idx[k];
            for (int a = 0; a < 3; ++a) {
                lo[a] = std::min(lo[a], blo[(size_t)i*3+a]); hi[a] = std::max(hi[a], bhi[(size_t)i*3+a]);
                clo[a] = std::min(clo[a], cen[(size_t)i*3+a]); chi[a] = std::max(chi[a], cen[(size_t)i*3+a]);
            }
        }
        for (int a = 0; a < 3; ++a) { nodes[t.node].lo[a] = lo[a]; nodes[t.node].hi[a] = hi[a]; }
        auto leaf = [&]() { nodes[t.node].l = nodes[t.node].r = -1; nodes[t.node].first = b; nodes[t.node].count = n; };
        if (n <= 1) { leaf(); continue; }

        double bestCost = 1e300; int bestAxis = -1, bestBin = -1;
        for (int a = 0; a < 3; ++a) {
            float ext = chi[a] - clo[a];
            if (!(ext > 0.f)) continue;
            int   cnt[NB] = {0};
            float bl[NB][3], bh[NB][3];
            for (int k = 0; k < NB; ++k) for (int q = 0; q < 3; ++q) { bl[k][q] = FLT_MAX; bh[k][q] = -FLT_MAX; }
            float scale = (float)NB / ext;
            for (int k = b; k < e; ++k) {
                int i = idx[k];
                int bi = (int)((cen[(size_t)i*3+a] - clo[a]) * scale); if (bi >= NB) bi = NB-1; if (bi < 0) bi = 0;
                ++cnt[bi];
                for (int q = 0; q < 3; ++q) { bl[bi][q] = std::min(bl[bi][q], blo[(size_t)i*3+q]); bh[bi][q] = std::max(bh[bi][q], bhi[(size_t)i*3+q]); }
            }
            double areaL[NB], areaR[NB]; int cL[NB], cR[NB];
            float rl[3] = {FLT_MAX,FLT_MAX,FLT_MAX}, rh[3] = {-FLT_MAX,-FLT_MAX,-FLT_MAX}; int rc = 0;
            for (int k = 0; k < NB; ++k) {
                rc += cnt[k]; for (int q = 0; q < 3; ++q) { rl[q] = std::min(rl[q], bl[k][q]); rh[q] = std::max(rh[q], bh[k][q]); }
                cL[k] = rc; areaL[k] = rc ? halfArea(rl, rh) : 0.0;
            }
            for (int q = 0; q < 3; ++q) { rl[q] = FLT_MAX; rh[q] = -FLT_MAX; } rc = 0;
            for (int k = NB-1; k >= 0; --k) {
                rc += cnt[k]; for (int q = 0; q < 3; ++q) { rl[q] = std::min(rl[q], bl[k][q]); rh[q] = std::max(rh[q], bh[k][q]); }
                cR[k] = rc; areaR[k] = rc ? halfArea(rl, rh) : 0.0;
            }
            for (int k = 0; k < NB-1; ++k) {
                if (cL[k] == 0 || cR[k+1] == 0) continue;
                double c = areaL[k]*cL[k] + areaR[k+1]*cR[k+1];
                if (c < bestCost) { bestCost = c; bestAxis = a; bestBin = k; }
            }
        }
        double pa = halfArea(lo, hi);
        double splitCost = (bestAxis >= 0 && pa > 0.0) ? ct + bestCost / pa : 1e300;
        if (n <= maxLeaf && (double)n <= splitCost) { leaf(); continue; }

        int m = b;
        if (bestAxis >= 0) {
            float ext = chi[bestAxis] - clo[bestAxis], scale = (float)NB / ext;
            int a = bestAxis;
            m = (int)(std::partition(idx.begin()+b, idx.begin()+e, [&](int i){
                    int bi = (int)((cen[(size_t)i*3+a] - clo[a]) * scale); if (bi >= NB) bi = NB-1; if (bi < 0) bi = 0;
                    return bi <= bestBin; }) - idx.begin());
        }
        if (m == b || m == e) {   // degenerate: object median on the widest centroid axis
            int a = 0; for (int q = 1; q < 3; ++q) if (chi[q]-clo[q] > chi[a]-clo[a]) a = q;
            m = b + n/2;
            std::nth_element(idx.begin()+b, idx.begin()+m, idx.begin()+e,
                             [&](int x, int y){ return cen[(size_t)x*3+a] < cen[(size_t)y*3+a]; });
        }
        int L = (int)nodes.size(); nodes.push_back(B2{}); int R = (int)nodes.size(); nodes.push_back(B2{});
        nodes[t.node].l = L; nodes[t.node].r = R; nodes[t.node].first = 0; nodes[t.node].count = 0;
        st.push_back({R, m, e}); st.push_back({L, b, m});
    }
}

struct CollapseStats { int maxDepth = 0, maxStack = 0, maxStackAll = 0, leaves = 0; long long leafTris = 0; int fan[5] = {0,0,0,0,0}; };

static int collapse4(const std::vector<B2>& b2, int n, std::vector<Node4>& out, int depth, int stackSoFar, int stackAllSoFar, CollapseStats& S)
{
    int ch[4]; int k = 0; ch[k++] = b2[n].l; ch[k++] = b2[n].r;
    while (k < 4) {
        int bi = -1; float ba = -1.f;
        for (int j = 0; j < k; ++j) { int c = ch[j]; if (b2[c].count == 0) { float a = halfArea(b2[c].lo, b2[c].hi); if (a > ba) { ba = a; bi = j; } } }
        if (bi < 0) break;
        int c = ch[bi]; ch[bi] = b2[c].l; ch[k++] = b2[c].r;
    }
    int id = (int)out.size(); out.push_back(Node4{});
    S.fan[k]++; S.maxDepth = std::max(S.maxDepth, depth);
    int internal = 0; for (int j = 0; j < k; ++j) if (b2[ch[j]].count == 0) ++internal;
    int stackHere = stackSoFar + internal;           // worst case: all internal children pushed
    S.maxStack = std::max(S.maxStack, stackHere);
    int stackAllHere = stackAllSoFar + k;               // postponed-leaf kernels push leaves too
    S.maxStackAll = std::max(S.maxStackAll, stackAllHere);
    float lo[3][4] = {{0}}, hi[3][4] = {{0}}; int cv[4] = {0,0,0,0}, ct[4] = {-2,-2,-2,-2};
    for (int j = 0; j < k; ++j) {
        int c = ch[j];
        for (int a = 0; a < 3; ++a) { lo[a][j] = b2[c].lo[a]; hi[a][j] = b2[c].hi[a]; }
        if (b2[c].count > 0) { cv[j] = b2[c].first; ct[j] = b2[c].count; S.leaves++; S.leafTris += b2[c].count; }
        else { ct[j] = -1; cv[j] = collapse4(b2, c, out, depth+1, stackHere - 1, stackAllHere - 1, S); }
    }
    setNode(out[id], lo, hi, cv, ct);
    return id;
}

// ---------------- benchmark configs ----------------
struct Cfg {
    std::string name;
    std::string bvh = "draem";    // draem | sah
    int leaf = 4;                 // SAH max leaf size
    double ct = 1.0;              // SAH traversal cost relative to one triangle test
    std::string kernel = "wave";  // wave | refill
    std::string mode = "queue";   // wave only: inline | queue | sorted
    int post = 0, ss = 0, pt = 0;  // wavex: postpone leaves, shared-memory stack entries (0/4/8), postpone threshold
    int step = 4, refill = 16;    // refill kernels: node visits per round, refill when >= this many lanes idle
    int block = 256;
    int frames = 4;
};

static Cfg parseCfg(const std::string& s)
{
    Cfg c; c.name = s;
    size_t p = 0;
    while (p < s.size()) {
        size_t q = s.find(',', p); if (q == std::string::npos) q = s.size();
        std::string kv = s.substr(p, q-p); p = q+1;
        size_t e = kv.find('='); if (e == std::string::npos) continue;
        std::string k = kv.substr(0,e), v = kv.substr(e+1);
        if (k=="bvh") c.bvh=v; else if (k=="leaf") c.leaf=std::atoi(v.c_str()); else if (k=="ct") c.ct=std::atof(v.c_str());
        else if (k=="kernel") c.kernel=v; else if (k=="mode") c.mode=v;
        else if (k=="step") c.step=std::atoi(v.c_str()); else if (k=="refill") c.refill=std::atoi(v.c_str());
        else if (k=="block") c.block=std::atoi(v.c_str()); else if (k=="post") c.post=std::atoi(v.c_str()); else if (k=="ss") c.ss=std::atoi(v.c_str()); else if (k=="pt") c.pt=std::atoi(v.c_str()); else if (k=="frames") c.frames=std::atoi(v.c_str());
    }
    if (c.block > BLOCK) c.block = BLOCK;
    if (c.refill < 1) c.refill = 1; if (c.refill > 32) c.refill = 32;
    if (c.step < 1) c.step = 1;
    if (c.ss != 0 && c.ss != 4 && c.ss != 8) c.ss = 0;
    if (c.post) c.post = 1;
    return c;
}

template<int P, int SS> static int occX(int blk, bool shadow) {
    int nb = 0;
    if (shadow) CUDA_CHECK(cudaOccupancyMaxActiveBlocksPerMultiprocessor(&nb, kShadowX<P,SS>, blk, 0));
    else        CUDA_CHECK(cudaOccupancyMaxActiveBlocksPerMultiprocessor(&nb, kBounceX<P,SS>, blk, 0));
    return nb;
}
static int occXd(int post, int ss, int blk, bool shadow) {
    if (post) return ss==8 ? occX<1,8>(blk,shadow) : ss==4 ? occX<1,4>(blk,shadow) : occX<1,0>(blk,shadow);
    return ss==8 ? occX<0,8>(blk,shadow) : ss==4 ? occX<0,4>(blk,shadow) : occX<0,0>(blk,shadow);
}
#define LAUNCH_X(P,SS) { kBounceX<P,SS><<<gB, blk>>>(A, b, s, pt); CUDA_CHECK(cudaGetLastError()); \
    kShadowX<P,SS><<<gS, blk>>>(A.sqA, A.sqB, A.sqC, A.nodes, A.tg, A.accR, A.accG, A.accB, A.cnt, b, pt); CUDA_CHECK(cudaGetLastError()); }
static void launchX(int post, int ss, int gB, int gS, int blk, const BounceArgs& A, int b, int s, int pt) {
    if (post) { if (ss==8) LAUNCH_X(1,8) else if (ss==4) LAUNCH_X(1,4) else LAUNCH_X(1,0) }
    else      { if (ss==8) LAUNCH_X(0,8) else if (ss==4) LAUNCH_X(0,4) else LAUNCH_X(0,0) }
}

int main(int argc, char** argv)
{
    std::string refPath, outPath = "output.ppm";
    std::vector<Cfg> cfgs;
    std::vector<std::string> positional;
    for (int i=1;i<argc;++i){
        std::string a=argv[i];
        if (a=="--cfg"&&i+1<argc) cfgs.push_back(parseCfg(argv[++i]));
        else if (a=="--ref"&&i+1<argc) refPath = argv[++i];
        else if (a=="--spp"||a=="--frames"||a=="--mode") { ++i; }   // legacy flags: use --cfg instead
        else positional.push_back(a);
    }
    if (cfgs.empty()) cfgs.push_back(parseCfg("bvh=sah,kernel=wave,mode=queue"));
    auto pos_or=[&](size_t i,const char* d){ return i<positional.size()?positional[i]:std::string(d); };
    std::string scenePath  = pos_or(0,"scene_draem.txt");
    std::string bvhPath    = pos_or(2,"bvh4_draem.txt");
    outPath                = pos_or(4,"output.ppm");
    const int spp = 1;

    std::vector<float> tris;       int numTris  = 0;
    std::vector<float> bvh4Bounds; int numNodes = 0;
    std::vector<int>   bvh4Meta;
    if (!loadScene(scenePath, tris, numTris)) return 1;
    if (!loadBVH4(bvhPath, bvh4Bounds, bvh4Meta, numNodes)) return 1;

    // camera and lights: same hardcoded values as raytracer.cu (DRAEM firmware)
    Camera cam;
    cam.pos = {569.f, 159.f, -839.f};
    cam.dir = {0.6293580532073975f, -0.5691384673118591f, 0.5293084979057312f};
    cam.up  = {0.f, 1.f, 0.f};
    cam.fov = 90.f;
    cam.W = 2560; cam.H = 1440;
    const float kLights[MAX_LIGHTS * 7] = {
        650.f, 140.f, -700.f,  1.f, 0.f, 0.f, 1.f,
        500.f, 140.f, -800.f,  0.f, 1.f, 0.f, 1.f,
        820.f, 140.f, -600.f,  0.f, 0.f, 1.f, 1.f };
    std::vector<float> lightFlat(kLights, kLights + MAX_LIGHTS * 7);
    int numLights = MAX_LIGHTS;
    CUDA_CHECK(cudaMemcpyToSymbol(cLightData,lightFlat.data(),sizeof(float)*lightFlat.size()));
    CUDA_CHECK(cudaMemcpyToSymbol(cNumLights,&numLights,sizeof(int)));

    int W=cam.W, H=cam.H, numPixels=W*H;
    Vec3 F = normalize(cam.dir);
    Vec3 R = normalize(cross(F, normalize(cam.up)));
    Vec3 U = cross(R,F);
    float tanHalfFov = std::tan(cam.fov*0.5f*3.14159265358979323846f/180.f);
    float aspect = (float)W/(float)H;

    // scenes are built on first use
    bool haveDraem = false; Scene draem;
    struct SahKey { int leaf; double ct; Scene s; };
    std::vector<SahKey> sahScenes;
    auto getScene = [&](const Cfg& c) -> Scene {
        if (c.bvh != "sah") {
            if (!haveDraem) { draem = uploadScene(draemNodes(bvh4Bounds, bvh4Meta, numNodes), tris, numTris, nullptr); haveDraem = true; }
            return draem;
        }
        for (auto& p : sahScenes) if (p.leaf == c.leaf && p.ct == c.ct) return p.s;
        auto t0 = std::chrono::steady_clock::now();
        std::vector<B2> b2; std::vector<int> perm;
        buildSAH(tris, numTris, c.leaf, c.ct, b2, perm);
        std::vector<Node4> n4; CollapseStats S;
        n4.reserve(b2.size()/2);
        collapse4(b2, 0, n4, 0, 0, 0, S);
        double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
        std::printf("[bvh] SAH ct=%.1f leaf<=%d: %zu BVH2 nodes -> %zu BVH4 nodes (fanout 2/3/4: %d/%d/%d), %d leaves, %.2f tris/leaf, max depth %d, worst stack %d (%d with leaves), built in %.0f ms\n",
                    c.ct, c.leaf, b2.size(), n4.size(), S.fan[2], S.fan[3], S.fan[4], S.leaves, (double)S.leafTris/S.leaves, S.maxDepth, S.maxStack, S.maxStackAll, ms);
        if (S.maxStackAll > STKX) std::printf("[bvh] WARNING: worst-case stack with leaves %d > %d\n", S.maxStackAll, STKX);
        if (S.maxStack > BVH4_STACK_SIZE) std::printf("[bvh] WARNING: worst-case stack %d > %d\n", S.maxStack, BVH4_STACK_SIZE);
        Scene sc = uploadScene(n4, tris, numTris, &perm);
        sahScenes.push_back({c.leaf, c.ct, sc});
        return sc;
    };

    float *dAccumR=nullptr, *dAccumG=nullptr, *dAccumB=nullptr;
    CUDA_CHECK(cudaMalloc(&dAccumR, sizeof(float)*numPixels));
    CUDA_CHECK(cudaMalloc(&dAccumG, sizeof(float)*numPixels));
    CUDA_CHECK(cudaMalloc(&dAccumB, sizeof(float)*numPixels));
    float4* dRay[2][3];
    for (int q = 0; q < 2; ++q) for (int k = 0; k < 3; ++k) CUDA_CHECK(cudaMalloc(&dRay[q][k], sizeof(float4)*numPixels));
    int* dCnt = nullptr;
    CUDA_CHECK(cudaMalloc(&dCnt, sizeof(int)*CNT_TOTAL));
    int sqMax = numPixels * MAX_LIGHTS;
    float4 *dSqA=nullptr, *dSqB=nullptr, *dSqC=nullptr;
    CUDA_CHECK(cudaMalloc(&dSqA, sizeof(float4)*sqMax));
    CUDA_CHECK(cudaMalloc(&dSqB, sizeof(float4)*sqMax));
    CUDA_CHECK(cudaMalloc(&dSqC, sizeof(float4)*sqMax));
    uint32_t *dKeysIn=nullptr, *dKeysOut=nullptr; int *dIdxIn=nullptr, *dIdxOut=nullptr;
    void* dSortTemp = nullptr; size_t sortTempBytes = 0;
    bool anySorted = false; for (auto& c : cfgs) if (c.kernel=="wave" && c.mode=="sorted") anySorted = true;
    if (anySorted) {
        CUDA_CHECK(cudaMalloc(&dKeysIn,  sizeof(uint32_t)*sqMax));
        CUDA_CHECK(cudaMalloc(&dKeysOut, sizeof(uint32_t)*sqMax));
        CUDA_CHECK(cudaMalloc(&dIdxIn,   sizeof(int)*sqMax));
        CUDA_CHECK(cudaMalloc(&dIdxOut,  sizeof(int)*sqMax));
        cub::DoubleBuffer<uint32_t> k(dKeysIn, dKeysOut); cub::DoubleBuffer<int> v(dIdxIn, dIdxOut);
        CUDA_CHECK(cub::DeviceRadixSort::SortPairs(dSortTemp, sortTempBytes, k, v, sqMax, 0, 30));
        CUDA_CHECK(cudaMalloc(&dSortTemp, sortTempBytes));
    }
    uchar3 *dImg = nullptr;
    CUDA_CHECK(cudaMalloc(&dImg, sizeof(uchar3)*numPixels));

    float3 sceneMin = {FLT_MAX, FLT_MAX, FLT_MAX};
    float3 sceneMax = {-FLT_MAX, -FLT_MAX, -FLT_MAX};
    for (int i = 0; i < numTris; ++i) {
        const float* t = tris.data() + (size_t)i*14;
        for (int v = 0; v < 3; ++v) {
            sceneMin.x = std::min(sceneMin.x, t[v*3+0]); sceneMin.y = std::min(sceneMin.y, t[v*3+1]); sceneMin.z = std::min(sceneMin.z, t[v*3+2]);
            sceneMax.x = std::max(sceneMax.x, t[v*3+0]); sceneMax.y = std::max(sceneMax.y, t[v*3+1]); sceneMax.z = std::max(sceneMax.z, t[v*3+2]);
        }
    }
    float3 sceneExtentInv = {
        1.f / std::max(sceneMax.x - sceneMin.x, 1e-6f),
        1.f / std::max(sceneMax.y - sceneMin.y, 1e-6f),
        1.f / std::max(sceneMax.z - sceneMin.z, 1e-6f)
    };

    int dev = 0, numSM = 0; CUDA_CHECK(cudaGetDevice(&dev));
    CUDA_CHECK(cudaDeviceGetAttribute(&numSM, cudaDevAttrMultiProcessorCount, dev));
    cudaFuncAttributes fa;
    CUDA_CHECK(cudaFuncGetAttributes(&fa, kBounce<0>));     std::printf("[regs] kBounce<inline> %d, local %zu B\n", fa.numRegs, fa.localSizeBytes);
    CUDA_CHECK(cudaFuncGetAttributes(&fa, kBounce<1>));     std::printf("[regs] kBounce<queue> %d, local %zu B\n", fa.numRegs, fa.localSizeBytes);
    CUDA_CHECK(cudaFuncGetAttributes(&fa, kShadowQ<false>)); std::printf("[regs] kShadowQ %d, local %zu B\n", fa.numRegs, fa.localSizeBytes);
    CUDA_CHECK(cudaFuncGetAttributes(&fa, kBounceRefill));  std::printf("[regs] kBounceRefill %d, local %zu B\n", fa.numRegs, fa.localSizeBytes);
    CUDA_CHECK(cudaFuncGetAttributes(&fa, kShadowRefill));  std::printf("[regs] kShadowRefill %d, local %zu B\n", fa.numRegs, fa.localSizeBytes);

    cudaEvent_t e0, e1;
    cudaEventCreate(&e0); cudaEventCreate(&e1);
    std::vector<uchar3> img(numPixels);
    long long rpp = (long long)(MAX_BOUNCES + MAX_BOUNCES * numLights) * spp;
    const double nominalRays = (double)numPixels * rpp;

    std::printf("[build] LB_B=%d LB_S=%d\n", LB_B, LB_S);
    std::printf("[sum] %-60s %9s %9s %8s %s\n", "config", "ms", "Mrays/s", "diffpx", "rays/bounce | shadows/bounce");
    std::vector<std::string> summary;
    for (size_t ci = 0; ci < cfgs.size(); ++ci) {
        const Cfg& c = cfgs[ci];
        Scene sc = getScene(c);
        bool refill = c.kernel == "refill";
        bool wavex  = c.kernel == "wavex";
        int mode = c.mode=="inline" ? 0 : c.mode=="sorted" ? 2 : 1;
        if (refill) mode = 1;

        int nbB = 0, nbS = 0;
        if (wavex) {
            nbB = occXd(c.post, c.ss, c.block, false);
            nbS = occXd(c.post, c.ss, c.block, true);
        } else if (refill) {
            CUDA_CHECK(cudaOccupancyMaxActiveBlocksPerMultiprocessor(&nbB, kBounceRefill, c.block, 0));
            CUDA_CHECK(cudaOccupancyMaxActiveBlocksPerMultiprocessor(&nbS, kShadowRefill, c.block, 0));
        } else {
            if (mode == 0) CUDA_CHECK(cudaOccupancyMaxActiveBlocksPerMultiprocessor(&nbB, kBounce<0>, c.block, 0));
            else           CUDA_CHECK(cudaOccupancyMaxActiveBlocksPerMultiprocessor(&nbB, kBounce<1>, c.block, 0));
            if (mode == 2) CUDA_CHECK(cudaOccupancyMaxActiveBlocksPerMultiprocessor(&nbS, kShadowQ<true>, c.block, 0));
            else           CUDA_CHECK(cudaOccupancyMaxActiveBlocksPerMultiprocessor(&nbS, kShadowQ<false>, c.block, 0));
        }
        int gridB = nbB * numSM, gridS = nbS * numSM;

        BounceArgs A;
        A.nodes = sc.nodes; A.tg = sc.tg; A.tm = sc.tm; A.trough = sc.trough;
        A.sqA = dSqA; A.sqB = dSqB; A.sqC = dSqC;
        A.accR = dAccumR; A.accG = dAccumG; A.accB = dAccumB;
        A.cnt = dCnt;
        A.camPos = cam.pos; A.camF = F; A.camR = R; A.camU = U;
        A.tanHalfFov = tanHalfFov; A.aspect = aspect;
        A.width = W; A.height = H; A.tilesX = (W+15)/16;
        A.n0 = ((W+15)/16) * ((H+15)/16) * 256;
        A.skipZero = 0;

        double sumSteady = 0.0; int nSteady = 0; float first = 0.f;
        for (int f = 0; f < c.frames; ++f) {
            CUDA_CHECK(cudaMemset(dAccumR, 0, sizeof(float)*numPixels));
            CUDA_CHECK(cudaMemset(dAccumG, 0, sizeof(float)*numPixels));
            CUDA_CHECK(cudaMemset(dAccumB, 0, sizeof(float)*numPixels));
            cudaEventRecord(e0);
            for (int s = 0; s < spp; ++s) {
                CUDA_CHECK(cudaMemsetAsync(dCnt, 0, sizeof(int)*CNT_TOTAL));
                for (int b = 0; b < MAX_BOUNCES; ++b) {
                    A.inO  = dRay[b&1][0];     A.inD  = dRay[b&1][1];     A.inT  = dRay[b&1][2];
                    A.outO = dRay[(b+1)&1][0]; A.outD = dRay[(b+1)&1][1]; A.outT = dRay[(b+1)&1][2];
                    if (wavex) { launchX(c.post, c.ss, gridB, gridS, c.block, A, b, s, c.pt); continue; }
                    if (refill) {
                        kBounceRefill<<<gridB, c.block>>>(A, b, s, c.step, c.refill);
                        CUDA_CHECK(cudaGetLastError());
                        kShadowRefill<<<gridS, c.block>>>(dSqA, dSqB, dSqC, sc.nodes, sc.tg, dAccumR, dAccumG, dAccumB, dCnt, b, c.step, c.refill);
                        CUDA_CHECK(cudaGetLastError());
                        continue;
                    }
                    if (mode == 0) kBounce<0><<<gridB, c.block>>>(A, b, s);
                    else           kBounce<1><<<gridB, c.block>>>(A, b, s);
                    CUDA_CHECK(cudaGetLastError());
                    if (mode == 1) {
                        kShadowQ<false><<<gridS, c.block>>>(dSqA, dSqB, dSqC, nullptr, sc.nodes, sc.tg, dAccumR, dAccumG, dAccumB, dCnt, b);
                        CUDA_CHECK(cudaGetLastError());
                    } else if (mode == 2) {
                        int nS = 0;
                        CUDA_CHECK(cudaMemcpy(&nS, dCnt + CNT_SHAD + b, sizeof(int), cudaMemcpyDeviceToHost));
                        if (nS > 0) {
                            cub::DoubleBuffer<uint32_t> k(dKeysIn, dKeysOut); cub::DoubleBuffer<int> v(dIdxIn, dIdxOut);
                            kMortonKeysQ<<<(nS+BLOCK-1)/BLOCK, BLOCK>>>(dSqA, dCnt, b, sceneMin, sceneExtentInv, k.Current(), v.Current());
                            CUDA_CHECK(cudaGetLastError());
                            CUDA_CHECK(cub::DeviceRadixSort::SortPairs(dSortTemp, sortTempBytes, k, v, nS, 0, 30));
                            kShadowQ<true><<<gridS, c.block>>>(dSqA, dSqB, dSqC, v.Current(), sc.nodes, sc.tg, dAccumR, dAccumG, dAccumB, dCnt, b);
                            CUDA_CHECK(cudaGetLastError());
                        }
                    }
                }
            }
            cudaEventRecord(e1);
            CUDA_CHECK(cudaEventSynchronize(e1));
            float ms = 0.f; cudaEventElapsedTime(&ms, e0, e1);
            if (f == 0) first = ms; else { sumSteady += ms; ++nSteady; }
        }
        kFinalize<<<(numPixels+255)/256, 256>>>(dAccumR, dAccumG, dAccumB, dImg, numPixels, 1.f/(float)spp);
        CUDA_CHECK(cudaGetLastError());
        CUDA_CHECK(cudaMemcpy(img.data(), dImg, sizeof(uchar3)*numPixels, cudaMemcpyDeviceToHost));
        int hc[CNT_TOTAL]; CUDA_CHECK(cudaMemcpy(hc, dCnt, sizeof(hc), cudaMemcpyDeviceToHost));
        double ms = nSteady ? sumSteady / nSteady : first;
        long long dpx = refPath.empty() ? -1 : compareRef(refPath, img, W, H, false);
        char line[512];
        std::snprintf(line, sizeof line, "[sum] %-60s %9.2f %9.2f %8lld %d %d %d %d | %d %d %d %d  (blocks/SM %d/%d, frame0 %.2f ms)",
                      c.name.c_str(), ms, nominalRays / (ms * 1000.0), dpx,
                      numPixels, hc[1], hc[2], hc[3], hc[8], hc[9], hc[10], hc[11], nbB, nbS, first);
        std::printf("%s\n", line); std::fflush(stdout);
        summary.push_back(line);
        if (ci == 0) writePPM(outPath, img, W, H);
    }
    std::printf("\n=== summary (ms = mean of frames 1..N-1; Mrays/s uses the nominal %.0f rays/frame) ===\n", nominalRays);
    for (auto& s : summary) std::printf("%s\n", s.c_str());
    return 0;
}
#endif
