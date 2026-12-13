## [MultiplayerPeer] that passes data to GdLink
class_name GdLinkRpcPeer
extends MultiplayerPeerExtension

## Ceiling for queued packets before additional packets are dropped
const MAX_QUEUED_PACKETS := 1024

## Managed [Session] to pass events to
var session: Session:
	get: return _session
	set(value):
		if _session != null:
			_teardown_session(_session)
		_session = value
		if _session != null:
			_setup_session(_session)
var _session: Session
var _queued_packets: Array[Dictionary] = []
var _current_packet: Dictionary = {}
var _target_peer_identifier := 0
var _transfer_mode := MultiplayerPeer.TRANSFER_MODE_RELIABLE
var _transfer_channel := 0
var _unique_identifier := 0
var _status := MultiplayerPeer.CONNECTION_CONNECTING # Start as CONNECTING so engine doesn't reject

func _init(session_instance: Session) -> void:
	session = session_instance

func _setup_session(session_instance: Session) -> void:
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "RPC peer bound to session")
	session_instance.data_received.connect(_on_data_received)
	session_instance.peer_authenticated.connect(_peer_authenticated)
	session_instance.peer_removed.connect(_peer_removed)
	session_instance.join_succeeded.connect(_on_join_succeeded)
	session_instance.join_failed.connect(_join_failed)
	session_instance.session_closed.connect(_session_closed)
	session_instance.hosting_stopped.connect(_hosting_stopped)
	session_instance.peer_joined.connect(_peer_joined)

func _teardown_session(session_instance: Session) -> void:
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "RPC peer unbound from session")
	session_instance.data_received.disconnect(_on_data_received)
	session_instance.peer_authenticated.disconnect(_peer_authenticated)
	session_instance.peer_removed.disconnect(_peer_removed)
	session_instance.join_succeeded.disconnect(_on_join_succeeded)
	session_instance.join_failed.disconnect(_join_failed)
	session_instance.session_closed.disconnect(_session_closed)
	session_instance.hosting_stopped.disconnect(_hosting_stopped)
	session_instance.peer_joined.disconnect(_peer_joined)

func _on_join_succeeded(assigned_identifier: int) -> void:
	_unique_identifier = assigned_identifier
	_status = MultiplayerPeer.CONNECTION_CONNECTED
	GdLinkCore.log_message(GdLinkCore.LogLevel.INFO, "Joined as peer %d"%assigned_identifier)
	peer_connected.emit(1)
	for peer: Peer in _session.get_authenticated_peers():
		peer_connected.emit(peer.peer_identifier)

func _on_session_lost() -> void:
	_status = MultiplayerPeer.CONNECTION_DISCONNECTED
	GdLinkCore.log_message(GdLinkCore.LogLevel.INFO, "RPC session lost")
	peer_disconnected.emit(1)

func _on_data_received(peer_identifier: int, channel: int, payload: PackedByteArray) -> void:
	if _queued_packets.size() >= MAX_QUEUED_PACKETS:
		GdLinkCore.log_message(
			GdLinkCore.LogLevel.WARN, "RPC queue full, dropped packet from %d"%peer_identifier
			)
		return
	_queued_packets.append({"peer": peer_identifier, "channel": channel, "payload": payload})

func _resolve_recipients() -> Array[int]:
	if _session == null: return []
	var recipients: Array[int] = []
	if not _session.is_hosting:
		if _target_peer_identifier == -GdLinkCore.HOST_PEER_IDENTIFIER: return recipients
		if _target_peer_identifier == 0:
			recipients.append(GdLinkCore.HOST_PEER_IDENTIFIER)
			if GdLinkCore.relay_enabled: recipients.append(0) # Relay broadcast to other clients
			return recipients
		if _target_peer_identifier > GdLinkCore.HOST_PEER_IDENTIFIER:
			recipients.append(_target_peer_identifier)
		else:
			recipients.append(GdLinkCore.HOST_PEER_IDENTIFIER)
		return recipients
	if _target_peer_identifier > 0:
		recipients.append(_target_peer_identifier)
		return recipients
	for peer in _session.get_authenticated_peers():
		if _target_peer_identifier == 0 or peer.peer_identifier != -_target_peer_identifier:
			recipients.append(peer.peer_identifier)
	return recipients

func _put_packet_script(buffer: PackedByteArray) -> Error:
	if _session == null: return ERR_UNAVAILABLE
	var reliable := transfer_mode != MultiplayerPeer.TRANSFER_MODE_UNRELIABLE
	for recipient in _resolve_recipients():
		_session.send_data(recipient, transfer_channel, buffer, reliable)
	return OK

func _get_packet_script() -> PackedByteArray:
	if !_queued_packets.is_empty():
		_current_packet = _queued_packets.pop_front()
	else:
		_current_packet = {}
	return _current_packet.get("payload", PackedByteArray())

func _get_available_packet_count() -> int:
	return _queued_packets.size()

func _peek_packet() -> Dictionary:
	if not _current_packet.is_empty():
		return _current_packet
	if _queued_packets.is_empty():
		return {}
	return _queued_packets[0]

func _get_packet_peer() -> int:
	return _peek_packet().get("peer", 0)

func _get_packet_channel() -> int:
	return _peek_packet().get("channel", 0)

func _get_packet_mode() -> MultiplayerPeer.TransferMode:
	return transfer_mode

func _get_max_packet_size() -> int:
	return GdLinkCore.MAX_PAYLOAD_BYTES

func _get_unique_id() -> int:
	if _session != null && _session.is_hosting:
		return GdLinkCore.HOST_PEER_IDENTIFIER
	else:
		return _unique_identifier

func _get_connection_status() -> MultiplayerPeer.ConnectionStatus:
	if _session != null && _session.is_hosting:
		return MultiplayerPeer.CONNECTION_CONNECTED
	return _status

func _is_server() -> bool:
	return _session != null && _session.is_hosting

func _is_server_relay_supported() -> bool:
	return false

func _poll() -> void:
	pass

func _set_target_peer(peer_identifier: int) -> void:
	_target_peer_identifier = peer_identifier

func _get_transfer_mode() -> MultiplayerPeer.TransferMode:
	return _transfer_mode

func _set_transfer_mode(mode: MultiplayerPeer.TransferMode) -> void:
	_transfer_mode = mode

func _get_transfer_channel() -> int:
	return _transfer_channel

func _set_transfer_channel(channel: int) -> void:
	_transfer_channel = channel

func _set_refuse_new_connections(refuse: bool) -> void:
	if _session != null:
		_session.set_refuse_new_connections(refuse)

func _is_refusing_new_connections() -> bool:
	return _session != null && _session.is_refusing_new_connections()

func _disconnect_peer(peer_identifier: int, _force: bool) -> void:
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "Disconnecting peer %d"%peer_identifier)
	if _session == null: return
	_session.kick(peer_identifier, GdLinkCore.DisconnectReason.KICKED)

func _close() -> void:
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "RPC peer closing")
	if _session == null: return
	_session.leave()

func _peer_authenticated(peer: Peer) -> void:
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "RPC peer %d connected"%peer.peer_identifier)
	peer_connected.emit(peer.peer_identifier)

## Client: forwards a roster join to Godot's peer list once connected.
func _peer_joined(peer: Peer) -> void:
	if _status == MultiplayerPeer.CONNECTION_CONNECTED:
		peer_connected.emit(peer.peer_identifier)

func _peer_removed(peer: Peer, _reason: GdLinkCore.DisconnectReason) -> void:
	if _session.is_hosting or _status == MultiplayerPeer.CONNECTION_CONNECTED:
		GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "RPC peer %d removed"%peer.peer_identifier)
		peer_disconnected.emit(peer.peer_identifier)

func _join_failed(_reason: GdLinkCore.DisconnectReason) -> void:
		_on_session_lost()

func _session_closed(_reason: GdLinkCore.DisconnectReason) -> void:
	_on_session_lost()

func _hosting_stopped() -> void:
	_status = MultiplayerPeer.CONNECTION_DISCONNECTED
	GdLinkCore.log_message(GdLinkCore.LogLevel.INFO, "RPC hosting stopped")
