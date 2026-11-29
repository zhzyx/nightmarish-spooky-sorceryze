/**************************************************************************/
/*  Terrain3DQuadtree.cpp                                                 */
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

// Copyright © 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.

#include "Terrain3DQuadtree.h"

#include "terrain_3d.h"

Rect2i Terrain3DQuadTree::GetMaterialExtent() const
{
	if (!pTerrain || pTerrain->get_material()->get_world_background() == Terrain3DMaterial::NONE)
	{
		return rectExtent;
	}
	const int nSide = pTerrain->get_region_size() * Terrain3DData::REGION_MAP_SIZE;
	return Rect2i(-nSide / 2, -nSide / 2, nSide, nSide);
}

void Terrain3DQuadTree::Initialize(Terrain3D *in_pTerrain)
{
	pTerrain = in_pTerrain;
	Rebuild();
	UpdateIfDirty();
}

void Terrain3DQuadTree::UpdateIfDirty()
{
	if (!bDirty)
	{
		return;
	}
	bDirty = false;
	rectExtent = Rect2i();
	const TypedArray<Vector2i> arrLocations = pTerrain->get_data()->get_region_locations();
	if (arrLocations.is_empty())
	{
		return;
	}
	const int nRs = pTerrain->get_region_size();
	Vector2i vLo = arrLocations[0];
	Vector2i vHi = vLo;
	for (int nI = 1; nI < arrLocations.size(); ++nI)
	{
		const Vector2i vLoc = arrLocations[nI];
		vLo = vLo.min(vLoc);
		vHi = vHi.max(vLoc);
	}
	const Vector2i vSize = (vHi - vLo + Vector2i(1, 1)) * nRs;
	const int nSide = VariantUtilityFunctions::nearest_po2(MAX(nTileRes, MAX(vSize.x, vSize.y)));
	rectExtent = Rect2i(vLo * nRs, Vector2i(nSide, nSide));
}
