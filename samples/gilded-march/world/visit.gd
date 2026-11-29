extends Node3D

@onready var camera: Camera3D = $Traveler
@onready var terrain: Terrain3D = $Terrain3D
@onready var info: Label = $Guide/Panel/Margin/Info
@onready var castle = $"Landmarks/风冠残堡/Windcrown"
var walk_capsule := CapsuleShape3D.new()
var recipe: Dictionary
var mode := 1
var walk := false
var yaw := 0.0
var pitch := 0.0
var capture := false
var resume_walk := false
var reloading_castle := false
const TITLES := ["南肩望台","金岬全景","七孔旧渡","风冠残堡"]

func ground(x: float, z: float) -> float:
	var y := terrain.data.get_surface_height(Vector3(x,0,z))
	return y if is_finite(y) else 0.0

func walk_eye_height(at: Vector3) -> float:
	var eye_height := ground(at.x, at.z) + 2.0
	if absf(at.x - 125.53) < 78 and absf(at.z + 65) < 3.75 and at.y > 73.0:
		return maxf(eye_height, 76.8)
	return eye_height

func _ready() -> void:
	walk_capsule.radius = 0.38
	walk_capsule.height = 1.74
	recipe = JSON.parse_string(FileAccess.get_file_as_string("res://design/astra-layout.json"))
	preset(3 if get_tree().has_meta("windcrown_preview_seed") else 1)
	capture = not OS.get_environment("MARCH_CAPTURE").is_empty()
	if capture:
		shoot.call_deferred()

func preset(idx: int) -> void:
	mode=idx
	walk=false
	resume_walk=false
	Input.mouse_mode=Input.MOUSE_MODE_VISIBLE
	var spawn: Dictionary=recipe.spawn
	var keep: Dictionary=recipe.keep
	var eye:=Vector3.ZERO
	var aim:=Vector3.ZERO
	match idx:
		0:
			eye=Vector3(spawn.x,ground(spawn.x,spawn.z)+2.15,spawn.z)
			aim=Vector3(-56,137,-245)
			camera.fov=58
		1:
			eye=Vector3(367,366,579)
			aim=Vector3(-65,86,-142)
			camera.fov=56
		2:
			eye=Vector3(55,ground(55,42)+6,42)
			aim=Vector3(101,81,-97)
			camera.fov=60
		3:
			eye=Vector3(-166,ground(-166,-166)+4.3,-166)
			aim=Vector3(keep.x,ground(keep.x,keep.z)+32,keep.z)
			camera.fov=69
	camera.position=eye
	camera.look_at(aim)
	yaw=camera.rotation.y
	pitch=camera.rotation.x
	overlay()

func overlay() -> void:
	var hints: String = "WASD 行走     鼠标转向     Shift 加速     Tab 释放鼠标" if walk else "1  南肩     2  鸟瞰     3  旧渡     4  堡门     ·     Tab 步行     H 隐藏提示"
	if walk and on_castle_hill(camera.position):
		var p: Vector3 = castle.to_local(camera.position)
		if castle.can_take_seal(camera.position):
			hints = "E  取风冠印契"
		elif not castle.acquired:
			hints = "寻回印契  ·  穿过南门，沿%s侧台阶进入藏印堂" % ("西" if castle.side < 0 else "东")
		elif absf(p.x) < 14 and p.z < -13 and p.z > -40:
			hints = "风冠王座厅    ·    Boss 场地"
		else:
			hints = "印契已取得  ·  侧门捷径已开，沿中庭石阶进入王座厅"
	var title: String = TITLES[mode]
	if mode == 3:
		title += "    ·    种子 "+str(castle.layout_seed)
		if not walk: hints = "Tab  从南门步行     R  随机生成并重置本次任务     1–4  切换视角"
	info.text="金岬荒境    /    "+title+"\n"+hints

func _unhandled_input(e: InputEvent) -> void:
	if capture:return
	if e is InputEventKey and e.pressed and not e.echo:
		match e.keycode:
			KEY_1,KEY_2,KEY_3,KEY_4:preset(e.keycode-KEY_1)
			KEY_H:$Guide.visible=not $Guide.visible
			KEY_E:
				if walk and castle.take_seal(camera.position): overlay()
			KEY_R:
				if mode == 3 and not walk and not reloading_castle:
					var next_seed := randi_range(1,2147483646)
					if next_seed == castle.layout_seed: next_seed -= 1
					get_tree().set_meta("windcrown_preview_seed",next_seed)
					reloading_castle = true
					get_tree().reload_current_scene.call_deferred()
			KEY_TAB:
				if not walk and mode==1:
					preset(0)
				walk=not walk
				if walk:
					if mode==3 and not resume_walk and castle.ready_to_visit:
						var entry: Vector3 = castle.to_global(Vector3(7,castle.apron_y+2.0,50.7))
						camera.position = entry
						camera.look_at(castle.to_global(Vector3(7,castle.floor_y+2.3,25)))
						yaw = camera.rotation.y
						pitch = camera.rotation.x
					if not resume_walk: camera.position.y = walk_eye_height(camera.position)
					resume_walk=true
				Input.mouse_mode=Input.MOUSE_MODE_CAPTURED if walk else Input.MOUSE_MODE_VISIBLE
				overlay()
			KEY_ESCAPE:
				if walk:
					walk=false
					Input.mouse_mode=Input.MOUSE_MODE_VISIBLE
					overlay()
				else:get_tree().quit()
	if e is InputEventMouseMotion and walk:
		yaw-=e.relative.x*.0022
		pitch=clampf(pitch-e.relative.y*.0022,-1.28,1.33)
		camera.rotation=Vector3(pitch,yaw,0)

func on_castle_hill(p: Vector3) -> bool:
	if not castle.ready_to_visit: return false
	var local: Vector3 = castle.to_local(p)
	return absf(local.x) < 50 and local.z > -48 and local.z < 57

func castle_step(eye: Vector3, displacement: Vector3) -> Vector3:
	var target := eye+displacement
	var feet := eye.y-2.0
	var physics := get_world_3d().direct_space_state
	var ray := PhysicsRayQueryParameters3D.create(Vector3(target.x,feet+0.48,target.z),Vector3(target.x,feet-1.25,target.z),8)
	var support := physics.intersect_ray(ray)
	var next_floor := ground(target.x,target.z)
	if not support.is_empty() and support.normal.y > 0.60:
		next_floor = maxf(next_floor,support.position.y)
	if next_floor-feet > .49: return eye
	target.y = next_floor+2.0
	var test := PhysicsShapeQueryParameters3D.new()
	test.shape = walk_capsule
	test.collision_mask = 8
	test.transform.origin = eye-Vector3.UP*(2.0-.87-.255)
	test.motion = target-eye
	if physics.cast_motion(test)[0] < .999: return eye
	test.transform.origin += test.motion
	test.motion = Vector3.ZERO
	if not physics.intersect_shape(test,1).is_empty(): return eye
	return target

func advance_walk(displacement: Vector3):
	var start := camera.position
	if on_castle_hill(start) or on_castle_hill(start+displacement):
		var steps := maxi(1,ceili(displacement.length()/.22))
		var delta := displacement/steps
		for i in steps:
			var next := castle_step(camera.position,delta)
			if next.is_equal_approx(camera.position) and absf(delta.x)>.001 and absf(delta.z)>.001:
				next = castle_step(camera.position,Vector3(delta.x,0,0))
				next = castle_step(next,Vector3(0,0,delta.z))
			camera.position = next
		overlay()
		return
	var next := start+displacement
	next.x=clampf(next.x,-750,750)
	next.z=clampf(next.z,-750,750)
	next.y=walk_eye_height(next)
	camera.position=next

func _process(dt: float) -> void:
	if walk and not on_castle_hill(camera.position): read_walk_input(dt)

func _physics_process(dt: float) -> void:
	if walk and on_castle_hill(camera.position): read_walk_input(dt)

func read_walk_input(dt: float) -> void:
	if not walk:return
	var v:=Vector2(float(Input.is_physical_key_pressed(KEY_D))-float(Input.is_physical_key_pressed(KEY_A)),float(Input.is_physical_key_pressed(KEY_S))-float(Input.is_physical_key_pressed(KEY_W))).normalized()
	if v==Vector2.ZERO:return
	advance_walk(Basis(Vector3.UP,yaw)*Vector3(v.x,0,v.y)*dt*(24.0 if Input.is_key_pressed(KEY_SHIFT) else 7.0))

func shoot() -> void:
	$Guide.hide()
	for i in 4:
		preset(i)
		for frame in 22:
			await get_tree().process_frame
		await RenderingServer.frame_post_draw
		var im:=get_viewport().get_texture().get_image()
		var err:=im.save_png(OS.get_environment("MARCH_CAPTURE").path_join(["01-south","02-overview","03-crossing","04-keep"][i]+".png"))
		print("CAPTURE ",i," ",err," region_count ",terrain.data.get_region_count()," camera ",camera.position)
		if err!=OK or terrain.data.get_region_count()!=16:
			get_tree().quit(1)
			return
	get_tree().quit()
