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
        float2 shiftPixels;
        float breathingScale;
        float frameIndex;
        float evWeightBias;
        uint deghostEnabled;
        float outputScale;
    };

    static inline float luminance(float3 c) {
        return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
    }

    static inline float3 sampleWarpedBilinear(
        texture2d<float, access::read> tex,
        float2 targetCoord,
        float2 shiftPixels,
        float breathingScale
    ) {
        float w = float(tex.get_width());
        float h = float(tex.get_height());
        float2 center = float2(w * 0.5f, h * 0.5f);
        float invScale = 1.0f / max(breathingScale, 0.85f);
        float2 p = (targetCoord - center) * invScale + center - shiftPixels;

        p = clamp(p, float2(0.0f), float2(w - 1.001f, h - 1.001f));
        int2 p0 = int2(floor(p));
        float2 f = p - float2(p0);
        int2 p1 = min(p0 + int2(1, 1), int2(int(w) - 1, int(h) - 1));

        float3 c00 = tex.read(uint2(p0.x, p0.y)).rgb;
        float3 c10 = tex.read(uint2(p1.x, p0.y)).rgb;
        float3 c01 = tex.read(uint2(p0.x, p1.y)).rgb;
        float3 c11 = tex.read(uint2(p1.x, p1.y)).rgb;

        return mix(mix(c00, c10, f.x), mix(c01, c11, f.x), f.y);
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

        float3 sample = sampleWarpedBilinear(frameTex, float2(gid), u.shiftPixels, 1.0f);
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

        float3 sample = sampleWarpedBilinear(frameTex, float2(gid), u.shiftPixels, 1.0f);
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

    kernel void exposureBracketAccumulateKernel(
        texture2d<float, access::read> frameTex [[texture(0)]],
        texture2d<float, access::read> prevAccumTex [[texture(1)]],
        texture2d<float, access::write> nextAccumTex [[texture(2)]],
        constant FrameWarpUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = nextAccumTex.get_width();
        uint h = nextAccumTex.get_height();
        if (gid.x >= w || gid.y >= h) { return; }

        float2 pos = float2(gid);
        float3 c = sampleWarpedBilinear(frameTex, pos, u.shiftPixels, 1.0f);
        float3 left = sampleWarpedBilinear(frameTex, pos + float2(-1.0f, 0.0f), u.shiftPixels, 1.0f);
        float3 right = sampleWarpedBilinear(frameTex, pos + float2(1.0f, 0.0f), u.shiftPixels, 1.0f);
        float3 up = sampleWarpedBilinear(frameTex, pos + float2(0.0f, -1.0f), u.shiftPixels, 1.0f);
        float3 down = sampleWarpedBilinear(frameTex, pos + float2(0.0f, 1.0f), u.shiftPixels, 1.0f);

        float lap = abs(4.0f * luminance(c) - luminance(left) - luminance(right) - luminance(up) - luminance(down));
        float meanCh = (c.r + c.g + c.b) / 3.0f;
        float sat = sqrt(((c.r - meanCh) * (c.r - meanCh) + (c.g - meanCh) * (c.g - meanCh) + (c.b - meanCh) * (c.b - meanCh)) / 3.0f);
        float wellR = exp(-pow(c.r - 0.52f, 2.0f) / 0.09f);
        float wellG = exp(-pow(c.g - 0.52f, 2.0f) / 0.09f);
        float wellB = exp(-pow(c.b - 0.52f, 2.0f) / 0.09f);
        float wellExp = wellR * wellG * wellB;

        float weight = max((0.15f + lap * 2.2f) * (0.2f + sat) * wellExp, 1e-4f);
        float4 prev = (u.frameIndex <= 1.0f) ? float4(0.0f) : prevAccumTex.read(gid);
        nextAccumTex.write(float4(prev.rgb + c * weight, prev.a + weight), gid);
    }

    kernel void focusStackAccumulateKernel(
        texture2d<float, access::read> frameTex [[texture(0)]],
        texture2d<float, access::read> prevAccumTex [[texture(1)]],
        texture2d<float, access::write> nextAccumTex [[texture(2)]],
        constant FrameWarpUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = nextAccumTex.get_width();
        uint h = nextAccumTex.get_height();
        if (gid.x >= w || gid.y >= h) { return; }

        float2 pos = float2(gid);
        float3 center = sampleWarpedBilinear(frameTex, pos, u.shiftPixels, u.breathingScale);

        float yc = luminance(center);
        float fineLap = abs(
            4.0f * yc
            - luminance(sampleWarpedBilinear(frameTex, pos + float2(-1, 0), u.shiftPixels, u.breathingScale))
            - luminance(sampleWarpedBilinear(frameTex, pos + float2( 1, 0), u.shiftPixels, u.breathingScale))
            - luminance(sampleWarpedBilinear(frameTex, pos + float2(0, -1), u.shiftPixels, u.breathingScale))
            - luminance(sampleWarpedBilinear(frameTex, pos + float2(0,  1), u.shiftPixels, u.breathingScale))
        );
        float wideLap = abs(
            4.0f * yc
            - luminance(sampleWarpedBilinear(frameTex, pos + float2(-3, 0), u.shiftPixels, u.breathingScale))
            - luminance(sampleWarpedBilinear(frameTex, pos + float2( 3, 0), u.shiftPixels, u.breathingScale))
            - luminance(sampleWarpedBilinear(frameTex, pos + float2(0, -3), u.shiftPixels, u.breathingScale))
            - luminance(sampleWarpedBilinear(frameTex, pos + float2(0,  3), u.shiftPixels, u.breathingScale))
        );

        float energy = fineLap * 0.65f + wideLap * 0.35f + 0.002f;
        float sharpnessWeight = pow(energy * 24.0f, 4.5f) + 1e-4f;

        float4 prev = (u.frameIndex <= 1.0f) ? float4(0.0f) : prevAccumTex.read(gid);
        nextAccumTex.write(float4(prev.rgb + center * sharpnessWeight, prev.a + sharpnessWeight), gid);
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
        float2 curSrcCoord = refSrcCoord - u.shiftPixels;

        float3 refRGB = sampleBicubic(refFrameTex, refSrcCoord);
        if (u.frameIndex <= 1.0f) {
            nextAccumTex.write(float4(refRGB, 1.0f), gid);
            return;
        }

        float3 curRGB = sampleBicubic(curFrameTex, curSrcCoord);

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
