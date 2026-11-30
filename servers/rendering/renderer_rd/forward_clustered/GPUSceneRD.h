/**************************************************************************/
/*  GPUSceneRD.h                                                          */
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

#pragma once

#include "core/math/vector2i.h"
#include "core/templates/local_vector.h"
#include "core/templates/rid.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/gpu_scene_cull.glsl.gen.h"
#include "servers/rendering/renderer_rd/shaders/forward_clustered/gpu_scene_hzb.glsl.gen.h"

struct Projection;
struct Transform3D;

namespace RendererRD
{

// Render-thread owner of the compute shader; each view owns its transient buffers.
class GPUSceneRD final
{
public:
	enum class Mode
	{
		Identity,
		CPUFrustum,
		GPUFrustum,
	};

	struct Candidate
	{
		uint32_t nSourceIndex = 0;
		uint32_t nSourceOrdinal = 0;
		float arrMinimum[3] = {};
		float arrMaximum[3] = {};
		uint32_t bCull = 0;
	};

	struct ResidentBounds
	{
		float arrMinimum[3] = {};
		float arrMaximum[3] = {};
	};

	struct ResidentBoundsUpdate
	{
		uint32_t nSlot = 0;
		ResidentBounds stBounds;
		bool bValid = true;
	};

	struct ResidentCandidate
	{
		uint32_t nSourceIndex = 0;
		uint32_t nSourceOrdinal = 0;
		uint32_t nBoundsSlot = 0;
		uint32_t bCull = 0;
	};

	struct Batch
	{
		uint32_t nFirstCandidate = 0;
		uint32_t nCandidateCount = 0;
		uint32_t nIndexCount = 0;
		uint32_t nFirstIndex = 0;
		int32_t nBaseVertex = 0;
	};

	struct Frustum
	{
		// The interior has nonnegative signed distance. Bounds and planes share a coordinate system.
		float arrPlanes[6][4] = {};
	};

	struct View
	{
		RID ridRemap;
		RID ridArguments;

	private:
		friend class GPUSceneRD;
		RID ridCandidates;
		RID ridBatches;
		RID ridCullSet;
	};

	static constexpr uint32_t INDIRECT_STRIDE_BYTES = 20;
	static constexpr uint32_t CULL_FRUSTUM = 1;
	static constexpr uint32_t CULL_HZB = 2;

	struct HZBCache
	{
	private:
		friend class GPUSceneRD;
		RID ridTexture;
		Size2i vBaseSize;
		LocalVector<RID> arrSlices;
		LocalVector<RID> arrReduceSets;
		uint64_t nEpoch = 0;
	};

	struct HZBView
	{
	private:
		friend class GPUSceneRD;
		const HZBCache *pCache = nullptr;
		RID ridParams;
		uint64_t nEpoch = 0;
	};

	~GPUSceneRD();

	// Call outside draw/compute lists. Batches partition candidates in input order.
	// On success, use nFirstCandidate as the uvec2 remap base and batch index times
	// INDIRECT_STRIDE_BYTES as the indexed indirect argument offset.
	bool Prepare(const LocalVector<Candidate> &arrCandidates, const LocalVector<Batch> &arrBatches,
				 const Frustum &stFrustum, Mode eMode, View &out_stView, const HZBView *pHZB = nullptr);
	// Apply changed slots before preparing a view. An empty update on a stable table
	// performs no upload. The owner assigns slot identities and invalidates retired slots.
	bool UpdateResidentBounds(uint32_t nSlotCount, const LocalVector<ResidentBoundsUpdate> &arrUpdates);
	bool PrepareResident(const LocalVector<ResidentCandidate> &arrCandidates, const LocalVector<Batch> &arrBatches,
						 const Frustum &stFrustum, View &out_stView, const HZBView *pHZB = nullptr);
	// Depth must already have been recorded for this invocation. The cache owns allocations only.
	bool BuildHZB(HZBCache &stCache, RID ridDepth, const Size2i &vSize, const Transform3D &stView,
				  const Projection &stProjection, HZBView &out_stHZB);
	bool GetHZBBindings(const HZBView &stHZB, RID &out_ridSampler, RID &out_ridTexture, RID &out_ridParams) const;
	void ReleaseHZBView(HZBView &out_stHZB);
	void ReleaseHZB(HZBCache &stCache);
	uint64_t GetResidentUploadBytes() const;
	bool UpdateResidentDrawRows(Span<uint8_t> arrRows, uint32_t nRowStride, LocalVector<uint32_t> &arrDirtyRows);
	RID GetResidentDrawRows() const;
	uint64_t GetResidentDrawUploadBytes() const;
	// Drop the view's RIDs after all consumers have finished recording.
	void Release(View &out_stView);

private:
	struct ResidentSlot
	{
		ResidentBounds stBounds;
		uint32_t bValid = 0;
	};

	GpuSceneCullShaderRD stCullShader;
	RID ridCullVersion;
	RID arrCullPipelines[4];
	GpuSceneHzbShaderRD stHZBShader;
	RID ridHZBVersion;
	RID ridHZBPipeline;
	RID ridHZBSampler;
	uint64_t nHZBEpoch = 0;
	RID ridResidentBounds;
	RID ridResidentDrawRows;
	LocalVector<ResidentSlot> arrResidentSlots;
	uint32_t nResidentSlotCount = 0;
	uint32_t nResidentCapacity = 0;
	uint64_t nResidentUploadBytes = 0;
	bool bResidentReady = false;
	uint32_t nResidentDrawCapacityBytes = 0;
	uint64_t nResidentDrawUploadBytes = 0;
	bool bResidentDrawReady = false;

	static bool ValidateView(uint32_t nCandidateCount, uint64_t nCandidateBytes,
							 const LocalVector<Batch> &arrBatches, const View &stView);
	bool EnsurePipeline(uint32_t nVariant);
	bool EnsureHZBPipeline();
	bool EnsureHZBTexture(HZBCache &stCache, const Size2i &vBaseSize, uint32_t nLevels);
	RID CreateHZBReduceSet(RID ridSource, RID ridDestination);
	bool UploadResidentRange(uint32_t nFirst, uint32_t nEnd);
	bool RecordCull(Span<uint8_t> arrCandidateBytes, uint32_t nCandidateCount, const LocalVector<Batch> &arrBatches,
					const Frustum &stFrustum, bool bResident, View &out_stView, const HZBView *pHZB);
	bool UploadCpu(const LocalVector<Candidate> &arrCandidates, const LocalVector<Batch> &arrBatches,
				   const Frustum &stFrustum, bool bCullOnCpu, View &out_stView);
};

} // namespace RendererRD
