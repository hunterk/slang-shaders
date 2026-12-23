#version 450

//#######################################################################################//
//
//  MIT License
//
//  Copyright (c) 2025 Maxim Lapounov
//  Twitter/X: @MaximLapounov
//  Patreon: @MaximLapounov
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//
//#######################################################################################//

//---------------------------------------------------------------------------------------
//  CRT Dusha (Soul) ReShade FX Shader
//  Realistic Multi-stage Fibonacci-weighted Exponential Phosphor Decay
//  License: MIT
//  Version: 1.1
//---------------------------------------------------------------------------------------

// NOTE: This shader intentionally works in gamma-encoded space (not linear) for three reasons:
//
// 1. Provides superior motion blur reduction and more authentic CRT phosphor decay
//    compared to linear-space processing. The perceptually-weighted precision distribution
//    in gamma space creates more realistic trailing/persistence effects.
// 2. Matches authentic Voodoo2 hardware behavior (quantization in gamma space)
// 3. Real CRTs never linearized their signal path. Human vision is nonlinear.
//
// However, we are not modelling CRT as a physical object, we are modelling the effects that CRT tech provided.

//----------------------------------------------------------------------------------------------------------------
// Pipeline:
//
// sRGB(~2.2 encoded source)                // Game image as provided by GPU
//      ↓
// pow(BeamVoltage)                         // Power-law response (beam voltage → phosphor excitation) = CONTRAST
//      ↓
// + MidtoneContrast                        // Nonlinear punch in midtones for analog 'pop' (color-preserving parabola)
//      ↓
// + Dither (+Quantize16Bit optional)       // Ordered noise in gamma space (Voodoo2 / DAC precision simulation)
//                                          // Adds analog-like grain, enhancing texture and masking banding.
//                                          // Interacts with decay: it can slightly reduce motion
//                                          // clarity by introducing fine temporal interference.
//                                          // Effect is strongest in Vertical Raster Sweep, weaker in Uniform
//                                          // Pulse.
//      ↓
// × BeamCurrent                            // Linear amplitude scaling = BRIGHTNESS (beam current intensity)
//      ↓
// × Decay(stages, exponential per-color)   // Phosphor persistence (temporal trail / motion blending)
//      ↓
// + Softclip(ToneMapStrength)              // Analog highlight compression (Reinhard-style rolloff)
//      ↓
// monitor(÷2.2)                            // Gamma correction by display (sRGB monitor)
//      ↓
// perceived ≈ gamma 2.4–2.8 (typical CRT)  // Matches analog CRT luminance response
//                                          // Shader power-law can simulate any gamma curve (0 → ∞),
//                                          // though practical visual range is usually 0.5–5.0
// ---------------------------------------------------------------------------------------------------------------
// Optional controls:
// Hue & Saturation adjustments - analog color shift & saturation like TV controls
// BlackLevel floor - prevents full black collapse (residual CRT glow)

layout(push_constant) uniform Push
{
	float preset_param, fpe, decay_mode, raster_frequency, debug_slow_factor, beam_voltage, beam_current,
		midtone_contrast, tone_map_strength, dusha_saturation, dusha_hue, dusha_black_level, decay_speed,
		decay_mult_r, decay_mult_g, decay_mult_b, decay_levels, dither_size, dither_strength, quantize_16bit,
		temporal_dither, scanline_direction, scanline_thickness, scanline_gap_size, scanline_darkness;
} params;

layout(std140, set = 0, binding = 0) uniform UBO
{
	mat4 MVP;
	float preset_dummy0, preset_dummy1, preset_dummy2, preset_dummy3, preset_dummy4, menu_dummy0, menu_dummy1,
		menu_dummy2, menu_dummy3, menu_dummy4, menu_dummy5, menu_dummy6, menu_dummy7, menu_dummy8, menu_dummy9;
	vec4 SourceSize;
	vec4 OriginalSize;
	vec4 OutputSize;
	uint CurrentSubFrame, TotalSubFrames, FrameCount;
	uint SwapCount;
	float enable_split_screen, split_position, show_divider_line,
		aperture_grille_strength, lcd_safe_mode, phase_flip_method, jump_rate,
		flip_rate, counter_mode;
} global;

#pragma parameter counter_mode "Counter: SwapCount or SubFrame" 0.0 0.0 1.0 1.0
#define counter_mode global.counter_mode

// === PRESETS ===
#pragma parameter preset_param "_= Preset =_" 0.0 0.0 3.0 1.0
int Preset = int(params.preset_param);
#pragma parameter preset_dummy0 "   0 = Manual control via parameters" 0.0000001 0.00000001 0.000001 0.00001
#pragma parameter preset_dummy1 "   1 = Flat sRGB: Standard 2.2 Gamma" 0.0000001 0.00000001 0.000001 0.00001
#pragma parameter preset_dummy2 "   2 = Vibrant: High contrast, punchy colors" 0.0000001 0.00000001 0.000001 0.00001
#pragma parameter preset_dummy3 "   3 = Quick Phosphor: CRT-like phosphor decay speed" 0.0000001 0.00000001 0.000001 0.00001
#pragma parameter preset_dummy4 "   NOTE: When a preset is active, parameters are ignored" 0.0000001 0.00000001 0.000001 0.00001

#pragma parameter menu_dummy0 "------- Individual Parameters -------" 0.0000001 0.00000001 0.000001 0.00001

#pragma parameter menu_dummy1 "=== CRT TIMING ===" 0.0000001 0.00000001 0.000001 0.00001
#pragma parameter fpe "Frames per Effect" 4.0 1.0 12.0 1.0
int FramesPerEffect = int(params.fpe);
//#pragma parameter fpe_dummy0 "   Duration of full decay cycle in frames" 0.0000001 0.00000001 0.000001 0.00001
//#pragma parameter fpe_dummy1 "   EVEN numbers: Best effect quality" 0.0000001 0.00000001 0.000001 0.00001
//#pragma parameter fpe_dummy2 "   ODD numbers: Mediocre effect quality" 0.0000001 0.00000001 0.000001 0.00001

#pragma parameter decay_mode "Decay Mode" 0.0 0.0 1.0 1.0
int DecayMode = int(params.decay_mode);
//#pragma parameter dm_dummy0 "   Decay simulation type:"  0.0000001 0.00000001 0.000001 0.00001
//#pragma parameter dm_dummy1 "   0 = Uniform Pulse: global flash + decay"  0.0000001 0.00000001 0.000001 0.00001
//#pragma parameter dm_dummy2 "   1 = Raster Continuous Sweep: smooth top-to-bottom motion"  0.0000001 0.00000001 0.000001 0.00001

#pragma parameter raster_frequency "Raster Frequency Multiplier" 0.10 0.01 100.0 0.01
float RasterFrequency = params.raster_frequency / 10.;

#pragma parameter debug_slow_factor "Slow Motion Factor" 1.0 1.0 500.0 1.0
float DebugSlowFactor = params.debug_slow_factor;

#pragma parameter menu_dummy2 "=== CRT DISPLAY ===" 0.0000001 0.00000001 0.000001 0.00001
#pragma parameter beam_voltage "Contrast (Beam Voltage)" 1.35 0.01 5.0 0.01
float BeamVoltage = params.beam_voltage;

#pragma parameter beam_current "Brightness (Beam Current)" 5.0 0.1 1000.0 0.01
float BeamCurrent = params.beam_current;

#pragma parameter midtone_contrast "Midtone Boost" 0.0 0.0 50.0 0.01
float MidtoneContrast = params.midtone_contrast;

#pragma parameter tone_map_strength "Softclip Strength" 0.0 0.0 1.0 0.01
float ToneMapStrength = params.tone_map_strength;

#pragma parameter menu_dummy3 "=== COLOR ADJUSTMENT ===" 0.0000001 0.00000001 0.000001 0.00001
#pragma parameter dusha_saturation "Color Saturation" 1.0 0.0 2.0 0.01
float Saturation = params.dusha_saturation;

#pragma parameter dusha_hue "Tint (Hue Shift)" 0.0 -180.0 180.0 0.1
float Hue = params.dusha_hue;

#pragma parameter dusha_black_level "Decay Black Level Floor" 0.05 0.0 10.0 0.01
float BlackLevel = params.dusha_black_level / 10.;

#pragma parameter menu_dummy4 "=== PHOSPHOR DECAY ===" 0.0000001 0.00000001 0.000001 0.00001
#pragma parameter decay_speed "Global Decay Speed" 1.0 0.01 25.0 0.01
float DecaySpeed = params.decay_speed;

#pragma parameter decay_mult_r "Red Decay Multiplier" 0.5 0.01 5.0 0.01
float DecayMultR = params.decay_mult_r;

#pragma parameter decay_mult_g "Green Decay Multiplier" 0.5 0.01 5.0 0.01
float DecayMultG = params.decay_mult_g;

#pragma parameter decay_mult_b "Blue Decay Multiplier" 0.5 0.01 5.0 0.01
float DecayMultB = params.decay_mult_b;

#pragma parameter decay_levels "Decay Stages" 5.0 1.0 10.0 1.0
int DecayLevels = int(params.decay_levels);

#pragma parameter menu_dummy5 "=== DITHERING / 3dfx Voodoo2 PIPELINE ===" 0.0000001 0.00000001 0.000001 0.00001
#pragma parameter dither_size "Bayer Dither Size (2x2, 4x4, 8x8)" 0.0 0.0 2.0 1.0
int DitherSize = int(params.dither_size);

#pragma parameter dither_strength "Dither Strength" 0.0 0.0 100.0 0.01
float DitherStrength = params.dither_strength / 10.;

#pragma parameter quantize_16bit "Quantize to 16-bit (5:6:5)" 0.0 0.0 1.0 1.0
bool Quantize16Bit = bool(params.quantize_16bit);

#pragma parameter temporal_dither "Enable Temporal Dithering" 0.0 0.0 1.0 1.0
bool TemporalDither = bool(params.temporal_dither);

#pragma parameter menu_dummy6 "=== SCANLINES ===" 0.0000001 0.00000001 0.000001 0.00001
#pragma parameter scanline_direction "Scanline Direction" 0.0 0.0 4.0 1.0
int ScanlineDirection = int(params.scanline_direction);

#pragma parameter scanline_thickness "Scanline Width (pixels)" 2.0 1.0 8.0 1.0
float ScanlineThickness = params.scanline_thickness;

#pragma parameter scanline_gap_size "Scanline Gap Width (pixels)" 0.0 -1.0 4.0 1.0
float ScanlineGapSize = params.scanline_gap_size;

#pragma parameter scanline_darkness "Gap Darkness" 0.5 0.0 1.0 0.01
float ScanlineDarkness = params.scanline_darkness;

#pragma parameter aperture_grille_strength "Aperture Grille Strength (Trinitron)" 0.15 0.0 1.0 0.05
float ApertureGrilleStrength = global.aperture_grille_strength;

#pragma parameter menu_dummy7 "=== SPLIT SCREEN COMPARISON ===" 0.0000001 0.00000001 0.000001 0.00001
#pragma parameter enable_split_screen "Enable Split Screen" 0.0 0.0 1.0 1.0
bool EnableSplitScreen = bool(global.enable_split_screen);

#pragma parameter split_position "Split Position" 0.5 0.0 1.0 0.01
float SplitPosition = global.split_position;

#pragma parameter show_divider_line "Show Divider Line" 1.0 0.0 1.0 1.0
bool ShowDividerLine = bool(global.show_divider_line);

#pragma parameter menu_dummy8 "=== LCD BURN-IN PROTECTION ===" 0.0000001 0.00000001 0.000001 0.00001
#pragma parameter lcd_safe_mode "Enable LCD Safe Mode" 1.0 0.0 1.0 1.0
bool LCDSafeMode = bool(global.lcd_safe_mode);

#pragma parameter phase_flip_method "Phase Flip Method (Jump, Flip, Drop)" 0.0 0.0 2.0 1.0
int PhaseFlipMethod = int(global.phase_flip_method);

#pragma parameter jump_rate "Phase Jump Rate" 0.01 0.01 10.0 0.01
float JumpRate = global.jump_rate / 100.;

#pragma parameter flip_rate "Phase Flip Interval" 600.0 1.0 3600.0 1.0
int FlipRate = int(global.flip_rate);

// compatibility macros for transparently converting HLSLisms into GLSLisms
#define mul(a,b) (b*a)
#define lerp(a,b,c) mix(a,b,c)
#define saturate(c) clamp(c, 0.0, 1.0)
#define frac(x) (fract(x))
#define float2 vec2
#define float3 vec3
#define float4 vec4
#define bool2 bvec2
#define bool3 bvec3
#define bool4 bvec4
#define float2x2 mat2x2
#define float3x3 mat3x3
#define float4x4 mat4x4
#define float4x3 mat4x3
#define float2x4 mat2x4
#define IN params
#define texture_size SourceSize.xy
#define video_size SourceSize.xy
#define output_size OutputSize.xy
#define frame_count FrameCount
#define static  
#define inline  
#define const  
#define fmod(x,y) mod(x,y)
#define ddx(c) dFdx(c)
#define ddy(c) dFdy(c)
#define atan2(x,y) atan(x,y)
#define rsqrt(c) inversesqrt(c)
#define rcp(X) (1./X)
#define int2 ivec2
#define int3 ivec3
#define int4 ivec4
// I'm assuming this is screen space, but maybe needs to be SourceSize?
#define pos ivec2(texcoord.xy * global.OutputSize.xy)
#define BUFFER_RCP_WIDTH global.OutputSize.z

//--------------------------------------------------------------------------------
// Compile-time constants 
#define PHI 1.61803398875 // Golden ratio. The specific rounding/precision of this value can create subtle irregularity in the decay cascade.
#define MAX_DECAY_LEVELS 10
#define INV_31 0.032258064516129 // 1/31
#define INV_63 0.015873015873016 // 1/63

//--------------------------------------------------------------------------------
// Bayer Dither Matrices (2x2, 4x4, 8x8)
static const int bayer2[4] = {0, 2, 3, 1};
static const int bayer4[16] = {
     0,  8,  2, 10,
    12,  4, 14,  6,
     3, 11,  1,  9,
    15,  7, 13,  5
};
static const int bayer8[64] = {
     0, 32,  8, 40,  2, 34, 10, 42,
    48, 16, 56, 24, 50, 18, 58, 26,
    12, 44,  4, 36, 14, 46,  6, 38,
    60, 28, 52, 20, 62, 30, 54, 22,
     3, 35, 11, 43,  1, 33,  9, 41,
    51, 19, 59, 27, 49, 17, 57, 25,
    15, 47,  7, 39, 13, 45,  5, 37,
    63, 31, 55, 23, 61, 29, 53, 21
};

//--------------------------------------------------------------------------------

// Fetch Bayer Dither Value (normalized to 0..1 range) (modulo instead of bitwise for dx9 compatability)
float GetBayerDither(ivec2 pixel, int size) {
    if (size == 0) return bayer2[(pixel.y % 2) * 2 + (pixel.x % 2)] * 0.333333333;
    if (size == 1) return bayer4[(pixel.y % 4) * 4 + (pixel.x % 4)] * 0.066666667;
    return bayer8[(pixel.y % 8) * 8 + (pixel.x % 8)] * 0.015873016;
}

//--------------------------------------------------------------------------------

#pragma stage vertex
layout(location = 0) in vec4 Position;
layout(location = 1) in vec2 TexCoord;
layout(location = 0) out vec2 vTexCoord;

void main()
{
   gl_Position = global.MVP * Position;
   vTexCoord = TexCoord;
}

#pragma stage fragment
layout(location = 0) in vec2 vTexCoord;
layout(location = 0) out vec4 FragColor;
layout(set = 0, binding = 2) uniform sampler2D Source;

//--------------------------------------------------------------------------------
// Frame Sampling
float3 GetFrame(float2 uv) {
    return textureLod(Source, uv, 0.).rgb;
}
//--------------------------------------------------------------------------------

vec4 crt_dusha(vec2 texcoord)
{
    // --- Get preset-overridden values ---
    float beamVoltage = BeamVoltage;
    float beamCurrent = BeamCurrent;
    float blackLevel = BlackLevel;
    float midtoneContrast = MidtoneContrast;
    float toneMapStrength = ToneMapStrength;
    float saturation = Saturation;
    float decaySpeed = DecaySpeed;
    float ditherStrength = DitherStrength;
    bool quantize16Bit = Quantize16Bit;

    switch (Preset)
    {
        case 1: beamVoltage = 1.0; beamCurrent = 2.0; blackLevel = 0.500; break;
        case 2: beamVoltage = 2.0; beamCurrent = 40.0; break;
        case 3: beamVoltage = 1.8; beamCurrent = 60.0; midtoneContrast = 5.0; toneMapStrength = 1.00; blackLevel = 0; decaySpeed = 25.00; break;
        default: break; // 0 Manual -> keep uniforms
    }

    // --- LCD Burn-in Protection ---
	// nudge slang's FrameCount to match shader's concept:
	int FrameCount = (counter_mode > 0.5) ? int(global.SwapCount) : int((global.FrameCount * global.TotalSubFrames) + global.CurrentSubFrame);
    int effectiveFrameCount = FrameCount;
    float phaseOffset = 0.0;

    if (LCDSafeMode && (FramesPerEffect % 2 == 0))
    {
        int protectionInterval = FlipRate;

        // Ensure interval doesn't align perfectly with decay cycle
        if ((protectionInterval % FramesPerEffect) == 0)
            protectionInterval += 1;

        if (PhaseFlipMethod == 0)
        {
            // Method 1: Phase Jump - discrete jumps
            effectiveFrameCount += int(FrameCount * JumpRate);
        }
        else if (PhaseFlipMethod == 1)
        {
           // Method 2: Phase Flip - alternating polarity
            phaseOffset = 0.5 * ((FrameCount / protectionInterval) % 2);
        }
        else if (PhaseFlipMethod == 2)
        {
             // Method 3: Frame Drop - skip frames to shift phase
            effectiveFrameCount -= FrameCount / protectionInterval;
        }
    }

    // --- CRT timing simulation ---
    const float fraction = frac((effectiveFrameCount * rcp(DebugSlowFactor) * rcp(FramesPerEffect)) + phaseOffset);

    // --- Sample source frame (sRGB encoded, ~2.2 gamma) ---
    float3 frameCurr = GetFrame(texcoord);

    // --- Apply CRT power-law curve: simulates phosphor response to electron beam voltage (contrast shaping, nonlinear gamma) ---
    frameCurr = pow(frameCurr, float3(beamVoltage));

    // --- Midtone contrast boost. Parabola peaks at 0.5. ---
    float3 midtone = frameCurr * (1.0 - frameCurr) * 4.0;
    frameCurr += frameCurr * midtone * midtoneContrast;
    
    // --- Compute Bayer dither value ---
    int2 pixelCoord = int2(pos.xy);
    float ditherVal = GetBayerDither(pixelCoord, DitherSize);

    // --- Temporal dithering (pattern shifts each frame, modulo instead of bitwise for dx9 compatability) ---
    if (TemporalDither) {
        ditherVal = frac(ditherVal + (FrameCount % FramesPerEffect) * rcp(FramesPerEffect));
    }

    // --- Apply dithering & optional 16-bit quantization ---
    float3 noise = float3((ditherVal - 0.5) * ditherStrength);
    
    if (quantize16Bit) {
        frameCurr.r += noise.r * INV_31;
        frameCurr.g += noise.g * INV_63;
        frameCurr.b += noise.b * INV_31;
        
        frameCurr.r = floor(frameCurr.r * 31.0 + 0.5) * INV_31;
        frameCurr.g = floor(frameCurr.g * 63.0 + 0.5) * INV_63;
        frameCurr.b = floor(frameCurr.b * 31.0 + 0.5) * INV_31;
    } else {
        frameCurr += noise;
    }

    // --- Apply electron gun current ---
    frameCurr *= beamCurrent;

    // --- Apply timing ---
    float decayPhase;
    if (DecayMode == 0) {
        // Uniform global pulse
        decayPhase = fraction;
    } else {
        // Vertical raster sweep (top-to-bottom fade)
        decayPhase = frac((1.0 - texcoord.y) * RasterFrequency + fraction);
    }

    // --- Multi-stage Per-Channel Exponential Phosphor Decay ---
    //
    // Golden-ratio-weighted (φ) exponential stages create perceptually smooth decay,
    // mimicking how CRT phosphors naturally fade across R, G, and B channels.
    //
    // [unroll] generates fixed instruction count regardless of DecayLevels setting,
    // ensuring consistent performance on lower-end devices like Steam Deck.
    // The if() disables unused stages at runtime without branching.
    //
    // Native exp() is NON-NEGOTIABLE: Fibonacci-weighted exponential decay is HIGHLY
    // sensitive to precision - approximations (exp2, fast_exp, etc.) destroy the
    // perceptual effect. Single-exponential and bi-exponential models were tested;
    // multi-stage φ-weighted decay provided superior motion clarity and phosphor realism.
    //
    // Early versions used independent φ multipliers (phiR/G/B) and decay lengths
    // (DecayLengthR/G/B) per channel for ultra-accurate phosphor chemistry (P22-style).
    // This was simplified to a unified φ cascade with per-channel decay multipliers,
    // preserving perceptual accuracy and motion clarity while reducing GPU cost.
    // Each color channel remains independent in timing/brightness, but shares the
    // φ-weighted stage structure.

    const float3 decayMult = float3(DecayMultR, DecayMultG, DecayMultB);
    const float decayBase = -decayPhase * decaySpeed;
    float scale = 1.0;
    float3 decay = float3(0.0);
    float sum = 0.0;

//    [[unroll]]
    for (int i = 0; i < MAX_DECAY_LEVELS; ++i) {
        if (i < DecayLevels) {
            decay += scale * exp(decayBase * scale * decayMult);
            sum += scale;
            scale *= PHI;
        }
    }

    decay *= rcp(sum);

    // --- Prevent full black collapse (raise floor) ---
    decay = max(decay, blackLevel);

    // --- Apply phosphor decay ---
    float3 phosphorEmission = frameCurr * decay;

    // --- Apply static scanlines ---
    if (ScanlineDarkness > 0.0) {
        float scanlineMask = 1.0;
        
        // Only apply scanline pattern if gaps are enabled
        if (ScanlineGapSize != 0.0) {
            // Convert to integers to ensure pixel-perfect, consistent patterns
            int gapWidth = (ScanlineGapSize < 0.0) ? int((global.OutputSize.y * global.SourceSize.w) * 0.5) : int(ScanlineGapSize);       // Width of dark gap between scanlines
            int brightWidth = (ScanlineGapSize < 0.0) ? int((global.OutputSize.y * global.SourceSize.w) - gapWidth) : int(ScanlineThickness);  // Width of bright scanline (phosphor glow)
            int scanlinePattern = brightWidth + gapWidth;  // Total pattern size in pixels
            
            if (ScanlineDirection == 0) { // Horizontal scanlines
                // Calculate which pixel we're at within the repeating pattern (0 to scanlinePattern-1)
                int pixelInPattern = int(pos.y) % scanlinePattern;
                
                // Gap-first pattern: dark pixels come first (0 to gapWidth-1), then bright pixels
                // This phase alignment:
                // 1. Behaves more naturally with decay, no floaty feel
                // 2. Placing rounding errors in dark regions (less visible)
                // 3. Centering bright scanlines away from pattern boundaries (reduces strobing)
                // 4. Providing stable luminance centroids for eye tracking
                scanlineMask = pixelInPattern < gapWidth ? (1.0 - ScanlineDarkness) : 1.0;
                
            } else if (ScanlineDirection == 1) { // Vertical scanlines
                int pixelInPattern = int(pos.x) % scanlinePattern;
                scanlineMask = pixelInPattern < gapWidth ? (1.0 - ScanlineDarkness) : 1.0;
                
            } else if (ScanlineDirection == 2) { // Trinitron mode (horizontal scanlines + vertical aperture grille)
                // Apply horizontal scanlines (standard raster scanning)
                int pixelInPatternH = int(pos.y) % scanlinePattern;
                float maskH = pixelInPatternH < gapWidth ? (1.0 - ScanlineDarkness) : 1.0;
                
                // Apply Trinitron aperture grille (vertical RGB phosphor stripes)
                // Each pixel is divided into R, G, B sub-pixels (3 stripes per pixel)
                int subPixel = int(pos.x * 1.0) % 3;  // 0=R, 1=G, 2=B

                // Calculate dimming for non-active channels
                float dimAmount = 1.0 - ApertureGrilleStrength;
                
                // Isolate color channels based on aperture grille position
                float3 apertureMask = float3(
                    subPixel == 0 ? 1.0 : dimAmount,  // Red stripe
                    subPixel == 1 ? 1.0 : dimAmount,  // Green stripe
                    subPixel == 2 ? 1.0 : dimAmount   // Blue stripe
                );
                
                // Apply both horizontal scanlines and vertical aperture grille
                phosphorEmission.rgb *= apertureMask * maskH;
                // Don't apply scanlineMask at the end for Trinitron mode
                scanlineMask = 1.0; // Set to 1.0 to skip the final multiplication below
                
            } else { // Crosshatch pattern
                // Calculate pattern position for both axes independently
                int pixelInPatternH = int(pos.y) % scanlinePattern;
                int pixelInPatternV = int(pos.x) % scanlinePattern;
                
                // Create separate masks for horizontal and vertical
                float maskH = pixelInPatternH < gapWidth ? (1.0 - ScanlineDarkness) : 1.0;
                float maskV = pixelInPatternV < gapWidth ? (1.0 - ScanlineDarkness) : 1.0;
                
                // Multiply masks together to create crosshatch grid
                // Dark gaps appear where either horizontal OR vertical gaps exist
                scanlineMask = maskH * maskV;
            }
        }
        
        // Apply the scanline mask to the phosphor emission
        // Bright scanlines remain at full intensity (1.0)
        // Dark gaps are dimmed by ScanlineDarkness amount
        phosphorEmission *= scanlineMask;
    }

    // --- Softclip ---
    float3 softclip = phosphorEmission / (1.0 + phosphorEmission);
    phosphorEmission = lerp(phosphorEmission, softclip, toneMapStrength);

    // --- Saturation adjustment ---
    if (saturation != 1.0) {
        float luma = dot(phosphorEmission, float3(0.299, 0.587, 0.114));
        phosphorEmission = lerp(float3(luma, luma, luma), phosphorEmission, saturation);
    }

    // --- Hue shift ---
    if (Hue != 0.0) {
        float angle = radians(Hue);
        float s = sin(angle);
        float c = cos(angle);
        
        float3x3 hueMatrix = float3x3(
            0.299 + 0.701*c + 0.168*s,  0.587 - 0.587*c + 0.330*s,  0.114 - 0.114*c - 0.497*s,
            0.299 - 0.299*c - 0.328*s,  0.587 + 0.413*c + 0.035*s,  0.114 - 0.114*c + 0.292*s,
            0.299 - 0.299*c + 1.250*s,  0.587 - 0.587*c - 1.050*s,  0.114 + 0.886*c - 0.203*s
        );
        
        phosphorEmission = mul(hueMatrix, phosphorEmission);
    }

    // --- Split Screen Comparison Mode ---
    if (EnableSplitScreen) {
        // Get original unprocessed frame
        float3 original = GetFrame(texcoord);
        
        // Determine which side to show
        if (texcoord.x > SplitPosition) {
            phosphorEmission = original;
        }
        
        // Draw divider line (2-pixel wide vertical line)
        if (ShowDividerLine && abs(texcoord.x - SplitPosition) < 2.0 * BUFFER_RCP_WIDTH) {
            phosphorEmission = float3(1.0, 1.0, 1.0); // White divider line
        }
    }
    
    // Return as-is, preserves HDR-like bright highlights. Softclip (earlier in pipeline) handles extreme brightness gracefully. 
    // Should not have visual artifacts (negative colors, NaN issues), so no need for saturate()
    return float4(phosphorEmission, 1.0);
}

void main()
{	
   FragColor = vec4(crt_dusha(vTexCoord));
}
