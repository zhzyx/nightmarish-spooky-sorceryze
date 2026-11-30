extends SceneTree
var s
var c
var failures := []
var traveled := 0.0
var normal_input := false

func _initialize(): run.call_deferred()

func key(code: Key, down: bool):
	var e := InputEventKey.new()
	e.keycode = code
	e.physical_keycode = code
	e.pressed = down
	Input.parse_input_event(e)
	Input.flush_buffered_events()

func tap(code: Key):
	key(code,true)
	await physics_frame
	key(code,false)
	await physics_frame

func go(x: float,z: float, expect_block := false) -> bool:
	var target := Vector2(x,z)
	var stall := 0
	if normal_input: key(KEY_W,true)
	for i in 680:
		var before: Vector3 = c.to_local(s.camera.position)
		var d := target-Vector2(before.x,before.z)
		if d.length() < 0.31:
			if normal_input: key(KEY_W,false)
			if expect_block: failures.append("bypassed "+str(target))
			return not expect_block
		s.yaw = atan2(-d.x,-d.y)
		s.camera.rotation = Vector3(0,s.yaw,0)
		if normal_input:
			# A background window can lose a held synthetic key on focus changes.
			if not Input.is_physical_key_pressed(KEY_W): key(KEY_W,true)
			await physics_frame
		else:
			d = d.limit_length(.21)
			s.advance_walk(Vector3(d.x,0,d.y))
		var now: Vector3 = c.to_local(s.camera.position)
		var meters := Vector2(before.x-now.x,before.z-now.z).length()
		traveled += meters
		stall = stall+1 if meters < .001 else 0
		if stall > 4:
			var remaining := target-Vector2(now.x,now.z)
			if expect_block and remaining.length()>4.15: failures.append("blocked before reaching intended door "+str(now))
			if not expect_block:
				var step := remaining.normalized()*.1167
				var sample: Vector3 = s.castle_step(s.camera.position,Vector3(step.x,0,step.y))
				print("WALK_STALL key=",Input.is_physical_key_pressed(KEY_W)," step=",sample-s.camera.position," ground=",s.ground(s.camera.position.x+step.x,s.camera.position.z+step.y)," feet=",s.camera.position.y-2.0)
			if normal_input: key(KEY_W,false)
			if not expect_block: failures.append("stuck toward %s at %s"%[target,now])
			return expect_block
	if normal_input: key(KEY_W,false)
	failures.append("timed out "+str(target))
	return false

func run():
	change_scene_to_file("res://March.tscn")
	await scene_changed
	s = current_scene
	c = s.castle
	for i in 8: await physics_frame
	if not c.ready_to_visit:
		print("FAILED building")
		quit(1)
		return
	print("PLAN ",JSON.stringify(c.plan)," triangles ",c.triangle_count)
	if c.get_parent().mesh != null: failures.append("old castle still present")
	normal_input = OS.get_environment("CASTLE_INPUT") == "1"
	await tap(KEY_4)
	await tap(KEY_TAB)
	if not s.walk: failures.append("Tab did not enter walk mode")
	if not await go(7,20) or not await go(0,12):
		print("QAFAIL ",failures)
		quit(1)
		return
	await tap(KEY_E)
	if c.acquired: failures.append("seal collected from courtyard")
	var lodging: float = -c.side*29
	for point in [Vector2(0,20),Vector2(lodging+1.625,20),Vector2(lodging+1.625,11.5),Vector2(lodging,10),Vector2(lodging,0),Vector2(lodging,-7.7)]:
		if not await go(point.x,point.y): break
	var below: float = s.camera.position.y
	for point in [Vector2(lodging,6.7),Vector2(lodging-4.7,6.7),Vector2(lodging-4.7,-7.7),Vector2(lodging,-7.7)]:
		if not await go(point.x,point.y): break
	var gallery_rise: float = s.camera.position.y-below
	if absf(gallery_rise-3.8)>.11: failures.append("gallery vertical separation "+str(gallery_rise))
	for point in [Vector2(lodging-4.7,-7.7),Vector2(lodging-4.7,6.7),Vector2(lodging,10),Vector2(lodging+1.625,11.5),Vector2(lodging+1.625,20),Vector2(0,20),Vector2(0,12)]:
		if not await go(point.x,point.y): break
	await go(0,-15,true)
	await go(0,12)
	var side: int = c.side
	var cross_z: float = c.crossing
	await go(side*12,12)
	await go(side*12,cross_z)
	await go(side*22,cross_z,true)
	await go(side*12,cross_z)
	await go(0,12)
	var start := traveled
	var approach := [Vector2(side*5,20),Vector2(side*28,20),Vector2(side*28,7),Vector2(side*28,0)]
	if c.has_vestry: approach.append(Vector2(side*28,-13))
	approach.append(Vector2(side*27,c.quest_z+1.5))
	for point in approach:
		if not await go(point.x,point.y): break
	var original_length := traveled-start
	await tap(KEY_E)
	if not c.acquired: failures.append("seal did not unlock")
	var pause_at: Vector3 = s.camera.position
	await tap(KEY_TAB)
	await tap(KEY_TAB)
	if not s.walk or pause_at.distance_to(s.camera.position)>.05: failures.append("walk resume changed position")
	start = traveled
	var return_path := [Vector2(side*18,cross_z),Vector2(side*12,cross_z),Vector2(0,12)]
	if c.has_vestry:
		return_path.push_front(Vector2(side*27,cross_z))
		return_path.push_front(Vector2(side*28,-13))
	for point in return_path:
		await go(point.x,point.y)
	var shortcut_length := traveled-start
	if shortcut_length >= original_length: failures.append("shortcut length")
	for point in [Vector2(0,2),Vector2(0,-16),Vector2(-7,-22),Vector2(-7,-33),Vector2(0,-35),Vector2(7,-33),Vector2(7,-22),Vector2(0,-16),Vector2(0,3)]:
		if not await go(point.x,point.y): break
	print("CASTLE_QA ",JSON.stringify({"seed":c.layout_seed,"normal_keys":normal_input,"outbound_m":original_length,"shortcut_m":shortcut_length,"gallery_rise_m":gallery_rise,"side":side,"crossing":cross_z,"vestry":c.has_vestry,"triangles":c.triangle_count,"failures":failures}))
	quit(0 if failures.is_empty() else 1)
