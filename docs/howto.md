# GdLink How-To

Access everything through the `GdLink.session` autoload.

## Contents

- [Setup](#setup)
- [Hosting](#hosting)
- [Joining and leaving](#joining-and-leaving)
- [Peers](#peers)
- [Authentication](#authentication)
- [Kicking and banning](#kicking-and-banning)
- [Server and peer meta](#server-and-peer-meta)
- [Scene flow](#scene-flow)
- [Sending data and RPCs](#sending-data-and-rpcs)
- [Network stats](#network-stats)
- [Transports](#transports)
- [Signals](#signals)
- [Enums and constants](#enums-and-constants)
- [Project settings](#project-settings)

## Setup

Call `setup()` once, before any `host()` or `join()`. The authenticator is optional and
defaults to `VersionAuthenticator`.

```gdscript
var transport := ENetTransport.new()
GdLink.session.setup(transport, VersionAuthenticator.new())
```

Calling `setup()` again swaps the transport and/or authenticator.

## Hosting

```gdscript
var error := GdLink.session.host("7777")
if error != OK:
	push_error("Host failed: %s" % error_string(error))
```

- Bind address format depends on the transport. ENet takes a port.
- `is_hosting` is `true` while hosting.
- `stop_hosting()` disconnects every peer. `hosting_stopped` fires after the last one leaves.

Set server meta (for example, [`MAX_PLAYERS`](#player-limits)) after `host()` returns.

## Joining and leaving

```gdscript
GdLink.session.join_succeeded.connect(func(assigned_identifier: int) -> void:
	print("Joined as %d" % assigned_identifier)
)
GdLink.session.join_failed.connect(func(reason: GdLinkCore.DisconnectReason) -> void:
	print("Join failed: %d" % reason)
)
GdLink.session.session_closed.connect(func(reason: GdLinkCore.DisconnectReason) -> void:
	print("Session closed: %d" % reason)
)

var error := GdLink.session.join("127.0.0.1:7777")
```

- `join_succeeded` fires after the player is authenticated and server meta has been synchronized.
- `join_failed` fires for rejections and transport failures before the host accepts you. Rejections arrive as `AUTH_REJECT_*` reasons.
- `session_closed` fires when an authenticated session ends.
- `is_client_authenticated` is `true` once the host accepts you.
- `leave()` closes your connection with the reason marked as `VOLUNTARY`.

## Peers

```gdscript
for peer: Peer in GdLink.session.get_authenticated_peers():
	print(peer.peer_identifier, " ", peer.identity)

var peer := GdLink.session.get_peer(peer_identifier)
var host := GdLink.session.get_host_peer()
```

- `get_authenticated_peers()` returns every authenticated remote peer.
- `get_peer()` returns `null` for the local peer and host.
- `get_host_peer()` returns the host's `Peer`.
- `Peer.identity` is set only on the host, and remains empty for clients. This can contain unique identifiers.
- `Peer.meta` holds each peer's meta. See [Server and peer meta](#server-and-peer-meta).
- `peer_joined(peer)` fires on clients when a remote peer finishes authenticating.
- `peer_authenticated` fires on the host only.
- `peer_removed(peer, reason)` fires when an authenticated peer leaves.

```gdscript
GdLink.session.peer_joined.connect(func(peer: Peer) -> void:
	print("Joined: %d" % peer.peer_identifier)
)
GdLink.session.peer_removed.connect(func(peer: Peer, reason: GdLinkCore.DisconnectReason) -> void:
	print("Left: %d" % peer.peer_identifier)
)
```

## Authentication

### Version

`VersionAuthenticator` compares the project name, the project version, and the `dlc` list. Both sides must match.

```gdscript
var authenticator := VersionAuthenticator.new()
authenticator.dlc = ["map_pack_1"] # order does not matter
GdLink.session.setup(transport, authenticator)
```

Name and version come from `application/config/name` and `application/config/version`.

### Password

`PasswordAuthenticator` extends `VersionAuthenticator`, so the version and `dlc` checks still apply.

```gdscript
GdLink.session.setup(transport, PasswordAuthenticator.new("password123"))
```

### Server Meta Settings

Set these on the host with `set_server_meta()`:

```gdscript
# Set max players allowed to join
GdLink.session.set_server_meta(Session.META_KEY_MAX_PLAYERS, 8)

# Set to count host towards the max player limit
GdLink.session.set_server_meta(Session.META_KEY_CLIENT_SERVER, true)

# Set to block new players from joining
GdLink.session.set_server_meta(Session.META_KEY_PRIVATE_SESSION, true)
```

## Kicking and banning

```gdscript
GdLink.session.kick(peer_identifier, GdLinkCore.DisconnectReason.KICKED)

GdLink.session.ban_peer(peer.identity) # default 30 minutes
GdLink.session.ban_peer(peer.identity, 3600) # Set ban time in seconds
GdLink.session.ban_peer(peer.identity, 0) # Use 0 for permanent ban
GdLink.session.unban_peer(peer.identity)

var bans := GdLink.session.get_banned_peers() # identity : unix expiry (-1 if permanent)
```

- Kick and ban are host-only. `peer.identity` is only available on the host.
- `ban_peer()` also kicks any connected peer with that identity.
- Bans are saved to `gdlink/bans/save_path` and reloaded when hosting starts.

## Server and peer meta

Meta is host-owned state that replicates to every peer. Late joiners receive a full snapshot.

```gdscript
# Host
GdLink.session.set_server_meta(&"map", "forest")
GdLink.session.erase_server_meta(&"map")
GdLink.session.set_peer_meta(peer_identifier, &"nickname", "Ana")
GdLink.session.erase_peer_meta(peer_identifier, &"nickname")

# Any peer
var server_info := GdLink.session.get_server_meta()
var peer_info := GdLink.session.get_peer_meta(peer_identifier)
```

- Keys are `StringName` or `String` and limited to 32 bytes.
- Values must be serializable. Objects, callables, signals, and RIDs are rejected.
- Writes are batched and sent once per frame.
- Clients can read meta but cannot write it.

## Scene flow

Scene swaps act as a barrier. Every member must load the scene and confirms before any side resumes.

### Host

```gdscript
var error := GdLink.session.swap_scene("res://levels/forest.tscn", {"seed": 42})
```

- The timeout defaults to `gdlink/scene/load_timeout_seconds`.
- Returns `ERR_BUSY` while a scene swap is already under way.
- Must call `confirm_scene_loaded()` once ready, or scene swap will stay blocked.
- Dictionary of arguments is optional but can be used for syncing things like seeds.

### Client

```gdscript
func _ready() -> void:
	GdLink.session.scene_changed.connect(_on_scene_changed)

func _on_scene_changed(scene: String, args: Dictionary) -> void:
	get_tree().change_scene_to_file(scene) # deferred until the end of the frame
```

In the new scene's root `_ready()`:

```gdscript
func _ready() -> void:
	GdLink.session.confirm_scene_loaded()
```

- Must call `confirm_scene_loaded()` once ready, or timeout will lead to kick with `SCENE_LOAD_TIMEOUT`.

### Both sides

- `scene_ready(epoch)` fires when every member has confirmed.
- While the barrier is open, reliable sends are queued and inbound data is held. Unreliable sends are dropped and emit `data_dropped`.
- Late joiners will automatically receive this information as well.

## Sending data and RPCs

GdLink is set as the multiplayer peer automatically, so Godot's RPC system works as usual:

```gdscript
@rpc("any_peer", "reliable")
func spawn_item(item_id: int) -> void:
	pass
```

For raw payloads:

```gdscript
GdLink.session.send_data(peer_identifier, 0, payload, true) # channel, payload, reliable
GdLink.session.data_received.connect(func(peer_identifier: int, channel: int, payload: PackedByteArray) -> void:
	pass
)
```

- Channels `0` through `2` are available. Channel `3` is reserved for GdLink control traffic.
- Payloads are capped at `GdLinkCore.MAX_PAYLOAD_BYTES` (4096 bytes).
- Clients send to the host with peer ID `1`.

### Client-to-client traffic

By default, clients can reach only the host. RPCs or `send_data()` calls from a client to another client are dropped. To route them through the host, enable [`gdlink/relay/enabled`](#project-settings).

- Relayed packets pass through the host's scene barrier and channel checks, so the host can still hold or drop them.
- Relay adds load to the host, since each relayed packet must be received by the host before they send it to the correct peer.

## Network stats

```gdscript
GdLink.session.set_metrics_mode(GdLinkMetrics.Mode.ALL)
GdLink.session.metrics_sampled.connect(func(peer_identifier: int, sample: Dictionary) -> void:
	print(sample)
)

var stats := GdLink.session.get_metrics(peer_identifier)
# {latest: {...}, average: {...}, min: {...}, max: {...}}
```

- Traffic keys are `packets_in`, `packets_out`, `bytes_in`, and `bytes_out`, as per-second rates.
- `rtt_msec` and `loss` may be included based on the transport. `loss` is a fraction from 0 to 1.
- `OFF` disables sampling. For performance, only enable while actively in use.
- May also use `RTT_ONLY`, `QUALITY_ONLY`, and `DATA_IO_ONLY` to only sample a portion of metrics

## Transports

| Transport | Host address | Join address | Notes |
|---|---|---|---|
| `ENetTransport` | `"port"` | `"ip:port"` | Default for LAN and internet |
| `SteamRelayTransport` | `"virtual_port"` | `"host_steam_id:virtual_port"` | Requires Steam to be initialized |
| `OfflineTransport` | `"port"` | `"127.0.0.1:port"` | Useful for testing |

### Simulated network

`SimulatedNetworkTransport` wraps any transport and adds latency, jitter, and loss for testing.

```gdscript
var inner := ENetTransport.new()
var transport := SimulatedNetworkTransport.new(inner, SimulatedNetworkTransport.preset_wan())
GdLink.session.setup(transport, VersionAuthenticator.new())
```

Presets: `preset_lan()`, `preset_wan()`, `preset_hostile()`. Pass a `Profile` for custom values.

## Project settings

| Setting | Default | Purpose |
|---|---|---|
| `gdlink/authentication/timeout_seconds` | `10.0` | Time allowed for peer to authenticate themselves |
| `gdlink/authentication/attempts_per_minute` | `5` | Failed attempts per identity per minute |
| `gdlink/scene/load_timeout_seconds` | `30.0` | Default `swap_scene()` timeout |
| `gdlink/metrics/sampling_size` | `10` | Samples kept per peer |
| `gdlink/metrics/sample_interval_seconds` | `1.0` | Seconds between samples |
| `gdlink/bans/save_path` | `user://server_bans.json` | Ban list file, or empty to disable saving |
| `gdlink/relay/enabled` | `false` | Route client-to-client traffic through the host |
| `gdlink/logging/level` | `INFO` | Default logging level to display |

The log level can also be set on the command line: `--gdlink-log=debug`.
