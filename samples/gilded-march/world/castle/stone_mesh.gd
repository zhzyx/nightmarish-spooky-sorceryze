extends RefCounted
## Shared geometry for the visible masonry and its walkable collision surface.

var streams: Dictionary = {}
var materials: Dictionary = {}
var solid_faces := PackedVector3Array()
var triangles := 0
var build_surfaces := true

func _init():
	for entry in [
		["wall","#d1d2c5"],["trim","#e7d8b9"],["floor","#aea998"],
		["slate","#45555a"],["wood","#554b40"],["iron","#393d39"],
		["brass","#ae8e50"],["cloth","#6f292b"],["glass","#48716c"],["amber","#aa7134"],["ruby","#823c42"],["light","#ffb351"]]:
		var m := StandardMaterial3D.new()
		m.albedo_color = Color(entry[1])
		m.cull_mode = BaseMaterial3D.CULL_DISABLED
		m.roughness = 0.83
		if entry[0] in ["wall","trim","floor"]:
			var stem := "portal" if entry[0] == "trim" else "ashlar"
			m.albedo_texture = load("res://world/springhouse/"+stem+"_color.jpg")
			m.normal_enabled = true
			m.normal_texture = load("res://world/springhouse/"+stem+"_normal.jpg")
			m.normal_scale = 0.68
		if entry[0] in ["iron","brass"]: m.metallic = 0.55
		if entry[0] in ["light","glass","amber","ruby"]:
			m.emission_enabled = true
			m.emission = m.albedo_color
			m.emission_energy_multiplier = 1.0 if entry[0] == "light" else 0.32
		materials[entry[0]] = m
	var slate := ShaderMaterial.new()
	slate.shader = preload("res://world/castle/slate.gdshader")
	materials.slate = slate

func face(vertices: Array, outward: Vector3, mat: String, solid: bool):
	var vertices_in_order := vertices.duplicate()
	var normal: Vector3 = (vertices[1]-vertices[0]).cross(vertices[2]-vertices[0]).normalized()
	if normal.length_squared() < 0.5: return
	if normal.dot(outward) < 0:
		vertices_in_order.reverse()
		normal = -normal
	triangles += vertices_in_order.size()-2
	if solid:
		for i in range(1,vertices_in_order.size()-1):
			solid_faces.append(vertices_in_order[0])
			solid_faces.append(vertices_in_order[i+1])
			solid_faces.append(vertices_in_order[i])
	if not build_surfaces: return
	if not streams.has(mat):
		var tool := SurfaceTool.new()
		tool.begin(Mesh.PRIMITIVE_TRIANGLES)
		tool.set_material(materials[mat])
		streams[mat] = tool
	var stream: SurfaceTool = streams[mat]
	var horizontal := Vector3(normal.z,0,-normal.x).normalized()
	var vertical := Vector3.DOWN
	if absf(normal.y) > 0.72:
		horizontal = Vector3.RIGHT
		vertical = Vector3.BACK
	var scale := 3.15 if mat != "floor" else 4.2
	for i in range(1,vertices_in_order.size()-1):
		for j in [0,i+1,i]:
			var v: Vector3 = vertices_in_order[j]
			stream.set_normal(normal)
			stream.set_uv(Vector2(v.dot(horizontal),v.dot(vertical))/scale)
			stream.add_vertex(v)

func loft(low: Array, high: Array, mat: String, solid := false):
	var center := Vector3.ZERO
	for point in low+high: center += Vector3(point)
	center /= 2*low.size()
	for ring in [low,high]:
		if ring[0].distance_squared_to(ring[1]) > 0.00001:
			var middle := Vector3.ZERO
			for p in ring: middle += Vector3(p)
			face(ring,middle/ring.size()-center,mat,solid)
	for i in low.size():
		var j := (i+1)%low.size()
		var side := [low[i],low[j],high[j]]
		if high[i].distance_squared_to(high[j]) > 0.00001: side.append(high[i])
		face(side,(Vector3(low[i])+Vector3(low[j])+Vector3(high[j]))/3-center,mat,solid)

func box(c: Vector3, size: Vector3, mat: String, solid := false, yaw := 0.0):
	var offset := Vector3.UP*size.y/2
	var low := []
	var high := []
	for xy in [Vector2(-1,-1),Vector2(1,-1),Vector2(1,1),Vector2(-1,1)]:
		var v := c+Vector3(xy.x*size.x/2,0,xy.y*size.z/2).rotated(Vector3.UP,yaw)
		low.append(v-offset)
		high.append(v+offset)
	loft(low,high,mat,solid)

func drum(x: float,z: float,bottom: float,top: float,r0: float,r1: float,sides: int,mat: String,solid := false):
	var low := []
	var high := []
	for i in sides:
		var v := Vector3(cos(TAU*(i+0.5)/sides),0,sin(TAU*(i+0.5)/sides))
		low.append(Vector3(x,bottom,z)+v*r0)
		high.append(Vector3(x,top,z)+v*r1)
	loft(low,high,mat,solid)

func beam(a: Vector3,b: Vector3,width: float,depth: float,mat: String):
	var along := (b-a).normalized()
	var side := along.cross(Vector3.UP)
	if side.length_squared() < 0.001: side = Vector3.RIGHT
	side = side.normalized()*width/2
	var other := along.cross(side.normalized())*depth/2
	var low := []
	var high := []
	for delta in [-side-other,side-other,side+other,-side+other]:
		low.append(a+delta)
		high.append(b+delta)
	loft(low,high,mat)

func bake_visual() -> ArrayMesh:
	var mesh := ArrayMesh.new()
	for key in streams:
		var tool: SurfaceTool = streams[key]
		tool.index()
		if key in ["wall","floor","trim"]: tool.generate_tangents()
		tool.commit(mesh)
	return mesh

func finish(target: Node3D):
	var visual := MeshInstance3D.new()
	visual.name = "Masonry"
	visual.mesh = bake_visual()
	target.add_child(visual)
	var body := StaticBody3D.new()
	body.name = "Structure"
	body.collision_layer = 8
	body.collision_mask = 0
	var shape := ConcavePolygonShape3D.new()
	shape.backface_collision = true
	shape.set_faces(solid_faces)
	var collision := CollisionShape3D.new()
	collision.shape = shape
	body.add_child(collision)
	target.add_child(body)
