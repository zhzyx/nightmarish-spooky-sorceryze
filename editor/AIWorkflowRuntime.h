/**************************************************************************/
/*  AIWorkflowRuntime.h                                                   */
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

#include "ai_core/WorkflowRuntime.h"

#include "core/object/object.h"
#include "core/templates/vector.h"
#include "core/variant/dictionary.h"

// Editor-owned service. Godot Dictionary conversion and signals are main-thread
// only. Workers marshal their completion to their owning main-thread Controller.
class AIWorkflowRuntime : public Object
{
	GDCLASS(AIWorkflowRuntime, Object);

public:
	AIWorkflowRuntime();
	~AIWorkflowRuntime();
	static AIWorkflowRuntime *get_singleton();
	Dictionary begin_run(const Dictionary &mapRequest);
	Dictionary publish(const Dictionary &mapEvent);
	Dictionary cancel(const String &strRunId, int64_t nGeneration, const String &strEventId = "cancel");
	Dictionary snapshot(const String &strRunId) const;

protected:
	static void _bind_methods();

private:
	static AIWorkflowRuntime *pSingleton;
	AICore::WorkflowRuntime stRuntime;
	Vector<Dictionary> arrPendingEvents;
	bool bEmittingEvents = false;
	Dictionary EmitResult(const AICore::Result &stResult);
	static Dictionary ConvertResult(const AICore::Result &stResult);
	static Dictionary ErrorResult(const String &strCode, const String &strReason);
	static bool ValidateJSON(const Variant &varValue, int nDepth = 0);
	static bool ReadMetadata(const Dictionary &mapValue, bool bModel, AICore::Metadata &out_mapValue);
};
