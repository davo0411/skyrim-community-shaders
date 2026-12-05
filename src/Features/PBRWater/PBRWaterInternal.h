#pragma once

#include "Features/PBRWater.h"
#include "ShaderCache.h"
#include "State.h"

/// What the PBR Water sources share that is no part of the feature's interface.
namespace PBRWaterDetail
{
	/// The main camera's view of the world: not a reflection, cubemap or map render.
	inline bool IsMainView(const State* state)
	{
		return state->inWorld && !(state->permutationData.ExtraShaderDescriptor & static_cast<uint32_t>(State::ExtraShaderDescriptors::IsReflections));
	}

	constexpr float UnitsPerMetre = static_cast<float>(PBRWaterModel::UnitsPerMetre);
	constexpr float CellSize = static_cast<float>(PBRWaterModel::CellSize);
	constexpr float InteriorFetchMetres = 50.0f;
	constexpr float TwoPi = static_cast<float>(PBRWaterModel::TwoPi);
	/// Open-sea foam added per 1/60 s per unit of the biased Jacobian (OceanAssembleCS), before Foam Amount.
	constexpr float OceanFoamGrowth = 0.1f;

	using SC = SIE::ShaderCache;

	/// Profiler names of the water draw batches by technique (DrawPassIndex): the surface, its point light passes, then
	/// Underwater, LOD, Stencil and Simple; in the world and off it (reflections, cubemaps, the map).
	constexpr const char* DrawPassNames[2][6] = {
		{ "PBRWater::Draw Surface", "PBRWater::Draw Point Lights", "PBRWater::Draw Underwater", "PBRWater::Draw LOD", "PBRWater::Draw Stencil", "PBRWater::Draw Simple" },
		{ "PBRWater::Draw Surface (Offscreen)", "PBRWater::Draw Point Lights (Offscreen)", "PBRWater::Draw Underwater (Offscreen)", "PBRWater::Draw LOD (Offscreen)", "PBRWater::Draw Stencil (Offscreen)", "PBRWater::Draw Simple (Offscreen)" },
	};

	/// Row of DrawPassNames for a water technique (WaterTechnique): 0 the surface, 1-7 its point light passes, 8-11 the rest.
	inline uint32_t DrawPassIndex(uint32_t technique)
	{
		if (technique == 0)
			return 0;
		if (technique < 8)
			return 1;
		return technique <= 11 ? technique - 6 : 0;
	}

	inline uint32_t WaterTechnique(uint32_t descriptor)
	{
		return (descriptor >> 11) & 0xF;
	}

	inline bool IsTessellatedTechnique(uint32_t technique)
	{
		return technique != static_cast<uint32_t>(SC::WaterShaderTechniques::Lod);
	}

	inline bool IsStencilTechnique(uint32_t technique)
	{
		return technique == static_cast<uint32_t>(SC::WaterShaderTechniques::Stencil);
	}

	inline float SmoothFactor(float dt, float timeConstant)
	{
		return timeConstant > 0.0f ? 1.0f - std::exp(-std::max(dt, 0.0f) / timeConstant) : 1.0f;
	}

	inline bool IsDynamicMotion(const RE::hkpRigidBody* body)
	{
		using Type = RE::hkpMotion::MotionType;
		const auto type = body->motion.type.get();
		return type == Type::kDynamic || type == Type::kSphereInertia || type == Type::kBoxInertia || type == Type::kThinBoxInertia;
	}

	/// Held by a constraint (chains, ropes, hanging nets, things hinged to the world): the waves must not drag it.
	inline bool IsConstrained(const RE::hkpRigidBody* body)
	{
		// hkSmallArray keeps its size private: a uint16 after the data pointer.
		static_assert(sizeof(RE::hkSmallArray<RE::hkConstraintInternal>) == 0x10);
		const auto masterCount = *reinterpret_cast<const std::uint16_t*>(reinterpret_cast<const std::byte*>(&body->constraintsMaster) + 0x08);
		return masterCount != 0 || !body->constraintsSlave.empty();
	}

	/// A default-usage single-mip 2D texture with a whole-resource SRV and UAV.
	inline std::unique_ptr<Texture2D> CreateStateTexture(DXGI_FORMAT format, const char* name, uint32_t width, uint32_t height)
	{
		D3D11_TEXTURE2D_DESC desc{};
		desc.Width = width;
		desc.Height = height;
		desc.MipLevels = 1;
		desc.ArraySize = 1;
		desc.Format = format;
		desc.SampleDesc.Count = 1;
		desc.Usage = D3D11_USAGE_DEFAULT;
		desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS;

		D3D11_SHADER_RESOURCE_VIEW_DESC srvDesc{};
		srvDesc.Format = format;
		srvDesc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
		srvDesc.Texture2D.MipLevels = 1;

		D3D11_UNORDERED_ACCESS_VIEW_DESC uavDesc{};
		uavDesc.Format = format;
		uavDesc.ViewDimension = D3D11_UAV_DIMENSION_TEXTURE2D;

		auto texture = std::make_unique<Texture2D>(desc, name);
		texture->CreateSRV(srvDesc);
		texture->CreateUAV(uavDesc);
		return texture;
	}

	/// A default-usage structured buffer of `count` elements with an SRV and/or a UAV; `append` gives the UAV a hidden counter.
	inline std::unique_ptr<Buffer> CreateStructuredBuffer(UINT stride, UINT count, const char* name, bool srv, bool uav, bool append = false)
	{
		D3D11_BUFFER_DESC desc{};
		desc.ByteWidth = stride * count;
		desc.Usage = D3D11_USAGE_DEFAULT;
		desc.BindFlags = (srv ? D3D11_BIND_SHADER_RESOURCE : 0u) | (uav ? D3D11_BIND_UNORDERED_ACCESS : 0u);
		desc.MiscFlags = D3D11_RESOURCE_MISC_BUFFER_STRUCTURED;
		desc.StructureByteStride = stride;
		auto buffer = std::make_unique<Buffer>(desc, nullptr, name);
		if (srv) {
			D3D11_SHADER_RESOURCE_VIEW_DESC srvDesc{};
			srvDesc.Format = DXGI_FORMAT_UNKNOWN;
			srvDesc.ViewDimension = D3D11_SRV_DIMENSION_BUFFER;
			srvDesc.Buffer.NumElements = count;
			buffer->CreateSRV(srvDesc);
		}
		if (uav) {
			D3D11_UNORDERED_ACCESS_VIEW_DESC uavDesc{};
			uavDesc.Format = DXGI_FORMAT_UNKNOWN;
			uavDesc.ViewDimension = D3D11_UAV_DIMENSION_BUFFER;
			uavDesc.Buffer.NumElements = count;
			uavDesc.Buffer.Flags = append ? D3D11_BUFFER_UAV_FLAG_APPEND : 0;
			buffer->CreateUAV(uavDesc);
		}
		return buffer;
	}

	/// Unbinds the compute stage's SRVs t0.., UAVs u0.. (at most 8 of each), constant buffer b0 and shader.
	inline void ClearComputeStage(ID3D11DeviceContext* context, UINT srvCount, UINT uavCount)
	{
		ID3D11ShaderResourceView* nullSrvs[8] = {};
		ID3D11UnorderedAccessView* nullUavs[D3D11_PS_CS_UAV_REGISTER_COUNT] = {};
		ID3D11Buffer* nullCb = nullptr;
		context->CSSetShaderResources(0, srvCount, nullSrvs);
		context->CSSetUnorderedAccessViews(0, uavCount, nullUavs, nullptr);
		context->CSSetConstantBuffers(0, 1, &nullCb);
		context->CSSetShader(nullptr, nullptr, 0);
	}

	/// Releases the reference a Get* call took and nulls the pointer.
	template <class T>
	inline void ReleaseRef(T*& object)
	{
		if (object) {
			object->Release();
			object = nullptr;
		}
	}

	/// Releases every reference an array filled by a Get* call holds.
	template <class T, size_t N>
	inline void ReleaseRefs(T* (&objects)[N])
	{
		for (auto*& object : objects)
			ReleaseRef(object);
	}

	/// The render targets and depth target bound now, with references held for the scope.
	struct BoundTargets
	{
		ID3D11RenderTargetView* rtv[D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT] = {};
		ID3D11DepthStencilView* dsv = nullptr;
		UINT count = 0;

		explicit BoundTargets(ID3D11DeviceContext* context)
		{
			context->OMGetRenderTargets(D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT, rtv, &dsv);
			while (count < D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT && rtv[count])
				++count;
		}
		~BoundTargets()
		{
			for (auto* view : rtv) {
				if (view)
					view->Release();
			}
			if (dsv)
				dsv->Release();
		}
		BoundTargets(const BoundTargets&) = delete;
		BoundTargets& operator=(const BoundTargets&) = delete;
	};
}
