/**************************************************************************/
/*  Terrain3DQuadtree.h                                                   */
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

class Terrain3D;
class Terrain3DGPUDriven;

// The GPU derives each node's origin and parent from a power-of-two grid.
class Terrain3DQuadTree
{
	CLASS_NAME_STATIC("Terrain3DQuadTree");

	Terrain3D *pTerrain = nullptr;
	Rect2i rectExtent; // Authored region bounds in vertex-grid cells, padded to a square.
	int nTileRes = 32;
	bool bDirty = true;

public:
	void Initialize(Terrain3D *in_pTerrain);
	void Rebuild()
	{
		bDirty = true;
	}
	void UpdateIfDirty();
	const Rect2i &GetExtent() const
	{
		return rectExtent;
	}
	Rect2i GetMaterialExtent() const;
	int GetTileRes() const
	{
		return nTileRes;
	}
	void SetTileRes(int in_nTileRes)
	{
		if (nTileRes != in_nTileRes)
		{
			nTileRes = in_nTileRes;
			Rebuild();
		}
	}
};
