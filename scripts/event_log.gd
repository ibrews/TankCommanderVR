# Autoload "EventLog": lightweight structured play-session log, written to
# user://events.jsonl (on Quest: /sdcard/Android/data/com.agilelens.tankcommandervr/
# files/events.jsonl — same user:// convention as tune.gd's tuning.cfg). Exists
# because Alex plays solo with nobody watching; this is what lets a future
# session see "what actually happened" without live narration. Deliberately
# NOT a network upload — embedding any upload credential (GitHub token, etc.)
# in a shipped, MIT-licensed public-repo APK is extractable by anyone who
# pulls the .apk, so this stays a local file pulled via adb/HzOSDevMCP
# (`pull_file` / `list_device_files`) instead. One JSON object per line, so a
# partially-written last line from a hard kill never corrupts earlier history.
extends Node

const PATH := "user://events.jsonl"
const MAX_LINES := 2000   # rotate before this grows unbounded across months of play

func _ready() -> void:
	_trim()
	log_event("app_start", {"version": BuildInfo.VERSION, "code": BuildInfo.CODE, "built": BuildInfo.BUILT})

func log_event(kind: String, data: Dictionary = {}) -> void:
	var entry := {"t": Time.get_datetime_string_from_system(true), "kind": kind}
	for k in data:
		entry[k] = data[k]
	_append_line(JSON.stringify(entry))

# Append only: this runs mid-fight (every wave), and rewriting up to 2000 lines
# each time was a visible hitch waiting to happen on a headset's flash.
func _append_line(line: String) -> void:
	var f := FileAccess.open(PATH, FileAccess.READ_WRITE if FileAccess.file_exists(PATH) else FileAccess.WRITE)
	if f:
		f.seek_end()
		f.store_line(line)
		f.close()
	else:
		push_warning("[event_log] could not open " + PATH + " for writing")

# Once per launch, before anything is on screen: keep the newest MAX_LINES.
func _trim() -> void:
	if not FileAccess.file_exists(PATH):
		return
	var lines := FileAccess.get_file_as_string(PATH).split("\n", false)
	if lines.size() <= MAX_LINES:
		return
	var f := FileAccess.open(PATH, FileAccess.WRITE)
	if f:
		for l in lines.slice(lines.size() - MAX_LINES):
			f.store_line(l)
		f.close()
