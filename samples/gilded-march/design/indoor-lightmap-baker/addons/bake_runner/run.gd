@tool
extends EditorPlugin
func _enter_tree():
	if OS.has_environment("WINDCROWN_BAKE_KEYS"): run.call_deferred()
func fail(message: String):
	push_error(message)
	get_tree().quit(1)
func run():
	var frames := 0
	while EditorInterface.get_resource_filesystem().is_scanning() or frames<25:
		await get_tree().process_frame
		frames+=1
	for key in OS.get_environment("WINDCROWN_BAKE_KEYS").split(",",false):
		var path := "res://fixtures/"+key+".tscn"
		EditorInterface.open_scene_from_path(path)
		for i in 100:
			await get_tree().process_frame
			var edited := EditorInterface.get_edited_scene_root()
			if edited and edited.scene_file_path==path: break
		var scene := EditorInterface.get_edited_scene_root()
		if not scene or scene.scene_file_path!=path: fail("No fixture "+path);return
		var gi: LightmapGI=scene.get_node("RoomGI")
		EditorInterface.get_selection().clear()
		EditorInterface.get_selection().add_node(gi)
		EditorInterface.edit_node(gi)
		for i in 5: await get_tree().process_frame
		var button: Button
		for dialog in EditorInterface.get_base_control().find_children("*","EditorFileDialog",true,false):
			if dialog.get_parent() is Button and dialog.filters.size()>0 and str(dialog.filters[0]).contains("*.lmbake"):
				button=dialog.get_parent()
				break
		if not button or button.disabled: fail("Native LightmapGI bake command unavailable");return
		print("BAKING ",key)
		button.pressed.emit()
		if not gi.light_data or gi.light_data.get_user_count()!=1 or gi.light_data.lightmap_textures.is_empty():
			fail("Missing baked surface or texture in "+key)
			return
		print("BAKED ",key," ",gi.light_data.get_user_path(0)," ",gi.light_data.lightmap_textures[0].get_width())
	print("WORKSHOP_DONE")
	for i in 8: await get_tree().process_frame
	while EditorInterface.get_resource_filesystem().is_scanning(): await get_tree().process_frame
	get_tree().quit()
