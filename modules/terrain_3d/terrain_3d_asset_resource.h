/**************************************************************************/
/*  terrain_3d_asset_resource.h                                           */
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

#ifndef TERRAIN3D_ASSET_RESOURCE_CLASS_H
#define TERRAIN3D_ASSET_RESOURCE_CLASS_H

#include "constants.h"

#include "core/io/resource.h"
#include "scene/resources/texture.h"

class Terrain3DAssets;

// Parent class of Terrain3DMeshAsset and Terrain3DTextureAsset
class Terrain3DAssetResource : public Resource {
	GDCLASS(Terrain3DAssetResource, Resource);
	friend class Terrain3DAssets;

public:
	Terrain3DAssetResource() {}
	~Terrain3DAssetResource() {}

	virtual void initialize() = 0;
	virtual void clear() = 0;
	virtual void set_asset_name(const String &p_name) = 0;
	virtual String get_asset_name() const = 0;
	virtual void set_id(const int p_id) = 0;
	virtual int get_id() const = 0;

	virtual void set_highlighted(const bool p_highlighted) = 0;
	virtual bool is_highlighted() const = 0;
	virtual Color get_highlight_color() const = 0;
	virtual Ref<Texture2D> get_thumbnail() const = 0;

protected:
	String _name;
	int _id = 0;
	bool _highlighted = false;
	Ref<Texture2D> _thumbnail;
	static void _bind_methods() {}
};

#endif // TERRAIN3D_ASSET_RESOURCE_CLASS_H
