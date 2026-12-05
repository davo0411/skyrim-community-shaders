#pragma once

/**
 * @brief The lace whitewater breaks up into: a tileable threshold map the shore's foam coverage is cut against
 * (ShoreSurf.hlsli ShoreFoamLace).
 *
 * Breaking leaves a sheet of bubbles that drains and bursts into a network of bubble rafts around dark holes of open
 * water (Callaghan, Deane and Stokes 2013). Each texel holds the coverage at which it turns white: lowest along the
 * edges of jittered Voronoi cells (the rafts' walls), highest at their centres (the holes), the holes sized by a
 * coarser noise. Ranked to a uniform distribution, so a coverage c whitens a share c of the water.
 */
namespace PBRWaterFoamLace
{
	inline constexpr uint32_t Size = 256;      ///< texels across the tile
	inline constexpr float TileMetres = 6.0f;  ///< the tile's size on the water (ShoreSurf.hlsli ShoreFoamLace mirrors it)

	/** @brief Bakes the map (a few milliseconds once) into an R8 texture with its full mip chain. */
	winrt::com_ptr<ID3D11ShaderResourceView> CreateLace();
}
