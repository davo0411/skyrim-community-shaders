#ifndef __PBR_WATER_PROJECTED_GRID_HLSLI__
#define __PBR_WATER_PROJECTED_GRID_HLSLI__

// ============================================================================
// PBR Water - the projected grids (PBRWater/ProjectedGrid.cpp, ProjectedGridCS.hlsl, Water.hlsl GridWaterVertex).
// One mesh per water level on screen, (columns + 1) x (rows + 1) vertices over the part of the screen the level's water
// can cover, spread by where the waves move (ProjectedGridCS WarpCS) and cast onto the level's plane. Drawn indexed, two
// triangles a cell, cells row after row.
// ============================================================================

#define PBRW_GRID_MAX_LEVELS 4  // ProjectedGrid::MaxLevels
#define PBRW_WARP_NI 96         // ProjectedGrid::WarpColumns: the warp's points across the grid's rectangle
#define PBRW_WARP_NJ 54         // ProjectedGrid::WarpRows: and down it
#define PBRW_WARP_K 128         // ProjectedGrid::WarpTable: entries of each of the warp's tables

namespace PBRWaterGrid
{
	/// One grid's layout (ProjectedGrid::GpuLevel).
	struct Level
	{
		float4 range;      // xy the grid's NDC x from and to, zw its NDC y from and to
		float4 plane;      // x the level relative to the camera (units, never within a unit of 0), y the farthest a vertex is cast (units)
		uint4 layout;      // x columns, y rows, z its first vertex, w its first cell
		uint4 warp;        // x its first warp point, y its first warp table entry, z 1 when it writes the density texture
		float4 texCoordU;  // texture coordinate u = dot(xy, absolute xy) + z
		float4 texCoordV;  // and v
	};

	uint VertexIndex(uint2 g, uint columns)
	{
		return g.y * (columns + 1) + g.x;
	}
}

#endif  // __PBR_WATER_PROJECTED_GRID_HLSLI__
