extends SceneTree
const Castle=preload("res://world/castle/windcrown.gd")
const Stone=preload("res://world/castle/stone_mesh.gd")
const DIR="res://world/castle/lightmaps/"
func _initialize(): prepare.call_deferred()
func attach(node: Node,root_node: Node):
	root_node.add_child(node)
	node.owner=root_node
func window_light(room: Node3D,at: Vector3,energy: float,reach: float):
	var sky:=OmniLight3D.new()
	sky.name="Window"+str(room.get_child_count())
	sky.position=at
	sky.light_color=Color("#c4d8ef")
	sky.light_energy=energy
	sky.light_size=1.2
	sky.light_indirect_energy=1.4
	sky.omni_range=reach
	sky.light_bake_mode=Light3D.BAKE_STATIC
	attach(sky,room)
func fixture(key: String) -> bool:
	var c=Castle.new()
	c.side=-1 if key.begins_with("wing_w") or key=="lodging_e" else 1
	c.has_vestry=key.contains("_deep_")
	c.crossing=-7 if key.ends_with("_7") else -4
	c.quest_z=-17.7 if c.has_vestry else c.crossing-.5
	c.plan={"towers":[]}
	c.kit=Stone.new()
	c.exterior_kit=Stone.new()
	var room:=Node3D.new()
	room.name="Room"
	if key=="nave":
		c.build_nave()
	elif key.begins_with("lodging"):
		c.build_lodgings()
	else:
		c.build_wing()
		c.kit.drum(c.side*27,c.quest_z,2.4,3.35,.80,.65,8,"trim",true)
	var surface:=MeshInstance3D.new()
	var mesh: ArrayMesh=c.kit.bake_visual()
	var unwrap:=mesh.lightmap_unwrap(Transform3D.IDENTITY,.17)
	if unwrap!=OK: push_error("Unwrap "+key+" "+error_string(unwrap));return false
	if ResourceSaver.save(mesh,DIR+key+".res",ResourceSaver.FLAG_COMPRESS|ResourceSaver.FLAG_CHANGE_PATH)!=OK: return false
	mesh.take_over_path(DIR+key+".res")
	surface.name="Surface"
	surface.mesh=mesh
	surface.gi_mode=GeometryInstance3D.GI_MODE_STATIC
	attach(surface,room)
	for source in c.get_children():
		c.remove_child(source)
		source.name="Brazier"+str(room.get_child_count())
		attach(source,room)
	# Soft sky entering the visible openings, authored in the bake scene only.
	if key=="nave":
		for zp in [-22.5,-36.5]: window_light(room,Vector3(-13.6,13.8,zp),24,20)
		window_light(room,Vector3(13.6,13.8,-29.5),16,18)
		window_light(room,Vector3(0,14.2,-38.35),22,17)
	elif key.begins_with("lodging"):
		var x: float = -c.side*29
		for z in [-7.0,5.0]: window_light(room,Vector3(x-6.62,5.0,z),12,13)
		window_light(room,Vector3(x,5.4,-9.4),10,12)
	else:
		var back := -22.0 if c.has_vestry else -15.0
		for bay in [0,2]:
			var z: float = back+(10.0-back)*(bay+.5)/3
			window_light(room,Vector3(c.side*36.5,8.0,z),14,14)
	var sun:=DirectionalLight3D.new()
	sun.name="EveningSun"
	sun.rotation=Vector3(-.58,-.82,0)
	sun.light_color=Color(1,.86,.68)
	sun.light_energy=1.29
	sun.light_bake_mode=Light3D.BAKE_DYNAMIC
	attach(sun,room)
	var gi:=LightmapGI.new()
	gi.name="RoomGI"
	gi.quality=LightmapGI.BAKE_QUALITY_HIGH
	gi.bounces=4
	gi.directional=true
	gi.environment_mode=LightmapGI.ENVIRONMENT_MODE_CUSTOM_COLOR
	gi.environment_custom_color=Color("#c5d3e2")
	gi.environment_custom_energy=1.35
	gi.generate_probes_subdiv=LightmapGI.GENERATE_PROBES_SUBDIV_8
	gi.denoiser_range=4
	gi.max_texture_size=2048
	var data:=LightmapGIData.new()
	if ResourceSaver.save(data,DIR+key+".lmbake",ResourceSaver.FLAG_CHANGE_PATH)!=OK: return false
	data.take_over_path(DIR+key+".lmbake")
	gi.light_data=data
	attach(gi,room)
	var scene:=PackedScene.new()
	if scene.pack(room)!=OK or ResourceSaver.save(scene,"res://fixtures/"+key+".tscn")!=OK: return false
	print("PREPARED ",key," ",mesh.lightmap_size_hint," ",mesh.get_surface_count())
	room.free()
	c.free()
	return true
func prepare():
	for key in OS.get_environment("WINDCROWN_PREP_KEYS").split(",",false):
		if not fixture(key): quit(1);return
	quit()
