/**************************************************************************/
/*  Terrain3DHeightBounds.h                                               */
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

// Copyright © 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors.

#include "constants.h"

class Terrain3DData;

// CPU snapshots share Image storage until a region is edited. The mip chain holds
// conservative meter ranges for the actual vertex lattice, including resident-ancestor sampling.
class Terrain3DHeightBounds
{
	Rect2i rectExtent;
	int nPages = 0;
	int nTileSize = 0;
	int nRegionSize = 0;
	bool bHasBackground = false;
	float fGroundHeight = 0.f;
	Vector2 vNoiseRange;
	Vector<PackedByteArray> arrRegions;
	PackedByteArray arrPyramid;
	RID ridTexture;

	Rect2i PageSupport(Vector2i vPage) const;
	Vector2 Range(const Rect2i &in_rectRect) const;
	void UpdatePyramid(const Rect2i &rectChanged);

public:
	void Clear();
	void Update(Terrain3DData *in_pData, const Rect2i &in_rectExtent, int in_nRegionSize, int in_nPages, int in_nTileSize,
				bool in_bHasBackground, float fGround, Vector2 in_vNoiseRange, Vector<Rect2i> &out_arrChanged);
	Vector2 GetGlobalRange() const;
	RID GetTexture() const
	{
		return ridTexture;
	}
};
