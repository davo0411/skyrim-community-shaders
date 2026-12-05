// PBR Water - interactive ripple simulation.
//
// A camera-centred heightfield integrated with the 2D wave equation (explicit leapfrog):
//     h(t+1) = 2 h(t) - h(t-1) + C^2 * laplacian(h(t)) + nu * (laplacian(h(t)) - laplacian(h(t-1)))
// with C = c dt / dx (stable for C^2 <= 0.5). The nu term is a Kelvin-Voigt viscous damping growing with k^2: it removes
// the grid-scale checkerboard a leapfrog scheme never dissipates. Bodies in the water hold the surface down under their
// footprint (bow waves, wakes, rings).
//
// The grid lives in the water's rest (Lagrangian) coordinates and scrolls with the camera in whole texels; `Shift`
// re-addresses the previous state.
//
// Ported from Crest 4 (wave-harmonic/crest, MIT) UpdateDynWaves.compute. Water depth per texel is the cell's still water
// level (CellLevels) minus the terrain height (t82); dry texels hold 0 and shallow water damps the waves.
//
// Two sediment fields, both carried along the surface drift (semi-Lagrangian advection), spread slowly and settled:
//   w  silt kicked up by feet on the bed (sources), and
//   z  bed sediment stirred up by the waves, 0..1 of the stirring the water shaders' ResuspensionTurbidity computes: the
//      same linear-wave orbital velocity at the bed, but kept: the field jumps up where the waves stir and clears with
//      the settling time, so a passing swell or a breaker leaves cloudy water that drifts downwind.
// The water shaders add both to the turbidity near the bottom.
//
// Output: x height, y previous height, z wave-stirred sediment, w silt.

struct RippleSource
{
	float2 Position;  // texel coordinates in the current grid
	float Radius;     // texels
	float Depth;      // target surface depression (simulation units, > 0 pushes down)
	float Silt;       // sediment kicked up per step at the centre of the footprint
	float3 Pad;
};

cbuffer RippleSimCB : register(b0)
{
	int2 Shift;  // texel offset of the new grid origin relative to the previous one
	uint NumSources;
	uint GridSize;
	float Damping;        // amplitude retained per step
	float WaveSpeed2;     // C^2
	float SiltDecay;      // silt retained per step (settling)
	float SiltDiffusion;  // fraction of the neighbour difference exchanged per step
	float Viscosity;      // nu
	float TexelSize;      // units
	float StepTime;       // s
	float Pad0;
	int2 OriginTexel;      // grid corner in absolute texels (the grid being written)
	int2 CellBase;         // absolute cell of CellLevels entry 0
	float4 Terrain0;       // xy terrain uv scale, zw offset (PBRWater::Terrain0)
	float4 Terrain1;       // x terrain z at texel value 0, y at 1, z enabled (water levels and terrain known), w unused
	float4 CellLevels[7];  // still water level (absolute z) of the 5 x 5 cells around the eye, at i + 5 j; < -1e8: no water
	float4 Stir;           // x wave angular frequency (rad/s), y amplitude (m), z metres per unit, w unused
	float4 Drift;          // xy sediment drift (texels per step)
};

Texture2D<float4> PreviousState : register(t0);
StructuredBuffer<RippleSource> Sources : register(t1);
Texture2D<float> TerrainTexture : register(t2);
RWTexture2D<float4> CurrentState : register(u0);

static const float CellSize = 4096.0;  // units: one exterior cell

float4 LoadState(int2 p)
{
	if (any(p < 0) || any(p >= (int)GridSize))
		return 0.0;
	return PreviousState.Load(int3(p, 0));
}

/// Bilinear read of the previous state's sediment channels (z, w) at texel-space position `q`.
float2 SampleSediment(float2 q)
{
	float2 f = frac(q - 0.5);
	int2 i = int2(floor(q - 0.5));
	float4 s = lerp(lerp(LoadState(i), LoadState(i + int2(1, 0)), f.x), lerp(LoadState(i + int2(0, 1)), LoadState(i + int2(1, 1)), f.x), f.y);
	return s.zw;
}

/// Share (0..1) of the bed sediment the waves stir up at `depth` (units): near-bed orbital velocity u_b = a w / sinh(k h)
/// (linear waves, Eckart's dispersion approximation) against fine sand and silt's ~0.1 m/s. Mirrors
/// PBRWater::ResuspensionTurbidity.
float WaveStirring(float depth)
{
	float omega = Stir.x;
	float amplitude = Stir.y;
	if (omega <= 0.0 || amplitude <= 0.0)
		return 0.0;
	float h = max(depth * Stir.z, 0.05);
	float k0h = omega * omega * h / 9.81;
	float kh = min(k0h / sqrt(max(tanh(k0h), 1e-6)), 20.0);
	float bedVelocity = amplitude * omega / max(sinh(kh), 1e-3);
	return saturate((bedVelocity - 0.08) / 0.5);
}

/// isfinite() by its bits: the compiler assumes no infinities and may fold the intrinsic away (warning X3577).
bool IsFinite(float x)
{
	return (asuint(x) & 0x7F800000u) != 0x7F800000u;
}

/// Water depth (units) at absolute `absXY`: the cell's still water level above the terrain. 1e6: deep or unknown.
float WaterDepth(float2 absXY)
{
	if (Terrain1.z < 0.5)
		return 1e6;
	int2 cell = int2(floor(absXY / CellSize)) - CellBase;
	if (any(cell < 0) || any(cell >= 5))
		return 1e6;
	int index = cell.x + 5 * cell.y;
	// A cell without cell water may still hold placed water (rivers, streams): unknown, so deep. The level is never below
	// the water at the eye (entry 12, the eye's own cell).
	float level = CellLevels[index >> 2][index & 3];
	float eyeLevel = CellLevels[3].x;
	if (level < -1e8 && eyeLevel < -1e8)
		return 1e6;
	level = max(level, eyeLevel);

	float2 uv = absXY * Terrain0.xy + Terrain0.zw;
	if (any(uv <= 0.0) || any(uv >= 1.0))
		return 1e6;
	// Texel loads, like PBRWater::BilinearLoadGrad: the heights must not depend on the sampler slot's state.
	uint w, h;
	TerrainTexture.GetDimensions(w, h);
	float2 p = uv * float2(w, h) - 0.5;
	int2 i0 = int2(floor(p));
	float2 f = p - i0;
	int2 hi = int2(w, h) - 1;
	int2 a = clamp(i0, 0, hi);
	int2 b = clamp(i0 + 1, 0, hi);
	float t = lerp(lerp(TerrainTexture.Load(int3(a.x, a.y, 0)), TerrainTexture.Load(int3(b.x, a.y, 0)), f.x),
		lerp(TerrainTexture.Load(int3(a.x, b.y, 0)), TerrainTexture.Load(int3(b.x, b.y, 0)), f.x), f.y);
	return level - lerp(Terrain1.x, Terrain1.y, t);
}

[numthreads(8, 8, 1)] void main(uint3 id : SV_DispatchThreadID) {
	if (any(id.xy >= GridSize))
		return;

	int2 p = int2(id.xy) + Shift;
	float2 absXY = (float2(OriginTexel) + float2(id.xy) + 0.5) * TexelSize;

	// Dry texels hold nothing: waves reflect off the shore.
	float depth = WaterDepth(absXY);
	if (depth <= 0.0) {
		CurrentState[id.xy] = 0.0;
		return;
	}

	float4 centre = LoadState(p);
	float4 neighbours = LoadState(p + int2(1, 0)) + LoadState(p - int2(1, 0)) + LoadState(p + int2(0, 1)) + LoadState(p - int2(0, 1));
	float h = centre.x;
	float hPrev = centre.y;
	float lap = neighbours.x - 4.0 * h;
	float lapPrev = neighbours.y - 4.0 * hPrev;

	float hNext = (2.0 * h - hPrev + WaveSpeed2 * lap + Viscosity * (lap - lapPrev)) * Damping;
	// Sediment is carried back along the drift, then spreads and settles.
	float2 carried = SampleSediment(float2(p) + 0.5 - Drift.xy);
	float silt = (carried.y + SiltDiffusion * (neighbours.w * 0.25 - carried.y)) * SiltDecay;
	float stirred = max(carried.x * SiltDecay, WaveStirring(depth));

	// Shallow water damps waves (Crest): deeper than half a wavelength leaves them alone. The shortest wave is two texels.
	float wavelength = 2.0 * TexelSize;
	hNext *= 1.0 - (1.0 - saturate(2.0 * depth / wavelength)) * StepTime * 2.0;

	// Absorb waves at the border so nothing reflects off the edge of the simulated area.
	float2 border = min(float2(id.xy), float(GridSize - 1) - float2(id.xy));
	hNext *= saturate(min(border.x, border.y) / 8.0);

	float2 texel = float2(id.xy) + 0.5;
	[loop] for (uint i = 0; i < NumSources; i++)
	{
		RippleSource s = Sources[i];
		float2 d = texel - s.Position;
		float r2 = dot(d, d) / max(s.Radius * s.Radius, 1e-3);
		if (r2 > 9.0)
			continue;
		// A moving body pushes the surface down to its depression, never up; silt-only sources leave the surface alone.
		if (s.Depth > 0.0)
			hNext = lerp(hNext, min(hNext, -s.Depth), exp(-2.0 * r2));
		silt += s.Silt * exp(-r2);
	}

	// Zero non-finite values (with the level they came from) before the clamps: min / max return the non-NaN operand and
	// would hide them.
	if (!IsFinite(hNext) || !IsFinite(h) || !IsFinite(silt) || !IsFinite(stirred)) {
		CurrentState[id.xy] = 0.0;
		return;
	}
	// Hard bound against runaway feedback.
	hNext = clamp(hNext, -2.0, 2.0);
	silt = clamp(silt, 0.0, 4.0);
	CurrentState[id.xy] = float4(hNext, h, saturate(stirred), silt);
}
