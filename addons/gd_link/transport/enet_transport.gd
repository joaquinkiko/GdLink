## ENet backend for Transport. Owns the ENetConnection and its event loop.
class_name ENetTransport
extends Transport

const CHANNEL_COUNT: int = GdLinkCore.CHANNEL_GDLINK + 1
const MAX_PEERS := 4095
const PACKET_LOSS_SCALE := 65536.0

var _connection: ENetConnection
var _is_hosting := false
var _is_client_connected := false
var _next_identifier := 1
var _packet_peers_by_identifier: Dictionary = {}
var _identifiers_by_packet_peer: Dictionary = {}
var local_reasons_by_identifier: Dictionary = {}
var _is_closing := false

func poll() -> void:
	while _connection != null:
		var event := _connection.service(0)
		if event[0] == ENetConnection.EVENT_NONE: return
		_handle_event(event)

func host(bind_address: String) -> Error:
	const ANY_ADDRESS := "*"
	_destroy_connection()
	_connection = ENetConnection.new()
	_is_hosting = true
	_next_identifier = 2 # 1 is reserved for the server in [SceneMultiplayer]
	var error := _connection.create_host_bound(ANY_ADDRESS, bind_address.to_int(), MAX_PEERS, CHANNEL_COUNT)
	if error != OK:
		GdLinkCore.log_message(GdLinkCore.LogLevel.ERROR,
			"ENet host on %s failed: %s"%[bind_address, error_string(error)])
		_destroy_connection()
	return error

func join(join_address: String) -> Error:
	var parts := join_address.rsplit(":", true, 1)
	if parts.size() != 2:
		GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "Invalid ENet address: %s"%join_address)
		return ERR_INVALID_PARAMETER
	_destroy_connection()
	_connection = ENetConnection.new()
	# Client-side local host, one outgoing peer
	var error := _connection.create_host(1, CHANNEL_COUNT)
	if error != OK:
		GdLinkCore.log_message(GdLinkCore.LogLevel.ERROR,
			"ENet client host failed: %s"%error_string(error))
		_destroy_connection()
		return error
	_is_hosting = false
	_next_identifier = 1 # Server is always 1 on the client side
	var packet_peer := _connection.connect_to_host(parts[0], parts[1].to_int(), CHANNEL_COUNT)
	if packet_peer == null:
		GdLinkCore.log_message(GdLinkCore.LogLevel.ERROR, "ENet could not reach %s"%join_address)
		_destroy_connection()
		return ERR_CANT_CONNECT
	return OK

func disconnect_peer(peer_identifier: int, reason: GdLinkCore.DisconnectReason) -> void:
	var packet_peer: ENetPacketPeer = _packet_peers_by_identifier.get(peer_identifier)
	if packet_peer == null:
		return
	local_reasons_by_identifier[peer_identifier] = reason
	packet_peer.peer_disconnect(reason)

func close(reason: GdLinkCore.DisconnectReason) -> void:
	_is_closing = true
	for peer_identifier: int in _packet_peers_by_identifier.keys():
		disconnect_peer(peer_identifier, reason)
	_destroy_if_closed()

func send_control(peer_identifier: int, payload: PackedByteArray) -> void:
	var packet_peer: ENetPacketPeer = _packet_peers_by_identifier.get(peer_identifier)
	if packet_peer == null:
		return
	if packet_peer.send(GdLinkCore.CHANNEL_GDLINK, payload, ENetPacketPeer.FLAG_RELIABLE) == OK:
		_record_sent(peer_identifier, payload.size())

func send_data(peer_identifier: int, channel: int, payload: PackedByteArray, reliable: bool) -> void:
	var packet_peer: ENetPacketPeer = _packet_peers_by_identifier.get(peer_identifier)
	if packet_peer == null:
		return
	var flags := ENetPacketPeer.FLAG_UNSEQUENCED
	if reliable: flags = ENetPacketPeer.FLAG_RELIABLE
	if packet_peer.send(channel, payload, flags) == OK:
		_record_sent(peer_identifier, payload.size())

func get_identity(peer_identifier: int) -> String:
	var packet_peer: ENetPacketPeer = _packet_peers_by_identifier.get(peer_identifier)
	if packet_peer != null:
		return packet_peer.get_remote_address()
	else:
		return ""

func get_link_stats(peer_identifier: int) -> Dictionary:
	var packet_peer: ENetPacketPeer = _packet_peers_by_identifier.get(peer_identifier)
	if packet_peer == null:
		return {}
	return {
		"rtt_msec": packet_peer.get_statistic(ENetPacketPeer.PEER_ROUND_TRIP_TIME),
		"loss": packet_peer.get_statistic(ENetPacketPeer.PEER_PACKET_LOSS) / PACKET_LOSS_SCALE,
	}

## Handle received [param event]
func _handle_event(event: Array) -> void:
	# event layout: [type, peer, data, channel]
	var event_type: int = event[0]
	var packet_peer: ENetPacketPeer = event[1]
	match event_type:
		ENetConnection.EVENT_CONNECT:
			_on_connect(packet_peer)
		ENetConnection.EVENT_DISCONNECT:
			_on_disconnect(packet_peer, event[2])
		ENetConnection.EVENT_RECEIVE:
			_on_receive(packet_peer, event)
		ENetConnection.EVENT_ERROR:
			GdLinkCore.log_message(GdLinkCore.LogLevel.ERROR, "Unrecognized ENet event")

## Handle conencted [param packet_peer]
func _on_connect(packet_peer: ENetPacketPeer) -> void:
	var peer_identifier := _register(packet_peer)
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG, "ENet peer %d connected"%peer_identifier)
	if _is_hosting:
		peer_connected.emit(peer_identifier)
	else:
		_is_client_connected = true
		join_succeeded.emit(peer_identifier)

## Handle disconencted [param packet_peer]
func _on_disconnect(packet_peer: ENetPacketPeer, remote_reason: int) -> void:
	var peer_identifier: int = _identifiers_by_packet_peer.get(packet_peer, 0)
	if peer_identifier == 0:
		if not _is_hosting && not _is_client_connected:
			GdLinkCore.log_message(GdLinkCore.LogLevel.WARN, "ENet join failed before connect")
			join_failed.emit(GdLinkCore.DisconnectReason.TRANSPORT_FAILURE)
		return
	var reason: int = local_reasons_by_identifier.get(peer_identifier, remote_reason)
	if reason == GdLinkCore.DisconnectReason.NONE:
		reason = GdLinkCore.DisconnectReason.TRANSPORT_FAILURE
	GdLinkCore.log_message(GdLinkCore.LogLevel.DEBUG,
		"ENet peer %d disconnected, reason %d"%[peer_identifier, reason])
	_forget(peer_identifier, packet_peer)
	if _is_hosting:
		peer_disconnected.emit(peer_identifier, reason)
	elif _is_client_connected:
		_is_client_connected = false
		peer_disconnected.emit(peer_identifier, reason)
	else:
		join_failed.emit(reason)
	_destroy_if_closed()

## Handle received packet [param event]
func _on_receive(packet_peer: ENetPacketPeer, event: Array) -> void:
	var payload := packet_peer.get_packet()
	var peer_identifier: int = _identifiers_by_packet_peer.get(packet_peer, 0)
	_record_received(peer_identifier, payload.size())
	match event[3]:
		GdLinkCore.CHANNEL_GDLINK:
			control_received.emit(peer_identifier, payload)
		_:
			data_received.emit(peer_identifier, event[3], payload)

## Register a new [param packet_peer]
func _register(packet_peer: ENetPacketPeer) -> int:
	var peer_identifier := _next_identifier
	_next_identifier += 1
	_packet_peers_by_identifier[peer_identifier] = packet_peer
	_identifiers_by_packet_peer[packet_peer] = peer_identifier
	return peer_identifier

## Erase a [param packet_peer] from memory
func _forget(peer_identifier: int, packet_peer: ENetPacketPeer) -> void:
	_packet_peers_by_identifier.erase(peer_identifier)
	_identifiers_by_packet_peer.erase(packet_peer)
	local_reasons_by_identifier.erase(peer_identifier)
	_traffic_counters.erase(peer_identifier)

## Call [method _destroy_connection if _connection is closed
func _destroy_if_closed() -> void:
	if _is_closing and _packet_peers_by_identifier.is_empty():
		_destroy_connection()

## Remove _connection data from memory
func _destroy_connection() -> void:
	if _connection != null: _connection.destroy()
	_connection = null
	_is_closing = false
	_is_client_connected = false
	_packet_peers_by_identifier.clear()
	_identifiers_by_packet_peer.clear()
	local_reasons_by_identifier.clear()
	_traffic_counters.clear()
