#ifndef __PBR_WATER_FOAM_HLSLI__
#define __PBR_WATER_FOAM_HLSLI__

// ============================================================================
// PBR Water - the foam's optics. The foam itself is a Jacobian coverage, the open sea's and the shore's
// (PBRWater.hlsli BiasedJacobian), drawn plainly in Water.hlsl.
// ============================================================================

namespace PBRWaterFoam
{
	/// Reflectance of dense foam (linear RGB, Lambertian: Dupuy & Bruneton 2012 after Koepke 1984): about 55 % of visible
	/// light (Whitlock, Bartlett & Gurganus 1982), a little less towards the red, where the water between the bubbles
	/// absorbs (Frouin, Schwindling & Deschamps 1996).
	static const float3 Albedo = float3(0.47, 0.53, 0.56);
}

#endif  // __PBR_WATER_FOAM_HLSLI__
