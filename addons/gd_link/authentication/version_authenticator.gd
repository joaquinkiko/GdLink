## Accepts peers whose game name, version, and DLC list match the local build.
class_name VersionAuthenticator
extends Authenticator

const HASH_BYTES := 20
const HELLO_BYTES := HASH_BYTES * 3

## DLC or mod names this build runs with. Order doesn't matter.
var dlc: PackedStringArray

func build_hello() -> PackedByteArray:
	return _get_project_name_hash() + _get_project_version_hash() + _get_dlc_hash()

func verify_hello(_identity: String, payload: PackedByteArray) -> GdLinkCore.DisconnectReason:
	if payload.size() < HELLO_BYTES:
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Hello malformed, %d bytes"%payload.size())
		return GdLinkCore.DisconnectReason.AUTH_REJECT_MALFORMED
	if payload.slice(0, HASH_BYTES) != _get_project_name_hash():
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Hello game name mismatch")
		return GdLinkCore.DisconnectReason.AUTH_REJECT_GAME_MISMATCH
	if payload.slice(HASH_BYTES, HASH_BYTES * 2) != _get_project_version_hash():
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Hello version mismatch")
		return GdLinkCore.DisconnectReason.AUTH_REJECT_VERSION_MISMATCH
	if payload.slice(HASH_BYTES * 2, HELLO_BYTES) != _get_dlc_hash():
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Hello DLC mismatch")
		return GdLinkCore.DisconnectReason.AUTH_REJECT_DLC_MISMATCH
	# Passed all tests
	return GdLinkCore.DisconnectReason.NONE

func _get_project_name_hash() -> PackedByteArray:
	return ProjectSettings.get_setting("application/config/name", "").sha1_buffer()

func _get_project_version_hash() -> PackedByteArray:
	return ProjectSettings.get_setting("application/config/version", "").sha1_buffer()

## Canonical hash of the DLC list. Sorted, then serialized so that different lists cannot collide.
func _get_dlc_hash() -> PackedByteArray:
	var sorted_dlc := dlc.duplicate()
	sorted_dlc.sort()
	return var_to_str(sorted_dlc).sha1_buffer()

func get_max_hello_bytes() -> int:
	return HELLO_BYTES
