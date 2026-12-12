## Barrier state for scene swaps
class_name SceneGate
extends RefCounted

var epoch: int:
	get: return _epoch
var _epoch := 0
var current_scene: String:
	get: return _current_scene
var _current_scene := ""
var current_args: Dictionary:
	get: return _current_args.duplicate()
var _current_args: Dictionary
var is_open: bool:
	get: return _is_open
var _is_open := false

var _pending_identifiers: Dictionary

## Opens a barrier for [param member_identifiers] at a new _epoch.
func begin_swap(scene: String, args: Dictionary, member_identifiers: Array[int]) -> void:
	_epoch += 1
	_current_scene = scene
	_current_args = args.duplicate(true)
	_pending_identifiers.clear()
	for identifier in member_identifiers:
		_pending_identifiers[identifier] = true
	_is_open = true
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG,
		"Scene barrier %d opened for %s, %d members"%[_epoch, scene, member_identifiers.size()])

## Returns true if peer_identifier was pending for confirm__epoch.
func confirm(peer_identifier: int, confirm__epoch: int) -> bool:
	if not (_is_open && confirm__epoch == _epoch):
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG,
			"Stale confirm from %d for epoch %d"%[peer_identifier, confirm__epoch])
		return false
	return _pending_identifiers.erase(peer_identifier)

## Returns true if peer_identifier was pending.
func remove_peer(peer_identifier: int) -> bool:
	return _is_open && _pending_identifiers.erase(peer_identifier)

func is_pending(peer_identifier: int) -> bool:
	return _is_open && _pending_identifiers.has(peer_identifier)

func is_complete() -> bool:
	return _is_open && _pending_identifiers.is_empty()

func close() -> void:
	if _is_open:
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Scene barrier %d closed"%_epoch)
	_is_open = false
	_pending_identifiers.clear()

## Client: adopts the host's _epoch and scene, waiting only on the local peer.
func adopt_swap(new__epoch: int, scene: String, args: Dictionary, local_identifier: int) -> void:
	_epoch = new__epoch
	_current_scene = scene
	_current_args = args.duplicate(true)
	_pending_identifiers = {local_identifier: true}
	_is_open = true
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Adopted scene barrier %d for %s"%[_epoch, scene])

## Adds a late joiner to an open barrier.
func add_pending(peer_identifier: int) -> void:
	if _is_open:
		_pending_identifiers[peer_identifier] = true
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG,
			"Peer %d joined barrier %d"%[peer_identifier, _epoch])
