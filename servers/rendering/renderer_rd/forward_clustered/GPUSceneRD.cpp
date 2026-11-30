/**************************************************************************/
/*  GPUSceneRD.cpp                                                        */
/**************************************************************************/
/*                         This file is part of:                          */
/*                             GODOT ENGINE                               */
/*                        https://godotengine.org                         */
/**************************************************************************/
/* Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md). */
/* Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.                  */
/*                                                                        */
/* Permission is hereby granted, free of charge, to any person obtaining  */
/* a copy of this software and associated documentation files (the        */
/* "Software"), to deal in the Software without restriction, including    */
/* without limitation the rights to use, copy, modify, merge, publish,    */
/* distribute, sublicense, and/or sell copies of the Software, and to     */
/* permit persons to whom the Software is furnished to do so, subject to  */
/* the following conditions:                                              */
/*                                                                        */
/* The above copyright notice and this permission notice shall be         */
/* included in all copies or substantial portions of the Software.        */
/*                                                                        */
/* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,        */
/* EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF     */
/* MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. */
/* IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY   */
/* CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,   */
/* TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE      */
/* SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.                 */
/**************************************************************************/

#include "GPUSceneRD.h"

#include "core/math/math_funcs.h"
#include "core/math/math_funcs_binary.h"
#include "core/math/projection.h"
#include "core/math/transform_3d.h"
#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/rendering_device.h"

namespace RendererRD
{

namespace
{

struct RemapEntry
{
	uint32_t nSourceIndex = 0;
	uint32_t nSourceOrdinal = 0;
};

struct IndexedArgs
{
	uint32_t nIndexCount;
	uint32_t nInstanceCount;
	uint32_t nFirstIndex;
	int32_t nBaseVertex;
	uint32_t nFirstInstance;
};

struct HZBParams
{
	float arrView[16] = {};
	float arrProjection[16] = {};
	int32_t arrSourceExtentAndLevels[4] = {};
};

static_assert(sizeof(GPUSceneRD::Candidate) == 36);
static_assert(sizeof(GPUSceneRD::Batch) == 20);
static_assert(sizeof(GPUSceneRD::Frustum) == 96);
static_assert(sizeof(RemapEntry) == 8);
static_assert(sizeof(IndexedArgs) == GPUSceneRD::INDIRECT_STRIDE_BYTES);
static_assert(sizeof(HZBParams) == 144);

bool IsVisible(const GPUSceneRD::Candidate &stCandidate, const GPUSceneRD::Frustum &stFrustum)
{
	if ((stCandidate.bCull & GPUSceneRD::CULL_FRUSTUM) == 0)
	{
		return true;
	}
	for (uint32_t nAxis = 0; nAxis < 3; ++nAxis)
	{
		const float fMinimum = stCandidate.arrMinimum[nAxis];
		const float fMaximum = stCandidate.arrMaximum[nAxis];
		if (!Math::is_finite(fMinimum) || !Math::is_finite(fMaximum) || fMinimum > fMaximum)
		{
			return true;
		}
	}

	// Match the culling shader's support point and allowance for arithmetic cancellation.
	bool bOutside = false;
	for (const float (&arrPlane)[4] : stFrustum.arrPlanes)
	{
		float arrTerms[3];
		for (uint32_t nAxis = 0; nAxis < 3; ++nAxis)
		{
			const float fNormal = arrPlane[nAxis];
			const float fSupport = fNormal >= 0.0f ? stCandidate.arrMaximum[nAxis] : stCandidate.arrMinimum[nAxis];
			arrTerms[nAxis] = fNormal * fSupport;
		}
		const float fDistance = arrTerms[0] + arrTerms[1] + arrTerms[2] + arrPlane[3];
		const float fErrorBound =
				(Math::abs(arrTerms[0]) + Math::abs(arrTerms[1]) + Math::abs(arrTerms[2]) + Math::abs(arrPlane[3])) * 0.000002f + 1e-20f;
		if (!Math::is_finite(fDistance) || !Math::is_finite(fErrorBound) ||
			(arrPlane[0] == 0.0f && arrPlane[1] == 0.0f && arrPlane[2] == 0.0f))
		{
			return true;
		}
		bOutside = bOutside || fDistance < -fErrorBound;
	}
	return !bOutside;
}
} // namespace

GPUSceneRD::~GPUSceneRD()
{
	if (ridResidentDrawRows.is_valid())
	{
		RD::get_singleton()->free_rid(ridResidentDrawRows);
	}
	if (ridResidentBounds.is_valid())
	{
		RD::get_singleton()->free_rid(ridResidentBounds);
	}
	if (ridCullVersion.is_valid())
	{
		stCullShader.version_free(ridCullVersion);
	}
	if (ridHZBVersion.is_valid())
	{
		stHZBShader.version_free(ridHZBVersion);
	}
	if (ridHZBSampler.is_valid())
	{
		RD::get_singleton()->free_rid(ridHZBSampler);
	}
}

bool GPUSceneRD::EnsurePipeline(uint32_t nVariant)
{
	if (!ridCullVersion.is_valid())
	{
		stCullShader.initialize(Vector<String>{ String(), String("#define RESIDENT_BOUNDS\n"),
												String("#define HZB_CULL\n"), String("#define RESIDENT_BOUNDS\n#define HZB_CULL\n") });
		ridCullVersion = stCullShader.version_create();
	}
	if (!arrCullPipelines[nVariant].is_valid())
	{
		const RID ridShader = stCullShader.version_get_shader(ridCullVersion, nVariant);
		if (ridShader.is_valid())
		{
			arrCullPipelines[nVariant] = RD::get_singleton()->compute_pipeline_create(ridShader);
		}
	}
	return arrCullPipelines[nVariant].is_valid();
}

bool GPUSceneRD::EnsureHZBPipeline()
{
	RD *pDevice = RD::get_singleton();
	if (!ridHZBSampler.is_valid())
	{
		ridHZBSampler = pDevice->sampler_create(RD::SamplerState());
	}
	if (!ridHZBVersion.is_valid())
	{
		stHZBShader.initialize(Vector<String>{ String() });
		ridHZBVersion = stHZBShader.version_create();
	}
	if (!ridHZBPipeline.is_valid())
	{
		const RID ridShader = stHZBShader.version_get_shader(ridHZBVersion, 0);
		if (ridShader.is_valid())
		{
			ridHZBPipeline = pDevice->compute_pipeline_create(ridShader);
		}
	}
	return ridHZBSampler.is_valid() && ridHZBPipeline.is_valid();
}

RID GPUSceneRD::CreateHZBReduceSet(RID ridSource, RID ridDestination)
{
	const Vector<RD::Uniform> arrUniforms{
		RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 0, { ridHZBSampler, ridSource }),
		RD::Uniform(RD::UNIFORM_TYPE_IMAGE, 1, ridDestination),
	};
	return RD::get_singleton()->uniform_set_create(arrUniforms, stHZBShader.version_get_shader(ridHZBVersion, 0), 0);
}

bool GPUSceneRD::EnsureHZBTexture(HZBCache &stCache, const Size2i &vBaseSize, uint32_t nLevels)
{
	if (stCache.ridTexture.is_valid() && stCache.vBaseSize == vBaseSize)
	{
		return true;
	}
	RD *pDevice = RD::get_singleton();
	RD::TextureFormat stFormat;
	stFormat.format = RD::DATA_FORMAT_R32_SFLOAT;
	stFormat.width = vBaseSize.x;
	stFormat.height = vBaseSize.y;
	stFormat.mipmaps = nLevels;
	stFormat.usage_bits = RD::TEXTURE_USAGE_SAMPLING_BIT | RD::TEXTURE_USAGE_STORAGE_BIT;
	if (!pDevice->texture_is_format_supported_for_usage(stFormat.format, stFormat.usage_bits))
	{
		return false;
	}
	HZBCache stNewCache;
	stNewCache.ridTexture = pDevice->texture_create(stFormat, RD::TextureView());
	if (!stNewCache.ridTexture.is_valid())
	{
		return false;
	}
	for (uint32_t nLevel = 0; nLevel < nLevels; ++nLevel)
	{
		const RID ridSlice = pDevice->texture_create_shared_from_slice(RD::TextureView(), stNewCache.ridTexture, 0, nLevel);
		if (!ridSlice.is_valid())
		{
			ReleaseHZB(stNewCache);
			return false;
		}
		stNewCache.arrSlices.push_back(ridSlice);
		if (nLevel > 0)
		{
			const RID ridReduceSet = CreateHZBReduceSet(stNewCache.arrSlices[nLevel - 1], ridSlice);
			if (!ridReduceSet.is_valid())
			{
				ReleaseHZB(stNewCache);
				return false;
			}
			stNewCache.arrReduceSets.push_back(ridReduceSet);
		}
	}
	stNewCache.vBaseSize = vBaseSize;
	ReleaseHZB(stCache);
	stCache = std::move(stNewCache);
	return true;
}

bool GPUSceneRD::BuildHZB(HZBCache &stCache, RID ridDepth, const Size2i &vSize, const Transform3D &stView,
						  const Projection &stProjection, HZBView &out_stHZB)
{
	stCache.nEpoch = 0;
	RD *pDevice = RD::get_singleton();
	if (out_stHZB.ridParams.is_valid() || vSize.x < 1 || vSize.y < 1 || !pDevice->texture_is_valid(ridDepth))
	{
		return false;
	}
	const RD::TextureFormat stDepthFormat = pDevice->texture_get_format(ridDepth);
	if (stDepthFormat.width != uint32_t(vSize.x) || stDepthFormat.height != uint32_t(vSize.y) ||
		stDepthFormat.samples != RD::TEXTURE_SAMPLES_1 || stDepthFormat.texture_type != RD::TEXTURE_TYPE_2D ||
		!(stDepthFormat.usage_bits & RD::TEXTURE_USAGE_SAMPLING_BIT))
	{
		return false;
	}
	if (stDepthFormat.format != RD::DATA_FORMAT_D24_UNORM_S8_UINT &&
		stDepthFormat.format != RD::DATA_FORMAT_D32_SFLOAT_S8_UINT && stDepthFormat.format != RD::DATA_FORMAT_D32_SFLOAT)
	{
		return false;
	}
	const Size2i vBaseSize(Math::next_power_of_2((uint32_t(vSize.x) + 1) / 2),
						   Math::next_power_of_2((uint32_t(vSize.y) + 1) / 2));
	// Limit the temporary pyramid to 4K-class inputs and the backend's dispatch limits.
	constexpr int32_t MAX_BASE_EXTENT = 2048;
	constexpr uint32_t REDUCE_TILE_SIZE = 8;
	if (vBaseSize.x > MAX_BASE_EXTENT || vBaseSize.y > MAX_BASE_EXTENT ||
		uint32_t(MAX(vBaseSize.x, vBaseSize.y)) > pDevice->limit_get(RD::LIMIT_MAX_TEXTURE_SIZE_2D) ||
		(uint32_t(vBaseSize.x) + REDUCE_TILE_SIZE - 1) / REDUCE_TILE_SIZE > pDevice->limit_get(RD::LIMIT_MAX_COMPUTE_WORKGROUP_COUNT_X) ||
		(uint32_t(vBaseSize.y) + REDUCE_TILE_SIZE - 1) / REDUCE_TILE_SIZE > pDevice->limit_get(RD::LIMIT_MAX_COMPUTE_WORKGROUP_COUNT_Y))
	{
		return false;
	}
	uint32_t nLevels = 1;
	for (int32_t nExtent = MAX(vBaseSize.x, vBaseSize.y); nExtent > 1; nExtent >>= 1)
	{
		++nLevels;
	}
	if (!EnsureHZBPipeline() || !EnsureHZBTexture(stCache, vBaseSize, nLevels))
	{
		return false;
	}
	const RID ridSourceSet = CreateHZBReduceSet(ridDepth, stCache.arrSlices[0]);
	if (!ridSourceSet.is_valid())
	{
		return false;
	}
	HZBParams stParams;
	MaterialStorage::store_camera(Projection(stView), stParams.arrView);
	MaterialStorage::store_camera(stProjection, stParams.arrProjection);
	stParams.arrSourceExtentAndLevels[0] = vSize.x;
	stParams.arrSourceExtentAndLevels[1] = vSize.y;
	stParams.arrSourceExtentAndLevels[2] = nLevels;
	const Span<uint8_t> arrParams(reinterpret_cast<const uint8_t *>(&stParams), sizeof(stParams));
	const RID ridParams = pDevice->uniform_buffer_create(sizeof(stParams), arrParams);
	if (!ridParams.is_valid())
	{
		pDevice->free_rid(ridSourceSet);
		return false;
	}
	for (uint32_t nLevel = 0; nLevel < nLevels; ++nLevel)
	{
		// Each list declares one source and destination subresource to RD's graph.
		const RD::ComputeListID nList = pDevice->compute_list_begin();
		if (nList == RD::INVALID_ID)
		{
			pDevice->free_rid(ridSourceSet);
			pDevice->free_rid(ridParams);
			return false;
		}
		pDevice->compute_list_bind_compute_pipeline(nList, ridHZBPipeline);
		pDevice->compute_list_bind_uniform_set(nList, nLevel == 0 ? ridSourceSet : stCache.arrReduceSets[nLevel - 1], 0);
		pDevice->compute_list_dispatch_threads(nList, MAX(1, vBaseSize.x >> nLevel), MAX(1, vBaseSize.y >> nLevel), 1);
		pDevice->compute_list_end();
	}
	pDevice->free_rid(ridSourceSet);
	if (++nHZBEpoch == 0)
	{
		++nHZBEpoch;
	}
	stCache.nEpoch = nHZBEpoch;
	out_stHZB.nEpoch = nHZBEpoch;
	out_stHZB.pCache = &stCache;
	out_stHZB.ridParams = ridParams;
	return true;
}

bool GPUSceneRD::GetHZBBindings(const HZBView &stHZB, RID &out_ridSampler, RID &out_ridTexture, RID &out_ridParams) const
{
	if (!stHZB.pCache || stHZB.nEpoch == 0 || stHZB.nEpoch != stHZB.pCache->nEpoch || !stHZB.ridParams.is_valid())
	{
		return false;
	}
	out_ridSampler = ridHZBSampler;
	out_ridTexture = stHZB.pCache->ridTexture;
	out_ridParams = stHZB.ridParams;
	return true;
}

void GPUSceneRD::ReleaseHZBView(HZBView &out_stHZB)
{
	if (out_stHZB.ridParams.is_valid())
	{
		RD::get_singleton()->free_rid(out_stHZB.ridParams);
	}
	out_stHZB = HZBView();
}

void GPUSceneRD::ReleaseHZB(HZBCache &stCache)
{
	RD *pDevice = RD::get_singleton();
	for (const RID &ridSet : stCache.arrReduceSets)
	{
		if (pDevice->uniform_set_is_valid(ridSet))
		{
			pDevice->free_rid(ridSet);
		}
	}
	for (const RID &ridSlice : stCache.arrSlices)
	{
		pDevice->free_rid(ridSlice);
	}
	if (stCache.ridTexture.is_valid())
	{
		pDevice->free_rid(stCache.ridTexture);
	}
	stCache = HZBCache();
}

bool GPUSceneRD::ValidateView(uint32_t nCandidateCount, uint64_t nCandidateBytes,
							  const LocalVector<Batch> &arrBatches, const View &stView)
{
	if (stView.ridRemap.is_valid() || stView.ridArguments.is_valid() ||
		nCandidateCount == 0 || arrBatches.is_empty())
	{
		return false;
	}

	const uint64_t nArgsBytes = uint64_t(arrBatches.size()) * INDIRECT_STRIDE_BYTES;
	if (nCandidateBytes > UINT32_MAX || nArgsBytes > UINT32_MAX)
	{
		return false;
	}

	uint64_t nNextCandidate = 0;
	for (const Batch &stBatch : arrBatches)
	{
		if (stBatch.nFirstCandidate != nNextCandidate || stBatch.nIndexCount == 0)
		{
			return false;
		}
		nNextCandidate += stBatch.nCandidateCount;
		if (nNextCandidate > nCandidateCount)
		{
			return false;
		}
	}
	return nNextCandidate == nCandidateCount;
}

bool GPUSceneRD::Prepare(const LocalVector<Candidate> &arrCandidates, const LocalVector<Batch> &arrBatches,
						 const Frustum &stFrustum, Mode eMode, View &out_stView, const HZBView *pHZB)
{
	const Span<uint8_t> arrCandidateBytes = arrCandidates.span().reinterpret<uint8_t>();
	if (!ValidateView(arrCandidates.size(), arrCandidateBytes.size(), arrBatches, out_stView))
	{
		return false;
	}

	const bool bPrepared = eMode == Mode::GPUFrustum
			? RecordCull(arrCandidateBytes, arrCandidates.size(), arrBatches, stFrustum, false, out_stView, pHZB)
			: UploadCpu(arrCandidates, arrBatches, stFrustum, eMode == Mode::CPUFrustum, out_stView);
	if (!bPrepared)
	{
		Release(out_stView);
	}
	return bPrepared;
}

bool GPUSceneRD::UpdateResidentBounds(uint32_t nSlotCount, const LocalVector<ResidentBoundsUpdate> &arrUpdates)
{
	static_assert(sizeof(ResidentSlot) == 28);
	constexpr uint32_t MAX_CAPACITY = UINT32_MAX / sizeof(ResidentSlot);
	if (nSlotCount > MAX_CAPACITY)
	{
		return false;
	}
	for (const ResidentBoundsUpdate &stUpdate : arrUpdates)
	{
		if (stUpdate.nSlot >= nSlotCount)
		{
			return false;
		}
	}

	const uint32_t nPreviousCount = nResidentSlotCount;
	nResidentSlotCount = nSlotCount;
	if (nSlotCount > arrResidentSlots.size())
	{
		const uint32_t nGrownCapacity = uint32_t(MIN(uint64_t(MAX_CAPACITY), uint64_t(arrResidentSlots.size()) * 2));
		arrResidentSlots.resize(MAX(nSlotCount, MAX(nGrownCapacity, 64u)));
	}
	for (uint32_t nSlot = nSlotCount; nSlot < nPreviousCount; ++nSlot)
	{
		arrResidentSlots[nSlot] = ResidentSlot();
	}

	LocalVector<uint32_t> arrDirtySlots;
	for (const ResidentBoundsUpdate &stUpdate : arrUpdates)
	{
		ResidentSlot &stSlot = arrResidentSlots[stUpdate.nSlot];
		if (stSlot.bValid == uint32_t(stUpdate.bValid) &&
			(!stUpdate.bValid || memcmp(&stSlot.stBounds, &stUpdate.stBounds, sizeof(ResidentBounds)) == 0))
		{
			continue;
		}
		stSlot.stBounds = stUpdate.stBounds;
		stSlot.bValid = stUpdate.bValid;
		if (stUpdate.nSlot < nPreviousCount)
		{
			arrDirtySlots.push_back(stUpdate.nSlot);
		}
	}

	if (nSlotCount == 0)
	{
		return true;
	}

	RD *pDevice = RD::get_singleton();
	if (!bResidentReady || nSlotCount > nResidentCapacity)
	{
		// Growth and retries publish a complete mirror on a new RID. RD retires the
		// previous backing buffer after the frame that already recorded its dispatches.
		bResidentReady = false;
		const Span<uint8_t> arrBytes = arrResidentSlots.span().reinterpret<uint8_t>();
		const RID ridNewBounds = pDevice->storage_buffer_create(uint32_t(arrBytes.size()), arrBytes);
		if (!ridNewBounds.is_valid())
		{
			return false;
		}
		if (ridResidentBounds.is_valid())
		{
			pDevice->free_rid(ridResidentBounds);
		}
		ridResidentBounds = ridNewBounds;
		nResidentCapacity = arrResidentSlots.size();
		nResidentUploadBytes += arrBytes.size();
		bResidentReady = true;
		return true;
	}

	// A shared resident buffer is safe across views and frames: ordinary RD buffer
	// updates register transfer writes, while each view's uniform set registers a
	// compute read. The render graph orders older reads before changes and new reads after them.
	if (nSlotCount > nPreviousCount && !UploadResidentRange(nPreviousCount, nSlotCount))
	{
		return false;
	}
	arrDirtySlots.sort();
	for (uint32_t nDirty = 0; nDirty < arrDirtySlots.size();)
	{
		const uint32_t nFirst = arrDirtySlots[nDirty++];
		uint32_t nEnd = nFirst + 1;
		while (nDirty < arrDirtySlots.size() && arrDirtySlots[nDirty] <= nEnd)
		{
			nEnd = arrDirtySlots[nDirty++] + 1;
		}
		if (!UploadResidentRange(nFirst, nEnd))
		{
			return false;
		}
	}
	return true;
}

bool GPUSceneRD::UploadResidentRange(uint32_t nFirst, uint32_t nEnd)
{
	const uint32_t nOffsetBytes = uint32_t(nFirst * sizeof(ResidentSlot));
	const uint32_t nBytes = uint32_t((nEnd - nFirst) * sizeof(ResidentSlot));
	if (RD::get_singleton()->buffer_update(ridResidentBounds, nOffsetBytes, nBytes, arrResidentSlots.ptr() + nFirst) != OK)
	{
		bResidentReady = false;
		return false;
	}
	nResidentUploadBytes += nBytes;
	return true;
}

uint64_t GPUSceneRD::GetResidentUploadBytes() const
{
	return nResidentUploadBytes;
}

bool GPUSceneRD::UpdateResidentDrawRows(Span<uint8_t> arrRows, uint32_t nRowStride, LocalVector<uint32_t> &arrDirtyRows)
{
	if (arrRows.is_empty() || arrRows.size() > UINT32_MAX || nRowStride == 0 || arrRows.size() % nRowStride != 0)
	{
		return false;
	}
	const uint32_t nTableBytes = uint32_t(arrRows.size());
	const uint32_t nRowCount = nTableBytes / nRowStride;
	for (uint32_t nRow : arrDirtyRows)
	{
		if (nRow >= nRowCount)
		{
			return false;
		}
	}

	RD *pDevice = RD::get_singleton();
	if (!bResidentDrawReady || nResidentDrawCapacityBytes != nTableBytes)
	{
		bResidentDrawReady = false;
		const RID ridNewRows = pDevice->storage_buffer_create(nTableBytes, arrRows);
		if (!ridNewRows.is_valid())
		{
			return false;
		}
		if (ridResidentDrawRows.is_valid())
		{
			pDevice->free_rid(ridResidentDrawRows);
		}
		ridResidentDrawRows = ridNewRows;
		nResidentDrawCapacityBytes = nTableBytes;
		nResidentDrawUploadBytes += nTableBytes;
		bResidentDrawReady = true;
		return true;
	}

	// The ordinary storage buffer participates in RD graph transfer and shader
	// dependencies. Dirty writes for later views do not overwrite earlier view reads.
	arrDirtyRows.sort();
	for (uint32_t nDirty = 0; nDirty < arrDirtyRows.size();)
	{
		const uint32_t nFirst = arrDirtyRows[nDirty++];
		uint32_t nEnd = nFirst + 1;
		while (nDirty < arrDirtyRows.size() && arrDirtyRows[nDirty] <= nEnd)
		{
			nEnd = arrDirtyRows[nDirty++] + 1;
		}
		const uint32_t nOffsetBytes = nFirst * nRowStride;
		const uint32_t nBytes = (nEnd - nFirst) * nRowStride;
		if (pDevice->buffer_update(ridResidentDrawRows, nOffsetBytes, nBytes, arrRows.ptr() + nOffsetBytes) != OK)
		{
			bResidentDrawReady = false;
			return false;
		}
		nResidentDrawUploadBytes += nBytes;
	}
	return true;
}

RID GPUSceneRD::GetResidentDrawRows() const
{
	return bResidentDrawReady ? ridResidentDrawRows : RID();
}

uint64_t GPUSceneRD::GetResidentDrawUploadBytes() const
{
	return nResidentDrawUploadBytes;
}

bool GPUSceneRD::PrepareResident(const LocalVector<ResidentCandidate> &arrCandidates, const LocalVector<Batch> &arrBatches,
								 const Frustum &stFrustum, View &out_stView, const HZBView *pHZB)
{
	static_assert(sizeof(ResidentCandidate) == 16);
	const Span<uint8_t> arrCandidateBytes = arrCandidates.span().reinterpret<uint8_t>();
	if (!bResidentReady || nResidentSlotCount == 0 ||
		!ValidateView(arrCandidates.size(), arrCandidateBytes.size(), arrBatches, out_stView))
	{
		return false;
	}
	for (const ResidentCandidate &stCandidate : arrCandidates)
	{
		if ((stCandidate.bCull & CULL_FRUSTUM) != 0 && stCandidate.nBoundsSlot >= nResidentSlotCount)
		{
			return false;
		}
	}
	if (!RecordCull(arrCandidateBytes, arrCandidates.size(), arrBatches, stFrustum, true, out_stView, pHZB))
	{
		Release(out_stView);
		return false;
	}
	return true;
}

bool GPUSceneRD::RecordCull(Span<uint8_t> arrCandidateBytes, uint32_t nCandidateCount, const LocalVector<Batch> &arrBatches,
							const Frustum &stFrustum, bool bResident, View &out_stView, const HZBView *pHZB)
{
	RD *pDevice = RD::get_singleton();
	RID ridSampler;
	RID ridDepth;
	RID ridParams;
	if (pHZB && !GetHZBBindings(*pHZB, ridSampler, ridDepth, ridParams))
	{
		return false;
	}
	const uint32_t nVariant = (bResident ? 1 : 0) + (pHZB ? 2 : 0);
	if (arrBatches.size() > pDevice->limit_get(RD::LIMIT_MAX_COMPUTE_WORKGROUP_COUNT_X) || !EnsurePipeline(nVariant))
	{
		return false;
	}

	const Span<uint8_t> arrBatchBytes = arrBatches.span().reinterpret<uint8_t>();
	out_stView.ridCandidates = pDevice->storage_buffer_create(uint32_t(arrCandidateBytes.size()), arrCandidateBytes);
	out_stView.ridBatches = pDevice->storage_buffer_create(uint32_t(arrBatchBytes.size()), arrBatchBytes);
	out_stView.ridRemap = pDevice->storage_buffer_create(uint32_t(nCandidateCount * sizeof(RemapEntry)));
	out_stView.ridArguments = pDevice->storage_buffer_create(
			uint32_t(arrBatches.size() * INDIRECT_STRIDE_BYTES), {}, RD::STORAGE_BUFFER_USAGE_DISPATCH_INDIRECT);
	if (!out_stView.ridCandidates.is_valid() || !out_stView.ridBatches.is_valid() ||
		!out_stView.ridRemap.is_valid() || !out_stView.ridArguments.is_valid())
	{
		return false;
	}

	Vector<RD::Uniform> arrUniforms{
		RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 0, out_stView.ridCandidates),
		RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 1, out_stView.ridBatches),
		RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 2, out_stView.ridRemap),
		RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 3, out_stView.ridArguments),
	};
	if (bResident)
	{
		arrUniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 4, ridResidentBounds));
	}
	if (pHZB)
	{
		arrUniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 5, { ridSampler, ridDepth }));
		arrUniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 6, ridParams));
	}
	out_stView.ridCullSet = pDevice->uniform_set_create(arrUniforms, stCullShader.version_get_shader(ridCullVersion, nVariant), 0);
	if (!out_stView.ridCullSet.is_valid())
	{
		return false;
	}

	const RD::ComputeListID nList = pDevice->compute_list_begin();
	if (nList == RD::INVALID_ID)
	{
		return false;
	}
	pDevice->compute_list_bind_compute_pipeline(nList, arrCullPipelines[nVariant]);
	pDevice->compute_list_bind_uniform_set(nList, out_stView.ridCullSet, 0);
	pDevice->compute_list_set_push_constant(nList, &stFrustum, sizeof(stFrustum));
	pDevice->compute_list_dispatch(nList, arrBatches.size(), 1, 1);
	pDevice->compute_list_end();
	return true;
}

bool GPUSceneRD::UploadCpu(const LocalVector<Candidate> &arrCandidates, const LocalVector<Batch> &arrBatches,
						   const Frustum &stFrustum, bool bCullOnCpu, View &out_stView)
{
	LocalVector<RemapEntry> arrRemap;
	arrRemap.resize(arrCandidates.size());

	LocalVector<IndexedArgs> arrArguments;
	arrArguments.reserve(arrBatches.size());
	for (const Batch &stBatch : arrBatches)
	{
		uint32_t nVisible = 0;
		for (uint32_t nOffset = 0; nOffset < stBatch.nCandidateCount; ++nOffset)
		{
			const Candidate &stCandidate = arrCandidates[stBatch.nFirstCandidate + nOffset];
			if (!bCullOnCpu || IsVisible(stCandidate, stFrustum))
			{
				arrRemap[stBatch.nFirstCandidate + nVisible] = { stCandidate.nSourceIndex, stCandidate.nSourceOrdinal };
				++nVisible;
			}
		}
		arrArguments.push_back({ stBatch.nIndexCount, nVisible, stBatch.nFirstIndex, stBatch.nBaseVertex, 0 });
	}

	RD *pDevice = RD::get_singleton();
	const Span<uint8_t> arrRemapBytes = arrRemap.span().reinterpret<uint8_t>();
	const Span<uint8_t> arrArgsBytes = arrArguments.span().reinterpret<uint8_t>();
	out_stView.ridRemap = pDevice->storage_buffer_create(uint32_t(arrRemapBytes.size()), arrRemapBytes);
	out_stView.ridArguments = pDevice->storage_buffer_create(uint32_t(arrArgsBytes.size()), arrArgsBytes, RD::STORAGE_BUFFER_USAGE_DISPATCH_INDIRECT);
	return out_stView.ridRemap.is_valid() && out_stView.ridArguments.is_valid();
}

void GPUSceneRD::Release(View &out_stView)
{
	RD *pDevice = RD::get_singleton();
	// RD removes RIDs immediately and retires their backing allocations with the frame.
	if (out_stView.ridCullSet.is_valid() && pDevice->uniform_set_is_valid(out_stView.ridCullSet))
	{
		pDevice->free_rid(out_stView.ridCullSet);
	}
	for (const RID &ridOwned : { out_stView.ridCandidates, out_stView.ridBatches,
								 out_stView.ridRemap, out_stView.ridArguments })
	{
		if (ridOwned.is_valid())
		{
			pDevice->free_rid(ridOwned);
		}
	}
	out_stView = View();
}

} // namespace RendererRD
