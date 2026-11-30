/**************************************************************************/
/*  GPUSceneHZBForward.cpp                                                */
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
#include "servers/rendering/renderer_rd/storage_rd/render_data_rd.h"
#include "servers/rendering/renderer_rd/storage_rd/render_scene_data_rd.h"
#include "servers/rendering/rendering_server_globals.h"

using namespace RendererSceneRenderImplementation;

namespace
{
bool WithinDomain(const Vector3 &vValue, float fLimit)
{
	const Vector3 vAbs = vValue.abs();
	return vValue.is_finite() && vAbs[vAbs.max_axis_index()] <= fLimit;
}

void ReportMultiMeshColorCounts(const PackedByteArray &arrArgs, bool bHZB)
{
	constexpr uint32_t STRIDE = RendererRD::GPUSceneRD::INDIRECT_STRIDE_BYTES;
	String strCounts;
	for (int64_t nOffset = 0; nOffset + STRIDE <= arrArgs.size(); nOffset += STRIDE)
	{
		strCounts += (nOffset ? "," : "") + itos(decode_uint32(arrArgs.ptr() + nOffset + sizeof(uint32_t)));
	}
	print_line(vformat("MultiMesh culling phase=%s counts=%s", bHZB ? "hzb" : "base", strCounts));
}

void ReportHZBArguments(const PackedByteArray &arrArgs, uint64_t nToken, bool bResident, bool bDraw, uint32_t nPrefixBatches, bool bActive)
{
	constexpr uint32_t STRIDE = RendererRD::GPUSceneRD::INDIRECT_STRIDE_BYTES;
	uint64_t nVisible = 0;
	uint64_t nPrefix = 0;
	for (int64_t nOffset = 0; nOffset + STRIDE <= arrArgs.size(); nOffset += STRIDE)
	{
		const uint32_t nCount = decode_uint32(arrArgs.ptr() + nOffset + sizeof(uint32_t));
		if (uint64_t(nOffset) / STRIDE < nPrefixBatches)
		{
			nPrefix += nCount;
			if (bDraw)
			{
				continue; // The fallback suffix shares the full frustum argument buffer.
			}
		}
		nVisible += nCount;
	}
	print_line(vformat("GPUScene HZB: token=%d route=%s phase=%s visible=%d prefix=%d active=%d",
					   nToken, bResident ? "B" : "A", bDraw ? "draw" : "frustum", nVisible, nPrefix, int(bActive)));
}
} // namespace

void RenderForwardClustered::VerifyMultiMeshColor(const MultiMeshLODView *pPlan, bool bHZB)
{
	if (bVerifyGPUScene && bMultiMeshCulling && pPlan && !pPlan->mapDraws.is_empty())
	{
		RD::get_singleton()->buffer_get_data_async(pPlan->ridArguments, callable_mp_static(&ReportMultiMeshColorCounts).bind(bHZB));
	}
}

bool RenderForwardClustered::MultiMeshLODView::HasSameDraws(const MultiMeshLODView &stOther) const
{
	if (mapDraws.size() != stOther.mapDraws.size())
	{
		return false;
	}
	for (const KeyValue<const GeometryInstanceSurfaceDataCache *, MultiMeshLODDraw> &stEntry : mapDraws)
	{
		const MultiMeshLODDraw *pOther = stOther.mapDraws.getptr(stEntry.key);
		if (!pOther || pOther->nInstances != stEntry.value.nInstances || pOther->nFirstLOD != stEntry.value.nFirstLOD ||
			pOther->nLevels != stEntry.value.nLevels || pOther->bIndexed != stEntry.value.bIndexed)
		{
			return false;
		}
	}
	return true;
}

bool RenderForwardClustered::HasCertifiedHZBBounds(const GeometryInstanceSurfaceDataCache &stSurface, const AABB &stLocal)
{
	const GeometryInstanceForwardClustered &stOwner = *stSurface.owner;
	if (!WithinDomain(stLocal.position, 32.0f) || !WithinDomain(stLocal.get_end(), 32.0f) ||
		!WithinDomain(stOwner.transform.origin, 512.0f) || stSurface.shader->uses_time ||
		(RendererRD::MeshStorage::get_singleton()->mesh_surface_get_format(stSurface.surface) & RSE::ARRAY_FLAG_COMPRESS_ATTRIBUTES))
	{
		return false;
	}
	for (int32_t nAxis = 0; nAxis < 3; ++nAxis)
	{
		if (!WithinDomain(stOwner.transform.basis.get_column(nAxis), 8.0f))
		{
			return false;
		}
	}
	return true;
}

bool RenderForwardClustered::DrawHZBColor(const HZBColorPass &stPass, const Vector<Color> &arrClear, const RenderDataRD &stView,
										  const RendererRD::MaterialStorage::Samplers &stSamplers, RenderListParameters &stParams, const LocalVector<GPUSceneDraw> &arrBaseDraws)
{
	using GPUScene = RendererRD::GPUSceneRD;
	const bool bResident = stParams.bUseResidentRows;
	const Ref<RenderSceneBuffersRD> refBuffers = stView.render_buffers;
	const Size2i vSize = refBuffers->get_internal_size();
	const RenderSceneDataRD &stCamera = *stView.scene_data;
	if (bGPUSceneCPUReference || (stParams.element_count < 2 && !stPass.bRefineMultiMesh) || (!bResident && !stPass.bPrepass) ||
		stCamera.cam_orthogonal || stView.compositor.is_valid() || !stCamera.cam_transform.basis.is_orthonormal() ||
		!WithinDomain(stCamera.cam_transform.origin, 512.0f) || refBuffers->has_texture(RB_SCOPE_VRS, RB_TEXTURE) ||
		(stView.render_region != Rect2i() && stView.render_region != Rect2i(Point2i(), vSize)) ||
		!mapRawTerrainInstances[RENDER_LIST_OPAQUE].is_empty())
	{
		return false;
	}

	RD *pDevice = RD::get_singleton();
	const RID ridDepth = refBuffers->get_depth_texture();
	const RID ridColor = refBuffers->get_internal_texture();
	if (!ridDepth.is_valid() || !ridColor.is_valid() || pDevice->texture_is_discardable(ridDepth) || pDevice->texture_is_discardable(ridColor))
	{
		return false;
	}
	// A later inverted or unconditional write could erase a depth value that we rely on.
	// Likewise the removal of a fragment with a streaming feedback side effect is observable.
	for (int32_t nIndex = 0; nIndex < stParams.element_count; ++nIndex)
	{
		const GeometryInstanceSurfaceDataCache &stSurface = *stParams.elements[nIndex];
		if (stSurface.shader->depth_test != SceneShaderForwardClustered::ShaderData::DEPTH_TEST_ENABLED ||
			!stSurface.shader->bGPUSceneSurface || (stSurface.flags & GeometryInstanceSurfaceDataCache::FLAG_USES_STENCIL) ||
			(stParams.use_material_feedback && stSurface.material->material_feedback_rid.is_valid()))
		{
			return false;
		}
	}

	const Ref<RenderBufferDataForwardClustered> refData = refBuffers->get_custom_data(RB_SCOPE_FORWARD_CLUSTERED);
	if (refData.is_null())
	{
		return false;
	}
	RenderListParameters stSuffix = stParams;
	const uint32_t nPrefixElements = bResident ? arrBaseDraws[0].nCount : 0u;
	if (bResident && (nPrefixElements == 0 || nPrefixElements >= uint32_t(stParams.element_count) || !arrBaseDraws[nPrefixElements].nCount))
	{
		return false;
	}
	const uint32_t nTokenPrefixBatches = bResident ? 1u : 0u;
	const uint64_t nToken = ++nHZBInvocation;
	if (bResident)
	{
		// The original full frustum plan and its pass set are valid before the first draw.
		// Only split at a complete GPU batch. Both spans retain their original source rows.
		RenderListParameters stPrefix = stParams;
		stPrefix.element_count = nPrefixElements;
		RENDER_TIMESTAMP("GPUScene HZB Prefix");
		_render_list_with_draw_list(&stPrefix, stPass.ridFramebuffer, stPass.eInitialFlags, arrClear, 0.0f, 0u, stView.render_region);
		stParams.nGPUSceneDrawsSubmitted += stPrefix.nGPUSceneDrawsSubmitted;

		stSuffix.elements += nPrefixElements;
		stSuffix.element_info += nPrefixElements;
		stSuffix.pGPUSceneDraws += nPrefixElements;
		stSuffix.element_offset += nPrefixElements;
		stSuffix.element_count -= nPrefixElements;
	}

	GPUScene::HZBView stHZB;
	GPUScene::View stCulled;
	MultiMeshLODView stColorLOD;
	bool bRefinedMultiMesh = false;
	LocalVector<GPUSceneDraw> arrCulledDraws;
	uint32_t nRuns = 0;
	bool bActive = false;
	RENDER_TIMESTAMP("GPUScene HZB Build");
	if (!(bResident && bHZBSplitOnly) && stGPUScene.BuildHZB(refData->stHZBCache, ridDepth, vSize, stCamera.cam_transform.affine_inverse(), stCamera.get_cam_projection(), stHZB))
	{
		RENDER_TIMESTAMP("GPUScene HZB Cull");
		if (stParams.ridGPUSceneArgs.is_valid() && PrepareGPUScene(stSuffix, stView, arrCulledDraws, stCulled, nRuns, bResident, &stHZB))
		{
			const RID ridSet = _setup_render_pass_uniform_set(RENDER_LIST_OPAQUE, &stView, false, stPass.ridRadiance, stSamplers,
															  stPass.nUniformBuffer, true, stCulled.ridRemap, bResident ? stGPUScene.GetResidentDrawRows() : RID(), stParams.pMultiMeshLOD ? stParams.pMultiMeshLOD->ridRows : RID());
			if (ridSet.is_valid() && pDevice->uniform_set_is_valid(ridSet))
			{
				stSuffix.pGPUSceneDraws = arrCulledDraws.ptr();
				stSuffix.render_pass_uniform_set = ridSet;
				stSuffix.ridGPUSceneArgs = stCulled.ridArguments;
				bActive = true;
			}
		}
		// Only the main color pass consumes this refinement. Its depth attachment
		// was written by this invocation's prepass and is loaded by this draw.
		if (stPass.bRefineMultiMesh && !bResident && stParams.pMultiMeshLOD)
		{
			PrepareMultiMeshLOD(Span<GeometryInstanceSurfaceDataCache *>(stSuffix.elements, stSuffix.element_count),
								stCamera.main_cam_transform.origin, stCamera.cam_orthogonal, stCamera.lod_distance_multiplier,
								stCamera.screen_mesh_lod_threshold, stColorLOD, &stCamera, stSuffix.element_info, &stHZB);
			if (stColorLOD.bHasHZBCandidates && stColorLOD.HasSameDraws(*stParams.pMultiMeshLOD))
			{
				const RID ridRemap = bActive ? stCulled.ridRemap : stPass.ridBaseRemap;
				const RID ridSet = _setup_render_pass_uniform_set(RENDER_LIST_OPAQUE, &stView, false, stPass.ridRadiance, stSamplers,
																  stPass.nUniformBuffer, true, ridRemap, RID(), stColorLOD.ridRows);
				if (ridSet.is_valid() && pDevice->uniform_set_is_valid(ridSet))
				{
					stSuffix.pMultiMeshLOD = &stColorLOD;
					stSuffix.render_pass_uniform_set = ridSet;
					bRefinedMultiMesh = true;
				}
			}
		}
	}
	RENDER_TIMESTAMP("GPUScene HZB Color");
	const BitField<RD::DrawFlags> eFlags = bResident ? BitField<RD::DrawFlags>(RD::DRAW_DEFAULT_ALL) : stPass.eInitialFlags;
	_render_list_with_draw_list(&stSuffix, stPass.ridFramebuffer, eFlags, arrClear, 0.0f, 0u, stView.render_region);
	stParams.nGPUSceneDrawsSubmitted += stSuffix.nGPUSceneDrawsSubmitted;
	VerifyMultiMeshColor(stSuffix.pMultiMeshLOD, bRefinedMultiMesh);
	if (bVerifyGPUScene && stParams.ridGPUSceneArgs.is_valid())
	{
		pDevice->buffer_get_data_async(stParams.ridGPUSceneArgs, callable_mp_static(&ReportHZBArguments).bind(nToken, bResident, false, nTokenPrefixBatches, bActive));
		pDevice->buffer_get_data_async(stSuffix.ridGPUSceneArgs, callable_mp_static(&ReportHZBArguments).bind(nToken, bResident, true, bActive ? 0u : nTokenPrefixBatches, bActive));
	}
	stGPUScene.Release(stCulled);
	stGPUScene.ReleaseHZBView(stHZB);
	return true;
}
