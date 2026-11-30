/**************************************************************************/
/*  MultiMeshBatch.cpp                                                    */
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

#include "core/io/marshalls.h"
#include "core/object/callable_mp.h"
#include "servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.h"
#include "servers/rendering/renderer_rd/storage_rd/mesh_storage.h"

using namespace RendererSceneRenderImplementation;

namespace
{
void ReportMultiMeshBatchCounts(const PackedByteArray &arrArguments, int nPass)
{
	String strCounts;
	for (int64_t i = 0; i < arrArguments.size(); i += RendererRD::GPUSceneRD::INDIRECT_STRIDE_BYTES)
	{
		strCounts += (i ? "," : "") + itos(decode_uint32(arrArguments.ptr() + i + 4));
	}
	print_line(vformat("MultiMesh batch GPU pass=%d counts=%s", nPass, strCounts));
}
} // namespace

RenderForwardClustered::MultiMeshBatchView::~MultiMeshBatchView()
{
	// Freeing the buffers also releases their dependent descriptor sets.
	for (RID ridBuffer : arrBuffers)
	{
		RD::get_singleton()->free_rid(ridBuffer);
	}
}

void RenderForwardClustered::PrepareMultiMeshBatches(const RenderListParameters &stParams, MultiMeshBatchView &out_stView)
{
	RendererRD::MeshStorage *pMeshes = RendererRD::MeshStorage::get_singleton();
	uint32_t nBudget = 16 * 1024 * 1024;
	const auto IsEligible = [&](uint32_t i)
	{
		const GeometryInstanceSurfaceDataCache &stSurface = *stParams.elements[i];
		const GeometryInstanceForwardClustered &stOwner = *stSurface.owner;
		constexpr uint32_t EXCLUDED = GeometryInstanceSurfaceDataCache::FLAG_PASS_ALPHA | GeometryInstanceSurfaceDataCache::FLAG_USES_STENCIL |
				GeometryInstanceSurfaceDataCache::FLAG_DEFERRED_MATERIAL_CHAIN | GeometryInstanceSurfaceDataCache::FLAG_USES_PARTICLE_TRAILS;
		return stOwner.data->base_type == RSE::INSTANCE_MULTIMESH && stOwner.instance_count > 0 &&
				!(stOwner.base_flags & (INSTANCE_DATA_FLAG_MULTIMESH_INDIRECT | INSTANCE_DATA_FLAG_MULTIMESH_FORMAT_2D)) &&
				!(stSurface.flags & EXCLUDED) && stSurface.surface && stSurface.primitive == RSE::PRIMITIVE_TRIANGLES &&
				!stSurface.shader->uses_point_size && !stSurface.shader_shadow->uses_point_size &&
				stOwner.mesh_instance.is_null() && stOwner.data->skeleton.is_null() && stOwner.data->material_overlay.is_null() &&
				stParams.element_info[i].repeat == 1 && (stParams.pass_mode != PASS_MODE_COLOR || ColorDrawIncludes(stSurface, stParams.color_pass_flags));
	};
	const auto GetLOD = [&](const GeometryInstanceSurfaceDataCache *pSurface) -> const MultiMeshLODDraw *
	{
		return stParams.pMultiMeshLOD ? stParams.pMultiMeshLOD->mapDraws.getptr(pSurface) : nullptr;
	};
	const auto HasBounds = [&](const GeometryInstanceSurfaceDataCache &stSurface)
	{
		const GeometryInstanceForwardClustered &stOwner = *stSurface.owner;
		const RID ridMesh = pMeshes->multimesh_get_mesh(stOwner.data->base);
		uint64_t nRevision = 0;
		pMeshes->GetMultiMeshRenderBuffer(stOwner.data->base, nRevision);
		constexpr uint64_t UNSUPPORTED_BOUNDS = RSE::ARRAY_FLAG_COMPRESS_ATTRIBUTES | RSE::ARRAY_FLAG_USE_DYNAMIC_UPDATE |
				RSE::ARRAY_FLAG_USE_STORAGE_BUFFER | RSE::ARRAY_FLAG_USES_EMPTY_VERTEX_ARRAY | RSE::ARRAY_FORMAT_BONES | RSE::ARRAY_FORMAT_WEIGHTS;
		return nRevision != 0 && !(pMeshes->mesh_surface_get_format(stSurface.surface) & UNSUPPORTED_BOUNDS) &&
				stOwner.transformed_aabb.is_finite() && stOwner.bAllowSurfaceCulling && stOwner.store_transform_cache &&
				stSurface.shader->bGPUSceneSurface && stSurface.shader_shadow->bGPUSceneSurface && pMeshes->HasCurrentSurfaceBounds(stSurface.surface) &&
				pMeshes->mesh_get_custom_aabb(ridMesh) == AABB() && pMeshes->_multimesh_get_custom_aabb(stOwner.data->base) == AABB();
	};

	for (uint32_t i = 0; i + 1 < uint32_t(stParams.element_count) && nBudget;)
	{
		if (!IsEligible(i))
		{
			++i;
			continue;
		}
		const GeometryInstanceSurfaceDataCache &stFirst = *stParams.elements[i];
		const MultiMeshLODDraw *pLOD = GetLOD(&stFirst);
		const bool bReordersLevels = pLOD && pLOD->nLevels > 1;
		// A GPU LOD plan binds its own index arrays. The CPU's coarse owner LOD no longer selects a draw.
		const uint32_t nElementMask = pLOD ? ~uint32_t(0xff) : UINT32_MAX;
		if (bReordersLevels && !HasBounds(stFirst))
		{
			++i;
			continue;
		}
		uint32_t nOwners = 1;
		for (; nOwners < 64 && i + nOwners < uint32_t(stParams.element_count); ++nOwners)
		{
			const uint32_t j = i + nOwners;
			const GeometryInstanceSurfaceDataCache &stNext = *stParams.elements[j];
			if (!IsEligible(j) || stFirst.surface != stNext.surface || stFirst.surface_shadow != stNext.surface_shadow ||
				stFirst.material != stNext.material || stFirst.shader != stNext.shader || stFirst.shader_shadow != stNext.shader_shadow ||
				stFirst.material_uniform_set != stNext.material_uniform_set || stFirst.material_uniform_set_shadow != stNext.material_uniform_set_shadow ||
				stFirst.flags != stNext.flags || stFirst.color_pass_inclusion_mask != stNext.color_pass_inclusion_mask ||
				stFirst.owner->base_flags != stNext.owner->base_flags || stFirst.owner->mirror != stNext.owner->mirror ||
				((stParams.element_info[i].value ^ stParams.element_info[j].value) & nElementMask) != 0)
			{
				break;
			}
			const MultiMeshLODDraw *pNext = GetLOD(&stNext);
			if (bool(pLOD) != bool(pNext) || (pLOD && (pLOD->nFirstLOD != pNext->nFirstLOD || pLOD->nLevels != pNext->nLevels || pLOD->bIndexed != pNext->bIndexed)))
			{
				break;
			}
			// LOD-major submission can reorder coplanar instances from different owners.
			if (bReordersLevels)
			{
				bool bDisjoint = HasBounds(stNext);
				for (uint32_t k = 0; bDisjoint && k < nOwners; ++k)
				{
					bDisjoint = !stNext.owner->transformed_aabb.intersects_inclusive(stParams.elements[i + k]->owner->transformed_aabb);
				}
				if (!bDisjoint)
				{
					break;
				}
			}
		}
		if (nOwners >= 2)
		{
			BuildMultiMeshBatch(stParams, i, nOwners, nBudget, out_stView);
		}
		i += nOwners;
	}
}

void RenderForwardClustered::BuildMultiMeshBatch(const RenderListParameters &stParams, uint32_t nStart, uint32_t nOwners, uint32_t &out_nBudget, MultiMeshBatchView &out_stView)
{
	RD *pDevice = RD::get_singleton();
	RendererRD::MeshStorage *pMeshes = RendererRD::MeshStorage::get_singleton();
	const GeometryInstanceSurfaceDataCache &stFirst = *stParams.elements[nStart];
	const MultiMeshLODDraw *pLOD = stParams.pMultiMeshLOD ? stParams.pMultiMeshLOD->mapDraws.getptr(&stFirst) : nullptr;
	const uint32_t nStride = 3 + int(bool(stFirst.owner->base_flags & INSTANCE_DATA_FLAG_MULTIMESH_HAS_COLOR)) +
			int(bool(stFirst.owner->base_flags & INSTANCE_DATA_FLAG_MULTIMESH_HAS_CUSTOM_DATA));
	const uint32_t nLevels = pLOD ? pLOD->nLevels : 1;
	struct OwnerEntry
	{
		uint32_t nEndOrCommand;
		uint32_t nFirstInstance;
		uint32_t nTransformBase;
		uint32_t nVisibleRow;
	};
	static_assert(sizeof(OwnerEntry) == 16);
	const uint64_t nRequestedHeader = uint64_t(nOwners) * nLevels * sizeof(OwnerEntry);
	if (nRequestedHeader >= out_nBudget)
	{
		return;
	}
	LocalVector<OwnerEntry> arrTable;
	arrTable.resize(nOwners * nLevels);
	const uint32_t nHeaderBytes = uint32_t(nRequestedHeader);
	uint64_t nBytes = nHeaderBytes;
	Vector<MultiMeshBatchSource> arrSources;
	arrSources.resize(nOwners);
	MultiMeshBatchSource *pSources = arrSources.ptrw();
	bool bCacheable = true;
	uint32_t nInstances = 0;
	for (uint32_t i = 0; i < nOwners; ++i)
	{
		const GeometryInstanceSurfaceDataCache *pSurface = stParams.elements[nStart + i];
		const MultiMeshLODDraw *pMember = pLOD ? stParams.pMultiMeshLOD->mapDraws.getptr(pSurface) : nullptr;
		const uint32_t nTransformBase = uint32_t(nBytes / 16);
		nBytes += uint64_t(pSurface->owner->instance_count) * nStride * 16;
		if (nBytes > out_nBudget)
		{
			return;
		}
		MultiMeshBatchSource &stSource = pSources[i];
		const RID ridOwner = pSurface->owner->data->base;
		stSource.ridBuffer = pMeshes->GetMultiMeshRenderBuffer(ridOwner, stSource.nRevision);
		stSource.nInstances = pSurface->owner->instance_count;
		uint32_t nPrevious;
		pMeshes->_multimesh_get_motion_vectors_offsets(ridOwner, stSource.nCurrentOffset, nPrevious);
		if (stSource.ridBuffer.is_null())
		{
			return;
		}
		bCacheable &= stSource.nRevision != 0;
		nInstances += stSource.nInstances;
		for (uint32_t nLevel = 0; nLevel < nLevels; ++nLevel)
		{
			arrTable[nLevel * nOwners + i] = { pMember ? pMember->nFirstCommand + nLevel : nInstances,
											   nInstances - stSource.nInstances, nTransformBase, pMember ? pMember->nFirstRow + nLevel : UINT32_MAX };
		}
	}
	// Matching surface commands matters for separate surfaces sharing the same transform sources.
	// The view owns the visibility plan. A refined HZB plan has a separate cache.
	const bool bSaveDepth = pLOD && bCacheable && stParams.pass_mode != PASS_MODE_COLOR && stParams.pass_mode != PASS_MODE_SHADOW;
	if (pLOD && bCacheable && stParams.pass_mode == PASS_MODE_COLOR)
	{
		const MultiMeshDepthBatch *pDepth = stParams.pMultiMeshLOD->mapDepthBatches.getptr(&stFirst);
		if (pDepth && pDepth->arrSources == arrSources && pDevice->uniform_set_is_valid(pDepth->stDraw.ridTransformsSet))
		{
			bool bSameCommands = true;
			for (uint32_t i = 0; i < nOwners && bSameCommands; ++i)
			{
				bSameCommands = pDepth->arrFirstCommands[i] == arrTable[i].nEndOrCommand;
			}
			if (bSameCommands)
			{
				out_stView.mapDraws.insert(nStart, pDepth->stDraw);
				if (bVerifyGPUScene)
				{
					print_line(vformat("MultiMesh batch reuse=depth pass=%d owners=%d", int(stParams.pass_mode), nOwners));
					pDevice->buffer_get_data_async(pDepth->stDraw.ridArguments, callable_mp_static(&ReportMultiMeshBatchCounts).bind(int(stParams.pass_mode)));
				}
				return;
			}
		}
	}

	constexpr uint32_t CACHE_SIZE = std::extent_v<decltype(arrMultiMeshBatchCache)>;
	uint32_t nSlot = pSources[0].ridBuffer.hash() % CACHE_SIZE;
	bCacheable &= nBytes <= 256 * 1024;
	if (bCacheable)
	{
		// Keep small static groups resident when two first-owner RIDs hash to the same slot.
		for (uint32_t i = 0; i < CACHE_SIZE; ++i)
		{
			const uint32_t nProbe = (nSlot + i) % CACHE_SIZE;
			const MultiMeshBatchCache &stEntry = arrMultiMeshBatchCache[nProbe];
			if (stEntry.arrSources.is_empty() || stEntry.arrSources[0].ridBuffer == pSources[0].ridBuffer)
			{
				nSlot = nProbe;
				break;
			}
		}
	}
	MultiMeshBatchCache &stCache = arrMultiMeshBatchCache[nSlot];
	const bool bSameSources = bCacheable && stCache.arrSources == arrSources;
	if (bSameSources && !pLOD && pDevice->uniform_set_is_valid(stCache.ridDirectSet))
	{
		if (bVerifyGPUScene)
		{
			print_line(vformat("MultiMesh batch reuse=direct pass=%d owners=%d", int(stParams.pass_mode), nOwners));
		}
		out_stView.mapDraws.insert(nStart, { stCache.ridDirectSet, RID(), nOwners, nInstances });
		return;
	}

	RID ridAtlas = pDevice->storage_buffer_create(uint32_t(nBytes));
	if (ridAtlas.is_null())
	{
		return;
	}
	out_nBudget -= uint32_t(nBytes);
	out_stView.arrBuffers.push_back(ridAtlas);
	if (pDevice->buffer_update(ridAtlas, 0, arrTable.size() * sizeof(OwnerEntry), arrTable.ptr()) != OK)
	{
		return;
	}
	if (bSameSources)
	{
		// Visibility and LOD are per view. Only the immutable transform/color/custom payload is reusable.
		if (pDevice->buffer_copy(stCache.ridAtlas, ridAtlas, stCache.nHeaderBytes, nHeaderBytes, uint32_t(nBytes) - nHeaderBytes) != OK)
		{
			return;
		}
		if (bVerifyGPUScene)
		{
			print_line(vformat("MultiMesh batch reuse=payload pass=%d owners=%d", int(stParams.pass_mode), nOwners));
		}
	}
	else
	{
		for (uint32_t i = 0; i < nOwners; ++i)
		{
			const MultiMeshBatchSource &stSource = pSources[i];
			const uint64_t nSourceOffset = uint64_t(stSource.nCurrentOffset) * nStride * 16;
			const uint32_t nCopyBytes = stSource.nInstances * nStride * 16;
			if (nSourceOffset + nCopyBytes > UINT32_MAX || pDevice->buffer_copy(stSource.ridBuffer, ridAtlas, uint32_t(nSourceOffset), arrTable[i].nTransformBase * 16, nCopyBytes) != OK)
			{
				return;
			}
		}
	}
	const RID ridTransformsSet = pDevice->uniform_set_create(Vector<RD::Uniform>{ RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 0, ridAtlas) },
															 scene_shader.get_default_shader_rd(), TRANSFORMS_UNIFORM_SET);
	if (ridTransformsSet.is_null())
	{
		return;
	}
	RID ridArguments;
	if (pLOD)
	{
		if (ridMultiMeshBatchVersion.is_null())
		{
			stMultiMeshBatchShader.initialize(Vector<String>{ String() });
			ridMultiMeshBatchVersion = stMultiMeshBatchShader.version_create();
		}
		const RID ridShader = stMultiMeshBatchShader.version_get_shader(ridMultiMeshBatchVersion, 0);
		if (ridShader.is_null())
		{
			return;
		}
		if (ridMultiMeshBatchPipeline.is_null())
		{
			ridMultiMeshBatchPipeline = pDevice->compute_pipeline_create(ridShader);
		}
		if (ridMultiMeshBatchPipeline.is_null())
		{
			return;
		}
		LocalVector<uint32_t> arrArgs;
		arrArgs.resize_initialized(nLevels * 5);
		for (uint32_t nLevel = 0; nLevel < nLevels; ++nLevel)
		{
			arrArgs[nLevel * 5] = pLOD->bIndexed ? pMeshes->GetSurfaceIndexCount(stFirst.surface, pLOD->nFirstLOD + nLevel) : pMeshes->mesh_surface_get_vertex_count(stFirst.surface);
		}
		ridArguments = pDevice->storage_buffer_create(arrArgs.size() * 4, arrArgs.span().reinterpret<uint8_t>(), RD::STORAGE_BUFFER_USAGE_DISPATCH_INDIRECT);
		if (ridArguments.is_null())
		{
			return;
		}
		out_stView.arrBuffers.push_back(ridArguments);
		const Vector<RD::Uniform> arrUniforms{
			RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 0, ridAtlas),
			RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 1, stParams.pMultiMeshLOD->ridArguments),
			RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 2, stParams.pMultiMeshLOD->ridRows),
			RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 3, ridArguments),
		};
		const RID ridSet = pDevice->uniform_set_create(arrUniforms, ridShader, 0);
		if (ridSet.is_null())
		{
			return;
		}
		const RD::ComputeListID nList = pDevice->compute_list_begin();
		if (nList == RD::INVALID_ID)
		{
			return;
		}
		const uint32_t arrParams[] = { nOwners, nLevels };
		pDevice->compute_list_bind_compute_pipeline(nList, ridMultiMeshBatchPipeline);
		pDevice->compute_list_bind_uniform_set(nList, ridSet, 0);
		pDevice->compute_list_set_push_constant(nList, arrParams, sizeof(arrParams));
		pDevice->compute_list_dispatch_threads(nList, nLevels, 1, 1);
		pDevice->compute_list_end();
		if (bVerifyGPUScene)
		{
			pDevice->buffer_get_data_async(ridArguments, callable_mp_static(&ReportMultiMeshBatchCounts).bind(int(stParams.pass_mode)));
		}
	}
	if (bCacheable && (!bSameSources || !pLOD))
	{
		// Other groups prepared for this draw list may still reference the evicted entry.
		out_stView.arrBuffers.erase(ridAtlas);
		if (stCache.ridAtlas.is_valid())
		{
			out_stView.arrBuffers.push_back(stCache.ridAtlas);
		}
		stCache.arrSources = arrSources;
		stCache.ridAtlas = ridAtlas;
		stCache.ridDirectSet = pLOD ? RID() : ridTransformsSet;
		stCache.nHeaderBytes = nHeaderBytes;
	}
	const MultiMeshBatchDraw stDraw{ ridTransformsSet, ridArguments, nOwners, nInstances };
	if (bSaveDepth)
	{
		MultiMeshDepthBatch &stDepth = stParams.pMultiMeshLOD->mapDepthBatches[&stFirst];
		stDepth.stDraw = stDraw;
		stDepth.arrSources = arrSources;
		stDepth.arrFirstCommands.resize(nOwners);
		for (uint32_t i = 0; i < nOwners; ++i)
		{
			stDepth.arrFirstCommands[i] = arrTable[i].nEndOrCommand;
		}
		// A resident atlas can be evicted between passes. Its descriptor validity is checked on lookup.
		if (out_stView.arrBuffers.erase(ridAtlas))
		{
			stParams.pMultiMeshLOD->arrDepthBatchBuffers.push_back(ridAtlas);
		}
		out_stView.arrBuffers.erase(ridArguments);
		stParams.pMultiMeshLOD->arrDepthBatchBuffers.push_back(ridArguments);
	}
	out_stView.mapDraws.insert(nStart, stDraw);
}
