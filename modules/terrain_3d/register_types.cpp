/**************************************************************************/
/*  register_types.cpp                                                    */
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

#include "register_types.h"

#include "terrain_3d.h"
#include "terrain_3d_editor.h"

#include "core/object/class_db.h"

#ifdef TOOLS_ENABLED
#include "editor/Terrain3DEditorPlugin.h"
#endif

void initialize_terrain_3d_module(ModuleInitializationLevel p_level) {
#ifdef TOOLS_ENABLED
	if (p_level == MODULE_INITIALIZATION_LEVEL_EDITOR) {
		RegisterTerrain3dEditor();
	}
#endif
	if (p_level != MODULE_INITIALIZATION_LEVEL_SCENE) {
		return;
	}
	Terrain3D::RegisterCVars();
	GDREGISTER_CLASS(Terrain3D);
	GDREGISTER_ABSTRACT_CLASS(Terrain3DAssetResource);
	GDREGISTER_CLASS(Terrain3DAssets);
	GDREGISTER_CLASS(Terrain3DData);
	GDREGISTER_CLASS(Terrain3DEditor);
	GDREGISTER_CLASS(Terrain3DCollision);
	GDREGISTER_CLASS(Terrain3DInstancer);
	GDREGISTER_CLASS(Terrain3DMaterial);
	GDREGISTER_CLASS(Terrain3DMeshAsset);
	GDREGISTER_CLASS(Terrain3DRegion);
	GDREGISTER_CLASS(Terrain3DTextureAsset);
	GDREGISTER_CLASS(Terrain3DUtil);
}

void uninitialize_terrain_3d_module(ModuleInitializationLevel p_level) {
	if (p_level != MODULE_INITIALIZATION_LEVEL_SCENE) {
		return;
	}
}
