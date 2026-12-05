#include "FoamLace.h"

#include "Utils/D3D.h"

#include <algorithm>
#include <cmath>
#include <numeric>
#include <vector>

namespace
{
	/// Integer hash to [0, 1) (Wellons' lowbias32).
	float Hash(uint32_t x)
	{
		x ^= x >> 16;
		x *= 0x7feb352du;
		x ^= x >> 15;
		x *= 0x846ca68bu;
		x ^= x >> 16;
		return static_cast<float>(x & 0xffffffu) / 16777216.0f;
	}

	uint32_t CellKey(int x, int y, int cells, uint32_t seed)
	{
		const int wx = ((x % cells) + cells) % cells;
		const int wy = ((y % cells) + cells) % cells;
		return static_cast<uint32_t>(wy * cells + wx) * 2654435761u + seed;
	}

	/// Voronoi F2 - F1 over `cells` jittered cells per tile, at tile coordinates `u`, `v` in [0, 1): 0 on a cell's edge.
	float CellEdge(float u, float v, int cells, uint32_t seed)
	{
		const float px = u * cells, py = v * cells;
		const int cx = static_cast<int>(std::floor(px)), cy = static_cast<int>(std::floor(py));
		float f1 = 1e9f, f2 = 1e9f;
		for (int j = -1; j <= 1; ++j) {
			for (int i = -1; i <= 1; ++i) {
				const uint32_t key = CellKey(cx + i, cy + j, cells, seed);
				const float fx = static_cast<float>(cx + i) + 0.1f + 0.8f * Hash(key);
				const float fy = static_cast<float>(cy + j) + 0.1f + 0.8f * Hash(key ^ 0x9e3779b9u);
				const float d = std::sqrt((fx - px) * (fx - px) + (fy - py) * (fy - py));
				if (d < f1) {
					f2 = f1;
					f1 = d;
				} else if (d < f2) {
					f2 = d;
				}
			}
		}
		return f2 - f1;
	}

	/// Tileable smooth value noise, `cells` per tile, in [0, 1].
	float TileNoise(float u, float v, int cells, uint32_t seed)
	{
		const float px = u * cells, py = v * cells;
		const int cx = static_cast<int>(std::floor(px)), cy = static_cast<int>(std::floor(py));
		const float fx = px - cx, fy = py - cy;
		const float sx = fx * fx * (3.0f - 2.0f * fx), sy = fy * fy * (3.0f - 2.0f * fy);
		auto at = [&](int x, int y) { return Hash(CellKey(x, y, cells, seed)); };
		const float a = at(cx, cy) + (at(cx + 1, cy) - at(cx, cy)) * sx;
		const float b = at(cx, cy + 1) + (at(cx + 1, cy + 1) - at(cx, cy + 1)) * sx;
		return a + (b - a) * sy;
	}
}

namespace PBRWaterFoamLace
{
	winrt::com_ptr<ID3D11ShaderResourceView> CreateLace()
	{
		constexpr uint32_t N = Size;
		std::vector<float> value(static_cast<size_t>(N) * N);
		for (uint32_t y = 0; y < N; ++y) {
			for (uint32_t x = 0; x < N; ++x) {
				const float u0 = (static_cast<float>(x) + 0.5f) / N, v0 = (static_cast<float>(y) + 0.5f) / N;
				// Warped by a tileable noise, so the rafts stretch and bunch as the water shears them, not a cell grid.
				const float wx = TileNoise(u0, v0, 6, 0x1111u) - 0.5f + 0.5f * (TileNoise(u0, v0, 13, 0x2222u) - 0.5f);
				const float wy = TileNoise(u0, v0, 6, 0x3333u) - 0.5f + 0.5f * (TileNoise(u0, v0, 13, 0x4444u) - 0.5f);
				float u = u0 + 0.06f * wx, v = v0 + 0.06f * wy;
				u -= std::floor(u);
				v -= std::floor(v);
				// The rafts' walls at two sizes (bubble rafts some 40 cm and 15 cm across on a 6 m tile), the coarse
				// cells' walls the thicker; a coarse noise opens wide holes in some places and packs the foam in others.
				const float coarse = CellEdge(u, v, 14, 0x1234567u);
				const float fine = CellEdge(u, v, 37, 0x7654321u);
				const float open = std::clamp(0.6f * TileNoise(u, v, 4, 0x2468aceu) + 0.4f * TileNoise(u, v, 9, 0x1357u), 0.0f, 1.0f);
				value[static_cast<size_t>(y) * N + x] = (0.65f * coarse + 0.35f * fine) * (0.2f + 1.6f * open * open);
			}
		}
		// Ranked: the share of texels below a value is the coverage at which it whitens.
		std::vector<uint32_t> order(value.size());
		std::iota(order.begin(), order.end(), 0u);
		std::sort(order.begin(), order.end(), [&](uint32_t a, uint32_t b) { return value[a] < value[b]; });
		std::vector<float> level(value.size());
		for (size_t r = 0; r < order.size(); ++r)
			level[order[r]] = static_cast<float>(r) / static_cast<float>(order.size() - 1);

		// The mip chain, box-filtered: further out the map tends to its mean and the shader cuts the coverage by it softly.
		uint32_t mips = 1;
		while ((N >> mips) > 0)
			++mips;
		std::vector<std::vector<uint8_t>> texels(mips);
		std::vector<D3D11_SUBRESOURCE_DATA> init(mips);
		std::vector<float> current = level;
		for (uint32_t m = 0; m < mips; ++m) {
			const uint32_t size = N >> m;
			if (m > 0) {
				const uint32_t parent = size * 2;
				std::vector<float> next(static_cast<size_t>(size) * size);
				for (uint32_t y = 0; y < size; ++y)
					for (uint32_t x = 0; x < size; ++x) {
						const size_t i = static_cast<size_t>(2 * y) * parent + 2 * x;
						next[static_cast<size_t>(y) * size + x] = 0.25f * (current[i] + current[i + 1] + current[i + parent] + current[i + parent + 1]);
					}
				current = std::move(next);
			}
			texels[m].resize(current.size());
			for (size_t i = 0; i < current.size(); ++i)
				texels[m][i] = static_cast<uint8_t>(std::clamp(current[i], 0.0f, 1.0f) * 255.0f + 0.5f);
			init[m] = { texels[m].data(), size, 0 };
		}

		D3D11_TEXTURE2D_DESC desc{};
		desc.Width = N;
		desc.Height = N;
		desc.MipLevels = mips;
		desc.ArraySize = 1;
		desc.Format = DXGI_FORMAT_R8_UNORM;
		desc.SampleDesc.Count = 1;
		desc.Usage = D3D11_USAGE_IMMUTABLE;
		desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
		winrt::com_ptr<ID3D11Texture2D> texture;
		winrt::com_ptr<ID3D11ShaderResourceView> srv;
		if (FAILED(globals::d3d::device->CreateTexture2D(&desc, init.data(), texture.put())) ||
			FAILED(globals::d3d::device->CreateShaderResourceView(texture.get(), nullptr, srv.put()))) {
			logger::warn("[PBR Water] The foam lace could not be created; the shore foam draws solid");
			return nullptr;
		}
		Util::SetResourceName(texture.get(), "PBRWater::FoamLace");
		Util::SetResourceName(srv.get(), "PBRWater::FoamLace SRV");
		return srv;
	}
}
