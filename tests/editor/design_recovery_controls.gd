
# Shared native recovery probes. The composer can move into the sidebar on restore.
func _recovery_control_951(pattern: String, recursive := true, owned := false):
	var control = dock.find_child(pattern, recursive, owned)
	if control != null:
		return control
	var sidebar = root.find_child("AIWorkbenchSidebar", true, false)
	return sidebar.find_child(pattern, recursive, owned) if sidebar != null else null

func _recovery_labels_951() -> Array:
	var labels: Array = dock.find_children("*", "RichTextLabel", true, false)
	var sidebar = root.find_child("AIWorkbenchSidebar", true, false)
	if sidebar != null:
		labels.append_array(sidebar.find_children("*", "RichTextLabel", true, false))
	return labels
