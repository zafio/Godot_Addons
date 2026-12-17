@tool
extends EditorPlugin
## Profiler Filter
## Adds a bar above the function list in Debugger > Profiler:
##
##   Search box   keeps rows whose name or script path contains the text
##                (case-insensitive). A matching category keeps all its rows.
##                Esc in the box clears it.
##   Show         All: every row.
##                Checked: only the rows ticked for the graph.
##                Selected Nodes: only functions from the scripts of
##                the nodes selected in the Scene dock (and their base scripts).
##   n / total    rows shown out of all rows.
##
## The Profiler rebuilds its list every time it updates, so the filter is
## applied again after each rebuild. Nothing in the profiler's data changes:
## rows are only hidden, and unhidden when the filter is cleared.
##
## Godot 4.8 lets you fold categories: a folded one opens when it has matches,
## and folds again when the filter is cleared.

enum Show { ALL, CHECKED, SELECTED_SCRIPTS }

## One entry per Profiler found (there's one per debugger session tab):
## {profiler, tree, bar, search, show, count, root_id, opened}
## opened: category signature -> true if we unfolded it for the current filter,
## false if it was already open. Each is opened once, so you can fold it again.
var _bars: Array = []
var _scan_ms := 0


func _enter_tree() -> void:
	EditorInterface.get_selection().selection_changed.connect(_on_selection_changed)
	set_process(true)


func _exit_tree() -> void:
	set_process(false)
	var sel := EditorInterface.get_selection()
	if sel.selection_changed.is_connected(_on_selection_changed):
		sel.selection_changed.disconnect(_on_selection_changed)
	for b in _bars:
		_remove_bar(b)
	_bars.clear()


func _process(_delta: float) -> void:
	# New debugger sessions add Profilers at any time: look for them now and then.
	var now := Time.get_ticks_msec()
	if now - _scan_ms > 1000:
		_scan_ms = now
		_scan()
	# The Profiler clears and refills its Tree on every update: a new root item
	# means the rows are new and the filter must be applied again.
	for b in _bars:
		if not is_instance_valid(b.tree):
			continue
		var root: TreeItem = b.tree.get_root()
		var id := root.get_instance_id() if root else 0
		if id != b.root_id:
			b.root_id = id
			_apply(b)


# ---------------------------------------------------------------- Finding the Profiler

func _scan() -> void:
	# Forget Profilers that were freed (debugger session closed).
	for i in range(_bars.size() - 1, -1, -1):
		if not is_instance_valid(_bars[i].profiler) or not is_instance_valid(_bars[i].tree):
			_bars.remove_at(i)
	for p in _find_all(EditorInterface.get_base_control(), "EditorProfiler"):
		var known := false
		for b in _bars:
			if b.profiler == p:
				known = true
		if not known:
			var b := _add_bar(p)
			if not b.is_empty():
				_bars.append(b)


static func _find_all(n: Node, cls: String, out: Array = []) -> Array:
	if n.get_class() == cls:
		out.append(n)
	for c in n.get_children(true):
		_find_all(c, cls, out)
	return out


## The function list: the Tree at the start of the Profiler's HSplitContainer.
static func _profiler_tree(profiler: Node) -> Tree:
	for c in profiler.get_children(true):
		if c is HSplitContainer:
			for t in c.get_children(true):
				if t is Tree:
					return t
	return null


# ---------------------------------------------------------------- The bar

## Puts the Tree into a VBox with the filter bar above it, in the Tree's place.
func _add_bar(profiler: Node) -> Dictionary:
	var tree := _profiler_tree(profiler)
	if tree == null:
		return {}
	var split := tree.get_parent()
	var index := tree.get_index(true)
	var s := EditorInterface.get_editor_scale()

	var vb := VBoxContainer.new()
	vb.name = "ProfilerFilter"
	vb.custom_minimum_size = tree.custom_minimum_size
	vb.size_flags_horizontal = tree.size_flags_horizontal
	vb.size_flags_vertical = Control.SIZE_EXPAND_FILL
	vb.add_theme_constant_override("separation", int(4 * s))

	var bar := HBoxContainer.new()
	vb.add_child(bar)

	var search := LineEdit.new()
	search.placeholder_text = "Filter functions"
	search.clear_button_enabled = true
	search.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	search.custom_minimum_size.x = 80 * s
	search.right_icon = EditorInterface.get_editor_theme().get_icon("Search", "EditorIcons")
	bar.add_child(search)

	var show := OptionButton.new()
	show.add_item("All", Show.ALL)
	show.add_item("Checked", Show.CHECKED)
	show.add_item("Selected Nodes", Show.SELECTED_SCRIPTS)
	show.tooltip_text = "All: every row.\nChecked: only the rows ticked for the graph.\nSelected Nodes: only functions from the scripts of the nodes selected in the Scene dock."
	show.fit_to_longest_item = false
	bar.add_child(show)

	var count := Label.new()
	count.add_theme_color_override("font_color", EditorInterface.get_editor_theme().get_color("font_disabled_color", "Editor"))
	bar.add_child(count)

	split.add_child(vb)
	split.move_child(vb, index)
	tree.reparent(vb, false)
	tree.size_flags_vertical = Control.SIZE_EXPAND_FILL

	var b := {
		profiler = profiler, tree = tree, box = vb, split = split, index = index,
		search = search, show = show, count = count, root_id = 0, opened = {},
	}
	search.text_changed.connect(func(_t: String) -> void: _filter_changed(b))
	search.gui_input.connect(func(e: InputEvent) -> void: _on_search_input(e, b))
	show.item_selected.connect(func(_i: int) -> void: _filter_changed(b))
	# Unticking a row while showing Checked hides it right away.
	tree.item_edited.connect(func() -> void: _apply.call_deferred(b))
	_apply(b)
	return b


## Moves the Tree back where it was and frees the bar.
func _remove_bar(b: Dictionary) -> void:
	if is_instance_valid(b.tree):
		_show_all(b.tree.get_root())
		_refold(b)
		if is_instance_valid(b.split):
			b.tree.reparent(b.split, false)
			b.split.move_child(b.tree, b.index)
	if is_instance_valid(b.box):
		b.box.queue_free()


func _on_search_input(e: InputEvent, b: Dictionary) -> void:
	var k := e as InputEventKey
	if k and k.pressed and k.keycode == KEY_ESCAPE and not b.search.text.is_empty():
		b.search.clear()
		_filter_changed(b)
		b.search.accept_event()


func _on_selection_changed() -> void:
	for b in _bars:
		if is_instance_valid(b.show) and b.show.get_selected_id() == Show.SELECTED_SCRIPTS:
			_filter_changed(b)


# ---------------------------------------------------------------- Filtering

func _filter_changed(b: Dictionary) -> void:
	_refold(b)
	_apply(b)


## Folds the categories we opened again.
func _refold(b: Dictionary) -> void:
	var root: TreeItem = b.tree.get_root() if is_instance_valid(b.tree) else null
	var category := root.get_first_child() if root else null
	while category:
		if b.opened.get(category.get_metadata(0), false):
			category.collapsed = true
		category = category.get_next()
	b.opened.clear()


func _apply(b: Dictionary) -> void:
	if not is_instance_valid(b.tree):
		return
	var root: TreeItem = b.tree.get_root()
	if root == null:
		b.count.text = ""
		return
	var text: String = b.search.text.strip_edges()
	var mode: int = b.show.get_selected_id()
	var scripts := _selected_scripts() if mode == Show.SELECTED_SCRIPTS else {}
	var filtering := not text.is_empty() or mode != Show.ALL
	var shown := 0
	var total := 0
	var category := root.get_first_child()
	while category:
		var cat_text_hit := not text.is_empty() and category.get_text(0).containsn(text)
		var any := false
		var item := category.get_first_child()
		while item:
			total += 1
			var ok := _passes_mode(item, mode, scripts)
			if ok and not text.is_empty() and not cat_text_hit:
				ok = item.get_text(0).containsn(text) or str(item.get_metadata(1)).containsn(text)
			item.visible = ok
			if ok:
				shown += 1
				any = true
			item = item.get_next()
		# A category stays when it has rows left, or when it passes on its own
		# (e.g. the ticked "Frame Time" line with Checked).
		var cat_ok := any
		if not cat_ok and mode != Show.SELECTED_SCRIPTS and (text.is_empty() or cat_text_hit):
			cat_ok = _passes_mode(category, mode, scripts)
		category.visible = cat_ok
		var sig: Variant = category.get_metadata(0)
		if filtering and any and not b.opened.has(sig):
			b.opened[sig] = category.collapsed
			category.collapsed = false
		category = category.get_next()
	b.count.text = "%d / %d" % [shown, total] if filtering else ""


func _passes_mode(item: TreeItem, mode: int, scripts: Dictionary) -> bool:
	match mode:
		Show.CHECKED:
			return item.is_checked(0)
		Show.SELECTED_SCRIPTS:
			return scripts.has(str(item.get_metadata(1)))
	return true


## Script paths of the selected nodes, with their base scripts.
func _selected_scripts() -> Dictionary:
	var out := {}
	for n in EditorInterface.get_selection().get_selected_nodes():
		var s: Script = n.get_script()
		while s != null:
			if not s.resource_path.is_empty():
				out[s.resource_path] = true
			s = s.get_base_script()
	return out


static func _show_all(item: TreeItem) -> void:
	if item == null:
		return
	item.visible = true
	var c := item.get_first_child()
	while c:
		_show_all(c)
		c = c.get_next()
