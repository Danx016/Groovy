import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../models/song.dart';
import 'device_info_service.dart';
import 'groovy_api_service.dart';
import 'storage_service.dart';

/// Represents a remote Groovy instance available on the local network (LAN) or cloud.
class GroovyRemoteDevice {
  final String id;
  final String name;
  final String platform;
  final String model;
  final String host;
  final int port;
  final bool isLocalLan;
  final int? userId;
  final String? userEmail;
  final Song? currentSong;
  final bool isPlaying;
  final double? volume;
  final DateTime lastSeen;

  GroovyRemoteDevice({
    required this.id,
    required this.name,
    required this.platform,
    required this.model,
    this.host = '',
    this.port = 42425,
    this.isLocalLan = false,
    this.userId,
    this.userEmail,
    this.currentSong,
    this.isPlaying = false,
    this.volume = 1.0,
    required this.lastSeen,
  });

  GroovyRemoteDevice copyWith({
    String? id,
    String? name,
    String? platform,
    String? model,
    String? host,
    int? port,
    bool? isLocalLan,
    int? userId,
    String? userEmail,
    Song? currentSong,
    bool? isPlaying,
    double? volume,
    DateTime? lastSeen,
  }) {
    return GroovyRemoteDevice(
      id: id ?? this.id,
      name: name ?? this.name,
      platform: platform ?? this.platform,
      model: model ?? this.model,
      host: host ?? this.host,
      port: port ?? this.port,
      isLocalLan: isLocalLan ?? this.isLocalLan,
      userId: userId ?? this.userId,
      userEmail: userEmail ?? this.userEmail,
      currentSong: currentSong ?? this.currentSong,
      isPlaying: isPlaying ?? this.isPlaying,
      volume: volume ?? this.volume,
      lastSeen: lastSeen ?? this.lastSeen,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'platform': platform,
    'model': model,
    'host': host,
    'port': port,
    'isLocalLan': isLocalLan,
    'user_id': userId,
    'user_email': userEmail,
    'isPlaying': isPlaying,
    'volume': volume,
    'song': currentSong?.toJson(),
  };

  factory GroovyRemoteDevice.fromJson(Map<String, dynamic> json, {String? host, int? port}) {
    final resolvedHost = host ?? json['host']?.toString() ?? json['ip_address']?.toString() ?? '';
    final isLan = host != null && host.isNotEmpty;
    final rawUserId = json['user_id'] ?? json['userId'];
    final parsedUserId = rawUserId is int ? rawUserId : int.tryParse(rawUserId?.toString() ?? '');
    final parsedEmail = json['user_email']?.toString() ?? json['userEmail']?.toString() ?? json['email']?.toString();

    return GroovyRemoteDevice(
      id: json['device_key']?.toString() ?? json['device_id']?.toString() ?? json['id']?.toString() ?? '',
      name: json['device_name']?.toString() ?? json['name']?.toString() ?? 'Groovy Device',
      platform: json['platform']?.toString() ?? 'Dispositivo',
      model: json['device_model']?.toString() ?? json['model']?.toString() ?? '',
      host: resolvedHost,
      port: port ?? (json['port'] is int ? json['port'] : int.tryParse(json['port']?.toString() ?? '42425') ?? 42425),
      isLocalLan: isLan,
      userId: parsedUserId,
      userEmail: parsedEmail,
      isPlaying: json['isPlaying'] == true || json['is_playing'] == 1 || json['is_playing'] == true,
      currentSong: json['song'] != null
          ? Song.fromJson(json['song'] as Map<String, dynamic>)
          : (json['song_id'] != null && json['title'] != null
              ? Song(
                  id: json['song_id'].toString(),
                  title: json['title'].toString(),
                  artist: json['artist']?.toString() ?? '',
                  album: json['album']?.toString(),
                  coverArt: json['cover_art']?.toString(),
                  duration: (json['duration'] as num?)?.toInt(),
                  isLocal: false,
                )
              : null),
      lastSeen: DateTime.now(),
    );
  }
}

/// Hybrid P2P LAN + Cloud Groovy Connect Service.
/// Coordinates cross-device discovery, real-time synchronization, and remote playback
/// controls across Windows, Android, Mac, Linux, and Web anywhere (local Wi-Fi or over internet).
class GroovyConnectService extends ChangeNotifier {
  static final GroovyConnectService _instance = GroovyConnectService._internal();
  factory GroovyConnectService() => _instance;
  GroovyConnectService._internal();

  static const int _defaultUdpPort = 42424;
  static const int _defaultHttpPort = 42425;

  HttpServer? _httpServer;
  RawDatagramSocket? _udpSocket;
  int _actualHttpPort = _defaultHttpPort;

  String _localDeviceId = '';
  String _localDeviceName = '';
  String _localPlatform = '';
  String _localModel = '';
  String _localIp = '';
  String? _cachedAuthToken;
  int? _cachedUserId;
  String? _cachedUserEmail;

  final Map<String, GroovyRemoteDevice> _discoveredDevices = {};
  GroovyRemoteDevice? _connectedDevice;
  bool _isDiscovering = false;
  Timer? _discoveryTimer;
  Timer? _pruneTimer;
  Timer? _commandPollTimer;
  Timer? _statusSyncTimer;
  Timer? _presenceHeartbeatTimer;
  bool _isPollingCommands = false;
  bool _isSyncingStatus = false;

  HttpClient? _lanHttpClient;
  HttpClient get _persistentLanClient {
    return _lanHttpClient ??= HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 2000);
  }
  int _consecutiveLanFailures = 0;

  // Transfer deduplication state to prevent race conditions & duplicate playback resets
  String? _lastReceivedTransferSongId;
  DateTime? _lastReceivedTransferTime;

  bool _isDuplicateTransfer(String songId) {
    final now = DateTime.now();
    if (_lastReceivedTransferSongId == songId &&
        _lastReceivedTransferTime != null &&
        now.difference(_lastReceivedTransferTime!) < const Duration(milliseconds: 2000)) {
      debugPrint('[GroovyConnect] Deduplicating rapid repeat transfer for song: $songId');
      return true;
    }
    _lastReceivedTransferSongId = songId;
    _lastReceivedTransferTime = now;
    return false;
  }

  // Callbacks hooked to PlayerProvider
  Future<void> Function(
    Song song,
    int positionMs,
    bool isPlaying,
    String fromDevice,
    List<Song>? queue,
    int? queueIndex,
  )? onTransferReceived;

  void Function(String action, dynamic value)? onCommandReceived;
  Map<String, dynamic> Function()? onProvidePlayerStatus;

  void Function({
    Song? song,
    required Duration position,
    required Duration duration,
    required bool isPlaying,
    required double volume,
  })? onRemoteStatusUpdated;

  void Function(Map<String, dynamic> payload)? onLibrarySyncReceived;

  List<GroovyRemoteDevice> get discoveredDevices => _discoveredDevices.values.toList();
  GroovyRemoteDevice? get connectedDevice => _connectedDevice;
  bool get isConnected => _connectedDevice != null;
  bool get isDiscovering => _isDiscovering;
  String get localDeviceId => _localDeviceId;
  String get localDeviceName => _localDeviceName;
  String get localPlatform => _localPlatform;
  String get localModel => _localModel;
  String get localIp => _localIp;
  int get httpPort => _actualHttpPort;
  String? get cachedAuthToken => _cachedAuthToken;

  Future<void> _detectLocalIp() async {
    if (kIsWeb) return;
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLinkLocal: false,
      );

      bool isVirtualAdapter(String name) {
        final lower = name.toLowerCase();
        return lower.contains('vethernet') ||
            lower.contains('wsl') ||
            lower.contains('virtual') ||
            lower.contains('vbox') ||
            lower.contains('vmware') ||
            lower.contains('docker') ||
            lower.contains('hyper-v') ||
            lower.contains('tailscale') ||
            lower.contains('zerotier') ||
            lower.contains('tap') ||
            lower.contains('tun');
      }

      // Priority 1: Physical Wi-Fi / WLAN interfaces
      for (final iface in interfaces) {
        if (isVirtualAdapter(iface.name)) continue;
        final name = iface.name.toLowerCase();
        if (name.contains('wlan') || name.contains('wi-fi') || name.contains('wl')) {
          for (final addr in iface.addresses) {
            if (!addr.isLoopback && !addr.address.startsWith('127.') && !addr.address.startsWith('169.254.')) {
              _localIp = addr.address;
              return;
            }
          }
        }
      }

      // Priority 2: Physical Ethernet / LAN interfaces
      for (final iface in interfaces) {
        if (isVirtualAdapter(iface.name)) continue;
        final name = iface.name.toLowerCase();
        if (name.contains('eth') || name.contains('ethernet') || name.contains('en')) {
          for (final addr in iface.addresses) {
            if (!addr.isLoopback && !addr.address.startsWith('127.') && !addr.address.startsWith('169.254.')) {
              _localIp = addr.address;
              return;
            }
          }
        }
      }

      // Priority 3: Non-virtual adapter with standard private IP (192.168.x.x, 10.x.x.x)
      for (final iface in interfaces) {
        if (isVirtualAdapter(iface.name)) continue;
        for (final addr in iface.addresses) {
          if (!addr.isLoopback &&
              !addr.address.startsWith('127.') &&
              (addr.address.startsWith('192.168.') || addr.address.startsWith('10.'))) {
            _localIp = addr.address;
            return;
          }
        }
      }

      // Fallback: Any non-loopback IPv4
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (!addr.isLoopback && !addr.address.startsWith('127.') && !addr.address.startsWith('169.254.')) {
            _localIp = addr.address;
            return;
          }
        }
      }
    } catch (_) {}
  }

  Future<void> _probeAndUpgradeLanDevice(String remoteDeviceId, String host, int port) async {
    if (kIsWeb || host.isEmpty || host == '127.0.0.1' || host == _localIp) return;
    try {
      final uri = Uri.parse('http://$host:$port/groovy/info');
      final request = await _persistentLanClient.getUrl(uri).timeout(const Duration(milliseconds: 2000));
      final response = await request.close().timeout(const Duration(milliseconds: 2000));
      if (response.statusCode == HttpStatus.ok) {
        final existing = _discoveredDevices[remoteDeviceId];
        final now = DateTime.now();
        if (existing != null) {
          final upgraded = existing.copyWith(
            host: host,
            port: port,
            isLocalLan: true,
            lastSeen: now,
          );
          _discoveredDevices[remoteDeviceId] = upgraded;
          if (_connectedDevice?.id == remoteDeviceId) {
            _connectedDevice = upgraded;
          }
          notifyListeners();
        } else if (_connectedDevice?.id == remoteDeviceId) {
          _connectedDevice = _connectedDevice!.copyWith(
            host: host,
            port: port,
            isLocalLan: true,
            lastSeen: now,
          );
          notifyListeners();
        }
      }
    } catch (_) {
    }
  }

  /// Initializes the service: local LAN P2P UDP + HTTP server, and cloud relay polling.
  Future<void> initialize() async {
    try {
      final info = await DeviceInfoService().getDeviceInfo();
      _localPlatform = info.platform;
      _localModel = info.deviceModel;
      _localDeviceName = info.deviceModel;

      final prefs = await SharedPreferences.getInstance();
      var id = prefs.getString('groovy_cloud_device_id_v2');
      if (id == null || id.isEmpty) {
        id = 'dev_${info.platform.toLowerCase()}_${const Uuid().v4().substring(0, 8)}';
        await prefs.setString('groovy_cloud_device_id_v2', id);
      }
      _localDeviceId = id;
      GroovyApiService().setDeviceId(_localDeviceId);

      final storedToken = await StorageService().getUserToken();
      if (storedToken != null && storedToken.isNotEmpty) {
        _cachedAuthToken = storedToken;
      }

      final storedProfile = await StorageService().getUserProfile();
      if (storedProfile != null) {
        final rawId = storedProfile['id'];
        _cachedUserId = rawId is int ? rawId : int.tryParse(rawId?.toString() ?? '');
        _cachedUserEmail = storedProfile['email']?.toString();
      }

      await _detectLocalIp();

      // 1. Start local network P2P services (Wi-Fi discovery without internet dependency)
      if (!kIsWeb) {
        await _startHttpServer();
        await _startUdpListener();
      }

      // 2. Start background cloud command polling loop
      _startCommandPollLoop();

      // 3. Start cloud presence heartbeat (every 2s)
      _startPresenceHeartbeat();

      // 4. Prune devices not seen in > 45 seconds
      _pruneTimer?.cancel();
      _pruneTimer = Timer.periodic(const Duration(seconds: 12), (_) => _pruneStaleDevices());

      debugPrint('[GroovyConnect] Hybrid P2P LAN + Cloud initialized for device: $_localDeviceId ($_localDeviceName) IP: $_localIp on HTTP: $_actualHttpPort');
    } catch (e) {
      debugPrint('[GroovyConnect] Init error: $e');
    }
  }

  /// Starts the embedded HTTP server for local LAN transfer and remote control.
  Future<void> _startHttpServer() async {
    if (kIsWeb) return;
    try {
      try {
        _httpServer = await HttpServer.bind(InternetAddress.anyIPv4, _defaultHttpPort);
      } catch (_) {
        // Fallback to ephemeral port if 42425 is already bound
        _httpServer = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      }
      _actualHttpPort = _httpServer!.port;

      _httpServer!.listen(_handleHttpRequest, onError: (e) {
        debugPrint('[GroovyConnect] HTTP server error: $e');
      });
    } catch (e) {
      debugPrint('[GroovyConnect] Could not bind HTTP server: $e');
    }
  }

  Future<void> _handleHttpRequest(HttpRequest req) async {
    final origin = req.headers.value('origin');
    if (origin != null &&
        !origin.startsWith('http://localhost') &&
        !origin.startsWith('http://127.0.0.1') &&
        !origin.startsWith('http://192.168.') &&
        !origin.startsWith('http://10.') &&
        !origin.startsWith('http://172.')) {
      req.response.statusCode = HttpStatus.forbidden;
      req.response.write('Forbidden origin');
      await req.response.close();
      return;
    }

    req.response.headers.add('Access-Control-Allow-Origin', origin ?? '*');
    req.response.headers.add('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
    req.response.headers.add('Access-Control-Allow-Headers', 'Content-Type, X-Groovy-Sender, X-Groovy-Auth');

    if (req.method == 'OPTIONS') {
      req.response.statusCode = HttpStatus.ok;
      await req.response.close();
      return;
    }

    final path = req.uri.path;
    try {
      if (path == '/groovy/info' || path == '/groovy/status') {
        final status = onProvidePlayerStatus?.call() ?? {};
        final payload = {
          'id': _localDeviceId,
          'name': _localDeviceName,
          'platform': _localPlatform,
          'model': _localModel,
          'port': _actualHttpPort,
          ...status,
        };
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(payload));
        await req.response.close();
        return;
      }

      if (path == '/groovy/transfer' && req.method == 'POST') {
        final bodyStr = await utf8.decodeStream(req);
        final data = jsonDecode(bodyStr) as Map<String, dynamic>;

        final songData = data['song'] as Map<String, dynamic>?;
        final positionMs = (data['positionMs'] as num?)?.toInt() ?? 0;
        final isPlaying = data['isPlaying'] as bool? ?? true;
        final fromDevice = data['fromDevice']?.toString() ?? 'Dispositivo Groovy';

        if (songData != null && onTransferReceived != null) {
          var song = Song.fromJson(songData);
          if (song.isLocal && (song.path == null || !File(song.path!).existsSync())) {
            song = song.copyWith(isLocal: false);
          }

          List<Song>? queue;
          final queueData = data['queue'] as List<dynamic>?;
          if (queueData != null) {
            queue = queueData.map((s) {
              var qs = Song.fromJson(s as Map<String, dynamic>);
              if (qs.isLocal && (qs.path == null || !File(qs.path!).existsSync())) {
                qs = qs.copyWith(isLocal: false);
              }
              return qs;
            }).toList();
          }
          final queueIndex = (data['queueIndex'] as num?)?.toInt();

          // Immediately acknowledge 200 OK before kicking off async playback preparation
          // to prevent sender HTTP client timeout and socket reset
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'success': true, 'message': 'Playback transferred'}));
          await req.response.close();

          if (!_isDuplicateTransfer(song.id)) {
            unawaited(
              onTransferReceived!(song, positionMs, isPlaying, fromDevice, queue, queueIndex)
                  .catchError((e) {
                debugPrint('[GroovyConnect] Error executing onTransferReceived: $e');
              }),
            );
          }
          return;
        }
      }

      if (path == '/groovy/control' && req.method == 'POST') {
        final bodyStr = await utf8.decodeStream(req);
        final data = jsonDecode(bodyStr) as Map<String, dynamic>;
        final action = data['action']?.toString() ?? '';
        final value = data['value'];

        if (onCommandReceived != null && action.isNotEmpty) {
          onCommandReceived!(action, value);
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'success': true}));
          await req.response.close();
          return;
        }
      }

      req.response.statusCode = HttpStatus.notFound;
      req.response.write('Not found');
      await req.response.close();
    } catch (e) {
      debugPrint('[GroovyConnect] HTTP handle error: $e');
      try {
        req.response.statusCode = HttpStatus.internalServerError;
        req.response.write(jsonEncode({'error': e.toString()}));
        await req.response.close();
      } catch (_) {}
    }
  }

  /// Starts UDP socket to receive LAN discovery broadcasts on the local Wi-Fi.
  Future<void> _startUdpListener() async {
    if (kIsWeb) return;
    try {
      _udpSocket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        _defaultUdpPort,
        reuseAddress: true,
        reusePort: !Platform.isWindows && !Platform.isAndroid,
      );
      _udpSocket!.broadcastEnabled = true;

      _udpSocket!.listen((event) {
        if (event == RawSocketEvent.read) {
          final dg = _udpSocket!.receive();
          if (dg != null) {
            _handleUdpPacket(dg);
          }
        }
      });
      debugPrint('[GroovyConnect] UDP discovery socket bound on port $_defaultUdpPort');
    } catch (e) {
      debugPrint('[GroovyConnect] UDP bind warning: $e');
    }
  }

  void _handleUdpPacket(Datagram dg) {
    try {
      final msg = utf8.decode(dg.data);
      final json = jsonDecode(msg) as Map<String, dynamic>;
      final type = json['type'] as String?;
      final senderId = json['id'] as String?;

      if (senderId == _localDeviceId) return; // Ignore self

      final senderUserId = (json['user_id'] as num?)?.toInt();
      final senderEmail = (json['user_email'] as String?)?.toLowerCase().trim();

      // Account Isolation Check:
      // A device should only be discovered if both devices belong to the same authenticated account.
      final bool hasLocalAuth = (_cachedUserId != null && _cachedUserId! > 0) || (_cachedUserEmail != null && _cachedUserEmail!.isNotEmpty);
      final bool hasRemoteAuth = (senderUserId != null && senderUserId > 0) || (senderEmail != null && senderEmail.isNotEmpty);

      if (hasLocalAuth && hasRemoteAuth) {
        final bool userIdMatches = _cachedUserId != null && senderUserId != null && _cachedUserId == senderUserId;
        final bool userEmailMatches = _cachedUserEmail != null && senderEmail != null && _cachedUserEmail!.toLowerCase().trim() == senderEmail;
        if (!userIdMatches && !userEmailMatches) {
          // Belongs to a different account! Ignore packet.
          return;
        }
      } else {
        // One or both devices are not logged in with an account, do not discover across network
        return;
      }

      final senderHost = dg.address.address;
      final senderPort = (json['port'] as num?)?.toInt() ?? _defaultHttpPort;

      if (type == 'GROOVY_DISCOVER') {
        // Send back an announcement packet directly to the sender
        final status = onProvidePlayerStatus?.call() ?? {};
        final reply = jsonEncode({
          'type': 'GROOVY_ANNOUNCE',
          'id': _localDeviceId,
          'name': _localDeviceName,
          'platform': _localPlatform,
          'model': _localModel,
          'port': _actualHttpPort,
          'isPlaying': status['isPlaying'] ?? false,
          'song': status['song'],
          'user_id': _cachedUserId,
          'user_email': _cachedUserEmail?.toLowerCase().trim(),
        });
        _udpSocket?.send(utf8.encode(reply), dg.address, dg.port);
      }

      if (type == 'GROOVY_ANNOUNCE' || type == 'GROOVY_DISCOVER') {
        final device = GroovyRemoteDevice.fromJson(json, host: senderHost, port: senderPort);
        _discoveredDevices[device.id] = device;
        if (_connectedDevice?.id == device.id) {
          _connectedDevice = _connectedDevice!.copyWith(
            host: senderHost,
            port: senderPort,
            isLocalLan: true,
            lastSeen: DateTime.now(),
            isPlaying: device.isPlaying,
            currentSong: device.currentSong ?? _connectedDevice!.currentSong,
          );
        }
        notifyListeners();
      }
    } catch (_) {
      // Ignore malformed UDP packets
    }
  }

  /// Sends periodic presence heartbeat to cloud backend.
  void _startPresenceHeartbeat() {
    _presenceHeartbeatTimer?.cancel();
    _presenceHeartbeatTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      _sendPresencePing();
    });
    // Send immediate ping
    _sendPresencePing();
  }

  Future<void> _sendPresencePing() async {
    try {
      if (_cachedAuthToken == null || _cachedAuthToken!.isEmpty) {
        _cachedAuthToken = await StorageService().getUserToken();
      }

      final status = onProvidePlayerStatus?.call() ?? {};
      final songMap = status['song'] as Map<String, dynamic>?;
      Song? song;
      if (songMap != null) {
        try {
          song = Song.fromJson(songMap);
        } catch (_) {}
      }

      final posMs = (status['positionMs'] as num?)?.toInt() ?? 0;
      final vol = (status['volume'] as num?)?.toDouble();

      await GroovyApiService().reportPlaybackState(
        token: _cachedAuthToken ?? '',
        song: song ?? Song(id: '', title: ''),
        isPlaying: status['isPlaying'] == true,
        position: posMs ~/ 1000,
        positionMs: posMs,
        listenDeltaSeconds: 0,
        deviceId: _localDeviceId,
        volume: vol,
        localIp: _localIp,
        localPort: _actualHttpPort,
      );
    } catch (_) {}
  }

  /// Updates cached auth token and user info to fetch user-specific devices and isolate discovery.
  void updateAuth({String? token, int? userId, String? userEmail}) {
    final bool isExplicitLogout = _cachedAuthToken != null && _cachedAuthToken!.isNotEmpty && (token == null || token.isEmpty);
    final bool isUserSwitch = (_cachedUserId != null && userId != null && _cachedUserId != userId) ||
        (_cachedUserEmail != null && userEmail != null && _cachedUserEmail!.toLowerCase().trim() != userEmail.toLowerCase().trim()) ||
        isExplicitLogout;

    _cachedAuthToken = token;
    if (userId != null && userId > 0) {
      _cachedUserId = userId;
    }
    if (userEmail != null && userEmail.isNotEmpty) {
      _cachedUserEmail = userEmail;
    }

    if (isUserSwitch) {
      debugPrint('[GroovyConnect] User account switched or logged out. Resetting connection and discovered devices.');
      _discoveredDevices.clear();
      if (_connectedDevice != null) {
        disconnect();
      }
      notifyListeners();
    }

    if (token != null && token.isNotEmpty) {
      discover(authToken: token);
    }
  }

  /// Updates cached auth token to fetch user-specific devices and receive private commands.
  void updateAuthToken(String? token) {
    updateAuth(token: token, userId: _cachedUserId, userEmail: _cachedUserEmail);
  }

  bool _isListeningCloudCommands = false;

  /// Starts the cloud command long-poll loop to receive actions from other devices in real-time over the server.
  void _startCommandPollLoop() {
    _commandPollTimer?.cancel();
    _isListeningCloudCommands = true;
    unawaited(_runCloudCommandLoop());
  }

  Future<void> _runCloudCommandLoop() async {
    while (_isListeningCloudCommands) {
      bool hadCommands = false;
      if (_localDeviceId.isNotEmpty) {
        hadCommands = await _pollCloudCommands();
      }
      if (!_isListeningCloudCommands) break;
      await Future.delayed(hadCommands ? const Duration(milliseconds: 150) : const Duration(milliseconds: 1500));
    }
  }

  /// Polls pending cloud commands targeting this device. Returns true if commands were processed.
  Future<bool> _pollCloudCommands() async {
    if (_localDeviceId.isEmpty || _isPollingCommands) return false;
    _isPollingCommands = true;

    try {
      final commands = await GroovyApiService().getPendingCommands(
        deviceId: _localDeviceId,
        token: _cachedAuthToken,
      );
      if (commands.isEmpty) return false;

      // Consolidation: If a transfer is present in the batch, older playback/skip commands
      // in the same batch are obsolete. Also keep only the latest transfer command.
      final hasTransfer = commands.any((c) => c['action'] == 'transfer');
      final Iterable<Map<String, dynamic>> consolidatedCommands;
      if (hasTransfer) {
        final lastTransferIndex = commands.lastIndexWhere((c) => c['action'] == 'transfer');
        consolidatedCommands = commands.sublist(lastTransferIndex).where((c) {
          final a = c['action']?.toString();
          return a == 'transfer' || a == 'volume' || a == 'seek';
        });
      } else {
        consolidatedCommands = commands;
      }

      for (final cmd in consolidatedCommands) {
        try {
          final action = cmd['action']?.toString() ?? '';
          final payload = cmd['payload'];

          debugPrint('[GroovyConnect] Cloud command received: $action');

          if (action == 'transfer' && payload is Map) {
            Map<String, dynamic>? songData;
            if (payload['song'] is Map) {
              songData = Map<String, dynamic>.from(payload['song'] as Map);
            }
            final positionMs = (payload['positionMs'] as num?)?.toInt() ?? 0;
            final isPlaying = payload['isPlaying'] as bool? ?? true;
            final fromDevice = payload['fromDevice']?.toString() ?? 'Dispositivo Remoto';

            if (songData != null && onTransferReceived != null) {
              final song = Song.fromJson(songData).copyWith(isLocal: false);

              List<Song>? queue;
              final queueData = payload['queue'] as List<dynamic>?;
              if (queueData != null) {
                queue = [];
                for (final item in queueData) {
                  try {
                    if (item is Map) {
                      final itemMap = Map<String, dynamic>.from(item);
                      queue.add(Song.fromJson(itemMap).copyWith(isLocal: false));
                    }
                  } catch (_) {}
                }
              }
              final queueIndex = (payload['queueIndex'] as num?)?.toInt();

              if (!_isDuplicateTransfer(song.id)) {
                // Run asynchronously without blocking the command polling loop
                unawaited(
                  onTransferReceived!(song, positionMs, isPlaying, fromDevice, queue, queueIndex)
                      .catchError((e) {
                    debugPrint('[GroovyConnect] Error executing onTransferReceived: $e');
                  }),
                );
              }
            }
          } else if (action == 'control' || action == 'play' || action == 'pause' || action == 'skipNext' || action == 'skipPrevious' || action == 'seek' || action == 'volume' || action == 'togglePlayPause') {
            String controlAction = action;
            dynamic controlValue;
            if (payload is Map) {
              controlAction = payload['action']?.toString() ?? action;
              controlValue = payload['value'];
            } else if (payload is num) {
              controlValue = payload;
            }
            if (onCommandReceived != null && controlAction.isNotEmpty) {
              try {
                onCommandReceived!(controlAction, controlValue);
              } catch (e) {
                debugPrint('[GroovyConnect] Error executing onCommandReceived: $e');
              }
            }
          } else if (action == 'library_sync' && payload is Map) {
            final syncPayload = Map<String, dynamic>.from(payload);
            debugPrint('[GroovyConnect] Real-time library sync received: ${syncPayload['type']}');
            try {
              onLibrarySyncReceived?.call(syncPayload);
            } catch (e) {
              debugPrint('[GroovyConnect] Error executing onLibrarySyncReceived: $e');
            }
          }
        } catch (cmdError) {
          debugPrint('[GroovyConnect] Error processing command: $cmdError');
        }
      }
      return true;
    } catch (e) {
      return false;
    } finally {
      _isPollingCommands = false;
    }
  }

  /// Discovers other Groovy devices via local Wi-Fi UDP broadcast and Cloud API.
  Future<void> discover({String? authToken}) async {
    if (_isDiscovering) return;
    if (authToken != null) _cachedAuthToken = authToken;
    _isDiscovering = true;
    notifyListeners();

    // 1. Send UDP broadcast to local Wi-Fi network (P2P zero-latency discovery)
    if (!kIsWeb && _udpSocket != null) {
      try {
        final status = onProvidePlayerStatus?.call() ?? {};
        final discoverPacket = jsonEncode({
          'type': 'GROOVY_DISCOVER',
          'id': _localDeviceId,
          'name': _localDeviceName,
          'platform': _localPlatform,
          'model': _localModel,
          'port': _actualHttpPort,
          'isPlaying': status['isPlaying'] ?? false,
          'song': status['song'],
          'user_id': _cachedUserId,
          'user_email': _cachedUserEmail?.toLowerCase().trim(),
        });
        final bytes = utf8.encode(discoverPacket);

        // 1a. Send to subnet-directed broadcast on all non-loopback interfaces (crucial for Wi-Fi routers)
        try {
          final interfaces = await NetworkInterface.list(
            type: InternetAddressType.IPv4,
            includeLinkLocal: false,
          );
          for (final iface in interfaces) {
            for (final addr in iface.addresses) {
              if (!addr.isLoopback && !addr.address.startsWith('127.')) {
                final parts = addr.address.split('.');
                if (parts.length == 4) {
                  final subnetBroadcast = '${parts[0]}.${parts[1]}.${parts[2]}.255';
                  try {
                    _udpSocket?.send(bytes, InternetAddress(subnetBroadcast), _defaultUdpPort);
                  } catch (_) {}
                }
              }
            }
          }
        } catch (_) {}

        // 1b. Send global and SSDP multicast
        try {
          _udpSocket?.send(bytes, InternetAddress('255.255.255.255'), _defaultUdpPort);
        } catch (_) {}
        try {
          _udpSocket?.send(bytes, InternetAddress('239.255.255.250'), _defaultUdpPort);
        } catch (_) {}
      } catch (e) {
        debugPrint('[GroovyConnect] UDP discovery broadcast error: $e');
      }
    }

    // 2. Query Cloud API relay (for remote / 4G / outside network devices)
    try {
      await _fetchCloudDevices(_cachedAuthToken);
    } catch (e) {
      debugPrint('[GroovyConnect] Cloud discovery note: $e');
    }

    _discoveryTimer?.cancel();
    _discoveryTimer = Timer(const Duration(seconds: 3), () {
      _isDiscovering = false;
      notifyListeners();
    });
  }

  /// Fetches active cloud devices from the Groovy backend.
  Future<void> _fetchCloudDevices(String? token) async {
    try {
      String? effectiveToken = token ?? _cachedAuthToken;
      if (effectiveToken == null || effectiveToken.isEmpty) {
        effectiveToken = await StorageService().getUserToken();
        if (effectiveToken != null && effectiveToken.isNotEmpty) {
          _cachedAuthToken = effectiveToken;
        }
      }

      if (effectiveToken == null || effectiveToken.isEmpty) {
        // User not logged into an account — cannot discover cloud devices
        return;
      }

      final devicesList = await GroovyApiService().fetchUserDevices(
        token: effectiveToken,
        callerDeviceId: _localDeviceId,
      );

      for (final item in devicesList) {
        final remotePlatform = (item['platform']?.toString() ?? '').toLowerCase();
        // 1. Web players cannot act as Groovy Connect audio renderers
        if (remotePlatform == 'web' || remotePlatform == 'browser') continue;

        final remoteDeviceId = item['device_key']?.toString() ??
            item['device_id']?.toString() ??
            '${item['platform']}_${item['device_name']}';

        // 2. Do not discover self by ID
        if (remoteDeviceId == _localDeviceId) continue;

        final remoteDeviceName = item['device_name']?.toString() ?? item['device_model']?.toString() ?? 'Groovy Device';
        final remoteDeviceModel = item['device_model']?.toString() ?? '';
        final localIpCandidate = item['local_ip']?.toString() ?? item['localIp']?.toString() ?? item['ip_address']?.toString() ?? '';

        // 3. Do not discover self: only if identical platform + model + local IP
        final isSamePlatform = remotePlatform == _localPlatform.toLowerCase();
        final isSameName = remoteDeviceName.toLowerCase() == _localDeviceName.toLowerCase() &&
            remoteDeviceModel.isNotEmpty && remoteDeviceModel.toLowerCase() == _localModel.toLowerCase();
        final isSameIp = _localIp.isNotEmpty && localIpCandidate.isNotEmpty &&
            localIpCandidate != '127.0.0.1' && localIpCandidate == _localIp;

        if (isSamePlatform && isSameName && isSameIp) continue;

        final remoteDevicePlatform = item['platform']?.toString() ?? 'Dispositivo';

        final isPlaying = item['is_playing'] == 1 || item['is_playing'] == true;

        Song? song;
        if (item['song_id'] != null && item['title'] != null && item['title'].toString().isNotEmpty) {
          song = Song(
            id: item['song_id'].toString(),
            title: item['title'].toString(),
            artist: item['artist']?.toString() ?? '',
            album: item['album']?.toString(),
            coverArt: item['cover_art']?.toString(),
            duration: (item['duration'] as num?)?.toInt(),
            isLocal: false,
          );
        }

        final localPortCandidate = (item['local_port'] as num?)?.toInt() ?? (item['localPort'] as num?)?.toInt() ?? (item['port'] as num?)?.toInt() ?? 42425;

        final existing = _discoveredDevices[remoteDeviceId];
        final now = DateTime.now();
        if (existing == null) {
          _discoveredDevices[remoteDeviceId] = GroovyRemoteDevice(
            id: remoteDeviceId,
            name: remoteDeviceName,
            platform: remoteDevicePlatform,
            model: item['device_model']?.toString() ?? '',
            host: localIpCandidate,
            port: localPortCandidate,
            isLocalLan: false,
            userId: _cachedUserId,
            userEmail: _cachedUserEmail,
            isPlaying: isPlaying,
            currentSong: song,
            lastSeen: now,
          );
        } else {
          _discoveredDevices[remoteDeviceId] = existing.copyWith(
            name: remoteDeviceName,
            platform: remoteDevicePlatform,
            userId: _cachedUserId ?? existing.userId,
            userEmail: _cachedUserEmail ?? existing.userEmail,
            isPlaying: isPlaying,
            currentSong: song,
            lastSeen: now,
          );
        }

        if (_connectedDevice?.id == remoteDeviceId) {
          _connectedDevice = _connectedDevice!.copyWith(
            name: remoteDeviceName,
            platform: remoteDevicePlatform,
            lastSeen: now,
            isPlaying: isPlaying,
            currentSong: song ?? _connectedDevice!.currentSong,
            host: (localIpCandidate.isNotEmpty && !_connectedDevice!.isLocalLan)
                ? localIpCandidate
                : _connectedDevice!.host,
            port: (localPortCandidate > 0 && !_connectedDevice!.isLocalLan)
                ? localPortCandidate
                : _connectedDevice!.port,
          );
        }

        if (localIpCandidate.isNotEmpty && !kIsWeb) {
          _probeAndUpgradeLanDevice(remoteDeviceId, localIpCandidate, localPortCandidate);
        }
      }
      notifyListeners();
    } catch (e) {
      debugPrint('[GroovyConnect] fetchCloudDevices error: $e');
    }
  }

  /// Removes devices that haven't sent a ping in over 90 seconds.
  /// Disconnects the active connected device if silent for > 90s.
  void _pruneStaleDevices() {
    final now = DateTime.now();
    _discoveredDevices.removeWhere((id, dev) {
      if (_connectedDevice?.id == id) {
        final silenceSeconds = now.difference(_connectedDevice!.lastSeen).inSeconds;
        // If silence > 18s, send discovery ping and attempt re-probing rather than immediately dropping
        if (silenceSeconds > 18 && silenceSeconds <= 90) {
          debugPrint('[GroovyConnect] Connected device $id has been silent for ${silenceSeconds}s, triggering re-probe/discovery');
          discover(authToken: _cachedAuthToken);
          return false;
        }

        // Only disconnect if the active remote device has been completely silent for > 90s
        final isConnectedStale = silenceSeconds > 90;
        if (isConnectedStale) {
          debugPrint('[GroovyConnect] Connected remote device $id became stale/silent (>90s). Disconnecting.');
          _connectedDevice = null;
          _statusSyncTimer?.cancel();
          return true;
        }
        return false;
      }
      return now.difference(dev.lastSeen).inSeconds > 90;
    });
    notifyListeners();
  }

  /// Transfers current playback to a remote device over local Wi-Fi or Cloud.
  Future<bool> transferPlayback({
    required GroovyRemoteDevice device,
    required Song song,
    required Duration position,
    required bool isPlaying,
    List<Song>? queue,
    int? queueIndex,
  }) async {
    // Sanitize and trim queue to a reasonable window (current + 25 upcoming songs)
    // to keep the JSON payload lightweight (< 10KB) and prevent transfer timeouts
    List<Map<String, dynamic>>? conciseQueue;
    int? effectiveQueueIndex = queueIndex;
    if (queue != null && queue.isNotEmpty) {
      final qIndex = queueIndex ?? queue.indexWhere((s) => s.id == song.id);
      final startIndex = qIndex > 0 ? (qIndex - 15).clamp(0, queue.length - 1) : 0;
      final endIndex = (qIndex + 35).clamp(0, queue.length);
      final sub = queue.sublist(startIndex, endIndex);
      conciseQueue = sub.map((s) => s.toJson()).toList();
      effectiveQueueIndex = (qIndex - startIndex).clamp(0, sub.length - 1);
    }

    // Optimistically update connected device immediately for 0ms UI lag on controller
    final now = DateTime.now();
    final updated = device.copyWith(
      currentSong: song,
      isPlaying: isPlaying,
      lastSeen: now,
    );
    _connectedDevice = updated;
    _discoveredDevices[device.id] = updated;
    _startStatusSyncTimer();
    notifyListeners();

    // 1. If device is available on local LAN, attempt direct transfer over HTTP for instant transfer
    if (device.isLocalLan && device.host.isNotEmpty) {
      final lanSuccess = await _sendLanTransfer(
        device.host,
        device.port,
        song,
        position.inMilliseconds,
        isPlaying,
        conciseQueue,
        effectiveQueueIndex,
      );
      if (lanSuccess) {
        debugPrint('[GroovyConnect] Successfully transferred playback to ${device.name} via local LAN');
        return true;
      }
      debugPrint('[GroovyConnect] Local LAN transfer failed/timed out, falling back to Groovy Cloud');
    }

    // 2. Route playback transfer through Groovy Cloud Server asynchronously
    try {
      debugPrint('[GroovyConnect] Sending transfer to server for device ${device.name} (${device.id})');
      final success = await GroovyApiService().sendDeviceCommand(
        targetDeviceId: device.id,
        senderDeviceId: _localDeviceId,
        action: 'transfer',
        payload: {
          'song': song.copyWith(isLocal: false).toJson(),
          'positionMs': position.inMilliseconds,
          'isPlaying': isPlaying,
          'fromDevice': _localDeviceName,
          'queue': conciseQueue,
          'queueIndex': effectiveQueueIndex,
        },
        token: _cachedAuthToken,
      );

      if (success) {
        debugPrint('[GroovyConnect] Successfully transferred playback to ${device.name} via cloud server');
        return true;
      }
      return false;
    } catch (e) {
      debugPrint('[GroovyConnect] Server transfer error: $e');
      return false;
    }
  }

  Future<bool> _sendLanTransfer(
    String host,
    int port,
    Song song,
    int positionMs,
    bool isPlaying,
    List<Map<String, dynamic>>? queue,
    int? queueIndex,
  ) async {
    HttpClient? client;
    try {
      client = HttpClient()..connectionTimeout = const Duration(milliseconds: 2500);
      final uri = Uri.parse('http://$host:$port/groovy/transfer');
      final request = await client.postUrl(uri).timeout(const Duration(milliseconds: 2500));
      request.headers.contentType = ContentType.json;
      request.headers.set('X-Groovy-Sender', _localDeviceId);
      request.write(jsonEncode({
        'song': song.copyWith(isLocal: false).toJson(),
        'positionMs': positionMs,
        'isPlaying': isPlaying,
        'fromDevice': _localDeviceName,
        'queue': queue,
        'queueIndex': queueIndex,
      }));
      final response = await request.close().timeout(const Duration(milliseconds: 2500));
      return response.statusCode == HttpStatus.ok;
    } catch (_) {
      return false;
    } finally {
      client?.close(force: true);
    }
  }

  /// Connects to a target Groovy device without immediately transferring a song.
  Future<bool> connectToDevice(GroovyRemoteDevice device) async {
    _connectedDevice = device;
    _discoveredDevices[device.id] = device;
    _startStatusSyncTimer();
    notifyListeners();
    // Query remote device status immediately to ensure current track is visible
    _syncRemoteStatus();
    return true;
  }

  Future<bool> _sendLanControl(String host, int port, String action, dynamic value) async {
    try {
      final uri = Uri.parse('http://$host:$port/groovy/control');
      final request = await _persistentLanClient.postUrl(uri).timeout(const Duration(milliseconds: 1500));
      request.headers.contentType = ContentType.json;
      request.headers.set('X-Groovy-Sender', _localDeviceId);
      request.write(jsonEncode({'action': action, 'value': value}));
      final response = await request.close().timeout(const Duration(milliseconds: 1500));
      return response.statusCode == HttpStatus.ok;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, dynamic>?> _fetchLanStatus(String host, int port) async {
    try {
      final uri = Uri.parse('http://$host:$port/groovy/status');
      final request = await _persistentLanClient.getUrl(uri).timeout(const Duration(milliseconds: 2000));
      final response = await request.close().timeout(const Duration(milliseconds: 2000));
      if (response.statusCode == HttpStatus.ok) {
        final body = await utf8.decodeStream(response);
        _consecutiveLanFailures = 0;
        return jsonDecode(body) as Map<String, dynamic>;
      }
    } catch (_) {
      _consecutiveLanFailures++;
      return null;
    }
    _consecutiveLanFailures++;
    return null;
  }

  /// Sends remote playback commands (play, pause, togglePlayPause, skipNext, skipPrevious, seek, volume) via LAN or Cloud Server.
  Future<bool> sendControl(String action, [dynamic value]) async {
    if (_connectedDevice == null) return false;

    // Optimistically update connected device local state immediately (0ms UI latency)
    if (action == 'play') {
      _connectedDevice = _connectedDevice?.copyWith(isPlaying: true);
      notifyListeners();
    } else if (action == 'pause') {
      _connectedDevice = _connectedDevice?.copyWith(isPlaying: false);
      notifyListeners();
    } else if (action == 'volume' && value is num) {
      _connectedDevice = _connectedDevice?.copyWith(volume: value.toDouble().clamp(0.0, 1.0));
      notifyListeners();
    }

    // 1. If connected device is on local LAN, attempt instant direct delivery over HTTP
    if (_connectedDevice!.isLocalLan && _connectedDevice!.host.isNotEmpty) {
      final lanSuccess = await _sendLanControl(_connectedDevice!.host, _connectedDevice!.port, action, value);
      if (lanSuccess) {
        if (action != 'volume') {
          _syncRemoteStatus();
        }
        return true;
      }
      debugPrint('[GroovyConnect] Local LAN control failed, falling back to Groovy Cloud');
    }

    // 2. Route control command through the Groovy Cloud Relay Server asynchronously
    try {
      final success = await GroovyApiService().sendDeviceCommand(
        targetDeviceId: _connectedDevice!.id,
        senderDeviceId: _localDeviceId,
        action: action,
        payload: {
          'action': action,
          'value': value,
        },
        token: _cachedAuthToken,
      );

      if (success) {
        if (action != 'volume') {
          _syncRemoteStatus();
        }
      }
      return success;
    } catch (e) {
      debugPrint('[GroovyConnect] Cloud sendControl error: $e');
      return false;
    }
  }

  /// Sends a song to play on the connected device via LAN or cloud.
  Future<bool> sendPlaySong(
    Song song, {
    int positionMs = 0,
    List<Song>? queue,
    int? queueIndex,
  }) async {
    if (_connectedDevice == null) return false;
    return transferPlayback(
      device: _connectedDevice!,
      song: song,
      position: Duration(milliseconds: positionMs),
      isPlaying: true,
      queue: queue,
      queueIndex: queueIndex,
    );
  }

  /// Starts status synchronization timer to reflect remote playback progress in the UI.
  void _startStatusSyncTimer() {
    _statusSyncTimer?.cancel();
    final interval = (_connectedDevice?.isLocalLan == true)
        ? const Duration(milliseconds: 1000)
        : const Duration(milliseconds: 1800);
    _statusSyncTimer = Timer.periodic(interval, (_) {
      _syncRemoteStatus();
    });
  }

  /// Synchronizes playback status with remote device via LAN or cloud server telemetry in real-time.
  Future<void> _syncRemoteStatus() async {
    if (_connectedDevice == null) {
      _statusSyncTimer?.cancel();
      return;
    }
    if (_isSyncingStatus) return;
    _isSyncingStatus = true;

    try {
      // Prioritize LAN status if target device is on local Wi-Fi
      if (_connectedDevice!.isLocalLan && _connectedDevice!.host.isNotEmpty) {
        final lanData = await _fetchLanStatus(_connectedDevice!.host, _connectedDevice!.port);
        if (lanData != null) {
          final isPlaying = lanData['isPlaying'] == true || lanData['isPlaying'] == 1;
          final positionMs = (lanData['positionMs'] as num?)?.toInt() ?? 0;
          final durationMs = (lanData['durationMs'] as num?)?.toInt() ?? 0;
          final durationSec = durationMs ~/ 1000;

          Song? song;
          final songData = lanData['song'] as Map<String, dynamic>?;
          if (songData != null && songData['id'] != null) {
            try {
              song = Song.fromJson(songData);
            } catch (_) {}
          }

          final now = DateTime.now();
          final remoteVol = (lanData['volume'] as num?)?.toDouble() ?? _connectedDevice?.volume ?? 1.0;
          final updated = _connectedDevice!.copyWith(
            currentSong: song ?? _connectedDevice!.currentSong,
            isPlaying: isPlaying,
            volume: remoteVol,
            lastSeen: now,
          );
          _connectedDevice = updated;
          _discoveredDevices[updated.id] = updated;
          notifyListeners();

          onRemoteStatusUpdated?.call(
            song: song,
            position: Duration(milliseconds: positionMs),
            duration: Duration(seconds: durationSec),
            isPlaying: isPlaying,
            volume: remoteVol,
          );
          return;
        } else if (_consecutiveLanFailures >= 3) {
          // If LAN has failed 3 consecutive times, fallback isLocalLan to false to query cloud
          _connectedDevice = _connectedDevice!.copyWith(isLocalLan: false);
          _startStatusSyncTimer(); // update sync timer interval for cloud mode
        }
      }

      if (_cachedAuthToken != null && _cachedAuthToken!.isNotEmpty) {
        try {
          final devicesList = await GroovyApiService().fetchUserDevices(
            token: _cachedAuthToken,
            callerDeviceId: _localDeviceId,
          );
          final targetDev = devicesList.firstWhere(
            (d) =>
                d['device_key']?.toString() == _connectedDevice!.id ||
                d['device_id']?.toString() == _connectedDevice!.id ||
                d['id']?.toString() == _connectedDevice!.id,
            orElse: () => devicesList.firstWhere(
              (d) =>
                  d['platform']?.toString().trim().toLowerCase() == _connectedDevice!.platform.trim().toLowerCase() &&
                  (d['device_name']?.toString().trim().toLowerCase() == _connectedDevice!.name.trim().toLowerCase() ||
                   d['device_model']?.toString().trim().toLowerCase() == _connectedDevice!.name.trim().toLowerCase()),
              orElse: () => {},
            ),
          );

          if (targetDev.isNotEmpty) {
            final isPlaying = targetDev['is_playing'] == 1 || targetDev['is_playing'] == true;
            final positionSec = (targetDev['position'] as num?)?.toInt() ?? 0;
            final positionMs = (targetDev['positionMs'] as num?)?.toInt() ?? (positionSec * 1000);
            final durationSec = (targetDev['duration'] as num?)?.toInt() ?? 0;

            Song? song;
            if (targetDev['song_id'] != null && targetDev['title'] != null && targetDev['title'].toString().isNotEmpty) {
              song = Song(
                id: targetDev['song_id'].toString(),
                title: targetDev['title'].toString(),
                artist: targetDev['artist']?.toString() ?? '',
                album: targetDev['album']?.toString(),
                coverArt: targetDev['cover_art']?.toString(),
                duration: durationSec,
                isLocal: false,
              );
            }

            final now = DateTime.now();
            final remoteVol = (targetDev['volume'] as num?)?.toDouble() ?? _connectedDevice?.volume ?? 1.0;
            final cloudLanIp = targetDev['local_ip']?.toString() ?? targetDev['localIp']?.toString() ?? targetDev['ip_address']?.toString() ?? '';
            final cloudLanPort = (targetDev['local_port'] as num?)?.toInt() ?? (targetDev['localPort'] as num?)?.toInt() ?? (targetDev['port'] as num?)?.toInt() ?? 42425;

            final updated = _connectedDevice!.copyWith(
              currentSong: song ?? _connectedDevice!.currentSong,
              isPlaying: isPlaying,
              volume: remoteVol,
              lastSeen: now,
              host: (cloudLanIp.isNotEmpty && !_connectedDevice!.isLocalLan) ? cloudLanIp : _connectedDevice!.host,
              port: (cloudLanPort > 0 && !_connectedDevice!.isLocalLan) ? cloudLanPort : _connectedDevice!.port,
            );
            _connectedDevice = updated;
            _discoveredDevices[updated.id] = updated;
            notifyListeners();

            if (cloudLanIp.isNotEmpty && !_connectedDevice!.isLocalLan && !kIsWeb) {
              _probeAndUpgradeLanDevice(updated.id, cloudLanIp, cloudLanPort);
            }

            onRemoteStatusUpdated?.call(
              song: song,
              position: Duration(milliseconds: positionMs),
              duration: Duration(seconds: durationSec),
              isPlaying: isPlaying,
              volume: remoteVol,
            );
          }
        } catch (_) {
          // Ignore intermittent network drop
        }
      }
    } finally {
      _isSyncingStatus = false;
    }
  }

  /// Disconnects from the remote device.
  void disconnect() {
    _statusSyncTimer?.cancel();
    _connectedDevice = null;
    notifyListeners();
  }

  @override
  void dispose() {
    _isListeningCloudCommands = false;
    _statusSyncTimer?.cancel();
    _commandPollTimer?.cancel();
    _presenceHeartbeatTimer?.cancel();
    _pruneTimer?.cancel();
    _discoveryTimer?.cancel();
    _httpServer?.close(force: true);
    _lanHttpClient?.close(force: true);
    _udpSocket?.close();
    super.dispose();
  }
}
