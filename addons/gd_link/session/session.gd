## Host/client session lifecycle: connection, authentication, and peer tracking.
class_name Session
extends Node

## Single-byte payload the host sends to accept a client's hello.
const ACCEPT_BYTE := GdLinkCore.ControlMessage.ACCEPT
## Total size of an accept message
const ACCEPT_SIZE := 5
## Roster message size: type u8, peer u32, reason u8.
const ROSTER_BYTES := 6
## Max queued packets during a scene swap gate before packets are dropped.
const MAX_DEFERRED_DATA := 1024
## Signifies a permanent ban
const BAN_PERMANENT := -1.0
## Relay header: type u8, peer u32, channel u8, reliable u8.
const RELAY_HEADER_BYTES := 7

## Server meta key that caps authenticated clients. Unset or erased means no limit.
const META_KEY_MAX_PLAYERS := &"MAX_PLAYERS"
## Server meta key indicating host is a "client-server" and should be counted as a player
const META_KEY_CLIENT_SERVER := &"CLIENT_SERVER"
## Server meta key that blocks all new joins when true.
const META_KEY_PRIVATE_SESSION := &"PRIVATE_SESSION"

const SETTING_BAN_SAVE_PATH := "gdlink/bans/save_path"
## Host only. File for persisted bans. Loaded by load_settings()
static var ban_save_path: String

## Client: emitted once the join snapshot (roster and meta) is applied.
signal join_succeeded(assigned_identifier: int)
## Client: emitted when the join fails before authentication.
signal join_failed(reason: GdLinkCore.DisconnectReason)
## Client: emitted when an authenticated session ends.
signal session_closed(reason: GdLinkCore.DisconnectReason)
## Host: emitted when a peer passes authentication.
signal peer_authenticated(peer: Peer)
## Host: emitted when a peer leaves or is removed.
signal peer_removed(peer: Peer, reason: GdLinkCore.DisconnectReason)
## Emitted when packet data is received.
signal data_received(peer_identifier: int, channel: int, payload: PackedByteArray)
## Client: server meta key set or changed.
signal server_meta_changed(key: StringName, value: Variant)
## Client: server meta key erased.
signal server_meta_removed(key: StringName)
## Client: peer meta key set or changed.
signal peer_meta_changed(peer_identifier: int, key: StringName, value: Variant)
## Client: peer meta key erased.
signal peer_meta_removed(peer_identifier: int, key: StringName)
## Client: host finished sending the meta snapshot.
signal meta_synchronized
## Emitted each sample tick for each peer that has a sample.
signal metrics_sampled(peer_identifier: int, sample: Dictionary)
## Host and client: scene barrier completed for epoch.
signal scene_ready(epoch: int)
## Client: scene set by the host.
signal scene_changed(scene: String, args: Dictionary)
## Host: host has not confirmed the scene within the timeout. Barrier stays open; game decides next steps.
signal scene_load_stalled(epoch: int)
## Host: emitted once the host has closed and all _peers are gone.
signal hosting_stopped
## Emitted when barrier or overflow drops data. Unreliable sends drop during barriers.
signal data_dropped(peer_identifier: int, channel: int)
## Client: remote peer joined the roster.
signal peer_joined(peer: Peer)

## Active transport. Readonly.
var transport: Transport:
	get: return _transport
var _transport: Transport
## Active _authenticator. Readonly.
var authenticator: Authenticator:
	get: return _authenticator
var _authenticator: Authenticator = VersionAuthenticator.new()
## True if currently hosting. Readonly.
var is_hosting:
	get: return _is_hosting
var _is_hosting := false
## Client only. True once the host accepts the hello. Readonly.
var is_client_authenticated: bool:
	get: return _is_client_authenticated || _is_hosting
var _is_client_authenticated := false
## Client only. True from ACCEPT until the join snapshot ends.
var _is_join_pending := false

## Scene barrier. Host owns the epoch and pending set.
var _scene_gate := SceneGate.new()
## Host only. Peer objects keyed by peer identifier.
var _peers: Dictionary[int, Peer] = {}
## Host only. Queued meta messages: peer_identifier -> {key: encoded message}. Flushed each frame.
var _pending_meta: Dictionary
## Host only. Owns host-side peer meta under HOST_PEER_IDENTIFIER. Not in _peers.
var _host_peer: Peer
## Host only. Identity : unix expiry in seconds, or BAN_PERMANENT. Cleared when hosting stops.
var _banned_identities: Dictionary[String, float] = {}
## Host only. Failed auth attempt timestamps (msec) keyed by identity. Cleared when hosting stops.
var _failed_attempts: Dictionary[String, Array] = {}
## Server specific meta
var _server_meta: Dictionary
## Runtime _metrics sampler. Mode is set with set_metrics_mode().
var _metrics := GdLinkMetrics.new()
var _metrics_accumulator := 0.0
## Client: identifier assigned by the host.
var _local_identifier := 0
## Host: timeout applied to the open barrier.
var _scene_timeout_seconds := 0.0
## True if we are stopping hosting
var _is_stopping_host := false
## Reliable sends queued while the scene gate is open.
var _deferred_sends: Array[Dictionary]
## Inbound data queued while the scene gate is open.
var _deferred_inbound: Array[Dictionary]
## Stops new connections from being made
var _is_refusing_connections := false

static func load_settings() -> void:
	ban_save_path = ProjectSettings.get_setting(SETTING_BAN_SAVE_PATH, "user://server_bans.json")

func _process(delta: float) -> void:
	if _transport != null: _transport.poll()
	if _is_hosting: _flush_meta()
	_tick_metrics(delta)

## Returns the peer for peer_identifier, or null if unknown.
func get_peer(peer_identifier: int) -> Peer:
	return _peers.get(peer_identifier)

## Returns all _peers that have passed authentication.
func get_authenticated_peers() -> Array[Peer]:
	var result: Array[Peer] = []
	for peer: Peer in _peers.values():
		if peer.is_authenticated(): result.append(peer)
	return result

## Returns the host's [Peer] while connected or hosting.
func get_host_peer() -> Peer:
	return _host_peer

## Wires the transport and authenticator to this session. Call once before host() or join().
## Leave [param authenticator_instance] to keep current/default authenticator method.
func setup(transport_instance: Transport, authenticator_instance: Authenticator = null) -> void:
	if transport_instance == null:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
			"Cannot pass in null transport to session.setup()!")
		return
	if _transport != null:
		_transport.peer_connected.disconnect(_on_peer_connected)
		_transport.peer_disconnected.disconnect(_on_peer_disconnected)
		_transport.control_received.disconnect(_on_control_received)
		_transport.join_succeeded.disconnect(_on_join_succeeded)
		_transport.join_failed.disconnect(join_failed.emit)
		_transport.data_received.disconnect(_on_data_received)
	_transport = transport_instance
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Transport bound to session")
	if authenticator_instance != null:
		_authenticator = authenticator_instance
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Authenticator replaced")
	_transport.peer_connected.connect(_on_peer_connected)
	_transport.peer_disconnected.connect(_on_peer_disconnected)
	_transport.control_received.connect(_on_control_received)
	_transport.join_succeeded.connect(_on_join_succeeded)
	_transport.join_failed.connect(join_failed.emit)
	_transport.data_received.connect(_on_data_received)

## Starts hosting on bind_address. Returns the transport's error code.
func host(bind_address: String) -> Error:
	if _transport == null:
		GdLinkCore.log_message(GdLinkCore.LogLevel.ERROR,
			"No transport! Run setup() before host()!")
		return ERR_INVALID_PARAMETER
	_metrics.clear()
	_is_hosting = true
	_load_bans()
	_host_peer = Peer.new(GdLinkCore.HOST_PEER_IDENTIFIER, "")
	_host_peer.mark_authenticated()
	var error := _transport.host(bind_address)
	if error == OK:
		GdLinkCore.log_message(GdLinkCore.LogLevel.INFO, "Hosting on %s"%bind_address)
	else:
		GdLinkCore.log_message(GdLinkCore.LogLevel.ERROR,
			"Host on %s failed: %s"%[bind_address, error_string(error)])
	return error

## Joins the host at join_address. Returns the _transport's error code.
func join(join_address: String) -> Error:
	if _transport == null:
		GdLinkCore.log_message(GdLinkCore.LogLevel.ERROR,
			"No transport! Run setup() before join()!")
		return ERR_INVALID_PARAMETER
	_metrics.clear()
	_is_hosting = false
	_is_join_pending = false
	_clear_client_meta()
	_clear_client_roster()
	_scene_gate.close()
	_clear_deferred()
	var error := _transport.join(join_address)
	if error == OK:
		GdLinkCore.log_message(GdLinkCore.LogLevel.INFO, "Joining %s"%join_address)
	else:
		GdLinkCore.log_message(GdLinkCore.LogLevel.ERROR,
			"Join to %s failed: %s"%[join_address, error_string(error)])
	return error

## Client: closes the session with DisconnectReason.VOLUNTARY.
func leave() -> void:
	if _is_hosting || _transport == null:
		return
	GdLinkCore.log_message(GdLinkCore.LogLevel.INFO, "Leaving session")
	_transport.close(GdLinkCore.DisconnectReason.VOLUNTARY)

## Host: disconnects all _peers. Host state resets after the last peer disconnect event.
func stop_hosting() -> void:
	if not _is_hosting || _is_stopping_host:
		return
	_is_stopping_host = true
	GdLinkCore.log_message(GdLinkCore.LogLevel.INFO, "Stopping host with %d peers"%_peers.size())
	_transport.close(GdLinkCore.DisconnectReason.VOLUNTARY)
	if _peers.is_empty():
		_finish_hosting()

## Host: disconnects a peer with reason. No-op on clients.
func kick(peer_identifier: int, reason: GdLinkCore.DisconnectReason) -> void:
	if _is_hosting:
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG,
			"Kicking peer %d, reason %d"%[peer_identifier, reason])
		_transport.disconnect_peer(peer_identifier, reason)


## Host: opens a scene barrier. Returns ERR_BUSY while one is open.
func swap_scene(scene: String, args: Dictionary, timeout_seconds := GdLinkCore.scene_load_timeout_seconds) -> Error:
	if !_is_hosting:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Scene swap refused, not hosting")
		return ERR_UNAUTHORIZED
	if _scene_gate.is_open:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
			"Scene swap to %s refused, barrier open"%scene)
		return ERR_BUSY
	if not (SceneCodec.is_valid_scene(scene) && SceneCodec.is_valid_args(args)):
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Scene swap refused, invalid input")
		return ERR_INVALID_PARAMETER
	var members: Array[int] = [GdLinkCore.HOST_PEER_IDENTIFIER]
	for peer: Peer in get_authenticated_peers():
		members.append(peer.peer_identifier)
	_scene_gate.begin_swap(scene, args, members)
	_scene_timeout_seconds = timeout_seconds
	GdLinkCore.log_message(GdLinkCore.LogLevel.INFO,
		"Scene swap epoch %d to %s"%[_scene_gate.epoch, scene])
	_broadcast_scene_set()
	for peer: Peer in get_authenticated_peers():
		_start_load_timeout(peer.peer_identifier)
	_check_scene_barrier()
	get_tree().create_timer(_scene_timeout_seconds).timeout.connect(
		_on_host_load_timeout.bind(_scene_gate.epoch)
		)
	return OK

## Host and client: call once the scene has loaded. Host confirms itself.
func confirm_scene_loaded() -> void:
	if _is_hosting:
		_confirm_scene(GdLinkCore.HOST_PEER_IDENTIFIER, _scene_gate.epoch)
	elif _scene_gate.is_open:
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG,
			"Confirming scene epoch %d"%_scene_gate.epoch)
		_transport.send_control(GdLinkCore.HOST_PEER_IDENTIFIER,
			SceneCodec.encode_confirm(GdLinkCore.ControlMessage.SCENE_LOADED, _scene_gate.epoch))


## Returns the server meta dictionary. Host and client each hold their own copy.
func get_server_meta() -> Dictionary:
	return _server_meta.duplicate(true)

## Host: sets a server meta value. Stores a deep copy so caller mutations cannot desync clients.
func set_server_meta(key: StringName, value: Variant) -> void:
	if not _can_write_meta() or not MetaCodec.is_valid_key(key) or not MetaCodec.is_valid_value(value): return
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Server meta set: %s"%key)
	_server_meta[key] = bytes_to_var(var_to_bytes(value))
	_queue_meta(0, key, MetaCodec.encode_set(GdLinkCore.ControlMessage.META_SERVER_SET, 0, key, value))

## Host: erases a server meta key if present.
func erase_server_meta(key: StringName) -> void:
	if _can_write_meta() and _server_meta.erase(key):
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Server meta erased: %s"%key)
		_queue_meta(0, key, MetaCodec.encode_erase(GdLinkCore.ControlMessage.META_SERVER_ERASE, 0, key))

## Returns peer meta for peer_identifier, or an empty dictionary if unknown.
func get_peer_meta(peer_identifier: int) -> Dictionary:
	var owner := _get_meta_owner(peer_identifier)
	if owner != null:
		return owner.meta.duplicate(true)
	else:
		return {}

## Host: sets a value on an authenticated peer's meta. Peer 1 is the host.
func set_peer_meta(peer_identifier: int, key: StringName, value: Variant) -> void:
	var owner := _get_meta_owner(peer_identifier)
	if not _can_write_meta() or owner == null or not owner.is_authenticated(): return
	if not MetaCodec.is_valid_key(key) or not MetaCodec.is_valid_value(value): return
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG,
		"Peer meta set on %d: %s"%[peer_identifier, key])
	owner.meta[key] = bytes_to_var(var_to_bytes(value))
	_queue_meta(owner.peer_identifier, key, MetaCodec.encode_set(GdLinkCore.ControlMessage.META_PEER_SET, owner.peer_identifier, key, value))

## Host: erases a key from a peer's meta if present.
func erase_peer_meta(peer_identifier: int, key: StringName) -> void:
	var owner := _get_meta_owner(peer_identifier)
	if _can_write_meta() and owner != null and owner.meta.erase(key):
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG,
			"Peer meta erased on %d: %s"%[peer_identifier, key])
		_queue_meta(owner.peer_identifier, key, MetaCodec.encode_erase(GdLinkCore.ControlMessage.META_PEER_ERASE, owner.peer_identifier, key))

## Host: bans the peer's identity for duration_seconds (<= 0 is permanent) and disconnects it.
func ban_peer(identity: String, duration_seconds: int = GdLinkCore.DEFAULT_BAN_DURATION_SECONDS) -> void:
	if not _is_hosting: return
	if not _banned_identities.has(identity):
		_banned_identities[identity] = _get_ban_expiry(duration_seconds)
		GdLinkCore.log_message(GdLinkCore.LogLevel.INFO,
			"Banned %s for %d s"%[identity, duration_seconds])
		_save_bans()
	for peer: Peer in get_authenticated_peers():
		if peer.identity == identity:
			kick(peer.peer_identifier, GdLinkCore.DisconnectReason.AUTH_REJECT_BANNED)

## Host: removes an identity from the ban list. Does not affect current connections.
func unban_peer(identity: String) -> void:
	if _is_hosting && _banned_identities.has(identity):
		_banned_identities.erase(identity)
		_save_bans()
		GdLinkCore.log_message(GdLinkCore.LogLevel.INFO, "Unbanned %s"%identity)

## Host: returns readonly dictionary of currently banned _peers with ban expiration times.
func get_banned_peers() -> Dictionary[String, float]:
	var now := Time.get_unix_time_from_system()
	for key: String in _banned_identities.keys():
		var expiry: int = _banned_identities[key]
		if expiry != BAN_PERMANENT && now >= expiry:
			_banned_identities.erase(key)
	return _banned_identities.duplicate()

## Sets which _metrics are collected. OFF disables sampling.
func set_metrics_mode(mode: GdLinkMetrics.Mode) -> void:
	_metrics.set_mode(mode)
	_metrics_accumulator = 0.0

## Returns {latest, average, min, max} for peer_identifier. Empty if unknown.
func get_metrics(peer_identifier: int) -> Dictionary:
	return _metrics.get_snapshot(peer_identifier)

## Returns the unix expiry for a ban of duration_seconds, or BAN_PERMANENT.
func _get_ban_expiry(duration_seconds: int) -> float:
	if duration_seconds <= 0:
		return BAN_PERMANENT
	return Time.get_unix_time_from_system() + duration_seconds

## Host: true if identity is banned now. Drops the entry once it has expired.
func _is_banned(identity: String) -> bool:
	if not _banned_identities.has(identity):
		return false
	var expiry: float = _banned_identities[identity]
	if expiry != BAN_PERMANENT && Time.get_unix_time_from_system() >= expiry:
		_banned_identities.erase(identity)
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Ban on %s expired"%identity)
		return false
	return true

## Host: replaces the in-memory ban list with the saved file, if one exists.
func _load_bans() -> void:
	_banned_identities.clear()
	if ban_save_path.is_empty() || not FileAccess.file_exists(ban_save_path):
		return
	var file := FileAccess.open(ban_save_path, FileAccess.READ)
	if file == null:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
		"Could not read bans: %s"%error_string(FileAccess.get_open_error())
		)
		return
	var data: Variant = JSON.parse_string(file.get_as_text())
	if typeof(data) != TYPE_DICTIONARY:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
		"Ignoring malformed ban file: %s"%ban_save_path
		)
		return
	var now := Time.get_unix_time_from_system()
	for identity: Variant in data:
		var expiry: Variant = data[identity]
		if typeof(expiry) not in [TYPE_FLOAT, TYPE_INT]:
			continue
		if expiry == BAN_PERMANENT || now < expiry:
			_banned_identities[identity] = float(expiry)
	GdLinkCore.log_message(GdLinkCore.LogLevel.INFO,
		"Loaded %d bans"%_banned_identities.size())

## Host: writes the ban list to ban_save_path.
func _save_bans() -> void:
	if ban_save_path.is_empty():
		return
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG,
		"Saving %d bans to %s"%[_banned_identities.size(), ban_save_path])
	var temp_path := ban_save_path + ".tmp"
	var file := FileAccess.open(temp_path, FileAccess.WRITE)
	if file == null:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
		"Could not write bans: %s"%error_string(FileAccess.get_open_error())
		)
		return
	file.store_string(JSON.stringify(_banned_identities))
	file.close()
	var directory := DirAccess.open(ban_save_path.get_base_dir())
	if directory == null:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
		"Could not open ban directory: %s"%error_string(DirAccess.get_open_error())
		)
		return
	if FileAccess.file_exists(ban_save_path):
		var remove_error := directory.remove(ban_save_path.get_file())
		if remove_error != OK:
			GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
			"Could not remove old ban file: %s"%error_string(remove_error)
			)
			return
	var error := directory.rename(temp_path, ban_save_path)
	if error != OK:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
		"Could not replace ban file: %s"%error_string(error)
		)

func send_data(peer_identifier: int, channel: int, payload: PackedByteArray, reliable: bool) -> void:
	if _transport == null:
		return
	if not _is_channel_allowed(channel):
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Send dropped, channel %d invalid"%channel)
		return
	if payload.size() > GdLinkCore.MAX_PAYLOAD_BYTES:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
			"Send dropped, %d bytes over max %d"%[payload.size(), GdLinkCore.MAX_PAYLOAD_BYTES])
		return
	if not _is_peer_reachable(peer_identifier):
		return
	if _scene_gate.is_open:
		if reliable:
			_defer(
				_deferred_sends,
				{"peer": peer_identifier, "channel": channel, "payload": payload, "reliable": reliable}
				)
		else:
			data_dropped.emit(peer_identifier, channel)
		return
	if _is_hosting || peer_identifier == GdLinkCore.HOST_PEER_IDENTIFIER:
		_transport.send_data(peer_identifier, channel, payload, reliable)
	else:
		_send_relay(peer_identifier, channel, reliable, payload)

## Client: wraps a packet for another peer and sends it to the host for forwarding.
func _send_relay(target_identifier: int, channel: int, reliable: bool, payload: PackedByteArray) -> void:
	if not GdLinkCore.relay_enabled:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Send to %d dropped, relay disabled"%target_identifier)
		return
	if payload.size() > GdLinkCore.MAX_PAYLOAD_BYTES - RELAY_HEADER_BYTES:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Relay to %d dropped, payload too large"%target_identifier)
		return
	var message := _encode_relay(GdLinkCore.ControlMessage.RELAY_SEND, target_identifier, channel, reliable, payload)
	_transport.send_data(GdLinkCore.HOST_PEER_IDENTIFIER, GdLinkCore.CHANNEL_GDLINK, message, reliable)

## Builds a relay header followed by [param payload].
func _encode_relay(message_type: int, peer_identifier: int, channel: int, reliable: bool, payload: PackedByteArray) -> PackedByteArray:
	var message := PackedByteArray()
	message.resize(RELAY_HEADER_BYTES)
	message[0] = message_type
	message.encode_u32(1, peer_identifier)
	message[5] = channel
	message[6] = int(reliable)
	message.append_array(payload)
	return message

func _on_data_received(peer_identifier: int, channel: int, payload: PackedByteArray) -> void:
	if channel == GdLinkCore.CHANNEL_GDLINK:
		_on_control_received(peer_identifier, payload)
		return
	if not _is_channel_allowed(channel):
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
			"Inbound data from %d dropped, channel %d invalid"%[peer_identifier, channel])
		return
	if payload.size() > GdLinkCore.MAX_PAYLOAD_BYTES:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
			"Inbound data from %d dropped, %d bytes over max %d"%[peer_identifier, payload.size(), GdLinkCore.MAX_PAYLOAD_BYTES])
		return
	if not _is_peer_reachable(peer_identifier):
		return
	if _scene_gate.is_open:
		_defer(_deferred_inbound, {"peer": peer_identifier, "channel": channel, "payload": payload})
		return
	data_received.emit(peer_identifier, channel, payload)

func _is_peer_reachable(peer_identifier: int) -> bool:
	if not _is_hosting:
		return _is_client_authenticated && (peer_identifier == GdLinkCore.HOST_PEER_IDENTIFIER \
			|| peer_identifier == 0 || _peers.has(peer_identifier))
	var peer := get_peer(peer_identifier)
	return peer != null && peer.is_authenticated()

## Queues an entry, or emits data_dropped if the queue is full.
func _defer(queue: Array[Dictionary], entry: Dictionary) -> void:
	if queue.size() >= MAX_DEFERRED_DATA:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
			"Deferred queue full, dropped packet from %d on %d"%[entry["peer"], entry["channel"]])
		data_dropped.emit(entry["peer"], entry["channel"])
		return
	queue.append(entry)

## Sends queued data now that the gate is closed. Reachability is rechecked per entry.
func _flush_deferred() -> void:
	var outbound := _deferred_sends.duplicate()
	var inbound := _deferred_inbound.duplicate()
	_deferred_sends.clear()
	_deferred_inbound.clear()
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG,
		"Flushing %d sends, %d inbound"%[outbound.size(), inbound.size()])
	for entry: Dictionary in outbound:
		send_data(entry["peer"], entry["channel"], entry["payload"], entry["reliable"])
	for entry: Dictionary in inbound:
		_on_data_received(entry["peer"], entry["channel"], entry["payload"])

func _clear_deferred() -> void:
	_deferred_sends.clear()
	_deferred_inbound.clear()

func _is_channel_allowed(channel: int) -> bool:
	return channel >= 0 and channel < GdLinkCore.RESERVED_CHANNEL_LIMIT

func _is_route_open(peer_identifier: int) -> bool:
	if _scene_gate.is_open: return false
	if not _is_hosting: return _is_client_authenticated
	var peer := get_peer(peer_identifier)
	return peer != null and peer.is_authenticated()

func _on_peer_connected(peer_identifier: int) -> void:
	if not _is_hosting: return
	if _is_refusing_connections:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Peer %d refused, new connections disabled"%peer_identifier)
		_transport.disconnect_peer(peer_identifier, GdLinkCore.DisconnectReason.AUTH_REJECT_PRIVATE_SESSION)
		return
	var peer := Peer.new(peer_identifier, _transport.get_identity(peer_identifier))
	peer.state = Peer.State.AWAITING_HELLO
	_peers[peer_identifier] = peer
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG,
		"Peer %d connected, awaiting hello"%peer_identifier)
	get_tree().create_timer(GdLinkCore.authentication_timeout_seconds).timeout.connect(
		_on_authentication_timeout.bind(peer_identifier))

func _on_join_succeeded(server_peer_identifier: int) -> void:
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Transport joined, sending hello")
	_transport.send_control(server_peer_identifier, _build_hello_message())

func _build_hello_message() -> PackedByteArray:
	var message := PackedByteArray([GdLinkCore.ControlMessage.HELLO])
	message.append_array(_authenticator.build_hello())
	return message

func _on_control_received(peer_identifier: int, payload: PackedByteArray) -> void:
	if payload.is_empty(): return
	var message_type := payload[0]
	if _is_hosting:
		if get_peer(peer_identifier) == null: return
		if not _is_valid_client_message(peer_identifier, message_type, payload.size()):
			GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
				"Peer %d sent malformed control %d"%[peer_identifier, message_type])
			_transport.disconnect_peer(peer_identifier, GdLinkCore.DisconnectReason.AUTH_REJECT_MALFORMED)
			return
		if message_type == GdLinkCore.ControlMessage.SCENE_LOADED:
			_handle_scene_loaded(peer_identifier, payload)
		elif message_type == GdLinkCore.ControlMessage.RELAY_SEND:
			_handle_relay(peer_identifier, payload)
		else:
			_handle_client_control(peer_identifier, message_type, payload.slice(1))
	elif message_type == ACCEPT_BYTE and payload.size() == ACCEPT_SIZE:
		_is_client_authenticated = true
		_is_join_pending = true
		_local_identifier = payload.decode_u32(1)
		_host_peer = Peer.new(GdLinkCore.HOST_PEER_IDENTIFIER, "")
		_host_peer.mark_authenticated()
		GdLinkCore.log_message(GdLinkCore.LogLevel.INFO, "Join accepted as peer %d"%_local_identifier)
	elif _is_client_authenticated and peer_identifier == GdLinkCore.HOST_PEER_IDENTIFIER:
		_handle_host_message(payload)

## Host: validates a relay request, then forwards it with the authenticated sender as origin.
func _handle_relay(sender_identifier: int, payload: PackedByteArray) -> void:
	if payload.size() < RELAY_HEADER_BYTES || payload.size() > GdLinkCore.MAX_PAYLOAD_BYTES:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Malformed relay from %d"%sender_identifier)
		_transport.disconnect_peer(sender_identifier, GdLinkCore.DisconnectReason.AUTH_REJECT_MALFORMED)
		return
	if not GdLinkCore.relay_enabled:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Relay from %d dropped, relay disabled"%sender_identifier)
		return
	var target_identifier := payload.decode_u32(1)
	var channel: int = payload[5]
	var reliable := payload[6] != 0
	var body := payload.slice(RELAY_HEADER_BYTES)
	if target_identifier == sender_identifier || not _is_channel_allowed(channel):
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Relay from %d to %d dropped"%[sender_identifier, target_identifier])
		return
	var message := _encode_relay(GdLinkCore.ControlMessage.RELAY_DELIVER, sender_identifier, channel, reliable, body)
	if target_identifier == 0:
		for peer: Peer in get_authenticated_peers():
			if peer.peer_identifier != sender_identifier:
				_transport.send_data(peer.peer_identifier, GdLinkCore.CHANNEL_GDLINK, message, reliable)
		_on_data_received(sender_identifier, channel, body)
		return
	var target := get_peer(target_identifier)
	if target == null || not target.is_authenticated():
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Relay from %d to unknown %d dropped"%[sender_identifier, target_identifier])
		return
	_transport.send_data(target_identifier, GdLinkCore.CHANNEL_GDLINK, message, reliable)

## Host: true if the type is allowed from this peer's state. Pre-auth HELLO is size-capped.
func _is_valid_client_message(peer_identifier: int, message_type: int, size: int) -> bool:
	var peer: Peer = _peers.get(peer_identifier)
	if peer == null: return false
	if peer.is_authenticated():
		return message_type == GdLinkCore.ControlMessage.SCENE_LOADED \
			|| message_type == GdLinkCore.ControlMessage.RELAY_SEND
	return message_type == GdLinkCore.ControlMessage.HELLO \
		and size <= _authenticator.get_max_hello_bytes() + 1

## Host: true if MAX_PLAYERS is set and the authenticated client count has reached it.
func _is_session_full() -> bool:
	if not _server_meta.has(META_KEY_MAX_PLAYERS):
		return false
	var max_players: Variant = _server_meta[META_KEY_MAX_PLAYERS]
	if typeof(max_players) != TYPE_INT:
		GdLinkCore.log_message(
			GdLinkCore.LogLevel.WARN, "%s is reserved meta key and must be an int"%META_KEY_MAX_PLAYERS
			)
		return false
	return _get_player_count() >= max_players

## Host: counts remote clients, plus the host when it is a client-server player.
func _get_player_count() -> int:
	var player_count := get_authenticated_peers().size()
	var is_client_server: Variant = _server_meta.get(META_KEY_CLIENT_SERVER, false)
	if typeof(is_client_server) != TYPE_BOOL:
		GdLinkCore.log_message(
			GdLinkCore.LogLevel.WARN, "%s is reserved meta key and must be a bool"%META_KEY_CLIENT_SERVER
			)
		return player_count
	if is_client_server:
		player_count += 1
	return player_count

## Host: dispatches client control. Only HELLO is accepted from clients.
func _handle_client_control(peer_identifier: int, message_type: int, body: PackedByteArray) -> void:
	var peer: Peer = _peers.get(peer_identifier)
	if peer == null: return
	if message_type == GdLinkCore.ControlMessage.HELLO:
		_handle_hello(peer, body)
	elif peer.state == Peer.State.AWAITING_HELLO:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
			"Peer %d sent control %d before hello"%[peer_identifier, message_type])
		_transport.disconnect_peer(peer_identifier, GdLinkCore.DisconnectReason.AUTH_REJECT_GAME_MISMATCH)

## Host: verifies the hello once. Replays from authenticated _peers are ignored.
func _handle_hello(peer: Peer, body: PackedByteArray) -> void:
	if peer.state != Peer.State.AWAITING_HELLO: return
	if _is_banned(peer.identity):
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Rejected banned peer %s"%peer.identity)
		_transport.disconnect_peer(peer.peer_identifier, GdLinkCore.DisconnectReason.AUTH_REJECT_BANNED)
		return
	if _is_rate_limited(peer.identity):
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Rate limited peer %s"%peer.identity)
		_transport.disconnect_peer(peer.peer_identifier, GdLinkCore.DisconnectReason.AUTH_REJECT_RATE_LIMITED)
		return
	var reason := _authenticator.verify_hello(peer.identity, body)
	if reason != GdLinkCore.DisconnectReason.NONE:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
			"Hello from %s rejected, reason %d"%[peer.identity, reason])
		_record_failed_connect_attempt(peer.identity)
		_transport.disconnect_peer(peer.peer_identifier, reason)
		return
	if _server_meta.has(META_KEY_PRIVATE_SESSION):
		var is_private_session: Variant = _server_meta.get(META_KEY_PRIVATE_SESSION, false)
		if typeof(is_private_session) != TYPE_BOOL:
			GdLinkCore.log_message(
				GdLinkCore.LogLevel.WARN, "%s is reserved meta key and must be a bool"%META_KEY_PRIVATE_SESSION
				)
		elif is_private_session:
			GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
				"Rejected peer %d, private session"%peer.peer_identifier)
			_transport.disconnect_peer(peer.peer_identifier, GdLinkCore.DisconnectReason.AUTH_REJECT_PRIVATE_SESSION)
			return
	if _is_session_full():
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
			"Rejected peer %d, session full"%peer.peer_identifier)
		_transport.disconnect_peer(peer.peer_identifier, GdLinkCore.DisconnectReason.AUTH_REJECT_FULL_SESSION)
		return
	peer.mark_authenticated()
	_transport.send_control(peer.peer_identifier, _build_accept(peer.peer_identifier))
	_send_roster_snapshot(peer.peer_identifier)
	_broadcast_roster(GdLinkCore.ControlMessage.PEER_ADDED, peer.peer_identifier, 0)
	_send_meta_snapshot(peer.peer_identifier)
	GdLinkCore.log_message(GdLinkCore.LogLevel.INFO, "Peer %d authenticated"%peer.peer_identifier)
	peer_authenticated.emit(peer)

## Host: returns identity's failed attempts still inside the window.
func _get_recent_connect_attempts(identity: String) -> Array:
	var window_start := Time.get_ticks_msec() - GdLinkCore.AUTHENTICATION_WINDOW_MSEC
	return _failed_attempts.get(identity, []).filter(
		func(time_msec: int) -> bool: return time_msec >= window_start
		)

## Host: true if identity has reached the failed attempt limit within the window.
func _is_rate_limited(identity: String) -> bool:
	return _get_recent_connect_attempts(identity).size() >= GdLinkCore.authentication_attempts_per_minute

## Host: records a failed auth attempt, pruning expired and over-limit entries.
func _record_failed_connect_attempt(identity: String) -> void:
	var attempts := _get_recent_connect_attempts(identity)
	attempts.append(Time.get_ticks_msec())
	while attempts.size() > GdLinkCore.authentication_attempts_per_minute:
		attempts.pop_front()
	_failed_attempts[identity] = attempts

## Host: drops the peer if it is still awaiting hello. Stale timers no-op.
func _on_authentication_timeout(peer_identifier: int) -> void:
	var peer: Peer = _peers.get(peer_identifier)
	if peer != null and peer.state == Peer.State.AWAITING_HELLO:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
			"Peer %d timed out awaiting hello"%peer_identifier)
		_transport.disconnect_peer(peer_identifier, GdLinkCore.DisconnectReason.AUTH_REJECT_TIMEOUT)

func _on_peer_disconnected(peer_identifier: int, reason: GdLinkCore.DisconnectReason) -> void:
	if _is_hosting:
		var peer: Peer = _peers.get(peer_identifier)
		_peers.erase(peer_identifier)
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG,
			"Peer %d removed, reason %d"%[peer_identifier, reason])
		_metrics.forget_peer(peer_identifier)
		if peer != null:
			_clear_peer_meta(peer)
			if peer.is_authenticated():
				_broadcast_roster(GdLinkCore.ControlMessage.PEER_REMOVED, peer_identifier, reason)
				peer_removed.emit(peer, reason)
		if _scene_gate.remove_peer(peer_identifier):
			_check_scene_barrier()
		if _is_stopping_host and _peers.is_empty():
			_finish_hosting()
	elif _is_client_authenticated:
		_is_client_authenticated = false
		_is_join_pending = false
		_scene_gate.close()
		_clear_deferred()
		_metrics.forget_peer(GdLinkCore.HOST_PEER_IDENTIFIER)
		_emit_client_state_removed(reason)
		_clear_client_meta()
		_clear_client_roster()
		GdLinkCore.log_message(GdLinkCore.LogLevel.INFO, "Session closed, reason %d"%reason)
		session_closed.emit(reason)
	else:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Join failed, reason %d"%reason)
		join_failed.emit(reason)

func _build_accept(assigned_identifier: int) -> PackedByteArray:
	var accept := PackedByteArray()
	accept.resize(5)
	accept[0] = ACCEPT_BYTE
	accept.encode_u32(1, assigned_identifier)
	return accept

func _can_write_meta() -> bool:
	if _is_hosting:
		return true
	GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Meta write ignored: only the host may write meta")
	return false

func _get_meta_owner(peer_identifier: int) -> Peer:
	if peer_identifier == GdLinkCore.HOST_PEER_IDENTIFIER:
		return _host_peer
	return get_peer(peer_identifier)

## Host: stores the encoded message, overwriting any earlier pending change for the same key.
func _queue_meta(peer_identifier: int, key: StringName, message: PackedByteArray) -> void:
	if not _pending_meta.has(peer_identifier): _pending_meta[peer_identifier] = {}
	_pending_meta[peer_identifier][key] = message

## Host: sends queued meta to authenticated _peers in one pass, then clears the queue.
func _flush_meta() -> void:
	if _pending_meta.is_empty(): return
	var recipients := get_authenticated_peers()
	for peer_identifier: int in _pending_meta:
		for message: PackedByteArray in _pending_meta[peer_identifier].values():
			for recipient: Peer in recipients:
				_transport.send_control(recipient.peer_identifier, message)
	_pending_meta.clear()

## Host: drops the peer's pending meta. Clients clear it when they get PEER_REMOVED.
func _clear_peer_meta(peer: Peer) -> void:
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG,
		"Clearing meta of peer %d"%peer.peer_identifier)
	_pending_meta.erase(peer.peer_identifier)

## Host: sends every other authenticated peer to one new recipient.
func _send_roster_snapshot(peer_identifier: int) -> void:
	for peer: Peer in get_authenticated_peers():
		if peer.peer_identifier == peer_identifier:
			continue
		_transport.send_control(peer_identifier,
			_encode_roster(GdLinkCore.ControlMessage.PEER_ADDED, peer.peer_identifier, 0))

## Host: sends a roster change to every authenticated peer except the subject.
func _broadcast_roster(message_type: int, subject_identifier: int, reason: int) -> void:
	var message := _encode_roster(message_type, subject_identifier, reason)
	for peer: Peer in get_authenticated_peers():
		if peer.peer_identifier != subject_identifier:
			_transport.send_control(peer.peer_identifier, message)

func _encode_roster(message_type: int, peer_identifier: int, reason: int) -> PackedByteArray:
	var message := PackedByteArray()
	message.resize(ROSTER_BYTES)
	message[0] = message_type
	message.encode_u32(1, peer_identifier)
	message[5] = reason
	return message

## Host: sends full meta state to one newly authenticated peer, then the end marker.
func _send_meta_snapshot(peer_identifier: int) -> void:
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG,
		"Sending meta snapshot to %d"%peer_identifier)
	if _scene_gate.is_open:
		_transport.send_control(peer_identifier,
			SceneCodec.encode_set(_scene_gate.epoch, _scene_gate.current_scene, _scene_gate.current_args))
		_scene_gate.add_pending(peer_identifier)
		_start_load_timeout(peer_identifier)
	for key: StringName in _server_meta:
		_transport.send_control(peer_identifier, MetaCodec.encode_set(GdLinkCore.ControlMessage.META_SERVER_SET, 0, key, _server_meta[key]))
	var owners: Array[Peer] = [_host_peer]
	owners.append_array(get_authenticated_peers())
	for owner: Peer in owners:
		for key: StringName in owner.meta:
			_transport.send_control(peer_identifier, MetaCodec.encode_set(GdLinkCore.ControlMessage.META_PEER_SET, owner.peer_identifier, key, owner.meta[key]))
	_transport.send_control(peer_identifier, MetaCodec.encode_snapshot_end())

## Client: applies one host meta message to the local state.
func _handle_host_meta(payload: PackedByteArray) -> void:
	var message := MetaCodec.decode(payload)
	if message.is_empty():
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Malformed meta from host")
		return
	var key: StringName = message.get("key", &"")
	var owner := _get_meta_owner(message.get("peer", 0))
	match message["type"]:
		GdLinkCore.ControlMessage.META_SERVER_SET:
			_server_meta[key] = message["value"]
			server_meta_changed.emit(key, message["value"])
		GdLinkCore.ControlMessage.META_SERVER_ERASE:
			if _server_meta.erase(key):
				server_meta_removed.emit(key)
		GdLinkCore.ControlMessage.META_PEER_SET:
			if owner == null:
				GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
					"Meta set for unknown peer %d"%message["peer"])
				return
			owner.meta[key] = message["value"]
			peer_meta_changed.emit(message["peer"], key, message["value"])
		GdLinkCore.ControlMessage.META_PEER_ERASE:
			if owner == null:
				return
			if owner.meta.erase(key):
				peer_meta_removed.emit(message["peer"], key)
		GdLinkCore.ControlMessage.META_SNAPSHOT_END:
			meta_synchronized.emit()
			_complete_join()

## Client: emits join_succeeded once, after the snapshot that follows ACCEPT.
func _complete_join() -> void:
	if not _is_join_pending:
		return
	_is_join_pending = false
	GdLinkCore.log_message(GdLinkCore.LogLevel.INFO, "Join complete as peer %d"%_local_identifier)
	join_succeeded.emit(_local_identifier)

## Client: emits removal signals for all remote state before it is cleared.
func _emit_client_state_removed(reason: GdLinkCore.DisconnectReason) -> void:
	for key: StringName in _server_meta.keys():
		server_meta_removed.emit(key)
	for key: StringName in _host_peer.meta.keys() if _host_peer != null else []:
		peer_meta_removed.emit(GdLinkCore.HOST_PEER_IDENTIFIER, key)
	for peer_identifier: int in _peers.keys():
		var left: Peer = _peers[peer_identifier]
		for key: StringName in left.meta.keys():
			peer_meta_removed.emit(peer_identifier, key)
		peer_removed.emit(left, reason)

## Client: clears all mirrored meta.
func _clear_client_meta() -> void:
	_server_meta.clear()

## Client: drops the remote roster and host peer.
func _clear_client_roster() -> void:
	_host_peer = null
	_peers.clear()

func _tick_metrics(delta: float) -> void:
	if not _metrics.is_enabled():
		return
	_metrics_accumulator += delta
	if _metrics_accumulator < GdLinkMetrics.sample_interval_seconds:
		return
	_metrics_accumulator -= GdLinkMetrics.sample_interval_seconds
	for peer_identifier: int in _get_metric_peer_identifiers():
		var sample := _metrics.sample_peer(_transport, peer_identifier)
		if not sample.is_empty():
			metrics_sampled.emit(peer_identifier, sample)

func _get_metric_peer_identifiers() -> Array[int]:
	var identifiers: Array[int] = []
	if not _is_hosting:
		if _is_client_authenticated:
			identifiers.append(GdLinkCore.HOST_PEER_IDENTIFIER)
		return identifiers
	for peer: Peer in get_authenticated_peers():
		identifiers.append(peer.peer_identifier)
	return identifiers

func _broadcast_scene_set() -> void:
	var message := SceneCodec.encode_set(_scene_gate.epoch, _scene_gate.current_scene, _scene_gate.current_args)
	for peer: Peer in get_authenticated_peers():
		_transport.send_control(peer.peer_identifier, message)

## Host: closes the barrier and broadcasts SCENE_READY once every member has confirmed.
func _check_scene_barrier() -> void:
	if !_scene_gate.is_complete():
		return
	var completed_epoch := _scene_gate.epoch
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Scene epoch %d complete"%completed_epoch)
	_scene_gate.close()
	var message := SceneCodec.encode_confirm(GdLinkCore.ControlMessage.SCENE_READY, completed_epoch)
	for peer: Peer in get_authenticated_peers():
		_transport.send_control(peer.peer_identifier, message)
	_flush_deferred()
	scene_ready.emit(completed_epoch)

func _confirm_scene(peer_identifier: int, confirm_epoch: int) -> void:
	if _scene_gate.confirm(peer_identifier, confirm_epoch):
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG,
			"Peer %d confirmed epoch %d"%[peer_identifier, confirm_epoch])
		_check_scene_barrier()

## Client: routes host messages to scene or meta handlers.
func _handle_host_message(payload: PackedByteArray) -> void:
	var message_type := payload[0]
	if message_type == GdLinkCore.ControlMessage.SCENE_SET:
		_handle_scene_set(payload)
	elif message_type == GdLinkCore.ControlMessage.SCENE_READY:
		_handle_scene_ready(payload)
	elif message_type == GdLinkCore.ControlMessage.PEER_ADDED \
		|| message_type == GdLinkCore.ControlMessage.PEER_REMOVED:
		_handle_roster(payload)
	elif message_type == GdLinkCore.ControlMessage.RELAY_DELIVER:
		_handle_relay_deliver(payload)
	else:
		_handle_host_meta(payload)

## Client: unwraps a host-forwarded packet and delivers it as if sent by its origin.
func _handle_relay_deliver(payload: PackedByteArray) -> void:
	if payload.size() < RELAY_HEADER_BYTES:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Malformed relay from host")
		return
	_on_data_received(payload.decode_u32(1), payload[5], payload.slice(RELAY_HEADER_BYTES))

## Client: applies a roster change from the host.
func _handle_roster(payload: PackedByteArray) -> void:
	if payload.size() != ROSTER_BYTES:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Malformed roster message from host")
		return
	var peer_identifier := payload.decode_u32(1)
	if payload[0] == GdLinkCore.ControlMessage.PEER_ADDED:
		if _peers.has(peer_identifier):
			return
		var joined := Peer.new(peer_identifier, "")
		joined.mark_authenticated()
		_peers[peer_identifier] = joined
		peer_joined.emit(joined)
		return
	var left: Peer = _peers.get(peer_identifier)
	if left == null:
		return
	for key: StringName in left.meta.keys():
		peer_meta_removed.emit(peer_identifier, key)
	_peers.erase(peer_identifier)
	peer_removed.emit(left, payload[5])

func _handle_scene_set(payload: PackedByteArray) -> void:
	var message := SceneCodec.decode(payload)
	if message.is_empty():
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Malformed scene set from host")
		return
	GdLinkCore.log_message(GdLinkCore.LogLevel.INFO,
		"Host set scene %s, epoch %d"%[message["scene"], message["epoch"]])
	_scene_gate.adopt_swap(message["epoch"], message["scene"], message["args"], _local_identifier)
	scene_changed.emit(message["scene"], message["args"])

## Client: in _handle_scene_ready, flush before emitting scene_ready
func _handle_scene_ready(payload: PackedByteArray) -> void:
	var message := SceneCodec.decode(payload)
	if message.is_empty() || not (_scene_gate.is_open && message["epoch"] == _scene_gate.epoch):
		return
	_scene_gate.close()
	_flush_deferred()
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Scene epoch %d ready"%message["epoch"])
	scene_ready.emit(message["epoch"])

## Host: records a client's scene confirm. Duplicates, stale epochs, and unknown senders are ignored.
func _handle_scene_loaded(peer_identifier: int, payload: PackedByteArray) -> void:
	var message := SceneCodec.decode(payload)
	if message.is_empty():
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
			"Malformed scene confirm from %d"%peer_identifier)
		return
	_confirm_scene(peer_identifier, message["epoch"])

func _start_load_timeout(peer_identifier: int) -> void:
	get_tree().create_timer(_scene_timeout_seconds).timeout.connect(
		_on_scene_load_timeout.bind(_scene_gate.epoch, peer_identifier))

## Host: kicks a peer still pending on the same epoch. Stale timers no-op.
func _on_scene_load_timeout(timeout_epoch: int, peer_identifier: int) -> void:
	if not (timeout_epoch == _scene_gate.epoch && _scene_gate.is_pending(peer_identifier)):
		return
	GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
		"Peer %d missed scene epoch %d load"%[peer_identifier, timeout_epoch])
	_transport.disconnect_peer(peer_identifier, GdLinkCore.DisconnectReason.SCENE_LOAD_TIMEOUT)

## Host: emits once per epoch when the host itself is still pending. Takes no other action.
func _on_host_load_timeout(timeout_epoch: int) -> void:
	if not (timeout_epoch == _scene_gate.epoch && _scene_gate.is_pending(GdLinkCore.HOST_PEER_IDENTIFIER)):
		return
	GdLinkCore.log_message(GdLinkCore.LogLevel.WARN,
		"Host scene load stalled at epoch %d"%timeout_epoch)
	scene_load_stalled.emit(timeout_epoch)

func _finish_hosting() -> void:
	_is_hosting = false
	_is_stopping_host = false
	_host_peer = null
	_is_refusing_connections = false
	_server_meta.clear()
	_pending_meta.clear()
	_scene_gate.close()
	_clear_deferred()
	_metrics.clear()
	_banned_identities.clear()
	GdLinkCore.log_message(GdLinkCore.LogLevel.INFO, "Hosting stopped")
	hosting_stopped.emit()
	_failed_attempts.clear()

## Host: rejects new transport connections while true. Existing peers are unaffected.
func set_refuse_new_connections(refuse: bool) -> void:
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Refusing new connections: %s"%refuse)
	_is_refusing_connections = refuse

func is_refusing_new_connections() -> bool:
	return _is_refusing_connections
