extends Node3D
## A bounded mission-to-space grammar for the hill at the end of the two roads.
## Override the published seed with a Godot user argument --castle-seed=42.
const Masonry = preload("res://world/castle/stone_mesh.gd")
const RULE_VERSION := 1
const LIGHTMAP_DIR := "res://world/castle/lightmaps/"
@export var layout_seed := 19
var side: int
var crossing: float
var has_vestry: bool
var quest_z: float
var floor_y: float
var apron_y: float
var acquired := false
var ready_to_visit := false
var plan: Dictionary
var markers: Dictionary = {}
var doors: Array[StaticBody3D] = []
var relic: MeshInstance3D
var kit
var exterior_kit
var forms := RandomNumberGenerator.new()
var triangle_count := 0

func _ready():
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--castle-seed=") and arg.get_slice("=",1).is_valid_int():
			layout_seed = int(arg.get_slice("=",1))
	if get_tree().has_meta("windcrown_preview_seed"):
		layout_seed = get_tree().get_meta("windcrown_preview_seed")
	build.call_deferred()

func expand_mission(seed_value: int) -> Dictionary:
	var mission_rng := RandomNumberGenerator.new()
	mission_rng.seed = hash("windcrown/%d/mission/%d"%[RULE_VERSION,seed_value])
	var approach := ["gate","court","porch","gallery","reliquary"]
	if mission_rng.randf() < .55: approach.append("vestry")
	var edges := []
	for i in range(1,approach.size()): edges.append([approach[i-1],approach[i],"open"])
	edges.append(["reliquary","court","seal"])
	edges.append(["court","nave","seal"])
	return {"outbound":approach,"pickup":approach.back(),"edges":edges}

func build():
	var terrain: Terrain3D = get_tree().current_scene.get_node("Terrain3D")
	if terrain.data == null or terrain.data.get_region_count() != 16:
		push_error("Windcrown requires the Gilded March hill")
		return
	var highest := -INF
	for x in range(-42,43,3):
		for z in range(-42,32,3):
			var h := terrain.data.get_height(global_position+Vector3(x,0,z))
			if not is_finite(h):
				push_error("Windcrown footprint is outside the terrain")
				return
			highest = maxf(highest,h-global_position.y)
	floor_y = ceilf(highest+0.48)
	apron_y = INF
	for x in [3,7,11]:
		apron_y = minf(apron_y,terrain.data.get_surface_height(global_position+Vector3(x,0,50))-global_position.y-0.28)
	if not is_finite(apron_y) or (floor_y-apron_y)/25 > 0.75:
		push_error("Windcrown approach exceeds the supported grade")
		return
	var rng := RandomNumberGenerator.new()
	rng.seed = hash("windcrown/%d/layout/%d"%[RULE_VERSION,layout_seed])
	side = -1 if rng.randi_range(0,1)==0 else 1
	crossing = [-7.0,-4.0][rng.randi_range(0,1)]
	var mission := expand_mission(layout_seed)
	has_vestry = mission.outbound.has("vestry")
	quest_z = -17.7 if mission.pickup == "vestry" else crossing-.5
	forms.seed = hash("windcrown/%d/masonry/%d"%[RULE_VERSION,layout_seed])
	plan = {"version":RULE_VERSION,"seed":layout_seed,"side":side,"shortcut_z":crossing,"vestry":has_vestry,"mission":mission,"court_y":floor_y,"toe_y":apron_y,"towers":[]}
	exterior_kit = Masonry.new()
	kit = exterior_kit
	var last_wall: MeshInstance3D = get_parent()
	build_precinct()
	var wing_key := wing_lightmap_key()
	kit = room_kit(wing_key)
	build_wing()
	kit.drum(side*27,quest_z,floor_y+2.4,floor_y+3.35,.80,.65,8,"trim",true)
	finish_room("Reliquary",wing_key)
	kit = room_kit("nave")
	build_nave()
	finish_room("ThroneHall","nave")
	var residence_key := "lodging_w" if side>0 else "lodging_e"
	kit = room_kit(residence_key)
	build_lodgings()
	finish_room("Residence",residence_key)
	kit = exterior_kit
	build_keep_towers()
	kit.finish(self)
	triangle_count += kit.triangles
	add_gate(Vector3(0,floor_y+4,-12),6.5,false,"HallGrille")
	add_gate(Vector3(side*19,floor_y+2.4,crossing),3.8,true,"Postern")
	markers = {"Gate":Vector3(7,floor_y,25),"Court":Vector3(0,floor_y,12),
		"Quest":Vector3(side*27,floor_y+2.4,quest_z),"Boss":Vector3(0,floor_y+4,-29),
		"PlayerEntry":Vector3(0,floor_y+4,-15),"Return":Vector3(side*15,floor_y,crossing),
		"UpperGallery":Vector3(-side*29,floor_y+3.8,-7.6)}
	for key in markers:
		var marker := Marker3D.new()
		marker.name = key
		marker.position = markers[key]
		add_child(marker)
	add_seal()
	last_wall.mesh = null
	ready_to_visit = true
	kit = null
	exterior_kit = null

func wing_lightmap_key() -> String:
	return "wing_%s_%s_%d"%["w" if side<0 else "e","deep" if has_vestry else "short",absi(int(crossing))]

func room_kit(key: String):
	var batch := Masonry.new()
	var path := LIGHTMAP_DIR+key
	batch.build_surfaces = not (ResourceLoader.exists(path+".lmbake") and ResourceLoader.exists(path+".res"))
	return batch

func finish_room(label: String,key: String):
	exterior_kit.solid_faces.append_array(kit.solid_faces)
	triangle_count += kit.triangles
	var room := Node3D.new()
	room.name = label
	add_child(room)
	var surface := MeshInstance3D.new()
	surface.name = "Surface"
	room.add_child(surface)
	var path := LIGHTMAP_DIR+key
	if not kit.build_surfaces:
		surface.mesh = load(path+".res")
		room.position.y = floor_y
		surface.gi_mode = GeometryInstance3D.GI_MODE_STATIC
		var gi := LightmapGI.new()
		gi.name = "RoomGI"
		gi.light_data = load(path+".lmbake")
		room.add_child(gi)
	else:
		surface.mesh = kit.bake_visual()

func block(x: float,z: float,base: float,w: float,h: float,d: float,mat := "wall",solid := false):
	if w > 0.001 and h > 0.001 and d > 0.001:
		kit.box(Vector3(x,base+h/2,z),Vector3(w,h,d),mat,solid)

func strip(c: Vector3,along: Vector3,width: float,height: float,thick: float,mat: String,solid := false):
	kit.box(c+Vector3.UP*height/2,Vector3(width,height,thick),mat,solid,atan2(-along.z,along.x))

func pointed(t: float) -> float:
	return sqrt(maxf(0,1-pow(0.5+0.5*absf(t),2)))/sqrt(0.75)

func arch(c: Vector3,along: Vector3,span: float,opening: float,spring: float,rise: float,height: float,depth: float,stone := true):
	# Crown, reveals and collision all follow this polygonal opening.
	var n := along.cross(Vector3.UP)
	var shoulder := (span-opening)/2
	for sign_value in [-1,1]:
		var v: Vector3 = c+along*sign_value*(opening/2+shoulder/2)
		strip(v,along,shoulder,height,depth,"wall",stone)
		strip(c+along*sign_value*(opening/2+0.17),along,0.34,spring,depth+0.40,"trim")
		strip(c+along*sign_value*(opening/2+0.28)+Vector3.UP*(spring-0.24),along,0.7,0.3,depth+0.67,"trim")
	for i in 14:
		var a := -1+i/7.0
		var b := -1+(i+1)/7.0
		var p := c+along*a*opening/2
		var q := c+along*b*opening/2
		var py := spring+rise*pointed(a)
		var qy := spring+rise*pointed(b)
		for band in 2:
			var t := depth/2 + (0.20 if band==1 else 0.0)
			var low := [p+Vector3.UP*py-n*t,q+Vector3.UP*qy-n*t,q+Vector3.UP*qy+n*t,p+Vector3.UP*py+n*t]
			var top_p := height if band==0 else py+0.40
			var top_q := height if band==0 else qy+0.40
			var high := [p+Vector3.UP*top_p-n*t,q+Vector3.UP*top_q-n*t,q+Vector3.UP*top_q+n*t,p+Vector3.UP*top_p+n*t]
			kit.loft(low,high,"wall" if band==0 else "trim",stone and band==0)

func merlons(c: Vector3,along: Vector3,length: float):
	var count := maxi(1,floori(length/2.65))
	for i in count:
		var p := c+along*length*((i+0.5)/count-0.5)
		strip(p,along,1.30,1.28,1.12,"wall")
		strip(p+Vector3.UP*1.20,along,1.46,0.20,1.26,"trim")

func tower(x: float,z: float,r: float,h: float,spire: bool):
	var previous_kit = kit
	kit = exterior_kit
	plan.towers.append([x,z,r,snappedf(h,.001),spire])
	var base := floor_y-5
	var top := floor_y+h
	kit.drum(x,z,floor_y-14,base,r*1.12,r,12,"wall",true)
	kit.drum(x,z,base,top,r,r*0.87,12,"wall",true)
	for y in [floor_y+0.5,top-5,top-1.9]:
		kit.drum(x,z,y,y+0.45,r*0.99,r*1.03,12,"trim")
	kit.drum(x,z,top-1.45,top,r*.90,r*1.09,12,"wall")
	for i in 8:
		var a := i*TAU/8
		var radial := Vector3(sin(a),0,cos(a))
		var tangent := Vector3(cos(a),0,-sin(a))
		var p := Vector3(x,top-6.1,z)+radial*r*.89
		strip(p,tangent,0.36,2.3,0.12,"iron")
		if not spire: strip(Vector3(x,top,z)+radial*r,tangent,r*.70,1.45,1.05,"wall")
	if spire:
		kit.drum(x,z,top,top+1.2,r*1.16,r,12,"slate")
		kit.drum(x,z,top+1.2,top+r*2.7,r,0.12,12,"slate")
		kit.drum(x,z,top+r*2.7,top+r*2.7+2.3,0.24,0,8,"brass")
		for i in 8:
			var a := i*TAU/8
			kit.beam(Vector3(x+sin(a)*r,top+1.2,z+cos(a)*r),Vector3(x,top+r*2.7,z),0.12,0.12,"iron")

	kit = previous_kit

func ramp_z(x: float,width: float,near_z: float,far_z: float,low_y: float,high_y: float):
	var a := [Vector3(x-width/2,low_y,near_z),Vector3(x+width/2,low_y,near_z),Vector3(x+width/2,high_y,far_z),Vector3(x-width/2,high_y,far_z)]
	var b := []
	for p in a: b.append(p-Vector3.UP*1.2)
	kit.loft(b,a,"floor",true)
	var count := maxi(2,ceili(absf(near_z-far_z)/0.75))
	for i in count:
		var t := (i+0.5)/count
		block(x,lerpf(near_z,far_z,t),lerpf(low_y,high_y,t)+0.008,width,0.035,0.10,"trim")

func banner(x: float,z: float,y: float,w: float,h: float):
	block(x,z,y-h,w,h,0.12,"cloth")
	var tip := [Vector3(x-w/2,y-h,z+0.08),Vector3(x+w/2,y-h,z+0.08),Vector3(x,y-h-w*.7,z+0.08)]
	kit.face(tip,Vector3.BACK,"cloth",false)
	block(x,z+0.10,y-h*0.77,w*.12,h*.55,.045,"brass")
	for s in [-1,1]:
		for j in 2:
			var b := Vector3(x,y-h*(.66-.15*j),z+.13)
			kit.beam(b,b+Vector3(s*w*(.27-.05*j),w*.33,0),.103,.07,"brass")
	block(x,z,y,w+0.5,.17,.3,"brass")

func build_precinct():
	var y := floor_y
	block(0,-7.5,y-12,86,12,65,"floor",true)
	block(-20.15,27,y-12,45.7,12,4,"floor",true)
	block(27.15,27,y-12,31.7,12,4,"floor",true)
	var gate_x := 7.0
	arch(Vector3(gate_x,y,29),Vector3.RIGHT,17,7.6,5.7,3.6,13.7,5.0)
	merlons(Vector3(gate_x,y+13.7,29),Vector3.RIGHT,17)
	for sign_value in [-1,1]:
		tower(gate_x+sign_value*8.2,29,3.7,16.5+sign_value*.8,true)
		banner(gate_x+sign_value*5.7,31.65,y+10.3,1.35,4.4)
	for bounds in [[-43.0,-1.5],[15.5,43.0]]:
		var w: float = bounds[1]-bounds[0]
		var mid: float = (bounds[1]+bounds[0])/2
		block(mid,29,y-.10,w,8.8,2.3,"wall",true)
		block(mid,29,y+8.25,w,.48,2.76,"trim")
		merlons(Vector3(mid,y+8.7,29),Vector3.RIGHT,w)
		for j in floori(w/8):
			var px := mid+w*((j+.5)/floori(w/8)-.5)
			block(px,30.13,y-13,1.15,18.1,.88,"wall",true)
			block(px,30.13,y+4.9,1.28,.34,1.02,"trim")
			block(px,30.08,y+5.2,.82,2.35,.70,"wall")
	for s in [-1,1]:
		block(s*42,-5.5,y,2.15,9.8,69,"wall",true)
		merlons(Vector3(s*42,y+9.8,-5.5),Vector3.BACK,69)
		tower(42*s,29,4.35,forms.randf_range(12.4,16.4),s==side)
		tower(42*s,-40,4.7,forms.randf_range(18,22),s!=side)
	block(0,-40,y,84,11,2.2,"wall",true)
	merlons(Vector3(0,y+11,-40),Vector3.RIGHT,84)
	ramp_z(gate_x,8.6,50,25,apron_y,y+0.03)
	for s in [-1,1]:
		var a := Vector3(gate_x+s*4.39,apron_y+.7,50)
		var b := Vector3(gate_x+s*4.39,y+.7,25)
		kit.beam(a,b,.29,.37,"trim")
		for i in 5:
			var v := a.lerp(b,i/4.0)
			block(v.x,v.z,v.y-.82,.46,1.25,.46,"wall",true)

func roof(x: float,z: float,y: float,w: float,d: float,h: float):
	# The underside stays open over the hall. Thick gable ends close the attic.
	for s in [-1,1]:
		var a := Vector3(x+s*w/2,y,z-d/2)
		var b := Vector3(x+s*w/2,y,z+d/2)
		var c := Vector3(x,y+h,z+d/2)
		var e := Vector3(x,y+h,z-d/2)
		kit.face([a,b,c,e],Vector3(s,1,0),"slate",false)
		# Each side needs its own lightmap texels to keep daylight above the roof.
		var inset := Vector3.DOWN*.11
		kit.face([a+inset,b+inset,c+inset,e+inset],Vector3(-s,-1,0),"wood",false)
		kit.beam(a,b,0.46,0.48,"trim")
		for j in range(1,5):
			kit.beam(a.lerp(e,j/5.0),b.lerp(c,j/5.0),.15,.16,"slate")
	for s in [-1,1]:
		var front: float = z+s*(d/2-.55)
		var ridge := Vector3(x,y+h,front)
		var a := Vector3(x-w/2,y,front)
		var b := Vector3(x+w/2,y,front)
		kit.face([a,b,ridge],Vector3(0,0,s),"wall",false)
		var inner := Vector3(0,0,-s*.11)
		kit.face([a+inner,b+inner,ridge+inner],Vector3(0,0,-s),"wall",false)
		kit.beam(a,ridge,.52,.52,"trim")
		kit.beam(b,ridge,.52,.52,"trim")
	kit.beam(Vector3(x,y+h,z-d/2-.20),Vector3(x,y+h,z+d/2+.20),.40,.43,"brass")

func side_windows(x: float,z: float,y: float,d: float,height: float,bays: int):
	var bay := d/bays
	for i in bays:
		var center := z-d/2+bay*(i+.5)
		var sill := height*0.37
		block(x,center,y,1.15,sill,bay,"wall",true)
		arch(Vector3(x,y+sill,center),Vector3.BACK,bay,2.15,height*.30,height*.18,height-sill,1.15)
		block(x,center,y+sill,0.21,height*.42,.14,"trim")
		strip(Vector3(x,y+sill+height*.28,center),Vector3.BACK,2.12,.13,.21,"trim")

func buttress(x: float,z: float,y: float,h: float):
	block(x,z,y,1.85,h*.56,1.65,"wall",true)
	block(x,z,y+h*.53,2.02,.43,1.82,"trim")
	block(x,z,y+h*.56,1.19,h*.42,1.25,"wall")
	kit.drum(x,z,y+h*.96,y+h+2.1,1.0,.05,4,"slate")

func build_nave():
	var y := floor_y+4.0
	var z := -26.0
	var h := 15.4
	block(0,z,y-4.04,29,4.04,28.1,"floor",true)
	ramp_z(0,7.2,3,-12.2,floor_y+.035,y+.035)
	arch(Vector3(0,y,-12),Vector3.RIGHT,29,6.5,5.3,3.7,h,1.5)
	for s in [-1,1]:
		side_windows(s*14.05,z,y,28,h,4)
		for zp in [-15.5,-22.5,-29.5,-36.5]:
			buttress(s*15.1,zp,y,h*.83)
			var foot := Vector3(s*11.4,y,zp)
			kit.drum(foot.x,zp,y,y+7.4,.71,.56,8,"trim",true)
			kit.drum(foot.x,zp,y+7.35,y+7.85,.64,.94,8,"trim")
			var prev := foot+Vector3.UP*7.85
			for k in range(1,8):
				var t := k/7.0
				var next := Vector3(lerpf(foot.x,0,t),y+7.85+9*pow(t,.61),zp)
				kit.beam(prev,next,.53,.62,"trim")
				prev = next
		tower(s*13.6,-38.2,3.9,forms.randf_range(23,29),true)
		banner(s*7.0,-11.12,y+12.0,2.0,6.7)
	block(0,-39.6,y,28,15.4,1.05,"wall",true)
	roof(0,z,y+h,31.0,30.2,9.4)
	# A pierced crossing lantern marks the boss hall above the curtain wall.
	var lantern := y+h+6.0
	block(0,-30,lantern,7.0,3.2,7.0,"wall")
	block(0,-30,lantern+2.8,7.8,.65,7.8,"trim")
	for s in [-1,1]:
		arch(Vector3(0,lantern+3.45,-30+s*3.3),Vector3.RIGHT,7.1,3.35,2.45,2.10,5.55,.64,false)
		arch(Vector3(s*3.3,lantern+3.45,-30),Vector3.BACK,7.1,3.35,2.45,2.10,5.55,.64,false)
		for t in [-1,1]:
			kit.drum(s*3.4,-30+t*3.4,lantern+6.7,lantern+10.3,.77,.59,8,"trim")
			kit.drum(s*3.4,-30+t*3.4,lantern+10.3,lantern+12.4,.81,0,8,"slate")
	kit.drum(0,-30,lantern+8.95,lantern+10.2,5.2,3.9,8,"slate")
	kit.drum(0,-30,lantern+10.2,lantern+21.9,3.9,.17,8,"slate")
	kit.drum(0,-30,lantern+21.9,lantern+24.7,.24,.02,8,"brass")
	# Stone offsets, deep portal reveals and slender finials break up the westwork.
	for s in [-1,1]:
		for i in 2:
			var x: float = s*(4.2+i*7.3)
			var hgt := 12.8 if i==0 else 17.2
			buttress(x,-10.98,y,hgt)
			kit.drum(x,-10.98,y+hgt+.55,y+hgt+3.7,.46,.04,8,"trim")
		var a := Vector3(s*5.7,y+8.2,-10.85)
		kit.beam(a,Vector3(0,y+12.8,-10.85),.59,.50,"trim")
		for j in 4:
			var p := Vector3(s*10.8,y+9.2,-16.5-j*6.0)
			kit.beam(p,p+Vector3(-s*10.8,7.8,-2.9),.27,.32,"wood")
			kit.beam(p,p+Vector3(-s*10.8,7.8,2.9),.27,.32,"wood")
	# Rose tracery, visible from the court and again in the apse.
	rose(Vector3(0,y+16.5,-10.95),2.2)
	rose(Vector3(0,y+10.1,-38.94),3.7)
	# A seated figure can be staged on the dais outside the two arena circuits.
	block(0,-37.3,y,6.9,.19,4.0,"trim",true)
	block(0,-37.7,y+.19,5.4,.19,3.05,"floor",true)
	block(0,-37.55,y+.38,2.10,.72,1.55,"wood",true)
	block(0,-38.07,y+1.08,2.10,2.40,.33,"wood",true)
	block(0,-37.87,y+1.14,1.47,2.17,.12,"cloth")
	for s in [-1,1]:
		block(s*.98,-37.45,y+1.06,.26,.49,1.41,"brass",true)
		kit.drum(s*1.05,-38.07,y+.4,y+3.78,.18,.14,8,"brass")
		kit.drum(s*1.05,-38.07,y+3.78,y+4.23,.24,0,8,"brass")
		kit.beam(Vector3(s*1.02,y+3.45,-38.07),Vector3(0,y+4.1,-38.07),.16,.18,"brass")
	for s in [-1,1]:
		banner(s*6.3,-38.94,y+12.8,1.65,6.0)
		for zp in [-17,-32]:
			brazier(s*9.7,zp,y)
	for radius in [4.4,4.66,7.0]:
		for i in 32:
			var a := TAU*i/32
			var b := TAU*(i+1)/32
			kit.beam(Vector3(radius*cos(a),y+.035,-29+radius*sin(a)),Vector3(radius*cos(b),y+.035,-29+radius*sin(b)),.09,.045,"brass")

func rose(c: Vector3,r: float):
	var n := Vector3.BACK
	for i in 32:
		var a := TAU*i/32
		var b := TAU*(i+1)/32
		var u := Vector3(cos(a),sin(a),0)
		var v := Vector3(cos(b),sin(b),0)
		kit.face([c,c+u*r,c+v*r],n,"iron",false)
		kit.beam(c+u*r,c+v*r,.30,.26,"trim")
	for i in 8:
		var a := TAU*i/8
		var u := Vector3(cos(a),sin(a),0)
		var v := Vector3(-sin(a),cos(a),0)
		var ctr := c+n*.12
		var petal := [ctr+u*r*.19,ctr+u*r*.55+v*r*.19,ctr+u*r*.85+v*r*.12,ctr+u*r*.93,ctr+u*r*.85-v*r*.12,ctr+u*r*.55-v*r*.19]
		kit.face(petal,n,"glass" if i%2==0 else "ruby",false)
		for j in petal.size(): kit.beam(petal[j],petal[(j+1)%petal.size()],r*.039,.094,"trim")
		kit.face([ctr,ctr+u*r*.18,ctr+Vector3(cos(a+TAU/8),sin(a+TAU/8),0)*r*.18],n,"amber",false)

func brazier(x: float,z: float,y: float):
	kit.drum(x,z,y,y+.40,.67,.59,8,"trim",true)
	kit.drum(x,z,y+.40,y+1.5,.25,.20,8,"iron")
	kit.drum(x,z,y+1.5,y+1.91,.25,.60,8,"brass")
	kit.drum(x,z,y+1.88,y+2.62,.38,0,7,"light")
	firelight(Vector3(x,y+2.88,z),16.0,16.0)

func firelight(at: Vector3,energy: float,reach: float):
	var lamp := OmniLight3D.new()
	lamp.position = at
	lamp.light_color = Color("#ffc68f")
	lamp.light_energy = energy
	lamp.light_indirect_energy = 1.4
	lamp.light_size = .28
	lamp.omni_range = reach
	lamp.light_bake_mode = Light3D.BAKE_STATIC
	lamp.shadow_enabled = true
	add_child(lamp)

func build_wing():
	var x := float(side*28)
	var y := floor_y+2.4
	var back := -22.0 if has_vestry else -15.0
	var front := 10.0
	var z := (front+back)/2
	var d := front-back
	block(x,z,floor_y-.04,18.2,2.44,d,"floor",true)
	ramp_z(x,4.8,18,front-.2,floor_y+.04,y+.04)
	arch(Vector3(x,y,front),Vector3.RIGHT,18.3,4.8,3.8,2.7,9.6,1.1)
	arch(Vector3(x,y,2),Vector3.RIGHT,18.2,4.6,3.4,2.4,9.4,1.0)
	side_windows(side*37,z,y,d,9.6,3)
	var inner := float(side*19)
	var left := crossing-back
	var right := front-crossing
	var gap := 5.2
	block(inner,back+(left-gap/2)/2,y,1.1,9.6,left-gap/2,"wall",true)
	block(inner,front-(right-gap/2)/2,y,1.1,9.6,right-gap/2,"wall",true)
	arch(Vector3(inner,y,crossing),Vector3.BACK,gap,3.8,3.3,2,9.6,1.1)
	# Offset low steps under the postern; broad treads share visible/physical geometry.
	for i in 12:
		var top := floor_y+(i+1)*.20
		block(side*(13.25+i*.5),crossing,floor_y-.02,.51,top-floor_y+.02,4.0,"floor",true)
	block(x,back,y,18,9.6,1.0,"wall",true)
	if has_vestry: arch(Vector3(x,y,-13),Vector3.RIGHT,18,3.5,3.1,2,9.4,1)
	roof(x,z,y+9.6,19.7,d+1.5,6.1)
	for i in 3:
		buttress(side*37.8,lerpf(back+2,front-2,i/2.0),y,8.2)
	banner(x+4.8,front+.64,y+7.8,1.55,4.0)
	brazier(x+side*4.5,crossing-2.0,y)
	if has_vestry: brazier(x+side*5.8,-18.3,y)
	var altar_z := back+1.1
	arch(Vector3(x,y,altar_z),Vector3.RIGHT,10.6,6.2,3.15,2.95,7.0,.75)
	for t in [-1,1]:
		kit.drum(x+t*3.72,altar_z+.60,y,y+3.30,.39,.30,8,"trim")
		kit.drum(x+t*3.72,altar_z+.60,y+3.30,y+3.65,.32,.56,8,"brass")
		banner(x+t*4.49,altar_z+.47,y+6.40,.95,2.78)
		kit.beam(Vector3(x+t*3.6,y+5.3,altar_z+.49),Vector3(x,y+7.55,altar_z+.49),.23,.29,"trim")
		for j in 3:
			var px: float = x+t*(1.9+j*.34)
			kit.drum(px,altar_z+.35,y,y+.70,.18,.22,6,"trim")
			kit.drum(px,altar_z+.35,y+.70,y+1.03+.11*j,.075,.065,6,"brass")
			kit.drum(px,altar_z+.35,y+1.03+.11*j,y+1.22+.11*j,.075,0,6,"light")
	rose(Vector3(x,y+3.85,back+.57),1.48)
	for t in [-1,1]: firelight(Vector3(x+t*2.3,y+1.74,altar_z+.75),5.2,9.0)
	for zp in [-8.6,-3.8,5.7]:
		# Wall-side reading stands leave the axial passage clear.
		var desk: float = x+side*6.2
		block(desk,zp,y,1.10,.84,.93,"wood",true)
		block(desk,zp,y+.84,1.65,.15,1.20,"trim",true)
		block(desk,zp-.06,y+1.00,.57,.15,.72,"cloth")
		block(desk,zp-.06,y+1.15,.51,.035,.65,"brass")
		for t in [-1,1]:
			var edge: float = x+t*7.96
			kit.drum(edge,zp,y,y+4.9,.35,.29,8,"trim")
			kit.beam(Vector3(edge,y+4.9,zp),Vector3(x,y+10.3,zp),.31,.40,"wood")
	kit.beam(Vector3(x,y+10.2,back+.5),Vector3(x,y+10.2,front-.5),.35,.51,"wood")
	for zp in [-5.8,5.4]:
		kit.beam(Vector3(x,y+10.25,zp),Vector3(x,y+6.3,zp),.08,.08,"iron")
		kit.drum(x,zp,y+6.15,y+6.34,.69,.88,8,"brass")
		kit.drum(x,zp,y+6.34,y+6.76,.38,.06,8,"light")
		firelight(Vector3(x,y+6.09,zp),8.0,11.0)

func build_lodgings():
	var x := float(-side*29)
	var y := floor_y
	# The structural deck belongs to the courtyard. Its indoor finish receives GI.
	var deck_y := y+.025
	kit.face([Vector3(x-7,deck_y,-10),Vector3(x+7,deck_y,-10),Vector3(x+7,deck_y,8.15),Vector3(x-7,deck_y,8.15)],Vector3.UP,"floor",false)
	# A second, accessible household range and its transverse open cloister.
	arch(Vector3(x,y,8),Vector3.RIGHT,14,4.2,3.3,2.2,8.2,1.0)
	block(x,-10,y,14,3.6,.9,"wall",true)
	arch(Vector3(x,y+3.6,-10),Vector3.RIGHT,14,4.1,1.95,1.9,4.6,.9)
	for s in [-1,1]: side_windows(x+s*6.8,-1,y,18,8.2,3)
	roof(x,-1,y+8.2,15.6,20,5.1)
	var table := x+3.8
	block(table,-1,y,1.0,.88,4.40,"wood",true)
	block(table,-1,y+.88,1.55,.15,4.85,"wood",true)
	block(table-1.2,-1,y,.42,.48,4.4,"wood",true)
	# Lamps at the table and the upper landing give the two floors separate pools of light.
	for pos in [Vector3(table,y+3.7,-.8),Vector3(x+3.2,y+6.25,-7.7)]:
		kit.beam(pos+Vector3.UP*.65,Vector3(pos.x,y+8.1,pos.z),.065,.065,"iron")
		kit.drum(pos.x,pos.z,pos.y+.44,pos.y+.62,.44,.30,8,"iron")
		kit.drum(pos.x,pos.z,pos.y,pos.y+.44,.16,.13,8,"light")
		kit.drum(pos.x,pos.z,pos.y-.12,pos.y,.32,.25,8,"brass")
		firelight(pos+Vector3.DOWN*.24,12.0,13.0)
	# A gallery overlaps the ground floor. The stair and both decks have collision.
	ramp_z(x-4.7,2.2,6.0,-5.75,y+.035,y+3.82)
	block(x,-7.6,y+3.42,13.0,.38,3.9,"wood",true)
	block(x+1.05,-5.73,y+3.80,10.65,.18,.20,"wood",true)
	block(x+1.05,-5.73,y+4.76,10.65,.14,.17,"wood")
	for i in 9:
		block(x-4.1+i*1.30,-5.73,y+3.9,.115,.92,.13,"wood",true)
	for t in [-1,1]:
		block(x+t*5.7,-7.7,y,.33,3.42,.33,"wood",true)
	block(x+4.5,-8.0,y+7.5,1.75,7.0,2.0,"wall")
	block(x+4.5,-8.0,y+14.4,2.0,.42,2.3,"trim")
	for i in 4:
		var xp := x+(i-1.5)*3.25
		arch(Vector3(xp,y,14),Vector3.RIGHT,3.25,2.36,2.6,1.45,4.55,.82)
	block(x,11,y+4.55,14,0.52,7.1,"slate")
func build_keep_towers():
	var y := floor_y
	var high_keep := forms.randf_range(39,44)
	tower(-side*27,-28,5.3,high_keep,true)
	for angle in [0.0,TAU/3,2*TAU/3]:
		var tx: float = -side*27+cos(angle)*4.3
		var tz := -28+sin(angle)*4.3
		kit.drum(tx,tz,y+high_keep-8.5,y+high_keep-5.6,.25,1.23,8,"trim")
		kit.drum(tx,tz,y+high_keep-5.6,y+high_keep+1.4,1.23,1.12,8,"wall")
		kit.drum(tx,tz,y+high_keep+1.4,y+high_keep+5.5,1.48,0,8,"slate")
	tower(side*28,-30,4.9,forms.randf_range(20,26),false)

func add_gate(at: Vector3,width: float,turn: bool,label: String):
	var body := StaticBody3D.new()
	body.name = label
	body.position = at
	if turn: body.rotation.y = PI/2
	body.collision_layer = 8
	body.collision_mask = 0
	var gate_mesh := Masonry.new()
	var height := 5.45 if turn else 8.65
	for i in range(ceili(width/.38)):
		var x := (i+.5)*width/ceili(width/.38)-width/2
		var h := height*(.70+.28*pointed(x/(width/2)))
		gate_mesh.box(Vector3(x,h/2,0),Vector3(.12,h,.18),"iron")
	for y in [0.65,2.0,3.35]:
		gate_mesh.box(Vector3(0,y,0),Vector3(width,.14,.22),"brass")
	var visual := MeshInstance3D.new()
	visual.mesh = gate_mesh.bake_visual()
	body.add_child(visual)
	var collider := CollisionShape3D.new()
	var shape := BoxShape3D.new()
	shape.size = Vector3(width,height,.30)
	collider.position.y = height/2
	collider.shape = shape
	body.add_child(collider)
	add_child(body)
	doors.append(body)

func add_seal():
	var p: Vector3 = markers.Quest
	relic = MeshInstance3D.new()
	var gold := Masonry.new()
	for i in 16:
		var a := TAU*i/16
		var b := TAU*(i+1)/16
		var u := Vector3(cos(a),sin(a),0)
		var v := Vector3(cos(b),sin(b),0)
		gold.beam(u*.47,v*.47,.072,.10,"brass")
		if i%2==0: gold.beam(u*.47,u*.58,.068,.068,"brass")
	gold.beam(Vector3(0,-.43,0),Vector3(0,.39,0),.075,.095,"brass")
	for s in [-1,1]:
		gold.beam(Vector3(0,-.20,0),Vector3(s*.30,.11,0),.075,.09,"brass")
		gold.beam(Vector3(0,.07,0),Vector3(s*.19,.26,0),.07,.08,"brass")
	gold.drum(0,.04,-.105,.07,.08,.11,6,"amber")
	gold.drum(0,.04,.07,.21,.11,0,6,"light")
	relic.mesh = gold.bake_visual()
	relic.position = p+Vector3.UP*1.65
	add_child(relic)

func can_take_seal(world_eye: Vector3) -> bool:
	return ready_to_visit and not acquired and to_local(world_eye).distance_to(relic.position) < 2.8

func take_seal(world_eye: Vector3) -> bool:
	if not can_take_seal(world_eye): return false
	acquired = true
	relic.hide()
	for door in doors:
		door.collision_layer = 0
		door.hide()
	return true
