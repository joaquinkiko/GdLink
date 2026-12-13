class_name GdLinkCore
extends RefCounted

## Channel used for GdLink communications
const CHANNEL_GDLINK := 3
## Channels reserved to be used by transports/users at their discretion
const RESERVED_CHANNEL_LIMIT := 3
## Max bytes per packet payload
const MAX_PAYLOAD_BYTES := 4096

## Settings keys loaded by load_settings()
const SETTING_AUTHENTICATION_TIMEOUT_SECONDS := "gdlink/authentication/timeout_seconds"
const SETTING_SCENE_LOAD_TIMEOUT_SECONDS := "gdlink/scene/load_timeout_seconds"
const SETTING_AUTHENTICATION_ATTEMPTS_PER_MINUTE := "gdlink/authentication/attempts_per_minute"
const SETTING_RELAY_ENABLED := "gdlink/relay/enabled"

## Time before dropping unauthenticated peer
static var authentication_timeout_seconds: float
## Time for every peer to confirm a scene load
static var scene_load_timeout_seconds: float
## Rate-limit on failed authentication attempts per player identity
static var authentication_attempts_per_minute: int
## Clients route peer-addressed packets through the host when true.
static var relay_enabled: bool

## Sliding window for authentication attempt limiting
const AUTHENTICATION_WINDOW_MSEC := 60000

## Default ban length when ban_peer() is called without a duration
const DEFAULT_BAN_DURATION_SECONDS := 1800 # 30 minutes

## First byte of every control payload indicating type
enum ControlMessage {
	INVALID = 0,
	HELLO = 1,
	ACCEPT = 2,
	META_SERVER_SET = 3,
	META_SERVER_ERASE = 4,
	META_PEER_SET = 5,
	META_PEER_ERASE = 6,
	META_SNAPSHOT_END = 7,
	SCENE_SET = 8,
	SCENE_LOADED = 9,
	SCENE_READY = 10,
	PEER_ADDED = 11,
	PEER_REMOVED = 12,
	RELAY_SEND = 13,
	RELAY_DELIVER = 14,
	}

## Peer identifier that owns host-side peer meta.
const HOST_PEER_IDENTIFIER := 1

## Reason given to client for their disconnect
enum DisconnectReason {
	NONE = 0,
	VOLUNTARY,
	KICKED,
	TRANSPORT_FAILURE,
	POOR_CONNECTION,
	
	AUTH_REJECT_TIMEOUT,
	AUTH_REJECT_MALFORMED,
	AUTH_REJECT_VERSION_MISMATCH,
	AUTH_REJECT_DLC_MISMATCH,
	AUTH_REJECT_GAME_MISMATCH,
	AUTH_REJECT_PASSWORD,
	AUTH_REJECT_FULL_SESSION,
	AUTH_REJECT_PRIVATE_SESSION,
	AUTH_REJECT_RATE_LIMITED,
	AUTH_REJECT_BANNED,
	
	SCENE_LOAD_TIMEOUT,
	}

# Logging
enum LogLevel { ERROR, WARN, INFO, DEBUG, TRACE }
const SETTING_LOG_LEVEL := "gdlink/logging/level"
const CLI_LOG_PREFIX := "--gdlink-log="

static var current_level: int = LogLevel.INFO

static func load_settings() -> void:
	authentication_timeout_seconds = ProjectSettings.get_setting(SETTING_AUTHENTICATION_TIMEOUT_SECONDS, 10.0)
	scene_load_timeout_seconds = ProjectSettings.get_setting(SETTING_SCENE_LOAD_TIMEOUT_SECONDS, 30.0)
	authentication_attempts_per_minute = ProjectSettings.get_setting(SETTING_AUTHENTICATION_ATTEMPTS_PER_MINUTE, 5)
	relay_enabled = ProjectSettings.get_setting(SETTING_RELAY_ENABLED, false)
	configure_logging()
	log_message(LogLevel.DEBUG, "Core settings loaded")

static func configure_logging() -> void:
	current_level = int(ProjectSettings.get_setting(SETTING_LOG_LEVEL, LogLevel.INFO))
	# Check for cmdl override
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with(CLI_LOG_PREFIX):
			var parsed_level := parse_level(argument.trim_prefix(CLI_LOG_PREFIX))
			if parsed_level >= 0:
				current_level = parsed_level
				log_message(LogLevel.INFO,
					"Log level set to %s from command line"%LogLevel.keys()[current_level])
			else:
				log_message(LogLevel.WARN, "Unknown command line log level: %s"%argument)

static func parse_level(level_name: String) -> int:
	var key := level_name.to_upper()
	if LogLevel.has(key):
		return LogLevel[key]
	return -1

static func is_level_enabled(level: int) -> bool:
	return level <= current_level

static func log_message(level: int, message: String) -> void:
	if !is_level_enabled(level): return
	var line := "[GdLink][%s] %s" % [LogLevel.keys()[level], message]
	if level <= LogLevel.WARN:
		printerr(line)
	else:
		print(line)
