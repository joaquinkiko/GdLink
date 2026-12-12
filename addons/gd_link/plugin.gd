@tool
extends EditorPlugin

var _is_settings_added := false

func _enter_tree() -> void:
	_register_setting(GdLinkCore.SETTING_LOG_LEVEL, GdLinkCore.LogLevel.INFO, {
		"type": TYPE_INT,
		"hint": PROPERTY_HINT_ENUM,
		"hint_string": "Error,Warn,Info,Debug,Trace",
	})
	_register_setting(GdLinkCore.SETTING_AUTHENTICATION_TIMEOUT_SECONDS, 10.0, {
		"type": TYPE_FLOAT,
		"hint": PROPERTY_HINT_RANGE,
		"hint_string": "0.1,60,0.5,suffix:s",
	})
	_register_setting(GdLinkCore.SETTING_SCENE_LOAD_TIMEOUT_SECONDS, 30.0, {
		"type": TYPE_FLOAT,
		"hint": PROPERTY_HINT_RANGE,
		"hint_string": "1,300,0.5,suffix:s",
	})
	_register_setting(GdLinkCore.SETTING_AUTHENTICATION_ATTEMPTS_PER_MINUTE, 5, {
		"type": TYPE_INT,
		"hint": PROPERTY_HINT_RANGE,
		"hint_string": "1,100,1",
	})
	_register_setting(GdLinkMetrics.SETTING_RING_SLOTS, 10, {
		"type": TYPE_INT,
		"hint": PROPERTY_HINT_RANGE,
		"hint_string": "1,600,1",
	})
	_register_setting(GdLinkMetrics.SETTING_SAMPLE_INTERVAL_SECONDS, 1.0, {
		"type": TYPE_FLOAT,
		"hint": PROPERTY_HINT_RANGE,
		"hint_string": "0.1,60,0.1,suffix:s",
	})
	_register_setting(Session.SETTING_BAN_SAVE_PATH, "user://server_bans.json", {
		"type": TYPE_STRING,
		"hint": PROPERTY_HINT_SAVE_FILE,
		"hint_string": "*.json",
	})
	_register_setting(GdLinkCore.SETTING_RELAY_ENABLED, false, {
		"type": TYPE_BOOL,
	})
	if _is_settings_added:
		ProjectSettings.save()
		GdLinkCore.log_message(GdLinkCore.LogLevel.INFO, "GdLink settings saved")
	add_autoload_singleton("GdLink", "./gdlink.gd")
	GdLinkCore.log_message(GdLinkCore.LogLevel.INFO, "GdLink autoload added")

func _exit_tree() -> void:
	remove_autoload_singleton("./gdlink.gd")
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "GdLink autoload removed")

## Adds setting with default if missing, and always registers its editor metadata.
func _register_setting(setting_name: String, default_value: Variant, property_info: Dictionary) -> void:
	if not ProjectSettings.has_setting(setting_name):
		ProjectSettings.set_setting(setting_name, default_value)
		_is_settings_added = true
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Added missing setting %s"%setting_name)
	ProjectSettings.set_initial_value(setting_name, default_value)
	property_info["name"] = setting_name
	ProjectSettings.add_property_info(property_info)
