/**************************************************************************/
/*  target_node_3d.h                                                      */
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

#ifndef TARGET_NODE3D_CLASS_H
#define TARGET_NODE3D_CLASS_H

#include "constants.h"

#include "scene/3d/node_3d.h"

class TargetNode3D {
	CLASS_NAME_STATIC("Terrain3DTargetNode3D");

private:
	ObjectID _instance_id;

public:
	void clear() {
		_instance_id = ObjectID();
	}

	void set_target(Node3D *p_node) {
		if (p_node && !p_node->is_queued_for_deletion()) {
			_instance_id = p_node->get_instance_id();
		} else {
			clear();
		}
	}

	Node3D *get_target() const {
		if (_instance_id.is_null()) {
			return nullptr;
		}
		Object *obj = ObjectDB::get_instance(_instance_id);
		return obj ? Object::cast_to<Node3D>(obj) : nullptr;
	}

	Node3D *ptr() const { return get_target(); }

	bool is_valid() const {
		Node3D *node = get_target();
		return node && node->is_inside_tree() && !node->is_queued_for_deletion();
	}

	bool is_null() const {
		return !is_valid();
	}
};

#endif // TARGET_NODE3D_CLASS_H
