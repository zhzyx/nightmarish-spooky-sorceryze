/**************************************************************************/
/*  MultiMeshLOD.cpp                                                      */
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
#include "servers/rendering/renderer_rd/storage_rd/material_storage.h"
#include "servers/rendering/renderer_rd/storage_rd/mesh_storage.h"

using namespace RendererSceneRenderImplementation;

namespace
{
struct MultiMeshLODParams
{
	float arrOwnerRows[12];
	float arrCenterBias[4];
	float arrExtentThreshold[4];
	float arrCameraMultiplier[4];
	uint32_t nCount;
	uint32_t nStride;
	uint32_t nFirstCommand;
	uint32_t nFirstRow;
	uint32_t nTransformOffset;
	uint32_t nLevels;
	uint32_t nFlags;
	uint32_t nPhase;
};
static_assert(sizeof(MultiMeshLODParams) == 128);

enum MultiMeshCullFlags : uint32_t
{
	MULTIMESH_ORTHOGONAL = 1u,
	MULTIMESH_CULL_DISTANCE = 2u,
	MULTIMESH_CULL_FRUSTUM = 4u,
	MULTIMESH_CULL_HZB = 8u,
};

struct MultiMeshCullParams
{
	float arrPlanes[6][4];
	float arrCameraDistance[4];
};
static_assert(sizeof(MultiMeshCullParams) == 112);

void ReportMultiMeshLOD(const PackedByteArray &arrArgs)
{
	String strCounts;
	for (int64_t i = 0; i + RendererRD::GPUSceneRD::INDIRECT_STRIDE_BYTES <= arrArgs.size(); i += RendererRD::GPUSceneRD::INDIRECT_STRIDE_BYTES)
	{
		strCounts += (i ? "," : "") + itos(decode_uint32(arrArgs.ptr() + i + 4));
	}
	print_line("MultiMesh GPU LOD counts=" + strCounts);
}
} // namespace

RenderForwardClustered::MultiMeshLODView::~MultiMeshLODView()
{
	RD *pDevice = RD::get_singleton();
	for (RID ridBuffer : arrDepthBatchBuffers)
	{
		pDevice->free_rid(ridBuffer);
	}
	if (ridRows.is_valid())
	{
		pDevice->free_rid(ridRows);
	}
	if (ridArguments.is_valid())
	{
		pDevice->free_rid(ridArguments);
	}
}

void RenderForwardClustered::PrepareMultiMeshLOD(Span<GeometryInstanceSurfaceDataCache *> arrSurfaces, const Vector3 &vCamera, bool bOrthogonal,
												 float fMultiplier, float fThreshold, MultiMeshLODView &out_stPlan,
												 const RenderSceneDataRD *pCullView, const RenderElementInfo *pElementInfo,
												 const RendererRD::GPUSceneRD::HZBView *pHZB)
{
	RendererRD::MeshStorage *pMeshes = RendererRD::MeshStorage::get_singleton();
	RD *pDevice = RD::get_singleton();
	MultiMeshCullParams stCullParams{};
	uint32_t nViewFlags = 0;
	RID ridHZBSampler;
	RID ridHZBTexture;
	RID ridHZBParams;
#ifndef REAL_T_IS_DOUBLE
	if (bMultiMeshCulling && pCullView)
	{
		const Vector3 vCullCamera = pCullView->cam_transform.origin;
		if (vCullCamera.is_finite())
		{
			stCullParams.arrCameraDistance[0] = vCullCamera.x;
			stCullParams.arrCameraDistance[1] = vCullCamera.y;
			stCullParams.arrCameraDistance[2] = vCullCamera.z;
			if (Math::is_finite(fMultiMeshCullDistance) && fMultiMeshCullDistance > 0.0f)
			{
				stCullParams.arrCameraDistance[3] = fMultiMeshCullDistance;
				nViewFlags |= MULTIMESH_CULL_DISTANCE;
			}
		}
		const Basis &stCameraBasis = pCullView->cam_transform.basis;
		if (vCullCamera.is_finite() && stCameraBasis.is_finite() && stCameraBasis.is_orthonormal() &&
			pCullView->taa_jitter == Vector2())
		{
			const Vector<Plane> arrPlanes = pCullView->cam_projection.get_projection_planes(pCullView->cam_transform);
			bool bValidPlanes = arrPlanes.size() == 6;
			for (int32_t nPlane = 0; bValidPlanes && nPlane < arrPlanes.size(); ++nPlane)
			{
				const Plane &stPlane = arrPlanes[nPlane];
				bValidPlanes = stPlane.normal.is_finite() && !stPlane.normal.is_zero_approx() && Math::is_finite(stPlane.d);
				stCullParams.arrPlanes[nPlane][0] = -stPlane.normal.x;
				stCullParams.arrPlanes[nPlane][1] = -stPlane.normal.y;
				stCullParams.arrPlanes[nPlane][2] = -stPlane.normal.z;
				stCullParams.arrPlanes[nPlane][3] = stPlane.d;
			}
			if (bValidPlanes)
			{
				nViewFlags |= MULTIMESH_CULL_FRUSTUM;
			}
		}
	}
#endif
	const bool bHZBAvailable = pHZB && stGPUScene.GetHZBBindings(*pHZB, ridHZBSampler, ridHZBTexture, ridHZBParams);
	struct Job
	{
		GeometryInstanceSurfaceDataCache *pSurface;
		MultiMeshLODDraw stDraw;
		RID ridTransforms;
		AABB stBounds;
		uint32_t nFlags;
		bool bHZBCandidate;
	};
	LocalVector<Job> arrJobs;
	LocalVector<uint32_t> arrArgs;
	LocalVector<float> arrEdges;
	uint32_t nRows = 0;
	uint32_t nScratchWords = 0;
	const uint64_t nMaxGroups = pDevice->limit_get(RD::LIMIT_MAX_COMPUTE_WORKGROUP_COUNT_X);
	// Bound per-view transient storage. Oversized draws retain the ordinary MultiMesh path.
	constexpr uint64_t MAX_WORDS = 16 * 1024 * 1024;
	for (uint32_t nElement = 0; nElement < arrSurfaces.size(); ++nElement)
	{
		GeometryInstanceSurfaceDataCache *pSurface = arrSurfaces[nElement];
		const GeometryInstanceForwardClustered &stOwner = *pSurface->owner;
		if (stOwner.data->base_type != RSE::INSTANCE_MULTIMESH || stOwner.instance_count == 0 ||
			(stOwner.base_flags & (INSTANCE_DATA_FLAG_MULTIMESH_INDIRECT | INSTANCE_DATA_FLAG_MULTIMESH_FORMAT_2D)) ||
			(pSurface->flags & (GeometryInstanceSurfaceDataCache::FLAG_PASS_ALPHA | GeometryInstanceSurfaceDataCache::FLAG_USES_STENCIL | GeometryInstanceSurfaceDataCache::FLAG_DEFERRED_MATERIAL_CHAIN)) ||
			pSurface->primitive != RSE::PRIMITIVE_TRIANGLES || pSurface->shader->uses_point_size || !pSurface->surface)
		{
			continue;
		}
		const uint32_t nSurfaceLODs = pMeshes->GetSurfaceLODCount(pSurface->surface);
		const bool bSelectLOD = bMultiMeshLOD && fThreshold > 0.0f && nSurfaceLODs > 0;
		const RID ridMesh = pMeshes->multimesh_get_mesh(stOwner.data->base);
		const AABB stBounds = pMeshes->mesh_get_aabb(ridMesh);
		uint32_t nFlags = bOrthogonal ? MULTIMESH_ORTHOGONAL : 0u;
		bool bHZBCandidate = false;
		constexpr uint64_t UNSUPPORTED_CULL_FORMAT = RSE::ARRAY_FLAG_COMPRESS_ATTRIBUTES | RSE::ARRAY_FLAG_USE_DYNAMIC_UPDATE |
				RSE::ARRAY_FLAG_USE_STORAGE_BUFFER | RSE::ARRAY_FLAG_USES_EMPTY_VERTEX_ARRAY |
				RSE::ARRAY_FLAG_USE_2D_VERTICES | RSE::ARRAY_FORMAT_BONES | RSE::ARRAY_FORMAT_WEIGHTS;
		if (nViewFlags && stOwner.bAllowSurfaceCulling &&
			stOwner.store_transform_cache && stOwner.mesh_instance.is_null() && stOwner.data->skeleton.is_null() &&
			pSurface->shader->bGPUSceneSurface && pSurface->shader_shadow->bGPUSceneSurface &&
			pMeshes->HasCurrentSurfaceBounds(pSurface->surface) &&
			!(pMeshes->mesh_surface_get_format(pSurface->surface) & UNSUPPORTED_CULL_FORMAT) &&
			pMeshes->mesh_get_blend_shape_count(ridMesh) == 0 && pMeshes->mesh_get_custom_aabb(ridMesh) == AABB() &&
			pMeshes->_multimesh_get_custom_aabb(stOwner.data->base) == AABB() && stBounds.is_finite() &&
			stBounds.size.x >= 0 && stBounds.size.y >= 0 && stBounds.size.z >= 0 &&
			stBounds.encloses(pMeshes->mesh_surface_get_aabb(pSurface->surface)))
		{
			nFlags |= nViewFlags;
			bHZBCandidate = (nFlags & MULTIMESH_CULL_FRUSTUM) != 0 && stOwner.bAllowInstanceOcclusion &&
					HasCertifiedHZBBounds(*pSurface, stBounds);
			if (bHZBCandidate && bHZBAvailable)
			{
				nFlags |= MULTIMESH_CULL_HZB;
			}
		}
		if (!bSelectLOD && ((nFlags & ~MULTIMESH_ORTHOGONAL) == 0 || !pElementInfo || pSurface->surface_shadow != pSurface->surface))
		{
			continue;
		}
		const uint32_t nFirstLOD = bSelectLOD ? 0 : pElementInfo[nElement].lod_index;
		if (nFirstLOD > nSurfaceLODs)
		{
			continue;
		}
		const bool bIndexed = pMeshes->mesh_surface_get_index_array(pSurface->surface, nFirstLOD).is_valid();
		if (!bIndexed && (bSelectLOD || nFirstLOD != 0 || pMeshes->GetSurfaceIndexCount(pSurface->surface, 0) != 0))
		{
			continue;
		}
		const uint32_t nCount = stOwner.instance_count;
		const uint32_t nLevels = bSelectLOD ? 1 + nSurfaceLODs : 1;
		const uint64_t nTiles = (uint64_t(nCount) + 63) / 64;
		const uint64_t nNewRows = uint64_t(nLevels) + nCount;
		const uint64_t nScratch = uint64_t(nCount) * 2 + nTiles * nLevels;
		if (nNewRows + nRows > MAX_WORDS || nScratch > MAX_WORDS || nTiles > nMaxGroups ||
			(uint64_t(nLevels) + arrEdges.size()) * 5 > MAX_WORDS)
		{
			continue;
		}
		uint64_t nRevision;
		RID ridTransforms = pMeshes->GetMultiMeshRenderBuffer(stOwner.data->base, nRevision);
		if (!ridTransforms.is_valid())
		{
			continue;
		}
		MultiMeshLODDraw stDraw{ arrEdges.size(), nRows, nCount, nLevels, nFirstLOD, bIndexed };
		for (uint32_t nLevel = 0; nLevel < nLevels; ++nLevel)
		{
			arrEdges.push_back(nLevel ? pMeshes->GetSurfaceLODEdge(pSurface->surface, nLevel) : 0.0f);
			arrArgs.push_back(bIndexed ? pMeshes->GetSurfaceIndexCount(pSurface->surface, nFirstLOD + nLevel) : pMeshes->mesh_surface_get_vertex_count(pSurface->surface));
			for (uint32_t nWord = 1; nWord < 5; ++nWord)
			{
				arrArgs.push_back(0);
			}
		}
		arrJobs.push_back({ pSurface, stDraw, ridTransforms, stBounds, nFlags, bHZBCandidate });
		nRows += uint32_t(nNewRows);
		nScratchWords = MAX(nScratchWords, uint32_t(nScratch));
	}
	if (arrJobs.is_empty())
	{
		return;
	}
	if (ridMultiMeshLODVersion.is_null())
	{
		stMultiMeshLODShader.initialize(Vector<String>{ String(), String("#define INSTANCE_CULL\n"),
														String("#define INSTANCE_CULL\n#define HZB_CULL\n") });
		ridMultiMeshLODVersion = stMultiMeshLODShader.version_create();
	}
	const Span<uint8_t> arrCullParams(reinterpret_cast<const uint8_t *>(&stCullParams), sizeof(stCullParams));
	const RID ridCullParams = nViewFlags ? pDevice->uniform_buffer_create(sizeof(stCullParams), arrCullParams) : RID();
	const RID ridEdges = pDevice->storage_buffer_create(arrEdges.size() * sizeof(float), arrEdges.span().reinterpret<uint8_t>());
	const RID ridScratch = pDevice->storage_buffer_create(nScratchWords * sizeof(uint32_t));
	out_stPlan.ridRows = pDevice->storage_buffer_create(nRows * sizeof(uint32_t));
	out_stPlan.ridArguments = pDevice->storage_buffer_create(arrArgs.size() * sizeof(uint32_t), arrArgs.span().reinterpret<uint8_t>(), RD::STORAGE_BUFFER_USAGE_DISPATCH_INDIRECT);
	if (ridEdges.is_valid() && ridScratch.is_valid() && out_stPlan.ridRows.is_valid() && out_stPlan.ridArguments.is_valid())
	{
		for (const Job &stJob : arrJobs)
		{
			uint32_t nFlags = stJob.nFlags;
			if (!ridCullParams.is_valid())
			{
				nFlags &= MULTIMESH_ORTHOGONAL;
			}
			if (stJob.stDraw.nLevels == 1 && (nFlags & ~MULTIMESH_ORTHOGONAL) == 0)
			{
				continue;
			}
			const uint32_t nVariant = (nFlags & MULTIMESH_CULL_HZB) != 0 ? 2 : ((nFlags & ~MULTIMESH_ORTHOGONAL) != 0 ? 1 : 0);
			const RID ridShader = stMultiMeshLODShader.version_get_shader(ridMultiMeshLODVersion, nVariant);
			if (!ridShader.is_valid())
			{
				continue;
			}
			RID &ridPipeline = arrMultiMeshLODPipelines[nVariant];
			if (!ridPipeline.is_valid())
			{
				ridPipeline = pDevice->compute_pipeline_create(ridShader);
			}
			if (!ridPipeline.is_valid())
			{
				continue;
			}
			Vector<RD::Uniform> arrUniforms{
				RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 0, stJob.ridTransforms),
				RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 1, ridEdges),
				RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 2, out_stPlan.ridRows),
				RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 3, out_stPlan.ridArguments),
				RD::Uniform(RD::UNIFORM_TYPE_STORAGE_BUFFER, 4, ridScratch),
			};
			if (nVariant == 2)
			{
				arrUniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 5, { ridHZBSampler, ridHZBTexture }));
				arrUniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 6, ridHZBParams));
			}
			if (nVariant != 0)
			{
				arrUniforms.push_back(RD::Uniform(RD::UNIFORM_TYPE_UNIFORM_BUFFER, 7, ridCullParams));
			}
			const RID ridSet = pDevice->uniform_set_create(arrUniforms, ridShader, 0);
			if (!ridSet.is_valid())
			{
				continue;
			}
			const GeometryInstanceForwardClustered &stOwner = *stJob.pSurface->owner;
			const RID ridMultiMesh = stOwner.data->base;
			const Vector3 vCenter = stJob.stBounds.get_center();
			const Vector3 vExtent = stJob.stBounds.size * 0.5f;
			MultiMeshLODParams stParams{};
			RendererRD::MaterialStorage::store_transform_transposed_3x4(stOwner.transform, stParams.arrOwnerRows);
			for (uint32_t i = 0; i < 3; ++i)
			{
				stParams.arrCenterBias[i] = vCenter[i];
				stParams.arrExtentThreshold[i] = vExtent[i];
				stParams.arrCameraMultiplier[i] = vCamera[i];
			}
			stParams.arrCenterBias[3] = stOwner.lod_bias;
			stParams.arrExtentThreshold[3] = fThreshold;
			stParams.arrCameraMultiplier[3] = fMultiplier;
			stParams.nCount = stJob.stDraw.nInstances;
			stParams.nStride = 3 + int(pMeshes->multimesh_uses_colors(ridMultiMesh)) + int(pMeshes->multimesh_uses_custom_data(ridMultiMesh));
			stParams.nFirstCommand = stJob.stDraw.nFirstCommand;
			stParams.nFirstRow = stJob.stDraw.nFirstRow;
			uint32_t nPreviousOffset;
			pMeshes->_multimesh_get_motion_vectors_offsets(ridMultiMesh, stParams.nTransformOffset, nPreviousOffset);
			stParams.nLevels = stJob.stDraw.nLevels;
			stParams.nFlags = nFlags;
			const RD::ComputeListID nList = pDevice->compute_list_begin();
			if (nList != RD::INVALID_ID)
			{
				pDevice->compute_list_bind_compute_pipeline(nList, ridPipeline);
				pDevice->compute_list_bind_uniform_set(nList, ridSet, 0);
				for (stParams.nPhase = 0; stParams.nPhase < 3; ++stParams.nPhase)
				{
					if (stParams.nPhase)
					{
						pDevice->compute_list_add_barrier(nList);
					}
					pDevice->compute_list_set_push_constant(nList, &stParams, sizeof(stParams));
					pDevice->compute_list_dispatch_threads(nList, stParams.nPhase == 1 ? stParams.nLevels : stParams.nCount, 1, 1);
				}
				pDevice->compute_list_end();
				out_stPlan.mapDraws.insert(stJob.pSurface, stJob.stDraw);
				out_stPlan.bHasHZBCandidates |= stJob.bHZBCandidate && (pHZB ? nVariant == 2 : nVariant != 0);
			}
			pDevice->free_rid(ridSet);
		}
		if (bVerifyGPUScene)
		{
			pDevice->buffer_get_data_async(out_stPlan.ridArguments, callable_mp_static(&ReportMultiMeshLOD));
		}
	}
	if (ridCullParams.is_valid())
	{
		pDevice->free_rid(ridCullParams);
	}
	if (ridEdges.is_valid())
	{
		pDevice->free_rid(ridEdges);
	}
	if (ridScratch.is_valid())
	{
		pDevice->free_rid(ridScratch);
	}
}
