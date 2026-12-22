import Foundation

/// 运行时编译的 Metal 计算着色器源码（与 RetouchCore 一致，通过 `MTLDevice.makeLibrary(source:options:)` 编译，不依赖离线 MetalToolchain 组件）
internal enum CameraShaderSource {
    internal static let msl: String = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct ViewfinderOverlayUniforms {
        uint zebraEnabled;
        float zebraThreshold;
        float zebraPhase;
        uint peakingEnabled;
        float peakingThreshold;
    };

    struct FrameWarpUniforms {
        float4 hRow0;
        float4 hRow1;
        float4 hRow2;
        float frameIndex;
        float evWeightBias;
        uint deghostEnabled;
        float outputScale;
    };

    static inline float luminance(float3 c) {
        return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
    }

    static inline float2 projectHomography(
        float2 targetCoord,
        constant FrameWarpUniforms &u
    ) {
        float3 p = float3(targetCoord, 1.0f);
        float3 srcH = float3(
            dot(u.hRow0.xyz, p),
            dot(u.hRow1.xyz, p),
            dot(u.hRow2.xyz, p)
        );
        return srcH.xy / max(srcH.z, 1e-5f);
    }

    static inline bool isInTextureBounds(
        float2 coord,
        texture2d<float, access::read> tex
    ) {
        float maxX = max(float(tex.get_width()) - 1.0f, 0.0f);
        float maxY = max(float(tex.get_height()) - 1.0f, 0.0f);
        return coord.x >= 0.0f && coord.x <= maxX && coord.y >= 0.0f && coord.y <= maxY;
    }

    static inline float3 sampleBilinearCoord(
        texture2d<float, access::read> tex,
        float2 srcCoord
    ) {
        float w = float(tex.get_width());
        float h = float(tex.get_height());
        float2 p = clamp(srcCoord, float2(0.0f), float2(max(w - 1.001f, 0.0f), max(h - 1.001f, 0.0f)));
        int2 p0 = int2(floor(p));
        float2 f = p - float2(p0);
        int2 p1 = min(p0 + int2(1, 1), int2(int(w) - 1, int(h) - 1));

        float3 c00 = tex.read(uint2(p0.x, p0.y)).rgb;
        float3 c10 = tex.read(uint2(p1.x, p0.y)).rgb;
        float3 c01 = tex.read(uint2(p0.x, p1.y)).rgb;
        float3 c11 = tex.read(uint2(p1.x, p1.y)).rgb;

        return mix(mix(c00, c10, f.x), mix(c01, c11, f.x), f.y);
    }

    static inline float3 sampleHomographyBilinear(
        texture2d<float, access::read> tex,
        float2 targetCoord,
        constant FrameWarpUniforms &u
    ) {
        float2 src = projectHomography(targetCoord, u);
        return sampleBilinearCoord(tex, src);
    }

    static inline float4 cubicWeights(float x) {
        float x2 = x * x;
        float x3 = x2 * x;
        return float4(
            -0.5f * x3 + x2 - 0.5f * x,
             1.5f * x3 - 2.5f * x2 + 1.0f,
            -1.5f * x3 + 2.0f * x2 + 0.5f * x,
             0.5f * x3 - 0.5f * x2
        );
    }

    static inline float3 sampleBicubic(
        texture2d<float, access::read> tex,
        float2 srcCoord
    ) {
        int w = int(tex.get_width());
        int h = int(tex.get_height());
        int2 base = int2(floor(srcCoord));
        float2 f = srcCoord - float2(base);
        float4 wx = cubicWeights(f.x);
        float4 wy = cubicWeights(f.y);

        float3 sum = float3(0.0f);
        for (int j = -1; j <= 2; ++j) {
            int y = clamp(base.y + j, 0, h - 1);
            float3 row = float3(0.0f);
            for (int i = -1; i <= 2; ++i) {
                int x = clamp(base.x + i, 0, w - 1);
                row += tex.read(uint2(x, y)).rgb * wx[i + 1];
            }
            sum += row * wy[j + 1];
        }
        return clamp(sum, 0.0f, 1.0f);
    }

    static inline float3 sampleHomographyBicubic(
        texture2d<float, access::read> tex,
        float2 targetCoord,
        constant FrameWarpUniforms &u
    ) {
        float2 src = projectHomography(targetCoord, u);
        return sampleBicubic(tex, src);
    }

    static inline float3 readClampedRGB(
        texture2d<float, access::read> tex,
        int2 coord
    ) {
        int w = int(tex.get_width());
        int h = int(tex.get_height());
        int2 c = int2(clamp(coord.x, 0, w - 1), clamp(coord.y, 0, h - 1));
        return tex.read(uint2(c.x, c.y)).rgb;
    }

    static inline float3 readNormalizedBaseRGB(
        texture2d<float, access::read> baseTex,
        int2 coord
    ) {
        int w = int(baseTex.get_width());
        int h = int(baseTex.get_height());
        int2 c = int2(clamp(coord.x, 0, w - 1), clamp(coord.y, 0, h - 1));
        float4 v = baseTex.read(uint2(c.x, c.y));
        return v.rgb / max(v.a, 1e-5f);
    }

    static inline float wellExposedWeight(float3 c) {
        float wr = exp(-pow(c.r - 0.50f, 2.0f) / 0.11f);
        float wg = exp(-pow(c.g - 0.50f, 2.0f) / 0.11f);
        float wb = exp(-pow(c.b - 0.50f, 2.0f) / 0.11f);
        return wr * wg * wb;
    }

    kernel void viewfinderMonitorKernel(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant ViewfinderOverlayUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = outTex.get_width();
        uint h = outTex.get_height();
        if (gid.x >= w || gid.y >= h) { return; }

        float3 rgb = inTex.read(gid).rgb;
        float3 result = rgb;

        if (u.peakingEnabled != 0 && gid.x > 0 && gid.y > 0 && gid.x + 1 < w && gid.y + 1 < h) {
            float tl = luminance(inTex.read(gid + uint2(-1, -1)).rgb);
            float tc = luminance(inTex.read(gid + uint2( 0, -1)).rgb);
            float tr = luminance(inTex.read(gid + uint2( 1, -1)).rgb);
            float ml = luminance(inTex.read(gid + uint2(-1,  0)).rgb);
            float mr = luminance(inTex.read(gid + uint2( 1,  0)).rgb);
            float bl = luminance(inTex.read(gid + uint2(-1,  1)).rgb);
            float bc = luminance(inTex.read(gid + uint2( 0,  1)).rgb);
            float br = luminance(inTex.read(gid + uint2( 1,  1)).rgb);

            float gx = -tl - 2.0f * ml - bl + tr + 2.0f * mr + br;
            float gy = -tl - 2.0f * tc - tr + bl + 2.0f * bc + br;
            float mag = sqrt(gx * gx + gy * gy);
            if (mag > u.peakingThreshold) {
                float strength = clamp((mag - u.peakingThreshold) * 3.2f, 0.35f, 0.95f);
                result = mix(result, float3(1.0f, 0.26f, 0.14f), strength);
            }
        }

        if (u.zebraEnabled != 0) {
            float maxCh = max(rgb.r, max(rgb.g, rgb.b));
            if (maxCh >= u.zebraThreshold) {
                float stripe = fmod(float(gid.x + gid.y) + u.zebraPhase, 12.0f);
                result = (stripe < 5.0f) ? float3(0.08f, 0.08f, 0.08f) : float3(1.0f, 0.85f, 0.12f);
            }
        }

        outTex.write(float4(result, 1.0f), gid);
    }

    kernel void longExposureMeanKernel(
        texture2d<float, access::read> frameTex [[texture(0)]],
        texture2d<float, access::read> prevAccumTex [[texture(1)]],
        texture2d<float, access::write> nextAccumTex [[texture(2)]],
        texture2d<float, access::write> liveOutTex [[texture(3)]],
        constant FrameWarpUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= nextAccumTex.get_width() || gid.y >= nextAccumTex.get_height()) { return; }

        float3 sample = sampleHomographyBilinear(frameTex, float2(gid), u);
        float idx = max(u.frameIndex, 1.0f);
        float3 prevSum = (idx <= 1.0f) ? float3(0.0f) : prevAccumTex.read(gid).rgb;
        float3 nextSum = prevSum + sample;

        nextAccumTex.write(float4(nextSum, idx), gid);
        liveOutTex.write(float4(clamp(nextSum / idx, 0.0f, 1.0f), 1.0f), gid);
    }

    kernel void longExposureLightTrailsKernel(
        texture2d<float, access::read> frameTex [[texture(0)]],
        texture2d<float, access::read> prevAccumTex [[texture(1)]],
        texture2d<float, access::write> nextAccumTex [[texture(2)]],
        texture2d<float, access::write> liveOutTex [[texture(3)]],
        constant FrameWarpUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= nextAccumTex.get_width() || gid.y >= nextAccumTex.get_height()) { return; }

        float3 sample = sampleHomographyBilinear(frameTex, float2(gid), u);
        float idx = max(u.frameIndex, 1.0f);
        if (idx <= 1.0f) {
            nextAccumTex.write(float4(sample, 1.0f), gid);
            liveOutTex.write(float4(sample, 1.0f), gid);
            return;
        }

        float3 prev = prevAccumTex.read(gid).rgb;
        float sampleLuma = luminance(sample);
        float prevLuma = luminance(prev);
        float3 baseBlend = mix(prev, sample, 1.0f / idx);
        float3 peakColor = (sampleLuma > prevLuma) ? sample : prev;
        float highlightMask = smoothstep(0.32f, 0.68f, max(sampleLuma, prevLuma));
        float3 merged = mix(baseBlend, max(prev, peakColor), highlightMask);

        nextAccumTex.write(float4(merged, 1.0f), gid);
        liveOutTex.write(float4(clamp(merged, 0.0f, 1.0f), 1.0f), gid);
    }

    kernel void longExposureMedianKernel(
        texture2d_array<float, access::read> framesArray [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant uint &frameCount [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) { return; }

        uint n = clamp(frameCount, 1u, 15u);
        float rVals[15];
        float gVals[15];
        float bVals[15];

        for (uint i = 0; i < n; ++i) {
            float3 c = framesArray.read(gid, i).rgb;
            rVals[i] = c.r;
            gVals[i] = c.g;
            bVals[i] = c.b;
        }

        for (uint i = 1; i < n; ++i) {
            float kr = rVals[i], kg = gVals[i], kb = bVals[i];
            int j = int(i) - 1;
            while (j >= 0 && rVals[j] > kr) { rVals[j + 1] = rVals[j]; j--; }
            rVals[j + 1] = kr;

            j = int(i) - 1;
            while (j >= 0 && gVals[j] > kg) { gVals[j + 1] = gVals[j]; j--; }
            gVals[j + 1] = kg;

            j = int(i) - 1;
            while (j >= 0 && bVals[j] > kb) { bVals[j + 1] = bVals[j]; j--; }
            bVals[j + 1] = kb;
        }

        uint mid = n / 2;
        float3 medianRGB = (n % 2 == 1)
            ? float3(rVals[mid], gVals[mid], bVals[mid])
            : 0.5f * float3(rVals[mid - 1] + rVals[mid], gVals[mid - 1] + gVals[mid], bVals[mid - 1] + bVals[mid]);

        outTex.write(float4(clamp(medianRGB, 0.0f, 1.0f), 1.0f), gid);
    }

    kernel void exposureBracketReferenceHDRKernel(
        texture2d<float, access::read> refFrameTex [[texture(0)]],
        texture2d<float, access::read> curFrameTex [[texture(1)]],
        texture2d<float, access::read> prevAccumTex [[texture(2)]],
        texture2d<float, access::write> nextAccumTex [[texture(3)]],
        constant FrameWarpUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = nextAccumTex.get_width();
        uint h = nextAccumTex.get_height();
        if (gid.x >= w || gid.y >= h) { return; }

        int2 ipos = int2(gid);
        float3 refRGB = refFrameTex.read(gid).rgb;
        if (u.frameIndex <= 1.0f) {
            nextAccumTex.write(float4(refRGB, 1.0f), gid);
            return;
        }

        float4 prev = prevAccumTex.read(gid);
        float2 pos = float2(gid);
        float2 srcCoord = projectHomography(pos, u);
        if (!isInTextureBounds(srcCoord, curFrameTex)) {
            nextAccumTex.write(prev, gid);
            return;
        }

        float3 curRGB = sampleBicubic(curFrameTex, srcCoord);
        float refLuma = luminance(refRGB);
        float curLuma = luminance(curRGB);
        float refMax = max(refRGB.r, max(refRGB.g, refRGB.b));
        float curMax = max(curRGB.r, max(curRGB.g, curRGB.b));

        // Local structural gradients for anti-ghosting validation
        float refL = luminance(readClampedRGB(refFrameTex, ipos + int2(-1, 0)));
        float refR = luminance(readClampedRGB(refFrameTex, ipos + int2( 1, 0)));
        float refU = luminance(readClampedRGB(refFrameTex, ipos + int2( 0,-1)));
        float refD = luminance(readClampedRGB(refFrameTex, ipos + int2( 0, 1)));
        float2 refGrad = float2(refR - refL, refD - refU);

        float curL = luminance(sampleHomographyBilinear(curFrameTex, pos + float2(-1.0f, 0.0f), u));
        float curR = luminance(sampleHomographyBilinear(curFrameTex, pos + float2( 1.0f, 0.0f), u));
        float curU = luminance(sampleHomographyBilinear(curFrameTex, pos + float2( 0.0f,-1.0f), u));
        float curD = luminance(sampleHomographyBilinear(curFrameTex, pos + float2( 0.0f, 1.0f), u));
        float2 curGrad = float2(curR - curL, curD - curU);

        float refGradMag = length(refGrad);
        float curGradMag = length(curGrad);

        float structMatch = 1.0f;
        if (curGradMag > 0.04f && refGradMag > 0.015f) {
            float cosSim = dot(refGrad, curGrad) / (refGradMag * curGradMag);
            structMatch = smoothstep(-0.15f, 0.45f, cosSim);
        }

        float curWellExp = wellExposedWeight(curRGB);
        float curLap = abs(4.0f * curLuma - curL - curR - curU - curD);
        float weight = 0.0f;

        if (u.evWeightBias < -0.1f) {
            // Dark highlight-recovery frame: contribute ONLY where anchor approaches highlight clipping
            if (refMax > 0.72f) {
                float highlightMask = smoothstep(0.72f, 0.90f, refMax);
                float unclippedStructure = 1.0f - smoothstep(0.92f, 0.995f, curMax);
                float ghostConsistency = (curLuma <= refLuma * 1.18f + 0.05f) ? 1.0f : 0.0f;
                float detailBoost = 1.0f + clamp(curLap * 3.5f, 0.0f, 1.5f);
                weight = 6.5f * highlightMask * unclippedStructure * (0.35f + 0.65f * curWellExp) * detailBoost * structMatch * ghostConsistency;
            }
        } else if (u.evWeightBias > 0.1f) {
            // Bright shadow-lift frame: contribute ONLY in deep shadows with structural agreement
            if (refLuma < 0.34f) {
                float shadowMask = 1.0f - smoothstep(0.14f, 0.34f, refLuma);
                float unclippedCur = 1.0f - smoothstep(0.92f, 0.995f, curMax);
                float ghostConsistency = (curLuma >= refLuma * 0.85f - 0.02f) ? 1.0f : 0.0f;
                float movingEdgeGuard = 1.0f;
                if (refLuma > 0.12f && refGradMag < 0.012f && curGradMag > 0.18f) {
                    movingEdgeGuard = 1.0f - smoothstep(0.18f, 0.35f, curGradMag);
                }
                float detailBoost = 1.0f + clamp(curLap * 3.5f, 0.0f, 1.5f);
                weight = 6.5f * shadowMask * unclippedCur * (0.35f + 0.65f * curWellExp) * detailBoost * structMatch * ghostConsistency * movingEdgeGuard;
            }
        } else {
            // Neutral EV fallback: Mertens exposure-contrast fusion gated by anchor alignment consistency
            float meanCh = (curRGB.r + curRGB.g + curRGB.b) / 3.0f;
            float sat = sqrt(((curRGB.r - meanCh) * (curRGB.r - meanCh)
                            + (curRGB.g - meanCh) * (curRGB.g - meanCh)
                            + (curRGB.b - meanCh) * (curRGB.b - meanCh)) / 3.0f);
            float diff = length(curRGB - refRGB);
            float alignConsistency = 1.0f - smoothstep(0.08f, 0.25f, diff);
            weight = (0.15f + curLap * 2.2f) * (0.20f + sat) * curWellExp * alignConsistency * structMatch;
        }

        nextAccumTex.write(float4(prev.rgb + curRGB * weight, prev.a + weight), gid);
    }

    kernel void focusStackWinnerKernel(
        texture2d<float, access::read> frameTex [[texture(0)]],
        texture2d<float, access::read> prevBestTex [[texture(1)]],
        texture2d<float, access::read> prevBaseTex [[texture(2)]],
        texture2d<float, access::write> nextBestTex [[texture(3)]],
        texture2d<float, access::write> nextBaseTex [[texture(4)]],
        constant FrameWarpUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = nextBestTex.get_width();
        uint h = nextBestTex.get_height();
        if (gid.x >= w || gid.y >= h) { return; }

        float2 pos = float2(gid);
        float2 srcCenter = projectHomography(pos, u);
        bool inBounds = isInTextureBounds(srcCenter, frameTex);
        float3 curRGB = sampleBicubic(frameTex, srcCenter);

        float patch[5][5];
        for (int dy = -2; dy <= 2; ++dy) {
            for (int dx = -2; dx <= 2; ++dx) {
                patch[dy + 2][dx + 2] = luminance(
                    sampleHomographyBilinear(frameTex, pos + float2(float(dx), float(dy)), u)
                );
            }
        }

        float weightedEnergy = 0.0f;
        for (int cy = 1; cy <= 3; ++cy) {
            for (int cx = 1; cx <= 3; ++cx) {
                float gx = (patch[cy - 1][cx + 1] + 2.0f * patch[cy][cx + 1] + patch[cy + 1][cx + 1])
                         - (patch[cy - 1][cx - 1] + 2.0f * patch[cy][cx - 1] + patch[cy + 1][cx - 1]);
                float gy = (patch[cy + 1][cx - 1] + 2.0f * patch[cy + 1][cx] + patch[cy + 1][cx + 1])
                         - (patch[cy - 1][cx - 1] + 2.0f * patch[cy - 1][cx] + patch[cy - 1][cx + 1]);
                float tenengrad = sqrt(gx * gx + gy * gy) * 0.25f;
                float fineLap = abs(
                    4.0f * patch[cy][cx]
                    - patch[cy][cx - 1] - patch[cy][cx + 1]
                    - patch[cy - 1][cx] - patch[cy + 1][cx]
                );
                int dist = abs(cx - 2) + abs(cy - 2);
                float tapW = (dist == 0) ? 4.0f : ((dist == 1) ? 2.0f : 1.0f);
                weightedEnergy += tapW * (tenengrad * 0.55f + fineLap * 0.45f);
            }
        }

        float wideLap = abs(
            4.0f * patch[2][2]
            - patch[2][0] - patch[2][4]
            - patch[0][2] - patch[4][2]
        );
        float energy = (weightedEnergy / 16.0f) * 0.72f + wideLap * 0.28f;

        if (u.frameIndex <= 1.0f) {
            float baseW = pow(energy * 18.0f + 0.05f, 3.0f);
            nextBestTex.write(float4(curRGB, energy), gid);
            nextBaseTex.write(float4(curRGB * baseW, baseW), gid);
            return;
        }

        float4 prevBest = prevBestTex.read(gid);
        float4 prevBase = prevBaseTex.read(gid);

        if (!inBounds) {
            nextBestTex.write(prevBest, gid);
            nextBaseTex.write(prevBase, gid);
            return;
        }

        float4 nextBest = (energy > prevBest.a) ? float4(curRGB, energy) : prevBest;
        float baseW = pow(energy * 18.0f + 0.05f, 3.0f);
        nextBestTex.write(nextBest, gid);
        nextBaseTex.write(float4(prevBase.rgb + curRGB * baseW, prevBase.a + baseW), gid);
    }

    kernel void focusStackFinalizeKernel(
        texture2d<float, access::read> bestSharpTex [[texture(0)]],
        texture2d<float, access::read> smoothBaseTex [[texture(1)]],
        texture2d<float, access::write> out16Tex [[texture(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= out16Tex.get_width() || gid.y >= out16Tex.get_height()) { return; }

        int2 ipos = int2(gid);
        float4 bestSample = bestSharpTex.read(gid);
        float3 bestRGB = bestSample.rgb;
        float bestEnergy = bestSample.a;

        float3 bestLow = float3(0.0f);
        float3 smoothLow = float3(0.0f);
        for (int dy = -1; dy <= 1; ++dy) {
            for (int dx = -1; dx <= 1; ++dx) {
                int dist = abs(dx) + abs(dy);
                float w = (dist == 0) ? 0.25f : ((dist == 1) ? 0.125f : 0.0625f);
                int2 c = ipos + int2(dx, dy);
                bestLow += readClampedRGB(bestSharpTex, c) * w;
                smoothLow += readNormalizedBaseRGB(smoothBaseTex, c) * w;
            }
        }

        float3 highFreqDetail = bestRGB - bestLow;
        float smoothBlend = mix(0.70f, 0.20f, smoothstep(0.05f, 0.28f, bestEnergy));
        float3 mergedBase = mix(bestLow, smoothLow, smoothBlend);
        float3 result = clamp(mergedBase + highFreqDetail, 0.0f, 1.0f);

        out16Tex.write(float4(result, 1.0f), gid);
    }

    kernel void pixelShiftAccumulateKernel(
        texture2d<float, access::read> refFrameTex [[texture(0)]],
        texture2d<float, access::read> curFrameTex [[texture(1)]],
        texture2d<float, access::read> prevAccumTex [[texture(2)]],
        texture2d<float, access::write> nextAccumTex [[texture(3)]],
        constant FrameWarpUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint outW = nextAccumTex.get_width();
        uint outH = nextAccumTex.get_height();
        if (gid.x >= outW || gid.y >= outH) { return; }

        float scale = max(u.outputScale, 1.0f);
        float2 refSrcCoord = (float2(gid) + 0.5f) / scale - 0.5f;

        float3 refRGB = sampleBicubic(refFrameTex, refSrcCoord);
        if (u.frameIndex <= 1.0f) {
            nextAccumTex.write(float4(refRGB, 1.0f), gid);
            return;
        }

        float2 curSrcCoord = projectHomography(refSrcCoord, u);
        if (!isInTextureBounds(curSrcCoord, curFrameTex)) {
            nextAccumTex.write(prevAccumTex.read(gid), gid);
            return;
        }

        float3 curRGB = sampleHomographyBicubic(curFrameTex, refSrcCoord, u);

        float2 fracDist = fract(curSrcCoord) - 0.5f;
        float kernelWeight = exp(-dot(fracDist, fracDist) * 2.2f);

        float deghostWeight = 1.0f;
        if (u.deghostEnabled != 0) {
            float diff = length(curRGB - refRGB);
            deghostWeight = 1.0f - smoothstep(0.075f, 0.22f, diff);
        }

        float w = max(kernelWeight * deghostWeight, 0.0005f);
        float4 prev = prevAccumTex.read(gid);
        nextAccumTex.write(float4(prev.rgb + curRGB * w, prev.a + w), gid);
    }

    kernel void finalizeWeightedStackKernel(
        texture2d<float, access::read> accumTex [[texture(0)]],
        texture2d<float, access::write> out16Tex [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= out16Tex.get_width() || gid.y >= out16Tex.get_height()) { return; }

        float4 acc = accumTex.read(gid);
        float denom = max(acc.a, 1e-5f);
        float3 normalized = clamp(acc.rgb / denom, 0.0f, 1.0f);
        out16Tex.write(float4(normalized, 1.0f), gid);
    }
    """#
}
