// PBR Water's shore field: the coastline map the shore waves run on (BuildShoreField), and its queries.

#include "WaveModel.h"
#include "WaveModelMath.h"

#include <DirectXPackedVector.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <condition_variable>
#include <deque>
#include <map>
#include <mutex>
#include <set>
#include <thread>

namespace PBRWaterModel
{
	using namespace Math;

	// ========================================================================
	// Shore field
	// ========================================================================

	float Wavenumber(float omega, float depth)
	{
		const float k0 = omega * omega / G;
		const float t = std::tanh(std::min(k0 * std::max(depth, 1e-3f), 20.0f));
		return k0 / std::sqrt(std::max(t, 1e-6f));
	}

	float PhaseSpeed(float omega, float depth)
	{
		omega = std::max(omega, 1e-3f);
		return omega / Wavenumber(omega, depth);
	}

	float ShoalingCoefficient(float omega, float depth)
	{
		omega = std::max(omega, 1e-3f);
		depth = std::max(depth, 1e-3f);
		const float k = Wavenumber(omega, depth);
		const float kh = std::min(k * depth, 20.0f);
		const float n = 0.5f * (1.0f + 2.0f * kh / std::sinh(2.0f * kh));
		const float cg = n * omega / k;
		const float cg0 = 0.5f * G / omega;
		return std::sqrt(cg0 / cg);
	}

	namespace
	{
		constexpr float Far = 1.0e30f;

		/// Separable [1 4 6 4 1] / 16 blur, clamped at the edges.
		void Blur(std::vector<float>& v, uint32_t w, uint32_t h, int passes)
		{
			std::vector<float> tmp(v.size());
			auto clampX = [&](int x) { return static_cast<uint32_t>(std::clamp(x, 0, static_cast<int>(w) - 1)); };
			auto clampY = [&](int y) { return static_cast<uint32_t>(std::clamp(y, 0, static_cast<int>(h) - 1)); };
			for (int p = 0; p < passes; ++p) {
				for (uint32_t y = 0; y < h; ++y) {
					const float* row = &v[static_cast<size_t>(y) * w];
					for (uint32_t x = 0; x < w; ++x) {
						const int xi = static_cast<int>(x);
						tmp[static_cast<size_t>(y) * w + x] = (row[clampX(xi - 2)] + 4.0f * row[clampX(xi - 1)] + 6.0f * row[x] + 4.0f * row[clampX(xi + 1)] + row[clampX(xi + 2)]) * (1.0f / 16.0f);
					}
				}
				for (uint32_t y = 0; y < h; ++y) {
					const int yi = static_cast<int>(y);
					for (uint32_t x = 0; x < w; ++x) {
						auto at = [&](int yy) { return tmp[static_cast<size_t>(clampY(yy)) * w + x]; };
						v[static_cast<size_t>(y) * w + x] = (at(yi - 2) + 4.0f * at(yi - 1) + 6.0f * at(yi) + 4.0f * at(yi + 1) + at(yi + 2)) * (1.0f / 16.0f);
					}
				}
			}
		}

		/// The largest of `v` within `radius` texels along x and along y (a separable square max filter), clamped at the edges.
		void MaxFilter(std::vector<float>& v, uint32_t w, uint32_t h, int radius)
		{
			std::vector<float> tmp(v.size());
			for (uint32_t y = 0; y < h; ++y) {
				for (uint32_t x = 0; x < w; ++x) {
					float m = v[static_cast<size_t>(y) * w + x];
					for (int d = -radius; d <= radius; ++d)
						m = std::max(m, v[static_cast<size_t>(y) * w + std::clamp(static_cast<int>(x) + d, 0, static_cast<int>(w) - 1)]);
					tmp[static_cast<size_t>(y) * w + x] = m;
				}
			}
			for (uint32_t y = 0; y < h; ++y) {
				for (uint32_t x = 0; x < w; ++x) {
					float m = tmp[static_cast<size_t>(y) * w + x];
					for (int d = -radius; d <= radius; ++d)
						m = std::max(m, tmp[static_cast<size_t>(std::clamp(static_cast<int>(y) + d, 0, static_cast<int>(h) - 1)) * w + x]);
					v[static_cast<size_t>(y) * w + x] = m;
				}
			}
		}

		/**
		 * `v` averaged over the `mask` texels within tens of texels, on a quarter-resolution copy (`passes` Blur passes
		 * there: a Gaussian of about sqrt(passes) quarter texels), read back bilinearly; texels outside the mask are left.
		 */
		void AverageWide(std::vector<float>& v, const std::vector<uint8_t>& mask, uint32_t w, uint32_t h, int passes, bool unit = true)
		{
			constexpr uint32_t Down = 4;
			const uint32_t lw = (w + Down - 1) / Down;
			const uint32_t lh = (h + Down - 1) / Down;
			std::vector<float> sum(static_cast<size_t>(lw) * lh, 0.0f), weight(static_cast<size_t>(lw) * lh, 0.0f);
			for (uint32_t y = 0; y < h; ++y) {
				for (uint32_t x = 0; x < w; ++x) {
					const size_t i = static_cast<size_t>(y) * w + x;
					if (!mask[i])
						continue;
					const size_t j = static_cast<size_t>(y / Down) * lw + x / Down;
					sum[j] += v[i];
					weight[j] += 1.0f;
				}
			}
			Blur(sum, lw, lh, passes);
			Blur(weight, lw, lh, passes);
			auto at = [&](const std::vector<float>& t, uint32_t xx, uint32_t yy) { return t[static_cast<size_t>(yy) * lw + xx]; };
			for (uint32_t y = 0; y < h; ++y) {
				for (uint32_t x = 0; x < w; ++x) {
					const size_t i = static_cast<size_t>(y) * w + x;
					if (!mask[i])
						continue;
					// Bilinear between the quarter-resolution texel centres.
					const float fx = std::clamp((static_cast<float>(x) + 0.5f) / Down - 0.5f, 0.0f, static_cast<float>(lw - 1));
					const float fy = std::clamp((static_cast<float>(y) + 0.5f) / Down - 0.5f, 0.0f, static_cast<float>(lh - 1));
					const uint32_t x0 = std::min(static_cast<uint32_t>(fx), lw > 1 ? lw - 2 : 0u);
					const uint32_t y0 = std::min(static_cast<uint32_t>(fy), lh > 1 ? lh - 2 : 0u);
					const float tx = fx - static_cast<float>(x0);
					const float ty = fy - static_cast<float>(y0);
					auto bilinear = [&](const std::vector<float>& t) {
						const float p = at(t, x0, y0) + (at(t, x0 + 1, y0) - at(t, x0, y0)) * tx;
						const float q = at(t, x0, y0 + 1) + (at(t, x0 + 1, y0 + 1) - at(t, x0, y0 + 1)) * tx;
						return p + (q - p) * ty;
					};
					const float average = bilinear(sum) / std::max(bilinear(weight), 1e-4f);
					v[i] = unit ? std::clamp(average, 0.0f, 1.0f) : average;
				}
			}
		}

		/**
		 * Fast sweeping (Zhao 2005) for |grad T| = cost (per texel) on the `active` texels, with the Godunov
		 * upwind update. Texels outside `active` never pass values on.
		 */
		void FastSweep(std::vector<float>& T, const std::vector<float>& cost, const std::vector<uint8_t>& active, uint32_t w, uint32_t h, int iterations, const std::atomic_bool* cancel)
		{
			const int W = static_cast<int>(w);
			const int H = static_cast<int>(h);
			auto at = [&](int x, int y) {
				if (x < 0 || y < 0 || x >= W || y >= H)
					return Far;
				const size_t i = static_cast<size_t>(y) * w + static_cast<size_t>(x);
				return active[i] ? T[i] : Far;
			};
			for (int it = 0; it < iterations; ++it) {
				for (int sweep = 0; sweep < 4; ++sweep) {
					if (cancel && cancel->load(std::memory_order_relaxed))
						return;
					const int dx = (sweep & 1) ? -1 : 1;
					const int dy = (sweep & 2) ? -1 : 1;
					for (int y = dy > 0 ? 0 : H - 1; y >= 0 && y < H; y += dy) {
						for (int x = dx > 0 ? 0 : W - 1; x >= 0 && x < W; x += dx) {
							const size_t i = static_cast<size_t>(y) * w + static_cast<size_t>(x);
							if (!active[i])
								continue;
							const float a = std::min(at(x - 1, y), at(x + 1, y));
							const float b = std::min(at(x, y - 1), at(x, y + 1));
							if (a >= Far && b >= Far)
								continue;
							const float f = cost[i];
							float t;
							if (std::abs(a - b) >= f)
								t = std::min(a, b) + f;
							else
								t = 0.5f * (a + b + std::sqrt(2.0f * f * f - (a - b) * (a - b)));
							T[i] = std::min(T[i], t);
						}
					}
				}
			}
		}

		/// Bilinear interpolation over the corners already computed (`done`). False when none is.
		bool InterpolateDone(const std::vector<float>& v, const std::vector<uint8_t>& done, uint32_t w, uint32_t h, float fx, float fy, float& out)
		{
			const int x0 = static_cast<int>(std::floor(fx));
			const int y0 = static_cast<int>(std::floor(fy));
			const float tx = fx - static_cast<float>(x0);
			const float ty = fy - static_cast<float>(y0);
			float sum = 0.0f, weights = 0.0f;
			for (int c = 0; c < 4; ++c) {
				const int x = x0 + (c & 1);
				const int y = y0 + (c >> 1);
				if (x < 0 || y < 0 || x >= static_cast<int>(w) || y >= static_cast<int>(h))
					continue;
				const size_t i = static_cast<size_t>(y) * w + static_cast<size_t>(x);
				if (!done[i])
					continue;
				const float weight = ((c & 1) ? tx : 1.0f - tx) * ((c >> 1) ? ty : 1.0f - ty);
				sum += v[i] * weight;
				weights += weight;
			}
			if (weights < 1e-4f)
				return false;
			out = sum / weights;
			return true;
		}

		/// Gradient of `v` at (x, y) per texel from the neighbours that are `active` and finite.
		bool Gradient(const std::vector<float>& v, const std::vector<uint8_t>& active, uint32_t w, uint32_t h, int x, int y, float& gx, float& gy)
		{
			auto get = [&](int xx, int yy, float& out) {
				if (xx < 0 || yy < 0 || xx >= static_cast<int>(w) || yy >= static_cast<int>(h))
					return false;
				const size_t i = static_cast<size_t>(yy) * w + static_cast<size_t>(xx);
				if (!active[i] || !(v[i] < Far))
					return false;
				out = v[i];
				return true;
			};
			float c = 0.0f, l = 0.0f, r = 0.0f, d = 0.0f, u = 0.0f;
			if (!get(x, y, c))
				return false;
			const bool hasL = get(x - 1, y, l), hasR = get(x + 1, y, r), hasD = get(x, y - 1, d), hasU = get(x, y + 1, u);
			gx = hasL && hasR ? 0.5f * (r - l) : (hasR ? r - c : (hasL ? c - l : 0.0f));
			gy = hasD && hasU ? 0.5f * (u - d) : (hasU ? u - c : (hasD ? c - d : 0.0f));
			return hasL || hasR || hasD || hasU;
		}
	}

	ShoreField::Sample ShoreField::At(float x, float y) const
	{
		Sample out;
		if (!Valid())
			return out;
		const float fx = (x - minX) / step;
		const float fy = (y - minY) / step;
		const float maxX = static_cast<float>(width - 1);
		const float maxY = static_cast<float>(height - 1);
		if (fx < 0.0f || fy < 0.0f || fx > maxX || fy > maxY)
			return out;
		const uint32_t x0 = std::min(static_cast<uint32_t>(fx), width - 2);
		const uint32_t y0 = std::min(static_cast<uint32_t>(fy), height - 2);
		const float tx = fx - static_cast<float>(x0);
		const float ty = fy - static_cast<float>(y0);
		auto lerp2 = [&](const std::vector<float>& v) {
			const size_t i = static_cast<size_t>(y0) * width + x0;
			const float a = v[i] + (v[i + 1] - v[i]) * tx;
			const float b = v[i + width] + (v[i + width + 1] - v[i + width]) * tx;
			return a + (b - a) * ty;
		};
		out.travelTime = lerp2(travelTime);
		out.phaseLag = omega * out.travelTime;
		out.distance = lerp2(distance);
		out.age = lerp2(age);
		out.slownessX = lerp2(slownessX);
		out.slownessY = lerp2(slownessY);
		out.slope = lerp2(slope);
		out.exposure = lerp2(exposure);
		out.room = lerp2(room);
		out.shelter = shelter.size() == travelTime.size() ? lerp2(shelter) : 1.0f;
		out.turn = turn.size() == travelTime.size() ? lerp2(turn) : 0.0f;
		// Fade out over the outer tenth of the field, so its moving edge never pops, as PBRWater::SampleShore.
		const float edge = std::min(std::min(fx, maxX - fx) / maxX, std::min(fy, maxY - fy) / maxY);
		out.weight = Smoothstep(0.0f, 0.1f, edge);
		return out;
	}

	float ShoreField::CrestDepthAt(float x, float y, float fallback) const
	{
		const float fx = (x - minX) / step;
		const float fy = (y - minY) / step;
		if (!Valid() || crestDepth.size() != level.size() || fx < 0.0f || fy < 0.0f || fx > static_cast<float>(width - 1) || fy > static_cast<float>(height - 1))
			return fallback;
		const uint32_t x0 = std::min(static_cast<uint32_t>(fx), width - 2);
		const uint32_t y0 = std::min(static_cast<uint32_t>(fy), height - 2);
		const float tx = fx - static_cast<float>(x0);
		const float ty = fy - static_cast<float>(y0);
		const size_t i = static_cast<size_t>(y0) * width + x0;
		const float a = crestDepth[i] + (crestDepth[i + 1] - crestDepth[i]) * tx;
		const float b = crestDepth[i + width] + (crestDepth[i + width + 1] - crestDepth[i + width]) * tx;
		return a + (b - a) * ty;
	}

	namespace
	{
		/**
		 * First-order fast sweeping leaves faint kinks where the upwind direction switches between neighbours; one
		 * [1 4 6 4 1] pass over the texels whose whole kernel is `reached` smooths them without moving the isolines (the
		 * filter is symmetric, so it leaves a locally linear field unchanged and only rounds corners of about a texel).
		 * Texels near the edge of the reached area keep their own value.
		 */
		std::vector<float> SmoothReached(const std::vector<float>& v, const std::vector<uint8_t>& reached, uint32_t w, uint32_t h)
		{
			const int W = static_cast<int>(w);
			const int H = static_cast<int>(h);
			auto ok = [&](int x, int y) { return x >= 0 && y >= 0 && x < W && y < H && reached[static_cast<size_t>(y) * w + static_cast<size_t>(x)]; };
			constexpr float Kernel[5] = { 1.0f / 16.0f, 4.0f / 16.0f, 6.0f / 16.0f, 4.0f / 16.0f, 1.0f / 16.0f };
			std::vector<float> rows(v.size(), 0.0f), out(v);
			std::vector<uint8_t> full(v.size(), 0);
			for (int y = 0; y < H; ++y) {
				for (int x = 0; x < W; ++x) {
					bool all = true;
					float sum = 0.0f;
					for (int t = -2; t <= 2 && all; ++t) {
						all = ok(x + t, y);
						if (all)
							sum += Kernel[t + 2] * v[static_cast<size_t>(y) * w + static_cast<size_t>(x + t)];
					}
					const size_t i = static_cast<size_t>(y) * w + static_cast<size_t>(x);
					rows[i] = sum;
					full[i] = all;
				}
			}
			for (int y = 0; y < H; ++y) {
				for (int x = 0; x < W; ++x) {
					if (!ok(x, y))
						continue;
					bool all = true;
					float sum = 0.0f;
					for (int t = -2; t <= 2 && all; ++t) {
						all = y + t >= 0 && y + t < H && full[static_cast<size_t>(y + t) * w + static_cast<size_t>(x)];
						if (all)
							sum += Kernel[t + 2] * rows[static_cast<size_t>(y + t) * w + static_cast<size_t>(x)];
					}
					if (all)
						out[static_cast<size_t>(y) * w + static_cast<size_t>(x)] = sum;
				}
			}
			return out;
		}

		/// Unit direction of the gradient of `v` (lightly smoothed, 3 x 3) on the `active` texels; `sign` -1 points it downhill.
		void GradientDirections(const std::vector<float>& v, const std::vector<uint8_t>& active, uint32_t w, uint32_t h, float sign, std::vector<float>& outX, std::vector<float>& outY)
		{
			const size_t n = v.size();
			std::vector<float> gx(n, 0.0f), gy(n, 0.0f);
			for (uint32_t y = 0; y < h; ++y) {
				for (uint32_t x = 0; x < w; ++x) {
					const size_t i = static_cast<size_t>(y) * w + x;
					float dx = 0.0f, dy = 0.0f;
					if (!active[i] || !Gradient(v, active, w, h, static_cast<int>(x), static_cast<int>(y), dx, dy))
						continue;
					const float len = std::sqrt(dx * dx + dy * dy);
					if (len > 1e-12f) {
						gx[i] = sign * dx / len;
						gy[i] = sign * dy / len;
					}
				}
			}
			outX.assign(n, 0.0f);
			outY.assign(n, 0.0f);
			for (uint32_t y = 0; y < h; ++y) {
				for (uint32_t x = 0; x < w; ++x) {
					float sx = 0.0f, sy = 0.0f;
					for (int k = -1; k <= 1; ++k) {
						for (int l = -1; l <= 1; ++l) {
							const int xx = std::clamp(static_cast<int>(x) + l, 0, static_cast<int>(w) - 1);
							const int yy = std::clamp(static_cast<int>(y) + k, 0, static_cast<int>(h) - 1);
							const size_t j = static_cast<size_t>(yy) * w + static_cast<size_t>(xx);
							sx += gx[j];
							sy += gy[j];
						}
					}
					const float len = std::sqrt(sx * sx + sy * sy);
					const size_t i = static_cast<size_t>(y) * w + x;
					if (len > 1e-3f) {
						outX[i] = sx / len;
						outY[i] = sy / len;
					}
				}
			}
		}
	}

	std::shared_ptr<ShoreField> BuildShoreField(const ShoreInputs& in, const std::atomic_bool* cancel)
	{
		const uint32_t w = in.width;
		const uint32_t h = in.height;
		const size_t n = static_cast<size_t>(w) * h;
		if (w < 8 || h < 8 || in.bed.size() != n || in.level.size() != n)
			return nullptr;
		auto cancelled = [&] { return cancel && cancel->load(std::memory_order_relaxed); };

		const float metresPerUnit = static_cast<float>(MetresPerUnit);
		const float stepMetres = in.step * metresPerUnit;
		// The swash lens: waves never slow down below the speed in 15 cm of water.
		constexpr float MinDepth = 0.15f;

		// Bed, lightly smoothed: the terrain's vertices are 1.8 m apart, which would make depths and slopes step.
		std::vector<float> bed(n);
		for (size_t i = 0; i < n; ++i) {
			const float level = in.level[i];
			bed[i] = std::isfinite(in.bed[i]) ? in.bed[i] : (std::isfinite(level) ? level - 1.0e4f : 0.0f);
		}
		// What is water is decided on the unsmoothed bed, so a narrow stream between steep banks stays water. The
		// smoothed bed only sets the depths the waves feel.
		std::vector<uint8_t> water(n), land(n);
		for (size_t i = 0; i < n; ++i) {
			water[i] = std::isfinite(in.level[i]) && in.level[i] - bed[i] > 0.0f;
			land[i] = !water[i];
		}
		Blur(bed, w, h, 2);

		std::vector<float> depth(n);
		for (size_t i = 0; i < n; ++i) {
			const float smoothed = std::isfinite(in.level[i]) ? in.level[i] - bed[i] : -1.0e4f;
			depth[i] = water[i] ? std::max(smoothed, 1.0f) : std::min(smoothed, -1.0f);
		}

		// Distance to the waterline on either side (units), seeded with the zero crossing of the depth between
		// neighbours: the beach slope and, up the beach, the travel times are carried along it.
		std::vector<float> waterDistance(n, Far), landDistance(n, Far), unit(n, in.step);
		for (uint32_t y = 0; y < h; ++y) {
			for (uint32_t x = 0; x < w; ++x) {
				const size_t i = static_cast<size_t>(y) * w + x;
				if (!water[i])
					continue;
				const int nx[4] = { -1, 1, 0, 0 };
				const int ny[4] = { 0, 0, -1, 1 };
				for (int k = 0; k < 4; ++k) {
					const int xx = static_cast<int>(x) + nx[k];
					const int yy = static_cast<int>(y) + ny[k];
					if (xx < 0 || yy < 0 || xx >= static_cast<int>(w) || yy >= static_cast<int>(h))
						continue;
					const size_t j = static_cast<size_t>(yy) * w + static_cast<size_t>(xx);
					if (!land[j])
						continue;
					const float frac = std::clamp(depth[i] / std::max(depth[i] - depth[j], 1e-3f), 0.0f, 1.0f);
					waterDistance[i] = std::min(waterDistance[i], frac * in.step);
					landDistance[j] = std::min(landDistance[j], (1.0f - frac) * in.step);
				}
			}
		}
		FastSweep(waterDistance, unit, water, w, h, 2, cancel);
		FastSweep(landDistance, unit, land, w, h, 2, cancel);
		if (cancelled())
			return nullptr;

		auto field = std::make_shared<ShoreField>();
		field->width = w;
		field->height = h;
		field->minX = in.minX;
		field->minY = in.minY;
		field->step = in.step;
		field->swellDirection = in.swellDirection;
		field->level = in.level;

		// Rays up the beach, away from the waterline: the swash there carries what the water it leaves holds.
		std::vector<float> inlandX, inlandY;
		GradientDirections(landDistance, land, w, h, 1.0f, inlandX, inlandY);
		if (cancelled())
			return nullptr;

		std::vector<uint32_t> seaward, inland;
		seaward.reserve(n);
		inland.reserve(n);
		for (uint32_t i = 0; i < n; ++i) {
			if (water[i] && waterDistance[i] < Far)
				seaward.push_back(i);
			if (land[i] && landDistance[i] < Far)
				inland.push_back(i);
		}
		std::sort(inland.begin(), inland.end(), [&](uint32_t a, uint32_t b) { return landDistance[a] < landDistance[b]; });

		// The waves come in from the open sea. They are born as the swell, a plane wave travelling along its direction,
		// in deep water (deeper than half their wavelength, where they do not feel the bed) that is open, at least
		// `trainCycles` deep-water wavelengths from any shore; from there the eikonal |grad T| = 1 / c(h) (fast
		// sweeping, Zhao 2005) carries their arrival time T in over the shoaling bed at the phase speed: the crests
		// slow, close up and turn towards the depth contours (refraction), wrap round islands and headlands into their
		// lee, and reach every shore the sea reaches, each at the angle the bed has turned them to. The crests are
		// the isolines of T, so they run unbroken from the open sea to the beach, and they break wherever the depth
		// they reach is too little for them (crestDepth; the shaders' breaking), not at a line drawn round the coast.
		const float omega = std::max(in.omega, 0.05f);
		field->omega = omega;
		const float deepSpeed = G / omega;
		const float deepLength = deepSpeed * static_cast<float>(TwoPi) / omega;
		std::vector<float> speed(n, deepSpeed), cost(n, Far);
		for (size_t i = 0; i < n; ++i) {
			if (!water[i])
				continue;
			speed[i] = PhaseSpeed(omega, std::max(depth[i] * metresPerUnit, MinDepth));
			cost[i] = stepMetres / speed[i];
		}
		std::vector<uint8_t> seed(n, 0);
		{
			const float spawnGap = std::max(in.trainCycles, 1.0f) * deepLength * static_cast<float>(UnitsPerMetre);
			std::vector<uint8_t> deep(n, 0);
			for (size_t i = 0; i < n; ++i)
				deep[i] = water[i] && depth[i] * metresPerUnit >= 0.5f * deepLength && waterDistance[i] >= spawnGap;
			// Connected stretches of open deep water (4-neighbour flood fill): only the sea beyond the field's edge or a
			// basin wide enough to raise waves (eight wavelengths across) is the open sea. A lone pit in the bed (a
			// dredged channel, a gap in the terrain) is not where waves come from.
			const size_t openArea = static_cast<size_t>(std::pow(8.0f * deepLength * static_cast<float>(UnitsPerMetre) / in.step, 2.0f));
			std::vector<uint32_t> label(n, 0), stack;
			std::vector<uint32_t> members;
			uint32_t next = 0;
			for (uint32_t start = 0; start < n; ++start) {
				if (!deep[start] || label[start])
					continue;
				++next;
				members.clear();
				stack.assign(1, start);
				label[start] = next;
				bool border = false;
				while (!stack.empty()) {
					const uint32_t i = stack.back();
					stack.pop_back();
					members.push_back(i);
					const uint32_t x = i % w, y = i / w;
					border = border || x == 0 || y == 0 || x + 1 == w || y + 1 == h;
					const uint32_t around[4] = { x > 0 ? i - 1 : i, x + 1 < w ? i + 1 : i, y > 0 ? i - w : i, y + 1 < h ? i + w : i };
					for (const uint32_t j : around) {
						if (deep[j] && !label[j]) {
							label[j] = next;
							stack.push_back(j);
						}
					}
				}
				if (border || members.size() >= openArea) {
					for (const uint32_t i : members)
						seed[i] = 1;
				}
			}
			if (cancelled())
				return nullptr;
			// Water no open sea reaches (a lake, a pond, a sea inlet whose open water lies beyond the field) raises its
			// own waves where it is deepest: in each connected body of water without a seed, the quarter nearest its
			// greatest depth.
			std::fill(label.begin(), label.end(), 0u);
			next = 0;
			for (uint32_t start = 0; start < n; ++start) {
				if (!water[start] || label[start])
					continue;
				++next;
				members.clear();
				stack.assign(1, start);
				label[start] = next;
				bool seeded = false;
				float deepest = 0.0f;
				while (!stack.empty()) {
					const uint32_t i = stack.back();
					stack.pop_back();
					members.push_back(i);
					seeded = seeded || seed[i];
					deepest = std::max(deepest, depth[i]);
					const uint32_t x = i % w, y = i / w;
					const uint32_t around[4] = { x > 0 ? i - 1 : i, x + 1 < w ? i + 1 : i, y > 0 ? i - w : i, y + 1 < h ? i + w : i };
					for (const uint32_t j : around) {
						if (water[j] && !label[j]) {
							label[j] = next;
							stack.push_back(j);
						}
					}
				}
				if (!seeded) {
					for (const uint32_t i : members)
						seed[i] = depth[i] >= 0.75f * deepest;
				}
			}
		}
		if (cancelled())
			return nullptr;

		// The swell's plane wave on the seeds, in world coordinates so a field rebuilt round a moved player has the same
		// crests in the same places, less whole periods at the field's centre: the same crests, with times small enough
		// that a float keeps the phase to a fraction of a milliradian (ShoreCycles) across the whole worldspace.
		const double swellX = std::cos(static_cast<double>(in.swellDirection)), swellY = std::sin(static_cast<double>(in.swellDirection));
		const double period = TwoPi / omega;
		auto plane = [&](double ux, double uy) { return (swellX * ux + swellY * uy) * MetresPerUnit / deepSpeed; };
		const double anchor = period * std::round(plane(in.minX + 0.5 * in.step * (w - 1), in.minY + 0.5 * in.step * (h - 1)) / period);
		std::vector<float> arrival(n, Far);
		for (size_t i = 0; i < n; ++i) {
			if (seed[i])
				arrival[i] = static_cast<float>(plane(in.minX + static_cast<double>(i % w) * in.step, in.minY + static_cast<double>(i / w) * in.step) - anchor);
		}
		FastSweep(arrival, cost, water, w, h, 3, cancel);
		if (cancelled())
			return nullptr;
		std::vector<uint8_t> reached(n, 0);
		for (size_t i = 0; i < n; ++i)
			reached[i] = water[i] && arrival[i] < Far;

		// Where fronts that came round the two sides of an island meet in its lee, or off a headland, the arrival time has
		// a crease and the crests a kink; sixteen passes (~7 m) round it into a bend and leave straight crests alone.
		for (int pass = 0; pass < 16; ++pass)
			arrival = SmoothReached(arrival, reached, w, h);

		// The direction the waves travel in (up the arrival time) and, in the water, the rays the bed and the shelter are
		// read along.
		std::vector<float> rayX, rayY;
		GradientDirections(arrival, reached, w, h, 1.0f, rayX, rayY);
		for (size_t i = 0; i < n; ++i) {
			if (land[i]) {
				rayX[i] = inlandX[i];
				rayY[i] = inlandY[i];
			}
		}

		// The crests travel down the stored time, so it is the arrival time negated; its gradient is the slowness
		// (seaward, 1 / c long). Where fronts meet head-on the smoothed gradient shortens, and its length against 1 / c
		// says how coherent the fronts are there.
		std::vector<float> fronts(n, 0.0f);
		field->travelTime.assign(n, 0.0f);
		field->slownessX.assign(n, 0.0f);
		field->slownessY.assign(n, 0.0f);
		for (size_t i = 0; i < n; ++i) {
			if (reached[i])
				field->travelTime[i] = -arrival[i];
		}
		for (size_t i = 0; i < n; ++i) {
			float gx = 0.0f, gy = 0.0f;
			if (!reached[i] || !Gradient(field->travelTime, reached, w, h, static_cast<int>(i % w), static_cast<int>(i / w), gx, gy))
				continue;
			field->slownessX[i] = gx / stepMetres;
			field->slownessY[i] = gy / stepMetres;
			fronts[i] = std::min(std::sqrt(gx * gx + gy * gy) / stepMetres * speed[i], 1.0f);
		}

		// How long the waves have travelled since they were born (s): the arrival time less the arrival at the seed its
		// ray left from, carried in along the rays in order of arrival. The train grows in over its first wave from there.
		{
			std::vector<uint32_t> order;
			order.reserve(n);
			for (uint32_t i = 0; i < n; ++i) {
				if (reached[i])
					order.push_back(i);
			}
			std::sort(order.begin(), order.end(), [&](uint32_t a, uint32_t b) { return arrival[a] < arrival[b]; });
			std::vector<float> born(n, 0.0f);
			std::vector<uint8_t> done(n, 0);
			for (const uint32_t i : order) {
				const int x = static_cast<int>(i % w), y = static_cast<int>(i / w);
				float value = arrival[i];
				if (!seed[i] && !InterpolateDone(born, done, w, h, static_cast<float>(x) - rayX[i], static_cast<float>(y) - rayY[i], value)) {
					// No ray behind it yet: the earliest neighbour's.
					float earliest = Far;
					for (int k = 0; k < 9; ++k) {
						const int xx = x + k % 3 - 1, yy = y + k / 3 - 1;
						if (xx < 0 || yy < 0 || xx >= static_cast<int>(w) || yy >= static_cast<int>(h))
							continue;
						const size_t j = static_cast<size_t>(yy) * w + static_cast<size_t>(xx);
						if (done[j] && arrival[j] < earliest) {
							earliest = arrival[j];
							value = born[j];
						}
					}
				}
				born[i] = value;
				done[i] = 1;
			}
			field->age.assign(n, 0.0f);
			for (const uint32_t i : order)
				field->age[i] = std::max(arrival[i] - born[i], 0.0f);
			for (int pass = 0; pass < 4; ++pass)
				field->age = SmoothReached(field->age, reached, w, h);
		}
		if (cancelled())
			return nullptr;

		// The depth a wave answers to as its crest passes (m). Two things make it differ from the depth under the
		// point: - A wave feels the bottom over a stretch of its crest: the depth is averaged along the crest (across
		// the ray), a LAND
		//    quad at least and a quarter wave at most either way.
		// - A wave that has broken over a shoal or bar crosses the deeper water behind it as a bore for a while. So the
		//    depth is near the least the wave has crossed on its way in, carried shorewards along the ray and relaxing
		//    back over a couple of wavelengths of deeper water, as the wave re-forms.
		field->crestDepth.assign(n, 0.0f);
		// Water the rays did not reach (far from any shore) answers to its own depth.
		for (size_t i = 0; i < n; ++i)
			field->crestDepth[i] = std::max(depth[i], 0.0f) * metresPerUnit;
		{
			auto bilinear = [&](const std::vector<float>& v, float fx, float fy) {
				fx = std::clamp(fx, 0.0f, static_cast<float>(w - 1));
				fy = std::clamp(fy, 0.0f, static_cast<float>(h - 1));
				const uint32_t x0 = std::min(static_cast<uint32_t>(fx), w - 2);
				const uint32_t y0 = std::min(static_cast<uint32_t>(fy), h - 2);
				const float tx = fx - static_cast<float>(x0);
				const float ty = fy - static_cast<float>(y0);
				const size_t i = static_cast<size_t>(y0) * w + x0;
				const float a = v[i] + (v[i + 1] - v[i]) * tx;
				const float b = v[i + w] + (v[i + w + 1] - v[i + w]) * tx;
				return a + (b - a) * ty;
			};
			// Over the water only: an islet or a headland within the reach is no depth a crest feels, and its negative
			// depth (down to -1e4 where the land has no water level) drew the average to nothing beside every rock, which
			// the least-depth carry below then took shorewards through a whole maze of islets.
			std::vector<float> wetDepth(n, 0.0f), wetMask(n, 0.0f);
			for (size_t i = 0; i < n; ++i) {
				if (water[i]) {
					wetDepth[i] = depth[i];
					wetMask[i] = 1.0f;
				}
			}
			constexpr float offsets[5] = { -1.0f, -0.5f, 0.0f, 0.5f, 1.0f };
			constexpr float weights[5] = { 1.0f, 2.0f, 3.0f, 2.0f, 1.0f };
			std::vector<float> alongCrest(n, 0.0f);
			for (const uint32_t i : seaward) {
				const float x = static_cast<float>(i % w);
				const float y = static_cast<float>(i / w);
				const float wavelength = speed[i] * static_cast<float>(TwoPi) / omega * static_cast<float>(UnitsPerMetre);
				const float half = std::max(128.0f, 0.25f * wavelength) / in.step;
				float sum = 0.0f, total = 0.0f;
				for (int k = 0; k < 5; ++k) {
					const float fx = x - rayY[i] * offsets[k] * half, fy = y + rayX[i] * offsets[k] * half;
					sum += weights[k] * bilinear(wetDepth, fx, fy);
					total += weights[k] * bilinear(wetMask, fx, fy);
				}
				alongCrest[i] = (total > 1e-4f ? sum / total : std::max(depth[i], 0.0f)) * metresPerUnit;
			}
			// In order of arrival: each texel after the ones its waves came from. Over deeper water the least depth crossed
			// relaxes back towards the depth here within a couple of wavelengths: a bore that broke on a rock or a small
			// shoal decays and the wave re-forms behind it (wave reformation on barred beaches), where carried all the
			// way in it drew as a long straight streak of broken water behind every rock.
			std::vector<uint32_t> inward(seaward);
			std::sort(inward.begin(), inward.end(), [&](uint32_t a, uint32_t b) { return arrival[a] < arrival[b]; });
			std::vector<uint8_t> done(n, 0);
			for (const uint32_t i : inward) {
				float crossed = 0.0f;
				float value = alongCrest[i];
				if (InterpolateDone(field->crestDepth, done, w, h, static_cast<float>(i % w) - rayX[i], static_cast<float>(i / w) - rayY[i], crossed)) {
					const float wavelength = speed[i] * static_cast<float>(TwoPi) / omega * static_cast<float>(UnitsPerMetre);
					const float recover = std::min(in.step / std::max(2.0f * wavelength, in.step), 1.0f);
					value = std::min(value, crossed + std::max(value - crossed, 0.0f) * recover);
				}
				field->crestDepth[i] = value;
				done[i] = 1;
			}
			// Neighbouring rays that crossed different shoals carry different minima, all the way in: the stage would jump
			// along the crest where they meet, and the breaker end in a straight cut that runs in along the rays. A
			// breaking section peels along its crest over a wavelength or more, so the minimum is averaged along the crest
			// (across the ray, never along it, so the bars the waves cross keep their place) over a wavelength and a half
			// each way, twice over, and over the water only (land would pull it shallow at every headland).
			std::vector<float> wet(n, 0.0f);
			for (const uint32_t i : seaward)
				wet[i] = 1.0f;
			constexpr int Taps = 9;
			for (int pass = 0; pass < 2; ++pass) {
				std::vector<float> weighted(n, 0.0f);
				for (const uint32_t i : seaward)
					weighted[i] = field->crestDepth[i];
				for (const uint32_t i : seaward) {
					const float x = static_cast<float>(i % w);
					const float y = static_cast<float>(i / w);
					const float wavelength = speed[i] * static_cast<float>(TwoPi) / omega * static_cast<float>(UnitsPerMetre);
					const float half = std::max(1024.0f, 1.5f * wavelength) / in.step;
					float sum = 0.0f, total = 0.0f;
					for (int k = 0; k < Taps; ++k) {
						const float o = 2.0f * k / (Taps - 1) - 1.0f;  // -1..1 along the crest
						const float g = std::exp(-2.0f * o * o);       // Gaussian, sigma half the reach
						const float fx = x - rayY[i] * o * half, fy = y + rayX[i] * o * half;
						sum += g * bilinear(weighted, fx, fy);
						total += g * bilinear(wet, fx, fy);
					}
					field->crestDepth[i] = total > 1e-4f ? std::max(sum / total, 0.0f) : field->crestDepth[i];
				}
			}
			// Where two families of rays meet (off an islet, at a corner of the coast) the minima they carried differ, and
			// the along-crest average reaches across the meeting line only as far as the crest runs along it: the
			// breaking switched on and off across a straight line with corners. Smoothed every way over ~6 m.
			for (int pass = 0; pass < 12; ++pass)
				field->crestDepth = SmoothReached(field->crestDepth, reached, w, h);
		}
		if (cancelled())
			return nullptr;

		// Signed distance to the waterline (Fluid Flux's coastline distance): it finds the nearest point of the coast, where
		// the shaders read the variation along it and the swash its timing.
		field->distance.assign(n, 0.0f);
		for (size_t i = 0; i < n; ++i) {
			if (water[i])
				field->distance[i] = std::min(waterDistance[i], 1.0e7f);
			else
				field->distance[i] = -std::min(landDistance[i], 1.0e7f);
		}
		if (cancelled())
			return nullptr;

		// Exposure to the swell: open water upwind along its direction. Shores facing away from it, and water behind
		// islands, reefs and headlands, see little of it (diffraction fills in over a few wavelengths, hence the soft ramp
		// from 300 m to 3 km of open water). Measured on the map's own distances, not the fetch's compressed ones (Fetch
		// Scale): counted 15 times over, a 100 m gap between two islands let 70 % of the swell into the cove behind them.
		field->exposure.assign(n, 0.0f);
		for (uint32_t y = 0; y < h; ++y) {
			for (uint32_t x = 0; x < w; ++x) {
				const size_t i = static_cast<size_t>(y) * w + x;
				if (!reached[i])
					continue;
				// The swell lives on the sea: a lake or a river above it (however long its open water) never sees it.
				if (std::isfinite(in.seaLevel) && std::abs(in.level[i] - in.seaLevel) > 256.0f)
					continue;
				const float wx = in.minX + static_cast<float>(x) * in.step;
				const float wy = in.minY + static_cast<float>(y) * in.step;
				const float fetchMetres = in.fetch && in.fetch->Valid() ? in.fetch->SampleMetres(wx, wy, in.swellDirection) : 5.0e5f;
				field->exposure[i] = Smoothstep(2.5f, 3.5f, std::log10(std::max(fetchMetres, 1.0f)));
			}
		}
		// Diffraction fills the shadow behind a headland over tens of metres (sqrt(lambda r)), where the ray-marched
		// fetch has razor edges along the swell direction: averaged over the water within ~50 m, a lee shore close to
		// open water still sees some of the swell; water it can never reach (a lake, a stream) sees none.
		AverageWide(field->exposure, reached, w, h, 48);

		// Shelter: the shore waves are as big as the open water behind them along the way they arrive. Looking back from
		// each point against its waves' travel, the distance to the first land, over a narrow cone (three sight lines,
		// 15 degrees apart, the middle one counting double): a wave reaching the side wall of a cove has come across the
		// cove from the opposite wall, metres away; one reaching the cove's head came through its mouth from the open sea,
		// as did one breaking on a headland's tip; the landward face of an islet looks back at the mainland. Wave growth
		// over a fetch goes as its square root (fetch-limited seas) and the swell bends into a shadow only as diffracted
		// energy, a fraction of the incident height (Silvester and Lim's diffraction coefficient), so the height goes as
		// sqrt(open distance / ShelterOpen), never below ShelterFloor.
		{
			constexpr float ShelterOpen = 400.0f * static_cast<float>(UnitsPerMetre);
			constexpr float ShelterFloor = 0.12f;
			const float turn = 15.0f * std::numbers::pi_v<float> / 180.0f;
			const float ct = std::cos(turn), st = std::sin(turn);
			const int maxSteps = static_cast<int>(std::ceil(ShelterOpen / in.step));
			field->shelter.assign(n, 1.0f);
			auto openAlong = [&](uint32_t i, float dx, float dy) {
				float x = static_cast<float>(i % w) + 0.5f, y = static_cast<float>(i / w) + 0.5f;
				for (int s = 1; s <= maxSteps; ++s) {
					x += dx;
					y += dy;
					if (x < 0.0f || y < 0.0f || x >= static_cast<float>(w) || y >= static_cast<float>(h))
						return ShelterOpen;  // out of the field: the open sea it was traced from
					if (land[static_cast<size_t>(y) * w + static_cast<size_t>(x)])
						return static_cast<float>(s) * in.step;
				}
				return ShelterOpen;
			};
			for (uint32_t i = 0; i < n; ++i) {
				if (!reached[i] || !water[i])
					continue;
				// Back against the travel (the ray points shorewards).
				const float bx = -rayX[i], by = -rayY[i];
				const float length = std::sqrt(bx * bx + by * by);
				if (length < 1e-4f)
					continue;
				const float ux = bx / length, uy = by / length;
				const float open = (2.0f * openAlong(i, ux, uy) + openAlong(i, ux * ct - uy * st, ux * st + uy * ct) + openAlong(i, ux * ct + uy * st, -ux * st + uy * ct)) / 4.0f;
				field->shelter[i] = std::max(std::sqrt(std::min(open / ShelterOpen, 1.0f)), ShelterFloor);
			}
			if (cancelled())
				return nullptr;
			// Over ~20 m: the sight lines step from one land texel to the next.
			AverageWide(field->shelter, reached, w, h, 6);
		}

		// Room for the wave train: the fronts run from mid-water to each shore, so the water must be a fair part of a
		// wavelength across for them to look like waves at all. Only a ditch narrower than that has none (the FFT sea
		// carries what waves it has); a stream keeps a train, as small as its fetch-limited sea (no swell reaches it). The width is that of the largest
		// disc of water around each point (twice the distance to the waterline at its centre: the width of a channel, the
		// size of a pond), propagated by raster sweeps; the wavelength that of the shore waves in the local depth.
		field->room.assign(n, 0.0f);
		{
			std::vector<float> radius(n, 0.0f), reach(n, -1.0f);
			for (size_t i = 0; i < n; ++i) {
				if (water[i]) {
					radius[i] = std::min(waterDistance[i], 1.0e7f);
					reach[i] = radius[i];
				}
			}
			const float diagonal = in.step * std::numbers::sqrt2_v<float>;
			auto relax = [&](size_t i, size_t j, float d) {
				const float r = reach[j] - d;
				if (r >= 0.0f && radius[j] > radius[i]) {
					radius[i] = radius[j];
					reach[i] = r;
				}
			};
			for (int pass = 0; pass < 2; ++pass) {
				for (uint32_t y = 0; y < h; ++y) {
					for (uint32_t x = 0; x < w; ++x) {
						const size_t i = static_cast<size_t>(y) * w + x;
						if (!water[i])
							continue;
						if (x > 0)
							relax(i, i - 1, in.step);
						if (y > 0) {
							relax(i, i - w, in.step);
							if (x > 0)
								relax(i, i - w - 1, diagonal);
							if (x + 1 < w)
								relax(i, i - w + 1, diagonal);
						}
					}
				}
				for (uint32_t y = h; y-- > 0;) {
					for (uint32_t x = w; x-- > 0;) {
						const size_t i = static_cast<size_t>(y) * w + x;
						if (!water[i])
							continue;
						if (x + 1 < w)
							relax(i, i + 1, in.step);
						if (y + 1 < h) {
							relax(i, i + w, in.step);
							if (x + 1 < w)
								relax(i, i + w + 1, diagonal);
							if (x > 0)
								relax(i, i + w - 1, diagonal);
						}
					}
				}
				if (cancelled())
					return nullptr;
			}
			for (size_t i = 0; i < n; ++i) {
				if (!water[i])
					continue;
				const float wavelength = static_cast<float>(TwoPi) / Wavenumber(omega, std::max(depth[i] * metresPerUnit, 0.5f));
				field->room[i] = Smoothstep(0.1f, 0.6f, 2.0f * radius[i] * metresPerUnit / wavelength);
			}
		}

		// The train fades out only where the fronts meet nearly head-on (mid-channel, behind an island): averaged rays
		// meeting head-on come to ~0, at right angles to 0.71. There the direction flips within a texel, and the bilinear
		// read of two opposing slownesses and every term read along the direction jumps, so the local factor takes it to
		// zero over the ~7 m the fronts are smoothed over. Fronts meeting at an angle keep it: the direction turns with
		// the crests there (above). The fade runs along the crests, so it is also spread over ~10 m of water, the way a
		// breaking section dies out at its shoulder, but not within a wavelength of the waterline: a cove's beach,
		// where the rays from its two sides meet, gets its surf.
		{
			std::vector<float> coherent(n, 0.0f);
			for (size_t i = 0; i < n; ++i)
				coherent[i] = water[i] && reached[i] ? Smoothstep(0.1f, 0.4f, fronts[i]) : 0.0f;
			AverageWide(coherent, water, w, h, 6);
			for (size_t i = 0; i < n; ++i) {
				if (!water[i])
					continue;
				if (!reached[i]) {
					field->room[i] = 0.0f;
					continue;
				}
				const float wavelength = static_cast<float>(TwoPi) / Wavenumber(omega, std::max(depth[i] * metresPerUnit, 0.5f));
				const float offshore = Smoothstep(1.0f, 2.0f, std::min(waterDistance[i], 1.0e7f) * metresPerUnit / wavelength);
				field->room[i] *= (1.0f + (coherent[i] - 1.0f) * offshore) * Smoothstep(0.05f, 0.25f, fronts[i]);
			}
		}

		// Up the beach the travel times, directions, exposure and age are those of the waterline the inland ray leaves from,
		// so the swash on a stretch of beach follows the crests that reach it.
		{
			std::vector<uint8_t> done(reached);
			std::vector<std::vector<float>*> carried = { &field->travelTime, &field->slownessX, &field->slownessY };
			carried.push_back(&field->exposure);
			carried.push_back(&field->room);
			carried.push_back(&field->age);
			for (const uint32_t i : inland) {
				const float x = static_cast<float>(i % w) - rayX[i];
				const float y = static_cast<float>(i / w) - rayY[i];
				bool any = false;
				for (auto* v : carried) {
					float value = 0.0f;
					if (InterpolateDone(*v, done, w, h, x, y, value)) {
						(*v)[i] = value;
						any = true;
					}
				}
				done[i] = any;
			}
			// Neighbouring rays leave from different stretches of the waterline: where they meet, the carried times and
			// directions jump from texel to texel, which put hard corners in the swash. Smoothed over the carried texels.
			for (int pass = 0; pass < 2; ++pass) {
				field->travelTime = SmoothReached(field->travelTime, done, w, h);
				field->slownessX = SmoothReached(field->slownessX, done, w, h);
				field->slownessY = SmoothReached(field->slownessY, done, w, h);
			}
		}

		// Bed slope (smoothed over ~10 m) where each point is: a breaker's Iribarren number is the slope of the bed it
		// breaks over (Battjes 1974), so a rock face makes the water at its foot surge and leaves the flat in front of it
		// alone. Copied out along the rays, the waterline's slope would carry a cliff's across a whole cove.
		{
			std::vector<float> smooth(bed);
			Blur(smooth, w, h, 4);
			field->slope.assign(n, 1.0f);
			const std::vector<uint8_t> all(n, 1);
			for (uint32_t y = 0; y < h; ++y) {
				for (uint32_t x = 0; x < w; ++x) {
					float gx = 0.0f, gy = 0.0f;
					if (Gradient(smooth, all, w, h, static_cast<int>(x), static_cast<int>(y), gx, gy))
						field->slope[static_cast<size_t>(y) * w + x] = std::sqrt(gx * gx + gy * gy) / in.step;
				}
			}
		}

		// The exposure and the room are copied along rays and propagated texel by texel, so they jump where rays from
		// different stretches of shore meet (and the room's disc sweep draws octagons). They gate the surf, the swash and
		// the foam, so they are smoothed over ~4 m.
		// The slope decides whether a breaker plunges or spills, and so its curl and splash-up: spread over ~25 m, as the
		// breaking itself is (crestDepth, room), so neither switches on and off along a crest.
		AverageWide(field->slope, std::vector<uint8_t>(n, 1), w, h, 12);
		Blur(field->exposure, w, h, 4);
		Blur(field->room, w, h, 4);


		// How fast the crests' direction turns (1/unit), for their forward lean: a surface carried `forward` along a
		// direction that turns folds over once forward |grad dir| reaches 1, and where fronts from two shores meet the
		// direction turns within a texel (a crease through the curl). The direction is PBRWater::SampleShore's (shortened
		// where the fronts cancel). Held at the largest turn within the lean's own reach (~20 m) and then smoothed, so the
		// hold on the lean changes slowly: a lean that changes quickly folds the surface just as well.
		{
			const float deepSlowness = std::max(in.omega, 1e-3f) / G;
			std::vector<float> dirX(n), dirY(n);
			std::vector<uint8_t> wet(n);
			for (size_t i = 0; i < n; ++i) {
				const float sx = field->slownessX[i], sy = field->slownessY[i];
				const float s = std::max(std::sqrt(sx * sx + sy * sy), deepSlowness);
				dirX[i] = -sx / s;
				dirY[i] = -sy / s;
				wet[i] = std::isfinite(field->level[i]);
			}
			field->turn.assign(n, 0.0f);
			for (uint32_t y = 0; y < h; ++y) {
				for (uint32_t x = 0; x < w; ++x) {
					float ax = 0.0f, ay = 0.0f, bx = 0.0f, by = 0.0f;
					if (Gradient(dirX, wet, w, h, static_cast<int>(x), static_cast<int>(y), ax, ay) && Gradient(dirY, wet, w, h, static_cast<int>(x), static_cast<int>(y), bx, by))
						field->turn[static_cast<size_t>(y) * w + x] = std::sqrt(ax * ax + ay * ay + bx * bx + by * by) / in.step;
				}
			}
			const int reach = std::max(1, static_cast<int>(std::ceil(20.0f * static_cast<float>(UnitsPerMetre) / in.step)));
			MaxFilter(field->turn, w, h, reach);
			Blur(field->turn, w, h, 4);
		}
		field->PackForGpu();
		return field;
	}

	void ShoreField::PackForGpu()
	{
		const size_t count = static_cast<size_t>(width) * height;
		if (!Valid())
			return;
		gpuTimes.resize(count * 4);
		gpuRays.resize(count * 4);
		gpuRoom.resize(count * 4);
		auto half = [](float v) { return DirectX::PackedVector::XMConvertFloatToHalf(v); };
		const bool crest = crestDepth.size() == count;
		for (size_t i = 0; i < count; ++i) {
			gpuTimes[i * 4 + 0] = travelTime[i];
			gpuTimes[i * 4 + 1] = distance[i];
			gpuTimes[i * 4 + 2] = age[i];
			// No water in reach: a sentinel the shaders test for (NaN would spread through the bilinear filter).
			gpuTimes[i * 4 + 3] = std::isfinite(level[i]) ? level[i] : -1.0e9f;
			gpuRays[i * 4 + 0] = half(slownessX[i]);
			gpuRays[i * 4 + 1] = half(slownessY[i]);
			gpuRays[i * 4 + 2] = half(slope[i]);
			gpuRays[i * 4 + 3] = half(exposure[i]);
			gpuRoom[i * 4 + 0] = half(room[i]);
			gpuRoom[i * 4 + 1] = half(crest ? crestDepth[i] : 0.0f);
			gpuRoom[i * 4 + 2] = half(shelter.size() == count ? shelter[i] : 1.0f);
			gpuRoom[i * 4 + 3] = half(turn.size() == count ? turn[i] : 0.0f);
		}
	}
}
