extends SceneTree
var out_dir := "user://castle-verification/"
var castle
var scene
var physics: PhysicsDirectSpaceState3D

func _initialize():
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(out_dir))
	run.call_deferred()

func grid_for_state(label: String) -> Dictionary:
	var pic := Image.create_empty(95,93,false,Image.FORMAT_RGBA8)
	var nav := AStarGrid2D.new()
	nav.region = Rect2i(-47,-43,95,93)
	nav.cell_size = Vector2.ONE
	nav.diagonal_mode = AStarGrid2D.DIAGONAL_MODE_ONLY_IF_NO_OBSTACLES
	nav.update()
	var capsule := PhysicsShapeQueryParameters3D.new()
	capsule.shape = scene.walk_capsule
	capsule.collision_mask = 8
	var ray := PhysicsRayQueryParameters3D.new()
	ray.collision_mask = 8
	var heights := {}
	for z in range(-43,50):
		for x in range(-47,48):
			var key := Vector2i(x,z)
			ray.from = castle.to_global(Vector3(x,castle.floor_y+4.46,z))
			ray.to = castle.to_global(Vector3(x,castle.apron_y-.9,z))
			var hit := physics.intersect_ray(ray)
			var y := -INF
			if not hit.is_empty() and hit.normal.y>.60:
				y = castle.to_local(hit.position).y
				if y > castle.floor_y+4.15: y = -INF
			var clear := is_finite(y)
			if clear:
				capsule.transform.origin = castle.to_global(Vector3(x,y+1.12,z))
				clear = physics.intersect_shape(capsule,1).is_empty()
			nav.set_point_solid(key,not clear)
			if clear: heights[key]=snappedf(y,.01)
			pic.set_pixel(x+47,z+43,Color8(0 if not clear else 70+clampi(roundi((y-castle.floor_y)*25),-65,110),0,0,255))
	# Remove cliff edges by splitting the two decks where there is no level transition.
	# A cell just inside a raised slab has a vertical face at its boundary.
	for pos in heights:
		for d in [Vector2i.LEFT,Vector2i.RIGHT,Vector2i.UP,Vector2i.DOWN]:
			if heights.has(pos+d) and heights[pos]-heights[pos+d] > 0.85:
				nav.set_point_solid(pos,true)
				pic.set_pixel(pos.x+47,pos.y+43,Color8(0,0,0,255))
				break
	var hub := Vector2i(0,12)
	var quest := Vector2i(castle.side*27,roundi(castle.quest_z+1.5))
	var boss := Vector2i(0,-29)
	var path := nav.get_id_path(hub,quest)
	var arena := nav.get_id_path(hub,boss)
	var packed_path := []
	var length := 0.0
	for i in path.size():
		packed_path.append([path[i].x,path[i].y])
		if i: length += Vector2(path[i]-path[i-1]).length()
	var to_boss := []
	for v in arena: to_boss.append([v.x,v.y])
	pic.save_png(out_dir+"grid-%d-%s.png"%[castle.layout_seed,label])
	return {"state":label,"route":packed_path,"shortest_grid_m":length,"boss_route":to_boss,"boss_access":not arena.is_empty()}

func run():
	change_scene_to_file("res://March.tscn")
	await scene_changed
	scene=current_scene
	castle=scene.castle
	for i in 8: await physics_frame
	physics=scene.get_world_3d().direct_space_state
	var before:=grid_for_state("locked")
	castle.take_seal(castle.to_global(castle.markers.Quest+Vector3.UP*2))
	for i in 3: await physics_frame
	var after:=grid_for_state("open")
	var out := FileAccess.open(out_dir+"grid-%d.json"%castle.layout_seed,FileAccess.WRITE)
	out.store_string(JSON.stringify({"plan":castle.plan,"quest_z":castle.quest_z,"before":before,"after":after}))
	print("GRID ",castle.layout_seed," locked/open arena ",before.boss_access," / ",after.boss_access," goal distance ",before.shortest_grid_m," / ",after.shortest_grid_m)
	quit(0 if not before.boss_access and after.boss_access and before.shortest_grid_m>after.shortest_grid_m and after.shortest_grid_m>0 else 1)
