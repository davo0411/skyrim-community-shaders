#ifndef __PBR_WATER_SHORE_WAVES_HLSLI__
#define __PBR_WATER_SHORE_WAVES_HLSLI__

// PBR Water - the shore wave train, its breakers and their curl. Part of PBRWater.hlsli, included where it stands in
// the wave program; not included on its own.

namespace PBRWater
{
	// Shore wave train
	//
	// After Fluid Flux 2's coastline waves (Imaginary Blend; DaiZiLing's HLSL port, Flux2-Shoreline-Wave-HLSL). Near the
	// shore the sea is one train of its dominant waves over a coastline map (ShoreField) holding the travel time tau from
	// each point to the waterline (eikonal |grad tau| = 1 / c(h)), so crests refract towards the depth contours.
	//
	// The phase is cut into whole waves, each shaped by one lookup of the profile (ShoreProfile.h) by phase and stage, the
	// wave's height against the depth under its own crest: it peaks as it shoals, pitches over and collapses into a bore at
	// its limit (McCowan 1894). The profile is flat where one wave ends, so neighbours can differ without a step.
	//
	// Mirrored on the CPU for swimming, buoyancy and floating objects (WaveModel.cpp ShoreTrain).

	/// The most wave heights a wave's water is carried forward by (else small long-period waves would fold). Mirrors
	/// PBRWaterModel::ShoreForwardHeights.
	static const float ShoreForwardHeights = 16.0;

	/// The nearest point of the waterline (absolute units): along the direction of travel, by the signed distance.
	float2 CoastPoint(float2 absXY, ShoreRay ray)
	{
		return absXY + ray.direction * ray.distance;
	}

	/**
	 * One wave's height as a factor on the sea's (mean ~1): a slow group envelope times a memoryless Rayleigh draw
	 * (Longuet-Higgins 1952, 1984), spreading the break points over the surf zone (Thornton and Guza 1983). The draw varies
	 * along the coast over a crest length (ShoreCrestLength; Baker et al. 2023, Nuss et al. 2023). Depends only on the
	 * wave's number and the waterline point. Mirrors PBRWaterModel::ShoreSet.
	 * @param coast the waterline the wave runs to (CoastPoint)
	 * @param index the wave's number (ShoreWaveAt)
	 */
	/**
	 * Value noise for the wave heights: two lattices turned against each other and the world's axes, averaged and
	 * brought back to one noise's contrast. A single lattice's cubic fade flattens along its cell lines, and the
	 * breaking edge (the stage is steep in the height) followed those creases as straight lines and right angles
	 * across the surf. Mirrors PBRWaterModel::ShoreSetNoise.
	 */
	float ShoreSetNoise(float2 q)
	{
		float a = ValueNoise(float2(0.8 * q.x - 0.6 * q.y, 0.6 * q.x + 0.8 * q.y));
		float b = ValueNoise(float2(-0.28 * q.x - 0.96 * q.y, 0.96 * q.x - 0.28 * q.y) + 19.7);
		return 0.5 + (a + b - 1.0) * 0.70710678;
	}

	float ShoreSet(float2 coast, float index)
	{
		float crest = max(Tune4.y * Shore3.w, 1.0);
		float group = saturate(ShoreSetNoise(coast / (3.0 * crest) + index * float2(0.13, 0.07)));
		float2 seed = float2(Hash12(float2(index, 3.7)), Hash12(float2(index, 11.3))) * 61.0;
		// Value noise bunches around its middle: stretched towards a uniform draw before the Rayleigh transform
		// sqrt(-ln(1 - u)), whose mean over a uniform u is Gamma(3/2) = 0.8862.
		float u = clamp(0.5 + 1.7 * (ShoreSetNoise(coast / crest + seed) - 0.5), 0.03, 0.97);
		float rayleigh = sqrt(-log(1.0 - u)) * 1.128379;
		return clamp(1.0 + Tune4.x * (lerp(0.6, 1.4, group) * rayleigh - 1.0), 0.1, ShoreSetCeiling);
	}

	/// Where the bore's front stands in its wave, in phase. Mirrors BoreFront in ShoreProfile.cpp.
	static const float ShoreBoreFront = 0.16;
	/// The phase of a wave at which the depth it answers to is read: where its crest stands as it breaks. Mirrors
	/// PBRWaterModel::ShoreCrestReference.
	static const float ShoreCrestReference = 0.32;
	/// The least a bore's front stands over the bed at the waterline (units): about u0^2 / 9g (Shen and Meyer 1963). Only
	/// seen where no surf simulation takes the wave over.
	static const float ShoreBoreFloor = 0.25 * UnitsPerMetre;
	/// Over this height above the still water (units) the shore waves end; up the beach the water is the surf
	/// simulation's (ComposeSurf).
	static const float ShoreTrainLanding = 0.1 * UnitsPerMetre;

	/**
	 * The phase of a wave's crest at stage `stage`: it moves forward as the wave shoals (0.5 to 0.32) and, as it breaks,
	 * to where the bore's front forms (0.16). Mirrors Evaluate in ShoreProfile.cpp and PBRWaterModel's ShoreCrestPhase.
	 */
	float ShoreCrestPhase(float stage)
	{
		return 0.5 - 0.18 * smoothstep(0.0, 0.5, stage) - (0.32 - ShoreBoreFront) * smoothstep(0.50, 0.72, stage);
	}

	/**
	 * How far the crests run ahead of or behind a straight front along the coast (waves): long, slowly drifting bends.
	 * Depends on the waterline point and the clock only; each term turns a whole number of times per wrap of the clock
	 * (1024 waves). Shore1.x scales it. Mirrors PBRWaterModel::ShoreWobble.
	 * @param coast the waterline the wave runs to (CoastPoint)
	 * @param clock the shore clock (rad)
	 */
	float ShoreWobble(float2 coast, float clock)
	{
		float2 q = coast / max(2.0 * Shore3.w, 1.0);
		static const float2 d0 = float2(1.0, 0.0);
		static const float2 d1 = float2(-0.504846, 0.863209);
		static const float2 d2 = float2(-0.400799, -0.916166);
		float w = 0.5 * sin(dot(q, d0) + clock * (37.0 / 1024.0)) +
		          0.3 * sin(1.73 * dot(q, d1) - clock * (61.0 / 1024.0)) +
		          0.2 * sin(2.91 * dot(q, d2) + clock * (89.0 / 1024.0));
		return Shore1.x * w;
	}

	/**
	 * The phase of the shore train in waves (each cycle is one wave, rising towards the sea), less `whole` whole waves of
	 * the clock: the wave's number is `whole + floor(cycles)`. The clock runs to 1024 waves (6434 rad), where a float
	 * steps by half a milliradian; added to a point's own terms before its whole waves come off, it rounds every vertex's
	 * phase to that step, and a curling lip (whose tip moves ten times as far as the phase) draws the rounding as teeth.
	 * Mirrors the CPU's mainCycles (in double there).
	 */
	float ShoreCycles(ShoreRay ray, float2 coast, float clock, out float whole)
	{
		float clockCycles = clock / Math::TAU;
		whole = floor(clockCycles);
		return (clockCycles - whole) + ray.phaseLag / Math::TAU + ShoreWobble(coast, clock);
	}

	/// One lookup of the wave profile. Mirrors PBRWaterModel::ShoreProfileTable::At.
	float4 ShoreProfileAt(float phase, float stage, float slice)
	{
		static const float2 size = float2(256.0, 64.0);  // ShoreProfileTable::Phases, Stages
		float2 uv = (float2(phase, stage) * (size - 1.0) + 0.5) / size;
		return ShoreProfileTexture.SampleLevel(LinearClampSampler, float3(uv, slice), 0);
	}

	/**
	 * The phase step of the tent that low-passes the breaker's shape to sampling `scale` (units) on a wave of `wavelength`
	 * (units): taps a spacing apart zero the shape's components at the sampling's Nyquist rate, so a crest sharper than a
	 * grazing grid cell does not draw as a row of teeth. 0 where the table's own resolution is finer.
	 */
	float ShoreTentStep(float scale, float wavelength)
	{
		float h = min(scale / max(wavelength, 1e-3), 0.25);
		return h > 1.0 / 256.0 ? h : 0.0;
	}

	/// 0..1 share of waves of wavenumber `k` (rad/unit) that sampling `scale` (units) can carry: 1 up to the Nyquist limit
	/// (k scale = pi / 2), 0 from k scale = pi.
	float ShoreScaleFade(float k, float scale)
	{
		return smoothstep(Math::PI, 0.5 * Math::PI, k * scale);
	}

	/// ShoreProfileAt low-passed over the phase step `h` (ShoreTentStep).
	float4 ShoreProfileFiltered(float phase, float stage, float h)
	{
		float4 shape = ShoreProfileAt(phase, stage, 0.0);
		[branch] if (h > 0.0)
		{
			float4 near = ShoreProfileAt(phase + h, stage, 0.0) + ShoreProfileAt(phase - h, stage, 0.0);
			// Coarse sampling (distant, grazing rows nearly along the crest): the three taps still pass the sharp crest's
			// harmonics, which alias into scallops along it. 1-4-6-4-1 cuts them.
			[branch] if (h > 0.03)
				shape = 0.375 * shape + 0.25 * near + 0.0625 * (ShoreProfileAt(phase + 2.0 * h, stage, 0.0) + ShoreProfileAt(phase - 2.0 * h, stage, 0.0));
			else shape = 0.5 * shape + 0.25 * near;
		}
		return shape;
	}

	/**
	 * Weggel's (1972) breaker index for a plane slope `slope` (tan beta), breaker height `heightMetres` and period
	 * `period` (s): gamma = b(m) - a(m) Hb / (g T^2), a = 43.75 (1 - e^-19m), b = 1.56 / (1 + e^-19.5m). 0.78 on a flat
	 * bed; fitted for slopes up to 1:10. Mirrors PBRWaterModel::ShoreBreakerIndex.
	 */
	float ShoreBreakerIndex(float slope, float heightMetres, float period)
	{
		float m = clamp(slope, 0.0, 0.1);
		float a = 43.75 * (1.0 - exp(-19.0 * m));
		float b = 1.56 / (1.0 + exp(-19.5 * m));
		return clamp(b - a * heightMetres / (GravityMetres * period * period), 0.6, 1.2);
	}

	/**
	 * A wave's stage (ShoreProfile.h) from `ratio`, its shoaled height over the breaker limit under its crest. Up to
	 * the limit the stage is half the cube of the ratio: a wave stays a swell until it is within a quarter of its limit
	 * (a few per cent of the depth at the break point, as shoaling is slow), then steepens and turns over as it breaks. Past it, breaking runs on the distance travelled since the break point in
	 * breaker heights, (1 - ratio^-4/5) / (gamma m) on a slope m (Green's law depth h_b ratio^-4/5). A plunger's lip
	 * lands after Galvin's (1969) x_p = (4.0 - 9.25 m) H_b and the tube is gone within about half a plunge length more
	 * (Svendsen 1984; Peregrine 1983); a spiller has no tube, so the plunge length shrinks with `plunging`. The bore
	 * then runs in to the waterline. Mirrors PBRWaterModel::ShoreBreakerStage.
	 * @param index the breaker index gamma (ShoreBreakerIndex)
	 * @param plunging 0..1 how much of a plunger the breaker is (ShoreBreakerPlunging)
	 */
	float ShoreBreakerStage(float ratio, float slope, float index, float plunging)
	{
		float stage = 0.5 * ratio * ratio * ratio;
		[branch] if (ratio > 1.0)
		{
			float m = clamp(slope, 0.01, 0.3);
			float depthShare = pow(abs(ratio), -0.8);  // h / h_b
			float travelled = (1.0 - depthShare) / (index * m);
			float plunge = max(4.0 - 9.25 * m, 2.0) * lerp(0.35, 1.0, plunging);
			float transition = 0.5 * plunge;
			// Where the bore has formed (share of the breaking depth); the stage runs to 1 at the waterline.
			float formed = 1.0 - (plunge + transition) * index * m;
			if (travelled < plunge)
				stage = 0.5 + 0.16 * travelled / plunge;
			else if (travelled < plunge + transition)
				stage = 0.66 + 0.14 * (travelled - plunge) / transition;
			else
				stage = 0.80 + 0.20 * saturate(1.0 - depthShare / max(formed, 1e-3));
		}
		return stage;
	}

	/**
	 * How much of a plunger a breaker is on a beach of surf similarity `iribarren` (Battjes 1974: spilling below 0.5,
	 * plunging above, surging beyond 3.3; collapsing from about 2). Centred on 0.5. Mirrors
	 * PBRWaterModel::ShoreBreakerPlunging.
	 */
	float ShoreBreakerPlunging(float iribarren)
	{
		return smoothstep(0.35, 0.6, iribarren) * (1.0 - smoothstep(2.0, 3.3, iribarren));
	}

	/// How far a full onshore (+1) or offshore (-1) wind moves the breaker type, as a share of the surf similarity.
	/// Mirrors PBRWaterModel::ShoreWindPlunge.
	static const float ShoreWindPlunge = 0.3;

	/**
	 * The surf similarity the breakers take their type from: the beach's, moved by the wind (onshore makes spillers,
	 * offshore plungers: Douglass 1990; Feddersen and Fincham 2023). Whether waves break at all (WaveContext::beach)
	 * stays the beach's. Mirrors PBRWaterModel::ShoreBreakerIribarren.
	 */
	float ShoreBreakerIribarren(WaveContext ctx)
	{
		return ctx.iribarren * (1.0 - ShoreWindPlunge * ctx.onshoreWind);
	}

	/// The bore's crest as a share of the wave's height: the profile's collapse leaves 1 - 0.42 of it (ShoreProfile.cpp).
	static const float ShoreBoreCrest = 0.58;

	/**
	 * The share of the depth a broken wave's height saturates at in the inner surf on a bed of slope `slope` (tan
	 * beta): about 0.4 on a gentle beach to 0.6 on a steep one (Thornton and Guza 1983; Raubenheimer, Guza and Elgar
	 * 1996).
	 */
	float ShoreSaturatedShare(float slope)
	{
		return 0.4 + 0.2 * saturate((clamp(slope, 0.01, 0.3) - 0.02) / 0.08);
	}

	/**
	 * A breaking wave's height (m) once it is a bore, from its height `height` under the breaker limit (gamma h). The bore
	 * is lower (0.58 of the height at its front), saturates at a share of the depth in the inner surf
	 * (ShoreSaturatedShare), and ends at the waterline with a front that runs on as the swash (Shen and Meyer 1963;
	 * Peregrine and Williams 2001). Comes in with the bore (stage 0.66 to 0.80). Mirrors PBRWaterModel::ShoreBoreHeight.
	 * @param ratio shoaled height over the breaker limit (> 1: broken)
	 * @param depth still water depth under the crest (m)
	 */
	float ShoreBoreHeight(float height, float stage, float ratio, float slope, float index, float depth)
	{
		[branch] if (ratio > 1.0)
		{
			float breakerHeight = index * depth * pow(abs(ratio), 0.8);  // H_b: the limit at the break point's depth
			float saturated = ShoreSaturatedShare(slope) * depth;
			// Over the last few decimetres the bore collapses into the swash.
			float front = max(saturated, 0.15 * breakerHeight * smoothstep(0.05, 0.4, depth)) / ShoreBoreCrest;
			height = lerp(height, front, smoothstep(0.66, 0.80, stage));
		}
		return height;
	}

	/// One wave of a train, as a point on it sees it.
	struct ShoreWave
	{
		float phase;       // where this point is on the wave: 0 the trough ahead of it, 1 the trough behind
		float index;       // the wave's number
		float stage;       // its life, 0 deep water, 0.5 reaching its limit, 1 the bore at the shore
		float height;      // trough to crest (m)
		float wavelength;  // here (units)
	};

	/// Height (m) the sea's dominant waves arrive with from deep water, before shoaling. Mirrors the CPU's ShoreDeepHeight.
	float ShoreDeepHeight(WaveContext ctx)
	{
		return ShoreHeightRatio * ctx.shoreHeight * MetresPerUnit * ctx.damping;
	}

	/**
	 * The depth (m) a wave answers to when its crest stands at absolute `absXY` (ShoreField::crestDepth): averaged
	 * along the crest and held near the least it crossed coming in, so a wave that broke on a bar crosses the deeper
	 * water behind it as a bore, re-forming within a couple of wavelengths. Mirrors ShoreField::CrestDepthAt.
	 * @param fallback the depth to use outside the shore field (m)
	 */
	float ShoreCrestDepth(float2 absXY, float fallback)
	{
		float depth = fallback;
		float2 uv;
		[branch] if (ShoreFieldUV(absXY, uv))
			depth = ShoreRoomTexture.SampleLevel(LinearClampSampler, uv, 0).y;
		return depth;
	}

	/// The wave passing absolute `absXY` at `clock`.
	ShoreWave ShoreWaveAt(float2 absXY, float2 coast, WaveContext ctx, float clock)
	{
		ShoreRay ray = ctx.shore;
		ShoreWave o;
		float whole;
		float cycles = ShoreCycles(ray, coast, clock, whole);
		float wave = floor(cycles);
		o.index = whole + wave;
		o.phase = cycles - wave;
		float omega = max(Shore4.x, 1e-3);
		// No longer than in deep water (phase speed g / omega): a bilinear read across rays that disagree shortens the slowness.
		o.wavelength = Math::TAU / (omega * max(ray.slowness, omega / GravityMetres * MetresPerUnit));

		// Everything about the wave is decided where its crest stands as it breaks, and by a depth that falls as the wave
		// comes in (relaxing back only behind a bar or a rock), so its stage advances.
		float crestDepth = max(ShoreCrestDepth(absXY + ray.direction * ((o.phase - ShoreCrestReference) * o.wavelength), ctx.depth * MetresPerUnit), 0.05);
		float deep = ShoreDeepHeight(ctx) * ShoreSet(coast, o.index);
		float shoaled = deep * ShoalingCoefficient(omega, crestDepth);
		// Onshore wind lowers the breaker index, offshore raises it (ShoreWindBreaking).
		float index = ShoreBreakerIndex(ctx.shore.slope, min(shoaled, ShoreBreakerLimit * crestDepth), Math::TAU / omega) * (1.0 - ShoreWindBreaking * ctx.onshoreWind);
		float limit = index * crestDepth;
		o.height = min(min(shoaled, limit), ShoreSteepestWave * o.wavelength * MetresPerUnit);
		// Rock faces and cliffs: waves surge and go back short of breaking.
		o.stage = min(ShoreBreakerStage(shoaled / limit, ctx.shore.slope, index, ShoreBreakerPlunging(ShoreBreakerIribarren(ctx))), lerp(0.42, 1.0, ctx.beach));
		o.height = ShoreBoreHeight(o.height, o.stage, shoaled / limit, ctx.shore.slope, index, crestDepth);

		return o;
	}

	/**
	 * How real the shore waves' breaking is here, 0..1: only real breakers pitch over and entrain air. A trace from a
	 * couple of centimetres of significant height, full from 40 cm.
	 */
	float BreakerStrength(WaveContext ctx)
	{
		return smoothstep(0.02, 0.4, ctx.shoreHeight * ctx.damping * MetresPerUnit);
	}

	// The breaker's shape and its curl
	//
	// A wave is one hump through its life (ShoreShapeAt, ShoreHump; baked into the profile table by ShoreProfile.cpp): it
	// peaks as it shoals, its crest runs ahead as it breaks, and it becomes a bore with a steep front and a long back.
	//
	// Where the mesh is fine enough the wave also curls over. The water above a pivot on the front face turns forward
	// about it, most at the crest, which becomes the lip's tip, and is thrown ahead into the trough (the shape of
	// Longuet-Higgins' overturning jet; the timing is Galvin's plunge distance, ShoreBreakerStage). The surface stays
	// one sheet, so the lip's underside faces down and the face is seen through the tube. Once the jet lands the tube's
	// roof falls onto the water below and slides back to its place in the bore, and the trough water it strikes is
	// thrown up and outwards (ShoreSplash) as churned white water (ShoreSplashFoam, the aeration), with the spray.
	//
	// The curl is kept apart from the surface it rides on (ShoreTrain::lip), which near the shore is the surf
	// simulation's. Geometry only: the CPU mirror rides the uncurled wave.
	// ------------------------------------------------------------------------
	// The crest pitches forward over a steepening face rather than throwing a long tube: a mesh whose vertices stay on
	// the water's surface cannot carry a thin overturned sheet without folding and stretching, and the whitewater and
	// spray carry the crash.
	static const float ShoreCurlAngle = 1.6;   // turn of the crest at full curl (rad): past vertical, so the lip hangs over the face
	static const float ShoreCurlThrow = 0.45;  // how far the lip is thrown ahead of the face at full curl (wave heights)
	static const float ShoreCurlPivot = 0.45;  // the pivot's height on the front face (share of the crest's)
	/// How far behind the crest the turn runs out (wave heights): the top of the lip.
	static const float ShoreCurlLipLength = 0.6;
	/// Stages of the curl (ShoreBreakerStage): the lip turns over until it lands in the trough, the tube's roof falls onto
	/// the water under it, and that water settles into the bore. The settling follows the impact closely: the fallen roof
	/// lies ahead of the face it turned from, a fold of the surface about half the wave's height that the mesh draws as a
	/// flat top over a wall, so it has merged into the bore (whose front runs out to where the jet landed) by 0.74.
	static const float2 ShoreCurlOverturn = float2(0.44, 0.64);
	static const float2 ShoreCurlImpact = float2(0.60, 0.68);
	static const float2 ShoreCurlSettle = float2(0.66, 0.78);
	/// The stages the curl is drawn over: faded in as the wave steepens, and out once the tube has collapsed into the
	/// bore, soon after the jet lands.
	static const float4 ShoreCurlWindow = float4(0.40, 0.46, 0.82, 0.92);
	/// The stages over which the wave turns into the bore (Evaluate in ShoreProfile.cpp).
	static const float2 ShoreBoreRise = float2(0.58, 0.80);
	/// Smoothstep as ShoreProfile.cpp's: (x - a) / (b - a), clamped and eased.
	float ShoreSmooth(float a, float b, float x)
	{
		float t = saturate((x - a) / (b - a));
		return t * t * (3.0 - 2.0 * t);
	}

	/// The hump of a wave at one stage of its life (Evaluate in ShoreProfile.cpp).
	struct ShoreShape
	{
		float crest;   // the crest's phase
		float front;   // the front face's width (phase)
		float back;    // the back's width while the wave is whole (phase)
		float power;   // the narrowing of the crest
		float lean;    // how far the crest's water is carried forward (share of `forward`)
		float height;  // the crest's height (share of the wave's): the bore is lower than the wave that broke
		float bore;    // 0..1 how far the hump has turned into the bore
	};

	/**
	 * The shape of a wave at stage `v`. Mirrors Evaluate in ShoreProfile.cpp.
	 * @param forwardScale the table's scale of this stage's forward displacement (ShoreProfileAt slice 1, z): 1 for the
	 *                     shape alone
	 */
	ShoreShape ShoreShapeAt(float v, float forwardScale)
	{
		ShoreShape f;
		float s = ShoreSmooth(0.0, 0.5, v);
		f.bore = ShoreSmooth(ShoreBoreRise.x, ShoreBoreRise.y, v);
		f.crest = ShoreCrestPhase(v);
		f.front = lerp(0.5 * (1.0 - s) + 0.075 * s, 0.105, f.bore);
		f.back = 0.5 * (1.0 - s) + 0.30 * s;
		f.power = 1.0 + 1.2 * s;
		f.lean = lerp(0.10 * ShoreSmooth(0.25, 0.55, v), 0.05, f.bore) * forwardScale;
		f.height = 1.0 - (1.0 - ShoreBoreCrest) * ShoreSmooth(0.58, 0.72, v);
		return f;
	}

	/// The hump's height at phase `x` as a share of its crest's: either face falls away from the crest, a raised cosine
	/// narrowed towards it while the wave is whole, a ramp ahead and a long back once it is a bore.
	float ShoreHump(float x, ShoreShape f)
	{
		float xi = x - f.crest;
		float hump;
		if (xi < 0.0) {
			float a = saturate(-xi / f.front);
			float wave = pow(abs(0.5 * (1.0 + cos(Math::PI * a))), f.power);
			hump = lerp(wave, 1.0 - a * a * (3.0 - 2.0 * a), f.bore);
		} else {
			float wave = pow(abs(0.5 * (1.0 + cos(Math::PI * saturate(xi / f.back)))), f.power);
			float bore = exp(-xi / 0.34) * (1.0 - ShoreSmooth(0.82, 1.0, x));
			hump = lerp(wave, bore, f.bore);
		}
		return hump;
	}

	/**
	 * The uncurled wave at phase `x`: where its water stands along the travel (its rest position is -x lambda) and how
	 * high above the trough (units). The same surface as the profile table's.
	 */
	float2 ShoreCurlBackground(float x, ShoreShape f, float lambda, float height, float forward)
	{
		float hump = ShoreHump(x, f);
		return float2(-x * lambda + f.lean * hump * forward, f.height * hump * height);
	}

	/// What a curling wave's shape needs that is the same all along it: worked out once (ShoreCurlSetup) and passed to
	/// every ShoreCurlLip of the wave.
	struct ShoreCurlFrame
	{
		ShoreShape shape;  // the hump the lip is turned out of
		float pivot;       // the pivot's phase on the front face
		float2 pivotAt;    // the pivot (along the travel, up; units)
		float turn;        // the crest's turn now (rad)
		float thrown;      // how far the crest is thrown ahead now (units)
		float impact;      // 0..1 the jet has landed: the roof falls onto the water under it
		float settle;      // 0..1 the fallen roof has slid back to its own place in the bore
		float landing;     // the phase the jet lands at: the splash-up's centre (ShoreSplash)
		float splash;      // 0..1 the splash-up's rise and collapse now
	};

	/// The splash-up the landing jet drives (Peregrine 1983; Bonmarin 1989): the trough water it strikes is thrown up
	/// about as high as the wave and outwards from the point of impact, then falls back within a quarter period.
	static const float ShoreSplashHeight = 0.7;  // its rise at the peak (wave heights)
	static const float ShoreSplashWidth = 0.5;   // its half-width (wave heights)
	/// The outward spread (share of each point's distance from the impact) and forward carry (wave heights) of the water
	/// it throws. Together their slope stays above -0.65 at full splash: below -1 the surface would fold over itself.
	static const float ShoreSplashSpread = 0.4;
	static const float ShoreSplashCarry = 0.25;
	/// Its rise (the jet's impact) and collapse (stages).
	static const float2 ShoreSplashCollapse = float2(0.70, 0.86);

	/// The pivot's phase on the front face of `s`, where the whole wave stands ShoreCurlPivot of its crest high.
	float ShoreCurlPivotPhase(ShoreShape s)
	{
		return s.crest - acos(2.0 * pow(ShoreCurlPivot, 1.0 / s.power) - 1.0) / Math::PI * s.front;
	}

	/**
	 * The frame of a curling wave of stage `v`, wavelength `lambda`, height `height` (units), forward reach `forward`
	 * (units) and its scale for this stage `forwardScale`, and curl strength `amount` (ShoreCurlWeight).
	 */
	ShoreCurlFrame ShoreCurlSetup(float v, float lambda, float height, float forward, float forwardScale, float amount)
	{
		ShoreCurlFrame f;
		f.shape = ShoreShapeAt(v, forwardScale);
		f.pivot = ShoreCurlPivotPhase(f.shape);
		f.pivotAt = ShoreCurlBackground(f.pivot, f.shape, lambda, height, forward);
		// The crest pitches forward as soon as the wave breaks and is thrown into the trough.
		float overturn = saturate((v - ShoreCurlOverturn.x) / (ShoreCurlOverturn.y - ShoreCurlOverturn.x));
		float life = overturn * (1.5 - 0.5 * overturn);
		float fullTurn = ShoreCurlAngle * min(amount, 1.0);
		f.turn = fullTurn * life;
		f.thrown = ShoreCurlThrow * amount * life * height;
		f.impact = ShoreSmooth(ShoreCurlImpact.x, ShoreCurlImpact.y, v);
		f.settle = ShoreSmooth(ShoreCurlSettle.x, ShoreCurlSettle.y, v);
		// Where the lip's tip comes down: the crest turned all the way about the pivot and thrown ahead.
		float2 d = ShoreCurlBackground(f.shape.crest, f.shape, lambda, height, forward) - f.pivotAt;
		float tipAlong = f.pivotAt.x + d.x * cos(f.turn) + d.y * sin(f.turn) + f.thrown;
		f.landing = -tipAlong / max(lambda, 1e-3);
		f.splash = f.impact * (1.0 - ShoreSmooth(ShoreSplashCollapse.x, ShoreSplashCollapse.y, v)) * min(amount, 1.0);
		return f;
	}

	/**
	 * The splash-up's offset at phase `x` (units): x along the travel, y up. A raised, outward-thrown plume centred on the
	 * jet's landing point, gone before the impact and after its collapse.
	 */
	float2 ShoreSplash(float x, ShoreCurlFrame f, float lambda, float height)
	{
		[branch] if (f.splash <= 0.0)
			return 0.0;
		float sigma = max(ShoreSplashWidth * height / max(lambda, 1e-3), 1e-4);
		float u = (x - f.landing) / sigma;
		float s = f.splash * exp(-u * u);
		// The rest position runs -x lambda along the travel: water behind the impact is thrown back, ahead of it forward.
		float along = -(x - f.landing) * lambda * ShoreSplashSpread * s + ShoreSplashCarry * height * s;
		return float2(along, ShoreSplashHeight * height * s);
	}

	/// The white water of the splash-up at phase `x`, 0..1: over the plume and a little past it, from the impact on.
	float ShoreSplashFoam(float x, ShoreCurlFrame f, float lambda, float height)
	{
		float sigma = max(1.5 * ShoreSplashWidth * height / max(lambda, 1e-3), 1e-4);
		float u = (x - f.landing) / sigma;
		return f.impact * (1.0 - f.settle) * exp(-u * u);
	}

	/// How much of the turn the water at phase `x` takes, 0..1: none below the pivot, rising to all of it at the crest,
	/// the lip's tip, and running out behind it over the top of the lip.
	float ShoreCurlShare(float x, ShoreCurlFrame f, float lambda, float height)
	{
		float g = 0.0;
		if (x > f.shape.crest) {
			float behind = (x - f.shape.crest) * lambda / max(ShoreCurlLipLength * height, 1e-3);
			g = exp(-behind * behind);
		} else if (x > f.pivot) {
			float u = (x - f.pivot) / max(f.shape.crest - f.pivot, 1e-4);
			g = u * u;
		}
		return g;
	}

	/**
	 * ShoreCurlShare low-passed 1-4-6-4-1 over taps `e` apart (phase): the lip's tip is sharper than the vertices or pixels
	 * can carry. The share is filtered, not the offset it makes, so each point stays on a turn of its own water: averaged
	 * across the fold, the offsets of the face (none) and of the lip thrown ahead of it drew a straight wall from the
	 * trough to the tip, in front of the tube.
	 */
	float ShoreCurlShareFiltered(float x, float e, ShoreCurlFrame f, float lambda, float height)
	{
		return 0.375 * ShoreCurlShare(x, f, lambda, height) + 0.25 * (ShoreCurlShare(x + e, f, lambda, height) + ShoreCurlShare(x - e, f, lambda, height)) +
		       0.0625 * (ShoreCurlShare(x + 2.0 * e, f, lambda, height) + ShoreCurlShare(x - 2.0 * e, f, lambda, height));
	}

	/**
	 * The curl at phase `x`: xy how far the curled wave stands from ShoreCurlBackground's surface (units), x along the
	 * direction of travel, y up; z 0..1 how much of a thin overturned sheet the water here is (the lip, until its jet
	 * lands), which the shading draws as translucent. Zero where the turn does not reach.
	 * @param f       ShoreCurlSetup of the wave
	 * @param lambda  the wavelength (units)
	 * @param height  trough to crest (units)
	 * @param forward the table's forward reach (units)
	 * @param g       the share of the turn the water here takes (ShoreCurlShare, or ShoreCurlShareFiltered)
	 */
	float3 ShoreCurlLip(float x, ShoreCurlFrame f, float lambda, float height, float forward, float g)
	{
		float2 shape = ShoreCurlBackground(x, f.shape, lambda, height, forward);
		float3 lip = 0.0;
		[branch] if (g > 1e-3)
		{
			float t = f.turn * g;
			float ct = cos(t);
			float st = sin(t);
			float2 d = shape - f.pivotAt;
			float2 curled = f.pivotAt + float2(d.x * ct + d.y * st, d.y * ct - d.x * st);
			curled.x += f.thrown * g;
			[branch] if (f.impact > 0.0)
			{
				// Once the jet has landed the tube's roof falls onto the water under it (the point of that surface
				// below it, found by iteration since the surface leans forward) and stays where it landed, ahead of the
				// face: drawn back along the surface to its own place it pulled the lip back into the wave. It merges
				// into the bore as the curl's offset fades (settle).
				float under = saturate(-curled.x / max(lambda, 1e-3));
				[unroll] for (uint i = 0; i < 8; i++)
					under = saturate(under + (ShoreCurlBackground(under, f.shape, lambda, height, forward).x - curled.x) / max(lambda, 1e-3));
				float2 landed = float2(curled.x, ShoreCurlBackground(under, f.shape, lambda, height, forward).y);
				curled = lerp(curled, landed, f.impact);
				curled = lerp(curled, shape, f.settle);
			}
			// Thin where the water has turned over by more than about 30 degrees; aerated white water once the jet lands.
			lip = float3(curled - shape, saturate(2.0 * t) * (1.0 - f.impact));
		}
		// The splash-up the jet drives where it lands, ahead of the turned water.
		lip.xy += ShoreSplash(x, f, lambda, height);
		return lip;
	}

	/// Segments the arc-length map (ShoreArcPhase) measures the curled wave over.
	static const uint ShoreArcSegments = 16;

	/**
	 * The phases the vertices at rest phases `x` (this frame's and last frame's) draw, and the map's slope at each
	 * (`slope`, d mapped / d x): the curled wave reparametrised by its arc length. The curl turns a few centimetres of
	 * rest water at the crest into a metre of lip, so vertices evenly spaced at rest (the grid) land tens of centimetres
	 * apart on the lip and draw it as facets, while the trough before it has vertices to spare. Between the trough ahead
	 * of the pivot and the lip's end the map moves each vertex along the same surface (ShoreCurlBackground plus `curl`
	 * times ShoreCurlLip, measured over ShoreArcSegments chords) so they fall evenly along it, piecewise linearly in its
	 * cumulative length; elsewhere, and as `curl` fades, it is the identity. A reparametrisation only: the surface is
	 * unchanged, so the profile, the lip, the foam and last frame's position all go through it (ShoreWaveShape), and the
	 * normals cancel its slope.
	 */
	float2 ShoreArcPhase(float2 x, ShoreCurlFrame f, float lambda, float height, float forward, float curl, out float2 slope)
	{
		slope = 1.0;
		float a = saturate(f.pivot - 0.5 * (f.shape.crest - f.pivot) - 0.02);
		float b = saturate(f.shape.crest + 3.0 * ShoreCurlLipLength * height / max(lambda, 1e-3) + 0.05);
		bool2 inside = x > a && x < b;
		[branch] if (curl <= 0.0 || !any(inside) || b - a < 1e-4)
			return x;
		float step = (b - a) / ShoreArcSegments;
		float lengths[ShoreArcSegments];
		float total = 0.0;
		float2 last = ShoreCurlBackground(a, f.shape, lambda, height, forward) + curl * ShoreCurlLip(a, f, lambda, height, forward, ShoreCurlShare(a, f, lambda, height)).xy;
		[loop] for (uint k = 0; k < ShoreArcSegments; k++)
		{
			float xk = a + (k + 1) * step;
			float2 at = ShoreCurlBackground(xk, f.shape, lambda, height, forward) + curl * ShoreCurlLip(xk, f, lambda, height, forward, ShoreCurlShare(xk, f, lambda, height)).xy;
			lengths[k] = length(at - last);
			total += lengths[k];
			last = at;
		}
		// Each chord plus twice the mean one: no stretch keeps less than two thirds of its rest vertices (the map's slope
		// stays under 1.5) while the lip still gains several times its share. Squeezed harder, the face before and under
		// the lip fell between rows that step across it on the grid's diagonal, and the lip's landing drew as teeth.
		float floorLength = 2.0 * max(total / ShoreArcSegments, 0.1 * step * lambda);
		[unroll] for (uint m = 0; m < ShoreArcSegments; m++)
			lengths[m] += floorLength;
		total += floorLength * ShoreArcSegments;
		float2 target = saturate((x - a) / (b - a)) * total;
		float2 mapped = x;
		float2 mappedSlope = 1.0;
		float covered = 0.0;
		[loop] for (uint j = 0; j < ShoreArcSegments; j++)
		{
			bool final = j == ShoreArcSegments - 1;
			bool2 here = target >= covered && (target < covered + lengths[j] || final);
			float2 at = a + (j + saturate((target - covered) / lengths[j])) * step;
			mapped = here ? at : mapped;
			mappedSlope = here ? step / lengths[j] * total / (b - a) : mappedSlope;
			covered += lengths[j];
		}
		// Blended in with the curl, so the map never switches on at once.
		slope = inside ? lerp(1.0, mappedSlope, curl) : 1.0;
		return inside ? lerp(x, mapped, curl) : x;
	}

	/**
	 * The projected grid's spacing (units) at camera-relative `positionWS` on its plane, or 1e6 where the draw is no grid's
	 * (Tess0.x: 3 the deferred surface, which shades only the grids, 6 a grid's cells). A cell is Grid Cell Size (Tess0.y)
	 * pixels on screen where the grid is even: across the view that is its width at this distance, along it the width
	 * stretched by the grazing angle (ProjectedGridCS Evaluate takes the longer side). The warp spreads the cells by where
	 * the waves move: the first grid's density over its rectangle (GridDensity, Proj2) shrinks them where they are denser.
	 * A function of the position and the frame only, so the grid's vertices and the pixels agree on it.
	 * @param maxDensity the most of the warp's density counted (the density is a coarse map, a frame old)
	 */
	float GridSpacing(float3 positionWS, float maxDensity = 1e6)
	{
		float spacing = 1e6;
		[branch] if (abs(Tess0.x - 3.0) < 0.5 || Tess0.x > 5.5)
		{
			float distance = max(length(positionWS), 1.0);
			float across = Tess0.y * distance / max(Tess0.w, 1e-3);
			float along = across / max(abs(positionWS.z) / distance, 0.01);
			float2 density = 1.0;
			float4 clip = mul(FrameBuffer::CameraViewProj, float4(positionWS, 1.0));
			float2 uv = (clip.xy / max(clip.w, 1e-6) - Proj2.xz) / max(Proj2.yw - Proj2.xz, 1e-6);
			[branch] if (clip.w > 0.0 && Proj2.y > Proj2.x && all(uv >= 0.0) && all(uv <= 1.0))
			{
				// The density's texels sit at the warp's points, the rectangle's corners at the outer texels' centres.
				float2 points;
				GridDensity.GetDimensions(points.x, points.y);
				density = clamp(GridDensity.SampleLevel(LinearClampSampler, (uv * (points - 1.0) + 0.5) / points, 0), 0.05, maxDensity);
			}
			spacing = max(across / density.x, along / density.y);
		}
		return spacing;
	}

	/// Whether curls are on and `stage` lies in the stages the curl is drawn over.
	bool ShoreCurlStages(float stage)
	{
		return Shore3.z > 0.0 && stage > ShoreCurlWindow.x && stage < ShoreCurlWindow.w;
	}

	/**
	 * Where a wave of height `height` (units) at stage `stage` takes the curl's shape at camera-relative `positionWS` on a
	 * beach of surf similarity `iribarren`. Returns the share of the curl (ShoreCurlLip) over the table's shape (0..1)
	 * and sets `amount` to the curl's strength (Shore3.z at most). Weaker plungers and meshes too coarse for the lip
	 * get a weaker curl, not a partial blend of the full one; the share only fades the lip in and out at the stage
	 * window's ends.
	 */
	float ShoreCurlWeight(float3 positionWS, float height, float stage, float iribarren, out float amount)
	{
		float weight = 0.0;
		amount = 0.0;
		[branch] if (ShoreCurlStages(stage))
		{
			// Only plungers curl (Battjes 1974); a wave that plunges at all throws its lip all the way over.
			float plunging = ShoreBreakerPlunging(iribarren);
			// The lip (ShoreCurlLip: its tip runs out over ShoreCurlLipLength of the wave's height) needs some eight vertices
			// across it: coarser, the rows catch its tip at different phases from vertex to vertex and draw the crest as
			// teeth. Further out the face and the whitewater carry the breaker. GridSpacing credits the warp only where it
			// makes the cells coarser: its density map is coarse and would claim fine cells where they are still being refined.
			float lipSize = ShoreCurlLipLength * height;
			float spacing = GridSpacing(positionWS, 1.0);
			amount = Shore3.z * smoothstep(0.0, 0.3, plunging) * smoothstep(lipSize / 4.0, lipSize / 8.0, spacing);
			if (amount > 0.0)
				weight = smoothstep(ShoreCurlWindow.x, ShoreCurlWindow.y, stage) * (1.0 - smoothstep(ShoreCurlWindow.z, ShoreCurlWindow.w, stage));
		}
		return weight;
	}

	struct ShoreTrain
	{
		float3 displacement;          // world-space offset (units), without the lip
		float3 previousDisplacement;  // the same last frame (motion vectors)
		float2 slope;                 // height gradient (units/unit)
		float3 compression;           // horizontal displacement gradient: x dDx/dx, y dDy/dy, z dDx/dy
		float3 lip;                   // a breaker's overturning lip: its offset from the surface it rides on (units)
		float3 previousLip;           // the same last frame
		float2 lipSlope;              // the lip's share of the height gradient
		float3 lipCompression;        // and of the horizontal displacement gradient
		float foam;                   // 0..1 white water the waves carry here
		float breakStage;             // 0..1 the wave breaking here (pitching forward or broken), weighted by the train's share
		float slopeVariance;          // slope variance the scale filters out (for roughness)
		float curl;                   // 0..1 how much of a breaker's curl is shown here: the surface may face down
		float crest;                  // units above the still water the crest of the shore wave here stands (its top)
		float bore;                   // 0..1 the wave has broken into a bore: its white water lies on a flattened surface (stage 0.7..0.85)
		float aeration;               // 0..1 air churned into the water here (ShoreAeration): the crushed tube, the splash-up and the roller
		float impact;                 // 0..1 the wave's jet has landed (stage past 0.6): its folding surface is white water from now on
		float clearFace;              // 0..1 the steepening face, the lip and the tube of a wave about to plunge: clear water (ShoreClearFace)
		float curlNeed;               // 0..1 a plunger in its curl's stages passes here: the curl shows where the vertices are fine enough (the grid refines here)
		// Set by ComposeSurf:
		float rawHeight;     // the train's own height here, before the surf simulation took over (units above the still water)
		float surf;          // 0..1 share of the surf simulation in the drawn surface here
		float sheetSurface;  // the simulation's surface here (units above the still water)
		float sheetDepth;    // its depth (units; 0 where dry or not drawn)
		float sheetFoam;     // 0..1 the white water it carries
		float seaHold;       // 0..1 the sea is held over a bed below the still water (SeaFloorHold): none where the simulation alone is the water
	};

	/**
	 * Air in the breaking wave at phase `x` and stage `v`, 0..1, behind `front` (the foot of the front face). Clear
	 * before the jet lands (white only at the lip's crown, the profile's foam); then the collapsing tube and the
	 * splash-up it drives turn the crushed region opaque (void fractions to 0.6 and 0.35: Na et al. 2016; Lubin et al. 2011).
	 * That becomes the roller on the bore's front, thinning behind it and weakening as the bore runs into the shallows.
	 */
	float ShoreAeration(float x, float v, float front, float tent)
	{
		// Behind the front: the whole crushed tube at first (to about the old crest), a roller a wave height long once
		// the bore has formed.
		float impact = ShoreSmooth(0.58, 0.64, v);
		float tail = lerp(0.34, 0.10, ShoreSmooth(0.72, 0.95, v));
		float ahead = ShoreSmooth(front - 0.04 - tent, front + tent, x);
		float behind = x <= front ? 1.0 : exp(-(x - front) / tail);
		float roller = ahead * behind * (1.0 - ShoreSmooth(0.82, 1.0, x));
		return impact * roller * (1.0 - 0.5 * ShoreSmooth(0.88, 1.0, v));
	}

	/**
	 * The part of a wave about to plunge that is clear water, 0..1: its face, lip and tube from when it steepens until the
	 * jet lands. The sea's foam is drawn off it (BreakerFoam keeps the lip's crown).
	 */
	float ShoreClearFace(float x, float v)
	{
		float window = ShoreSmooth(0.38, 0.46, v) * (1.0 - ShoreSmooth(0.62, 0.67, v));
		// Counted from the foot of the front face, so the flat water in front of the plunger keeps its foam.
		ShoreShape shape = ShoreShapeAt(v, 1.0);
		float foot = shape.crest - shape.front;
		return window * ShoreSmooth(foot - 0.02, foot + 0.3 * shape.front, x) * (1.0 - ShoreSmooth(shape.crest + 0.04, shape.crest + 0.12, x));
	}

	/**
	 * The shape of one wave of the train (ShoreWaves) at undisplaced camera-relative `positionWS`, added to `o`.
	 * @param wave   the wave passing here (ShoreWaveAt)
	 * @param height its height here (units)
	 * @param gate   the train's share here
	 * @param w      the same times the fade of waves the mesh or the pixel cannot carry
	 */
	void ShoreWaveShape(inout ShoreTrain o, float3 positionWS, float2 absXY, float2 coast, WaveContext ctx, ShoreWave wave, float height, float gate, float w, float scale, bool previous, bool shading)
	{
		float tent = ShoreTentStep(scale, wave.wavelength);
		// The reach from the wave's own height (set by the depth under its crest, smooth along it), not `height`, which a
		// broken wave takes from the depth under each point (ShoreWaves): over rocks and ledges that changes within a few
		// metres, and the forward push followed it, folding the mesh into shards where the bore forms. As the CPU's.
		float forward = min(wave.wavelength, ShoreForwardHeights * wave.height * UnitsPerMetre);
		// The profile's second slice at this stage: z the scale of its forward displacement (the curl), w its steepest stretch.
		float4 stageRow = ShoreProfileAt(0.0, wave.stage, 1.0);
		// The crest's forward lean must never carry one part of the surface past the water ahead of it: the surface would
		// fold over itself (the profile reaches ~3 times past that as the wave breaks), and the mesh draws the fold as shards.
		// Only the curl (ShoreCurlLip, a separate offset) turns the water over. Held to foldLimit of the distance along the
		// travel by the stage's steepest stretch (the table's slice 1 w), one reach for the whole wave: a reach cut by the
		// stretch at each point would itself change across the wave and fold it where the cut changes fastest. A bore's
		// roller front stands at about 30 degrees (Svendsen 1984), the profile's ramp: the whole wave's limit would squeeze
		// it into a ~55 degree wall that the foam streaks down, so the limit drops to a tenth as the bore forms.
		{
			float foldLimit = lerp(0.6, 0.1, ShoreSmooth(ShoreBoreRise.x, ShoreBoreRise.y, wave.stage));
			float perUnit = stageRow.w * forward / max(wave.wavelength, 1e-3);
			forward *= min(1.0, foldLimit / max(perUnit, 1e-4));
		}
		// Across the travel too: carried `forward` along a direction that turns, the surface folds once forward * turn
		// reaches 1, a crease through the curl where fronts from two shores meet. Held under half the inverse of the turn,
		// eased in so the lean follows the (smoothed) turn smoothly. Mirrors PBRWaterModel's ShoreTrain.
		float turnLean = 2.0 * forward * ctx.shore.turn;
		forward *= rsqrt(1.0 + turnLean * turnLean);
		float2 dir = ctx.shore.direction;
		float omega = max(Shore4.x, 1e-3);

		// The profile stands on its trough. The mean level comes from the depth here, not the wave's: about half the height
		// for a sinusoid, less as it narrows.
		float localDepth = max(ctx.depth * MetresPerUnit, 0.05);
		float localShoaled = ShoreDeepHeight(ctx) * ShoalingCoefficient(omega, localDepth);
		float localLimit = ShoreBreakerLimit * localDepth;
		float meanLevel = min(localShoaled, localLimit) * lerp(0.5, 0.22, saturate(2.0 * localShoaled / (localShoaled + localLimit))) * UnitsPerMetre;

		float restPhase = wave.phase;
		float lastRest = wave.phase;
		if (previous) {
			float whole;
			float cycles = ShoreCycles(ctx.shore, coast, Shore2.y, whole);
			lastRest = cycles - floor(cycles);
		}

		// Each wave breaks in its own sections along its crest: some plunge and curl, some spill, a different pattern for
		// every wave, so the peel runs along the crest (a plunging section about one to two wavelengths long). Without it
		// a whole crest across a cove curls as one wall. Laid out along the coast (the waterline each ray runs to), as the
		// wave heights are (ShoreSet): constant along a ray, smooth along a crest even where the rays fan out round an islet
		// (a position projected on the turning direction would jump by noise cells between neighbouring vertices there).
		// Scaled by the deep-water wavelength (about one and a half breaking ones), a constant: the coast point is a world
		// position ~1e5 units out, and over the local wavelength, which changes with the depth from vertex to vertex, the
		// noise moved by most of a cell between neighbours and each vertex curled or not on its own (a sawtooth lip).
		float peel = ValueNoise(coast / max(Shore3.w, 1.0) + wave.index * float2(3.71, 1.93));
		float iribarren = ShoreBreakerIribarren(ctx) * lerp(0.6, 1.8, peel);
		// The lip is the wave's, thrown before it lands: sized from its own height, not `height`, which the bore takes from
		// the depth under each point and which over rocks changes from vertex to vertex.
		float lipHeight = wave.height * UnitsPerMetre;
		float curlAmount;
		float curl = ShoreCurlWeight(positionWS, lipHeight, wave.stage, iribarren, curlAmount);
		curlAmount *= smoothstep(0.3, 0.55, peel) * lerp(0.8, 1.3, Hash12(float2(wave.index, 5.9)));
		curl *= smoothstep(0.3, 0.55, peel);
		// A lip only curls over water deeper than itself (breaking depth ~1.3 H, McCowan): where the bed rises to the
		// surface (a rock, a reef's edge) the train's gate drops to zero within 10 cm of the waterline while the lip still
		// throws its vertices metres forward, and the triangles across stretch into shards. Faded in over one to two lip
		// heights of depth, the lip's offset changes as slowly as the bed rises.
		float lipDepth = smoothstep(1.0, 2.0, ctx.depth / max(lipHeight, 1e-3));
		curl *= lipDepth;
		curlAmount *= lipDepth;

		// Where the wave curls, the vertices are spread evenly along the curled surface (ShoreArcPhase): every term below
		// reads the mapped phase, with its slope `arcSlope` on the filters' widths and the rates of change.
		ShoreCurlFrame frame = (ShoreCurlFrame)0;
		float phase = restPhase;
		float lastPhase = lastRest;
		float arcSlope = 1.0;
		float lastArcSlope = 1.0;
		[branch] if (curl > 0.0)
		{
			frame = ShoreCurlSetup(wave.stage, wave.wavelength, lipHeight, forward, stageRow.z, curlAmount);
			float2 slopes;
			float2 mapped = ShoreArcPhase(float2(restPhase, lastRest), frame, wave.wavelength, lipHeight, forward, curl, slopes);
			phase = mapped.x;
			lastPhase = mapped.y;
			arcSlope = slopes.x;
			lastArcSlope = slopes.y;
		}
		float4 shape = ShoreProfileFiltered(phase, wave.stage, tent * arcSlope);

		// Along the travel and up (units), and their rates of change with the rest phase. The map draws the point at
		// `phase` for the vertex resting at `restPhase`, so the along offset also carries the rest positions' difference.
		float along = shape.x * forward - (phase - restPhase) * wave.wavelength;
		float up = shape.y * height;
		float dAlong = shape.z * forward * arcSlope - (arcSlope - 1.0) * wave.wavelength;
		float dUp = shape.w * height * arcSlope;

		// The curl: the lip's offset from the table's surface, and its rates of change (central differences: they carry the
		// surface around the lip and under it). The lip's tip is sharper than the vertices or pixels can carry: its turn is
		// low-passed as the shape is (ShoreTentStep, ShoreCurlShareFiltered), its taps the differences' own.
		float2 lip = 0.0;
		float2 dLip = 0.0;
		float2 lastLip = 0.0;
		// The profile's second slice: x the foam (shading).
		float4 profileFoam = 0.0;
		float foamTent = tent * arcSlope;
		[branch] if (shading)
			profileFoam = foamTent > 0.0 ? 0.5 * ShoreProfileAt(phase, wave.stage, 1.0) + 0.25 * (ShoreProfileAt(phase + foamTent, wave.stage, 1.0) + ShoreProfileAt(phase - foamTent, wave.stage, 1.0)) : ShoreProfileAt(phase, wave.stage, 1.0);
		[branch] if (curl > 0.0)
		{
			float e = max(1.0 / 512.0, tent) * arcSlope;
			float3 c0 = ShoreCurlLip(phase, frame, wave.wavelength, lipHeight, forward, ShoreCurlShareFiltered(phase, e, frame, wave.wavelength, lipHeight));
			float3 cA = ShoreCurlLip(phase + e, frame, wave.wavelength, lipHeight, forward, ShoreCurlShareFiltered(phase + e, e, frame, wave.wavelength, lipHeight));
			float3 cB = ShoreCurlLip(phase - e, frame, wave.wavelength, lipHeight, forward, ShoreCurlShareFiltered(phase - e, e, frame, wave.wavelength, lipHeight));
			lip = curl * c0.xy;
			dLip = curl * (cA.xy - cB.xy) / (2.0 * e) * arcSlope;
			if (previous) {
				float el = max(1.0 / 512.0, tent) * lastArcSlope;
				lastLip = curl * ShoreCurlLip(lastPhase, frame, wave.wavelength, lipHeight, forward, ShoreCurlShareFiltered(lastPhase, el, frame, wave.wavelength, lipHeight)).xy;
			}
			// Only the overturned sheet itself is the thin lip the shading draws through; the rest of the wave is whole.
			o.curl = curl * c0.z * w;
		}
		o.bore = smoothstep(0.70, 0.85, wave.stage) * gate;
		o.crest = (height - meanLevel) * w;

		// The churned water starts at the foot of the front face, where the lip came down and the splash-up rises.
		ShoreShape hump = ShoreShapeAt(wave.stage, 1.0);
		float aeration = ShoreAeration(phase, wave.stage, hump.crest - 0.5 * hump.front, tent * arcSlope);
		// A plunger's splash-up is churned white water from the impact on.
		[branch] if (curl > 0.0)
			aeration = max(aeration, curl * ShoreSplashFoam(phase, frame, wave.wavelength, lipHeight));
		aeration *= BreakerStrength(ctx);
		o.aeration = aeration * gate;
		o.impact = ShoreSmooth(0.58, 0.66, wave.stage) * gate;
		o.clearFace = ShoreClearFace(phase, wave.stage) * gate;
		// Whatever the spacing: the projected grid refines the cells where this is set (ProjectedGridCS FlagCS). Only over
		// the part of the wave the lip reaches: from the trough ahead, where the jet lands, to a few lip
		// lengths behind the crest (ShoreCurlLip's turn runs out there).
		bool curlStages = Shore3.z > 0.0 && wave.stage > ShoreCurlWindow.x && wave.stage < ShoreCurlWindow.w;
		float lipEnd = ShoreCrestPhase(wave.stage) + 3.0 * ShoreCurlLipLength * lipHeight / max(wave.wavelength, 1e-3) + 0.05;
		o.curlNeed = curlStages && wave.phase < lipEnd && ShoreBreakerPlunging(iribarren) > 0.0 && peel > 0.3 ? gate : 0.0;

		o.displacement = float3(dir * along, up - meanLevel) * w;
		o.lip = float3(dir * lip.x, lip.y) * w;
		// The phase rises towards the sea, a wavelength per cycle.
		float2 gradPhase = -dir / wave.wavelength;
		o.slope = (dUp * w) * gradPhase;
		o.lipSlope = (dLip.y * w) * gradPhase;

		float3 stretch = float3(dir.x * gradPhase.x, dir.y * gradPhase.y, dir.x * gradPhase.y);
		o.compression = stretch * (dAlong * w);
		o.lipCompression = stretch * (dLip.x * w);
		o.breakStage = smoothstep(0.45, 0.6, wave.stage) * gate;
		if (shading)
			o.foam = profileFoam.x * gate * BreakerStrength(ctx);
		if (previous) {
			float4 last = ShoreProfileFiltered(lastPhase, wave.stage, tent * lastArcSlope);
			float2 lastShape = float2(last.x * forward - (lastPhase - lastRest) * wave.wavelength, last.y * height);
			o.previousDisplacement += float3(dir * lastShape.x, lastShape.y - meanLevel) * w;
			o.previousLip = float3(dir * lastLip.x, lastLip.y) * w;
		}
	}

	/**
	 * The shore wave train at undisplaced camera-relative `positionWS`, weighted by its share ctx.train (ComposeSurf hands
	 * it to the surf simulation near the shore). Shared by geometry, compute passes and shading; mirrored on the CPU
	 * (WaveModel.cpp).
	 * @param scale vertex spacing or pixel footprint (units): waves shorter than it fade out into the slope variance;
	 *   0: exact
	 * @param previous also evaluate last frame's displacement (motion vectors)
	 * @param shading also read the foam (pixel shader)
	 */
	ShoreTrain ShoreWaves(float3 positionWS, WaveContext ctx, float scale, bool previous, bool shading)
	{
		ShoreTrain o = (ShoreTrain)0;
		// The train ends at the still waterline: up the beach the water is the surf simulation's.
		float gate = ctx.train * (1.0 - smoothstep(0.0, ShoreTrainLanding, ctx.elevation));
		[branch] if (gate > 0.0)
		{
			float omega = max(Shore4.x, 1e-3);
			float k = omega * max(ctx.shore.slowness, omega / GravityMetres * MetresPerUnit);
			float fade = smoothstep(Math::PI, 0.5 * Math::PI, k * scale);
			[branch] if (fade <= 0.0)
			{
				// Too short for the mesh or pixel: only the slope variance, from the sea's height shoaled to the depth here.
				float localDepth = max(ctx.depth * MetresPerUnit, 0.05);
				float approx = min(ShoreDeepHeight(ctx) * ShoalingCoefficient(omega, localDepth), ShoreBreakerLimit * localDepth) * UnitsPerMetre;
				float a = 0.5 * approx;
				o.slopeVariance = gate * gate * 0.5 * a * a * k * k;
			}
			else
			{
				float2 absXY = positionWS.xy + FrameBuffer::CameraPosAdjust.xy;
				float2 coast = CoastPoint(absXY, ctx.shore);
				ShoreWave wave = ShoreWaveAt(absXY, coast, ctx, Shore2.x);
				float w = gate * fade;
				float height = wave.height * UnitsPerMetre;
				// A broken wave answers to the water it is in: in the inner surf its height saturates at 0.4 to 0.6 of the
				// local depth (Thornton and Guza 1983), not the depth under its crest further out. Down to the waterline it
				// keeps a low front (ShoreBoreFloor).
				float saturated = max(ShoreSaturatedShare(ctx.shore.slope) * max(ctx.depth, 0.0), ShoreBoreFloor) / ShoreBoreCrest;
				height = lerp(height, min(height, saturated), smoothstep(ShoreBoreRise.x, ShoreBoreRise.y, wave.stage));
				float amplitudeUnits = 0.5 * height;
				o.slopeVariance = (1.0 - fade * fade) * gate * gate * 0.5 * amplitudeUnits * amplitudeUnits * k * k;
				[branch] if (w > 0.0)
					ShoreWaveShape(o, positionWS, absXY, coast, ctx, wave, height, gate, w, scale, previous, shading);
			}
		}
		return o;
	}
}

#endif  // __PBR_WATER_SHORE_WAVES_HLSLI__
