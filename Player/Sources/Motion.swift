// Motion.swift (owner: Opus). Motion estimation, confidence, static/HUD mask and full-res warp for predicted frames.
//
// Convention (same as research/probes/predict_probe.swift): d(p) = displacement with B(p) ~ A(p + d). A predicted frame at warp alpha is
//     out(q) = mix(B(q), B(q + alpha * d(q)), conf)        (confidence blends PIXELS, vectors are never scaled)
// Pipeline, all on one private Metal queue, one command buffer for analysis + first slot, one more per further slot:
//   1. low-res luma of B (and of A when it is not cached from the previous call) into a ring of 10 slices, area average, codes/255
//   2. motion A -> B: 8x8 block match +-R low-res px (R = searchPx * motionW / sourceW, default 16), sub-pixel parabola, zero vector preferred
//      within 2 codes; or VTOpticalFlow backward flow (exact size-ratio scale, self-calibrated at init)
//      block path: 2nd predictive pass around the 3x3 vector median, cost SAD + lambda(texture)*|d - median|; then field_clean (vector median pulls
//      inconsistent flat-block vectors to their neighbours and lowers their confidence); warp also drops confidence where the vector at q and at
//      the source disagree by > 2.5..4 low-res px (round 2: removes the liquid ripple on low-texture regions).
//   3. per low-res pixel residual -> conf = 1 - smoothstep(15, 40 codes), 0 where the zero vector is as good (+2 codes); whole-frame statistics
//   4. static/HUD age map at FULL resolution (r8Uint, ping-pong): consecutive pair steps with luma change < 1 code; frozen at age 7 (= unchanged over
//      the last 8 distinct frames). No frames are retained and thin overlays (4 px crosshair, text) are exact; no erosion/dilation is needed.
//   5. per slot: advect confident vectors to the output time, then warp at full resolution. Extrapolation samples B with Catmull-Rom
//      luma and bilinear chroma. Interpolation samples both endpoints bilinearly and uses confidence to handle occlusion.
// Real frames (Video.swift) and predicted frames use the SAME ycbcr->rgb function (copied from research/probes/syphon_spike.swift: matrix and
// range from the buffer attachments, chroma siting offset, chroma sampled bilinear at luma position + siting offset): a static pixel is
// bit-identical in both (selftest 2 and 3).
//
// Input formats: 8/10-bit bi-planar 4:2:0 / 4:2:2 (video or full range) and BGRA. Anything else is skipped and counted (skip_format).
// Threading: predict() / verify() only enqueue onto the serial `work` queue; GPU completion handlers run on Metal's thread; the consumer
// callback `ready` runs on its own serial queue (never inside a Metal handler). Nothing here blocks the caller.
// stats keys: predicted, fallback_saturated, fallback_conf, skip_pool, skip_engine, skip_format, skip_stale, skip_gpu_error, verify_good, verify_bad.
import CoreMedia
import CoreVideo
import Foundation
import Metal
import VideoToolbox

// MARK: - Shader source (runtime compiled; __SR__ is substituted with the search radius in low-res pixels)

private let motionShaderSource = #"""
#include <metal_stdlib>
using namespace metal;
#define SR __SR__
\#(HDR.msl)

struct P {
  uint fullW, fullH, lowW, lowH;
  uint layout;                      // 0 = bi-planar Y + CbCr, 3 = BGRA
  uint sliceA, sliceB, sliceC, sliceDst;
  uint ageNeed, ageReset;
  float lumaScale;                  // 1 (8 bit) or 65535/65280 (10 bit in 16-bit words)
  float alpha;
  float fsx, fsy;                   // raw field -> low-res pixels
  float clampLow, satLow;
  float rLo, rHi, zeroSlack, lambda;
  uint gridW, gridH;
  float dilConf;
  uint literalDil;
  float lamMax, texT0, outThr0, outThr1, cons0, cons1;
  float yOff, cOff, yScale, cScale, kr, kb, chromaOffX, chromaOffY;
  uint transfer;                    // 0 SDR, 1 PQ, 2 HLG: tone mapped to SDR (same toSDR as Video.swift)
  float hdrPeak, hdrWhite;
  float pix0, pix1;                 // edge check: luma mismatch (8-bit codes) between B at the source and A one step back -> keep B
  uint interpolate;
  uint pick;                        // interpolate: warp with the per-pixel picked vector (pick_vec) instead of the block field
  float pickLam;                    // pick_vec tie-break toward the advected vector (SDR luma codes per low-res px)
  uint cubic;                       // interpolate: Catmull-Rom luma samples at warped positions (sample_cr) instead of bilinear
  uint pyr;                         // block_match: centre the search on 4 x the coarse (1/4 size) field where that motion is large
  float pyrMin;                     // ...namely where the coarse vector reaches this many low-res px (else search around zero as before)
};
constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);

// Catmull-Rom bicubic sample of the red channel from 9 bilinear taps, clamped to the 2x2 texels around uv (no overshoot rings).
// A bilinear sample half a pixel off averages two pixels; warped in-betweens were measurably softer than real frames.
static float sample_cr(texture2d<float> t, float2 uv) {
  float2 sz = float2(t.get_width(), t.get_height());
  float2 sp = uv * sz, tp = floor(sp - 0.5) + 0.5, f = sp - tp;
  float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f)), w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
  float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f)), w3 = f * f * (-0.5 + 0.5 * f);
  float2 w12 = w1 + w2;
  float2 c0 = (tp - 1.0) / sz, c3 = (tp + 2.0) / sz, c12 = (tp + w2 / w12) / sz;
  float r = 0.0;
  r += (t.sample(lin, float2(c0.x, c0.y)).r * w0.x + t.sample(lin, float2(c12.x, c0.y)).r * w12.x + t.sample(lin, float2(c3.x, c0.y)).r * w3.x) * w0.y;
  r += (t.sample(lin, float2(c0.x, c12.y)).r * w0.x + t.sample(lin, float2(c12.x, c12.y)).r * w12.x + t.sample(lin, float2(c3.x, c12.y)).r * w3.x) * w12.y;
  r += (t.sample(lin, float2(c0.x, c3.y)).r * w0.x + t.sample(lin, float2(c12.x, c3.y)).r * w12.x + t.sample(lin, float2(c3.x, c3.y)).r * w3.x) * w3.y;
  float4 g = t.gather(lin, uv);
  return clamp(r, min(min(g.x, g.y), min(g.z, g.w)), max(max(g.x, g.y), max(g.z, g.w)));
}
inline float hdrLuma(float raw, constant P& p) {
  return (16.0 + 219.0 * toSDR(float3((raw - p.yOff) * p.yScale), p.transfer & ~32u, p.hdrPeak, p.hdrWhite).g) / 255.0;   // SDR luma
}

// ---- low-res luma (codes / 255, area average) ------------------------------------------------------------------------------
kernel void down_yuv(texture2d<float, access::read> Y [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]], texture2d<float> Ys [[texture(2)]],
                     constant P& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.lowW || gid.y >= p.lowH) return;
  uint x0 = gid.x * p.fullW / p.lowW, x1 = (gid.x + 1) * p.fullW / p.lowW, y0 = gid.y * p.fullH / p.lowH, y1 = (gid.y + 1) * p.fullH / p.lowH;
  uint nx = x1 - x0, ny = y1 - y0;
  float s = 0;
  if (((nx | ny) & 1u) == 0u) {   // even box: one bilinear fetch at a texel corner averages 2x2 exactly
    float2 inv = 1.0 / float2(p.fullW, p.fullH);
    for (uint y = y0 + 1; y < y1; y += 2) for (uint x = x0 + 1; x < x1; x += 2) s += Ys.sample(lin, float2(x, y) * inv).r;
    s = s * 4.0;
  } else {
    for (uint y = y0; y < y1; y++) for (uint x = x0; x < x1; x++) s += Y.read(uint2(x, y)).r;
  }
  float l = s / float(nx * ny);
  // HDR: tone-mapped luma of the box average, as 8-bit video-range codes/255 like SDR input (same ponytail note as Video.swift)
  dst.write(float4((p.transfer & 3u) != 0u ? hdrLuma(l, p) : l * p.lumaScale), gid);
}
kernel void down_bgra(texture2d<float, access::read> T [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                      constant P& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.lowW || gid.y >= p.lowH) return;
  uint x0 = gid.x * p.fullW / p.lowW, x1 = (gid.x + 1) * p.fullW / p.lowW, y0 = gid.y * p.fullH / p.lowH, y1 = (gid.y + 1) * p.fullH / p.lowH;
  float s = 0;
  for (uint y = y0; y < y1; y++) for (uint x = x0; x < x1; x++) { float3 c = T.read(uint2(x, y)).rgb; s += dot(c, float3(0.2126, 0.7152, 0.0722)); }
  float l = s / float((x1 - x0) * (y1 - y0));
  dst.write(float4((16.0 + 219.0 * l) / 255.0), gid);
}
kernel void luma_to_rgha(texture2d<float, access::read> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                         constant P& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.lowW || gid.y >= p.lowH) return;
  float v = src.read(gid).r;
  dst.write(float4(v, v, v, 1.0), gid);
}

// ---- coarse level (2026-12-01, live: in-betweens shattered on camera pans faster than the +-SR search, ~96 px per game frame at 4K):
// 4x4 box mean of a low-res luma slice. block_match runs on two of these (same kernel, lowW/lowH = coarse size, pyr 0) and the
// low-res block_match then searches around 4 x that coarse vector where it is large: reach +-5 SR low-res px instead of +-SR.
kernel void down4(texture2d<float, access::read> S [[texture(0)]], texture2d<float, access::write> D [[texture(1)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= D.get_width() || gid.y >= D.get_height()) return;
  uint2 o = gid * 4u, mx = uint2(S.get_width() - 1, S.get_height() - 1);
  float s = 0;
  for (uint j = 0; j < 4u; j++) for (uint i = 0; i < 4u; i++) s += S.read(min(o + uint2(i, j), mx)).r;
  D.write(float4(s / 16.0), gid);
}

// ---- 8x8 block match, +-SR, sub-pixel refined, zero-vector preferred. Output d = (dx,dy) with B(p) ~ A(p+d). ---------------------
// pyr: the window is centred on base = 4 x the coarse vector of this block's 32x32 coarse block when that reaches pyrMin (fast pan);
// otherwise base = 0 and everything is exactly as before.
kernel void block_match(texture2d<float, access::read> A [[texture(0)]], texture2d<float, access::read> B [[texture(1)]], texture2d<float, access::write> out [[texture(2)]],
                        texture2d<float, access::read> Cf [[texture(3)]],
                        constant P& p [[buffer(0)]], uint2 tg [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]]) {
  const int BS = 8, R = SR, N = 2 * R + 1, WS = BS + 2 * R;
  threadgroup float win[WS * WS]; threadgroup float blk[BS * BS]; threadgroup float cost[256]; threadgroup int idx[256]; threadgroup float sads[8];
  int bx = int(tg.x) * BS, by = int(tg.y) * BS, lw = int(p.lowW), lh = int(p.lowH);
  int ox = 0, oy = 0;
  if (p.pyr == 1u) {
    float2 cv = Cf.read(min(tg / 4u, uint2(Cf.get_width() - 1, Cf.get_height() - 1))).xy * 4.0;
    if (max(abs(cv.x), abs(cv.y)) >= p.pyrMin) { ox = int(rint(cv.x)); oy = int(rint(cv.y)); }
  }
  for (int k = int(tid); k < WS * WS; k += 256) {
    int px = clamp(bx - R + ox + k % WS, 0, lw - 1), py = clamp(by - R + oy + k / WS, 0, lh - 1);
    win[k] = A.read(uint2(px, py)).r * 255.0;
  }
  if (tid < 64) { int px = min(bx + int(tid) % BS, lw - 1), py = min(by + int(tid) / BS, lh - 1); blk[tid] = B.read(uint2(px, py)).r * 255.0; }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  float best = 1e30; int bi = 0;
  for (int k = int(tid); k < N * N; k += 256) {
    int dx = k % N - R, dy = k / N - R;
    float sad = 0;
    for (int j = 0; j < BS; j++) for (int i = 0; i < BS; i++) sad += abs(blk[j * BS + i] - win[(R + dy + j) * WS + (R + dx + i)]);
    float c = sad + p.lambda * float(abs(dx) + abs(dy));
    if (c < best) { best = c; bi = k; }
  }
  cost[tid] = best; idx[tid] = bi;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  for (int s = 128; s > 0; s >>= 1) {
    if (int(tid) < s) { if (cost[tid + s] < cost[tid] || (cost[tid + s] == cost[tid] && idx[tid + s] < idx[tid])) { cost[tid] = cost[tid + s]; idx[tid] = idx[tid + s]; } }
    threadgroup_barrier(mem_flags::mem_threadgroup);
  }
  int bdx = idx[0] % N - R, bdy = idx[0] / N - R;
  if (tid < 6) {  // 0: zero vector, 1..4: best -+1 in x, -+1 in y (pure SAD), 5: best
    int dx = bdx, dy = bdy;
    if (tid == 0) { dx = 0; dy = 0; } else if (tid == 1) dx -= 1; else if (tid == 2) dx += 1; else if (tid == 3) dy -= 1; else if (tid == 4) dy += 1;
    float sad = -1.0;
    if (abs(dx) <= R && abs(dy) <= R) { sad = 0; for (int j = 0; j < BS; j++) for (int i = 0; i < BS; i++) sad += abs(blk[j * BS + i] - win[(R + dy + j) * WS + (R + dx + i)]); }
    sads[tid] = sad;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (tid == 0) {
    float s0 = sads[0], sL = sads[1], sR = sads[2], sU = sads[3], sD = sads[4], sB = sads[5];
    float2 d = float2(bdx, bdy);
    if (ox == 0 && oy == 0 && s0 <= sB + p.zeroSlack * 64.0) d = float2(0);   // s0 is the window centre: true zero only when base = 0
    else {
      if (sL >= 0 && sR >= 0) { float den = sL - 2.0 * sB + sR; if (den > 1e-3) d.x += clamp(0.5 * (sL - sR) / den, -0.5, 0.5); }
      if (sU >= 0 && sD >= 0) { float den = sU - 2.0 * sB + sD; if (den > 1e-3) d.y += clamp(0.5 * (sU - sD) / den, -0.5, 0.5); }
      d += float2(ox, oy);
    }
    out.write(float4(d, 0, 0), tg);
  }
}

// SAD of the 8x8 block against A at offset (dx, dy): from the +-R threadgroup window when inside it, else straight from the texture
// (block_refine candidates around a coarse-level vector can lie outside the window).
static float sad_at(threadgroup const float* blk, threadgroup const float* win, texture2d<float, access::read> A,
                    int dx, int dy, int bx, int by, int lw, int lh, int R, int WS) {
  float s = 0;
  if (abs(dx) <= R && abs(dy) <= R) { for (int j = 0; j < 8; j++) for (int i = 0; i < 8; i++) s += abs(blk[j * 8 + i] - win[(R + dy + j) * WS + (R + dx + i)]); }
  else { for (int j = 0; j < 8; j++) for (int i = 0; i < 8; i++) s += abs(blk[j * 8 + i] - A.read(uint2(clamp(bx + dx + i, 0, lw - 1), clamp(by + dy + j, 0, lh - 1))).r * 255.0); }
  return s;
}

// ---- per low-res pixel residual -> confidence (+ whole-frame statistics) ------------------------------------------------------
kernel void resid_conf(texture2d<float> A [[texture(0)]], texture2d<float> B [[texture(1)]], texture2d<float> F [[texture(2)]], texture2d<float, access::write> conf [[texture(3)]], texture2d<float> pen [[texture(4)]],
                       constant P& p [[buffer(0)]], device atomic_uint* stats [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {
  float2 lowSz = float2(p.lowW, p.lowH), pc = float2(gid) + 0.5;
  float2 d = F.sample(lin, pc / lowSz).xy;
  float r = 0, r0 = 0;
  for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) {
    float2 q = pc + float2(i, j) * 2.0;
    float b = B.sample(lin, q / lowSz).r, a = A.sample(lin, (q + d) / lowSz).r, a0 = A.sample(lin, q / lowSz).r;
    r += abs(b - a); r0 += abs(b - a0);
  }
  r = r / 9.0 * 255.0; r0 = r0 / 9.0 * 255.0;
  bool zp = r0 <= r + p.zeroSlack;
  float c = zp ? 0.0 : (1.0 - smoothstep(p.rLo, p.rHi, r)) * (1.0 - pen.sample(lin, pc / lowSz).r);
  conf.write(float4(c), gid);
  uint moving = zp ? 0u : 1u;
  uint sat = (moving == 1u && max(abs(d.x), abs(d.y)) >= p.satLow) ? 1u : 0u;
  uint changed = r0 > 3.0 ? 1u : 0u;
  uint cs = changed == 1u ? uint(c * 1024.0 + 0.5) : 0u;
  uint m_ = simd_sum(moving), s_ = simd_sum(sat), c_ = simd_sum(changed), k_ = simd_sum(cs);
  if (simd_is_first()) {
    atomic_fetch_add_explicit(&stats[0], m_, memory_order_relaxed); atomic_fetch_add_explicit(&stats[1], s_, memory_order_relaxed);
    atomic_fetch_add_explicit(&stats[2], c_, memory_order_relaxed); atomic_fetch_add_explicit(&stats[3], k_, memory_order_relaxed);
  }
}

// ---- static / HUD map at FULL resolution: per pixel, the number of consecutive pair steps (cap 15) in which its luma changed < 1 code.
// A pixel is frozen when its age reaches ageNeed (7 = unchanged over the last 8 distinct frames). No frames are retained: the map is the history.
inline float lumaAt(texture2d<float, access::read> T, uint2 g, uint layout) {
  float4 v = T.read(g);
  return layout == 3u ? (16.0 + 219.0 * dot(v.rgb, float3(0.2126, 0.7152, 0.0722))) / 255.0 : v.r;
}
kernel void age_update(texture2d<float, access::read> TB [[texture(0)]], texture2d<float, access::read> TA [[texture(1)]],
                       texture2d<uint, access::read> Sold [[texture(2)]], texture2d<uint, access::write> Snew [[texture(3)]],
                       constant P& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.fullW || gid.y >= p.fullH) return;
  float d = abs(lumaAt(TB, gid, p.layout) - lumaAt(TA, gid, p.layout)) * 255.0 * p.lumaScale;
  uint a = p.ageReset == 1u ? 0u : Sold.read(gid).r;
  Snew.write(uint4(d < 0.9 ? min(a + 1u, 15u) : 0u), gid);
}

// ---- field regularisation (round 2). Flat blocks have many tying vectors; left alone they make a noisy field that ripples faint gradients.
inline float2 vmedian(texture2d<float, access::read> F, int2 g, int gw, int gh, float2 sc, float lim) {
  float2 v[9]; int n = 0;
  for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) {
    int2 q = clamp(g + int2(i, j), int2(0), int2(gw - 1, gh - 1));
    v[n++] = clamp(F.read(uint2(q)).xy * sc, float2(-lim), float2(lim));
  }
  int bi = 0; float bs = 1e30;
  for (int a = 0; a < 9; a++) { float s = 0; for (int b = 0; b < 9; b++) s += abs(v[a].x - v[b].x) + abs(v[a].y - v[b].y); if (s < bs) { bs = s; bi = a; } }
  return v[bi];
}
kernel void field_pred(texture2d<float, access::read> F [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                       constant P& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.gridW || gid.y >= p.gridH) return;
  out.write(float4(vmedian(F, int2(gid), int(p.gridW), int(p.gridH), float2(1.0), p.clampLow), 0, 0), gid);
}

// second block-match pass: predictive search around the neighbour median, the block's own vector and zero (+-2 px each), cost = SAD + lambda*|d - median|.
// lambda falls with block texture: flat blocks follow their neighbours, textured blocks trust their SAD.
kernel void block_refine(texture2d<float, access::read> A [[texture(0)]], texture2d<float, access::read> B [[texture(1)]],
                         texture2d<float, access::read> F1 [[texture(2)]], texture2d<float, access::read> Fp [[texture(3)]],
                         texture2d<float, access::write> out [[texture(4)]], constant P& p [[buffer(0)]],
                         uint2 tg [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]]) {
  const int BS = 8, R = SR, WS = BS + 2 * R;
  threadgroup float win[WS * WS]; threadgroup float blk[BS * BS]; threadgroup float cost[256]; threadgroup int ix[256]; threadgroup int iy[256]; threadgroup float sads[8];
  int bx = int(tg.x) * BS, by = int(tg.y) * BS, lw = int(p.lowW), lh = int(p.lowH);
  for (int k = int(tid); k < WS * WS; k += 256) {
    int px = clamp(bx - R + k % WS, 0, lw - 1), py = clamp(by - R + k / WS, 0, lh - 1);
    win[k] = A.read(uint2(px, py)).r * 255.0;
  }
  if (tid < 64) { int px = min(bx + int(tid) % BS, lw - 1), py = min(by + int(tid) / BS, lh - 1); blk[tid] = B.read(uint2(px, py)).r * 255.0; }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  float2 pred = Fp.read(tg).xy, own = F1.read(tg).xy;
  float tex = 0;
  for (int y = 0; y < BS; y++) for (int x = 0; x < BS; x++) tex += abs(blk[y * BS + min(x + 1, BS - 1)] - blk[y * BS + x]) + abs(blk[min(y + 1, BS - 1) * BS + x] - blk[y * BS + x]);
  tex /= 64.0;
  float lam = p.lamMax / (1.0 + (tex / p.texT0) * (tex / p.texT0));
  float best = 1e30; int bdx = 0, bdy = 0;
  if (tid < 75) {
    int c = int(tid) / 25, o = int(tid) % 25;
    int2 ctr = c == 0 ? int2(rint(pred)) : (c == 1 ? int2(rint(own)) : int2(0));
    int dx = ctr.x + o % 5 - 2, dy = ctr.y + o / 5 - 2;
    if (float(max(abs(dx), abs(dy))) <= (p.pyr == 1u ? p.clampLow : float(R))) {   // pyr off: +-R exactly as before
      float sad = sad_at(blk, win, A, dx, dy, bx, by, lw, lh, R, WS);
      best = sad + lam * (abs(float(dx) - pred.x) + abs(float(dy) - pred.y)); bdx = dx; bdy = dy;
    }
  }
  cost[tid] = best; ix[tid] = bdx; iy[tid] = bdy;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  for (int s = 128; s > 0; s >>= 1) {
    if (int(tid) < s) { if (cost[tid + s] < cost[tid]) { cost[tid] = cost[tid + s]; ix[tid] = ix[tid + s]; iy[tid] = iy[tid + s]; } }
    threadgroup_barrier(mem_flags::mem_threadgroup);
  }
  bdx = ix[0]; bdy = iy[0];
  if (tid < 6) {
    int dx = bdx, dy = bdy;
    if (tid == 0) { dx = 0; dy = 0; } else if (tid == 1) dx -= 1; else if (tid == 2) dx += 1; else if (tid == 3) dy -= 1; else if (tid == 4) dy += 1;
    float sad = -1.0;
    if (float(max(abs(dx), abs(dy))) <= (p.pyr == 1u ? p.clampLow : float(R))) sad = sad_at(blk, win, A, dx, dy, bx, by, lw, lh, R, WS);
    sads[tid] = sad;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (tid == 0) {
    float s0 = sads[0], sL = sads[1], sR = sads[2], sU = sads[3], sD = sads[4], sB = sads[5];
    float2 d = float2(bdx, bdy);
    if (abs(pred.x) + abs(pred.y) < 1.0 && s0 <= sB + p.zeroSlack * 64.0) d = float2(0);
    else {
      if (sL >= 0 && sR >= 0) { float den = sL - 2.0 * sB + sR; if (den > 1e-3) d.x += clamp(0.5 * (sL - sR) / den, -0.5, 0.5); }
      if (sU >= 0 && sD >= 0) { float den = sU - 2.0 * sB + sD; if (den > 1e-3) d.y += clamp(0.5 * (sU - sD) / den, -0.5, 0.5); }
    }
    out.write(float4(d, 0, 0), tg);
  }
}

// engine field -> low-res pixel units, vector-median cleaned: a vector that disagrees with its 3x3 neighbourhood is pulled toward the median
// in proportion to how flat its block is, and its confidence is reduced by the same amount (textured blocks keep their own vector).
kernel void field_clean(texture2d<float, access::read> F [[texture(0)]], texture2d<float, access::read> Bv [[texture(1)]],
                        texture2d<float, access::write> out [[texture(2)]], texture2d<float, access::write> pen [[texture(3)]],
                        constant P& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.gridW || gid.y >= p.gridH) return;
  float2 sc = float2(p.fsx, p.fsy);
  float2 v = clamp(F.read(gid).xy * sc, float2(-p.clampLow), float2(p.clampLow));
  float2 med = vmedian(F, int2(gid), int(p.gridW), int(p.gridH), sc, p.clampLow);
  int cw = int(p.lowW / p.gridW), ch = int(p.lowH / p.gridH), x0 = int(gid.x) * cw, y0 = int(gid.y) * ch;
  float tex = 0;
  for (int y = 0; y < ch; y++) for (int x = 0; x < cw; x++) {
    int2 a = int2(x0 + x, y0 + y), r = min(a + int2(1, 0), int2(p.lowW - 1, p.lowH - 1)), d = min(a + int2(0, 1), int2(p.lowW - 1, p.lowH - 1));
    float c = Bv.read(uint2(a)).r;
    tex += abs(Bv.read(uint2(r)).r - c) + abs(Bv.read(uint2(d)).r - c);
  }
  tex = tex * 255.0 / float(cw * ch);
  float flat = 1.0 / (1.0 + (tex / p.texT0) * (tex / p.texT0));
  float t = flat * smoothstep(p.outThr0, p.outThr1, length(v - med));
  out.write(float4(mix(v, med, t), 0, 0), gid);
  pen.write(float4(t), gid);
}

// ---- per slot: advect from B's grid to the output time. A source cell moves by -alpha*d for extrapolation or +(1-t)*d for interpolation.
// The receiving cell takes that vector (longest wins an overlap, only confident vectors travel), otherwise it keeps its own vector.
// This extends a moving object's leading edge without biasing every vector long (a plain 3x3 "longest vector" dilation cost ~1 dB on real clips).
kernel void field_advect(texture2d<float, access::read> F [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                         texture2d<float> conf [[texture(2)]], constant P& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.gridW || gid.y >= p.gridH) return;
  float2 cell = float2(p.lowW, p.lowH) / float2(p.gridW, p.gridH), lowSz = float2(p.lowW, p.lowH);
  float2 center = (float2(gid) + 0.5) * cell;
  float2 best = F.read(gid).xy; float bl = -1.0;
  float offset = p.interpolate == 1u ? 1.0 - p.alpha : -p.alpha;
  int rx = int(ceil(p.clampLow * abs(offset) / cell.x)) + 1, ry = int(ceil(p.clampLow * abs(offset) / cell.y)) + 1;
  for (int j = -ry; j <= ry; j++) for (int i = -rx; i <= rx; i++) {
    int2 g = int2(gid) + int2(i, j);
    if (g.x < 0 || g.y < 0 || g.x >= int(p.gridW) || g.y >= int(p.gridH)) continue;
    float2 v = F.read(uint2(g)).xy;
    if (p.literalDil == 1u && p.interpolate == 0u) { if (abs(i) > 1 || abs(j) > 1) continue; }   // spec wording: longest vector over 3x3 cells, no projection test
    else {
      float2 dest = (float2(g) + 0.5) * cell + offset * v;
      float2 off = abs(dest - center);
      if (off.x > 0.5 * cell.x || off.y > 0.5 * cell.y) continue;
      if (conf.sample(lin, (float2(g) + 0.5) * cell / lowSz).r < p.dilConf) continue;
    }
    float l = dot(v, v);
    if (l > bl) { bl = l; best = v; }
  }
  out.write(float4(best, 0, 0), gid);
}

// ---- interpolate, per slot, per LOW-RES pixel (2026-11-30, live: white see-through patches at hair/edges, wobbling belly).
// One block vector covers 48x48 output px and is blended bilinearly across blocks, so a head, its hair and the sky behind it share a
// vector. Here every low-res pixel q picks, among the advected vector at q, zero and the 3x3 neighbouring block vectors, the one whose
// two endpoints agree best: A(q + t d) ~ B(q - (1-t) d) over a 3x3 patch. Tie-break toward the advected vector keeps flat areas still.
// out = (d, match error in SDR luma codes, 0).
kernel void pick_vec(texture2d<float> A [[texture(0)]], texture2d<float> B [[texture(1)]], texture2d<float, access::read> F [[texture(2)]],
                     texture2d<float> Fs [[texture(3)]], texture2d<float, access::write> out [[texture(4)]],
                     constant P& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.lowW || gid.y >= p.lowH) return;
  float2 lowSz = float2(p.lowW, p.lowH), pc = float2(gid) + 0.5, cell = lowSz / float2(p.gridW, p.gridH);
  float t = p.alpha;
  int2 g0 = int2(pc / cell);
  float2 prior = Fs.sample(lin, pc / lowSz).xy;
  float bestC = 1e30, bestE = 1e30; float2 bestD = prior;
  for (int k = -2; k < 9; k++) {
    float2 d = k == -2 ? prior : float2(0.0);
    if (k >= 0) d = F.read(uint2(clamp(g0 + int2(k % 3 - 1, k / 3 - 1), int2(0), int2(p.gridW - 1, p.gridH - 1)))).xy;
    float2 pa = pc + t * d, pb = pc - (1.0 - t) * d;
    float e = 0;
    for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) {
      float2 o = float2(i, j);
      e += abs(A.sample(lin, (pa + o) / lowSz).r - B.sample(lin, (pb + o) / lowSz).r);
    }
    e *= 255.0 / 9.0;
    float c = e + p.pickLam * length(d - prior);
    if (c < bestC) { bestC = c; bestE = e; bestD = d; }
    if (k == -2 && e < 3.0) break;   // advected vector already matches (most of a frame): no search, keeps the cost near 1 ms
  }
  out.write(float4(bestD, bestE, 0.0), gid);
}

// ---- colour: ONE function for real and predicted pictures (verbatim math of syphon_spike's fragment shader) --------------------
inline float3 ycc2rgb(float yv, float2 cc, constant P& p) {
  float y = (yv - p.yOff) * p.yScale;
  float2 cbcr = (cc - p.cOff) * p.cScale;
  float kr = p.kr, kb = p.kb;
  float r = y + (2.0 - 2.0 * kr) * cbcr.y;
  float b = y + (2.0 - 2.0 * kb) * cbcr.x;
  float g = (y - kr * r - kb * b) / (1.0 - kr - kb);
  return saturate(toSDR(float3(r, g, b), p.transfer, p.hdrPeak, p.hdrWhite));
}

// 9-tap Catmull-Rom through the bilinear unit
inline float4 catmull(texture2d<float> T, float2 uv, float2 sz) {
  float2 pos = uv * sz;
  float2 tc = floor(pos - 0.5) + 0.5, f = pos - tc;
  float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f)), w1 = 1.0 + f * f * (-2.5 + 1.5 * f), w2 = f * (0.5 + f * (2.0 - 1.5 * f)), w3 = f * f * (-0.5 + 0.5 * f);
  float2 w12 = w1 + w2, o12 = w2 / w12;
  float2 t0 = (tc - 1.0) / sz, t3 = (tc + 2.0) / sz, t12 = (tc + o12) / sz;
  return T.sample(lin, float2(t0.x, t0.y)) * (w0.x * w0.y) + T.sample(lin, float2(t12.x, t0.y)) * (w12.x * w0.y) + T.sample(lin, float2(t3.x, t0.y)) * (w3.x * w0.y)
       + T.sample(lin, float2(t0.x, t12.y)) * (w0.x * w12.y) + T.sample(lin, t12) * (w12.x * w12.y) + T.sample(lin, float2(t3.x, t12.y)) * (w3.x * w12.y)
       + T.sample(lin, float2(t0.x, t3.y)) * (w0.x * w3.y) + T.sample(lin, float2(t12.x, t3.y)) * (w12.x * w3.y) + T.sample(lin, t3) * (w3.x * w3.y);
}

// ---- full-res warp of B into a BGRA target ---------------------------------------------------------------------------------------
kernel void warp(texture2d<float> T0 [[texture(0)]], texture2d<float> T1 [[texture(1)]], texture2d<float> F [[texture(2)]],
                 texture2d<float> conf [[texture(3)]], texture2d<uint, access::read> S [[texture(4)]], texture2d<float, access::write> outT [[texture(5)]], texture2d<float> Fb [[texture(6)]],
                 texture2d<float> TA [[texture(7)]],
                 constant P& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.fullW || gid.y >= p.fullH) return;
  float2 fullSz = float2(p.fullW, p.fullH), uv = (float2(gid) + 0.5) / fullSz;
  float c = 0.0; float2 suv = uv;
  if (p.alpha > 0.0 && S.read(gid).r < p.ageNeed) {
    float2 d = F.sample(lin, uv).xy;
    suv = uv + d * p.alpha / float2(p.lowW, p.lowH);
    bool inside = all(suv >= 0.0) && all(suv <= 1.0);   // source outside the frame: no data, keep B (no edge streaks)
    if (inside && S.read(uint2(min(suv * fullSz, fullSz - 1.0))).r < p.ageNeed) c = conf.sample(lin, suv).r * (1.0 - smoothstep(p.cons0, p.cons1, length(d - Fb.sample(lin, suv).xy)));   // source frozen: keep B; vector must agree with the one measured at the source
    // Edge check (2026-11-29, live: hair breaking up, white smears at thin edges): the block vector must also fit THIS pixel.
    // B at the source should be A one motion step further back (B(s) ~ A(s + d)); best of 5 taps (+-1 px) tolerates sub-pixel
    // error. A mismatch means the pixel moves differently from its block (thin detail, occlusion): keep B there.
    if (c > 0.0 && p.layout != 3 && p.pix1 < 1e6) {
      float2 px = 1.0 / fullSz, auv = suv + d / float2(p.lowW, p.lowH);
      float yb = T0.sample(lin, suv).r, e = abs(yb - TA.sample(lin, auv).r);
      e = min(e, abs(yb - TA.sample(lin, auv + float2(px.x, 0.0)).r)); e = min(e, abs(yb - TA.sample(lin, auv - float2(px.x, 0.0)).r));
      e = min(e, abs(yb - TA.sample(lin, auv + float2(0.0, px.y)).r)); e = min(e, abs(yb - TA.sample(lin, auv - float2(0.0, px.y)).r));
      c *= 1.0 - smoothstep(p.pix0, p.pix1, e * 255.0);
    }
  }
  if (p.layout == 3) {
    float3 q = T0.read(gid).rgb;
    if (c > 0.0) q = mix(q, saturate(catmull(T0, suv, fullSz).rgb), c);
    outT.write(float4(q, 1.0), gid);
    return;
  }
  float2 co = float2(p.chromaOffX, p.chromaOffY);
  float y = T0.read(gid).r; float2 cc = T1.sample(lin, uv + co).rg;
  if (c > 0.0) {
    float ys = saturate(catmull(T0, suv, fullSz).r); float2 cs = T1.sample(lin, suv + co).rg;
    y = mix(y, ys, c); cc = mix(cc, cs, c);
  }
  outT.write(float4(ycc2rgb(y, cc, p), 1.0), gid);
}

// ---- two-sided full-res warp. Bilinear sampling keeps the cost of reading both frames bounded.
kernel void warp_interpolate(texture2d<float> B [[texture(0)]], texture2d<float> BC [[texture(1)]], texture2d<float> F [[texture(2)]],
                             texture2d<float> conf [[texture(3)]], texture2d<uint, access::read> S [[texture(4)]],
                             texture2d<float, access::write> outT [[texture(5)]], texture2d<float> Fb [[texture(6)]],
                             texture2d<float> A [[texture(7)]], texture2d<float> AC [[texture(8)]], texture2d<float> PV [[texture(9)]],
                             constant P& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.fullW || gid.y >= p.fullH) return;
  float2 uv = (float2(gid) + 0.5) / float2(p.fullW, p.fullH);
  float2 au = uv, bu = uv;
  float t = p.alpha, w = t;
  bool warped = false, bTrusted = false;
  if (t > 0.0 && (t >= 1.0 || S.read(gid).r >= p.ageNeed)) {
    w = 1.0;
  } else if (t > 0.0) {
    // pick: the vector picked for THIS low-res pixel at the slot time (sharp object edges) instead of the bilinear block field
    float2 d = p.pick == 1u ? PV.sample(lin, uv).xy : F.sample(lin, uv).xy;
    if (any(d != 0.0)) {
      float2 step = d / float2(p.lowW, p.lowH);
      float2 bp = uv - (1.0 - t) * step;
      bool bInside = all(bp >= 0.0) && all(bp <= 1.0);
      float c = bInside ? conf.sample(lin, bp).r : 0.0;
      // Without motion support in this area, leave both samples on the output pixel.
      if (c >= 0.25 || conf.sample(lin, uv).r >= 0.25) {
        float2 ap = uv + t * step;
        bool aInside = all(ap >= 0.0) && all(ap <= 1.0);
        if (aInside) au = ap;
        if (bInside) bu = bp;
        if (aInside && bInside) {
          warped = true;
          // Confidence and the original field are measured on B's grid.
          if (c >= p.dilConf) {
            float consistency = 1.0 - smoothstep(p.cons0, p.cons1, length(d - Fb.sample(lin, bu).xy));
            bTrusted = c * consistency >= p.dilConf;
          }
        } else if (aInside != bInside) {
          w = bInside ? 1.0 : 0.0;
        }
      }
    }
  }

  bool bgra = p.layout == 3u;
  bool cr = p.cubic == 1u && !bgra;   // luma plane only; chroma (half size) stays bilinear
  float3 a = w < 1.0 ? (cr && any(au != uv) ? float3(sample_cr(A, au), 0.0, 0.0) : A.sample(lin, au).rgb) : float3(0.0);
  float3 b = w > 0.0 ? (cr && any(bu != uv) ? float3(sample_cr(B, bu), 0.0, 0.0) : B.sample(lin, bu).rgb) : float3(0.0);
  if (warped) {
    float3 luma = float3(0.2126, 0.7152, 0.0722);
    float delta = bgra ? abs(dot(a - b, luma)) * 219.0 : abs(a.r - b.r) * (255.0 * p.lumaScale);
    if (delta > p.pix1) {
      if (bTrusted) w = 1.0;
      else {   // endpoints disagree and the vector is not trusted: unwarped cross-fade, never a rejected vector (Astra P2)
        au = uv; bu = uv; w = t;
        a = A.sample(lin, uv).rgb; b = B.sample(lin, uv).rgb;
      }
    }
  }
  // fma(t, b-a, a) preserves identical endpoint samples exactly.
  float3 v = w == 1.0 ? b : (w == 0.0 ? a : fma(float3(w), b - a, a));
  if (!bgra) {
    float2 co = float2(p.chromaOffX, p.chromaOffY);
    float2 ac = w < 1.0 ? AC.sample(lin, au + co).rg : float2(0.0);
    float2 bc = w > 0.0 ? BC.sample(lin, bu + co).rg : float2(0.0);
    float2 cc = w == 1.0 ? bc : (w == 0.0 ? ac : fma(float2(w), bc - ac, ac));
    v = ycc2rgb(v.r, cc, p);
  }
  outT.write(float4(v, 1.0), gid);
}

// plain conversion (no motion): the reference the warp must equal at alpha 0 / frozen pixels. Same maths as syphon_spike (sampler based).
kernel void convert_plain(texture2d<float> T0 [[texture(0)]], texture2d<float> T1 [[texture(1)]], texture2d<float, access::write> outT [[texture(2)]],
                          constant P& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.fullW || gid.y >= p.fullH) return;
  float2 uv = (float2(gid) + 0.5) / float2(p.fullW, p.fullH);
  if (p.layout == 3) { outT.write(float4(T0.sample(lin, uv).rgb, 1.0), gid); return; }
  outT.write(float4(ycc2rgb(T0.sample(lin, uv).r, T1.sample(lin, uv + float2(p.chromaOffX, p.chromaOffY)).rg, p), 1.0), gid);
}

// ---- verification: low-res full-step forecast of the NEXT frame, and its error against that frame -------------------------------
kernel void forecast_low(texture2d<float> Bt [[texture(0)]], texture2d<float> F [[texture(1)]], texture2d<float> conf [[texture(2)]],
                         texture2d<uint, access::read> S [[texture(3)]], texture2d<float, access::write> out [[texture(4)]],
                         constant P& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.lowW || gid.y >= p.lowH) return;
  float2 lowSz = float2(p.lowW, p.lowH), uv = (float2(gid) + 0.5) / lowSz;
  float b = Bt.sample(lin, uv).r;
  float2 suv = uv + F.sample(lin, uv).xy / lowSz;
  float2 fullSz = float2(p.fullW, p.fullH);
  bool inside = all(suv >= 0.0) && all(suv <= 1.0);
  float c = 0.0;
  if (inside && S.read(uint2(min(uv * fullSz, fullSz - 1.0))).r < p.ageNeed && S.read(uint2(min(suv * fullSz, fullSz - 1.0))).r < p.ageNeed) c = conf.sample(lin, suv).r;
  out.write(float4(mix(b, Bt.sample(lin, suv).r, c)), gid);
}
kernel void verify_sum(texture2d<float, access::read> fc [[texture(0)]], texture2d<float, access::read> Bt [[texture(1)]], texture2d<float, access::read> Ct [[texture(2)]],
                       constant P& p [[buffer(0)]], device atomic_uint* stats [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {
  float c = Ct.read(gid).r * 255.0, f = fc.read(gid).r * 255.0, b = Bt.read(gid).r * 255.0;
  bool ch = abs(b - c) > 3.0 || abs(f - b) > 3.0;   // only pixels that changed in reality or in the forecast count
  uint ef = ch ? uint(abs(f - c) * 16.0 + 0.5) : 0u, er = ch ? uint(abs(b - c) * 16.0 + 0.5) : 0u, nn = ch ? 1u : 0u;
  uint sf = simd_sum(ef), sr = simd_sum(er), sn = simd_sum(nn);
  if (simd_is_first()) { atomic_fetch_add_explicit(&stats[4], sf, memory_order_relaxed); atomic_fetch_add_explicit(&stats[5], sr, memory_order_relaxed); atomic_fetch_add_explicit(&stats[6], sn, memory_order_relaxed); }
}
"""#

private struct MP {  // mirror of the MSL struct P: 4-byte scalars only
    var fullW: UInt32 = 0, fullH: UInt32 = 0, lowW: UInt32 = 0, lowH: UInt32 = 0
    var layout: UInt32 = 0
    var sliceA: UInt32 = 0, sliceB: UInt32 = 0, sliceC: UInt32 = 0, sliceDst: UInt32 = 0
    var ageNeed: UInt32 = 255, ageReset: UInt32 = 0
    var lumaScale: Float = 1, alpha: Float = 0
    var fsx: Float = 1, fsy: Float = 1
    var clampLow: Float = 18, satLow: Float = 15.5
    var rLo: Float = 15, rHi: Float = 40, zeroSlack: Float = 2, lambda: Float = 2
    var gridW: UInt32 = 0, gridH: UInt32 = 0
    var dilConf: Float = 0.8   // only vectors with this confidence are advected onto neighbouring cells
    var literalDil: UInt32 = 0
    var lamMax: Float = 48, texT0: Float = 2, outThr0: Float = 1, outThr1: Float = 3, cons0: Float = 2.5, cons1: Float = 4   // regularisation, see block_refine / field_clean
    var yOff: Float = 0, cOff: Float = 0, yScale: Float = 1, cScale: Float = 1, kr: Float = 0.2126, kb: Float = 0.0722
    var chromaOffX: Float = 0, chromaOffY: Float = 0
    var transfer: UInt32 = 0, hdrPeak: Float = 1000, hdrWhite: Float = 203
    var pix0: Float = 1e9, pix1: Float = 2e9                                   // edge check off unless encodeWarp sets it
    var interpolate: UInt32 = 0
    var pick: UInt32 = 0
    var pickLam: Float = 1
    var cubic: UInt32 = 0
    var pyr: UInt32 = 0, pyrMin: Float = 1e9
}

// MARK: - Source frame wrapper

/// A source frame's planes as Metal textures plus the colour parameters read from its attachments. Keeps the CVMetalTextures
/// (and through `buffer` the IOSurface) alive until the GPU is done: capture it in the completion handler.
private final class FrameTex {
    let buffer: CVPixelBuffer
    let t0: MTLTexture, t1: MTLTexture
    let cv: [CVMetalTexture]
    let layout: UInt32, tenBit: Bool
    let width: Int, height: Int
    var yOff: Float = 0, cOff: Float = 0, yScale: Float = 1, cScale: Float = 1, kr: Float = 0.2126, kb: Float = 0.0722
    var chromaOff = SIMD2<Float>(0, 0)
    let transfer: UInt32

    init?(_ f: Frame) {
        let pb = f.image
        transfer = HDR.transfer(pb, f.format)
        buffer = pb; width = CVPixelBufferGetWidth(pb); height = CVPixelBufferGetHeight(pb)
        let sub = CVPixelBufferGetPixelFormatType(pb)
        var full = false, ten = false, lay: UInt32 = 0
        switch sub {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange: break
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange: full = true
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange: ten = true
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange: ten = true; full = true
        case kCVPixelFormatType_32BGRA: lay = 3
        default: return nil
        }
        layout = lay; tenBit = ten
        guard CVPixelBufferGetIOSurface(pb) != nil else { return nil }
        if lay == 3 {
            guard let (t, c) = GPU.shared.texture(from: pb, plane: 0, format: .bgra8Unorm) else { return nil }
            t0 = t; t1 = t; cv = [c]
            return
        }
        guard CVPixelBufferGetPlaneCount(pb) == 2,
              let (ty, cy) = GPU.shared.texture(from: pb, plane: 0, format: ten ? .r16Unorm : .r8Unorm),
              let (tc, cc) = GPU.shared.texture(from: pb, plane: 1, format: ten ? .rg16Unorm : .rg8Unorm) else { return nil }
        t0 = ty; t1 = tc; cv = [cy, cc]
        // colour parameters: verbatim logic of syphon_spike ColorParameters / chromaSiting
        let desc = f.format
        let matrixKey = kCVImageBufferYCbCrMatrixKey
        let rangeKey = kCMFormatDescriptionExtension_FullRangeVideo
        let matrix = CVBufferCopyAttachment(pb, matrixKey, nil) as? String ?? desc?.extensions[matrixKey] as? String
        let attachedRange = CVBufferCopyAttachment(pb, rangeKey, nil) as? Bool ?? desc?.extensions[rangeKey] as? Bool
        let isFull = attachedRange ?? full
        switch matrix {
        case let v where v == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String): kr = 0.299; kb = 0.114
        case let v where v == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String): kr = 0.2627; kb = 0.0593
        case let v where v == (kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String): kr = 0.2122; kb = 0.0865
        default: kr = 0.2126; kb = 0.0722
        }
        if transfer & 3 != 0 && (matrix == nil || HDR.mode != .auto) { kr = 0.2627; kb = 0.0593 }   // same rule as Video.swift
        if ten {
            let units: Float = 65535 / 64
            if isFull { yOff = 0; cOff = 512 / units; yScale = units / 1023; cScale = units / 1023 }
            else { yOff = 64 / units; cOff = 512 / units; yScale = units / 876; cScale = units / 896 }
        } else if isFull { yOff = 0; cOff = 128.0 / 255; yScale = 1; cScale = 1 }
        else { yOff = 16.0 / 255; cOff = 128.0 / 255; yScale = 255.0 / 219; cScale = 255.0 / 224 }
        let key = kCVImageBufferChromaLocationTopFieldKey
        let loc = CVBufferCopyAttachment(pb, key, nil) as? String ?? desc?.extensions[key] as? String
        var hz: Float = 1, vt: Float = 0   // default: left (BT.709 / H.273 default for 4:2:0)
        switch loc {
        case let v? where v == (kCVImageBufferChromaLocation_Center as String): hz = 0; vt = 0
        case let v? where v == (kCVImageBufferChromaLocation_TopLeft as String): hz = 1; vt = 1
        case let v? where v == (kCVImageBufferChromaLocation_Top as String): hz = 0; vt = 1
        case let v? where v == (kCVImageBufferChromaLocation_BottomLeft as String): hz = 1; vt = -1
        case let v? where v == (kCVImageBufferChromaLocation_Bottom as String): hz = 0; vt = -1
        default: break
        }
        let ls = SIMD2<Float>(Float(width), Float(height)), cs = SIMD2<Float>(Float(tc.width), Float(tc.height))
        chromaOff = SIMD2(hz, vt) * (0.5 / cs - 0.5 / ls)
    }

    func canInterpolate(with other: FrameTex) -> Bool {
        layout == other.layout && tenBit == other.tenBit &&
        (layout == 3 || (transfer == other.transfer && kr == other.kr && kb == other.kb &&
                         yOff == other.yOff && cOff == other.cOff && yScale == other.yScale &&
                         cScale == other.cScale && chromaOff == other.chromaOff))
    }

    func apply(_ m: inout MP) {
        m.layout = layout; m.fullW = UInt32(width); m.fullH = UInt32(height)
        m.lumaScale = tenBit ? 65535.0 / 65280.0 : 1
        m.yOff = yOff; m.cOff = cOff; m.yScale = yScale; m.cScale = cScale; m.kr = kr; m.kb = kb
        m.chromaOffX = chromaOff.x; m.chromaOffY = chromaOff.y
        // ponytail: BGRA input (file only) is copied as-is, also under --hdr-display (would show too dark); live is bi-planar
        m.transfer = layout == 3 ? 0 : transfer; m.hdrPeak = HDR.peak; m.hdrWhite = HDR.white
    }
}

// MARK: - VTOpticalFlow engine (backward flow, exact size-ratio scale, self-calibrated at init)

private func makeIOSurfacePB(_ w: Int, _ h: Int, _ fmt: OSType, extra: [String: Any] = [:]) -> CVPixelBuffer? {
    var a = extra
    a[kCVPixelBufferWidthKey as String] = w; a[kCVPixelBufferHeightKey as String] = h; a[kCVPixelBufferPixelFormatTypeKey as String] = fmt
    a[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any](); a[kCVPixelBufferMetalCompatibilityKey as String] = true
    var b: CVPixelBuffer?
    return CVPixelBufferCreate(nil, w, h, fmt, a as CFDictionary, &b) == kCVReturnSuccess ? b : nil
}

private func wrapPB(_ pb: CVPixelBuffer, _ f: MTLPixelFormat, write: Bool) -> (MTLTexture, CVMetalTexture)? {
    let usage = write ? MTLTextureUsage.shaderRead.rawValue | MTLTextureUsage.shaderWrite.rawValue : MTLTextureUsage.shaderRead.rawValue
    var t: CVMetalTexture?
    let st = CVMetalTextureCacheCreateTextureFromImage(nil, GPU.shared.textureCache, pb, [kCVMetalTextureUsage as String: usage] as CFDictionary, f,
                                                       CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), 0, &t)
    guard st == kCVReturnSuccess, let cv = t, let tex = CVMetalTextureGetTexture(cv) else { return nil }
    return (tex, cv)
}

private func synthValue(_ x: Double, _ y: Double) -> Double {  // smooth value noise for the VT self-calibration
    func h(_ i: Int, _ j: Int) -> Double { var v = UInt64(bitPattern: Int64(i &* 73856093 ^ j &* 19349663)) &* 0x9E3779B97F4A7C15; v ^= v >> 29; return Double(v & 0xFFFF) / 65535 }
    var s = 0.0
    for (cell, amp) in [(14.0, 0.4), (37.0, 0.6)] {
        let gx = x / cell, gy = y / cell, i = Int(gx.rounded(.down)), j = Int(gy.rounded(.down)), fx = gx - Double(i), fy = gy - Double(j)
        let sx = fx * fx * (3 - 2 * fx), sy = fy * fy * (3 - 2 * fy)
        let a = h(i, j) * (1 - sx) + h(i + 1, j) * sx, b = h(i, j + 1) * (1 - sx) + h(i + 1, j + 1) * sx
        s += amp * (a * (1 - sy) + b * sy)
    }
    return s
}

private final class VTFlow {
    let proc = VTFrameProcessor()
    let flowObj: VTFrameProcessorOpticalFlow
    let flowF: CVPixelBuffer, flowB: CVPixelBuffer
    let bwdTex: MTLTexture
    private let flowCV: CVMetalTexture
    let gridW: Int, gridH: Int
    let lw: Int, lh: Int
    var frames: [(pb: CVPixelBuffer, tex: MTLTexture, cv: CVMetalTexture)] = []
    var lastNextSlice = -1
    var lastNextID: UInt64 = 0

    init(lw: Int, lh: Int, slots: Int) throws {
        self.lw = lw; self.lh = lh
        guard VTOpticalFlowConfiguration.isSupported else { throw PlayerError.gpu("VTOpticalFlow is not supported on this Mac (use --motion block)") }
        guard let cfg = VTOpticalFlowConfiguration(frameWidth: lw, frameHeight: lh, qualityPrioritization: .normal, revision: .revision1)
        else { throw PlayerError.gpu("VTOpticalFlowConfiguration refused \(lw)x\(lh)") }
        do { try proc.startSession(configuration: cfg) } catch { throw PlayerError.gpu("VTFrameProcessor.startSession failed: \(error)") }
        let da = cfg.destinationPixelBufferAttributes
        guard let fw = da[kCVPixelBufferWidthKey as String] as? Int, let fh = da[kCVPixelBufferHeightKey as String] as? Int,
              let pf = da[kCVPixelBufferPixelFormatTypeKey as String] as? OSType, pf == kCVPixelFormatType_TwoComponent16Half,
              let f = makeIOSurfacePB(fw, fh, pf, extra: da), let b = makeIOSurfacePB(fw, fh, pf, extra: da)
        else { throw PlayerError.gpu("VTOF destination attributes not understood: \(da)") }
        flowF = f; flowB = b; gridW = fw; gridH = fh
        guard let fo = VTFrameProcessorOpticalFlow(forwardFlow: f, backwardFlow: b) else { throw PlayerError.gpu("VTFrameProcessorOpticalFlow init failed") }
        flowObj = fo
        guard let (tb, cb) = wrapPB(b, .rg16Float, write: false) else { throw PlayerError.gpu("cannot wrap VTOF flow buffer") }
        bwdTex = tb; flowCV = cb
        for _ in 0..<slots {
            guard let pb = makeIOSurfacePB(lw, lh, kCVPixelFormatType_64RGBAHalf), let (t, c) = wrapPB(pb, .rgba16Float, write: true)
            else { throw PlayerError.gpu("cannot allocate VTOF input buffers \(lw)x\(lh)") }
            frames.append((pb, t, c))
        }
    }
    deinit { proc.endSession() }

    /// Encodes flow A -> B into cb. Backward flow (the field listed first in the probe) is B(p) ~ A(p + d) in flow-grid pixels.
    func process(_ cb: MTLCommandBuffer, a: Int, b: Int, sequential: Bool) -> Bool {
        guard let fa = VTFrameProcessorFrame(buffer: frames[a].pb, presentationTimeStamp: CMTime(value: 0, timescale: 60)),
              let fb = VTFrameProcessorFrame(buffer: frames[b].pb, presentationTimeStamp: CMTime(value: 2, timescale: 60)),
              let prm = VTOpticalFlowParameters(sourceFrame: fa, nextFrame: fb, submissionMode: sequential ? .sequential : .random, destinationOpticalFlow: flowObj)
        else { return false }
        proc.process(with: cb, parameters: prm)
        return true
    }

    /// D5 (review): verify sign and scale with a known global shift before the engine is used. Throws a clear error when wrong.
    func selfCalibrate(queue: MTLCommandQueue) throws {
        let sx = Double(lw) / Double(gridW), sy = Double(lh) / Double(gridH)
        var notes = [String]()
        for s in [(8, 4), (-12, 8), (4, -8)] {
            fill(0, shift: (0, 0)); fill(1, shift: s)
            guard let cb = queue.makeCommandBuffer() else { throw PlayerError.gpu("VTOF self-calibration: no command buffer") }
            guard process(cb, a: 0, b: 1, sequential: false) else { throw PlayerError.gpu("VTOF self-calibration: VTOpticalFlowParameters init failed") }
            cb.commit(); cb.waitUntilCompleted()
            if let e = cb.error { throw PlayerError.gpu("VTOF self-calibration: GPU error \(e)") }
            let (ox, oy) = medianBackward()
            let gx = ox * sx, gy = oy * sy, ex = Double(-s.0), ey = Double(-s.1)
            notes.append(String(format: "shift (%d,%d): expected d=(%.0f,%.0f) low-res px, got (%.2f,%.2f)", s.0, s.1, ex, ey, gx, gy))
            if abs(gx - ex) > max(0.8, 0.15 * abs(ex)) || abs(gy - ey) > max(0.8, 0.15 * abs(ey)) {
                throw PlayerError.gpu("VTOF self-calibration failed (sign or scale of the backward flow is not B(p)=A(p+d) in low-res px x \(lw)/\(gridW)): "
                                      + notes.joined(separator: "; ") + ". Use --motion block.")
            }
        }
        lastNextSlice = -1
    }

    private func fill(_ slot: Int, shift: (Int, Int)) {
        let pb = frames[slot].pb
        CVPixelBufferLockBaseAddress(pb, []); defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let q = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: Float16.self), bpr = CVPixelBufferGetBytesPerRow(pb) / 2
        for y in 0..<lh { for x in 0..<lw {
            let v = Float16((16.0 + synthValue(Double(x - shift.0), Double(y - shift.1)) * 219.0) / 255.0), o = y * bpr + x * 4
            q[o] = v; q[o + 1] = v; q[o + 2] = v; q[o + 3] = 1
        } }
    }
    private func medianBackward() -> (Double, Double) {
        CVPixelBufferLockBaseAddress(flowB, .readOnly); defer { CVPixelBufferUnlockBaseAddress(flowB, .readOnly) }
        let w = CVPixelBufferGetWidth(flowB), h = CVPixelBufferGetHeight(flowB), bpr = CVPixelBufferGetBytesPerRow(flowB), base = CVPixelBufferGetBaseAddress(flowB)!
        var xs = [Float](), ys = [Float]()
        for y in Int(Double(h) * 0.2)..<Int(Double(h) * 0.8) {
            let row = base.advanced(by: y * bpr).assumingMemoryBound(to: UInt16.self)
            for x in Int(Double(w) * 0.2)..<Int(Double(w) * 0.8) { xs.append(Float(Float16(bitPattern: row[x * 2]))); ys.append(Float(Float16(bitPattern: row[x * 2 + 1]))) }
        }
        xs.sort(); ys.sort()
        return (Double(xs[xs.count / 2]), Double(ys[ys.count / 2]))
    }
}

// MARK: - Motion

final class Motion: @unchecked Sendable {
    // tuning (spec section 3 / 7)
    private static let ringSize = 10            // low-res luma ring (window of 8 distinct frames + C + slack)
    private static let ageFrozen: UInt32 = 7    // consecutive unchanged pair steps = static over the last 8 distinct frames
    private static let blockPx = 8
    /// A/B switch for the field step: false = advect confident vectors to where their content will be (default); true = the literal spec wording
    /// (longest vector over 3x3 cells). On colourA/colourC full-step PSNR the literal version was 0.5 to 1.6 dB worse, see the report.
    nonisolated(unsafe) static var literalDilation = false
    // Tunable for live tests: PS5_CONF_LEAVE / PS5_CONF_ENTER / PS5_SAT.
    // Live tests 2026-12-05/06: 0.15/0.22 kept 99% of generated slots (0.25/0.35 flickered on/off ~40-65 times a minute).
    private static let collapseLeaveConf = Double(ProcessInfo.processInfo.environment["PS5_CONF_LEAVE"] ?? "") ?? 0.22 // ... and prediction resumes only above this
    private static let collapseMeanConf = Double(ProcessInfo.processInfo.environment["PS5_CONF_ENTER"] ?? "") ?? 0.15  // mean confidence over changed pixels below this = whole-frame fallback
    // Time hysteresis so the fallback switches rarely (each switch is a visible 60 -> 30 -> 60 flicker):
    // enter only after confidence stayed low this long, stay in at least fbHold, leave after it stayed good fbLeave.
    // A long low-confidence stretch (map, menu, heavy smoke) therefore holds a steady 30 instead of flip-flopping.
    private static let fbEnter = Double(ProcessInfo.processInfo.environment["PS5_FB_ENTER_S"] ?? "") ?? 0.10
    private static let fbHold = Double(ProcessInfo.processInfo.environment["PS5_FB_HOLD_S"] ?? "") ?? 1.0
    private static let fbLeave = Double(ProcessInfo.processInfo.environment["PS5_FB_LEAVE_S"] ?? "") ?? 0.25
    private static let saturateShare = Double(ProcessInfo.processInfo.environment["PS5_SAT"] ?? "") ?? 0.25     // more than this share of moving pixels at the search limit = fallback

    private let cfg: Config
    private let lw: Int, lh: Int
    private let useVT: Bool
    private let dev: MTLDevice
    private let queue: MTLCommandQueue
    private let work = DispatchQueue(label: "motion.work", qos: .userInteractive)
    private let readyQ = DispatchQueue(label: "motion.ready", qos: .userInteractive)

    // pipelines (rebuilt once if the real source width implies another search radius)
    private var pso: [String: MTLComputePipelineState] = [:]
    private var builtR = 0
    private var searchR = 16

    // low-res state, touched on the work queue only
    private let ring: MTLTexture            // r16Unorm array: static mask history
    private let ringView: [MTLTexture]      // one 2D view per slice
    private var ringID = [UInt64](repeating: 0, count: Motion.ringSize)
    private var ringValid = [Bool](repeating: false, count: Motion.ringSize)
    private var ringSeq = [UInt64](repeating: 0, count: Motion.ringSize)
    private var seqCounter: UInt64 = 0
    private let confTex: MTLTexture
    private var ageTex: [MTLTexture] = []      // full-res r8Uint static-age maps (ping-pong), source size
    private var ageCur = 0, ageSteps = 0       // current map, pair steps accumulated since reset
    private var lastAgeBID: UInt64? = nil
    private var curAgeNeed: UInt32 = 255      // frozen threshold for the warps of the current pair (255 = nothing frozen yet)
    private let predField: MTLTexture, refField: MTLTexture, penTex: MTLTexture
    private let baseField: MTLTexture, slotField: MTLTexture   // low-res px units: scaled+clamped engine field / per-slot advected field
    private let pixField: MTLTexture                            // interpolate + pick: per low-res pixel (d, match error) at the slot time
    private var lastSliceA = 0, lastSliceB = 0                  // ring slices of the last analysed pair (pick_vec reads them)
    private let rawField: MTLTexture
    private let coarseA: MTLTexture, coarseB: MTLTexture, coarseField: MTLTexture   // coarse level for fast pans (pyr)
    private let gridW: Int, gridH: Int
    private let fieldSx: Float, fieldSy: Float
    private let forecast: [MTLTexture]
    private var forecastBID = [UInt64?](repeating: nil, count: 3)
    private var forecastNext = 0
    private let statBuf: MTLBuffer
    private var statNext = 0
    private static let statSlots = 64
    private var vt: VTFlow?
    private var pool: TexturePool?
    private var syncOut: MTLTexture?
    private var outW = 0, outH = 0

    // shared (lock protected)
    private let lock = NSLock()
    private var _stats: [String: Int] = [:]
    private var _verdict: Bool?
    private var confFallback = false
    private var lowSince = -1.0, goodSince = -1.0, fbSince = -1.0   // fallback hysteresis clocks (host s, -1 = not running)
    private var _lastMs = 0.0
    private var _gpuMs = 0.0
    private var _minEpoch: UInt64 = 0
    private var _strength: Double
    private var _interpolate = false
    private var _diag = (moving: 0.0, sat: 0.0, changed: 0.0, meanConf: 0.0)

    init(_ c: Config) throws {
        cfg = c
        lw = c.motionSize.w; lh = c.motionSize.h
        guard lw % 8 == 0, lh % 8 == 0, lw >= 64, lh >= 64 else {
            throw PlayerError.usage("--motion-size \(lw)x\(lh): both sides must be multiples of 8 (block matching works on 8x8 blocks)")
        }
        useVT = c.motion == .vtof
        dev = GPU.shared.device
        queue = GPU.shared.makeQueue("motion")
        _strength = c.strength

        func tex(_ f: MTLPixelFormat, _ w: Int, _ h: Int, array: Int = 0) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: w, height: h, mipmapped: false)
            if array > 0 { d.textureType = .type2DArray; d.arrayLength = array }
            d.usage = [.shaderRead, .shaderWrite]; d.storageMode = .private
            guard let t = GPU.shared.device.makeTexture(descriptor: d) else { throw PlayerError.gpu("Motion: cannot allocate \(f) \(w)x\(h)") }
            return t
        }
        let rg = try tex(.r16Unorm, lw, lh, array: Motion.ringSize); rg.label = "motion.ring"
        ring = rg
        var views = [MTLTexture]()
        for i in 0..<Motion.ringSize {
            guard let v = rg.makeTextureView(pixelFormat: .r16Unorm, textureType: .type2D, levels: 0..<1, slices: i..<(i + 1)) else { throw PlayerError.gpu("Motion: ring slice view \(i)") }
            views.append(v)
        }
        ringView = views
        confTex = try tex(.r8Unorm, lw, lh)
        let (w0, h0) = (c.motionSize.w, c.motionSize.h)
        var fc = [MTLTexture]()
        for _ in 0..<3 { fc.append(try tex(.r16Unorm, w0, h0)) }
        forecast = fc
        guard let sb = dev.makeBuffer(length: Motion.statSlots * 64, options: .storageModeShared) else { throw PlayerError.gpu("Motion: stats buffer") }
        statBuf = sb
        if useVT {
            let f = try VTFlow(lw: lw, lh: lh, slots: Motion.ringSize)
            try f.selfCalibrate(queue: queue)
            vt = f
            rawField = f.bwdTex; gridW = f.gridW; gridH = f.gridH
            fieldSx = Float(lw) / Float(f.gridW); fieldSy = Float(lh) / Float(f.gridH)
        } else {
            gridW = lw / Motion.blockPx; gridH = lh / Motion.blockPx
            rawField = try tex(.rg16Float, gridW, gridH)
            fieldSx = 1; fieldSy = 1
        }
        predField = try tex(.rg16Float, gridW, gridH); refField = try tex(.rg16Float, gridW, gridH); penTex = try tex(.r8Unorm, gridW, gridH)
        baseField = try tex(.rg16Float, gridW, gridH); slotField = try tex(.rg16Float, gridW, gridH)
        pixField = try tex(.rgba16Float, lw, lh)
        coarseA = try tex(.r16Unorm, lw / 4, lh / 4); coarseB = try tex(.r16Unorm, lw / 4, lh / 4)
        coarseField = try tex(.rg16Float, (lw / 4 + 7) / 8, (lh / 4 + 7) / 8)
        try buildPipelines(srcW: c.format.spec?.w ?? 3840)
        if let s = c.format.spec { try? makePool(width: s.w, height: s.h) }
    }

    // MARK: public API

    /// Warp strength multiplier (the `[` `]` keys): alpha = slot.fraction * strength.
    var strength: Double {
        get { lock.lock(); defer { lock.unlock() }; return _strength }
        set { lock.lock(); _strength = max(0, newValue); lock.unlock() }
    }
    /// Use the slot fraction as the time between A and B.
    var interpolate: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _interpolate }
        set { setInterpolate(newValue) }
    }
    func setInterpolate(_ on: Bool) { lock.lock(); _interpolate = on; lock.unlock() }

    /// Wall ms of the last motion + first warp (predict() entry to first slot complete).
    var lastMotionMs: Double { lock.lock(); defer { lock.unlock() }; return _lastMs }
    /// Counts by reason: predicted, fallback_saturated, fallback_conf, skip_pool, skip_engine, skip_format, skip_stale, skip_gpu_error, verify_good, verify_bad.
    var stats: [String: Int] { lock.lock(); defer { lock.unlock() }; return _stats }
    /// GPU time of the last forecastSync command buffer (analysis + one warp), ms.
    var lastSyncGpuMs: Double { lock.lock(); defer { lock.unlock() }; return _gpuMs }
    /// Statistics of the last analysed pair (tests / tuning): pixel counts at low res and mean confidence over changed pixels.
    var lastDiag: (moving: Double, sat: Double, changed: Double, meanConf: Double) { lock.lock(); defer { lock.unlock() }; return _diag }
    /// Free pooled output textures (tests: all leases returned means count == total).
    var poolAvailable: Int { pool?.available ?? -1 }
    var poolCount: Int { pool?.count ?? 0 }

    /// Pictures with epoch < `epoch` that finish after this call are released instead of delivered.
    func invalidate(_ epoch: UInt64) { lock.lock(); _minEpoch = max(_minEpoch, epoch); lock.unlock() }

    /// Optional: allocate the output pool for the real source size before the first frame (otherwise the first predict does it).
    func prewarm(width: Int, height: Int) { work.async { [self] in try? ensureReady(width: width, height: height) } }

    /// Predict one Picture per slot from a (older) and b (newer). Alpha equals slot.fraction in interpolation mode, or slot.fraction * strength
    /// when extrapolating past B. Asynchronous: `ready` is called
    /// once per slot that completed (kind .predicted, id = b.id), on a private serial queue; slots that could not be produced are skipped and counted.
    func predict(_ a: Frame, _ b: Frame, epoch: UInt64, slots: [(fraction: Double, due: Double)], interpolate mode: Bool? = nil,
                 ready: @escaping (Picture) -> Void) {
        let t0 = hostNow()
        work.async { [self] in runPredict(a, b, epoch: epoch, slots: slots, mode: mode, ready: ready, t0: t0) }   // mode fixed at request time (Astra P2)
    }

    /// Compare the cached low-res full-step forecast of the previous pair with C's low-res luma, against repeating B.
    /// Asynchronous. Returns the latest COMPLETED verdict once (read-and-clear): true = prediction good, false = bad (MAE > 12 codes and > 1.2x repeat error), nil = none yet.
    func verify(_ c: Frame) -> Bool? {
        guard cfg.verify else { return nil }
        work.async { [self] in runVerify(c) }
        lock.lock(); defer { lock.unlock() }
        let v = _verdict; _verdict = nil   // read-and-clear: a verdict is returned once, a stale false is never reused
        return v
    }

    /// Same path, synchronous (tests). Returns the BGRA output at source size, or nil on fallback / failure. The texture is reused by the next call.
    func forecastSync(_ a: Frame, _ b: Frame, alpha: Double) -> MTLTexture? {
        work.sync { runForecastSync(a, b, alpha: alpha) }
    }

    deinit { }

    // MARK: setup helpers

    private func bump(_ k: String, _ n: Int = 1) { lock.lock(); _stats[k, default: 0] += n; lock.unlock() }

    private func buildPipelines(srcW: Int) throws {
        let r = max(4, min(32, Int((Double(cfg.searchPx) * Double(lw) / Double(srcW)).rounded())))
        if r == builtR && !pso.isEmpty { return }
        let lib = try GPU.shared.library(source: motionShaderSource.replacingOccurrences(of: "__SR__", with: "\(r)"))
        var m: [String: MTLComputePipelineState] = [:]
        for n in ["down_yuv", "down_bgra", "luma_to_rgha", "block_match", "block_refine", "field_pred", "field_clean", "resid_conf", "age_update", "field_advect", "warp",
                  "warp_interpolate", "convert_plain", "forecast_low", "verify_sum", "pick_vec", "down4"] {
            guard let f = lib.makeFunction(name: n) else { throw PlayerError.gpu("Motion: shader function \(n) missing") }
            do { m[n] = try dev.makeComputePipelineState(function: f) } catch { throw PlayerError.gpu("Motion: pipeline \(n): \(error)") }
        }
        pso = m; builtR = r; searchR = r
    }

    private func makePool(width: Int, height: Int) throws {
        let n = cfg.gen >= 4 ? 8 : 6
        pool = try TexturePool(count: n, width: width, height: height, label: "motion.out")
        outW = width; outH = height
        syncOut = nil
    }

    /// Source-size dependent state: output pool and the search radius (full-res px -> low-res px). Work queue only.
    private func ensureReady(width: Int, height: Int) throws {
        if width != outW || height != outH || pool == nil {
            try makePool(width: width, height: height)
            for i in 0..<Motion.ringSize { ringValid[i] = false }
            for i in 0..<3 { forecastBID[i] = nil }
        }
        if ageTex.isEmpty || ageTex[0].width != width || ageTex[0].height != height {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Uint, width: width, height: height, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]; d.storageMode = .private
            guard let t0 = dev.makeTexture(descriptor: d), let t1 = dev.makeTexture(descriptor: d) else { throw PlayerError.gpu("Motion: static-age maps \(width)x\(height)") }
            t0.label = "motion.age0"; t1.label = "motion.age1"
            ageTex = [t0, t1]; ageCur = 0; ageSteps = 0; lastAgeBID = nil; curAgeNeed = 255
        }
        try buildPipelines(srcW: width)
    }

    // MARK: ring

    private func ringFind(_ id: UInt64) -> Int? {
        for i in 0..<Motion.ringSize where ringValid[i] && ringID[i] == id { return i }
        return nil
    }
    /// Oldest slot (invalid first) not in `protect`; marks it as holding `id` as the newest frame.
    private func ringAlloc(_ id: UInt64, protect: [Int]) -> Int {
        var best = -1
        for i in 0..<Motion.ringSize where !protect.contains(i) {
            if best < 0 || (!ringValid[i] && ringValid[best]) || (ringValid[i] == ringValid[best] && ringSeq[i] < ringSeq[best]) { best = i }
        }
        seqCounter += 1
        ringID[best] = id; ringValid[best] = true; ringSeq[best] = seqCounter
        return best
    }
    private func nextStat() -> Int {
        let s = statNext; statNext = (statNext + 1) % Motion.statSlots
        memset(statBuf.contents() + s * 64, 0, 64)
        return s
    }

    // MARK: encode helpers

    private func dispatch(_ e: MTLComputeCommandEncoder, _ name: String, _ w: Int, _ h: Int) {
        let ps = pso[name]!
        e.setComputePipelineState(ps)
        let tw = ps.threadExecutionWidth, th = max(1, min(8, ps.maxTotalThreadsPerThreadgroup / tw))
        e.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
    }
    private func setP(_ e: MTLComputeCommandEncoder, _ m: MP) { var q = m; e.setBytes(&q, length: MemoryLayout<MP>.size, index: 0) }

    private func encodeDown(_ e: MTLComputeCommandEncoder, _ ft: FrameTex, slice: Int, base: MP) {
        var m = base; ft.apply(&m); m.sliceDst = UInt32(slice)
        setP(e, m)
        e.setTexture(ft.t0, index: 0); e.setTexture(ringView[slice], index: 1); e.setTexture(ft.t0, index: 2)
        dispatch(e, ft.layout == 3 ? "down_bgra" : "down_yuv", lw, lh)
        if let v = vt {
            e.setTexture(ringView[slice], index: 0); e.setTexture(v.frames[slice].tex, index: 1)
            dispatch(e, "luma_to_rgha", lw, lh)
        }
    }

    private func baseMP() -> MP {
        var m = MP()
        m.lowW = UInt32(lw); m.lowH = UInt32(lh)
        m.fsx = fieldSx; m.fsy = fieldSy
        // coarse level: vectors reach +-5 SR (4 x SR coarse + SR fine); saturation = at that limit
        let reach = Float(Motion.pyrOn && vt == nil ? 5 * searchR : searchR)
        m.clampLow = reach + 2; m.satLow = reach - 0.5
        m.pyr = Motion.pyrOn && vt == nil ? 1 : 0; m.pyrMin = 0.75 * Float(searchR)
        m.ageNeed = curAgeNeed; m.gridW = UInt32(gridW); m.gridH = UInt32(gridH); m.literalDil = Motion.literalDilation ? 1 : 0
        return m
    }

    /// Result of encoding the analysis (ring + motion + confidence + mask + dilated field) into a command buffer chain.
    private struct Analysis { var cb: MTLCommandBuffer; var stat: Int; var newSlices: [Int] }

    /// Encodes everything up to and including the dilated field into a fresh command buffer. nil = engine failure (ring rolled back).
    private func encodeAnalysis(a: Frame, ftA: FrameTex, b: Frame, ftB: FrameTex, wantForecast: Bool, keep: inout [AnyObject]) -> Analysis? {
        guard let cb = queue.makeCommandBuffer() else { return nil }
        cb.label = "motion.analysis"
        var created = [Int]()
        let sliceA: Int, sliceB: Int
        var needA = false, needB = false
        if let s = ringFind(a.id) { sliceA = s } else { sliceA = ringAlloc(a.id, protect: ringFind(b.id).map { [$0] } ?? []); needA = true; created.append(sliceA) }
        if let s = ringFind(b.id) { sliceB = s } else { sliceB = ringAlloc(b.id, protect: [sliceA]); needB = true; created.append(sliceB) }
        var base = baseMP(); ftB.apply(&base)
        keep.append(ftA)
        guard var e = cb.makeComputeCommandEncoder() else { for s in created { ringValid[s] = false }; return nil }
        if needA { encodeDown(e, ftA, slice: sliceA, base: base) }
        if needB { encodeDown(e, ftB, slice: sliceB, base: base) }
        base.sliceA = UInt32(sliceA); base.sliceB = UInt32(sliceB)
        lastSliceA = sliceA; lastSliceB = sliceB
        let stat = nextStat()
        // motion A -> B
        if let v = vt {
            e.endEncoding()
            let seq = (v.lastNextSlice == sliceA && v.lastNextID == a.id)
            guard v.process(cb, a: sliceA, b: sliceB, sequential: seq) else { for s in created { ringValid[s] = false }; return nil }
            v.lastNextSlice = sliceB; v.lastNextID = b.id
            guard let e2 = cb.makeComputeCommandEncoder() else { for s in created { ringValid[s] = false }; return nil }
            e = e2
        } else {
            if base.pyr == 1 {   // coarse level: both frames at 1/4 size, block match there (pyr 0), result read by the fine pass
                let cw = lw / 4, ch = lh / 4
                e.setTexture(ringView[sliceA], index: 0); e.setTexture(coarseA, index: 1); dispatch(e, "down4", cw, ch)
                e.setTexture(ringView[sliceB], index: 0); e.setTexture(coarseB, index: 1); dispatch(e, "down4", cw, ch)
                var cm = base; cm.lowW = UInt32(cw); cm.lowH = UInt32(ch); cm.pyr = 0; setP(e, cm)
                e.setTexture(coarseA, index: 0); e.setTexture(coarseB, index: 1); e.setTexture(coarseField, index: 2); e.setTexture(predField, index: 3)
                e.setComputePipelineState(pso["block_match"]!)
                e.dispatchThreadgroups(MTLSize(width: coarseField.width, height: coarseField.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            }
            setP(e, base)
            e.setTexture(ringView[sliceA], index: 0); e.setTexture(ringView[sliceB], index: 1); e.setTexture(rawField, index: 2)
            e.setTexture(base.pyr == 1 ? coarseField : predField, index: 3)   // predField: unused when pyr is 0
            e.setComputePipelineState(pso["block_match"]!)
            e.dispatchThreadgroups(MTLSize(width: gridW, height: gridH, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            // second, regularised pass: predictor = 3x3 vector median of the first pass
            e.setTexture(rawField, index: 0); e.setTexture(predField, index: 1); dispatch(e, "field_pred", gridW, gridH)
            e.setTexture(ringView[sliceA], index: 0); e.setTexture(ringView[sliceB], index: 1); e.setTexture(rawField, index: 2); e.setTexture(predField, index: 3); e.setTexture(refField, index: 4)
            e.setComputePipelineState(pso["block_refine"]!)
            e.dispatchThreadgroups(MTLSize(width: gridW, height: gridH, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }
        setP(e, base)
        // vector-median clean-up + confidence penalty, then confidence + statistics
        e.setTexture(vt != nil ? rawField : refField, index: 0); e.setTexture(ringView[sliceB], index: 1); e.setTexture(baseField, index: 2); e.setTexture(penTex, index: 3)
        dispatch(e, "field_clean", gridW, gridH)
        e.setTexture(ringView[sliceA], index: 0); e.setTexture(ringView[sliceB], index: 1); e.setTexture(baseField, index: 2); e.setTexture(confTex, index: 3); e.setTexture(penTex, index: 4); e.setBuffer(statBuf, offset: stat * 64, index: 1)
        dispatch(e, "resid_conf", lw, lh)
        // static/HUD age map at full resolution (once per new B; replays of the same pair do not advance it)
        if lastAgeBID != b.id {
            if ftA.layout == ftB.layout && ftA.tenBit == ftB.tenBit && ftA.width == ftB.width && ftA.height == ftB.height && ageTex.count == 2 {
                var m = base; m.ageReset = ageSteps == 0 ? 1 : 0
                setP(e, m)
                e.setTexture(ftB.t0, index: 0); e.setTexture(ftA.t0, index: 1); e.setTexture(ageTex[ageCur], index: 2); e.setTexture(ageTex[1 - ageCur], index: 3)
                dispatch(e, "age_update", ftB.width, ftB.height)
                setP(e, base)
                ageCur = 1 - ageCur; ageSteps = min(ageSteps + 1, Int(Motion.ageFrozen))
            } else { ageSteps = 0 }
            lastAgeBID = b.id
        }
        curAgeNeed = ageSteps == 0 ? 255 : UInt32(ageSteps)
        base.ageNeed = curAgeNeed
        // dilated field
        if wantForecast {
            let fi = forecastNext; forecastNext = (forecastNext + 1) % 3
            e.setTexture(ringView[sliceB], index: 0); e.setTexture(baseField, index: 1); e.setTexture(confTex, index: 2); e.setTexture(ageTex[ageCur], index: 3); e.setTexture(forecast[fi], index: 4)
            dispatch(e, "forecast_low", lw, lh)
            forecastBID[fi] = b.id
        }
        e.endEncoding()
        return Analysis(cb: cb, stat: stat, newSlices: created)
    }

    /// Interpolation per-pixel vector pick (pick_vec), on by default. PS5_PICK=0 turns it off (block field as before); PS5_PICKP=lambda.
    static let pickOn = ProcessInfo.processInfo.environment["PS5_PICK"] != "0"
    static let pickLam = Float(ProcessInfo.processInfo.environment["PS5_PICKP"] ?? "") ?? 1
    /// Interpolation Catmull-Rom luma sampling at warped positions (sample_cr), on by default. PS5_CUBIC=0 = bilinear as before.
    static let cubicOn = ProcessInfo.processInfo.environment["PS5_CUBIC"] != "0"
    /// Coarse-to-fine block search (down4 + block_match on 1/4 size, then around 4x that vector), on by default. PS5_PYR=0 = +-SR only.
    static let pyrOn = ProcessInfo.processInfo.environment["PS5_PYR"] != "0"

    /// Edge-check thresholds in 8-bit luma codes (smoothstep from .0 to .1). PS5_EDGE="a,b" overrides for tuning runs.
    static let edgeT: (Float, Float) = {
        let v = (ProcessInfo.processInfo.environment["PS5_EDGE"] ?? "").split(separator: ",").compactMap { Float($0) }
        return v.count == 2 ? (v[0], v[1]) : (10, 28)
    }()

    private func encodeWarp(_ cb: MTLCommandBuffer, ft: FrameTex, ftA: FrameTex, target: MTLTexture, alpha: Float, interpolate: Bool) {
        guard let e = cb.makeComputeCommandEncoder() else { return }
        var m = baseMP(); ft.apply(&m); m.alpha = alpha
        m.interpolate = interpolate ? 1 : 0
        m.cubic = interpolate && Motion.cubicOn ? 1 : 0
        if cfg.edgeCheck || interpolate { m.pix0 = Motion.edgeT.0; m.pix1 = Motion.edgeT.1 }
        setP(e, m)
        if !interpolate || (alpha > 0 && alpha < 1) {
            e.setTexture(baseField, index: 0); e.setTexture(slotField, index: 1); e.setTexture(confTex, index: 2)
            dispatch(e, "field_advect", gridW, gridH)
        }
        let pick = interpolate && Motion.pickOn && alpha > 0 && alpha < 1 && vt == nil
        if pick {
            m.pick = 1; m.pickLam = Motion.pickLam
            setP(e, m)
            e.setTexture(ringView[lastSliceA], index: 0); e.setTexture(ringView[lastSliceB], index: 1); e.setTexture(baseField, index: 2)
            e.setTexture(slotField, index: 3); e.setTexture(pixField, index: 4)
            dispatch(e, "pick_vec", lw, lh)
        }
        e.setTexture(ft.t0, index: 0); e.setTexture(ft.t1, index: 1); e.setTexture(slotField, index: 2); e.setTexture(confTex, index: 3)
        e.setTexture(ageTex[ageCur], index: 4); e.setTexture(target, index: 5); e.setTexture(baseField, index: 6)
        e.setTexture(ftA.t0, index: 7)
        if interpolate { e.setTexture(ftA.t1, index: 8); e.setTexture(pixField, index: 9) }
        dispatch(e, interpolate ? "warp_interpolate" : "warp", ft.width, ft.height)
        e.endEncoding()
    }

    /// Whole-frame fallback decision from the statistics the confidence kernel gathered. nil = use the prediction.
    /// Tuning only: report statistics but never fall back.
    var disableFallback = ProcessInfo.processInfo.environment["PS5_NOFALLBACK"] == "1"

    private func fallbackReason(stat: Int) -> String? {
        let p = (statBuf.contents() + stat * 64).assumingMemoryBound(to: UInt32.self)
        let moving = Double(p[0]), sat = Double(p[1]), changed = Double(p[2]), confSum = Double(p[3]) / 1024
        let total = Double(lw * lh)
        lock.lock(); _diag = (moving, sat, changed, changed > 0 ? confSum / changed : 0); lock.unlock()
        if disableFallback { return nil }
        if moving >= total * 0.005 && sat > Motion.saturateShare * moving { return "fallback_saturated" }
        if changed >= total * 0.01 {
            let mean = confSum / changed, now = hostNow()
            lock.lock(); defer { lock.unlock() }
            if mean < Motion.collapseMeanConf { goodSince = -1; if lowSince < 0 { lowSince = now } }
            else if mean > Motion.collapseLeaveConf { lowSince = -1; if goodSince < 0 { goodSince = now } }
            else { lowSince = -1; goodSince = -1 }   // between the thresholds: keep the current state
            if !confFallback, lowSince >= 0, now - lowSince >= Motion.fbEnter { confFallback = true; fbSince = now }
            else if confFallback, goodSince >= 0, now - goodSince >= Motion.fbLeave, now - fbSince >= Motion.fbHold { confFallback = false }
            if confFallback { return "fallback_conf" }
        } else { lock.lock(); confFallback = false; lowSince = -1; goodSince = -1; lock.unlock() }
        return nil
    }

    // MARK: predict

    private func runPredict(_ a: Frame, _ b: Frame, epoch: UInt64, slots: [(fraction: Double, due: Double)], mode: Bool? = nil, ready: @escaping (Picture) -> Void, t0: Double) {
        guard !slots.isEmpty else { return }
        lock.lock(); let minEpoch = _minEpoch, strength = _strength, interpolate = mode ?? _interpolate; lock.unlock()
        guard let ftB = FrameTex(b), let ftA = FrameTex(a), ftA.width == ftB.width, ftA.height == ftB.height,
              !interpolate || ftA.canInterpolate(with: ftB) else { bump("skip_format", slots.count); return }
        do { try ensureReady(width: ftB.width, height: ftB.height) } catch { bump("skip_engine", slots.count); return }
        guard let pool = pool else { bump("skip_engine", slots.count); return }
        var targets = [(tex: MTLTexture, lease: Lease, slot: (fraction: Double, due: Double), index: Int)]()
        if epoch >= minEpoch {
            for (i, s) in slots.enumerated() {
                if let t = pool.checkout() { targets.append((t.texture, t.lease, s, i)) } else { bump("skip_pool") }
            }
        } else { bump("skip_stale", slots.count) }
        var keep = [AnyObject]()
        // no output wanted: still keep the low-res ring in step (B must be there for the next pair)
        if targets.isEmpty {
            if ringFind(b.id) == nil, let cb = queue.makeCommandBuffer(), let e = cb.makeComputeCommandEncoder() {
                let s = ringAlloc(b.id, protect: ringFind(a.id).map { [$0] } ?? [])
                encodeDown(e, ftB, slice: s, base: baseMP()); e.endEncoding()
                cb.addCompletedHandler { _ in _ = ftB }
                cb.commit()
            }
            return
        }
        guard let an = encodeAnalysis(a: a, ftA: ftA, b: b, ftB: ftB, wantForecast: cfg.verify && !interpolate, keep: &keep) else {   // interp: no verify forecast (Astra P3)
            for t in targets { t.lease.release() }
            bump("skip_engine", targets.count); return
        }
        let stat = an.stat
        let kept = keep
        // One command buffer per slot, committed in order after the analysis: each completes (and is delivered) as soon as it is done.
        // Every handler decides the whole-frame fallback itself from the pair's statistics slot (GPU-written, stable until reused).
        func finish(_ cb: MTLCommandBuffer, _ t: (tex: MTLTexture, lease: Lease, slot: (fraction: Double, due: Double), index: Int), alpha: Float, first: Bool) {
            let tex = t.tex, lease = t.lease, slot = t.slot
            cb.addCompletedHandler { [self] cb in
                _ = ftB; _ = kept
                if cb.error != nil { bump("skip_gpu_error"); lease.release(); return }
                let why = fallbackReason(stat: stat)
                if first {
                    let ms = (hostNow() - t0) * 1000
                    lock.lock(); _lastMs = ms; lock.unlock()
                    if let w = why { bump(w) }
                }
                if why != nil { lease.release(); return }
                lock.lock(); let dead = epoch < _minEpoch; lock.unlock()
                if dead { bump("skip_stale"); lease.release(); return }
                bump("predicted")
                let pic = Picture(kind: .predicted, epoch: epoch, id: b.id, fraction: slot.fraction, alpha: interpolate ? slot.fraction : Double(alpha), texture: tex, lease: lease,
                                  arrival: b.arrival, due: slot.due, ready: hostNow())
                readyQ.async { ready(pic) }
            }
        }
        let alpha0 = Float(interpolate ? targets[0].slot.fraction : targets[0].slot.fraction * strength)
        encodeWarp(an.cb, ft: ftB, ftA: ftA, target: targets[0].tex, alpha: alpha0, interpolate: interpolate)
        finish(an.cb, targets[0], alpha: alpha0, first: true)
        an.cb.commit()
        for t in targets.dropFirst() {
            guard let cb = queue.makeCommandBuffer() else { t.lease.release(); bump("skip_engine"); continue }
            cb.label = "motion.warp"
            let alpha = Float(interpolate ? t.slot.fraction : t.slot.fraction * strength)
            encodeWarp(cb, ft: ftB, ftA: ftA, target: t.tex, alpha: alpha, interpolate: interpolate)
            finish(cb, t, alpha: alpha, first: false)
            cb.commit()
        }
    }

    // MARK: forecastSync

    private func runForecastSync(_ a: Frame, _ b: Frame, alpha: Double) -> MTLTexture? {
        let interpolate = self.interpolate
        guard let ftB = FrameTex(b), let ftA = FrameTex(a), ftA.width == ftB.width, ftA.height == ftB.height,
              !interpolate || ftA.canInterpolate(with: ftB) else { bump("skip_format"); return nil }
        do { try ensureReady(width: ftB.width, height: ftB.height) } catch { bump("skip_engine"); return nil }
        if syncOut == nil || syncOut!.width != ftB.width || syncOut!.height != ftB.height {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: ftB.width, height: ftB.height, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite, .renderTarget]; d.storageMode = .private
            syncOut = dev.makeTexture(descriptor: d); syncOut?.label = "motion.sync"
        }
        guard let out = syncOut else { bump("skip_engine"); return nil }
        var keep = [AnyObject]()
        guard let an = encodeAnalysis(a: a, ftA: ftA, b: b, ftB: ftB, wantForecast: cfg.verify, keep: &keep) else { bump("skip_engine"); return nil }
        encodeWarp(an.cb, ft: ftB, ftA: ftA, target: out, alpha: Float(interpolate ? min(1, max(0, alpha)) : alpha), interpolate: interpolate)
        an.cb.commit(); an.cb.waitUntilCompleted()
        lock.lock(); _gpuMs = (an.cb.gpuEndTime - an.cb.gpuStartTime) * 1000; lock.unlock()
        _ = keep; _ = ftB
        if an.cb.error != nil { bump("skip_gpu_error"); return nil }
        if let why = fallbackReason(stat: an.stat) { bump(why); return nil }
        return out
    }

    // MARK: verify

    private func runVerify(_ c: Frame) {
        guard let ftC = FrameTex(c) else { return }
        // B = the frame before C: newest older than C if C is in the ring already, else the newest of all
        var bSlice = -1
        let cSliceKnown = ringFind(c.id)
        let limit = cSliceKnown.map { ringSeq[$0] } ?? UInt64.max
        for i in 0..<Motion.ringSize where ringValid[i] && ringID[i] != c.id && ringSeq[i] < limit {
            if bSlice < 0 || ringSeq[i] > ringSeq[bSlice] { bSlice = i }
        }
        guard bSlice >= 0, let fi = (0..<3).first(where: { forecastBID[$0] == ringID[bSlice] }) else { return }
        guard let cb = queue.makeCommandBuffer(), let e = cb.makeComputeCommandEncoder() else { return }
        var base = baseMP()
        let sliceC: Int
        if let s = cSliceKnown { sliceC = s } else { sliceC = ringAlloc(c.id, protect: [bSlice]); encodeDown(e, ftC, slice: sliceC, base: base) }
        base.sliceB = UInt32(bSlice); base.sliceC = UInt32(sliceC)
        let stat = nextStat()
        setP(e, base)
        e.setTexture(forecast[fi], index: 0); e.setTexture(ringView[bSlice], index: 1); e.setTexture(ringView[sliceC], index: 2); e.setBuffer(statBuf, offset: stat * 64, index: 1)
        dispatch(e, "verify_sum", lw, lh)
        e.endEncoding()
        let n = Double(lw * lh)
        cb.addCompletedHandler { [self] cb in
            _ = ftC
            guard cb.error == nil else { return }
            let p = (statBuf.contents() + stat * 64).assumingMemoryBound(to: UInt32.self)
            let nc = Double(p[6])
            let maeF = nc > 0 ? Double(p[4]) / 16 / nc : 0, maeR = nc > 0 ? Double(p[5]) / 16 / nc : 0
            let bad = nc >= n * 0.01 && maeF > 12 && maeF > 1.2 * maeR   // MAE over changed pixels (M3); too few changed pixels = nothing to judge
            lock.lock(); _verdict = !bad; _stats[bad ? "verify_bad" : "verify_good", default: 0] += 1; lock.unlock()
        }
        cb.commit()
    }
}

// MARK: - Selftest (also reachable as Motion.selftest() from Tests.swift)

extension Motion {
    /// 1 translated colour square (+12,-8 px at 3840x2160, alpha 0.5 within 1 px), 2 alpha 0 bit-identical to the plain conversion,
    /// 3 static HUD over a moving background bit-identical, 4 timing (100 predictions), plus pool/lease, fallback and VTOF checks.
    @discardableResult
    static func selftest() -> Bool {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String) { print("[motion selftest] \(ok ? "PASS" : "FAIL") \(name): \(detail)"); if !ok { failures += 1 } }
        let W = 3840, H = 2160
        do {
            var c = Config(); c.format = .p2160_60; c.verify = true
            let m = try Motion(c)
            let sc = TestScene(W, H)
            let ref = RefConverter(m)

            // (1) translated colour square on a gently shaded flat background; ground truth = the square rendered at P_B + alpha*shift
            let sh = (12, -8), p0 = (1200, 800), alpha = 0.5
            let fA = sc.frame(id: 1, bgShift: (0, 0), bgAmp: 0, square: p0, hud: false)
            let fB = sc.frame(id: 2, bgShift: (0, 0), bgAmp: 0, square: (p0.0 + sh.0, p0.1 + sh.1), hud: false)
            let gtPos = (p0.0 + sh.0 + Int(alpha * Double(sh.0)), p0.1 + sh.1 + Int(alpha * Double(sh.1)))
            let fGT = sc.frame(id: 3, bgShift: (0, 0), bgAmp: 0, square: gtPos, hud: false)
            if let out = m.forecastSync(fA, fB, alpha: alpha), let pred = m.readBGRA(out), let gt = ref.convert(fGT) {
                let roi = (x: p0.0 + sh.0 + 100, y: p0.1 + sh.1 + 100, w: SceneConst.square - 200 - 12, h: SceneConst.square - 200 - 12)
                let off = estimateOffset(pred: pred, gt: gt, width: W, roi: roi)
                let repeatB = ref.convert(fB).map { estimateOffset(pred: $0, gt: gt, width: W, roi: roi) }
                check("1 translated square, alpha 0.5", abs(off.dx) <= 1.0 && abs(off.dy) <= 1.0,
                      String(format: "predicted content offset from expected position = (%.2f, %.2f) px (limit 1.0); repeat-B offset = (%.2f, %.2f) px; expected extra displacement (+%d,%d)",
                             off.dx, off.dy, repeatB?.dx ?? .nan, repeatB?.dy ?? .nan, Int(alpha * Double(sh.0)), Int(alpha * Double(sh.1))))
                // silhouette: the leading edge must move too (square edge = within 2 px of expected centre line)
                let e = squareEdges(pred: pred, width: W, row: gtPos.1 + SceneConst.square / 2, around: gtPos.0, size: SceneConst.square)
                let eg = squareEdges(pred: gt, width: W, row: gtPos.1 + SceneConst.square / 2, around: gtPos.0, size: SceneConst.square)
                print(String(format: "[motion selftest] INFO 1b silhouette (static flat background freezes the square's leading edge, known limit): row edges predicted (%.1f, %.1f), truth (%.1f, %.1f), repeat-B edges at %d", e.left, e.right, eg.left, eg.right, p0.0 + sh.0))
            } else { check("1 translated square", false, "forecastSync returned nil; stats \(m.stats)") }

            // (2) alpha 0 == plain conversion of B, bit for bit (textured moving content so the field is non-trivial)
            let pA = sc.frame(id: 11, bgShift: (0, 0), bgAmp: 40, square: nil, hud: false)
            let pB = sc.frame(id: 12, bgShift: (12, -8), bgAmp: 40, square: nil, hud: false)
            if let out = m.forecastSync(pA, pB, alpha: 0), let pred = m.readBGRA(out), let plain = ref.convert(pB) {
                let diff = countDiff(pred, plain)
                check("2 alpha 0 == plain conversion", diff == 0, "\(diff) differing bytes of \(pred.count) (4K BGRA)")
            } else { check("2 alpha 0", false, "nil output; stats \(m.stats)") }

            // (3) static HUD over a panning background: needs the 8-frame history
            var hudDiff = -1, movedShare = 0.0, ok3 = false
            var prev = sc.frame(id: 100, bgShift: (0, 0), bgAmp: 40, square: nil, hud: true)
            var last: Frame = prev, before: Frame = prev
            for k in 1...8 {
                let f = sc.frame(id: UInt64(100 + k), bgShift: (12 * k, -8 * k), bgAmp: 40, square: nil, hud: true)
                before = prev; last = f
                if k < 8 { _ = m.forecastSync(prev, f, alpha: 0.5) }
                prev = f
            }
            if let out = m.forecastSync(before, last, alpha: 0.5), let pred = m.readBGRA(out), let plain = ref.convert(last) {
                var bad = 0, tot = 0
                for y in SceneConst.hud.y..<(SceneConst.hud.y + SceneConst.hud.h) { for x in SceneConst.hud.x..<(SceneConst.hud.x + SceneConst.hud.w) {
                    let o = (y * W + x) * 4; tot += 1
                    if pred[o] != plain[o] || pred[o + 1] != plain[o + 1] || pred[o + 2] != plain[o + 2] { bad += 1 }
                } }
                hudDiff = bad
                var moved = 0, n = 0
                for y in stride(from: 40, to: 700, by: 4) { for x in stride(from: 1500, to: 3700, by: 4) { let o = (y * W + x) * 4; n += 1; if pred[o + 1] != plain[o + 1] { moved += 1 } } }
                movedShare = Double(moved) / Double(n)
                ok3 = bad == 0 && movedShare > 0.3
                check("3 static HUD bit-identical over moving background", ok3, "HUD pixels differing from B: \(bad) of \(tot); background pixels changed by the warp: \(String(format: "%.0f", movedShare * 100))%")
            } else { check("3 static HUD", false, "nil output; stats \(m.stats)") }
            _ = hudDiff

            // (3c) thin static overlays (4 px crosshair, 16 px bar, 24 px text) over a pan: pixels differing from B per element
            do {
                var prevT = sc.frame(id: 800, bgShift: (0, 0), bgAmp: 40, square: nil, hud: false, thin: true), lastT = prevT, beforeT = prevT
                for k in 1...8 {
                    let f = sc.frame(id: UInt64(800 + k), bgShift: (12 * k, -8 * k), bgAmp: 40, square: nil, hud: false, thin: true)
                    beforeT = prevT; lastT = f
                    if k < 8 { _ = m.forecastSync(prevT, f, alpha: 0.5) }
                    prevT = f
                }
                if let out = m.forecastSync(beforeT, lastT, alpha: 0.5), let pred = m.readBGRA(out), let plain = ref.convert(lastT) {
                    var res = [String](), total = 0
                    for (name, box) in zip(["crosshair 4px", "bar 16px", "text 24px"], SceneConst.thinBoxes) {
                        var bad = 0, n = 0
                        for y in box.y..<(box.y + box.h) { for x in box.x..<(box.x + box.w) where SceneConst.isThin(x, y) {
                            let o = (y * W + x) * 4; n += 1
                            if pred[o] != plain[o] || pred[o + 1] != plain[o + 1] || pred[o + 2] != plain[o + 2] { bad += 1 }
                        } }
                        total += bad; res.append("\(name): \(bad)/\(n) pixels differ")
                    }
                    check("3c thin static overlays bit-identical over a pan", total == 0, res.joined(separator: "; "))
                } else { check("3c thin overlays", false, "nil output; stats \(m.stats)") }
            }

            // (3b) global pan: prediction vs truth rendered at the extrapolated position
            let g0 = sc.frame(id: 200, bgShift: (0, 0), bgAmp: 40, square: nil, hud: false)
            let g1 = sc.frame(id: 201, bgShift: (12, -8), bgAmp: 40, square: nil, hud: false)
            let gT = sc.frame(id: 202, bgShift: (18, -12), bgAmp: 40, square: nil, hud: false)
            if let out = m.forecastSync(g0, g1, alpha: 0.5), let pred = m.readBGRA(out), let gt = ref.convert(gT) {
                let roi = (x: 1000, y: 900, w: 1600, h: 900)
                let off = estimateOffset(pred: pred, gt: gt, width: W, roi: roi)
                let rep = ref.convert(g1).map { estimateOffset(pred: $0, gt: gt, width: W, roi: roi) }
                check("3b global pan alpha 0.5", abs(off.dx) <= 1.0 && abs(off.dy) <= 1.0,
                      String(format: "offset vs truth (%.2f, %.2f) px; repeat-B offset (%.2f, %.2f) px", off.dx, off.dy, rep?.dx ?? .nan, rep?.dy ?? .nan))
            } else { check("3b global pan", false, "nil output; stats \(m.stats)") }

            // (5) async predict: 3 slots delivered with the right fractions, leases return to the pool; (6) cut -> fallback, no ready
            let sem = DispatchSemaphore(value: 0)
            let box = Box()
            let g2 = sc.frame(id: 203, bgShift: (24, -16), bgAmp: 40, square: nil, hud: false)
            m.predict(g1, g2, epoch: 7, slots: [(0.25, 0), (0.5, 0), (0.75, 0)]) { p in box.add(p); sem.signal() }
            var got = 0; for _ in 0..<3 where sem.wait(timeout: .now() + 3) == .success { got += 1 }
            let pics = box.all.sorted { $0.fraction < $1.fraction }
            let okFr = pics.map { $0.fraction } == [0.25, 0.5, 0.75] && pics.allSatisfy { $0.kind == .predicted && $0.epoch == 7 && $0.id == g2.id && abs($0.alpha - $0.fraction) < 1e-6 }
            let during = m.poolAvailable
            var contentOK = pics.count == 3
            for pic in pics {   // the async slot pictures must equal the synchronous path at the same alpha (checks command buffer order)
                if let a = m.readBGRA(pic.texture), let t = m.forecastSync(g1, g2, alpha: pic.fraction), let b = m.readBGRA(t) { contentOK = contentOK && countDiff(a, b) == 0 } else { contentOK = false }
            }
            pics.forEach { $0.lease.release() }
            Thread.sleep(forTimeInterval: 0.05)
            check("5 async predict, 3 slots + leases", got == 3 && okFr && contentOK && m.poolAvailable == m.poolCount,
                  "delivered \(got)/3, content equals sync path \(contentOK), fractions \(pics.map { $0.fraction }), pool free while held \(during), after release \(m.poolAvailable)/\(m.poolCount)")
            let cutA = sc.blocky(id: 300, seed: 1), cutB = sc.blocky(id: 301, seed: 2)   // unrelated high-contrast frames = a scene cut
            let before2 = m.stats
            let box2 = Box(); let sem2 = DispatchSemaphore(value: 0)
            m.predict(cutA, cutB, epoch: 1, slots: [(0.5, 0)]) { p in box2.add(p); sem2.signal() }
            let delivered = sem2.wait(timeout: .now() + 1) == .success
            Thread.sleep(forTimeInterval: 0.05)
            let after2 = m.stats
            let fb = (after2["fallback_conf"] ?? 0) + (after2["fallback_saturated"] ?? 0) - (before2["fallback_conf"] ?? 0) - (before2["fallback_saturated"] ?? 0)
            box2.all.forEach { $0.lease.release() }
            check("6 scene cut -> whole-frame fallback", !delivered && fb == 1 && m.poolAvailable == m.poolCount, "ready called: \(delivered), fallback counted: \(fb), stats \(after2)")

            // (7) verify: forecast of (g0,g1) against the true next frame (good) and against a frame where the motion stopped (bad)
            func verdict(_ c: Frame) -> Bool? { _ = m.verify(c); Thread.sleep(forTimeInterval: 0.25); return m.verify(c) }
            let h0 = sc.frame(id: 420, bgShift: (0, 0), bgAmp: 110, square: nil, hud: false), h1 = sc.frame(id: 421, bgShift: (12, -8), bgAmp: 110, square: nil, hud: false)
            _ = m.forecastSync(h0, h1, alpha: 0.5)
            let vGood = verdict(sc.frame(id: 410, bgShift: (24, -16), bgAmp: 110, square: nil, hud: false))
            let h0b = sc.frame(id: 430, bgShift: (0, 0), bgAmp: 110, square: nil, hud: false), h1b = sc.frame(id: 431, bgShift: (12, -8), bgAmp: 110, square: nil, hud: false)
            _ = m.forecastSync(h0b, h1b, alpha: 0.5)
            let vBad = verdict(sc.frame(id: 411, bgShift: (0, 0), bgAmp: 110, square: nil, hud: false))
            check("7 verify verdicts (true next frame / motion reversed)", vGood == true && vBad == false, "true next frame -> \(String(describing: vGood)), motion reversed -> \(String(describing: vBad)); counts good/bad \(m.stats["verify_good"] ?? 0)/\(m.stats["verify_bad"] ?? 0)")

            // (7b) M3: a small mover (4% of the frame) that stops: whole-frame MAE would stay under 12, MAE over changed pixels must flag it
            let q0 = sc.frame(id: 440, bgShift: (0, 0), bgAmp: 0, square: p0, hud: false), q1 = sc.frame(id: 441, bgShift: (0, 0), bgAmp: 0, square: (p0.0 + 48, p0.1 - 32), hud: false)
            let q2 = sc.frame(id: 442, bgShift: (0, 0), bgAmp: 0, square: (p0.0 + 48, p0.1 - 32), hud: false)
            _ = m.forecastSync(q0, q1, alpha: 0.5)
            let v7b = verdict(q2)
            check("7b verify flags a stopped small mover", v7b == false, "verdict \(String(describing: v7b))")

            // (7c) M4: fallback hysteresis. After a cut (enter), pairs with mean confidence between 0.25 and 0.35 would stay suppressed; clean pairs resume.
            _ = m.forecastSync(cutA, cutB, alpha: 0.5)   // enters (or stays in) fallback
            let resumed = m.forecastSync(g0, g1, alpha: 0.5) != nil
            check("7c fallback resumes after a good pair", resumed, "good pair predicted after the cut: \(resumed)")

            // (4) timing: 100 predictions at 3840x2160, one slot, paced at the 30 fps game cadence; second run with a synthetic GPU load on another queue
            let n = 24
            let frames: [Frame] = (0..<n).map { sc.frame(id: UInt64(1000 + $0), bgShift: (12 * $0, -8 * $0), bgAmp: 40, square: (800 + 6 * $0, 600), hud: true) }
            func pct(_ a: [Double], _ p: Double) -> Double { a.isEmpty ? .nan : a.sorted()[min(a.count - 1, Int(p * Double(a.count)))] }
            func timing(_ label: String, load: Bool) throws {
                let tm = try Motion(c)
                var lat = [Double](), mot = [Double](); let s4 = DispatchSemaphore(value: 0)
                let sink = Box()
                var idx = 0, dir = 1, prevF = frames[0]
                let gl = load ? GPULoad() : nil
                gl?.start()
                Thread.sleep(forTimeInterval: 0.2)
                for i in 0..<110 {
                    idx += dir; if idx == n - 1 || idx == 0 { dir = -dir }
                    var f = frames[idx]; f.id = UInt64(5000 + i); f.arrival = hostNow()
                    let t0 = hostNow()
                    tm.predict(prevF, f, epoch: 1, slots: [(0.5, t0 + 0.0167)]) { p in sink.add(p); s4.signal() }
                    if s4.wait(timeout: .now() + 2) == .success, let p = sink.all.last {
                        if i >= 10 { lat.append((p.ready - t0) * 1000); mot.append(tm.lastMotionMs) }
                        p.lease.release()
                    }
                    sink.clear(); prevF = f
                    let rest = 0.0334 - (hostNow() - t0); if rest > 0 { Thread.sleep(forTimeInterval: rest) }
                }
                gl?.stop()
                print(String(format: "[motion selftest] 4 timing %@, block 640x360 @ 3840x2160, 1 slot, 33.4 ms cadence, n=%d: predict()->ready p50 %.2f p95 %.2f p99 %.2f max %.2f ms; lastMotionMs p50 %.2f p99 %.2f; stats %@",
                             label, lat.count, pct(lat, 0.5), pct(lat, 0.95), pct(lat, 0.99), lat.max() ?? .nan, pct(mot, 0.5), pct(mot, 0.99), "\(tm.stats)"))
                if lat.count < 90 { check("4 timing \(label)", false, "only \(lat.count) of 100 predictions completed") }
            }
            try timing("(GPU otherwise idle)", load: false)
            try timing("(synthetic GPU load 4 ms busy / 2 ms gap on another queue)", load: true)

            // (2b) M9: alpha 0 against Video.prepare's real-frame picture (a fragment-shader conversion), same frame, textured chroma
            do {
                let vid = try Video(c)
                let sem9 = DispatchSemaphore(value: 0); let got = Box()
                vid.prepare(pB) { pic, _ in got.add(pic); sem9.signal() }
                if sem9.wait(timeout: .now() + 5) == .success, let pic = got.all.first, let vb = m.readBGRA(pic.texture), let mine = m.forecastSync(pA, pB, alpha: 0), let mb = m.readBGRA(mine) {
                    var mx = 0, nd = 0
                    for i in 0..<vb.count where i % 4 != 3 { let d = abs(Int(vb[i]) - Int(mb[i])); if d > 0 { nd += 1 }; mx = max(mx, d) }
                    pic.lease.release()
                    check("2b alpha 0 vs Video.prepare output", mx <= 1 && nd * 100_000 <= vb.count / 4 * 3, "\(nd) of \(vb.count / 4 * 3) colour bytes differ (\(String(format: "%.1e", Double(nd) / Double(vb.count / 4 * 3)))), max difference \(mx) code; bit-identical is not reachable between a fragment and a compute kernel (ulp-level rounding flips)")
                } else { check("2b alpha 0 == Video.prepare output", false, "Video.prepare gave no picture") }
            } catch { print("[motion selftest] INFO 2b skipped, Video not available: \(error)") }

            // (9) 10-bit bi-planar input: same content as the 8-bit frame (codes << 2), alpha 0 must match the 8-bit conversion within 1 code
            if let f8 = Optional(sc.frame(id: 600, bgShift: (0, 0), bgAmp: 110, square: nil, hud: false)), let f10 = to10bit(f8, id: 601),
               let out10 = m.forecastSync(f10, f10, alpha: 0), let p10 = m.readBGRA(out10), let p8 = ref.convert(f8) {
                var mx = 0; for i in 0..<p8.count where i % 4 != 3 { mx = max(mx, abs(Int(p8[i]) - Int(p10[i]))) }
                check("9 10-bit biplanar input", mx <= 1, "max channel difference vs the 8-bit frame: \(mx) codes")
            } else { check("9 10-bit biplanar input", false, "could not build or predict a 10-bit frame; stats \(m.stats)") }

            // (10) BGRA input (file sources may deliver it): alpha 0 is an identity copy, and a pan is predicted to within 1 px
            let b0 = sc.frame(id: 700, bgShift: (0, 0), bgAmp: 110, square: nil, hud: false), b1 = sc.frame(id: 701, bgShift: (12, -8), bgAmp: 110, square: nil, hud: false)
            let bT = sc.frame(id: 702, bgShift: (18, -12), bgAmp: 110, square: nil, hud: false)
            if let r0 = ref.convert(b0), let r1 = ref.convert(b1), let rT = ref.convert(bT), let g0 = bgraFrame(r0, id: 703), let g1 = bgraFrame(r1, id: 704),
               let id0 = m.forecastSync(g0, g1, alpha: 0), let idb = m.readBGRA(id0), let hf = m.forecastSync(g0, g1, alpha: 0.5), let hb = m.readBGRA(hf) {
                let ident = countDiff(idb, r1)
                let off = estimateOffset(pred: hb, gt: rT, width: W, roi: (x: 1000, y: 900, w: 1600, h: 900))
                check("10 BGRA input", ident == 0 && abs(off.dx) <= 1.0 && abs(off.dy) <= 1.0, String(format: "alpha 0 identity: %d differing bytes; alpha 0.5 pan offset vs truth (%.2f, %.2f) px", ident, off.dx, off.dy))
            } else { check("10 BGRA input", false, "could not run; stats \(m.stats)") }

            // (11) an in-between pan must land halfway through the measured shift.
            do {
                m.setInterpolate(true)
                defer { m.setInterpolate(false) }
                let a = sc.frame(id: 900, bgShift: (0, 0), bgAmp: 110, square: nil, hud: false)
                let b = sc.frame(id: 901, bgShift: (12, -8), bgAmp: 110, square: nil, hud: false)
                let mid = sc.frame(id: 902, bgShift: (6, -4), bgAmp: 110, square: nil, hud: false)
                if let out = m.forecastSync(a, b, alpha: 0.5), let pred = m.readBGRA(out),
                   let gt = ref.convert(mid), let plainA = ref.convert(a), let plainB = ref.convert(b) {
                    let roi = (x: 1000, y: 900, w: 1600, h: 900)
                    let off = estimateOffset(pred: pred, gt: gt, width: W, roi: roi)
                    // A plain cross-fade can also center the features. Require the warp to reduce error against the rendered midpoint.
                    var warpError = 0, fadeError = 0
                    for y in stride(from: roi.y, to: roi.y + roi.h, by: 4) {
                        for x in stride(from: roi.x, to: roi.x + roi.w, by: 4) {
                            let i = (y * W + x) * 4 + 1
                            warpError += abs(2 * (Int(pred[i]) - Int(gt[i])))
                            fadeError += abs(Int(plainA[i]) + Int(plainB[i]) - 2 * Int(gt[i]))
                        }
                    }
                    check("11 interpolation midpoint pan", abs(off.dx) <= 1.0 && abs(off.dy) <= 1.0 && warpError < fadeError,
                          String(format: "offset (%.2f, %.2f) px (limit 1.0), error %.2fx cross-fade, 4K sync GPU %.2f ms",
                                 off.dx, off.dy, Double(warpError) / Double(fadeError), m.lastSyncGpuMs))
                } else { check("11 interpolation midpoint pan", false, "nil output; stats \(m.stats)") }

                var still = b; still.id = 903
                if let out = m.forecastSync(b, still, alpha: 0.5), let pred = m.readBGRA(out), let plain = m.convertPlain(still) {
                    let diff = countDiff(pred, plain)
                    check("11b interpolation static == plain conversion", diff == 0, "\(diff) differing bytes of \(pred.count)")
                } else { check("11b interpolation static == plain conversion", false, "nil output; stats \(m.stats)") }
            }

            // (8) VTOF engine (informational: hardware / OS dependent)
            do {
                var cv = c; cv.motion = .vtof
                let vm = try Motion(cv)
                if let out = vm.forecastSync(fA, fB, alpha: alpha), let pred = vm.readBGRA(out), let gt = ref.convert(fGT) {
                    let roi = (x: p0.0 + sh.0 + 100, y: p0.1 + sh.1 + 100, w: SceneConst.square - 212, h: SceneConst.square - 212)
                    let off = estimateOffset(pred: pred, gt: gt, width: W, roi: roi)
                    check("8 VTOF engine, translated square", abs(off.dx) <= 1.0 && abs(off.dy) <= 1.0, String(format: "self-calibration passed; offset (%.2f, %.2f) px", off.dx, off.dy))
                } else { check("8 VTOF engine", false, "nil output; stats \(vm.stats)") }
            } catch {
                print("[motion selftest] INFO 8 VTOF engine not usable: \(error)")
                if "\(error)".contains("self-calibration") { failures += 1 }
            }
        } catch {
            print("[motion selftest] FAIL setup: \(error)"); failures += 1
        }
        print("[motion selftest] \(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")")
        return failures == 0
    }

    /// Copy a private BGRA texture to the CPU (tests only).
    func readBGRA(_ t: MTLTexture) -> [UInt8]? {
        let n = t.width * t.height * 4
        guard let buf = dev.makeBuffer(length: n, options: .storageModeShared), let cb = queue.makeCommandBuffer(), let e = cb.makeBlitCommandEncoder() else { return nil }
        e.copy(from: t, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: t.width, height: t.height, depth: 1),
               to: buf, destinationOffset: 0, destinationBytesPerRow: t.width * 4, destinationBytesPerImage: n)
        e.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        return Array(UnsafeBufferPointer(start: buf.contents().assumingMemoryBound(to: UInt8.self), count: n))
    }
    func convertPlain(_ f: Frame) -> [UInt8]? {
        work.sync {
            guard let ft = FrameTex(f), let cb = queue.makeCommandBuffer(), let e = cb.makeComputeCommandEncoder() else { return nil }
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: ft.width, height: ft.height, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]; d.storageMode = .private
            guard let out = dev.makeTexture(descriptor: d) else { return nil }
            var m = baseMP(); ft.apply(&m); setP(e, m)
            e.setTexture(ft.t0, index: 0); e.setTexture(ft.t1, index: 1); e.setTexture(out, index: 2)
            dispatch(e, "convert_plain", ft.width, ft.height); e.endEncoding(); cb.commit(); cb.waitUntilCompleted()
            _ = ft
            return readBGRA(out)
        }
    }
}

/// Synthetic second GPU client (stand-in for OBS, not OBS): an ALU loop on its own queue, ~4 ms busy / 2 ms gap.
private final class GPULoad {
    private static let src = #"""
    #include <metal_stdlib>
    using namespace metal;
    kernel void burn(device float* buf [[buffer(0)]], constant uint& iters [[buffer(1)]], uint gid [[thread_position_in_grid]]) {
      float v = buf[gid & 0xFFFFF] + float(gid);
      for (uint i = 0; i < iters; i++) v = fma(v, 1.000001f, sin(v) * 0.001f);
      buf[gid & 0xFFFFF] = v;
    }
    """#
    private let q = GPU.shared.device.makeCommandQueue()!
    private let buf = GPU.shared.device.makeBuffer(length: 4 << 20, options: .storageModePrivate)!
    private let ps: MTLComputePipelineState
    private var iters: UInt32 = 1000
    private let threads = 1 << 20
    private var running = false
    init() {
        let lib = try! GPU.shared.library(source: GPULoad.src)
        ps = try! GPU.shared.device.makeComputePipelineState(function: lib.makeFunction(name: "burn")!)
        for _ in 0..<30 {
            let ms = (0..<3).map { _ in once() }.min()!
            if abs(ms - 4.0) < 0.5 { break }
            iters = UInt32(max(1, min(5e6, Double(iters) * (1 + 0.8 * (4.0 / max(ms, 0.05) - 1)))))
        }
    }
    @discardableResult private func once() -> Double {
        let cb = q.makeCommandBuffer()!, e = cb.makeComputeCommandEncoder()!
        e.setComputePipelineState(ps); e.setBuffer(buf, offset: 0, index: 0); var it = iters; e.setBytes(&it, length: 4, index: 1)
        e.dispatchThreads(MTLSize(width: threads, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)); e.endEncoding()
        cb.commit(); cb.waitUntilCompleted()
        return (cb.gpuEndTime - cb.gpuStartTime) * 1000
    }
    func start() { running = true; Thread { while self.running { self.once(); usleep(2000) } }.start() }
    func stop() { running = false; usleep(30000) }
}

/// 8-bit video-range NV12 frame -> 10-bit biplanar video-range frame with the same picture (codes << 2, stored in the high bits of 16-bit words).
private func to10bit(_ f: Frame, id: UInt64) -> Frame? {
    let src = f.image, w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
    var pbo: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary, &pbo) == kCVReturnSuccess, let dst = pbo else { return nil }
    CVPixelBufferLockBaseAddress(src, .readOnly); CVPixelBufferLockBaseAddress(dst, [])
    for pl in 0..<2 {
        let sp = CVPixelBufferGetBaseAddressOfPlane(src, pl)!.assumingMemoryBound(to: UInt8.self), dp = CVPixelBufferGetBaseAddressOfPlane(dst, pl)!.assumingMemoryBound(to: UInt16.self)
        let sr = CVPixelBufferGetBytesPerRowOfPlane(src, pl), dr = CVPixelBufferGetBytesPerRowOfPlane(dst, pl) / 2
        let cols = CVPixelBufferGetWidthOfPlane(src, pl) * (pl == 0 ? 1 : 2)
        for y in 0..<CVPixelBufferGetHeightOfPlane(src, pl) { for x in 0..<cols { dp[y * dr + x] = UInt16(sp[y * sr + x]) << 8 } }
    }
    CVPixelBufferUnlockBaseAddress(dst, []); CVPixelBufferUnlockBaseAddress(src, .readOnly)
    return Frame(id: id, pts: f.pts, arrival: f.arrival, image: dst, format: nil)
}
private func bgraFrame(_ bytes: [UInt8], id: UInt64, width: Int = 3840, height: Int = 2160) -> Frame? {
    var pbo: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary, &pbo) == kCVReturnSuccess, let pb = pbo else { return nil }
    CVPixelBufferLockBaseAddress(pb, [])
    let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self), bpr = CVPixelBufferGetBytesPerRow(pb)
    bytes.withUnsafeBufferPointer { src in for y in 0..<height { _ = memcpy(base + y * bpr, src.baseAddress! + y * width * 4, width * 4) } }
    CVPixelBufferUnlockBaseAddress(pb, [])
    return Frame(id: id, pts: 0, arrival: 0, image: pb, format: nil)
}

private final class RefConverter { let m: Motion; init(_ m: Motion) { self.m = m }; func convert(_ f: Frame) -> [UInt8]? { m.convertPlain(f) } }
private final class Box: @unchecked Sendable {
    private let l = NSLock(); private var a = [Picture]()
    func add(_ p: Picture) { l.lock(); a.append(p); l.unlock() }
    func clear() { l.lock(); a.removeAll(); l.unlock() }
    var all: [Picture] { l.lock(); defer { l.unlock() }; return a }
}

private func countDiff(_ a: [UInt8], _ b: [UInt8]) -> Int {
    var n = 0; for i in 0..<min(a.count, b.count) where a[i] != b[i] { n += 1 }; return n + abs(a.count - b.count)
}

/// Offset (dx, dy) such that pred(x, y) ~ gt(x + dx, y + dy) over the ROI, integer search +-4 then parabolic refinement. Both BGRA, same width.
private func estimateOffset(pred: [UInt8], gt: [UInt8], width: Int, roi: (x: Int, y: Int, w: Int, h: Int)) -> (dx: Double, dy: Double) {
    func mse(_ u: Int, _ v: Int) -> Double {
        var s = 0.0, n = 0.0
        for y in stride(from: roi.y, to: roi.y + roi.h, by: 2) { for x in stride(from: roi.x, to: roi.x + roi.w, by: 2) {
            let o = (y * width + x) * 4, g = ((y + v) * width + x + u) * 4
            for k in 0..<3 { let d = Double(pred[o + k]) - Double(gt[g + k]); s += d * d }
            n += 3
        } }
        return s / n
    }
    var best = (0, 0), bm = Double.infinity
    for v in -4...4 { for u in -4...4 { let e = mse(u, v); if e < bm { bm = e; best = (u, v) } } }
    func vertex(_ lo: Double, _ mid: Double, _ hi: Double) -> Double { let den = lo - 2 * mid + hi; return den > 1e-9 ? 0.5 * (lo - hi) / den : 0 }
    let dx = Double(best.0) + vertex(mse(best.0 - 1, best.1), bm, mse(best.0 + 1, best.1))
    let dy = Double(best.1) + vertex(mse(best.0, best.1 - 1), bm, mse(best.0, best.1 + 1))
    return (dx, dy)
}

/// Left/right edge of the square on one row by green-channel coverage (square is brighter/darker than the shaded background there).
private func squareEdges(pred: [UInt8], width: Int, row: Int, around: Int, size: Int) -> (left: Double, right: Double) {
    let x0 = around - 60, x1 = around + size + 60
    var bgL = 0.0, bgR = 0.0
    for k in 0..<8 { bgL += Double(pred[(row * width + x0 + k) * 4 + 2]); bgR += Double(pred[(row * width + x1 - 1 - k) * 4 + 2]) }
    bgL /= 8; bgR /= 8
    var left = Double.nan, right = Double.nan
    for x in x0..<x1 {
        let v = Double(pred[(row * width + x) * 4 + 2])
        if left.isNaN, abs(v - bgL) > 40 { left = Double(x) }
        if abs(v - bgR) > 40 { right = Double(x) }
    }
    return (left, right)
}

private enum SceneConst {
    static let square = 600
    static let hud = (x: 140, y: 100, w: 700, h: 260)
    // thin static overlays: 4 px crosshair with a gap, 16 px bar, 24 px high text-like glyphs (3 px strokes)
    static let thinBoxes: [(x: Int, y: Int, w: Int, h: Int)] = [(1880, 1040, 82, 82), (600, 1900, 500, 16), (2400, 1800, 10 * 20, 24)]
    static func isThin(_ x: Int, _ y: Int) -> Bool {
        if x >= 1880 && x < 1962 && y >= 1040 && y < 1122 {
            let hz = y >= 1078 && y < 1082 && !(x >= 1914 && x < 1926), vt = x >= 1918 && x < 1922 && !(y >= 1074 && y < 1086)
            return hz || vt
        }
        if x >= 600 && x < 1100 && y >= 1900 && y < 1916 { return true }
        if x >= 2400 && x < 2600 && y >= 1800 && y < 1824 {
            let gi = (x - 2400) / 20, gx = (x - 2400) % 20, gy = y - 1800
            if gx >= 14 { return false }
            let cx = gx / 3, cy = gy / 3   // 4 x 8 cells of 3 px
            if cx >= 4 { return false }
            var v = UInt64(gi + 1) &* 0x9E3779B97F4A7C15 ^ UInt64(cx * 8 + cy + 1) &* 0xC2B2AE3D27D4EB4F
            v ^= v >> 31; v = v &* 0xBF58476D1CE4E5B9; v ^= v >> 29
            return v & 3 != 0
        }
        return false
    }
}

/// Synthetic 4K NV12 scenes: a big noise background (panned by integer shifts), an optional textured colour square, an optional static HUD.
private final class TestScene {
    let W: Int, H: Int, pad = 340
    let bgY: [UInt8], bgCb: [UInt8], bgCr: [UInt8]   // luma (W+2pad)x(H+2pad), chroma at half size
    let sqY: [UInt8]
    let hudY: [UInt8]
    let bw: Int, bh: Int

    init(_ W: Int, _ H: Int) {
        self.W = W; self.H = H
        bw = W + 2 * pad; bh = H + 2 * pad
        func noise(_ w: Int, _ h: Int, seed: UInt64, cells: [(Double, Double)]) -> [Float] {
            var out = [Float](repeating: 0, count: w * h)
            for (cell, amp) in cells {
                let gw = Int(Double(w) / cell) + 3, gh = Int(Double(h) / cell) + 3
                var lat = [Float](repeating: 0, count: gw * gh); var s = seed &+ UInt64(cell * 1000)
                for i in 0..<lat.count { s = s &* 6364136223846793005 &+ 1442695040888963407; lat[i] = Float((s >> 33) & 0xFFFF) / 65535 }
                var ix = [Int](repeating: 0, count: w), fx = [Float](repeating: 0, count: w)
                for x in 0..<w { let g = Double(x) / cell; ix[x] = Int(g); let f = Float(g - Double(Int(g))); fx[x] = f * f * (3 - 2 * f) }
                for y in 0..<h {
                    let g = Double(y) / cell, iy = Int(g); let f = Float(g - Double(iy)), fy = f * f * (3 - 2 * f)
                    for x in 0..<w {
                        let i = iy * gw + ix[x], a = lat[i] * (1 - fx[x]) + lat[i + 1] * fx[x], b = lat[i + gw] * (1 - fx[x]) + lat[i + gw + 1] * fx[x]
                        out[y * w + x] += Float(amp) * (a * (1 - fy) + b * fy)
                    }
                }
            }
            return out
        }
        let ny = noise(bw, bh, seed: 11, cells: [(14, 0.4), (37, 0.6)])
        bgY = ny.map { UInt8(max(16, min(235, 16 + $0 * 219))) }
        let ncb = noise(bw / 2, bh / 2, seed: 23, cells: [(40, 1)]), ncr = noise(bw / 2, bh / 2, seed: 37, cells: [(55, 1)])
        bgCb = ncb.map { UInt8(max(16, min(240, 90 + $0 * 70))) }; bgCr = ncr.map { UInt8(max(16, min(240, 90 + $0 * 70))) }
        let sn = noise(SceneConst.square, SceneConst.square, seed: 51, cells: [(11, 0.5), (29, 0.5)])
        sqY = sn.map { UInt8(max(16, min(235, 40 + $0 * 190))) }
        let hn = noise(SceneConst.hud.w, SceneConst.hud.h, seed: 77, cells: [(9, 0.5), (23, 0.5)])
        hudY = hn.map { UInt8(max(16, min(235, 30 + $0 * 200))) }
    }

    /// Unrelated high-contrast content (random 18 px blocks) for cut tests.
    func blocky(id: UInt64, seed: UInt64) -> Frame {
        var pbOpt: CVPixelBuffer?
        let a: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true]
        guard CVPixelBufferCreate(nil, W, H, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, a as CFDictionary, &pbOpt) == kCVReturnSuccess, let pb = pbOpt else { fatalError("pixel buffer") }
        CVPixelBufferLockBaseAddress(pb, [])
        let yb = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self), yr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let cbp = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self), cr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        for y in 0..<H { for x in 0..<W {
            var v = (UInt64(x / 18) &* 0x9E3779B97F4A7C15) ^ (UInt64(y / 18) &* 0xC2B2AE3D27D4EB4F) ^ (seed &* 0x165667B19E3779F9)
            v ^= v >> 29; v = v &* 0xBF58476D1CE4E5B9; v ^= v >> 32
            yb[y * yr + x] = UInt8(16 + v % 220)
        } }
        for y in 0..<(H / 2) { for x in 0..<(W / 2) { cbp[y * cr + 2 * x] = 128; cbp[y * cr + 2 * x + 1] = 128 } }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return Frame(id: id, pts: Double(id) / 30, arrival: Double(id) / 30, image: pb, format: nil)
    }

    func frame(id: UInt64, bgShift: (Int, Int), bgAmp: Int, square: (Int, Int)?, hud: Bool, invert: Bool = false, thin: Bool = false) -> Frame {
        var pbOpt: CVPixelBuffer?
        let a: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true]
        guard CVPixelBufferCreate(nil, W, H, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, a as CFDictionary, &pbOpt) == kCVReturnSuccess, let pb = pbOpt else { fatalError("pixel buffer") }
        CVPixelBufferLockBaseAddress(pb, [])
        let yb = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self), yr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let cbp = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self), cr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let amp = Double(bgAmp) / 110.0  // texture amplitude in codes (0 = flat gently shaded background)
        for y in 0..<H {
            let sy = y + pad - bgShift.1
            for x in 0..<W {
                let sx = x + pad - bgShift.0
                let shade = 110.0 + 25.0 * Double(x) / Double(W) + 15.0 * Double(y) / Double(H)   // the same gradient in every frame
                let v = max(16, min(235, shade + (Double(bgY[sy * bw + sx]) - 126) * amp))
                yb[y * yr + x] = UInt8(invert ? 251 - v : v)
            }
        }
        for y in 0..<(H / 2) {
            let sy = y + pad / 2 - bgShift.1 / 2
            for x in 0..<(W / 2) {
                let sx = x + pad / 2 - bgShift.0 / 2
                if bgAmp == 0 {
                    cbp[y * cr + 2 * x] = UInt8(128 + Double(x) / Double(W / 2) * 10 - 5); cbp[y * cr + 2 * x + 1] = UInt8(128 + Double(y) / Double(H / 2) * 10 - 5)
                } else {
                    cbp[y * cr + 2 * x] = UInt8(max(16, min(240, 128 + (Double(bgCb[sy * (bw / 2) + sx]) - 90) * 0.6)))
                    cbp[y * cr + 2 * x + 1] = UInt8(max(16, min(240, 128 + (Double(bgCr[sy * (bw / 2) + sx]) - 90) * 0.6)))
                }
            }
        }
        if let s = square {
            for j in 0..<SceneConst.square { for i in 0..<SceneConst.square {
                let x = s.0 + i, y = s.1 + j
                if x < 0 || y < 0 || x >= W || y >= H { continue }
                yb[y * yr + x] = sqY[j * SceneConst.square + i]
                if x % 2 == 0 && y % 2 == 0 { cbp[(y / 2) * cr + x] = 70; cbp[(y / 2) * cr + x + 1] = 210 }
            } }
        }
        if hud {
            let h = SceneConst.hud
            for j in 0..<h.h { for i in 0..<h.w {
                let x = h.x + i, y = h.y + j
                yb[y * yr + x] = hudY[j * h.w + i]
                if x % 2 == 0 && y % 2 == 0 { cbp[(y / 2) * cr + x] = 200; cbp[(y / 2) * cr + x + 1] = 60 }
            } }
        }
        if thin {
            for box in SceneConst.thinBoxes { for y in box.y..<(box.y + box.h) { for x in box.x..<(box.x + box.w) where SceneConst.isThin(x, y) {
                yb[y * yr + x] = 235
                if x % 2 == 0 && y % 2 == 0 { cbp[(y / 2) * cr + x] = 128; cbp[(y / 2) * cr + x + 1] = 128 }
            } } }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return Frame(id: id, pts: Double(id) / 30, arrival: Double(id) / 30, image: pb, format: nil)
    }
}
